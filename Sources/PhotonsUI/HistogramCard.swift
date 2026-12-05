import PhotonsLocalization
import AppKit
import SwiftUI
import PhotonsCore

// MARK: - the histogram card
//
// **Three** series (R, G, B) drawn additively from the bins `RenderGraph.measureHistogram` measured —
// each at full strength inside a transparency layer, so overlapping curves read as light: red + green
// is yellow, all three are white (403: the luma outline is gone, its measurement is not) — the three
// clipping numbers under them (过白 / 削顶 / 削底), **one** readout row, and one click target: 过白
// toggles the highlight warning on the canvas.
//
// **The per-channel percentages row is gone** (2026-10-26): 「不再展示过白的 RGB 比例，把这个位置换成鼠标
// 指针位置处像素的 RGB 值」. **The brightness row is gone as well** (023, 2026-10-26): 「不需要亮度信息了，
// 只要 RGB 值，而且样式和鼠标悬停在直方图上的 RGB 像素个数指示保持一致」. So there is exactly **one** row
// under the clipping numbers — one slot, one height, one question at a time:
//
//   · pointer on the **picture** → `R 245 G 128 B 64`, that pixel's three channels of the **picture's own
//     light** (the measurement's scene-linear sample, not S4's clamped frame — 2026-10-27): an sRGB code
//     0–255 at or below white, and `+x.x` stops for a channel above it, painted in the clipping colour
//     (`ClippingMark`, `#FF00C7`) for that segment alone;
//   · pointer on the **plot**    → `R 1284 G 1291 B 1206`, that bin's R/G/B sample counts;
//   · anywhere else              → `R G B` **without numbers** — the letters are permanently on screen
//     (2026-10-27), only the values need a pointer. The same slot, the same height.
//
// **Both rows share one three-column grid** (2026-10-27). 过白 / 削顶 / 削底 no longer flow left to right:
// each label starts at the x of the channel letter below it (`channelColumnStarts`), so the columns are a
// function of the fonts and the card's width only — never of a percentage's width, a value's length or
// where the pointer is.
//
// Both contents are laid out by the same `paintGroups` in the same face and colour (`numberFont` +
// `HistogramCardReadability.readoutColor`), so the pixel reading and the counts indicator are the *same*
// indicator with different digits — 「样式…保持一致」 as an identity the tests compare, not as a promise.
// The percentages are still *measured* (`clipHighTextByChannel`) and still printed by the CLI and
// `--ui-smoke`'s identity check — they are simply not painted and not spoken.
//
// **The plot has two segments** (2026-10-26, split 50/50 on 2026-10-27 / 068): 0…1 on a linear code
// axis for the left **half**, then the **4-stop** exponential tail (`HistogramAxis`,
// `Histogram.maxStops`) for the right half. The split is a proportion, not a fixed point width, so
// every card width gets the same 50/50 — the owner's 「左侧 50% 是 sdr，右侧 50% 是 hdr」 — and the
// tail's stops are `plot.width / 8` apart (50 pt on a 400 pt card, 30.5 pt on the inspector's 244 pt).
// Everything right of the dashed orange tick is light this panel cannot show: the tick is the display
// ceiling (`log2(headroom)` stops above white). **It is the live screen's budget** (2026-10-27): the
// card asks a `HeadroomSource` — the loupe in the app, a fixed value in the tests — after every
// presented frame, on the window/app notifications, and on a 0.5 s timer that runs only while the card
// is visible, because macOS moves `maximumExtendedDynamicRangeColorComponentValue` when the brightness
// slider moves and posts nothing at all. A measurement's own headroom is only the fallback for a card
// with no source. On an SDR screen the tick sits exactly on the SDR/tail boundary, which is the honest
// picture: no headroom at all. The row's clipping ink uses the same number (`effectiveHeadroom`), so
// "the tick is here" and "this `+x.x` is lost" are one statement — and since 464 the 削顶 percentage is
// derived from the bins for that same live number, so a brightness change moves the tick, the chip and
// the percentage together without re-measuring.
//
// Decisions worth writing down:
//
//   · **The numbers come from `Histogram`, never from a second measurement.** The card formats
//     `HistogramChannel.clippedHDR` / `clippedBlack` — the same values the CLI prints and the tests
//     assert — so "what the card says" and "what Core measured" cannot drift, and `--ui-smoke` checks
//     the identity by reformatting the measurement. 削顶 is the exception by design (464): its *bins*
//     are Core's, but the fraction is `clippedFraction(atOrAbove: effectiveHeadroom)` because the
//     screen is a query, not a measurement input. `clippedScreen` stays as the frozen diagnostic.
//   · **The histogram is of the picture, not of the frame** (005, 2026-10-26). `LoupeController`
//     measures the whole photo once per edit (`RenderGraph.measureHistogram`: a whole-picture render
//     at thumbnail scale, counted before S4) and hands the payload to the session; a frame render no
//     longer measures anything, so panning and zooming cannot move a bin. That is why 「采样 N px」 is
//     the same number at fit, at 1:1 and at 400 %, and why the plot can show light above 1.0 on an
//     SDR panel.
//   · **A stale plot is the design.** The measurement is debounced ~120 ms behind an edit and no
//     gesture triggers one, so `histogram` is always "the last measurement of the document that is on
//     screen", and it never goes nil mid-gesture (which is why `LoupeController.recordMeasurements`
//     publishes only non-nil).
//   · **The region is the picture, always.** There is no ROI any more: the measurement renders the
//     whole picture at its own thumbnail scale, so a `fit` frame's matte bars cannot reach bin 0 and a
//     1:1 window cannot measure only the window.
//   · **The deleted caption line is now the pointer's reading** (010, 2026-10-26). The owner removed the
//     painted 「采样 N px · 直方图 256+256 档」 line; the space it left carries a hover readout instead
//     — the code (0–255) or the tail's stop (`+1.00 档 (2.0×)`, per "＋1 档 = 2×") on the left, and
//     that bin's R/G/B counts on the right, in the *same* 9.5 pt semibold digits as 过白/削顶. It is
//     driven by a tracking area over the plot only, and mouse-out clears it (nothing is painted).
//
// The card is AppKit rather than SwiftUI because it has to be *measurable*: the smoke reads the
// histogram it drew, the bin count of the path it built, the axis split and ceiling tick it laid
// out, the exact strings and rects of both readout rows, then clicks 过白 through `mouseDown` — none
// of which a SwiftUI `Canvas` exposes.

public final class HistogramCardView: NSView {

    /// What the card is showing. Set from the frame the loupe presented (`nil` before the first).
    public var histogram: Histogram? {
        didSet {
            guard histogram != oldValue else { return }
            // A measurement carries its own headroom. Without an injected source that is the ceiling
            // (the pre-2026-10-27 rule) — so the cached live value is dropped and the draw re-derives
            // it. With a source, the live screen wins and the measurement's number is only a fallback.
            if headroomSource == nil { displayedHeadroom = nil }
            // A new measurement moves the counts under the pointer, so the row follows it: the bin is
            // the same bin, its numbers are not.
            refreshReadoutRow()
            needsDisplay = true
            updateAccessibilityHelp()
        }
    }

    /// The canvas overlay state, so the 过白 number can read as on/off (it is the same toggle).
    public var showsHighlightWarning: Bool = false {
        didSet { if showsHighlightWarning != oldValue { needsDisplay = true } }
    }

    /// What a click on 过白 does. The card itself changes nothing — the session owns the flag.
    public var onToggleHighlightWarning: (() -> Void)?

    // MARK: what the smoke reads back

    /// Channels whose path was actually built in the last `draw` (**3** when there is a histogram: 403
    /// dropped the painted luma outline, the measurement and its readouts stay).
    public private(set) var lastDrawnSeries = 0
    /// Bins the last path was built from, **both segments** (256 + 256 = 512 today).
    public private(set) var lastDrawnBins = 0
    /// How many of those were tail bins (0 without a histogram).
    public private(set) var lastDrawnHDRBins = 0
    /// The axis the last `draw` laid out: the 30 pt-per-stop rule and the SDR/tail split are asserted
    /// from this, not from pixels.
    public private(set) var lastAxis: HistogramAxis?
    /// Where the display-ceiling tick was painted, and what it means in stops above white.
    public private(set) var lastCeilingMarkerX: CGFloat = .nan
    public private(set) var lastCeilingStops: Double = 0
    /// The headroom the tick was painted for, and the chip's text — read back off the draw, so
    /// "the number followed the screen" is asserted on the paint rather than on the input.
    public private(set) var lastCeilingHeadroom: Double = 1
    public private(set) var lastCeilingText = ""
    /// 596 — the 越界 marker left of the code axis, as painted (`nil`/zero when no sample is negative).
    ///
    /// Fixed width (`belowZeroMarkerWidth`) when it exists, **zero** when it does not, so an ordinary
    /// picture's plot is pixel-identical to before 596. The rect is exposed so the acceptance can
    /// assert `isEmpty` on a measurement whose channels have no negative samples.
    public private(set) var belowZeroMarkerRect: NSRect = .zero
    /// Where the `越界 R 69% · G 74% · B 2%` label was painted; `.zero` when the marker is absent.
    public private(set) var belowZeroLabelRect: NSRect = .zero
    /// The marker's label exactly as painted (`""` when there is nothing out of range).
    public private(set) var belowZeroText = ""

    /// The clipping percentages exactly as painted, in the luma channel (what the numbers mean).
    public private(set) var clipHighText = "—"
    public private(set) var clipLowText = "—"
    public private(set) var clipCeilingText = "—"
    public private(set) var clipHighTextByChannel: [String] = ["—", "—", "—", "—"]
    /// Where 过白 was painted, in view coordinates — so a synthetic click can aim at it.
    public private(set) var clipHighHitRect: NSRect = .zero
    public private(set) var clipLowHitRect: NSRect = .zero
    /// The clipping row's three labels (过白 / 削顶 / 削底) and three percentages, as painted.
    ///
    /// These exist because the two text rows are laid out from **one** grid (2026-10-27): a label's
    /// `minX` and the channel letter under it are the same column start, and that is asserted off the
    /// paint rather than off the arithmetic that produced it.
    public private(set) var clipLabelRects: [NSRect] = []
    public private(set) var clipNumberRects: [NSRect] = []
    /// The three column starts (R, G, B) the last `draw` laid **both** rows out from.
    public private(set) var readoutColumnStarts: [CGFloat] = []

    // MARK: the card's one number font (2026-10-26)
    //
    // 过白 / 削顶 / 削底 and the hover readout are the *same* size and weight by the owner's request
    // ("lastNoteColor 的字体要更大，和过白/等保持一致"). One constant, used by both call sites, so
    // "the same" is an identity the tests can assert (`hoverNumberFont == clipNumberFont`) rather
    // than two literals that happen to agree today.
    /// The row's **size**, and the only place it is written down (2026-10-27).
    ///
    /// The coloured `R`/`G`/`B` letters used to be 8 pt bold beside 9.5 pt digits, and the owner saw it:
    /// 「彩色的 RGB 三个字母大小，调整大一些和数值的 px 一致」. Two independent literals is how they
    /// drifted, so the size is one constant and both faces are built from it — the digits semibold, the
    /// letters bold (a label, not a digit), same point size, same cap height.
    public static let readoutFontSize: CGFloat = 9.5
    public static let numberFont = NSFont.monospacedDigitSystemFont(ofSize: readoutFontSize,
                                                                  weight: .semibold)
    public static var hoverNumberFont: NSFont { numberFont }
    public static var clipNumberFont: NSFont { numberFont }

    // MARK: the one row at the bottom of the card (018 → 023, revised 2026-10-26)
    //
    // One row, two contents, one rule for each:
    //
    //   · **the pixel's channels** — `R 245 G 128 B 64`, the pixel under the pointer's three channels
    //     (SDR code 0–255, or `+x.x` stops for a channel above display white);
    //   · **the bin's counts** — `R 1284 G 1291 B 1206`, that bin's R/G/B sample counts.
    //
    // 023 deleted the second row (the pixel's brightness) and the `.image` state with it: 「不需要亮度信息
    // 了，只要 RGB 值」. The two remaining contents cannot be true at once (one pointer), so they share
    // **one slot** — `channelRowRect == readoutRowRect` — and the row therefore never jumps by a line.
    //
    // The *percentages* row the card used to paint here is gone too: 「不再展示过白的 RGB 比例，把这个位置换成
    // 鼠标指针位置处像素的 RGB 值」. `clipHighTextByChannel` is still measured (it is what the CLI and the
    // 过白 identity check read) but it is no longer painted and no longer speaks in accessibility.

