import XCTest
import AppKit
import PhotonsCore
@testable import PhotonsUI

/// 610 — the heal brush's three user reports, on the shipped objects and a real window:
///
///   1. **落点与点击不符** — four states (fit / 100 % / 400 % / 裁切) × three canvas points. The
///      spot's `center` is compared with the projection's own photo pixel, in **turned source**
///      coordinates (the space `LoupeMapping.sourcePoint` returns). The ring's centre must be the
///      click point. The real RAW is `Tests/Fixtures/small-rggb.dng`; the window is a real
///      `NSWindow`, and the clicks go through `LoupeController.addHealSpot(atViewPoint:)`, the same
///      door `LoupeCanvasView.mouseDown` uses.
///   2. **25 % 下几百 px** — the document-side 150 px cap. At 25 % and 100 %, the preset is pushed to
///      the slider's maximum and the landed radius × the photo's short edge must stay ≤ 150 + 1 px.
///      `HealBrush607.noDocumentCap = true` (never true in the app) removes the cap, and the same
///      measurement must then be far above it — that is the reverse gate.
///   3. **默认太大** — a fresh photo starts at 24 pt, and one click writes `radius × shortEdgePoints
///      == 24 ± 0.5`. Putting 40 back in `defaultHealRadiusPoints` turns this red.
@MainActor
final class HealPlacement610Tests: XCTestCase {

    private var workDir: URL!
    private var windows: [NSWindow] = []

    override func setUpWithError() throws {
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("photons-heal-610-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
        if let workDir { try? FileManager.default.removeItem(at: workDir) }
    }

    // MARK: - harness

    private static func rawFixture() throws -> LinearImage {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // PhotonsUITests
            .deletingLastPathComponent()   // Tests
        let url = root.appendingPathComponent("Fixtures/small-rggb.dng")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing Tests/Fixtures/small-rggb.dng")
        }
        return try RAWDecoder().decode(url,
                                       options: DecodeOptions(decoderVersion: nil, scale: 1))
            .oriented()
    }

    private struct Harness {
        let loupe: LoupeController
        let session: CatalogSession
        let window: NSWindow
        let image: LinearImage
    }

    private func makeLoupe() throws -> Harness {
        _ = NSApplication.shared
        let image = try Self.rawFixture()
        let (session, _) = try CropUITestSupport.makeSession(in: workDir,
                                                            width: image.width, height: image.height)
        let loupe = LoupeController(session: session)
        loupe.autoRenderEnabled = false
        loupe.collectsHistogram = false
        let window = TestWindows.make(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700),
                                      styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = loupe.view
        loupe.canvasView.frame = window.contentLayoutRect
        windows.append(window)
        TestWindows.show(window)
        loupe.view.layoutSubtreeIfNeeded()
        CropUITestSupport.pump(0.05)
        // The frame the renderer ingested: this is what `maskSourceSize` / the 610 cap read.
        loupe.installDecodedRungForTesting(image, scale: 1)
        loupe.publishIngestedSourceForTesting(
            rung: ImageSize(width: image.width, height: image.height), decodeScale: 1)
        CropUITestSupport.pump(0.05)
        return Harness(loupe: loupe, session: session, window: window, image: image)
    }

    private func centre(_ loupe: LoupeController) -> CGPoint {
        CGPoint(x: loupe.canvasView.bounds.midX, y: loupe.canvasView.bounds.midY)
    }

    private func setActualZoom(_ loupe: LoupeController, _ zoom: Double) {
        loupe.zoom(to: zoom, aroundView: centre(loupe))
        CropUITestSupport.pump(0.05)
    }

    // MARK: - 1. the spot lands where the user clicked

