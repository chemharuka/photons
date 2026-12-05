//
//  NoiseEstimate.swift
//
//  Estimate a sensor's Poisson-Gaussian noise curve from a single raw file.
//
//  The denoiser takes `a` and `b` per CFA plane with `Var = a·x + b` on
//  [0,1]. Those are not cosmetic: they set how hard the network filters. Fed a
//  curve ~2x too high it over-smooths the shadows; fed one that is too low it
//  leaves grain behind.
//
//  Three choices decide whether the numbers are right:
//
//  1. **Measure on diagonal differences inside one CFA plane.** Neighbouring
//     mosaic samples are different colours, so their difference is dominated by
//     the scene's colour, not by noise. Diagonals of a 2×2 cell share a colour,
//     so a difference there is pure noise plus a little scene structure.
//
//  2. **Take the lower envelope of the cloud, not its mean.** Texture only ever
//     *adds* variance, so the honest noise level at a given brightness is a low
//     percentile of the estimates that land in that brightness bin. Fitting a
//     least-squares line through binned means over-estimates badly: on
//     L1030580 it produced σ 2.7× too high in the midtones, which visibly
//     over-smoothed the picture.
//
//  3. **Fit the envelope in log σ, with relative weights, robustly.** The model
//     is multiplicative (`σ = √(a·x + b)`), so an absolute-error fit in
//     variance lets the brightest bins — where the variance is largest — set the
//     line while the dark bins that carry the intercept scatter freely. Measured
//     on four 60 MP frames, ordinary least squares through the binned envelope
//     misses the envelope itself by 4–24 % (and the camera's own `NoiseProfile`
//     by 2–39 %); the same bins fitted in log space with Huber reweighting land
//     within 1.5–13 % of the envelope and 0.7–26 % of the profile. The failure is
//     concentrated on frames with a narrow brightness range (a museum interior
//     whose darkest block mean is 0.015) and on low-ISO frames, where the fit
//     collapses to a nearly flat σ — the wrong *shape*, not just the wrong level.
//
//  The MAD → σ rule is `MAD / 0.6745 / √2`: 0.6745 converts a MAD to a standard
//  deviation for a normal distribution, and √2 undoes the doubling of variance
//  that a difference of two independent samples introduces.
//
//  There is deliberately no fudge factor on the fitted intercept any more. The
//  old `b × 2` existed to make the network filter harder in the shadows; with
//  the fit fixed it was compensating for a biased intercept (on L1040080 the
//  shipped curve read σ(0.05) = 0.00929 against an envelope of 0.00766 and a
//  profile of 0.00643). How hard to filter is `NLMFStrength`'s job, and it has
//  the blend weight to do it with — inflating σ to change the strength changes
//  *where* the network works as well as how much, which is what made the
//  shadow/highlight balance impossible to tune.
//

import Foundation

public struct NoiseModel: Sendable {
    /// `Var = a·x + b`, per plane, in the model's R, G, B, G order.
    public let a: [Double]
    public let b: [Double]
    /// Diagnostics worth printing: how many blocks fed each plane's fit.
    public let blocks: [Int]
    public let seconds: Double

    public func sigma(_ x: Double, plane: Int) -> Double {
        let v = a[plane] * x + b[plane]
        return v > 0 ? v.squareRoot() : 0
    }
}

public enum NoiseEstimateError: Error, CustomStringConvertible {
    case noPlanes
    case tooFewBlocks(plane: Int, blocks: Int)

    public var description: String {
        switch self {
        case .noPlanes: return "the file has no CFA planes to measure"
        case .tooFewBlocks(let p, let n):
            return "plane \(p) only yielded \(n) flat blocks; the fit would be unreliable"
        }
    }
}

