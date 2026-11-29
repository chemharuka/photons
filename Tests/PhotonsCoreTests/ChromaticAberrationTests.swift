import XCTest
@testable import PhotonsCore
import CryptoKit
import Metal

/// 029 — lateral chromatic aberration, engine side (paths A/B/C of §4.2).
///
/// What this file pins, in the order the task states them:
///
///   · the uniform block the Swift side writes is the one the `.metal` side reads
///     (10 × float4 + float4x4 = 224; 097 added the per-plane lens matrix, 183 the keystone rows);
///   · α = 0 is byte-identical to the pre-029 graph — the hashes below were recorded **before** the
///     CA code existed, so they are evidence, not a self-fulfilling recording;
///   · the pure-CA path is the identity copy with red and blue resampled: green's channel hash is
///     unchanged, pixel for pixel, and the centre of the frame is untouched;
///   · a red/blue edge moves by exactly α · radius, measured sub-pixel;
///   · the general path (CA on top of a crop) keeps green too — it samples the *same* `px` the CA-off
///     frame samples;
///   · the key only grows when α ≠ 0, and a change of α misses S0 and everything below it.
///
/// Millisecond numbers are printed on every run and asserted only under `PHOTONS_BENCH=1`, the same
/// rule the other frame-budget tests follow.
final class ChromaticAberrationTests: XCTestCase {

