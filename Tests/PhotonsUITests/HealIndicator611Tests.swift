import XCTest
import Metal
import simd
import PhotonsCore
@testable import PhotonsUI

/// 611 — the 修复 brush ring is the **image of the source-space circle under S0**, not a screen
/// circle.
///
/// S0 is more than a rotation: crop, straighten, mirror, the 90° turn, and the keystone (vertical /
/// horizontal / shear / aspect) all live in it, followed by the file's DNG warp and the manual CA.
/// A ring drawn as a screen circle therefore agrees with the pixels only while the map is a
/// similarity. This suite is written as the acceptance measures it:
///
///   1. straighten + flip + 90° turn ⇒ the image is still a circle (≤ 2 % eccentricity);
///   2. a vertical keystone ⇒ it is an ellipse, with the long axis on the keystone's stretch;
///   3. a shear ⇒ it is an ellipse too;
///   4. under a keystone, the polygon **contains every pixel the heal actually changed**, and its
///      area is within 1.35× the changed-pixel area — the strongest statement, because it measures
///      the renderer's own output rather than a second re-derivation.
///
/// The projection is always the shipped `LoupeFraming.mapping` / `FrameTransform`; the render is
/// the shipped `RenderGraph`.
final class HealIndicator611Tests: XCTestCase {

    private static let sourceSize = ImageSize(width: 600, height: 400)
    private static let backingScale: Double = 2

    // MARK: - fixtures

    private func edit(_ geometry: GeometryGroup) -> EditModel {
        var edit = EditModel.neutral
        edit.geometry = geometry
        // Geometry only: the neutral sharpen reaches across the canvas edge and is irrelevant here.
        edit.sharpen = SharpenGroup(amount: 0, radius: 2.0, detail: 25, masking: 0)
        return edit
    }

    private func mapping(_ geometry: GeometryGroup,
                         viewport: ImageSize = ImageSize(width: 800, height: 600))
        -> (LoupeMapping, HealSourceMapping) {
        let model = edit(geometry)
        let framing = LoupeFraming(viewport: viewport, decoded: Self.sourceSize,
                                   decodeScale: 1, edit: model)
        let mapping = framing.mapping(of: .fit)
        let transform = mapping.transform!
        return (mapping,
                HealSourceMapping(transform: transform, backingScale: Self.backingScale))
    }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> Double {
        ((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)).squareRoot()
    }

    private func normalise180(_ degrees: Double) -> Double {
        var value = degrees.truncatingRemainder(dividingBy: 180)
        if value < 0 { value += 180 }
        if value > 90 { value = 180 - value }       // an axis has no direction
        return value
    }

    private func angleOfMajorAxis(_ polygon: [CGPoint], around centre: CGPoint) -> Double {
        var farthest = polygon[0]
        var farthestDistance = -Double.infinity
        for point in polygon {
            let d = distance(point, centre)
            if d > farthestDistance { farthestDistance = d; farthest = point }
        }
        return atan2(farthest.y - centre.y, farthest.x - centre.x) * 180 / .pi
    }

    private func radiusStatistics(_ polygon: [CGPoint], around centre: CGPoint)
        -> (min: Double, max: Double, ratio: Double, maxPoint: CGPoint) {
        var minD = Double.infinity, maxD = -Double.infinity
        var maxPoint = polygon[0]
        for point in polygon {
            let d = distance(point, centre)
            minD = min(minD, d)
            maxD = max(maxD, d)
            if d == maxD { maxPoint = point }
        }
        return (minD, maxD, maxD / max(minD, 1e-12), maxPoint)
    }

    /// The 611 document unit: `perspectiveVertical` is stored in slider units, but the acceptance
    /// names the **strength** (the `s` of `w = 1 − s·y`). 100 units = 0.21, so 0.15 is
    /// `0.15 · strengthUnit / tangentPerUnit` slider units.
    private static func verticalSlider(forStrength strength: Double) -> Double {
        strength * PerspectiveMap.strengthUnit / PerspectiveMap.tangentPerUnit
    }

    // MARK: - 1. a similarity keeps the ring a circle

