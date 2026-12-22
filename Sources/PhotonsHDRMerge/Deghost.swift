import Foundation
import Swift

// Deghost consistency test on a ≤ deghostEdge box-downsampled version of the aligned frames.
// Thresholds (log-ratio, radius at 1024 px): low (1.0, 2), medium (0.6, 3), high (0.35, 5).

struct HDRDeghostParams {
    let threshold: Float
    let radius: Int

    static func of(_ level: HDRMergeDeghost) -> HDRDeghostParams? {
        switch level {
        case .none: return nil
        case .low: return HDRDeghostParams(threshold: 1.0, radius: 2)
        case .medium: return HDRDeghostParams(threshold: 0.6, radius: 3)
        case .high: return HDRDeghostParams(threshold: 0.35, radius: 5)
        }
    }
}

struct HDRShrunkFrame {
    var rgb: RGBImage
    var validFraction: [Float]
}

func hdrShrink(_ img: RGBImage, _ valid: [Bool], fac: Int) -> HDRShrunkFrame {
    let sw = (img.w + fac - 1) / fac
    let sh = (img.h + fac - 1) / fac
    var out = RGBImage(w: sw, h: sh)
    var vf = [Float](repeating: 0, count: sw * sh)
    for y in 0..<sh {
        let sy0 = y * fac
        let sy1 = min((y + 1) * fac, img.h)
        for x in 0..<sw {
            let sx0 = x * fac
            let sx1 = min((x + 1) * fac, img.w)
            var sr = 0.0, sg = 0.0, sb = 0.0
            var nv = 0, nt = 0
            for sy in sy0..<sy1 {
                let row = sy * img.w
                for sx in sx0..<sx1 {
                    nt += 1
                    let p = row + sx
                    if valid[p] {
                        sr += Double(img.r[p])
                        sg += Double(img.g[p])
                        sb += Double(img.b[p])
                        nv += 1
                    }
                }
            }
            let o = y * sw + x
            if nv > 0 {
                let inv = 1.0 / Double(nv)
                out.r[o] = Float(sr * inv)
                out.g[o] = Float(sg * inv)
                out.b[o] = Float(sb * inv)
            }
            vf[o] = Float(nv) / Float(max(1, nt))
        }
    }
    return HDRShrunkFrame(rgb: out, validFraction: vf)
}

/// Square max filter, separable.
func hdrMaxFilter(_ plane: Plane, radius: Int) -> Plane {
    let w = plane.w, h = plane.h
    if radius <= 0 { return plane }
    var tmp = [Float](repeating: 0, count: w * h)
    var out = [Float](repeating: 0, count: w * h)
    let src = plane.data
    for y in 0..<h {
        let row = y * w
        for x in 0..<w {
            let xa = max(0, x - radius)
            let xb = min(w - 1, x + radius)
            var v = src[row + xa]
            var xx = xa + 1
            while xx <= xb {
                let q = src[row + xx]
                if q > v { v = q }
                xx += 1
            }
            tmp[row + x] = v
        }
    }
    for y in 0..<h {
        let ya = max(0, y - radius)
        let yb = min(h - 1, y + radius)
        let row = y * w
        for x in 0..<w {
            var v = tmp[ya * w + x]
            var yy = ya + 1
            while yy <= yb {
                let q = tmp[yy * w + x]
                if q > v { v = q }
                yy += 1
            }
            out[row + x] = v
        }
    }
    return Plane(w: w, h: h, data: out)
}

