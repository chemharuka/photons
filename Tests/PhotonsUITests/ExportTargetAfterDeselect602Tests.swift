import XCTest
import AppKit
import PhotonsCatalog
import PhotonsCore
@testable import PhotonsExport
@testable import PhotonsUI

/// 602 — 「多选后按 esc 取消多选，顶栏的导出按钮会变灰」.
///
/// The one rule is `CatalogSession.exportTargetIDs`: the selection when there is one, otherwise the
/// anchor **only in the single-photo loupe**. The top bar, the File menu and the sheet all read it,
/// so the three cannot disagree about what a click would export.
///
/// Escape goes through the shipped path (599): the grid's collection view / the loupe canvas'
/// `keyDown`, which clear the selection and leave the anchor alone.
@MainActor
final class ExportTargetAfterDeselect602Tests: XCTestCase {

    private var tmp: URL!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("photons-602-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        TestWindows.sweep()
        try? FileManager.default.removeItem(at: tmp)
    }

    // MARK: - fixtures

    private struct Library {
        let url: URL
        let ids: [String]
    }

    private func makeLibrary(count: Int = 3) throws -> Library {
        let url = tmp.appendingPathComponent("s602-\(UUID().uuidString).photonslibrary",
                                             isDirectory: true)
        let catalog = try Catalog.create(at: url)
        let src = tmp.appendingPathComponent("src-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let root = try catalog.ensureRoot(for: src, mode: .reference)
        var ids: [String] = []
        for index in 0..<count {
            let name = String(format: "IMG_%04d.dng", index)
            let file = src.appendingPathComponent(name)
            // A placeholder byte: the rows exist, decoding fails fast, and this suite is about the
            // target set, not pixels.
            try Data([0x00]).write(to: file)
            let asset = Asset(sourceRootId: root.id,
                              relPath: name,
                              filename: name,
                              ext: "dng",
                              kind: .raw,
                              size: 1,
                              mtime: 0,
                              contentHash: UUID().uuidString,
                              width: 9520,
                              height: 6336,
                              cameraModel: "LEICA SL3",
                              cameraKey: "leica|sl3")
            try catalog.dbQueue.write { db in try asset.insert(db) }
            ids.append(asset.id)
        }
        return Library(url: url, ids: ids)
    }

    private func makeEditor(_ library: Library) throws -> (EditorWindowController, WorkspaceRootView) {
        let controller = EditorWindowController(size: NSSize(width: 1400, height: 900))
        TestWindows.show(controller.window)
        try controller.openLibrary(at: library.url)
        let root = try XCTUnwrap(controller.rootView)
        return (controller, root)
    }

    private func escapeEvent() throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53))
    }

    private func exportMenuItem() -> NSMenuItem {
        NSMenuItem(title: "导出…",
                   action: #selector(EditorWindowController.exportAction(_:)),
                   keyEquivalent: "e")
    }

    /// Pretend the batch ran so the test never decodes the placeholder file. The controller still
    /// assembles the items through the shipped `refreshItems()` path.
    private func installFakeBatch(on sheet: ExportSheetController) {
        sheet.model.batchRun = { items, _, _, _, _ in
            let outcomes = items.enumerated().map { index, item in
                BatchExportOutcome(index: index, id: item.id, sourceName: item.name,
                                   fileURL: nil, fileBytes: 0, pixelSize: nil,
                                   seconds: 0, xmpURL: nil, warnings: [],
                                   error: nil, cancelled: true)
            }
            return BatchExportReport(outcomes: outcomes, seconds: 0,
                                     requestedConcurrency: 1, peakConcurrency: 1)
        }
    }

    /// Opens the sheet and returns it, asserting the captured items are exactly `ids`.
    private func openSheet(_ controller: EditorWindowController,
                           expecting ids: [String]) throws -> ExportSheetController {
        controller.showExportSheet()
        let sheet = try XCTUnwrap(controller.exportSheet, "导出面板没有打开")
        XCTAssertTrue(sheet.isPresented, "导出面板没有挂到窗口上")
        XCTAssertEqual(sheet.items.map(\.id), ids, "面板的条目来源不是 exportTargetIDs")
        XCTAssertEqual(sheet.model.selectionCount, ids.count, "面板的「将导出 N 张」不对")
        return sheet
    }

    // MARK: - ① loupe: Esc after a multi-selection keeps the photo exportable

    func testDeselectInTheLoupeKeepsExportEnabled() throws {
        let library = try makeLibrary()
        let (controller, root) = try makeEditor(library)
        let anchor = library.ids[1]
        let session = root.session

        session.mode = .loupe
        session.setSelection(Set(library.ids), anchor: anchor)
        XCTAssertEqual(session.selection.count, 3, "precondition")
        XCTAssertNotNil(controller.window)
        root.updateTopBar()
        XCTAssertTrue(root.topBar.exportButtonView.isEnabled, "precondition：有选区时可导出")

        // 599's real path: the canvas' keyDown clears a multi-selection and leaves the anchor.
        root.loupeController.canvasView.keyDown(with: try escapeEvent())

        XCTAssertTrue(session.selection.isEmpty, "Esc 应清空选取")
        XCTAssertEqual(session.anchorID, anchor, "anchor 不动")
        XCTAssertEqual(session.exportTargetIDs, [anchor], "单图空选取应退回当前照片")
        XCTAssertEqual(root.canExport, true, "单图里清空选取后顶栏导出不许变灰")
        root.updateTopBar()
        XCTAssertTrue(root.topBar.exportButtonView.isEnabled, "顶栏导出按钮还是灰的")
        XCTAssertTrue(controller.validateMenuItem(exportMenuItem()), "文件 ▸ 导出… 变灰了")

        let sheet = try openSheet(controller, expecting: [anchor])
        installFakeBatch(on: sheet)
        XCTAssertTrue(sheet.runExport(), "导出没有运行")
        XCTAssertEqual(sheet.items.map(\.id), [anchor], "运行的批次不是当前照片")
        XCTAssertEqual(sheet.model.selectionCount, 1, "运行只应导出 1 张")
    }

    // MARK: - ② grid: Esc after a multi-selection has nothing to export

    func testAnEmptyGridSelectionCannotExport() throws {
        let library = try makeLibrary()
        let (controller, root) = try makeEditor(library)
        let anchor = library.ids[1]
        let session = root.session

        XCTAssertEqual(session.mode, .grid, "precondition：网格")
        session.setSelection(Set(library.ids), anchor: anchor)
        XCTAssertEqual(session.selection.count, 3, "precondition")
        root.updateTopBar()
        XCTAssertTrue(root.topBar.exportButtonView.isEnabled, "precondition：有选区时可导出")

        root.gridController.collectionView.keyDown(with: try escapeEvent())

        XCTAssertTrue(session.selection.isEmpty, "网格里 Esc 应清空选取")
        XCTAssertEqual(session.anchorID, anchor, "anchor 不动")
        // The口径 guard: the grid must **not** fall back to the anchor.
        XCTAssertEqual(session.exportTargetIDs, [], "网格空选取不许退回 anchor")
        XCTAssertEqual(root.canExport, false, "网格空选取时导出必须灰")
        root.updateTopBar()
        XCTAssertFalse(root.topBar.exportButtonView.isEnabled, "网格空选取时顶栏导出按钮亮了")
        XCTAssertFalse(controller.validateMenuItem(exportMenuItem()), "网格空选取时菜单项亮了")

        controller.showExportSheet()
        XCTAssertNil(controller.exportSheet, "网格空选取时不许打开导出面板")
    }

    // MARK: - ③ regression: a normal single selection still exports it

    func testASingleSelectionStillExportsIt() throws {
        let library = try makeLibrary()
        let (controller, root) = try makeEditor(library)
        let id = library.ids[2]
        let session = root.session

        session.mode = .loupe
        session.setSelection([id], anchor: id)

        XCTAssertEqual(session.exportTargetIDs, [id], "单选取仍是它自己")
        XCTAssertEqual(session.exportTargetIDs, session.metadataTargetIDs, "导出口径与元数据口径一致")
        XCTAssertEqual(root.canExport, true)

        let sheet = try openSheet(controller, expecting: [id])
        installFakeBatch(on: sheet)
        XCTAssertTrue(sheet.runExport())
        XCTAssertEqual(sheet.model.selectionCount, 1, "单选取仍导出 1 张")
    }

    // MARK: - ④ reverse gate

    /// With the gate off (the pre-602 rule), the loupe's empty selection has no target: this is the
    /// branch ① depends on. The grid assertion in ② pins the other half of the口径 (no anchor
    /// fallback there), so moving the fallback into the grid would turn that test red.
    func testTheLoupeAnchorFallbackIsReverseGated() throws {
        let saved = CatalogSession.exportsTheAnchorWithNoSelection
        defer { CatalogSession.exportsTheAnchorWithNoSelection = saved }
        CatalogSession.exportsTheAnchorWithNoSelection = false

        let library = try makeLibrary()
        let (controller, root) = try makeEditor(library)
        let anchor = library.ids[0]
        let session = root.session

        session.mode = .loupe
        session.setSelection(Set(library.ids), anchor: anchor)
        root.loupeController.canvasView.keyDown(with: try escapeEvent())

        XCTAssertTrue(session.selection.isEmpty, "precondition：Esc 已清空选取")
        XCTAssertEqual(session.exportTargetIDs, [], "反向门关掉后单图空选取没有导出目标")
        XCTAssertEqual(root.canExport, false)
        controller.showExportSheet()
        XCTAssertNil(controller.exportSheet, "反向门关掉后不许打开面板")
    }
}