    // MARK: - fixtures

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)          // Tests/PhotonsCoreTests/ChromaticAberrationTests.swift
            .deletingLastPathComponent()         // Tests/PhotonsCoreTests
            .deletingLastPathComponent()         // Tests
            .deletingLastPathComponent()         // repo root
    }

    private var benchmarks: Bool { ProcessInfo.processInfo.environment["PHOTONS_BENCH"] == "1" }

    /// The CA-off frame **as of 075** (the Rec.2020 working space). Re-recorded from
    /// `9adb0403…/0a1d9cbf…` (the pre-029 recording, which also served as the pre-075 one) because the
    /// graph's output legitimately changed: S0 now converts the decoded sRGB into Rec.2020 and S4
    /// converts it back, so every display code can move by one. What these numbers still guard is what
    /// they always guarded — a CA document that has both sliders at zero must produce *this* frame,
    /// not a frame that depends on the CA code existing.
    private enum Pristine {
        static let ramp2731 = "cd1229e28b83574191674bbc98635a1123a5573148570f8a6a9d6da8ce23dcb1"
        static let ramp2731Green = "e2d96d23eb0c66ca51bfd1d28f3d696324180fe1302a77a1f238ce1065237f6c"
        static let ramp1201 = "88ea6900dcaa4eb14dec9766941273b1d57600ed2cc9b8092298272cf50587e0"
        static let ramp1201Green = "d559909df43e1e1fe8763f4d0c9ee772dcbecddc97ee6a095d89153bf4aa79d1"
    }

    /// A smooth, non-repeating gradient. A radial rescale changes red and blue everywhere on it, so
    /// "only R/B moved" is a meaningful statement rather than an artefact of a flat region.
    private func rampImage(width: Int, height: Int) -> LinearImage {
        var rgba = [Float16](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let o = (y * width + x) * 4
                let v = Float(0.08 + 0.60 * Double(x) / Double(max(width - 1, 1)))
                rgba[o] = Float16(v)
                rgba[o + 1] = Float16(v * 0.94)
                rgba[o + 2] = Float16(v * 0.87)
                rgba[o + 3] = 1
            }
        }
        return LinearImage(width: width, height: height, rgba: rgba,
                           colorSpace: "extendedLinearSRGB", decoderVersion: "synthetic")
    }

    private func flatImage(_ value: Float, width: Int, height: Int) -> LinearImage {
        var rgba = [Float16](repeating: Float16(value), count: width * height * 4)
        for i in stride(from: 3, to: rgba.count, by: 4) { rgba[i] = 1 }
        return LinearImage(width: width, height: height, rgba: rgba,
                           colorSpace: "extendedLinearSRGB", decoderVersion: "synthetic")
    }

    private func graph(_ image: LinearImage) throws -> RenderGraph {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        return try RenderGraph(input: RenderInput(image: image, identity: "ca-\(image.width)x\(image.height)"))
    }

    private func render(_ graph: RenderGraph, _ edit: EditModel) throws -> DisplayImage {
        let result = try graph.render(edit, options: RenderOptions(scale: 1, useCache: false,
                                                                  wantsPixels: true))
        return try XCTUnwrap(result.display)
    }

    /// 566-A §26 — CA now runs on the **working-primaries** buffer (the source pass converted the
    /// decoder's sRGB before S0). This helper stops before S1, i.e. it returns S0's output in
    /// Rec.2020 with no display matrix and no OETF, which is where the CA displacement lives.
    private func renderWorking(_ graph: RenderGraph, _ edit: EditModel) throws -> DisplayImage {
        let result = try graph.render(edit, options: RenderOptions(
            scale: 1, useCache: false, wantsPixels: true, stopBefore: .sceneLinear))
        return try XCTUnwrap(result.display)
    }

    private func ca(_ red: Double, _ blue: Double) -> EditModel {
        var edit = caBase
        edit.optics.caRed = red
        edit.optics.caBlue = blue
        return edit
    }

    /// **420 — the CA-only document these pins are records of.**
    ///
    /// 314 (`44d56f3`) gave `SharpenGroup` a resting 50 / 2.0, so `EditModel.neutral` now renders
    /// through S3.10 and its frame is legitimately *not* the pre-029 one. Every pixel baseline in this
    /// file was recorded before that stage existed, and the sharpen pass resamples a synthetic ramp,
    /// so it moved the frame **and** the measured alpha (0.001274 / -0.000816 instead of 0.0013 /
    /// -0.0009 — 2 % low, which is the `testOffsetIsAlphaTimesRadius` red).
    ///
    /// Stating the sharpening away restores the pinned bytes exactly (measured: `cd1229e2...` /
    /// `88ea6900...` for the whole frame, alpha back to 0.001298 / -0.000903). The alternative —
    /// re-recording the hashes against a sharpened frame — would make these gates measure 314's
    /// default instead of 029's S0 identity, which is what they exist to guard.
    private var caBase: EditModel {
        var v = EditModel.neutral
        v.sharpen = SharpenGroup(amount: 0)
        return v
    }

    // MARK: - the two sides of the uniform

    /// The Swift mirror and the `.metal` struct must be the same bytes. A mismatch does not throw —
    /// it reads the wrong uniform — so the number is asserted on both sides, and the `.metal` file is
    /// parsed rather than trusted.
    func testS0ParamsIsSevenFloat4OnBothSides() throws {
        XCTAssertEqual(MemoryLayout<S0Params>.stride, 224,
                       "S0Params must be 10 × float4 + float4x4 (097 lens + 183 keystone)")
        XCTAssertEqual(MemoryLayout<S0Params>.size, 224)
        XCTAssertEqual(MemoryLayout<S0Params>.alignment, 16)
        XCTAssertEqual(MemoryLayout<S0Params>.stride / MemoryLayout<SIMD4<Float>>.stride, 14)
        // Field offsets, in the order the `.metal` struct declares them: `g` (the CA ratios) last.
        XCTAssertEqual(MemoryLayout<S0Params>.offset(of: \.a), 0)
        XCTAssertEqual(MemoryLayout<S0Params>.offset(of: \.b), 16)
        XCTAssertEqual(MemoryLayout<S0Params>.offset(of: \.c), 32)
        XCTAssertEqual(MemoryLayout<S0Params>.offset(of: \.d), 48)
        XCTAssertEqual(MemoryLayout<S0Params>.offset(of: \.e), 64)
        XCTAssertEqual(MemoryLayout<S0Params>.offset(of: \.f), 80)
        XCTAssertEqual(MemoryLayout<S0Params>.offset(of: \.g), 96)
        XCTAssertEqual(MemoryLayout<S0Params>.offset(of: \.lens), 112)
        // 183: the keystone's three rows, after the lens matrix.
        XCTAssertEqual(MemoryLayout<S0Params>.offset(of: \.h0), 176)
        XCTAssertEqual(MemoryLayout<S0Params>.offset(of: \.h1), 192)
        XCTAssertEqual(MemoryLayout<S0Params>.offset(of: \.h2), 208)

        let url = Self.repoRoot.appendingPathComponent("Sources/PhotonsCore/Kernels/s0_geometry.metal")
        let source = try String(contentsOf: url, encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "struct S0Params {"))
        let end = try XCTUnwrap(source.range(of: "};", range: start.upperBound..<source.endIndex))
        let block = String(source[start.lowerBound..<end.lowerBound])
        XCTAssertEqual(block.components(separatedBy: "float4").count - 1, 11,
                       "the kernel struct must declare 10 float4 fields and one float4x4:\n\(block)")
        XCTAssertTrue(block.contains("float4 g;"), "the CA field is missing from the kernel")
        XCTAssertTrue(block.contains("float4x4 lens;"), "the 097 lens field is missing from the kernel")
        XCTAssertTrue(block.contains("pureCA"), "e.z must be documented as pureCA in the kernel")
        XCTAssertTrue(source.contains("224"), "the kernel must state the shared stride (224 = 10×16 + 64)")
    }

    // MARK: - α = 0 changes nothing

    /// Path A: with both sliders at zero the frame is the pre-029 frame, byte for byte, and the
    /// geometry key is the pre-029 key.
    func testZeroCALeavesPixelsAndKeysByteExact() throws {
        let sizes = [(2731, 1501, Pristine.ramp2731, Pristine.ramp2731Green),
                     (1201, 1201, Pristine.ramp1201, Pristine.ramp1201Green)]
        for (w, h, allHash, expectedGreen) in sizes {
            let g = try graph(rampImage(width: w, height: h))
            let px = try render(g, caBase)
            XCTAssertEqual(px.sha256(), allHash, "\(w)x\(h): a CA-off document moved")
            XCTAssertEqual(greenHash(px), expectedGreen, "\(w)x\(h): green moved")
        }

        // The key: the pre-029 material, comma for comma, then the two conditional tokens.
        //
        // `pv=2` since 派单 030 (the curve moved to S1.7 and changed the meaning of a document's
        // pixels, so the process version bumped). Nothing about this material's *shape* changed —
        // the version is the only token that moved.
        let neutral = caBase
        // P1f: `params` is the material without the algorithm token (the pre-029/pre-P1f text — where
        // "only non-zero is appended" is a claim about *parameters*), `material` is the live one.
        let params = neutral.keyMaterial(.geometry, algorithmVersion: false)
        XCTAssertEqual(params, "pv=2;crop=0.00000,0.00000,1.00000,1.00000;rot=0.00000;flip=00")
        let material = neutral.keyMaterial(.geometry)
        // 420 — `alg=5`, not `alg=3`: 307 (`613c344`) bumped `StageAlgorithmVersion.geometry` 4→5 and
        // 301 (`7f8f686`) took it 3→4 before that. The *parameters* asserted around this line are
        // unchanged, which is what the test is about; only the algorithm token moved, on purpose.
        XCTAssertEqual(material, params + ";alg=5")
        XCTAssertEqual(neutral.keyMaterial(.geometry, algorithmVersion: false), params,
                       "the parameters are byte-identical to the pre-P1f material")
        XCTAssertFalse(material.contains("car="))
        XCTAssertFalse(material.contains("cab="))

        var redOnly = neutral
        redOnly.optics.caRed = 0.002
        // 084: the token is integer tenths of a slider unit, not `k()`: 0.002 = position 40 = 400.
        XCTAssertEqual(redOnly.keyMaterial(.geometry, algorithmVersion: false), params + ";car=400")
        XCTAssertEqual(redOnly.keyMaterial(.geometry), params + ";car=400;alg=5")

        var both = redOnly
        both.optics.caBlue = -0.0015
        XCTAssertEqual(both.keyMaterial(.geometry, algorithmVersion: false),
                       params + ";car=400;cab=-300")
        XCTAssertEqual(both.keyMaterial(.geometry), params + ";car=400;cab=-300;alg=5")

        // Only non-zero is appended: setting a slider back to zero is the old document again.
        var backToZero = both
        backToZero.optics = .identity
        XCTAssertEqual(backToZero.keyMaterial(.geometry), material)
        XCTAssertEqual(both.changedStages(from: neutral), [.geometry])
        XCTAssertEqual(neutral.changedStages(from: neutral), [])
    }

    /// **084's counter-proof**: on a 0.1 grid two adjacent positions are 5e-6 apart, and `k()`'s
    /// `%.5f` prints both as `0.00001`. The key must still tell them apart, or one position serves
    /// the other's cached geometry; and a document at zero must still carry no `car=` token.
    func testAdjacentTenthStepsGetDifferentGeometryKeysAndZeroAppendsNone() throws {
        var oneStep = EditModel.neutral
        oneStep.optics.caRed = OpticsGroup.alpha(fromSlider: 0.1)
        var twoSteps = EditModel.neutral
        twoSteps.optics.caRed = OpticsGroup.alpha(fromSlider: 0.2)

        // The old `k()` would have collided; the integer-tenths token does not.
        XCTAssertEqual(k(oneStep.optics.caRed), k(twoSteps.optics.caRed),
                       "前提：%.5f 分不开这两步（0.000005 / 0.000010）")
        XCTAssertNotEqual(oneStep.keyMaterial(.geometry), twoSteps.keyMaterial(.geometry))
        XCTAssertTrue(oneStep.keyMaterial(.geometry).contains(";car=1"),
                      "0.1 = 1 个十分位：\(oneStep.keyMaterial(.geometry))")
        XCTAssertTrue(twoSteps.keyMaterial(.geometry).contains(";car=2"),
                      "0.2 = 2 个十分位：\(twoSteps.keyMaterial(.geometry))")

        let neutral = EditModel.neutral.keyMaterial(.geometry)
        XCTAssertFalse(neutral.contains("car="))
        XCTAssertFalse(neutral.contains("cab="))
        var backToZero = twoSteps
        backToZero.optics = .identity
        XCTAssertEqual(backToZero.keyMaterial(.geometry), neutral)
    }

    /// An older document has no `optics` key at all; it must read as "no correction" and keep the
    /// pre-029 key, which is why `schemaVersion` is not bumped.
    func testMissingOpticsDecodesToIdentityAndRoundTrips() throws {
        let json = Data(#"{ "light": { "exposure": 0.5 } }"#.utf8)
        let model = try JSONDecoder().decode(EditModel.self, from: json)
        XCTAssertEqual(model.optics, .identity)
        XCTAssertTrue(model.optics.isIdentity)
        XCTAssertEqual(model.schemaVersion, EditModel.currentSchemaVersion)
        XCTAssertEqual(model.keyMaterial(.geometry), EditModel.neutral.keyMaterial(.geometry))

        var edited = model
        edited.optics = OpticsGroup(caRed: 0.00125, caBlue: -0.0004)
        let back = try JSONDecoder().decode(EditModel.self, from: JSONEncoder().encode(edited))
        XCTAssertEqual(back, edited)
        XCTAssertEqual(OpticsGroup.fullScale, 0.005)
        XCTAssertEqual(edited.optics.cornerPixels(halfDiagonal: 1000), 1.25, accuracy: 1e-12)
    }

    // MARK: - path B: pure CA

    /// G3 — the whole point of the fast path. Green is a texel copy, so its channel hash is the one
    /// the CA-off frame had; red and blue are the only channels that move, and the frame's centre
    /// (the optical axis, where `px − center` is 0) does not move at all.
    func testPureCAPathKeepsGreenBitExact() throws {
        let sizes = [(2731, 1501, Pristine.ramp2731Green), (1201, 1201, Pristine.ramp1201Green)]
        for (w, h, green) in sizes {
            let g = try graph(rampImage(width: w, height: h))
            let off = try g.render(caBase,
                                   options: RenderOptions(scale: 1, useCache: false, wantsPixels: true))
            let on = try g.render(ca(0.002, -0.0015),
                                  options: RenderOptions(scale: 1, useCache: false, wantsPixels: true))
            let offPx = try XCTUnwrap(off.display)
            let onPx = try XCTUnwrap(on.display)

            XCTAssertFalse(off.trace.s0PureCA, "α = 0 must stay the identity copy")
            XCTAssertTrue(on.trace.s0PureCA, "full frame + no rotation + α ≠ 0 must take the pure path")

            // Green is a **texel copy in the working space** — that is the property the fast path has,
            // and it is asserted on S0's own output by
            // `SaturatedColourTests.testTheExitMatrixRunsOnEveryS0Path` (all three exits produce the
            // Rec.2020 code). It can no longer be asserted on the *display* frame: since 075 S4 applies
            // `Rec2020 → sRGB`, whose green row is `(−0.1246, 1.1329, −0.0083)`, so a frame whose red
            // and blue move *must* move display green by `0.1246·ΔR` — the mixing is the matrix, not a
            // leak. Quantified rather than relaxed: the display green may only move by what that
            // coefficient allows, which is 13× less than the red it follows.
            let maxDG = maxChannelDelta(onPx, offPx, channel: 1)
            let maxDR = maxChannelDelta(onPx, offPx, channel: 0)
            print(String(format: "CA %dx%d: max|ΔdisplayR| %.6f · max|ΔdisplayG| %.6f "
                         + "(bound %.6f = 0.1246·ΔR + 1 ULP)", w, h, maxDR, maxDG,
                         0.1246 * maxDR + 4.9e-4))
            XCTAssertLessThanOrEqual(maxDG, 0.1246 * maxDR + 4.9e-4,
                                     "\(w)x\(h): display green moved by more than the S4 matrix can "
                                     + "explain (ΔG \(maxDG) vs ΔR \(maxDR)) — a channel leaked")
            XCTAssertEqual(greenHash(offPx), green, "\(w)x\(h): the CA-off frame is no longer the baseline")
            XCTAssertNotEqual(onPx.sha256(), offPx.sha256(), "\(w)x\(h): CA did nothing")

            // Only R and B: strip them and the frames are identical.
            XCTAssertNotEqual(redBlueHash(onPx), redBlueHash(offPx))

            // The centre pixel: zero radius, so R and B are the same sample as green's. Exactly one
            // pixel is at the axis (`srcSize * 0.5` lands on its centre for these odd sizes); its
            // neighbours are 1 px away and therefore legitimately resampled.
            let cx = w / 2, cy = h / 2
            let o = (cy * w + cx) * 4
            for c in 0..<4 {
                XCTAssertEqual(onPx.rgba[o + c], offPx.rgba[o + c],
                               "the axis pixel (\(cx),\(cy)) moved in channel \(c)")
            }

            // And the corners *did* move — a fast path that quietly did nothing would pass the
            // green assertions above. A block, not one texel: the ramp is shallow, so a single
            // corner texel can land inside one half-float step.
            XCTAssertNotEqual(blockHash(onPx, x: 0, y: 0, size: 16),
                              blockHash(offPx, x: 0, y: 0, size: 16),
                              "the top-left corner did not move")
            XCTAssertNotEqual(blockHash(onPx, x: w - 16, y: h - 16, size: 16),
                              blockHash(offPx, x: w - 16, y: h - 16, size: 16),
                              "the bottom-right corner did not move")
        }
    }

    // MARK: - G4: the displacement is α · radius

    /// A hard edge at a known radius moves by `α · r` when the channel is resampled at `r · (1 + α)`.
    ///
    /// 566-A §26 — the step is now built **in the working primaries** so the measurement is made on
    /// the exact buffer CA touches. The decoder's source is the preimage of a Rec.2020
    /// `(1, 0, 1)` step under `M_sRGB→Rec2020`; the source pass reconstructs that step, S0 samples
    /// R and B at `r·(1 + α)`, and the `stopBefore: .sceneLinear` readback exposes the sample values
    /// directly — no display OETF to invert.
    ///
    /// Measured, not interpolated across a jump: the edge is placed so that each channel has **one
    /// pixel** that straddles it, and that pixel's value *is* the source sample position
    /// (`value = s − 999`), so the implied scale `(s − axis)/(px − axis)` is `1 + α` — no half-pixel
    /// guesswork.
    func testOffsetIsAlphaTimesRadius() throws {
        let w = 1201, h = 1201, edgeX = 1000
        let axis = Double(w) * 0.5                  // 600.5 — a pixel centre, the optical axis
        let caRed = 0.0013, caBlue = -0.0009        // chosen so each channel gets a straddling pixel

        // A Rec.2020 step from 0 to (R = 1, B = 1); green stays 0 by construction, so "green is the
        // un-resampled reference" is checkable without relying on the display matrix.
        let toSource = ColorPrimaries.conversion(from: .rec2020, to: .sRGB)
        let hi = toSource.applying(to: SIMD3<Double>(1, 0, 1))
        var rgba = [Float16](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let o = (y * w + x) * 4
                if x >= edgeX {
                    rgba[o] = Float16(hi.x)
                    rgba[o + 1] = Float16(hi.y)
                    rgba[o + 2] = Float16(hi.z)
                }
                rgba[o + 3] = 1
            }
        }
        let image = LinearImage(width: w, height: h, rgba: rgba,
                                colorSpace: "extendedLinearSRGB", decoderVersion: "synthetic")
        let g = try graph(image)
        let on = try renderWorking(g, ca(caRed, caBlue))
        let off = try renderWorking(g, caBase)
        let row = h / 2

        /// The source **sample coordinate** `u` (the coordinate the kernel hands to `sample_bilinear`)
        /// that the pixel at `px` was taken from, recovered from its own working-primaries value.
        ///
        /// `sample_bilinear` computes `p = u − 0.5` and blends texels `⌊p⌋` and `⌊p⌋+1`, so for a step
        /// at texels 999/1000 the value *is* `p − 999 = u − 999.5`.
        func samplePosition(_ image: DisplayImage, channel: Int, near: Int) throws -> (u: Double, px: Double) {
            for i in (near - 3)...(near + 3) {
                let v = Double(Float(image.rgba[(row * w + i) * 4 + channel]))
                if v > 0.05 && v < 0.95 {
                    return (999.5 + v, Double(i) + 0.5)
                }
            }
            throw XCTSkip("no straddling pixel in the window for channel \(channel)")
        }

        let red = try samplePosition(on, channel: 0, near: edgeX - 2)
        let blue = try samplePosition(on, channel: 2, near: edgeX - 1)

        // u = axis + (px − axis) · (1 + α), exactly.
        let measuredRed = (red.u - axis) / (red.px - axis) - 1
        let measuredBlue = (blue.u - axis) / (blue.px - axis) - 1
        XCTAssertEqual(measuredRed, caRed, accuracy: 3e-5,
                       "red: implied α \(measuredRed) at u = \(red.u), px = \(red.px)")
        XCTAssertEqual(measuredBlue, caBlue, accuracy: 3e-5,
                       "blue: implied α \(measuredBlue) at u = \(blue.u), px = \(blue.px)")

        // G4 as the spec states it: the corner displacement is |α| · halfDiagonal (±0.5 px).
        let halfDiagonal = (axis * axis * 2).squareRoot()
        print(String(format: "CA OFFSET: implied α_R %.6f (set %.6f) at u %.3f px %.1f | "
                     + "implied α_B %.6f (set %.6f) at u %.3f px %.1f | corner %.3f px at halfDiagonal %.1f",
                     measuredRed, caRed, red.u, red.px,
                     measuredBlue, caBlue, blue.u, blue.px,
                     abs(measuredRed) * halfDiagonal, halfDiagonal))
        XCTAssertEqual(abs(measuredRed) * halfDiagonal, caRed * halfDiagonal, accuracy: 0.02,
                       "corner displacement at the half diagonal")

        // Green is the reference channel: the working step is exactly `(R = 1, G = 0, B = 1)`, so
        // green must be zero on both sides of the edge, with no resampling of its own.
        for i in (edgeX - 3)...(edgeX + 2) {
            let v = Double(Float(on.rgba[(row * w + i) * 4 + 1]))
            XCTAssertEqual(v, 0, accuracy: 1e-4, "green moved at x = \(i) (v = \(v))")
        }

        // Only R and B move: green is identical in the CA-on and CA-off working buffers, while the
        // red/blue step blocks genuinely shift (a no-op fast path would pass the green check alone).
        XCTAssertEqual(greenHash(on), greenHash(off), "CA moved green")
        // Green is exactly zero everywhere in both, so this block differs iff R or B moved.
        XCTAssertNotEqual(blockHash(on, x: edgeX - 8, y: row, size: 16),
                          blockHash(off, x: edgeX - 8, y: row, size: 16),
                          "the red/blue step did not move")
    }

    // MARK: - path C: CA on top of a crop

    /// The general path must keep green for the same reason path B does — it samples the pixel the
    /// CA-off kernel sampled — and it must still move red and blue.
    func testGeneralPathKeepsGreenAndMovesOnlyRB() throws {
        var edit = ca(0.002, -0.0015)
        edit.geometry.crop = NormalizedRect(x: 0.1, y: 0.1, width: 0.6, height: 0.5)
        var off = edit
        off.optics = .identity

        let g = try graph(rampImage(width: 1201, height: 1201))
        let offResult = try g.render(off, options: RenderOptions(scale: 1, useCache: false, wantsPixels: true))
        let onResult = try g.render(edit, options: RenderOptions(scale: 1, useCache: false, wantsPixels: true))
        let offPx = try XCTUnwrap(offResult.display)
        let onPx = try XCTUnwrap(onResult.display)

        XCTAssertFalse(onResult.trace.s0PureCA, "a cropped CA frame is the general path, not the fast one")
        XCTAssertFalse(offResult.trace.s0PureCA)
        XCTAssertTrue(offResult.trace.executed.contains(.geometry),
                      "both frames must actually run S0")
        // Same statement as path B, same reason (see `testPureCAPathKeepsGreenBitExact`): the general
        // path samples the pixel the CA-off kernel sampled, so green is a texel copy in the working
        // space — and the display's green moves only by what S4's `Rec2020 → sRGB` row implies.
        let maxDG = maxChannelDelta(onPx, offPx, channel: 1)
        let maxDR = maxChannelDelta(onPx, offPx, channel: 0)
        print(String(format: "CA general: max|ΔR| %.6f · max|ΔG| %.6f (bound %.6f)",
                     maxDR, maxDG, 0.1246 * maxDR + 4.9e-4))
        XCTAssertLessThanOrEqual(maxDG, 0.1246 * maxDR + 4.9e-4,
                                 "green on the general path moved by more than the S4 matrix explains")
        XCTAssertNotEqual(redBlueHash(onPx), redBlueHash(offPx), "red/blue did not move")
    }

    // MARK: - G7: the key chain

    /// α changes → S0 misses and the whole chain below it misses; α does not change → a full hit. S4
    /// is never cached (its texture is handed out), so a hit means "every stage except `.display`".
    func testCAChangeMissesGeometryAndEverythingBelow() throws {
        let g = try graph(rampImage(width: 401, height: 301))
        let opts = RenderOptions(scale: 1, useCache: true, wantsPixels: false)

        let first = try g.render(caBase, options: opts)
        if let t = first.output { g.recycle(output: t) }
        let again = try g.render(caBase, options: opts)
        if let t = again.output { g.recycle(output: t) }
        XCTAssertEqual(again.trace.executed, [.display], "an unchanged document must be a full hit")
        XCTAssertTrue(again.trace.skipped.contains(.geometry))

        let withCA = try g.render(ca(0.001, 0), options: opts)
        if let t = withCA.output { g.recycle(output: t) }
        XCTAssertEqual(Set(withCA.trace.executed), Set(RenderStage.allCases),
                       "a CA change must re-run the chain (S0 is where the sampling moved)")
        XCTAssertNotEqual(first.keys.geometry, withCA.keys.geometry)
        XCTAssertNotEqual(first.keys.display, withCA.keys.display)
        // The token is conditional, so a nudge to a *different* α is a different key, and α = 0 is
        // the old one again.
        XCTAssertTrue(withCA.keys.geometry != first.keys.geometry)
        var other = ca(0.001, 0)
        other.optics.caBlue = 0.0005
        let otherResult = try g.render(other, options: opts)
        if let t = otherResult.output { g.recycle(output: t) }
        XCTAssertNotEqual(otherResult.keys.geometry, withCA.keys.geometry)

        // Back to α = 0: the pre-029 key comes back (the cache slot now holds the CA frame, so this
        // re-runs — what a full hit means here is that the *key* is the old one).
        let back = try g.render(caBase, options: opts)
        if let t = back.output { g.recycle(output: t) }
        XCTAssertEqual(back.keys.geometry, first.keys.geometry)
        let backAgain = try g.render(caBase, options: opts)
        if let t = backAgain.output { g.recycle(output: t) }
        XCTAssertEqual(backAgain.trace.executed, [.display])
    }

    // MARK: - G2 / G8: the bench

    /// 4.10 Mpx, full S0→S4, cache off. The delta between the two p50s **is** S0's extra cost — every
    /// other pass does exactly the same work in both frames.
    func testCABench4Mpx() throws {
        let image = flatImage(0.3, width: 2731, height: 1501)      // 4.0965 Mpx ≈ 4.10 Mpx
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }

        func measure(_ edit: EditModel) throws -> (p50: Double, p95: Double) {
            let g = try RenderGraph(input: RenderInput(image: image, identity: "ca-bench-4mpx"))
            var times: [Double] = []
            for _ in 0..<25 {
                let r = try g.render(edit, options: RenderOptions(scale: 1, useCache: false,
                                                                  wantsPixels: false))
                if let t = r.output { g.recycle(output: t) }
                times.append(r.trace.gpuMilliseconds)
            }
            times.sort()
            return (times[times.count / 2], times[min(times.count - 1, Int(Double(times.count) * 0.95))])
        }

        let off = try measure(EditModel.neutral)
        let on = try measure(ca(0.002, -0.0015))
        let delta = on.p50 - off.p50
        print(String(format: "BENCH CA 4.10 Mpx: off p50 %.2f p95 %.2f ms | on p50 %.2f p95 %.2f ms"
                     + " | S0 increment %.2f ms (%.0f%%)",
                     off.p50, off.p95, on.p50, on.p95, delta, 100 * delta / max(off.p50, 1e-6)))

        if benchmarks {
            XCTAssertLessThan(off.p95, 16.7, "4.10 Mpx frame budget (p95)")
            XCTAssertLessThan(on.p95, 16.7, "4.10 Mpx frame budget (p95, CA on)")
            XCTAssertLessThan(delta, max(off.p50, 1.0), "S0 +CA may not double the frame")
        }
    }

    /// 60 MP (9504 × 6336) at scale 1: the export frame. Same measurement, fewer iterations — a frame
    /// here is a 480 MB texture and the point is the increment, not a distribution.
    func testCABench60MP() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        let w = 9504, h = 6336
        let image = flatImage(0.3, width: w, height: h)

        func measure(_ edit: EditModel) throws -> (p50: Double, p95: Double) {
            let g = try RenderGraph(input: RenderInput(image: image, identity: "ca-bench-60mp"))
            var times: [Double] = []
            for _ in 0..<6 {
                let r = try g.render(edit, options: RenderOptions(scale: 1, useCache: false,
                                                                  wantsPixels: false))
                if let t = r.output { g.recycle(output: t) }
                times.append(r.trace.gpuMilliseconds)
            }
            times.sort()
            return (times[times.count / 2], times.last ?? 0)
        }

        let off = try measure(EditModel.neutral)
        let on = try measure(ca(0.002, -0.0015))
        let delta = on.p50 - off.p50
        print(String(format: "BENCH CA 60 MP: off p50 %.2f p95 %.2f ms | on p50 %.2f p95 %.2f ms"
                     + " | S0 increment %.2f ms (%.0f%%)",
                     off.p50, off.p95, on.p50, on.p95, delta, 100 * delta / max(off.p50, 1e-6)))

        if benchmarks {
            XCTAssertLessThan(delta, 15.0, "S0 +CA at 60 MP must stay inside 15 ms")
            XCTAssertLessThan(on.p95 - off.p95, 30.0, "total increment at 60 MP must stay inside 30 ms")
        }
    }

    // MARK: - hashing helpers

    /// Largest |Δ| of one channel between two frames.
    private func maxChannelDelta(_ a: DisplayImage, _ b: DisplayImage, channel c: Int) -> Float {
        var m: Float = 0
        for i in stride(from: c, to: a.rgba.count, by: 4) {
            m = max(m, abs(Float(a.rgba[i]) - Float(b.rgba[i])))
        }
        return m
    }

    private func greenHash(_ image: DisplayImage) -> String {
        channelHash(image, channels: [1])
    }

    private func redBlueHash(_ image: DisplayImage) -> String {
        channelHash(image, channels: [0, 2])
    }

    /// Hash of an `size × size` block: enough texels that a sub-half-float-step change still shows.
    private func blockHash(_ image: DisplayImage, x: Int, y: Int, size: Int) -> String {
        var bytes = [UInt8]()
        for row in y..<(y + size) {
            let start = (row * image.width + x) * 4
            for i in 0..<(size * 4) {
                let bits = image.rgba[start + i].bitPattern
                bytes.append(UInt8(bits & 0xFF))
                bytes.append(UInt8(bits >> 8))
            }
        }
        return SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
    }

    private func channelHash(_ image: DisplayImage, channels: [Int]) -> String {
        var bytes = [UInt8]()
        bytes.reserveCapacity(image.rgba.count / 2)
        for i in stride(from: 0, to: image.rgba.count, by: 4) {
            for c in channels {
                let bits = image.rgba[i + c].bitPattern
                bytes.append(UInt8(bits & 0xFF))
                bytes.append(UInt8(bits >> 8))
            }
        }
        return SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
    }
}
