import XCTest
import AppKit
import PhotonsCatalog
@testable import PhotonsUI

/// 593 — 文件菜单里的两条移除快捷方式。
///
/// 用户口径（2026-12-05）：⌫ = 「移出并删除」（**必须先问一次**，原文件进废纸篓），
/// ⌘⌫ = 「移出照片库」（**一次弹窗都没有**，文件留在磁盘）。两个键的分工是设计，不是错误。
@MainActor
final class DeleteShortcuts593Tests: XCTestCase {

    private var workDir: URL!

    override func setUpWithError() throws {
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("photons-593-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        MissingFilesActions.confirmOverride = nil
    }

    override func tearDownWithError() throws {
        MissingFilesActions.confirmOverride = nil
        try? FileManager.default.removeItem(at: workDir)
    }

    // MARK: - fixture

    private var rawFixture: URL? {
        if let value = ProcessInfo.processInfo.environment["PHOTONS_TEST_RAW"], !value.isEmpty {
            return URL(fileURLWithPath: value)
        }
        let fallback = NSString(string: "~/Desktop/test/L1030433.dng").expandingTildeInPath
        return FileManager.default.fileExists(atPath: fallback) ? URL(fileURLWithPath: fallback) : nil
    }

    private struct Library {
        let controller: EditorWindowController
        let package: URL
        let urls: [URL]
        let ids: [String]
    }

    /// A temporary library whose rows point at real files. `rawCount` copies the RAW fixture; the
    /// dummy rows are tiny files, enough for the verbs that only need "a file to leave alone".
    private func makeLibrary(rawCount: Int, dummyCount: Int) throws -> Library {
        _ = NSApplication.shared
        let package = workDir.appendingPathComponent("S593.\(LibraryLayout.packageExtension)")
        let catalog = try Catalog.create(at: package)
        let src = workDir.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let root = try catalog.ensureRoot(for: src, mode: .reference)

        var urls: [URL] = []
        var ids: [String] = []

        if rawCount > 0 {
            guard let raw = rawFixture else {
                throw XCTSkip("no RAW fixture; set PHOTONS_TEST_RAW")
            }
            for index in 0..<rawCount {
                let name = String(format: "RAW_%02d.dng", index)
                let url = src.appendingPathComponent(name)
                try FileManager.default.copyItem(at: raw, to: url)
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                let asset = Asset(sourceRootId: root.id, relPath: name, filename: name,
                                  ext: "dng", kind: .raw,
                                  size: (attrs[.size] as? NSNumber)?.intValue ?? 0,
                                  mtime: (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0,
                                  contentHash: UUID().uuidString)
                try catalog.dbQueue.write { db in try asset.insert(db) }
                urls.append(url)
                ids.append(asset.id)
            }
        }

        for index in 0..<dummyCount {
            let name = String(format: "DUMMY_%02d.jpg", index)
            let url = src.appendingPathComponent(name)
            try Data([0x00]).write(to: url)
            let asset = Asset(sourceRootId: root.id, relPath: name, filename: name,
                              ext: "jpg", kind: .jpeg, size: 1, mtime: 0,
                              contentHash: UUID().uuidString)
            try catalog.dbQueue.write { db in try asset.insert(db) }
            urls.append(url)
            ids.append(asset.id)
        }

        let controller = EditorWindowController(size: NSSize(width: 900, height: 600))
        try controller.session.open(package)
        return Library(controller: controller, package: package, urls: urls, ids: ids)
    }

    private func item(_ action: Selector) -> NSMenuItem {
        NSMenuItem(title: "", action: action, keyEquivalent: Self.deleteKey)
    }

    /// The key the ⌫ key actually produces: `NSDeleteCharacter` (0x7F), **not** `NSBackspaceCharacter`
    /// (0x08). Written as a value here as well, because the two spellings look identical in a menu and
    /// have been confused twice (593 shipped `\u{8}` and the shortcut never fired).
    private static let deleteKey = String(UnicodeScalar(NSDeleteCharacter)!)

    // MARK: - 1. menu

    func testTheFileMenuCarriesBothShortcuts() throws {
        _ = NSApplication.shared
        let menu = MainMenu.build()
        let file = try XCTUnwrap(menu.items.first { $0.submenu?.title == "文件" }?.submenu,
                                 "没有「文件」菜单")

        let deleteItem = try XCTUnwrap(
            file.items.first { $0.action == #selector(EditorWindowController.removeAndDeleteAction(_:)) },
            "文件菜单缺「移出并删除…」")
        let removeItem = try XCTUnwrap(
            file.items.first { $0.action == #selector(EditorWindowController.removeFromLibraryAction(_:)) },
            "文件菜单缺「移出照片库」")

        XCTAssertEqual(deleteItem.title, MissingFileText.removeAndDeleteMenuTitle)
        XCTAssertEqual(removeItem.title, MissingFileText.removeMenuTitle)
        XCTAssertEqual(deleteItem.keyEquivalent, Self.deleteKey)
        XCTAssertEqual(removeItem.keyEquivalent, Self.deleteKey)
        XCTAssertNotEqual(deleteItem.keyEquivalent, String(UnicodeScalar(NSBackspaceCharacter)!),
                          "⌫ 不是 Backspace：菜单写 \\u{8} 的时候快捷键一次都不会触发")
        XCTAssertEqual(Self.deleteKey.unicodeScalars.first?.value, 0x7F, "NSDeleteCharacter 就是 0x7F")
        XCTAssertTrue(deleteItem.keyEquivalentModifierMask.isEmpty, "⌫ 必须没有修饰键")
        XCTAssertEqual(removeItem.keyEquivalentModifierMask, [.command], "⌘⌫ 必须带 command")

        let deleteIndex = try XCTUnwrap(file.items.firstIndex(of: deleteItem))
        let removeIndex = try XCTUnwrap(file.items.firstIndex(of: removeItem))
        let thumbnailIndex = try XCTUnwrap(
            file.items.firstIndex { $0.action == #selector(EditorWindowController.updateThumbnailAction(_:)) },
            "文件菜单缺「更新缩略图」参照物")
        XCTAssertGreaterThan(deleteIndex, thumbnailIndex, "两项都要排在「更新缩略图」之后")
        XCTAssertEqual(removeIndex, deleteIndex + 1, "破坏性的 ⌫ 在上，⌘⌫ 紧接在下")
        XCTAssertTrue(file.items[deleteIndex - 1].isSeparatorItem, "两项前要有一条分隔线")
    }

    // MARK: - 2. guard

    func testTheItemsAreGreyWithoutASelection() throws {
        // Empty library (nothing open at all): both rows are grey.
        let empty = EditorWindowController(size: NSSize(width: 900, height: 600))
        XCTAssertFalse(empty.validateMenuItem(item(#selector(EditorWindowController.removeAndDeleteAction(_:)))))
        XCTAssertFalse(empty.validateMenuItem(item(#selector(EditorWindowController.removeFromLibraryAction(_:)))))

        let fixture = try makeLibrary(rawCount: 0, dummyCount: 1)
        let controller = fixture.controller
        let id = try XCTUnwrap(fixture.ids.first)

        let deleteItem = item(#selector(EditorWindowController.removeAndDeleteAction(_:)))
        let removeItem = item(#selector(EditorWindowController.removeFromLibraryAction(_:)))

        // A library with a photo, but no selection and no anchor: grey.
        controller.session.setSelection([], anchor: nil)
        XCTAssertTrue(controller.session.metadataTargetIDs.isEmpty)
        XCTAssertFalse(controller.validateMenuItem(deleteItem))
        XCTAssertFalse(controller.validateMenuItem(removeItem))

        // A selection: enabled.
        controller.session.selectOnly(id)
        XCTAssertTrue(controller.validateMenuItem(deleteItem))
        XCTAssertTrue(controller.validateMenuItem(removeItem))

        // A text editor owns the keyboard: grey again (bare ⌫ belongs to the field).
        let window = try XCTUnwrap(controller.window)
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        textView.isEditable = true
        window.contentView?.addSubview(textView)
        XCTAssertTrue(window.makeFirstResponder(textView))
        XCTAssertTrue(controller.isTextEditing)
        XCTAssertFalse(controller.validateMenuItem(deleteItem))
        XCTAssertFalse(controller.validateMenuItem(removeItem))

        XCTAssertTrue(window.makeFirstResponder(controller.rootView))
        XCTAssertFalse(controller.isTextEditing)
        XCTAssertTrue(controller.validateMenuItem(deleteItem))
        XCTAssertTrue(controller.validateMenuItem(removeItem))
    }

    // MARK: - 3. ⌘⌫ keeps the file

    func testRemoveFromLibraryKeepsTheFile() throws {
        let fixture = try makeLibrary(rawCount: 2, dummyCount: 0)
        let controller = fixture.controller
        let session = controller.session
        let ids = Array(fixture.ids.prefix(2))
        session.setSelection(Set(ids), anchor: ids[0])
        XCTAssertEqual(session.assets.count, 2)

        controller.removeFromLibraryAction(nil)

        XCTAssertEqual(session.assets.count, 0, "两条记录都应从库中移出")
        for url in fixture.urls {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path),
                          "⌘⌫ 不许动磁盘上的原文件: \(url.lastPathComponent)")
        }

        session.reload()
        XCTAssertTrue(session.selection.isDisjoint(with: Set(ids)), "reload 之后 selection 不含它们")
    }

    // MARK: - 4. ⌫ confirms first, ⌘⌫ never asks

    func testDeleteConfirmsBeforeItTouchesAnything() throws {
        let fixture = try makeLibrary(rawCount: 2, dummyCount: 1)
        let controller = fixture.controller
        let session = controller.session
        let rawIDs = Array(fixture.ids.prefix(2))
        let rawURLs = Array(fixture.urls.prefix(2))
        let dummyID = fixture.ids[2]
        let dummyURL = fixture.urls[2]

        let deleteItem = item(#selector(EditorWindowController.removeAndDeleteAction(_:)))
        let removeItem = item(#selector(EditorWindowController.removeFromLibraryAction(_:)))

        // ① No before the user says yes: the action must call the confirmation exactly once and
        //    leave every row and every file where it was.
        session.setSelection(Set(rawIDs), anchor: rawIDs[0])
        var asked = 0
        MissingFilesActions.confirmOverride = { count, files in
            asked += 1
            XCTAssertEqual(count, 2)
            XCTAssertEqual(files, 2)
            return false
        }
        controller.removeAndDeleteAction(nil)

        XCTAssertEqual(asked, 1, "⌫ 必须先问且只问一次")
        XCTAssertEqual(session.assets.count, 3)
        XCTAssertTrue(rawIDs.allSatisfy { id in session.assets.contains { $0.id == id } })
        for url in rawURLs {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "取消后文件必须原地不动")
        }

        // ② Yes: the one existing implementation recycles both files, then removes the rows. The
        //    recycle closure is injected so the test does not really empty the Trash.
        var recycled: [URL] = []
        var confirmed = 0
        MissingFilesActions.confirmOverride = { count, files in
            confirmed += 1
            XCTAssertEqual(count, 2)
            XCTAssertEqual(files, 2)
            return true
        }
        let outcome = MissingFilesActions.removeAndDelete(rawIDs, session: session, window: nil,
                                                          recycle: { recycled.append($0) })

        XCTAssertEqual(confirmed, 1)
        XCTAssertEqual(outcome?.filesTrashed, 2)
        XCTAssertEqual(Set(recycled), Set(rawURLs), "两个原文件各被 recycle 一次")
        XCTAssertEqual(session.assets.count, 1, "只剩那条 dummy")
        XCTAssertEqual(session.assets.first?.id, dummyID)
        for url in rawURLs {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "recycle 是注入的，不真删")
        }

        // ③ After the override is gone, ⌘⌫ must not call it at all: zero panels on this path.
        MissingFilesActions.confirmOverride = nil
        var panelCalls = 0
        MissingFilesActions.confirmOverride = { _, _ in
            panelCalls += 1
            return true
        }
        session.selectOnly(dummyID)
        XCTAssertTrue(controller.validateMenuItem(removeItem))
        controller.removeFromLibraryAction(nil)

        XCTAssertEqual(panelCalls, 0, "⌘⌫ 一次弹窗都没有")
        XCTAssertTrue(session.assets.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dummyURL.path), "⌘⌫ 只移条目，不动文件")

        // Sanity: the delete row was enabled all along (the reverse gate lives outside this file).
        session.selectOnly("gone")
        XCTAssertFalse(controller.validateMenuItem(deleteItem))
    }
}
