import XCTest
import Metal
import PhotonsCore

/// 589 — 「显示蒙版」的红色遮罩在非 fit 缩放下形状/位置/羽化必须与 fit 一致，且不得画到照片外的
/// matte 上。
///
/// The reproduction is a synthetic photograph with an analytic radial mask (feather 0.3) shown at the
/// four cameras the ticket names: fit, 0.5×, 1:1 and 1:1 panned past the picture's right/bottom edge
/// (the screenshot's matte). Coverage is read back from the atlas the overlay itself consumes
/// (`maskAtlas`) and resampled into **source** coordinates through the frame's own `photoQuad`, so the
/// three numbers A asks for mean the same thing at every scale.
///
/// The matte assertion is made on the real overlay frames: `photoQuad` decides what is photograph,
/// and every byte outside it must equal the same frame rendered with 显示蒙版 off. Before the fix a
/// linear/inverted/luminance mask was evaluated against the whole *canvas* (the 0.5× window is larger
/// than the picture), so that band was painted solid red with a hard edge at the photo boundary.
final class MaskOverlayScale589Tests: XCTestCase {

    private let sourceW = 1200
    private let sourceH = 800
    private let canvas = ImageSize(width: 800, height: 600)
    private let fitScale = 2.0 / 3.0

    // MARK: - fixtures

    private func image() -> LinearImage {
        var rgba = [Float16](repeating: 0, count: sourceW * sourceH * 4)
        for y in 0..<sourceH {
            for x in 0..<sourceW {
                let o = (y * sourceW + x) * 4
                let u = Double(x) / Double(sourceW - 1)
                let v = Double(y) / Double(sourceH - 1)
                rgba[o] = Float16(0.03 + 0.70 * u)
                rgba[o + 1] = Float16(0.04 + 0.60 * v)
                rgba[o + 2] = Float16(0.06 + 0.40 * (1 - u) * v)
                rgba[o + 3] = 1
            }
        }
        return LinearImage(width: sourceW, height: sourceH, rgba: rgba,
                           colorSpace: "extendedLinearSRGB", decoderVersion: "synthetic")
    }

    private func flatImage(_ value: Float = 0.18, width: Int = 200, height: Int = 160) -> LinearImage {
        var rgba = [Float16](repeating: 0, count: width * height * 4)
        for i in 0..<(width * height) {
            let o = i * 4
            rgba[o] = Float16(value); rgba[o + 1] = Float16(value)
            rgba[o + 2] = Float16(value); rgba[o + 3] = 1
        }
        return LinearImage(width: width, height: height, rgba: rgba,
                           colorSpace: "extendedLinearSRGB", decoderVersion: "synthetic")
    }

    private func graph(_ identity: String, _ image: LinearImage? = nil) throws -> RenderGraph {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        return try RenderGraph(input: RenderInput(image: image ?? self.image(), identity: identity))
    }

    private let maskID = "m-589-radial"

    private func radialDocument(showing: Bool, invert: Bool = false) -> EditModel {
        let mask = Mask(id: maskID, name: "radial", invert: invert, feather: 0,
                        components: [MaskComponent(id: "r1", feather: 0.3,
                                                   shape: .radialGradient(
                                                    RadialGradientShape(center: NormalizedPoint(0.68, 0.68),
                                                                        radius: NormalizedPoint(0.10, 0.10))))])
        var e = EditModel.neutral
        e.masks = [mask]
        e.showMaskID = showing ? mask.id : nil
        return e
    }

    private func linearDocument(showing: Bool) -> EditModel {
        let mask = Mask(id: "m-589-linear", name: "linear", feather: 0,
                        components: [MaskComponent(id: "l1", feather: 0.02,
                                                   shape: .linearGradient(
                                                    LinearGradientShape(start: NormalizedPoint(0.2, 0.2),
                                                                        end: NormalizedPoint(0.8, 0.8))))])
        var e = EditModel.neutral
        e.masks = [mask]
        e.showMaskID = showing ? mask.id : nil
        return e
    }

    private func luminanceDocument(showing: Bool) -> EditModel {
        let mask = Mask(id: "m-589-luma", name: "luma", feather: 0,
                        components: [MaskComponent(id: "u1", feather: 0.0,
                                                   shape: .luminanceRange(
                                                    LuminanceRangeShape(low: 0, high: 0.06)))])
        var e = EditModel.neutral
        e.masks = [mask]
        e.showMaskID = showing ? mask.id : nil
        return e
    }

    // MARK: - cameras

    private struct Mode {
        let name: String
        let scale: Double
        let window: ImageRect?
    }

