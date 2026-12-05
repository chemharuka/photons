import XCTest
import AppKit
import PhotonsCore
@testable import PhotonsUI

/// 583 — the camera invariant on the present path.
///
/// Two reports, one root cause:
///
///   · 「显示蒙版时缩放，会出现未修改图片的缓存作为缩放动画」 — the bridge started from the picture
///     that was on the canvas *before* 显示蒙版 was turned on, and held every new frame for its 180 ms.
///   · 「显示的区域不正确，显示的是另一个缩放级别下的蒙版区域」 — the frame the bridge finished on was
///     rendered for the camera the gesture started at, while the percentage and the mask chrome had
///     already moved to the current one.
///
/// The invariant is that **the canvas is the camera**: a frame rendered for another camera (or another
/// document) must not reach the layer unless it is explicitly a frozen/bridge frame. These tests drive
/// the shipped `magnify(by:)` entry — which writes `viewState` and asks `requestViewportRender` — with
/// a real renderer, a real RAW file and a real luminance mask, and read the presents that actually
/// happened (`framePresentLog` records the frame's camera and the live camera at that instant).
@MainActor
final class MaskZoomCameraGate583Tests: XCTestCase {

    private static let viewport = ImageSize(width: 640, height: 400)
    private static let deadline: TimeInterval = 60
    private var windows: [NSWindow] = []

    override func tearDown() {
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
        super.tearDown()
    }

    // MARK: - harness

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
        let window = TestWindows.make(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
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
        controller.frameSource = LoupeController.FrameSource(url: url, identity: identity,
                                                             viewport: Self.viewport, state: .fit,
                                                             edit: edit)
        controller.autoRenderEnabled = true
        controller.scheduleRender()
        XCTAssertTrue(waitFor { controller.lastFrame != nil },
                      "no first frame (last error: \(controller.lastPresentError ?? "—"))")
    }

    /// The document the user is looking at: one **luminance** mask, the overlay off. Turning the
    /// overlay on is the `showMaskID` change `CatalogSession.setShowMask` publishes (view state, but a
    /// pixel change: S4.5 bakes the red overlay into the frame).
    private func luminanceDocument(shown: Bool) -> (edit: EditModel, maskID: String) {
        let id = "m-583-luma"
        let mask = Mask(id: id, name: "亮度",
                        components: [MaskComponent(id: "c-583-luma", feather: 0.2,
                                                   shape: .luminanceRange(
                                                    LuminanceRangeShape(low: 0.20, high: 0.80)))])
        var edit = EditModel.neutral
        edit.masks = [mask]
        if shown { edit.showMaskID = id }
        return (edit, id)
    }

    /// Eight pinch events ≤ 8 ms apart, through the shipped camera door. Each one may land on a stop
    /// (the pinch snaps), which is what makes the bridge arm and retarget during the gesture.
    private func continuousMagnify(_ controller: LoupeController) {
        for _ in 0..<8 {
            controller.magnify(by: 1.6, at: CGPoint(x: 160, y: 100))
            pump(0.002)
        }
    }

    private func assertEveryPresentIsTheLiveCamera(
        _ controller: LoupeController, from start: Int,
        file: StaticString = #filePath, line: UInt = #line) -> [LoupeController.FramePresentRecord] {
        let records = Array(controller.framePresentLog.dropFirst(start))
        XCTAssertFalse(records.isEmpty, "583: the continuous zoom presented nothing", file: file, line: line)
        for record in records where !record.staleCameraAllowed {
            XCTAssertEqual(record.camera, record.liveCamera,
                           "583: a frame for another camera reached the layer "
                           + "(frame \(record.camera.mode) \(record.camera.zoom), "
                           + "live \(record.liveCamera.mode) \(record.liveCamera.zoom))",
                           file: file, line: line)
            if record.camera.mode == .actual {
                XCTAssertEqual(record.camera.zoom, record.liveCamera.zoom, accuracy: 1e-9,
                               "583: the presented zoom is not the camera's", file: file, line: line)
            }
        }
        return records
    }

    // MARK: - A. 显示蒙版 turned on, then a continuous zoom

