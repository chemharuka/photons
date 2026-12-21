import XCTest
import Metal
import PhotonsCore

/// **804 / F65 — flip is a normalized mirror about `0.5`, never a pixel-size offset.**
///
/// `s0_geometry.metal` flips normalized coordinates (`x = 1 − x`):
///
///   · on the photo-normalized sample for `.source` without a keystone, and
///   · on the canvas/frame-normalized coordinate for the composed perspective path (which also
///     carries every `.canvas`-spaced crop, because `exportPerspectiveCanvas` is non-nil there).
///
/// `FrameTransform.s1ToS3` must agree with that walk on every crop, flip, angle, quarter turn and
/// space. The old `cropFlipMatrix` handed pixel dimensions to `frameFlipMatrix`, so a full-frame
/// 640×480 horizontal flip mirrored 0.5 to 639.5 and pushed the hit test hundreds of pixels away.
final class FrameFlipAudit804Tests: XCTestCase {

    private static let upright = ImageSize(width: 640, height: 480)
    private static let crops: [(name: String, rect: CropRect)] = [
        ("full", .full),
        ("offset", CropRect(left: 0.15, top: 0.20, right: 0.72, bottom: 0.84)),
    ]
    private static let flips: [(name: String, h: Bool, v: Bool)] = [
        ("none", false, false),
        ("H", true, false),
        ("V", false, true),
        ("HV", true, true),
    ]
    private static let angles: [(name: String, straighten: Double, turns: Int)] = [
        ("0°", 0, 0),
        ("90°", 0, 1),
        ("45°", 45, 0),
    ]
    private static let perspectives: [(name: String, map: PerspectiveMap?)] = [
        ("flat", nil),
        ("keystone", PerspectiveMap(vertical: 40, horizontal: -25, shear: 0.12, aspect: 1.2)),
    ]

    private func source(for turns: Int) -> ImageSize {
        turns % 2 == 0
            ? Self.upright
            : ImageSize(width: Self.upright.height, height: Self.upright.width)
    }

    private func transform(source: ImageSize, crop: CropRect, straighten: Double, turns: Int,
                           flipH: Bool, flipV: Bool, perspective: PerspectiveMap?,
                           cropSpace: CropSpace) -> FrameTransform {
        FrameTransform(source: source, crop: crop,
                       straightenDegrees: straighten, quarterTurns: turns,
                       flipHorizontal: flipH, flipVertical: flipV,
                       perspective: perspective, cropSpace: cropSpace,
                       viewport: nil, zoom: 1)
    }

    /// The independent S0 walk in **photo-normalized** space (`.source`, no keystone):
    /// turn about the photo centre first, then mirror `x → 1 − x` / `y → 1 − y`, then translate
    /// the crop's origin to the frame's top-left.
    private func expectedSourceSpace(_ p: SIMD2<Double>, source: ImageSize,
                                     crop: CropRect, straighten: Double,
                                     flipH: Bool, flipV: Bool) -> SIMD2<Double> {
        let cx = Double(source.width) / 2, cy = Double(source.height) / 2
        let radians = straighten * .pi / 180
        let c = cos(radians), s = sin(radians)
        let dx = p.x - cx, dy = p.y - cy
        let turnedX = cx + dx * c - dy * s
        let turnedY = cy + dx * s + dy * c
        var x = flipH ? Double(source.width) - turnedX : turnedX
        var y = flipV ? Double(source.height) - turnedY : turnedY
        x -= crop.left * Double(source.width)
        y -= crop.top * Double(source.height)
        return SIMD2(x, y)
    }

    /// The independent S0 walk for the composed perspective / `.canvas` path, in
    /// **canvas-normalized** space: `pc.forward` first, then `x → 1 − x` / `y → 1 − y` on `[0,1]²`,
    /// then scale to the canvas' own pixels.
    private func expectedCanvasSpace(_ p: SIMD2<Double>, source: ImageSize,
                                     crop: CropRect, straighten: Double,
                                     flipH: Bool, flipV: Bool,
                                     perspective: PerspectiveMap?,
                                     cropSpace: CropSpace) -> SIMD2<Double> {
        let photo = SIMD2(p.x / Double(source.width), p.y / Double(source.height))
        let document = CropMath.documentCanvas(source: source, straightenDegrees: straighten,
                                               perspective: perspective)
        let pc: PerspectiveCanvas
        if cropSpace == .canvas {
            pc = CropMath.canvasCrop(document: document, crop: crop)
        } else {
            pc = CropMath.perspectiveCanvas(crop: crop, in: source,
                                            straightenDegrees: straighten,
                                            perspective: perspective
                                                ?? PerspectiveMap(vertical: 0, horizontal: 0))
        }
        let canvasPoint = PerspectiveMap.apply(pc.forward, x: photo.x, y: photo.y)
        var u = canvasPoint.x
        var v = canvasPoint.y
        if flipH { u = 1 - u }
        if flipV { v = 1 - v }
        return SIMD2(u * Double(pc.size.width), v * Double(pc.size.height))
    }

