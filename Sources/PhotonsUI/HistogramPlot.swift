import PhotonsLocalization
import AppKit
import PhotonsCore

// MARK: - the card's x axis: SDR + a 4-stop exponential tail
//
// The measurement (`Histogram`) already knows *what* it counted: 256 uniform code bins up to display
// white, then 256 bins that are 1/64 stop apart in linear light (the same count as the code half). This file is the other half of that
// contract — where each of them goes on screen — plus the peak normalisation the two segments must
// share, because a histogram whose two halves are scaled differently is two histograms glued
// together.
//
// Three numbers are policy, and they are here rather than in the card so `--ui-smoke` can assert
// them without reading pixels:
//
//   · **half and half (068).** The plot is split down the middle: SDR codes left, the 4-stop tail
//     right. The owner asked for exactly this proportion (「左侧 50% 是 sdr，右侧 50% 是 hdr」), and it
//     is the *same* yardstick the curve panel draws with (`HDRCurveAxis.whiteU = 0.5`), so the two
//     plots' `+1…+4` ticks sit above one another. The split is the input now; `stopWidth` is derived
//     from it (was: a fixed 30 pt/stop tail = 120 pt, i.e. 70/30 on a 400 pt card, which is what the
//     owner rejected). Because both halves scale *with* the card, no width can starve the code
//     segment — there is no floor to defend any more.
//   · **4 stops** from `Histogram.maxStops` — the owner's range rule (2^4 = 16× white). The precision
//     bump lives inside those 4 stops (64 bins/stop instead of 8), not in a longer tail.
//   · **absolute height (598, rescaled by 606).** A bin's height is a function of the *share of the
//     sample* it holds, not of the tallest bin in the measurement. A zero bin is not drawn; a
//     non-zero bin starts at 0.01 (half a device pixel on HiDPI) and grows **proportionally** with
//     its share up to the knee at 0.001 (height 0.04), then follows a monotone log-like curve whose
//     reference heights are the owner's: 0.20 at 2^-9, 0.70 at 2^-5, 0.95 at 0.50, 1.00 at 1.00.
//     A clipped pile-up therefore cannot shrink the rest of the distribution — it only makes its own
//     bin tall. The 446 shared-ceiling rule is what 598 replaced; `scalePeak` is kept for callers
//     that still ask for the old normalisation.

// MARK: - 598/606: the absolute height rule (605: sparse bins stay visible)

/// The one place the histogram's vertical mapping is defined (598, 605, 606).
///
/// **Absolute, not relative.** A bin's height is derived from its share of the measurement's samples,
/// so moving mass into one bin cannot shorten the others. The owner's reference heights fix the
/// curve:
///
///     h(0.001) = 0.04   h(2^-9) = 0.20   h(2^-5) = 0.70   h(0.50) = 0.95   h(1.00) = 1.00
///
/// **Two segments, one curve (606).** Below the knee (`p_knee = 0.001`) the height is proportional
/// to the share: `h0(p) = 0.01 + 0.03·(p / p_knee)`, so a non-zero bin is never shorter than 0.01
/// (half a device pixel on a HiDPI screen) and `p = 0.0005` is 0.025 — the owner's "0.01 / 0.02 /
/// 0.03 / 0.04 by proportion". Above the knee the height is a monotone cubic Hermite (PCHIP)
/// interpolation **in `L = log2 p`** through the four reference points, including the knee itself so
/// the two segments meet exactly at 0.04. `p == 0` is still zero: the empty background must not
/// become a bottom line.
///
/// **The anchor lift `κ` (second 606 calibration).** The owner wants the mid/high anchors raised
/// without disturbing the proportional small end. Each anchor above the knee is lifted away from the
/// fixed knee height: `h_anchor(κ) = 0.04 + (h0_anchor − 0.04)·κ`, with `p = 1` still pinned at 1.00.
/// `absoluteHeightKappa` is the single calibration constant (`1.0` keeps the owner's table exactly).
/// The demo-library scan in the 606 acceptance test shows that the area target 0.30 would need
/// `κ ≈ 1.37`, where the `p = 0.5` anchor is already above 1 and the curve would saturate flat in
/// the middle; the largest κ that keeps the whole curve strictly increasing and `h ≤ 1` is
/// `≈ 1.055`. 0.30 and that shape are therefore mutually exclusive, so the build ships `κ = 1.0`
/// (owner's anchors) and the calibration table lives in `local/REPORT.md`.
///
/// **`relativeToPeak` is the reverse gate.** The app never sets it. `true` restores the pre-598
/// normalisation (divide by the tallest bin) so the acceptance suite can prove the absolute mapping
/// is load-bearing rather than a second spelling of the old one.
///
/// **`hidesSparseBins` is the 605 reverse gate.** The app never sets it either. `true` restores the
/// pre-605 rule (clamp at zero, so anything below `2^(-1/k) ≈ 0.0977 %` is not drawn), which lets the
/// acceptance suite prove the floor is what makes a sparse bin visible.
///
/// **`flatSparseFloor` is the 606 reverse gate.** The app never sets it. `true` restores 605's whole
/// curve (flat floor 0.03 + the old `1 + 0.10·log2 p`), so the suite can prove the new anchors and
/// the proportional small end are load-bearing.
public enum HistogramPlot {

