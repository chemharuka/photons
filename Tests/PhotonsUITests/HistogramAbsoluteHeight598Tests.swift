import XCTest
import AppKit
import Foundation
import PhotonsCore
import PhotonsUI

/// 598 — a histogram bin's height is an **absolute share of the sample**, not a fraction of the
/// tallest bin.
///
/// The owner's rule: a clipped pile-up used to raise the shared peak and shorten every other bin;
/// after 598 a bin holding 100 % of the picture fills the plot, 50 % is 0.90 and 25 % is 0.80. The
/// mapping is `h(p) = clamp(1 + k·log2(p), hMin, 1)` with `k = 0.10` and `hMin = 0.03` (605), so a
/// non-zero bin is never invisible — one pixel in 700 000 gets the same floor as the HDR tail.
///
/// Everything here is pure arithmetic on `HistogramPlot` / `HistogramCardFormat.points`; the area
/// test reads the demo library's stored bins, so no window and no Metal device are needed.
final class HistogramAbsoluteHeight598Tests: XCTestCase {

    private let binCount = 256
    private let plot = NSRect(x: 0, y: 0, width: 300, height: 58)

    private func channel(_ counts: [Int: Int], hdr: [Int: Int] = [:]) -> HistogramChannel {
        HistogramChannel(bins: (0..<binCount).map { counts[$0] ?? 0 },
                         hdrBins: (0..<Histogram.hdrBinCount).map { hdr[$0] ?? 0 },
                         clippedHDR: 0, clippedScreen: 0, clippedBlack: 0)
    }

    private func drawnHeight(_ points: [CGPoint], at index: Int,
                             axis: HistogramAxis) -> Double {
        Double((axis.plot.maxY - points[index + 1].y) / axis.plot.height)
    }

    private func points(_ channel: HistogramChannel, totalSamples: Int,
                        axis: HistogramAxis) -> [CGPoint] {
        HistogramCardFormat.points(channel, binCount: binCount, axis: axis,
                                   totalSamples: totalSamples)
    }

    // MARK: - ① the three reference points

    func testTheThreeReferencePoints() {
        XCTAssertEqual(HistogramPlot.absoluteHeight(1.0), 1.0, accuracy: 1e-12)
        XCTAssertEqual(HistogramPlot.absoluteHeight(0.5), 0.900, accuracy: 0.01)
        XCTAssertEqual(HistogramPlot.absoluteHeight(0.25), 0.800, accuracy: 0.01)
        XCTAssertEqual(HistogramPlot.absoluteHeight(0), 0)
        // 2^(-1/k) = 2^-10 ≈ 0.000977 is the old cut-off; 0.0005 is below it and now gets the floor.
        XCTAssertEqual(HistogramPlot.absoluteHeight(0.0005), HistogramPlot.absoluteHeightMin)
        XCTAssertEqual(HistogramPlot.absoluteHeight(2.0), 1.0, "clamped at the top")
    }

    /// The reverse gate must be off in the app. If this fails, someone left 598's debug switch on.
    func testTheReverseGateDefaultsOff() {
        XCTAssertFalse(HistogramPlot.relativeToPeak)
        XCTAssertFalse(HistogramPlot.hidesSparseBins)
    }

    // MARK: - ①b 605: a sparse bin is visible

    /// One pixel in 700 000 is about 0.00014 %, far below the old 0.098 % cut-off. It must draw at
    /// exactly `hMin`, and a genuinely empty bin must stay at zero (no bottom line).
    func testASinglePixelBinIsVisible() {
        let total = 700_000
        let ratio = 1.0 / Double(total)
        XCTAssertEqual(HistogramPlot.absoluteHeightMin, 0.03, accuracy: 1e-12)
        XCTAssertEqual(HistogramPlot.absoluteHeight(ratio), HistogramPlot.absoluteHeightMin,
                       accuracy: 1e-12)
        XCTAssertGreaterThan(HistogramPlot.absoluteHeight(ratio), 0)
        XCTAssertEqual(HistogramPlot.absoluteHeight(0), 0)

        // Through the real geometry: a single count still produces a visibly tall bar.
        let axis = HistogramAxis(plot: plot)
        let points = points(channel([128: 1]), totalSamples: total, axis: axis)
        XCTAssertEqual(drawnHeight(points, at: 128, axis: axis), HistogramPlot.absoluteHeightMin,
                       accuracy: 1e-9)
        XCTAssertEqual(drawnHeight(points, at: 129, axis: axis), 0, accuracy: 1e-12)
    }

