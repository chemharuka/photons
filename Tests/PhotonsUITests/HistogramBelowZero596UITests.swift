import XCTest
import AppKit
import PhotonsCore
import PhotonsUI
import PhotonsLocalization

/// 596 — the **representation** of a negative Rec.2020 component in the two UI surfaces.
///
/// The data is right: a saturated cyan/blue has a negative red (and often green), and 596 keeps that
/// out of bin 0 (`HistogramBelowZero596Tests` pins the counts). This file pins what the owner sees:
///
///   ① a negative channel prints its signed **linear** value (`−0.0100`) followed by 「越界」, while a
///      non-negative pixel's row is byte for byte what it was before 596;
///   ② the reverse gate restores the old clamped `0`, which is what makes ① load-bearing;
///   ③ the card's 越界 marker is **zero width** when no channel has a negative sample — an ordinary
///      picture's plot does not move — and a fixed-width bar plus `R 69% · G 74% · B 2%` when one does.
@MainActor
final class HistogramBelowZero596UITests: XCTestCase {

    private let cardWidth: CGFloat = 244
    private let cardHeight = HistogramCardView.contentHeight

    // MARK: - fixtures

    /// A 100-sample measurement with the chosen number of strictly-negative samples per channel; the
    /// rest sit in one mid bin so the curve has a height.
    private func histogram(redBelow: Int = 0, greenBelow: Int = 0, blueBelow: Int = 0) -> Histogram {
        func channel(_ below: Int) -> HistogramChannel {
            var bins = [Int](repeating: 0, count: 256)
            bins[128] = max(100 - below, 0)
            return HistogramChannel(bins: bins, hdrBins: [], clippedHDR: 0, clippedScreen: 0,
                                    clippedBlack: Double(below) / 100, belowZero: below)
        }
        let red = channel(redBelow)
        return Histogram(binCount: 256, sampleCount: 100,
                         canvas: ImageSize(width: 100, height: 100),
                         roi: ImageRect(x: 0, y: 0, width: 100, height: 100),
                         sampleSize: ImageSize(width: 10, height: 10),
                         primaries: .rec2020, headroom: 1,
                         red: red, green: channel(greenBelow), blue: channel(blueBelow),
                         luma: red)
    }

    private func drawnCard(histogram: Histogram?) -> HistogramCardView {
        let card = HistogramCardView()
        card.frame = NSRect(x: 0, y: 0, width: cardWidth, height: cardHeight)
        card.appearance = NSAppearance(named: .aqua)
        card.histogram = histogram
        render(card)
        return card
    }

    @discardableResult
    private func render(_ card: HistogramCardView) -> NSBitmapImageRep {
        let scale: CGFloat = 2
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                   pixelsWide: Int(card.bounds.width * scale),
                                   pixelsHigh: Int(cardHeight * scale),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                   isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: card.bounds.width, height: cardHeight)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        card.draw(card.bounds)
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    // MARK: - ① the pointer's row says the sign