    /// The bin the pointer is over the plot at, `nil` when it is not over the plot.
    public private(set) var hoverReading: HistogramHoverReading?
    /// The pixel the pointer is over the picture at, as published by the loupe (`PointerReadoutTarget`).
    public private(set) var pointerPixel: PointerPixel?
    /// What the one row is showing when the pointer is over the **plot** — `.histogram` — or `.idle`.
    ///
    /// 023 removed the `.image` case: the pixel's brightness is not shown any more (「不需要亮度信息了」), and
    /// the pixel's *channels* are the channel row's content, painted in this same slot from
    /// `pointerPixel`. So the readout state only ever describes the plot half of the row.
    public private(set) var readoutState: HistogramReadoutRow = .idle

    /// The one row's slot — **the same rect whether it paints the cursor's RGB, the bin's counts, or
    /// nothing at all**, and the same rect as `readoutRowRect` (one row, two contents).
    public private(set) var channelRowRect: NSRect = .zero
    /// The three values the channel row painted (`["245", "128", "+0.6"]`), `[]` when it is blank.
    public private(set) var channelRowValues: [String] = []
    /// The channel row as one string — `R 245 G 128 B 64`, or `""` when nothing is painted. No `%`
    /// can appear in it: that is the owner's 「不再展示过白的 RGB 比例」 as a string the tests read.
    public private(set) var channelRowText = ""
    /// How wide the channel row's paint really is (`0` when blank) — the layout fit is asserted from
    /// this rather than from a stored string width.
    public private(set) var channelRowWidth: CGFloat = 0

    /// The slot the row occupies — **the same rect in both states and when idle**, which is the owner's
    /// 「保留这行的高度不要乱动」 as a number the tests can compare with `accuracy: 0`. It is the *same*
    /// rect as `channelRowRect`: 023 left the card with one row, not two.
    public private(set) var readoutRowRect: NSRect = .zero
    /// What was actually painted inside the row by the **counts** half (`.zero` for `.idle`, and `.zero`
    /// when the row is painting the pixel's channels instead).
    public private(set) var readoutContentRect: NSRect = .zero

    // The three groups, as painted, for both contents of the row: the letters' rects (their `minX` is
    // what 「三个字母位置恒定」 means), the values' rects (left-aligned one space after the letter), and
    // the **colours the letters were painted with** — a readback of the paint, not of the constant.
    public private(set) var channelLetterRects: [NSRect] = []
    public private(set) var channelValueRects: [NSRect] = []
    public private(set) var channelLetterColors: [NSColor] = []
    public private(set) var readoutLetterRects: [NSRect] = []
    public private(set) var readoutValueRects: [NSRect] = []
    public private(set) var readoutLetterColors: [NSColor] = []

    /// The face and colour each half's **values** were painted with, read back from the paint.
    ///
    /// This is the pair 023 is about: 「样式和鼠标悬停在直方图上的 RGB 像素个数指示保持一致」. The test
    /// compares the two states' pairs to each other *and* to `numberFont` / `readoutColor(isDark:)`,
    /// so "the same" is an identity read off the paint rather than two literals that happen to agree.
    public private(set) var channelValueFont: NSFont = HistogramCardView.numberFont
    public private(set) var channelValueColor: NSColor = .labelColor
    /// The colours the channel row painted each **value** with, in R/G/B order — the paint's own
    /// readback, so "the over-white segment is the clipping colour and its neighbours are not" is
    /// asserted off the draw rather than off the constant (2026-10-27).
    public private(set) var channelValueColors: [NSColor] = []
    /// Which channels were beyond the **live ceiling** when the row was painted
    /// (`pixel.channelsBeyond(headroom:)`) — the ink predicate itself, so "the segment that is magenta
    /// is the segment that is lost" is read off the draw rather than derived a second time.
    public private(set) var channelOverWhite: [Bool] = []
    public private(set) var readoutValueFont: NSFont = HistogramCardView.numberFont
    public private(set) var readoutValueColor: NSColor = .labelColor
    /// The counts half's per-group value colours — always the neutral `readoutColor`: a count is a
    /// number of pixels, never light, so nothing there can be above white.
    public private(set) var readoutValueColors: [NSColor] = []

    /// The values the counts half painted, per group (`["1284", "1291", "1206"]`); `[]` when the row is
    /// painting the pixel's channels or nothing at all.
    public private(set) var readoutValueTexts: [String] = []
    /// How many `draw`s painted anything in the row from the **counts** half (`.idle` paints nothing:
    /// this does not move, and the pixel half is counted by its own rects, not here).
    public private(set) var readoutPaintCount = 0

    /// The one row's fixed height, from the face it is painted in — a font constant, never a function
    /// of the text, which is what makes `.idle` occupy the same height as a reading.
    public static let readoutRowHeight: CGFloat = {
        let font = HistogramCardView.numberFont
        let size = ("0" as NSString).size(withAttributes: [.font: font])
        return (size.height).rounded(.up)
    }()

    /// The same height under the channel row's old name. 023 collapsed the two rows into one, so there is
    /// one height; the alias stays because the pixel row's readback (`channelRowRect.height`) and the
    /// `--ui-smoke` legibility check are written against it.
    public static let channelRowHeight: CGFloat = readoutRowHeight

    /// The channel letters' face: **the same size as the values** (2026-10-27), bold so a letter still
    /// reads as a label rather than a digit. One size constant (`readoutFontSize`), two weights — the
    /// owner's 「字母…和数值的 px 一致」 is about size, and the tests compare the two faces' point size and
    /// cap height, not their weight.
    public static let channelLetterFont = NSFont.monospacedDigitSystemFont(ofSize: readoutFontSize,
                                                                         weight: .bold)

    // MARK: the readout grid — one set of columns for both text rows (2026-10-27)
    //
    // 过白 / 削顶 / 削底 used to **flow**: each label started 12 pt after the previous number's `maxX`,
    // so every label's x was a function of the string before it («12.3%» is wider than «0.0%», so 削顶
    // moved when 过白's share grew). The owner's ask:
    //
    // > 「过白 削顶 削底 去对齐 RGB」 / 「RGB 位置不动」 / 「列位置与百分比、数值宽度无关」
    //
    // So both text rows are now laid out from **one** three-column grid, and the grid is a function of
    // the fonts and of the widest string each column can hold — never of today's numbers:
    //
    //     colR = 0                 colG = colR + wR + gap        colB = colG + wG + gap
    //
    // A column is as wide as the **wider of its two rows**, so neither row can push the other:
    //
    //     row 1:  过白 + [3 pt] + [dot 11 pt] + 12.3%     → label slot + widest percentage
    //     row 2:  R + [1 space] + 245                     → letter + space + widest value
    //
    // The dot's 11 pt is reserved on every column whether or not the overlay paints it, so flicking the
    // highlight warning on moves no digit. `HistogramChannelRowTests` asserts the alignment off the
    // painted rects at four card widths, and that the letters' rects are byte-identical across three
    // different measurements.

    /// The clipping row's label face (9 pt medium). A constant because the column arithmetic has to
    /// measure it, and the row's labels are the widest thing in a column.
    public static let clipLabelFont = NSFont.systemFont(ofSize: 9, weight: .medium)

    /// The gap between two columns. It is compressed (never to less than 0) when a card is too narrow to
    /// hold the grid at this spacing, so a narrow inspector keeps the column *order* instead of
    /// overlapping two groups; at 244 pt — the shipped minimum — it stays 12.
    public static let channelColumnGap: CGFloat = 12

    /// The widest string `HistogramCardFormat.percent(_:)` can print. `<0.1%` and `99.9%` are both five
    /// full-width glyphs, `100%` is four, `—` is one: this is the worst case, not today's value.
    public static let widestPercentText = "<0.1%"

    /// The widest channel value the pixel row prints: a three-digit code (`255`) or `+x.x` stops
    /// (`+2.3`, four glyphs — `+` and `.` are full-width in this face).
    public static let widestChannelValueText = "+2.3"

    /// What a clipping label owns inside its column: the widest of the three labels, its 3 pt gap, and
    /// the 11 pt the highlight-warning dot occupies (2 pt gap + 5 pt dot). The *percentage* starts here,
    /// on every column, so a dash and a `100%` sit at the same x.
    public static let clipLabelSlot: CGFloat = {
        let widest = [Loc.t("过白"), Loc.t("削顶"), Loc.t("削底")]
            .map { ($0 as NSString).size(withAttributes: [.font: clipLabelFont]).width }
            .max() ?? 0
        return widest + 3 + 11
    }()

    /// One width per column, in R/G/B order — the worst case of the two rows that share it. Pure: the
    /// fonts and two fixed strings, so no measurement of the document can change a column.
    public static let channelColumnWidths: [CGFloat] = {
        let space = (" " as NSString).size(withAttributes: [.font: numberFont]).width
        let value = (widestChannelValueText as NSString)
            .size(withAttributes: [.font: numberFont]).width
        let percent = (widestPercentText as NSString)
            .size(withAttributes: [.font: numberFont]).width
        return channelLetters.map { letter in
            let glyph = (letter as NSString).size(withAttributes: [.font: channelLetterFont]).width
            return max(glyph + space + value, clipLabelSlot + percent)
        }
    }()

    /// Where the three columns start on a card `width` wide — `colR` at the content's left edge, then one
    /// column and one gap each. **The only place either text row gets an x from.**
    public static func channelColumnStarts(in width: CGFloat) -> [CGFloat] {
        let widths = channelColumnWidths
        guard widths.count > 1 else { return [0] }
        let slack = width - widths.reduce(0, +)
        let gap = min(channelColumnGap, max(0, slack / CGFloat(widths.count - 1)))
        var x: CGFloat = 0
        return widths.map { columnWidth in
            defer { x += columnWidth + gap }
            return x
        }
    }

    /// Exactly the strings the **counts** half of the row painted. Empty when nothing is painted — that
    /// emptiness *is* "the row is idle", and it is also the state while the row shows the pixel's channels.
    public private(set) var hoverCountText = ""
    public private(set) var hoverCountRect: NSRect = .zero
    /// The union of the letters and the values: what the row occupies *with counts*. `.zero` when idle.
    public private(set) var hoverReadoutRect: NSRect = .zero
    /// How many `draw`s painted a reading — the countable half of "idle paints nothing".
    public private(set) var hoverPaintCount = 0
    /// The colour the reading was last painted with (contrast is recomputed from this, not stored). Both
    /// halves of the row use it: the counts and the pixel's channels are the same indicator (023).
    public private(set) var lastHoverColor: NSColor = .labelColor

    /// The row as one string from the counts half; `nil` while idle (and while the row shows the pixel's
    /// channels — those are read back as `channelRowText`).
    public var hoverRowText: String? { readoutState.text }
    /// Where that line was painted — `.zero` while idle.
    public var hoverRowRect: NSRect { readoutContentRect }

    /// Worst-case WCAG ratio of the readout colour on the card's own backdrop band.
    public var hoverContrast: Double {
        HistogramCardReadability.worstContrast(of: lastHoverColor, isDark: lastAppearanceIsDark)
    }

    // MARK: what the smoke reads back about the two *legibility* labels (2026-10-26)

    /// The percentages' colour, still resolved per appearance on every `draw`.
    ///
    /// 023 moved the pixel row's values to `readoutColor` (they have to match the counts indicator), so
    /// this neutral is no longer painted on the row; it stays because it is the colour whose WCAG ratio
    /// `HistogramLegibilityTests` and `--ui-smoke` measure — dropping the assignment would leave those
    /// checks measuring a stale value from the previous draw instead of this one.
    public private(set) var lastPercentColor: NSColor = .labelColor
    /// Which appearance those colours were resolved for (`effectiveAppearance` in `draw`).
    public private(set) var lastAppearanceIsDark = false

    /// Worst-case WCAG ratio of the channel values on the card's own backdrop.
    public var percentContrast: Double {
        HistogramCardReadability.worstContrast(of: lastPercentColor, isDark: lastAppearanceIsDark)
    }

