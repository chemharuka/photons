import XCTest
import AppKit
import GRDB
import PhotonsCore
import PhotonsCatalog
@testable import PhotonsCatalog
@testable import PhotonsUI

/// 604 — multi-select ⌘V wrote every target to SQLite but only the anchor's in-memory row moved.
///
/// The user's symptom was 「多选后 command+V，只能对主选照片粘贴设置」. These tests are session-level
/// (no window): four real RAW rows, copy from the fourth, paste onto the first three, then read the
/// rows the three browsers actually use — **without** `reload()`.
///
///   ① every target's `assets` row is byte-identical to its DB row, and one `persistCount` bump
///      covers the batch;
///   ② selecting each target afterwards decodes the pasted document into `session.edit` (the user's
///      visible result);
///   ③ a failed target leaves a non-empty `lastSettingsError` **and** a read point
///      (`lastSettingsNotice` / `settingsNoticeCount`), so the failure is not swallowed;
///   ④ `writesBackMultiPasteRows = false` re-opens the defect: ①② go red.
@MainActor
final class PasteSettingsMulti604Tests: XCTestCase {

    private var workDir: URL!
    private var packageURL: URL!
    /// The flag as the process found it. Restoring **this** instead of a hard-coded `true` is what
    /// makes the reverse gate real: an external `= false` build must stay false for every case, or
    /// the first case's teardown turns the gate back on and the class run goes green (604b).
    private var writesBackOnEntry = true

    override func setUpWithError() throws {
        _ = NSApplication.shared
        writesBackOnEntry = CatalogSession.writesBackMultiPasteRows
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("photons-paste604-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        packageURL = workDir.appendingPathComponent("P604.\(LibraryLayout.packageExtension)")
    }

    override func tearDownWithError() throws {
        CatalogSession.writesBackMultiPasteRows = writesBackOnEntry
        if let workDir { try? FileManager.default.removeItem(at: workDir) }
    }

    // MARK: - fixtures

    private var rawFixture: URL {
        get throws {
            let bundled = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Tests/Fixtures/small-rggb.dng")
            if FileManager.default.isReadableFile(atPath: bundled.path) { return bundled }
            if let env = ProcessInfo.processInfo.environment["PHOTONS_TEST_RAW"],
               FileManager.default.isReadableFile(atPath: env) {
                return URL(fileURLWithPath: env)
            }
            throw XCTSkip("no RAW fixture; set PHOTONS_TEST_RAW")
        }
    }

    private func sourceDocument() -> EditModel {
        var a = EditModel.neutral
        a.light.exposure = 1.2
        a.light.contrast = 15
        return a
    }

    private func targetDocument() -> EditModel {
        var b = EditModel.neutral
        b.light.temperature = 4800
        b.light.tint = 5
        b.light.exposure = -0.4
        b.color.saturation = 30
        return b
    }

    @discardableResult
    private func insertAsset(_ catalog: Catalog, root: SourceRoot, name: String,
                             edit: EditModel, raw: URL) throws -> String {
        let destination = URL(fileURLWithPath: root.pathHint).appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.copyItem(at: raw, to: destination)
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: destination.path)
        let size = attrs[.size] as? Int ?? 1
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let blob = try Catalog.encode(edit)
        let asset = Asset(sourceRootId: root.id,
                          relPath: name,
                          filename: name,
                          ext: "dng",
                          kind: .raw,
                          size: size, mtime: mtime,
                          contentHash: UUID().uuidString,
                          width: 6000,
                          height: 4000,
                          developJson: blob,
                          developVersion: 1,
                          historyEnd: 1)
        try catalog.dbQueue.write { db in
            try asset.insert(db)
            try AssetHistory(assetId: asset.id, seq: 1, developJson: blob,
                             label: "import", createdAt: ISO8601.now()).insert(db)
        }
        return asset.id
    }

    /// Four real RAW rows. `ids[0…2]` are the targets and `ids[3]` is the copy source.
    private func makeSession() throws -> (CatalogSession, Catalog, [String]) {
        let raw = try rawFixture
        let setup = try Catalog.create(at: packageURL)
        let sourceRoot = workDir.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
        let root = try setup.ensureRoot(for: sourceRoot, mode: .reference)
        let ids = [
            try insertAsset(setup, root: root, name: "T1.dng", edit: targetDocument(), raw: raw),
            try insertAsset(setup, root: root, name: "T2.dng", edit: targetDocument(), raw: raw),
            try insertAsset(setup, root: root, name: "T3.dng", edit: targetDocument(), raw: raw),
            try insertAsset(setup, root: root, name: "S.dng", edit: sourceDocument(), raw: raw),
        ]
        let reader = try Catalog.open(at: packageURL)
        let session = CatalogSession(remembersRecentLibrary: false)
        try session.open(packageURL)
        XCTAssertEqual(Set(session.assets.map(\.id)), Set(ids), "the library's rows are the fixtures")
        return (session, reader, ids)
    }