    nonisolated(unsafe) public static var relativeToPeak = false
    nonisolated(unsafe) public static var hidesSparseBins = false
    nonisolated(unsafe) public static var flatSparseFloor = false

    /// The legacy slope (605), used only by the reverse gates now.
    public static let absoluteHeightK: Double = 0.10

    /// The height of a non-zero bin as `p → 0+` (606): 0.01 of the plot, half a device pixel on a
    /// HiDPI screen. It is the start of the proportional segment, not a flat clamp.
    public static let absoluteHeightMin: Double = 0.01

    /// Where the proportional small end meets the log-like middle (606): height 0.04.
    public static let absoluteHeightKnee: Double = 0.001

    /// The single anchor-lift constant (606, second calibration). Each anchor above the knee is
    /// `0.04 + (h0 − 0.04)·κ`; `1.0` keeps the owner's table exactly. The acceptance test scans the
    /// demo library over κ and reports that 0.30 cannot be reached without saturating the middle.
    public static let absoluteHeightKappa: Double = 1.0

    /// `h(p)` — the fraction of the plot a bin holding `ratio` of the sample's pixels should fill.
    ///
    /// `ratio ≤ 0` is zero height; `ratio ≥ 1` is the full plot (clamped, so a hand-built channel with
    /// more counts than its denominator cannot draw above the top).
    public static func absoluteHeight(_ ratio: Double) -> Double {
        guard ratio > 0 else { return 0 }
        guard ratio < 1 else { return 1 }
        // 606 reverse gate: 605's flat 0.03 floor on the old logarithm.
        if flatSparseFloor { return min(1, max(0.03, 1 + absoluteHeightK * log2(ratio))) }
        // 605 reverse gate: the pre-605 rule draws nothing below 2^(-1/k) ≈ 0.0977 %.
        if hidesSparseBins { return min(1, max(0, 1 + absoluteHeightK * log2(ratio))) }
        return baseHeight(ratio)
    }

    // MARK: 606 — the two-segment base curve

    /// `h0(p)`: proportional below the knee, PCHIP in `log2 p` above it, exactly 0.04 at the knee.
    static func baseHeight(_ ratio: Double) -> Double {
        if ratio <= absoluteHeightKnee {
            return absoluteHeightMin + 0.03 * (ratio / absoluteHeightKnee)
        }
        guard ratio < 1 else { return 1 }
        return evaluateMiddle(log2(ratio))
    }

    /// The curve with an explicit κ, for the calibration scan. `κ = absoluteHeightKappa` reproduces
    /// `absoluteHeight` exactly; the app always uses the cached `absoluteHeightKappa` path.
    public static func height(_ ratio: Double, kappa: Double) -> Double {
        guard ratio > 0 else { return 0 }
        guard ratio < 1 else { return 1 }
        if ratio <= absoluteHeightKnee {
            return absoluteHeightMin + 0.03 * (ratio / absoluteHeightKnee)
        }
        return evaluateMiddle(log2(ratio), kappa: kappa)
    }

