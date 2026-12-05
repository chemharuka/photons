import XCTest
import AppKit
import GRDB
import PhotonsCatalog
import PhotonsCore
import PhotonsExtensions
@testable import PhotonsExport
@testable import PhotonsUI

/// 601 — the two halves of 「导出单张后偶发滞留；已经开始降噪却取消不了」.
///
/// 1. an export row is closed by the worker's `defer`, not by a weak main-actor hop, so every
///    single-export exit (success / cancel / unwritable destination) reaches a terminal state;
/// 2. a running denoise receives a cancellation token. A fake slow job proves the item stops in
///    the middle; a real subprocess run proves the product/temp file never appears.
@MainActor
final class BackgroundCancel601Tests: XCTestCase {

    private var workDir: URL!
    private var draftStore: MemoryDraftStore!

    override func setUpWithError() throws {
        _ = NSApplication.shared
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("photons-bg601-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        draftStore = MemoryDraftStore()
    }

    override func tearDownWithError() throws {
        TestWindows.sweep()
        if let workDir { try? FileManager.default.removeItem(at: workDir) }
    }

    // MARK: - fixtures

    final class MemoryDraftStore: ExportDraftPersistence.Store {
        var values: [String: Data] = [:]
        func exportDraftData(forKey key: String) -> Data? { values[key] }
        func setExportDraftData(_ data: Data?, forKey key: String) {
            if let data { values[key] = data } else { values.removeValue(forKey: key) }
        }
    }

    private final class MemoryStore: FilterPersistence.Store, PhotoSortPreferences.Store {
        var filters: [String: String] = [:]
        var sort: [String: String] = [:]
        func storedFilterJSON(forKey key: String) -> String? { filters[key] }
        func storeFilterJSON(_ json: String, forKey key: String) { filters[key] = json }
        func removeFilterJSON(forKey key: String) { filters[key] = nil }
        func sortOrderRaw(forKey key: String) -> String? { sort[key] }
        func storeSortOrderRaw(_ raw: String?, forKey key: String) { sort[key] = raw }
    }

    private static var fixtureURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Tests/Fixtures/small-rggb.dng")
    }

    private struct Fixture {
        let session: CatalogSession
        let catalog: Catalog
        let src: URL
        let assets: [Asset]
    }

