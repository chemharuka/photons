import Foundation
import CoreGraphics
import CoreImage
import ImageIO

// 782 — 旋转全景引擎：解码 → 配准 → 接缝/曝光 → 线性域合成。
// 坐标与数学约定见 RotationPanoramaGeometry.swift 首屏；本文件所有几何调用都使用同一套公式。
// 公式形式参考 Hugin/libpano13 的数学（独立重写，未复制 GPL 代码）。

public struct RotationPanoramaOptions: Equatable, Sendable {
    public var projection: RotationPanoramaProjection = .perspective
    public var refineFocal: Bool = true
    /// 所有源焦距均来自 EXIF 时，全局 logK 的约束半径（默认 ±log(1.05)，即 hfov ±5%）。
    public var focalRefineMaxLogDelta: Double = log(1.05)
    public var matchExposure: Bool = true
    public var seamSoftness: Double = 16.0
    public var outputScale: Double = 1.0
    public var workLongSide: Int = 1600
    public var assumedHFOVDegrees: Double? = nil
    public var focal35mmOverride: Double? = nil
    public var maxFrames: Int = 16
    public var knownPoses: [RotationPose]? = nil
    public var knownCanvas: RotationPanoramaCanvas? = nil

    public init() {}
}

public final class RotationPanoramaPlan {
    public let sources: [RotationPanoramaSource]
    public let poses: [RotationPose]
    public let canvas: RotationPanoramaCanvas
    public let options: RotationPanoramaOptions
    public let maskWidth: Int
    public let maskHeight: Int
    public let blendMasks: [Data]
    public let ownership: [Int16]
    public let exposureGains: [Double]
    public let channelGains: [[Double]]
    public let registrationMedianResidual: Double
    public let registrationRMSPixels: Double

    init(sources: [RotationPanoramaSource], poses: [RotationPose], canvas: RotationPanoramaCanvas,
         options: RotationPanoramaOptions, maskWidth: Int, maskHeight: Int,
         blendMasks: [Data], ownership: [Int16], exposureGains: [Double],
         channelGains: [[Double]],
         registrationMedianResidual: Double, registrationRMSPixels: Double) {
        self.sources = sources
        self.poses = poses
        self.canvas = canvas
        self.options = options
        self.maskWidth = maskWidth
        self.maskHeight = maskHeight
        self.blendMasks = blendMasks
        self.ownership = ownership
        self.exposureGains = exposureGains
        self.channelGains = channelGains
        self.registrationMedianResidual = registrationMedianResidual
        self.registrationRMSPixels = registrationRMSPixels
    }
}

struct PanoramaBlendModel {
    let maskWidth: Int
    let maskHeight: Int
    let blendMasks: [Data]
    let ownership: [Int16]
    let exposureGains: [Double]
    let channelGains: [[Double]]
}

public final class RotationPanoramaEngine {
    public static let linearSpace: CGColorSpace = PanoramaEngine.linearSpace

    public init() {}

    private static let unpremultiplyKernel: CIColorKernel = {
        let source = """
        kernel vec4 photonsUnpremultiply(__sample s) {
            if (s.a > 0.0) {
                return vec4(s.rgb / s.a, 1.0);
            }
            return vec4(0.0, 0.0, 0.0, 0.0);
        }
        """
        guard let kernel = CIColorKernel(source: source) else {
            fatalError("无法编译全景反预乘 kernel")
        }
        return kernel
    }()

    public static func unpremultiplied(_ image: CIImage) -> CIImage {
        guard let output = unpremultiplyKernel.apply(extent: image.extent, arguments: [image]) else {
            return image
        }
        return output
    }

    // MARK: - Internal decoded frame

    struct WorkingFrame {
        let width: Int
        let height: Int
        let rgba: [Float]
    }

    func makeContext() -> CIContext {
        CIContext(options: [.workingColorSpace: Self.linearSpace,
                            .cacheIntermediates: false])
    }

    func workDimensions(source: RotationPanoramaSource, workLongSide: Int) -> (Int, Int) {
        let long = min(2048, max(512, workLongSide))
        let scale = min(1.0, Double(long) / Double(max(source.width, source.height)))
        let w = max(1, Int((Double(source.width) * scale).rounded()))
        let h = max(1, Int((Double(source.height) * scale).rounded()))
        return (w, h)
    }

    // MARK: - Decode

    func decodeCIImage(source: RotationPanoramaSource) throws -> CIImage {
        try source.checkUnchanged()
        let name = source.url.lastPathComponent
        let freshURL = URL(fileURLWithPath: source.url.path)
        let decoded: CIImage
        if source.isRAW {
            guard let filter = CIRAWFilter(imageURL: freshURL) else {
                throw PanoramaFailure("无法解码 RAW：\(name)")
            }
            filter.exposure = 0
            filter.boostAmount = 0
            filter.boostShadowAmount = 0
            filter.isGamutMappingEnabled = false
            if filter.isLensCorrectionSupported {
                filter.isLensCorrectionEnabled = false
            }
            if filter.isSharpnessSupported {
                filter.sharpnessAmount = 0
            }
            if filter.isLuminanceNoiseReductionSupported {
                filter.luminanceNoiseReductionAmount = 0
            }
            if filter.isColorNoiseReductionSupported {
                filter.colorNoiseReductionAmount = 0
            }
            if filter.isLocalToneMapSupported {
                filter.localToneMapAmount = 0
            }
            if filter.isContrastSupported {
                filter.contrastAmount = 0
            }
            if filter.isDetailSupported {
                filter.detailAmount = 0
            }
            if filter.isMoireReductionSupported {
                filter.moireReductionAmount = 0
            }
            if filter.isDespeckleSupported {
                filter.despeckleAmount = 0
            }
            guard let output = filter.outputImage else {
                throw PanoramaFailure("无法解码 RAW：\(name)")
            }
            decoded = output
        } else {
            guard let image = CIImage(contentsOf: freshURL, options: [.applyOrientationProperty: true]) else {
                throw PanoramaFailure("无法读取源图：\(name)")
            }
            decoded = image
        }
        let extent = decoded.extent
        guard extent.width.isFinite, extent.height.isFinite, extent.width > 0, extent.height > 0 else {
            throw PanoramaFailure("源图尺寸无效：\(name)")
        }
        if extent.origin == .zero { return decoded }
        return decoded.transformed(by: CGAffineTransform(translationX: -extent.origin.x,
                                                         y: -extent.origin.y))
    }

