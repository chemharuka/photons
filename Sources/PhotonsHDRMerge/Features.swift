import Foundation
import Swift

// MOPS-style features (Brown, Szeliski, Winder, CVPR 2005):
// Harris corners on a Gaussian pyramid, ANMS selection, gradient orientation,
// 8×8 rotated normalized descriptor, brute-force L2 nearest neighbour with ratio test.

let hdrDescLen = 64

struct HDRKeypoint {
    var x: Float
    var y: Float
    var level: UInt8
    var angle: Float
    var strength: Float
}

struct HDRFeatures {
    var points: [HDRKeypoint] = []
    /// Flat: count == points.count * hdrDescLen.
    var desc: [Float] = []
    var count: Int { points.count }
    var isEmpty: Bool { points.isEmpty }
}

/// Exposure-normalised, gamma-encoded grey work image and the scales from full resolution.
/// Returns (workImage, sx = workWidth / fullWidth, sy = workHeight / fullHeight).
func hdrWorkImage(_ img: RGBImage, gain: Float, maxEdge: Int) -> (plane: Plane, sx: Double, sy: Double) {
    let small: RGBImage
    if max(img.w, img.h) > maxEdge {
        small = hdrFitBoxRGB(img, maxEdge: maxEdge)
    } else {
        small = img
    }
    let sx = Double(small.w) / Double(max(1, img.w))
    let sy = Double(small.h) / Double(max(1, img.h))
    let n = small.w * small.h
    var out = [Float](repeating: 0, count: n)
    for p in 0..<n {
        let y = hdrLuma(small.r[p], small.g[p], small.b[p]) * gain
        let c = min(max(y, 0.0), 1.0)
        out[p] = powf(c, 1.0 / 2.2)
    }
    return (Plane(w: small.w, h: small.h, data: out), sx, sy)
}

func hdrGradients(_ p: Plane) -> (Plane, Plane) {
    let w = p.w, h = p.h
    var gx = [Float](repeating: 0, count: w * h)
    var gy = [Float](repeating: 0, count: w * h)
    for y in 0..<h {
        let row = y * w
        let up = max(0, y - 1) * w
        let dn = min(h - 1, y + 1) * w
        for x in 0..<w {
            let xp = min(w - 1, x + 1)
            let xm = max(0, x - 1)
            gx[row + x] = (p.data[row + xp] - p.data[row + xm]) * 0.5
            gy[row + x] = (p.data[dn + x] - p.data[up + x]) * 0.5
        }
    }
    return (Plane(w: w, h: h, data: gx), Plane(w: w, h: h, data: gy))
}

struct HDRHarrisCandidate {
    var x: Float
    var y: Float
    var strength: Float
}

