import XCTest
import Metal
@testable import PhotonsCore

final class FilmRenderTests: XCTestCase {
    typealias RGB = SIMD3<Float>

    func graph(_ w: Int = 96, _ h: Int = 48, pixel: (Int, Int) -> RGB) throws -> RenderGraph {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("No Metal device") }
        var rgba = [Float16]()
        rgba.reserveCapacity(4 * w * h)
        for y in 0..<h {
            for x in 0..<w {
                let rgb = pixel(x, y)
                rgba += [Float16(rgb.x), Float16(rgb.y), Float16(rgb.z), 1]
            }
        }
        let image = LinearImage(width: w, height: h, rgba: rgba,
                                colorSpace: "extendedLinearSRGB", decoderVersion: "film-test")
        return try RenderGraph(input: RenderInput(image: image, identity: "film-test"))
    }

    func pixels(_ graph: RenderGraph, _ edit: EditModel, linear: Bool = false,
                window: ImageRect? = nil, cache: Bool = true) throws -> [Float16] {
        let options = RenderOptions(outputWindow: window, display: .init(linearOutput: linear), useCache: cache)
        return try XCTUnwrap(graph.render(edit, options: options).display).rgba
    }

    func testFilmTableAccountsForEverySliceAndCanBeReleased() throws {
        let g = try graph { _,_ in RGB(0.5, 0.22, 0.12) }
        let edit = EditModel(film: .init(stock: .portra400))
        _ = try pixels(g, edit)
        let bytes = 97 * 97 * 97 * 8
        XCTAssertEqual(g.heldBytesBySlot["filmLUT"], bytes)
        XCTAssertGreaterThanOrEqual(g.heldTextureBytes, bytes)
        XCTAssertGreaterThanOrEqual(g.releaseAllTextures(), bytes)
        XCTAssertNil(g.heldBytesBySlot["filmLUT"])
        _ = try pixels(g, edit)
        g.invalidateCache()
        XCTAssertNil(g.heldBytesBySlot["filmLUT"])
    }

    func testAllStocksMatchFilmLabAndBypassIsExact() throws {
        // FilmLab 1.0 render_linear([.50, .22, .12]) reference values.
        let reference: [RGB] = [RGB(184,135,107), RGB(186,137,107), RGB(186,137,104),
            RGB(181,138,106), RGB(180,136,109), RGB(182,139,107), RGB(181,136,109),
            RGB(184,138,105), RGB(191,144,108), RGB(191,145,114), RGB(191,139,97), RGB(183,137,107)]
        let g = try graph { _,_ in RGB(0.50, 0.22, 0.12) }
        var edit = EditModel.neutral
        let initial = try pixels(g, edit)
        XCTAssertEqual(FilmStock.allCases.count, reference.count)
        for (stock, expected) in zip(FilmStock.allCases, reference) {
            edit.film.stock = stock
            let out = try pixels(g, edit)
            for c in 0..<3 {
                XCTAssertEqual(Float(out[c]) * 255, expected[c], accuracy: 1.1, stock.rawValue)
            }
        }
        edit.film.stock = nil
        XCTAssertEqual(try pixels(g, edit), initial)
        XCTAssertFalse(edit.renderStages.contains(.film))
    }

    func testFilmExposureSamplesFilmLabThenCompensatesInLinearLight() throws {
        // FilmLab render_linear([.50, .22, .12], "Portra400", ev=stops).
        // Undo only the 8-bit transfer and apply the opposite exposure once.
        let samples: [(Double, RGB)] = [
            (-3, RGB(67,32,17)), (-1, RGB(145,95,69)), (-0.5, RGB(166,115,87)),
            (0, RGB(186,137,107)), (0.5, RGB(203,159,129)),
            (1, RGB(218,179,152)), (3, RGB(254,233,221))
        ]
        let g = try graph { _, _ in RGB(0.5, 0.22, 0.12) }
        var edit = EditModel(film: .init(stock: .portra400))
        for (ev, reference) in samples {
            edit.film.exposure = ev
            let result = try pixels(g, edit, linear: true)
            for c in 0..<3 {
                let code = reference[c] / 255
                let expected = pow((code + 0.055) / 1.055, 2.4) * Float(exp2(-ev))
                // Half a Python 8-bit code can span 0.006 in linear RGB at −3 EV.
                XCTAssertEqual(Float(result[c]), expected, accuracy: 0.008, "EV \(ev), channel \(c)")
            }
            XCTAssertEqual(result[3], 1)
            XCTAssertEqual(result, try pixels(g, edit, linear: true, cache: false))
        }
    }

    func testFilmExposureChangesShadowAndHighlightContrastOnGrey() throws {
        let g = try graph { x, _ in RGB(repeating: x < 48 ? 0.02 : 0.72) }
        var edit = EditModel(film: .init(stock: .portra400))
        edit.sharpen.amount = 0
        let base = try pixels(g, edit, linear: true)
        edit.film.exposure = 1
        let shifted = try pixels(g, edit, linear: true)
        // A global −1 EV leaves the toe lifted and the shoulder compressed.
        // The previous per-pixel luminance match suppressed both changes.
        func y(_ data: [Float16], _ x: Int) -> Float {
            let i = 4 * x
            return Float(data[i]) * 0.2126 + Float(data[i+1]) * 0.7152 + Float(data[i+2]) * 0.0722
        }
        XCTAssertGreaterThan(y(shifted, 24), y(base, 24) * 1.4)
        XCTAssertLessThan(y(shifted, 72), y(base, 72) * 0.8)
    }

    func testLightExposureRemainsIndependentWithAndWithoutMTF() throws {
        let g = try graph(1024, 16) { _, _ in RGB(1.2, 0.28, 0.12) }
        for mtf in [false, true] {
            for ev in [-1.0, 1.0] {
                var edit = EditModel(film: .init(stock: .portra400, exposure: ev, mtf: mtf))
                edit.sharpen.amount = 0
                edit.light.exposure = 0.5
                let result = try pixels(g, edit, linear: true)
                // On a constant field MTF has unity DC gain at every scale.
                var reference = edit
                reference.film.exposure = 0
                reference.light.exposure += ev
                let developed = try pixels(g, reference, linear: true)
                for c in 0..<3 {
                    XCTAssertEqual(Float(result[c]), Float(developed[c]) * Float(exp2(-ev)),
                                   accuracy: 0.005, "MTF \(mtf), EV \(ev)")
                }
                if ev < 0 { XCTAssertGreaterThan(result[0], 1, "preserve linear headroom") }
                XCTAssertEqual(edit.light.exposure, 0.5)
            }
        }
    }

    func testDefaultSharpenDoesNotClipFilmInputAndMatteStaysBlack() throws {
        let g = try graph { x,_ in RGB(repeating: x < 48 ? 4.925 : 8.0) }
        var edit = EditModel.neutral
        _ = try pixels(g, edit)
        edit.film.stock = .portra400
        let data = try pixels(g, edit)
        XCTAssertGreaterThan(Float(data[4*72]), Float(data[4*24]) + 0.004)
        let boxed = try XCTUnwrap(g.render(edit, options: .init(canvas: ImageSize(width: 96, height: 96))).display)
        XCTAssertEqual(Array(boxed.rgba.prefix(3)), [0,0,0])
    }
}

