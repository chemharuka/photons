import XCTest
import AppKit
import CoreGraphics
import ImageIO
import QuartzCore
import PhotonsCatalog
import PhotonsCore
@testable import PhotonsUI

/// **591 — 应用引导线后，画布上仍是旧文档的真帧；1920 stand-in 没装上，缩放于是硬切。**
///
/// 用户口径：「修复bug：应用引导线后，1920px渲染没生效，导致缩放时没有动画」。
///
/// 这条链现在是：引导线写入 → `session.applyEdit`/`commitEdit`（一行历史）→ 编辑观察者 →
/// `warmAnchorHDPreview()`。写入本身是对的（311：新的 1920 文件会生成），缺口在**画布**：
/// 583 的纹理桥按文档 digest 正确地拒绝旧帧，而「退到 stand-in 过渡」要求画布上真的有一张
/// stand-in；`installFirstFramePlaceholder` 的旧否决又只问「这张照片有没有帧」，不问
/// **哪一个文档**，于是那张新 1920 文件即使落盘也永远装不上去。
///
/// 四条断言：
///   ① 引导线写入后，新文档 key 的 1920 文件在 20 s 内落盘（第 0 步 a 的正向化）；
///   ② 它会作为 stand-in **盖在旧文档的真帧之上**，位图长边 1920，`presentation` 是 placeholder，
///      矩形按**新文档**几何算；
///   ③ 紧接着换档：`standInBridgeArmedCount` +1，`zoomBridgeArmedCount` 不增（583 仍拒绝），
///      180 ms 后矩形落在无动画路径的 snap rect 上；
///   ④ 反向门：`installsStandInAfterCommit = false` 时 ② 的红，还原后复绿。
///
/// 真 RAW、真 renderer、真 window：fixture 是用户点名的 `L1030433.dng`，写入走真实 session，
/// 不是 mock 文档。
@MainActor
final class StandInAfterCommit591Tests: XCTestCase {

    private var workDir: URL!
    private var windows: [NSWindow] = []
    private var cacheDirs: [URL] = []