    /// The knots of the middle segment in `L = log2 p`: the knee (so the curve is continuous) then
    /// the owner's four anchors, lifted by κ. `p = 1` stays pinned at 1.00.
    private static let middleKnotsL: [Double] = [log2(absoluteHeightKnee), -9, -5, -1, 0]

    /// The anchor heights for a given κ. The knee is fixed and `p = 1` is pinned; `min(1, …)` keeps
    /// an over-lifted anchor from drawing above the plot.
    private static func middleHeights(kappa: Double) -> [Double] {
        func lift(_ h0: Double) -> Double { min(1, 0.04 + (h0 - 0.04) * kappa) }
        return [0.04, lift(0.20), lift(0.70), lift(0.95), 1.00]
    }

    private static let middleKnotsH: [Double] = middleHeights(kappa: absoluteHeightKappa)
    private static let middleSlopes: [Double] = pchipSlopes(middleKnotsL, middleKnotsH)

    /// Monotone cubic Hermite evaluation. The knots and secants are all increasing, and PCHIP's
    /// slopes keep every interval monotone, so `dh/dL > 0` between anchors.
    private static func evaluateMiddle(_ L: Double) -> Double {
        pchipEvaluate(middleKnotsL, middleKnotsH, middleSlopes, L)
    }

    /// κ-parameterised evaluation for the calibration scan (anchors and slopes computed on the fly).
    private static func evaluateMiddle(_ L: Double, kappa: Double) -> Double {
        let heights = middleHeights(kappa: kappa)
        return pchipEvaluate(middleKnotsL, heights, pchipSlopes(middleKnotsL, heights), L)
    }

    /// The plot's area for a set of bin ratios: `Σ h(p_i) / N`, where `N` is the number of columns
    /// the histogram is drawn over (not the number of non-zero bins). A zero bin contributes zero
    /// height and one column of width, which is what "area compared to 1.0 × width" means.
    public static func area(_ ratios: [Double]) -> Double {
        guard !ratios.isEmpty else { return 0 }
        return ratios.reduce(0) { $0 + absoluteHeight($1) } / Double(ratios.count)
    }

    /// The same SDR area over an explicit κ, used only by the 606 calibration scan. The small end
    /// is κ-independent, which is exactly the structure the owner asked to keep.
    public static func area(_ ratios: [Double], kappa: Double) -> Double {
        guard !ratios.isEmpty else { return 0 }
        return ratios.reduce(0) { $0 + height($1, kappa: kappa) } / Double(ratios.count)
    }
}

// MARK: - 606: monotone cubic Hermite (PCHIP) on the middle segment
//
// The middle segment is interpolated in `L = log2 p`, where the owner's anchors are evenly spaced
// enough for a cubic to stay gentle (the knee-to-2^-9 interval is the steep one). PCHIP — Fritsch &
// Carlson slopes — is shape-preserving: with every secant positive, every interval is strictly
// increasing, so the resulting height curve cannot overshoot above 1 or dip between anchors.

/// PCHIP's derivative at each knot, from the `(x, y)` knots (increasing `x`).
private func pchipSlopes(_ x: [Double], _ y: [Double]) -> [Double] {
    let n = x.count
    guard n > 2 else { return [Double](repeating: 0, count: n) }
    var h = [Double](repeating: 0, count: n - 1)
    var delta = [Double](repeating: 0, count: n - 1)
    for i in 0..<(n - 1) {
        h[i] = x[i + 1] - x[i]
        delta[i] = (y[i + 1] - y[i]) / h[i]
    }
    var m = [Double](repeating: 0, count: n)
    for i in 1..<(n - 1) {
        if delta[i - 1] * delta[i] <= 0 {
            m[i] = 0
        } else {
            let w1 = 2 * h[i] + h[i - 1]
            let w2 = h[i] + 2 * h[i - 1]
            m[i] = (w1 + w2) / (w1 / delta[i - 1] + w2 / delta[i])
        }
    }
    func endpoint(_ d0: Double, _ d1: Double, _ h0: Double, _ h1: Double) -> Double {
        var m0 = ((2 * h0 + h1) * d0 - h0 * d1) / (h0 + h1)
        if m0 * d0 <= 0 { m0 = 0 }
        else if d0 * d1 < 0 && abs(m0) > abs(3 * d0) { m0 = 3 * d0 }
        return m0
    }
    m[0] = endpoint(delta[0], delta[1], h[0], h[1])
    m[n - 1] = endpoint(delta[n - 2], delta[n - 3], h[n - 2], h[n - 3])
    return m
}

