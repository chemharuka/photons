import XCTest
import Foundation
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers
@testable import PhotonsPanorama

// 816 — 接缝平滑：逐通道光度 + 低频增益场 + 宽羽化。
// Uses RotationPanoramaTestSupport (same target) for geometry/math helpers.
final class RotationPanoramaSeamBlend816Tests: XCTestCase {

    // MARK: - Smooth low-frequency world (T1)

    protocol BlendWorldSampler {
        func sample(direction d: SIMD3<Double>) -> (Double, Double, Double)
    }

    struct SmoothWorld: BlendWorldSampler {
        func sample(direction d: SIMD3<Double>) -> (Double, Double, Double) {
            let lon = atan2(d.x, d.z)
            let r = (d.x * d.x + d.z * d.z).squareRoot()
            let lat = atan2(d.y, r)
            let base = 0.35 + 0.03 * sin(2.0 * lon + 0.4) + 0.02 * cos(1.2 * lat)
            let colorBand = exp(-pow((lon - 0.157) / 0.10, 2.0))
            let fr = 0.13 * colorBand
            let fg = -0.2126 / 0.7152 * 0.13 * colorBand
            let rr = base * (1.0 + 0.015 * sin(1.3 * lon + 0.6)) * (1.0 + fr)
            let gg = base * (1.0 + fg)
            let bb = base * (1.0 + 0.015 * cos(1.1 * lat + 0.3))
            return (rr, gg, bb)
        }
    }

    struct ConstantWorld: BlendWorldSampler {
        let value: Double
        func sample(direction d: SIMD3<Double>) -> (Double, Double, Double) {
            (value, value, value)
        }
    }

    struct PhotoDistortion {
        var wb: (Double, Double, Double) = (1, 1, 1)
        var horizontalRamp: Double = 0
        var vignetteStrength: Double = 0
        var vignetteSaturation: Double = 1.0
        var vignetteDelay: Double = 0.0
        var cameraSpaceWorld: Bool = false
    }

    // Feature-bearing but low-frequency world for preview registration: smooth background plus
    // sparse localized multi-lobe patches (registration keypoints) whose vertical footprint is
    // small, so column-median gradients stay below the seam threshold.
    struct SmoothFeatureWorld: BlendWorldSampler {
        let width = 2048
        let height = 1024
        let rgb: [Float]

        init(seed: UInt64) {
            var values = [Float](repeating: 0, count: width * height * 3)
            let rowStep = 20.0
            let colStep = 9.0
            for y in 0..<height {
                let lat = ((Double(y) + 0.5) / Double(height) - 0.5) * 180.0
                for x in 0..<width {
                    let lon = ((Double(x) + 0.5) / Double(width)) * 360.0 - 180.0
                    let base = 0.35 + 0.035 * sin(lon * .pi / 90.0) + 0.025 * cos(lat * .pi / 60.0)
                    var value = base
                    let row = Int((lat / rowStep).rounded())
                    let stagger = (row & 1) == 0 ? 0.0 : colStep * 0.5
                    let col = Int(((lon - stagger) / colStep).rounded())
                    let latC = Double(row) * rowStep
                    let lonC = Double(col) * colStep + stagger
                    var dlon = lon - lonC
                    dlon = dlon - 360.0 * (dlon / 360.0).rounded()
                    let dlat = lat - latC
                    for k in 0..<3 {
                        let h1 = RotationPanoramaTestSupport.World.hash2(col * 4 + k, row * 7 + 1, seed: seed &+ 3)
                        let h2 = RotationPanoramaTestSupport.World.hash2(col * 5 + 2, row * 3 + k, seed: seed &+ 17)
                        let h3 = RotationPanoramaTestSupport.World.hash2(col * 3 + k, row * 5 + 4, seed: seed &+ 29)
                        let h4 = RotationPanoramaTestSupport.World.hash2(col * 7 + 1, row * 2 + k, seed: seed &+ 43)
                        let h5 = RotationPanoramaTestSupport.World.hash2(col * 2 + k, row * 9 + 3, seed: seed &+ 59)
                        let offLon = (h1 - 0.5) * 2.2
                        let offLat = (h2 - 0.5) * 2.0
                        let sx = 0.35 + 0.45 * h3
                        let sy = 0.35 + 0.45 * h4
                        let sign = h5 < 0.5 ? 1.0 : -1.0
                        let amp = 0.08 + 0.13 * min(1.0, abs(h5 - 0.5) * 2.0)
                        let ux = (dlon - offLon) / sx
                        let uy = (dlat - offLat) / sy
                        value += sign * amp * exp(-0.5 * (ux * ux + uy * uy))
                    }
                    let v = min(0.80, max(0.12, value))
                    let i = (y * width + x) * 3
                    values[i] = Float(v)
                    values[i + 1] = Float(v)
                    values[i + 2] = Float(v * 0.97)
                }
            }
            self.rgb = values
        }