    func testTheSpotLandsWhereTheUserClicked() throws {
        let h = try makeLoupe()
        h.session.healTool = true
        h.session.setHealRadiusPoints(24, reselectSource: false)

        let states: [(String, () -> Void)] = [
            ("fit", {}),
            ("100%", { self.setActualZoom(h.loupe, 1) }),
            ("400%", { self.setActualZoom(h.loupe, 4) }),
            ("裁切", {
                h.loupe.zoomToFit()
                CropUITestSupport.pump(0.05)
                XCTAssertTrue(h.loupe.beginCropTool())
                CropUITestSupport.pump(0.05)
            }),
        ]
        // Fractions of the canvas: all three are inside the picture in every state on a square RAW.
        let fractions: [CGPoint] = [CGPoint(x: 0.40, y: 0.45),
                                    CGPoint(x: 0.50, y: 0.55),
                                    CGPoint(x: 0.60, y: 0.35)]

        var rows: [String] = []
        for (name, apply) in states {
            apply()
            h.session.applyEdit { $0.healSpots = [] }
            h.session.selectedHealSpotID = nil
            let framing = try XCTUnwrap(h.loupe.framing())
            let mapping = framing.mapping(of: h.loupe.viewState)
            let scale = h.loupe.backingScale
            let bounds = h.loupe.canvasView.bounds

            for fraction in fractions {
                let view = CGPoint(x: bounds.width * fraction.x, y: bounds.height * fraction.y)
                let expected = mapping.sourcePoint(viewX: Double(view.x) * scale,
                                                   viewY: Double(view.y) * scale)
                let spot = try XCTUnwrap(h.loupe.addHealSpot(atViewPoint: view))
                let turned = HealSpot.turnedPoint(fromSource: spot.center,
                                                  quarterTurns: h.session.edit.geometry.quarterTurns)
                let landed = (x: turned.x * framing.sourceWidth,
                              y: turned.y * framing.sourceHeight)
                let dx = abs(landed.x - expected.x), dy = abs(landed.y - expected.y)
                let ring = h.loupe.canvasView.brushRing.ringCenter
                let ringDx = abs(ring.x - view.x), ringDy = abs(ring.y - view.y)
                rows.append(String(format: "%@ view=(%.1f,%.1f) photo=(%.2f,%.2f) "
                                   + "landed=(%.2f,%.2f) d=(%.2f,%.2f) ringD=(%.2f,%.2f)",
                                   name, view.x, view.y, expected.x, expected.y,
                                   landed.x, landed.y, dx, dy, ringDx, ringDy))
                XCTAssertLessThanOrEqual(dx, 2, "\(name): 落点 x 差 \(dx) px > 2 px — \(rows.last!)")
                XCTAssertLessThanOrEqual(dy, 2, "\(name): 落点 y 差 \(dy) px > 2 px — \(rows.last!)")
                XCTAssertLessThanOrEqual(ringDx, 1, "\(name): 环心 x 与点击差 \(ringDx) pt — \(rows.last!)")
                XCTAssertLessThanOrEqual(ringDy, 1, "\(name): 环心 y 与点击差 \(ringDy) pt — \(rows.last!)")
            }
        }
        for row in rows { print("HEAL610 PLACEMENT \(row)") }
    }

    // MARK: - 2. the radius is capped in document space

