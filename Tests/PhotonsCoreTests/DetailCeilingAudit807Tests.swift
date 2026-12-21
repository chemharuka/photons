import XCTest
import Metal
import PhotonsCore

/// 807 — F33: S3.8's guided base must be clamped to the picture's ceiling (`p.d.z`), not a literal
/// 2.0. On a flat HDR patch of I ≈ 4…8 with a 16-linear ceiling, the guide coefficients are
/// `a ≈ 0`, `b ≈ I`, so `a·I + b ≈ I`; clamping that base to 2.0 turned the residual `I − base` into
/// `I − 2` (4–6 units) and a +100 纹理 pushed a flat bright field up by that amount. Clamping to the
/// ceiling makes the residual zero again, exactly as it is for I ≤ 2.
///
/// A second test pins that a default-ceiling document whose pixels are all ≤ 2 (the old clamp
/// domain) is byte-for-byte unchanged.
final class DetailCeilingAudit807Tests: XCTestCase {

    private func makeGraph(_ image: LinearImage, identity: String = "detail-ceiling-audit-807") throws -> RenderGraph {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        return try RenderGraph(input: RenderInput(image: image, identity: identity))
    }

    private func flat(_ value: Float, width: Int, height: Int) -> LinearImage {
        var rgba = [Float16](repeating: 0, count: width * height * 4)
        let v = Float16(value)
        for i in stride(from: 0, to: rgba.count, by: 4) {
            rgba[i] = v; rgba[i + 1] = v; rgba[i + 2] = v; rgba[i + 3] = 1
        }
        return LinearImage(width: width, height: height, rgba: rgba,
                           colorSpace: "extendedLinearSRGB", decoderVersion: "synthetic-detail-807")
    }

