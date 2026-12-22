import XCTest
@testable import PhotonsHDRMerge

/// F121 / 815: cross-frame consensus deghosting must also suppress motion that is
/// present only in the reference frame, while n=2 / |G|<3 pixels keep legacy reference priority.
final class HDRMergeDeghostConsensus815Tests: XCTestCase {
    private let W = 520
    private let H = 390
    private let discCenter = (240.0, 195.0)
    private let discRadius = 54.0

    private func bgRGB(_ x: Double, _ y: Double) -> (Float, Float, Float) {
        let base = 0.085 + 0.018 * sin(0.09 * x + 0.11 * y) + 0.010 * sin(0.31 * x - 0.27 * y + 1.0)
        return (Float(base * 1.04), Float(base), Float(base * 0.94))
    }

    private func inStaticPatch(_ x: Double, _ y: Double) -> Bool {
        x >= 380.0 && y < 64.0
    }

    /// Three frames (input k = {1.0, 0.25, 4.0}); optionally a 0.19 grey disc only in `discInput`.
    private func makeFrames(discInput: Int?) -> [HDRMergeFrame] {
        let ks: [Float] = [1.0, 0.25, 4.0]
        var out: [HDRMergeFrame] = []
        for (i, k) in ks.enumerated() {
            var rgb = [Float](repeating: 0, count: W * H * 3)
            for y in 0..<H {
                for x in 0..<W {
                    let px = Double(x) + 0.5, py = Double(y) + 0.5
                    var c = bgRGB(px, py)
                    if inStaticPatch(px, py) {
                        c = (0.30, 0.30, 0.30)
                    }
                    if discInput == i {
                        let dx = px - discCenter.0, dy = py - discCenter.1
                        if dx * dx + dy * dy <= discRadius * discRadius {
                            c = (0.19, 0.19, 0.19)
                        }
                    }
                    let o = (y * W + x) * 3
                    rgb[o] = min(c.0 * k, 1.0)
                    rgb[o + 1] = min(c.1 * k, 1.0)
                    rgb[o + 2] = min(c.2 * k, 1.0)
                }
            }
            out.append(HDRMergeFrame(width: W, height: H, rgb: rgb))
        }
        return out
    }

    private func discErrorInR(_ res: HDRMergeResult) -> Float {
        var errs: [Float] = []
        for y in 0..<H {
            for x in 0..<W {
                let px = Double(x) + 0.5, py = Double(y) + 0.5
                let dx = px - discCenter.0, dy = py - discCenter.1
                if dx * dx + dy * dy <= discRadius * discRadius {
                    let t = bgRGB(px, py)
                    let want = max(t.0, max(t.1, t.2))
                    let p = (y * W + x) * 3
                    let got = max(res.radiance[p], max(res.radiance[p + 1], res.radiance[p + 2]))
                    errs.append(Float(abs(log2((Double(got) + 0.003) / (Double(want) + 0.003)))))
                }
            }
        }
        return testMedian(errs)
    }

    private func maskStats(_ mask: [Float]) -> (hitFrac: Float, falsePos: Float) {
        var inR = 0, inRHit = 0, outR = 0, outRHit = 0
        for y in 0..<H {
            for x in 0..<W {
                let px = Double(x) + 0.5, py = Double(y) + 0.5
                let dx = px - discCenter.0, dy = py - discCenter.1
                let inside = dx * dx + dy * dy <= discRadius * discRadius
                let m = mask[y * W + x]
                if inside {
                    inR += 1
                    if m >= 0.3 { inRHit += 1 }
                } else {
                    outR += 1
                    if m >= 0.3 { outRHit += 1 }
                }
            }
        }
        return (Float(inRHit) / Float(inR), Float(outRHit) / Float(outR))
    }

