import Foundation
import Swift

// Robust 2-D motion models: normalised DLT homographies and deterministic RANSAC
// (translation → similarity → homography, simplest model that explains ≥97% of the best
// inlier count).

enum HDRMotionModel {
    case translation
    case similarity
    case homography

    var minSamples: Int {
        switch self {
        case .translation: return 1
        case .similarity: return 2
        case .homography: return 4
        }
    }
}

struct HDRFit {
    var h: [Double]
    var inliers: [Int]
    var rms: Double
}

func hdrCentroid(_ p: [HDRPoint]) -> HDRPoint {
    let n = Double(max(1, p.count))
    var sx = 0.0, sy = 0.0
    for q in p { sx += q.x; sy += q.y }
    return HDRPoint(x: sx / n, y: sy / n)
}

func hdrNormaliser(_ p: [HDRPoint]) -> [Double] {
    let c = hdrCentroid(p)
    var md = 0.0
    for q in p {
        let dx = q.x - c.x, dy = q.y - c.y
        md += (dx * dx + dy * dy).squareRoot()
    }
    md /= Double(max(1, p.count))
    let s = md > 1e-12 ? 2.0.squareRoot() / md : 1.0
    return [s, -s * c.x, -s * c.y]
}

/// Least-squares fit of `model` to all pairs a[i] → b[i].
func hdrFitModel(_ model: HDRMotionModel, _ a: [HDRPoint], _ b: [HDRPoint]) -> [Double]? {
    let n = min(a.count, b.count)
    if n < model.minSamples { return nil }
    switch model {
    case .translation:
        var dx = 0.0, dy = 0.0
        for i in 0..<n {
            dx += b[i].x - a[i].x
            dy += b[i].y - a[i].y
        }
        dx /= Double(n)
        dy /= Double(n)
        return [1, 0, dx, 0, 1, dy, 0, 0, 1]
    case .similarity:
        let ca = hdrCentroid(Array(a[..<n]))
        let cb = hdrCentroid(Array(b[..<n]))
        var sxx = 0.0, sxy = 0.0, varr = 0.0
        for i in 0..<n {
            let ax = a[i].x - ca.x, ay = a[i].y - ca.y
            let bx = b[i].x - cb.x, by = b[i].y - cb.y
            sxx += ax * bx + ay * by
            sxy += ax * by - ay * bx
            varr += ax * ax + ay * ay
        }
        if varr < 1e-12 { return nil }
        let c = sxx / varr
        let s = sxy / varr
        let tx = cb.x - (c * ca.x - s * ca.y)
        let ty = cb.y - (s * ca.x + c * ca.y)
        return [c, -s, tx, s, c, ty, 0, 0, 1]
    case .homography:
        return hdrDLT(Array(a[..<n]), Array(b[..<n]))
    }
}

/// Normalised direct linear transform (≥ 4 points): smallest singular vector of the DLT normal matrix.
func hdrDLT(_ a: [HDRPoint], _ b: [HDRPoint]) -> [Double]? {
    let n = min(a.count, b.count)
    if n < 4 { return nil }
    let ta = hdrNormaliser(a)
    let tb = hdrNormaliser(b)
    var ata = [Double](repeating: 0, count: 81)
    for i in 0..<n {
        let x = a[i].x * ta[0] + ta[1]
        let y = a[i].y * ta[0] + ta[2]
        let u = b[i].x * tb[0] + tb[1]
        let v = b[i].y * tb[0] + tb[2]
        let rows: [[Double]] = [
            [-x, -y, -1, 0, 0, 0, u * x, u * y, u],
            [0, 0, 0, -x, -y, -1, v * x, v * y, v]
        ]
        for r in rows {
            for p in 0..<9 where r[p] != 0 {
                let rp = r[p]
                for q in 0..<9 {
                    ata[p * 9 + q] += rp * r[q]
                }
            }
        }
    }
    let (_, vecs) = hdrSymEigen(ata, 9)
    let hv = vecs[0]
    let hn = hv
    let taM = [ta[0], 0, ta[1], 0, ta[0], ta[2], 0, 0, 1]
    let tbInv = [1 / tb[0], 0, -tb[1] / tb[0], 0, 1 / tb[0], -tb[2] / tb[0], 0, 0, 1]
    var h = hdrMul3(hdrMul3(tbInv, hn), taM)
    let s = h[8]
    if abs(s) < 1e-14 || !h.allSatisfy({ $0.isFinite }) { return nil }
    for i in 0..<9 { h[i] /= s }
    return h
}

