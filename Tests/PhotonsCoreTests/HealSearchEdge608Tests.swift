import XCTest
import PhotonsCore

/// 608 — the automatic source search must not read outside the decoded picture.
///
/// `searchSource` measures a ring at `1.03r … 1.47r` around the **destination** as well as the
/// source. The old gate only required the disk at `r` to be on the picture, so a spot within
/// `1.47r` of an edge sampled past the buffer (a negative row above the top edge in the crash
/// report). These tests pin three things:
///
///  - a sweep of every edge, radius and half-pixel offset never traps, and every `.found`
///    answer is finite and inside the normalised frame;
///  - a spot whose centre is closer than `1.5r` to any edge is refused **by name**
///    (`.searchSkipped`, `examined == 0`) rather than measured with off-picture samples;
///  - interior answers stay bit-for-bit what they were (the table `testInternalAnswersAreStable`
///    prints is compared with the pre-fix run).
final class HealSearchEdge608Tests: XCTestCase {

    private enum Edge: CaseIterable {
        case top, bottom, left, right
    }

    // MARK: - fixture

    /// A deterministic 0…1 hash, same shape as the other heal fixtures.
    private static func hash01(_ x: Int, _ y: Int) -> Double {
        var h = UInt32(truncatingIfNeeded: x &* 73_856_093) &+ UInt32(truncatingIfNeeded: y &* 19_349_663)
        h = (h ^ (h >> 13)) &* 2_654_435_761
        h ^= h >> 16
        return Double(h % 1000) / 1000.0
    }

