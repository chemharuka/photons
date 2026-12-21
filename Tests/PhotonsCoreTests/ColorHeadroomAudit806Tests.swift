import XCTest
import Metal
@testable import PhotonsCore

/// 派单 806 — F88: the HDR headroom normalisation must be continuous through peak = 1.
///
/// The old rule `peak > 1 ? peak / 0.9 : 1` kept `headroomScale = 1` up to peak 1.0 and jumped to
/// `1 / 0.9` just above it. At peak 1.0 the HSL saturation is pinned at 1 (so a saturation boost is
/// a no-op); at 1.001 the normalised peak becomes 0.9, saturation drops to ≈0.77, and the boost
/// suddenly has room — a visible step on SDR highlights sitting right at white.
///
/// These probes run the real `s3_color` and `s3_5_local_color` kernels at peak 0.999 / 1.0 / 1.001.
final class ColorHeadroomAudit806Tests: XCTestCase {

    private struct ProbeColorParams {
        var a: SIMD4<Float>
        var b: SIMD4<Float>
    }

    private struct ProbeLocalColorParams {
        var a: SIMD4<Int32>   // anyActive, maskCount, pad, pad
        var b: SIMD4<Float>   // contentOrigin.xy, contentSize.xy
    }

    private struct ProbeLocalColorDesc {
        var a: SIMD4<Float>   // hue, saturation, amountScale, enabled
    }

    private struct Probe {
        let device: MTLDevice
        let library: KernelLibrary
        let queue: MTLCommandQueue

        init() throws {
            guard let device = MTLCreateSystemDefaultDevice() else {
                throw XCTSkip("no Metal device")
            }
            guard let queue = device.makeCommandQueue() else {
                throw XCTSkip("no command queue")
            }
            self.device = device
            self.library = KernelLibrary(device: device)
            self.queue = queue
        }

        private func texture(_ format: MTLPixelFormat = .rgba32Float) throws -> MTLTexture {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: format, width: 1, height: 1, mipmapped: false)
            desc.usage = [.shaderRead, .shaderWrite]
            desc.storageMode = .shared
            return try XCTUnwrap(device.makeTexture(descriptor: desc))
        }

        private func read(_ texture: MTLTexture) -> (Float, Float, Float) {
            var out = [Float](repeating: 0, count: 4)
            out.withUnsafeMutableBytes { raw in
                texture.getBytes(raw.baseAddress!, bytesPerRow: 16,
                                 from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
            }
            return (out[0], out[1], out[2])
        }

        private func runCommand(_ body: (MTLCommandBuffer) throws -> Void) throws {
            let cb = try XCTUnwrap(queue.makeCommandBuffer())
            try body(cb)
            cb.commit()
            cb.waitUntilCompleted()
            if let error = cb.error { throw error }
        }

        func runS3(r: Float, g: Float, b: Float, vibrance: Float, saturation: Float) throws
            -> (Float, Float, Float) {
            let src = try texture()
            let dst = try texture()
            var input: [Float] = [r, g, b, 1]
            input.withUnsafeBytes { raw in
                src.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0,
                            withBytes: raw.baseAddress!, bytesPerRow: 16)
            }
            let pso = try library.pipeline(file: "s3_color", function: "s3_color")
            var params = ProbeColorParams(
                a: SIMD4<Float>(vibrance, saturation, 0, 0),
                b: SIMD4<Float>(0, 0, 1, 1))
            try runCommand { cb in
                let enc = try XCTUnwrap(cb.makeComputeCommandEncoder())
                enc.setComputePipelineState(pso)
                enc.setTexture(src, index: 0)
                enc.setTexture(dst, index: 1)
                enc.setBytes(&params, length: MemoryLayout<ProbeColorParams>.stride, index: 0)
                enc.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
                enc.endEncoding()
            }
            return read(dst)
        }

