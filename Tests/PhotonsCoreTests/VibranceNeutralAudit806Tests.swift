import XCTest
import Metal
@testable import PhotonsCore

/// 派单 806 — F172: vibrance must not tint neutral / near-neutral pixels.
///
/// The S3 vibrance term used to add `v/100 · k · (1 − s)` even at `s = 0`. `rgb_to_hsl` gives a
/// pure grey `(h=0, s=0)`, so `hue = 0` (red) left `hsl_to_rgb` with R > G = B. A near-grey pixel
/// with `d ≈ 1e-4` got the same full-strength kick on top of a hue chosen by noise. These probes run
/// the actual `s3_color` kernel on 1×1 textures and measure the output RGB.
final class VibranceNeutralAudit806Tests: XCTestCase {

    private struct ProbeColorParams {
        var a: SIMD4<Float>   // vibrance, saturation, identity, pad
        var b: SIMD4<Float>   // contentOrigin.xy, contentSize.xy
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

        func runS3(r: Float, g: Float, b: Float, vibrance: Float, saturation: Float) throws
            -> (Float, Float, Float) {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba32Float, width: 1, height: 1, mipmapped: false)
            desc.usage = [.shaderRead, .shaderWrite]
            desc.storageMode = .shared
            let src = try XCTUnwrap(device.makeTexture(descriptor: desc))
            let dst = try XCTUnwrap(device.makeTexture(descriptor: desc))
            var input: [Float] = [r, g, b, 1]
            input.withUnsafeBytes { raw in
                src.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0,
                            withBytes: raw.baseAddress!, bytesPerRow: 16)
            }
            let pso = try library.pipeline(file: "s3_color", function: "s3_color")
            var params = ProbeColorParams(
                a: SIMD4<Float>(vibrance, saturation, 0, 0),
                b: SIMD4<Float>(0, 0, 1, 1))
            let cb = try XCTUnwrap(queue.makeCommandBuffer())
            let enc = try XCTUnwrap(cb.makeComputeCommandEncoder())
            enc.setComputePipelineState(pso)
            enc.setTexture(src, index: 0)
            enc.setTexture(dst, index: 1)
            enc.setBytes(&params, length: MemoryLayout<ProbeColorParams>.stride, index: 0)
            enc.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            if let error = cb.error { throw error }

            var out = [Float](repeating: 0, count: 4)
            out.withUnsafeMutableBytes { raw in
                dst.getBytes(raw.baseAddress!, bytesPerRow: 16,
                             from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
            }
            return (out[0], out[1], out[2])
        }
    }

    // MARK: - pure grey

    /// Vibrance +12/+15 on R=G=B must return R=G=B (bit-exact for a pure grey).
    func testPureGreyStaysNeutralUnderVibrance() throws {
        let probe = try Probe()
        for level in [0.18, 0.5] {
            for v in [12.0, 15.0] {
                let out = try probe.runS3(r: Float(level), g: Float(level), b: Float(level),
                                          vibrance: Float(v), saturation: 0)
                let spread = max(out.0, out.1, out.2) - min(out.0, out.1, out.2)
                print(String(format: "806 VIB grey %.3f v=%.0f → R %.6f G %.6f B %.6f spread %.6f",
                             level, v, out.0, out.1, out.2, spread))
                XCTAssertLessThanOrEqual(spread, 1e-5,
                    "vibrance \(v) tinted a pure grey at \(level): R \(out.0) G \(out.1) B \(out.2)")
            }
        }
    }

    /// A 1e-4 channel difference is noise, not a colour: vibrance must not multiply it ~100×.
    func testNearGreyNoiseIsNotAmplifiedByVibrance() throws {
        let probe = try Probe()
        let cases: [(String, Float, Float, Float)] = [
            ("redmax", 0.1801, 0.18, 0.18),
            ("greenmax", 0.18, 0.1801, 0.18),
            ("bluemax", 0.18, 0.18, 0.1801),
            ("bright-redmax", 0.5001, 0.5, 0.5),
        ]
        for (name, r, g, b) in cases {
            let inputSpread = max(r, g, b) - min(r, g, b)
            for v in [12.0, 15.0] {
                let out = try probe.runS3(r: r, g: g, b: b,
                                          vibrance: Float(v), saturation: 0)
                let spread = max(out.0, out.1, out.2) - min(out.0, out.1, out.2)
                print(String(format: "806 VIB near-grey %@ v=%.0f → spread %.6f (input %.6f, ×%.1f)",
                             name, v, spread, inputSpread, spread / max(inputSpread, 1e-9)))
                XCTAssertLessThanOrEqual(spread, inputSpread * 1.5,
                    "\(name) v=\(v): vibrance amplified near-grey noise from \(inputSpread) to \(spread)")
            }
        }
    }

    /// The gate must not disable vibrance for real colours, and saturation on grey stays neutral.
    func testColouredPixelStillGetsVibranceAndNeutralSaturationStaysNeutral() throws {
        let probe = try Probe()
        let base = try probe.runS3(r: 0.4, g: 0.25, b: 0.2, vibrance: 0, saturation: 0)
        let lifted = try probe.runS3(r: 0.4, g: 0.25, b: 0.2, vibrance: 15, saturation: 0)
        let baseSpread = max(base.0, base.1, base.2) - min(base.0, base.1, base.2)
        let liftedSpread = max(lifted.0, lifted.1, lifted.2) - min(lifted.0, lifted.1, lifted.2)
        print(String(format: "806 VIB colour v+15 → spread %.6f → %.6f", baseSpread, liftedSpread))
        XCTAssertGreaterThan(liftedSpread, baseSpread + 0.005,
                             "the chroma gate must leave an ordinary colour's vibrance intact")

        let neutral = try probe.runS3(r: 0.18, g: 0.18, b: 0.18, vibrance: 0, saturation: 50)
        let neutralSpread = max(neutral.0, neutral.1, neutral.2)
            - min(neutral.0, neutral.1, neutral.2)
        XCTAssertLessThanOrEqual(neutralSpread, 1e-5,
                                 "saturation on a neutral grey must stay neutral")
    }
}