/// 4-point homography by solving the 8×8 linear system (h33 = 1) on Hartley-normalised points.
func hdrFromQuads(_ src: [HDRPoint], _ dst: [HDRPoint]) -> [Double]? {
    if src.count < 4 || dst.count < 4 { return nil }
    let ta = hdrNormaliser(src)
    let tb = hdrNormaliser(dst)
    var mat = [Double](repeating: 0, count: 64)
    var rhs = [Double](repeating: 0, count: 8)
    for i in 0..<4 {
        let x = src[i].x * ta[0] + ta[1]
        let y = src[i].y * ta[0] + ta[2]
        let u = dst[i].x * tb[0] + tb[1]
        let v = dst[i].y * tb[0] + tb[2]
        let r0 = 2 * i, r1 = 2 * i + 1
        let row0: [Double] = [x, y, 1, 0, 0, 0, -u * x, -u * y]
        let row1: [Double] = [0, 0, 0, x, y, 1, -v * x, -v * y]
        for k in 0..<8 {
            mat[r0 * 8 + k] = row0[k]
            mat[r1 * 8 + k] = row1[k]
        }
        rhs[r0] = u
        rhs[r1] = v
    }
    guard let sol = hdrSolve(mat, rhs, 8) else { return nil }
    let hn = [sol[0], sol[1], sol[2], sol[3], sol[4], sol[5], sol[6], sol[7], 1.0]
    let taM = [ta[0], 0, ta[1], 0, ta[0], ta[2], 0, 0, 1]
    let tbInv = [1 / tb[0], 0, -tb[1] / tb[0], 0, 1 / tb[0], -tb[2] / tb[0], 0, 0, 1]
    var h = hdrMul3(hdrMul3(tbInv, hn), taM)
    let s = h[8]
    if abs(s) < 1e-14 || !h.allSatisfy({ $0.isFinite }) { return nil }
    for i in 0..<9 { h[i] /= s }
    return h
}

/// Three (nearly) collinear points among four.
func hdrDegenerate(_ p: [HDRPoint]) -> Bool {
    let combos = [(0, 1, 2), (0, 1, 3), (0, 2, 3), (1, 2, 3)]
    for (i, j, k) in combos {
        let area = abs((p[j].x - p[i].x) * (p[k].y - p[i].y) - (p[j].y - p[i].y) * (p[k].x - p[i].x))
        let d1 = ((p[i].x - p[j].x) * (p[i].x - p[j].x) + (p[i].y - p[j].y) * (p[i].y - p[j].y)).squareRoot()
        let d2 = ((p[i].x - p[k].x) * (p[i].x - p[k].x) + (p[i].y - p[k].y) * (p[i].y - p[k].y)).squareRoot()
        let scale = max(max(d1, d2), 1e-9)
        if area < 1e-3 * scale * scale { return true }
    }
    return false
}

/// RANSAC fit of `model` mapping a → b with inlier threshold `thresh` px.
func hdrRansac(_ model: HDRMotionModel, _ a: [HDRPoint], _ b: [HDRPoint],
               thresh: Double, minInliers: Int, seed: UInt64) -> HDRFit? {
    let n = min(a.count, b.count)
    let k = model.minSamples
    if n < max(k, minInliers) { return nil }
    let t2 = thresh * thresh
    var rng = HDRRng(seed: seed ^ 0x9E37_79B9_7F4A_7C15)
    var best: [Int] = []
    var bestH: [Double]? = nil
    var iters = 2000
    var it = 0
    var sa = [HDRPoint](repeating: HDRPoint(x: 0, y: 0), count: k)
    var sb = [HDRPoint](repeating: HDRPoint(x: 0, y: 0), count: k)
    while it < iters {
        it += 1
        var idx = [Int](repeating: -1, count: k)
        var ok = true
        for s in 0..<k {
            var tries = 0
            var chosen = 0
            while true {
                chosen = rng.below(n)
                var dup = false
                for j in 0..<s where idx[j] == chosen { dup = true; break }
                if !dup { break }
                tries += 1
                if tries > 20 { ok = false; break }
            }
            if !ok { break }
            idx[s] = chosen
            sa[s] = a[chosen]
            sb[s] = b[chosen]
        }
        if !ok { continue }
        let h: [Double]?
        switch model {
        case .homography:
            if hdrDegenerate(sa) || hdrDegenerate(sb) { continue }
            h = hdrFromQuads(sa, sb)
        default:
            h = hdrFitModel(model, sa, sb)
        }
        guard let hh = h else { continue }
        var inl: [Int] = []
        for i in 0..<n {
            if hdrTransferError2(hh, a[i], b[i]) < t2 { inl.append(i) }
        }
        if inl.count > best.count {
            best = inl
            bestH = hh
            let w = Double(best.count) / Double(n)
            let pFail = 1.0 - pow(w, Double(k))
            if pFail <= 1e-12 {
                iters = it
            } else {
                let need = (log(1e-3) / log(pFail)).rounded(.up)
                if need.isFinite {
                    iters = min(iters, max(min(Int(need), 2000), 16))
                }
            }
        }
    }
    guard best.count >= max(minInliers, k), var hFinal = bestH else { return nil }
    // Keep `h` and `inliers` paired: only adopt a refit when it explains at least as many
    // points with a different set; otherwise keep the previous model paired with `best`.
    for _ in 0..<3 {
        let ia = best.map { a[$0] }
        let ib = best.map { b[$0] }
        guard let hh = hdrFitModel(model, ia, ib) else { break }
        var inl: [Int] = []
        for i in 0..<n {
            if hdrTransferError2(hh, a[i], b[i]) < t2 { inl.append(i) }
        }
        if inl.count >= best.count && inl != best {
            best = inl
            hFinal = hh
        } else {
            break
        }
    }
    if best.count < max(minInliers, k) { return nil }
    var sum = 0.0
    for i in best { sum += hdrTransferError2(hFinal, a[i], b[i]) }
    let rms = (sum / Double(best.count)).squareRoot()
    return HDRFit(h: hFinal, inliers: best, rms: rms)
}

