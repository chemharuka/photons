import Foundation
import simd

// 782 — 特征匹配与旋转配准。
// 所有坐标均为工作分辨率下的连续坐标（像素中心 = (i+0.5, j+0.5)）。
// 特征检测 / 主方向 / 描述子 / 比值匹配 / 单应 RANSAC / Procrustes / LM 均为独立实现；
// 公式形式参考 Hugin/libpano13 的数学（独立重写，未复制 GPL 代码）。

public struct RotationGrayRaster: Sendable {
    public let width: Int
    public let height: Int
    public let values: [Double]

    public init(width: Int, height: Int, values: [Double]) {
        self.width = width
        self.height = height
        self.values = values
    }
}

public struct RotationPairMatch: Equatable, Sendable {
    public var a: Int
    public var b: Int
    public var relativeRotation: [Double]
    public var inlierCount: Int
    public var matchCount: Int
    public var medianResidualPixels: Double
    public var focalScale: Double

    public init(a: Int, b: Int, relativeRotation: [Double], inlierCount: Int,
                matchCount: Int, medianResidualPixels: Double, focalScale: Double) {
        self.a = a
        self.b = b
        self.relativeRotation = relativeRotation
        self.inlierCount = inlierCount
        self.matchCount = matchCount
        self.medianResidualPixels = medianResidualPixels
        self.focalScale = focalScale
    }
}

public struct RotationRegistrationResult: Equatable, Sendable {
    public var poses: [RotationPose]
    public var pairs: [RotationPairMatch]
    public var focalScale: Double
    public var medianResidualPixels: Double
    public var rmsResidualPixels: Double

    public init(poses: [RotationPose], pairs: [RotationPairMatch], focalScale: Double,
                medianResidualPixels: Double, rmsResidualPixels: Double) {
        self.poses = poses
        self.pairs = pairs
        self.focalScale = focalScale
        self.medianResidualPixels = medianResidualPixels
        self.rmsResidualPixels = rmsResidualPixels
    }
}

public enum RotationPanoramaRegistration {

    // MARK: - Internal feature structures

    struct Feature {
        var coord: SIMD2<Double>      // 工作像素连续坐标
        var angle: Double             // 主方向（弧度）
        var desc: [Float]             // 128 维
        var scale: Double             // 1 (L0) / 2 (L1)
    }

    struct LevelData {
        let width: Int
        let height: Int
        let gx: [Double]
        let gy: [Double]
        let mag: [Double]
        let angle: [Double]
        let levelScale: Double
    }

    struct PairRecord {
        var match: RotationPairMatch
        var points: [(SIMD2<Double>, SIMD2<Double>)] // (a work point, b work point)
    }

    struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
        mutating func int(_ n: Int) -> Int {
            guard n > 1 else { return 0 }
            return Int(next() % UInt64(n))
        }
    }

    // MARK: - Public entry

    public static func register(sources: [RotationPanoramaSource],
                                gray: [RotationGrayRaster],
                                options: RotationPanoramaOptions,
                                cancellation: PanoramaCancellation,
                                progress: PanoramaEngine.Progress) throws -> RotationRegistrationResult {
        try cancellation.check()
        let n = sources.count
        guard n >= 2 else {
            throw PanoramaFailure("配准至少需要 2 帧")
        }
        guard n <= options.maxFrames else {
            throw PanoramaFailure("帧数超过上限 \(options.maxFrames)")
        }
        guard gray.count == n else {
            throw PanoramaFailure("灰度图数量与源图数量不一致")
        }

        var workW = [Int](repeating: 1, count: n)
        var workH = [Int](repeating: 1, count: n)
        var f0 = [Double](repeating: 1, count: n)
        for i in 0..<n {
            let w = gray[i].width
            let h = gray[i].height
            guard w > 2, h > 2, gray[i].values.count == w * h else {
                throw PanoramaFailure("灰度图尺寸无效：\(sources[i].url.lastPathComponent)")
            }
            workW[i] = w
            workH[i] = h
            // 缩放源的不变量像素焦距到工作分辨率，不经过 initialHFOV 反推。
            let sourceWidth = sources[i].width
            let sourceFocal = sources[i].focalPixels
            guard sourceWidth > 0, sourceFocal.isFinite, sourceFocal > 0 else {
                throw PanoramaFailure("源焦距无效：\(sources[i].url.lastPathComponent)")
            }
            f0[i] = sourceFocal * Double(w) / Double(sourceWidth)
        }

        // Feature detection + descriptors.
        var allFeatures: [[Feature]] = []
        allFeatures.reserveCapacity(n)
        for i in 0..<n {
            try cancellation.check()
            progress("特征检测 \(i + 1)/\(n)")
            let features = try detectFeatures(raster: gray[i], cancellation: cancellation)
            allFeatures.append(features)
        }

        // Prepare flattened descriptors.
        var points: [[SIMD2<Double>]] = []
        var descs: [[Float]] = []
        for i in 0..<n {
            let feats = allFeatures[i]
            points.append(feats.map { $0.coord })
            var flat = [Float]()
            flat.reserveCapacity(feats.count * 128)
            for f in feats {
                if f.desc.count == 128 { flat.append(contentsOf: f.desc) }
            }
            descs.append(flat)
        }
        // Keep only features that produced a valid descriptor (flat count consistency).
        for i in 0..<n {
            let count = descs[i].count / 128
            if count != points[i].count {
                let valid = allFeatures[i].filter { $0.desc.count == 128 }
                points[i] = valid.map { $0.coord }
                allFeatures[i] = valid
            }
        }

        var records: [PairRecord] = []
        var pairIndex = 0
        let totalPairs = n * (n - 1) / 2
        for a in 0..<n {
            for b in (a + 1)..<n {
                try cancellation.check()
                pairIndex += 1
                progress("匹配与配准 \(pairIndex)/\(totalPairs)")
                if points[a].isEmpty || points[b].isEmpty { continue }
                let matches = matchDescriptors(descsA: descs[a], descsB: descs[b])
                guard matches.count >= 12 else { continue }
                guard let record = try registerPair(a: a, b: b,
                                                    pointsA: points[a], pointsB: points[b],
                                                    matches: matches,
                                                    wA: workW[a], hA: workH[a],
                                                    wB: workW[b], hB: workH[b],
                                                    fA: f0[a], fB: f0[b],
                                                    refineFocal: options.refineFocal,
                                                    cancellation: cancellation) else {
                    continue
                }
                records.append(record)
            }
        }
        try cancellation.check()
        guard !records.isEmpty else {
            throw PanoramaFailure("没有任何可用帧对：\(sources.map { $0.url.lastPathComponent }.joined(separator: "、"))")
        }

        // Pose graph: maximum spanning tree from frame 0 (Kruskal, deterministic).
        records.sort { lhs, rhs in
            if lhs.match.inlierCount != rhs.match.inlierCount {
                return lhs.match.inlierCount > rhs.match.inlierCount
            }
            if lhs.match.a != rhs.match.a { return lhs.match.a < rhs.match.a }
            return lhs.match.b < rhs.match.b
        }
        var dsu = DSU(count: n)
        var adjacency = [[(to: Int, mulRight: [Double])]](repeating: [], count: n)
        for rec in records {
            let a = rec.match.a, b = rec.match.b
            if dsu.union(a, b) {
                // R_b = R_a · R_abᵀ ; R_a = R_b · R_ab
                adjacency[a].append((to: b, mulRight: RotationPanoramaGeometry.transpose(rec.match.relativeRotation)))
                adjacency[b].append((to: a, mulRight: rec.match.relativeRotation))
            }
        }
        var treeR = [[Double]](repeating: RotationPanoramaGeometry.identity(), count: n)
        var known = [Bool](repeating: false, count: n)
        var queue = [0]
        known[0] = true
        treeR[0] = RotationPanoramaGeometry.identity()
        var head = 0
        while head < queue.count {
            let u = queue[head]
            head += 1
            for edge in adjacency[u] where !known[edge.to] {
                known[edge.to] = true
                treeR[edge.to] = RotationPanoramaGeometry.mul(treeR[u], edge.mulRight)
                queue.append(edge.to)
            }
        }
        if known.contains(false) {
            let missing = (0..<n).filter { !known[$0] }.map { sources[$0].url.lastPathComponent }
            throw PanoramaFailure("无法连接以下帧：\(missing.joined(separator: "、"))")
        }

        let refineFocal = options.refineFocal
        // 仅当所有源焦距均来自 EXIF 时，把全局焦距比例约束在 ±log(1.05)。
        let exifFocalLock = refineFocal && sources.allSatisfy { $0.focalFromEXIF }
        let configuredBound = options.focalRefineMaxLogDelta
        let focalLogBound: Double? = exifFocalLock
            ? (configuredBound.isFinite ? abs(configuredBound) : log(1.05))
            : nil
        let pairScales = records.map { log(max(1e-9, $0.match.focalScale)) }
        let k0: Double
        if refineFocal && !pairScales.isEmpty {
            k0 = exp(median(pairScales))
        } else {
            k0 = 1.0
        }
        let initialLogK = refineFocal ? log(max(1e-9, k0)) : 0.0

        var baseF = f0
        var currentR = treeR
        var logK = initialLogK
        var finalFocalScale: Double = refineFocal ? k0 : 1.0

        var globalResult = try runGlobalLM(records: records, baseF: baseF,
                                           initialR: treeR, initialLogK: initialLogK,
                                           optimizeFocal: refineFocal, w: workW, h: workH,
                                           focalLogBound: focalLogBound,
                                           cancellation: cancellation)
        currentR = globalResult.R
        logK = globalResult.logK

        if exifFocalLock {
            // 全局优化已在每步投影回 ±focalLogBound，直接接受，避免因夹住触发回退。
            finalFocalScale = exp(logK)
        } else if refineFocal {
            var bad = false
            var badDescription = ""
            for i in 0..<n {
                let f = baseF[i] * exp(logK)
                let hf = RotationPanoramaGeometry.hfovDegrees(width: workW[i], focalPixels: f)
                if hf < 20.0 || hf > 140.0 {
                    bad = true
                    badDescription = "\(sources[i].url.lastPathComponent)=\(String(format: "%.2f", hf))°"
                    break
                }
            }
            let kValue = exp(logK)
            if kValue < 0.5 || kValue > 2.0 {
                bad = true
                if badDescription.isEmpty {
                    badDescription = "focalScale=\(String(format: "%.4f", kValue))"
                }
            }
            if bad {
                // 回退：丢弃焦距变量，固定在成对中位数 k0 重跑一次。
                finalFocalScale = k0
                let fallbackLogK = log(max(1e-9, k0))
                let fallback = try runGlobalLM(records: records, baseF: baseF,
                                               initialR: treeR, initialLogK: fallbackLogK,
                                               optimizeFocal: false, w: workW, h: workH,
                                               focalLogBound: nil,
                                               cancellation: cancellation)
                currentR = fallback.R
                logK = fallbackLogK
                var stillBad = false
                var detail = ""
                for i in 0..<n {
                    let f = baseF[i] * exp(logK)
                    let hf = RotationPanoramaGeometry.hfovDegrees(width: workW[i], focalPixels: f)
                    if hf < 20.0 || hf > 140.0 {
                        stillBad = true
                        detail = "\(sources[i].url.lastPathComponent)=\(String(format: "%.2f", hf))°"
                        break
                    }
                }
                let kf = exp(fallbackLogK)
                if kf < 0.5 || kf > 2.0 {
                    stillBad = true
                    if detail.isEmpty { detail = "focalScale=\(String(format: "%.4f", kf))" }
                }
                if stillBad {
                    throw PanoramaFailure("焦距回退后仍越界：\(detail)")
                }
            } else {
                finalFocalScale = exp(logK)
            }
        } else {
            // logK 固定为 0。
            baseF = f0
            logK = 0
            finalFocalScale = 1.0
        }

        // Final residual statistics over all pair inliers.
        var residuals = [Double]()
        residuals.reserveCapacity(records.reduce(0) { $0 + $1.points.count })
        for rec in records {
            let a = rec.match.a, b = rec.match.b
            let fA = baseF[a] * exp(logK)
            let fB = baseF[b] * exp(logK)
            for (pa, pb) in rec.points {
                let r = pointResidual(pa: pa, pb: pb, a: a, b: b, R: currentR,
                                      fA: fA, fB: fB, wA: workW[a], hA: workH[a],
                                      wB: workW[b], hB: workH[b])
                residuals.append((r.x * r.x + r.y * r.y).squareRoot())
            }
        }
        guard !residuals.isEmpty else { throw PanoramaFailure("没有有效的配准内点") }
        let med = median(residuals)
        let rms = (residuals.reduce(0.0) { $0 + $1 * $1 } / Double(residuals.count)).squareRoot()
        guard med.isFinite, rms.isFinite else {
            throw PanoramaFailure("配准残差无效")
        }
        if med > 6.0 {
            throw PanoramaFailure("配准残差过大：中位数 \(String(format: "%.2f", med)) px")
        }

        // Convert work focal back to source resolution.
        var poses: [RotationPose] = []
        poses.reserveCapacity(n)
        for i in 0..<n {
            let fWork = baseF[i] * exp(logK)
            let ratio = Double(sources[i].width) / Double(workW[i])
            let fSource = fWork * ratio
            let hfov = RotationPanoramaGeometry.hfovDegrees(width: sources[i].width, focalPixels: fSource)
            var R = currentR[i]
            // 轻微再正交化，避免长期乘法漂移触发 validate 容差。
            if let ortho = orthonormalize(R) { R = ortho }
            poses.append(RotationPose(rotation: R, focalPixels: fSource, hfovDegrees: hfov))
        }
        let sortedRecords = records.sorted { ($0.match.a, $0.match.b) < ($1.match.a, $1.match.b) }
        let publicPairs = sortedRecords.map { $0.match }
        return RotationRegistrationResult(poses: poses, pairs: publicPairs,
                                           focalScale: finalFocalScale,
                                           medianResidualPixels: med, rmsResidualPixels: rms)
    }

    // MARK: - Feature detection

    static func detectFeatures(raster: RotationGrayRaster,
                               cancellation: PanoramaCancellation) throws -> [Feature] {
        let w = raster.width, h = raster.height
        let level0 = makeLevel(values: raster.values, width: w, height: h, levelScale: 1.0)
        var features: [Feature] = []
        features.append(contentsOf: pickFeatures(level: level0, margin: 10, minSpacing: 6.0,
                                                 maxCount: 300, cancel: cancellation))
        if w >= 28, h >= 28 {
            let w1 = w / 2, h1 = h / 2
            var down = [Double](repeating: 0, count: w1 * h1)
            for y in 0..<h1 {
                for x in 0..<w1 {
                    let i00 = (2 * y) * w + 2 * x
                    let sum = raster.values[i00] + raster.values[i00 + 1]
                        + raster.values[i00 + w] + raster.values[i00 + w + 1]
                    down[y * w1 + x] = sum * 0.25
                }
            }
            let level1 = makeLevel(values: down, width: w1, height: h1, levelScale: 2.0)
            features.append(contentsOf: pickFeatures(level: level1, margin: 6, minSpacing: 4.0,
                                                     maxCount: 300, cancel: cancellation))
        }
        return features
    }

    static func makeLevel(values: [Double], width: Int, height: Int,
                          levelScale: Double) -> LevelData {
        let count = width * height
        var gx = [Double](repeating: 0, count: count)
        var gy = [Double](repeating: 0, count: count)
        var mag = [Double](repeating: 0, count: count)
        var angle = [Double](repeating: 0, count: count)
        if width >= 3, height >= 3 {
            for y in 1..<(height - 1) {
                let row = y * width
                let up = (y - 1) * width
                let down = (y + 1) * width
                for x in 1..<(width - 1) {
                    let i = row + x
                    let ix = ((values[up + x + 1] + 2.0 * values[row + x + 1] + values[down + x + 1])
                        - (values[up + x - 1] + 2.0 * values[row + x - 1] + values[down + x - 1])) / 8.0
                    let iy = ((values[down + x - 1] + 2.0 * values[down + x] + values[down + x + 1])
                        - (values[up + x - 1] + 2.0 * values[up + x] + values[up + x + 1])) / 8.0
                    gx[i] = ix
                    gy[i] = iy
                    mag[i] = (ix * ix + iy * iy).squareRoot()
                    angle[i] = atan2(iy, ix)
                }
            }
        }
        return LevelData(width: width, height: height, gx: gx, gy: gy, mag: mag,
                         angle: angle, levelScale: levelScale)
    }

    struct KeypointCandidate {
        var x: Int
        var y: Int
        var score: Double
    }

    static func pickFeatures(level: LevelData, margin: Int, minSpacing: Double,
                             maxCount: Int,
                             cancel: PanoramaCancellation) -> [Feature] {
        let w = level.width, h = level.height
        guard w > 2 * margin + 4, h > 2 * margin + 4 else { return [] }
        var response = [Double](repeating: 0, count: w * h)
        for y in margin..<(h - margin) {
            for x in margin..<(w - margin) {
                let idx = y * w + x
                if level.mag[idx] <= 0 { continue }
                var a = 0.0, b = 0.0, c = 0.0
                for dy in -1...1 {
                    let r = (y + dy) * w
                    for dx in -1...1 {
                        let i = r + x + dx
                        let ix = level.gx[i], iy = level.gy[i]
                        a += ix * ix
                        b += ix * iy
                        c += iy * iy
                    }
                }
                let half = (a + c) * 0.5
                let diff = (a - c) * 0.5
                let root = (diff * diff + b * b).squareRoot()
                let minEig = half - root
                if minEig > 0 {
                    response[idx] = minEig
                }
            }
        }

        var candidates: [KeypointCandidate] = []
        candidates.reserveCapacity(2048)
        for y in margin..<(h - margin) {
            for x in margin..<(w - margin) {
                let idx = y * w + x
                let v = response[idx]
                if v < 1e-4 { continue }
                var isMax = true
                var dy = -2
                while dy <= 2 && isMax {
                    let r = (y + dy) * w
                    var dx = -2
                    while dx <= 2 {
                        if dx != 0 || dy != 0 {
                            let nv = response[r + x + dx]
                            if nv > v || (nv == v && (dy < 0 || (dy == 0 && dx < 0))) {
                                isMax = false
                                break
                            }
                        }
                        dx += 1
                    }
                    dy += 1
                }
                if isMax {
                    candidates.append(KeypointCandidate(x: x, y: y, score: v))
                }
            }
        }
        candidates.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.y != rhs.y { return lhs.y < rhs.y }
            return lhs.x < rhs.x
        }

        var result: [Feature] = []
        result.reserveCapacity(maxCount)
        var chosenWork: [SIMD2<Double>] = []
        chosenWork.reserveCapacity(maxCount)
        let spacingSq = minSpacing * minSpacing
        var processed = 0
        for cand in candidates {
            if result.count >= maxCount { break }
            processed += 1
            if processed % 64 == 0 {
                try? cancel.check()
            }
            let x = cand.x, y = cand.y
            let c = response[y * w + x]
            let lx = response[y * w + x - 1]
            let rx = response[y * w + x + 1]
            let uy = response[(y - 1) * w + x]
            let dyv = response[(y + 1) * w + x]
            var sx = 0.0, sy = 0.0
            let denomX = 2.0 * (lx + rx - 2.0 * c)
            if abs(denomX) > 1e-15 {
                sx = (lx - rx) / denomX
                if !sx.isFinite { sx = 0 }
                sx = min(0.5, max(-0.5, sx))
            }
            let denomY = 2.0 * (uy + dyv - 2.0 * c)
            if abs(denomY) > 1e-15 {
                sy = (uy - dyv) / denomY
                if !sy.isFinite { sy = 0 }
                sy = min(0.5, max(-0.5, sy))
            }
            let centerLevel = SIMD2<Double>(Double(x) + 0.5 + sx, Double(y) + 0.5 + sy)
            let workCoord = centerLevel * level.levelScale
            var tooClose = false
            for prev in chosenWork {
                let dx = prev.x - workCoord.x
                let dy = prev.y - workCoord.y
                if dx * dx + dy * dy < spacingSq {
                    tooClose = true
                    break
                }
            }
            if tooClose { continue }
            guard let (angle, desc) = makeDescriptor(level: level, centerLevel: centerLevel,
                                                     scale: level.levelScale) else {
                continue
            }
            chosenWork.append(workCoord)
            result.append(Feature(coord: workCoord, angle: angle, desc: desc,
                                  scale: level.levelScale))
        }
        return result
    }

    static func makeDescriptor(level: LevelData, centerLevel: SIMD2<Double>,
                               scale: Double) -> (Double, [Float])? {
        let w = level.width, h = level.height
        let radiusLevel = 3.0 * scale / level.levelScale
        let sigma = 1.5 * scale / level.levelScale
        let cx = centerLevel.x, cy = centerLevel.y
        let R = Int(ceil(radiusLevel))
        let ix0 = Int(floor(cx)), iy0 = Int(floor(cy))
        var hist = [Double](repeating: 0, count: 36)
        let twoPi = 2.0 * Double.pi
        for dy in -R...R {
            let py = iy0 + dy
            if py < 1 || py >= h - 1 { continue }
            let pyc = Double(py) + 0.5
            for dx in -R...R {
                let px = ix0 + dx
                if px < 1 || px >= w - 1 { continue }
                let pxc = Double(px) + 0.5
                let ox = pxc - cx
                let oy = pyc - cy
                let dist2 = ox * ox + oy * oy
                if dist2 > radiusLevel * radiusLevel + 1e-9 { continue }
                let idx = py * w + px
                let m = level.mag[idx]
                if m <= 0 { continue }
                let weight = m * exp(-dist2 / (2.0 * sigma * sigma))
                let a = level.angle[idx]
                var bin = Int(floor((a + Double.pi) / twoPi * 36.0))
                bin = ((bin % 36) + 36) % 36
                hist[bin] += weight
            }
        }
        // 循环平滑一次（3-tap [1,2,1]/4）。
        var smooth = [Double](repeating: 0, count: 36)
        for b in 0..<36 {
            let prev = hist[(b + 35) % 36]
            let next = hist[(b + 1) % 36]
            smooth[b] = (prev + 2.0 * hist[b] + next) * 0.25
        }
        var maxBin = 0
        var maxVal = smooth[0]
        for b in 1..<36 where smooth[b] > maxVal {
            maxVal = smooth[b]
            maxBin = b
        }
        let theta: Double
        if maxVal <= 1e-15 {
            theta = 0.0
        } else {
            let prev = smooth[(maxBin + 35) % 36]
            let next = smooth[(maxBin + 1) % 36]
            let denom = prev - 2.0 * maxVal + next
            var offset = 0.0
            if abs(denom) > 1e-15 {
                offset = 0.5 * (prev - next) / denom
                if !offset.isFinite { offset = 0 }
                offset = min(0.5, max(-0.5, offset))
            }
            theta = (Double(maxBin) + 0.5 + offset) / 36.0 * twoPi - Double.pi
        }

        let halfLevel = 8.0 * scale / level.levelScale
        let cellSize = 2.0 * halfLevel / 4.0
        let sigmaDesc = 0.5 * halfLevel
        let bound = Int(ceil(halfLevel * 1.41421356237)) + 1
        let c = cos(theta), s = sin(theta)
        var desc = [Float](repeating: 0, count: 128)
        for dy in -bound...bound {
            let py = iy0 + dy
            if py < 1 || py >= h - 1 { continue }
            let pyc = Double(py) + 0.5
            for dx in -bound...bound {
                let px = ix0 + dx
                if px < 1 || px >= w - 1 { continue }
                let pxc = Double(px) + 0.5
                let ox = pxc - cx
                let oy = pyc - cy
                // 采样坐标旋转 -θ
                let localX = c * ox + s * oy
                let localY = -s * ox + c * oy
                if abs(localX) > halfLevel || abs(localY) > halfLevel { continue }
                let idx = py * w + px
                let m = level.mag[idx]
                if m <= 0 { continue }
                let cellX = min(3, max(0, Int(floor((localX + halfLevel) / cellSize))))
                let cellY = min(3, max(0, Int(floor((localY + halfLevel) / cellSize))))
                let weight = m * exp(-(ox * ox + oy * oy) / (2.0 * sigmaDesc * sigmaDesc))
                var a = level.angle[idx] - theta
                a = a.truncatingRemainder(dividingBy: twoPi)
                if a < 0 { a += twoPi }
                let pos = a / twoPi * 8.0 - 0.5
                let base = floor(pos)
                let frac = pos - base
                let b0 = ((Int(base) % 8) + 8) % 8
                let b1 = (b0 + 1) % 8
                let baseIndex = (cellY * 4 + cellX) * 8
                desc[baseIndex + b0] += Float(weight * (1.0 - frac))
                desc[baseIndex + b1] += Float(weight * frac)
            }
        }
        var normSq = 0.0
        for v in desc { normSq += Double(v) * Double(v) }
        let norm = normSq.squareRoot()
        if !norm.isFinite || norm < 1e-12 { return nil }
        let inv = 1.0 / norm
        for i in 0..<128 { desc[i] = Float(min(0.2, Double(desc[i]) * inv)) }
        var norm2Sq = 0.0
        for v in desc { norm2Sq += Double(v) * Double(v) }
        let norm2 = norm2Sq.squareRoot()
        if !norm2.isFinite || norm2 < 1e-12 { return nil }
        let inv2 = 1.0 / norm2
        for i in 0..<128 { desc[i] = Float(Double(desc[i]) * inv2) }
        return (theta, desc)
    }

    // MARK: - Matching

    static func matchDescriptors(descsA: [Float], descsB: [Float]) -> [(Int, Int)] {
        let nA = descsA.count / 128
        let nB = descsB.count / 128
        guard nA > 0, nB > 0 else { return [] }
        var raw: [(Int, Int)] = []
        descsA.withUnsafeBufferPointer { aBuf in
            descsB.withUnsafeBufferPointer { bBuf in
                guard let aBase = aBuf.baseAddress, let bBase = bBuf.baseAddress else { return }
                for ia in 0..<nA {
                    let aPtr = aBase + ia * 128
                    var best1 = Double.infinity
                    var best2 = Double.infinity
                    var bestJ = -1
                    for jb in 0..<nB {
                        let bPtr = bBase + jb * 128
                        var sum = Float(0)
                        var k = 0
                        while k < 128 {
                            let d = aPtr[k] - bPtr[k]
                            sum += d * d
                            k += 1
                            if k == 16 || k == 32 || k == 64 || k == 96 || k == 128 {
                                if Double(sum) > best2 { break }
                            }
                        }
                        if k < 128 { continue }
                        let d2 = Double(sum)
                        if d2 < best1 {
                            best2 = best1
                            best1 = d2
                            bestJ = jb
                        } else if d2 < best2 {
                            best2 = d2
                        }
                    }
                    guard bestJ >= 0, best2.isFinite else { continue }
                    let d1 = best1.squareRoot()
                    let d2 = best2.squareRoot()
                    if d1 < 0.75 * d2 && d1 < 0.9 {
                        raw.append((ia, bestJ))
                    }
                }
            }
        }
        // 互斥去重：删除共享同一 A 或 B 的所有条目。
        var countA = [Int: Int]()
        var countB = [Int: Int]()
        for (a, b) in raw {
            countA[a, default: 0] += 1
            countB[b, default: 0] += 1
        }
        return raw.filter { countA[$0.0] == 1 && countB[$0.1] == 1 }
    }

    // MARK: - Pair registration

    static func registerPair(a: Int, b: Int,
                             pointsA: [SIMD2<Double>], pointsB: [SIMD2<Double>],
                             matches: [(Int, Int)],
                             wA: Int, hA: Int, wB: Int, hB: Int,
                             fA: Double, fB: Double,
                             refineFocal: Bool,
                             cancellation: PanoramaCancellation) throws -> PairRecord? {
        let matchCount = matches.count
        guard matchCount >= 12 else { return nil }

        // 1. 单应 RANSAC 预筛
        var rng = SplitMix64(state: 0x7820_0000_0000_0001 &+ UInt64(a * 131 + b * 17))
        var bestMask: [Bool] = [Bool](repeating: false, count: matchCount)
        var bestCount = 0
        let threshold = 4.0
        for iter in 0..<800 {
            if iter % 64 == 0 { try cancellation.check() }
            if iter >= 100 && Double(bestCount) > 0.95 * Double(matchCount) { break }
            var idx = [Int]()
            idx.reserveCapacity(4)
            var guardCount = 0
            while idx.count < 4 && guardCount < 32 {
                let r = rng.int(matchCount)
                if !idx.contains(r) { idx.append(r) }
                guardCount += 1
            }
            if idx.count < 4 { continue }
            let srcPts = idx.map { pointsA[matches[$0].0] }
            let dstPts = idx.map { pointsB[matches[$0].1] }
            guard let H = homography4(src: srcPts, dst: dstPts) else { continue }
            var mask = [Bool](repeating: false, count: matchCount)
            var count = 0
            for m in 0..<matchCount {
                let p = pointsA[matches[m].0]
                let q = pointsB[matches[m].1]
                if let proj = applyHomography(H, to: p) {
                    let dx = proj.x - Double(q.x)
                    let dy = proj.y - Double(q.y)
                    if dx * dx + dy * dy <= threshold * threshold {
                        mask[m] = true
                        count += 1
                    }
                }
            }
            if count > bestCount {
                bestCount = count
                bestMask = mask
            }
        }
        guard bestCount >= 12, Double(bestCount) >= 0.5 * Double(matchCount) else {
            return nil
        }
        let ransacIndices = (0..<matchCount).filter { bestMask[$0] }
        let ransacA = ransacIndices.map { pointsA[matches[$0].0] }
        let ransacB = ransacIndices.map { pointsB[matches[$0].1] }

        // 2. Procrustes 初始化
        guard var R = procrustesRotation(pointsA: ransacA, pointsB: ransacB,
                                         wA: wA, hA: hA, wB: wB, hB: hB,
                                         fA: fA, fB: fB) else {
            return nil
        }

        // 3. 对级 LM（在 RANSAC 内点上）
        var delta = 0.0
        R = pairLM(R: R, delta: delta, pointsA: ransacA, pointsB: ransacB,
                   wA: wA, hA: hA, wB: wB, hB: hB, fA: fA, fB: fB,
                   refineFocal: refineFocal, deltaOut: &delta,
                   cancellation: cancellation)

        // 4. 内点重定义（对全部匹配点）
        let k = refineFocal ? exp(delta) : 1.0
        var finalPoints: [(SIMD2<Double>, SIMD2<Double>)] = []
        var finalResiduals: [Double] = []
        for m in 0..<matchCount {
            let pa = pointsA[matches[m].0]
            let pb = pointsB[matches[m].1]
            let r = pairResidual(pa: pa, pb: pb, R: R,
                                 wA: wA, hA: hA, wB: wB, hB: hB,
                                 fA: fA, fB: fB, k: k)
            let norm = (r.x * r.x + r.y * r.y).squareRoot()
            if norm <= 4.0 {
                finalPoints.append((pa, pb))
                finalResiduals.append(norm)
            }
        }
        guard finalPoints.count >= 12,
              Double(finalPoints.count) >= 0.5 * Double(matchCount),
              !finalResiduals.isEmpty else {
            return nil
        }
        let med = median(finalResiduals)
        let match = RotationPairMatch(a: a, b: b, relativeRotation: R,
                                      inlierCount: finalPoints.count,
                                      matchCount: matchCount,
                                      medianResidualPixels: med,
                                      focalScale: refineFocal ? k : 1.0)
        return PairRecord(match: match, points: finalPoints)
    }

    // MARK: - Homography

    static func homography4(src: [SIMD2<Double>], dst: [SIMD2<Double>]) -> [Double]? {
        guard src.count == 4, dst.count == 4 else { return nil }
        func normalize(_ pts: [SIMD2<Double>]) -> (mean: SIMD2<Double>, scale: Double) {
            var mx = 0.0, my = 0.0
            for p in pts { mx += Double(p.x); my += Double(p.y) }
            mx /= Double(pts.count); my /= Double(pts.count)
            var meanDist = 0.0
            for p in pts {
                let dx = Double(p.x) - mx, dy = Double(p.y) - my
                meanDist += (dx * dx + dy * dy).squareRoot()
            }
            meanDist /= Double(pts.count)
            let scale = meanDist > 1e-12 ? (2.0).squareRoot() / meanDist : 1.0
            return (SIMD2<Double>(mx, my), scale)
        }
        let (ma, sa) = normalize(src)
        let (mb, sb) = normalize(dst)
        func norm(_ p: SIMD2<Double>, mean: SIMD2<Double>, s: Double) -> SIMD2<Double> {
            SIMD2<Double>((Double(p.x) - mean.x) * s, (Double(p.y) - mean.y) * s)
        }
        var A = [[Double]](repeating: [Double](repeating: 0, count: 8), count: 8)
        var rhs = [Double](repeating: 0, count: 8)
        for i in 0..<4 {
            let p = norm(src[i], mean: ma, s: sa)
            let q = norm(dst[i], mean: mb, s: sb)
            let x = Double(p.x), y = Double(p.y)
            let u = Double(q.x), v = Double(q.y)
            let r0 = i * 2
            A[r0] = [x, y, 1, 0, 0, 0, -u * x, -u * y]
            rhs[r0] = u
            let r1 = r0 + 1
            A[r1] = [0, 0, 0, x, y, 1, -v * x, -v * y]
            rhs[r1] = v
        }
        guard let h = solveLinear8(A, rhs) else { return nil }
        let Hn: [Double] = [h[0], h[1], h[2],
                            h[3], h[4], h[5],
                            h[6], h[7], 1.0]
        // H = T_b^{-1} * Hn * T_a
        let Ta: [Double] = [sa, 0, -sa * ma.x,
                            0, sa, -sa * ma.y,
                            0, 0, 1]
        let TbInv: [Double] = [1.0 / sb, 0, mb.x,
                               0, 1.0 / sb, mb.y,
                               0, 0, 1]
        return RotationPanoramaGeometry.mul(RotationPanoramaGeometry.mul(TbInv, Hn), Ta)
    }

    static func applyHomography(_ H: [Double], to p: SIMD2<Double>) -> SIMD2<Double>? {
        let x = Double(p.x), y = Double(p.y)
        let w = H[6] * x + H[7] * y + H[8]
        guard w.isFinite, abs(w) > 1e-12 else { return nil }
        let u = (H[0] * x + H[1] * y + H[2]) / w
        let v = (H[3] * x + H[4] * y + H[5]) / w
        guard u.isFinite, v.isFinite else { return nil }
        return SIMD2<Double>(u, v)
    }

    static func solveLinear8(_ inputA: [[Double]], _ inputB: [Double]) -> [Double]? {
        let n = inputB.count
        var A = inputA
        var b = inputB
        for col in 0..<n {
            var pivot = col
            var maxVal = abs(A[col][col])
            for row in (col + 1)..<n {
                let v = abs(A[row][col])
                if v > maxVal { maxVal = v; pivot = row }
            }
            if maxVal < 1e-12 { return nil }
            if pivot != col {
                A.swapAt(pivot, col)
                b.swapAt(pivot, col)
            }
            let diag = A[col][col]
            for row in (col + 1)..<n {
                let factor = A[row][col] / diag
                if factor == 0 { continue }
                for k in col..<n {
                    A[row][k] -= factor * A[col][k]
                }
                b[row] -= factor * b[col]
            }
        }
        var x = [Double](repeating: 0, count: n)
        var i = n - 1
        while i >= 0 {
            var sum = b[i]
            for k in (i + 1)..<n {
                sum -= A[i][k] * x[k]
            }
            guard abs(A[i][i]) > 1e-15 else { return nil }
            x[i] = sum / A[i][i]
            i -= 1
        }
        return x.allSatisfy({ $0.isFinite }) ? x : nil
    }

    // MARK: - SVD / Procrustes

    static func procrustesRotation(pointsA: [SIMD2<Double>], pointsB: [SIMD2<Double>],
                                   wA: Int, hA: Int, wB: Int, hB: Int,
                                   fA: Double, fB: Double) -> [Double]? {
        guard !pointsA.isEmpty, pointsA.count == pointsB.count else { return nil }
        var H = [Double](repeating: 0, count: 9)
        for i in 0..<pointsA.count {
            let ra = unitRay(pointsA[i], width: wA, height: hA, focal: fA)
            let rb = unitRay(pointsB[i], width: wB, height: hB, focal: fB)
            let ax = ra.x, ay = ra.y, az = ra.z
            let bx = rb.x, by = rb.y, bz = rb.z
            H[0] += bx * ax; H[1] += bx * ay; H[2] += bx * az
            H[3] += by * ax; H[4] += by * ay; H[5] += by * az
            H[6] += bz * ax; H[7] += bz * ay; H[8] += bz * az
        }
        guard let svd = svd3x3(H) else { return nil }
        // R = U · diag(1,1,det(U Vᵀ)) · Vᵀ
        let UVt = RotationPanoramaGeometry.mul(svd.U, RotationPanoramaGeometry.transpose(svd.V))
        let det = RotationPanoramaGeometry.determinant(UVt)
        var U = svd.U
        if det < 0 {
            // 翻转第三列
            U[2] = -U[2]
            U[5] = -U[5]
            U[8] = -U[8]
        }
        let R = RotationPanoramaGeometry.mul(U, RotationPanoramaGeometry.transpose(svd.V))
        return R.allSatisfy({ $0.isFinite }) ? R : nil
    }

    static func unitRay(_ p: SIMD2<Double>, width: Int, height: Int, focal: Double) -> SIMD3<Double> {
        let x = (Double(p.x) - Double(width) / 2.0) / focal
        let y = (Double(p.y) - Double(height) / 2.0) / focal
        let v = SIMD3<Double>(x, y, 1.0)
        let len = (x * x + y * y + 1.0).squareRoot()
        return v / len
    }

    struct SVD3 {
        var U: [Double] // row-major, columns are left singular vectors
        var S: [Double]
        var V: [Double] // row-major, columns are right singular vectors
    }

    static func svd3x3(_ H: [Double]) -> SVD3? {
        guard H.count == 9, H.allSatisfy({ $0.isFinite }) else { return nil }
        // A = Hᵀ H
        var A = [Double](repeating: 0, count: 9)
        for i in 0..<3 {
            for j in 0..<3 {
                var sum = 0.0
                for k in 0..<3 {
                    sum += H[k * 3 + i] * H[k * 3 + j]
                }
                A[i * 3 + j] = sum
            }
        }
        // Jacobi eigen decomposition for symmetric 3×3.
        var V = RotationPanoramaGeometry.identity()
        for _ in 0..<64 {
            var p = 0, q = 1
            var maxOff = abs(A[1])
            let a02 = abs(A[2]), a12 = abs(A[5])
            if a02 > maxOff { maxOff = a02; p = 0; q = 2 }
            if a12 > maxOff { maxOff = a12; p = 1; q = 2 }
            if maxOff < 1e-16 { break }
            let app = A[p * 3 + p]
            let aqq = A[q * 3 + q]
            let apq = A[p * 3 + q]
            let theta = 0.5 * atan2(2.0 * apq, aqq - app)
            let c = cos(theta), s = sin(theta)
            // Rotate columns of V: V_new = V * G
            for r in 0..<3 {
                let vip = V[r * 3 + p]
                let viq = V[r * 3 + q]
                V[r * 3 + p] = c * vip - s * viq
                V[r * 3 + q] = s * vip + c * viq
            }
            // A_new = Gᵀ A G
            // Update rows/cols p,q.
            let a_pp = c * c * app - 2 * s * c * apq + s * s * aqq
            let a_qq = s * s * app + 2 * s * c * apq + c * c * aqq
            A[p * 3 + p] = a_pp
            A[q * 3 + q] = a_qq
            A[p * 3 + q] = 0
            A[q * 3 + p] = 0
            let r = 3 - p - q
            let arp = A[r * 3 + p]
            let arq = A[r * 3 + q]
            let new_rp = c * arp - s * arq
            let new_rq = s * arp + c * arq
            A[r * 3 + p] = new_rp
            A[p * 3 + r] = new_rp
            A[r * 3 + q] = new_rq
            A[q * 3 + r] = new_rq
        }
        var order = [0, 1, 2]
        let eig = [A[0], A[4], A[8]]
        order.sort { eig[$0] > eig[$1] }
        var S = [Double](repeating: 0, count: 3)
        var Vcols = [[Double]](repeating: [0, 0, 0], count: 3)
        for k in 0..<3 {
            let idx = order[k]
            S[k] = max(0, eig[idx]).squareRoot()
            Vcols[k] = [V[idx], V[3 + idx], V[6 + idx]]
        }
        // U columns = H v_i / s_i
        var Ucols = [[Double]](repeating: [0, 0, 0], count: 3)
        for k in 0..<3 where S[k] > 1e-12 {
            let v = Vcols[k]
            let hv = [
                H[0] * v[0] + H[1] * v[1] + H[2] * v[2],
                H[3] * v[0] + H[4] * v[1] + H[5] * v[2],
                H[6] * v[0] + H[7] * v[1] + H[8] * v[2]
            ]
            Ucols[k] = [hv[0] / S[k], hv[1] / S[k], hv[2] / S[k]]
        }
        // Orthonormalize columns of U for numerical stability.
        Ucols[0] = normalize3(Ucols[0])
        Ucols[1] = normalize3(sub3(Ucols[1], scale3(Ucols[0], dot3(Ucols[0], Ucols[1]))))
        if S[2] > 1e-10 {
            Ucols[2] = normalize3(sub3(Ucols[2],
                                      add3(scale3(Ucols[0], dot3(Ucols[0], Ucols[2])),
                                           scale3(Ucols[1], dot3(Ucols[1], Ucols[2])))))
        } else {
            Ucols[2] = cross3(Ucols[0], Ucols[1])
        }
        // Ensure right-handed columns; adjust U2 to match sign of det(H)... use cross with original sign.
        let crossU = cross3(Ucols[0], Ucols[1])
        if dot3(crossU, Ucols[2]) < 0 {
            // Keep U2 as is; the reflection is handled by Procrustes determinant.
        }
        var Umat = [Double](repeating: 0, count: 9)
        var Vmat = [Double](repeating: 0, count: 9)
        for k in 0..<3 {
            for r in 0..<3 {
                Umat[r * 3 + k] = Ucols[k][r]
                Vmat[r * 3 + k] = Vcols[k][r]
            }
        }
        return SVD3(U: Umat, S: S, V: Vmat)
    }

    static func normalize3(_ a: [Double]) -> [Double] {
        let n = (a[0] * a[0] + a[1] * a[1] + a[2] * a[2]).squareRoot()
        guard n > 1e-15 else { return [1, 0, 0] }
        return [a[0] / n, a[1] / n, a[2] / n]
    }
    static func dot3(_ a: [Double], _ b: [Double]) -> Double {
        a[0] * b[0] + a[1] * b[1] + a[2] * b[2]
    }
    static func sub3(_ a: [Double], _ b: [Double]) -> [Double] {
        [a[0] - b[0], a[1] - b[1], a[2] - b[2]]
    }
    static func add3(_ a: [Double], _ b: [Double]) -> [Double] {
        [a[0] + b[0], a[1] + b[1], a[2] + b[2]]
    }
    static func scale3(_ a: [Double], _ s: Double) -> [Double] {
        [a[0] * s, a[1] * s, a[2] * s]
    }
    static func cross3(_ a: [Double], _ b: [Double]) -> [Double] {
        [a[1] * b[2] - a[2] * b[1],
         a[2] * b[0] - a[0] * b[2],
         a[0] * b[1] - a[1] * b[0]]
    }

    static func orthonormalize(_ R: [Double]) -> [Double]? {
        guard let svd = svd3x3(R) else { return nil }
        let UVt = RotationPanoramaGeometry.mul(svd.U, RotationPanoramaGeometry.transpose(svd.V))
        let det = RotationPanoramaGeometry.determinant(UVt)
        var U = svd.U
        if det < 0 {
            U[2] = -U[2]; U[5] = -U[5]; U[8] = -U[8]
        }
        return RotationPanoramaGeometry.mul(U, RotationPanoramaGeometry.transpose(svd.V))
    }

    // MARK: - Rodrigues exp map

    static func expMap(_ omega: SIMD3<Double>) -> [Double] {
        let theta = (omega.x * omega.x + omega.y * omega.y + omega.z * omega.z).squareRoot()
        let K: [Double] = [0, -omega.z, omega.y,
                           omega.z, 0, -omega.x,
                           -omega.y, omega.x, 0]
        if theta < 1e-12 {
            // I + K
            return [1 + K[0], K[1], K[2],
                    K[3], 1 + K[4], K[5],
                    K[6], K[7], 1 + K[8]]
        }
        let a = sin(theta) / theta
        let b = (1.0 - cos(theta)) / (theta * theta)
        let K2 = RotationPanoramaGeometry.mul(K, K)
        var R = [Double](repeating: 0, count: 9)
        for i in 0..<9 {
            let identityPart: Double = (i % 4 == 0) ? 1.0 : 0.0
            R[i] = identityPart + a * K[i] + b * K2[i]
        }
        return R
    }

    // MARK: - Pair LM

    static func pairResidual(pa: SIMD2<Double>, pb: SIMD2<Double>, R: [Double],
                             wA: Int, hA: Int, wB: Int, hB: Int,
                             fA: Double, fB: Double, k: Double) -> SIMD2<Double> {
        let fa = max(1e-9, fA * k)
        let fb = max(1e-9, fB * k)
        let x = (Double(pa.x) - Double(wA) / 2.0) / fa
        let y = (Double(pa.y) - Double(hA) / 2.0) / fa
        let len = (x * x + y * y + 1.0).squareRoot()
        let ra = SIMD3<Double>(x / len, y / len, 1.0 / len)
        let rb = RotationPanoramaGeometry.mulVec(R, ra)
        let z = rb.z > 1e-9 ? rb.z : 1e-9
        let u = fb * rb.x / z + Double(wB) / 2.0
        let v = fb * rb.y / z + Double(hB) / 2.0
        return SIMD2<Double>(u - Double(pb.x), v - Double(pb.y))
    }

    static func pairCost(R: [Double], delta: Double,
                         pointsA: [SIMD2<Double>], pointsB: [SIMD2<Double>],
                         wA: Int, hA: Int, wB: Int, hB: Int,
                         fA: Double, fB: Double, refineFocal: Bool) -> Double {
        let k = refineFocal ? exp(delta) : 1.0
        var cost = 0.0
        for i in 0..<pointsA.count {
            let r = pairResidual(pa: pointsA[i], pb: pointsB[i], R: R,
                                 wA: wA, hA: hA, wB: wB, hB: hB, fA: fA, fB: fB, k: k)
            let norm = (r.x * r.x + r.y * r.y).squareRoot()
            if norm <= 2.0 {
                cost += 0.5 * norm * norm
            } else {
                cost += 2.0 * (norm - 1.0)
            }
        }
        return cost
    }

    static func pairLM(R: [Double], delta: Double,
                       pointsA: [SIMD2<Double>], pointsB: [SIMD2<Double>],
                       wA: Int, hA: Int, wB: Int, hB: Int,
                       fA: Double, fB: Double, refineFocal: Bool,
                       deltaOut: inout Double,
                       cancellation: PanoramaCancellation) -> [Double] {
        let P = refineFocal ? 4 : 3
        var curR = R
        var curDelta = delta
        var lambda = 1e-3
        let eps = 1e-6
        var curCost = pairCost(R: curR, delta: curDelta, pointsA: pointsA, pointsB: pointsB,
                               wA: wA, hA: hA, wB: wB, hB: hB, fA: fA, fB: fB,
                               refineFocal: refineFocal)
        for _ in 0..<30 {
            if (try? cancellation.check()) == nil { break }
            var A = [[Double]](repeating: [Double](repeating: 0, count: P), count: P)
            var g = [Double](repeating: 0, count: P)
            for idx in 0..<pointsA.count {
                let pa = pointsA[idx], pb = pointsB[idx]
                let k = refineFocal ? exp(curDelta) : 1.0
                let r = pairResidual(pa: pa, pb: pb, R: curR, wA: wA, hA: hA, wB: wB, hB: hB,
                                     fA: fA, fB: fB, k: k)
                let rn = (r.x * r.x + r.y * r.y).squareRoot()
                let hw = rn <= 2.0 ? 1.0 : 2.0 / max(rn, 1e-12)
                var J = [[Double]](repeating: [Double](repeating: 0, count: 2), count: P)
                for p in 0..<3 {
                    var wp = SIMD3<Double>(0, 0, 0)
                    var wm = SIMD3<Double>(0, 0, 0)
                    switch p {
                    case 0: wp.x = eps; wm.x = -eps
                    case 1: wp.y = eps; wm.y = -eps
                    default: wp.z = eps; wm.z = -eps
                    }
                    let Rp = RotationPanoramaGeometry.mul(expMap(wp), curR)
                    let Rm = RotationPanoramaGeometry.mul(expMap(wm), curR)
                    let rp = pairResidual(pa: pa, pb: pb, R: Rp, wA: wA, hA: hA, wB: wB, hB: hB,
                                          fA: fA, fB: fB, k: k)
                    let rm = pairResidual(pa: pa, pb: pb, R: Rm, wA: wA, hA: hA, wB: wB, hB: hB,
                                          fA: fA, fB: fB, k: k)
                    J[p][0] = (rp.x - rm.x) / (2 * eps)
                    J[p][1] = (rp.y - rm.y) / (2 * eps)
                }
                if refineFocal {
                    let rp = pairResidual(pa: pa, pb: pb, R: curR, wA: wA, hA: hA, wB: wB, hB: hB,
                                          fA: fA, fB: fB, k: exp(curDelta + eps))
                    let rm = pairResidual(pa: pa, pb: pb, R: curR, wA: wA, hA: hA, wB: wB, hB: hB,
                                          fA: fA, fB: fB, k: exp(curDelta - eps))
                    J[3][0] = (rp.x - rm.x) / (2 * eps)
                    J[3][1] = (rp.y - rm.y) / (2 * eps)
                }
                for i in 0..<P {
                    let ji = J[i]
                    g[i] += hw * (ji[0] * r.x + ji[1] * r.y)
                    for j in 0..<P {
                        let jj = J[j]
                        A[i][j] += hw * (ji[0] * jj[0] + ji[1] * jj[1])
                    }
                }
            }
            var Ad = A
            var rhs = [Double](repeating: 0, count: P)
            for i in 0..<P {
                Ad[i][i] += lambda * max(Ad[i][i], 1e-12) + 1e-12
                rhs[i] = -g[i]
            }
            guard let step = solveLinearGeneral(Ad, rhs) else {
                lambda *= 10
                continue
            }
            let maxStep = step.map { abs($0) }.max() ?? 0
            let inc = SIMD3<Double>(step[0], step[1], step[2])
            let candR = RotationPanoramaGeometry.mul(expMap(inc), curR)
            let candDelta = refineFocal ? curDelta + step[3] : curDelta
            let candCost = pairCost(R: candR, delta: candDelta, pointsA: pointsA, pointsB: pointsB,
                                    wA: wA, hA: hA, wB: wB, hB: hB, fA: fA, fB: fB,
                                    refineFocal: refineFocal)
            if candCost.isFinite && candCost <= curCost {
                let rel = (curCost - candCost) / max(curCost, 1e-12)
                curR = candR
                curDelta = candDelta
                curCost = candCost
                lambda = max(lambda * 0.3, 1e-12)
                if maxStep < 1e-9 || rel < 1e-10 { break }
            } else {
                lambda *= 10
                if !lambda.isFinite || lambda > 1e12 { break }
            }
        }
        deltaOut = refineFocal ? curDelta : 0.0
        return curR
    }

    // MARK: - Global LM

    static func pointResidual(pa: SIMD2<Double>, pb: SIMD2<Double>, a: Int, b: Int,
                              R: [[Double]], fA: Double, fB: Double,
                              wA: Int, hA: Int, wB: Int, hB: Int) -> SIMD2<Double> {
        let x = (Double(pa.x) - Double(wA) / 2.0) / max(1e-9, fA)
        let y = (Double(pa.y) - Double(hA) / 2.0) / max(1e-9, fA)
        let len = (x * x + y * y + 1.0).squareRoot()
        let ra = SIMD3<Double>(x / len, y / len, 1.0 / len)
        let dw = RotationPanoramaGeometry.mulVec(R[a], ra)
        let db = RotationPanoramaGeometry.mulTransposeVec(R[b], dw)
        let z = db.z > 1e-9 ? db.z : 1e-9
        let u = fB * db.x / z + Double(wB) / 2.0
        let v = fB * db.y / z + Double(hB) / 2.0
        return SIMD2<Double>(u - Double(pb.x), v - Double(pb.y))
    }

    static func globalCost(records: [PairRecord], R: [[Double]], baseF: [Double], logK: Double,
                           w: [Int], h: [Int]) -> Double {
        let kScale = exp(logK)
        var cost = 0.0
        for rec in records {
            let a = rec.match.a, b = rec.match.b
            let fa = baseF[a] * kScale, fb = baseF[b] * kScale
            for (pa, pb) in rec.points {
                let r = pointResidual(pa: pa, pb: pb, a: a, b: b, R: R,
                                      fA: fa, fB: fb, wA: w[a], hA: h[a], wB: w[b], hB: h[b])
                let norm = (r.x * r.x + r.y * r.y).squareRoot()
                if norm <= 2.0 { cost += 0.5 * norm * norm } else { cost += 2.0 * (norm - 1.0) }
            }
        }
        return cost
    }

    struct GlobalLMResult {
        var R: [[Double]]
        var logK: Double
    }

    static func runGlobalLM(records: [PairRecord], baseF: [Double],
                            initialR: [[Double]], initialLogK: Double,
                            optimizeFocal: Bool, w: [Int], h: [Int],
                            focalLogBound: Double?,
                            cancellation: PanoramaCancellation) throws -> GlobalLMResult {
        let n = baseF.count
        let P = 3 * (n - 1) + (optimizeFocal ? 1 : 0)
        var R = initialR
        // 固定规范：帧 0 为单位阵。
        R[0] = RotationPanoramaGeometry.identity()
        let logBound: Double? = (optimizeFocal && focalLogBound != nil && focalLogBound!.isFinite)
            ? abs(focalLogBound!) : nil
        var logK = initialLogK
        if let bound = logBound {
            logK = min(bound, max(-bound, logK))
        }
        var lambda = 1e-3
        let eps = 1e-6
        var curCost = globalCost(records: records, R: R, baseF: baseF, logK: logK, w: w, h: h)
        guard curCost.isFinite else { throw PanoramaFailure("全局优化初始代价无效") }

        if P == 0 {
            return GlobalLMResult(R: R, logK: logK)
        }

        for _ in 0..<50 {
            try cancellation.check()
            var A = [[Double]](repeating: [Double](repeating: 0, count: P), count: P)
            var g = [Double](repeating: 0, count: P)
            let kScale = exp(logK)
            for rec in records {
                let a = rec.match.a, b = rec.match.b
                let fa = baseF[a] * kScale, fb = baseF[b] * kScale
                let hasA = a > 0
                let hasB = b > 0
                var idxList: [Int] = []
                if hasA { idxList.append(contentsOf: [3 * (a - 1), 3 * (a - 1) + 1, 3 * (a - 1) + 2]) }
                if hasB { idxList.append(contentsOf: [3 * (b - 1), 3 * (b - 1) + 1, 3 * (b - 1) + 2]) }
                if optimizeFocal { idxList.append(P - 1) }
                for (pa, pb) in rec.points {
                    let r = pointResidual(pa: pa, pb: pb, a: a, b: b, R: R,
                                          fA: fa, fB: fb, wA: w[a], hA: h[a], wB: w[b], hB: h[b])
                    let rn = (r.x * r.x + r.y * r.y).squareRoot()
                    let hw = rn <= 2.0 ? 1.0 : 2.0 / max(rn, 1e-12)
                    var cols = [[Double]](repeating: [0, 0], count: idxList.count)
                    for (ci, pidx) in idxList.enumerated() {
                        let rp: SIMD2<Double>
                        let rm: SIMD2<Double>
                        if pidx == P - 1 && optimizeFocal {
                            rp = pointResidual(pa: pa, pb: pb, a: a, b: b, R: R,
                                               fA: baseF[a] * exp(logK + eps),
                                               fB: baseF[b] * exp(logK + eps),
                                               wA: w[a], hA: h[a], wB: w[b], hB: h[b])
                            rm = pointResidual(pa: pa, pb: pb, a: a, b: b, R: R,
                                               fA: baseF[a] * exp(logK - eps),
                                               fB: baseF[b] * exp(logK - eps),
                                               wA: w[a], hA: h[a], wB: w[b], hB: h[b])
                        } else {
                            let frame = pidx / 3 + 1
                            let axis = pidx % 3
                            var wp = SIMD3<Double>(0, 0, 0)
                            var wm = SIMD3<Double>(0, 0, 0)
                            switch axis {
                            case 0: wp.x = eps; wm.x = -eps
                            case 1: wp.y = eps; wm.y = -eps
                            default: wp.z = eps; wm.z = -eps
                            }
                            let Rp = RotationPanoramaGeometry.mul(expMap(wp), R[frame])
                            let Rm = RotationPanoramaGeometry.mul(expMap(wm), R[frame])
                            var RpAll = R
                            var RmAll = R
                            RpAll[frame] = Rp
                            RmAll[frame] = Rm
                            rp = pointResidual(pa: pa, pb: pb, a: a, b: b, R: RpAll,
                                               fA: fa, fB: fb, wA: w[a], hA: h[a], wB: w[b], hB: h[b])
                            rm = pointResidual(pa: pa, pb: pb, a: a, b: b, R: RmAll,
                                               fA: fa, fB: fb, wA: w[a], hA: h[a], wB: w[b], hB: h[b])
                        }
                        cols[ci][0] = (rp.x - rm.x) / (2 * eps)
                        cols[ci][1] = (rp.y - rm.y) / (2 * eps)
                    }
                    for i in 0..<idxList.count {
                        let pi = idxList[i]
                        let ci = cols[i]
                        g[pi] += hw * (ci[0] * r.x + ci[1] * r.y)
                        for j in 0..<idxList.count {
                            let pj = idxList[j]
                            let cj = cols[j]
                            A[pi][pj] += hw * (ci[0] * cj[0] + ci[1] * cj[1])
                        }
                    }
                }
            }
            for i in 0..<P {
                A[i][i] += lambda * max(A[i][i], 1e-12) + 1e-12
            }
            let rhs = g.map { -$0 }
            let step = try choleskySolve(A, rhs)
            let maxStep = step.map { abs($0) }.max() ?? 0
            var candR = R
            for frame in 1..<n {
                let wi = 3 * (frame - 1)
                let inc = SIMD3<Double>(step[wi], step[wi + 1], step[wi + 2])
                candR[frame] = RotationPanoramaGeometry.mul(expMap(inc), R[frame])
            }
            var candLogK = optimizeFocal ? logK + step[P - 1] : logK
            if let bound = logBound {
                // 在优化里投影回约束区间，再计算 cost / 收敛。
                candLogK = min(bound, max(-bound, candLogK))
            }
            guard candLogK.isFinite, candLogK > -10, candLogK < 10 else {
                lambda *= 10
                continue
            }
            let candCost = globalCost(records: records, R: candR, baseF: baseF, logK: candLogK,
                                      w: w, h: h)
            if candCost.isFinite && candCost <= curCost {
                let rel = (curCost - candCost) / max(curCost, 1e-12)
                R = candR
                logK = candLogK
                curCost = candCost
                lambda = max(lambda * 0.3, 1e-12)
                if maxStep < 1e-9 || rel < 1e-10 { break }
            } else {
                lambda *= 10
                if !lambda.isFinite || lambda > 1e12 { break }
            }
        }
        guard curCost.isFinite else { throw PanoramaFailure("全局优化失败") }
        return GlobalLMResult(R: R, logK: logK)
    }

    static func choleskySolve(_ inputA: [[Double]], _ b: [Double]) throws -> [Double] {
        let n = b.count
        var L = [[Double]](repeating: [Double](repeating: 0, count: n), count: n)
        for i in 0..<n {
            for j in 0...i {
                var sum = inputA[i][j]
                if j > 0 {
                    for k in 0..<j {
                        sum -= L[i][k] * L[j][k]
                    }
                }
                if i == j {
                    guard sum.isFinite, sum > 0 else {
                        throw PanoramaFailure("全局正规方程 Cholesky 分解失败")
                    }
                    L[i][i] = sum.squareRoot()
                } else {
                    L[i][j] = sum / L[j][j]
                }
            }
        }
        var y = [Double](repeating: 0, count: n)
        for i in 0..<n {
            var sum = b[i]
            if i > 0 {
                for k in 0..<i { sum -= L[i][k] * y[k] }
            }
            y[i] = sum / L[i][i]
        }
        var x = [Double](repeating: 0, count: n)
        var i = n - 1
        while i >= 0 {
            var sum = y[i]
            if i + 1 < n {
                for k in (i + 1)..<n { sum -= L[k][i] * x[k] }
            }
            x[i] = sum / L[i][i]
            i -= 1
        }
        guard x.allSatisfy({ $0.isFinite }) else {
            throw PanoramaFailure("全局正规方程解无效")
        }
        return x
    }

    static func solveLinearGeneral(_ inputA: [[Double]], _ inputB: [Double]) -> [Double]? {
        let n = inputB.count
        var A = inputA
        var b = inputB
        for col in 0..<n {
            var pivot = col
            var maxVal = abs(A[col][col])
            for row in (col + 1)..<n {
                let v = abs(A[row][col])
                if v > maxVal { maxVal = v; pivot = row }
            }
            if maxVal < 1e-14 { return nil }
            if pivot != col {
                A.swapAt(pivot, col)
                b.swapAt(pivot, col)
            }
            let diag = A[col][col]
            for row in (col + 1)..<n {
                let factor = A[row][col] / diag
                if factor == 0 { continue }
                for k in col..<n { A[row][k] -= factor * A[col][k] }
                b[row] -= factor * b[col]
            }
        }
        var x = [Double](repeating: 0, count: n)
        var i = n - 1
        while i >= 0 {
            var sum = b[i]
            for k in (i + 1)..<n { sum -= A[i][k] * x[k] }
            guard abs(A[i][i]) > 1e-15 else { return nil }
            x[i] = sum / A[i][i]
            i -= 1
        }
        return x.allSatisfy({ $0.isFinite }) ? x : nil
    }

    // MARK: - Utility

    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 0 {
            return 0.5 * (sorted[mid - 1] + sorted[mid])
        }
        return sorted[mid]
    }

    struct DSU {
        var parent: [Int]
        var rank: [Int]
        init(count: Int) {
            parent = Array(0..<count)
            rank = [Int](repeating: 0, count: count)
        }
        mutating func find(_ x: Int) -> Int {
            var r = x
            while parent[r] != r { r = parent[r] }
            var c = x
            while parent[c] != c {
                let next = parent[c]
                parent[c] = r
                c = next
            }
            return r
        }
        mutating func union(_ a: Int, _ b: Int) -> Bool {
            let ra = find(a), rb = find(b)
            if ra == rb { return false }
            if rank[ra] < rank[rb] { parent[ra] = rb }
            else if rank[ra] > rank[rb] { parent[rb] = ra }
            else { parent[rb] = ra; rank[ra] += 1 }
            return true
        }
    }
}
