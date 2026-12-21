import XCTest
@testable import PhotonsHDRMerge

final class HDRMergeFitConsistency813Tests: XCTestCase {
    // Translation RANSAC: bases b-a along x are [-0.95, 0, 0.95, 0.95, 0.95, 0.95].
    // The sample anchored at 0 yields all 6 inliers (threshold 1.0). Least-squares refit
    // of those 6 moves translation to 0.3167, which drops the -0.95 point to residual
    // 1.2667 > 1.0 (5 inliers < 6). Old code kept hFit = 0.3167 with the old 6-point best.
    private func dropDataset() -> ([HDRPoint], [HDRPoint]) {
        let bases = [-0.95, 0.0, 0.95, 0.95, 0.95, 0.95]
        var a: [HDRPoint] = []
        var b: [HDRPoint] = []
        for (i, base) in bases.enumerated() {
            let p = HDRPoint(x: Double(i) * 100.0, y: Double(i % 3) * 40.0)
            a.append(p)
            b.append(HDRPoint(x: p.x + base, y: p.y))
        }
        return (a, b)
    }

    func testRansacFitStaysConsistentWhenRefinementDropsInliers() throws {
        let (a, b) = dropDataset()
        let thresh = 1.0
        let t2 = thresh * thresh
        guard let fit = hdrRansac(.translation, a, b, thresh: thresh, minInliers: 2, seed: 1) else {
            XCTFail("expected a translation fit")
            return
        }
        print("813 ransac fit inliers=\(fit.inliers) h2=\(fit.h[2]) rms=\(fit.rms)")
        XCTAssertFalse(fit.inliers.isEmpty)
        for idx in fit.inliers {
            let e2 = hdrTransferError2(fit.h, a[idx], b[idx])
            XCTAssertLessThan(e2, t2, "inlier \(idx) transfer error^2 \(e2) violates thresh^2 \(t2); h=\(fit.h) inliers=\(fit.inliers)")
        }
        XCTAssertLessThanOrEqual(fit.rms, thresh + 1e-12, "rms \(fit.rms) exceeds threshold \(thresh)")
    }

    func testFitInvariantAcrossSeedsAndModels() throws {
        var a: [HDRPoint] = []
        var b: [HDRPoint] = []
        var rng = TestRng(81317)
        // Similarity-ish motion plus a few outliers.
        for i in 0..<40 {
            let x = 10.0 + Double(i % 8) * 17.0
            let y = 12.0 + Double(i / 8) * 19.0
            let p = HDRPoint(x: x, y: y)
            a.append(p)
            let noise = Double(rng.gauss()) * 0.25
            let outlier = (i % 11 == 5)
            let ox = outlier ? 8.0 : 0.0
            let u = 1.01 * x + 0.6 * y + 2.0 + noise + ox
            let v = -0.6 * x + 1.01 * y - 3.0 + Double(rng.gauss()) * 0.25
            b.append(HDRPoint(x: u, y: v))
        }
        let thresh = 1.5
        let t2 = thresh * thresh
        for spec in [HDRMotionModel.translation, .similarity, .homography] {
            for seed in UInt64(1)...5 {
                if let fit = hdrRansac(spec, a, b, thresh: thresh, minInliers: 3, seed: seed) {
                    for idx in fit.inliers {
                        let e2 = hdrTransferError2(fit.h, a[idx], b[idx])
                        XCTAssertLessThan(e2, t2, "model \(spec) seed \(seed) inlier \(idx) e2=\(e2)")
                    }
                    XCTAssertLessThanOrEqual(fit.rms, thresh + 1e-12, "model \(spec) seed \(seed) rms=\(fit.rms)")
                }
            }
        }
    }
}
