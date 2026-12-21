import XCTest
@testable import AnselDenoise

/// 811 — audit probes for the three Ansel denoise tiling defects:
/// F164 (feathering cancelled because output rectangles never overlapped),
/// F165 (CFA not rotated for an odd source origin), F166 (padding copied one
/// pixel, breaking the 2-pixel CFA parity).
final class SeamAudit811Tests: XCTestCase {

    /// Channel index of a full-frame "rggb" mosaic at source coordinate (x, y).
    private func rggbChannel(x: Int, y: Int) -> Int {
        let evenRow = (y & 1) == 0
        let evenCol = (x & 1) == 0
        if evenRow { return evenCol ? 0 : 1 }
        return evenCol ? 1 : 2
    }

    // MARK: - F164: seam overlap and complementary feathering

    func test811F164OutputRectsOverlapAndFeatherWeightsSumToOne() {
        let w = 1000, h = 16
        let overlap = DenoisePlanner.cutOverlap
        let pieces = DenoisePlanner.split(width: w, height: h,
                                          columns: 2, rows: 1, overlap: overlap)
        XCTAssertEqual(pieces.count, 2)
        guard pieces.count == 2 else { return }
        let left = pieces[0], right = pieces[1]
        let leftEnd = left.x + left.width
        let rightEnd = right.x + right.width
        let band = leftEnd - right.x

        print("811 F164 split \(w)×\(h) 2 cols: left=[\(left.x),\(leftEnd)) "
              + "right=[\(right.x),\(rightEnd)) overlap=\(band) "
              + "left source=[\(left.sourceX),\(left.sourceX + left.sourceWidth)) "
              + "right source=[\(right.sourceX),\(right.sourceX + right.sourceWidth))")

        XCTAssertGreaterThan(band, 0, "adjacent piece output rectangles must overlap at the cut")
        XCTAssertEqual(band, overlap, "output overlap band must equal cutOverlap")
        XCTAssertLessThanOrEqual(left.sourceX, left.x, "source must contain left output")
        XCTAssertGreaterThanOrEqual(left.sourceX + left.sourceWidth, leftEnd)
        XCTAssertGreaterThan(left.sourceX + left.sourceWidth, leftEnd,
                             "inference halo must extend past the output")
        XCTAssertLessThanOrEqual(right.sourceX, right.x, "source must contain right output")
        XCTAssertLessThan(right.sourceX, right.x,
                          "inference halo must extend past the output")
        XCTAssertGreaterThanOrEqual(right.sourceX + right.sourceWidth, rightEnd)

        // Feed two constant processed fields so a correct blend is easy to read off.
        let leftProcessed = [Float](repeating: 1, count: left.sourceWidth * left.sourceHeight)
        let rightProcessed = [Float](repeating: 3, count: right.sourceWidth * right.sourceHeight)
        var acc = [Float](repeating: 0, count: w * h)
        var wsum = [Float](repeating: 0, count: w * h)
        DenoiseImageRunner.feather(piece: left, processed: leftProcessed,
                                   into: &acc, wsum: &wsum, imageWidth: w,
                                   columns: 2, rows: 1, column: 0, row: 0, overlap: overlap)
        DenoiseImageRunner.feather(piece: right, processed: rightProcessed,
                                   into: &acc, wsum: &wsum, imageWidth: w,
                                   columns: 2, rows: 1, column: 1, row: 0, overlap: overlap)

        var minW = Float.infinity, maxW: Float = 0, maxErr: Float = 0
        var maxStep: Float = 0
        for y in 0..<h {
            let row = y * w
            for x in 0..<w {
                let s = wsum[row + x]
                minW = min(minW, s)
                maxW = max(maxW, s)
                maxErr = max(maxErr, abs(s - 1))
                if x > 0 {
                    let r0 = acc[row + x - 1] / wsum[row + x - 1]
                    let r1 = acc[row + x] / wsum[row + x]
                    maxStep = max(maxStep, abs(r1 - r0))
                }
            }
        }
        let midX = (right.x + leftEnd) / 2
        let mid = acc[midX] / wsum[midX]
        print(String(format: "811 F164 wsum [%.6f, %.6f] max|wsum-1|=%.6g "
                             + "max adjacent step=%.6f seam mid(x=%d)=%.6f",
                     minW, maxW, maxErr, maxStep, midX, mid))

        XCTAssertLessThan(maxErr, 1e-4, "feather weights must sum to 1 everywhere")
        XCTAssertLessThan(maxStep, 0.1, "blend must be continuous across the seam")
        XCTAssertGreaterThan(mid, 1.5)
        XCTAssertLessThan(mid, 2.5)
    }

    // MARK: - F165: CFA phase follows the piece's source origin