    private func samples(_ source: ImageSize) -> [SIMD2<Double>] {
        let w = Double(source.width), h = Double(source.height)
        return [SIMD2(w * 0.25, h * 0.30),
                SIMD2(w * 0.50, h * 0.50),
                SIMD2(w * 0.73, h * 0.68)]
    }

    /// `Matrix3` is a homogeneous 3×3; perspective rows divide `x, y` by `w`, exactly as
    /// `FrameTransform.sourceToView` does.
    private func apply(_ matrix: Matrix3, _ p: SIMD2<Double>) -> SIMD3<Double> {
        let v = matrix.applying(to: SIMD3(p.x, p.y, 1))
        let w = v.z == 0 ? 1 : v.z
        return SIMD3(v.x / w, v.y / w, 1)
    }

    // MARK: - ① .source without keystone: the photo-normalized mirror

    func testSourceSpaceFlipMatchesTheNormalizedKernelRule() {
        for angle in Self.angles {
            let src = source(for: angle.turns)
            for cropEntry in Self.crops {
                for flip in Self.flips {
                    let transform = transform(source: src, crop: cropEntry.rect,
                                              straighten: angle.straighten, turns: angle.turns,
                                              flipH: flip.h, flipV: flip.v, perspective: nil,
                                              cropSpace: .source)
                    let context = "source / \(angle.name) / \(cropEntry.name) / flip \(flip.name)"
                    for p in samples(src) {
                        let want = expectedSourceSpace(p, source: src, crop: cropEntry.rect,
                                                       straighten: angle.straighten,
                                                       flipH: flip.h, flipV: flip.v)
                        let got = apply(transform.s1ToS3, p)
                        XCTAssertEqual(got.x, want.x, accuracy: 1e-6,
                                       "\(context): x at \(p.x),\(p.y)")
                        XCTAssertEqual(got.y, want.y, accuracy: 1e-6,
                                       "\(context): y at \(p.x),\(p.y)")
                    }
                }
            }
        }
    }

    // MARK: - ② perspective and .canvas: the canvas-normalized mirror after pc.forward

