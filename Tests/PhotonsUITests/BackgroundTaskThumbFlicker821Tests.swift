import XCTest
import AppKit
import CoreGraphics
import PhotonsCatalog
import PhotonsCore
@testable import PhotonsUI

/// 821 — 后台面板正在跑的任务：进度每跳一次就闪一下缩略图（切图时要闪好几下才落定）。
///
/// The row skips the thumbnail clear/re-request when the task + photo identity is unchanged, and
/// the panel only calls `reloadData()` when the displayed row set changes; progress ticks update the
/// existing cells in place.
@MainActor
final class BackgroundTaskThumbFlicker821Tests: XCTestCase {

    private var workDir: URL!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("photons-flicker821-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        TestWindows.sweep()
        if let workDir { try? FileManager.default.removeItem(at: workDir) }
    }

    // MARK: - fixtures (mirrors BackgroundTaskBars488Tests)

    private func makeCache() throws -> ThumbnailCache {
        try ThumbnailCache(root: workDir.appendingPathComponent("thumbs-\(UUID().uuidString)",
                                                               isDirectory: true))
    }

    private func solidImage(red: CGFloat, green: CGFloat, blue: CGFloat) -> CGImage {
        let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: red, green: green, blue: blue, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        return context.makeImage()!
    }

    private func key(_ hash: String) -> ThumbKey {
        .preview(contentHash: hash, tier: .t256)
    }

    private func makePanel(store: BackgroundTaskStore,
                           source: BackgroundTaskThumbnailSource?) -> BackgroundTasksPopover {
        let panel = BackgroundTasksPopover(store: store, thumbnailSource: source)
        panel.loadViewIfNeeded()
        panel.reload()
        return panel
    }

    private func pump(_ seconds: TimeInterval = 0.25) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func beginRunningTask(in store: BackgroundTaskStore,
                                  title: String = "降噪 8 张",
                                  key: ThumbKey,
                                  assetID: String = "asset-A") -> UUID {
        store.begin(BackgroundTask(kind: .denoise, title: title, total: 8,
                                   currentAssetID: assetID,
                                   currentThumbKey: key.keyString))
    }

    // MARK: - F1

    func testProgressTicksDoNotClearOrReRequestTheThumbnail() throws {
        let cache = try makeCache()
        let keyA = key("821-A-\(UUID().uuidString)")
        try cache.store(image: solidImage(red: 0.9, green: 0.1, blue: 0.1), for: keyA)
        let provider = ThumbnailProvider(cache: cache)
        let source = BackgroundTaskThumbnailSource(provider: { provider })

        let store = BackgroundTaskStore()
        let id = beginRunningTask(in: store, key: keyA)
        let panel = makePanel(store: store, source: source)
        _ = panel.rowThumbnailImageForTesting(at: 0)
        pump(0.2)

        XCTAssertNotNil(panel.rowThumbnailImageForTesting(at: 0), "初始缩略图必须已显示")
        XCTAssertEqual(panel.rowThumbnailKeyForTesting(at: 0), keyA.keyString)
        XCTAssertEqual(panel.rowThumbnailRequestCountForTesting(at: 0), 1)
        XCTAssertEqual(panel.rowThumbnailClearCountForTesting(at: 0), 0)

        for tick in 1...5 {
            store.advance(id: id, completed: tick, currentAssetID: "asset-A")
            panel.reload()
            pump(0.02)
            XCTAssertNotNil(panel.rowThumbnailImageForTesting(at: 0), "tick \(tick)：方块仍有图")
            XCTAssertEqual(panel.rowIsShowingThumbnailPlaceholderForTesting(at: 0), false,
                           "tick \(tick)：不许回占位")
            XCTAssertEqual(panel.rowThumbnailKeyForTesting(at: 0), keyA.keyString,
                           "tick \(tick)：key 仍是 keyA")
            XCTAssertEqual(panel.rowThumbnailRequestCountForTesting(at: 0), 1,
                           "tick \(tick)：不重发缩略图请求")
            XCTAssertEqual(panel.rowThumbnailClearCountForTesting(at: 0), 0,
                           "tick \(tick)：不清图")
        }
    }