    /// The card's own title is the inspector's (`card("直方图")`), so nothing is drawn twice: the
    /// plot starts at the top edge of this view.
    ///
    /// **Why these are static and why there is a `contentHeight`** (2026-10-27): the card used to pin
    /// `104` while it stacked **two** text rows under the plot (the pixel's brightness was the second).
    /// 023 merged them into one slot, and the freed line was given back as bottom inset — so the card
    /// kept 14 pt of nothing under its last row, which is what the owner saw (「直方图卡片底部空太多了…
    /// 可以窄一些」). The height is now *derived*: top inset + plot + the 5 pt gap + the clipping row +
    /// the one readout row, i.e. exactly where the ink stops, 90 pt. Nothing about the plot, the gap or
    /// either text row moved — only the slack under the last row is gone (`HistogramCardHeightTests`
    /// measures the gap from a real draw, so re-adding slack has to argue with a number).
    private static let plotInsetTop: CGFloat = 0
    private static let plotHeight: CGFloat = 58
    private static let clipRowHeight: CGFloat = 15
    /// The 5 pt between the plot's bottom edge and the clipping row (`drawClipRows`).
    private static let clipRowGap: CGFloat = 5

    /// The card's whole content: everything down to the bottom of the one readout row, and no more.
    /// This is the intrinsic height *and* the SwiftUI frame, so the two cannot disagree.
    public static let contentHeight: CGFloat = plotInsetTop + plotHeight + clipRowGap
        + clipRowHeight + readoutRowHeight

