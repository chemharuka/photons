import XCTest
import AppKit
import PhotonsCore
@testable import PhotonsUI

/// 592 — a pan tick must not throw the whole frame away.
///
/// 583 made the canvas equal to the camera: a frame rendered for another camera may not reach the
/// layer. That is right for a different stop or a different document, but a **pan** changes only the
/// centre. A texture is a canvas-sized picture with its own centre already baked in, and the present
/// lays it out from the frame's own state, so a frame that lost the race with a drag draws the
/// picture one tick behind — not another zoom level's crop.
///
/// These tests drive the shipped `panImage(byPoints:)` / `magnify(by:)` entries with a real renderer,
/// a real RAW file and a real window, and read what actually reached the layer from
/// `framePresentLog`. The camera the 583 tests rely on is also re-checked here: a stale **zoom** frame
/// still never becomes a present.
@MainActor
final class PanStaleCamera592Tests: XCTestCase {

    /// The real pan in 592 was measured on a 2117×1636 px canvas; a 640×400 one renders in under a
    /// 2 ms tick on a fast machine, so every frame would land *before* the next pan and the stale path
    /// would never be exercised (measured: sometimes 0 of 24). The window is offscreen (the harness
    /// parks it), so its size is free: 700×500 pt at 2× keeps a frame just above one tick — the user's
    /// situation — while still presenting well over half of the 24 ticks.
    private static let deadline: TimeInterval = 60
    private var windows: [NSWindow] = []

    override func tearDown() {
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
        super.tearDown()
    }

    // MARK: - harness (the shape `MaskZoomCameraGate583Tests` uses)

    private func rawFixture() throws -> URL {
        let candidates = [
            ProcessInfo.processInfo.environment["PHOTONS_TEST_RAW"],
            NSString(string: "~/Desktop/test/L1030433.dng").expandingTildeInPath,
        ].compactMap { $0 }
        for c in candidates where FileManager.default.isReadableFile(atPath: c) {
            return URL(fileURLWithPath: c)
        }
        throw XCTSkip("no RAW fixture; set PHOTONS_TEST_RAW")
    }

