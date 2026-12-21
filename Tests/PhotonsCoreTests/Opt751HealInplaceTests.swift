import XCTest
import Metal
import simd
@testable import PhotonsCore

/// 751 — the default C0 heal path now reads and writes `out` in place through
/// `s1_9_heal_apply_inplace` instead of allocating a whole-source scratch texture per spot and
/// blitting each bbox back. This suite pins the new path byte-for-byte against the retained
/// pre-751 scratch path (`RenderOptions.healLegacyScratchApply`) and against hashes captured from
/// the old implementation, across 1 / 3 / 8 spots and both membrane and legacy-607c arithmetic.
final class Opt751HealInplaceTests: XCTestCase {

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
                // A small reddish disk gives the red-eye gate real work.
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
                           decoderVersion: "synthetic-opt751")
    }

    private func spots(_ n: Int) -> [HealSpot] {
        (0..<n).map { i in
            let angle = 2 * Double.pi * Double(i) / Double(max(n, 1))
            let cx = min(max(0.5 + 0.24 * cos(angle), 0.02), 0.98)
            let cy = min(max(0.5 + 0.30 * sin(angle), 0.02), 0.98)
            let mode: HealMode = i % 3 == 1 ? .clone : .heal
            let kind: HealSpotKind = i % 3 == 2 ? .redeye : .heal
            let feather: Double = i % 3 == 0 ? 0.35 : (i % 3 == 1 ? 0.0 : 0.9)
            return HealSpot(id: "opt751-\(i)",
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
                                                  identity: "opt751"))
    }

    private struct Variant {
        let name: String
        let legacy607c: Bool
        let withoutBoundary: Bool
    }

    private static let variants: [Variant] = [
        Variant(name: "membrane", legacy607c: false, withoutBoundary: false),
        Variant(name: "legacy607c", legacy607c: true, withoutBoundary: false),
        Variant(name: "no-boundary", legacy607c: false, withoutBoundary: true),
    ]

    private func render(_ graph: RenderGraph, _ doc: EditModel, _ variant: Variant,
                        legacyScratch: Bool) throws -> DisplayImage {
        var o = RenderOptions(scale: 1, useCache: false, wantsPixels: true)
        o.healLegacy607c = variant.legacy607c
        o.healWithoutBoundaryMatch = variant.withoutBoundary
        o.healLegacyScratchApply = legacyScratch
        return try XCTUnwrap(graph.render(doc, options: o).display)
    }

    func testInplaceMatchesScratchPathByteForByteAndFrozenHashes() throws {
        let graph = try makeGraph()
        // Captured from the pre-751 scratch + blit implementation; recaptured at 808 after F58
        // (heal blur pixel-centre) and F104 (red-eye neutral fill).
        let expected: [String: String] = [
            "membrane-n1": "3df0cb78f8869c1cf7a6081a611863c37ac2ef6d564a5aa2acd5e0e5fc600f0a",
            "membrane-n3": "7bff24c1df99e6133f76b94fe46cd5d034943c35f2f1e5635cfc684461471555",
            "membrane-n8": "b4d019598b4b507160e0a450d23fc00e87182d6188b438a316d7f47c5f4c8ddc",
            "legacy607c-n1": "ccade9b2ae56c69303a9107c624c3ee3233217c4615eb2ed42cdf23924f8c0c1",
            "legacy607c-n3": "0c446aa271d5e033d19eaa513c324012af77599f639e23f3ce041bf03a9553ff",
            "legacy607c-n8": "1b89b0ab4df023ad71661ab6b012c4fcfcbe39f7cc1f81945776fbb6e11bc988",
            "no-boundary-n1": "b0cc6c2e84d984483c9c83735e816292846fe42d8b7cdb3f626f79b84ea42471",
            "no-boundary-n3": "deebfa2469a55393003db61594f7f8a155e9eb0f14653f3dc9dfd084949493c8",
            "no-boundary-n8": "23091d413c05a73230d9bab77364df6044725ba6bb561b3a41f9f7a0417d838b",
        ]

        var plain = EditModel.neutral
        plain.sharpen.amount = 0
        let plainSHA = try render(graph, plain, Self.variants[0], legacyScratch: false).sha256()
        XCTAssertNotEqual(plainSHA, expected["membrane-n1"], "the spots must actually change the frame")

        for variant in Self.variants {
            for n in [1, 3, 8] {
                var doc = EditModel.neutral
                doc.sharpen.amount = 0
                doc.healSpots = spots(n)
                let fresh = try render(graph, doc, variant, legacyScratch: false)
                let legacy = try render(graph, doc, variant, legacyScratch: true)
                let key = "\(variant.name)-n\(n)"
                let actual = fresh.sha256()
                print("opt751 \(key): inplace \(actual) / scratch \(legacy.sha256())")
                XCTAssertEqual(actual, legacy.sha256(),
                               "\(key): in-place output must equal scratch+blit byte-for-byte")
                XCTAssertEqual(fresh.rgba, legacy.rgba,
                               "\(key): every Float16 byte must match the old scratch path")
                let pinned = try XCTUnwrap(expected[key], "missing frozen hash for \(key)")
                XCTAssertEqual(actual, pinned, "\(key): frozen pre-751 SHA changed")
            }
        }
    }

    /// `PHOTONS_BENCH=1` gated: the in-place path removes one whole-source scratch allocation and
    /// one compute+blit pair per spot. Measure best-of-7 at 4.10 Mpx for 1 / 3 / 8 spots and assert
    /// the shipped path is not slower than the pre-751 scratch path on the same document.
    func testBenchmarkInplaceVersusScratchWhenRequested() throws {
        guard ProcessInfo.processInfo.environment["PHOTONS_BENCH"] == "1" else {
            throw XCTSkip("set PHOTONS_BENCH=1 to run the 751 timing panel")
        }
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        let size = ImageSize(width: 2560, height: 1600)
        let graph = try RenderGraph(input: RenderInput(image: picture(size.width, size.height),
                                                       identity: "opt751-bench"))

        func best(_ doc: EditModel, legacyScratch: Bool) throws -> Double {
            var o = RenderOptions(scale: 1, useCache: false, wantsPixels: false)
            o.healLegacyScratchApply = legacyScratch
            _ = try graph.render(doc, options: o)
            var ms = Double.infinity
            for _ in 0..<7 {
                let t0 = DispatchTime.now().uptimeNanoseconds
                _ = try graph.render(doc, options: o)
                ms = min(ms, Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
            }
            return ms
        }

        for n in [1, 3, 8] {
            var doc = EditModel.neutral
            doc.healSpots = spots(n)
            let scratch = try best(doc, legacyScratch: true)
            let inplace = try best(doc, legacyScratch: false)
            print(String(format: "opt751 bench n=%d: inplace %.2f ms vs scratch %.2f ms",
                         n, inplace, scratch))
            XCTAssertLessThanOrEqual(inplace, scratch * 1.05,
                                     "n=\(n): in-place must not be slower than scratch+blit")
        }
    }
}