    // MARK: - F2

    func testSwitchingToTheNextPhotoClearsOnceAndRequestsOnce() throws {
        let cache = try makeCache()
        let keyA = key("821-A2-\(UUID().uuidString)")
        let keyB = key("821-B2-\(UUID().uuidString)")
        try cache.store(image: solidImage(red: 0.9, green: 0.1, blue: 0.1), for: keyA)
        try cache.store(image: solidImage(red: 0.1, green: 0.1, blue: 0.9), for: keyB)
        let provider = ThumbnailProvider(cache: cache)
        let source = BackgroundTaskThumbnailSource(provider: { provider })

        let store = BackgroundTaskStore()
        let id = beginRunningTask(in: store, key: keyA)
        let panel = makePanel(store: store, source: source)
        _ = panel.rowThumbnailImageForTesting(at: 0)
        pump(0.2)
        XCTAssertEqual(panel.rowThumbnailRequestCountForTesting(at: 0), 1)
        XCTAssertEqual(panel.rowThumbnailClearCountForTesting(at: 0), 0)

        store.advance(id: id, completed: 6, currentThumbKey: keyB.keyString)
        panel.reload()
        pump(0.3)
        XCTAssertEqual(panel.rowThumbnailKeyForTesting(at: 0), keyB.keyString)
        XCTAssertNotNil(panel.rowThumbnailImageForTesting(at: 0))
        XCTAssertEqual(panel.rowIsShowingThumbnailPlaceholderForTesting(at: 0), false)
        XCTAssertEqual(panel.rowThumbnailRequestCountForTesting(at: 0), 2, "只多一次请求")
        XCTAssertEqual(panel.rowThumbnailClearCountForTesting(at: 0), 1, "只清一次占位")

        for tick in 7...8 {
            store.advance(id: id, completed: tick, currentAssetID: "asset-A")
            panel.reload()
            pump(0.02)
            XCTAssertNotNil(panel.rowThumbnailImageForTesting(at: 0))
            XCTAssertEqual(panel.rowThumbnailKeyForTesting(at: 0), keyB.keyString)
            XCTAssertEqual(panel.rowThumbnailRequestCountForTesting(at: 0), 2)
            XCTAssertEqual(panel.rowThumbnailClearCountForTesting(at: 0), 1)
        }
    }

    // MARK: - F3

    func testRecyclingTheRowForANewTaskStillReplacesTheSquare() throws {
        let cache = try makeCache()
        let keyA = key("821-A3-\(UUID().uuidString)")
        let keyC = key("821-C3-\(UUID().uuidString)")
        try cache.store(image: solidImage(red: 0.9, green: 0.1, blue: 0.1), for: keyA)
        try cache.store(image: solidImage(red: 0.1, green: 0.9, blue: 0.1), for: keyC)
        let provider = ThumbnailProvider(cache: cache)
        let source = BackgroundTaskThumbnailSource(provider: { provider })

        let store = BackgroundTaskStore()
        let id = beginRunningTask(in: store, key: keyA)
        let panel = makePanel(store: store, source: source)
        _ = panel.rowThumbnailImageForTesting(at: 0)
        pump(0.2)
        XCTAssertEqual(panel.rowThumbnailKeyForTesting(at: 0), keyA.keyString)
        let firstImage = try XCTUnwrap(panel.rowThumbnailImageForTesting(at: 0))

        store.finish(id: id)
        _ = store.begin(BackgroundTask(kind: .denoise, title: "降噪下一批", total: 8,
                                       currentAssetID: "asset-C",
                                       currentThumbKey: keyC.keyString))
        panel.reload()
        _ = panel.rowThumbnailImageForTesting(at: 0)
        pump(0.3)
        XCTAssertEqual(panel.rowThumbnailKeyForTesting(at: 0), keyC.keyString,
                       "row 0 变成新任务，键必须是 keyC")
        XCTAssertNotNil(panel.rowThumbnailImageForTesting(at: 0))
        XCTAssertEqual(panel.rowIsShowingThumbnailPlaceholderForTesting(at: 0), false)
        let thirdImage = try XCTUnwrap(panel.rowThumbnailImageForTesting(at: 0))
        XCTAssertFalse(firstImage === thirdImage, "换任务必须换图，不是同一个 NSImage 实例")
    }

