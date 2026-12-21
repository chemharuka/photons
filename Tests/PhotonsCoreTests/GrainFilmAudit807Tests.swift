import XCTest
import Metal
import PhotonsCore

/// 807 — film-style grain calibration and isotropic coordinates.
///
/// The shipped S3.7 kernel advertises `amount` as the grain's **standard deviation** in 0…1 units
/// (`100 → σ = 0.055`, ≈ 14 codes of an 8-bit full scale) and `roughness` as a shape control — but
/// the pre-807 arithmetic mixed the two octaves by a plain `mix` (`n = mix(c, f, r)·2−1`), so a
/// single octave had σ ≈ 0.43, roughness 0.5 dropped it to ≈ 0.31, and the rendered grain was
/// 4–6 codes rather than 14. The frame coordinates were normalized by `(frameW, frameH)`, so a
/// 3:2 frame stretched the cells by 1.5× along the short edge.
///
/// Every assertion here is measured on the shipped kernels through the shipped graph on a flat
/// 0.5-linear frame (differences against the neutral render, read through `s4_display_linear` so
/// the kernel's own linear σ is not masked by the S4 OETF).
final class GrainFilmAudit807Tests: XCTestCase {

    private static let referenceCodes = 14.025   // 0.055 × 255

    private func makeGraph(_ image: LinearImage, identity: String = "grain-audit-807") throws -> RenderGraph {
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
                           colorSpace: "extendedLinearSRGB", decoderVersion: "synthetic-grain-807")
    }

    /// `s4_display_linear`: the display-referred linear values the grain kernel writes into.
    private func renderLinear(_ graph: RenderGraph, _ edit: EditModel) throws -> DisplayImage {
        var display = DisplayOptions(primaries: .sRGB, bitDepth: 16, headroom: 16,
                                     highlightCeiling: HighlightCeiling.defaultLinear)
        display.linearOutput = true
        let result = try graph.render(edit, options: RenderOptions(
            scale: 1, display: display, useCache: false, wantsPixels: true))
        if let t = result.output { graph.recycle(output: t) }
        return try XCTUnwrap(result.display)
    }

    private func renderEncoded(_ graph: RenderGraph, _ edit: EditModel) throws -> DisplayImage {
        let result = try graph.render(edit, options: RenderOptions(
            scale: 1, display: DisplayOptions(headroom: 1), useCache: false, wantsPixels: true))
        if let t = result.output { graph.recycle(output: t) }
        return try XCTUnwrap(result.display)
    }

    /// Rectangle in the centre of a frame.
    private func centreRect(_ w: Int, _ h: Int, _ rw: Int, _ rh: Int) -> (x0: Int, y0: Int, w: Int, h: Int) {
        (x0: w / 2 - rw / 2, y0: h / 2 - rh / 2, w: min(rw, w), h: min(rh, h))
    }

    private func diff(_ grained: DisplayImage, _ neutral: DisplayImage) -> [Double] {
        var out = [Double](repeating: 0, count: grained.width * grained.height)
        for p in 0..<out.count {
            let o = p * 4
            out[p] = Double(grained.rgba[o]) - Double(neutral.rgba[o])
        }
        return out
    }

    /// σ of `grained − neutral`, in the kernel's 0…1 display-linear units, expressed as 8-bit codes
    /// (×255) over a central patch.
    private func sigmaCodes(_ grained: DisplayImage, _ neutral: DisplayImage,
                            patch: (x0: Int, y0: Int, w: Int, h: Int)) -> Double {
        var sum = 0.0, sum2 = 0.0
        var n = 0
        for y in patch.y0..<(patch.y0 + patch.h) {
            for x in patch.x0..<(patch.x0 + patch.w) {
                let o = (y * grained.width + x) * 4
                let d = (Double(grained.rgba[o]) - Double(neutral.rgba[o])) * 255
                sum += d; sum2 += d * d; n += 1
            }
        }
        let m = sum / Double(max(n, 1))
        return (max(sum2 / Double(max(n, 1)) - m * m, 0)).squareRoot()
    }

    /// Autocorrelation length in pixels along one axis: the lag where the normalised autocorrelation
    /// crosses 1/e, linearly interpolated. Measured on the interior half of the frame.
    private func correlationLength(_ field: [Double], width w: Int, height h: Int, axis: Int) -> Double {
        let x0 = w / 4, x1 = 3 * w / 4
        let y0 = h / 4, y1 = 3 * h / 4
        var variance = 0.0
        var n0 = 0
        for y in y0..<y1 {
            for x in x0..<x1 {
                let v = field[y * w + x]
                variance += v * v; n0 += 1
            }
        }
        variance /= Double(max(n0, 1))
        guard variance > 0 else { return 0 }
        let target = exp(-1.0)

        func r(_ lag: Int) -> Double {
            var sum = 0.0
            var n = 0
            if axis == 0 {
                for y in y0..<y1 {
                    for x in x0..<(x1 - lag) {
                        sum += field[y * w + x] * field[y * w + x + lag]; n += 1
                    }
                }
            } else {
                for y in y0..<(y1 - lag) {
                    for x in x0..<x1 {
                        sum += field[y * w + x] * field[(y + lag) * w + x]; n += 1
                    }
                }
            }
            return sum / Double(max(n, 1)) / variance
        }

        var prev = 1.0
        for lag in 1...48 {
            let cur = r(lag)
            if cur <= target {
                let denom = prev - cur
                return Double(lag - 1) + (denom > 1e-12 ? (prev - target) / denom : 0)
            }
            prev = cur
        }
        return 48
    }

    // MARK: - σ calibration

    func testGrainAmountIsStandardDeviationAndLinearInAmount() throws {
        let w = 600, h = 600
        let graph = try makeGraph(flat(0.5, width: w, height: h))
        let neutral = try renderLinear(graph, .neutral)
        let neutralSha = try renderEncoded(graph, .neutral).sha256()
        let patch = centreRect(w, h, 400, 400)

        var sigmas: [Double: Double] = [:]
        for amount in [0.0, 25.0, 50.0, 100.0] {
            var edit = EditModel.neutral
            edit.effects.grain = amount
            let frame = try renderLinear(graph, edit)
            sigmas[amount] = sigmaCodes(frame, neutral, patch: patch)
            if amount == 0 {
                XCTAssertEqual(try renderEncoded(graph, edit).sha256(), neutralSha,
                               "数量 0 必须逐字节等于无颗粒")
            }
        }
        print(String(format: "GRAIN807 AMOUNT 0 %.2f · 25 %.2f · 50 %.2f · 100 %.2f codes (linear×255)",
                     sigmas[0] ?? -1, sigmas[25] ?? -1, sigmas[50] ?? -1, sigmas[100] ?? -1))

        let s100 = try XCTUnwrap(sigmas[100])
        XCTAssertEqual(s100, Self.referenceCodes, accuracy: 1.0,
                       "amount 100 的标准差应为 σ=0.055（8-bit 满幅 ≈14 codes）")
        XCTAssertEqual((sigmas[50] ?? 0) / s100, 0.5, accuracy: 0.02,
                       "数量必须是线性的：50 的 σ 是 100 的一半")
        XCTAssertEqual((sigmas[25] ?? 0) / s100, 0.25, accuracy: 0.015,
                       "数量必须是线性的：25 的 σ 是 100 的四分之一")
    }

    // MARK: - roughness is shape only

    func testRoughnessDoesNotChangeGrainEnergy() throws {
        let w = 600, h = 600
        let graph = try makeGraph(flat(0.5, width: w, height: h))
        let neutral = try renderLinear(graph, .neutral)
        let patch = centreRect(w, h, 400, 400)

        var sigmas: [(r: Double, sigma: Double)] = []
        for roughness in [0.0, 25.0, 50.0, 75.0, 100.0] {
            var edit = EditModel.neutral
            edit.effects.grain = 100
            edit.effects.grainRoughness = roughness
            let frame = try renderLinear(graph, edit)
            let sigma = sigmaCodes(frame, neutral, patch: patch)
            sigmas.append((roughness, sigma))
            print(String(format: "GRAIN807 ROUGHNESS %3.0f · σ %.3f codes", roughness, sigma))
            XCTAssertEqual(sigma, Self.referenceCodes, accuracy: 1.0,
                           "roughness 只改频谱，不改能量（rougness \(Int(roughness))）")
        }
        let values = sigmas.map(\.sigma)
        let mean = values.reduce(0, +) / Double(values.count)
        let spread = ((values.max() ?? 0) - (values.min() ?? 0)) / mean
        print(String(format: "GRAIN807 ROUGHNESS spread %.2f%%", spread * 100))
        XCTAssertLessThanOrEqual(spread, 0.05,
                                 "roughness 0/25/50/75/100 的 σ 差异必须 ≤5%")
    }

    // MARK: - isotropic coordinates

    func testGrainIsIsotropicOnThreeByTwoAndSixteenByNineFrames() throws {
        for (w, h, name) in [(900, 600, "3:2"), (960, 540, "16:9")] {
            let graph = try makeGraph(flat(0.5, width: w, height: h))
            let neutral = try renderLinear(graph, .neutral)
            var edit = EditModel.neutral
            edit.effects.grain = 100
            edit.effects.grainSize = 50
            edit.effects.grainRoughness = 50
            edit.effects.grainSeed = 7
            let frame = try renderLinear(graph, edit)
            let f = diff(frame, neutral)
            let lx = correlationLength(f, width: w, height: h, axis: 0)
            let ly = correlationLength(f, width: w, height: h, axis: 1)
            let ratio = lx / ly
            print(String(format: "GRAIN807 ISOTROPY %@ %dx%d · Lx %.3f px · Ly %.3f px · ratio %.3f",
                         name, w, h, lx, ly, ratio))
            XCTAssertGreaterThan(lx, 0.05)
            XCTAssertGreaterThan(ly, 0.05)
            XCTAssertEqual(ratio, 1.0, accuracy: 0.10,
                           "\(name) 画幅上水平/垂直自相关长度必须相等（短边归一化）")
        }
    }

    // MARK: - monochrome

    func testGrainStaysMonochrome() throws {
        let graph = try makeGraph(flat(0.5, width: 300, height: 300))
        let neutral = try renderLinear(graph, .neutral)
        var edit = EditModel.neutral
        edit.effects.grain = 100
        let frame = try renderLinear(graph, edit)
        var maxChroma = 0.0
        var maxGrain = 0.0
        for p in stride(from: 0, to: 300 * 300, by: 7) {
            let o = p * 4
            let dr = Double(frame.rgba[o]) - Double(neutral.rgba[o])
            let dg = Double(frame.rgba[o + 1]) - Double(neutral.rgba[o + 1])
            let db = Double(frame.rgba[o + 2]) - Double(neutral.rgba[o + 2])
            maxChroma = max(maxChroma, max(abs(dr - dg), abs(dg - db)))
            maxGrain = max(maxGrain, abs(dr))
        }
        print(String(format: "GRAIN807 MONO max|R−G|,|G−B| %.6f · max|grain| %.4f", maxChroma, maxGrain))
        // The difference is read through the rgba16Float linear exit, where one ULP at 0.5 is 2⁻¹¹;
        // a single ULP of per-channel rounding is not chroma.
        XCTAssertLessThan(maxChroma, 0.002, "颗粒必须保持单色（三通道同量）")
        XCTAssertGreaterThan(maxGrain, 0.005, "fixture must actually carry grain")
    }
}
