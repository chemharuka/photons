import XCTest
import Metal
import PhotonsCore

/// 803 — F49/F50/F51 geometry audit:
///
///   · F49: an inverted mask (mask-level or component-level) covers everything outside its shape, so
///     its dirty region is the whole photograph — tiled/incremental renders must equal full-frame.
///   · F50: flips happen in **photo** space, not crop-window space, for both the atlas and
///     `MaskCanvasMapping.canvasPoint`.
///   · F51: a keystone's composed sampling matrix reaches the mask atlas and the host bounds map, so
///     a mask lands on the warped picture and its AABB contains that landing.
final class MaskGeometryAudit803Tests: XCTestCase {

    private func requireMetal() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
    }

    private func makeGraph(_ image: LinearImage, identity: String = "audit-803",
                           semantic: SemanticMatteProvider? = nil) throws -> RenderGraph {
        try requireMetal()
        if let semantic {
            return try RenderGraph(input: RenderInput(image: image, identity: identity),
                                   semanticMatte: semantic)
        }
        return try RenderGraph(input: RenderInput(image: image, identity: identity))
    }

    private func flatImage(_ value: Float = 0.18, width: Int = 160, height: Int = 100) -> LinearImage {
        var rgba = [Float16](repeating: 0, count: width * height * 4)
        for i in 0..<(width * height) {
            let o = i * 4
            rgba[o] = Float16(value); rgba[o + 1] = Float16(value)
            rgba[o + 2] = Float16(value); rgba[o + 3] = 1
        }
        return LinearImage(width: width, height: height, rgba: rgba,
                           colorSpace: "extendedLinearSRGB", decoderVersion: "synthetic-803")
    }

    /// Flat 0.05 with one soft dot at a known source point.
    private func dotImage(width: Int, height: Int, at p: NormalizedPoint,
                          sigma: Double = 5) -> LinearImage {
        var rgba = [Float16](repeating: 0, count: width * height * 4)
        let bg: Float = 0.05
        let cx = p.x * Double(width), cy = p.y * Double(height)
        let reach = sigma * 4
        let x0 = max(0, Int((cx - reach).rounded(.down)))
        let x1 = min(width, Int((cx + reach).rounded(.up)) + 1)
        let y0 = max(0, Int((cy - reach).rounded(.down)))
        let y1 = min(height, Int((cy + reach).rounded(.up)) + 1)
        for i in 0..<(width * height) {
            let o = i * 4
            rgba[o] = Float16(bg); rgba[o + 1] = Float16(bg); rgba[o + 2] = Float16(bg)
            rgba[o + 3] = 1
        }
        for y in y0..<y1 {
            for x in x0..<x1 {
                let dx = Double(x) + 0.5 - cx, dy = Double(y) + 0.5 - cy
                let v = bg + 0.95 * Float(exp(-(dx * dx + dy * dy) / (2 * sigma * sigma)))
                let o = (y * width + x) * 4
                rgba[o] = Float16(v); rgba[o + 1] = Float16(v); rgba[o + 2] = Float16(v)
            }
        }
        return LinearImage(width: width, height: height, rgba: rgba,
                           colorSpace: "extendedLinearSRGB", decoderVersion: "synthetic-803")
    }

    private func maskCentroid(_ dump: MaskAtlasDump, slice: Int) -> (x: Double, y: Double) {
        let values = dump.slices[slice]
        var sx = 0.0, sy = 0.0, sw = 0.0
        for y in 0..<dump.height {
            let row = y * dump.width
            for x in 0..<dump.width {
                let w = Double(values[row + x])
                if w <= 0 { continue }
                sx += Double(x) * w
                sy += Double(y) * w
                sw += w
            }
        }
        XCTAssertGreaterThan(sw, 0, "the probe mask has no coverage at all")
        return sw > 0 ? (sx / sw, sy / sw) : (0, 0)
    }

    private func pictureCentroid(_ image: DisplayImage) -> (x: Double, y: Double) {
        var bg = Double.infinity
        for i in stride(from: 0, to: image.width * image.height * 4, by: 4) {
            let luma = (Double(image.rgba[i]) + Double(image.rgba[i + 1])
                        + Double(image.rgba[i + 2])) / 3
            if luma > 1e-4 { bg = min(bg, luma) }
        }
        guard bg.isFinite else { return (0, 0) }
        var sx = 0.0, sy = 0.0, sw = 0.0
        for y in 0..<image.height {
            let row = y * image.width
            for x in 0..<image.width {
                let o = (row + x) * 4
                let luma = (Double(image.rgba[o]) + Double(image.rgba[o + 1])
                            + Double(image.rgba[o + 2])) / 3
                let w = luma - bg
                if w <= 1e-4 { continue }
                sx += Double(x) * w
                sy += Double(y) * w
                sw += w
            }
        }
        XCTAssertGreaterThan(sw, 1e-3, "the dot is not in the frame at all")
        return sw > 0 ? (sx / sw, sy / sw) : (0, 0)
    }

    // MARK: - F49: inverted masks dirty the whole photograph

    func testInvertedMaskDirtySetCoversWholePhoto() throws {
        let source = ImageSize(width: 200, height: 120)
        let mapping = MaskCanvasMapping(geometry: .identity, source: source,
                                        content: source, canvas: source, origin: (0, 0))
        let circle = MaskShape.radialGradient(RadialGradientShape(
            center: NormalizedPoint(0.5, 0.5), radius: NormalizedPoint(0.1, 0.1)))
        let maskInverted = Mask(id: "m-inv", invert: true,
                                components: [MaskComponent(id: "c", shape: circle)])
        let componentInverted = Mask(id: "m-cinv",
                                     components: [MaskComponent(id: "c", invert: true, shape: circle)])
        let photo = mapping.photoRect
        for mask in [maskInverted, componentInverted] {
            let dirty = MaskBounds.dirtySet([mask], mapping: mapping)
            XCTAssertTrue(dirty.rects.contains { $0.contains(photo) },
                          "\(mask.id): an inverted mask must dirty the whole photo \(photo.keyString), "
                          + "got \(dirty.bounds.keyString)")
            XCTAssertEqual(dirty.bounds, photo, "\(mask.id): dirty bounds must be the photo rect")
        }
    }

    func testInvertedMaskTiledAndIncrementalEqualFullFrame() throws {
        let image = flatImage(0.2, width: 600, height: 400)
        let circle = MaskShape.radialGradient(RadialGradientShape(
            center: NormalizedPoint(0.5, 0.5), radius: NormalizedPoint(0.08, 0.08)))
        var doc = EditModel.neutral
        doc.sharpen = SharpenGroup(amount: 0)
        doc.masks = [Mask(id: "m-inv", invert: true,
                          components: [MaskComponent(id: "c", feather: 0.2, shape: circle)],
                          adjustments: LocalAdjustments(exposure: 0.8))]

        var full = RenderOptions(scale: 1, wantsPixels: true)
        full.maskTiling = .off
        var tiled = RenderOptions(scale: 1, wantsPixels: true)
        tiled.maskTiling = .tiles

        // Cold tiled vs cold full-frame.
        let coldFull = try makeGraph(image).render(doc, options: full)
        let coldTiled = try makeGraph(image).render(doc, options: tiled)
        let coldFullBytes = try XCTUnwrap(coldFull.display).sha256()
        XCTAssertEqual(try XCTUnwrap(coldTiled.display).sha256(), coldFullBytes,
                       "cold tiled render of an inverted mask must equal the full-frame render")
        let coldReport = try XCTUnwrap(coldTiled.maskReport)
        XCTAssertEqual(coldReport.bounds["m-inv"], MaskRect(x0: 0, y0: 0, x1: 600, y1: 400),
                       "the report's bounds for an inverted mask must be the photo")

        // Incremental slider drag on the same graph.
        let graph = try makeGraph(image)
        _ = try graph.render(doc, options: tiled)
        doc.masks[0].adjustments.exposure = 1.5
        let incremental = try graph.render(doc, options: tiled)
        let incrementalBytes = try XCTUnwrap(incremental.display).sha256()
        let movedFull = try makeGraph(image).render(doc, options: full)
        XCTAssertEqual(incrementalBytes, try XCTUnwrap(movedFull.display).sha256(),
                       "the incremental update after dragging S1.6 must equal a cold full-frame render")
        XCTAssertTrue(incremental.trace.executed.contains(.localApply))
        XCTAssertTrue(incremental.trace.skipped.contains(.maskAtlas))
    }

    // MARK: - F50: flip lives in photo space

    private func forwardCanvasPoint(_ p: NormalizedPoint, geometry: GeometryGroup,
                                    source: ImageSize, content: ImageSize,
                                    origin: (x: Double, y: Double)) -> (x: Double, y: Double) {
        let crop = geometry.renderCrop(source: source)
        let q = geometry.quarterTurns == 0
            ? p : CropMath.turned(p, quarterTurns: geometry.quarterTurns)
        let w = Double(source.width), h = Double(source.height)
        let t = geometry.straightenDegrees * .pi / 180
        let cs = cos(t), sn = sin(t)
        var ox = q.x, oy = q.y
        if geometry.straightenDegrees != 0 {
            let px = q.x * w - w / 2, py = q.y * h - h / 2
            ox = (px * cs - py * sn + w / 2) / w
            oy = (px * sn + py * cs + h / 2) / h
        }
        if geometry.flipHorizontal { ox = 1 - ox }
        if geometry.flipVertical { oy = 1 - oy }
        let u = (ox - crop.left) / max(crop.width, 1e-9)
        let v = (oy - crop.top) / max(crop.height, 1e-9)
        return (u * Double(content.width) + origin.x - 0.5,
                v * Double(content.height) + origin.y - 0.5)
    }

    func testCanvasPointFlipsInPhotoSpaceWithOffCentreCrop() {
        let source = ImageSize(width: 1000, height: 1000)
        let crop = NormalizedRect(x: 0.2, y: 0, width: 0.5, height: 1)
        let content = ImageSize(width: 500, height: 1000)
        for angle in [0.0, 15.0] {
            let geometry = GeometryGroup(crop: crop, rotationDegrees: angle,
                                         flipHorizontal: true, flipVertical: false)
            let mapping = MaskCanvasMapping(geometry: geometry, source: source,
                                            content: content, canvas: content, origin: (0, 0))
            for probe in [NormalizedPoint(0.3, 0.25), NormalizedPoint(0.55, 0.6),
                          NormalizedPoint(0.68, 0.4)] {
                let got = mapping.canvasPoint(probe)
                let want = forwardCanvasPoint(probe, geometry: geometry, source: source,
                                              content: content, origin: (0, 0))
                let off = hypot(got.x - want.x, got.y - want.y)
                XCTAssertLessThan(off, 1e-6,
                                  "θ=\(angle) probe \(probe): canvasPoint is \(off) px from "
                                  + "the photo-space flip map")
            }
        }
    }

    func testFlipAndOffCentreCropMaskLandsOnMirroredPicture() throws {
        let source = 400
        let dotSource = NormalizedPoint(0.35, 0.4)
        let image = dotImage(width: source, height: source, at: dotSource)
        let radius = 20.0 / Double(source)
        for angle in [0.0, 12.0] {
            var edit = EditModel.neutral
            edit.sharpen = SharpenGroup(amount: 0)
            edit.geometry = GeometryGroup(crop: NormalizedRect(x: 0.2, y: 0, width: 0.5, height: 1),
                                          rotationDegrees: angle,
                                          flipHorizontal: true, flipVertical: false)
            edit.masks = [Mask(id: "m-probe",
                               components: [MaskComponent(id: "c", feather: 0,
                                                          shape: .radialGradient(RadialGradientShape(
                                                            center: dotSource,
                                                            radius: NormalizedPoint(radius, radius),
                                                            angle: 0)))],
                               adjustments: LocalAdjustments())]
            let graph = try makeGraph(image, identity: "audit-803-flip-\(angle)")
            let result = try graph.render(edit, options: RenderOptions(scale: 1, wantsPixels: true))
            let display = try XCTUnwrap(result.display)
            let dump = try XCTUnwrap(try graph.maskAtlas(edit, options: RenderOptions(scale: 1)))
            let picture = pictureCentroid(display)
            let mask = maskCentroid(dump, slice: 0)
            let off = hypot(mask.x - picture.x, mask.y - picture.y)
            XCTAssertLessThanOrEqual(off, 1.5,
                                     "θ=\(angle): flipped off-centre crop mask sits \(off) px "
                                     + "from the mirrored picture dot")
        }
    }

    // MARK: - F51: keystone reaches the atlas and the host map

    private func perspectiveDocument(_ edit: inout EditModel, dot: NormalizedPoint,
                                     radius: Double, shapes: [MaskShape], ids: [String]) {
        edit.sharpen = SharpenGroup(amount: 0)
        edit.geometry = GeometryGroup(crop: .full, rotationDegrees: 0,
                                      flipHorizontal: false, flipVertical: false,
                                      perspectiveVertical: 80, perspectiveHorizontal: 30)
        edit.masks = zip(ids, shapes).map { id, shape in
            Mask(id: id,
                 components: [MaskComponent(id: "c-\(id)", feather: 0, shape: shape)],
                 adjustments: LocalAdjustments())
        }
    }

    func testPerspectiveMaskLandsOnTheWarpedPictureAndBoundsContainIt() throws {
        let w = 640, h = 480
        let dotSource = NormalizedPoint(0.35, 0.4)
        let image = dotImage(width: w, height: h, at: dotSource)
        let radius = 20.0 / Double(min(w, h))
        let radial = MaskShape.radialGradient(RadialGradientShape(
            center: dotSource, radius: NormalizedPoint(radius, radius), angle: 0))
        let brush = MaskShape.brush(BrushShape(size: radius * 2, strokes: [
            Stroke(points: [Float(dotSource.x), Float(dotSource.y)],
                   radius: radius, feather: 0, flow: 1, erase: false, closed: false)
        ]))
        var edit = EditModel.neutral
        perspectiveDocument(&edit, dot: dotSource, radius: radius,
                            shapes: [radial, brush], ids: ["m-radial", "m-brush"])
        let graph = try makeGraph(image, identity: "audit-803-perspective")
        let result = try graph.render(edit, options: RenderOptions(scale: 1, wantsPixels: true))
        let display = try XCTUnwrap(result.display)
        let dump = try XCTUnwrap(try graph.maskAtlas(edit, options: RenderOptions(scale: 1)))
        let report = try XCTUnwrap(result.maskReport)
        let picture = pictureCentroid(display)

        for (id, shape) in zip(["m-radial", "m-brush"], [radial, brush]) {
            let slice = try XCTUnwrap(dump.maskIDs.firstIndex(of: id))
            let mask = maskCentroid(dump, slice: slice)
            let off = hypot(mask.x - picture.x, mask.y - picture.y)
            XCTAssertLessThanOrEqual(off, 1.5,
                                     "\(id): perspective mask centroid is \(off) px from the "
                                     + "warped picture dot")
            let bounds = try XCTUnwrap(report.bounds[id], "\(id): no report bounds")
            let px = Int(picture.x.rounded(.down)), py = Int(picture.y.rounded(.down))
            XCTAssertTrue(bounds.x0 <= px && px < bounds.x1
                          && bounds.y0 <= py && py < bounds.y1,
                          "\(id): bounds \(bounds.keyString) do not contain the landing "
                          + "(\(px), \(py))")

            let mapping = MaskCanvasMapping(
                geometry: edit.geometry,
                source: ImageSize(width: w, height: h),
                content: ImageSize(width: display.width, height: display.height),
                canvas: ImageSize(width: display.width, height: display.height),
                origin: (0, 0))
            let host = mapping.canvasPoint(dotSource)
            let hostOff = hypot(host.x - picture.x, host.y - picture.y)
            XCTAssertLessThanOrEqual(hostOff, 2.0,
                                     "\(id): canvasPoint is \(hostOff) px from the picture")
            let maskModel = edit.masks.first { $0.id == id }!
            let canvasBox = try XCTUnwrap(MaskBounds.canvasRect(for: maskModel, mapping: mapping))
            let rasterBox = MaskBounds.rasterRect(for: maskModel, mapping: mapping)
            XCTAssertTrue(canvasBox.x0 <= px && px < canvasBox.x1
                          && canvasBox.y0 <= py && py < canvasBox.y1,
                          "\(id): canvasRect \(canvasBox.keyString) misses landing (\(px), \(py))")
            XCTAssertTrue(rasterBox.x0 <= px && px < rasterBox.x1
                          && rasterBox.y0 <= py && py < rasterBox.y1,
                          "\(id): rasterRect \(rasterBox.keyString) misses landing (\(px), \(py))")
            _ = shape
        }
    }

    func testPerspectiveTiledLocalStageEqualsFullFrame() throws {
        let w = 400, h = 300
        let image = flatImage(0.25, width: w, height: h)
        let centre = NormalizedPoint(0.45, 0.55)
        let radius = 20.0 / Double(min(w, h))
        var edit = EditModel.neutral
        edit.sharpen = SharpenGroup(amount: 0)
        edit.geometry = GeometryGroup(crop: .full, rotationDegrees: 0,
                                      flipHorizontal: false, flipVertical: false,
                                      perspectiveVertical: 60, perspectiveHorizontal: 0)
        edit.masks = [Mask(id: "m-persp",
                           components: [MaskComponent(id: "c", feather: 0,
                                                      shape: .radialGradient(RadialGradientShape(
                                                        center: centre,
                                                        radius: NormalizedPoint(radius, radius))))],
                           adjustments: LocalAdjustments(exposure: 0.8))]
        var full = RenderOptions(scale: 1, wantsPixels: true)
        full.maskTiling = .off
        var tiled = RenderOptions(scale: 1, wantsPixels: true)
        tiled.maskTiling = .tiles
        let a = try makeGraph(image, identity: "audit-803-persp-tiled").render(edit, options: full)
        let b = try makeGraph(image, identity: "audit-803-persp-tiled").render(edit, options: tiled)
        XCTAssertEqual(try XCTUnwrap(a.display).sha256(), try XCTUnwrap(b.display).sha256(),
                       "perspective mask tiled local stage must equal the full-frame render")
    }

    // MARK: - semantic content predicate follows the same homography

    private final class DiskProvider: SemanticMatteProvider {
        let modelVersion = "audit-803"
        let raster: SemanticRaster
        init(centre: NormalizedPoint, radius: Double) {
            let rw = 64, rh = 48
            var values = [Float](repeating: 0, count: rw * rh)
            for y in 0..<rh {
                for x in 0..<rw {
                    let u = (Double(x) + 0.5) / Double(rw)
                    let v = (Double(y) + 0.5) / Double(rh)
                    let d = ((u - centre.x) * (u - centre.x)
                             + (v - centre.y) * (v - centre.y)).squareRoot()
                    values[y * rw + x] = Float(min(max((radius - d) / (0.25 * radius), 0), 1))
                }
            }
            raster = SemanticRaster(width: rw, height: rh, values: values,
                                    provider: .visionForeground, modelVersion: "audit-803")
        }
        func matte(kind: SemanticKind, route: SemanticProvider,
                   source: SemanticMatteSource) -> SemanticMatteResult {
            .raster(raster)
        }
    }

    func testPerspectiveSemanticMaskFollowsTheHomography() throws {
        let w = 640, h = 480
        let dotSource = NormalizedPoint(0.35, 0.4)
        let image = dotImage(width: w, height: h, at: dotSource)
        let provider = DiskProvider(centre: dotSource, radius: 0.08)
        var edit = EditModel.neutral
        edit.sharpen = SharpenGroup(amount: 0)
        edit.geometry = GeometryGroup(crop: .full, rotationDegrees: 0,
                                      flipHorizontal: false, flipVertical: false,
                                      perspectiveVertical: 80, perspectiveHorizontal: 30)
        edit.masks = [Mask(id: "m-sem",
                           components: [MaskComponent(id: "c", feather: 0,
                                                      shape: .semantic(SemanticShape(
                                                        kind: .subject, provider: .visionForeground,
                                                        softEdge: 0.2)))],
                           adjustments: LocalAdjustments())]
        let graph = try makeGraph(image, identity: "audit-803-sem", semantic: provider)
        let result = try graph.render(edit, options: RenderOptions(scale: 1, wantsPixels: true))
        let display = try XCTUnwrap(result.display)
        let dump = try XCTUnwrap(try graph.maskAtlas(edit, options: RenderOptions(scale: 1)))
        let picture = pictureCentroid(display)
        let mask = maskCentroid(dump, slice: 0)
        let off = hypot(mask.x - picture.x, mask.y - picture.y)
        XCTAssertLessThanOrEqual(off, 2.0,
                                 "semantic mask centroid is \(off) px from the warped picture dot")
    }
}