    private func checker(width: Int = 256, height: Int = 192) -> LinearImage {
        var rgba = [Float16](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let v = Float16(0.20 + ((x / 4 + y / 4) % 2 == 0 ? 0.05 : -0.05))
                let o = (y * width + x) * 4
                rgba[o] = v; rgba[o + 1] = v; rgba[o + 2] = v; rgba[o + 3] = 1
            }
        }
        return LinearImage(width: width, height: height, rgba: rgba,
                           colorSpace: "extendedLinearSRGB", decoderVersion: "synthetic-detail-807")
    }

    private func unsharpened() -> EditModel {
        var e = EditModel.neutral
        e.sharpen = SharpenGroup(amount: 0)
        return e
    }

    private func renderLinear(_ graph: RenderGraph, _ edit: EditModel, ceiling: Double) throws -> DisplayImage {
        var display = DisplayOptions(primaries: .sRGB, bitDepth: 16, headroom: 16,
                                     highlightCeiling: ceiling)
        display.linearOutput = true
        let result = try graph.render(edit, options: RenderOptions(
            scale: 1, display: display, useCache: false, wantsPixels: true))
        if let t = result.output { graph.recycle(output: t) }
        return try XCTUnwrap(result.display)
    }

    private func renderEncoded(_ graph: RenderGraph, _ edit: EditModel,
                               ceiling: Double = HighlightCeiling.defaultLinear) throws -> DisplayImage {
        let result = try graph.render(edit, options: RenderOptions(
            scale: 1,
            display: DisplayOptions(primaries: .sRGB, bitDepth: 8, headroom: 1,
                                    highlightCeiling: ceiling),
            useCache: false, wantsPixels: true))
        if let t = result.output { graph.recycle(output: t) }
        return try XCTUnwrap(result.display)
    }

    private func meanLinear(_ img: DisplayImage, x0: Int, y0: Int, w: Int, h: Int) -> Double {
        var sum = 0.0
        var n = 0
        for y in y0..<(y0 + h) {
            for x in x0..<(x0 + w) {
                let o = (y * img.width + x) * 4
                sum += Double(img.rgba[o])
                n += 1
            }
        }
        return sum / Double(max(n, 1))
    }

    // MARK: - I > 2 under a high ceiling

    func testGuidedBaseIsClampedToPictureCeilingAboveTwo() throws {
        let w = 192, h = 128
        let ceiling = 16.0
        let patch = (x0: 32, y0: 24, w: 128, h: 80)

        for value in [4.0, 6.0, 8.0] {
            let graph = try makeGraph(flat(Float(value), width: w, height: h))
            let neutralEdit = unsharpened()
            let neutral = try renderLinear(graph, neutralEdit, ceiling: ceiling)
            let neutralMean = meanLinear(neutral, x0: patch.x0, y0: patch.y0, w: patch.w, h: patch.h)

            for sign in [100.0, -100.0] {
                var edit = neutralEdit
                edit.effects.texture = sign
                let out = try renderLinear(graph, edit, ceiling: ceiling)
                let mean = meanLinear(out, x0: patch.x0, y0: patch.y0, w: patch.w, h: patch.h)
                let delta = mean - neutralMean
                print(String(format: "DETAIL807 I=%.1f texture %+4.0f · mean %.5f → %.5f · Δ %+.5f (old residual would be %+.3f)",
                             value, sign, neutralMean, mean, delta, sign / 100 * (value - 2)))
                XCTAssertEqual(delta, 0.0, accuracy: 0.02,
                               "I=\(value) 的平坦亮区在 ceiling=16 下纹理残差应为 0（base 钳到 ceiling）")
            }
        }

        // Clarity reads the other coefficient map (`baseCla`) and multiplies by 0.8 on the host.
        let graph = try makeGraph(flat(6.0, width: w, height: h))
        let neutralEdit = unsharpened()
        let neutral = try renderLinear(graph, neutralEdit, ceiling: ceiling)
        let neutralMean = meanLinear(neutral, x0: patch.x0, y0: patch.y0, w: patch.w, h: patch.h)
        for sign in [100.0, -100.0] {
            var edit = neutralEdit
            edit.effects.clarity = sign
            let out = try renderLinear(graph, edit, ceiling: ceiling)
            let mean = meanLinear(out, x0: patch.x0, y0: patch.y0, w: patch.w, h: patch.h)
            let delta = mean - neutralMean
            print(String(format: "DETAIL807 I=6.0 clarity %+4.0f · mean %.5f → %.5f · Δ %+.5f (old residual would be %+.3f)",
                         sign, neutralMean, mean, delta, sign / 100 * 0.8 * (6.0 - 2.0)))
            XCTAssertEqual(delta, 0.0, accuracy: 0.02,
                           "清晰度的 guided base 也必须钳到 picture ceiling")
        }
    }

    // MARK: - default ceiling, I ≤ 2: unchanged

    func testDefaultCeilingBelowTwoOutputIsUnchanged() throws {
        let graph = try makeGraph(checker())
        var edit = unsharpened()
        edit.effects.texture = 100
        edit.effects.clarity = 100

        let out = try renderEncoded(graph, edit)
        let neutral = try renderEncoded(graph, unsharpened())
        let outSha = out.sha256()
        let neutralSha = neutral.sha256()

        // Recorded on the pre-807 kernel (base clamp 0…2, default ceiling 4.9246…): all pixels here
        // are ≤ 0.25, so raising the base's upper bound to the ceiling must not move a byte.
        let pre807SHA = "bc6423f7311777510ccb86700edc1b308b3a2991f7523a8f309226371e68d96e"
        print("DETAIL807 DEFAULT-CEILING ≤2 sha \(outSha) · neutral \(neutralSha)")
        XCTAssertNotEqual(outSha, neutralSha, "fixture must actually exercise 纹理/清晰度")
        XCTAssertEqual(outSha, pre807SHA,
                       "默认 ceiling 下 I≤2 的输出必须逐位不变")

        // Same bytes when the ceiling preference is raised — I≤2 is below both bounds.
        let wide = try renderEncoded(graph, edit, ceiling: 16)
        XCTAssertEqual(wide.sha256(), outSha,
                       "I≤2 的像素在 ceiling=4.92 与 ceiling=16 下必须相同")
    }
}