extension FilmRenderTests {
    func testMTFRespectsFlatFieldsAndChangesWithExposureAndFrameScale() throws {
        // Odd sizes also exercise the last partial threadgroup and downsample cell.
        for width in [961, 2401] {
            let g = try graph(width, 33) { x, _ in
                RGB(repeating: x < width/2 ? 0.18 : (x.isMultiple(of: 2) ? 0.08 : 0.45))
            }
            var edit = EditModel(film: .init(stock: .portra400))
            edit.sharpen.amount = 0
            let base = try pixels(g, edit)
            edit.film.mtf = true
            let filtered = try pixels(g, edit)
            XCTAssertTrue(filtered.allSatisfy { $0.isFinite })
            for c in 0..<3 {
                XCTAssertEqual(Float(filtered[c]), Float(base[c]), accuracy: 0.001)
            }
            let i = 4 * (width - 50)
            XCTAssertGreaterThan(abs(Float(filtered[i]) - Float(base[i])), 0.001)
            // Measure the effect of the filter separately from the color response.
            edit.film.exposure = -2
            let under = try pixels(g, edit)
            edit.film.mtf = false
            let plain = try pixels(g, edit)
            let first = Float(filtered[i]) - Float(base[i])
            let second = Float(under[i]) - Float(plain[i])
            XCTAssertGreaterThan(abs(first - second), 0.001)
        }
    }

    func testTinyPreviewBypassesUnstableMTFFit() throws {
        let g = try graph(224, 40) { x,_ in RGB(repeating: Float(x%10) / 10) }
        var edit = EditModel(film: .init(stock: .rdpIII))
        let unfiltered = try pixels(g, edit)
        edit.film.mtf = true
        XCTAssertEqual(try pixels(g, edit), unfiltered)
    }