    /// 605 must not move 598's three reference points.
    func testTheReferencePointsAreUnchanged() {
        XCTAssertEqual(HistogramPlot.absoluteHeight(1.0), 1.000, accuracy: 0.001)
        XCTAssertEqual(HistogramPlot.absoluteHeight(0.5), 0.900, accuracy: 0.001)
        XCTAssertEqual(HistogramPlot.absoluteHeight(0.25), 0.800, accuracy: 0.001)
    }

    /// The over-white tail is exactly where a handful of pixels matters, so the same floor applies
    /// to an HDR bin with one count.
    func testTheFloorIsTheSameOnBothSegments() {
        let total = 700_000
        let axis = HistogramAxis(plot: plot)
        let tailBin = Histogram.hdrBinCount - 1
        let points = points(channel([:], hdr: [tailBin: 1]), totalSamples: total, axis: axis)
        let index = binCount + tailBin
        XCTAssertEqual(drawnHeight(points, at: index, axis: axis), HistogramPlot.absoluteHeightMin,
                       accuracy: 1e-9)
        XCTAssertEqual(drawnHeight(points, at: index, axis: axis),
                       HistogramPlot.absoluteHeight(1.0 / Double(total)), accuracy: 1e-12)
    }

    /// The 605 reverse gate: putting back the old "below 0.1 % is not drawn" rule makes the sparse
    /// bins above invisible. The app never sets this; the suite proves the floor is load-bearing.
    func testTheReverseGateRestoresTheOldSparseBinRule() {
        let previous = HistogramPlot.hidesSparseBins
        defer { HistogramPlot.hidesSparseBins = previous }
        HistogramPlot.hidesSparseBins = true

        let ratio = 1.0 / 700_000.0
        XCTAssertEqual(HistogramPlot.absoluteHeight(ratio), 0)
        XCTAssertEqual(HistogramPlot.absoluteHeight(0.0005), 0)
    }

    // MARK: - ② the core regression: one stacked bin must not shrink the others

    /// Two samples differ **only** in one bin (10 % vs 40 % of 1000 samples). Every unchanged bin
    /// must have the same y in both; the 40 % bin is h(0.4) ≈ 0.868, not 1.0.
    ///
    /// This is the reverse-gate target: with `HistogramPlot.relativeToPeak = true` the 10 % channel
    /// is normalised by 100 and the 40 % channel by 400, so the unchanged 100-count bins jump from
    /// full height to a quarter and the equality below goes red.
    func testAStackedBinStillDoesNotShrinkTheOthers() {
        var base: [Int: Int] = [10: 100]
        for bin in 20...29 { base[bin] = 100 }          // 100 + 9×100 = 1000 samples
        var stacked: [Int: Int] = [10: 400]
        for bin in 20...25 { stacked[bin] = 100 }       // 400 + 6×100 = 1000 samples

        let axis = HistogramAxis(plot: plot)
        let totalSamples = 1000
        let basePoints = points(channel(base), totalSamples: totalSamples, axis: axis)
        let stackedPoints = points(channel(stacked), totalSamples: totalSamples, axis: axis)

        // Every bin the two samples share unchanged.
        for bin in 20...25 {
            XCTAssertEqual(basePoints[bin + 1].y, stackedPoints[bin + 1].y, accuracy: 1e-9,
                           "bin \(bin)：10 % 与 40 % 的样本里计数相同，y 必须逐个相等")
        }
        // The empty bins are at the baseline in both, too.
        for bin in 30..<binCount {
            XCTAssertEqual(basePoints[bin + 1].y, stackedPoints[bin + 1].y, accuracy: 1e-9)
        }

        func height(_ points: [CGPoint], _ bin: Int) -> Double {
            Double((axis.plot.maxY - points[bin + 1].y) / axis.plot.height)
        }
        XCTAssertEqual(height(stackedPoints, 10), 1 + 0.10 * log2(0.4), accuracy: 0.01,
                       "40 % 的柱子是 h(0.4) ≈ 0.868，不是 1.0")
        XCTAssertLessThan(height(stackedPoints, 10), 0.95)
        XCTAssertEqual(height(basePoints, 10), 1 + 0.10 * log2(0.1), accuracy: 0.01,
                       "10 % 的柱子是 h(0.1) ≈ 0.668")
    }

    // MARK: - ③ area on real pictures (demo library)

