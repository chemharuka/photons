import XCTest
import Metal
import simd
import PhotonsCore

/// 758 — `s1_9_heal_stats` now runs one threadgroup per spot: the 256 ring samples and the 144
/// detail reads are computed in parallel, then thread 0 accumulates them in the original `k` order.
/// This suite pins the whole display frame byte-for-byte against hashes captured **before** the
/// dispatch/kernel change, across 1 / 3 / 8 spots and membrane / 607c / 1792 arithmetic, and checks
/// repeated renders are stable.
final class Opt758HealStatsParallelTests: XCTestCase {

    private static func hash01(_ x: Int, _ y: Int) -> Double {
        var h = UInt32(truncatingIfNeeded: x &* 73_856_093) &+ UInt32(truncatingIfNeeded: y &* 19_349_663)
        h = (h ^ (h >> 13)) &* 2_654_435_761
        h ^= h >> 16
        return Double(h % 1000) / 1000.0
    }

    private func picture(_ width: Int, _ height: Int) -> LinearImage {
        var rgba = [Float16](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let v = 0.12 + 0.55 * (Double(x) + 0.5) / Double(width)
                    + 0.18 * (Double(y) + 0.5) / Double(height)
                    + 0.06 * Self.hash01(x, y)
                let o = (y * width + x) * 4
                let dx = Double(x) + 0.5 - 80
                let dy = Double(y) + 0.5 - 96
                let red = dx * dx + dy * dy <= 64
                rgba[o] = Float16(red ? min(0.98, v + 0.25) : min(v, 0.98))
                rgba[o + 1] = Float16(red ? 0.12 : min(v * 0.9 + 0.05, 0.98))
                rgba[o + 2] = Float16(red ? 0.10 : min(v * 0.8 + 0.1, 0.98))
                rgba[o + 3] = 1
            }
        }
        return LinearImage(width: width, height: height, rgba: rgba,
                           colorSpace: "extendedLinearSRGB",
                           decoderVersion: "synthetic-opt758")
    }

    private func spots(_ n: Int) -> [HealSpot] {
        (0..<n).map { i in
            let angle = 2 * Double.pi * Double(i) / Double(max(n, 1))
            let cx = min(max(0.5 + 0.24 * cos(angle), 0.02), 0.98)
            let cy = min(max(0.5 + 0.30 * sin(angle), 0.02), 0.98)
            let mode: HealMode = i % 3 == 1 ? .clone : .heal
            let kind: HealSpotKind = i % 3 == 2 ? .redeye : .heal
            let feather: Double = i % 3 == 0 ? 0.35 : (i % 3 == 1 ? 0.0 : 0.9)
            return HealSpot(id: "opt758-\(i)",
                            center: NormalizedPoint(cx, cy),
                            radius: 0.08,
                            sourceOffset: NormalizedPoint(0.06, -0.03),
                            mode: mode,
                            feather: feather,
                            opacity: 1,
                            kind: kind,
                            redThreshold: 0.2,
                            redSoftness: 0.06)
        }
    }

    private func makeGraph() throws -> RenderGraph {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        let size = ImageSize(width: 256, height: 192)
        return try RenderGraph(input: RenderInput(image: picture(size.width, size.height),
                                                  identity: "opt758"))
    }

    private struct Variant {
        let name: String
        let legacy607c: Bool
        let legacy1792: Bool
    }

    private static let variants: [Variant] = [
        Variant(name: "membrane", legacy607c: false, legacy1792: false),
        Variant(name: "legacy607c", legacy607c: true, legacy1792: false),
        Variant(name: "legacy1792", legacy607c: false, legacy1792: true),
    ]

    private func render(_ graph: RenderGraph, _ doc: EditModel, _ variant: Variant) throws
        -> DisplayImage {
        var o = RenderOptions(scale: 1, useCache: false, wantsPixels: true)
        o.healLegacy607c = variant.legacy607c
        o.healLegacy1792 = variant.legacy1792
        return try XCTUnwrap(graph.render(doc, options: o).display)
    }

    func testStatsParallelMatchesFrozenHashesAndIsDeterministic() throws {
        let graph = try makeGraph()
        // Captured from the pre-758 single-thread-per-spot implementation; recaptured at 808 after
        // F58 (heal blur pixel-centre) and F104 (red-eye neutral fill).
        let expected: [String: String] = [
            "membrane-n1": "3df0cb78f8869c1cf7a6081a611863c37ac2ef6d564a5aa2acd5e0e5fc600f0a",
            "membrane-n3": "7bff24c1df99e6133f76b94fe46cd5d034943c35f2f1e5635cfc684461471555",
            "membrane-n8": "b4d019598b4b507160e0a450d23fc00e87182d6188b438a316d7f47c5f4c8ddc",
            "legacy607c-n1": "ccade9b2ae56c69303a9107c624c3ee3233217c4615eb2ed42cdf23924f8c0c1",
            "legacy607c-n3": "0c446aa271d5e033d19eaa513c324012af77599f639e23f3ce041bf03a9553ff",
            "legacy607c-n8": "1b89b0ab4df023ad71661ab6b012c4fcfcbe39f7cc1f81945776fbb6e11bc988",
            "legacy1792-n1": "c6f0c308b9a537982d81c037d1806770fa1f51cc5da72f139247b354ebb1dec4",
            "legacy1792-n3": "5995eb497f93670031ade97488f6d9cd31058c3b7aee5442de8035c45087126d",
            "legacy1792-n8": "21e2120a6739ceb9a9ab3bf62eca14f3eed912c5282a73d152405edb7c91bb5c",
        ]

        var plain = EditModel.neutral
        plain.sharpen.amount = 0
        let plainSHA = try render(graph, plain, Self.variants[0]).sha256()

        for variant in Self.variants {
            for n in [1, 3, 8] {
                var doc = EditModel.neutral
                doc.sharpen.amount = 0
                doc.healSpots = spots(n)
                let a = try render(graph, doc, variant)
                let b = try render(graph, doc, variant)
                let key = "\(variant.name)-n\(n)"
                print("opt758 \(key): sha \(a.sha256())")
                XCTAssertNotEqual(a.sha256(), plainSHA, "\(key): the spots must actually change the frame")
                XCTAssertEqual(a.sha256(), b.sha256(),
                               "\(key): repeated renders must be deterministic")
                XCTAssertEqual(a.rgba, b.rgba,
                               "\(key): every Float16 byte must be identical across renders")
                let pinned = try XCTUnwrap(expected[key], "missing frozen hash for \(key)")
                XCTAssertEqual(a.sha256(), pinned, "\(key): frozen pre-758 SHA changed")
            }
        }
    }

    /// `PHOTONS_BENCH=1` gated: compare the per-spot stats latency on 1 / 3 / 8 spots at a modest
    /// frame size where the ring/detail work is visible rather than buried under a 4.1 Mpx pass.
    func testBenchmarkStatsParallelWhenRequested() throws {
        guard ProcessInfo.processInfo.environment["PHOTONS_BENCH"] == "1" else {
            throw XCTSkip("set PHOTONS_BENCH=1 to run the 758 timing panel")
        }
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        let size = ImageSize(width: 512, height: 384)
        let graph = try RenderGraph(input: RenderInput(image: picture(size.width, size.height),
                                                       identity: "opt758-bench"))
        func best(_ doc: EditModel) throws -> Double {
            let o = RenderOptions(scale: 1, useCache: false, wantsPixels: false)
            _ = try graph.render(doc, options: o)
            var ms = Double.infinity
            for _ in 0..<21 {
                let t0 = DispatchTime.now().uptimeNanoseconds
                _ = try graph.render(doc, options: o)
                ms = min(ms, Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
            }
            return ms
        }
        let plain = try best(EditModel.neutral)
        print(String(format: "opt758 bench 512x384: no spots %.2f ms (best of 21)", plain))
        for n in [1, 3, 8] {
            var doc = EditModel.neutral
            doc.healSpots = (0..<n).map { i in
                HealSpot(id: "opt758-bench-\(i)",
                         center: NormalizedPoint(0.25 + 0.08 * Double(i % 5),
                                                 0.35 + 0.12 * Double(i / 5)),
                         radius: 0.08,
                         sourceOffset: NormalizedPoint(0.06, -0.03),
                         mode: .heal, feather: 0, opacity: 1)
            }
            let ms = try best(doc)
            print(String(format: "opt758 bench 512x384: %d spots %.2f ms (best of 21)", n, ms))
        }
    }
}