/// Evaluate the cubic Hermite spline at `t` (clamped to the knot range).
private func pchipEvaluate(_ x: [Double], _ y: [Double], _ m: [Double], _ t: Double) -> Double {
    let clamped = min(max(t, x[0]), x[x.count - 1])
    var i = 0
    while i < x.count - 2 && clamped > x[i + 1] { i += 1 }
    let h = x[i + 1] - x[i]
    let s = (clamped - x[i]) / h
    let s2 = s * s
    let s3 = s2 * s
    return (2 * s3 - 3 * s2 + 1) * y[i]
        + (s3 - 2 * s2 + s) * h * m[i]
        + (-2 * s3 + 3 * s2) * y[i + 1]
        + (s3 - s2) * h * m[i + 1]
}

/// Where the SDR segment ends, where each stop of the tail lands, and where the display ceiling sits.
public struct HistogramAxis: Equatable {

    /// Share of the plot the exponential tail gets: **half** (068), the same fraction as the curve
    /// panel's `whiteU`, so display white is the middle of both plots. Write the ratio here once —
    /// no literal `0.5` elsewhere in this file.
    public static let hdrFraction: CGFloat = 0.5
    /// Share of the plot the code segment gets — the other half, derived so the two always sum to 1.
    public static let sdrFraction: CGFloat = 1 - hdrFraction

    public let plot: NSRect

    public init(plot: NSRect) {
        self.plot = plot
    }

    public var stops: Int { Histogram.maxStops }
    public var hdrBinCount: Int { Histogram.hdrBinCount }
    /// Width of the exponential tail: `hdrFraction` of the plot at every width.
    public var hdrWidth: CGFloat { plot.width * Self.hdrFraction }
    /// Width of the code segment: the other `sdrFraction` (the two halves add up to `plot.width`).
    public var sdrWidth: CGFloat { plot.width * Self.sdrFraction }
    /// Points per stop of the tail — **derived** from the split (`hdrWidth / stops`, 50 pt on a
    /// 400 pt card, 30.5 pt on the 244 pt card). Before 068 this was the independent variable.
    public var stopWidth: CGFloat { hdrWidth / CGFloat(max(stops, 1)) }
    /// The SDR / tail boundary: display white, the middle of the plot.
    public var sdrMaxX: CGFloat { plot.minX + sdrWidth }

    /// Centre of an SDR bin (uniform in code, so uniform in x).
    public func x(sdrBin index: Int, of binCount: Int) -> CGFloat {
        let n = max(binCount, 1)
        let i = min(max(index, 0), n - 1)
        return plot.minX + (CGFloat(i) + 0.5) / CGFloat(n) * sdrWidth
    }

    /// Centre of a tail bin (each 1/64 stop, so uniform in x **inside the tail**).
    public func x(hdrBin index: Int) -> CGFloat {
        let n = max(hdrBinCount, 1)
        let i = min(max(index, 0), n - 1)
        return sdrMaxX + (CGFloat(i) + 0.5) / CGFloat(n) * hdrWidth
    }

    /// A position in stops above display white — positive inside the tail, clamped to `0…stops`.
    public func x(stopsAboveWhite stop: Double) -> CGFloat {
        let s = min(max(stop.isFinite ? stop : 0, 0), Double(stops))
        return sdrMaxX + CGFloat(s) * stopWidth
    }