    /// 渲染为 RGBAf（场景线性）。CIContext.render(toBitmap:) 输出顶行优先，无需翻转。
    func renderRGBAF(image: CIImage, targetWidth: Int, targetHeight: Int,
                             context: CIContext) -> [Float] {
        var img = image
        let extent = img.extent
        let sx = Double(targetWidth) / Double(extent.width)
        let sy = Double(targetHeight) / Double(extent.height)
        if abs(sx - 1.0) > 1e-6 || abs(sy - 1.0) > 1e-6 {
            img = img.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        }
        var values = [Float](repeating: 0, count: targetWidth * targetHeight * 4)
        values.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            context.render(img, toBitmap: base, rowBytes: targetWidth * 16,
                           bounds: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight),
                           format: .RGBAf, colorSpace: Self.linearSpace)
        }
        return values
    }

    private func decodeWorkFrames(sources: [RotationPanoramaSource],
                                  options: RotationPanoramaOptions,
                                  cancellation: PanoramaCancellation,
                                  progress: PanoramaEngine.Progress) throws -> [WorkingFrame] {
        let context = makeContext()
        var frames: [WorkingFrame] = []
        frames.reserveCapacity(sources.count)
        for (i, source) in sources.enumerated() {
            try cancellation.check()
            progress("解码 \(i + 1)/\(sources.count)")
            let image = try decodeCIImage(source: source)
            let (w, h) = workDimensions(source: source, workLongSide: options.workLongSide)
            let rgba = renderRGBAF(image: image, targetWidth: w, targetHeight: h, context: context)
            frames.append(WorkingFrame(width: w, height: h, rgba: rgba))
        }
        return frames
    }

    func makeGrayRaster(frame: WorkingFrame) -> RotationGrayRaster {
        let count = frame.width * frame.height
        var values = [Double](repeating: 0, count: count)
        frame.rgba.withUnsafeBufferPointer { buf in
            var idx = 0
            for i in 0..<count {
                let base = i * 4
                let r = Double(max(0, buf[base]))
                let g = Double(max(0, buf[base + 1]))
                let b = Double(max(0, buf[base + 2]))
                let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                values[idx] = luma > 0 ? luma.squareRoot() : 0
                idx += 1
            }
        }
        return RotationGrayRaster(width: frame.width, height: frame.height, values: values)
    }

    // MARK: - analyze / plan

    public func analyze(urls: [URL], options: RotationPanoramaOptions = .init(),
                        cancellation: PanoramaCancellation = .init(),
                        progress: PanoramaEngine.Progress = { _ in }) throws -> RotationPanoramaPlan {
        try cancellation.check()
        guard urls.count >= 2 else {
            throw PanoramaFailure("旋转全景至少需要 2 帧")
        }
        guard urls.count <= options.maxFrames else {
            throw PanoramaFailure("帧数超过上限 \(options.maxFrames)")
        }
        var sources: [RotationPanoramaSource] = []
        sources.reserveCapacity(urls.count)
        for url in urls {
            try cancellation.check()
            let source = try RotationPanoramaSource.read(url: url,
                                                         focal35mmOverride: options.focal35mmOverride,
                                                         assumedHFOVDegrees: options.assumedHFOVDegrees ?? 50)
            sources.append(source)
        }
        let workFrames = try decodeWorkFrames(sources: sources, options: options,
                                              cancellation: cancellation, progress: progress)
        try cancellation.check()
        let poses: [RotationPose]
        var medianResidual = 0.0
        var rmsResidual = 0.0
        if let known = options.knownPoses {
            guard known.count == sources.count else {
                throw PanoramaFailure("已知位姿数量与源图不一致")
            }
            for pose in known { try pose.validate() }
            poses = known
        } else {
            let grays = workFrames.map { makeGrayRaster(frame: $0) }
            let result = try RotationPanoramaRegistration.register(sources: sources,
                                                                   gray: grays,
                                                                   options: options,
                                                                   cancellation: cancellation,
                                                                   progress: progress)
            poses = result.poses
            medianResidual = result.medianResidualPixels
            rmsResidual = result.rmsResidualPixels
        }
        try cancellation.check()
        progress("拟合画布")
        let canvas: RotationPanoramaCanvas
        if let known = options.knownCanvas {
            canvas = known
        } else {
            canvas = try RotationPanoramaGeometry.fitCanvas(sources: sources, poses: poses,
                                                            projection: options.projection,
                                                            outputScale: options.outputScale)
        }
        return try finishPlan(sources: sources, poses: poses, canvas: canvas, options: options,
                              workFrames: workFrames, cancellation: cancellation,
                              progress: progress, medianResidual: medianResidual,
                              rmsResidual: rmsResidual)
    }

    public func plan(sources: [RotationPanoramaSource], poses: [RotationPose],
                     projection: RotationPanoramaProjection,
                     options: RotationPanoramaOptions = .init(),
                     cancellation: PanoramaCancellation = .init(),
                     progress: PanoramaEngine.Progress = { _ in }) throws -> RotationPanoramaPlan {
        try cancellation.check()
        guard sources.count == poses.count, !sources.isEmpty else {
            throw PanoramaFailure("源与位姿数量不一致")
        }
        for pose in poses { try pose.validate() }
        let workFrames = try decodeWorkFrames(sources: sources, options: options,
                                              cancellation: cancellation, progress: progress)
        try cancellation.check()
        let canvas: RotationPanoramaCanvas
        if let known = options.knownCanvas {
            canvas = known
        } else {
            canvas = try RotationPanoramaGeometry.fitCanvas(sources: sources, poses: poses,
                                                            projection: projection,
                                                            outputScale: options.outputScale)
        }
        return try finishPlan(sources: sources, poses: poses, canvas: canvas, options: options,
                              workFrames: workFrames, cancellation: cancellation,
                              progress: progress, medianResidual: 0, rmsResidual: 0)
    }

    private func finishPlan(sources: [RotationPanoramaSource], poses: [RotationPose],
                            canvas: RotationPanoramaCanvas, options: RotationPanoramaOptions,
                            workFrames: [WorkingFrame],
                            cancellation: PanoramaCancellation,
                            progress: PanoramaEngine.Progress,
                            medianResidual: Double, rmsResidual: Double) throws -> RotationPanoramaPlan {
        guard canvas.width > 0, canvas.height > 0,
              Int64(canvas.width) * Int64(canvas.height) <= 600_000_000 else {
            throw PanoramaFailure("画布超过 6 亿像素上限：\(canvas.width)×\(canvas.height)")
        }
        progress("构建接缝")
        let model = try buildBlendModel(canvas: canvas, sources: sources, poses: poses,
                                        frames: workFrames, seamSoftness: options.seamSoftness,
                                        matchExposure: options.matchExposure,
                                        cancellation: cancellation)
        try cancellation.check()
        return RotationPanoramaPlan(sources: sources, poses: poses, canvas: canvas, options: options,
                                    maskWidth: model.maskWidth, maskHeight: model.maskHeight,
                                    blendMasks: model.blendMasks, ownership: model.ownership,
                                    exposureGains: model.exposureGains,
                                    channelGains: model.channelGains,
                                    registrationMedianResidual: medianResidual,
                                    registrationRMSPixels: rmsResidual)
    }

    // MARK: - Sampling helpers

    @inline(__always)
    func bilinearRGB(_ rgba: [Float], width: Int, height: Int,
                             x: Double, y: Double) -> (Float, Float, Float) {
        let fx = x - 0.5
        let fy = y - 0.5
        var x0 = 0, x1 = 0, y0 = 0, y1 = 0
        var tx = 0.0, ty = 0.0
        if fx <= 0 {
            x0 = 0; x1 = 0; tx = 0
        } else if fx >= Double(width - 1) {
            x0 = width - 1; x1 = width - 1; tx = 0
        } else {
            x0 = Int(fx); x1 = x0 + 1; tx = fx - Double(x0)
        }
        if fy <= 0 {
            y0 = 0; y1 = 0; ty = 0
        } else if fy >= Double(height - 1) {
            y0 = height - 1; y1 = height - 1; ty = 0
        } else {
            y0 = Int(fy); y1 = y0 + 1; ty = fy - Double(y0)
        }
        let i00 = (y0 * width + x0) * 4
        let i10 = (y0 * width + x1) * 4
        let i01 = (y1 * width + x0) * 4
        let i11 = (y1 * width + x1) * 4
        let w00 = Float((1 - tx) * (1 - ty))
        let w10 = Float(tx * (1 - ty))
        let w01 = Float((1 - tx) * ty)
        let w11 = Float(tx * ty)
        func comp(_ o: Int) -> Float {
            w00 * rgba[i00 + o] + w10 * rgba[i10 + o] + w01 * rgba[i01 + o] + w11 * rgba[i11 + o]
        }
        return (comp(0), comp(1), comp(2))
    }

    @inline(__always)
    private func clampedColorLuma(_ colors: [Float], _ index: Int) -> (Float, Float, Float, Float) {
        let base = index * 3
        let r = min(1, max(0, colors[base]))
        let g = min(1, max(0, colors[base + 1]))
        let b = min(1, max(0, colors[base + 2]))
        let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
        return (r, g, b, luma)
    }

    // MARK: - Masks / seam

    // MARK: - Blend model (masks + exposure + per-channel gain + low-frequency fields)

    func buildBlendModel(canvas: RotationPanoramaCanvas, sources: [RotationPanoramaSource],
                         poses: [RotationPose], frames: [WorkingFrame],
                         seamSoftness: Double, matchExposure: Bool,
                         cancellation: PanoramaCancellation) throws -> PanoramaBlendModel {
        let n = sources.count
        let maskScale = min(1.0, 1024.0 / Double(max(canvas.width, canvas.height)))
        let maskW = max(1, Int((Double(canvas.width) * maskScale).rounded()))
        let maskH = max(1, Int((Double(canvas.height) * maskScale).rounded()))
        let count = maskW * maskH
        var coverage = [UInt32](repeating: 0, count: count)
        var colors = [[Float]](repeating: [Float](repeating: 0, count: count * 3), count: n)
        let storeRaw = matchExposure && n > 1
        var rawColors = storeRaw
            ? [[Float]](repeating: [Float](repeating: 0, count: count * 3), count: n)
            : []
        var lumas = [[Float]](repeating: [Float](repeating: 0, count: count), count: n)
        var borderCosts = [[Float]](repeating: [Float](repeating: 0, count: count), count: n)

        for i in 0..<n {
            try cancellation.check()
            let source = sources[i]
            let pose = poses[i]
            let frame = frames[i]
            let srcW = Double(source.width), srcH = Double(source.height)
            let workScaleX = Double(frame.width) / srcW
            let workScaleY = Double(frame.height) / srcH
            let minDim = Double(min(source.width, source.height))
            let bit = UInt32(1) << UInt32(i)
            for my in 0..<maskH {
                let cy = (Double(my) + 0.5) / maskScale
                for mx in 0..<maskW {
                    let cx = (Double(mx) + 0.5) / maskScale
                    guard let sp = RotationPanoramaGeometry.sourcePoint(
                        forCanvasPoint: CGPoint(x: cx, y: cy), pose: pose,
                        source: source, canvas: canvas) else { continue }
                    let sx = Double(sp.x), sy = Double(sp.y)
                    if sx < 0 || sx > srcW || sy < 0 || sy > srcH { continue }
                    let idx = my * maskW + mx
                    coverage[idx] |= bit
                    let wx = sx * workScaleX
                    let wy = sy * workScaleY
                    let rgb = bilinearRGB(frame.rgba, width: frame.width, height: frame.height,
                                          x: wx, y: wy)
                    let r = rgb.0.isFinite ? max(0, rgb.0) : 0
                    let g = rgb.1.isFinite ? max(0, rgb.1) : 0
                    let b = rgb.2.isFinite ? max(0, rgb.2) : 0
                    let base = idx * 3
                    colors[i][base] = min(1, r)
                    colors[i][base + 1] = min(1, g)
                    colors[i][base + 2] = min(1, b)
                    if storeRaw {
                        rawColors[i][base] = r
                        rawColors[i][base + 1] = g
                        rawColors[i][base + 2] = b
                    }
                    let luma = 0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)
                    lumas[i][idx] = Float(luma.isFinite ? max(0, luma) : 0)
                    let edgeDist = min(min(sx, srcW - sx), min(sy, srcH - sy))
                    let d = edgeDist / minDim
                    borderCosts[i][idx] = Float(0.12 / (0.025 + d))
                }
            }
        }

        // Scalar luma exposure gains (existing algorithm; unchanged semantics).
        let exposureResult = solveExposureGains(coverage: coverage, lumas: lumas,
                                                maskWidth: maskW, maskHeight: maskH,
                                                frameCount: n, matchExposure: matchExposure)
        let exposureGains = exposureResult.gains
        let active = matchExposure && n > 1 && exposureResult.hasPairs

        // Active photometric path: per-channel gains.
        var channelGains = [[Double]](repeating: [1.0, 1.0, 1.0], count: n)
        if active {
            for c in 0..<3 {
                try cancellation.check()
                var pairs: [(i: Int, j: Int, weight: Double, m: Double)] = []
                for i in 0..<n {
                    for j in (i + 1)..<n {
                        let bits = (UInt32(1) << UInt32(i)) | (UInt32(1) << UInt32(j))
                        var samples: [Double] = []
                        var y = 0
                        while y < maskH {
                            var x = 0
                            while x < maskW {
                                let idx = y * maskW + x
                                if (coverage[idx] & bits) == bits {
                                    let base = idx * 3 + c
                                    let rawI = Double(rawColors[i][base])
                                    let rawJ = Double(rawColors[j][base])
                                    if rawI > 1e-5 && rawJ > 1e-5 {
                                        let ci = min(16.0, max(1e-5, rawI))
                                        let cj = min(16.0, max(1e-5, rawJ))
                                        samples.append(log(ci / cj))
                                    }
                                }
                                x += 5
                            }
                            y += 5
                        }
                        if samples.count < 30 { continue }
                        let m = RotationPanoramaRegistration.median(samples)
                        pairs.append((i, j, Double(samples.count), m))
                    }
                }
                guard !pairs.isEmpty else {
                    for i in 0..<n { channelGains[i][c] = exposureGains[i] }
                    continue
                }
                let dim = n - 1
                var A = [[Double]](repeating: [Double](repeating: 0, count: dim), count: dim)
                var b = [Double](repeating: 0, count: dim)
                for pair in pairs {
                    let wgt = pair.weight
                    let m = pair.m
                    if pair.i > 0 {
                        A[pair.i - 1][pair.i - 1] += wgt
                        b[pair.i - 1] -= wgt * m
                    }
                    if pair.j > 0 {
                        A[pair.j - 1][pair.j - 1] += wgt
                        b[pair.j - 1] += wgt * m
                    }
                    if pair.i > 0 && pair.j > 0 {
                        A[pair.i - 1][pair.j - 1] -= wgt
                        A[pair.j - 1][pair.i - 1] -= wgt
                    }
                }
                guard let solution = solveLinearSystem(A, b) else {
                    for i in 0..<n { channelGains[i][c] = exposureGains[i] }
                    continue
                }
                let lower = log(0.25)
                let upper = log(4.0)
                channelGains[0][c] = 1.0
                for v in 1..<n {
                    let g = min(upper, max(lower, solution[v - 1]))
                    channelGains[v][c] = exp(g)
                }
            }
            channelGains[0] = [1.0, 1.0, 1.0]
        }

        // Active photometric path: normalized illumination and colors.
        var normalizedColors: [[Float]] = []
        if active {
            let r0 = max(4, min(48, Int((0.025 * Double(max(maskW, maskH))).rounded())))
            var lf0 = [[Float]](repeating: [Float](repeating: 0, count: count), count: n)
            for i in 0..<n {
                try cancellation.check()
                let bit = UInt32(1) << UInt32(i)
                let g = channelGains[i]
                var cov = [Float](repeating: 0, count: count)
                var data = [Float](repeating: 0, count: count)
                for p in 0..<count where (coverage[p] & bit) != 0 {
                    cov[p] = 1
                    let base = p * 3
                    let r = g[0] * min(16.0, max(1e-5, Double(rawColors[i][base])))
                    let gg = g[1] * min(16.0, max(1e-5, Double(rawColors[i][base + 1])))
                    let bl = g[2] * min(16.0, max(1e-5, Double(rawColors[i][base + 2])))
                    data[p] = Float(0.2126 * r + 0.7152 * gg + 0.0722 * bl)
                }
                let covBlur = boxBlur(boxBlur(cov, width: maskW, height: maskH, radius: r0),
                                      width: maskW, height: maskH, radius: r0)
                let dataBlur = boxBlur(boxBlur(data, width: maskW, height: maskH, radius: r0),
                                       width: maskW, height: maskH, radius: r0)
                for p in 0..<count {
                    lf0[i][p] = dataBlur[p] / max(covBlur[p], 1e-6)
                }
            }
            normalizedColors = [[Float]](repeating: [Float](repeating: 0, count: count * 3), count: n)
            for i in 0..<n {
                try cancellation.check()
                let bit = UInt32(1) << UInt32(i)
                let g = channelGains[i]
                for p in 0..<count where (coverage[p] & bit) != 0 {
                    let base = p * 3
                    let lf = Double(max(lf0[i][p], 1e-4))
                    for c in 0..<3 {
                        let raw = min(16.0, max(1e-5, Double(rawColors[i][base + c])))
                        let value = g[c] * raw / lf
                        normalizedColors[i][base + c] = Float(min(2.0, max(0.0, value)))
                    }
                }
            }
        }

        // Initial labels: minimum border cost among covering frames.
        var labels = [Int32](repeating: -1, count: count)
        for p in 0..<count {
            let mask = coverage[p]
            if mask == 0 { continue }
            var best = -1
            var bestCost = Float.greatestFiniteMagnitude
            for i in 0..<n where (mask & (UInt32(1) << UInt32(i))) != 0 {
                let c = borderCosts[i][p]
                if best < 0 || c < bestCost {
                    best = i
                    bestCost = c
                }
            }
            labels[p] = Int32(best)
        }

        let disagreement: (Int, Int, Int) -> Double
        if active {
            disagreement = { p, l1, l2 in
                let mask = coverage[p]
                let b1 = UInt32(1) << UInt32(l1)
                let b2 = UInt32(1) << UInt32(l2)
                guard (mask & b1) != 0, (mask & b2) != 0 else { return 0.4 }
                let base = p * 3
                let n1 = normalizedColors[l1]
                let n2 = normalizedColors[l2]
                let r1 = Double(n1[base]), g1 = Double(n1[base + 1]), bl1 = Double(n1[base + 2])
                let r2 = Double(n2[base]), g2 = Double(n2[base + 1]), bl2 = Double(n2[base + 2])
                let diff = max(abs(r1 - r2), max(abs(g1 - g2), abs(bl1 - bl2)))
                let luma1 = 0.2126 * r1 + 0.7152 * g1 + 0.0722 * bl1
                let luma2 = 0.2126 * r2 + 0.7152 * g2 + 0.0722 * bl2
                let denom = max(0.02, max(luma1, luma2))
                return diff / denom
            }
        } else {
            disagreement = { p, l1, l2 in
                let mask = coverage[p]
                let b1 = UInt32(1) << UInt32(l1)
                let b2 = UInt32(1) << UInt32(l2)
                guard (mask & b1) != 0, (mask & b2) != 0 else { return 0.4 }
                let c1 = self.clampedColorLuma(colors[l1], p)
                let c2 = self.clampedColorLuma(colors[l2], p)
                let diff = max(abs(Double(c1.0 - c2.0)),
                               max(abs(Double(c1.1 - c2.1)), abs(Double(c1.2 - c2.2))))
                let denom = max(0.02, Double(max(c1.3, c2.3)))
                return diff / denom
            }
        }

        @inline(__always)
        func seamCost(_ p: Int, _ q: Int, _ l1: Int, _ l2: Int) -> Double {
            if l1 == l2 { return 0 }
            let dp = disagreement(p, l1, l2)
            let dq = disagreement(q, l1, l2)
            return 0.4 + min(6.0, 5.0 * max(dp, dq))
        }

        // 棋盘式前后扫 ICM，10 轮。
        func icmVisit(x: Int, y: Int) {
            let p = y * maskW + x
            let mask = coverage[p]
            if mask == 0 { return }
            if mask & (mask - 1) == 0 { return }
            let cur = Int(labels[p])
            let qUp = y > 0 ? p - maskW : -1
            let qDown = y + 1 < maskH ? p + maskW : -1
            let qLeft = x > 0 ? p - 1 : -1
            let qRight = x + 1 < maskW ? p + 1 : -1
            let lUp = qUp >= 0 ? Int(labels[qUp]) : -1
            let lDown = qDown >= 0 ? Int(labels[qDown]) : -1
            let lLeft = qLeft >= 0 ? Int(labels[qLeft]) : -1
            let lRight = qRight >= 0 ? Int(labels[qRight]) : -1
            func energyFor(_ label: Int) -> Double {
                var energy = Double(borderCosts[label][p])
                if lUp >= 0 && lUp != label {
                    energy += seamCost(p, qUp, label, lUp)
                }
                if lDown >= 0 && lDown != label {
                    energy += seamCost(p, qDown, label, lDown)
                }
                if lLeft >= 0 && lLeft != label {
                    energy += seamCost(p, qLeft, label, lLeft)
                }
                if lRight >= 0 && lRight != label {
                    energy += seamCost(p, qRight, label, lRight)
                }
                return energy
            }
            let curEnergy = energyFor(cur)
            var bestLabel = cur
            var bestEnergy = curEnergy
            var i = 0
            while i < n {
                if (mask & (UInt32(1) << UInt32(i))) != 0 && i != cur {
                    let e = energyFor(i)
                    if e < bestEnergy - 1e-9 {
                        bestEnergy = e
                        bestLabel = i
                    }
                }
                i += 1
            }
            if bestLabel != cur && bestEnergy < curEnergy - 1e-9 {
                labels[p] = Int32(bestLabel)
            }
        }
        let rounds = 10
        for round in 0..<rounds {
            try cancellation.check()
            for parity in 0..<2 {
                let forward = (round + parity) % 2 == 0
                let yStart = forward ? 0 : maskH - 1
                let yEnd = forward ? maskH : -1
                let yStep = forward ? 1 : -1
                var y = yStart
                while y != yEnd {
                    let xStart = (parity - (y & 1) + 2) & 1
                    if forward {
                        var x = xStart
                        while x < maskW {
                            icmVisit(x: x, y: y)
                            x += 2
                        }
                    } else {
                        let last = xStart + ((maskW - 1 - xStart) / 2) * 2
                        var x = last
                        while x >= xStart {
                            icmVisit(x: x, y: y)
                            x -= 2
                        }
                    }
                    y += yStep
                }
            }
        }
        var ownership = [Int16](repeating: -1, count: count)
        for p in 0..<count {
            ownership[p] = labels[p] >= 0 ? Int16(labels[p]) : -1
        }

        var weights = [[Float]](repeating: [Float](repeating: 0, count: count), count: n)
        let radius = seamSoftness <= 0 ? 0 : Int(min(64.0, max(0.0, seamSoftness)).rounded())
        for i in 0..<n {
            try cancellation.check()
            var hard = [Float](repeating: 0, count: count)
            for p in 0..<count where labels[p] == Int32(i) { hard[p] = 1 }
            var w = [Float](repeating: 0, count: count)
            if radius <= 0 {
                w = hard
            } else {
                var soft = boxBlur(hard, width: maskW, height: maskH, radius: radius)
                soft = boxBlur(soft, width: maskW, height: maskH, radius: radius)
                for p in 0..<count {
                    let mask = coverage[p]
                    let bit = UInt32(1) << UInt32(i)
                    if (mask & bit) == 0 { continue }
                    var dLocal = 0.0
                    for j in 0..<n where j != i && (mask & (UInt32(1) << UInt32(j))) != 0 {
                        let d = disagreement(p, i, j)
                        if d > dLocal { dLocal = d }
                    }
                    let protect: Double
                    if active {
                        protect = min(1.0, max(0.0, (dLocal - 0.12) / 0.25))
                    } else {
                        protect = min(1.0, max(0.0, 8.0 * dLocal))
                    }
                    let sf = Double(soft[p]), hf = Double(hard[p])
                    w[p] = Float(sf * (1.0 - protect) + hf * protect)
                }
            }
            weights[i] = w
        }
        // 归一化（只对覆盖像素、只对覆盖它的帧）。
        var sum = [Float](repeating: 0, count: count)
        for p in 0..<count {
            if coverage[p] == 0 { continue }
            var s: Float = 0
            for i in 0..<n {
                if (coverage[p] & (UInt32(1) << UInt32(i))) != 0 {
                    s += weights[i][p]
                } else {
                    weights[i][p] = 0
                }
            }
            sum[p] = s
        }
        for i in 0..<n {
            for p in 0..<count {
                if coverage[p] == 0 || sum[p] <= 0 {
                    weights[i][p] = 0
                } else {
                    weights[i][p] /= sum[p]
                }
            }
        }
        var blendMasks: [Data] = []
        blendMasks.reserveCapacity(n)
        for i in 0..<n {
            let data = weights[i].withUnsafeBufferPointer { buf -> Data in
                Data(buffer: buf)
            }
            blendMasks.append(data)
        }

        return PanoramaBlendModel(maskWidth: maskW, maskHeight: maskH,
                                  blendMasks: blendMasks, ownership: ownership,
                                  exposureGains: exposureGains,
                                  channelGains: active ? channelGains
                                                      : [[Double]](repeating: [1.0, 1.0, 1.0], count: n))
    }

    private func boxBlur(_ input: [Float], width: Int, height: Int, radius: Int) -> [Float] {
        guard radius > 0, width > 0, height > 0 else { return input }
        let count = width * height
        var temp = [Float](repeating: 0, count: count)
        var output = [Float](repeating: 0, count: count)
        let inv = 1.0 / Float(2 * radius + 1)
        // Horizontal
        for y in 0..<height {
            let row = y * width
            var sum: Float = 0
            for k in 0...radius where k < width {
                sum += input[row + k]
            }
            for x in 0..<width {
                temp[row + x] = sum * inv
                let outIdx = x - radius
                let inIdx = x + radius + 1
                if outIdx >= 0 && outIdx < width { sum -= input[row + outIdx] }
                if inIdx >= 0 && inIdx < width { sum += input[row + inIdx] }
            }
        }
        // Vertical
        for x in 0..<width {
            var sum: Float = 0
            for k in 0...radius where k < height {
                sum += temp[k * width + x]
            }
            for y in 0..<height {
                output[y * width + x] = sum * inv
                let outIdx = y - radius
                let inIdx = y + radius + 1
                if outIdx >= 0 && outIdx < height { sum -= temp[outIdx * width + x] }
                if inIdx >= 0 && inIdx < height { sum += temp[inIdx * width + x] }
            }
        }
        return output
    }

    // MARK: - Exposure gains

    func solveExposureGains(coverage: [UInt32], lumas: [[Float]],
                            maskWidth: Int, maskHeight: Int,
                            frameCount n: Int,
                            matchExposure: Bool) -> (gains: [Double], hasPairs: Bool) {
        if !matchExposure || n <= 1 {
            return ([Double](repeating: 1.0, count: n), false)
        }
        let maskW = maskWidth
        let maskH = maskHeight
        var pairs: [(i: Int, j: Int, weight: Double, m: Double)] = []
        for i in 0..<n {
            for j in (i + 1)..<n {
                let bits = (UInt32(1) << UInt32(i)) | (UInt32(1) << UInt32(j))
                var samples: [Double] = []
                var y = 0
                while y < maskH {
                    var x = 0
                    while x < maskW {
                        let idx = y * maskW + x
                        if (coverage[idx] & bits) == bits {
                            let li = Double(lumas[i][idx])
                            let lj = Double(lumas[j][idx])
                            if li > 1e-6 && lj > 1e-6 {
                                // r = log(luma_i / luma_j)，用于解 gain_i·luma_i = gain_j·luma_j。
                                samples.append(log(li / lj))
                            }
                        }
                        x += 5
                    }
                    y += 5
                }
                if samples.count < 30 { continue }
                let m = RotationPanoramaRegistration.median(samples)
                pairs.append((i, j, Double(samples.count), m))
            }
        }
        if pairs.isEmpty {
            return ([Double](repeating: 1.0, count: n), false)
        }
        // 变量 g_1..g_{n-1}（g_0 = 0）。残差 g_i − g_j + m_ij = 0。
        let dim = n - 1
        var A = [[Double]](repeating: [Double](repeating: 0, count: dim), count: dim)
        var b = [Double](repeating: 0, count: dim)
        for pair in pairs {
            let wgt = pair.weight
            let m = pair.m
            if pair.i > 0 {
                A[pair.i - 1][pair.i - 1] += wgt
                b[pair.i - 1] -= wgt * m
            }
            if pair.j > 0 {
                A[pair.j - 1][pair.j - 1] += wgt
                b[pair.j - 1] += wgt * m
            }
            if pair.i > 0 && pair.j > 0 {
                A[pair.i - 1][pair.j - 1] -= wgt
                A[pair.j - 1][pair.i - 1] -= wgt
            }
        }
        let solution = solveLinearSystem(A, b)
        var gains = [Double](repeating: 1.0, count: n)
        guard let gSolution = solution else { return (gains, true) }
        let lower = log(0.25)
        let upper = log(4.0)
        gains[0] = 1.0
        for v in 1..<n {
            let g = min(upper, max(lower, gSolution[v - 1]))
            gains[v] = exp(g)
        }
        return (gains, true)
    }

    private func solveLinearSystem(_ inputA: [[Double]], _ inputB: [Double]) -> [Double]? {
        let n = inputB.count
        guard n > 0 else { return [] }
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

    // MARK: - Composite

    public func composite(_ plan: RotationPanoramaPlan, outputScale: Double? = nil,
                          cancellation: PanoramaCancellation = .init(),
                          progress: PanoramaEngine.Progress = { _ in }) throws -> CIImage {
        try cancellation.check()
        let s = outputScale ?? plan.canvas.outputScale
        guard s.isFinite, s > 0 else {
            throw PanoramaFailure("outputScale 必须在 (0, 8] 范围内")
        }
        let planCanvas = plan.canvas
        guard planCanvas.outputScale.isFinite, planCanvas.outputScale > 0 else {
            throw PanoramaFailure("画布 outputScale 无效")
        }
        let ratio = s / planCanvas.outputScale
        let outW = max(1, Int(ceil(Double(planCanvas.width) * ratio)))
        let outH = max(1, Int(ceil(Double(planCanvas.height) * ratio)))
        let pixels = Int64(outW) * Int64(outH)
        guard pixels > 0, pixels <= 600_000_000 else {
            throw PanoramaFailure("合成画布超过 6 亿像素上限：\(outW)×\(outH)")
        }

        try cancellation.check()
        let context = makeContext()
        let n = plan.sources.count
        var buffers: [WorkingFrame] = []
        buffers.reserveCapacity(n)
        for (i, source) in plan.sources.enumerated() {
            try cancellation.check()
            progress("解码合成源 \(i + 1)/\(n)")
            let image = try decodeCIImage(source: source)
            let bufW: Int
            let bufH: Int
            if s < 1.0 {
                bufW = max(1, Int((Double(source.width) * s).rounded()))
                bufH = max(1, Int((Double(source.height) * s).rounded()))
            } else {
                bufW = source.width
                bufH = source.height
            }
            let rgba = renderRGBAF(image: image, targetWidth: bufW, targetHeight: bufH,
                                   context: context)
            buffers.append(WorkingFrame(width: bufW, height: bufH, rgba: rgba))
        }

        return try compositeCore(sources: plan.sources, poses: plan.poses,
                                 canvas: plan.canvas,
                                 maskWidth: plan.maskWidth, maskHeight: plan.maskHeight,
                                 blendMasks: plan.blendMasks, exposureGains: plan.exposureGains,
                                 channelGains: plan.channelGains,
                                 frames: buffers, outputScale: s,
                                 cancellation: cancellation)
    }

    /// Shared compositing core used by `composite(_:)` and the preview session. Frames are
    /// already-decoded RGBAf buffers; masks are the plan-scale blend masks.
    func compositeCore(sources: [RotationPanoramaSource], poses: [RotationPose],
                       canvas planCanvas: RotationPanoramaCanvas,
                       maskWidth: Int, maskHeight: Int,
                       blendMasks: [Data], exposureGains: [Double],
                       channelGains: [[Double]],
                       frames: [WorkingFrame], outputScale s: Double,
                       cancellation: PanoramaCancellation) throws -> CIImage {
        try cancellation.check()
        guard s.isFinite, s > 0 else {
            throw PanoramaFailure("outputScale 必须在 (0, 8] 范围内")
        }
        guard planCanvas.outputScale.isFinite, planCanvas.outputScale > 0 else {
            throw PanoramaFailure("画布 outputScale 无效")
        }
        let ratio = s / planCanvas.outputScale
        let outW = max(1, Int(ceil(Double(planCanvas.width) * ratio)))
        let outH = max(1, Int(ceil(Double(planCanvas.height) * ratio)))
        let pixels = Int64(outW) * Int64(outH)
        guard pixels > 0, pixels <= 600_000_000 else {
            throw PanoramaFailure("合成画布超过 6 亿像素上限：\(outW)×\(outH)")
        }
        let fOut = planCanvas.focalPixels * ratio
        let originX = planCanvas.originX * ratio
        let originY = planCanvas.originY * ratio
        let hfov: Double
        let vfov: Double
        switch planCanvas.projection {
        case .perspective:
            hfov = 2.0 * atan(Double(outW) / (2.0 * fOut)) * 180.0 / .pi
            vfov = 2.0 * atan(Double(outH) / (2.0 * fOut)) * 180.0 / .pi
        case .cylindrical, .spherical:
            hfov = Double(outW) / fOut * 180.0 / .pi
            vfov = Double(outH) / fOut * 180.0 / .pi
        }
        let outCanvas = RotationPanoramaCanvas(projection: planCanvas.projection, width: outW,
                                               height: outH, focalPixels: fOut,
                                               originX: originX, originY: originY,
                                               hfovDegrees: hfov, vfovDegrees: vfov,
                                               outputScale: s)

        let n = sources.count
        let maskW = maskWidth
        let maskH = maskHeight
        let maskCount = maskW * maskH
        var maskArrays: [[Float]] = []
        maskArrays.reserveCapacity(n)
        for data in blendMasks {
            var arr = [Float](repeating: 0, count: maskCount)
            if data.count == maskCount * 4 {
                _ = arr.withUnsafeMutableBytes { raw in
                    data.copyBytes(to: raw)
                }
            }
            maskArrays.append(arr)
        }

        let maskScale = min(1.0, 1024.0 / Double(max(planCanvas.width, planCanvas.height)))
        let useChannelGains = channelGains.count == n
            && channelGains.allSatisfy { $0.count == 3 }
        var out = [UInt16](repeating: 0, count: outW * outH * 4)
        let gain = exposureGains
        let maxHalf: Float = 65504.0

        func sampleMask(_ arr: [Float], mx0: Int, mx1: Int, my0: Int, my1: Int,
                        tx: Float, ty: Float) -> Float {
            let i00 = my0 * maskW + mx0
            let i10 = my0 * maskW + mx1
            let i01 = my1 * maskW + mx0
            let i11 = my1 * maskW + mx1
            let w00 = (1 - tx) * (1 - ty)
            let w10 = tx * (1 - ty)
            let w01 = (1 - tx) * ty
            let w11 = tx * ty
            return w00 * arr[i00] + w10 * arr[i10] + w01 * arr[i01] + w11 * arr[i11]
        }

        for y in 0..<outH {
            if y % 64 == 0 { try cancellation.check() }
            let cy = Double(y) + 0.5
            let planY = cy / ratio
            let maskFy = planY * maskScale - 0.5
            var my0 = 0, my1 = 0
            var ty: Float = 0
            if maskFy <= 0 {
                my0 = 0; my1 = 0; ty = 0
            } else if maskFy >= Double(maskH - 1) {
                my0 = maskH - 1; my1 = maskH - 1; ty = 0
            } else {
                my0 = Int(maskFy); my1 = my0 + 1; ty = Float(maskFy - Double(my0))
            }
            for x in 0..<outW {
                let cx = Double(x) + 0.5
                let canvasPoint = CGPoint(x: cx, y: cy)
                guard let world = RotationPanoramaGeometry.unprojectCanvasPoint(canvasPoint,
                                                                                canvas: outCanvas) else {
                    continue
                }
                let planX = cx / ratio
                let maskFx = planX * maskScale - 0.5
                var mx0 = 0, mx1 = 0
                var tx: Float = 0
                if maskFx <= 0 {
                    mx0 = 0; mx1 = 0; tx = 0
                } else if maskFx >= Double(maskW - 1) {
                    mx0 = maskW - 1; mx1 = maskW - 1; tx = 0
                } else {
                    mx0 = Int(maskFx); mx1 = mx0 + 1; tx = Float(maskFx - Double(mx0))
                }
                var rSum = 0.0
                var gSum = 0.0
                var bSum = 0.0
                var aSum = 0.0
                for i in 0..<n {
                    let pose = poses[i]
                    let cam = RotationPanoramaGeometry.mulTransposeVec(pose.rotation, world)
                    guard cam.z > 1e-6 else { continue }
                    let source = sources[i]
                    let srcW = Double(source.width), srcH = Double(source.height)
                    let f = pose.focalPixels
                    let sx = f * cam.x / cam.z + srcW / 2.0
                    let sy = f * cam.y / cam.z + srcH / 2.0
                    if !sx.isFinite || !sy.isFinite { continue }
                    if sx < 0 || sx > srcW || sy < 0 || sy > srcH { continue }
                    let mw = Double(sampleMask(maskArrays[i], mx0: mx0, mx1: mx1,
                                               my0: my0, my1: my1, tx: tx, ty: ty))
                    if !mw.isFinite || mw <= 0 { continue }
                    let buf = frames[i]
                    let bx = sx * Double(buf.width) / srcW
                    let by = sy * Double(buf.height) / srcH
                    let rgb = bilinearRGB(buf.rgba, width: buf.width, height: buf.height,
                                          x: bx, y: by)
                    let rr = Double(rgb.0.isFinite ? max(0, rgb.0) : 0)
                    let gg = Double(rgb.1.isFinite ? max(0, rgb.1) : 0)
                    let bb = Double(rgb.2.isFinite ? max(0, rgb.2) : 0)
                    if useChannelGains {
                        let ci = channelGains[i]
                        rSum += rr * ci[0] * mw
                        gSum += gg * ci[1] * mw
                        bSum += bb * ci[2] * mw
                    } else {
                        let factor = Double(gain[i]) * mw
                        rSum += rr * factor
                        gSum += gg * factor
                        bSum += bb * factor
                    }
                    aSum += mw
                }
                if aSum > 0 {
                    let alpha = min(1.0, max(0.0, aSum))
                    func halfBits(_ value: Double) -> UInt16 {
                        let v = value.isFinite ? min(Double(maxHalf), max(0.0, value)) : 0
                        return Float16(Float(v)).bitPattern
                    }
                    let outIdx = (y * outW + x) * 4
                    out[outIdx] = halfBits(rSum)
                    out[outIdx + 1] = halfBits(gSum)
                    out[outIdx + 2] = halfBits(bSum)
                    out[outIdx + 3] = halfBits(alpha)
                }
            }
        }
        let data = out.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: outW * 8,
                       size: CGSize(width: outW, height: outH),
                       format: .RGBAh, colorSpace: Self.linearSpace)
    }

    // MARK: - Preview

    public func renderPreview(_ plan: RotationPanoramaPlan, maxLongSide: Int = 1024) throws -> CGImage {
        let maxSide = max(1, maxLongSide)
        let maxDim = max(plan.canvas.width, plan.canvas.height)
        var factor = 1.0
        if maxDim > maxSide {
            factor = (Double(maxSide) - 1e-6) / Double(maxDim)
        }
        let targetScale = plan.canvas.outputScale * factor
        let composed = try composite(plan, outputScale: targetScale)
        let normalized = Self.unpremultiplied(composed)
        let toneMapped = SDRProjection.image(normalized)
        let context = makeContext()
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let cg = context.createCGImage(toneMapped, from: toneMapped.extent,
                                             format: .RGBA8, colorSpace: sRGB) else {
            throw PanoramaFailure("无法生成全景预览")
        }
        return cg
    }
}