        func runLocalColor(r: Float, g: Float, b: Float, saturation: Float) throws
            -> (Float, Float, Float) {
            let src = try texture()
            let dst = try texture()
            var input: [Float] = [r, g, b, 1]
            input.withUnsafeBytes { raw in
                src.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0,
                            withBytes: raw.baseAddress!, bytesPerRow: 16)
            }
            let atlasDesc = MTLTextureDescriptor()
            atlasDesc.textureType = .type2DArray
            atlasDesc.pixelFormat = .rgba32Float
            atlasDesc.width = 1
            atlasDesc.height = 1
            atlasDesc.arrayLength = 1
            atlasDesc.mipmapLevelCount = 1
            atlasDesc.usage = [.shaderRead]
            atlasDesc.storageMode = .shared
            let atlas = try XCTUnwrap(device.makeTexture(descriptor: atlasDesc))
            var coverage: [Float] = [1, 0, 0, 0]
            coverage.withUnsafeBytes { raw in
                atlas.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, slice: 0,
                              withBytes: raw.baseAddress!, bytesPerRow: 16, bytesPerImage: 16)
            }
            let pso = try library.pipeline(file: "s3_5_local_color",
                                           function: "s3_5_local_color")
            var params = ProbeLocalColorParams(
                a: SIMD4<Int32>(1, 1, 0, 0),
                b: SIMD4<Float>(0, 0, 1, 1))
            var adjust = ProbeLocalColorDesc(
                a: SIMD4<Float>(0, saturation, 1, 1))
            try runCommand { cb in
                let enc = try XCTUnwrap(cb.makeComputeCommandEncoder())
                enc.setComputePipelineState(pso)
                enc.setTexture(src, index: 0)
                enc.setTexture(atlas, index: 1)
                enc.setTexture(dst, index: 2)
                enc.setBytes(&params, length: MemoryLayout<ProbeLocalColorParams>.stride, index: 0)
                enc.setBytes(&adjust, length: MemoryLayout<ProbeLocalColorDesc>.stride, index: 1)
                enc.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                         threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
                enc.endEncoding()
            }
            return read(dst)
        }
    }

    private let peaks: [Float] = [0.999, 1.0, 1.001]

    private func channels(_ p: (Float, Float, Float)) -> [Float] { [p.0, p.1, p.2] }

    // MARK: - global S3

    /// Saturation +50 at peak 0.999 / 1.0 / 1.001 must vary continuously, and the normalised colour
    /// must be the same for every peak above 0.9 (output scales linearly with peak).
    func testGlobalColorHeadroomIsContinuousAcrossPeakOne() throws {
        let probe = try Probe()
        var outputs: [(Float, (Float, Float, Float))] = []
        for p in peaks {
            let rgb = try probe.runS3(r: p, g: 0.5 * p, b: 0.25 * p,
                                      vibrance: 0, saturation: 50)
            outputs.append((p, rgb))
            print(String(format: "806 HEADROOM global peak %.4f sat+50 → R %.5f G %.5f B %.5f",
                         p, rgb.0, rgb.1, rgb.2))
        }
        for i in 0..<(outputs.count - 1) {
            let (p0, a) = outputs[i]
            let (p1, b) = outputs[i + 1]
            let ca = channels(a), cb = channels(b)
            let maxDiff = zip(ca, cb).map { abs($0 - $1) }.max() ?? 0
            print(String(format: "806 HEADROOM global Δ(%.4f→%.4f) max |Δrgb| %.5f", p0, p1, maxDiff))
            XCTAssertLessThanOrEqual(maxDiff, 0.01,
                "peaks \(p0) and \(p1) jump by \(maxDiff) under saturation +50")
        }
        // The normalised result (= output / peak) must agree above 0.9; old code fails p = 1.0.
        let normalised = outputs.map { p, rgb in
            channels(rgb).map { $0 / p }
        }
        for i in 1..<normalised.count {
            for c in 0..<3 {
                XCTAssertEqual(normalised[i][c], normalised[0][c], accuracy: 1e-3,
                               "normalised channel \(c) drifted across peak 1.0: "
                               + "\(normalised[0][c]) vs \(normalised[i][c])")
            }
        }
    }

    // MARK: - local S3.5

    func testLocalColorHeadroomIsContinuousAcrossPeakOne() throws {
        let probe = try Probe()
        var outputs: [(Float, (Float, Float, Float))] = []
        for p in peaks {
            let rgb = try probe.runLocalColor(r: p, g: 0.5 * p, b: 0.25 * p, saturation: 50)
            outputs.append((p, rgb))
            print(String(format: "806 HEADROOM local peak %.4f sat+50 → R %.5f G %.5f B %.5f",
                         p, rgb.0, rgb.1, rgb.2))
        }
        for i in 0..<(outputs.count - 1) {
            let (p0, a) = outputs[i]
            let (p1, b) = outputs[i + 1]
            let ca = channels(a), cb = channels(b)
            let maxDiff = zip(ca, cb).map { abs($0 - $1) }.max() ?? 0
            print(String(format: "806 HEADROOM local Δ(%.4f→%.4f) max |Δrgb| %.5f", p0, p1, maxDiff))
            XCTAssertLessThanOrEqual(maxDiff, 0.01,
                "local S3.5 peaks \(p0) and \(p1) jump by \(maxDiff) under saturation +50")
        }
        let normalised = outputs.map { p, rgb in
            channels(rgb).map { $0 / p }
        }
        for i in 1..<normalised.count {
            for c in 0..<3 {
                XCTAssertEqual(normalised[i][c], normalised[0][c], accuracy: 1e-3,
                               "local normalised channel \(c) drifted across peak 1.0: "
                               + "\(normalised[0][c]) vs \(normalised[i][c])")
            }
        }
    }
}
