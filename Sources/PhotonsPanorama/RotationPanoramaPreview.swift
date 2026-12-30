import Foundation
import CoreGraphics
import CoreImage

public struct RotationPanoramaComposeResult: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let projection: RotationPanoramaProjection
    public let autoCropped: Bool

    public init(width: Int, height: Int, projection: RotationPanoramaProjection,
                autoCropped: Bool) {
        self.width = width
        self.height = height
        self.projection = projection
        self.autoCropped = autoCropped
    }
}

/// 791 — 全景预览会话：init 解码/配准一次并缓存降采样帧，之后切投影/裁切不读盘、不重配准。
public final class RotationPanoramaPreviewSession {

    public struct Preview {
        public let image: CGImage
        public let projection: RotationPanoramaProjection
        public let width: Int
        public let height: Int
        public let outputWidth: Int
        public let outputHeight: Int
        public let hfovDegrees: Double
        public let vfovDegrees: Double
        public let residualPixels: Double
        public let frameCount: Int
        public let autoCropped: Bool
        public let cropFraction: RotationPanoramaCrop?
    }

    private struct ProjectionCache {
        let fullWidth: Int
        let fullHeight: Int
        let fullFocal: Double
        let previewWidth: Int
        let previewHeight: Int
        let pixels: [UInt8]
        let cropFraction: RotationPanoramaCrop?
    }

    private let options: RotationPanoramaOptions
    private let urls: [URL]
    private let sources: [RotationPanoramaSource]
    private let poses: [RotationPose]
    private let previewFrames: [RotationPanoramaEngine.WorkingFrame]
    private let previewMaxLongSide: Int?
    private let previewFrameScale: Double
    private let engine = RotationPanoramaEngine()
    private var caches: [RotationPanoramaProjection: ProjectionCache] = [:]
    private let storedDefaultProjection: RotationPanoramaProjection
    private let storedResidualPixels: Double

    public private(set) var decodeCount: Int = 0
    public private(set) var registrationCount: Int = 0
    public private(set) var compositeBuildCount: Int = 0

    public var defaultProjection: RotationPanoramaProjection { storedDefaultProjection }
    public var residualPixels: Double { storedResidualPixels }

    public init(urls: [URL], options: RotationPanoramaOptions = .init(),
                previewLongSide: Int = 1024, previewMaxLongSide: Int? = nil,
                cancellation: PanoramaCancellation = .init(),
                progress: PanoramaEngine.Progress = { _ in }) throws {
        try cancellation.check()
        guard urls.count >= 2 else {
            throw PanoramaFailure("旋转全景至少需要 2 帧")
        }
        guard urls.count <= options.maxFrames else {
            throw PanoramaFailure("帧数超过上限 \(options.maxFrames)")
        }
        var resolvedSources: [RotationPanoramaSource] = []
        resolvedSources.reserveCapacity(urls.count)
        for url in urls {
            try cancellation.check()
            let source = try RotationPanoramaSource.read(
                url: url,
                focal35mmOverride: options.focal35mmOverride,
                assumedHFOVDegrees: options.assumedHFOVDegrees ?? 50)
            resolvedSources.append(source)
        }

        let localEngine = RotationPanoramaEngine()
        let clampedPreviewLongSide = min(1024, max(512, previewLongSide))
        let context = localEngine.makeContext()
        var frames: [RotationPanoramaEngine.WorkingFrame] = []
        frames.reserveCapacity(resolvedSources.count)
        var decodes = 0
        for (i, source) in resolvedSources.enumerated() {
            try cancellation.check()
            progress("解码 \(i + 1)/\(resolvedSources.count)")
            let image = try localEngine.decodeCIImage(source: source)
            let (w, h) = localEngine.workDimensions(source: source,
                                                    workLongSide: clampedPreviewLongSide)
            let rgba = localEngine.renderRGBAF(image: image, targetWidth: w, targetHeight: h,
                                               context: context)
            frames.append(RotationPanoramaEngine.WorkingFrame(width: w, height: h, rgba: rgba))
            decodes += 1
        }
        try cancellation.check()
        let grays = frames.map { localEngine.makeGrayRaster(frame: $0) }
        var regOpts = options
        regOpts.workLongSide = clampedPreviewLongSide
        let registration = try RotationPanoramaRegistration.register(
            sources: resolvedSources, gray: grays, options: regOpts,
            cancellation: cancellation, progress: progress)
        try cancellation.check()
        progress("拟合画布")
        let sphericalCanvas = try RotationPanoramaGeometry.fitCanvas(
            sources: resolvedSources, poses: registration.poses,
            projection: .spherical, outputScale: 1.0)
        let resolvedDefault: RotationPanoramaProjection
        if sphericalCanvas.vfovDegrees >= 100.0 {
            resolvedDefault = .spherical
        } else if sphericalCanvas.hfovDegrees >= 100.0 {
            resolvedDefault = .cylindrical
        } else {
            resolvedDefault = .perspective
        }

        self.options = options
        self.urls = urls
        self.sources = resolvedSources
        self.poses = registration.poses
        self.previewFrames = frames
        self.previewMaxLongSide = previewMaxLongSide.map { min(2048, max(256, $0)) }
        let sourceLong = resolvedSources.map { max($0.width, $0.height) }.max() ?? 1
        self.previewFrameScale = min(1.0, Double(clampedPreviewLongSide) / Double(max(1, sourceLong)))
        self.storedDefaultProjection = resolvedDefault
        self.storedResidualPixels = registration.medianResidualPixels
        self.decodeCount = decodes
        self.registrationCount = 1
        self.compositeBuildCount = 0
    }