    /// fit, 0.5×, 1:1, and 1:1 panned so the picture's right/bottom edge sits inside the canvas with
    /// matte beyond it (the screenshot's shape). At 0.5× the window is larger than the picture — the
    /// other way matte appears.
    private func modes() -> [Mode] {
        [
            Mode(name: "fit", scale: fitScale, window: nil),
            Mode(name: "0.5x", scale: 0.5,
                 window: ImageRect(x: -100, y: -100, width: 800, height: 600)),
            Mode(name: "1:1", scale: 1,
                 window: ImageRect(x: 200, y: 100, width: 800, height: 600)),
            Mode(name: "1:1+pan", scale: 1,
                 window: ImageRect(x: 700, y: 400, width: 800, height: 600)),
        ]
    }

    private func options(_ m: Mode, pixels: Bool, cache: Bool = false) -> RenderOptions {
        RenderOptions(canvas: canvas, canvasRole: .export, scale: m.scale, outputWindow: m.window,
                      useCache: cache, wantsPixels: pixels)
    }

    private func render(_ graph: RenderGraph, _ doc: EditModel, _ m: Mode) throws -> RenderResult {
        try graph.render(doc, options: options(m, pixels: true))
    }

    // MARK: - source-space resampling

    private struct Quad {
        let o: CGPoint, ex: CGPoint, ey: CGPoint
        init(_ q: [CGPoint]) { o = q[0]; ex = q[1]; ey = q[3] }
        func canvas(_ u: Double, _ v: Double) -> (x: Double, y: Double) {
            (Double(o.x) + u * Double(ex.x - o.x) + v * Double(ey.x - o.x),
             Double(o.y) + u * Double(ex.y - o.y) + v * Double(ey.y - o.y))
        }
    }

    private func bilinear(_ values: [Float], _ w: Int, _ h: Int, x: Double, y: Double) -> Float {
        let x0 = max(0, min(w - 1, Int(floor(x)))), y0 = max(0, min(h - 1, Int(floor(y))))
        let x1 = min(w - 1, x0 + 1), y1 = min(h - 1, y0 + 1)
        let fx = Float(max(0, min(1, x - Double(x0)))), fy = Float(max(0, min(1, y - Double(y0))))
        let a = values[y0 * w + x0] * (1 - fx) + values[y0 * w + x1] * fx
        let b = values[y1 * w + x0] * (1 - fx) + values[y1 * w + x1] * fx
        return a * (1 - fy) + b * fy
    }

    /// Coverage at every **source pixel centre** (1200 × 800), through the frame's `photoQuad`.
    /// `nil` where that source point is outside this frame's canvas.
    private func sourceCoverage(_ coverage: [Float], _ covW: Int, _ covH: Int,
                                quad: Quad) -> [Double?] {
        var out = [Double?](repeating: nil, count: sourceW * sourceH)
        for sy in 0..<sourceH {
            for sx in 0..<sourceW {
                let u = (Double(sx) + 0.5) / Double(sourceW)
                let v = (Double(sy) + 0.5) / Double(sourceH)
                let c = quad.canvas(u, v)
                guard c.x >= 0, c.y >= 0, c.x < Double(covW), c.y < Double(covH) else { continue }
                out[sy * sourceW + sx] = Double(bilinear(coverage, covW, covH, x: c.x, y: c.y))
            }
        }
        return out
    }

    private struct Metrics {
        var area: Double
        var bbox: (x0: Double, y0: Double, x1: Double, y1: Double)
        var edge: Double
    }

    /// The same source cells for all four cameras (the pan window cannot see the top-left of the
    /// photograph), so the area denominator is fixed rather than "whatever this window shows".
    private func commonDomain(_ frames: [[Double?]]) -> [Bool] {
        var common = [Bool](repeating: true, count: sourceW * sourceH)
        for f in frames {
            for i in f.indices where f[i] == nil { common[i] = false }
        }
        return common
    }

    private func metrics(_ coverage: [Double?], common: [Bool],
                         centreRow: Int) -> Metrics {
        var sum = 0.0, n = 0
        var x0 = Double.infinity, y0 = Double.infinity
        var x1 = -Double.infinity, y1 = -Double.infinity
        for sy in 0..<sourceH {
            for sx in 0..<sourceW where common[sy * sourceW + sx] {
                guard let c = coverage[sy * sourceW + sx] else { continue }
                sum += c; n += 1
                if c > 0.5 {
                    x0 = min(x0, Double(sx)); y0 = min(y0, Double(sy))
                    x1 = max(x1, Double(sx + 1)); y1 = max(y1, Double(sy + 1))
                }
            }
        }
        var w01 = -1.0, w09 = -1.0
        for sx in 0..<sourceW {
            guard common[centreRow * sourceW + sx],
                  let c = coverage[centreRow * sourceW + sx] else { continue }
            if w01 < 0 && c >= 0.1 { w01 = Double(sx) }
            if w09 < 0 && c >= 0.9 { w09 = Double(sx) }
        }
        return Metrics(area: n > 0 ? sum / Double(n) : .nan,
                       bbox: (x0, y0, x1, y1), edge: w09 - w01)
    }