func hdrHarris(_ lvl: Plane) -> [HDRHarrisCandidate] {
    let w = lvl.w, h = lvl.h
    if w < 24 || h < 24 { return [] }
    let s = hdrGaussianBlur(lvl, sigma: 1.0)
    let (gx, gy) = hdrGradients(s)
    let n = w * h
    var xxIn = [Float](repeating: 0, count: n)
    var yyIn = [Float](repeating: 0, count: n)
    var xyIn = [Float](repeating: 0, count: n)
    for i in 0..<n {
        xxIn[i] = gx.data[i] * gx.data[i]
        yyIn[i] = gy.data[i] * gy.data[i]
        xyIn[i] = gx.data[i] * gy.data[i]
    }
    let xx = hdrGaussianBlur(Plane(w: w, h: h, data: xxIn), sigma: 1.5)
    let yy = hdrGaussianBlur(Plane(w: w, h: h, data: yyIn), sigma: 1.5)
    let xy = hdrGaussianBlur(Plane(w: w, h: h, data: xyIn), sigma: 1.5)
    var resp = [Float](repeating: 0, count: n)
    for i in 0..<n {
        let a = xx.data[i]
        let b = yy.data[i]
        let c = xy.data[i]
        let tr = a + b
        resp[i] = tr > 1e-12 ? (a * b - c * c) / tr : 0.0
    }
    // threshold relative to the level's strongest response
    var sample: [Float] = []
    var i = 0
    while i < n {
        sample.append(resp[i])
        i += 7
    }
    sample.sort(by: >)
    let top = sample.isEmpty ? 0 : sample[sample.count / 200]
    let thr = max(top * 0.01, 1e-7)
    let border = 22
    var out: [HDRHarrisCandidate] = []
    if h <= 2 * border || w <= 2 * border { return [] }
    for y in border..<(h - border) {
        let row = y * w
        for x in border..<(w - border) {
            let v = resp[row + x]
            if v <= thr { continue }
            var isMax = true
            var dy = -1
            while dy <= 1 && isMax {
                var dx = -1
                while dx <= 1 {
                    if dx != 0 || dy != 0 {
                        let o = resp[(y + dy) * w + (x + dx)]
                        if o > v || (o == v && (dy < 0 || (dy == 0 && dx < 0))) {
                            isMax = false
                            break
                        }
                    }
                    dx += 1
                }
                dy += 1
            }
            if !isMax { continue }
            func sub(_ a: Float, _ b: Float, _ c: Float) -> Float {
                let d = a - 2.0 * b + c
                if abs(d) > 1e-12 {
                    return min(max(0.5 * (a - c) / d, -0.5), 0.5)
                }
                return 0
            }
            let ox = sub(resp[row + x - 1], v, resp[row + x + 1])
            let oy = sub(resp[(y - 1) * w + x], v, resp[(y + 1) * w + x])
            out.append(HDRHarrisCandidate(x: Float(x) + 0.5 + ox, y: Float(y) + 0.5 + oy, strength: v))
        }
    }
    return out
}

/// 8×8 samples (spacing 5, 40×40 window) rotated by orientation, zero-mean unit-variance.
func hdrDescriptor(_ img: Plane, _ x: Float, _ y: Float, _ angle: Float) -> [Float]? {
    let s = sin(angle)
    let c = cos(angle)
    let w = Float(img.w)
    let h = Float(img.h)
    var d = [Float](repeating: 0, count: 64)
    for j in 0..<8 {
        for i in 0..<8 {
            let u = (Float(i) - 3.5) * 5.0
            let v = (Float(j) - 3.5) * 5.0
            let sx = x + c * u - s * v
            let sy = y + s * u + c * v
            if sx < 0.5 || sy < 0.5 || sx > w - 0.5 || sy > h - 0.5 { return nil }
            d[j * 8 + i] = hdrBilinearClamped(img.data, img.w, img.h, sx, sy)
        }
    }
    var sum: Float = 0
    for v in d { sum += v }
    let mean = sum / 64.0
    var varSum: Float = 0
    for v in d {
        let q = v - mean
        varSum += q * q
    }
    let variance = varSum / 64.0
    if variance < 1e-10 { return nil }
    let inv = 1.0 / variance.squareRoot()
    for i in 0..<64 { d[i] = (d[i] - mean) * inv }
    return d
}

// MARK: - ANMS

private struct HDRCandSorted {
    var points: [HDRKeypoint]
    var descs: [Float] // flat count*64
}

private struct HDRAnmsGrid {
    let minx: Double
    let miny: Double
    let cell: Double
    let gw: Int
    let gh: Int
    var cells: [[Int]]

    init(points: [HDRKeypoint]) {
        var minx = Double.infinity
        var miny = Double.infinity
        var maxx = -Double.infinity
        var maxy = -Double.infinity
        for p in points where p.x.isFinite && p.y.isFinite {
            let x = Double(p.x), y = Double(p.y)
            if x < minx { minx = x }
            if x > maxx { maxx = x }
            if y < miny { miny = y }
            if y > maxy { maxy = y }
        }
        if minx > maxx { minx = 0; miny = 0; maxx = 0; maxy = 0 }
        let w = maxx - minx
        let h = maxy - miny
        let n = Double(max(1, points.count))
        var cell = max(1.0, (w * h / n * 2.0).squareRoot())
        while ((w / cell).rounded(.down) + 1.0) * ((h / cell).rounded(.down) + 1.0) > 4.0 * n {
            cell *= 1.5
        }
        let gw = Int(w / cell) + 1
        let gh = Int(h / cell) + 1
        self.minx = minx
        self.miny = miny
        self.cell = cell
        self.gw = gw
        self.gh = gh
        self.cells = [[Int]](repeating: [], count: max(1, gw * gh))
        // fill cells in ascending point index order (deterministic)
        for (i, p) in points.enumerated() {
            if p.x.isFinite && p.y.isFinite {
                let cx = min(max(Int((Double(p.x) - minx) / cell), 0), gw - 1)
                let cy = min(max(Int((Double(p.y) - miny) / cell), 0), gh - 1)
                self.cells[cy * gw + cx].append(i)
            }
        }
    }