    private func copySourceIntoTargets(_ session: CatalogSession, ids: [String]) -> (source: String,
                                                                                   targets: [String]) {
        let source = ids[3]
        let targets = [ids[0], ids[1], ids[2]]
        session.selectOnly(source)
        XCTAssertNotNil(session.copySettingsFromAnchor(), "the source's settings are the clipboard")
        session.setSelection(Set(targets), anchor: targets[0])
        return (source, targets)
    }

    // MARK: - ① every target row is written back, without reload

    func testEveryPastedTargetUpdatesItsInMemoryRow() throws {
        let (session, catalog, ids) = try makeSession()
        let (_, targets) = copySourceIntoTargets(session, ids: ids)

        let beforeKeys = Dictionary(uniqueKeysWithValues: targets.compactMap { id in
            session.assets.first(where: { $0.id == id }).map { (id, ThumbnailProvider.hdKey(for: $0)) }
        })
        let persistBefore = session.persistCount
        var observed: [String] = []
        let token = session.addEditObserver { observed.append($0) }
        defer { session.removeEditObserver(token) }

        let reports = session.pasteSettings()

        XCTAssertEqual(reports.count, 3)
        XCTAssertTrue(reports.allSatisfy(\.changed), "all three targets moved: \(reports.map(\.summary))")
        XCTAssertEqual(session.persistCount, persistBefore + 1,
                       "exactly one bump for the whole paste wakes the three browsers")
        XCTAssertEqual(observed.count, 1, "one observation notification, not one per target")

        for id in targets {
            let memory = try XCTUnwrap(session.assets.first(where: { $0.id == id }))
            let disk = try XCTUnwrap(try catalog.asset(id: id))
            XCTAssertEqual(memory.developJson, disk.developJson, "row \(id.prefix(4)): same bytes as SQLite")
            XCTAssertEqual(memory.developVersion, disk.developVersion)
            XCTAssertEqual(memory.editTime, disk.editTime)
            XCTAssertEqual(memory.historyEnd, disk.historyEnd)
            let before = try XCTUnwrap(beforeKeys[id])
            XCTAssertNotEqual(ThumbnailProvider.hdKey(for: memory), before,
                              "row \(id.prefix(4)): the thumbnail key follows the new document")
        }
    }

    // MARK: - ② the next selection shows the pasted settings (the reported symptom)

    func testSelectingEachTargetShowsThePastedSettings() throws {
        let (session, _, ids) = try makeSession()
        let (_, targets) = copySourceIntoTargets(session, ids: ids)
        _ = session.pasteSettings()
        let source = sourceDocument()

        for id in targets {
            session.selectOnly(id)
            XCTAssertEqual(session.edit.light.exposure, source.light.exposure,
                           "selected \(id.prefix(4)) shows the pasted exposure")
            XCTAssertEqual(session.edit.light.contrast, source.light.contrast)
            XCTAssertEqual(session.edit.color.saturation, source.color.saturation)
            XCTAssertEqual(session.edit.light.temperature, source.light.temperature,
                           "the source's as-shot balance replaced the target's 4800 K")
        }
    }

    // MARK: - ③ a failed target is visible, not swallowed

    func testAFailedTargetIsVisible() throws {
        let (session, _, ids) = try makeSession()
        session.selectOnly(ids[3])
        XCTAssertNotNil(session.copySettingsFromAnchor())
        let noticesBefore = session.settingsNoticeCount
        let missingTarget = UUID().uuidString

        let reports = session.pasteSettings(into: [missingTarget])

        XCTAssertTrue(reports.isEmpty)
        let error = try XCTUnwrap(session.lastSettingsError, "the failure reaches the caller")
        XCTAssertFalse(error.isEmpty)
        XCTAssertEqual(session.settingsNoticeCount, noticesBefore + 1,
                       "the failure is recorded exactly once")
        XCTAssertEqual(session.lastSettingsNotice, error)
    }
}
