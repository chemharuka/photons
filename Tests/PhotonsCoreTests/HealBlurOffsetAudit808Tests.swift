import XCTest
import Metal
import PhotonsCore

/// 808 — F58 audit: `heal_blur_sample` evaluated at `q + (dx,dy) + 0.5` although `q` is already a
/// pixel-centre coordinate. This fixture isolates the detail-gain term (`boundaryMatch = 0`, so the
/// membrane `P = 0`) on a source sinusoid whose blur is known analytically, and compares the rendered
/// linear output with the pixel-centre blur (no `+0.5`).
final class HealBlurOffsetAudit808Tests: XCTestCase {

    private static let width = 256
    private static let height = 128
    private static let shortEdge = 128.0
    private static let spotCenter = (x: 63.5, y: 63.5)     // continuous source px (texel centre)
    private static let spotRadiusPx = 16.0
    private static let offsetXPx = 72.0
    private static let sourceCenter = (x: spotCenter.x + offsetXPx, y: spotCenter.y)
    private static let sigma = 1.5
    private static let detailRadius = 5

    private func texel(_ x: Int, _ y: Int) -> Double {
        let cx = Double(x) + 0.5, cy = Double(y) + 0.5
        let dx = cx - Self.sourceCenter.x, dy = cy - Self.sourceCenter.y
        if (dx * dx + dy * dy).squareRoot() <= 22.0 {
            // High-amplitude source detail (period 8 px along x).
            return 0.45 + 0.22 * cos(2.0 * Double.pi * (cx - Self.sourceCenter.x) / 8.0)
        }
        // Low-amplitude destination background: enough detail that the gain is well-defined, far
        // below the source so `gain` clamps to 0.5.
        return 0.45 + 0.02 * cos(2.0 * Double.pi * cx / 17.0)
    }

    private func makeImage() -> LinearImage {
        var rgba = [Float16](repeating: 0, count: Self.width * Self.height * 4)
        for y in 0..<Self.height {
            for x in 0..<Self.width {
                let v = Float16(texel(x, y))
                let o = (y * Self.width + x) * 4
                rgba[o] = v; rgba[o + 1] = v; rgba[o + 2] = v; rgba[o + 3] = 1
            }
        }
        return LinearImage(width: Self.width, height: Self.height, rgba: rgba,
                           colorSpace: "extendedLinearSRGB",
                           decoderVersion: "synthetic-heal-blur-808")
    }

    private func weights() -> [(dx: Int, dy: Int, w: Double)] {
        var out: [(Int, Int, Double)] = []
        for dy in -Self.detailRadius...Self.detailRadius {
            for dx in -Self.detailRadius...Self.detailRadius {
                let w = exp(-Double(dx * dx + dy * dy) / (2.0 * Self.sigma * Self.sigma))
                out.append((dx, dy, w))
            }
        }
        return out
    }

    /// The Gaussian weighted blur of the source texture at continuous centre `q` (pixel-centre
    /// convention: texel centres are `q + (dx,dy)`). `shifted` reproduces the pre-808 `+0.5` so the
    /// expected difference is explicit.
    private func blur(atX qx: Double, y qy: Double, shifted: Bool) -> Double {
        var sum = 0.0, wsum = 0.0
        for (dx, dy, w) in weights() {
            let px = qx + Double(dx) + (shifted ? 0.5 : 0.0) - 0.5 // continuous -> texel index space
            let py = qy + Double(dy) + (shifted ? 0.5 : 0.0) - 0.5
            if shifted {
                // Bilinear at a half-texel boundary = average of the two neighbours (y is constant
                // inside the sinusoid band, so only x averages).
                let x0 = Int(floor(px)), y0 = Int(floor(py))
                let fx = px - Double(x0), fy = py - Double(y0)
                let v00 = texel(x0, y0), v10 = texel(x0 + 1, y0)
                let v01 = texel(x0, y0 + 1), v11 = texel(x0 + 1, y0 + 1)
                let v = (v00 * (1 - fx) + v10 * fx) * (1 - fy)
                      + (v01 * (1 - fx) + v11 * fx) * fy
                sum += v * w
            } else {
                let ix = Int(round(px)), iy = Int(round(py))
                sum += texel(ix, iy) * w
            }
            wsum += w
        }
        return sum / wsum
    }

    private func renderLinear(_ graph: RenderGraph, _ edit: EditModel,
                              boundaryMatch: Bool) throws -> DisplayImage {
        let options = RenderOptions(
            scale: 1,
            display: DisplayOptions(primaries: .sRGB, bitDepth: 8, headroom: 1, linearOutput: true),
            useCache: false, wantsPixels: true, healWithoutBoundaryMatch: !boundaryMatch)
        return try XCTUnwrap(graph.render(edit, options: options).display)
    }

    func testHealDetailBlurIsCentredAtPixelCentre() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        let image = makeImage()
        let graph = try RenderGraph(input: RenderInput(image: image, identity: "heal-blur-808"))

        var doc = EditModel.neutral
        doc.sharpen.amount = 0
        doc.healSpots = [HealSpot(
            id: "heal-blur-808",
            center: NormalizedPoint(Self.spotCenter.x / Double(Self.width),
                                    Self.spotCenter.y / Double(Self.height)),
            radius: Self.spotRadiusPx / Self.shortEdge,
            sourceOffset: NormalizedPoint(Self.offsetXPx / Self.shortEdge, 0),
            mode: .heal, feather: 0, opacity: 1)]

        let out = try renderLinear(graph, doc, boundaryMatch: false)

        // Gain clamps to 0.5: the source band is high detail, the destination ring low detail.
        let gain = 0.5
        var maxCorrectError = 0.0
        var maxBugError = 0.0
        var sampleCorrect = 0.0, sampleBug = 0.0, sampleRendered = 0.0
        for y in 0..<Self.height {
            for x in 0..<Self.width {
                let px = Double(x) + 0.5, py = Double(y) + 0.5
                let ddx = px - Self.spotCenter.x, ddy = py - Self.spotCenter.y
                guard (ddx * ddx + ddy * ddy).squareRoot() <= 4.0 else { continue }
                let qx = px + Self.offsetXPx, qy = py
                let s4 = texel(x + Int(Self.offsetXPx), y)
                let blurCorrect = blur(atX: qx, y: qy, shifted: false)
                let blurBug = blur(atX: qx, y: qy, shifted: true)
                let expectedCorrect = s4 + (gain - 1.0) * (s4 - blurCorrect)
                let expectedBug = s4 + (gain - 1.0) * (s4 - blurBug)
                let o = (y * Self.width + x) * 4
                let rendered = Double(out.rgba[o])
                maxCorrectError = max(maxCorrectError, abs(rendered - expectedCorrect))
                maxBugError = max(maxBugError, abs(rendered - expectedBug))
                if x == 63 && y == 63 {
                    sampleCorrect = expectedCorrect
                    sampleBug = expectedBug
                    sampleRendered = rendered
                }
            }
        }
        print(String(format: "heal-blur 808 centre: rendered %.5f · expected(pixel-centre) %.5f "
                     + "· expected(+0.5 bug) %.5f · max|Δcorrect| %.5f · max|Δbug| %.5f",
                     sampleRendered, sampleCorrect, sampleBug, maxCorrectError, maxBugError))

        XCTAssertGreaterThan(abs(sampleCorrect - sampleBug), 0.004,
                             "fixture must separate pixel-centre blur from the +0.5 shift")
        XCTAssertLessThanOrEqual(maxCorrectError, 0.003,
                                 "heal_blur_sample must be centred on the pixel-centre q (no +0.5)")
    }
}