    func testAPureRotationKeepsTheRingCircular() throws {
        let geometry = GeometryGroup(crop: .full, rotationDegrees: 7,
                                     flipHorizontal: true, flipVertical: false,
                                     aspectLock: .original, quarterTurns: 1)
        let (mapping, sourceMap) = mapping(geometry)
        let centre = NormalizedPoint(0.45, 0.55)
        let radius = 0.1
        let polygon = sourceMap.ringPolygonInViewPoints(center: centre, radius: radius)
        XCTAssertEqual(polygon.count, HealSourceMapping.segmentCount)

        let viewCentre = try XCTUnwrap(sourceMap.viewPoint(forTurnedSourcePoint: centre))
        let stats = radiusStatistics(polygon, around: viewCentre)
        XCTAssertLessThanOrEqual(stats.ratio, 1.02,
                                 "纯旋转/镜像/整转的像必须仍是圆，实测 max/min = \(stats.ratio)")

        // The same source disk has to agree with the old screen circle (its centre and radius).
        let frameSize = ImageSize(width: max(1, Int(mapping.frameWidth.rounded())),
                                  height: max(1, Int(mapping.frameHeight.rounded())))
        let expectedRadius = BrushRing.radiusInPoints(shortEdgeFraction: radius,
                                                      frameSize: frameSize,
                                                      mapping: mapping,
                                                      backingScale: CGFloat(Self.backingScale))
        XCTAssertEqual(stats.max, expectedRadius, accuracy: 1.0,
                       "圆必须落在屏幕正圆的位置/大小上（≤ 1 pt）")
        XCTAssertEqual(stats.min, expectedRadius, accuracy: 1.0,
                       "圆必须落在屏幕正圆的位置/大小上（≤ 1 pt）")
        print(String(format: "611 ROTATION r=%.3f min=%.3f max=%.3f ratio=%.5f",
                     radius, stats.min, stats.max, stats.ratio))
    }

    // MARK: - 2. a vertical keystone makes it an ellipse

    func testKeystoneTurnsTheRingIntoAnEllipse() throws {
        let strength = 0.15
        let geometry = GeometryGroup(crop: .full,
                                     perspectiveVertical: Self.verticalSlider(forStrength: strength))
        let (_, sourceMap) = mapping(geometry)
        // The frame's centre: a vertical keystone has no horizontal shear there, so the long axis is
        // exactly the y axis the homography stretches.
        let centre = NormalizedPoint(0.5, 0.5)
        let polygon = sourceMap.ringPolygonInViewPoints(center: centre, radius: 0.4)
        let viewCentre = try XCTUnwrap(sourceMap.viewPoint(forTurnedSourcePoint: centre))
        let stats = radiusStatistics(polygon, around: viewCentre)
        XCTAssertGreaterThanOrEqual(stats.ratio, 1.10,
                                    "perspectiveVertical 0.15 下圈必须成椭圆，实测 max/min = \(stats.ratio)")

        let majorAxis = angleOfMajorAxis(polygon, around: viewCentre)
        let difference = normalise180(majorAxis - 90)
        XCTAssertLessThanOrEqual(difference, 8,
                                 "长轴应与单应的伸缩方向（竖直）一致，角度差 \(difference)°")
        print(String(format: "611 KEYSTONE s=%.2f min=%.3f max=%.3f ratio=%.4f axis=%.1f° Δ=%.1f°",
                     strength, stats.min, stats.max, stats.ratio, majorAxis, difference))
    }

    // MARK: - 3. a shear makes it an ellipse too

    func testShearTurnsItIntoAnEllipseToo() throws {
        let shear = 0.2
        let geometry = GeometryGroup(crop: .full, perspectiveShear: shear)
        let (_, sourceMap) = mapping(geometry)
        let centre = NormalizedPoint(0.5, 0.5)
        let polygon = sourceMap.ringPolygonInViewPoints(center: centre, radius: 0.12)
        let viewCentre = try XCTUnwrap(sourceMap.viewPoint(forTurnedSourcePoint: centre))
        let stats = radiusStatistics(polygon, around: viewCentre)
        XCTAssertGreaterThanOrEqual(stats.ratio, 1.10,
                                    "perspectiveShear 0.2 下圈必须成椭圆，实测 max/min = \(stats.ratio)")
        print(String(format: "611 SHEAR k=%.2f min=%.3f max=%.3f ratio=%.4f axis=%.1f°",
                     shear, stats.min, stats.max, stats.ratio,
                     angleOfMajorAxis(polygon, around: viewCentre)))
    }

