import XCTest
import Metal
import PhotonsCore
@testable import PhotonsUI

/// 607 §6.1 — the real-photo evidence for §5.1, as a runnable (env-gated) test.
///
/// Six cells on `L1030433.dng` at `scale = 0.125`: two areas (flat stage floor / textured canopy) ×
/// three radii, each with a synthetic blemish of radius `0.9 r` painted by multiplying the linear
/// patch by 0.55. For every cell the **same** document is rendered twice:
///
///   · `old` — the pre-607-§5.1 source ranking (`dcPenalty = 0`);
///   · `new` — the shipped ranking (dc term at the measured weight `2.0`).
///
/// The kernel is identical in both runs, so the difference is the source choice (and the n ≤ 2
/// boundary fit both runs get). ① is the **last fully-covered ring**: `t ∈ [1 − 3px/r − 0.12,
/// 1 − 3px/r − 0.02]` against `t ∈ [1.05, 1.15]` — i.e. the end of the full-strength copy, which is
/// where a wrong source's tone shows. ② is the shipped 1-px gradient ratio at the rim.
///
/// Gate: `PHOTONS_TEST_RAW` unset ⇒ `XCTSkip`, so a checkout without the user's RAW stays green.
final class HealBrush607RealPhotoTests: XCTestCase {

    private static func luma(_ p: [Float16], _ w: Int, _ x: Int, _ y: Int) -> Double {
        let o = (y * w + x) * 4
        return 0.2126 * Double(p[o]) + 0.7152 * Double(p[o + 1]) + 0.0722 * Double(p[o + 2])
    }