    public override var isFlipped: Bool { true }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: Self.contentHeight)
    }

    public init() {
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityIdentifier("histogram-card")
        setAccessibilityLabel(Loc.t("直方图"))
        setAccessibilityRole(.group)
        installAppHeadroomObservers()
        updateAccessibilityHelp()
    }

    /// VoiceOver still hears how the x axis is binned. The painted caption that used to carry this
    /// sentence was removed at the owner's request (2026-10-26) — it was "采样 N px · 直方图 256+N 档",
    /// and the owner does not want that line on screen — so the binning is now spoken, not painted.
    ///
    /// The **one** row is described; the per-channel **percentages** are deliberately not, because they
    /// are no longer on screen (「不再展示过白的 RGB 比例」) and a screen reader that announced them would be
    /// reading a line the eye cannot see. Neither is the pixel's brightness: 023 deleted it.
    private func updateAccessibilityHelp() {
        let bins = histogram?.binCount ?? 256
        let tail = histogram?.hdrBinCount ?? Histogram.hdrBinCount
        setAccessibilityHelp(Loc.t("直方图：R/G/B 三组曲线，重叠处按光叠加（R+G 为黄，三路齐为白）；亮度仍测量并用于过白/削顶/削底读数，但不再画线。横轴 {0} 档 SDR 码值 + {1} 档高光尾。下面一行随鼠标变化：鼠标在画面上时是鼠标处像素的 R/G/B 三通道值（画面本身的光，不是屏幕渲染后的值：SDR 区为 0–255 码值，超白通道为 +x.x 档并画成削顶品红），鼠标在直方图上时是那一箱的 R/G/B 样本数，其他位置为空但行高不变。", String(describing: (bins)), String(describing: (tail))))
    }

    public required init?(coder: NSCoder) { fatalError("no nibs in this app") }

    // MARK: the toggle (one code path for a click and for the smoke)

    /// Same as clicking 过白: what the smoke calls to flip the warning without synthesising a click.
    public func toggleHighlightWarning() {
        showsHighlightWarning.toggle()
        onToggleHighlightWarning?()
    }

    public override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if clipHighHitRect.contains(point), event.clickCount == 1 {
            toggleHighlightWarning()
            return
        }
        super.mouseDown(with: event)
    }

    /// The pointer says "this is a control" over the number, and nothing anywhere else.
    public override func resetCursorRects() {
        if !clipHighHitRect.isEmpty { addCursorRect(clipHighHitRect, cursor: .pointingHand) }
    }

    // MARK: the pointer's reading (010)
    //
    // The readout is driven by a **tracking area over the plot only** (not the whole card, not the
    // clip rows), so "inside the plot" is the definition of "there is something to read" and leaving
    // it is what clears the line. `.inVisibleRect` is deliberately *not* used: it would make the
    // tracked rect the whole view and hovering the 过白 row would invent a reading for a bin nobody
    // pointed at. `updateTrackingAreas` instead rebuilds the rect from `bounds` on every call —
    // remove first, add second, always exactly one area — because SwiftUI re-lays the card out
    // whenever the inspector resizes, and stacking areas would deliver the same move N times.

    private var hoverTrackingArea: NSTrackingArea?

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
            self.hoverTrackingArea = nil
        }
        let plot = NSRect(x: 0, y: Self.plotInsetTop, width: bounds.width, height: Self.plotHeight)
        guard plot.width > 1, plot.height > 1 else { return }
        let area = NSTrackingArea(rect: plot,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    /// A tracking area with `.mouseMoved` is only delivered while the window accepts move events;
    /// nothing in this app depends on the flag being false, and the readout depends on it being true.
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.acceptsMouseMovedEvents = true
        // The screen source follows the window, because the budget is per screen (`window.screen`, not
        // `NSScreen.main`). An injected source is left alone: a test's number is not the display's.
        (headroomSource as? ScreenHeadroomSource)?.window = window
        installWindowHeadroomObservers()
        headroomEvent()
    }

    // MARK: - the ceiling is *live* (2026-10-27)
    //
    // 派单: 「调节屏幕亮度后要更新直方图中屏幕亮度指示」. The ceiling tick and the `屏 1.20×` chip were
    // drawn from `histogram.headroom` — the headroom the *measurement* was taken at — and rebuilt only
    // when a new frame arrived, so on a settled window the brightness slider moved and the plot's
    // marker stood still. `DisplayHeadroom`'s own note says the number is AppKit's report *for this
    // screen*, and macOS posts no notification when it moves: the only way to see a new budget is to
    // ask again.
    //
    // So the card asks, through one `HeadroomSource`, at **three** chances, and repaints only when the
    // answer actually moved (`headroomChangeEpsilon` = 1e-3):
    //
    //   ① **after every presented frame** (`noteFramePresented`, called by `LoupeController` from the
    //      one place every frame goes through). A drag already asks 60×/s; the read is a property.
    //   ② **on the three notifications that exist** — `didChangeScreen` (the window moved to another
    //      panel), `didChangeBackingProperties` (resolution/HDR mode changed), `didBecomeActive` (the
    //      app came back, which is when a brightness change made elsewhere becomes visible again).
    //   ③ **a 0.5 s timer**, and this is the only path that can catch the brightness slider: no
    //      notification is posted, so a settled window with no frames would otherwise never look. It
    //      runs **only while the card is visible and its window is key/main** — a background window
    //      waking the main thread twice a second to read a number nobody can see is not a trade worth
    //      making (`shouldPollHeadroom`, `isPollingHeadroom`, `headroomPollCount`).
    //
    // Why not read once per `draw`? Because a draw is what a *change* triggers; a value that changed
    // outside the app cannot be discovered by drawing. Read-then-decide is the shape: one number is
    // read, and only a real difference repaints.

    /// Where the ceiling comes from. `nil` = **the measurement's own headroom**, which is the behaviour
    /// before 2026-10-27 and what every card built without a display (previews, most unit tests) wants.
    /// The inspector's host injects the loupe (`LoupeController: HeadroomSource`) — one reader of the
    /// screen for the whole app, including the presenter's "the layer takes 16-bit" answer.
    public var headroomSource: HeadroomSource? {
        didSet {
            guard headroomSource !== oldValue else { return }
            // A different source is a different claim about the screen: forget the old answer and ask.
            displayedHeadroom = nil
            headroomEvent()
        }
    }

    /// The number the card last accepted from its source (`nil` until the first read, and always `nil`
    /// while no source is injected).
    public private(set) var displayedHeadroom: Double?

    /// How much the headroom has to move before it is worth a repaint. `1e-3` is far below what
    /// `屏 %.2f×` can show (a 0.001 change in a 4.08× ceiling is 0.0004 pt on a 400 pt card) and far
    /// above the noise of a repeated AppKit read, which is exactly the gap this gate has to sit in.
    public static let headroomChangeEpsilon: Double = 1e-3

    /// How often the low-frequency poll reads the screen while the card is visible.
    public var headroomPollInterval: TimeInterval = 0.5
    /// Reads of the source — one per frame-presented tick, one per notification, one per poll.
    public private(set) var headroomReadCount = 0
    /// **Repaints caused by a moved ceiling** — the counter 「变了才重画」 is about. Ten polls of an
    /// unchanged screen leave it at 0; one moved budget moves it by 1.
    public private(set) var headroomRedrawCount = 0
    /// Timer ticks that ran (the timer's own pulse, independent of whether the read found a change).
    public private(set) var headroomPollCount = 0

    /// The switch the red-proof pulls: with polling off, a brightness change with no frame and no
    /// notification is **never** noticed — which is what this whole section exists to prevent.
    public var headroomPollingEnabled = true {
        didSet { if headroomPollingEnabled != oldValue { updateHeadroomPolling() } }
    }
    /// The switch the other red-proof pulls: with the gate off, every read repaints (`headroomRedrawCount`
    /// grows even though nothing moved). Both are real behaviour switches, not test scaffolding: a
    /// headless host turns polling off, and the gate is a property of "did the number move".
    public var headroomRepaintsUnconditionally = false

    /// What the tick, the chip and the pointer row's ink are derived from: the source's last answer
    /// when there is one, otherwise the measurement's own headroom.
    /// **One number for all three** — 「同一个数值源」 as a property, not as three reads that agree today.
    public var effectiveHeadroom: Double {
        if let displayedHeadroom { return max(displayedHeadroom, 1) }
        return max(histogram?.headroom ?? DisplayHeadroom.sdrHeadroom, 1)
    }

    /// Read the source and repaint **only if the ceiling moved**. Returns whether it moved.
    @discardableResult
    public func refreshHeadroomIfNeeded() -> Bool {
        headroomReadCount += 1
        let next: Double
        if let source = headroomSource {
            next = max(source.readHeadroom().headroom, 1)
        } else {
            next = max(histogram?.headroom ?? DisplayHeadroom.sdrHeadroom, 1)
        }
        if headroomRepaintsUnconditionally {
            displayedHeadroom = next
            headroomRedrawCount += 1
            needsDisplay = true
            return true
        }
        guard abs(next - effectiveHeadroom) >= Self.headroomChangeEpsilon else { return false }
        displayedHeadroom = next
        headroomRedrawCount += 1
        needsDisplay = true
        return true
    }

    /// ① The loupe calls this after every frame that reached the layer (`LoupeController.onFramePresented`).
    public func noteFramePresented() {
        refreshHeadroomIfNeeded()
    }

    /// `true` while the card is on screen **and nothing has paused it** — the condition the 0.5 s poll
    /// runs under.
    ///
    /// Two rules, deliberately separate:
    ///
    ///   · **visibility** (structural, here): the card is in a visible window, is not hidden with its
    ///     ancestors, is not miniaturised, and has a size. A card the owner cannot see must not wake the
    ///     main thread twice a second;
    ///   · **focus** (`headroomPollPaused`): the window losing key or the app resigning active pauses
    ///     the poll, and gaining them back resumes it. It is a *notification-driven* flag rather than a
    ///     `window.isKeyWindow` test inside this property, because the events are what carry the meaning
    ///     ("the user went somewhere else") and because a test session has no key window at all — the
    ///     same notifications AppKit posts are what the visibility test drives.
    public var shouldPollHeadroom: Bool {
        guard headroomPollingEnabled, headroomSource != nil, !headroomPollPaused else { return false }
        guard let window, window.isVisible, !window.isMiniaturized else { return false }
        guard !isHiddenOrHasHiddenAncestor else { return false }
        // A window that is entirely behind another one is on screen and useless: AppKit reports that as
        // an occlusion state, and only while the app is active (a background window has no occlusion
        // information, which is why the test is scoped to `NSApp.isActive`).
        if NSApp.isActive, !window.occlusionState.contains(.visible) { return false }
        return bounds.width > 1 && bounds.height > 1
    }

    /// `true` between "this window/app stopped being the one the user is looking at" and its opposite.
    public private(set) var headroomPollPaused = false

    /// `true` while the low-frequency timer is installed. The visibility test asserts on this — a timer
    /// that keeps running behind a hidden card is the cost this rule refuses.
    public var isPollingHeadroom: Bool { headroomTimer != nil }

    private var headroomTimer: Timer?
    private var headroomTrampoline: HeadroomTimerTrampoline?
    private var windowHeadroomTokens: [NSObjectProtocol] = []
    private var appHeadroomTokens: [NSObjectProtocol] = []

    /// ② (window half) and the timer's start/stop. The three names the brief asks for, plus the two
    /// window edges that decide *whether* polling is worth doing at all (key ↔ resigned, ordered
    /// off ↔ on) — those are not headroom events, they are the visibility condition changing.
    private func installWindowHeadroomObservers() {
        let center = NotificationCenter.default
        for token in windowHeadroomTokens { center.removeObserver(token) }
        windowHeadroomTokens.removeAll()
        guard let window else { return }
        func observe(_ name: Notification.Name, _ handler: @escaping () -> Void) {
            windowHeadroomTokens.append(center.addObserver(forName: name, object: window,
                                                           queue: .main) { _ in handler() })
        }
        observe(NSWindow.didChangeScreenNotification) { [weak self] in self?.headroomEvent() }
        observe(NSWindow.didChangeBackingPropertiesNotification) { [weak self] in self?.headroomEvent() }
        // Becoming visible again (ordered front, uncovered, un-miniaturised) is the third way the poll
        // has to come back: AppKit reports it as an occlusion change, not as a key change.
        observe(NSWindow.didChangeOcclusionStateNotification) { [weak self] in self?.headroomEvent() }
        observe(NSWindow.didBecomeKeyNotification) { [weak self] in self?.resumeHeadroomPolling() }
        observe(NSWindow.didBecomeMainNotification) { [weak self] in self?.resumeHeadroomPolling() }
        observe(NSWindow.didResignKeyNotification) { [weak self] in self?.pauseHeadroomPolling() }
        observe(NSWindow.willCloseNotification) { [weak self] in self?.pauseHeadroomPolling() }
    }

    /// ② (app half), installed once: `didBecomeActive` is when a brightness change made in another app
    /// becomes ours to notice again — and `didResignActive` is exactly the "nobody is looking" case.
    private func installAppHeadroomObservers() {
        guard appHeadroomTokens.isEmpty else { return }
        let center = NotificationCenter.default
        appHeadroomTokens.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                   object: nil, queue: .main) { [weak self] _ in
            self?.resumeHeadroomPolling()
        })
        appHeadroomTokens.append(center.addObserver(forName: NSApplication.didResignActiveNotification,
                                                   object: nil, queue: .main) { [weak self] _ in
            self?.pauseHeadroomPolling()
        })
    }

    /// The window/app is not the one being looked at any more: stop the tick, but still take one reading
    /// (the budget may have moved while it was in the background).
    private func pauseHeadroomPolling() {
        headroomPollPaused = true
        refreshHeadroomIfNeeded()
        updateHeadroomPolling()
    }

    private func resumeHeadroomPolling() {
        headroomPollPaused = false
        refreshHeadroomIfNeeded()
        updateHeadroomPolling()
    }

    /// One place: read, then decide whether the timer should be running at all.
    private func headroomEvent() {
        refreshHeadroomIfNeeded()
        updateHeadroomPolling()
    }

    /// Start or stop the 0.5 s poll for the current visibility. Idempotent, so every observer can call it.
    private func updateHeadroomPolling() {
        if shouldPollHeadroom {
            guard headroomTimer == nil else { return }
            let trampoline = HeadroomTimerTrampoline(self)
            let timer = Timer(timeInterval: headroomPollInterval, target: trampoline,
                              selector: #selector(HeadroomTimerTrampoline.fire(_:)),
                              userInfo: nil, repeats: true)
            // `.common`: a level slider drag puts the run loop in event-tracking mode, and that is
            // exactly when the panel's budget is being changed.
            RunLoop.main.add(timer, forMode: .common)
            headroomTrampoline = trampoline
            headroomTimer = timer
        } else {
            headroomTimer?.invalidate()
            headroomTimer = nil
            headroomTrampoline = nil
        }
    }

    /// ③ One poll. Counted, then the same read-then-decide as every other path; if the card stopped being
    /// visible between two ticks (a window closed under us) the timer retires itself here.
    fileprivate func headroomTimerFired() {
        headroomPollCount += 1
        guard shouldPollHeadroom else { updateHeadroomPolling(); return }
        refreshHeadroomIfNeeded()
    }

    public override func viewDidHide() {
        super.viewDidHide()
        updateHeadroomPolling()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        headroomEvent()
    }

    deinit {
        headroomTimer?.invalidate()
        let center = NotificationCenter.default
        for token in windowHeadroomTokens { center.removeObserver(token) }
        for token in appHeadroomTokens { center.removeObserver(token) }
    }

    /// The plot rect the axis is laid out in *right now* (the same arithmetic `draw` uses), or `nil`
    /// when the card is too small to have one.
    private var liveAxis: HistogramAxis? {
        guard bounds.width > 80, bounds.height > 60 else { return nil }
        return HistogramAxis(plot: NSRect(x: 0, y: Self.plotInsetTop, width: bounds.width,
                                          height: Self.plotHeight))
    }

    public override func mouseMoved(with event: NSEvent) {
        updateHoverReadout(at: convert(event.locationInWindow, from: nil))
    }

    public override func mouseEntered(with event: NSEvent) {
        updateHoverReadout(at: convert(event.locationInWindow, from: nil))
    }

    /// Off the plot (or off the card, which `.activeInKeyWindow` reports the same way) → nothing.
    public override func mouseExited(with event: NSEvent) {
        clearHoverReadout()
    }

    /// Read the bin under `point` (view coordinates) and repaint. Public so the smoke can drive the
    /// readout without a live cursor — it is the same call `mouseMoved` makes.
    public func updateHoverReadout(at point: CGPoint) {
        guard let axis = liveAxis, axis.plot.contains(point) else {
            clearHoverReadout()
            return
        }
        let reading = axis.hoverReading(atX: point.x, sdrBins: histogram?.binCount ?? 256)
        guard reading != hoverReading else { return }
        hoverReading = reading
        refreshReadoutRow()
        needsDisplay = true
    }

    /// Drop the plot's reading: the row goes back to whatever else can fill it — the picture's pixel if
    /// the pointer is on the canvas, otherwise idle — and the readback rects go to `.zero` when it is
    /// idle (what the smoke counts as "cleared").
    public func clearHoverReadout() {
        guard hoverReading != nil else { return }
        hoverReading = nil
        refreshReadoutRow()
        needsDisplay = true
    }

    /// The loupe's pointer moved onto a pixel of the picture (`PointerReadoutTarget`).
    ///
    /// The whole pixel is kept, not a pre-formatted string: the row's *format* is the card's business
    /// (one place decides the digits, the group starts and the y). 023: the pixel's channels are the
    /// content the row paints while the pointer is on the picture — the pixel's brightness is not shown.
    public func showPointerReadout(_ pixel: PointerPixel) {
        guard pointerPixel != pixel else { return }
        pointerPixel = pixel
        refreshReadoutRow()
        needsDisplay = true
    }

    /// The pointer left the picture: idle (and the row keeps its height).
    public func clearPointerReadout() {
        guard pointerPixel != nil else { return }
        pointerPixel = nil
        refreshReadoutRow()
        needsDisplay = true
    }

    /// The one place that decides which state the **row's counts half** is in.
    ///
    /// 023: the pixel has no state here any more — its channels are painted by the channel half of the
    /// same row, straight from `pointerPixel`. So this is the plot's state and nothing else; the plot
    /// still wins over the picture if a caller ever sets both (one pointer, and "this bin" is the more
    /// specific statement).
    private func refreshReadoutRow() {
        if let reading = hoverReading {
            let counts = PointerPixel.counts(histogram, bin: reading.bin, isTail: reading.isTail)
            readoutState = .histogram(counts: counts ?? .zero)
        } else {
            readoutState = .idle
        }
    }

    // MARK: drawing

    public override func draw(_ dirtyRect: NSRect) {
        let bounds = self.bounds
        guard bounds.width > 80, bounds.height > 60 else { return }

        // Drawing is proof the card is on screen (2026-10-27): if the headroom poll is not running and
        // should be, this is the moment to start it. It costs one boolean when the timer already exists,
        // and it covers the paths AppKit announces with nothing at all — a window ordered front while
        // another app is active, a card SwiftUI revealed by re-laying out the inspector.
        updateHeadroomPolling()

        // The appearance resolves once, here: the row's two contents paint with colours derived from it,
        // and neither may read a stale value from the other's last draw.
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        lastAppearanceIsDark = dark
        lastPercentColor = HistogramCardReadability.percentColor(isDark: dark)
        let readoutColor = HistogramCardReadability.readoutColor(isDark: dark)
        lastHoverColor = readoutColor

        let plot = NSRect(x: 0, y: Self.plotInsetTop, width: bounds.width, height: Self.plotHeight)
        let axis = HistogramAxis(plot: plot)
        lastAxis = axis
        lastCeilingMarkerX = .nan
        lastCeilingStops = 0
        drawAxis(axis)

        // **Three series, added like light** (403). The owner's rule: 「直方图取消白色线，只绘制 RGB，RGB
        // 重叠部分的颜色按光叠加展示——即都有的话白色，R+G 就是黄色」. So the luma outline is gone from the
        // *paint* (its bins, its clipping numbers and the pointer readout are all untouched) and the three
        // colour curves are painted additively: red + green = yellow, all three = white.
        //
        // 406c — **不要 `plusLighter`**。在 sRGB 里算出每列该是什么颜色，再普通填充画出去。
        // `plusLighter` 在**当前（未知）目标空间**的编码值上相加：sRGB 原色在 P3 上下文里是
        // (0.9176, 0.2003, 0.1386)，三个相加得 (1.3759, 1.1856, 1.3964)，超过 1。8-bit 表面会
        // clamp 成白（所以 403 的测量都对、也都没看见），浮点/扩展表面保留它，归一后是淡品红 ——
        // 这就是 owner 报的「淡粉色」，也是「截图回退 SDR 就正常」的原因。
        //
        // 所以「目标空间是哪个」这个变量被整个拿掉了（406b 的教训：真实窗口里 `cg.colorSpace`
        // 是 nil，问它等于问不到）。sRGB 的三个原色是**轴对齐**的，R+G 在 sRGB 里就是 `(1,1,0)`，
        // B 分量天生是 0；三路齐是 `(1,1,1)`；单路是 `(1,0,0)`。**没有任何分量能超过 1**，因为它是
        // 构造出来的，不是累加出来的。之后 `NSColor(srgbRed:green:blue:)` 交给 CG 转进目标空间 ——
        // 任何包含 sRGB 色域的空间（P3 / Rec.2020 / 设备宽色域）里，sRGB 颜色的坐标都 ≤ 1
        // （色域包含 ⟹ 坐标在单位立方体内），所以不需要知道目标空间、不依赖表面是否保留 >1、
        // 数学上也构造不出可 clamp 的溢出。
        //
        // 一列最多三段（§1.2）：`0…h_min` 三路齐（白）、`h_min…h_mid` 两路（黄/品红/青）、
        // `h_mid…h_max` 只剩一路（红/绿/蓝）。三段全为 0 的列不画，所以空白还是空白。
        // 高度按相邻 bin **线性插值**（`points` 的折线就是它），不取整 bin 的值，否则会阶梯化。
        // 两端仍是同一条折线跨过 SDR/尾段边界，所以交界处没有缝。
        lastDrawnSeries = 0
        lastDrawnBins = 0
        lastDrawnHDRBins = 0
        if let histogram {
            let bins = histogram.binCount
            // **One ceiling for all three colours (446).** Before this the three curves were each
            // normalised by their own peak, so every colour touched the top of the card on its own and
            // their heights could not be compared. Sharing the peak means 50 samples are at the same y
            // on R, G and B, and only the channel holding the overall peak reaches 100 %.
            let peak = HistogramCardFormat.scalePeak([histogram[.red], histogram[.green], histogram[.blue]])
            var envelopes: [[CGPoint]?] = [nil, nil, nil]   // R, G, B
            for (index, channel) in [Histogram.Channel.red, .green, .blue].enumerated() {
                let c = histogram[channel]
                let points = HistogramCardFormat.points(c, binCount: bins, axis: axis, peak: peak)
                guard points.count > 2 else { continue }
                envelopes[index] = points
                lastDrawnSeries += 1
                lastDrawnBins = max(lastDrawnBins, points.count - 2)
                lastDrawnHDRBins = max(lastDrawnHDRBins, c.hdrBins.count)
            }
            drawAdditiveCurves(envelopes, in: axis)
            // The 0.999 / 0.001 thresholds as tick marks: they are what the numbers below mean.
            drawThresholdTicks(in: axis)
            // The stop grid's numbers and the ceiling tick go on top of the curves — they are the
            // axis, and an axis must stay readable over a filled plot.
            drawStopLabels(axis)
            drawCeilingTick(axis)
        } else {
            drawStopLabels(axis)
            drawText(Loc.t("还没有可测的帧"), at: CGPoint(x: plot.minX + 6, y: plot.midY - 6),
                     font: .systemFont(ofSize: 9), color: Self.plotLabelColor)
        }

        // 596 — the out-of-range negatives as a marker, never as bin 0. Zero width when there are none.
        drawBelowZeroMarker(axis, histogram: histogram)

        drawClipRows(below: plot, histogram: histogram, in: bounds)
        // One row, one slot (023). Both halves are told where it is, so neither can drift from the other:
        // the pixel's channels when the pointer is on the picture, the bin's counts when it is on the plot.
        let row = rowSlot(below: plot, in: bounds)
        channelRowRect = row
        readoutRowRect = row
        drawPixelRow(in: row, color: readoutColor)
        drawCountsRow(in: row, color: readoutColor)
        _ = dirtyRect
    }

    /// Where the card's one row sits: directly under the clipping numbers, a function of the card's own
    /// geometry only (never of the state), at the font's fixed height.
    ///
    /// 023 removed the brightness row that used to be under this one. That row's height is **gone**
    /// (2026-10-27): the card is `contentHeight` — plot + gap + clipping row + this row — so the slot's
    /// bottom edge *is* the card's bottom edge, and the empty line the second row used to occupy is no
    /// longer inside the card at all (「底部空太多了」). The plot, the 5 pt gap and the clipping row are
    /// untouched; only the slack under this row was removed. No state can move it, and there is no
    /// second slot left empty where the brightness used to be.
    private func rowSlot(below plot: NSRect, in bounds: NSRect) -> NSRect {
        NSRect(x: bounds.minX, y: plot.maxY + Self.clipRowGap + Self.clipRowHeight,
               width: bounds.width, height: Self.readoutRowHeight)
    }

    // MARK: - 406c: the additive paint, computed in sRGB

    /// Paints the three envelopes as additive columns: one opaque `sourceOver` fill per band, no
    /// transparency layer, no `plusLighter` (406c §1.2).
    ///
    /// The strips are **one device pixel wide** (0.5 pt at 2×, 1 pt at 1×), so neighbouring strips
    /// share an edge instead of overlapping at fractional coverage — a seam would otherwise mix each
    /// strip with the bed twice and dim the curve. A 400 pt plot is 800 strips of at most three
    /// opaque rects each.
    ///
    /// The rects are collected **per colour** and each colour is filled with one path, so the seven
    /// masks cost at most seven `fill()` calls for the whole plot instead of up to 2400. The rects of
    /// one mask never overlap, so a path fill and one fill per rect give the same picture. (Measured
    /// on an 800 × 186 px P3 surface: 0.7 ms for the card without curves, 3.8 ms with them at the
    /// inspector's real 244 pt width.)
    private func drawAdditiveCurves(_ envelopes: [[CGPoint]?], in axis: HistogramAxis) {
        let plot = axis.plot
        guard plot.width > 1, plot.height > 1 else { return }
        let deviceScale = min(max(NSGraphicsContext.current?.cgContext.ctm.a ?? 1, 1), 4)
        let stripWidth = 1 / deviceScale
        let columns = Int((plot.width / stripWidth).rounded(.up))
        var cursors = [Int](repeating: 0, count: envelopes.count)
        var byMask = [[NSRect]](repeating: [], count: Self.additiveColors.count)
        for column in 0..<columns {
            let x = plot.minX + CGFloat(column) * stripWidth
            let width = min(stripWidth, plot.maxX - x)
            guard width > 0 else { break }
            // 413 — the strip claims the **highest point of the polyline it covers**, not the point at
            // its centre. At 2× the SDR half is 122 pt for 256 bins, i.e. 1.05 bins per device pixel,
            // so a one-bin spike is about one pixel wide: centre sampling hits its apex or lands on a
            // slope depending on where the histogram happens to sit, and the same spike then reads
            // anywhere between 51 % and 100 % of full after an EV change (the owner's report). The
            // covered interval also keeps a sloped edge from being biased by half a pixel.
            for band in additiveColumn(fromX: x, width: width, envelopes: envelopes,
                                       cursors: &cursors, in: axis) {
                // The band's rect starts at the strip's own left edge, not at the sample.
                var rect = band.rect
                rect.origin.x = x
                rect.size.width = width
                // Flat stretches — which is most of a histogram — repeat the identical band column
                // after column, so extend the previous rect instead of appending another one. This
                // is what keeps the path small: a plateau of 200 strips becomes one rect, not 200.
                if var last = byMask[band.mask].last, last.maxX == rect.minX,
                   last.minY == rect.minY, last.height == rect.height {
                    last.size.width += width
                    byMask[band.mask][byMask[band.mask].count - 1] = last
                } else {
                    byMask[band.mask].append(rect)
                }
            }
        }
        // The bed is a rounded rect, so the ink is clipped to it exactly as the old polygon fill was.
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: plot, xRadius: 4, yRadius: 4).addClip()
        for (mask, rects) in byMask.enumerated() where !rects.isEmpty {
            let path = NSBezierPath()
            for rect in rects { path.appendRect(rect) }
            Self.additiveColors[mask].setFill()
            path.fill()
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    /// One column of the additive plot, decomposed into **at most three** opaque bands.
    ///
    /// Each envelope is a height measured from the plot's bottom (`axis.plot.maxY`), so a column asks
    /// "which channels reach at least this far up?" From the bottom the bands are 3 channels /
    /// 2 channels / 1 channel, and a band's colour is exactly the mask of the channels still present:
    /// R+G = `(1,1,0)`, all three = `(1,1,1)`, R alone = `(1,0,0)`. **No component can exceed 1,
    /// because the mask *is* the colour** — that construction is what replaces `plusLighter` (406c §1.1).
    ///
    /// `cursors` are per-envelope positions that only ever advance: the caller walks `x` left to right
    /// and a polyline's vertices are sorted by x, so each column costs one look-ahead.
    ///
    /// 413: the column claims its **whole strip** (`[x, x + width]`), not its centre point — see
    /// `envelopeMax`. The two segments are one polyline here, so the SDR half and the tail half both
    /// get the rule without a second code path.
    private func additiveColumn(fromX x: CGFloat, width: CGFloat,
                                envelopes: [[CGPoint]?], cursors: inout [Int],
                                in axis: HistogramAxis) -> [(rect: NSRect, mask: Int)] {
        let bottom = axis.plot.maxY
        var present: [(channel: Int, top: CGFloat)] = []
        present.reserveCapacity(envelopes.count)
        for (channel, points) in envelopes.enumerated() {
            guard let points else { continue }
            let top = Self.envelopeMax(points, from: x, to: x + width, cursor: &cursors[channel])
            // A channel that does not reach this column has no band; `top == bottom` is the same
            // statement with a zero-height band, so both are "not present".
            if top < bottom - 1e-9 { present.append((channel, top)) }
        }
        guard !present.isEmpty else { return [] }

        // Shortest channel first — its top is the lowest edge, and it bounds the widest (bottom) band.
        present.sort { $0.top > $1.top }
        var mask = 0
        for entry in present { mask |= 1 << entry.channel }
        var bands: [(rect: NSRect, mask: Int)] = []
        bands.reserveCapacity(present.count)
        for (index, entry) in present.enumerated() {
            let upper = index == 0 ? bottom : present[index - 1].top
            let rect = NSRect(x: x, y: entry.top, width: width, height: upper - entry.top)
            bands.append((rect, mask))
            mask &= ~(1 << entry.channel)
        }
        return bands
    }

    /// The y of `segment`'s line at `x`, **linearly interpolated** between its two vertices.
    ///
    /// This is the pre-413 point sampler's arithmetic (it was `envelopeTop(points, atX:)`, one lookup
    /// per column, and it still defines both of `envelopeMax`'s ends): taking a bin's own value
    /// instead would step the curve (406c §1.2's warning), because the drawn silhouette has to stay
    /// the same polyline the fill used to close. Split out so `envelopeMax` reuses the segment it has
    /// already located instead of walking to it a second time.
    private static func interpolated(_ points: [CGPoint], segment i: Int, atX x: CGFloat) -> CGFloat {
        let a = points[i], b = points[i + 1]
        let dx = b.x - a.x
        guard dx > 0 else { return b.y }
        let t = min(max((x - a.x) / dx, 0), 1)
        return a.y + (b.y - a.y) * t
    }

    /// The polyline's **highest** y (smallest value, y is down) over the interval `[from, to]`.
    ///
    /// 413 — why not the value at the strip's centre: the plot is a down-sampling. At 2× the code half
    /// is 122 pt for 256 bins, so one bin is ~1.05 device px and a one-bin spike is about one pixel
    /// wide. A centre sample hits that apex or misses it depending on where the histogram happens to
    /// sit, so after an EV change (a pan of less than one pixel) the same spike painted anywhere
    /// between 51 % and 100 % of its height. The strip that covers the apex must claim it.
    ///
    /// Why the *vertices* and not just the two ends: a one-bin spike's apex is a vertex whose x can
    /// lie strictly between `from` and `to`, and both endpoints' interpolations lie on the slopes, so
    /// "the larger end" would still lose it (§3.3 ⑧c). The ends are kept too, because a plateau's
    /// top is not a vertex inside every strip — with them the result is *identical* to the old point
    /// sample wherever the polyline is flat.
    ///
    /// `cursor` stays monotone: it is the index of the segment that contains the strip's right edge,
    /// which is where the next strip begins, and the only backward walk is the one from the previous
    /// strip's edge to this one (one or two steps: a strip is ~1 px, a bin is ~0.95 px).
    /// The whole interval costs **one** forward walk — the vertices inside it plus the two end
    /// interpolations — not a second scan of the bins.
    static func envelopeMax(_ points: [CGPoint], from: CGFloat, to: CGFloat,
                            cursor: inout Int) -> CGFloat {
        guard let first = points.first, let last = points.last else { return .nan }
        // Outside the path the ends answer, exactly as the old point sample clamped them. (`to <=
        // first.x` also covers the left end of a strip that starts before the plot is drawn.)
        if to <= first.x { return first.y }
        if from >= last.x { return last.y }

        let lo = max(from, first.x)
        let hi = min(to, last.x)

        // The segment that contains `lo` (and therefore where the walk forward starts).
        var i = min(max(cursor, 0), points.count - 2)
        while i > 0 && points[i].x > lo { i -= 1 }
        while i < points.count - 2 && points[i + 1].x < lo { i += 1 }

        // ① the left end, on the same linear interpolation the point sample used, so a flat top is
        //    bit-identical to the pre-413 value.
        var best = interpolated(points, segment: i, atX: lo)
        // ② every vertex up to `hi` — the apex of a one-bin spike is one of these and no endpoint
        //    interpolation can see it (§3.3 ⑧c).
        var k = i
        while k < points.count - 1 && points[k + 1].x <= hi {
            k += 1
            best = min(best, points[k].y)
        }
        // ③ the right end.
        best = min(best, k == points.count - 1 ? points[k].y : interpolated(points, segment: k, atX: hi))
        cursor = k
        return best
    }

    /// The seven additive results, indexed by channel mask (`1 = R`, `2 = G`, `4 = B`): the whole
    /// colour of a band is `(R present, G present, B present)` and nothing else.
    private static let additiveColors: [NSColor] = (0..<8).map { mask in
        NSColor(srgbRed: mask & 1 == 0 ? 0 : 1,
                green: mask & 2 == 0 ? 0 : 1,
                blue: mask & 4 == 0 ? 0 : 1,
                alpha: 1)
    }

    /// The two-segment surface: a flat SDR bed, a tinted tail, the quarter-tone guides inside the
    /// SDR part only, and the display-white boundary between them.
    ///
    /// **The bed is a fixed dark surface in both appearances** (403): an additive RGB stack needs a dark
    /// ground, otherwise a single channel saturates against a light bed and reads white. The three colour
    /// curves are added in a transparency layer over this bed (see `draw`), so red+green is yellow and
    /// red+green+blue is white *on either appearance* — the sum cannot be poisoned by a light backdrop.
    /// Its consequence: every piece of chrome that used to be a `labelColor` tint (grid, stop lines,
    /// split, numbers, the ceiling chip) is now a fixed light ink, because a black 8 % line on a 0.09 bed
    /// is invisible in aqua.
    private func drawAxis(_ axis: HistogramAxis) {
        let plot = axis.plot
        Self.plotBedColor.setFill()
        NSBezierPath(roundedRect: plot, xRadius: 4, yRadius: 4).fill()

        // The tail is a different kind of axis (exponential, and mostly outside the panel), so it is
        // drawn as a different surface — clipped to the card's own rounded rect so it does not draw
        // square corners over the bed.
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: plot, xRadius: 4, yRadius: 4).addClip()
        Self.plotTailTintColor.setFill()
        NSRect(x: axis.sdrMaxX, y: plot.minY, width: axis.hdrWidth, height: plot.height).fill()
        NSGraphicsContext.restoreGraphicsState()

        // Quarter-tone guides, as in every raw editor — inside the code segment, where they mean
        // "a quarter of the way from black to white".
        Self.plotGridColor.setStroke()
        for i in 1..<4 {
            let x = plot.minX + axis.sdrWidth * CGFloat(i) / 4
            let line = NSBezierPath()
            line.move(to: CGPoint(x: x, y: plot.minY))
            line.line(to: CGPoint(x: x, y: plot.maxY))
            line.lineWidth = 1
            line.stroke()
        }

        // Display white: the boundary the two scales meet at.
        Self.plotSplitColor.setStroke()
        let split = NSBezierPath()
        split.move(to: CGPoint(x: axis.sdrMaxX, y: plot.minY))
        split.line(to: CGPoint(x: axis.sdrMaxX, y: plot.maxY))
        split.lineWidth = 1
        split.stroke()

        // One line per stop of the tail.
        Self.plotStopLineColor.setStroke()
        for stop in 1..<axis.stops {
            let x = axis.x(stopsAboveWhite: Double(stop))
            let line = NSBezierPath()
            line.move(to: CGPoint(x: x, y: plot.minY))
            line.line(to: CGPoint(x: x, y: plot.maxY))
            line.lineWidth = 1
            line.stroke()
        }
    }

    /// 403's plot surface, as named constants so a test can name the colour it expects instead of
    /// re-typing the literals. They are **fixed** — identical in aqua and darkAqua — because the plot
    /// is a dark ground by design now, and the chrome on it is light ink.
    static let plotBedColor = NSColor(srgbRed: 0.09, green: 0.09, blue: 0.10, alpha: 1)
    static let plotTailTintColor = NSColor(srgbRed: 1.00, green: 0.58, blue: 0.00, alpha: 0.10)
    static let plotGridColor = NSColor.white.withAlphaComponent(0.10)
    static let plotSplitColor = NSColor.white.withAlphaComponent(0.28)
    static let plotStopLineColor = NSColor.white.withAlphaComponent(0.09)
    /// The `+1 … +4` stop numbers and the ceiling chip: fixed light ink, never a `labelColor` tint.
    static let plotLabelColor = NSColor.white.withAlphaComponent(0.55)
    static let plotChipColor = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.35)

    // MARK: 596 — the 越界 marker
    //
    // A negative Rec.2020 component is not a near-black pixel; it is outside the axis entirely. The
    // marker is a fixed-width dark-red bar **left of the first code column**, with a diagonal hatch so
    // it reads as "out of range" rather than "bin 0 is tall". It is a pure overlay: when no channel has
    // a negative sample the width is 0 and the plot is the same pixels as before 596, so no layout
    // contract (plot rect, row heights, `contentHeight`) moves.
    public static let belowZeroMarkerWidth: CGFloat = 4
    static let belowZeroColor = NSColor(srgbRed: 0.52, green: 0.06, blue: 0.10, alpha: 0.95)
    static let belowZeroHatchColor = NSColor.white.withAlphaComponent(0.42)
    static let belowZeroLabelColor = NSColor(srgbRed: 1.00, green: 0.62, blue: 0.64, alpha: 1)

    /// `"69%"` / `"<1%"` / `"0%"` — the three-channel breakdown beside the marker.
    static func belowZeroPercent(_ fraction: Double) -> String {
        guard fraction.isFinite, fraction > 0 else { return "0%" }
        if fraction < 0.005 { return "<1%" }
        return "\(Int((fraction * 100).rounded()))%"
    }

    /// `+1 … +4` along the top of the tail: what the 30 pt steps mean. Skipped when the card is too
    /// narrow for the numbers to be legible (they would collide with each other).
    private func drawStopLabels(_ axis: HistogramAxis) {
        guard axis.stopWidth >= 16 else { return }
        let font = NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .semibold)
        let attributes: [NSAttributedString.Key: Any] = [.font: font,
                                                         .foregroundColor: Self.plotLabelColor]
        for stop in 1...axis.stops {
            let text = "+\(stop)"
            let size = (text as NSString).size(withAttributes: attributes)
            let centre = axis.x(stopsAboveWhite: Double(stop))
            let x = min(max(centre - size.width / 2, axis.plot.minX), axis.plot.maxX - size.width - 1)
            (text as NSString).draw(at: CGPoint(x: x, y: axis.plot.minY + 1), withAttributes: attributes)
        }
    }

    /// The display ceiling: `log2(headroom)` stops above white, dashed, with the headroom spelled out.
    ///
    /// This is what the extra range is *for* — a picture that ends left of the tick is fully visible,
    /// one that runs past it is losing detail to the panel. On an SDR screen the tick lands on the
    /// SDR/tail boundary, which is the whole truth about that screen.
    ///
    /// The headroom comes from `effectiveHeadroom` — the **live** number when a source is injected, the
    /// measurement's own when not — and the same number is what `lastCeilingHeadroom` / `lastCeilingText`
    /// hand back, so the painted tick and the readback cannot describe two different screens.
    private func drawCeilingTick(_ axis: HistogramAxis) {
        let headroom = max(effectiveHeadroom, 1)
        let stops = log2(headroom)
        let x = axis.x(ceiling: headroom)
        lastCeilingMarkerX = x
        lastCeilingStops = stops
        lastCeilingHeadroom = headroom

        let path = NSBezierPath()
        path.move(to: CGPoint(x: x, y: axis.plot.minY))
        path.line(to: CGPoint(x: x, y: axis.plot.maxY))
        path.lineWidth = 1
        path.setLineDash([3, 2], count: 2, phase: 0)
        NSColor.systemOrange.withAlphaComponent(0.9).setStroke()
        path.stroke()

        let text = DisplayHeadroom.ceilingLabel(headroom)
        lastCeilingText = text
        let font = NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .semibold)
        let attributes: [NSAttributedString.Key: Any] = [.font: font,
                                                         .foregroundColor: NSColor.systemOrange]
        let size = (text as NSString).size(withAttributes: attributes)
        var labelX = x + 3
        if labelX + size.width > axis.plot.maxX - 1 { labelX = axis.plot.maxX - size.width - 1 }
        if labelX < axis.plot.minX + 1 { labelX = axis.plot.minX + 1 }
        let labelY = axis.plot.maxY - size.height - 1
        // A chip behind the number: the tick is drawn over the distribution, and an orange 8 pt label
        // on top of a filled curve is unreadable exactly where it matters (a spiky highlight). It is a
        // fixed dark chip (403): the plot bed is dark in both appearances, so a `labelColor` tint would
        // turn into a light box in aqua and a hole in darkAqua.
        Self.plotChipColor.setFill()
        NSBezierPath(roundedRect: NSRect(x: labelX - 1.5, y: labelY - 0.5,
                                        width: size.width + 3, height: size.height + 1),
                     xRadius: 2, yRadius: 2).fill()
        (text as NSString).draw(at: CGPoint(x: labelX, y: labelY), withAttributes: attributes)
    }

    /// Marks the two clipping thresholds on the x axis: `0.999` is one 8-bit code below white, so
    /// the tick sits at the very edge — drawn anyway, because "why is 1 % clipped" has to be visible.
    private func drawThresholdTicks(in axis: HistogramAxis) {
        let plot = axis.plot
        let highX = plot.minX + CGFloat(Histogram.clipHighThreshold) * axis.sdrWidth
        let lowX = plot.minX + CGFloat(Histogram.clipLowThreshold) * axis.sdrWidth
        NSColor.systemOrange.withAlphaComponent(0.7).setStroke()
        for x in [lowX, highX] {
            let line = NSBezierPath()
            line.move(to: CGPoint(x: min(max(x, plot.minX), plot.maxX), y: plot.minY))
            line.line(to: CGPoint(x: min(max(x, plot.minX), plot.maxX), y: plot.minY + 6))
            line.lineWidth = 1
            line.stroke()
        }
    }

    /// 596 — draws the 越界 marker and its `R 69% · G 74% · B 2%` label, or nothing at all.
    ///
    /// The marker is a fixed-width bar at `plot.minX` (left of the first code column) with a diagonal
    /// hatch. Its label is a chip in the plot's bottom-left corner — the same dark chip the ceiling
    /// number uses, so it stays readable over a filled curve. Both readbacks are reset first: a new
    /// measurement with no negatives must leave `belowZeroMarkerRect == .zero`.
    private func drawBelowZeroMarker(_ axis: HistogramAxis, histogram: Histogram?) {
        belowZeroMarkerRect = .zero
        belowZeroLabelRect = .zero
        belowZeroText = ""
        guard let histogram else { return }
        let channels = [histogram.red, histogram.green, histogram.blue]
        let counts = channels.map(\.belowZero)
        guard counts.contains(where: { $0 > 0 }) else { return }

        let plot = axis.plot
        guard plot.width > 1, plot.height > 1 else { return }
        let width = min(Self.belowZeroMarkerWidth, plot.width)
        let rect = NSRect(x: plot.minX, y: plot.minY, width: width, height: plot.height)
        belowZeroMarkerRect = rect

        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: plot, xRadius: 4, yRadius: 4).addClip()
        Self.belowZeroColor.setFill()
        rect.fill()
        // Diagonal hatching: a few 1 pt strokes inside the bar make it read as "outside the axis".
        Self.belowZeroHatchColor.setStroke()
        let hatch = NSBezierPath()
        hatch.lineWidth = 1
        var y = plot.minY - width
        while y < plot.maxY {
            hatch.move(to: CGPoint(x: plot.minX, y: y))
            hatch.line(to: CGPoint(x: plot.minX + width, y: y + width))
            y += 4
        }
        hatch.stroke()
        NSGraphicsContext.restoreGraphicsState()

        let fractions = channels.map(\.belowZeroFraction)
        let text = "\(Loc.t("越界")) "
            + ["R", "G", "B"].enumerated()
                .map { "\($0.element) \(Self.belowZeroPercent(fractions[$0.offset]))" }
                .joined(separator: " · ")
        belowZeroText = text

        let font = NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .semibold)
        let attributes: [NSAttributedString.Key: Any] = [.font: font,
                                                         .foregroundColor: Self.belowZeroLabelColor]
        let size = (text as NSString).size(withAttributes: attributes)
        var labelX = rect.maxX + 3
        if labelX + size.width > plot.maxX - 1 { labelX = plot.maxX - size.width - 1 }
        if labelX < plot.minX + 1 { labelX = plot.minX + 1 }
        let labelY = plot.maxY - size.height - 1
        Self.plotChipColor.setFill()
        NSBezierPath(roundedRect: NSRect(x: labelX - 1.5, y: labelY - 0.5,
                                        width: size.width + 3, height: size.height + 1),
                     xRadius: 2, yRadius: 2).fill()
        (text as NSString).draw(at: CGPoint(x: labelX, y: labelY), withAttributes: attributes)
        belowZeroLabelRect = NSRect(origin: CGPoint(x: labelX, y: labelY), size: size)
    }

    /// 过白 / 削顶 / 削底 plus the per-channel breakdown.
    ///
    /// 过白 (>SDR white) doubles as the highlight-warning switch, and it says so (an orange dot when
    /// the overlay is on). 削顶 is the *other* number now that the plot has a tail: it counts pixels
    /// at or above the ceiling **this screen has right now**, i.e. the detail it would throw away.
    /// The bins themselves do not depend on the panel — that is the whole point of measuring before
    /// S4 — so 削顶 is derived from them with `effectiveHeadroom`, the same number as the chip and
    /// the ceiling tick (464). The stored `clippedScreen` is frozen at measurement time and is not
    /// painted.
    private func drawClipRows(below plot: NSRect, histogram: Histogram?, in bounds: NSRect) {
        let y = plot.maxY + 5
        let labelFont = Self.clipLabelFont
        let numberFont = Self.numberFont
        // The grid both text rows are laid out from (2026-10-27) — read back, so a test can compare the
        // labels' `minX`s with the channel letters' without repeating the arithmetic.
        let starts = Self.channelColumnStarts(in: bounds.width)
        readoutColumnStarts = starts

        clipHighText = HistogramCardFormat.clipHigh(histogram, .luma)
        // **The same headroom the chip and the tick use** (464): `max(effectiveHeadroom, 1)` is what
        // `drawCeilingTick` passes to `DisplayHeadroom.ceilingLabel`, so 「屏 4.08×」 and the number
        // under 削顶 cannot describe two different screens.
        clipCeilingText = HistogramCardFormat.clipCeiling(histogram, .luma,
                                                          headroom: max(effectiveHeadroom, 1))
        clipLowText = HistogramCardFormat.clipLow(histogram, .luma)
        clipHighTextByChannel = [Histogram.Channel.red, .green, .blue, .luma].map {
            HistogramCardFormat.clipHigh(histogram, $0)
        }

        // **Aligned, not flowed.** 过白 starts in column R, 削顶 in column G, 削底 in column B — the same
        // three x's the `R`/`G`/`B` letters below sit on, so the two rows read as one table and the
        // numbers' widths cannot push anything sideways. Each percentage starts at
        // `columnStart + clipLabelSlot`, a fixed slot, so a `—` and a `100%` land on the same pixel.
        let highLabel = drawText(Loc.t("过白"), at: CGPoint(x: starts[0], y: y), font: labelFont,
                                 color: .secondaryLabelColor)
        if showsHighlightWarning {
            NSColor.systemOrange.setFill()
            NSBezierPath(ovalIn: NSRect(x: highLabel.maxX + 2, y: y + 2, width: 5, height: 5)).fill()
        }
        let highNumber = drawText(clipHighText, at: CGPoint(x: starts[0] + Self.clipLabelSlot, y: y),
                                  font: numberFont,
                                  color: showsHighlightWarning ? .systemOrange : .labelColor)
        // The hit area is padded: a 9.5 pt number is a mean target, and a 14 pt box is not.
        clipHighHitRect = NSRect(x: highLabel.minX, y: y - 2,
                                 width: highNumber.maxX - highLabel.minX, height: 14)

        let ceilLabel = drawText(Loc.t("削顶"), at: CGPoint(x: starts[1], y: y),
                                 font: labelFont, color: .secondaryLabelColor)
        let ceilNumber = drawText(clipCeilingText,
                                  at: CGPoint(x: starts[1] + Self.clipLabelSlot, y: y),
                                  font: numberFont,
                                  color: clipCeilingText == "0.0%" ? .labelColor : .systemRed)

        let lowLabel = drawText(Loc.t("削底"), at: CGPoint(x: starts[2], y: y),
                                font: labelFont, color: .secondaryLabelColor)
        let lowNumber = drawText(clipLowText, at: CGPoint(x: starts[2] + Self.clipLabelSlot, y: y),
                                 font: numberFont, color: .labelColor)
        clipLowHitRect = NSRect(x: lowLabel.minX, y: y - 2,
                                width: lowNumber.maxX - lowLabel.minX, height: 14)

        clipLabelRects = [highLabel, ceilLabel, lowLabel]
        clipNumberRects = [highNumber, ceilNumber, lowNumber]

        // **The percentages are not painted.** The per-channel 过白 shares used to live on the row
        // below this one; the owner replaced that row with the pixel under the pointer
        // (「不再展示过白的 RGB 比例，把这个位置换成鼠标指针位置处像素的 RGB 值」), so
        // `clipHighTextByChannel` stops here: it is still measured (the CLI and the 过白 identity check
        // read it) and is deliberately *not* drawn and *not* spoken.
    }

    // MARK: the row's pixel half — the pixel under the pointer (2026-10-26, revised by 023)

    /// `R 245 G 128 B 64` — the three channels of the pixel the pointer is on.
    ///
    /// Four rules, all of them the owner's:
    ///
    ///   · **the three letters never go away** (2026-10-27): 「RGB 这三个字母一直保留，鼠标移开了只是不展示
    ///     像素/亮度，还保留 RGB」. They are painted in their channel colours at the grid's columns on every
    ///     draw, pointer or not, so the row is never a blank line and the clipping row above it always has
    ///     something to line up with;
    ///   · **the values need a pixel**: with none under the pointer the numbers are dropped (no `—`), and
    ///     the slot keeps its height;
    ///   · **blank while the pointer is on the plot**, because a hover points at a *bin*, not at a pixel —
    ///     the counts half of the same row answers there, and it paints the letters itself (one half
    ///     paints the row, never both: two identical draws would composite the glyph edges twice);
    ///   · each channel is a code (`0…255`) or, above display white, `+x.x` stops — so one row can mix
    ///     (`R 255 G +0.8 B 120`), which is what a channel-clipped highlight actually looks like.
    ///
    /// 023 also pinned the *style*: 「样式和鼠标悬停在直方图上的 RGB 像素个数指示保持一致」, so the values are
    /// painted in `Self.numberFont` + the counts indicator's `readoutColor` — the same face and colour
    /// `paintCounts` uses. Only the letters keep their channel colours.
    private func drawPixelRow(in row: NSRect, color: NSColor) {
        channelRowText = ""
        channelRowValues = []
        channelRowWidth = 0
        channelLetterRects = []
        channelValueRects = []
        channelLetterColors = []
        channelValueColors = []
        channelOverWhite = []

        // The counts half owns the slot while the pointer is on the plot, letters included.
        guard hoverReading == nil else { return }

        guard let pixel = pointerPixel else {
            // **Letters, no numbers.** The row's left half stays on screen (`R G B`, each in its channel
            // colour, at the grid's three columns); only the values are gone.
            channelLetterRects = paintChannelLetters(atY: row.minY)
            channelLetterColors = Array(Self.channelNameColors.prefix(Self.channelLetters.count))
            return
        }

        let values = pixel.channelTexts
        // **Per channel, not per pixel** (2026-10-27): only the segment whose channel the picture holds
        // above the *screen's* ceiling gets the clipping ink — `R 255 G +0.6 B 8` paints one magenta
        // number on a 1.695× panel and none on a 4.08× one (2026-10-27, 「调节屏幕亮度后要更新直方图中屏幕
        // 亮度指示」: the row's ink and the plot's ceiling tick are the same number, read once from
        // `effectiveHeadroom`). A code is never over a ceiling, so nothing else can be recoloured by
        // accident, and the layout does not move (same font, same strings, same x's).
        let beyondCeiling = pixel.channelsBeyond(headroom: effectiveHeadroom)
        let inks = beyondCeiling.map { $0 ? Self.overWhiteColor : color }
        let painted = paintGroups(values, atY: row.minY,
                                  letterFont: Self.channelLetterFont,
                                  letterColors: Self.channelNameColors,
                                  valueFont: Self.numberFont,
                                  valueColor: color,
                                  valueColors: inks)
        channelRowValues = values
        channelRowText = HistogramCardFormat.grouped(values)
        channelLetterRects = painted.letters
        channelValueRects = painted.values
        channelLetterColors = painted.colors
        channelValueColors = painted.valueColors
        channelOverWhite = beyondCeiling
        channelValueFont = Self.numberFont
        channelValueColor = color
        if let last = painted.values.last { channelRowWidth = last.maxX - bounds.minX }
    }

    /// The three channel letters on the grid's columns — the row's constant half (2026-10-27).
    ///
    /// Same face, same colours, same x as `paintGroups` gives them when there *are* values: that is what
    /// makes a letter's frame identical whether or not a pixel is under the pointer.
    private func paintChannelLetters(atY y: CGFloat) -> [NSRect] {
        let starts = Self.channelColumnStarts(in: bounds.width)
        guard !starts.isEmpty else { return [] }
        return Self.channelLetters.enumerated().map { index, letter in
            drawText(letter, at: CGPoint(x: starts[index % starts.count], y: y),
                     font: Self.channelLetterFont,
                     color: Self.channelNameColors[index % Self.channelNameColors.count])
        }
    }

    /// The ink the over-white segments are painted with — **the clipping colour, one constant**.
    ///
    /// `#FF00C7`, the same magenta the canvas wash paints (see `ClippingMark`): the digit and the wash
    /// mark the same fact (light this panel cannot show), so they are the same ink rather than two reds
    /// that nearly match. Deliberately not `NSColor.systemRed` — a semantic system colour follows the
    /// appearance, and this one has to be the wash's colour in both.
    public static var overWhiteColor: NSColor { ClippingMark.color }

    /// The channel letters, in row order. One constant, shared with the counts row and the plot's own
    /// legend: `R` is red in both rows because it is red in the curves.
    static let channelLetters = HistogramCardFormat.channelLetters

    /// The three letters' colours: the row's own ink, chosen to stay legible on the card's *text*
    /// backdrop (the letters are not on the plot, so they are not the plot's additive primaries — see
    /// `series` in `draw` for the curves' fixed 1.0 red/green/blue). Public because the tests compare
    /// the colour that was *painted* against this constant rather than re-typing the literals.
    public static let channelNameColors: [NSColor] = [
        NSColor(srgbRed: 0.95, green: 0.25, blue: 0.28, alpha: 1),
        NSColor(srgbRed: 0.22, green: 0.72, blue: 0.34, alpha: 1),
        NSColor(srgbRed: 0.30, green: 0.48, blue: 0.98, alpha: 1),
    ]

    /// What one row of three groups painted.
    private struct PaintedGroups {
        var letters: [NSRect] = []
        var values: [NSRect] = []
        var colors: [NSColor] = []
        /// One colour per **value**, in group order — `valueColor` unless the caller passed a per-group
        /// ink (`valueColors`), which is how the over-white segments get the clipping colour and nothing
        /// else does.
        var valueColors: [NSColor] = []
    }

    /// One row of `letter value` groups, laid out the owner's way (2026-10-26, second pass):
    /// 「RGB 三个字母要带颜色，数字要靠近字母，例如 `R 2      G 40      B 1023`」.
    ///
    ///   · **the letters are coloured** (`letterColors`: `R` red, `G` green, `B` blue), in both rows;
    ///   · each group's letter starts at the **grid's** column for it (`channelColumnStarts`) — not at a
    ///     third of the row. The grid is what the clipping row above aligns to, so the letters' x is a
    ///     function of the fonts and the card's width only: `R`, `G` and `B` sit at the same three x for
    ///     every value, every count and every measurement (2026-10-27);
    ///   · the value is **one space** after its letter and left-aligned there — the number hugs the
    ///     letter instead of floating at a field's right edge (「数字要靠近字母」);
    ///   · a value wider than its column **runs past the column's edge**: nothing is truncated and the
    ///     font never shrinks. A count or a code that outgrows its column is allowed to reach into the
    ///     next one (this is what replaced the five-character right-aligned field).
    private func paintGroups(_ values: [String], atY y: CGFloat,
                             letterFont: NSFont, letterColors: [NSColor],
                             valueFont: NSFont, valueColor: NSColor,
                             valueColors: [NSColor]? = nil) -> PaintedGroups {
        guard !values.isEmpty else { return PaintedGroups() }
        let starts = Self.channelColumnStarts(in: bounds.width)
        guard !starts.isEmpty else { return PaintedGroups() }
        let spaceWidth = (" " as NSString).size(withAttributes: [.font: valueFont]).width
        var painted = PaintedGroups()
        for (index, text) in values.enumerated() {
            let color = letterColors[index % letterColors.count]
            // The value's ink: the caller's per-group colour when it named one, else the row's. Colour
            // is the only thing this can change — the string, the font and the x's are the same either
            // way, which is what keeps a magenta `+2.3` from moving its neighbours.
            let ink = (valueColors?.count == values.count) ? valueColors![index] : valueColor
            let letterRect = drawText(Self.channelLetters[index % Self.channelLetters.count],
                                      at: CGPoint(x: starts[index % starts.count], y: y),
                                      font: letterFont, color: color)
            let valueRect = drawText(text, at: CGPoint(x: letterRect.maxX + spaceWidth, y: y),
                                     font: valueFont, color: ink)
            painted.letters.append(letterRect)
            painted.values.append(valueRect)
            painted.colors.append(color)
            painted.valueColors.append(ink)
        }
        return painted
    }

    // MARK: the row's counts half (018 → 023: one slot, two contents, one height)
    //
    // This is the space the owner deleted as a grey caption line (「采样 N px · 直方图 256+256 档」), and it is now
    // the pointer's reading — one line, and a height that is the *same* number in every state
    // (「保留这行的高度不要乱动」):
    //
    //     .histogram((r, g, b))   the pointer is on the plot    → that bin's counts, nothing else
    //     .idle                   anywhere else                 → nothing painted, same height
    //
    // 023 deleted the third state (`.image`, the pixel's brightness, one bare number at the row's left
    // edge): 「不需要亮度信息了，只要 RGB 值」. The pixel is still read — its *channels* are the other half
    // of this same row (`drawPixelRow`), in the same slot.
    //
    // The counts are the same three groups as the pixel half (`paintGroups`): coloured letters **at the
    // grid's three columns** (the same x as the clipping row's 过白/削顶/削底), one space between a letter
    // and its count, no truncation. The face is
    // `Self.numberFont` — the same 9.5 pt semibold monospaced digits as 过白/削顶/削底, by the owner's
    // request; the colour is an opaque `HistogramCardReadability.readoutColor`, which is what makes
    // ≥ 4.5 : 1 a measured fact rather than a hope. **The pixel half paints in exactly this pair** — that
    // is 023's 「样式…保持一致」.

    private func drawCountsRow(in row: NSRect, color: NSColor) {
        hoverCountText = ""
        hoverCountRect = .zero
        hoverReadoutRect = .zero
        readoutContentRect = .zero
        readoutLetterRects = []
        readoutValueRects = []
        readoutLetterColors = []
        readoutValueTexts = []
        readoutValueColors = []
        // Re-derived from the live state every draw: a new measurement or a new bin can never leave the
        // previous one's numbers on screen.
        refreshReadoutRow()

        switch readoutState {
        case .idle:
            return
        case .histogram(let counts):
            paintCounts(counts, atY: row.minY, color: color)
        }
    }

    /// The `R 1284 G 1291 B 1206` half of the row — three groups, `paintGroups`' layout.
    private func paintCounts(_ counts: HistogramBinCounts, atY y: CGFloat, color: NSColor) {
        let values = ["\(max(counts.red, 0))", "\(max(counts.green, 0))", "\(max(counts.blue, 0))"]
        let painted = paintGroups(values, atY: y,
                                  letterFont: Self.channelLetterFont,
                                  letterColors: Self.channelNameColors,
                                  valueFont: Self.numberFont, valueColor: color)
        readoutLetterRects = painted.letters
        readoutValueRects = painted.values
        readoutLetterColors = painted.colors
        readoutValueTexts = values
        readoutValueColors = painted.valueColors
        readoutValueFont = Self.numberFont
        readoutValueColor = color
        hoverCountText = HistogramCardFormat.readoutCounts(counts)
        guard let firstValue = painted.values.first, let lastValue = painted.values.last,
              let firstLetter = painted.letters.first, let lastLetter = painted.letters.last else {
            return
        }
        hoverCountRect = firstValue.union(lastValue)
        hoverReadoutRect = hoverCountRect.union(firstLetter).union(lastLetter)
        readoutContentRect = hoverReadoutRect
        hoverPaintCount += 1
        readoutPaintCount += 1
    }

    @discardableResult
    private func drawText(_ text: String, at point: CGPoint, font: NSFont,
                          color: NSColor) -> NSRect {
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let size = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(at: point, withAttributes: attributes)
        return NSRect(origin: point, size: size)
    }
}