    // MARK: - 4. the ring contains the pixels the heal touches

    private static let healSize = ImageSize(width: 320, height: 240)

    private func picture(blemished: Bool) -> LinearImage {
        var rgba = [Float16](repeating: 0, count: Self.healSize.width * Self.healSize.height * 4)
        let w = Self.healSize.width, h = Self.healSize.height
        for y in 0..<h {
            for x in 0..<w {
                // A smooth gradient plus a deterministic texture, so the healed patch is measurable
                // on every channel and the source search (unused here) would have something to see.
                var v = 0.18 + 0.55 * (Double(x) + 0.5) / Double(w)
                v += 0.04 * sin(Double(x) * 0.37) * cos(Double(y) * 0.29)
                if blemished {
                    let dx = Double(x) + 0.5 - 160.0
                    let dy = Double(y) + 0.5 - 120.0
                    if (dx * dx + dy * dy).squareRoot() < 9 { v = min(v, 0.02) }
                }
                let o = (y * w + x) * 4
                rgba[o] = Float16(v); rgba[o + 1] = Float16(v)
                rgba[o + 2] = Float16(v); rgba[o + 3] = 1
            }
        }
        return LinearImage(width: w, height: h, rgba: rgba,
                           colorSpace: "extendedLinearSRGB",
                           decoderVersion: "synthetic-heal-indicator-611")
    }

    private func render(_ graph: RenderGraph, _ document: EditModel) throws -> DisplayImage {
        let options = RenderOptions(scale: 1, useCache: false, wantsPixels: true)
        return try XCTUnwrap(graph.render(document, options: options).display)
    }

    private func pointInPolygon(_ point: CGPoint, _ polygon: [CGPoint]) -> Bool {
        var inside = false
        var j = polygon.count - 1
        for i in 0..<polygon.count {
            let a = polygon[i], b = polygon[j]
            if (a.y > point.y) != (b.y > point.y) {
                let x = (b.x - a.x) * (point.y - a.y) / (b.y - a.y) + a.x
                if point.x < x { inside.toggle() }
            }
            j = i
        }
        return inside
    }

    private func polygonArea(_ polygon: [CGPoint]) -> Double {
        var area = 0.0
        var j = polygon.count - 1
        for i in 0..<polygon.count {
            area += (polygon[j].x * polygon[i].y - polygon[i].x * polygon[j].y)
            j = i
        }
        return abs(area) / 2
    }