    private static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return .nan }
        let sorted = values.sorted()
        let i = min(sorted.count - 1, max(0, Int((p * Double(sorted.count - 1)).rounded())))
        return sorted[i]
    }

    /// The destination with a synthetic blemish: the linear RGB inside `0.9 r` is multiplied by 0.55.
    private func blemished(_ image: LinearImage, center: NormalizedPoint,
                           radius: Double) -> LinearImage {
        let w = image.width, h = image.height
        let r = radius * Double(min(w, h))
        let cx = center.x * Double(w), cy = center.y * Double(h)
        var rgba = image.rgba
        for y in 0..<h {
            for x in 0..<w {
                let dx = Double(x) + 0.5 - cx, dy = Double(y) + 0.5 - cy
                guard (dx * dx + dy * dy).squareRoot() < r * 0.9 else { continue }
                let o = (y * w + x) * 4
                rgba[o] = Float16(Double(rgba[o]) * 0.55)
                rgba[o + 1] = Float16(Double(rgba[o + 1]) * 0.55)
                rgba[o + 2] = Float16(Double(rgba[o + 2]) * 0.55)
            }
        }
        return LinearImage(width: w, height: h, rgba: rgba,
                           colorSpace: image.colorSpace, decoderVersion: "607-real2-blemish")
    }

    private func render(_ graph: RenderGraph, _ doc: EditModel) throws -> ([Float16], Int, Int) {
        let out = try XCTUnwrap(graph.render(doc, options: RenderOptions(
            scale: 1, useCache: false, wantsPixels: true)).display)
        return (out.rgba, out.width, out.height)
    }

    /// ① the last fully-covered ring's mean against the ring just outside the spot; ② the rim's
    /// 1-px gradient 95th percentile against the surrounding annulus.
    private func numbers(_ healed: ([Float16], Int, Int), center: NormalizedPoint,
                         radius: Double) -> (jump: Double, gradient: Double) {
        let (p, w, h) = healed
        let r = radius * Double(min(w, h))
        let cx = center.x * Double(w), cy = center.y * Double(h)
        let cover = max(0.0, 1.0 - 3.0 / r)      // the kernel's 3 px seam cap, in radii
        let inner0 = max(0.0, cover - 0.12)
        let inner1 = max(inner0 + 1e-9, cover - 0.02)
        var inner = 0.0, innerN = 0.0, outer = 0.0, outerN = 0.0
        var ring: [Double] = [], around: [Double] = []
        for y in 2..<(h - 2) {
            for x in 2..<(w - 2) {
                let dx = Double(x) + 0.5 - cx, dy = Double(y) + 0.5 - cy
                let t = (dx * dx + dy * dy).squareRoot() / r
                let v = Self.luma(p, w, x, y) * 255
                if t >= inner0, t <= inner1 { inner += v; innerN += 1 }
                if t >= 1.05, t <= 1.15 { outer += v; outerN += 1 }
                let gx = (Self.luma(p, w, x + 1, y) - Self.luma(p, w, x - 1, y)) * 255
                let gy = (Self.luma(p, w, x, y + 1) - Self.luma(p, w, x, y - 1)) * 255
                let g = (gx * gx + gy * gy).squareRoot()
                if t >= 0.97, t <= 1.03 { ring.append(g) }
                if t >= 1.08, t <= 1.28 { around.append(g) }
            }
        }
        return (abs(inner / max(innerN, 1) - outer / max(outerN, 1)),
                Self.percentile(ring, 0.95) / max(Self.percentile(around, 0.95), 1e-9))
    }

    func testRealPhotoSixCellSeam() throws {
        guard let path = ProcessInfo.processInfo.environment["PHOTONS_TEST_RAW"],
              FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("no RAW fixture; set PHOTONS_TEST_RAW")
        }
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }

        let image = try RAWDecoder()
            .decode(URL(fileURLWithPath: path), options: DecodeOptions(decoderVersion: nil, scale: 0.125))
            .oriented()
        let areas: [(String, NormalizedPoint)] = [
            ("flat", NormalizedPoint(0.18, 0.62)),
            ("texture", NormalizedPoint(0.24, 0.22)),
        ]
        let radii: [Double] = [0.012, 0.025, 0.050]
        var oldOptions = HealSourceSearchOptions.standard
        oldOptions.dcPenalty = 0

        var passes = 0
        var cells = 0
        for (name, center) in areas {
            for radius in radii {
                let frame = blemished(image, center: center, radius: radius)
                let graph = try RenderGraph(input: RenderInput(image: frame, identity: "607-real2"))
                let oldSearch = HealSpot.searchSource(in: frame, center: center,
                                                      radius: radius, options: oldOptions)
                let newSearch = HealSpot.searchSource(in: frame, center: center,
                                                      radius: radius, options: .standard)
                func document(_ source: NormalizedPoint, id: String) -> EditModel {
                    var doc = EditModel.neutral
                    doc.healSpots = [HealSpot(id: id, center: center, radius: radius,
                                              sourceOffset: source, mode: .heal,
                                              feather: HealSpot.defaultFeather, opacity: 1,
                                              healSpace: .sourceV2)]
                    return doc
                }
                let oldNumbers = numbers(try render(graph, document(oldSearch.offset, id: "h-old")),
                                         center: center, radius: radius)
                let newNumbers = numbers(try render(graph, document(newSearch.offset, id: "h-new")),
                                         center: center, radius: radius)
                cells += 1
                if newNumbers.jump <= oldNumbers.jump * 0.5 { passes += 1 }
                print(String(format: "607 REAL2 %@ r=%.3f jump_new=%.2f jump_old=%.2f "
                             + "g95_new=%.2fx g95_old=%.2fx",
                             name, radius, newNumbers.jump, oldNumbers.jump,
                             newNumbers.gradient, oldNumbers.gradient))

                XCTAssertLessThanOrEqual(newNumbers.jump, oldNumbers.jump + 1e-9,
                                         "\(name) r=\(radius)：① 不得比旧值更差")
                XCTAssertLessThanOrEqual(newNumbers.gradient, 1.2,
                                         "\(name) r=\(radius)：② 环内梯度 95 分位必须 ≤ 1.2× 周围")
            }
        }
        print("607 REAL2 passes \(passes)/\(cells) (need >= 4/6)")
        XCTAssertGreaterThanOrEqual(passes, 4, "① 至少 4/6 格降 ≥ 50%")
    }
}
