import XCTest
import AppKit
import PhotonsLocalization
@testable import PhotonsUI

/// 820 — 导出面板「命名」右侧问号：悬浮有 `toolTip`，点击弹出 `NSPopover`，文案与本地化表一致。
@MainActor
final class ExportNamingHelp820Tests: XCTestCase {

    private let fullText = "支持的命名占位符：\n{name}：原名\n{date}：拍摄日期（UTC，yyyyMMdd）\n{localdate}：拍摄日期（本地时间，yyyyMMdd）\n{time}：拍摄时间（本地时间，HHmmss）\n{seq}：序号（从 1 起，4 位）\n{rating}：星级（0–5）\n{camera}：相机型号"

    override func setUpWithError() throws {
        _ = NSApplication.shared
    }

    override func tearDownWithError() throws {
        TestWindows.sweep()
    }

    private func pump() {
        for _ in 0..<4 { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    // MARK: - V1 悬浮数据源

    func testV1ToolTipSource() {
        let b = ExportNamingHelpButton()
        XCTAssertEqual(b.toolTip, ExportNamingHelpButton.text)
        XCTAssertTrue(ExportNamingHelpButton.text.contains("支持的命名占位符"))
        for token in ["{name}", "{date}", "{localdate}", "{time}", "{seq}", "{rating}", "{camera}"] {
            let count = ExportNamingHelpButton.text.components(separatedBy: token).count - 1
            XCTAssertEqual(count, 1, "\(token) 应只出现一次")
        }
        XCTAssertEqual(ExportNamingHelpButton.text, Loc.t(fullText))
    }

    // MARK: - V2 点击真的弹出

    func testV2ClickTogglesPopover() {
        let b = ExportNamingHelpButton()
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        b.frame = NSRect(x: 80, y: 60, width: 16, height: 16)
        host.addSubview(b)
        let window = TestWindows.make(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100))
        window.contentView = host
        TestWindows.show(window)
        host.layoutSubtreeIfNeeded()

        b.performClick(nil)
        pump()
        XCTAssertTrue(b.helpPopover.isShown, "第一次点击必须真的弹出 popover")

        b.performClick(nil)
        pump()
        XCTAssertFalse(b.helpPopover.isShown, "再点一次必须关闭 popover")
    }

    // MARK: - V3 弹窗文案

    func testV3PopoverContentText() throws {
        let b = ExportNamingHelpButton()
        let vc = try XCTUnwrap(b.helpPopover.contentViewController as? ExportNamingHelpContentController)
        XCTAssertEqual(vc.text, ExportNamingHelpButton.text)
        _ = vc.view
        let label = try XCTUnwrap(vc.view.subviews.compactMap { $0 as? NSTextField }.first)
        XCTAssertEqual(label.stringValue, ExportNamingHelpButton.text)
        XCTAssertGreaterThan(vc.preferredContentSize.width, 0, "popover 内容必须有可显示宽度")
        XCTAssertGreaterThan(vc.preferredContentSize.height, 0, "popover 内容必须有可显示高度")
    }

    // MARK: - V4 无障碍标识

    func testV4AccessibilityIdentifier() {
        let b = ExportNamingHelpButton()
        XCTAssertEqual(b.accessibilityIdentifier(), "export.naming.help")
    }

    // MARK: - V5 图标与尺寸

    func testV5IconAndMetrics() {
        let b = ExportNamingHelpButton()
        XCTAssertNotNil(b.image)
        XCTAssertTrue(b.title.isEmpty)
        XCTAssertEqual(b.intrinsicContentSize.width, 16)
        XCTAssertEqual(b.intrinsicContentSize.height, 16)
        XCTAssertFalse(b.isBordered)
    }

    // MARK: - V6 接线

    func testV6SourceWiring() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sheetSource = try String(contentsOf: repoRoot
            .appendingPathComponent("Sources/PhotonsUI/ExportSheet.swift"), encoding: .utf8)
        let helpSource = try String(contentsOf: repoRoot
            .appendingPathComponent("Sources/PhotonsUI/ExportNamingHelp.swift"), encoding: .utf8)

        XCTAssertTrue(sheetSource.contains("ExportNamingHelp()"))
        XCTAssertFalse(sheetSource.contains("questionmark.circle"))
        let start = try XCTUnwrap(sheetSource.range(of: "private var namingRow: some View"))
        let tail = sheetSource[start.lowerBound...]
        let end = tail.range(of: "// MARK:")?.lowerBound ?? tail.endIndex
        let namingRow = tail[..<end]
        XCTAssertFalse(namingRow.contains(".help("), "namingRow 内不能再挂 SwiftUI .help")

        XCTAssertTrue(helpSource.contains("toolTip"))
        XCTAssertTrue(helpSource.contains("NSPopover"))
        XCTAssertTrue(helpSource.contains("preferredEdge: .minY"))
    }
}