/// How much of the network's answer to keep, as a function of how noisy the frame is.
///
/// The same `strength` cannot serve every ISO: 1.0 plastifies fine texture, but a
/// low value leaves a high-ISO frame's grain half-removed, and that grain is what
/// looks like detail. So the default is derived from the measured curve instead of
/// being a constant.
///
/// Anchors come from a scan of 190 Leica SL3 frames, ISO 800–3200, each fitted on
/// its own (`nlmf-lab --measure-only`). Medians of σ at 5 % brightness, green
/// plane: 800 → 0.00355, 1250 → 0.00465, 1600 → 0.00477, 2000 → 0.00569,
/// 2500 → 0.00614, 3200 → 0.00680.
///
/// Those medians predate the change of `NoiseEstimator.fit` from variance-space
/// least squares to a log-σ robust fit (2026-12-02). Re-measured on four 60 MP
/// frames afterwards, σ(0.05) moved +2 %, −1 % and −1 % on clean ISO 3200 frames —
/// the anchors are still the same scale — and −18 % on a museum painting, where
/// the old fit carried a 4× inflated intercept. So the mapping is left as it is;
/// a 190-frame rescan is a separate chore and would move `sigmaHigh` by ≲ 5 %.
public enum NLMFStrength {

    /// Brightness at which σ is compared — the same midtone point the estimator
    /// reports, so the anchors above are directly usable.
    public static let reference = 0.05

    public static let sigmaLow = 0.00369
    public static let sigmaHigh = 0.00721
    /// Range the anchors map to. 0.70 keeps texture on a quiet frame; 0.95 is the
    /// "grain is real, take almost all of the answer" end.
    ///
    /// The ceiling has moved twice. It was 0.90 until the estimator's curve got
    /// stronger (15 % envelope, doubled read floor) and 0.90 started to over-smooth;
    /// it came down to 0.85. On 2026-12-02 the fit itself was fixed — the
    /// intercept no longer carries a 2–4× bias, so the σ the network sees is
    /// smaller in exactly the shadows the ceiling was protecting. Measured on
    /// L1040080 (a Monet, ISO 3200), at strength 1 with the gate off, the network
    /// then keeps 1.4–1.8× more high-frequency energy in the shadows and midtones,
    /// and no blend weight below 1.0 can buy that removal back — so the ceiling
    /// went up to 0.95 to keep the product at least as denoised as it was.
    ///
    /// End-to-end on that frame (host options: crop 4, highlight taper 0.18,
    /// shadow taper 0.50, detail gate 0.35), median HF(out)/HF(in) over 64-px
    /// blocks — lower is stronger denoising:
    ///
    ///     old σ + s 0.85   0.472   (the build before the fit change)
    ///     new σ + s 0.85   0.509   (why this ceiling move is required)
    ///     new σ + s 0.95   0.456   (this one)
    ///     new σ + s 1.00   0.432
    ///
    /// and the 1–3 px band, which is where canvas weave lives, barely moves
    /// between 0.85 and 0.95 (0.523/0.704/0.820/0.747/0.693 → 0.562/0.724/0.824/
    /// 0.738/0.673 by brightness bin) because the coherence gate holds it and the
    /// σ correction gives back what the blend adds. 1.0 is left on the table
    /// deliberately: it is the point where the model's own field is used with no
    /// margin, and on frames where the old fit was already right (σ within 1 %)
    /// it raises the finest band's removal by ~18 % relative to 0.85.
    public static let strengthLow = 0.70
    public static let strengthHigh = 0.95

    /// Linear in log σ between the anchors, clamped outside them.
    ///
    /// Logs because shot noise grows with ISO multiplicatively and the eye judges
    /// grain by ratio, so a fixed σ step should move strength by a fixed amount.
    /// Keying on σ rather than on the ISO tag is deliberate: a bright ISO 3200
    /// frame measures less noise than a dark ISO 800 one, and it should be treated
    /// as the quieter frame it is. The ceiling is 0.95, not 1.0: at 1.0 the
    /// network's own field is used untouched and every artefact it makes is at
    /// full weight.
    public static func strength(forSigma sigma: Double) -> Double {
        guard sigma > 0, sigma.isFinite else { return strengthLow }
        let t = (log(sigma) - log(sigmaLow)) / (log(sigmaHigh) - log(sigmaLow))
        return strengthLow + (strengthHigh - strengthLow) * min(max(t, 0), 1)
    }

    /// `strength` for a resolved `Var = a·x + b`, green plane.
    public static func strength(shot: [Double], read: [Double]) -> Double {
        guard shot.count > 1, read.count > 1 else { return strengthLow }
        let v = shot[1] * reference + read[1]
        return strength(forSigma: v > 0 ? v.squareRoot() : 0)
    }
}

public enum NoiseEstimator {