    /// The user's first reproduction: the overlay is turned on and the hand keeps zooming before the
    /// overlaid frame has landed. Every present must be the current camera's frame **and** carry the
    /// mask — the pre-overlay picture may not be used as an animation source.
    func test583MaskOnThenContinuousZoomNeverPresentsThePlainPictureOrAnotherCamera() throws {
        let url = try rawFixture()
        let controller = makeController()
        let plain = luminanceDocument(shown: false)
        let shown = luminanceDocument(shown: true)

        start(controller, url: url, identity: "583-mask-on", edit: plain.edit)
        XCTAssertTrue(waitFor { controller.lastFrame?.edit.showMaskID == nil })

        // 显示蒙版: the document's pixel digest moves. Do **not** run the run loop: the point is that
        // the hand starts zooming while the overlaid frame is still being rendered.
        controller.frameSource = LoupeController.FrameSource(
            url: url, identity: "583-mask-on", viewport: Self.viewport,
            state: controller.viewState, edit: shown.edit)
        controller.requestViewportRender()
        let start = controller.framePresentLog.count
        continuousMagnify(controller)

        XCTAssertTrue(waitFor {
            controller.lastPresentedState == controller.viewState
                && controller.lastFrame?.edit.showMaskID == shown.maskID
                && controller.zoomBridge == nil
        }, "583: the overlaid frame for the final camera never landed "
            + "(last error: \(controller.lastPresentError ?? "—"), "
            + "bridge \(controller.zoomBridge != nil), "
            + "state \(controller.lastPresentedState?.zoom ?? -1) vs \(controller.viewState.zoom))")

        let records = assertEveryPresentIsTheLiveCamera(controller, from: start)
        for record in records {
            XCTAssertEqual(record.showMaskID, shown.maskID,
                           "583: an un-overlaid frame was presented during 显示蒙版 "
                           + "(kind \(record.kind), zoom \(record.camera.zoom))")
        }
        // The fix's other half: the canvas never became the source of a bridge again after the
        // document moved. (Counter-proof, not a requirement of the invariant itself.)
        XCTAssertGreaterThanOrEqual(controller.zoomBridgeStaleDocumentRefusals, 1,
                                    "583: the bridge was allowed to animate the pre-overlay picture")
        print("[583] mask→zoom: presents=\(records.count) "
              + "staleDocumentRefusals=\(controller.zoomBridgeStaleDocumentRefusals) "
              + "staleCameraDrops=\(controller.staleCameraDrops) "
              + "final zoom=\(controller.viewState.zoom)")
    }

    // MARK: - B. the hand stops: what is on screen is the current camera

    /// The same gesture on a settled document. After the hand stops, the frame on the layer and the
    /// camera must agree, and the bridge must be gone — no held frame from an earlier stop.
    func test583AfterContinuousZoomTheSettledFrameIsTheCurrentCamera() throws {
        let url = try rawFixture()
        let controller = makeController()
        let shown = luminanceDocument(shown: true)

        start(controller, url: url, identity: "583-settle", edit: shown.edit)
        XCTAssertTrue(waitFor { controller.lastFrame?.edit.showMaskID == shown.maskID })

        let start = controller.framePresentLog.count
        continuousMagnify(controller)

        let settled: () -> Bool = {
            guard controller.zoomBridge == nil else { return false }
            guard controller.pendingFrame == nil else { return false }
            return controller.lastPresentedState == controller.viewState
        }
        XCTAssertTrue(waitFor { settled() },
                      "583: the gesture did not settle on the current camera "
            + "(bridge \(controller.zoomBridge != nil), "
            + "pending \(controller.pendingFrame != nil), "
            + "state \(String(describing: controller.lastPresentedState)), "
            + "view \(controller.viewState))")

        let records = assertEveryPresentIsTheLiveCamera(controller, from: start)
        XCTAssertEqual(controller.lastPresentedState, controller.viewState,
                       "583: the settled frame was rendered for another camera")
        XCTAssertEqual(controller.lastFrame?.zoom ?? -1, controller.viewState.zoom, accuracy: 1e-9,
                       "583: the settled pixels are at another zoom level")
        XCTAssertNil(controller.zoomBridge, "583: the bridge outlived the gesture")
        XCTAssertNil(controller.pendingFrame, "583: a held frame survived the gesture")
        print("[583] settle: presents=\(records.count) view=\(controller.viewState.mode) "
              + "\(controller.viewState.zoom) staleCameraDrops=\(controller.staleCameraDrops)")
    }
}
