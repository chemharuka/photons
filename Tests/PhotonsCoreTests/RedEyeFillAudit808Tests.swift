import XCTest
import Metal
import PhotonsCore

/// 808 — F104 audit: a red-eye heal must neutralise the pupil from its own non-red channels, not
/// paste the destination boundary's skin plane over it. The fixture is a uniform skin field with a
/// saturated red pupil; after repair the pupil must lose its redness **and** stay dark (luma well
/// below skin), while every pixel outside the disk and every non-red click stays byte-identical.
final class RedEyeFillAudit808Tests: XCTestCase {

    private static let size = 256
    private static let skin = (r: 0.50, g: 0.35, b: 0.28)
    private static let pupil = (r: 0.80, g: 0.08, b: 0.08)
    private static let pupilCenter = (x: 128.0, y: 128.0)
    private static let pupilRadiusPx = 10.0

    private func inPupil(_ x: Int, _ y: Int, margin: Double = 0) -> Bool {
        let dx = Double(x) + 0.5 - Self.pupilCenter.x
        let dy = Double(y) + 0.5 - Self.pupilCenter.y
        return (dx * dx + dy * dy).squareRoot() <= Self.pupilRadiusPx - margin
    }

    private func makeImage() -> LinearImage {
        var rgba = [Float16](repeating: 0, count: Self.size * Self.size * 4)
        for y in 0..<Self.size {
            for x in 0..<Self.size {
                let p = inPupil(x, y)
                let o = (y * Self.size + x) * 4
                rgba[o] = Float16(p ? Self.pupil.r : Self.skin.r)
                rgba[o + 1] = Float16(p ? Self.pupil.g : Self.skin.g)
                rgba[o + 2] = Float16(p ? Self.pupil.b : Self.skin.b)
                rgba[o + 3] = 1
            }
        }
        return LinearImage(width: Self.size, height: Self.size, rgba: rgba,
                           colorSpace: "extendedLinearSRGB",
                           decoderVersion: "synthetic-redeye-fill-808")
    }

    private func display(_ graph: RenderGraph, _ edit: EditModel) throws -> DisplayImage {
        let options = RenderOptions(
            scale: 1,
            display: DisplayOptions(primaries: .sRGB, bitDepth: 8, headroom: 1, linearOutput: true),
            useCache: false, wantsPixels: true)
        return try XCTUnwrap(graph.render(edit, options: options).display)
    }

    private static func unsharpened() -> EditModel {
        var edit = EditModel.neutral
        edit.sharpen = SharpenGroup(amount: 0, radius: 2.0, detail: 25, masking: 0)
        return edit
    }

    private static func luma(_ img: DisplayImage, _ x: Int, _ y: Int) -> Double {
        let o = (y * img.width + x) * 4
        return 0.2126 * Double(img.rgba[o]) + 0.7152 * Double(img.rgba[o + 1])
            + 0.0722 * Double(img.rgba[o + 2])
    }

    private static func redness(_ img: DisplayImage, _ x: Int, _ y: Int) -> Double {
        let o = (y * img.width + x) * 4
        return Double(img.rgba[o]) - max(Double(img.rgba[o + 1]), Double(img.rgba[o + 2]))
    }

    private func makeGraph(_ image: LinearImage) throws -> RenderGraph {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        return try RenderGraph(input: RenderInput(image: image, identity: "redeye-fill-808"))
    }