// MARK: - the timer's target
//
// A `Timer` retains its target, and a repeating timer that retained the card would keep a closed
// inspector alive for as long as the run loop spins. The trampoline holds the card **weakly** and
// retires the timer the first time it finds nobody to tick — so the card's lifetime is the timer's
// lifetime, with no `deinit` ordering to depend on.

private final class HeadroomTimerTrampoline: NSObject {

    weak var target: HistogramCardView?

    init(_ target: HistogramCardView) {
        self.target = target
        super.init()
    }

    @objc func fire(_ timer: Timer) {
        guard let target else {
            timer.invalidate()
            return
        }
        target.headroomTimerFired()
    }
}

// MARK: - the pointer's reading lands here

/// The card is the loupe's `PointerReadoutTarget`: `LoupeCanvasView` tracks the pointer once, and the
/// loupe pushes the pixel under it to whoever is showing readings. Declared here rather than on the
/// class so the conformance is visible next to the two methods it means (`showPointerReadout` /
/// `clearPointerReadout`, which are ordinary public API — the smoke and the tests drive them directly).
extension HistogramCardView: PointerReadoutTarget {}

// MARK: - the two labels that had to become readable
//
// The complaint (2026-10-26): the per-channel percentages were "grey, not obvious" and the
// sample/bin caption "even blacker, invisible". Both were *semantic* label colours, and those are
// alpha tints of black/white — 26 % and 10 % — so they read as texture, not as text:
//
// | | aqua (over #ECECEC) | darkAqua (over #1E1E1E) |
// |---|---|---|
// | `.tertiaryLabelColor` (percentages) | **1.86 : 1** | **2.26 : 1** |
// | `.quaternaryLabelColor` (caption)   | **1.24 : 1** | **1.34 : 1** |
//
// WCAG 2.1 SC 1.4.3 wants 4.5 : 1 for text this size, so neither was near it. The fix is a pair of
// **opaque** colours resolved per appearance, and the arithmetic that proves them is here rather
// than in a comment: the unit test and `--ui-smoke` both recompute the ratio from the colours the
// card actually drew with.
//
// The card paints nothing of its own behind these labels. It is an `NSView` inside the inspector's
// `card(_:)`, whose fill is `.regularMaterial` over `NSColor.windowBackgroundColor` (set on the
// window by `EditorWindowController`). A material can only lift a backdrop toward white, so the
// backdrop's grey level is *bounded* by the window background on one side and white on the other.
// The colours below therefore have to clear 4.5 : 1 at the **worst** end of that band — the darker
// one in aqua, the lighter one in darkAqua — not at the middle of it, which is why the numbers here
// (9.9 and 6.1 in aqua) look stronger than the 4.5 they promise.
public enum HistogramCardReadability {

