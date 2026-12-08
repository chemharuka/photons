import XCTest
import AppKit
import PhotonsCore
@testable import PhotonsUI

/// 609 — 修复点大小：缩放只改屏幕大小，不改文档；第二点仍跟随缩放；卡片删掉预设滑杆。
///
/// Three user quotes, one suite:
///
///   1. 「修复点大小，第一次使用确实是按照要求随着缩放而变化，但第二次点击时，就变为固定大小了。」
///   2. 「每个修复点的大小滑杆可以保留，但删除第一个滑杆。」
///   3. 「缩放后，再次修复，之前修复点的大小会变化。」
///
/// The projection is the shipped `LoupeFraming.mapping` and the events go to the real
/// `LoupeController`/`LoupeCanvasView`, so this reads the objects the app uses.
@MainActor
final class HealSpotSizeStability609Tests: XCTestCase {

    private var workDir: URL!
    private var windows: [NSWindow] = []

    override func setUpWithError() throws {
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("photons-heal-609-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
        HealBrush607.presetIsShortEdge = false
        if let workDir { try? FileManager.default.removeItem(at: workDir) }
    }

    // MARK: - harness

    private func makeLoupe() throws -> (loupe: LoupeController, session: CatalogSession) {
        // A small frame keeps 25 % … 400 % inside `HealSpot.radiusRange` on either backing scale,
        // so the screen-size comparison is about the projection, not the clamp.
        let (session, _) = try CropUITestSupport.makeSession(in: workDir, width: 1600, height: 1000)
        let loupe = LoupeController(session: session)
        loupe.autoRenderEnabled = false
        loupe.collectsHistogram = false
        let window = TestWindows.make(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                                      styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = loupe.view
        loupe.canvasView.frame = window.contentLayoutRect
        windows.append(window)
        TestWindows.show(window)
        loupe.view.layoutSubtreeIfNeeded()
        CropUITestSupport.pump(0.05)
        return (loupe, session)
    }

    private func setZoom(_ loupe: LoupeController, _ zoom: Double) {
        loupe.setViewState(LoupeViewState(mode: .actual, zoom: zoom))
        loupe.view.layoutSubtreeIfNeeded()
        CropUITestSupport.pump(0.02)
    }

    private func centre(_ loupe: LoupeController) -> CGPoint {
        CGPoint(x: loupe.canvasView.bounds.midX, y: loupe.canvasView.bounds.midY)
    }

    private func radius(of id: String, in session: CatalogSession) throws -> Double {
        try XCTUnwrap(session.edit.healSpots.first { $0.id == id }?.radius)
    }

    private func shortEdge(_ session: CatalogSession) throws -> Double {
        try XCTUnwrap(session.healPhotoShortEdgePoints?())
    }

    // MARK: - 1. the core: zooming a placed spot must not touch its document radius

    func testZoomDoesNotResizeAPlacedSpot() throws {
        let (loupe, session) = try makeLoupe()
        session.healTool = true
        let spot = try XCTUnwrap(loupe.addHealSpot(atViewPoint: centre(loupe)))

        let initial = try radius(of: spot.id, in: session)
        let initialBits = initial.bitPattern
        let preset = session.healRadiusPoints
        let history = session.history.count

        for zoom in [0.25, 1.0, 4.0] {
            setZoom(loupe, zoom)
            let current = try radius(of: spot.id, in: session)
            XCTAssertEqual(current.bitPattern, initialBits,
                           "zoom \(zoom): 已放置点的 radius 必须逐位不变（首条原文："
                           + "「第二次点击时，就变为固定大小了」）")
            XCTAssertEqual(session.healRadiusPoints, preset, accuracy: 1e-12,
                           "zoom \(zoom): 预设的屏幕大小不随缩放变")
        }
        XCTAssertEqual(session.history.count, history, "缩放不得写历史")
        print("609 ZOOM radius=\(initial) preset=\(preset) history=\(history)")
    }

    // MARK: - 2. the second placement still follows the zoom

    func testTheSecondPlacementStillFollowsTheZoom() throws {
        let (loupe, session) = try makeLoupe()
        session.healTool = true

        setZoom(loupe, 0.25)
        let short25 = try shortEdge(session)
        let first = try XCTUnwrap(loupe.addHealSpot(atViewPoint: centre(loupe)))
        XCTAssertEqual(session.selectedHealSpotID, first.id, "第一次放置后它被选中")
        let firstRadius = try radius(of: first.id, in: session)

        setZoom(loupe, 4.0)
        let short400 = try shortEdge(session)
        let second = try XCTUnwrap(loupe.addHealSpot(atViewPoint: centre(loupe)))
        XCTAssertEqual(session.selectedHealSpotID, second.id, "第三次点击仍落在新点上")
        let secondRadius = try radius(of: second.id, in: session)

        let screen25 = firstRadius * short25
        let screen400 = secondRadius * short400
        XCTAssertEqual(screen400, screen25, accuracy: max(screen25, screen400) * 0.05,
                       "两次放置的屏幕半径必须近似相等（第二条：缩放后第二点仍按屏幕大小）")
        XCTAssertGreaterThan(short400, short25 * 2,
                             "夹具必须真的换了投影，否则本条测的还是短边比例")
        print(String(format: "609 SECOND r25=%.5f r400=%.5f screen=%.2f/%.2f pt short=%.1f/%.1f",
                     firstRadius, secondRadius, screen25, screen400, short25, short400))

        // Reverse gate — the pre-609 short-edge preset keeps the fraction, so the second point's
        // screen radius is not the same. This proves the assertion above is load-bearing.
        HealBrush607.presetIsShortEdge = true
        defer { HealBrush607.presetIsShortEdge = false }
        let (legacyLoupe, legacySession) = try makeLoupe()
        legacySession.healTool = true

        setZoom(legacyLoupe, 0.25)
        let legacyShort25 = try shortEdge(legacySession)
        let legacyFirst = try XCTUnwrap(legacyLoupe.addHealSpot(atViewPoint: centre(legacyLoupe)))
        let legacyFirstRadius = try radius(of: legacyFirst.id, in: legacySession)

        setZoom(legacyLoupe, 4.0)
        let legacyShort400 = try shortEdge(legacySession)
        let legacySecond = try XCTUnwrap(legacyLoupe.addHealSpot(atViewPoint: centre(legacyLoupe)))
        let legacySecondRadius = try radius(of: legacySecond.id, in: legacySession)

        let legacyScreen25 = legacyFirstRadius * legacyShort25
        let legacyScreen400 = legacySecondRadius * legacyShort400
        XCTAssertGreaterThan(abs(legacyScreen400 - legacyScreen25),
                             max(legacyScreen25, legacyScreen400) * 0.2,
                             "反证：旧短边预设下第二点的屏幕半径必须明显不同（本条红了才对）")
    }

    // MARK: - 3. selecting a spot is not a preset edit

    func testSelectingASpotDoesNotChangeThePreset() throws {
        let (loupe, session) = try makeLoupe()
        setZoom(loupe, 1.0)

        let spot = try XCTUnwrap(session.addHealSpot(at: NormalizedPoint(0.5, 0.5),
                                                    radius: 0.03))
        session.selectedHealSpotID = nil
        session.healRadiusPoints = 60
        session.selectedHealSpotID = spot.id

        XCTAssertEqual(session.healRadiusPoints, 60, accuracy: 1e-12,
                       "选中 spot 不得改写预设的屏幕大小")
        XCTAssertEqual(try radius(of: spot.id, in: session), 0.03, accuracy: 1e-12,
                       "选中 spot 不得改写它的 radius")

        setZoom(loupe, 4.0)
        XCTAssertEqual(session.healRadiusPoints, 60, accuracy: 1e-12,
                       "切到 400 % 后预设仍是 60 pt")
        XCTAssertEqual(try radius(of: spot.id, in: session), 0.03, accuracy: 1e-12,
                       "切到 400 % 后 radius 不变")
        print("609 SELECT preset=\(session.healRadiusPoints) radius=\(try radius(of: spot.id, in: session))")
    }

    // MARK: - 4. the card: no preset slider, the per-row slider stays in points

    func testThePresetSliderIsGoneAndTheRowSliderStays() throws {
        let source = try String(
            contentsOf: Self.repoRoot.appendingPathComponent("Sources/PhotonsUI/HealCardPanel.swift"),
            encoding: .utf8)
        XCTAssertFalse(source.contains("inspector.heal.radius"),
                       "卡片顶部的预设滑杆已删除（第二条：删除第一个滑杆）")
        XCTAssertTrue(source.contains("inspector.heal.spotRadius"),
                      "每一行 spot 自己的滑杆必须保留")
        XCTAssertTrue(source.contains("session.setHealRadius("), "行滑杆仍写这个 spot")

        // The row slider shows view points and converts them with the current projection: 60 pt at a
        // 1000 pt short edge is 0.06 in the document.
        //
        // 612 — the row writes **that spot only**. It no longer becomes the next placement's screen
        // size: a new spot is the constant 24 pt default at the current zoom, whatever A's slider
        // says. This is the rewritten 609 case (it used to assert the inheritance that caused
        // 「新建点的大小会随着调整之前的点而改变」).
        let session = CatalogSession()
        session.healPhotoShortEdgePoints = { 1000 }
        let spot = try XCTUnwrap(session.addHealSpot(at: NormalizedPoint(0.5, 0.5),
                                                    radius: 0.03))
        let points = 60.0
        let presetBefore = session.lastHealSizePoints
        session.setHealRadius(points / 1000, for: spot.id, commitSearch: false, commit: false)
        XCTAssertEqual(try radius(of: spot.id, in: session), points / 1000, accuracy: 1e-12,
                       "行滑杆写的是屏幕点，落地换成短边比例")
        XCTAssertEqual(session.lastHealSizePoints, presetBefore, accuracy: 1e-9,
                       "行滑杆只改自己那个点，不得改写下一次放置的尺寸")

        let next = try XCTUnwrap(session.addHealSpot(at: NormalizedPoint(0.2, 0.2)))
        XCTAssertEqual(next.radius * 1000, CatalogSession.defaultHealRadiusPoints, accuracy: 0.5,
                       "调整 A 之后，下一次放置仍是 24 pt 默认尺寸")
        print("609 CARD rowPoints=\(points) fraction=\(try radius(of: spot.id, in: session)) "
              + "next=\(next.radius * 1000) pt")
    }

    // MARK: - helpers

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()      // PhotonsUITests
            .deletingLastPathComponent()      // Tests
            .deletingLastPathComponent()      // repo
    }
}