    private static func makeCGImage(pixels: [UInt8], width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, pixels.count == width * height * 4 else { return nil }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let data = Data(pixels)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(width: width, height: height,
                       bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false,
                       intent: .defaultIntent)
    }

    private func buildCache(for projection: RotationPanoramaProjection,
                            cancellation: PanoramaCancellation,
                            progress: PanoramaEngine.Progress) throws -> ProjectionCache {
        try cancellation.check()
        let fullCanvas = try RotationPanoramaGeometry.fitCanvas(
            sources: sources, poses: poses, projection: projection, outputScale: 1.0)
        let fullW = fullCanvas.width
        let fullH = fullCanvas.height
        let fFull = poses.reduce(0.0) { $0 + $1.focalPixels } / Double(poses.count)
        let previewScale: Double
        if let previewMaxLongSide {
            previewScale = min(1.0, Double(previewMaxLongSide) / Double(max(fullW, fullH)))
        } else {
            previewScale = previewFrameScale
        }
        let previewCanvas = try RotationPanoramaGeometry.fitCanvas(
            sources: sources, poses: poses, projection: projection,
            outputScale: previewScale)
        try cancellation.check()
        progress("构建接缝")
        let model = try engine.buildBlendModel(
            canvas: previewCanvas, sources: sources, poses: poses, frames: previewFrames,
            seamSoftness: options.seamSoftness, matchExposure: options.matchExposure,
            cancellation: cancellation)
        try cancellation.check()
        progress("合成预览")
        let premultiplied = try engine.compositeCore(
            sources: sources, poses: poses, canvas: previewCanvas,
            maskWidth: model.maskWidth, maskHeight: model.maskHeight,
            blendMasks: model.blendMasks, exposureGains: model.exposureGains,
            channelGains: model.channelGains,
            frames: previewFrames, outputScale: previewCanvas.outputScale,
            cancellation: cancellation)
        let previewW = previewCanvas.width
        let previewH = previewCanvas.height
        let normalized = RotationPanoramaEngine.unpremultiplied(premultiplied)
        let toneMapped = SDRProjection.image(normalized)
        let context = engine.makeContext()
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        var pixels = [UInt8](repeating: 0, count: previewW * previewH * 4)
        pixels.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            context.render(toneMapped, toBitmap: base, rowBytes: previewW * 4,
                           bounds: CGRect(x: 0, y: 0, width: previewW, height: previewH),
                           format: .RGBA8, colorSpace: sRGB)
        }
        let crop = RotationPanoramaAutoCrop.cropFraction(
            maskWidth: model.maskWidth, maskHeight: model.maskHeight,
            blendMasks: model.blendMasks)
        return ProjectionCache(fullWidth: fullW, fullHeight: fullH, fullFocal: fFull,
                               previewWidth: previewW, previewHeight: previewH,
                               pixels: pixels, cropFraction: crop)
    }

    public func render(projection: RotationPanoramaProjection, autoCrop: Bool,
                       cancellation: PanoramaCancellation = .init(),
                       progress: PanoramaEngine.Progress = { _ in }) throws -> Preview {
        try cancellation.check()
        progress("预览 \(projection.rawValue)")
        let cache: ProjectionCache
        if let existing = caches[projection] {
            cache = existing
        } else {
            let built = try buildCache(for: projection, cancellation: cancellation,
                                       progress: progress)
            caches[projection] = built
            compositeBuildCount += 1
            cache = built
        }
        try cancellation.check()
        let crop = cache.cropFraction
        let wantCrop = autoCrop && crop != nil
        let previewRect = wantCrop
            ? RotationPanoramaAutoCrop.pixelRect(crop!, canvasWidth: cache.previewWidth,
                                                 canvasHeight: cache.previewHeight)
            : nil
        let fullRect = wantCrop
            ? RotationPanoramaAutoCrop.pixelRect(crop!, canvasWidth: cache.fullWidth,
                                                 canvasHeight: cache.fullHeight)
            : nil
        let appliedCrop = wantCrop && previewRect != nil && fullRect != nil
        let image: CGImage
        let width: Int
        let height: Int
        let outputWidth: Int
        let outputHeight: Int
        if appliedCrop, let previewRect, let fullRect {
            let x0 = Int(previewRect.minX)
            let y0 = Int(previewRect.minY)
            let w = Int(previewRect.width)
            let h = Int(previewRect.height)
            var sub = [UInt8](repeating: 0, count: w * h * 4)
            for row in 0..<h {
                let srcStart = ((y0 + row) * cache.previewWidth + x0) * 4
                let dstStart = row * w * 4
                sub.replaceSubrange(dstStart..<(dstStart + w * 4),
                                    with: cache.pixels[srcStart..<(srcStart + w * 4)])
            }
            guard let cg = RotationPanoramaPreviewSession.makeCGImage(
                pixels: sub, width: w, height: h) else {
                throw PanoramaFailure("无法生成裁切预览")
            }
            image = cg
            width = w
            height = h
            outputWidth = Int(fullRect.width)
            outputHeight = Int(fullRect.height)
        } else {
            guard let cg = RotationPanoramaPreviewSession.makeCGImage(
                pixels: cache.pixels, width: cache.previewWidth,
                height: cache.previewHeight) else {
                throw PanoramaFailure("无法生成全景预览")
            }
            image = cg
            width = cache.previewWidth
            height = cache.previewHeight
            outputWidth = cache.fullWidth
            outputHeight = cache.fullHeight
        }
        let hfov: Double
        let vfov: Double
        let fFull = cache.fullFocal
        switch projection {
        case .perspective:
            hfov = 2.0 * atan(Double(outputWidth) / (2.0 * fFull)) * 180.0 / .pi
            vfov = 2.0 * atan(Double(outputHeight) / (2.0 * fFull)) * 180.0 / .pi
        case .cylindrical, .spherical:
            hfov = Double(outputWidth) / fFull * 180.0 / .pi
            vfov = Double(outputHeight) / fFull * 180.0 / .pi
        }
        return Preview(image: image, projection: projection, width: width, height: height,
                       outputWidth: outputWidth, outputHeight: outputHeight,
                       hfovDegrees: hfov, vfovDegrees: vfov,
                       residualPixels: storedResidualPixels, frameCount: sources.count,
                       autoCropped: appliedCrop, cropFraction: crop)
    }

    public func compose(to url: URL, projection: RotationPanoramaProjection, autoCrop: Bool,
                        cancellation: PanoramaCancellation = .init(),
                        progress: PanoramaEngine.Progress = { _ in }) throws -> RotationPanoramaComposeResult {
        try cancellation.check()
        for source in sources {
            try source.checkUnchanged()
        }
        let target = url.standardizedFileURL
        for source in sources {
            if source.url.standardizedFileURL == target {
                throw PanoramaFailure("输出路径不能覆盖输入：\(url.path)")
            }
        }
        var composeOptions = options
        composeOptions.projection = projection
        composeOptions.outputScale = 1.0
        composeOptions.workLongSide = 1600
        let localEngine = RotationPanoramaEngine()
        let plan = try localEngine.analyze(urls: urls, options: composeOptions,
                                           cancellation: cancellation, progress: progress)
        try cancellation.check()
        if autoCrop {
            let crop = RotationPanoramaAutoCrop.cropFraction(
                maskWidth: plan.maskWidth, maskHeight: plan.maskHeight,
                blendMasks: plan.blendMasks)
            if let crop,
               let rect = RotationPanoramaAutoCrop.pixelRect(
                crop, canvasWidth: plan.canvas.width, canvasHeight: plan.canvas.height) {
                let fullImage = try localEngine.composite(plan, cancellation: cancellation,
                                                          progress: progress)
                let cropped = try RotationPanoramaAutoCrop.croppedImage(
                    fullImage, toTopLeftRect: rect)
                var manifest = RotationPanoramaManifest(plan: plan)
                manifest.crop = RotationPanoramaManifest.Crop(
                    x: crop.x, y: crop.y, width: crop.width, height: crop.height)
                try manifest.validate()
                let data = try manifest.encoded()
                let context = CIContext(options: [
                    .workingColorSpace: RotationPanoramaEngine.linearSpace,
                    .cacheIntermediates: false
                ])
                try LinearDNGWriter.write(image: cropped, context: context, to: url,
                                          manifest: data, cancellation: cancellation,
                                          progress: progress)
                return RotationPanoramaComposeResult(width: Int(rect.width),
                                                     height: Int(rect.height),
                                                     projection: projection,
                                                     autoCropped: true)
            }
        }
        try RotationPanoramaDNG.write(plan: plan, to: url, cancellation: cancellation,
                                      progress: progress)
        return RotationPanoramaComposeResult(width: plan.canvas.width,
                                             height: plan.canvas.height,
                                             projection: projection,
                                             autoCropped: false)
    }
}