/// Per-frame ghost masks (0..1) at 1/fac scale.
/// At pixels where >= 3 frames are good, the prediction is the per-channel median
/// radiance of the good frames and every frame (including the reference) is
/// compared against it, so motion in the reference frame is flagged too.
/// At pixels with < 3 good frames (and for n == 2), the legacy reference-priority
/// prediction is kept and the reference map stays identically zero.
func hdrDeghostMaps(frames: [RGBImage], valid: [[Bool]], k: [Float],
                    reference: Int, clip: Float, params: HDRDeghostParams,
                    deghostEdge: Int) -> (maps: [Plane], fac: Int) {
    let n = frames.count
    let w = frames[0].w, h = frames[0].h
    let edge = max(1, deghostEdge)
    let fac = max(1, Int((Double(max(w, h)) / Double(edge)).rounded(.up)))
    let sw = (w + fac - 1) / fac
    let sh = (h + fac - 1) / fac
    let longSmall = max(sw, sh)
    let r = max(0, Int((Double(params.radius) * max(1.0, Double(longSmall) / 1024.0)).rounded()))

    var small: [HDRShrunkFrame] = []
    small.reserveCapacity(n)
    for i in 0..<n {
        small.append(hdrShrink(frames[i], valid[i], fac: fac))
    }
    let sws = small[0].rgb.w, shs = small[0].rgb.h
    let count = sws * shs
    let darkFloor: Float = 0.01

    func good(_ i: Int, _ p: Int) -> Bool {
        let f = frames[i]
        let m = hdrMaxc(small[i].rgb.r[p], small[i].rgb.g[p], small[i].rgb.b[p])
        let lower = (i == reference ? 0.001 : darkFloor) * clip
        return small[i].validFraction[p] > 0.99 && m < 0.8 * clip && m > lower
    }

    // Per-pixel prediction: cross-frame median consensus when >= 3 frames are good,
    // otherwise the legacy reference-priority prediction. Scratch arrays are reused
    // (no per-pixel allocation); insertion sort is deterministic for small n.
    var predR = [Float](repeating: 0, count: count)
    var predG = [Float](repeating: 0, count: count)
    var predB = [Float](repeating: 0, count: count)
    var consensus = [UInt8](repeating: 0, count: count)
    var medR = [Float](repeating: 0, count: max(1, n))
    var medG = [Float](repeating: 0, count: max(1, n))
    var medB = [Float](repeating: 0, count: max(1, n))
    @inline(__always)
    func rad(_ i: Int, _ p: Int) -> (Float, Float, Float) {
        let inv = 1.0 / k[i]
        return (small[i].rgb.r[p] * inv, small[i].rgb.g[p] * inv, small[i].rgb.b[p] * inv)
    }
    for p in 0..<count {
        var ng = 0
        for i in 0..<n where good(i, p) {
            let c = rad(i, p)
            medR[ng] = c.0; medG[ng] = c.1; medB[ng] = c.2
            ng += 1
        }
        if ng >= 3 {
            for a in 1..<ng {
                let v = medR[a]
                var b = a - 1
                while b >= 0 && medR[b] > v {
                    medR[b + 1] = medR[b]
                    b -= 1
                }
                medR[b + 1] = v
            }
            for a in 1..<ng {
                let v = medG[a]
                var b = a - 1
                while b >= 0 && medG[b] > v {
                    medG[b + 1] = medG[b]
                    b -= 1
                }
                medG[b + 1] = v
            }
            for a in 1..<ng {
                let v = medB[a]
                var b = a - 1
                while b >= 0 && medB[b] > v {
                    medB[b + 1] = medB[b]
                    b -= 1
                }
                medB[b + 1] = v
            }
            let mid = ng / 2
            predR[p] = medR[mid]
            predG[p] = medG[mid]
            predB[p] = medB[mid]
            consensus[p] = 1
            continue
        }
        // |G| < 3 (including n == 2): legacy reference-priority prediction.
        if good(reference, p) {
            let c = rad(reference, p)
            predR[p] = c.0; predG[p] = c.1; predB[p] = c.2
            continue
        }
        let refMax = hdrMaxc(small[reference].rgb.r[p], small[reference].rgb.g[p], small[reference].rgb.b[p])
        let bright = refMax >= 0.8 * clip
        if bright {
            var chosen = 0
            var found = false
            if reference > 0 {
                for q in stride(from: reference - 1, through: 0, by: -1) {
                    if good(q, p) { chosen = q; found = true; break }
                }
            }
            if !found { chosen = 0 }
            let c = rad(chosen, p)
            predR[p] = c.0; predG[p] = c.1; predB[p] = c.2
        } else {
            var chosen = reference
            var found = false
            if reference + 1 < n {
                for q in (reference + 1)..<n {
                    if good(q, p) { chosen = q; found = true; break }
                }
            }
            let c = rad(chosen, p)
            predR[p] = c.0; predG[p] = c.1; predB[p] = c.2
        }
    }

    let e = 0.01 * clip
    var maps: [Plane] = []
    maps.reserveCapacity(n)
    for i in 0..<n {
        var m = [Float](repeating: 0, count: count)
        let isReference = (i == reference)
        for p in 0..<count {
            if isReference && consensus[p] == 0 { continue }
            if small[i].validFraction[p] < 0.5 { continue }
            let obs = (small[i].rgb.r[p], small[i].rgb.g[p], small[i].rgb.b[p])
            let o0 = min(obs.0, clip)
            let o1 = min(obs.1, clip)
            let o2 = min(obs.2, clip)
            let pr0 = min(predR[p] * k[i], clip)
            let pr1 = min(predG[p] * k[i], clip)
            let pr2 = min(predB[p] * k[i], clip)
            let d0 = abs(log(Double(o0 + e) / Double(pr0 + e)))
            let d1 = abs(log(Double(o1 + e) / Double(pr1 + e)))
            let d2 = abs(log(Double(o2 + e) / Double(pr2 + e)))
            let d = Float(max(d0, max(d1, d2)))
            m[p] = hdrSmoothstep(params.threshold * 0.7, params.threshold, d)
        }
        let dil = hdrMaxFilter(Plane(w: sws, h: shs, data: m), radius: r)
        var g = hdrGaussianBlur(dil, sigma: Float(max(1, r)))
        for j in 0..<g.data.count {
            let v = g.data[j]
            g.data[j] = v < 0 ? 0 : (v > 1 ? 1 : v)
        }
        maps.append(g)
    }
    return (maps, fac)
}
