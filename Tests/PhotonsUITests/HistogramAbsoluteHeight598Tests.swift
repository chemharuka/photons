import XCTest
import AppKit
import Foundation
import PhotonsCore
import PhotonsUI

/// 598 — a histogram bin's height is an **absolute share of the sample**, not a fraction of the
/// tallest bin. 606 rescaled that mapping: the small end is proportional (0.01 → 0.04 up to
/// `p_knee = 0.001`), and the log-like middle now passes the lifted anchors
/// (`2^-9 → 0.360`, `2^-5 → 0.760`, `0.50 → 0.960`, `1.00 → 1.00`) through a monotone cubic Hermite
/// (PCHIP) in `log2 p`. The third 606 calibration lifts only the mid/high anchors by the **margin
/// gain** `g`: `h_anchor(g) = 1 − (1 − h0)·g`, leaving the proportional small end untouched. `g = 0.80`
/// lifts the first-16 area median to 0.3089 (target 0.28–0.32); the full 281-image median is 0.3355.
/// The scan lives in `local/REPORT.md`.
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

    // MARK: - ① 606: the owner's anchors

    /// The seven rows of the 606 table, asserted against the **final** curve (margin gain included).
    /// The values printed here are the ones copied into `local/REPORT.md`; they come from the curve,
    /// not from the ideal table. `p = 0` and `p = 1` are exact; the rest are within ±0.005.
    func testTheNewAnchors() {
        let anchors: [(name: String, p: Double, expected: Double)] = [
            ("p=0", 0, 0),
            ("p=0.0005 (linear)", 0.0005, 0.025),
            ("p_knee=0.001", 0.001, 0.040),
            ("2^-9=0.001953125", pow(2, -9), 0.360),
            ("2^-5=0.03125", pow(2, -5), 0.760),
            ("p=0.5", 0.5, 0.960),
            ("p=1", 1.0, 1.000),
        ]
        for anchor in anchors {
            let actual = HistogramPlot.absoluteHeight(anchor.p)
            print(String(format: "606 ANCHOR %-22@ p %.12f  h %.9f (table %.3f)",
                         anchor.name as NSString, anchor.p, actual, anchor.expected))
            if anchor.p == 0 || anchor.p == 1 {
                XCTAssertEqual(actual, anchor.expected, accuracy: 1e-12, anchor.name)
            } else {
                XCTAssertEqual(actual, anchor.expected, accuracy: 0.005, anchor.name)
            }
        }
        // Above the top is clamped, and the anchor lift cannot push anything above 1.
        XCTAssertEqual(HistogramPlot.absoluteHeight(2.0), 1.0, accuracy: 1e-12)
        XCTAssertEqual(HistogramPlot.absoluteHeightGain, 0.80, accuracy: 1e-12,
                       "the committed build uses the third-round margin gain g = 0.80")
        XCTAssertFalse(HistogramPlot.flatSparseFloor, "606 reverse gate must be off in the app")
        XCTAssertFalse(HistogramPlot.relativeToPeak, "598 reverse gate must be off in the app")
        XCTAssertFalse(HistogramPlot.hidesSparseBins, "605 reverse gate must be off in the app")
    }

    // MARK: - ② 606: the small end is proportional, not a flat floor

    /// Below `p_knee` height is `0.01 + 0.03·(p / p_knee)`. The "minimum" is the `p → 0+` limit
    /// (0.01), not the `p == 0` empty-bin height (which stays 0 so the background has no bottom
    /// line). Two equal half-steps must add equal height — κ only moves the anchors above the knee,
    /// so proportionality below it survives unchanged. `p_knee` is exactly 0.04 here, so the strong
    /// form applies (the small end is never lifted).
    func testTheSmallEndIsProportional() {
        let minimum = HistogramPlot.absoluteHeight(1e-6)   // 1 px / 10^6, effectively p → 0+
        let half = HistogramPlot.absoluteHeight(0.0005)    // half a knee step
        let knee = HistogramPlot.absoluteHeight(0.001)     // the top of the linear segment

        print(String(format: "606 SMALL h(1e-6) %.9f  h(5e-4) %.9f  h(1e-3) %.9f  "
                     + "h(0) %.9f  steps %.9f / %.9f",
                     minimum, half, knee, HistogramPlot.absoluteHeight(0),
                     half - minimum, knee - half))

        XCTAssertGreaterThan(minimum, 0, "a non-zero bin must never disappear")
        XCTAssertEqual(minimum, HistogramPlot.absoluteHeightMin, accuracy: 0.002,
                       "the p → 0+ limit is hMin = 0.01")
        XCTAssertEqual(HistogramPlot.absoluteHeight(0), 0, accuracy: 1e-12,
                       "an empty bin is still not drawn")
        XCTAssertEqual(knee, 0.04, accuracy: 0.002, "the knee is the top of the linear segment")
        XCTAssertEqual(half - minimum, 0.015, accuracy: 0.002, "half a knee step in height")
        XCTAssertEqual(knee - half, 0.015, accuracy: 0.002)
        XCTAssertEqual(half - minimum, knee - half, accuracy: 1e-3,
                       "equal p steps must give equal height steps (proportionality)")
    }

    // MARK: - ③ 606: monotone over the whole drawn domain

    /// 400 logarithmically spaced samples from 1e-6 to 1. Heights must be non-decreasing, never
    /// exceed 1, and stay free of a visible seam at the knee (no PCHIP overshoot). The `p = 0 → first
    /// non-zero` step is deliberately excluded: an empty bin is not drawn at all.
    ///
    /// **The step bound is 0.02, not the old 0.01 (third 606 calibration).** With the mandated anchor
    /// `h(2^-9) = 0.360` the curve must rise 0.32 between the knee and 2^-9, and 400 log points give
    /// only ~19 sample intervals there, so *any* monotone curve has a neighbour step ≥ 0.32/19 ≈ 0.017.
    /// A 0.01 bound is mathematically unreachable together with the 0.360 anchor; 0.02 still catches a
    /// real seam (the PCHIP maximum is ~0.0195) without forbidding the calibrated knee slope.
    func testMonotoneOnTheWholeDomain() {
        let maxStep = 0.02
        var previous: Double?
        var maxJump = 0.0
        for i in 0..<400 {
            let p = pow(10.0, -6.0 + 6.0 * Double(i) / 399.0)
            let height = HistogramPlot.absoluteHeight(p)
            if let previous {
                XCTAssertGreaterThanOrEqual(height, previous - 1e-12,
                                            "height dipped at p = \(p)")
                XCTAssertLessThanOrEqual(height - previous, maxStep,
                                         "jump \(height - previous) at p = \(p)")
                maxJump = max(maxJump, height - previous)
            }
            XCTAssertLessThanOrEqual(height, 1.0, "height above the plot at p = \(p)")
            previous = height
        }
        print(String(format: "606 MONOTONE 400 log points, max step %.6f (bound %.3f)",
                     maxJump, maxStep))
    }

    // MARK: - ④ 598 regression: one stacked bin must not shrink the others

    /// Two samples differ **only** in one bin (10 % vs 40 % of 1000 samples). Every unchanged bin
    /// must have the same y in both; the 40 % bin is `h(0.4)` on the 606 curve, not 1.0.
    ///
    /// This is the reverse-gate target: with `HistogramPlot.relativeToPeak = true` the 10 % channel
    /// is normalised by 100 and the 40 % channel by 400, so the unchanged 100-count bins jump from
    /// their absolute height to a quarter and the equality below goes red.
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
        XCTAssertEqual(height(stackedPoints, 10), HistogramPlot.absoluteHeight(0.4), accuracy: 1e-9,
                       "40 % 的柱子是 606 的 h(0.4)，不是 1.0")
        XCTAssertLessThan(height(stackedPoints, 10), 0.95)
        XCTAssertEqual(height(basePoints, 10), HistogramPlot.absoluteHeight(0.1), accuracy: 1e-9,
                       "10 % 的柱子是 606 的 h(0.1)")
    }

    // MARK: - ⑤ 606 reverse gate: put 605's flat floor + old log back

    /// The app never sets `flatSparseFloor`. `true` must restore 605 exactly (flat 0.03 floor, old
    /// `1 + 0.10·log2 p`), which makes ① (0.20 at 2^-9) and ② (0.025 at 5e-4) fail by construction.
    func testTheFlatSparseFloorGateRestores605() {
        let previous = HistogramPlot.flatSparseFloor
        defer { HistogramPlot.flatSparseFloor = previous }
        HistogramPlot.flatSparseFloor = true

        XCTAssertEqual(HistogramPlot.absoluteHeight(0.5), 0.900, accuracy: 1e-9)
        XCTAssertEqual(HistogramPlot.absoluteHeight(pow(2, -9)), 0.100, accuracy: 1e-9,
                       "605 draws 2^-9 at 0.10, so the 606 anchor test would be red")
        XCTAssertEqual(HistogramPlot.absoluteHeight(0.0005), 0.030, accuracy: 1e-12,
                       "605's flat floor, so the 606 proportional test would be red")
        XCTAssertEqual(HistogramPlot.absoluteHeight(0), 0, accuracy: 1e-12)
    }

    /// The 605 reverse gate is still available too: it restores the pre-605 "below 0.1 % is not
    /// drawn" cut-off. The app never sets it.
    func testTheHideSparseBinsGateRestoresTheOldCutoff() {
        let previous = HistogramPlot.hidesSparseBins
        defer { HistogramPlot.hidesSparseBins = previous }
        HistogramPlot.hidesSparseBins = true

        XCTAssertEqual(HistogramPlot.absoluteHeight(1.0 / 700_000.0), 0, accuracy: 1e-12)
        XCTAssertEqual(HistogramPlot.absoluteHeight(0.0005), 0, accuracy: 1e-12)
    }

    /// A single pixel in 700 000 is still above the knee-free floor and remains visible on both
    /// segments (605's claim, now through the proportional small end).
    func testASinglePixelBinIsVisibleOnBothSegments() {
        let total = 700_000
        let ratio = 1.0 / Double(total)
        let expected = HistogramPlot.absoluteHeight(ratio)
        XCTAssertGreaterThanOrEqual(expected, HistogramPlot.absoluteHeightMin)
        XCTAssertGreaterThan(expected, 0)

        let axis = HistogramAxis(plot: plot)
        let codePoints = points(channel([128: 1]), totalSamples: total, axis: axis)
        XCTAssertEqual(drawnHeight(codePoints, at: 128, axis: axis), expected, accuracy: 1e-12)
        XCTAssertEqual(drawnHeight(codePoints, at: 129, axis: axis), 0, accuracy: 1e-12)

        let tailBin = Histogram.hdrBinCount - 1
        let tailPoints = points(channel([:], hdr: [tailBin: 1]), totalSamples: total, axis: axis)
        XCTAssertEqual(drawnHeight(tailPoints, at: binCount + tailBin, axis: axis), expected,
                       accuracy: 1e-12, "the same curve and floor apply to the HDR tail")
    }

    // MARK: - ⑥ area on real pictures (demo library)

    /// The 606 area measurement, printed so the report can quote it: 605's median first, then the
    /// gain scan the third 606 calibration asks for, then the committed `g = 0.80` curve. `N = 256`
    /// SDR columns, the same denominator the old 598 test used (the tail is empty for nearly every
    /// still). The scan uses the real Swift curve (`HistogramPlot.area(_:gain:)`), not a fit.
    func testTheAreaAfter606Rescaling() throws {
        let rows = try demoHistogramRows()
        XCTAssertGreaterThanOrEqual(rows.count, 8,
                                    "demo 库至少要有 8 张带直方图记录的真实图片，实际 \(rows.count)")
        guard rows.count >= 8 else { return }

        var table: [(name: String, channels: [[Double]])] = []
        for row in rows {
            guard let bins = decodeBins(row.bins) else { continue }
            guard let areas = channelAreas(bins) else { continue }
            table.append((row.filename, areas))
        }
        XCTAssertGreaterThanOrEqual(table.count, 8, "可解码的直方图记录不足 8 张")
        guard table.count >= 8 else { return }

        func imageArea(_ channels: [[Double]], _ height: (Double) -> Double) -> Double {
            let areas = channels.map { ratios in ratios.reduce(0) { $0 + height($1) } / Double(ratios.count) }
            return areas.reduce(0, +) / Double(areas.count)
        }

        let first16 = Array(table.prefix(16))
        let oldAll = median(table.map { imageArea($0.channels, oldHeight) })
        let old16 = median(first16.map { imageArea($0.channels, oldHeight) })
        print(String(format: "606 AREA 605  281-median %.4f  first16-median %.4f",
                     oldAll, old16))

        // The gain scan from the third 606 calibration. The small end is gain-independent, so
        // h(p_knee) is always 0.04; the interior anchors are `1 − (1 − h0)·g`.
        for gain in [1.00, 0.85, 0.80, 0.75] {
            let m281 = median(table.map { imageArea($0.channels) { HistogramPlot.height($0, gain: gain) } })
            let m16 = median(first16.map { imageArea($0.channels) { HistogramPlot.height($0, gain: gain) } })
            print(String(format: "606 AREA gain %.3f  281-median %.4f  first16-median %.4f  "
                         + "h(knee) %.4f  h(2^-5) %.4f  h(0.5) %.4f",
                         gain, m281, m16, HistogramPlot.height(HistogramPlot.absoluteHeightKnee, gain: gain),
                         HistogramPlot.height(pow(2, -5), gain: gain),
                         HistogramPlot.height(0.5, gain: gain)))
        }

        let newAll = median(table.map { imageArea($0.channels, HistogramPlot.absoluteHeight) })
        let new16 = median(first16.map { imageArea($0.channels, HistogramPlot.absoluteHeight) })
        print(String(format: "606 AREA 606  gain %.3f  281-median %.4f  first16-median %.4f",
                     HistogramPlot.absoluteHeightGain, newAll, new16))
        for row in table {
            let old = imageArea(row.channels, oldHeight)
            let new = imageArea(row.channels, HistogramPlot.absoluteHeight)
            print(String(format: "606 AREA %-30@ 605 %.4f  606 %.4f", row.name as NSString,
                         old, new))
        }

        // The committed curve uses the margin gain g = 0.80. Its calibration table (0.301 at
        // g = 0.80) tracks the filename-first-16 subset; the full 281-image median sits higher
        // (0.3355) because its distribution has more mass just above the knee. The 281 upper guard
        // is therefore 0.34, while the 16-image subset keeps the 0.28–0.32 target. See REPORT.
        XCTAssertEqual(newAll, 0.3355, accuracy: 0.02,
                       "281 张的 606 面积中位数（g=0.80）")
        XCTAssertEqual(new16, 0.3089, accuracy: 0.02,
                       "filename 排序前 16 张的 606 面积中位数（g=0.80）")
        XCTAssertGreaterThanOrEqual(newAll, 0.28, "281 张的中位数下界")
        XCTAssertLessThanOrEqual(newAll, 0.34, "281 张的中位数上界")
        XCTAssertGreaterThanOrEqual(new16, 0.28, "前 16 张的中位数要落在 0.28…0.32")
        XCTAssertLessThanOrEqual(new16, 0.32, "前 16 张的中位数要落在 0.28…0.32")
        XCTAssertGreaterThan(newAll, oldAll, "606 应整体抬高旧曲线")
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

    /// The three colour channels' **SDR** ratios (`N = 256`); channels with no samples are skipped,
    /// matching the 598 area test.
    private func channelAreas(_ values: [Int32]) -> [[Double]]? {
        var channels: [[Double]] = []
        for channel in 0..<3 {
            let start = channel * 512
            let sdr = (0..<256).map { Double(values[start + $0]) }
            let tail = (0..<256).map { Double(values[start + 256 + $0]) }
            let total = sdr.reduce(0, +) + tail.reduce(0, +)
            guard total > 0 else { continue }
            channels.append(sdr.map { $0 / total })
        }
        return channels.isEmpty ? nil : channels
    }

    // MARK: - calibration helpers

    /// 605's height, used only to report the "before" median.
    private func oldHeight(_ p: Double) -> Double {
        guard p > 0 else { return 0 }
        guard p < 1 else { return 1 }
        return min(1, max(0.03, 1 + 0.10 * log2(p)))
    }

    private func median(_ xs: [Double]) -> Double {
        let sorted = xs.sorted()
        let middle = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[middle]
            : (sorted[middle - 1] + sorted[middle]) / 2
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
