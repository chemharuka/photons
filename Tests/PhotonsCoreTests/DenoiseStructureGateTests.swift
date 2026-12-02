import XCTest
import Metal
@testable import PhotonsCore

/// 566-A §28 — does the S1.5 operator keep the **contrast of thin dark lines**? (contract test)
///
/// The user's report: 「细节卡片-降噪 … 大幅削减局部对比度，例如黑色的线条会被降噪给变为浅灰色」.
/// These synthetic frames contain horizontal lines of known width and contrast on a flat, noisy
/// field, so `line contrast after / before` is a direct, operator-domain (scene-linear) number —
/// no tone curve, no display quantisation in between.
///
/// Before §28 the same fixture read 85.4 % (1-px faint), 92.8 % (1-px dark) and 97.0 % (1-px
/// black) at amount 100; the structure gate lifts those to 96.0 / 96.9 / 98.3 % at a flat-grain
/// cost of 50.5 → 51.2 %. The thresholds below are the pre-§28 numbers plus a margin, so removing
/// the gate fails them and over-protecting the noise (gate forced on: grain 98.7 %) fails too.
final class DenoiseStructureGateTests: XCTestCase {

    private struct Scratch {
        let device: MTLDevice
        var cache: [String: MTLTexture] = [:]
        mutating func call(_ label: String, _ w: Int, _ h: Int,
                           _ f: MTLPixelFormat) throws -> MTLTexture {
            let key = "\(label)|\(w)x\(h)|\(f.rawValue)"
            if let t = cache[key], t.width == w, t.height == h { return t }
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: w, height: h,
                                                             mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .private
            guard let t = device.makeTexture(descriptor: d) else {
                throw NSError(domain: "probe", code: 1)
            }
            t.label = label
            cache[key] = t
            return t
        }
    }