    /// Where a display with this S4 ceiling can show up to: `log2(headroom)` stops above white
    /// (headroom is linear, so `1.695` is 0.76 stop and `1.0` — SDR — is exactly the boundary).
    public func x(ceiling headroom: Double) -> CGFloat {
        x(stopsAboveWhite: log2(max(headroom, 1)))
    }
}

// MARK: - the pointer's reading (x → bin), and its text
//
// 派单 010: the grey caption line the owner deleted is replaced by a **hover readout** — what the x under the
// cursor means, and how many pixels are in that bin. The two halves are separate on purpose:
//
//   · **`hoverReading(atX:)` is geometry and nothing else.** It turns a point into
//     `(segment, bin, code | stops)` with the inverse of `x(sdrBin:)` / `x(hdrBin:)`, so the unit
//     tests can pin both ends, the code segment's middle and the four stop boundaries without a
//     window (and the card's `draw` never does this arithmetic inline).
//   · **`hoverValue` / `hoverCounts` are formatting.** They take a `Histogram` and a reading and
//     return the exact string the card paints, so "--ui-smoke" and the unit tests compare text, not
//     pixels.
//
// The bin edge is what gets quoted, not the bin's centre: a bin's meaning is its *lower* boundary
// ("this bin is every pixel at ≥ 1.000 stop"), so a pointer sitting on a stop line reads exactly
// 1.00 / 2.00 / 3.00 档 instead of drifting by half a bin (1.0078 …). The last tail bin is the
// overflow bin — the measurement puts everything at or past 4 stops in it — so it reads 3.98 档
// (15.8×) and is *taken to mean* "≥ 3.98 stops, up to the 16× ceiling".

/// What the pointer is over: a code bin, or a bin of the exponential tail.
public struct HistogramHoverReading: Equatable, Sendable {
    public enum Segment: String, Sendable { case code, tail }

    /// Which half of the axis the pointer is in.
    public let segment: Segment
    /// Index into `HistogramChannel.bins` (`segment == .code`) or `.hdrBins` (`segment == .tail`).
    public let bin: Int
    /// The sRGB code the bin stands for, 0…255 — `-1` on the tail, where code has no meaning.
    public let code: Int
    /// Stops above display white (the bin's lower boundary). `0` on the code segment.
    public let stops: Double
    /// Linear multiple of white, `2^stops` — the owner's "＋1 档 = 2×" wording. `1` on the code segment.
    public let multiple: Double

    public init(segment: Segment, bin: Int, code: Int = -1, stops: Double = 0, multiple: Double = 1) {
        self.segment = segment
        self.bin = bin
        self.code = code
        self.stops = stops
        self.multiple = multiple
    }

    public var isTail: Bool { segment == .tail }
}

extension HistogramAxis {

    /// The inverse of `x(sdrBin:)` / `x(hdrBin:)`: which bin the pointer at `x` is over.
    ///
    /// Clamped at both ends, so a point outside the plot (a caller that forgot to test containment,
    /// or a drag that ran off the card) still yields a legal bin instead of a crash. The SDR/tail
    /// boundary itself belongs to the **code** segment: it *is* display white, i.e. code 255 — the
    /// tail only begins strictly to its right.
    public func hoverReading(atX x: CGFloat, sdrBins: Int = 256) -> HistogramHoverReading {
        let n = max(sdrBins, 1)
        let clampedX = min(max(x, plot.minX), max(plot.maxX, plot.minX))

        if clampedX <= sdrMaxX || hdrWidth <= 0 {
            let u = sdrWidth > 0 ? min(max((clampedX - plot.minX) / sdrWidth, 0), 1) : 0
            let bin = min(max(Int(u * CGFloat(n)), 0), n - 1)
            // The code at the middle of the bin, floored: for the 256-bin default this is the bin
            // index itself (bin 128 → code 128), and it stays inside 0…255 for any bin count.
            let code = min(255, max(0, Int((Double(bin) + 0.5) / Double(n) * 256)))
            return HistogramHoverReading(segment: .code, bin: bin, code: code)
        }

        let t = min(max((clampedX - sdrMaxX) / hdrWidth, 0), 1)
        let bin = min(Int(t * CGFloat(hdrBinCount)), max(hdrBinCount - 1, 0))
        let stops = Double(bin) / Double(max(Histogram.hdrBinsPerStop, 1))
        return HistogramHoverReading(segment: .tail, bin: bin, stops: stops, multiple: pow(2, stops))
    }
}