    /// Block edge in plane pixels. 32 gives 32×32 samples inside one CFA plane,
    /// which is large enough for a stable MAD and small enough that a block
    /// rarely straddles a texture boundary.
    public static let block = 32

    /// Brightness bins across the histogram.
    public static let bins = 40

    /// Percentile taken inside each bin — the lower envelope.
    ///
    /// 15 rather than 10: raising it moves σ up on every frame, which is the
    /// direction that fails safely here. Under-estimated σ makes the network read
    /// noise as texture and no `strength` can recover it; over-estimated σ only
    /// costs a little fine detail. Measured on L1030546 (green plane, σ at 5 %
    /// brightness): 10 % → 0.00555, 15 % → see the commit message. Note that on a
    /// frame where texture fills nearly every block (a painting under museum
    /// light) the envelope is *texture-limited*: the percentile is an upper bound
    /// on the noise, not an unbiased estimate. That is a property of the scene,
    /// not something a different percentile fixes — see the fit's doc comment.
    public static let lowPercentile = 15.0

    /// Huber constant for the robust reweighting, in units of the residual's MAD.
    public static let huber = 1.6

    /// Measure the whole frame.
    ///
    /// Cost on a 60 MP file is ~6 s out of the ~70 s the denoise itself takes,
    /// which is cheap enough that sampling is not needed for speed. Reducing
    /// blocks *does* matter for accuracy, though, and not in the direction you
    /// might expect: the fit needs blocks spread across every brightness level,
    /// because it regresses σ² on the block mean. Dropping blocks on a coarse
    /// regular grid (keeping every 4th row/column) thinned the dark end of the
    /// histogram first and moved `a` by ~4.5 %; keeping every 16th made the fit
    /// collapse to zero. See `checkerboard` for the sampling that does hold up.
    public static func measure(_ mosaic: UnsafePointer<Float>,
                              width: Int, height: Int,
                              layout: PackedLayout,
                              checkerboard: Bool = false) -> NoiseModel {
        let t0 = Date()
        var a = [Double](repeating: 0, count: 4)
        var b = [Double](repeating: 0, count: 4)
        var counts = [Int](repeating: 0, count: 4)

        for p in 0..<4 {
            let (dy, dx) = layout.offsets[p]
            // The plane, gathered once into a contiguous block so the inner loops
            // can stride without recomputing offsets.
            let ph = (height - dy + 1) / 2
            let pw = (width - dx + 1) / 2
            var plane = [Float](repeating: 0, count: ph * pw)
            for y in 0..<ph {
                let src = mosaic + (y * 2 + dy) * width + dx
                let dst = y * pw
                for x in 0..<pw { plane[dst + x] = src[x * 2] }
            }

            let stats = blockStats(plane, width: pw, height: ph,
                                   checkerboard: checkerboard)
            let (aa, bb) = fit(xs: stats)
            a[p] = aa
            b[p] = bb
            counts[p] = stats.count
            plane = []
        }

        return NoiseModel(a: a, b: b, blocks: counts,
                          seconds: Date().timeIntervalSince(t0))
    }

    /// Per-block (mean, sigma) pairs, skipping blocks with no measurable noise.
    ///
    /// `checkerboard` keeps half the blocks, alternating by block index in both
    /// axes. Unlike a coarser stride it thins every brightness level evenly —
    /// each 2×2 group of blocks still donates one — so the σ²-vs-mean
    /// regression keeps its dynamic range. Noise is spatially uncorrelated at
    /// block scale, so a checkerboard subsample is an unbiased sample of the
    /// (block mean, block sigma) cloud rather than a biased slice of it.
    static func blockStats(_ plane: [Float], width: Int, height: Int,
                           checkerboard: Bool = false)
        -> [(Double, Double)] {
        var out: [(Double, Double)] = []
        out.reserveCapacity((width / block) * (height / block))
        var by = 0
        for y0 in stride(from: 0, to: height - block, by: block) {
            var bx = 0
            defer { by += 1 }
            for x0 in stride(from: 0, to: width - block, by: block) {
                defer { bx += 1 }
                if checkerboard && (bx + by) % 2 != 0 { continue }
                var sum = 0.0
                var diffs: [Double] = []
                diffs.reserveCapacity(2 * (block - 1) * (block - 1))
                for y in y0..<(y0 + block) {
                    let row = y * width
                    for x in x0..<(x0 + block) { sum += Double(plane[row + x]) }
                }
                for y in y0..<(y0 + block - 1) {
                    let row = y * width
                    let next = row + width
                    for x in x0..<(x0 + block - 1) {
                        diffs.append(Double(plane[next + x + 1]) - Double(plane[row + x]))
                        diffs.append(Double(plane[next + x]) - Double(plane[row + x + 1]))
                    }
                }
                guard !diffs.isEmpty else { continue }
                diffs.sort()
                let median = percentileOfSorted(diffs, 0.5)
                var dev = [Double](repeating: 0, count: diffs.count)
                for (i, d) in diffs.enumerated() { dev[i] = abs(d - median) }
                dev.sort()
                let mad = percentileOfSorted(dev, 0.5)
                let sigma = mad / 0.6744897501960817 / 2.0.squareRoot()
                let mean = sum / Double(block * block)
                out.append((mean, sigma))
            }
        }
        return out
    }

