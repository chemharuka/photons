import XCTest
import Foundation
import CoreGraphics
@testable import PhotonsPanorama

final class RotationPanoramaPreviewResolution818Tests: XCTestCase {

    private static let world = RotationPanoramaTestSupport.World(seed: 791)
    private static let dims: [(yaw: Double, pitch: Double, roll: Double)] = [
        (0, 0, 0), (22, 0, 0), (44, 0, 0)
    ]

    private func makeFixture(name: String, width: Int = 640,
                             height: Int = 480) throws -> (dir: URL, urls: [URL]) {
        let dir = RotationPanoramaTestSupport.tempDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        var urls: [URL] = []
        for (i, d) in Self.dims.enumerated() {
            let url = dir.appendingPathComponent("\(name)-\(i).png")
            try RotationPanoramaTestSupport.renderSource(
                world: Self.world, width: width, height: height,
                yaw: d.yaw, pitch: d.pitch, roll: d.roll, hfov: 65, to: url)
            urls.append(url)
        }
        return (dir, urls)
    }

    private func makeOptions() -> RotationPanoramaOptions {
        var options = RotationPanoramaOptions()
        options.assumedHFOVDegrees = 65
        options.workLongSide = 1600
        return options
    }

    /// Independent recompute of the preview canvas using the same registration and fitCanvas.
    private func recomputedCanvas(urls: [URL], options: RotationPanoramaOptions,
                                  previewLongSide: Int,
                                  projection: RotationPanoramaProjection,
                                  outputScale: Double) throws -> RotationPanoramaCanvas {
        let sources = try urls.map {
            try RotationPanoramaSource.read(
                url: $0, focal35mmOverride: options.focal35mmOverride,
                assumedHFOVDegrees: options.assumedHFOVDegrees ?? 50)
        }
        let clamped = min(1024, max(512, previewLongSide))
        let engine = RotationPanoramaEngine()
        let context = engine.makeContext()
        var frames: [RotationPanoramaEngine.WorkingFrame] = []
        for source in sources {
            let image = try engine.decodeCIImage(source: source)
            let (w, h) = engine.workDimensions(source: source, workLongSide: clamped)
            let rgba = engine.renderRGBAF(image: image, targetWidth: w, targetHeight: h,
                                          context: context)
            frames.append(.init(width: w, height: h, rgba: rgba))
        }
        let grays = frames.map { engine.makeGrayRaster(frame: $0) }
        var regOpts = options
        regOpts.workLongSide = clamped
        let registration = try RotationPanoramaRegistration.register(
            sources: sources, gray: grays, options: regOpts,
            cancellation: PanoramaCancellation(), progress: { _ in })
        return try RotationPanoramaGeometry.fitCanvas(
            sources: sources, poses: registration.poses,
            projection: projection, outputScale: outputScale)
    }

    // 用例 1：默认无上限 —— 画布跟随预览帧像素尺度，尺寸由投影独立重算。
    func testDefaultCanvasFollowsFrameScale() throws {
        let fixture = try makeFixture(name: "res818-default")
        let options = makeOptions()
        let session = try RotationPanoramaPreviewSession(
            urls: fixture.urls, options: options, previewLongSide: 1024)
        let projection = session.defaultProjection
        let preview = try session.render(projection: projection, autoCrop: false)

        let sources = try fixture.urls.map {
            try RotationPanoramaSource.read(
                url: $0, focal35mmOverride: options.focal35mmOverride,
                assumedHFOVDegrees: options.assumedHFOVDegrees ?? 50)
        }
        let sourceLong = sources.map { max($0.width, $0.height) }.max() ?? 1
        let frameScale = min(1.0, 1024.0 / Double(sourceLong))
        let expected = try recomputedCanvas(
            urls: fixture.urls, options: options, previewLongSide: 1024,
            projection: projection, outputScale: frameScale)

        XCTAssertEqual(preview.width, expected.width,
                       "默认预览宽度应等于按 frameScale 重算的画布宽度")
        XCTAssertEqual(preview.height, expected.height,
                       "默认预览高度应等于按 frameScale 重算的画布高度")
        XCTAssertEqual(session.decodeCount, 3)
        XCTAssertEqual(session.registrationCount, 1)
        XCTAssertEqual(session.compositeBuildCount, 1)

        // 源长边 > 1024：默认参数（previewLongSide 1024、无上限）画布应跟随帧尺度，
        // 而非被固定 1024 上限截断。
        let large = try makeFixture(name: "res818-large", width: 1120, height: 840)
        let largeSession = try RotationPanoramaPreviewSession(
            urls: large.urls, options: options)
        let largeProjection = largeSession.defaultProjection
        let largePreview = try largeSession.render(projection: largeProjection, autoCrop: false)
        let largeSources = try large.urls.map {
            try RotationPanoramaSource.read(
                url: $0, focal35mmOverride: options.focal35mmOverride,
                assumedHFOVDegrees: options.assumedHFOVDegrees ?? 50)
        }
        let largeSourceLong = largeSources.map { max($0.width, $0.height) }.max() ?? 1
        let largeFrameScale = min(1.0, 1024.0 / Double(largeSourceLong))
        XCTAssertLessThan(largeFrameScale, 1.0)
        let largeExpected = try recomputedCanvas(
            urls: large.urls, options: options, previewLongSide: 1024,
            projection: largeProjection, outputScale: largeFrameScale)
        XCTAssertEqual(largePreview.width, largeExpected.width,
                       "默认预览宽度应跟随帧尺度，不被固定 1024 上限截断")
        XCTAssertEqual(largePreview.height, largeExpected.height,
                       "默认预览高度应跟随帧尺度，不被固定 1024 上限截断")
        XCTAssertGreaterThan(max(largePreview.width, largePreview.height), 1024,
                             "源长边 > 1024 时默认预览画布长边应超过 1024")
    }

    // 用例 2：显式 previewMaxLongSide 仍走旧的上限语义。
    func testExplicitPreviewMaxLongSideStillCapsCanvas() throws {
        let fixture = try makeFixture(name: "res818-explicit")
        let options = makeOptions()
        let session = try RotationPanoramaPreviewSession(
            urls: fixture.urls, options: options,
            previewLongSide: 640, previewMaxLongSide: 512)
        let projection = session.defaultProjection
        let preview = try session.render(projection: projection, autoCrop: false)
        XCTAssertLessThanOrEqual(max(preview.width, preview.height), 512,
                                 "显式上限 512 时预览长边应 ≤ 512")
        XCTAssertEqual(preview.width, max(1, preview.width))
        XCTAssertEqual(preview.height, max(1, preview.height))

        let full = try recomputedCanvas(
            urls: fixture.urls, options: options, previewLongSide: 640,
            projection: projection, outputScale: 1.0)
        let scale = min(1.0, 512.0 / Double(max(full.width, full.height)))
        let expected = try recomputedCanvas(
            urls: fixture.urls, options: options, previewLongSide: 640,
            projection: projection, outputScale: scale)
        XCTAssertEqual(preview.width, expected.width)
        XCTAssertEqual(preview.height, expected.height)
    }
}