/// Whether `h` is a plausible handheld motion for a w×h frame.
func hdrPlausible(_ h: [Double], _ w: Double, _ ht: Double, maxFrac: Double) -> Bool {
    let diag = (w * w + ht * ht).squareRoot()
    let corners = [
        HDRPoint(x: 0, y: 0), HDRPoint(x: w, y: 0),
        HDRPoint(x: w, y: ht), HDRPoint(x: 0, y: ht)
    ]
    var moved: [HDRPoint] = []
    for c in corners {
        let q = hdrApplyH(h, c.x, c.y)
        if !q.x.isFinite || !q.y.isFinite { return false }
        let dx = q.x - c.x, dy = q.y - c.y
        if (dx * dx + dy * dy).squareRoot() > maxFrac * diag { return false }
        moved.append(HDRPoint(x: q.x, y: q.y))
    }
    var area = 0.0
    for i in 0..<4 {
        let a = moved[i]
        let b = moved[(i + 1) % 4]
        area += a.x * b.y - b.x * a.y
    }
    area = abs(area) / 2.0
    let r = area / (w * ht)
    return r >= 0.8 && r <= 1.25
}

/// Conjugate a work-resolution homography to full resolution: S⁻¹ · H · S,
/// where S = diag(sx, sy, 1) is the anisotropic full → work scale.
func hdrScaleHomography(_ h: [Double], sx: Double, sy: Double) -> [Double] {
    let rx = sy / sx
    let ry = sx / sy
    return [h[0], h[1] * rx, h[2] / sx,
            h[3] * ry, h[4], h[5] / sy,
            h[6] * sx, h[7] * sy, h[8]]
}

struct HDRModelSpec {
    var model: HDRMotionModel
    var name: String
    var minInliers: Int
}

/// Simplest plausible model whose inliers are at least 97% of the best fit's.
func hdrChooseModel(_ models: [HDRModelSpec], _ a: [HDRPoint], _ b: [HDRPoint],
                    thresh: Double, share: Double, w: Double, h: Double,
                    seed: UInt64) -> (String, HDRFit)? {
    var fits: [(String, HDRFit)] = []
    for spec in models {
        let need = max(Int((Double(a.count) * share).rounded(.up)), spec.minInliers)
        if let f = hdrRansac(spec.model, a, b, thresh: thresh, minInliers: need, seed: seed),
           hdrPlausible(f.h, w, h, maxFrac: 0.12) {
            fits.append((spec.name, f))
        }
    }
    guard let most = fits.map({ $0.1.inliers.count }).max() else { return nil }
    for (name, f) in fits where Double(f.inliers.count) >= Double(most) * 0.97 {
        return (name, f)
    }
    return nil
}

struct HDRAlignResult {
    var model: String
    var h: [Double]
    var inliers: Int
    var rmsPixels: Double
    var matchCount: Int
}

/// Align a frame to the reference from detected features at work resolution.
func hdrAlignPair(refFeat: HDRFeatures, feat: HDRFeatures, sx: Double, sy: Double,
                  fullW: Int, fullH: Int, seed: UInt64) -> HDRAlignResult {
    let matches = hdrMatchFeatures(refFeat, feat, ratio: 0.8)
    let matchCount = matches.count
    let a = matches.map { HDRPoint(x: Double(refFeat.points[$0.0].x), y: Double(refFeat.points[$0.0].y)) }
    let b = matches.map { HDRPoint(x: Double(feat.points[$0.1].x), y: Double(feat.points[$0.1].y)) }
    let ww = Double(fullW) * sx
    let wh = Double(fullH) * sy
    let models = [
        HDRModelSpec(model: .translation, name: "translation", minInliers: 5),
        HDRModelSpec(model: .similarity, name: "similarity", minInliers: 8),
        HDRModelSpec(model: .homography, name: "homography", minInliers: 16)
    ]
    guard let (name, f) = hdrChooseModel(models, a, b, thresh: 1.5, share: 0.0,
                                         w: ww, h: wh, seed: seed) else {
        return HDRAlignResult(model: "identity", h: HDRMergeAlignment.identityMatrix,
                              inliers: 0, rmsPixels: 0, matchCount: matchCount)
    }
    var sum = 0.0
    for idx in f.inliers {
        let p = hdrApplyH(f.h, a[idx].x, a[idx].y)
        let ex = (p.x - b[idx].x) / sx
        let ey = (p.y - b[idx].y) / sy
        sum += ex * ex + ey * ey
    }
    let rmsPixels = f.inliers.isEmpty ? 0 : (sum / Double(f.inliers.count)).squareRoot()
    return HDRAlignResult(model: name, h: hdrScaleHomography(f.h, sx: sx, sy: sy),
                          inliers: f.inliers.count, rmsPixels: rmsPixels,
                          matchCount: matchCount)
}