    func testRedEyePupilStaysDarkNeutralAndOutsideIsUnchanged() throws {
        let image = makeImage()
        let graph = try makeGraph(image)
        let clean = try display(graph, Self.unsharpened())

        let click = NormalizedPoint(Self.pupilCenter.x / Double(Self.size),
                                    Self.pupilCenter.y / Double(Self.size))
        let detection = try XCTUnwrap(RedEye.detect(in: image, near: click, searchRadius: 0.08))
        let source = RedEye.neutralSource(in: image, center: detection.center,
                                          radius: detection.radius)?.offset
            ?? HealSpot.defaultSourceOffset(radius: detection.radius)
        var doc = Self.unsharpened()
        doc.healSpots = [HealSpot(center: detection.center, radius: detection.radius,
                                  sourceOffset: source, mode: .heal, feather: 0, opacity: 1,
                                  kind: .redeye, redThreshold: RedEye.defaultThreshold)]
        let repaired = try display(graph, doc)

        // Pre-repair fixture is genuinely red and distinct from skin.
        var beforeMaxRed = 0.0
        for y in 0..<Self.size {
            for x in 0..<Self.size where inPupil(x, y, margin: 1) {
                beforeMaxRed = max(beforeMaxRed, Self.redness(clean, x, y))
            }
        }
        XCTAssertGreaterThan(beforeMaxRed, 0.5, "fixture pupil must start red")

        // Pupil core: redness gone and dark neutral retained (not skin fill).
        var afterMaxRed = 0.0
        var sumLuma = 0.0, count = 0
        for y in 0..<Self.size {
            for x in 0..<Self.size where inPupil(x, y, margin: 1) {
                afterMaxRed = max(afterMaxRed, Self.redness(repaired, x, y))
                sumLuma += Self.luma(repaired, x, y)
                count += 1
            }
        }
        let meanLuma = sumLuma / Double(max(count, 1))
        let skinLuma = Self.luma(clean, 20, 20)
        let centreO = (128 * Self.size + 128) * 4
        let centreRGB = (Double(repaired.rgba[centreO]), Double(repaired.rgba[centreO + 1]),
                         Double(repaired.rgba[centreO + 2]))
        print(String(format: "redeye-fill 808: maxRed %.5f → %.5f · pupil luma %.4f "
                     + "(skin %.4f, ratio %.3f) · centre rgb (%.4f, %.4f, %.4f)",
                     beforeMaxRed, afterMaxRed, meanLuma, skinLuma, meanLuma / skinLuma,
                     centreRGB.0, centreRGB.1, centreRGB.2))

        XCTAssertLessThan(afterMaxRed, 0.15, "修复后瞳孔不得再有明显红色")
        XCTAssertLessThanOrEqual(meanLuma, 0.6 * skinLuma,
                                 "红眼修复必须保留暗瞳，不得填成肤色（luma ≤ 0.6×肤色）")
        // G/B stay near the pupil's own channels (through the working-space round trip) instead of
        // taking the skin patch's values.
        XCTAssertLessThan(abs(centreRGB.1 - Self.pupil.g), abs(centreRGB.1 - Self.skin.g),
                          "G 通道应接近原瞳而非肤色")
        XCTAssertLessThan(abs(centreRGB.2 - Self.pupil.b), abs(centreRGB.2 - Self.skin.b),
                          "B 通道应接近原瞳而非肤色")
        XCTAssertLessThanOrEqual(centreRGB.0, max(centreRGB.1, centreRGB.2) + 0.03,
                                 "R 被压到非红通道上限，不得被肤色平面抬高")

        // Everything outside the repair disk is byte-identical.
        let radiusPx = detection.radius * Double(Self.size)
        let cx = detection.center.x * Double(Self.size)
        let cy = detection.center.y * Double(Self.size)
        for y in 0..<Self.size {
            for x in 0..<Self.size {
                let dx = Double(x) + 0.5 - cx, dy = Double(y) + 0.5 - cy
                guard (dx * dx + dy * dy).squareRoot() > radiusPx else { continue }
                let o = (y * Self.size + x) * 4
                for c in 0..<4 {
                    XCTAssertEqual(repaired.rgba[o + c], clean.rgba[o + c],
                                   "圆外像素必须逐字节不变 (\(x),\(y)) c\(c)")
                }
            }
        }
        // Non-red skin even inside the disk is untouched by the red gate.
        for y in 0..<Self.size {
            for x in 0..<Self.size where !inPupil(x, y) {
                let o = (y * Self.size + x) * 4
                let dx = Double(x) + 0.5 - cx, dy = Double(y) + 0.5 - cy
                guard (dx * dx + dy * dy).squareRoot() <= radiusPx else { continue }
                for c in 0..<4 {
                    XCTAssertEqual(repaired.rgba[o + c], clean.rgba[o + c],
                                   "圆内非红皮肤必须逐字节不变 (\(x),\(y)) c\(c)")
                }
            }
        }
    }

    func testNonRedClickRemainsANoOp() throws {
        let image = makeImage()
        let graph = try makeGraph(image)
        let clean = try display(graph, Self.unsharpened())

        let wall = NormalizedPoint(0.5, 0.1)
        XCTAssertNil(RedEye.detect(in: image, near: wall, searchRadius: 0.08),
                     "皮肤上没有红瞳，检测必须返回 nil")

        var doc = Self.unsharpened()
        doc.healSpots = [HealSpot(center: wall, radius: 0.05,
                                  sourceOffset: NormalizedPoint(0.12, 0), mode: .heal,
                                  feather: 0, opacity: 1, kind: .redeye,
                                  redThreshold: RedEye.noopThreshold)]
        let after = try display(graph, doc)
        XCTAssertEqual(after.rgba, clean.rgba, "非红 no-op 点击不得改任何字节")

        doc.healSpots[0].redThreshold = RedEye.defaultThreshold
        let defaultGate = try display(graph, doc)
        XCTAssertEqual(defaultGate.rgba, clean.rgba, "皮肤低于默认红门，也不得改任何字节")
    }
}