        func sample(direction d: SIMD3<Double>) -> (Double, Double, Double) {
            let lon = atan2(d.x, d.z)
            let r = (d.x * d.x + d.z * d.z).squareRoot()
            let lat = atan2(d.y, r)
            var u = (lon + Double.pi) / (2.0 * Double.pi) * Double(width)
            let v = (lat + Double.pi / 2.0) / Double.pi * Double(height)
            u = u.truncatingRemainder(dividingBy: Double(width))
            if u < 0 { u += Double(width) }
            let fx = u - 0.5
            let fy = min(Double(height) - 1, max(0, v - 0.5))
            let x0 = ((Int(floor(fx)) % width) + width) % width
            let x1 = (x0 + 1) % width
            let tx = fx - floor(fx)
            let y0 = min(height - 1, max(0, Int(floor(fy))))
            let y1 = min(height - 1, y0 + 1)
            let ty = fy - Double(y0)
            func comp(_ c: Int, _ x: Int, _ y: Int) -> Double {
                Double(rgb[(y * width + x) * 3 + c])
            }
            func mixc(_ c: Int) -> Double {
                let a = comp(c, x0, y0) * (1 - tx) + comp(c, x1, y0) * tx
                let b = comp(c, x0, y1) * (1 - tx) + comp(c, x1, y1) * tx
                return a * (1 - ty) + b * ty
            }
            return (mixc(0), mixc(1), mixc(2))
        }
    }

    // MARK: - Fixture rendering

    private func renderSource<W: BlendWorldSampler>(world: W, width: Int, height: Int,
                                              yaw: Double, hfov: Double,
                                              distortion: PhotoDistortion, to url: URL,
                                              linearFloat: Bool = false) throws {
        let rotation = RotationPanoramaTestSupport.rotMatrix(yaw: yaw, pitch: 0, roll: 0)
        let f = RotationPanoramaTestSupport.focal(width: width, hfov: hfov)
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        var rgbaF = [Float](repeating: 1, count: width * height * 4)
        let cornerRadius = ((Double(width) / 2.0) * (Double(width) / 2.0)
            + (Double(height) / 2.0) * (Double(height) / 2.0)).squareRoot()
        for y in 0..<height {
            let py = Double(y) + 0.5
            for x in 0..<width {
                let px = Double(x) + 0.5
                let dx = (px - Double(width) / 2.0) / f
                let dy = (py - Double(height) / 2.0) / f
                let len = (dx * dx + dy * dy + 1.0).squareRoot()
                let ray = SIMD3<Double>(dx / len, dy / len, 1.0 / len)
                let wd = distortion.cameraSpaceWorld ? ray : RotationPanoramaTestSupport.mulVec3(rotation, ray)
                var (r, g, b) = world.sample(direction: wd)
                r *= distortion.wb.0
                g *= distortion.wb.1
                b *= distortion.wb.2
                if distortion.horizontalRamp != 0 {
                    let t = (px - 0.5) / Double(max(1, width - 1))
                    let ramp = 1.0 + distortion.horizontalRamp * t
                    r *= ramp; g *= ramp; b *= ramp
                }
                if distortion.vignetteStrength != 0 {
                    let rx = px - Double(width) / 2.0
                    let ry = py - Double(height) / 2.0
                    let rr = (rx * rx + ry * ry).squareRoot() / cornerRadius
                    let t = min(1.0, max(0.0,
                        (rr - distortion.vignetteDelay) / max(1e-6, distortion.vignetteSaturation)))
                    let v = 1.0 - distortion.vignetteStrength * t
                    r *= v; g *= v; b *= v
                }
                let i = (y * width + x) * 4
                if linearFloat {
                    rgbaF[i] = Float(r)
                    rgbaF[i + 1] = Float(g)
                    rgbaF[i + 2] = Float(b)
                    rgbaF[i + 3] = 1
                } else {
                    rgba[i] = UInt8(min(255, max(0, (RotationPanoramaTestSupport.linearToSRGB(r) * 255.0).rounded())))
                    rgba[i + 1] = UInt8(min(255, max(0, (RotationPanoramaTestSupport.linearToSRGB(g) * 255.0).rounded())))
                    rgba[i + 2] = UInt8(min(255, max(0, (RotationPanoramaTestSupport.linearToSRGB(b) * 255.0).rounded())))
                    rgba[i + 3] = 255
                }
            }
        }
        if linearFloat {
            try RotationPanoramaTestSupport.writeFloatTIFF(rgba: rgbaF, width: width, height: height, to: url)
        } else {
            try RotationPanoramaTestSupport.writePNG(rgba: rgba, width: width, height: height, to: url)
        }
    }