    func testEqualPixelDensityGivesTheSameMTFAndGrainAcrossFilmFormats() throws {
        // Different panoramas, all sampled at 60 pixels per millimetre.
        let widths: [(FilmFormat, Int)] = [(.aps, 1416), (.film135, 2160), (.sixByNine, 5040),
                                            (.fourByFive, 7620), (.eightByTen, 15240)]
        var reference: [Float16]?
        for (format, width) in widths {
            let g = try graph(width, 16) { x, _ in RGB(repeating: x.isMultiple(of: 2) ? 0.1 : 0.4) }
            var edit = EditModel(film: .init(stock: .portra400, mtf: true, grain: true, format: format))
            edit.sharpen.amount = 0
            let full = try pixels(g, edit)
            let patch = Array(full[512*4 ..< 576*4])
            if let reference {
                XCTAssertEqual(patch, reference, format.rawValue)
            } else {
                reference = patch
            }
        }
    }

    func testFormatControlsEachSpatialEffectWithoutChangingFilmColour() throws {
        let g = try graph(6000, 24) { x, _ in RGB(repeating: x.isMultiple(of: 2) ? 0.1 : 0.4) }
        var edit = EditModel(film: .init(stock: .portra400))
        edit.sharpen.amount = 0
        for (mtf, grain) in [(false, false), (true, false), (false, true), (true, true)] {
            edit.film.mtf = mtf
            edit.film.grain = grain
            edit.film.format = .film135
            let small = try pixels(g, edit)
            edit.film.format = .fourByFive
            let large = try pixels(g, edit)
            XCTAssertEqual(small != large, mtf || grain)
            let window = try pixels(g, edit, window: .init(x: 1200, y: 0, width: 400, height: 24), cache: false)
            for i in 0..<48 {
                XCTAssertEqual(Float(large[1400*4+i]), Float(window[200*4+i]), accuracy: 0.002)
            }
        }
    }

    func testMTFWindowUsesWholeFrameScaleAndLeavesMatteAlone() throws {
        let g = try graph(3000, 48) { x, _ in RGB(repeating: x.isMultiple(of: 2) ? 0.1 : 0.4) }
        var edit = EditModel(film: .init(stock: .vision5207, mtf: true))
        edit.sharpen.amount = 0
        let full = try pixels(g, edit)
        // Python apply_mtf on alternating .1 / .4 scene grey at 3000 px.
        let expected: [Float] = [114,105,101,145,155,159]
        for i in expected.indices {
            XCTAssertEqual(Float(full[1400*4 + (i/3)*4 + i%3])*255, expected[i], accuracy: 1.5)
        }
        let crop = try pixels(g, edit, window: .init(x: 1200, y: 0, width: 400, height: 48))
        for i in 0..<24 {
            XCTAssertEqual(Float(full[1400*4+i]), Float(crop[200*4+i]), accuracy: 0.002)
        }
        let boxed = try XCTUnwrap(g.render(edit, options: .init(canvas: .init(width: 640, height: 160))).display)
        XCTAssertEqual(Array(boxed.rgba.prefix(3)), [0,0,0])
    }
}

extension FilmRenderTests {
    func testGrainIsStableWhenPanningAndWithMTF() throws {
        let g = try graph(2400, 48) { _,_ in RGB(repeating: 0.18) }
        var edit = EditModel(film: .init(stock: .vision5219))
        edit.sharpen.amount = 0
        for mtf in [false, true] {
            edit.film.mtf = mtf
            edit.film.grain = false
            let plain = try pixels(g, edit)
            edit.film.grain = true
            let full = try pixels(g, edit)
            XCTAssertNotEqual(full, plain)
            XCTAssertEqual(full, try pixels(g, edit, cache: false))
            let window = try pixels(g, edit, window: .init(x: 365, y: 0, width: 512, height: 48))
            for y in 0..<48 {
                let i = (2400*y+365)*4
                let j = 512*y*4
                XCTAssertEqual(full[i..<(i+2048)], window[j..<(j+2048)])
            }
        }
    }

    func testGrainEnergyTracksStockSpeedAndFilmExposure() throws {
        let g = try graph(6000, 12) { _,_ in RGB(repeating: 0.18) }
        func energy(_ stock: FilmStock, _ shift: Double) throws -> Double {
            var e = EditModel(film: .init(stock: stock, exposure: shift))
            e.sharpen.amount = 0
            let plain = try pixels(g, e)
            e.film.grain = true
            let grained = try pixels(g, e)
            var sum = 0.0, squares = 0.0
            for i in stride(from: 1, to: plain.count, by: 4) {
                let d = Double(grained[i]) - Double(plain[i])
                sum += d
                squares += d * d
            }
            let count = Double(plain.count / 4)
            XCTAssertEqual(sum / count, 0, accuracy: 0.001)
            return squares / count
        }
        let normal = try energy(.portra400, 0)
        XCTAssertGreaterThan(normal, try energy(.vision5203, 0))
        XCTAssertGreaterThan(try energy(.portra400, -2), normal)
        XCTAssertLessThan(try energy(.portra400, 2), normal)
    }
}