    // MARK: - A — scale invariance

    func testMaskIsScaleInvariantAcrossFitHalfOneToOneAndPan() throws {
        let doc = radialDocument(showing: false)
        var coverages: [[Double?]] = []
        var frames: [(Mode, Metrics)] = []

        // The pan window shows source from (700, 400); the common domain is the intersection of all
        // four canvases, so every metric below is measured on the same source cells.
        for m in modes() {
            let g = try graph("589-A-\(m.name)")
            let plain = try g.render(doc, options: options(m, pixels: false))
            let quad = Quad(try XCTUnwrap(plain.photoQuad))
            let atlas = try XCTUnwrap(g.maskAtlas(doc, options: options(m, pixels: false)))
            let cov = try XCTUnwrap(atlas.slice(forMask: maskID))
            coverages.append(sourceCoverage(cov, atlas.width, atlas.height, quad: quad))
        }
        let common = commonDomain(coverages)
        let centreRow = Int(0.68 * Double(sourceH))
        for (i, m) in modes().enumerated() {
            let mm = metrics(coverages[i], common: common, centreRow: centreRow)
            frames.append((m, mm))
            print("[589] A \(m.name): area=\(String(format: "%.5f", mm.area))"
                  + " bbox=\(String(format: "%.1f", mm.bbox.x0)),\(String(format: "%.1f", mm.bbox.y0))"
                  + "…\(String(format: "%.1f", mm.bbox.x1)),\(String(format: "%.1f", mm.bbox.y1))"
                  + " edge=\(String(format: "%.2f", mm.edge)) px")
        }

        let areas = frames.map(\.1.area)
        let meanArea = areas.reduce(0, +) / Double(areas.count)
        XCTAssertLessThanOrEqual(areas.max()! - areas.min()!, 0.01 * meanArea + 1e-9,
                                 "red area fraction moves with the camera: \(areas)")

        let fitBox = frames[0].1.bbox
        for (m, mm) in frames.dropFirst() {
            XCTAssertLessThanOrEqual(abs(mm.bbox.x0 - fitBox.x0), 2, "\(m.name) bbox x0")
            XCTAssertLessThanOrEqual(abs(mm.bbox.y0 - fitBox.y0), 2, "\(m.name) bbox y0")
            XCTAssertLessThanOrEqual(abs(mm.bbox.x1 - fitBox.x1), 2, "\(m.name) bbox x1")
            XCTAssertLessThanOrEqual(abs(mm.bbox.y1 - fitBox.y1), 2, "\(m.name) bbox y1")
            XCTAssertLessThanOrEqual(abs(mm.edge - frames[0].1.edge), 1.0,
                                     "\(m.name) feather transition width")
        }
    }

    // MARK: - B — the matte is not part of the photograph

    /// A mask that covers *everything outside its circle* is the strongest form of the bug: with the
    /// picture's rect not applied, the 0.5× window's matte and the panned frame's right/bottom band are
    /// "outside the circle" too and come back solid red. A luminance mask that selects the background
    /// (0) is the screenshot's shape: a picture predicate evaluated on black matte.
    func testOverlayLeavesEveryPixelOutsideThePhotographByteIdentical() throws {
        let docs: [(String, (Bool) -> EditModel)] = [
            ("inverted radial", { self.radialDocument(showing: $0, invert: true) }),
            ("luminance", { self.luminanceDocument(showing: $0) }),
            ("linear", { self.linearDocument(showing: $0) }),
        ]
        for (kind, document) in docs {
            for m in modes() {
                let g = try graph("589-B-\(kind)-\(m.name)")
                let plain = try render(g, document(false), m)
                let shown = try render(g, document(true), m)
                let plainPixels = try XCTUnwrap(plain.display)
                let shownPixels = try XCTUnwrap(shown.display)
                let photo = plain.drawnRect

                var outside = 0, changed = 0
                for y in 0..<canvas.height {
                    for x in 0..<canvas.width {
                        if x >= photo.x && x < photo.maxX && y >= photo.y && y < photo.maxY {
                            continue
                        }
                        outside += 1
                        let o = (y * canvas.width + x) * 4
                        if shownPixels.rgba[o] != plainPixels.rgba[o]
                            || shownPixels.rgba[o + 1] != plainPixels.rgba[o + 1]
                            || shownPixels.rgba[o + 2] != plainPixels.rgba[o + 2]
                            || shownPixels.rgba[o + 3] != plainPixels.rgba[o + 3] {
                            changed += 1
                        }
                    }
                }
                print("[589] B \(kind) \(m.name): outside=\(outside) changed=\(changed)")
                XCTAssertEqual(changed, 0,
                               "\(kind) at \(m.name): \(changed)/\(outside) pixels outside the "
                               + "photograph \(photo) were painted (display11 显示蒙版)")
                if m.window != nil, m.name != "1:1" {
                    XCTAssertGreaterThan(outside, 1000, "\(m.name) must actually have matte to test")
                }
            }
        }
    }