    func nearestStronger(_ pts: [HDRKeypoint], _ i: Int, _ p: HDRKeypoint) -> Float {
        var best = Float.infinity
        if !(p.x.isFinite && p.y.isFinite) { return best }
        let cx = min(max(Int((Double(p.x) - minx) / cell), 0), gw - 1)
        let cy = min(max(Int((Double(p.y) - miny) / cell), 0), gh - 1)
        let rmax = max(max(cx, gw - 1 - cx), max(cy, gh - 1 - cy))
        func scan(_ x: Int, _ y: Int, _ best: inout Float) {
            if x < 0 || y < 0 || x >= gw || y >= gh { return }
            let list = cells[y * gw + x]
            for j in list {
                if j >= i { break }
                let q = pts[j]
                if q.strength * 0.9 > p.strength {
                    let dx = Double(q.x) - Double(p.x)
                    let dy = Double(q.y) - Double(p.y)
                    let d = Float(dx * dx + dy * dy)
                    if d < best { best = d }
                }
            }
        }
        for r in 0...rmax {
            if r == 0 {
                scan(cx, cy, &best)
            } else {
                let xa = max(0, cx - r), xb = min(gw - 1, cx + r)
                let ya = max(0, cy - r + 1), yb = min(gh - 1, cy + r - 1)
                if cy - r >= 0 {
                    for x in xa...xb { scan(x, cy - r, &best) }
                }
                if cy + r < gh {
                    for x in xa...xb { scan(x, cy + r, &best) }
                }
                if cx - r >= 0 {
                    if ya <= yb {
                        for y in ya...yb { scan(cx - r, y, &best) }
                    }
                }
                if cx + r < gw {
                    if ya <= yb {
                        for y in ya...yb { scan(cx + r, y, &best) }
                    }
                }
            }
            let m = max(0.0, Double(r) * cell - 1.0)
            if Double(best) <= m * m { break }
        }
        return best
    }
}

private func hdrAnms(_ pts: [HDRKeypoint], max maxCount: Int) -> [Int] {
    if pts.count <= maxCount { return Array(0..<pts.count) }
    var pmax = [Float](repeating: -.infinity, count: pts.count)
    var run = Float(-Float.infinity)
    for i in 0..<pts.count {
        pmax[i] = run
        if pts[i].strength > run { run = pts[i].strength }
    }
    let grid = HDRAnmsGrid(points: pts)
    var radii = [Float](repeating: .infinity, count: pts.count)
    for i in 0..<pts.count {
        if pmax[i] * 0.9 > pts[i].strength {
            radii[i] = grid.nearestStronger(pts, i, pts[i])
        }
    }
    var idx = Array(0..<pts.count)
    idx.sort { a, b in
        let ra = radii[a], rb = radii[b]
        if ra != rb { return ra > rb }
        return a < b
    }
    if idx.count > maxCount { idx.removeSubrange(maxCount...) }
    return idx
}

