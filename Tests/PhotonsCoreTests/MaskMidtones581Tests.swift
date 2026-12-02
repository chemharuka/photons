import XCTest
import Metal
@testable import PhotonsCore

/// 派单 581 — 蒙版有了中间调，而且蒙版的明暗链就是「调整」卡的那一条。
///
/// The independent reference below is deliberately a **second spelling** of the tone shape: it does
/// not call `S2Regions`, `band_weights` or `high_shoulder_ev`. The constants are the ones the task
/// states (−6.8/−3.6/+0.2 EV, σ 1.9, travels 1.24/0.96/0.83 EV) and the shoulder coefficient is
/// re-solved here by bisection, so a GPU render agreeing with it is not the product agreeing with
/// itself.
final class MaskMidtones581Tests: XCTestCase {

    // MARK: - fixtures

    private func makeGraph(_ image: LinearImage, identity: String) throws -> RenderGraph {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        return try RenderGraph(input: RenderInput(image: image, identity: identity))
    }

    /// A grey ramp from −8 EV to 0 EV. Below display white, so the endpoint is the encode alone and
    /// the independent reference needs no clamp discussion.
    private func greyRamp(width: Int = 128, height: Int = 64) -> LinearImage {
        var rgba = [Float16](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let L = -8.0 + 8.0 * Double(x) / Double(width - 1)
                let v = Float16(pow(2.0, L))
                let o = (y * width + x) * 4
                rgba[o] = v; rgba[o + 1] = v; rgba[o + 2] = v; rgba[o + 3] = 1
            }
        }
        return LinearImage(width: width, height: height, rgba: rgba,
                           colorSpace: "extendedLinearSRGB", decoderVersion: "synthetic-581")
    }

    /// Three grey bands: the shadow Gaussian's centre (−6.8 EV), the middle of the mid band
    /// (−1.5 EV), and a high-band sample near white (−0.5 EV).
    private func threeBandImage(width: Int = 96, height: Int = 48) -> LinearImage {
        let levels = [-6.8, -1.5, -0.5]
        var rgba = [Float16](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let band = min(levels.count - 1, x * levels.count / width)
                let v = Float16(pow(2.0, levels[band]))
                let o = (y * width + x) * 4
                rgba[o] = v; rgba[o + 1] = v; rgba[o + 2] = v; rgba[o + 3] = 1
            }
        }
        return LinearImage(width: width, height: height, rgba: rgba,
                           colorSpace: "extendedLinearSRGB", decoderVersion: "synthetic-581-bands")
    }

    /// Full-frame coverage: the radial radius is 2 short edges, so every pixel is inside r ≤ 1.
    private func fullMask(adjustments: LocalAdjustments) -> Mask {
        Mask(id: "m-581",
             components: [MaskComponent(id: "c", feather: 0,
                                        shape: .radialGradient(RadialGradientShape(
                                            center: NormalizedPoint(0.5, 0.5),
                                            radius: NormalizedPoint(2, 2))))],
             adjustments: adjustments)
    }

    private func render(_ graph: RenderGraph, _ edit: EditModel,
                        headroom: Double = 1) throws -> DisplayImage {
        try XCTUnwrap(graph.render(edit, options: RenderOptions(
            scale: 1, display: DisplayOptions(headroom: headroom), wantsPixels: true)).display)
    }

    private func sRGB(_ v: Double) -> Double {
        let x = max(v, 0)
        return (x <= 0.0031308 ? 12.92 * x : 1.055 * pow(x, 1 / 2.4) - 0.055) * 255
    }

    private func linear(_ code: Double) -> Double {
        let v = max(code, 0) / 255
        return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    private func maxChannelDiff(_ a: DisplayImage, _ b: DisplayImage) -> Double {
        var worst = 0.0
        for i in 0..<(a.width * a.height) {
            for ch in 0..<3 {
                worst = max(worst, abs(Double(a.rgba[i * 4 + ch]) - Double(b.rgba[i * 4 + ch])) * 255)
            }
        }
        return worst
    }

    // MARK: - A. one curve: 12 combinations, masked == global

    func test581AllTwelveToneCombinationsMatchTheGlobalSlider() throws {
        let image = greyRamp()
        let graph = try makeGraph(image, identity: "581-one-curve")
        var reference = EditModel.neutral
        reference.sharpen.amount = 0          // 483's S2.9 sits between S1 and S1.6

        let combinations: [(String, WritableKeyPath<LocalAdjustments, Double>,
                            WritableKeyPath<LightGroup, Double>, Double)] = [
            ("highlights", \.highlights, \.highlights, 100),
            ("highlights", \.highlights, \.highlights, 50),
            ("highlights", \.highlights, \.highlights, -50),
            ("highlights", \.highlights, \.highlights, -100),
            ("midtones", \.midtones, \.midtones, 100),
            ("midtones", \.midtones, \.midtones, 50),
            ("midtones", \.midtones, \.midtones, -50),
            ("midtones", \.midtones, \.midtones, -100),
            ("shadows", \.shadows, \.shadows, 100),
            ("shadows", \.shadows, \.shadows, 50),
            ("shadows", \.shadows, \.shadows, -50),
            ("shadows", \.shadows, \.shadows, -100),
        ]
        XCTAssertEqual(combinations.count, 12)

        for (name, localAxis, globalAxis, value) in combinations {
            var local = LocalAdjustments()
            local[keyPath: localAxis] = value
            var masked = reference
            masked.masks = [fullMask(adjustments: local)]

            var global = reference
            global.light[keyPath: globalAxis] = value

            let a = try render(graph, masked, headroom: 8)
            let b = try render(graph, global, headroom: 8)
            let diff = maxChannelDiff(a, b)
            print(String(format: "581 A · %@ %+.0f · masked vs global max |Δ| %.3f code",
                         name, value, diff))
            XCTAssertLessThanOrEqual(diff, 1.0,
                                     "\(name) \(value): a full-coverage mask must be the global slider")
        }
    }

    /// The independent check: a hand-written copy of the stated shape (not a call into `S2Regions`)
    /// predicts the masked render code by code.
    func test581IndependentCurveReferenceMatchesTheMaskedRender() throws {
        let image = greyRamp()
        let graph = try makeGraph(image, identity: "581-independent")
        var reference = EditModel.neutral
        reference.sharpen.amount = 0

        let cases: [(Double, Double, Double)] = [
            (100, 0, 0), (-100, 0, 0),
            (0, 100, 0), (0, -100, 0),
            (0, 0, 100), (0, 0, -100),
            (50, 0, 0), (0, -50, 0), (0, 0, -50),
        ]
        for (hi, mid, sh) in cases {
            var a = LocalAdjustments()
            a.highlights = hi; a.midtones = mid; a.shadows = sh
            var masked = reference
            masked.masks = [fullMask(adjustments: a)]
            let out = try render(graph, masked)

            let (ds, dm, dh) = Reference.travel(shadows: sh, midtones: mid, highlights: hi)
            let k = Reference.highSlope(highlights: hi)
            var worst = 0.0
            for x in 0..<image.width {
                let L = -8.0 + 8.0 * Double(x) / Double(image.width - 1)
                let v = pow(2.0, L)
                let delta = Reference.band(L: L, ds, dm, dh)
                    + Reference.shoulder(L: L, k: k)
                let want = sRGB(min(v * pow(2, delta), 1.0))
                let got = 255 * Double(out.rgba[((image.height / 2) * image.width + x) * 4])
                worst = max(worst, abs(want - got))
            }
            print(String(format: "581 A independent · hi %+.0f mid %+.0f sh %+.0f · worst |Δ| %.3f code",
                         hi, mid, sh, worst))
            XCTAssertLessThanOrEqual(worst, 1.0,
                                     "hi \(hi) mid \(mid) sh \(sh): the render must follow the stated shape")
        }
    }

    /// The second spelling of `tone_shape.metal` + `S2Regions` used only here.
    private enum Reference {
        static let sigma = 1.9
        static let centres = (-6.8, -3.6, 0.2)
        static let travelEV = (1.24, 0.96, 0.83)

        static func gaussian(_ L: Double, _ c: Double) -> Double {
            let z = (L - c) / sigma
            return exp(-(z * z) / 2)
        }

        static func weights(_ L: Double) -> (Double, Double, Double) {
            let bs = gaussian(L, centres.0)
            let bm = gaussian(L, centres.1)
            let bh = gaussian(L, centres.2)
            let sum = bs + bm + bh
            return (bs / sum, bm / sum, bh / sum)
        }

        /// `c` in `k = 1 + c·h`, solved so `h = −1` lands `+4 EV` on `+1 EV` with the high band in.
        static let highCoefficient: Double = {
            let w = weights(4).2
            let bandAt4 = w * (-travelEV.2)
            let width = 0.25
            let shapeAt4 = 4 - width * (1 - exp(-4 / width))
            var lo = 0.0, hi = 1.0
            for _ in 0..<80 {
                let mid = (lo + hi) / 2
                let delta = bandAt4 - mid * shapeAt4
                if delta > -3.0 { lo = mid } else { hi = mid }
            }
            return (lo + hi) / 2
        }()

        static func highSlope(highlights: Double) -> Double {
            1 + highCoefficient * min(max(highlights, -100), 100) / 100
        }

        static func band(L: Double, _ ds: Double, _ dm: Double, _ dh: Double) -> Double {
            let w = weights(L)
            return w.0 * ds + w.1 * dm + w.2 * dh
        }

        static func travel(shadows: Double, midtones: Double, highlights: Double)
            -> (Double, Double, Double) {
            (shadows / 100 * travelEV.0,
             midtones / 100 * travelEV.1,
             highlights / 100 * travelEV.2)
        }

        static func shoulder(L: Double, k: Double) -> Double {
            guard L > 0 else { return 0 }
            let w = 0.25
            return (k - 1) * (L - w * (1 - exp(-L / w)))
        }
    }

    // MARK: - B. 中间调 works, and zero is the exact identity

    func test581MidtonesMovesTheMidBandAndLeavesTheWindowsMostlyAlone() throws {
        let image = threeBandImage()
        let graph = try makeGraph(image, identity: "581-midtones")
        var reference = EditModel.neutral
        reference.sharpen.amount = 0
        let out0 = try render(graph, {
            var e = reference
            e.masks = [fullMask(adjustments: LocalAdjustments())]
            return e
        }())
        // midtones = 0 and every other tone slider at 0 ⇒ ④ is `exp2(0)`; bit-exact to no mask.
        let plain = try render(graph, reference)
        // The bytes a generation-6 build produced for this fixture (and for any all-zero mask, which
        // took the `hasSceneLinearWork == false` branch then too). Pinned, so "midtones = 0 is still
        // the old picture" is checked against a recorded render rather than only against itself.
        XCTAssertEqual(plain.sha256(),
                       "c1c18f624a9ed0a5e9dd7df12127362e5b2ab09a7db6911cebda1dcd096f3994",
                       "the reference frame moved; C's pre-581 hash is stale")
        XCTAssertEqual(out0.sha256(), plain.sha256(),
                       "midtones = 0 must leave S1.6's tone term bit-exact")

        let ys = image.height / 2
        let columns = [image.width / 6, image.width / 2, 5 * image.width / 6]   // shadow, mid, high
        func shift(_ out: DisplayImage) -> [Double] {
            columns.map { x in
                let o = (ys * image.width + x) * 4
                let before = linear(255 * Double(plain.rgba[o]))
                let after = linear(255 * Double(out.rgba[o]))
                return log2(max(after, 1e-9) / max(before, 1e-9))
            }
        }

        var up = LocalAdjustments(); up.midtones = 100
        var upEdit = reference; upEdit.masks = [fullMask(adjustments: up)]
        let upShift = shift(try render(graph, upEdit))

        var down = LocalAdjustments(); down.midtones = -100
        var downEdit = reference; downEdit.masks = [fullMask(adjustments: down)]
        let downShift = shift(try render(graph, downEdit))

        print(String(format: "581 B · midtones +100 ΔEV shadow %+.3f mid %+.3f high %+.3f",
                     upShift[0], upShift[1], upShift[2]))
        print(String(format: "581 B · midtones −100 ΔEV shadow %+.3f mid %+.3f high %+.3f",
                     downShift[0], downShift[1], downShift[2]))

        XCTAssertGreaterThan(upShift[1], 0.30, "the mid band must lift")
        XCTAssertGreaterThan(upShift[1], upShift[0] + 0.10, "more than the shadow band")
        XCTAssertGreaterThan(upShift[1], upShift[2] + 0.10, "more than the high band")
        XCTAssertLessThan(upShift[0], 0.30, "the shadow window barely moves")
        XCTAssertLessThan(upShift[2], 0.30, "the high window barely moves")

        XCTAssertLessThan(downShift[1], -0.30, "the mid band must fall")
        XCTAssertLessThan(downShift[1], downShift[0] - 0.10)
        XCTAssertLessThan(downShift[1], downShift[2] - 0.10)
    }

    // MARK: - C. old documents do not move

    func test581OldDocumentWithoutMidtonesDecodesToZeroAndReencodesIdentically() throws {
        let old = Data(#"{"amount":100,"blacks":-10,"contrast":20,"exposure":0.5,"highlights":30,"hue":15,"saturation":25,"shadows":-20,"temperature":10,"tint":-5,"whites":5}"#.utf8)
        let decoded = try JSONDecoder().decode(LocalAdjustments.self, from: old)
        XCTAssertEqual(decoded.midtones, 0, "a missing key is the default")
        XCTAssertFalse(decoded.isIdentity)
        XCTAssertTrue(decoded.hasSceneLinearWork)
        XCTAssertFalse(decoded.keyString.contains("md="),
                       "a mask that never touched 中间调 keeps its old key")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let reencoded = try encoder.encode(decoded)
        XCTAssertEqual(reencoded, old, "the old document must re-encode byte for byte")
        XCTAssertFalse(String(decoding: reencoded, as: UTF8.self).contains("midtones"))

        let clamped = try JSONDecoder().decode(
            LocalAdjustments.self, from: Data(#"{"midtones":250}"#.utf8))
        XCTAssertEqual(clamped.midtones, 100, "the field's own travel owns the clamp")
        let bad = try JSONDecoder().decode(
            LocalAdjustments.self, from: Data(#"{"midtones":"x"}"#.utf8))
        XCTAssertEqual(bad.midtones, 0, "a damaged key reads as the default (D9)")
    }

    // MARK: - D. the algorithm generation moved, and the second frame is a cache hit

    func test581LocalApplyVersionAndSecondFrameCache() throws {
        XCTAssertEqual(StageAlgorithmVersion.localApply, 7,
                       "581 changed S1.6's arithmetic for the same parameters")
        XCTAssertEqual(StageAlgorithmVersion.version(of: .localApply), 7)

        let image = greyRamp()
        let graph = try makeGraph(image, identity: "581-cache")
        var edit = EditModel.neutral
        edit.sharpen.amount = 0
        var a = LocalAdjustments(); a.midtones = 40
        edit.masks = [fullMask(adjustments: a)]

        let first = try graph.render(edit, options: RenderOptions(scale: 1, wantsPixels: true))
        XCTAssertTrue(first.trace.executed.contains(.localApply))
        let second = try graph.render(edit, options: RenderOptions(scale: 1, wantsPixels: true))
        XCTAssertTrue(second.trace.skipped.contains(.localApply))
        XCTAssertEqual(first.display?.sha256(), second.display?.sha256())
    }
}