    func testTheRadiusIsCappedInDocumentSpace() throws {
        let h = try makeLoupe()
        h.session.healTool = true
        h.session.selectedHealSpotID = nil
        let shortEdgePixels = try XCTUnwrap(h.session.healDocumentShortEdgePixels)
        XCTAssertEqual(shortEdgePixels, Double(min(h.image.width, h.image.height)), accuracy: 0.5,
                       "610: the cap must measure the ingested photo, not the catalog row")

        for zoom in [0.25, 1.0] {
            setActualZoom(h.loupe, zoom)
            h.session.applyEdit { $0.healSpots = [] }
            h.session.selectedHealSpotID = nil
            h.session.setHealRadiusPoints(CatalogSession.healRadiusPointsRange.upperBound)
            let shortEdgePoints = try XCTUnwrap(h.session.healPhotoShortEdgePoints?())
            let readback = h.session.lastHealSizePoints
            XCTAssertLessThan(readback, CatalogSession.healRadiusPointsRange.upperBound,
                              "610: the readout must show the capped value, not the slider's request")

            let spot = try XCTUnwrap(h.loupe.addHealSpot(atViewPoint: centre(h.loupe)))
            let covered = spot.radius * shortEdgePixels
            print(String(format: "HEAL610 CAP zoom=%.2f shortPx=%.0f shortPt=%.1f readback=%.2f "
                         + "radius=%.5f covered=%.2f px",
                         zoom, shortEdgePixels, shortEdgePoints, readback, spot.radius, covered))
            XCTAssertLessThanOrEqual(covered, CatalogSession.healMaxRadiusPixels + 1,
                                     "610: zoom=\(zoom) 的照片半径必须在 150 px 上限内")
            XCTAssertGreaterThan(covered, CatalogSession.healMaxRadiusPixels - 1,
                                 "610: 滑杆拉到最大时必须真的到达上限（否则这条测不到 cap）")
            XCTAssertEqual(spot.radius, h.session.cappedHealRadius(spot.radius), accuracy: 1e-12,
                           "610: 落地的 spot 已经是夹后的值")

            // The per-row slider is a second write door; it must hit the same document cap.
            h.session.setHealRadius(HealSpot.radiusRange.upperBound, for: spot.id, commit: false)
            let rowSpot = try XCTUnwrap(h.session.edit.healSpots.first { $0.id == spot.id })
            let rowCovered = rowSpot.radius * shortEdgePixels
            print(String(format: "HEAL610 CAP row zoom=%.2f radius=%.5f covered=%.2f px",
                         zoom, rowSpot.radius, rowCovered))
            XCTAssertLessThanOrEqual(rowCovered, CatalogSession.healMaxRadiusPixels + 1,
                                     "610: 每行滑杆拉到最大也不得越过同一个 150 px 上限")
        }
    }

    /// The reverse gate: with the cap switched off, the same 25 % measurement is hundreds of pixels.
    func testTheDocumentCapIsLoadBearingAt25Percent() throws {
        let h = try makeLoupe()
        h.session.healTool = true
        h.session.selectedHealSpotID = nil
        setActualZoom(h.loupe, 0.25)
        let shortEdgePixels = try XCTUnwrap(h.session.healDocumentShortEdgePixels)

        HealBrush607.noDocumentCap = true
        defer { HealBrush607.noDocumentCap = false }

        h.session.setHealRadiusPoints(CatalogSession.healRadiusPointsRange.upperBound)
        let spot = try XCTUnwrap(h.loupe.addHealSpot(atViewPoint: centre(h.loupe)))
        let covered = spot.radius * shortEdgePixels
        print(String(format: "HEAL610 CAP-GATE covered=%.2f px (radius=%.5f)", covered, spot.radius))
        XCTAssertGreaterThan(covered, CatalogSession.healMaxRadiusPixels + 1,
                             "610 反向门：关掉文档侧上限后 25% 必须能写回几百 px —— 否则上限没生效")
    }

    // MARK: - 3. the default is 24 pt

    func testDefaultIs24Points() throws {
        let h = try makeLoupe()
        XCTAssertTrue(h.session.edit.healSpots.isEmpty, "fresh photo: no spot history")
        XCTAssertEqual(h.session.lastHealSizePoints, 24, accuracy: 1e-12,
                       "610: the default preset is 24 pt (was 40)")

        h.session.healTool = true
        h.loupe.zoomToFit()
        CropUITestSupport.pump(0.05)
        let shortEdgePoints = try XCTUnwrap(h.session.healPhotoShortEdgePoints?())
        let spot = try XCTUnwrap(h.loupe.addHealSpot(atViewPoint: centre(h.loupe)))
        let written = spot.radius * shortEdgePoints
        print(String(format: "HEAL610 DEFAULT shortPt=%.1f radius=%.5f written=%.2f pt",
                     shortEdgePoints, spot.radius, written))
        XCTAssertEqual(written, 24, accuracy: 0.5,
                       "610: one click must write the 24 pt default (putting 40 back turns this red)")
    }
}