    /// The same clip at the atlas, where the acceptance names it: `coverage == 0` outside the picture
    /// rect for a mask whose *predicate* would be 1 there (luminance selects the black background).
    func testAtlasCoverageIsExactlyZeroOutsideThePhotograph() throws {
        let doc = luminanceDocument(showing: false)
        for m in modes() {
            let g = try graph("589-B-atlas-\(m.name)")
            let plain = try g.render(doc, options: options(m, pixels: false))
            let photo = plain.drawnRect
            let atlas = try XCTUnwrap(g.maskAtlas(doc, options: options(m, pixels: false)))
            let cov = try XCTUnwrap(atlas.slice(forMask: "m-589-luma"))
            var first: (Int, Int)?
            for y in 0..<atlas.height {
                for x in 0..<atlas.width {
                    let inside = x >= photo.x && x < photo.maxX && y >= photo.y && y < photo.maxY
                    if !inside, cov[y * atlas.width + x] != 0 {
                        first = (x, y)
                        break
                    }
                }
                if first != nil { break }
            }
            XCTAssertNil(first, "\(m.name): coverage at \(String(describing: first)) is outside "
                         + "the photograph \(photo)")
        }
    }

    // MARK: - the overlay/atlas slots do not carry one camera into the next

    /// 589 §4 — a camera change must submit both the atlas and the overlay. The slot keys already
    /// carry the canvas, window, drawn rect and the whole geometry chain; this pins the behaviour a
    /// false-hit would show: a panned frame reusing the previous camera's red.
    func testACameraChangeMissesTheMaskAndOverlaySlots() throws {
        let g = try graph("589-cache")
        let doc = linearDocument(showing: true)
        for m in modes() {
            let fresh = try graph("589-cache-ref-\(m.name)")
                .render(doc, options: options(m, pixels: true))
            let cached = try g.render(doc, options: options(m, pixels: true, cache: true))
            XCTAssertEqual(try XCTUnwrap(cached.display).sha256(),
                           try XCTUnwrap(fresh.display).sha256(),
                           "\(m.name): the cached frame is not the fresh frame")
            XCTAssertEqual(cached.maskReport?.showMaskReused, false,
                           "\(m.name): the overlay slot answered for another camera")
            XCTAssertTrue(cached.showsMask)
        }
    }

    // MARK: - C — the blend strength is still 0.5 · coverage

    /// On a flat picture the display-encoded math is exact: `out = mix(plain, red, 0.5·c)`. A mask that
    /// came back "solid 1.0" would fail the full-coverage pixel (0.5 red, not 1.0) and the transition
    /// pixel would not lie between the two.
    func testOverlayPixelsAreMixOfTheFrameAndRedAtHalfTheCoverage() throws {
        let g = try graph("589-C", flatImage())
        let doc = radialDocument(showing: true)
        let plainDoc = radialDocument(showing: false)
        let opts = RenderOptions(canvas: ImageSize(width: 200, height: 160), scale: 1,
                                 useCache: false, wantsPixels: true)
        let shown = try XCTUnwrap(g.render(doc, options: opts).display)
        let plain = try XCTUnwrap(g.render(plainDoc, options: opts).display)
        let atlas = try XCTUnwrap(g.maskAtlas(plainDoc, options: opts))
        let cov = try XCTUnwrap(atlas.slice(forMask: maskID))

        var sawFull = false, sawPartial = false, worst = 0.0
        for y in 0..<shown.height {
            for x in 0..<shown.width {
                let c = Double(cov[y * atlas.width + x])
                let o = (y * shown.width + x) * 4
                let a = 0.5 * c
                for ch in 0..<3 {
                    let base = Double(plain.rgba[o + ch])
                    let red: Double = ch == 0 ? 1 : 0
                    let expected = base * (1 - a) + red * a
                    worst = max(worst, abs(Double(shown.rgba[o + ch]) - expected))
                }
                if c > 0.99 { sawFull = true }
                if c > 0.1 && c < 0.9 { sawPartial = true }
            }
        }
        print("[589] C: worst |frame - mix| = \(worst), full=\(sawFull), partial=\(sawPartial)")
        XCTAssertLessThanOrEqual(worst, 2.0 / 255.0, "the overlay is not 0.5 · coverage")
        XCTAssertTrue(sawFull, "the fixture never reaches full coverage")
        XCTAssertTrue(sawPartial, "the fixture has no feather transition to measure")
    }
}