    /// Fit `σ(x) = √(a·x + b)` to the lower envelope, in log σ with relative
    /// weights and Huber reweighting, with `a, b ≥ 0`.
    ///
    /// Three things this does that ordinary least squares on the binned variance
    /// does not, all of them measurable:
    ///
    ///  1. **Relative error.** The noise model is multiplicative, and what the
    ///     network is conditioned on is σ, not σ². A bin at brightness 0.3 has a
    ///     variance 10× a bin at 0.02, so in absolute terms the bright bins
    ///     dominate and the intercept — set by the dark bins — is free to drift.
    ///     Fitting `log σ` gives every bin the weight its *relative* accuracy
    ///     deserves; multiplying by the block count also stops a thin bin (one
    ///     that survived the ≥ 20-block rule) from speaking as loudly as a fat
    ///     one.
    ///  2. **Robustness.** On a textured frame the envelope still has bins where
    ///     structure leaked through (adjacent bins on L1040080 differ by 30–50 %
    ///     because the scene, not the sensor, changes). A Huber loss on the
    ///     residual, scaled by the residual's own MAD, keeps those from tilting
    ///     the line.
    ///  3. **No intercept fudge.** `b` is reported as fitted. A network fed a
    ///     curve that is 2× too high in the shadows over-smooths there, and no
    ///     blend weight can undo the detail it already took; how hard to filter is
    ///     `NLMFStrength`'s decision, and it acts through the blend.
    ///
    /// Gauss-Newton in `(log a, log b)` on a fixed Huber objective, with
    /// backtracking: the step is only taken if it lowers the loss. The parameters
    /// stay positive by construction, which is what makes `√` safe downstream,
    /// and are bounded to physically possible values — a curve of σ(1) = 0.7 is
    /// not a fit, it is a divergence.
    static func fit(xs pairs: [(Double, Double)]) -> (Double, Double) {
        guard pairs.count >= bins else { return (0, 0) }
        let sorted = pairs.sorted { $0.0 < $1.0 }
        let perBin = max(1, sorted.count / bins)

        var bx: [Double] = []
        var bs: [Double] = []
        var bn: [Double] = []
        for start in stride(from: 0, to: sorted.count, by: perBin) {
            let slice = sorted[start..<min(start + perBin, sorted.count)]
            if slice.count < 20 { continue }
            var sigmas: [Double] = []
            var meanSum = 0.0
            for (m, s) in slice where s > 0 && s.isFinite {
                sigmas.append(s)
                meanSum += m
            }
            if sigmas.count < 10 { continue }
            sigmas.sort()
            bx.append(meanSum / Double(sigmas.count))
            bs.append(percentileOfSorted(sigmas, lowPercentile / 100.0))
            bn.append(Double(sigmas.count))
        }
        guard bx.count >= 3 else { return (0, 0) }

        // Start from the absolute-error least-squares solution: biased, but in the
        // right neighbourhood, and it keeps the iteration from wandering off on
        // frames where the envelope is nearly flat.
        let start = leastSquaresVar(x: bx, v: bs.map { $0 * $0 }, w: bn)
        var a = clamp(start.0, 1e-12, 1e-2)
        var b = clamp(start.1, 1e-14, 1e-3)
        let logS = bs.map { log($0) }

        @inline(__always) func residual(_ a: Double, _ b: Double) -> [Double] {
            (0..<bx.count).map { i in
                logS[i] - 0.5 * log(max(a * bx[i] + b, 1e-300))
            }
        }

        // Fixed robust scale from the starting point, floored at 2 % so a synthetic
        // frame whose residuals are ~0 does not make the objective brittle.
        let r0 = residual(a, b)
        let centre0 = median(r0)
        let scale = max(1.4826 * median(r0.map { abs($0 - centre0) }), 0.02)

        // Huber loss in units of that scale; the weights below are its derivative.
        func loss(_ a: Double, _ b: Double) -> Double {
            var total = 0.0
            for (i, r) in residual(a, b).enumerated() {
                let u = abs(r) / scale
                total += bn[i] * (u <= huber ? 0.5 * u * u
                                             : huber * (u - 0.5 * huber))
            }
            return total
        }

        var bestLoss = loss(a, b)
        for _ in 0..<60 {
            let r = residual(a, b)
            let w: [Double] = (0..<bx.count).map { i in
                let u = abs(r[i]) / scale
                return u <= huber ? bn[i] : bn[i] * huber / u
            }
            // Gauss–Newton step in log space.
            var jaa = 0.0, jab = 0.0, jbb = 0.0, ga = 0.0, gb = 0.0
            for i in 0..<bx.count {
                let v = a * bx[i] + b
                guard v > 0, v.isFinite else { continue }
                let ja = 0.5 * a * bx[i] / v      // ∂(½·log v)/∂(log a)
                let jb = 0.5 * b / v              // ∂(½·log v)/∂(log b)
                jaa += w[i] * ja * ja
                jab += w[i] * ja * jb
                jbb += w[i] * jb * jb
                ga += w[i] * ja * r[i]
                gb += w[i] * jb * r[i]
            }
            let det = jaa * jbb - jab * jab
            guard abs(det) > 1e-18, det.isFinite else { break }
            let da = (jbb * ga - jab * gb) / det
            let db = (jaa * gb - jab * ga) / det
            guard da.isFinite, db.isFinite, abs(da) + abs(db) > 1e-12 else { break }

            var stepped = false
            var t = 1.0
            for _ in 0..<20 {
                let na = clamp(a * exp(t * da), 1e-12, 1e-2)
                let nb = clamp(b * exp(t * db), 1e-14, 1e-3)
                let l = loss(na, nb)
                if l < bestLoss {
                    a = na; b = nb; bestLoss = l; stepped = true
                    break
                }
                t *= 0.5
            }
            if !stepped { break }
        }
        return (a, b)
    }