    /// WCAG 2.1 SC 1.4.3, normal-size text. The card's labels are 8–8.5 pt, so this is the floor.
    public static let minimumRatio: Double = 4.5

    /// The sRGB grey levels the card's backdrop can resolve to, per appearance.
    ///
    /// aqua: `windowBackgroundColor` `#ECECEC` (0.925) up to the material's white.
    /// darkAqua: `#1E1E1E` (0.117) up to the material's own grey, `#333333` (0.200).
    public static func backdropGreys(isDark: Bool) -> (low: Double, high: Double) {
        isDark ? (0.117, 0.200) : (0.925, 1.000)
    }

    // MARK: the colours

    /// The R/G/B percentages: a strong neutral, one step below the card's primary numbers.
    public static func percentColor(isDark: Bool) -> NSColor {
        isDark ? NSColor(srgbRed: 0.82, green: 0.82, blue: 0.83, alpha: 1)
               : NSColor(srgbRed: 0.22, green: 0.22, blue: 0.23, alpha: 1)
    }

    /// The hover readout (010): a neutral that is *quieter* than the percentages but still opaque and
    /// still ≥ 4.5 : 1 at the worst end of the band (measured: 6.1 : 1 in aqua, 6.3 : 1 in darkAqua).
    /// `.secondaryLabelColor` would have been the obvious choice and is not: it is a 50 % tint, so
    /// over this backdrop it lands near 4 : 1 — under the floor the card promises. Being opaque is
    /// also what keeps a filled plot from showing through the glyphs.
    public static func readoutColor(isDark: Bool) -> NSColor {
        isDark ? NSColor(srgbRed: 0.72, green: 0.72, blue: 0.73, alpha: 1)
               : NSColor(srgbRed: 0.34, green: 0.34, blue: 0.35, alpha: 1)
    }