    func testTheRingMatchesThePixelsTheHealActuallyTouches() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }

        var document = EditModel.neutral
        document.geometry = GeometryGroup(crop: .full,
                                          perspectiveVertical: Self.verticalSlider(forStrength: 0.15))
        document.sharpen = SharpenGroup(amount: 0, radius: 2.0, detail: 25, masking: 0)
        let radius = 22.0 / Double(min(Self.healSize.width, Self.healSize.height))
        let centre = NormalizedPoint(160.0 / Double(Self.healSize.width),
                                     120.0 / Double(Self.healSize.height))
        document.healSpots = [HealSpot(id: "h-indicator-611",
                                       center: centre, radius: radius,
                                       sourceOffset: NormalizedPoint(radius * 2.4, 0),
                                       mode: .heal, feather: 0, opacity: 1)]

        let blemished = picture(blemished: true)
        let graph = try RenderGraph(input: RenderInput(image: blemished,
                                                       identity: "heal-indicator-611"))
        let healed = try render(graph, document)
        var cleanDocument = document
        cleanDocument.healSpots = []
        let clean = try render(graph, cleanDocument)
        XCTAssertEqual(healed.width, clean.width)
        XCTAssertEqual(healed.height, clean.height)

        // The canvas the renderer produced, as the exact S0 forward map of that same document.
        let geometry = CropGeometry(geometry: document.geometry, source: Self.healSize)
        let transform = FrameTransform(
            source: geometry.source, crop: geometry.crop,
            straightenDegrees: geometry.rotationDegrees, quarterTurns: 0,
            flipHorizontal: geometry.flipHorizontal, flipVertical: geometry.flipVertical,
            perspective: geometry.perspective,
            contentScale: 1, viewport: nil, zoom: 1, cameraOffset: .zero,
            cameraWindowSize: SIMD2(Double(healed.width), Double(healed.height)),
            allowsUpscale: true)
        let sourceMap = HealSourceMapping(transform: transform, backingScale: 1)
        let polygon = sourceMap.ringPolygonInDevicePixels(center: centre, radius: radius)
            .map { CGPoint(x: $0.x, y: $0.y) }
        XCTAssertEqual(polygon.count, HealSourceMapping.segmentCount)

        var changed: [CGPoint] = []
        for y in 0..<healed.height {
            for x in 0..<healed.width {
                let o = (y * healed.width + x) * 4
                var differs = false
                for c in 0..<3
                where abs(Double(healed.rgba[o + c]) - Double(clean.rgba[o + c])) > 0 {
                    differs = true
                    break
                }
                if differs { changed.append(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)) }
            }
        }
        XCTAssertFalse(changed.isEmpty, "the fixture must change some pixels")

        let outside = changed.filter { !pointInPolygon($0, polygon) }
        XCTAssertTrue(outside.isEmpty,
                      "掩码的每个像素都必须在多边形内，越界 \(outside.count) / \(changed.count)"
                      + "（第一个 \(outside.first.map { "(\($0.x),\($0.y))" } ?? "-")）")
        let areaRatio = polygonArea(polygon) / Double(max(changed.count, 1))
        XCTAssertGreaterThanOrEqual(areaRatio, 1.0, "多边形不得小于掩码")
        XCTAssertLessThanOrEqual(areaRatio, 1.35,
                                 "多边形面积 / 掩码面积必须 ≤ 1.35，实测 \(areaRatio)")
        print(String(format: "611 CONTAINS changed=%d polygon=%.1f px² ratio=%.3f",
                     changed.count, polygonArea(polygon), areaRatio))
    }

    // MARK: - reverse gates (the acceptance's ⑤)

    func testReverseGates() throws {
        let strength = 0.15
        let geometry = GeometryGroup(crop: .full,
                                     perspectiveVertical: Self.verticalSlider(forStrength: strength))
        let (mapping, sourceMap) = mapping(geometry)
        let centre = NormalizedPoint(0.5, 0.5)
        let viewCentre = try XCTUnwrap(sourceMap.viewPoint(forTurnedSourcePoint: centre))
        let radius = 0.4

        // ① the pre-611 shape: a screen circle of the nominal point radius. Its max/min is 1 by
        //    construction, below the ellipse gate — so the gate really measures S0, not noise.
        let frameSize = ImageSize(width: max(1, Int(mapping.frameWidth.rounded())),
                                  height: max(1, Int(mapping.frameHeight.rounded())))
        let radiusPoints = BrushRing.radiusInPoints(shortEdgeFraction: radius,
                                                    frameSize: frameSize,
                                                    mapping: mapping,
                                                    backingScale: CGFloat(Self.backingScale))
        let screenCircle = (0..<HealSourceMapping.segmentCount).map { i -> CGPoint in
            let angle = 2 * Double.pi * Double(i) / Double(HealSourceMapping.segmentCount)
            return CGPoint(x: viewCentre.x + radiusPoints * cos(angle),
                           y: viewCentre.y + radiusPoints * sin(angle))
        }
        XCTAssertLessThan(radiusStatistics(screenCircle, around: viewCentre).ratio, 1.10,
                          "反证：屏幕正圆永远到不了椭圆的 ≥1.10")

        // ② four samples are an inscribed square: the circle gate would still pass, but the square is
        //    far smaller than the disk it is supposed to cover, so the containment/area gate cannot.
        let four = HealSourceMapping(transform: sourceMap.transform,
                                     backingScale: Self.backingScale, segments: 4)
        let quadrilateral = four.ringPolygonInViewPoints(center: centre, radius: radius)
        let hexacontatetragon = sourceMap.ringPolygonInViewPoints(center: centre, radius: radius)
        XCTAssertEqual(quadrilateral.count, 4)
        XCTAssertLessThan(polygonArea(quadrilateral), 0.75 * polygonArea(hexacontatetragon),
                          "反证：N=4 的多边形面积远小于圆盘，盖不住掩码")
    }
}