/// Detect up to `max` features in a grey perceptual work image.
func hdrDetectFeatures(_ img: Plane, max maxCount: Int) -> HDRFeatures {
    var levels: [Plane] = [img]
    while levels.count < 4 {
        let l = levels[levels.count - 1]
        if min(l.w, l.h) < 96 { break }
        let half = hdrHalfPlane(l)
        if half.w == 0 || half.h == 0 { break }
        levels.append(half)
    }
    var allPts: [HDRKeypoint] = []
    var allDesc: [Float] = []
    for (li, lvl) in levels.enumerated() {
        let cands = hdrHarris(lvl)
        if cands.isEmpty { continue }
        let orientImg = hdrGaussianBlur(lvl, sigma: 4.5)
        let descImg = hdrGaussianBlur(lvl, sigma: 2.5)
        let (gx, gy) = hdrGradients(orientImg)
        let scale = Float(1 << li)
        let gw = gx.w, gh = gx.h
        for cand in cands {
            let xi = min(max(Int(cand.x), 0), gw - 1)
            let yi = min(max(Int(cand.y), 0), gh - 1)
            let dx = gx.data[yi * gw + xi]
            let dy = gy.data[yi * gw + xi]
            let angle = atan2f(dy, dx)
            guard let d = hdrDescriptor(descImg, cand.x, cand.y, angle) else { continue }
            allPts.append(HDRKeypoint(x: cand.x * scale, y: cand.y * scale,
                                      level: UInt8(li), angle: angle, strength: cand.strength))
            allDesc.append(contentsOf: d)
        }
    }
    // sort by strength descending; deterministic tie by original index
    var order = Array(0..<allPts.count)
    order.sort { a, b in
        let sa = allPts[a].strength, sb = allPts[b].strength
        if sa != sb { return sa > sb }
        return a < b
    }
    let cap = max(maxCount * 8, 64)
    if order.count > cap { order.removeSubrange(cap...) }
    let sortedPts = order.map { allPts[$0] }
    var sortedDesc = [Float](repeating: 0, count: order.count * hdrDescLen)
    for (newIdx, oldIdx) in order.enumerated() {
        let srcBase = oldIdx * hdrDescLen
        let dstBase = newIdx * hdrDescLen
        for k in 0..<hdrDescLen { sortedDesc[dstBase + k] = allDesc[srcBase + k] }
    }
    let keep = hdrAnms(sortedPts, max: maxCount)
    var pts: [HDRKeypoint] = []
    var desc: [Float] = []
    pts.reserveCapacity(keep.count)
    desc.reserveCapacity(keep.count * hdrDescLen)
    for i in keep {
        pts.append(sortedPts[i])
        let base = i * hdrDescLen
        desc.append(contentsOf: sortedDesc[base..<(base + hdrDescLen)])
    }
    return HDRFeatures(points: pts, desc: desc)
}

/// Putative matches (index in a, index in b): L2 nearest neighbour, Lowe ratio, mutual consistency.
func hdrMatchFeatures(_ a: HDRFeatures, _ b: HDRFeatures, ratio: Float) -> [(Int, Int)] {
    let na = a.count, nb = b.count
    if na == 0 || nb == 0 { return [] }
    let r2 = ratio * ratio
    var rowsBest = [(j: Int, d1: Float, d2: Float)](repeating: (-1, .infinity, .infinity), count: na)
    var colBest = [(d: Float, i: Int)](repeating: (.infinity, -1), count: nb)
    func dist2(_ da: [Float], _ db: [Float], _ ai: Int, _ bj: Int) -> Float {
        var s: Float = 0
        let abase = ai * hdrDescLen
        let bbase = bj * hdrDescLen
        var k = 0
        while k < hdrDescLen {
            let t = da[abase + k] - db[bbase + k]
            s += t * t
            k += 1
        }
        return s
    }
    for i in 0..<na {
        var bi = -1
        var d1 = Float.infinity
        var d2 = Float.infinity
        for j in 0..<nb {
            let d = dist2(a.desc, b.desc, i, j)
            if d < d1 {
                d2 = d1
                d1 = d
                bi = j
            } else if d < d2 {
                d2 = d
            }
            if d < colBest[j].d {
                colBest[j] = (d, i)
            }
        }
        rowsBest[i] = (bi, d1, d2)
    }
    var out: [(Int, Int)] = []
    for i in 0..<na {
        let row = rowsBest[i]
        if row.j >= 0 && row.d1 < r2 * row.d2 && colBest[row.j].i == i {
            out.append((i, row.j))
        }
    }
    return out
}
