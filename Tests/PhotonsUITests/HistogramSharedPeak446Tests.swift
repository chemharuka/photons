import XCTest
import AppKit
import PhotonsCore
import PhotonsUI

/// 446 — the three curves share **one** height rule.
///
/// 446 introduced a shared ceiling so the three colours could be compared; **598 changed the rule
/// from a shared peak to an absolute share of the sample**. These tests keep the 446 claim that the
/// three channels are drawn on one yardstick, and now pin the new yardstick: the same count is the
/// same height on every colour, and the height comes from `HistogramPlot.absoluteHeight`, not from
/// any channel's peak. `scalePeak` remains as the legacy (and reverse-gate) definition.
final class HistogramSharedPeak446Tests: XCTestCase {

    private let binCount = 256
    private let plot = NSRect(x: 0, y: 0, width: 300, height: 58)

    /// A channel with `counts` samples in the named code bins and nothing elsewhere.
    private func channel(_ counts: [Int: Int]) -> HistogramChannel {
        HistogramChannel(bins: (0..<binCount).map { counts[$0] ?? 0 },
                         hdrBins: [],
                         clippedHDR: 0, clippedScreen: 0, clippedBlack: 0)
    }

    private func points(_ channel: HistogramChannel, totalSamples: Int,
                        axis: HistogramAxis) -> [CGPoint] {
        HistogramCardFormat.points(channel, binCount: binCount, axis: axis,
                                   totalSamples: totalSamples)
    }

    /// The y of a code bin in the returned path: point 0 is the baseline corner.
    private func y(ofBin bin: Int, in points: [CGPoint]) -> CGFloat {
        points[bin + 1].y
    }

    // MARK: - the shared peak

    /// The legacy shared-peak arithmetic is still available (it is what `relativeToPeak` switches
    /// back to), so its answers stay pinned even though the card no longer draws with them.
    func testTheSharedPeakIsTheTallestInteriorBinAcrossChannels() {
        let red = channel([10: 100])
        let green = channel([20: 50])
        let blue = channel([30: 25])

        XCTAssertEqual(HistogramCardFormat.scalePeak([red, green, blue]), 100)
        XCTAssertEqual(HistogramCardFormat.scalePeak(red), 100)
        XCTAssertEqual(HistogramCardFormat.scalePeak(green), 50)
        XCTAssertEqual(HistogramCardFormat.scalePeak(blue), 25)
    }

    /// **598 contract change (heights rescaled by 606).** The three channels of one measurement share
    /// `totalSamples`; a bin's height is its own share of that sample. 50 / 25 / 12.5 % land on the
    /// 606 curve — whatever `absoluteHeight` answers — not at 1.00 / 0.50 / 0.25 of the tallest count.
    func testTheSameSampleShareMapsToTheSameHeightOnEveryChannel() {
        let red = channel([10: 100])
        let green = channel([20: 50])
        let blue = channel([30: 25])
        let axis = HistogramAxis(plot: plot)
        let totalSamples = 200

        let redPoints = points(red, totalSamples: totalSamples, axis: axis)
        let greenPoints = points(green, totalSamples: totalSamples, axis: axis)
        let bluePoints = points(blue, totalSamples: totalSamples, axis: axis)

        let bottom = axis.plot.maxY
        let height = axis.plot.height
        XCTAssertEqual(redPoints.map(\.y).min()!, bottom - height * HistogramPlot.absoluteHeight(0.5),
                       accuracy: 1e-9)
        XCTAssertEqual(greenPoints.map(\.y).min()!,
                       bottom - height * HistogramPlot.absoluteHeight(0.25), accuracy: 1e-9)
        XCTAssertEqual(bluePoints.map(\.y).min()!,
                       bottom - height * HistogramPlot.absoluteHeight(0.125), accuracy: 1e-9)
    }

    /// The machine-checkable form of "one yardstick": the same count lands at the same y on all
    /// three curves, whatever colour owns the tallest bin.
    func testTheSameCountMapsToTheSameHeightOnEveryChannel() {
        let red = channel([10: 50, 15: 100])   // owns the tallest bin
        let green = channel([20: 50])
        let blue = channel([30: 50])
        let axis = HistogramAxis(plot: plot)
        let totalSamples = 200

        let redY = y(ofBin: 10, in: points(red, totalSamples: totalSamples, axis: axis))
        let greenY = y(ofBin: 20, in: points(green, totalSamples: totalSamples, axis: axis))
        let blueY = y(ofBin: 30, in: points(blue, totalSamples: totalSamples, axis: axis))

        XCTAssertEqual(redY, greenY, accuracy: 1e-9)
        XCTAssertEqual(greenY, blueY, accuracy: 1e-9)
        // 50 / 200 = 25 % → the 606 absolute height, shared by every colour.
        XCTAssertEqual(redY, axis.plot.maxY - axis.plot.height * HistogramPlot.absoluteHeight(0.25),
                       accuracy: 1e-9)
    }

    /// Reverse control: `scalePeak` still answers 50 for this channel, but drawing no longer uses it.
    /// The height is the share (50 / 200 = 25 %), not "the only bin reaches the top".
    func testTheLegacyPeakNoLongerSetsTheHeight() {
        let green = channel([20: 50])
        let axis = HistogramAxis(plot: plot)
        let ownPeak = HistogramCardFormat.scalePeak(green)
        XCTAssertEqual(ownPeak, 50)

        let greenPoints = points(green, totalSamples: 200, axis: axis)
        XCTAssertEqual(greenPoints.map(\.y).min()!,
                       axis.plot.maxY - axis.plot.height * HistogramPlot.absoluteHeight(0.25),
                       accuracy: 1e-9)
    }
}