    func testPerspectiveAndCanvasFlipMatchTheNormalizedKernelRule() {
        for angle in Self.angles {
            let src = source(for: angle.turns)
            for space in [CropSpace.source, .canvas] {
                for perspective in Self.perspectives {
                    // `.canvas` has no "flat legacy" branch: it always rides the document canvas.
                    if space == .canvas && perspective.map == nil {
                        // still valid: documentCanvas with the identity keystone
                    }
                    for cropEntry in Self.crops {
                        for flip in Self.flips {
                            let transform = transform(source: src, crop: cropEntry.rect,
                                                      straighten: angle.straighten,
                                                      turns: angle.turns,
                                                      flipH: flip.h, flipV: flip.v,
                                                      perspective: perspective.map,
                                                      cropSpace: space)
                            let context = "\(space) / perspective \(perspective.name)"
                                + " / \(angle.name) / \(cropEntry.name) / flip \(flip.name)"
                            for p in samples(src) {
                                let expected = space == .source && perspective.map == nil
                                    ? expectedSourceSpace(
                                        p, source: src, crop: cropEntry.rect,
                                        straighten: angle.straighten,
                                        flipH: flip.h, flipV: flip.v)
                                    : expectedCanvasSpace(
                                        p, source: src, crop: cropEntry.rect,
                                        straighten: angle.straighten,
                                        flipH: flip.h, flipV: flip.v,
                                        perspective: perspective.map, cropSpace: space)
                                let got = apply(transform.s1ToS3, p)
                                XCTAssertEqual(got.x, expected.x, accuracy: 1e-6,
                                               "\(context): x at \(p.x),\(p.y)")
                                XCTAssertEqual(got.y, expected.y, accuracy: 1e-6,
                                               "\(context): y at \(p.x),\(p.y)")
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - ③ hit test / sourceToView round-trip

    func testSourceToViewAndViewPointToSourceRoundTripUnderFlip() {
        let viewport = ImageSize(width: 800, height: 600)
        for angle in Self.angles {
            let src = source(for: angle.turns)
            for space in [CropSpace.source, .canvas] {
                for perspective in Self.perspectives {
                    for flip in Self.flips {
                        let crop = Self.crops[1].rect
                        let transform = FrameTransform(
                            source: src, crop: crop,
                            straightenDegrees: angle.straighten, quarterTurns: angle.turns,
                            flipHorizontal: flip.h, flipVertical: flip.v,
                            perspective: perspective.map, cropSpace: space,
                            viewport: viewport, zoom: 0.5)
                        let context = "\(space) / perspective \(perspective.name)"
                            + " / \(angle.name) / flip \(flip.name)"
                        for p in samples(src) {
                            let view = transform.sourceToView(p)
                            let back = transform.viewPointToSource(view)
                            XCTAssertEqual(back.x, p.x, accuracy: 1e-6,
                                           "\(context): round-trip x at \(p.x),\(p.y)")
                            XCTAssertEqual(back.y, p.y, accuracy: 1e-6,
                                           "\(context): round-trip y at \(p.x),\(p.y)")
                        }
                    }
                }
            }
        }
    }

    // MARK: - ④ render coverage: the kernel and FrameTransform agree on flip + keystone + turn

    private struct Blob {
        let x: Double
        let y: Double
    }

    private func blobs(in image: DisplayImage, threshold: Float = 0.15) -> [Blob] {
        let w = image.width, h = image.height
        var visited = [Bool](repeating: false, count: w * h)
        var out: [Blob] = []
        func brightness(_ x: Int, _ y: Int) -> Double {
            let o = (y * w + x) * 4
            return Double(max(image.rgba[o], max(image.rgba[o + 1], image.rgba[o + 2])))
        }
        var queue: [(Int, Int)] = []
        for sy in 0..<h {
            for sx in 0..<w {
                let start = sy * w + sx
                if visited[start] || brightness(sx, sy) <= Double(threshold) { continue }
                visited[start] = true
                queue.removeAll(keepingCapacity: true)
                queue.append((sx, sy))
                var sumX = 0.0, sumY = 0.0, sumW = 0.0, count = 0
                var head = 0
                while head < queue.count {
                    let (x, y) = queue[head]; head += 1
                    let weight = max(0, brightness(x, y) - Double(threshold))
                    sumX += Double(x) * weight
                    sumY += Double(y) * weight
                    sumW += weight
                    count += 1
                    for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                        let nx = x + dx, ny = y + dy
                        guard nx >= 0, nx < w, ny >= 0, ny < h else { continue }
                        let index = ny * w + nx
                        if !visited[index], brightness(nx, ny) > Double(threshold) {
                            visited[index] = true
                            queue.append((nx, ny))
                        }
                    }
                }
                guard sumW > 0, count >= 2 else { continue }
                out.append(Blob(x: sumX / sumW, y: sumY / sumW))
            }
        }
        return out
    }

    private func markerFixture(width: Int, height: Int) -> (LinearImage, [(x: Double, y: Double)]) {
        var rgba = [Float16](repeating: 0, count: width * height * 4)
        for i in stride(from: 3, to: rgba.count, by: 4) { rgba[i] = 1 }
        let sigma = 4.0
        let reach = 12
        let inv = 1 / (2 * sigma * sigma)
        let markers = [(0.40, 0.40), (0.50, 0.50), (0.60, 0.60)]
        for marker in markers {
            let cx = Int((marker.0 * Double(width)).rounded())
            let cy = Int((marker.1 * Double(height)).rounded())
            for y in max(0, cy - reach)...min(height - 1, cy + reach) {
                for x in max(0, cx - reach)...min(width - 1, cx + reach) {
                    let dx = Double(x - cx), dy = Double(y - cy)
                    let value = Float16(exp(-(dx * dx + dy * dy) * inv))
                    guard value > 0.02 else { continue }
                    let o = (y * width + x) * 4
                    rgba[o] = value; rgba[o + 1] = value; rgba[o + 2] = value; rgba[o + 3] = 1
                }
            }
        }
        let image = LinearImage(width: width, height: height, rgba: rgba,
                                colorSpace: "extendedLinearSRGB", decoderVersion: "flip-audit-804")
        return (image, markers)
    }

    func testPerspectiveFlipQuarterTurnRenderMatchesTheMatrix() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        let source = Self.upright
        let fixture = markerFixture(width: source.width, height: source.height)
        let graph = try RenderGraph(input: RenderInput(image: fixture.0,
                                                       identity: "flip-audit-804-render"))
        let perspective = PerspectiveMap(vertical: 50, horizontal: -15, shear: 0.08, aspect: 1.1)
        for cropSpace in [CropSpace.source, .canvas] {
            for flip in [(false, false), (true, false), (false, true), (true, true)] {
                for quarterTurns in [0, 1] {
                    for straighten in [0.0, 15.0] {
                        var edit = EditModel.neutral
                        edit.geometry.crop = CropRect.full.normalizedRect
                        edit.geometry.rotationDegrees = straighten
                        edit.geometry.quarterTurns = quarterTurns
                        edit.geometry.flipHorizontal = flip.0
                        edit.geometry.flipVertical = flip.1
                        edit.geometry.perspectiveVertical = perspective.vertical
                        edit.geometry.perspectiveHorizontal = perspective.horizontal
                        edit.geometry.perspectiveShear = perspective.shear
                        edit.geometry.perspectiveAspect = perspective.aspect
                        edit.geometry.cropSpace = cropSpace

                        let oriented = edit.geometry.orientedSource(source)
                        let crop = edit.geometry.renderCrop(source: source)
                        let transform = FrameTransform(
                            source: oriented, crop: crop,
                            straightenDegrees: straighten, quarterTurns: quarterTurns,
                            flipHorizontal: flip.0, flipVertical: flip.1,
                            perspective: edit.geometry.perspective,
                            cropSpace: cropSpace, viewport: nil, zoom: 1)
                        let result = try graph.render(edit, options: RenderOptions(
                            canvas: nil, scale: 1, useCache: false, wantsPixels: true))
                        let display = try XCTUnwrap(result.display)
                        let measured = blobs(in: display)
                        let label = "\(cropSpace) / flip \(flip.0 ? "H" : "-")\(flip.1 ? "V" : "-")"
                            + " / q\(quarterTurns) / \(straighten)°"
                        XCTAssertGreaterThanOrEqual(measured.count, 2, "\(label): markers rendered")
                        for marker in fixture.1 {
                            let turned = CropMath.turned(
                                NormalizedPoint(marker.x, marker.y), quarterTurns: quarterTurns)
                            let turnedPx = SIMD2(turned.x * Double(oriented.width),
                                                 turned.y * Double(oriented.height))
                            let expected = transform.sourceToView(turnedPx)
                            guard let nearest = measured.min(by: {
                                hypot($0.x - expected.x, $0.y - expected.y)
                                    < hypot($1.x - expected.x, $1.y - expected.y)
                            }) else { continue }
                            let dx = nearest.x + 0.5 - expected.x
                            let dy = nearest.y + 0.5 - expected.y
                            XCTAssertLessThanOrEqual(hypot(dx, dy), 1.5,
                                "\(label): marker \(marker) at (\(nearest.x),\(nearest.y))"
                                + " vs \(expected) (Δ \(dx), \(dy))")
                        }
                    }
                }
            }
        }
    }

    // MARK: - ⑤ explicit 0.5 mirror centre (not pixel dimensions)

    func testNormalizedFlipMirrorsAroundHalf() {
        let source = Self.upright
        let crop = CropRect.full
        for space in [CropSpace.source, .canvas] {
            for perspective in Self.perspectives {
                let plain = transform(source: source, crop: crop, straighten: 0, turns: 0,
                                      flipH: false, flipV: false,
                                      perspective: perspective.map, cropSpace: space)
                let mirrored = transform(source: source, crop: crop, straighten: 0, turns: 0,
                                         flipH: true, flipV: false,
                                         perspective: perspective.map, cropSpace: space)
                let canvasW = Double(mirrored.canvasS3.width)
                let canvasH = Double(mirrored.canvasS3.height)
                let label = "\(space) / \(perspective.name)"
                for p in samples(source) {
                    let before = apply(plain.s1ToS3, p)
                    let after = apply(mirrored.s1ToS3, p)
                    let u = before.x / canvasW
                    let v = before.y / canvasH
                    XCTAssertEqual(after.x / canvasW, 1 - u, accuracy: 1e-6,
                                   "\(label): horizontal flip mirrors the canvas' x about 0.5")
                    XCTAssertEqual(after.y / canvasH, v, accuracy: 1e-6,
                                   "\(label): y is untouched by a horizontal flip")
                }
            }
        }
    }
}
