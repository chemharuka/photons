import XCTest
import AppKit
import PhotonsCore
@testable import PhotonsUI

/// 612 — 缩放后落新点，**已有点在 UI 上的显示尺寸变了**（点本身没变）。
///
/// The user's two sentences, in order:
///
///   1. 「缩放后重新落点，之前画的修复点大小会变化。」
///   2. 「点了一个点后，调整这个点大小。接下来要点新的点，悬停时红色圆圈大小不对，
///      点下去后才变成正确的大小。」
///
/// 610 already proved the document is right (`A1/A2/A3 = 7225 px²`). This suite is about the
/// **display**: the ring's one fraction (diameter and polygon), the row reading its own spot, and
/// the hover ring agreeing with the spot the click will create.
///
/// The projection is the shipped `LoupeFraming.mapping`, the clicks go through the real
/// `LoupeController.addHealSpot(atViewPoint:)`, and the window is a real `NSWindow`.
@MainActor
final class HealDisplayStability612Tests: XCTestCase {

    private var workDir: URL!
    private var windows: [NSWindow] = []

    override func setUpWithError() throws {
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("photons-heal-612-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
        HealBrush607.ringUsesPreset = false
        HealBrush612.hoverUsesSelectedSpot = false
        HealBrush612.remembersLastSize = false
        if let workDir { try? FileManager.default.removeItem(at: workDir) }
    }

    // MARK: - harness

    /// 1600×1000 keeps 25 % … 400 % inside `HealSpot.radiusRange`, and — deliberately — the harness
    /// does **not** install an ingested frame, so the 610 document cap is `nil` here. These cases are
    /// about the display fraction, not the 150 px cap (610 owns that).
    private func makeLoupe() throws -> (loupe: LoupeController, session: CatalogSession) {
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
        // 610's own gesture: anchor on the canvas centre, so the photograph stays under the same
        // point (a bare `setViewState` keeps `centerX/centerY` at 0, which parks the picture off to
        // one side once the window is larger than the crop).
        loupe.zoom(to: zoom, aroundView: centre(loupe))
        loupe.view.layoutSubtreeIfNeeded()
        CropUITestSupport.pump(0.05)
    }

    private func centre(_ loupe: LoupeController) -> CGPoint {
        CGPoint(x: loupe.canvasView.bounds.midX, y: loupe.canvasView.bounds.midY)
    }

    /// A point on the picture that is not the centre spot (at 25 % the picture spans roughly
    /// x ∈ 60…260, y ∈ 37…162 in a 320×200 canvas).
    private func emptyPoint(_ loupe: LoupeController) -> CGPoint {
        CGPoint(x: loupe.canvasView.bounds.width * 0.30,
                y: loupe.canvasView.bounds.height * 0.30)
    }

    private func shortEdge(_ session: CatalogSession) throws -> Double {
        try XCTUnwrap(session.healPhotoShortEdgePoints?())
    }

    private func spot(_ id: String, in session: CatalogSession) throws -> HealSpot {
        try XCTUnwrap(session.edit.healSpots.first { $0.id == id })
    }

    // MARK: - 1. placing a second spot must not resize the first on screen

    func testPlacingASecondSpotDoesNotResizeTheFirstOnScreen() throws {
        let (loupe, session) = try makeLoupe()
        session.healTool = true
        setZoom(loupe, 1.0)
        session.selectedHealSpotID = nil

        let a = try XCTUnwrap(loupe.addHealSpot(atViewPoint: centre(loupe)))
        let aBits = a.radius.bitPattern
        let aCenter = a.center

        /// The three readings the acceptance names: the document radius, the drawn ring's diameter,
        /// and the card row's pt value — all for A, read through the real objects.
        func readA(_ label: String) throws -> (radius: Double, ring: Double, row: Double) {
            session.selectedHealSpotID = a.id
            loupe.pointerMoved(to: centre(loupe))
            loupe.refreshHealRing()
            let current = try spot(a.id, in: session)
            let points = try shortEdge(session)
            let ring = try XCTUnwrap(loupe.healRingDiameter)
            let row = HealCardPanel.pointRadius(of: current, shortEdgePoints: points)
            print(String(format: "HEAL612 T1 %@ (radius=%.9f, ring=%.3f pt, row=%.3f pt)",
                         label, current.radius, ring, row))
            return (current.radius, ring, row)
        }

        let at100 = try readA("100%")
        XCTAssertEqual(at100.radius.bitPattern, aBits)

        setZoom(loupe, 0.25)
        let at25 = try readA("25%")
        XCTAssertEqual(at25.radius.bitPattern, aBits, "切缩放不得改 A.radius")
        XCTAssertEqual(at25.ring / at100.ring, 0.25, accuracy: 0.03,
                       "A 的环直径必须随缩放成比例（100% → 25% 是 1/4）")
        XCTAssertEqual(at25.row, at100.row * 0.25, accuracy: 0.5,
                       "A 的行读数也随投影换算（不是常量）")

        // Place B on empty canvas at 25 %. This is the gesture that used to resize A's display.
        let b = try XCTUnwrap(loupe.addHealSpot(atViewPoint: emptyPoint(loupe)))
        XCTAssertNotEqual(b.id, a.id)

        let afterB = try readA("after B")
        XCTAssertEqual(afterB.radius.bitPattern, aBits, "放 B 不得改 A.radius（点本身没变）")
        XCTAssertEqual(afterB.ring, at25.ring, accuracy: 0.5, "放 B 不得改 A 的环直径")
        XCTAssertEqual(afterB.row, at25.row, accuracy: 0.5, "放 B 不得改 A 的行读数")
        XCTAssertEqual(try spot(a.id, in: session).center, aCenter, "放 B 不得移动 A")
    }

    // MARK: - 2. the ring's diameter and polygon are one truth

    func testTheRingDiameterAgreesWithThePolygon() throws {
        let (loupe, session) = try makeLoupe()
        session.healTool = true

        // 610's keystone strength: a circle's image is an ellipse here, so a nominal `radius × 2`
        // and the drawn shape would be two different numbers if they were computed separately.
        let keystone = PerspectiveMap(vertical: -0.15 * 100 / 0.21, horizontal: 0)
        XCTAssertEqual(keystone.verticalStrength, 0.15, accuracy: 1e-12)
        session.applyEdit {
            $0.geometry = GeometryGroup(crop: .full,
                                        perspectiveVertical: keystone.vertical)
        }
        loupe.zoomToFit()
        CropUITestSupport.pump(0.05)

        let point = centre(loupe)
        loupe.pointerMoved(to: point)
        loupe.refreshHealRing()

        let ring = loupe.canvasView.brushRing
        let polygon = ring.ringPolygon
        XCTAssertGreaterThanOrEqual(polygon.count, 3, "keystone 下必须画的是多边形")
        let xs = polygon.map(\.x), ys = polygon.map(\.y)
        let dx = Double((xs.max() ?? 0) - (xs.min() ?? 0))
        let dy = Double((ys.max() ?? 0) - (ys.min() ?? 0))
        let diagonal = (dx * dx + dy * dy).squareRoot()
        let diameter = try XCTUnwrap(loupe.healRingDiameter)
        print(String(format: "HEAL612 T2 keystone=0.15 ringDiameter=%.4f polygonDiagonal=%.4f",
                     diameter, diagonal))
        XCTAssertEqual(diameter, diagonal, accuracy: 0.5,
                       "环直径与 polygon 包围盒对角线必须是同一条真相")
    }

    // MARK: - 3. a row reads its own spot

    func testTheRowReadsItsOwnSpot() throws {
        let (loupe, session) = try makeLoupe()
        session.healTool = true
        setZoom(loupe, 1.0)
        session.selectedHealSpotID = nil

        let a = try XCTUnwrap(loupe.addHealSpot(atViewPoint: centre(loupe)))
        let short100 = try shortEdge(session)
        session.setHealRadius(60 / short100, for: a.id, commitSearch: false, commit: false)

        setZoom(loupe, 0.25)
        _ = try XCTUnwrap(loupe.addHealSpot(atViewPoint: emptyPoint(loupe)))

        // B is selected now; A's row must still read A's own radius at the current projection.
        let currentA = try spot(a.id, in: session)
        let short25 = try shortEdge(session)
        let row = HealCardPanel.pointRadius(of: currentA, shortEdgePoints: short25)
        print(String(format: "HEAL612 T3 A.radius=%.9f short25=%.2f row=%.3f (want %.3f)",
                     currentA.radius, short25, row, currentA.radius * short25))
        XCTAssertEqual(row, currentA.radius * short25, accuracy: 0.5,
                       "A 行只读 A 自己的 radius × 当前短边点")
        XCTAssertNotEqual(row, session.healPresetRadius * short25, accuracy: 1e-9,
                          "A 行不得读 healPresetRadius（那是下一个点的尺寸）")
    }

    // MARK: - 5. the hover ring matches the spot the click will create

    func testTheHoverRingMatchesTheSpotTheClickWillCreate() throws {
        let (loupe, session) = try makeLoupe()
        session.healTool = true
        setZoom(loupe, 1.0)
        session.selectedHealSpotID = nil

        let a = try XCTUnwrap(loupe.addHealSpot(atViewPoint: centre(loupe)))
        let short100 = try shortEdge(session)
        session.setHealRadius(60 / short100, for: a.id, commitSearch: false, commit: false)
        XCTAssertEqual(try spot(a.id, in: session).radius * short100, 60, accuracy: 0.5,
                       "A 已经调到 60 pt，作为悬停差异的起点")
        // The adjustment is the deliberate change; from here on neither the hover nor the click may
        // touch A again.
        let aBits = try spot(a.id, in: session).radius.bitPattern

        setZoom(loupe, 0.25)
        let point = emptyPoint(loupe)
        loupe.pointerMoved(to: point)
        loupe.refreshHealRing()
        let hoverDiameter = try XCTUnwrap(loupe.healRingDiameter)

        let b = try XCTUnwrap(loupe.addHealSpot(atViewPoint: point))
        let landedDiameter = try XCTUnwrap(loupe.healRingDiameter)
        let currentA = try spot(a.id, in: session)
        print(String(format: "HOVER612 (spot.radius=%.9f, ringDiameter=%.4f, "
                     + "newSpot.radius=%.9f, newRingDiameter=%.4f)",
                     currentA.radius, hoverDiameter, b.radius, landedDiameter))
        XCTAssertEqual(hoverDiameter, landedDiameter, accuracy: 0.5,
                       "悬停环必须预告下一次落点的大小（不是选中点 A 的 60 pt）")
        XCTAssertEqual(currentA.radius.bitPattern, aBits, "悬停/落点都不得改 A.radius")
    }

    /// Reverse gate for §5.3⑥: restoring "a selected spot always wins" makes the hover ring show
    /// A's adjusted size while the click lands the 24 pt preview. The main assertion above would be
    /// red; here we measure the same mismatch and prove the gate is load-bearing.
    func testTheHoverRingReverseGate() throws {
        let (loupe, session) = try makeLoupe()
        session.healTool = true
        setZoom(loupe, 1.0)
        session.selectedHealSpotID = nil
        let a = try XCTUnwrap(loupe.addHealSpot(atViewPoint: centre(loupe)))
        let short100 = try shortEdge(session)
        session.setHealRadius(60 / short100, for: a.id, commitSearch: false, commit: false)

        setZoom(loupe, 0.25)
        HealBrush612.hoverUsesSelectedSpot = true
        defer { HealBrush612.hoverUsesSelectedSpot = false }

        let point = emptyPoint(loupe)
        loupe.pointerMoved(to: point)
        loupe.refreshHealRing()
        let hoverDiameter = try XCTUnwrap(loupe.healRingDiameter)
        _ = try XCTUnwrap(loupe.addHealSpot(atViewPoint: point))
        let landedDiameter = try XCTUnwrap(loupe.healRingDiameter)
        print(String(format: "GATE612 HOVER selected-spot hover=%.3f pt landed=%.3f pt "
                     + "difference=%.3f pt (main test would fail here)",
                     hoverDiameter, landedDiameter, abs(hoverDiameter - landedDiameter)))
        XCTAssertGreaterThan(abs(hoverDiameter - landedDiameter), 0.5,
                             "反向门：悬停读 selectedHealSpot 时必须与落点尺寸不同")
    }

    // MARK: - 7. a new spot only depends on the zoom level

    func testANewSpotOnlyDependsOnTheZoomLevel() throws {
        let (loupe, session) = try makeLoupe()
        session.healTool = true
        setZoom(loupe, 1.0)
        session.selectedHealSpotID = nil

        let a = try XCTUnwrap(loupe.addHealSpot(atViewPoint: centre(loupe)))
        let short100 = try shortEdge(session)
        session.setHealRadius(60 / short100, for: a.id, commitSearch: false, commit: false)
        // The adjustment above is intentional; placing B must leave this value untouched.
        let aBits = try spot(a.id, in: session).radius.bitPattern

        setZoom(loupe, 0.25)
        let short25 = try shortEdge(session)
        let b = try XCTUnwrap(loupe.addHealSpot(atViewPoint: emptyPoint(loupe)))
        let bPoints = b.radius * short25
        print(String(format: "HEAL612 T7 A.radius=%.9f B.radius=%.9f short25=%.2f B=%.3f pt",
                     try spot(a.id, in: session).radius, b.radius, short25, bPoints))
        XCTAssertEqual(bPoints, CatalogSession.defaultHealRadiusPoints, accuracy: 0.5,
                       "25 % 档的新点必须是 24 pt 默认，不是 A 调过的 60 pt")
        XCTAssertEqual(try spot(a.id, in: session).radius.bitPattern, aBits,
                       "放 B 不得改 A.radius")
    }

    /// Reverse gate for §6.3⑧: putting 609's `lastHealSizePoints` write back into `setHealRadius`
    /// makes B inherit A's 60 pt. The main assertion above would be red.
    func testANewSpotSizeReverseGate() throws {
        let (loupe, session) = try makeLoupe()
        session.healTool = true
        setZoom(loupe, 1.0)
        session.selectedHealSpotID = nil
        let a = try XCTUnwrap(loupe.addHealSpot(atViewPoint: centre(loupe)))
        let short100 = try shortEdge(session)

        HealBrush612.remembersLastSize = true
        defer { HealBrush612.remembersLastSize = false }
        session.setHealRadius(60 / short100, for: a.id, commitSearch: false, commit: false)

        setZoom(loupe, 0.25)
        let short25 = try shortEdge(session)
        let b = try XCTUnwrap(loupe.addHealSpot(atViewPoint: emptyPoint(loupe)))
        let bPoints = b.radius * short25
        print(String(format: "GATE612 NEWSPOT B=%.3f pt (main test wants %.1f pt)",
                     bPoints, CatalogSession.defaultHealRadiusPoints))
        XCTAssertGreaterThan(abs(bPoints - CatalogSession.defaultHealRadiusPoints), 0.5,
                             "反向门：setHealRadius 记 lastHealSizePoints 时 B 必须变成 60 pt")
    }
}