    @inline(__always)
    static func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
        guard v.isFinite else { return lo }
        return min(max(v, lo), hi)
    }

    /// Ordinary least squares of `v = a·x + b` with per-point weights.
    static func leastSquaresVar(x: [Double], v: [Double], w: [Double])
        -> (Double, Double) {
        let sw = w.reduce(0, +)
        guard sw > 0 else { return (0, 0) }
        var mx = 0.0, mv = 0.0
        for i in 0..<x.count { mx += w[i] * x[i]; mv += w[i] * v[i] }
        mx /= sw
        mv /= sw
        var sxx = 0.0, sxy = 0.0
        for i in 0..<x.count {
            sxx += w[i] * (x[i] - mx) * (x[i] - mx)
            sxy += w[i] * (x[i] - mx) * (v[i] - mv)
        }
        guard sxx > 1e-18 else { return (0, mv) }
        return (sxy / sxx, mv - sxy / sxx * mx)
    }

    /// Median of an unsorted array (sorts a copy; the arrays here are ≤ 40 long).
    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        return percentileOfSorted(values.sorted(), 0.5)
    }

    /// Value at `q` of an already-sorted array (linear interpolation).
    static func percentileOfSorted(_ sorted: [Double], _ q: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let pos = q * Double(sorted.count - 1)
        let lo = Int(pos.rounded(.down))
        let hi = min(lo + 1, sorted.count - 1)
        let t = pos - Double(lo)
        return sorted[lo] * (1 - t) + sorted[hi] * t
    }
}
