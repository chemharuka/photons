import XCTest
@testable import PhotonsHDRMerge

final class HDRMergeAlignScale813Tests: XCTestCase {
    // 1512×1006 with maxEdge=300 → 300×200: sx = 300/1512 ≈ 0.198413,
    // sy = 200/1006 ≈ 0.198807. Using sx for y misplaces dy=35 by ~0.07 px
    // (and a far-edge point at 6048×4024 by ~2.08 px).
    private let fullW = 1512
    private let fullH = 1006
    private let edge = 300

    private func cornerError(_ m: [Double], _ expected: [Double], w: Int, h: Int) -> (worst: Double, yWorst: Double) {
        let corners: [(Double, Double)] = [(0, 0), (Double(w), 0), (Double(w), Double(h)), (0, Double(h))]
        var worst = 0.0
        var yWorst = 0.0
        for c in corners {
            let a = testApply3(m, c.0, c.1)
            let b = testApply3(expected, c.0, c.1)
            let dx = a.0 - b.0
            let dy = a.1 - b.1
            worst = max(worst, (dx * dx + dy * dy).squareRoot())
            yWorst = max(yWorst, abs(dy))
        }
        return (worst, yWorst)
    }

    func testWorkImageReturnsAnisotropicScales() {
        let img = RGBImage(w: fullW, h: fullH)
        let (plane, sx, sy) = hdrWorkImage(img, gain: 1, maxEdge: edge)
        XCTAssertEqual(plane.w, 300)
        XCTAssertEqual(plane.h, 200)
        XCTAssertEqual(sx, 300.0 / 1512.0, accuracy: 1e-12)
        XCTAssertEqual(sy, 200.0 / 1006.0, accuracy: 1e-12)
        XCTAssertGreaterThan(abs(sx - sy), 1e-4, "anisotropic downscale must expose both scales")
    }

    func testScaleHomographyRoundTripUsesAnisotropicAxes() {
        let sx = 300.0 / 1512.0
        let sy = 200.0 / 1006.0
        let full = [0.99, -0.02, 12.5, 0.02, 1.01, -7.25, 1e-5, -2e-5, 1.0]
        let sMat = [sx, 0, 0, 0, sy, 0, 0, 0, 1]
        let sInv = [1 / sx, 0, 0, 0, 1 / sy, 0, 0, 0, 1]
        let work = hdrMul3(hdrMul3(sMat, full), sInv)
        let back = hdrScaleHomography(work, sx: sx, sy: sy)
        for i in 0..<9 {
            XCTAssertEqual(back[i], full[i], accuracy: 1e-9, "entry \(i)")
        }
        let p = hdrApplyH(back, Double(fullW), Double(fullH))
        let q = hdrApplyH(full, Double(fullW), Double(fullH))
        XCTAssertLessThanOrEqual(abs(p.y - q.y), 0.05)
        XCTAssertLessThanOrEqual(abs(p.x - q.x), 0.05)
    }

    // Red on old code: old code scales both axes by sx and misplaces y (0.083 px before fix).
    func testEngineAlignsNonIntegerScaledSize() throws {
        let scene = SynthScene(seed: 3)
        let dx = 13.0, dy = 35.0
        let fDark = testFrameCount(w: fullW, h: fullH, k: 0.25, clip: 12.0,
                                   inverse: { q0, q1 in (q0 - dx, q1 - dy) }, scene: scene)
        let fMid = testFrameCount(w: fullW, h: fullH, k: 1.0, clip: 12.0, scene: scene)
        let engine = HDRMergeEngine()
        let r = try engine.merge([fDark, fMid],
                                 options: HDRMergeEngineOptions(align: true, maxFeatureEdge: edge))
        XCTAssertEqual(r.referenceIndex, 1)
        let a = r.alignments[0]
        let allowed: Set<String> = ["translation", "similarity", "homography"]
        XCTAssertTrue(allowed.contains(a.model), "model \(a.model) inliers=\(a.inliers) matches=\(a.matchCount)")
        let expected = [1.0, 0, dx, 0, 1, dy, 0, 0, 1]
        let err = cornerError(a.matrix, expected, w: fullW, h: fullH)
        print("813 scale align model=\(a.model) inliers=\(a.inliers) matches=\(a.matchCount) rms=\(a.rmsPixels) corner=\(err.worst) y=\(err.yWorst)")
        XCTAssertLessThanOrEqual(err.yWorst, 0.05, "y corner error \(err.yWorst) matrix=\(a.matrix)")
        XCTAssertLessThanOrEqual(err.worst, 0.05, "corner error \(err.worst) matrix=\(a.matrix)")
        XCTAssertTrue(a.rmsPixels.isFinite)
        XCTAssertGreaterThanOrEqual(a.rmsPixels, 0)
        XCTAssertLessThanOrEqual(a.rmsPixels, 12.0, "full-res rms should be bounded by work threshold / sy")
    }
}
