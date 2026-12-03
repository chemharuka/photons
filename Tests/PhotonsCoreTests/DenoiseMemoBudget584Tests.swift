import XCTest
import Metal
@testable import PhotonsCore

/// 584 — the source-sized memos are accelerators, not pixels.
///
/// The ticket's arithmetic is `per-graph bytes × graphs alive`, and the per-graph part is two
/// source-sized memos (`sourcePass` rgba32Float, `gmwBase`/`gmwResult` rgba16Float) plus a scratch
/// working set that `PostDenoise.encodeBase` builds at source resolution. These tests state the three
/// contracts the fix relies on:
///
///   1. every slot is named by `heldBytesBySlot`, so a footprint can be attributed;
///   2. the budget drops `sourcePass` then `gmwBase` and keeps `gmwResult`, and the unlimited budget
///      keeps both — the reverse gate that makes the budget load-bearing;
///   3. dropping a memo never moves a pixel: the same document renders byte-identically with the
///      memos kept, dropped, and evicted between frames.
final class DenoiseMemoBudget584Tests: XCTestCase {

    // MARK: - plumbing

    private func makeGraph(_ image: LinearImage, identity: String,
                           memoBudget: Int = 1_200_000_000) throws -> RenderGraph {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        return try RenderGraph(input: RenderInput(image: image, identity: identity),
                               memoBudgetBytes: memoBudget)
    }

    private struct Noise {
        var seed: UInt32
        init(_ s: UInt32) { seed = s }
        mutating func next() -> Double {
            seed = seed &* 1664525 &+ 1013904223
            return Double(seed >> 8) / Double(1 << 24)
        }
        mutating func symmetric(_ a: Double) -> Double { (next() - 0.5) * 2 * a }
    }