    private func pump(_ seconds: TimeInterval = 0.002) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @discardableResult
    private func waitFor(_ timeout: TimeInterval = deadline, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return true }
            pump(0.005)
        }
        return condition()
    }

    private func makeController() -> LoupeController {
        let controller = LoupeController(session: CatalogSession())
        controller.autoRenderEnabled = false
        controller.collectsHistogram = false
        controller.reducesMotion = false
        let window = TestWindows.make(contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = controller.view
        controller.canvasView.frame = window.contentLayoutRect
        windows.append(window)
        TestWindows.show(window)
        controller.view.layoutSubtreeIfNeeded()
        pump(0.05)
        return controller
    }

    private func start(_ controller: LoupeController, url: URL, identity: String,
                       edit: EditModel) {
        // The viewport is the canvas the present will draw into, whatever backing scale this machine
        // reports — the same equality the shipped `jobViewport()` uses.
        controller.frameSource = LoupeController.FrameSource(url: url, identity: identity,
                                                             viewport: controller.viewportPixels,
                                                             state: .fit, edit: edit)
        controller.autoRenderEnabled = true
        controller.scheduleRender()
        XCTAssertTrue(waitFor { controller.lastFrame != nil },
                      "no first frame (last error: \(controller.lastPresentError ?? "—"))")
    }

    /// 1:1 and then wait until the bridge, the held frame and the presented camera have all settled.
    private func enterActualSize(_ controller: LoupeController) {
        controller.zoomToActualSize()
        XCTAssertTrue(waitFor { settled(controller) && controller.viewState.isActualSize },
                      "592: 1:1 never settled "
                      + "(bridge \(controller.zoomBridge != nil), "
                      + "pending \(controller.pendingFrame != nil), "
                      + "state \(String(describing: controller.lastPresentedState)), "
                      + "view \(controller.viewState))")
    }

    private func settled(_ controller: LoupeController) -> Bool {
        controller.zoomBridge == nil
            && controller.pendingFrame == nil
            && !controller.viewInFlight
            && !controller.viewPending
            && controller.lastPresentedState == controller.viewState
    }

    /// Eight pinch events ≤ 8 ms apart, through the shipped camera door — the 583 gesture.
    private func continuousMagnify(_ controller: LoupeController) {
        for _ in 0..<8 {
            controller.magnify(by: 1.6, at: CGPoint(x: 160, y: 100))
            pump(0.002)
        }
    }

    // MARK: - ① a pan presents while the hand is moving

    func testAPanPresentsWhileTheHandIsMoving() throws {
        let url = try rawFixture()
        let controller = makeController()
        start(controller, url: url, identity: "592-pan-live", edit: .neutral)
        enterActualSize(controller)

        let logStart = controller.framePresentLog.count
        let dropsStart = controller.staleFrameDrops
        for _ in 0..<24 {
            controller.panImage(byPoints: CGSize(width: 12, height: 0))
            pump(0.002)
        }
        XCTAssertTrue(waitFor { settled(controller) },
                      "592: the pan never settled "
                      + "(state \(String(describing: controller.lastPresentedState)), "
                      + "view \(controller.viewState))")

        let records = Array(controller.framePresentLog.dropFirst(logStart))
        XCTAssertGreaterThanOrEqual(records.count, 12,
                                    "592: a moving hand presented almost nothing "
                                    + "(\(records.count) frames, \(controller.staleFrameDrops - dropsStart) drops)")

        let stalePans = records.filter {
            $0.staleCameraAllowed
                && $0.camera.zoom == $0.liveCamera.zoom
                && $0.camera.centerX != $0.liveCamera.centerX
        }
        XCTAssertGreaterThanOrEqual(stalePans.count, 3,
                                    "592: no pan frame was presented one tick late "
                                    + "(\(stalePans.count) of \(records.count))")
        XCTAssertGreaterThanOrEqual(controller.stalePanPresents, 3,
                                    "592b: the presented-late-pan counter did not move "
                                    + "(\(controller.stalePanPresents) of \(records.count))")

        for record in records where !record.staleCameraAllowed {
            XCTAssertEqual(record.camera, record.liveCamera,
                           "592: a frame for another camera reached the layer without being marked "
                           + "(frame \(record.camera.mode) \(record.camera.zoom), "
                           + "live \(record.liveCamera.mode) \(record.liveCamera.zoom))")
        }

        let drops = controller.staleFrameDrops - dropsStart
        XCTAssertLessThanOrEqual(drops, 6,
                                 "592: the pan still dropped \(drops) of 24 ticks")
        print("[592] pan: presents=\(records.count) stalePans=\(stalePans.count) "
              + "staleFrameDrops=\(drops) staleCameraDrops=\(controller.staleCameraDrops) "
              + "stalePanPresents=\(controller.stalePanPresents)")
    }

    // MARK: - ② a stale zoom frame still never reaches the layer

    func testAStaleZoomFrameStillNeverReachesTheLayer() throws {
        let url = try rawFixture()
        let controller = makeController()
        start(controller, url: url, identity: "592-zoom-gate", edit: .neutral)

        let logStart = controller.framePresentLog.count
        let dropsStart = controller.staleCameraDrops
        let coveredStart = controller.zoomBridgeCoveredPresents
        let frameDropsStart = controller.staleFrameDrops
        continuousMagnify(controller)

        XCTAssertTrue(waitFor { settled(controller) },
                      "592: the zoom gesture never settled "
                      + "(bridge \(controller.zoomBridge != nil), "
                      + "pending \(controller.pendingFrame != nil), "
                      + "state \(String(describing: controller.lastPresentedState)), "
                      + "view \(controller.viewState))")

        let records = Array(controller.framePresentLog.dropFirst(logStart))
        for record in records where record.staleCameraAllowed {
            XCTAssertEqual(record.camera.zoom, record.liveCamera.zoom, accuracy: 1e-9,
                           "592: a frame at another zoom level was marked as a legitimate late frame "
                           + "(frame \(record.camera.zoom), live \(record.liveCamera.zoom))")
        }
        // Liveness: a stale zoom frame must still be stopped **somewhere**. On a fast canvas the
        // render-queue gate is the one that catches them (the present gate and the bridge only see
        // frames that survived it), so all three counters count as proof the gate is not simply off.
        let cameraDrops = controller.staleCameraDrops - dropsStart
        let covered = controller.zoomBridgeCoveredPresents - coveredStart
        let frameDrops = controller.staleFrameDrops - frameDropsStart
        XCTAssertTrue(cameraDrops > 0 || covered > 0 || frameDrops > 0,
                      "592: the zoom gate disappeared — nothing was dropped or held "
                      + "(present drops \(cameraDrops), covered \(covered), "
                      + "render drops \(frameDrops))")
        print("[592] zoom: presents=\(records.count) staleCameraDrops=\(cameraDrops) "
              + "covered=\(covered) staleFrameDrops=\(frameDrops)")
    }

    // MARK: - ③ after the hand stops the canvas is the current camera

    func testAfterTheHandStopsTheCanvasIsTheCurrentCamera() throws {
        let url = try rawFixture()
        let controller = makeController()
        start(controller, url: url, identity: "592-pan-settle", edit: .neutral)
        enterActualSize(controller)

        for _ in 0..<24 {
            controller.panImage(byPoints: CGSize(width: 12, height: 0))
            pump(0.002)
        }
        XCTAssertTrue(waitFor { settled(controller) },
                      "592: the pan never settled "
                      + "(state \(String(describing: controller.lastPresentedState)), "
                      + "view \(controller.viewState))")

        let last = try XCTUnwrap(controller.framePresentLog.last)
        XCTAssertEqual(last.camera, last.liveCamera,
                       "592: the last frame on the layer was rendered for another camera")
        XCTAssertEqual(controller.lastPresentedState, controller.viewState,
                       "592: the settled frame was rendered for another camera")
        XCTAssertEqual(last.camera.centerX, controller.viewState.centerX, accuracy: 1e-9,
                       "592: the settled centre X is not the camera's")
        XCTAssertEqual(last.camera.centerY, controller.viewState.centerY, accuracy: 1e-9,
                       "592: the settled centre Y is not the camera's")
        print("[592] settle: zoom=\(controller.viewState.zoom) "
              + "center=(\(controller.viewState.centerX), \(controller.viewState.centerY)) "
              + "stalePans=\(controller.stalePanPresents)")
    }
}