    // MARK: - F4

    func testClearCurrentReturnsToThePlaceholder() throws {
        let cache = try makeCache()
        let keyA = key("821-A4-\(UUID().uuidString)")
        try cache.store(image: solidImage(red: 0.9, green: 0.1, blue: 0.1), for: keyA)
        let provider = ThumbnailProvider(cache: cache)
        let source = BackgroundTaskThumbnailSource(provider: { provider })

        let store = BackgroundTaskStore()
        let id = beginRunningTask(in: store, key: keyA)
        let panel = makePanel(store: store, source: source)
        _ = panel.rowThumbnailImageForTesting(at: 0)
        pump(0.2)
        XCTAssertNotNil(panel.rowThumbnailImageForTesting(at: 0))

        store.clearCurrent(id: id)
        panel.reload()
        pump(0.05)
        XCTAssertNil(panel.rowThumbnailKeyForTesting(at: 0))
        XCTAssertEqual(panel.rowIsShowingThumbnailPlaceholderForTesting(at: 0), true,
                       "clearCurrent ⇒ 回到占位")
    }

    // MARK: - F5

    func testReloadDataOnlyHappensWhenTheRowSetChanges() throws {
        let cache = try makeCache()
        let keyA = key("821-A5-\(UUID().uuidString)")
        try cache.store(image: solidImage(red: 0.9, green: 0.1, blue: 0.1), for: keyA)
        let provider = ThumbnailProvider(cache: cache)
        let source = BackgroundTaskThumbnailSource(provider: { provider })

        let store = BackgroundTaskStore()
        let id = beginRunningTask(in: store, key: keyA)
        let panel = makePanel(store: store, source: source)
        _ = panel.rowThumbnailImageForTesting(at: 0)
        pump(0.2)
        let base = panel.reloadDataCountForTesting

        for tick in 1...5 {
            store.advance(id: id, completed: tick, currentAssetID: "asset-A")
            panel.reload()
            pump(0.02)
            XCTAssertEqual(panel.reloadDataCountForTesting, base, "tick \(tick)：行集没变不整表重载")
        }

        store.begin(BackgroundTask(kind: .denoise, title: "新任务", total: 1))
        panel.reload()
        XCTAssertEqual(panel.reloadDataCountForTesting, base + 1, "行集变了必须整表重载一次")
    }

    // MARK: - F6

    func testProgressTickStillUpdatesTheRowTextInPlace() throws {
        let cache = try makeCache()
        let keyA = key("821-A6-\(UUID().uuidString)")
        try cache.store(image: solidImage(red: 0.9, green: 0.1, blue: 0.1), for: keyA)
        let provider = ThumbnailProvider(cache: cache)
        let source = BackgroundTaskThumbnailSource(provider: { provider })

        let store = BackgroundTaskStore()
        let id = beginRunningTask(in: store, key: keyA)
        let panel = makePanel(store: store, source: source)
        _ = panel.rowThumbnailImageForTesting(at: 0)
        pump(0.2)

        store.advance(id: id, completed: 3, currentAssetID: "asset-A")
        panel.reload()
        pump(0.02)
        let text = panel.rowTextForTesting(at: 0) ?? ""
        XCTAssertTrue(text.contains("3/8"), "原地刷新必须把行文案更新到 3/8，实际：\(text)")
    }
}