    /// Flat mid-grey with noise: the denoiser is active and its σ statistics are non-degenerate.
    private func noisy(_ w: Int = 160, _ h: Int = 120) -> LinearImage {
        var rng = Noise(0x584)
        var rgba = [Float16](repeating: 0, count: w * h * 4)
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let v = 0.20 + rng.symmetric(0.03)
            rgba[i] = Float16(v); rgba[i + 1] = Float16(v); rgba[i + 2] = Float16(v); rgba[i + 3] = 1
        }
        return LinearImage(width: w, height: h, rgba: rgba,
                           colorSpace: "extendedLinearSRGB", decoderVersion: "synthetic-584")
    }

    private func document(_ nr: Double, _ cnr: Double) -> EditModel {
        var e = EditModel.neutral
        e.sharpen = SharpenGroup(amount: 0)
        e.effects.nonBayerLuminanceNR = nr
        e.effects.nonBayerColorNR = cnr
        return e
    }

    private func options(scale: Double = 1, canvas: ImageSize? = nil,
                         window: ImageRect? = nil) -> RenderOptions {
        var o = RenderOptions(scale: scale, display: DisplayOptions(headroom: 1),
                              useCache: true, wantsPixels: true)
        o.canvas = canvas
        o.outputWindow = window
        return o
    }

    private func render(_ graph: RenderGraph, _ edit: EditModel,
                        _ opts: RenderOptions) throws -> DisplayImage {
        let result = try graph.render(edit, options: opts)
        if let t = result.output { graph.recycle(output: t) }
        return try XCTUnwrap(result.display)
    }

    // MARK: - 1 · the slots are named

    func testHeldBytesBySlotNamesTheSourceSizedMemos() throws {
        let graph = try makeGraph(noisy(), identity: "584-slots")
        _ = try render(graph, document(50, 50), options())

        let slots = graph.heldBytesBySlot
        let sourcePass = try XCTUnwrap(slots["sourcePass"], "the §26 pass must be named")
        let base = try XCTUnwrap(slots["gmwBase"], "the operator's base must be named")
        let result = try XCTUnwrap(slots["gmwResult"], "the picture S0 consumes must be named")
        XCTAssertEqual(sourcePass, 160 * 120 * 16, "rgba32Float, not rgba16Float")
        XCTAssertEqual(base, 160 * 120 * 8)
        XCTAssertEqual(result, 160 * 120 * 8)
        XCTAssertGreaterThanOrEqual(slots["sourceTexture"] ?? 0, 160 * 120 * 8)
        XCTAssertEqual(slots["scratch"] ?? 0, 0,
                       "S1.5's work planes must not survive the frame")
        XCTAssertEqual(graph.heldMemoBytes, sourcePass + base + result)

        // An idle graph keeps `result` only: the two accelerators go, the picture stays.
        _ = graph.releaseIdleTextures()
        let idle = graph.heldBytesBySlot
        XCTAssertNil(idle["sourcePass"])
        XCTAssertNil(idle["gmwBase"])
        XCTAssertEqual(idle["gmwResult"], result)
        XCTAssertEqual(graph.heldMemoBytes, result)
    }

    // MARK: - 2 · the budget is load-bearing (reverse gate)

    func testBudgetDropsSourcePassThenBaseAndUnlimitedKeepsThem() throws {
        let image = noisy()
        let doc = document(50, 50)

        let dropped = try makeGraph(image, identity: "584-budget-0", memoBudget: 0)
        _ = try render(dropped, doc, options())
        let droppedSlots = dropped.heldBytesBySlot
        XCTAssertNil(droppedSlots["sourcePass"], "the source pass is the first memo to go")
        XCTAssertNil(droppedSlots["gmwBase"], "and the base is next")
        let resultBytes = try XCTUnwrap(droppedSlots["gmwResult"])
        XCTAssertEqual(dropped.heldMemoBytes, resultBytes,
                       "the picture S0 consumes is never the eviction victim")

        let kept = try makeGraph(image, identity: "584-budget-0", memoBudget: Int.max)
        _ = try render(kept, doc, options())
        let keptSlots = kept.heldBytesBySlot
        XCTAssertNotNil(keptSlots["sourcePass"], "with no cap the accelerator is retained")
        XCTAssertNotNil(keptSlots["gmwBase"])
        XCTAssertGreaterThan(kept.heldMemoBytes, dropped.heldMemoBytes,
                            "the budget must actually change what is held")
    }

    // MARK: - 3 · no pixel moves

    func testMemosKeptDroppedAndEvictedProduceTheSamePixels() throws {
        let image = noisy()
        let win = ImageRect(x: 40, y: 30, width: 80, height: 60)
        let cases: [(String, EditModel, RenderOptions)] = [
            ("neutral", document(0, 0), options()),
            ("denoise50", document(50, 50), options()),
            ("window", document(50, 50),
             options(scale: 1, canvas: ImageSize(width: win.width, height: win.height), window: win)),
        ]

        for (name, edit, opts) in cases {
            let kept = try makeGraph(image, identity: "584-pixels", memoBudget: Int.max)
            let dropped = try makeGraph(image, identity: "584-pixels", memoBudget: 0)
            let a = try render(kept, edit, opts)
            let b = try render(dropped, edit, opts)
            XCTAssertEqual(a.sha256(), b.sha256(),
                           "\(name): a memo is an accelerator, never a pixel")

            // Evict the accelerators between frames and change the amount: this is the path that
            // recomputes `sourcePass` + `base`, and it must land on the same picture as a graph that
            // never evicted anything.
            _ = kept.releaseIdleTextures()
            var moved = edit
            moved.effects.nonBayerLuminanceNR = 30
            moved.effects.nonBayerColorNR = 20
            let fresh = try makeGraph(image, identity: "584-pixels", memoBudget: Int.max)
            let evictedPixels = try render(kept, moved, opts)
            let freshPixels = try render(fresh, moved, opts)
            XCTAssertEqual(evictedPixels.sha256(), freshPixels.sha256(),
                           "\(name): eviction + recompute must be byte-identical")
        }
    }

    // MARK: - 4 · a probe leaves no source-sized scratch

    func testStopBeforeProbeReleasesItsSourceSizedScratch() throws {
        let graph = try makeGraph(noisy(), identity: "584-probe")
        var opts = options()
        opts.useCache = false
        opts.stopBefore = .sceneLinear
        let result = try graph.render(document(50, 50), options: opts)
        XCTAssertNotNil(result.display, "the probe copied its pixels back")
        XCTAssertEqual(graph.heldBytesBySlot["scratch"] ?? 0, 0,
                       "a probe may not leave 966 MB of source-sized scratch behind")
    }

    // MARK: - 6 · the 60 MP slot table (opt-in: it allocates a real 60 MP source)

    /// `PHOTONS_584_MEASURE=1 swift test --filter testSixtyMegapixelSlotTable`.
    ///
    /// This is the ticket's step 1 at the size the user actually edits: it prints the per-slot bytes
    /// after one denoised frame and asserts the hard cap. Skipped by default because allocating the
    /// 60 MP source and S1.5's work planes takes several GB.
    func testSixtyMegapixelSlotTable() throws {
        guard ProcessInfo.processInfo.environment["PHOTONS_584_MEASURE"] != nil else {
            throw XCTSkip("set PHOTONS_584_MEASURE=1 to allocate the 60 MP fixture")
        }
        let w = 9520, h = 6336
        var rgba = [Float16](repeating: 0, count: w * h * 4)
        var rng = Noise(0x584_60)
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let v = Float16(0.18 + rng.symmetric(0.02))
            rgba[i] = v; rgba[i + 1] = v; rgba[i + 2] = v; rgba[i + 3] = 1
        }
        let image = LinearImage(width: w, height: h, rgba: rgba,
                                colorSpace: "extendedLinearSRGB", decoderVersion: "synthetic-584-60mp")
        let reverseGate = ProcessInfo.processInfo.environment["PHOTONS_584_KEEP_SCRATCH"] != nil
        RenderGraph.retainsDenoiseScratchForTesting = reverseGate
        defer { RenderGraph.retainsDenoiseScratchForTesting = false }
        let graph = try makeGraph(image, identity: "584-60mp")
        let opts = RenderOptions(scale: 1, display: DisplayOptions(headroom: 1),
                                 useCache: false, wantsPixels: false)
        let result = try graph.render(document(50, 50), options: opts)
        if let t = result.output { graph.recycle(output: t) }
        let slots = graph.heldBytesBySlot
        let line = slots.keys.sorted()
            .map { "\($0)=\(slots[$0]! / 1_000_000)MB" }.joined(separator: " ")
        FileHandle.standardError.write(Data("584 60MP slots: \(line)\n".utf8))
        FileHandle.standardError.write(Data((
            "584 60MP memo \(graph.heldMemoBytes / 1_000_000)MB · "
            + "held \(slots.values.reduce(0, +) / 1_000_000)MB · "
            + "live \(RenderGraph.liveGraphCount)\n").utf8))
        if reverseGate {
            // The reverse gate: keep S1.5's work planes (pre-584). The scratch slot must show the
            // defect, which is what makes the release — not the budget — the load-bearing change.
            XCTAssertGreaterThan(slots["scratch"] ?? 0, 4_000_000_000,
                                 "retaining the work planes must hold >4 GB at 60 MP")
        } else {
            XCTAssertLessThanOrEqual(graph.heldMemoBytes, 1_200_000_000,
                                     "the 1.2 GB cap must hold at 60 MP")
            XCTAssertEqual(slots["scratch"] ?? 0, 0)
        }
    }

    // MARK: - 4b · the scratch release is the reverse gate

    func testRetainingTheScratchIsTheDefectTheReleaseRemoves() throws {
        let image = noisy()
        let doc = document(50, 50)

        RenderGraph.retainsDenoiseScratchForTesting = true
        defer { RenderGraph.retainsDenoiseScratchForTesting = false }
        let kept = try makeGraph(image, identity: "584-scratch-gate")
        _ = try render(kept, doc, options())
        let keptScratch = kept.heldBytesBySlot["scratch"] ?? 0
        XCTAssertGreaterThan(keptScratch, 0, "the reverse gate must hold the work planes")

        RenderGraph.retainsDenoiseScratchForTesting = false
        let shipped = try makeGraph(image, identity: "584-scratch-gate")
        _ = try render(shipped, doc, options())
        XCTAssertEqual(shipped.heldBytesBySlot["scratch"] ?? 0, 0,
                       "the shipped path must hand S1.5's work planes back")
    }

    // MARK: - 5 · lifetime is counted, not felt

    func testLiveGraphCountTracksLifetime() throws {
        let before = RenderGraph.liveGraphCount
        var graph: RenderGraph? = try makeGraph(noisy(), identity: "584-live")
        XCTAssertEqual(RenderGraph.liveGraphCount, before + 1)
        weak var weakGraph = graph
        graph = nil
        XCTAssertNil(weakGraph, "the graph must actually die")
        XCTAssertEqual(RenderGraph.liveGraphCount, before)
    }
}