    /// The owner's area target: with `k = 0.10`, real photographs should have `Σ h(p_i) / N ≈ 0.15`
    /// over the code (SDR) columns, whose width is `N = binCount`. The demo library is read through
    /// its own durable histogram rows (534), newest row per asset, so this is a pure computation.
    func testTheAreaIsNearFifteenPercent() throws {
        let rows = try demoHistogramRows()
        XCTAssertGreaterThanOrEqual(rows.count, 8,
                                    "demo 库至少要有 8 张带直方图记录的真实图片，实际 \(rows.count)")
        guard rows.count >= 8 else { return }

        var table: [(name: String, area: Double, peak: Double, samples: Int)] = []
        for row in rows {
            guard let bins = decodeBins(row.bins) else { continue }
            guard let measured = areaAndPeak(bins) else { continue }
            table.append((row.filename, measured.area, measured.peak, measured.samples))
        }
        XCTAssertGreaterThanOrEqual(table.count, 8, "可解码的直方图记录不足 8 张")

        for row in table {
            print(String(format: "598 AREA %-30@ area %.4f  max-bin %.4f  samples %d",
                         row.name as NSString, row.area, row.peak, row.samples))
        }
        let sorted = table.map(\.area).sorted()
        let middle = sorted.count / 2
        let median = sorted.count % 2 == 1 ? sorted[middle]
            : (sorted[middle - 1] + sorted[middle]) / 2
        print(String(format: "598 AREA MEDIAN %.4f over %d images (target 0.13…0.17; k = %.2f)",
                     median, sorted.count, HistogramPlot.absoluteHeightK))

        XCTAssertGreaterThanOrEqual(median, 0.13,
                                    "面积中位数 \(median) 低于 0.13（\(sorted.count) 张图）")
        XCTAssertLessThanOrEqual(median, 0.17,
                                 "面积中位数 \(median) 高于 0.17（\(sorted.count) 张图）")
    }

    // MARK: - demo library access

    private struct StoredRow {
        let filename: String
        let bins: Data
    }

    /// One newest `asset_histograms` row per live asset, read with the `sqlite3` tool the other
    /// library-reading suites already use (no write, no migration, no `Catalog` handle).
    private func demoHistogramRows() throws -> [StoredRow] {
        let library = NSString(string: "~/Documents/photons-demo.photonslibrary/library.db")
            .expandingTildeInPath
        guard FileManager.default.isReadableFile(atPath: library) else {
            throw XCTSkip("photons-demo library not present")
        }
        let sql = """
        SELECT a.filename, hex(h.bins) FROM asset_histograms h
          JOIN assets a ON a.id = h.asset_id
         WHERE h.rowid = (SELECT MAX(rowid) FROM asset_histograms x WHERE x.asset_id = h.asset_id)
           AND a.deleted = 0 AND h.storage_version = 1
         ORDER BY a.filename;
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [library, sql]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        var rows: [StoredRow] = []
        for line in (String(data: data, encoding: .utf8) ?? "").split(separator: "\n") {
            let parts = line.split(separator: "|", maxSplits: 1)
            guard parts.count == 2, let bytes = Data(hex: String(parts[1])) else { continue }
            rows.append(StoredRow(filename: String(parts[0]), bins: bytes))
        }
        return rows
    }

    /// The 534 blob: `[UInt32 metaLength][binary plist][8 × 256 Int32 little-endian]`. Only the bin
    /// block is needed here; the plist carries metadata and is skipped.
    private func decodeBins(_ data: Data) -> [Int32]? {
        guard data.count > 4 else { return nil }
        let metaLength = data.withUnsafeBytes {
            Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self)))
        }
        let values = 8 * 256
        guard metaLength > 0, data.count == 4 + metaLength + values * 4 else { return nil }
        let base = 4 + metaLength
        return data.withUnsafeBytes { raw in
            (0..<values).map {
                Int32(littleEndian: raw.loadUnaligned(fromByteOffset: base + $0 * 4,
                                                      as: Int32.self))
            }
        }
    }

    /// The area over the three colour channels' **SDR columns** and the tallest bin's share.
    ///
    /// `N = binCount`: the owner's 15 % is the area of the code histogram relative to one full-height
    /// × code-width rectangle. The tail is empty for nearly every still, so folding its 256 columns
    /// into the denominator would just halve every picture's number without describing what is drawn.
    private func areaAndPeak(_ values: [Int32]) -> (area: Double, peak: Double, samples: Int)? {
        var areas: [Double] = []
        var peak = 0.0
        var samples = 0
        for channel in 0..<3 {
            let start = channel * 512
            let sdr = (0..<256).map { Double(values[start + $0]) }
            let tail = (0..<256).map { Double(values[start + 256 + $0]) }
            let total = sdr.reduce(0, +) + tail.reduce(0, +)
            guard total > 0 else { continue }
            let ratios = sdr.map { $0 / total }
            areas.append(HistogramPlot.area(ratios))
            peak = max(peak, ((sdr + tail).max() ?? 0) / total)
            samples = max(samples, Int(total))
        }
        guard !areas.isEmpty else { return nil }
        return (areas.reduce(0, +) / Double(areas.count), peak, samples)
    }
}

private extension Data {
    /// `hex(bins)` from `sqlite3` → bytes.
    init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        self = data
    }
}