extension HistogramCardFormat {

    /// The left-hand string: the code (`128`) or the tail's stop (`+1.00 档 (2.0×)`).
    public static func hoverValue(_ reading: HistogramHoverReading) -> String {
        switch reading.segment {
        case .code:
            return "\(reading.code)"
        case .tail:
            return String(format: Loc.t("%+.2f 档 (%.1f×)"), reading.stops, reading.multiple)
        }
    }

    /// That bin's R/G/B sample counts, as the card paints them: `R  1284 G  1291 B  1206`.
    ///
    /// Five-character fields, right-aligned, because the owner wants the three letters to stay put
    /// (「需要固定 R xxx G xxx B xxx 的宽度」) and a number that grows must not move them. `—` when there
    /// is no measurement at all: "nothing to say" is not the same as "a bin with no samples", and the
    /// row is only ever the counts when the card *has* a measurement.
    public static func hoverCounts(_ histogram: Histogram?, _ reading: HistogramHoverReading) -> String {
        guard let histogram else { return "—" }
        func count(_ channel: HistogramChannel) -> Int {
            let bins = reading.isTail ? channel.hdrBins : channel.bins
            return reading.bin >= 0 && reading.bin < bins.count ? bins[reading.bin] : 0
        }
        return readoutCounts(HistogramBinCounts(red: count(histogram.red),
                                                green: count(histogram.green),
                                                blue: count(histogram.blue)))
    }

}

// MARK: - 018/023: the row under the plot — one row, two contents
//
// 017 made the row one line (`L 245 · R 1284 · G 1291 · B 1206`) and painted it *instead of* the
// channel percentages. 018 split it into a channel row and a brightness row
// (「鼠标在画面上就显示该像素亮度，鼠标在直方图上就显示该亮度像素数量，鼠标在其他位置就都不显示但保留这行的高度
// 不要乱动」). 023 merged them back into **one** row and deleted the brightness (「不需要亮度信息了，只要 RGB
// 值，而且样式和鼠标悬停在直方图上的 RGB 像素个数指示保持一致」):
//
//     pointer on the picture → `R 245 G 128 B 64`       (the pixel's channels — `PointerPixel.channelTexts`)
//     pointer on the plot    → `R 1284 G 1291 B 1206`   (that bin's counts — `hoverCounts` below)
//     anywhere else          → nothing, and the row keeps its height
//
// So the only state this file formats is the counts; the pixel's three strings are `PointerPixel`'s and
// the card lays both out with the same `paintGroups`. `PointerPixel.Level`'s bare-number text
// (`128` / `+2.0`) is no longer painted anywhere — the brightness row was the only reader and it is gone.

extension HistogramCardFormat {

    /// The row's text for a plot hover; `nil` when nothing is hovered or nothing was measured.
    ///
    /// Counts and nothing else: the pixel's channels belong to the *picture* under the pointer, and the
    /// plot does not know which pixel that is — it knows which bin.
    public static func hoverRowText(_ histogram: Histogram?, _ reading: HistogramHoverReading?) -> String? {
        guard let reading, let histogram else { return nil }
        return hoverCounts(histogram, reading)
    }
}

// MARK: - the card's arithmetic (no AppKit drawing, so the smoke can check the numbers directly)

extension HistogramCardFormat {

    /// The ceiling ratio for a channel, **derived at read time** from its bins and the screen asking.
    ///
    /// `headroom` is the live budget (`HistogramCard.effectiveHeadroom`); `nil` falls back to the
    /// measurement's own, which is what the CLI and callers with no screen want. The stored
    /// `HistogramChannel.clippedScreen` is *not* read here (464): it is the ratio frozen at
    /// measurement time, and the whole point is that a brightness change moves this number while the
    /// bins (and the stored diagnostic) stay put.
    public static func clipCeiling(_ histogram: Histogram?, _ channel: Histogram.Channel,
                                   headroom: Double? = nil) -> String {
        guard let histogram else { return "—" }
        return percent(histogram[channel].clippedFraction(atOrAbove: headroom ?? histogram.headroom))
    }

