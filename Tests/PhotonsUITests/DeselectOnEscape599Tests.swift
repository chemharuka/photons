import XCTest
import AppKit
import PhotonsCatalog
import PhotonsCore
@testable import PhotonsUI

/// 599 — 「选取照片后，按 esc 键取消所有的选取」.
///
/// The shipped path, not a model call: Escape is posted into the grid's collection view, the
/// filmstrip's collection view and the loupe canvas' `keyDown`, exactly like `UISmokeRunner.press`.
///
/// The loupe keeps `Escape = fit` for a single photo: in the loupe the anchor *is* the selection, and
/// the ticket only asks about a multi-photo selection. The reverse gate
/// (`LoupeController.escapeDeselectsInLoupe`) shows the new branch is what clears it.
@MainActor
final class DeselectOnEscape599Tests: XCTestCase {

    private var tmp: URL!
    private var windows: [NSWindow] = []

    override func setUpWithError() throws {
        _ = NSApplication.shared
        tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("photons-599-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
        try? FileManager.default.removeItem(at: tmp)
    }

    // MARK: - fixture

    private struct Library {
        let url: URL
        let ids: [String]
    }

    private func makeLibrary(count: Int = 3) throws -> Library {
        let url = tmp.appendingPathComponent("s599-\(UUID().uuidString).photonslibrary",
                                             isDirectory: true)
        let catalog = try Catalog.create(at: url)
        let src = tmp.appendingPathComponent("src-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let root = try catalog.ensureRoot(for: src, mode: .reference)
        var ids: [String] = []
        for index in 0..<count {
            let name = String(format: "IMG_%04d.dng", index)
            let file = src.appendingPathComponent(name)
            // A placeholder byte: the rows exist, decoding fails fast, and this suite is about keys.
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

    private func makeSession(_ library: Library) throws -> CatalogSession {
        let session = CatalogSession()
        try session.open(library.url)
        return session
    }

    private func makeWindow(_ size: CGSize = CGSize(width: 1400, height: 900)) -> NSWindow {
        let window = TestWindows.make(contentRect: NSRect(origin: .zero, size: size),
                                      styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSView(frame: NSRect(origin: .zero, size: size))
        windows.append(window)
        return window
    }

    private func pump(_ seconds: TimeInterval = 0.05) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func escapeEvent(modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53))
    }

    private func makeGrid(_ session: CatalogSession) throws -> AssetGridController {
        let window = makeWindow()
        let grid = AssetGridController(session: session)
        _ = grid.view
        grid.view.frame = NSRect(x: 0, y: 0, width: 1000, height: 800)
        window.contentView?.addSubview(grid.view)
        window.contentView?.layoutSubtreeIfNeeded()
        grid.view.layoutSubtreeIfNeeded()
        pump()
        return grid
    }

    private func makeStrip(_ session: CatalogSession) throws -> FilmstripController {
        let window = makeWindow()
        let strip = FilmstripController(session: session)
        let scroll = try XCTUnwrap(strip.view as? NSScrollView)
        scroll.frame = NSRect(x: 0, y: 0, width: 1000, height: WorkspaceLayout.filmstripHeight)
        window.contentView?.addSubview(scroll)
        window.contentView?.layoutSubtreeIfNeeded()
        scroll.layoutSubtreeIfNeeded()
        pump()
        return strip
    }

    private func makeLoupe(_ session: CatalogSession) throws -> LoupeController {
        let loupe = LoupeController(session: session)
        loupe.autoRenderEnabled = false
        loupe.collectsHistogram = false
        let window = makeWindow(CGSize(width: 960, height: 640))
        window.contentView = loupe.view
        loupe.canvasView.frame = window.contentLayoutRect
        TestWindows.show(window)
        loupe.view.layoutSubtreeIfNeeded()
        pump()
        return loupe
    }

    // MARK: - ① the one table

    func testEscapeIsTheDeselectCommand() throws {
        XCTAssertEqual(RatingShortcuts.command(for: try escapeEvent()), .deselect,
                       "裸 Esc 必须被唯一的键盘表认领")
        XCTAssertNil(RatingShortcuts.command(for: try escapeEvent(modifiers: .command)),
                     "⌘Esc 不抢菜单")
        XCTAssertNil(RatingShortcuts.command(for: try escapeEvent(modifiers: .option)),
                     "⌥Esc 不是取消选取")
    }

    // MARK: - ② the grid

    func testTheGridClearsItsSelection() throws {
        let library = try makeLibrary()
        let session = try makeSession(library)
        let grid = try makeGrid(session)
        let anchor = library.ids[1]
        session.setSelection(Set(library.ids), anchor: anchor)
        XCTAssertEqual(session.selection.count, 3, "precondition")

        let escape = try escapeEvent()
        grid.collectionView.keyDown(with: escape)

        XCTAssertTrue(session.selection.isEmpty, "网格里 Esc 应清空全部选取")
        XCTAssertEqual(session.anchorID, anchor, "anchor 不动")
        XCTAssertEqual(session.metadataTargetIDs, [anchor], "元数据目标退回 anchor")
        XCTAssertFalse(RatingShortcuts.handle(escape, session: session),
                       "选中已空时不许再认领 Esc")

        grid.collectionView.keyDown(with: escape)
        XCTAssertTrue(session.selection.isEmpty, "再按一次仍是空的")
        XCTAssertEqual(session.anchorID, anchor)
        XCTAssertEqual(session.metadataTargetIDs, [anchor])
    }

    // MARK: - ③ the filmstrip

    func testTheFilmstripClearsItsSelection() throws {
        let library = try makeLibrary()
        let session = try makeSession(library)
        let strip = try makeStrip(session)
        let anchor = library.ids[0]
        session.setSelection(Set(library.ids), anchor: anchor)
        XCTAssertEqual(session.selection.count, 3, "precondition")

        let escape = try escapeEvent()
        strip.collectionView.keyDown(with: escape)

        XCTAssertTrue(session.selection.isEmpty, "胶片条里 Esc 应清空全部选取")
        XCTAssertEqual(session.anchorID, anchor, "anchor 不动")
        XCTAssertEqual(session.metadataTargetIDs, [anchor], "元数据目标退回 anchor")

        strip.collectionView.keyDown(with: escape)
        XCTAssertTrue(session.selection.isEmpty, "再按一次仍是空的")
        XCTAssertEqual(session.anchorID, anchor)
        XCTAssertEqual(session.metadataTargetIDs, [anchor])
    }

    // MARK: - ④ the loupe

    func testTheLoupeKeepsFitAndClearsAMultiSelection() throws {
        let library = try makeLibrary()
        let session = try makeSession(library)
        let anchor = library.ids[0]
        session.setSelection(Set(library.ids), anchor: anchor)
        session.mode = .loupe
        let loupe = try makeLoupe(session)
        loupe.zoomToActualSize()
        XCTAssertTrue(loupe.viewState.isActualSize, "precondition：镜头在 1:1")
        let before = loupe.viewState

        let escape = try escapeEvent()
        loupe.canvasView.keyDown(with: escape)

        XCTAssertTrue(session.selection.isEmpty, "单图里多选时 Esc 应清空选取")
        XCTAssertEqual(session.anchorID, anchor)
        XCTAssertEqual(loupe.viewState, before, "清选取不改镜头，第一下 Esc 不许 zoomToFit")

        loupe.canvasView.keyDown(with: escape)
        XCTAssertEqual(loupe.viewState.mode, .fit, "选中已空后，Esc 回到既有的「适应」")
        XCTAssertTrue(session.selection.isEmpty)
    }

    // MARK: - ⑤ reverse gate

    func testTheLoupeDeselectIsReverseGated() throws {
        let saved = LoupeController.escapeDeselectsInLoupe
        defer { LoupeController.escapeDeselectsInLoupe = saved }

        let library = try makeLibrary()
        let session = try makeSession(library)
        let anchor = library.ids[0]
        session.setSelection(Set(library.ids), anchor: anchor)
        session.mode = .loupe
        let loupe = try makeLoupe(session)
        loupe.zoomToActualSize()
        let escape = try escapeEvent()

        // Gate off = pre-599: a multi-selection stays and Esc still means fit.
        LoupeController.escapeDeselectsInLoupe = false
        loupe.canvasView.keyDown(with: escape)
        XCTAssertEqual(session.selection.count, 3, "反向门关掉时多选必须保持")
        XCTAssertEqual(loupe.viewState.mode, .fit, "反向门关掉时 Esc 走旧的 zoomToFit")

        // Gate on again: the same key clears the selection and leaves the camera alone.
        LoupeController.escapeDeselectsInLoupe = saved
        session.setSelection(Set(library.ids), anchor: anchor)
        loupe.zoomToActualSize()
        let before = loupe.viewState
        loupe.canvasView.keyDown(with: escape)
        XCTAssertTrue(session.selection.isEmpty, "反向门打开后 Esc 清空多选")
        XCTAssertEqual(loupe.viewState, before, "反向门打开后第一下 Esc 不改镜头")
    }
}