    // MARK: the fonts (unchanged sizes — nothing here may shrink)

    /// 8.5 pt, monospaced digits: the size the percentages already had. They are a column of numbers
    /// under each other's channel letters, so the digits must not jitter as the value changes.
    public static var percentFont: NSFont {
        .monospacedDigitSystemFont(ofSize: 8.5, weight: .regular)
    }

    // MARK: the arithmetic (WCAG 2.1, sRGB-linearised)

    /// One sRGB channel, linearised.
    public static func linear(_ component: CGFloat) -> Double {
        let v = Double(component)
        return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    /// WCAG relative luminance of an sRGB colour (alpha is the caller's problem: these colours are
    /// opaque by construction, and the *old* ones are composited by the test before measuring).
    ///
    /// **These three coefficients must stay Rec.709** (075 §2.1 listed this file among the weight
    /// sites; it is not one). WCAG 2.1's relative luminance is defined on sRGB primaries for
    /// *accessibility contrast* — the numbers are normative, they are about UI colours, and they have
    /// nothing to do with what the render pipeline's working space is.
    public static func relativeLuminance(of color: NSColor) -> Double {
        guard let srgb = color.usingColorSpace(.sRGB) else { return .nan }
        return 0.2126 * linear(srgb.redComponent)
            + 0.7152 * linear(srgb.greenComponent)
            + 0.0722 * linear(srgb.blueComponent)
    }

    /// Contrast ratio of `color` against a neutral backdrop of the given sRGB grey level.
    public static func contrast(of color: NSColor, overGrey grey: Double) -> Double {
        let a = relativeLuminance(of: color) + 0.05
        let b = linear(CGFloat(grey)) + 0.05
        return max(a, b) / min(a, b)
    }

    /// The ratio that has to hold: the worst end of the backdrop band for this appearance.
    public static func worstContrast(of color: NSColor, isDark: Bool) -> Double {
        let band = backdropGreys(isDark: isDark)
        return [band.low, band.high].map { contrast(of: color, overGrey: $0) }.min() ?? 0
    }
}

// MARK: - SwiftUI host
//
// The inspector is SwiftUI; the card is AppKit. `NSViewRepresentable` is the seam, and it carries
// nothing but three values: the histogram, the overlay flag, and the toggle — no state lives in the
// adapter, so a SwiftUI re-render cannot lose the numbers.

public struct HistogramCard: View {
    @Bindable var session: CatalogSession
    /// Where the pointer is, for the bottom row. The loupe owns the one mouse position; the card is a
    /// *consumer* of it (`PointerReadoutTarget`), so the pixel the canvas reads and the row prints are
    /// the same pixel. Optional: the card is also built without a loupe (previews, the inspector tests).
    public let loupe: LoupeController?