    /// The pre-598 relative ceiling: the largest count *between* each channel's drawn path's first and
    /// last bin, shared by every channel passed in.
    ///
    /// **No longer used for drawing (598).** It is kept because the geometry tests and callers that ask
    /// for the old normalisation still need one definition of it, and because `relativeToPeak` is
    /// implemented as a switch back to this number.
    ///
    /// **One ceiling for all channels (446).** Every curve is normalised by the same number, so the
    /// three heights are comparable across colours: a bin with 50 samples sits at the same y on red,
    /// green and blue, and only the channel with the overall peak reaches 100 %. Taking a peak per
    /// channel made each colour touch the card's top independently and flattened the other two.
    ///
    /// The rule itself is 005f's, unchanged: a photo with a clipped highlight has thousands of pixels
    /// in the last bin and a normal distribution everywhere else, and scaling by that spike would draw
    /// a flat line along the bottom. So the drawn path's two ends are skipped, and when the ends are
    /// not the peak they are included as normal. If no channel has a non-zero interior bin (all
    /// zero, or only the ends), fall back to the largest count anywhere so an all-end histogram still
    /// has a height.
    public static func scalePeak(_ channels: [HistogramChannel]) -> Int {
        var interiorPeak = 0
        var overallPeak = 0
        for channel in channels {
            let all = channel.bins + channel.hdrBins
            overallPeak = max(overallPeak, all.max() ?? 0)
            guard all.count > 2 else { continue }
            for i in 1..<(all.count - 1) { interiorPeak = max(interiorPeak, all[i]) }
        }
        return interiorPeak > 0 ? interiorPeak : overallPeak
    }

    /// One channel's peak, through the same shared-ceiling rule (kept for callers that scale a single
    /// channel, such as the geometry tests).
    public static func scalePeak(_ channel: HistogramChannel) -> Int {
        scalePeak([channel])
    }

    /// Points for one channel across **both** segments, in `axis.plot`'s coordinates (y down).
    ///
    /// One path: SDR bins left to right over the code segment, then the tail bins over the
    /// exponential segment, so the curve crosses the boundary without a seam. `totalSamples` is the
    /// measurement's sample count (the same denominator for R, G and B); each bin's height is its
    /// absolute share of it through `HistogramPlot.absoluteHeight` (598).
    public static func points(_ channel: HistogramChannel, binCount: Int,
                              axis: HistogramAxis, totalSamples: Int) -> [CGPoint] {
        guard axis.plot.width > 1, axis.plot.height > 1 else { return [] }
        // The reverse gate: the app never sets this, but the acceptance suite can, to prove the
        // absolute mapping is what makes a stacked bin stop shrinking its neighbours.
        let denominator = HistogramPlot.relativeToPeak ? scalePeak(channel) : totalSamples
        guard denominator > 0 else { return [] }
        let scale = Double(denominator)
        let bottom = axis.plot.maxY
        func y(_ count: Int) -> CGFloat {
            let ratio = Double(count) / scale
            let height = HistogramPlot.relativeToPeak
                ? min(1.0, ratio)
                : HistogramPlot.absoluteHeight(ratio)
            return bottom - CGFloat(height) * axis.plot.height
        }

        var points: [CGPoint] = []
        points.reserveCapacity(channel.bins.count + channel.hdrBins.count + 2)
        points.append(CGPoint(x: axis.plot.minX, y: bottom))
        for (i, count) in channel.bins.prefix(max(binCount, 1)).enumerated() {
            points.append(CGPoint(x: axis.x(sdrBin: i, of: binCount), y: y(count)))
        }
        for (i, count) in channel.hdrBins.enumerated() {
            points.append(CGPoint(x: axis.x(hdrBin: i), y: y(count)))
        }
        points.append(CGPoint(x: axis.plot.maxX, y: bottom))
        return points
    }
}