    func test811F165PieceCFARotatesWithSourceParity() {
        XCTAssertEqual(AnselDenoiseForward.rotatedCFA(pattern: "rggb", dx: 0, dy: 0), "rggb")
        XCTAssertEqual(AnselDenoiseForward.rotatedCFA(pattern: "rggb", dx: 1, dy: 0), "grbg")
        XCTAssertEqual(AnselDenoiseForward.rotatedCFA(pattern: "rggb", dx: 0, dy: 1), "gbrg")
        XCTAssertEqual(AnselDenoiseForward.rotatedCFA(pattern: "rggb", dx: 1, dy: 1), "bggr")

        // Width 9536 in 3 columns, height 1003 in 3 rows gives both odd/even source parity.
        let W = 9536, H = 1003
        let pieces = DenoisePlanner.split(width: W, height: H,
                                          columns: 3, rows: 3, overlap: 128)
        XCTAssertEqual(pieces.count, 9)
        var mismatches = 0
        var printed = 0
        for piece in pieces {
            let cfa = DenoiseImageRunner.pieceCFA(for: piece, pattern: "rggb")
            let local = AnselDenoiseForward.colorIndexMap(
                pattern: cfa, width: piece.sourceWidth, height: piece.sourceHeight)
            if printed < 9 {
                print("811 F165 piece origin=(\(piece.sourceX),\(piece.sourceY)) "
                      + "parity=(\(piece.sourceX % 2),\(piece.sourceY % 2)) cfa=\(cfa)")
                printed += 1
            }
            let samples = [(0, 0), (1, 0), (0, 1), (1, 1), (2, 3),
                           (min(piece.sourceWidth - 1, 17), min(piece.sourceHeight - 1, 9))]
            for (lx, ly) in samples {
                let got = local[ly * piece.sourceWidth + lx]
                let want = rggbChannel(x: piece.sourceX + lx, y: piece.sourceY + ly)
                if got != want { mismatches += 1 }
            }
        }
        print("811 F165 pieces=\(pieces.count) mismatches=\(mismatches)")
        XCTAssertTrue(pieces.contains { $0.sourceX % 2 == 1 }, "need an odd sourceX piece")
        XCTAssertTrue(pieces.contains { $0.sourceY % 2 == 1 }, "need an odd sourceY piece")
        XCTAssertEqual(mismatches, 0, "local CFA map must match the full-frame phase")
    }

    // MARK: - F166: 2-pixel replicate padding keeps CFA parity

    func test811F166PaddingReplicatesTwoPixelCFAPeriod() {
        XCTAssertEqual(DenoiseImageRunner.replicatedIndex(0, count: 1), 0)
        XCTAssertEqual(DenoiseImageRunner.replicatedIndex(5, count: 1), 0)

        var indexMismatches = 0
        for count in [2, 3, 4, 5, 90, 91, 128] {
            for i in 0..<count where DenoiseImageRunner.replicatedIndex(i, count: count) != i {
                indexMismatches += 1
            }
            for i in count..<(count + 16) {
                let expected = count - 2 + (i - count) % 2
                if DenoiseImageRunner.replicatedIndex(i, count: count) != expected {
                    indexMismatches += 1
                }
            }
        }

        var colorMismatches = 0
        var printed = 0
        for w in [90, 91, 256] {
            for sourceX in [0, 1] {
                for sourceY in [0, 1] {
                    let piece = DenoisePiece(x: 0, y: 0, width: w, height: w,
                                             sourceX: sourceX, sourceY: sourceY,
                                             sourceWidth: w, sourceHeight: w)
                    let cfa = DenoiseImageRunner.pieceCFA(for: piece, pattern: "rggb")
                    let rw = w + 6
                    let local = AnselDenoiseForward.colorIndexMap(
                        pattern: cfa, width: rw, height: 1)
                    for x in w..<(w + 4) {
                        let sx = DenoiseImageRunner.replicatedIndex(x, count: w)
                        let assigned = local[x]
                        let copied = rggbChannel(x: sourceX + sx, y: sourceY)
                        let virtual = rggbChannel(x: sourceX + x, y: sourceY)
                        if assigned != copied || assigned != virtual {
                            colorMismatches += 1
                            if printed < 8 {
                                print("811 F166 w=\(w) source=(\(sourceX),\(sourceY)) "
                                      + "pad x=\(x) -> sx=\(sx) cfa=\(cfa) "
                                      + "assigned=\(assigned) copied=\(copied) virtual=\(virtual)")
                                printed += 1
                            }
                        }
                    }
                }
            }
        }
        print("811 F166 index mismatches=\(indexMismatches) color mismatches=\(colorMismatches)")
        XCTAssertEqual(indexMismatches, 0, "replicate padding must repeat last two pixels")
        XCTAssertEqual(colorMismatches, 0, "padded sample colour must keep its CFA phase")
    }
}