    private func run(_ rgba: [Float16], w: Int, h: Int,
                     luma: Double, chroma: Double) throws -> [Float] {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("no Metal device") }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float,
                                                            width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .shared
        let src = try XCTUnwrap(device.makeTexture(descriptor: desc))
        rgba.withUnsafeBytes { raw in
            src.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0,
                        withBytes: raw.baseAddress!, bytesPerRow: w * 8)
        }
        var scratch = Scratch(device: device)
        func out(_ label: String) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float,
                                                             width: w, height: h, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .shared
            let t = try XCTUnwrap(device.makeTexture(descriptor: d))
            t.label = label
            return t
        }
        let base = try out("base")
        let result = try out("result")
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let cb = try XCTUnwrap(queue.makeCommandBuffer())
        try PostDenoise.encodeBase(cb: cb, source: src, destination: base, scratch: { label, ww, hh, fmt in
            try scratch.call(label, ww, hh, fmt)
        })
        try PostDenoise.mix(cb: cb, source: src, base: base, destination: result,
                            lumaNR: luma, chromaNR: chroma)
        cb.commit()
        cb.waitUntilCompleted()
        var buf = [Float16](repeating: 0, count: w * h * 4)
        buf.withUnsafeMutableBytes { raw in
            result.getBytes(raw.baseAddress!, bytesPerRow: w * 8,
                            from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        // Rec709 luma on the operator's own planes (the operator defines y that way).
        var out = [Float](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            let b = i * 4
            out[i] = 0.2126 * Float(buf[b]) + 0.7152 * Float(buf[b + 1]) + 0.0722 * Float(buf[b + 2])
        }
        return out
    }

    private struct Line {
        var y: Int
        var width: Int
        var value: Double
        var name: String
    }

    private func fixture(lines: [Line], w: Int, h: Int, grain: Double,
                         seed: UInt32 = 0x9e3779b9) -> [Float16] {
        var s = seed
        func rnd() -> Double {
            s = s &* 1664525 &+ 1013904223
            return Double(s >> 8) / Double(1 << 24)
        }
        var rgba = [Float16](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                var v = 0.18 + (rnd() - 0.5) * 2 * grain
                for line in lines where y >= line.y && y < line.y + line.width {
                    v = line.value + (rnd() - 0.5) * 2 * grain
                }
                let i = (y * w + x) * 4
                rgba[i] = Float16(v); rgba[i + 1] = Float16(v); rgba[i + 2] = Float16(v)
                rgba[i + 3] = 1
            }
        }
        return rgba
    }

    private func mean(_ luma: [Float], w: Int, rows: Range<Int>, x0: Int, x1: Int) -> Double {
        var sum = 0.0
        var n = 0
        for y in rows {
            for x in x0..<x1 { sum += Double(luma[y * w + x]); n += 1 }
        }
        return sum / Double(max(n, 1))
    }

    private func contrast(_ luma: [Float], w: Int, line: Line, x0: Int, x1: Int) -> (Double, Double) {
        let core = mean(luma, w: w, rows: line.y..<(line.y + line.width), x0: x0, x1: x1)
        let above = mean(luma, w: w, rows: (line.y - 8)..<(line.y - 4), x0: x0, x1: x1)
        let below = mean(luma, w: w, rows: (line.y + line.width + 4)..<(line.y + line.width + 8),
                         x0: x0, x1: x1)
        let bg = 0.5 * (above + below)
        return (bg - core, bg)
    }

    private func highPassRMS(_ luma: [Float], w: Int, h: Int,
                             x0: Int, x1: Int, y0: Int, y1: Int) -> Double {
        func at(_ x: Int, _ y: Int) -> Float {
            luma[min(max(y, 0), h - 1) * w + min(max(x, 0), w - 1)]
        }
        var sum = 0.0
        var n = 0
        for y in y0..<y1 {
            for x in x0..<x1 {
                let d = at(x, y) - 0.25 * (at(x - 1, y) + at(x + 1, y) + at(x, y - 1) + at(x, y + 1))
                sum += Double(d * d); n += 1
            }
        }
        return (sum / Double(max(n, 1))).squareRoot()
    }

    /// Isolated lines, four contrasts / widths, on one flat noisy field.
    func testIsolatedDarkLinesKeepTheirContrast() throws {
        let w = 512, h = 384
        let lines = [
            Line(y: 40,  width: 1, value: 0.005, name: "1px black"),
            Line(y: 88,  width: 2, value: 0.005, name: "2px black"),
            Line(y: 136, width: 3, value: 0.005, name: "3px black"),
            Line(y: 184, width: 1, value: 0.050, name: "1px dark"),
            Line(y: 232, width: 1, value: 0.120, name: "1px faint"),
            Line(y: 280, width: 2, value: 0.120, name: "2px faint"),
            Line(y: 328, width: 1, value: 0.005, name: "1px black B"),
        ]
        let src = fixture(lines: lines, w: w, h: h, grain: 0.006)
        let off = try run(src, w: w, h: h, luma: 0, chroma: 0)
        let base = try run(src, w: w, h: h, luma: 100, chroma: 0)
        let half = try run(src, w: w, h: h, luma: 50, chroma: 0)

        let gOff = highPassRMS(off, w: w, h: h, x0: 24, x1: w - 24, y0: 8, y1: 24)
        let gBase = highPassRMS(base, w: w, h: h, x0: 24, x1: w - 24, y0: 8, y1: 24)
        print(String(format: "PROBE grain (flat, high-pass) %.5f → %.5f (%.1f%% kept)",
                     gOff, gBase, 100 * gBase / gOff))

        print("PROBE line                 before    base100   keep100   half50   keep50")
        var kept: [String: Double] = [:]
        for line in lines {
            let (cOff, bg) = contrast(off, w: w, line: line, x0: 24, x1: w - 24)
            let (cBase, _) = contrast(base, w: w, line: line, x0: 24, x1: w - 24)
            let (cHalf, _) = contrast(half, w: w, line: line, x0: 24, x1: w - 24)
            kept[line.name] = cBase / max(cOff, 1e-9)
            print(String(format: "PROBE %-18@ bg=%.4f  %.5f   %.5f   %5.1f%%   %.5f   %5.1f%%",
                         line.name as NSString, bg, cOff, cBase, 100 * cBase / max(cOff, 1e-9),
                         cHalf, 100 * cHalf / max(cOff, 1e-9)))
        }
        // §28 — the structure gate is what keeps these; without it the faint 1-px line reads 85.4 %.
        XCTAssertGreaterThanOrEqual(kept["1px black"] ?? 0, 0.975,
                                    "§28: a 1-px black line keeps ≥97.5 % of its contrast")
        XCTAssertGreaterThanOrEqual(kept["1px faint"] ?? 0, 0.92,
                                    "§28: a faint 1-px line keeps ≥92 % (85.4 % before the gate)")
        XCTAssertGreaterThanOrEqual(kept["2px faint"] ?? 0, 0.90,
                                    "§28: the ±2 pair in the ridge test is what catches a 2-px line")
        // …and the gate must not have bought that by keeping the grain.
        XCTAssertLessThanOrEqual(gBase / gOff, 0.60,
                                 "§28: flat grain still falls by ≥40 % at amount 100")
        XCTAssertGreaterThanOrEqual(gBase / gOff, 0.35,
                                    "§28: a gate that protects everything would read ~0.99")
    }

    /// Dense structure: 1-px black lines every 8 px. The global σ is estimated from the frame's
    /// own derivative MAD, which this content inflates; the question is whether that alone
    /// collapses every line.
    func testDenseLinesKeepTheirContrast() throws {
        let w = 512, h = 384
        var lines: [Line] = []
        for y in stride(from: 16, to: h - 16, by: 8) {
            lines.append(Line(y: y, width: 1, value: 0.005, name: "y\(y)"))
        }
        let src = fixture(lines: lines, w: w, h: h, grain: 0.006)
        let off = try run(src, w: w, h: h, luma: 0, chroma: 0)
        let base = try run(src, w: w, h: h, luma: 100, chroma: 0)
        let half = try run(src, w: w, h: h, luma: 50, chroma: 0)

        var keepBase = 0.0, keepHalf = 0.0
        var n = 0.0
        for line in lines {
            let (cOff, _) = contrast(off, w: w, line: line, x0: 24, x1: w - 24)
            let (cBase, _) = contrast(base, w: w, line: line, x0: 24, x1: w - 24)
            let (cHalf, _) = contrast(half, w: w, line: line, x0: 24, x1: w - 24)
            keepBase += cBase / max(cOff, 1e-9)
            keepHalf += cHalf / max(cOff, 1e-9)
            n += 1
        }
        print(String(format: "PROBE dense 1px lines  contrast kept: base100 %.1f%%, half50 %.1f%%",
                     100 * keepBase / n, 100 * keepHalf / n))
        XCTAssertGreaterThanOrEqual(keepBase / n, 0.985,
                                    "§28: dense 1-px structure keeps ≥98.5 % (97.9 % before)")
    }
}
