import XCTest
@testable import PhotonsCore

final class FilmMTFTests: XCTestCase {
    func testVirtualFilmScaleUsesTheFinishedLongEdgeInEitherOrientation() {
        let sizes: [(FilmFormat, Double)] = [(.aps, 23.6), (.film135, 36), (.sixByNine, 84),
                                              (.fourByFive, 127), (.eightByTen, 254)]
        for (format, mm) in sizes {
            let scale = FilmSpatialScale(frameSize: [10000, 7500], format: format, exposure: 0)
            let portrait = FilmSpatialScale(frameSize: [3200, 10000], format: format, exposure: 0)
            XCTAssertEqual(scale.pixelsPerMillimetre, 10000 / mm, accuracy: 1e-7)
            XCTAssertEqual(scale.equivalentEdge, Float(360000 / mm), accuracy: 0.001)
            XCTAssertEqual(scale.grainPitch(iso: 100), Float(72 / mm), accuracy: 1e-6)
            XCTAssertEqual(scale.equivalentEdge, portrait.equivalentEdge)
            let under = FilmSpatialScale(frameSize: [10000, 800], format: format, exposure: -1)
            XCTAssertEqual(under.grainPitch(iso: 400) / scale.grainPitch(iso: 400),
                           Float(exp2(0.15)), accuracy: 1e-6)
        }
        let panorama = FilmSpatialScale(frameSize: [60000, 6000], format: .aps, exposure: -3)
        XCTAssertLessThan(panorama.equivalentEdge, FilmMTF.maximumEdge)
    }

    private func assertRGB(_ actual: SIMD4<Float>, _ expected: SIMD3<Float>,
                           file: StaticString = #filePath, line: UInt = #line) {
        for channel in 0..<3 {
            XCTAssertEqual(actual[channel], expected[channel], accuracy: 1e-6, file: file, line: line)
        }
        XCTAssertEqual(actual.w, 0, file: file, line: line)
    }

    func testReferenceCoefficientsAndRadiusBoundary() throws {
        // Values from FilmLab-Python 1.0 filmlab.mtf.filters(stock, edge).
        let preview = try FilmMTF.load(stock: .portra400, edge: 2160)
        XCTAssertEqual(preview.radius, 4)
        assertRGB(preview.kernel[40], SIMD3(0.8089946, 1.016276, 0.9739093))
        assertRGB(preview.wide, SIMD3(-0.06399558, -0.03598162, -0.03303976))
        let large = try FilmMTF.load(stock: .portra400, edge: 2161)
        XCTAssertEqual(large.radius, 9)
        assertRGB(large.kernel[180], SIMD3(0.807886, 1.0159227, 0.97313285))
        assertRGB(large.wide, SIMD3(-0.0496467, -0.03601514, -0.02303839))
        let leica = try FilmMTF.load(stock: .portra400, edge: 5976)
        assertRGB(leica.kernel[181], SIMD3(0.08696819, 0.09519426, 0.07687753))
        assertRGB(leica.wide, SIMD3(-0.07194289, -0.0460645, -0.04137046))
        let iq = try FilmMTF.load(stock: .vision5207, edge: 14204)
        assertRGB(iq.kernel[180], SIMD3(0.18364331, 0.38350305, 0.412279))
        assertRGB(iq.kernel[0], SIMD3(-0.00009941737, -0.00029810419, -0.00014773698))
    }

    func testPreservesConstantColoursAtFittedAndInterpolatedEdges() throws {
        let available = FilmStock.allCases.filter(\.supportsMTF)
        XCTAssertEqual(available.count, 10)
        for stock in available {
            for edge: Float in [1, 224, 384, 448.5, 512, 999.2, 2160, 2160.5, 2161, 4000, 6000,
                                14204, 32768, 50000, FilmMTF.maximumEdge] {
                let mtf = try FilmMTF.load(stock: stock, edge: edge)
                let width = mtf.radius * 2 + 1
                XCTAssertEqual(mtf.kernel.count, width * width)
                XCTAssertEqual(mtf.kernel, Array(mtf.kernel.reversed()))
                XCTAssertEqual(mtf.kernel[1], mtf.kernel[width])
                XCTAssertTrue(mtf.kernel.allSatisfy { $0.w == 0 })
                for channel in 0..<3 {
                    let dc = mtf.kernel.reduce(Double(mtf.wide[channel])) { $0 + Double($1[channel]) }
                    XCTAssertEqual(dc, 1, accuracy: 5e-6, "\(stock) at \(edge)")
                }
            }
        }
    }

    func testInterpolationClampingAndMissingData() throws {
        for (a, b): (Float, Float) in [(384, 392), (5976, 6000)] {
            let left = try FilmMTF.load(stock: .portra400, edge: a)
            let right = try FilmMTF.load(stock: .portra400, edge: b)
            let mid = try FilmMTF.load(stock: .portra400, edge: (a + b) / 2)
            XCTAssertNotEqual(left.kernel, right.kernel)
            for component in 0..<3 {
                XCTAssertEqual(mid.wide[component], (left.wide[component] + right.wide[component]) / 2,
                               accuracy: 1e-6)
                for i in mid.kernel.indices {
                    let mean = (left.kernel[i][component] + right.kernel[i][component]) / 2
                    XCTAssertEqual(mid.kernel[i][component], mean, accuracy: 1e-6)
                }
            }
        }
        let previousLimit = try FilmMTF.load(stock: .e100, edge: 32768)
        assertRGB(previousLimit.wide, SIMD3(0.19722134, 0.10051968, 0.06425009))
        XCTAssertNotEqual(try FilmMTF.load(stock: .e100, edge: 50000).kernel, previousLimit.kernel)
        let maxSize = try FilmMTF.load(stock: .e100, edge: FilmMTF.maximumEdge)
        XCTAssertEqual(try FilmMTF.load(stock: .e100, edge: 140000).kernel, maxSize.kernel)
        XCTAssertThrowsError(try FilmMTF.load(stock: .e100, edge: .nan))
        XCTAssertThrowsError(try FilmMTF.load(stock: .proImage100, edge: 512))
        XCTAssertThrowsError(try FilmMTF.load(stock: .ultraMax400, edge: 512))
    }
}
