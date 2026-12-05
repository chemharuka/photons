import XCTest
import AppKit
import CoreGraphics
import ImageIO
import QuartzCore
import PhotonsCatalog
import PhotonsCore
@testable import PhotonsUI

/// 600 — 换照片时上一张的缓存画布留在屏幕上，直到新图首帧才消失。
///
/// 用户口径（2026-12-05）：「打开横拍照片，回到网格视图，再双击打开竖拍照片，此时横拍照片的缓存
/// 还在画布上，要等竖拍照片加载完才消失」。
///
/// The defect is not the direct loupe→loupe switch (258 covers that). It is the **grid round trip**:
/// the first click of the double-click selects B while the grid is on screen, so the dispatched
/// observation moves the identity there. That turn begins the matte cover, but
/// `cancelPendingFrames`' teardown (the grid is not the loupe) removes it in the same turn. Opening
/// the loupe afterwards reaches `scheduleRender` with `renderedPhoto` already B, so the identity
/// guard returns without covering the `CAMetalLayer`'s last drawable — A stays on screen until B's
/// first present.
@MainActor
final class PhotoSwitchCover600Tests: XCTestCase {

    private var workDir: URL!
    private var windows: [NSWindow] = []

    override func setUpWithError() throws {
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("photons-cover-600-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        LoupeController.keepsThePreviousFrameOnSwitch = false
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
        if let workDir { try? FileManager.default.removeItem(at: workDir) }
        workDir = nil
        super.tearDown()
    }

    // MARK: - fixtures and window (373 / 533 shapes)

    private func fixture(_ name: String) throws -> URL {
        var candidates: [String] = []
        if let env = ProcessInfo.processInfo.environment["PHOTONS_TEST_RAW"], !env.isEmpty {
            candidates.append(NSString(string: env).expandingTildeInPath)
        }
        candidates.append(NSString(string: "~/Desktop/test/\(name)").expandingTildeInPath)
        for candidate in candidates where FileManager.default.isReadableFile(atPath: candidate) {
            if candidate.hasSuffix(name) { return URL(fileURLWithPath: candidate) }
        }
        throw XCTSkip("no RAW fixture \(name); set PHOTONS_TEST_RAW")
    }

    private func pump(_ seconds: TimeInterval = 0.005) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @discardableResult
    private func waitFor(_ timeout: TimeInterval = 90, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return true }
            pump()
        }
        return condition()
    }

    private func pixelSize(of url: URL) throws -> ImageSize {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let properties = try XCTUnwrap(
            CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        return ImageSize(width: try XCTUnwrap(properties[kCGImagePropertyPixelWidth] as? Int),
                         height: try XCTUnwrap(properties[kCGImagePropertyPixelHeight] as? Int))
    }

    private func orientation(of url: URL) throws -> Int {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let properties = try XCTUnwrap(
            CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        return (properties[kCGImagePropertyOrientation] as? Int) ?? 1
    }

    private func makeLibrary(files: [URL]) throws -> (package: URL, assets: [Asset]) {
        let package = workDir.appendingPathComponent("Cover600.\(LibraryLayout.packageExtension)")
        let catalog = try Catalog.create(at: package)
        let source = workDir.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let root = try catalog.ensureRoot(for: source, mode: .reference)

        var ids: [String] = []
        for (index, file) in files.enumerated() {
            let name = "cover600-\(index).dng"
            let destination = source.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: file)
            let stored = try pixelSize(of: file)
            let orientation = try orientation(of: file)
            let size = (5...8).contains(orientation)
                ? ImageSize(width: stored.height, height: stored.width) : stored
            let byteSize = (try FileManager.default.attributesOfItem(atPath: file.path)[.size]
                as? NSNumber)?.intValue ?? 1
            let id = UUID().uuidString
            ids.append(id)
            try catalog.dbQueue.write { db in
                try db.execute(sql: """
                    INSERT INTO assets (id, source_root_id, rel_path, filename, ext, kind, size, mtime,
                                        content_hash, width, height, camera_make, camera_model, lens,
                                        imported_at, missing)
                    VALUES ('\(id)', '\(root.id)', '\(name)', '\(name)', 'dng', 'raw', \(byteSize), 0,
                            '\(UUID().uuidString)',
                            \(size.width), \(size.height),
                            'Leica Camera AG', 'Leica SL3', 'Vario-Elmarit-SL 24-90',
                            '2026-12-05T00:00:00Z', 0)
                    """)
            }
        }
        let assets = try ids.map { try XCTUnwrap(try catalog.asset(id: $0)) }
        return (package, assets)
    }

    private func makeEditor(files: [URL]) throws -> (EditorWindowController, [Asset]) {
        let library = try makeLibrary(files: files)
        _ = NSApplication.shared
        let editor = EditorWindowController(size: NSSize(width: 1200, height: 800))
        windows.append(try XCTUnwrap(editor.window))
        try editor.openLibrary(at: library.package)
        TestWindows.show(editor.window)
        editor.window?.contentView?.layoutSubtreeIfNeeded()
        editor.rootView.needsLayout = true
        editor.rootView.layoutSubtreeIfNeeded()
        pump(0.05)
        return (editor, editor.session.assets)
    }

    private func identity(_ asset: Asset) -> String { "\(asset.contentHash)|\(asset.id)" }

    // MARK: - the observation

    private struct Row {
        let ms: Double
        let presented: String?
        let covered: Bool
        let content: String
        let texture: ObjectIdentifier?
        let placeholder: String?
        let firstFrameContent: String

        /// The invariant of the first 50 ms: the layer may still own A's texture (the switch
        /// deliberately keeps it alive until the next present recycles it), but only while the matte
        /// covers it — or after B's own present replaced it. `presentedPhoto` must never name A.
        func hidesThePreviousPhoto(oldPhoto: String, oldTexture: ObjectIdentifier?,
                                   newPhoto: String) -> Bool {
            guard presented != oldPhoto else { return false }
            if presented == newPhoto { return true }
            if texture != oldTexture { return true }
            return covered
        }

        var line: String {
            String(format: "%6.2f ms · presented %@ · cover %@ · content %@ · tex %@"
                   + " · ph %@ · firstFrame %@",
                   ms,
                   presented ?? "nil",
                   covered ? "yes" : "no",
                   content,
                   texture.map { String(describing: $0) } ?? "nil",
                   placeholder ?? "nil",
                   firstFrameContent)
        }
    }

    private func sample(_ loupe: LoupeController, startedAt: CFTimeInterval) -> Row {
        Row(ms: (CACurrentMediaTime() - startedAt) * 1000,
            presented: loupe.currentPresentedPhotoForTesting,
            covered: loupe.isCanvasCoveredForTesting,
            content: loupe.presentationContentForTesting,
            texture: loupe.currentCanvasTextureIDForTesting,
            placeholder: loupe.currentPlaceholderPhotoForTesting,
            firstFrameContent: loupe.firstFrameContent.rawValue)
    }

    private struct SwitchTrace {
        let rows: [Row]
        let oldPhoto: String
        let newPhoto: String
        let oldTexture: ObjectIdentifier?

        var violations: [Row] {
            rows.filter {
                !$0.hidesThePreviousPhoto(oldPhoto: oldPhoto, oldTexture: oldTexture,
                                          newPhoto: newPhoto)
            }
        }

        func failureMessage(_ loupe: LoupeController, suffix: String = "") -> String {
            "600 ① — within 50 ms of the switch the canvas still shows A's cached picture "
                + "(presented \(loupe.currentPresentedPhotoForTesting ?? "nil"), "
                + "cover \(loupe.isCanvasCoveredForTesting), texture changed "
                + "\(loupe.currentCanvasTextureIDForTesting != oldTexture))"
                + suffix + "; rows: " + rows.map(\.line).joined(separator: " | ")
        }
    }

    /// The user's path: A is on the loupe, back to the grid, the first click selects B there (the
    /// dispatched observation runs while the grid is still on screen), then the double-click opens B.
    /// Returns the samples taken from the open for 50 ms (or until B presents).
    private func switchThroughTheGrid(_ editor: EditorWindowController, from a: Asset, to b: Asset,
                                      renderAllowed: Bool = false) throws -> SwitchTrace {
        let loupe = editor.rootView.loupeController
        let session = editor.session

        session.selectOnly(a.id)
        pump(0.05)
        session.mode = .loupe
        editor.rootView.showModule(for: .loupe)
        XCTAssertTrue(waitFor(90) { loupe.currentPresentedPhotoForTesting == identity(a) },
                      "A never presented")
        let oldTexture = try XCTUnwrap(loupe.currentCanvasTextureIDForTesting,
                                       "A presented without a canvas texture")

        session.mode = .grid
        editor.rootView.showModule(for: .grid)
        pump(0.2)

        // The first click of the double-click. No render is needed to move the identity.
        session.selectOnly(b.id)
        pump(0.2)
        XCTAssertEqual(loupe.currentRenderedPhotoForTesting, identity(b),
                       "the grid selection did not move the identity")

        // The 50 ms window is measured from the open; A's frame must already be covered then.
        loupe.autoRenderEnabled = renderAllowed
        let oldPhoto = identity(a), newPhoto = identity(b)
        let started = CACurrentMediaTime()
        session.activate(b.id)
        editor.rootView.showModule(for: .loupe)

        var rows: [Row] = []
        let deadline = Date().addingTimeInterval(0.05)
        repeat {
            let row = sample(loupe, startedAt: started)
            rows.append(row)
            if row.presented == newPhoto { break }
            pump(0.002)
        } while Date() < deadline
        for (index, row) in rows.enumerated() {
            print("600 \(a.filename)→\(b.filename) row \(index): \(row.line)")
        }
        XCTAssertFalse(rows.isEmpty, "the switch produced no sample")
        return SwitchTrace(rows: rows, oldPhoto: oldPhoto, newPhoto: newPhoto,
                           oldTexture: oldTexture)
    }

    private func assert600Invariant(_ trace: SwitchTrace, _ loupe: LoupeController,
                                    file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(trace.rows.contains { $0.presented == trace.oldPhoto },
                       "presentedPhoto still names the previous photo",
                       file: file, line: line)
        XCTAssertFalse(trace.rows.contains { $0.firstFrameContent == "previousPhoto" },
                       "the first frame was recorded as the previous photo",
                       file: file, line: line)
        XCTAssertTrue(trace.violations.isEmpty, trace.failureMessage(loupe),
                      file: file, line: line)
    }

    // MARK: - ① 横 → 竖

    func test600LandscapeToPortraitCoversThePreviousDrawableImmediately() throws {
        let landscape = try fixture("L1030433.dng")
        let portrait = try fixture("L1030437.dng")
        let (editor, assets) = try makeEditor(files: [landscape, portrait])
        let trace = try switchThroughTheGrid(editor, from: assets[0], to: assets[1])
        assert600Invariant(trace, editor.rootView.loupeController)
    }

    // MARK: - ② 竖 → 横

    func test600PortraitToLandscapeCoversThePreviousDrawableImmediately() throws {
        let portrait = try fixture("L1030437.dng")
        let landscape = try fixture("L1030433.dng")
        let (editor, assets) = try makeEditor(files: [portrait, landscape])
        let trace = try switchThroughTheGrid(editor, from: assets[0], to: assets[1])
        assert600Invariant(trace, editor.rootView.loupeController)
    }

    // MARK: - ③ B 的首帧上屏后盖层必须撤掉

    func test600TheNewPhotosFirstFrameEndsTheCover() throws {
        let landscape = try fixture("L1030433.dng")
        let portrait = try fixture("L1030437.dng")
        let (editor, assets) = try makeEditor(files: [landscape, portrait])
        let loupe = editor.rootView.loupeController
        let b = assets[1]
        let trace = try switchThroughTheGrid(editor, from: assets[0], to: b, renderAllowed: false)
        assert600Invariant(trace, loupe)
        let oldTexture = try XCTUnwrap(trace.oldTexture)
        // Continue from the covered state: let B render and present.
        loupe.autoRenderEnabled = true
        loupe.scheduleRender()
        XCTAssertTrue(waitFor(180) { loupe.currentPresentedPhotoForTesting == identity(b) },
                      "B never presented (last error: \(loupe.lastPresentError ?? "—"))")
        XCTAssertFalse(loupe.isCanvasCoveredForTesting,
                       "the cover outlived B's first frame")
        XCTAssertNotEqual(loupe.currentCanvasTextureIDForTesting, oldTexture,
                          "the canvas texture is still the previous photo's")
        XCTAssertEqual(loupe.presentationContentForTesting.hasPrefix("frame("), true,
                       "the presentation is not B's frame: \(loupe.presentationContentForTesting)")
        XCTAssertNotEqual(loupe.firstFrameContent, .previousPhoto,
                          "the first frame was recorded as the previous photo")
    }

    // MARK: - ④ 反向门

    /// With `keepsThePreviousFrameOnSwitch` on, the returned loupe must leave A's drawable uncovered —
    /// exactly what ① rejects. The failure message quotes ①'s own assertion.
    func test600ReverseGateKeepsThePreviousFrameOnSwitch() throws {
        let landscape = try fixture("L1030433.dng")
        let portrait = try fixture("L1030437.dng")
        let (editor, assets) = try makeEditor(files: [landscape, portrait])
        let loupe = editor.rootView.loupeController

        LoupeController.keepsThePreviousFrameOnSwitch = true
        let trace = try switchThroughTheGrid(editor, from: assets[0], to: assets[1])
        print("600 ④ reverse gate · violations \(trace.violations.count)/\(trace.rows.count)")
        XCTAssertFalse(trace.violations.isEmpty,
                       trace.failureMessage(loupe, suffix: " — the reverse gate did not reproduce it"))
    }
}
