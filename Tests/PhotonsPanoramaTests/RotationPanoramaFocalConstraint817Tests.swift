import XCTest
import Foundation
import CoreGraphics
import PhotonsPanorama

final class RotationPanoramaFocalConstraint817Tests: XCTestCase {

    private struct Dim {
        var yaw: Double
        var pitch: Double
        var roll: Double
        var hfov: Double
    }

    private func renderFixture(_ dims: [Dim], width: Int, height: Int,
                               world: RotationPanoramaTestSupport.World = .init(seed: 782)) throws -> [URL] {
        let dir = RotationPanoramaTestSupport.tempDirectory()
        var urls: [URL] = []
        for (i, d) in dims.enumerated() {
            let url = dir.appendingPathComponent("fc817-\(i).png")
            try RotationPanoramaTestSupport.renderSource(world: world, width: width, height: height,
                                                         yaw: d.yaw, pitch: d.pitch, roll: d.roll,
                                                         hfov: d.hfov, to: url)
            urls.append(url)
        }
        return urls
    }

    // 用例 1：所有源 focalFromEXIF == true 时，约束必须在优化中生效。
    func testEXIFFocalConstraintClampsRefinement() throws {
        let width = 560, height = 420
        let dims = [
            Dim(yaw: 0, pitch: 0, roll: 0, hfov: 60),
            Dim(yaw: 28, pitch: 6, roll: 3, hfov: 60),
            Dim(yaw: 56, pitch: -5, roll: -2, hfov: 60)
        ]
        let urls = try renderFixture(dims, width: width, height: height)
        // 渲染实际 hfov=60；把声明的焦距故意偏 15%（偏小），无约束时 k 会趋向 1.15。
        let fTrue = RotationPanoramaTestSupport.focal(width: width, hfov: 60)
        let fDeclared = fTrue / 1.15
        let declaredHFOV = RotationPanoramaGeometry.hfovDegrees(width: width, focalPixels: fDeclared)
        let sources = urls.map { url in
            RotationPanoramaSource(url: url, width: width, height: height, isRAW: false,
                                   initialHFOVDegrees: declaredHFOV, focalFromEXIF: true,
                                   focalPixels: fDeclared)
        }
        XCTAssertTrue(sources.allSatisfy { $0.focalFromEXIF })
        let grays = try urls.map {
            try RotationPanoramaTestSupport.grayRaster(url: $0, workLongSide: 800)
        }
        var options = RotationPanoramaOptions()
        options.assumedHFOVDegrees = declaredHFOV
        options.workLongSide = 800
        options.refineFocal = true
        options.projection = .spherical
        let result = try RotationPanoramaRegistration.register(sources: sources, gray: grays,
                                                              options: options,
                                                              cancellation: PanoramaCancellation(),
                                                              progress: { _ in })
        print("FOCAL817 exif constrained focalScale=\(result.focalScale) median=\(result.medianResidualPixels)")
        let lower = 1.0 / 1.05
        let upper = 1.05
        XCTAssertGreaterThanOrEqual(result.focalScale, lower, "focalScale=\(result.focalScale)")
        XCTAssertLessThanOrEqual(result.focalScale, upper, "focalScale=\(result.focalScale)")
        for (i, pose) in result.poses.enumerated() {
            print("FOCAL817 exif frame \(i) hfov=\(pose.hfovDegrees) initial=\(declaredHFOV)")
            XCTAssertLessThanOrEqual(abs(pose.hfovDegrees - declaredHFOV), declaredHFOV * 0.05,
                                     "frame \(i) hfov=\(pose.hfovDegrees) initial=\(declaredHFOV)")
        }
    }

    // 用例 2：无 EXIF（focalFromEXIF == false）路径不受 ±5% 约束误伤。
    func testNonEXIFFocalRefinementUnchanged() throws {
        let width = 560, height = 420
        let dims = [
            Dim(yaw: 0, pitch: 0, roll: 0, hfov: 60),
            Dim(yaw: 28, pitch: 6, roll: 3, hfov: 60),
            Dim(yaw: 56, pitch: -5, roll: -2, hfov: 60)
        ]
        let urls = try renderFixture(dims, width: width, height: height)
        let sources = try urls.map {
            try RotationPanoramaSource.read(url: $0, assumedHFOVDegrees: 70)
        }
        XCTAssertTrue(sources.allSatisfy { !$0.focalFromEXIF })
        let grays = try urls.map {
            try RotationPanoramaTestSupport.grayRaster(url: $0, workLongSide: 800)
        }
        var options = RotationPanoramaOptions()
        options.assumedHFOVDegrees = 70
        options.workLongSide = 800
        options.refineFocal = true
        options.projection = .spherical
        let result = try RotationPanoramaRegistration.register(sources: sources, gray: grays,
                                                              options: options,
                                                              cancellation: PanoramaCancellation(),
                                                              progress: { _ in })
        print("FOCAL817 non-exif focalScale=\(result.focalScale) median=\(result.medianResidualPixels)")
        XCTAssertGreaterThanOrEqual(result.focalScale, 1.19)
        XCTAssertLessThanOrEqual(result.focalScale, 1.24)
        for (i, pose) in result.poses.enumerated() {
            XCTAssertEqual(pose.hfovDegrees, 60.0, accuracy: 1.2,
                           "frame \(i) hfov=\(pose.hfovDegrees)")
        }
    }

    // 用例 3：refineFocal == false 逐位不变（focalScale == 1.0，logK == 0）。
    func testRefineFocalFalseLeavesLogKZero() throws {
        let width = 560, height = 420
        let dims = [
            Dim(yaw: 0, pitch: 0, roll: 0, hfov: 60),
            Dim(yaw: 28, pitch: 6, roll: 3, hfov: 60),
            Dim(yaw: 56, pitch: -5, roll: -2, hfov: 60)
        ]
        let urls = try renderFixture(dims, width: width, height: height)
        let sources = try urls.map {
            try RotationPanoramaSource.read(url: $0, assumedHFOVDegrees: 70)
        }
        let grays = try urls.map {
            try RotationPanoramaTestSupport.grayRaster(url: $0, workLongSide: 800)
        }
        var options = RotationPanoramaOptions()
        options.assumedHFOVDegrees = 70
        options.workLongSide = 800
        options.refineFocal = false
        options.projection = .spherical
        let result = try RotationPanoramaRegistration.register(sources: sources, gray: grays,
                                                              options: options,
                                                              cancellation: PanoramaCancellation(),
                                                              progress: { _ in })
        print("FOCAL817 fixed focalScale=\(result.focalScale) median=\(result.medianResidualPixels)")
        XCTAssertEqual(result.focalScale, 1.0, accuracy: 1e-12)
        for (i, pose) in result.poses.enumerated() {
            XCTAssertEqual(pose.focalPixels, sources[i].focalPixels, accuracy: 1e-6)
            XCTAssertEqual(pose.hfovDegrees, 70.0, accuracy: 1e-9,
                           "frame \(i) hfov=\(pose.hfovDegrees)")
        }
    }
}