    /// 2048 × 2048 with contrast at both the large scale (a sinusoid) and the texel scale
    /// (hash noise), so the search has something to measure at every radius in the sweep.
    private func picture() -> LinearImage {
        let width = 2048, height = 2048
        var rgba = [Float16](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let u = Double(x) + 0.5
                let v = Double(y) + 0.5
                var l = 0.42
                    + 0.10 * cos(2.0 * Double.pi * u / 97.0)
                        * cos(2.0 * Double.pi * v / 61.0)
                l += 0.03 * (Self.hash01(x, y) - 0.5)
                l = min(max(l, 0), 1)
                let o = (y * width + x) * 4
                rgba[o] = Float16(l)
                rgba[o + 1] = Float16(l)
                rgba[o + 2] = Float16(l)
                rgba[o + 3] = 1
            }
        }
        return LinearImage(width: width, height: height, rgba: rgba,
                           colorSpace: "extendedLinearSRGB",
                           decoderVersion: "synthetic-heal-edge-608")
    }

    private func center(on edge: Edge, distancePx: Double, along t: Double,
                        width: Double = 2048, height: Double = 2048) -> NormalizedPoint {
        switch edge {
        case .top:    return NormalizedPoint(t, distancePx / height)
        case .bottom: return NormalizedPoint(t, 1 - distancePx / height)
        case .left:   return NormalizedPoint(distancePx / width, t)
        case .right:  return NormalizedPoint(1 - distancePx / width, t)
        }
    }

    // MARK: - 1. sweep

    /// Every radius × every edge × six distances around the `1.5r` line × 16 positions along the
    /// edge. Half-pixel distances are deliberate: the old `1.5r` candidate gate left 0.03r of
    /// slack against `.rounded()`, and a small radius could sample `x == w`.
    func testSweepNearEveryEdgeNeverTraps() {
        let image = picture()
        let shortEdge = Double(min(image.width, image.height))
        let radii = [0.002, 0.02, 0.05, 0.4]
        let factors = [0.5, 1.0, 1.45, 1.47, 1.5, 1.55]
        var searches = 0
        var found = 0

        for radius in radii {
            let r = radius * shortEdge
            for edge in Edge.allCases {
                for factor in factors {
                    let distance = factor * r
                    for step in 0..<16 {
                        let t = 0.08 + 0.84 * Double(step) / 15.0
                        let point = center(on: edge, distancePx: distance, along: t)
                        let result = HealSpot.searchSource(in: image, center: point, radius: radius)
                        searches += 1
                        if result.status == .found {
                            found += 1
                            XCTAssertTrue(result.offset.x.isFinite,
                                          "r=\(radius) edge=\(edge) f=\(factor) t=\(t): offset.x")
                            XCTAssertTrue(result.offset.y.isFinite,
                                          "r=\(radius) edge=\(edge) f=\(factor) t=\(t): offset.y")
                            XCTAssertLessThan(abs(result.offset.x), 1,
                                              "r=\(radius) edge=\(edge) f=\(factor) t=\(t): |x|<1")
                            XCTAssertLessThan(abs(result.offset.y), 1,
                                              "r=\(radius) edge=\(edge) f=\(factor) t=\(t): |y|<1")
                            XCTAssertTrue(result.score.isFinite)
                        }
                    }
                }
            }
        }
        print("608 sweep: searches=\(searches) found=\(found) skipped=\(searches - found)")
        XCTAssertEqual(searches, radii.count * Edge.allCases.count * factors.count * 16)
    }

    // MARK: - 2. named refusal in the band

    /// A spot closer than `1.5r − 1 px` to any edge cannot hold the `1.47r` measurement ring
    /// (nor the `1.5r` source patch). It must be refused by name, without examining a candidate.
    func testBandNearEdgeIsSearchSkipped() {
        let image = picture()
        let shortEdge = Double(min(image.width, image.height))
        let radii = [0.002, 0.02, 0.05, 0.4]
        let factors = [0.5, 1.0, 1.45, 1.47]
        var checked = 0

        for radius in radii {
            let r = radius * shortEdge
            let limit = 1.5 * r - 1
            for edge in Edge.allCases {
                for factor in factors {
                    let distance = factor * r
                    guard distance < limit else { continue }
                    let point = center(on: edge, distancePx: distance, along: 0.5)
                    let result = HealSpot.searchSource(in: image, center: point, radius: radius)
                    checked += 1
                    XCTAssertEqual(result.status, .searchSkipped,
                                   "r=\(radius) edge=\(edge) f=\(factor): must be 未搜索")
                    XCTAssertEqual(result.examined, 0,
                                   "r=\(radius) edge=\(edge) f=\(factor): no candidate may be scored")
                    XCTAssertEqual(result.accepted, 0)
                }
            }
        }
        print("608 band: checked=\(checked)")
        XCTAssertGreaterThan(checked, 0)
    }

    // MARK: - 3. the centre is untouched

    func testCentreStillFindsASource() {
        let image = picture()
        let result = HealSpot.searchSource(in: image, center: NormalizedPoint(0.5, 0.5),
                                           radius: 0.02)
        print("608 centre: status=\(result.status.rawValue) d=\(result.distanceInRadii) "
              + "examined=\(result.examined) accepted=\(result.accepted) score=\(result.score)")
        XCTAssertEqual(result.status, .found, "fixture must answer at the centre")
        XCTAssertTrue(result.offset.x.isFinite)
        XCTAssertTrue(result.offset.y.isFinite)
    }

    // MARK: - 4. interior answers are bit-identical

    /// Prints the exact bits so the pre-fix and post-fix runs can be compared line by line.
    func testInternalAnswersAreStable() {
        let image = picture()
        let centres: [(Double, Double)] = [
            (0.5, 0.5),
            (0.35, 0.35), (0.65, 0.65),
            (0.5, 0.35), (0.35, 0.5),
            (0.65, 0.5), (0.5, 0.65),
            (0.65, 0.35), (0.35, 0.65),
        ]
        let radii = [0.005, 0.02, 0.1]
        for radius in radii {
            for (x, y) in centres {
                let result = HealSpot.searchSource(in: image,
                                                   center: NormalizedPoint(x, y),
                                                   radius: radius)
                print("INTERNAL r=\(radius) c=(\(x),\(y)) "
                      + "ox=\(result.offset.x.bitPattern) oy=\(result.offset.y.bitPattern) "
                      + "status=\(result.status.rawValue) examined=\(result.examined) "
                      + "accepted=\(result.accepted)")
            }
        }
    }

    // MARK: - 5. the crash photograph

    /// On `L1030433.dng` (9520 × 6336) the crash was `radius ≈ 0.004`, a small brush clicked within
    /// a dozen pixels of the top edge. Sweep `center.y` from the very edge to 3 % down at one pixel
    /// a step; every call must return, and anything `.found` must be a usable answer.
    func testRealRawNearTopEdge() throws {
        guard let path = ProcessInfo.processInfo.environment["PHOTONS_TEST_RAW"],
              FileManager.default.fileExists(atPath: path) else {
            throw XCTSkip("no RAW fixture; set PHOTONS_TEST_RAW")
        }
        let image = try RAWDecoder()
            .decode(URL(fileURLWithPath: path),
                    options: DecodeOptions(decoderVersion: nil, scale: 1))
            .oriented()
        let radius = 0.004
        let shortEdge = Double(min(image.width, image.height))
        let ringReach = 1.5 * radius * shortEdge
        let rows = Int(0.03 * Double(image.height))
        var calls = 0
        var found = 0
        var skipped = 0

        for row in 0...rows {
            let y = Double(row) / Double(image.height)
            for x in [0.1, 0.5, 0.9] {
                let result = HealSpot.searchSource(in: image,
                                                   center: NormalizedPoint(x, y),
                                                   radius: radius)
                calls += 1
                if result.status == .found {
                    found += 1
                    XCTAssertTrue(result.offset.x.isFinite)
                    XCTAssertTrue(result.offset.y.isFinite)
                    XCTAssertLessThan(abs(result.offset.x), 1)
                    XCTAssertLessThan(abs(result.offset.y), 1)
                } else if result.status == .searchSkipped {
                    skipped += 1
                    let cx = Double(image.width) * x
                    let cy = Double(image.height) * y
                    let edgeDistance = min(min(cx, Double(image.width) - cx),
                                           min(cy, Double(image.height) - cy))
                    XCTAssertLessThan(edgeDistance, ringReach,
                                      "only a near-edge centre may be skipped")
                }
            }
        }
        print("608 RAW \(image.width)×\(image.height): calls=\(calls) found=\(found) "
              + "skipped=\(skipped) ringReach=\(ringReach)")
        XCTAssertEqual(calls, (rows + 1) * 3)
        XCTAssertGreaterThan(found, 0, "3 % down the frame is searchable")
    }
}