    // MARK: - Gradient metrics

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 0 {
            return 0.5 * (sorted[mid - 1] + sorted[mid])
        }
        return sorted[mid]
    }

    private func seamPeak(rgba: [Float], width: Int, height: Int) -> Double {
        var peak = 0.0
        guard width > 18, height > 18 else { return 0 }
        for x in 8...(width - 9) {
            for c in 0..<3 {
                var diffs: [Double] = []
                diffs.reserveCapacity(height - 16)
                for y in 8...(height - 9) {
                    let i = (y * width + x) * 4
                    let j = (y * width + (x + 1)) * 4
                    if rgba[i + 3] < 0.98 || rgba[j + 3] < 0.98 { continue }
                    diffs.append(abs(Double(rgba[j + c]) - Double(rgba[i + c])))
                }
                peak = max(peak, Self.median(diffs))
            }
        }
        return peak
    }

    private func seamPeakMean(rgba: [Float], width: Int, height: Int) -> Double {
        var peak = 0.0
        guard width > 18, height > 18 else { return 0 }
        for x in 8...(width - 9) {
            for c in 0..<3 {
                var sum = 0.0
                var count = 0
                for y in 8...(height - 9) {
                    let i = (y * width + x) * 4
                    let j = (y * width + (x + 1)) * 4
                    if rgba[i + 3] < 0.98 || rgba[j + 3] < 0.98 { continue }
                    sum += abs(Double(rgba[j + c]) - Double(rgba[i + c]))
                    count += 1
                }
                if count > 0 {
                    peak = max(peak, sum / Double(count))
                }
            }
        }
        return peak
    }

    private func makeBlendPlan(world: SmoothWorld,
                               yaws: [Double],
                               distortions: [PhotoDistortion],
                               width: Int = 320, height: Int = 240,
                               hfov: Double = 65,
                               seamSoftness: Double = 6,
                               matchExposure: Bool = true,
                               outputScale: Double = 0.5) throws -> RotationPanoramaPlan {
        let dir = RotationPanoramaTestSupport.tempDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        var urls: [URL] = []
        for (i, yaw) in yaws.enumerated() {
            let url = dir.appendingPathComponent("t3-\(i).png")
            try renderSource(world: world, width: width, height: height,
                             yaw: yaw, hfov: hfov, distortion: distortions[i], to: url)
            urls.append(url)
        }
        let sources = try RotationPanoramaTestSupport.sources(from: urls, hfov: hfov)
        let poses = yaws.map {
            RotationPanoramaTestSupport.pose(yaw: $0, pitch: 0, roll: 0,
                                             width: width, height: height, hfov: hfov)
        }
        var options = RotationPanoramaOptions()
        options.refineFocal = false
        options.matchExposure = matchExposure
        options.seamSoftness = seamSoftness
        options.outputScale = outputScale
        options.workLongSide = 512
        options.assumedHFOVDegrees = hfov
        let engine = RotationPanoramaEngine()
        return try engine.plan(sources: sources, poses: poses, projection: .spherical,
                               options: options)
    }

    // MARK: - T3 gain semantics

    func testT3ChannelGainSemantics() throws {
        let world = SmoothWorld()
        let yaws = [0.0, 20.0]
        let neutral = [
            PhotoDistortion(),
            PhotoDistortion(wb: (1.25, 1.25, 1.25))
        ]
        let neutralPlan = try makeBlendPlan(world: world, yaws: yaws, distortions: neutral,
                                            seamSoftness: 0, matchExposure: true)
        XCTAssertEqual(neutralPlan.channelGains.count, 2)
        XCTAssertEqual(neutralPlan.channelGains[0], [1.0, 1.0, 1.0])
        XCTAssertEqual(neutralPlan.channelGains[1].count, 3)
        for c in 0..<3 {
            XCTAssertEqual(neutralPlan.channelGains[1][c], 1.0 / 1.25, accuracy: 0.03,
                           "中性亮度 channelGains[1][\(c)]=\(neutralPlan.channelGains[1][c])")
        }
        XCTAssertEqual(neutralPlan.exposureGains[0], 1.0, accuracy: 1e-9)
        let exposureRatio = neutralPlan.exposureGains[0] / neutralPlan.exposureGains[1]
        XCTAssertEqual(exposureRatio, 1.25, accuracy: 0.03,
                       "中性亮度 exposure ratio=\(exposureRatio)")

        let offPlan = try makeBlendPlan(world: world, yaws: yaws, distortions: neutral,
                                        seamSoftness: 0, matchExposure: false)
        XCTAssertEqual(offPlan.channelGains, [[1.0, 1.0, 1.0], [1.0, 1.0, 1.0]])
        XCTAssertEqual(offPlan.exposureGains, [1.0, 1.0])

        let colored = [
            PhotoDistortion(),
            PhotoDistortion(wb: (1.12, 1.0, 0.88))
        ]
        let coloredPlan = try makeBlendPlan(world: world, yaws: yaws, distortions: colored,
                                            seamSoftness: 0, matchExposure: true)
        let expected = [1.0 / 1.12, 1.0, 1.0 / 0.88]
        for c in 0..<3 {
            let got = coloredPlan.channelGains[1][c]
            let relErr = abs(got - expected[c]) / expected[c]
            XCTAssertLessThanOrEqual(relErr, 0.05,
                                     "彩色漂移 channelGains[1][\(c)]=\(got) 期望 \(expected[c])")
        }
        let lumaFactor = 0.2126 * 1.12 + 0.7152 * 1.0 + 0.0722 * 0.88
        let expectedExposureGain = 1.0 / lumaFactor
        XCTAssertEqual(coloredPlan.exposureGains[1], expectedExposureGain, accuracy: 0.03,
                       "彩色漂移 exposureGains[1]=\(coloredPlan.exposureGains[1]) 应按 luma≈\(expectedExposureGain)")
        XCTAssertEqual(coloredPlan.exposureGains[0], 1.0, accuracy: 1e-9)
    }

    // MARK: - T1 engine seam gradient

    func testT1SeamGradientEngine() throws {
        let dir = RotationPanoramaTestSupport.tempDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let world = SmoothWorld()
        let width = 320, height = 240
        let hfov = 65.0
        let yaws = [0.0, 18.0]
        // Frame 1 mismatch: amplified WB drift + ramp 1.00→1.08 + radial vignette corner ×0.70.
        let distortions = [
            PhotoDistortion(wb: (1.0, 1.0, 1.0), horizontalRamp: 0.0, vignetteStrength: 0.0,
                            vignetteSaturation: 0.2, cameraSpaceWorld: true),
            PhotoDistortion(wb: (0.40, 0.50, 0.60), horizontalRamp: 0.08, vignetteStrength: 0.30,
                            vignetteSaturation: 0.2, cameraSpaceWorld: true)
        ]
        var urls: [URL] = []
        for (i, yaw) in yaws.enumerated() {
            let url = dir.appendingPathComponent("smooth\(i).tiff")
            try renderSource(world: world, width: width, height: height,
                             yaw: yaw, hfov: hfov, distortion: distortions[i], to: url,
                             linearFloat: true)
            urls.append(url)
        }
        let sources = try RotationPanoramaTestSupport.sources(from: urls, hfov: hfov)
        let poses = yaws.map {
            RotationPanoramaTestSupport.pose(yaw: $0, pitch: 0, roll: 0,
                                             width: width, height: height, hfov: hfov)
        }
        let f = poses[0].focalPixels
        let canvas = RotationPanoramaCanvas(projection: .cylindrical, width: 320, height: 200,
                                            focalPixels: f, originX: 160, originY: 100,
                                            hfovDegrees: 65, vfovDegrees: 40, outputScale: 1.0)
        var options = RotationPanoramaOptions()
        options.refineFocal = false
        options.matchExposure = true
        options.seamSoftness = 6
        options.outputScale = 1.0
        options.workLongSide = 512
        options.knownPoses = poses
        options.knownCanvas = canvas
        let engine = RotationPanoramaEngine()
        let plan = try engine.plan(sources: sources, poses: poses, projection: .cylindrical,
                                   options: options)
        let image = try engine.composite(plan, outputScale: 1.0)
        let outW = Int(image.extent.width)
        let outH = Int(image.extent.height)
        let un = RotationPanoramaEngine.unpremultiplied(image)
        let pixels = RotationPanoramaTestSupport.renderLinear(image: un, width: outW, height: outH)
        let peak = seamPeak(rgba: pixels, width: outW, height: outH)
        print(String(format: "SEAM816 T1 seamPeak=%.6f", peak))
        XCTAssertLessThanOrEqual(peak, 0.005, "T1 线性接缝峰值 \(peak) 应 ≤ 0.005")
    }

    // MARK: - T2 low-res preview seam gradient

    func testT2PreviewSeamGradient() throws {
        let dir = RotationPanoramaTestSupport.tempDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let world = SmoothFeatureWorld(seed: 816)
        let width = 640, height = 480
        let hfov = 65.0
        let yaws = [0.0, 22.0, 44.0]
        var urls: [URL] = []
        for (i, yaw) in yaws.enumerated() {
            let url = dir.appendingPathComponent("preview816-\(i).png")
            let distortion = PhotoDistortion(
                wb: i >= 1 ? (1.12, 1.0, 0.88) : (1.0, 1.0, 1.0),
                horizontalRamp: i >= 1 ? 0.08 : 0.0,
                vignetteStrength: 0.30)
            try renderSource(world: world, width: width, height: height,
                             yaw: yaw, hfov: hfov, distortion: distortion, to: url)
            urls.append(url)
        }
        var options = RotationPanoramaOptions()
        options.assumedHFOVDegrees = hfov
        options.workLongSide = 1600
        options.refineFocal = false
        let session = try RotationPanoramaPreviewSession(
            urls: urls, options: options, previewLongSide: 640, previewMaxLongSide: 512)
        let start = Date()
        let preview = try session.render(projection: .cylindrical, autoCrop: false)
        let elapsed = Date().timeIntervalSince(start)
        print(String(format: "TIMING previewT2Ms=%.1f", elapsed * 1000))
        XCTAssertEqual(session.compositeBuildCount, 1)
        XCTAssertEqual(session.decodeCount, 3)
        let w = preview.image.width
        let h = preview.image.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        rgba.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let context = CGContext(data: base, width: w, height: h,
                                          bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return
            }
            context.interpolationQuality = .none
            context.draw(preview.image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        var linear = [Float](repeating: 0, count: w * h * 4)
        for i in 0..<(w * h) {
            let base = i * 4
            linear[base] = Float(RotationPanoramaTestSupport.sRGBToLinear(Double(rgba[base]) / 255.0))
            linear[base + 1] = Float(RotationPanoramaTestSupport.sRGBToLinear(Double(rgba[base + 1]) / 255.0))
            linear[base + 2] = Float(RotationPanoramaTestSupport.sRGBToLinear(Double(rgba[base + 2]) / 255.0))
            linear[base + 3] = Float(rgba[base + 3]) / 255.0
        }
        let peak = seamPeakMean(rgba: linear, width: w, height: h)
        print(String(format: "SEAM816 T2 previewSeamPeakMean=%.6f size=%dx%d", peak, w, h))
        XCTAssertLessThanOrEqual(peak, 0.010, "T2 预览线性列均值接缝峰值 \(peak) 应 ≤ 0.010")
    }
}
