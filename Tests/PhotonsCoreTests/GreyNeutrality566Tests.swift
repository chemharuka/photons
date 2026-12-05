import XCTest
import Metal
import PhotonsCore

/// 566-A §28 — **a neutral stays neutral through the source pass.**
///
/// §26 moved 075's decoded-primaries → working-primaries matrix off S0's exit and onto the decoded
/// buffer (`s1_4_black_offset`). `ColorPrimaries.conversion` preserves the white point in double, but
/// the matrix reaches the GPU as nine float32 numbers, and `M · (v, v, v)` evaluated as three rounded
/// products can land one float32 ULP *below* `v` on one row. The canvas is half float and Metal's
/// float→half texture write rounds toward zero, so that ULP becomes a whole code on one channel:
/// a grey arrives at S3.6 with `C ≈ 1e-4`, the chroma gate opens, and a band edit changes a pixel
/// that has no hue (`HSLTests.testAGreyFrameIsUntouchedByEveryBand`).
///
/// The source pass therefore writes a neutral through unchanged — the exact form of "white maps to
/// white". This test pins that for the five values §28 names, at the stage boundary the HSL stage
/// actually reads (`stopBefore: .sceneLinear` is S0's output).
final class GreyNeutrality566Tests: XCTestCase {

    private func flat(_ value: Double) -> LinearImage {
        let width = 8, height = 8
        var rgba = [Float16](repeating: 0, count: width * height * 4)
        for i in 0..<(width * height) {
            rgba[i * 4] = Float16(value)
            rgba[i * 4 + 1] = Float16(value)
            rgba[i * 4 + 2] = Float16(value)
            rgba[i * 4 + 3] = 1
        }
        return LinearImage(width: width, height: height, rgba: rgba,
                           colorSpace: "extendedLinearSRGB", decoderVersion: "566-a-28-grey")
    }

    func testNeutralGreyStaysBitNeutralThroughTheSourcePass() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        // §28's five values, plus 0.37 — the code that actually reproduced the 1-ULP regression.
        for v in [0.002, 0.05, 0.18, 0.37, 0.5, 0.9] {
            let graph = try RenderGraph(input: RenderInput(image: flat(v), identity: "grey-\(v)"))
            let options = RenderOptions(scale: 1, display: DisplayOptions(headroom: 1),
                                        useCache: false, wantsPixels: true,
                                        stopBefore: .sceneLinear)
            let display = try XCTUnwrap(graph.render(EditModel.neutral, options: options).display)
            let r = display.rgba[0].bitPattern
            let g = display.rgba[1].bitPattern
            let b = display.rgba[2].bitPattern
            XCTAssertEqual(g, r, "v = \(v): G is one half-float code off a neutral")
            XCTAssertEqual(b, r, "v = \(v): B is one half-float code off a neutral")
            print(String(format: "566-A §28 grey %.3f -> %.9f (bits %04x %04x %04x)",
                         v, Double(display.rgba[0]), r, g, b))
        }
    }
}