    // F121 core: motion only in the reference frame must be removed and masked.
    func testReferenceMovingDiscIsRemovedAndMasked() throws {
        let frames = makeFrames(discInput: 0) // k=1 input frame, chosen as reference
        let engine = HDRMergeEngine()
        let none = try engine.merge(frames, options: HDRMergeEngineOptions(align: false, deghost: .none))
        let high = try engine.merge(frames, options: HDRMergeEngineOptions(align: false, deghost: .high))
        XCTAssertEqual(high.referenceIndex, 0, "k=1 frame (input 0) should be the reference")

        let eNone = discErrorInR(none)
        let eHigh = discErrorInR(high)
        print("F121 reference-disc |log2 err|: none=\(eNone) high=\(eHigh)")
        XCTAssertLessThanOrEqual(eHigh, 0.06, "reference-frame moving disc must be removed (high error \(eHigh))")

        guard let mask = high.ghostMask else {
            XCTFail("high deghost should return a ghost mask")
            return
        }
        XCTAssertEqual(mask.count, W * H)
        let (hitFrac, falsePos) = maskStats(mask)
        print("F121 reference-disc mask inR>=0.3 frac=\(hitFrac) outsideR false-positive=\(falsePos)")
        XCTAssertGreaterThan(hitFrac, 0.5, "reference-frame disc must be marked in ghostMask")
        XCTAssertLessThan(falsePos, 0.02)
    }

    // Static content / consistent frames must not be falsely flagged.
    func testStaticFramesAreNotFlagged() throws {
        let frames = makeFrames(discInput: nil)
        let engine = HDRMergeEngine()
        let none = try engine.merge(frames, options: HDRMergeEngineOptions(align: false, deghost: .none))
        let high = try engine.merge(frames, options: HDRMergeEngineOptions(align: false, deghost: .high))

        guard let mask = high.ghostMask else {
            XCTFail("high deghost should return a ghost mask")
            return
        }
        let maxMask = mask.max() ?? 0
        var flagged = 0
        for v in mask where v >= 0.3 { flagged += 1 }
        let flaggedFrac = Float(flagged) / Float(W * H)
        print("F121 static mask max=\(maxMask) >=0.3 frac=\(flaggedFrac)")
        XCTAssertLessThan(maxMask, 0.3, "static frames should not produce ghost mask")
        XCTAssertLessThan(flaggedFrac, 0.01)

        var errs: [Float] = []
        for y in 0..<H {
            for x in 0..<W {
                let px = Double(x) + 0.5, py = Double(y) + 0.5
                if inStaticPatch(px, py) { continue }
                let p = (y * W + x) * 3
                let a = max(none.radiance[p], max(none.radiance[p + 1], none.radiance[p + 2]))
                let b = max(high.radiance[p], max(high.radiance[p + 1], high.radiance[p + 2]))
                errs.append(Float(abs(log2((Double(b) + 0.003) / (Double(a) + 0.003)))))
            }
        }
        let medDiff = testMedian(errs)
        print("F121 static high-vs-none |log2| median=\(medDiff)")
        XCTAssertLessThanOrEqual(medDiff, 0.01, "static merge should match .none in background")
    }

