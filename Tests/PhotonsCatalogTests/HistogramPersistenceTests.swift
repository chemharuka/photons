import XCTest
import Foundation
import PhotonsCore
@testable import PhotonsCatalog

/// 596c — the catalog half of the histogram blob now carries `belowZero`.
///
/// 596b fixed `HistogramStore`'s file cache, but the catalog row is the **first** read on a photo
/// switch (`LoupeController` tries `loadNearest` before the file cache). A row written before 596
/// had no `belowZero`, so a relaunch served zeros and the 越界 marker disappeared even though the
/// frame itself still measured negatives. These tests pin the two halves of the fix:
///
///   ① a row written and read back keeps every field, including the four `belowZero` counts;
///   ② a row with the previous `storageVersion` is a **miss**, never a silent zero, and the current
///      version is strictly larger than the old one (so a future format change can repeat this).
final class HistogramPersistenceTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("photons-hist596c-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
        root = nil
        super.tearDown()
    }

    private func makeStore() throws -> (Catalog, CatalogHistogramStore) {
        let package = root.appendingPathComponent("test.photonslibrary", isDirectory: true)
        let catalog = try Catalog.create(at: package)
        return (catalog, CatalogHistogramStore(catalog: catalog))
    }

    private func key(assetID: String = "asset-596c", scale: Float = 1.0) -> HistogramRecordKey {
        HistogramRecordKey(assetID: assetID, pixelDigest: "pixel-digest-596c",
                           scale: scale, ceiling: HighlightCeiling.current)
    }

    /// Every field is non-default: distinct bins per channel, a tail, three clipping ratios and the
    /// four `belowZero` counts the fixed frame named.
    private func fixture() -> Histogram {
        func channel(_ seed: Int) -> HistogramChannel {
            HistogramChannel(bins: (0..<256).map { ($0 * (seed &+ 1)) % 97 + seed },
                             hdrBins: (0..<Histogram.hdrBinCount).map { ($0 &+ seed) % 13 },
                             clippedHDR: Double(seed) / 1000,
                             clippedScreen: Double(seed) / 2000,
                             clippedBlack: Double(seed) / 5000,
                             belowZero: seed * 7)
        }
        return Histogram(binCount: 256, sampleCount: 12_345,
                         canvas: ImageSize(width: 1500, height: 1000),
                         roi: ImageRect(x: 10, y: 20, width: 1480, height: 960),
                         sampleSize: ImageSize(width: 1024, height: 683),
                         primaries: .rec2020, headroom: 4.924577653378805,
                         red: channel(1), green: channel(2),
                         blue: channel(3), luma: channel(4))
    }

    // MARK: - ① the round trip carries belowZero

    func testRoundTripKeepsBelowZeroAndTheClipRatios() throws {
        let (_, store) = try makeStore()
        let value = fixture()
        let recordKey = key()

        store.save(value, key: recordKey)
        let loaded = try XCTUnwrap(store.load(recordKey), "the row this store wrote must load")

        // `Histogram: Equatable` compares the bins, the tail, all three clip ratios and belowZero.
        XCTAssertEqual(loaded, value)
        XCTAssertEqual(loaded.channels.map(\.belowZero), [7, 14, 21, 28])
        XCTAssertEqual(loaded.red.bins, value.red.bins)
        XCTAssertEqual(loaded.luma.hdrBins, value.luma.hdrBins)
        XCTAssertEqual(loaded.red.clippedHDR, value.red.clippedHDR, accuracy: 0)
        XCTAssertEqual(loaded.green.clippedScreen, value.green.clippedScreen, accuracy: 0)
        XCTAssertEqual(loaded.blue.clippedBlack, value.blue.clippedBlack, accuracy: 0)
        XCTAssertEqual(loaded.binsDigest(), value.binsDigest())

        // The nearest-scale path (the photo-open read) must carry the same field.
        let nearest = try XCTUnwrap(store.loadNearest(assetID: recordKey.assetID,
                                                      pixelDigest: recordKey.pixelDigest,
                                                      ceiling: recordKey.ceiling,
                                                      preferredScale: recordKey.scale))
        XCTAssertEqual(nearest.histogram.channels.map(\.belowZero), [7, 14, 21, 28])
    }

    // MARK: - ② an old blob version is a miss, not zeros

    func testAnOldStorageVersionIsAMiss() throws {
        let (catalog, store) = try makeStore()
        let value = fixture()
        let recordKey = key()
        let oldVersion = CatalogHistogramStore.storageVersion - 1
        XCTAssertGreaterThan(CatalogHistogramStore.storageVersion, oldVersion,
                             "the blob format must move past the version that had no belowZero")

        // Hand-write a row exactly as the previous format would have: the current bytes plus the
        // old version stamp. `load` must reject it before decoding.
        let data = try XCTUnwrap(CatalogHistogramStore.encode(value))
        try catalog.dbQueue.write { db in
            try db.execute(sql: """
                INSERT INTO asset_histograms
                    (asset_id, pixel_digest, scale, ceiling, storage_version, bins, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, arguments: [recordKey.assetID, recordKey.pixelDigest, Double(recordKey.scale),
                                 recordKey.ceiling, oldVersion, data, "2026-01-01T00:00:00Z"])
        }

        XCTAssertNil(store.load(recordKey), "an old blob version must be re-measured, not misread")
        XCTAssertNil(store.loadNearest(assetID: recordKey.assetID,
                                       pixelDigest: recordKey.pixelDigest,
                                       ceiling: recordKey.ceiling,
                                       preferredScale: recordKey.scale),
                     "the nearest-scale read must apply the same version gate")
        XCTAssertTrue(store.hasAnyEntry(assetID: recordKey.assetID),
                      "the row still exists; only its version makes it a miss")
    }
}