    @discardableResult
    private func makeSession(dngCount: Int = 1, copying sourceURL: URL? = nil) throws -> Fixture {
        let libraryURL = workDir.appendingPathComponent("S601.\(LibraryLayout.packageExtension)",
                                                        isDirectory: true)
        let catalog = try Catalog.create(at: libraryURL)
        let src = workDir.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let root = try catalog.ensureRoot(for: src, mode: .reference)
        let fixture = sourceURL ?? Self.fixtureURL

        var assets: [Asset] = []
        for i in 0..<dngCount {
            let name = sourceURL == nil
                ? String(format: "IMG_%04d.dng", i)
                : "L1030433.dng"
            let destination = src.appendingPathComponent(name)
            try FileManager.default.copyItem(at: fixture, to: destination)
            let size = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size])
                .flatMap { $0 as? Int } ?? 1
            let asset = Asset(sourceRootId: root.id, relPath: name, filename: name,
                              ext: "dng", kind: .raw, size: size, mtime: 0,
                              contentHash: UUID().uuidString, width: 1024, height: 1024,
                              captureTime: String(format: "2026-05-01T10:%02d:00Z", i),
                              captureLocalDate: "2026-05-01",
                              cameraModel: "LEICA SL3", cameraKey: "leica|sl3")
            try catalog.dbQueue.write { db in try asset.insert(db) }
            assets.append(asset)
        }

        let store = MemoryStore()
        let session = CatalogSession(filterStore: store, sortPreferenceStore: store,
                                     remembersRecentLibrary: false)
        try session.open(libraryURL)
        session.setSortOrder(.newestFirst)
        return Fixture(session: session, catalog: catalog, src: src, assets: assets)
    }

    private func installNLMFModel(on session: CatalogSession) throws {
        let model = workDir.appendingPathComponent("v_matmul_256.mlpackage", isDirectory: true)
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        session.nlmfModelURL = model
    }

    private func pump(_ seconds: TimeInterval = 0.01) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
    }

    @discardableResult
    private func waitUntil(_ what: String, timeout: TimeInterval = 5,
                           _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            pump()
        }
        XCTFail("\(what)：\(timeout) s 内没有成立")
        return false
    }

    private static func image() -> DisplayImage {
        DisplayImage(width: 4, height: 4,
                     rgba: [Float16](repeating: 0.5, count: 4 * 4 * 4),
                     primaries: .displayP3, bitDepth: 8)
    }

    private func exportModel(store: BackgroundTaskStore,
                             directory: URL?) -> ExportSheetModel {
        let model = ExportSheetModel(presetStore: ExportPresetStore(directory: workDir),
                                     draftStore: draftStore,
                                     backgroundTasks: store)
        if let directory { model.outputDirectory = directory }
        model.preset = ExportPreset(format: .png,
                                    quality: 1,
                                    bitDepth: 8,
                                    colorSpace: .displayP3,
                                    hdr: nil,
                                    writeXMP: false,
                                    nameTemplate: "{name}",
                                    conflict: .rename,
                                    metadataLevel: .none)
        model.imageRenderer = { _, _, _ in Self.image() }
        return model
    }

    private func row(in store: BackgroundTaskStore) throws -> BackgroundTask {
        try XCTUnwrap(store.tasks.first, "后台面板里没有任务")
    }

    // MARK: - 1 · every single-export exit closes its row

    /// The success path deliberately **drops the model** right after `run`: that is the accident
    /// the user hit — the sheet is dismissed immediately, the controller may be gone, and the old
    /// `[weak self]` finish hop then never wrote a terminal state.
    func testASingleExportAlwaysEndsItsRow() throws {
        let clock = Date(timeIntervalSince1970: 1_800_000_000)

        // (a) success, with the model released while the worker is still running
        let successStore = BackgroundTaskStore()
        successStore.now = { clock }
        var successModel: ExportSheetModel? = exportModel(store: successStore, directory: workDir)
        weak var weakModel = successModel
        XCTAssertTrue(successModel!.run(items: [ExportItem(id: "one", name: "one")],
                                        thumbKeys: ["one": "thumb-one"]))
        successModel = nil
        pump(0.05)
        XCTAssertNil(weakModel, "测试要真的释放 model，才能覆盖 weak 回调丢失的那条路径")
        waitUntil("成功路径没有在 1 s 内收尾", timeout: 1) {
            successStore.tasks.first?.state.isTerminal == true
        }
        let successRow = try row(in: successStore)
        XCTAssertEqual(successRow.state, .finished)
        XCTAssertNotNil(successRow.finishedAt)
        XCTAssertEqual(successRow.finishedAt, clock, "收尾时间必须来自注入时钟")

        // (b) cancel while the single item is rendering
        let cancelStore = BackgroundTaskStore()
        cancelStore.now = { clock }
        let cancelModel = exportModel(store: cancelStore, directory: workDir)
        let started = expectation(description: "render started")
        let returned = expectation(description: "fake batch returned")
        let gate = DispatchSemaphore(value: 0)
        cancelModel.batchRun = { items, _, _, token, _ in
            DispatchQueue.main.async { started.fulfill() }
            while !token.isCancelled, gate.wait(timeout: .now() + 0.01) == .timedOut {}
            DispatchQueue.main.async { returned.fulfill() }
            let outcomes = items.map { item in
                BatchExportOutcome(index: 0, id: item.id, sourceName: item.name,
                                   fileURL: nil, fileBytes: 0, pixelSize: nil, seconds: 0,
                                   xmpURL: nil, warnings: [], error: nil, cancelled: true)
            }
            return BatchExportReport(outcomes: outcomes, seconds: 0.01,
                                     requestedConcurrency: 1, peakConcurrency: 1)
        }
        XCTAssertTrue(cancelModel.run(items: [ExportItem(id: "one", name: "one")]))
        wait(for: [started], timeout: 2)
        let cancelRowBefore = try? row(in: cancelStore)
        if let id = cancelRowBefore?.id { cancelStore.cancel(id: id) }
        wait(for: [returned], timeout: 2)
        waitUntil("取消路径没有在 1 s 内收尾", timeout: 1) {
            cancelStore.tasks.first?.state.isTerminal == true
        }
        let cancelled = try row(in: cancelStore)
        XCTAssertEqual(cancelled.state, .cancelled)
        XCTAssertNotNil(cancelled.finishedAt)

        // (c) the destination is a *file*, so every write must fail
        let blocked = workDir.appendingPathComponent("blocked-directory")
        try Data("not a directory".utf8).write(to: blocked)
        let failedStore = BackgroundTaskStore()
        failedStore.now = { clock }
        let failedModel = exportModel(store: failedStore, directory: blocked)
        XCTAssertTrue(failedModel.run(items: [ExportItem(id: "one", name: "one")]))
        waitUntil("不可写路径没有在 1 s 内收尾", timeout: 1) {
            failedStore.tasks.first?.state.isTerminal == true
        }
        let failed = try row(in: failedStore)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertGreaterThanOrEqual(failed.failureCount, 1)
        XCTAssertNotNil(failed.finishedAt)
    }

    // MARK: - 2 · cancelling a running denoise stops the item

    func testCancellingARunningDenoiseStopsIt() throws {
        let fixture = try makeSession(dngCount: 1)
        let session = fixture.session
        let asset = try XCTUnwrap(fixture.assets.first)
        try installNLMFModel(on: session)
        let assetsBefore = try fixture.catalog.assets().count

        // One "tile" every 5 ms, and the cancellation check is inside the loop — the same shape a
        // real tile/level loop has. Without the token this run would take 3 s and write a product.
        session.nlmfDenoiseCancellableBody = { source, output, progress, isCancelled in
            for tile in 0..<600 {
                if isCancelled() { throw DenoiseCancelledError() }
                Thread.sleep(forTimeInterval: 0.005)
                progress("tile \(tile)")
            }
            try FileManager.default.copyItem(at: source, to: output)
            return NLMFDenoiseExecutor.Report(width: 1024, height: 1024, cfa: "rggb",
                                              tiles: 600, seconds: 3, byteCount: 1)
        }
        session.selectOnly(asset.id)

        XCTAssertEqual(session.denoiseSelectionNlmf(), [asset.id])
        waitUntil("降噪没有开始", timeout: 2) { session.backgroundTasks.tasks.first?.state == .running }
        pump(0.05)

        let task = try XCTUnwrap(session.backgroundTasks.tasks.first)
        let cancelAt = Date()
        session.backgroundTasks.cancel(id: task.id)
        waitUntil("取消后 2 s 内没有变成 .cancelled", timeout: 2) {
            session.backgroundTasks.tasks.first?.state == .cancelled
        }
        let elapsed = Date().timeIntervalSince(cancelAt)
        XCTAssertLessThanOrEqual(elapsed, 2, "从点取消到行终态必须 ≤ 2 s")
        XCTAssertTrue(session.backgroundTasks.tasks.first?.state.isTerminal ?? false)

        waitUntil("取消后作业没有退出", timeout: 5) {
            session.denoiseCompletionCount > 0 && !session.isDenoiseRunning
        }
        XCTAssertNil(session.lastDenoiseError, "取消不是失败，不许留下红色错误")
        XCTAssertEqual(try fixture.catalog.assets().count, assetsBefore, "取消的作业不许入库")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.src.path)
        XCTAssertFalse(leftovers.contains { $0.contains("-denoised") }, "取消后不许有产品文件")
        XCTAssertFalse(leftovers.contains { $0.hasPrefix(".nlmf-") }, "临时文件必须清掉")
    }

    // MARK: - 3 · the real engine (Ansel subprocess) really stops

    /// Uses the real 60 MP RAW and the installed Ansel tool/model when present; otherwise skips.
    /// The process is terminated by the token, so this is the one path where 「已经开始也能停」
    /// means the child actually disappears, not just that the row is greyed.
    func testCancellingARealDenoiseLeavesNoProductOrTemp() throws {
        let raw = ProcessInfo.processInfo.environment["PHOTONS_TEST_DENOISE_RAW"]
            .map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: NSString(string: "~/Desktop/test/L1030433.dng")
                .expandingTildeInPath)
        guard FileManager.default.fileExists(atPath: raw.path) else {
            throw XCTSkip("没有 \(raw.path)，跳过真 RAW 取消用例")
        }
        var location = AnselDenoiseLocation()
        if let env = ProcessInfo.processInfo.environment[AnselDenoiseLocation.environmentKey],
           !env.isEmpty {
            location.modelURL = URL(fileURLWithPath: (env as NSString).expandingTildeInPath)
        } else {
            // `Bundle.main` in an xctest host is not the app bundle, so the packaged
            // `Resources/bin/models` path is absent; use the user's model directory instead.
            let userModel = AnselDenoiseLocation.userModelDirectory()
                .appendingPathComponent(location.modelFileName)
            if FileManager.default.fileExists(atPath: userModel.path) {
                location.modelURL = userModel
            }
        }
        guard location.resolvedModel() != nil else {
            throw XCTSkip("没有 Ansel 模型，跳过真 RAW 取消用例")
        }
        guard let client = location.client(),
              FileManager.default.isExecutableFile(atPath: client.executableURL.path) else {
            throw XCTSkip("没有 ansel-denoise-swift 工具，跳过真 RAW 取消用例")
        }
        let fixture = try makeSession(dngCount: 1, copying: raw)
        let session = fixture.session
        session.denoiseLocation = location
        let asset = try XCTUnwrap(fixture.assets.first)
        let assetsBefore = try fixture.catalog.assets().count
        session.selectOnly(asset.id)

        XCTAssertEqual(session.denoiseSelection(), [asset.id])
        waitUntil("真降噪没有开始", timeout: 3) {
            session.backgroundTasks.tasks.first?.state == .running
        }
        // Give the child a moment to actually start its inference.
        pump(0.2)
        let task = try XCTUnwrap(session.backgroundTasks.tasks.first)
        let cancelAt = Date()
        session.backgroundTasks.cancel(id: task.id)
        waitUntil("真降噪取消后 2 s 内没有变成 .cancelled", timeout: 2) {
            session.backgroundTasks.tasks.first?.state == .cancelled
        }
        XCTAssertLessThanOrEqual(Date().timeIntervalSince(cancelAt), 2)
        waitUntil("真降噪子进程没有退出", timeout: 15) {
            session.denoiseCompletionCount > 0 && !session.isDenoiseRunning
        }
        // The subprocess termination error must not be wrapped into a failure: the row that went
        // `.cancelled` at the click stays cancelled, and no red notice appears.
        XCTAssertEqual(session.backgroundTasks.tasks.first?.state, .cancelled,
                       "取消的作业收尾时不许变成 .failed")
        XCTAssertNil(session.lastDenoiseError, "取消不是失败，不许留下红色错误")

        XCTAssertEqual(try fixture.catalog.assets().count, assetsBefore, "取消的作业不许入库")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.src.path)
        XCTAssertFalse(leftovers.contains { $0.contains("-denoised") }, "取消后不许有产品文件")
        XCTAssertFalse(leftovers.contains { $0.hasPrefix(".denoise-") }, "临时文件必须清掉")
    }
}
