import XCTest
import AppKit
import Darwin
import PhotonsCore
import PhotonsUI

/// 584 — how many `RenderGraph`s are alive while the user browses.
///
/// The user's arithmetic is `per-graph bytes × graphs alive`; the ticket's first requirement is
/// therefore a **count**, not a footprint. This harness drives the shipped loupe through the four
/// points the ticket names — 1 photo, 5, 10, and a 1:1 pan — and prints `RenderGraph.liveGraphCount`
/// at each. It is opt-in (`PHOTONS_584_LIFECYCLE=1`) because ten photo switches decode a real RAW ten
/// times and the pan is a wall-clock gesture.
@MainActor
final class DenoiseMemoLifecycle584Tests: XCTestCase {

    private static let viewport = ImageSize(width: 2560, height: 1600)
    private var windows: [NSWindow] = []

    override func tearDown() {
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
        super.tearDown()
    }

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

    private func pump(_ seconds: TimeInterval = 0.005) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @discardableResult
    private func waitFor(_ timeout: TimeInterval = 120, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            pump()
        }
        return condition()
    }

    private func makeController(url: URL) -> LoupeController {
        let controller = LoupeController(session: CatalogSession())
        controller.autoRenderEnabled = true
        controller.collectsHistogram = false
        let window = TestWindows.make(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                                      styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = controller.view
        controller.canvasView.frame = window.contentLayoutRect
        windows.append(window)
        TestWindows.show(window)
        controller.view.layoutSubtreeIfNeeded()
        pump(0.05)
        return controller
    }

    private func source(_ url: URL, identity: String,
                        state: LoupeViewState = .fit,
                        edit: EditModel = .neutral) -> LoupeController.FrameSource {
        LoupeController.FrameSource(url: url, identity: identity, viewport: Self.viewport,
                                    state: state, edit: edit)
    }

    private func settle(_ controller: LoupeController, timeout: TimeInterval = 180) {
        let deadline = Date().addingTimeInterval(timeout)
        var quiescent = 0
        var lastFrames = -1
        while Date() < deadline && quiescent < 4 {
            let budget = max(0.05, min(2, deadline.timeIntervalSinceNow))
            let idle = controller.awaitPendingDevelopments(timeout: budget)
            pump(0.05)
            let frames = controller.viewRenderCount + controller.editRenderCount
            let rendering = controller.isRenderingViewportFrame
            if idle, !rendering, frames == lastFrames { quiescent += 1 } else { quiescent = 0 }
            lastFrames = frames
        }
    }

    private func note(_ line: String) {
        FileHandle.standardError.write(Data(line.utf8))
        FileHandle.standardError.write(Data("\n".utf8))
    }

    /// `phys_footprint` of this process, the number `vmmap -summary` reports.
    private func footprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size
                                           / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    private func report(_ label: String, _ controller: LoupeController) {
        let slots = controller.heldGraphBytesBySlot
        let held = slots.values.reduce(0, +)
        let line = slots.keys.sorted()
            .map { "\($0)=\(slots[$0]! / 1_000_000)MB" }.joined(separator: " ")
        note("584 A/B/C \(label): footprint=\(footprint() / 1_000_000)MB "
             + "graphHeld=\(held / 1_000_000)MB [\(line)] "
             + "live=\(RenderGraph.liveGraphCount - baseline) "
             + "peak=\(RenderGraph.peakLiveGraphCount - baseline)")
    }

    private var baseline = 0

    func testLiveGraphsAtOneFiveTenAndPan() throws {
        guard ProcessInfo.processInfo.environment["PHOTONS_584_LIFECYCLE"] != nil else {
            throw XCTSkip("set PHOTONS_584_LIFECYCLE=1 (ten decodes + a pan)")
        }
        let url = try rawFixture()
        var edit = EditModel.neutral
        if let nr = ProcessInfo.processInfo.environment["PHOTONS_584_NR"].flatMap(Double.init) {
            edit.effects.nonBayerLuminanceNR = nr
            edit.effects.nonBayerColorNR = nr
        }
        note("584 states: nr=\(edit.effects.nonBayerLuminanceNR) cnr=\(edit.effects.nonBayerColorNR)")
        baseline = RenderGraph.liveGraphCount
        RenderGraph.resetPeakLiveGraphCount()
        let controller = makeController(url: url)

        func count(_ label: String) {
            note("584 lifecycle \(label): live=\(RenderGraph.liveGraphCount - baseline) "
                 + "peak=\(RenderGraph.peakLiveGraphCount - baseline) "
                 + "frame=\(controller.lastFrame == nil ? "—" : "yes")")
            report(label, controller)
        }

        // 1 · the first photo (state A: one photo, idle after the frame settles).
        controller.frameSource = source(url, identity: "584-photo-0", edit: edit)
        controller.scheduleRender()
        XCTAssertTrue(waitFor { controller.lastFrame != nil }, "no first frame")
        settle(controller)
        pump(5)
        count("A-1-photo")

        // 2 · five, then ten photos, one at a time (each is a new decode identity).
        for i in 1..<10 {
            controller.frameSource = source(url, identity: "584-photo-\(i)", edit: edit)
            controller.scheduleRender()
            let target = controller.lastFrame != nil
            XCTAssertTrue(waitFor { target && !controller.isRenderingViewportFrame }
                          || controller.lastFrame != nil, "photo \(i) never settled")
            settle(controller)
            if i == 4 { count("C-5-photo") }
        }
        count("C-10-photo")

        // 3 · 1:1 pan for 30 s, one camera step per scheduler turn.
        var state = LoupeViewState(mode: .actual, zoom: 1, centerX: 3000, centerY: 2000)
        let end = Date().addingTimeInterval(30)
        var step = 0
        var panPeak: UInt64 = 0
        var maxAllocationDelta = 0
        while Date() < end {
            state = LoupeViewState(mode: .actual, zoom: 1,
                                   centerX: 3000 + Double(step % 400) * 8,
                                   centerY: 2000 + Double(step % 300) * 6)
            let allocatedBefore = controller.textureAllocatedBytes
            controller.frameSource = source(url, identity: "584-photo-9", state: state, edit: edit)
            controller.requestViewportRender()
            step += 1
            pump(0.1)
            maxAllocationDelta = max(maxAllocationDelta,
                                     controller.textureAllocatedBytes - allocatedBefore)
            panPeak = max(panPeak, footprint())
        }
        settle(controller)
        note("584 B-pan-30s: footprintPeak=\(panPeak / 1_000_000)MB "
             + "maxPoolAllocationDelta=\(maxAllocationDelta / 1_000_000)MB")
        XCTAssertLessThanOrEqual(maxAllocationDelta, 100_000_000,
                                 "a pan may not allocate a new >100 MB texture")
        count("B-pan-30s")
        note("584 lifecycle pan steps=\(step) renderedFrames=\(controller.viewRenderCount)")

        // A live threesome is "current frame + previous picture still on the layer + the measurement
        // graph". More than that is the lifecycle leak the ticket names.
        XCTAssertLessThanOrEqual(RenderGraph.peakLiveGraphCount - baseline, 3,
                                 "the loupe must not keep a graph per photo it has visited")
    }
}