    func testNegativeChannelPrintsSignedLinearValueAndMarker() {
        // **The gate ships off.** Do not turn it off here: flipping the shipped value must break
        // this test, and the first break is this line.
        XCTAssertFalse(HistogramBelowZero596.filesNegativesIntoBinZero, "the gate ships off")

        let pixel = PointerPixel(linearRed: -0.01, green: 0.2, blue: 0.3, histogram: nil)
        XCTAssertTrue(pixel.channels[0].isBelowZero)
        XCTAssertEqual(pixel.channels[0].text, "−0.0100", "签名的小数线性值，不是 0")
        XCTAssertEqual(pixel.channelTexts[0], "−0.0100 \(Loc.t("越界"))")
        XCTAssertFalse(pixel.channelTexts[1].contains(Loc.t("越界")), "越界是逐通道的")
        XCTAssertEqual(pixel.channelRowText,
                       "R −0.0100 \(Loc.t("越界")) G 124 B 149")

        // The code axis is still clamped (an all-negative pixel's luma has no code and lands in bin 0),
        // but the linear reading is not: this is the difference 596 is about.
        let allNegative = PointerPixel(linearRed: -0.01, green: -0.02, blue: -0.03, histogram: nil)
        XCTAssertEqual(allNegative.bin, 0, "code 轴仍然夹到 0")
        XCTAssertTrue(allNegative.channels.allSatisfy(\.isBelowZero))
        XCTAssertFalse(pixel.channels[0].isOverWhite)

        // **Across the board non-negative** → byte for byte the pre-596 row.
        let normal = PointerPixel(linearRed: 0.1, green: 0.2, blue: 0.3, histogram: nil)
        XCTAssertEqual(normal.channelRowText, "R 89 G 124 B 149")
        XCTAssertEqual(normal.channelTexts, ["89", "124", "149"])
        XCTAssertEqual(normal.channels, [.code(89), .code(124), .code(149)])
    }

    /// The card paints the same string the core value formats (one formatting path, no second copy).
    func testTheCardPaintsTheSignedReading() {
        XCTAssertFalse(HistogramBelowZero596.filesNegativesIntoBinZero, "the gate ships off")
        let card = drawnCard(histogram: nil)
        let pixel = PointerPixel(linearRed: -0.01, green: 0.2, blue: 0.3, histogram: nil)
        card.showPointerReadout(pixel)
        render(card)
        XCTAssertEqual(card.channelRowText, pixel.channelRowText)
        XCTAssertTrue(card.channelRowText.contains("−0.0100"))
        XCTAssertTrue(card.channelRowText.contains(Loc.t("越界")))
    }

    // MARK: - ② the reverse gate

    func testReverseGateRestoresTheClampedZeroReading() {
        XCTAssertFalse(HistogramBelowZero596.filesNegativesIntoBinZero, "the gate ships off")
        defer { HistogramBelowZero596.filesNegativesIntoBinZero = false }
        HistogramBelowZero596.filesNegativesIntoBinZero = true
        let pixel = PointerPixel(linearRed: -0.01, green: 0.2, blue: 0.3, histogram: nil)
        XCTAssertEqual(pixel.channels[0], .code(0), "gate on: the old clamp to code 0")
        XCTAssertFalse(pixel.channels[0].isBelowZero)
        XCTAssertEqual(pixel.channelRowText, "R 0 G 124 B 149")
        XCTAssertFalse(pixel.channelRowText.contains(Loc.t("越界")))
    }

    // MARK: - ③ the card's marker

    func testTheMarkerIsZeroWidthWithoutNegativesAndFixedWidthWithThem() {
        let quiet = drawnCard(histogram: histogram())
        XCTAssertTrue(quiet.belowZeroMarkerRect.isEmpty,
                      "无越界样本 ⇒ 标记零宽，普通照片的像素与 596 之前一致")
        XCTAssertTrue(quiet.belowZeroLabelRect.isEmpty)
        XCTAssertEqual(quiet.belowZeroText, "")

        let marked = drawnCard(histogram: histogram(redBelow: 69, greenBelow: 74, blueBelow: 2))
        XCTAssertEqual(marked.belowZeroMarkerRect.width, HistogramCardView.belowZeroMarkerWidth,
                       accuracy: 0, "有越界样本 ⇒ 固定宽度")
        XCTAssertGreaterThan(marked.belowZeroMarkerRect.height, 0)
        XCTAssertFalse(marked.belowZeroLabelRect.isEmpty)
        XCTAssertEqual(marked.belowZeroText,
                       "\(Loc.t("越界")) R 69% · G 74% · B 2%")
        // The marker sits left of the first code column (the plot starts at x = 0).
        XCTAssertEqual(marked.belowZeroMarkerRect.minX, 0, accuracy: 0)
    }
}
