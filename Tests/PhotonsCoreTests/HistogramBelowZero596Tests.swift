import XCTest
import Metal
import PhotonsCore

/// 596 — a **negative** Rec.2020 component is 越界, not a near-black pixel.
///
/// The reproduction (`L1030733`, as-shot 2817 K) has R mean +0.00327 with 82.6 % of samples ≤ 0 and
/// G mean −0.01053 with 88.7 % ≤ 0; B is +0.12249 and only 2.2 % ≤ 0. The old `binIndex` filed all
/// of those negatives into bin 0, so the plot looked like a picture with 70–75 % dead black. The data
/// was right — a saturated cyan/blue has no non-negative red on this basis — the *representation* was
/// wrong.
///
/// The claims pinned here:
///
///   ① a strict negative leaves bin 0 and is counted in `belowZero`; zero and `[0, 1/bins)` stay in
///      bin 0 exactly as before;
///   ② `clippedBlack` is **unchanged** (it is the 0.001 threshold, which deliberately includes
///      negatives; the two counters overlap on purpose and answer different questions);
///   ③ the real frame keeps its numbers: R/G have most of their samples below 0 and B almost none, so
///      bin 0 shrinks by exactly the `belowZero` count;
///   ④ the reverse gate restores the pre-596 count (negatives back in bin 0), which is what proves the
///      split is load-bearing.
final class HistogramBelowZero596Tests: XCTestCase {

    // MARK: - ① / ② the synthetic sample

    /// 100 pixels: R is 30 negative, 10 exact zero and 60 at 0.5; G/B are entirely non-negative.
    private func mixedSample() -> LinearSample {
        let width = 10, height = 10
        var rgba = [Float16](repeating: 1, count: width * height * 4)
        for i in 0..<(width * height) {
            let red: Float
            switch i {
            case 0..<30: red = -0.02
            case 30..<40: red = 0
            default: red = 0.5
            }
            rgba[i * 4] = Float16(red)
            rgba[i * 4 + 1] = Float16(0.2)
            rgba[i * 4 + 2] = Float16(0.3)
            rgba[i * 4 + 3] = 1
        }
        return LinearSample(width: width, height: height, rgba: rgba)
    }

    func testNegativesLeaveBinZeroButAreCounted() {
        // **The gate ships off.** This is the first red when somebody flips the shipped value: the
        // test must not turn its own gate off and then call the new semantics accepted.
        XCTAssertFalse(HistogramBelowZero596.filesNegativesIntoBinZero, "the gate ships off")
        defer { HistogramBelowZero596.filesNegativesIntoBinZero = false }
        let sample = mixedSample()
        let n = sample.width * sample.height

        // The shipped value is what the owner sees: negatives are their own counter.
        let after = Histogram.compute(sample)

        XCTAssertEqual(after.sampleCount, n, "every pixel is still counted")
        XCTAssertEqual(after.red.belowZero, 30, "R: 30 samples are strictly negative")
        XCTAssertEqual(after.green.belowZero, 0)
        XCTAssertEqual(after.blue.belowZero, 0)
        XCTAssertEqual(after.red.bins[0], 10, "bin 0 only holds [0, 1/bins): the ten exact zeros")
        XCTAssertEqual(after.red.total, n, "belowZero is part of the sample total")
        XCTAssertEqual(after.blue.total, n)

        // Then the reverse gate restores the pre-596 count. Flip it here, not in a separate test:
        // a gate that only one test exercises can be closed by that test and still look green.
        HistogramBelowZero596.filesNegativesIntoBinZero = true
        let before = Histogram.compute(sample)
        XCTAssertEqual(before.red.bins[0], 40, "pre-596: the 30 negatives were filed with the zeros")
        XCTAssertEqual(before.red.belowZero, 0, "gate on: no separate counter")
        XCTAssertEqual(after.red.bins[0], before.red.bins[0] - after.red.belowZero,
                       "bin 0 shrank by exactly the below-zero count")

        // ② the threshold counter is untouched: zero and negative both read as 削底.
        XCTAssertEqual(after.red.clippedBlack, before.red.clippedBlack, accuracy: 0)
        XCTAssertEqual(after.red.clippedBlack, 0.40, accuracy: 1e-12,
                       "10 zeros + 30 negatives are below 0.001 of code — before and after 596")
        XCTAssertEqual(after.green.clippedBlack, 0, accuracy: 1e-12)

        // And the other bins are unchanged: only the negative/zero pile-up moved.
        XCTAssertEqual(Array(after.red.bins.dropFirst()), Array(before.red.bins.dropFirst()))
        print("596 synthetic: R bin0 \(before.red.bins[0]) → \(after.red.bins[0]), "
              + "belowZero \(after.red.belowZero), clippedBlack \(after.red.clippedBlack)")
    }