    public init(session: CatalogSession, loupe: LoupeController? = nil) {
        self.session = session
        self.loupe = loupe
    }

    public var body: some View {
        HistogramCardHost(histogram: session.lastHistogram,
                          showsHighlightWarning: session.highlightWarning,
                          loupe: loupe,
                          onToggle: { session.toggleHighlightWarning() })
            .frame(height: HistogramCardView.contentHeight)
    }
}

private struct HistogramCardHost: NSViewRepresentable {
    var histogram: Histogram?
    var showsHighlightWarning: Bool
    var loupe: LoupeController?
    var onToggle: () -> Void

    func makeNSView(context: Context) -> HistogramCardView {
        let view = HistogramCardView()
        view.histogram = histogram
        view.showsHighlightWarning = showsHighlightWarning
        view.onToggleHighlightWarning = onToggle
        // Which screen's budget the ceiling is (2026-10-27). The loupe is the app's one reader of the
        // display — it already owns `layerAcceptsEDR` and it re-renders when the budget moves — so the
        // card asks it rather than reading `NSScreen` a second time. Without a loupe (previews, tests)
        // a plain screen source keeps the ceiling live; with neither, the measurement's headroom stands.
        if let loupe {
            view.headroomSource = loupe
            loupe.onFramePresented = { [weak view] in view?.noteFramePresented() }
        } else {
            view.headroomSource = ScreenHeadroomSource()
        }
        // The card registers itself as the pointer's reader; the loupe holds it weakly and pushes the
        // reading it already has (a pointer that is already over the picture when the card appears).
        loupe?.pointerReadoutTarget = view
        return view
    }

    func updateNSView(_ view: HistogramCardView, context: Context) {
        view.histogram = histogram
        view.showsHighlightWarning = showsHighlightWarning
        view.onToggleHighlightWarning = onToggle
        if loupe?.pointerReadoutTarget !== view { loupe?.pointerReadoutTarget = view }
        view.needsDisplay = true
    }
}