    override func setUpWithError() throws {
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("photons-591-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        LoupeController.installsStandInAfterCommit = true
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
        for dir in cacheDirs { try? FileManager.default.removeItem(at: dir) }
        cacheDirs.removeAll()
        if let workDir { try? FileManager.default.removeItem(at: workDir) }
        workDir = nil
        super.tearDown()
    }

    // MARK: - fixtures (the real library + window shape the stand-in suites use)

    private func rawFixture() throws -> URL {
        var candidates: [String] = []
        if let env = ProcessInfo.processInfo.environment["PHOTONS_TEST_RAW"], !env.isEmpty {
            candidates.append(NSString(string: env).expandingTildeInPath)
        }
        candidates.append(NSString(string: "~/Desktop/test/L1030433.dng").expandingTildeInPath)
        for candidate in candidates where FileManager.default.isReadableFile(atPath: candidate) {
            return URL(fileURLWithPath: candidate)
        }
        throw XCTSkip("no RAW fixture; set PHOTONS_TEST_RAW")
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

    private struct Library {
        let package: URL
        let assets: [Asset]
    }

    private func makeLibrary(files: [URL]) throws -> Library {
        _ = NSApplication.shared
        let package = workDir.appendingPathComponent("StandIn591.\(LibraryLayout.packageExtension)")
        let catalog = try Catalog.create(at: package)
        let source = workDir.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let root = try catalog.ensureRoot(for: source, mode: .reference)

        var ids: [String] = []
        for (index, file) in files.enumerated() {
            let name = "standin591-\(index).dng"
            let destination = source.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: file)
            let size = try pixelSize(of: file)
            let bytes = (try FileManager.default.attributesOfItem(atPath: file.path)[.size]
                as? NSNumber)?.intValue ?? 1
            let id = UUID().uuidString
            ids.append(id)
            try catalog.dbQueue.write { db in
                try db.execute(sql: """
                    INSERT INTO assets (id, source_root_id, rel_path, filename, ext, kind, size, mtime,
                                        content_hash, width, height, camera_make, camera_model, lens,
                                        imported_at, missing)
                    VALUES ('\(id)', '\(root.id)', '\(name)', '\(name)', 'dng', 'raw', \(bytes), 0,
                            '\(UUID().uuidString)',
                            \(size.width), \(size.height),
                            'Leica Camera AG', 'Leica SL3', 'Vario-Elmarit-SL 24-90',
                            '2026-12-05T00:00:00Z', 0)
                    """)
            }
        }
        let assets = try ids.map { try XCTUnwrap(try catalog.asset(id: $0)) }
        return Library(package: package, assets: assets)
    }

    /// The loupe already being the visible module: no grid layout pass with the assets, so the only
    /// thumbnails on disk are the ones the commit writes (the 533/311 setup).
    private func makeEditor(files: [URL]) throws -> (EditorWindowController, Library) {
        let library = try makeLibrary(files: files)
        let cacheDirectory = LibraryLayout(packageURL: library.package).cacheDirectory
        try? FileManager.default.removeItem(at: cacheDirectory)
        cacheDirs.append(cacheDirectory)

        let editor = EditorWindowController(size: NSSize(width: 1200, height: 800))
        windows.append(editor.window!)
        editor.session.mode = .loupe
        editor.rootView.showModule(for: .loupe)
        TestWindows.show(editor.window)
        editor.window?.contentView?.layoutSubtreeIfNeeded()
        try editor.openLibrary(at: library.package)
        editor.rootView.needsLayout = true
        editor.window?.contentView?.layoutSubtreeIfNeeded()
        editor.rootView.layoutSubtreeIfNeeded()
        pump(0.05)
        return (editor, library)
    }

    private func pixelSize(of url: URL) throws -> ImageSize {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let properties = try XCTUnwrap(
            CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        return ImageSize(width: try XCTUnwrap(properties[kCGImagePropertyPixelWidth] as? Int),
                         height: try XCTUnwrap(properties[kCGImagePropertyPixelHeight] as? Int))
    }

    private func identity(_ asset: Asset) -> String { "\(asset.contentHash)|\(asset.id)" }

    private func cacheExists(_ key: ThumbKey, _ editor: EditorWindowController) -> Bool {
        editor.session.thumbnailCache?.exists(key) ?? false
    }

    // MARK: - the user's path

    /// Open the photo and wait until a **real frame of it** owns the canvas. That frame is what the
    /// commit supersedes; turning auto-render off here keeps it on the layer (the reported moment)
    /// while the 1920 warm still runs on the provider's own queue.
    private func openOnAFrame(_ editor: EditorWindowController, _ asset: Asset)
        throws -> LoupeController {
        let loupe = editor.rootView.loupeController
        let photo = identity(asset)
        // Let the 539 background warm finish first: activating while that decode owns the queue is a
        // scheduling race (the same reason the other stand-in suites do their fixture warm before the
        // open), and this test is about the commit's stand-in, not about joining a prewarm.
        _ = waitFor(60) { !loupe.isV9Prewarming }
        editor.session.activate(asset.id)
        loupe.scheduleRender()
        XCTAssertTrue(waitFor(90) { loupe.lastFrame != nil }, "the first frame never arrived")
        // The **whole-picture** rung, not the 434 backdrop: the frame this commit supersedes must be
        // the document's real pixels (583's bridge reads `lastFrame.edit`).
        XCTAssertTrue(waitFor(180) {
            loupe.framePresentLog.contains {
                $0.photo == photo && !$0.fromCanvasCache
                    && $0.decodeScale >= DecodeLadder.fullScale - 1e-4
            }
        }, "the photo's full rung never reached the layer")
        XCTAssertTrue(waitFor(120) { !loupe.viewportRenderInFlight }, "the camera never quiesced")
        pump(0.3)
        loupe.autoRenderEnabled = false
        return loupe
    }

    /// The guide-line door's document half: perspective + the auto crop, **one** `applyEdit` and one
    /// history row (`writeGuideLineSolution`'s write). The crop is asymmetric so "the new document"
    /// cannot be mistaken for the old one by aspect alone.
    @discardableResult
    private func commitGuideLine(_ session: CatalogSession) -> EditModel {
        let before = session.edit
        session.applyEdit { edit in
            edit.geometry.perspectiveVertical = 9
            edit.geometry.perspectiveHorizontal = -6
            // The auto crop trims top/bottom only, so the HD render's **long edge stays 1920** (the
            // producer scales the decoded photo to 1920 and then applies the document's crop; a crop
            // that also narrows the long side would make the file 1666 px and the acceptance's
            // "long edge 1920" unreadable).
            edit.geometry.crop = NormalizedRect(x: 0, y: 0.05, width: 1, height: 0.90)
        }
        XCTAssertNotEqual(session.edit, before, "the guide-line write did not move the document")
        XCTAssertTrue(session.commitEdit(label: "引导线", coalesce: false),
                      "the guide-line write did not commit one history row")
        return session.edit
    }

    // MARK: - ① the file lands

    func testThe1920FileLandsForTheGuideDocument() throws {
        let (editor, library) = try makeEditor(files: [try rawFixture()])
        let asset = library.assets[0]
        let cache = try XCTUnwrap(editor.session.thumbnailCache)
        let provider = ThumbnailProvider.shared(for: cache)
        let loupe = try openOnAFrame(editor, asset)

        let requestsBefore = provider.stats.warmRequests
        let document = commitGuideLine(editor.session)
        let key = ThumbnailProvider.hdJPEGKey(for: asset, document: document)
        XCTAssertFalse(cache.exists(key), "the test is not cold: the new document's file is already there")

        let started = CACurrentMediaTime()
        let landed = waitFor(20) { cache.exists(key) }
        let elapsedMs = (CACurrentMediaTime() - started) * 1000
        print(String(format: "591 ① · file on disk %@ after %.0f ms · warmRequests +%d"
                     + " · per-key %d · content %@",
                     landed ? "yes" : "NEVER", elapsedMs,
                     provider.stats.warmRequests - requestsBefore,
                     provider.stats.warmRequestsByDigest[key.digest] ?? 0,
                     loupe.presentationContentForTesting))

        XCTAssertTrue(landed, "the guide-line document's 1920 file never landed (20 s bound)")
        XCTAssertGreaterThan(provider.stats.warmRequests - requestsBefore, 0,
                             "nothing asked the provider for the new document's 1920 file")
        XCTAssertGreaterThanOrEqual(provider.stats.warmRequestsByDigest[key.digest] ?? 0, 1,
                                    "the new document's key was never the warm target")
    }

    // MARK: - ② the stand-in covers the stale frame

    func testTheStandInIsInstalledOverTheStaleFrame() throws {
        let (editor, library) = try makeEditor(files: [try rawFixture()])
        let asset = library.assets[0]
        let loupe = try openOnAFrame(editor, asset)
        let photo = identity(asset)

        XCTAssertFalse(loupe.presentationContentForTesting.hasPrefix("placeholder("),
                       "the test did not start on the old document's real frame")
        let document = commitGuideLine(editor.session)

        let installed = waitFor(25) {
            loupe.firstFramePlaceholderVisible
                && loupe.currentPlaceholderPhotoForTesting == photo
                && (loupe.firstFramePlaceholderPixels.map { max($0.width, $0.height) } ?? 0) == 1920
        }
        let pixels = loupe.firstFramePlaceholderPixels
        print("591 ② · installed \(installed) · \(loupe.presentationContentForTesting)"
              + " · pixels \(pixels.map { "\($0.width)×\($0.height)" } ?? "nil")"
              + " · installed doc digest \(loupe.firstFramePlaceholderDocumentDigest ?? "nil")"
              + " · committed doc digest \(ThumbnailProvider.hdJPEGKey(for: asset, document: document).digest)")

        XCTAssertTrue(installed, "the 1920 stand-in was never installed over the stale frame")
        XCTAssertEqual(loupe.currentPlaceholderPhotoForTesting, photo)
        XCTAssertEqual(pixels.map { max($0.width, $0.height) }, 1920)
        XCTAssertTrue(loupe.presentationContentForTesting.hasPrefix("placeholder("),
                      "presentation is \(loupe.presentationContentForTesting), not a placeholder")

        let rect = loupe.placeholderRectForTesting
        let expected = loupe.placeholderContentRectForTesting(state: loupe.viewState)
        print(String(format: "591 ② · rect %.2f,%.2f %.2f×%.2f · expected %.2f,%.2f %.2f×%.2f",
                     rect.minX, rect.minY, rect.width, rect.height,
                     expected.minX, expected.minY, expected.width, expected.height))
        XCTAssertEqual(rect.minX, expected.minX, accuracy: 0.5)
        XCTAssertEqual(rect.minY, expected.minY, accuracy: 0.5)
        XCTAssertEqual(rect.width, expected.width, accuracy: 0.5)
        XCTAssertEqual(rect.height, expected.height, accuracy: 0.5)
    }

    // MARK: - ③ a stop change after the commit animates on the stand-in

    func testAZoomAfterTheCommitAnimates() throws {
        let (editor, library) = try makeEditor(files: [try rawFixture()])
        let asset = library.assets[0]
        let loupe = try openOnAFrame(editor, asset)
        let photo = identity(asset)
        commitGuideLine(editor.session)

        XCTAssertTrue(waitFor(25) {
            loupe.firstFramePlaceholderVisible
                && loupe.currentPlaceholderPhotoForTesting == photo
                && (loupe.firstFramePlaceholderPixels.map { max($0.width, $0.height) } ?? 0) == 1920
        }, "no 1920 stand-in to animate (content \(loupe.presentationContentForTesting))")

        let standInBefore = loupe.standInBridgeArmedCount
        let textureBefore = loupe.zoomBridgeArmedCount
        let refusalsBefore = loupe.zoomBridgeStaleDocumentRefusals

        // fit → 100 %: a scale change on a canvas whose frame is the **previous** document's.
        loupe.zoom(to: 1.0)
        pump(0.02)

        let standInDelta = loupe.standInBridgeArmedCount - standInBefore
        let textureDelta = loupe.zoomBridgeArmedCount - textureBefore
        let refusalDelta = loupe.zoomBridgeStaleDocumentRefusals - refusalsBefore
        print("591 ③ · stand-in bridges +\(standInDelta) · texture bridges +\(textureDelta)"
              + " · stale-document refusals +\(refusalDelta)"
              + " · content \(loupe.presentationContentForTesting)")

        XCTAssertEqual(standInDelta, 1, "the stop change did not animate on the 1920 stand-in")
        XCTAssertEqual(textureDelta, 0, "583's texture bridge armed on the stale document")
        XCTAssertEqual(refusalDelta, 1, "the texture bridge did not refuse the stale document")

        let target = loupe.placeholderContentRectForTesting(state: loupe.viewState)
        pump(0.25)
        let landed = loupe.placeholderRectForTesting
        print(String(format: "591 ③ · after 180 ms %.2f,%.2f %.2f×%.2f · snap %.2f,%.2f %.2f×%.2f",
                     landed.minX, landed.minY, landed.width, landed.height,
                     target.minX, target.minY, target.width, target.height))
        XCTAssertEqual(landed.minX, target.minX, accuracy: 0.5)
        XCTAssertEqual(landed.minY, target.minY, accuracy: 0.5)
        XCTAssertEqual(landed.width, target.width, accuracy: 0.5)
        XCTAssertEqual(landed.height, target.height, accuracy: 0.5)
    }

    // MARK: - ④ reverse gate

    /// With the 591 gate off, `installFirstFramePlaceholder` is the pre-fix veto again: the photo's
    /// old frame is on the canvas, so the new document's stand-in is refused — ②'s assertion goes red.
    /// Restoring the shipping value installs it, so the red is caused by the gate and nothing else.
    func testReverseGateWithoutTheCommitInstallKeepsTheOldFrame() throws {
        let (editor, library) = try makeEditor(files: [try rawFixture()])
        let asset = library.assets[0]
        let loupe = try openOnAFrame(editor, asset)
        let photo = identity(asset)

        LoupeController.installsStandInAfterCommit = false
        let refusedBefore = loupe.standinRefusedAfterPresented
        let document = commitGuideLine(editor.session)
        let key = ThumbnailProvider.hdJPEGKey(for: asset, document: document)
        // The warm still runs (the file is not what this gate is about); the **install** is refused.
        XCTAssertTrue(waitFor(20) { cacheExists(key, editor) },
                      "the reverse gate is not a race: the new document's file never landed")
        pump(0.5)
        print("591 ④ off · content \(loupe.presentationContentForTesting)"
              + " · placeholder \(loupe.firstFramePlaceholderVisible)"
              + " · refusedAfterPresented +\(loupe.standinRefusedAfterPresented - refusedBefore)")
        XCTAssertFalse(loupe.firstFramePlaceholderVisible,
                       "the reverse gate still installed a stand-in over the stale frame")
        XCTAssertFalse(loupe.presentationContentForTesting.hasPrefix("placeholder("),
                       "the reverse gate still replaced the stale frame with a placeholder")

        LoupeController.installsStandInAfterCommit = true
        loupe.warmAnchorHDPreview()
        let restored = waitFor(25) {
            loupe.firstFramePlaceholderVisible
                && loupe.currentPlaceholderPhotoForTesting == photo
                && (loupe.firstFramePlaceholderPixels.map { max($0.width, $0.height) } ?? 0) == 1920
        }
        print("591 ④ restored · installed \(restored)"
              + " · content \(loupe.presentationContentForTesting)")
        XCTAssertTrue(restored, "restoring the gate did not install the 1920 stand-in")
        XCTAssertTrue(loupe.presentationContentForTesting.hasPrefix("placeholder("))
    }
}