    // MARK: - ④ the reverse gate

    func testReverseGateFilesNegativesIntoBinZero() {
        XCTAssertFalse(HistogramBelowZero596.filesNegativesIntoBinZero, "the gate ships off")
        defer { HistogramBelowZero596.filesNegativesIntoBinZero = false }
        let sample = mixedSample()

        let fixed = Histogram.compute(sample)
        XCTAssertEqual(fixed.red.belowZero, 30, "shipped value: the separate counter")
        XCTAssertEqual(fixed.red.bins[0], 10, "shipped value: only the ten zeros")

        HistogramBelowZero596.filesNegativesIntoBinZero = true
        let legacy = Histogram.compute(sample)
        XCTAssertEqual(legacy.red.bins[0], 40, "gate on: the old count, negatives included")
        XCTAssertEqual(legacy.red.belowZero, 0, "gate on: no separate counter")
        XCTAssertEqual(legacy.red.clippedBlack, 0.40, accuracy: 1e-12,
                       "the threshold counter never depended on the gate")

        XCTAssertNotEqual(fixed.red.bins[0], legacy.red.bins[0],
                          "the gate is load-bearing: with it on the new count is not reached")
    }

    // MARK: - ③ the real frame

    /// The named reproduction comes first: its low-K blue frame is what the ≥ 50 % / ≤ 5 % claim is
    /// measured on. `PHOTONS_TEST_RAW` is honoured on a machine that does not have that file.
    private func fixtureURL() throws -> URL {
        let candidates = [
            NSString(string: "~/Desktop/austria/L1030733.dng").expandingTildeInPath,
            ProcessInfo.processInfo.environment["PHOTONS_TEST_RAW"],
            NSString(string: "~/Desktop/test/L1030433.dng").expandingTildeInPath,
        ].compactMap { $0 }
        for path in candidates where FileManager.default.isReadableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        throw XCTSkip("no RAW fixture; set PHOTONS_TEST_RAW")
    }

    func testTheRealFrameKeepsItsNumbers() throws {
        XCTAssertFalse(HistogramBelowZero596.filesNegativesIntoBinZero, "the gate ships off")
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        let url = try fixtureURL()
        let image = try RAWDecoder().decode(url, options: DecodeOptions(decoderVersion: nil,
                                                                        scale: 0.25))
        let graph = try RenderGraph(input: RenderInput(image: image,
                                                       identity: "hist596-\(url.lastPathComponent)"))
        // A real render of the scene-linear frame (`source: .decoded` is S0's output before the HDR
        // curve re-shapes the picture), counted by the one CPU loop the card uses. `collectHistogram`
        // without `histogramSampleLongEdge` reads the frame's own pixels, so this is the frame's
        // distribution, not a second decode.
        let options = RenderOptions(scale: 0.25, useCache: false, wantsPixels: false,
                                    collectHistogram: true, source: .decoded)
        let hist = try XCTUnwrap(try graph.render(.neutral, options: options).histogram)
        let n = Double(max(hist.sampleCount, 1))

        let redBelow = Double(hist.red.belowZero) / n
        let greenBelow = Double(hist.green.belowZero) / n
        let blueBelow = Double(hist.blue.belowZero) / n
        let redBefore = hist.red.bins[0] + hist.red.belowZero
        let greenBefore = hist.green.bins[0] + hist.green.belowZero
        let redAfter = hist.red.bins[0]
        let greenAfter = hist.green.bins[0]

        XCTAssertGreaterThanOrEqual(redBelow, 0.50,
                                    "R is mostly negative on \(url.lastPathComponent)")
        XCTAssertGreaterThanOrEqual(greenBelow, 0.50,
                                    "G is mostly negative on \(url.lastPathComponent)")
        XCTAssertLessThanOrEqual(blueBelow, 0.05,
                                 "B is the channel that is not wrong")
        XCTAssertEqual(redAfter, redBefore - hist.red.belowZero)
        XCTAssertEqual(greenAfter, greenBefore - hist.green.belowZero)
        XCTAssertLessThan(redAfter, redBefore)
        XCTAssertLessThan(greenAfter, greenBefore)

        print(String(format: "596 real frame %@ (%d samples): R bin0 %d → %d (belowZero %.1f%%), "
                     + "G bin0 %d → %d (belowZero %.1f%%), B bin0 %d (belowZero %.1f%%)",
                     url.lastPathComponent, hist.sampleCount,
                     redBefore, redAfter, redBelow * 100,
                     greenBefore, greenAfter, greenBelow * 100,
                     hist.blue.bins[0], blueBelow * 100))
    }
}