    // n=2: no majority, keep legacy reference priority (reference map has no contribution).
    func testTwoFrameKeepsLegacyReferencePriority() throws {
        // Two frames, sorted k = {1, 4}; reference is k=4 (input 1).
        let ks: [Float] = [1.0, 4.0]
        func twoFrames(discInput: Int) -> [HDRMergeFrame] {
            var out: [HDRMergeFrame] = []
            for (i, k) in ks.enumerated() {
                var rgb = [Float](repeating: 0, count: W * H * 3)
                for y in 0..<H {
                    for x in 0..<W {
                        let px = Double(x) + 0.5, py = Double(y) + 0.5
                        var c = bgRGB(px, py)
                        if discInput == i {
                            let dx = px - discCenter.0, dy = py - discCenter.1
                            if dx * dx + dy * dy <= discRadius * discRadius {
                                c = (0.19, 0.19, 0.19)
                            }
                        }
                        let o = (y * W + x) * 3
                        rgb[o] = min(c.0 * k, 1.0)
                        rgb[o + 1] = min(c.1 * k, 1.0)
                        rgb[o + 2] = min(c.2 * k, 1.0)
                    }
                }
                out.append(HDRMergeFrame(width: W, height: H, rgb: rgb))
            }
            return out
        }

        func rules(_ frames: [HDRMergeFrame]) -> (maps: [Plane], fac: Int, reference: Int) {
            let rgb = frames.map { RGBImage(width: W, height: H, flat: $0.rgb) }
            let valid = Array(repeating: [Bool](repeating: true, count: W * H), count: frames.count)
            let params = HDRDeghostParams.of(.high)!
            let res = hdrDeghostMaps(frames: rgb, valid: valid, k: ks,
                                     reference: 1, clip: 1.0, params: params, deghostEdge: 1024)
            return (res.maps, res.fac, 1)
        }

        // Moving disc in non-reference frame.
        let movingNonRef = twoFrames(discInput: 0)
        let r1 = rules(movingNonRef)
        XCTAssertTrue(r1.maps[r1.reference].data.allSatisfy { $0 == 0 },
                      "n=2 reference ghost map must remain identically zero")
        let fac = r1.fac
        let cx = Int(discCenter.0) / fac, cy = Int(discCenter.1) / fac
        let mw = r1.maps[0].w
        XCTAssertGreaterThan(r1.maps[0].data[cy * mw + cx], 0.3,
                             "n=2 non-reference moving disc should still be flagged")

        // Disc only in the reference: legacy reference priority keeps it and flags the other frame.
        let movingRef = twoFrames(discInput: 1)
        let r2 = rules(movingRef)
        XCTAssertTrue(r2.maps[r2.reference].data.allSatisfy { $0 == 0 },
                      "n=2 reference must not be flagged even when it disagrees")
        XCTAssertGreaterThan(r2.maps[0].data[cy * mw + cx], 0.3,
                             "legacy reference priority flags the non-reference observation")

        // Engine fusion on n=2 must match legacy: non-reference moving disc is flagged,
        // while a disc present only in the reference is never deghosted away.
        let engine = HDRMergeEngine()
        let movingHigh = try engine.merge(movingNonRef, options: HDRMergeEngineOptions(align: false, deghost: .high))
        XCTAssertEqual(movingHigh.referenceIndex, 1)
        guard let movingMask = movingHigh.ghostMask else {
            XCTFail("high deghost should return a ghost mask")
            return
        }
        let movingStats = maskStats(movingMask)
        print("F121 n=2 non-ref-disc mask inR=\(movingStats.hitFrac) outside=\(movingStats.falsePos)")
        XCTAssertGreaterThan(movingStats.hitFrac, 0.5)

        let refHigh = try engine.merge(movingRef, options: HDRMergeEngineOptions(align: false, deghost: .high))
        XCTAssertEqual(refHigh.referenceIndex, 1)
        XCTAssertGreaterThan(discErrorInR(refHigh), 0.2,
                             "n=2 legacy reference-priority must keep reference disc")
    }

    // 3-frame consensus map: reference map must carry the ghost, background frames must not.
    func testConsensusMaskIncludesReferenceContribution() throws {
        // Use brightness-sorted order matching Engine: k = {0.25, 1, 4}, reference = 1, disc in frame 1.
        let ks: [Float] = [0.25, 1.0, 4.0]
        var frames: [RGBImage] = []
        for (i, k) in ks.enumerated() {
            var flat = [Float](repeating: 0, count: W * H * 3)
            for y in 0..<H {
                for x in 0..<W {
                    let px = Double(x) + 0.5, py = Double(y) + 0.5
                    var c = bgRGB(px, py)
                    if i == 1 {
                        let dx = px - discCenter.0, dy = py - discCenter.1
                        if dx * dx + dy * dy <= discRadius * discRadius {
                            c = (0.19, 0.19, 0.19)
                        }
                    }
                    let o = (y * W + x) * 3
                    flat[o] = min(c.0 * k, 1.0)
                    flat[o + 1] = min(c.1 * k, 1.0)
                    flat[o + 2] = min(c.2 * k, 1.0)
                }
            }
            frames.append(RGBImage(width: W, height: H, flat: flat))
        }
        let valid = Array(repeating: [Bool](repeating: true, count: W * H), count: 3)
        let res = hdrDeghostMaps(frames: frames, valid: valid, k: ks,
                                 reference: 1, clip: 1.0,
                                 params: HDRDeghostParams.of(.high)!, deghostEdge: 1024)
        let fac = res.fac
        let cx = Int(discCenter.0) / fac, cy = Int(discCenter.1) / fac
        let w = res.maps[0].w
        let refC = res.maps[1].data[cy * w + cx]
        let other0 = res.maps[0].data[cy * w + cx]
        let other2 = res.maps[2].data[cy * w + cx]
        print("F121 consensus mask at ref-disc center: ref=\(refC) frame0=\(other0) frame2=\(other2)")
        XCTAssertGreaterThan(refC, 0.3, "consensus must flag reference-frame ghost")
        XCTAssertLessThan(other0, 0.1, "consistent background frames must not be flagged")
        XCTAssertLessThan(other2, 0.1, "consistent background frames must not be flagged")
    }
}
