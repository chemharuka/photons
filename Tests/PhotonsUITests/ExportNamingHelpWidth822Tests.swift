import XCTest
import AppKit
import SwiftUI
import PhotonsCore
@testable import PhotonsExport
@testable import PhotonsUI

/// 822 — 820 回归：命名输入框被问号挤窄。锁住问号 16×16、输入框 380、相对位置与 820 能力。
@MainActor
final class ExportNamingHelpWidth822Tests: XCTestCase {

    final class MemoryDraftStore: ExportDraftPersistence.Store {
        var values: [String: Data] = [:]
        func exportDraftData(forKey key: String) -> Data? { values[key] }
        func setExportDraftData(_ data: Data?, forKey key: String) {
            if let data { values[key] = data } else { values.removeValue(forKey: key) }
        }
    }

    private var scratch: URL!
    private var windows: [NSWindow] = []

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("photons-822-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for window in windows { window.contentView = nil }
        windows = []
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    private func model() -> ExportSheetModel {
        ExportSheetModel(presetStore: ExportPresetStore(directory: scratch),
                         draftStore: MemoryDraftStore())
    }

    private struct Hosted {
        let host: NSHostingView<ExportSheetView>
        let window: NSWindow
    }

    private func host(height: CGFloat = 900, model sheet: ExportSheetModel) throws -> Hosted {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: ExportSheetView(model: sheet, sectionStore: .userDefaults))
        host.frame = NSRect(x: 0, y: 0, width: 620, height: height)
        let window = TestWindows.make(contentRect: host.frame, styleMask: [.borderless],
                                      backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        host.layoutSubtreeIfNeeded()
        windows.append(window)
        return Hosted(host: host, window: window)
    }

    private func descendants(of root: NSView) -> [NSView] {
        var found: [NSView] = []
        for sub in root.subviews {
            found.append(sub)
            found += descendants(of: sub)
        }
        return found
    }

    func testNamingHelpButtonAndTextFieldWidth() throws {
        let hosted = try host(model: model())
        let views = descendants(of: hosted.host)

        let button = try XCTUnwrap(
            views.compactMap { $0 as? NSButton }
                .first { $0.accessibilityIdentifier() == "export.naming.help" },
            "export.naming.help 按钮未渲染")
        let probe = try XCTUnwrap(
            views.compactMap { $0 as? ExportControlFontProbe }
                .first { $0.rowID == "export.naming.template" },
            "export.naming.template 字体/背景探针未渲染")

        // W1 按钮宽度
        XCTAssertEqual(button.frame.width, 16, accuracy: 0.5)
        XCTAssertEqual(button.frame.height, 16, accuracy: 0.5)

        // W2 输入框宽度
        XCTAssertEqual(probe.frame.width, 380, accuracy: 1.5)
        XCTAssertLessThan(button.frame.width, 40.0, "问号不能占近一半")

        // W3 相对位置（统一到 host 坐标）
        let buttonFrame = button.convert(button.bounds, to: hosted.host)
        let probeFrame = probe.convert(probe.bounds, to: hosted.host)
        XCTAssertGreaterThanOrEqual(buttonFrame.minX, probeFrame.maxX - 0.5,
                                    "问号应在输入框右侧")
        XCTAssertLessThanOrEqual(abs(buttonFrame.midY - probeFrame.midY), 1,
                                 "问号应与输入框同一行")

        // W4 820 能力没回归
        XCTAssertEqual(button.toolTip, ExportNamingHelpButton.text)
        XCTAssertEqual(button.accessibilityIdentifier(), "export.naming.help")
        XCTAssertNotNil(button.image)
    }
}
