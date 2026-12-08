import XCTest
import AppKit
import Metal
import PhotonsCore
@testable import PhotonsUI

/// 610 — the heal brush's three user reports, on the shipped objects and a real window:
///
///   1. **落点与点击不符** — **six** states (fit / 100 % / 400 % / 裁切 / keystone 0.15 / shear 0.2)
///      × three canvas points. The expected source pixel is computed by an **independent** CPU
///      oracle transcribed from `s0_geometry.metal` (crop → straighten/flip → keystone 3×3 →
///      quarter-turn → source). It deliberately does **not** call `LoupeMapping.sourcePoint` /
///      `FrameTransform.viewPointToSource`; the product mapping is the object under test. The real
///      RAW is `Tests/Fixtures/small-rggb.dng`; the window is a real `NSWindow`, and the clicks go
///      through `LoupeController.addHealSpot(atViewPoint:)`, the same door
///      `LoupeCanvasView.mouseDown` uses. The ring's centre must be the click point.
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

    /// A real RAW: the user's `PHOTONS_TEST_RAW` when the environment names it (the 60 MP
    /// `L1030433.dng`), otherwise the committed 1020² DNG. The environment file is decoded at
    /// 0.125 and that rung is used as the source for this arithmetic test (so the fixture stays
    /// fast and the 60 MP decode does not allocate 480 MB); the mapping under test is the same
    /// walk at every rung.
    private static func rawFixture() throws -> (image: LinearImage, decodeScale: Double) {
        if let path = ProcessInfo.processInfo.environment["PHOTONS_TEST_RAW"],
           FileManager.default.fileExists(atPath: path) {
            let image = try RAWDecoder().decode(URL(fileURLWithPath: path),
                                                options: DecodeOptions(decoderVersion: nil,
                                                                       scale: 0.125))
                .oriented()
            return (image, 1)
        }
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // PhotonsUITests
            .deletingLastPathComponent()   // Tests
        let url = root.appendingPathComponent("Fixtures/small-rggb.dng")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("missing Tests/Fixtures/small-rggb.dng")
        }
        return (try RAWDecoder().decode(url,
                                        options: DecodeOptions(decoderVersion: nil, scale: 1))
            .oriented(), 1)
    }

    private struct Harness {
        let loupe: LoupeController
        let session: CatalogSession
        let window: NSWindow
        let image: LinearImage
        let decodeScale: Double
    }

    private func makeLoupe() throws -> Harness {
        _ = NSApplication.shared
        let fixture = try Self.rawFixture()
        let image = fixture.image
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
        loupe.installDecodedRungForTesting(image, scale: fixture.decodeScale)
        loupe.publishIngestedSourceForTesting(
            rung: ImageSize(width: image.width, height: image.height),
            decodeScale: fixture.decodeScale)
        CropUITestSupport.pump(0.05)
        return Harness(loupe: loupe, session: session, window: window, image: image,
                       decodeScale: fixture.decodeScale)
    }

    private func centre(_ loupe: LoupeController) -> CGPoint {
        CGPoint(x: loupe.canvasView.bounds.midX, y: loupe.canvasView.bounds.midY)
    }

    private func setActualZoom(_ loupe: LoupeController, _ zoom: Double) {
        loupe.zoom(to: zoom, aroundView: centre(loupe))
        CropUITestSupport.pump(0.05)
    }

    // MARK: - independent S0 oracle

    private static func unturn(_ p: (x: Double, y: Double), turns: Int) -> (x: Double, y: Double) {
        switch ((turns % 4) + 4) % 4 {
        case 1: return (p.y, 1 - p.x)
        case 2: return (1 - p.x, 1 - p.y)
        case 3: return (1 - p.y, p.x)
        default: return p
        }
    }

    /// A direct transcription of `s0_geometry.metal`'s sampling walk. The product's
    /// `LoupeMapping.sourcePoint` is **not** used — the mapping is the object under test.
    ///
    /// `includePerspective: false` is the reverse gate: it keeps crop + straighten + flip and drops
    /// the keystone/shear 3×3, so the keystone/shear states must move by far more than 2 px.
    private func s0Source(_ view: CGPoint, mapping: LoupeMapping, edit: EditModel,
                          backingScale: Double, includePerspective: Bool = true)
        throws -> (x: Double, y: Double) {
        let tf = try XCTUnwrap(mapping.transform)
        let turns = edit.geometry.quarterTurns
        let oriented = tf.source                       // turned full-resolution source
        let crop = tf.crop
        let role = tf.canvasRole

        let pc: PerspectiveCanvas?
        if includePerspective, edit.geometry.cropSpace == .canvas {
            let document = CropMath.documentCanvas(
                source: oriented,
                straightenDegrees: edit.geometry.straightenDegrees,
                perspective: edit.geometry.perspective)
            pc = CropMath.canvasCrop(document: document, crop: crop)
        } else if includePerspective,
                  let perspective = edit.geometry.perspective, perspective.hasWarp {
            pc = CropMath.perspectiveCanvas(
                crop: crop, in: oriented,
                straightenDegrees: edit.geometry.straightenDegrees,
                perspective: perspective)
        } else {
            pc = nil
        }

        let framePixels: (width: Double, height: Double)
        if let pc {
            framePixels = (pc.extent.width, pc.extent.height)
        } else {
            let size = CropMath.outputSize(crop, in: oriented, allowsOutsideSource: true)
            framePixels = (Double(size.width), Double(size.height))
        }
        let frameSizePx = (width: framePixels.width * tf.imageScale,
                           height: framePixels.height * tf.imageScale)

        // S0's `p.f.zw`: the frame's place in content pixels. `.document` sits centred in the AABB
        // (`inset`), `.export` starts at the camera window.
        let frameOrigin: (x: Double, y: Double)
        if pc == nil && role == .document {
            let insetX = (Double(tf.canvasS3.width) - framePixels.width) / 2
            let insetY = (Double(tf.canvasS3.height) - framePixels.height) / 2
            frameOrigin = (-insetX * tf.imageScale, -insetY * tf.imageScale)
        } else {
            frameOrigin = (tf.windowInS3.x * tf.imageScale, tf.windowInS3.y * tf.imageScale)
        }

        let canvasPx = (x: Double(view.x) * backingScale, y: Double(view.y) * backingScale)
        let local = (x: canvasPx.x - tf.origin.x, y: canvasPx.y - tf.origin.y)
        let framePx = (x: local.x + frameOrigin.x, y: local.y + frameOrigin.y)
        let uv = (x: framePx.x / frameSizePx.width, y: framePx.y / frameSizePx.height)

        var cropped: (x: Double, y: Double)
        if let pc {
            // The perspective path hands S0 `p.c = identity`; the 3×3 is `p.h`, i.e. `sampling`.
            cropped = PerspectiveMap.apply(pc.sampling, x: uv.x, y: uv.y)
        } else if edit.geometry.straightenDegrees == 0 {
            cropped = (crop.left + uv.x * crop.width, crop.top + uv.y * crop.height)
            if edit.geometry.flipHorizontal { cropped.x = 1 - cropped.x }
            if edit.geometry.flipVertical { cropped.y = 1 - cropped.y }
        } else {
            var photo = (x: crop.left + uv.x * crop.width, y: crop.top + uv.y * crop.height)
            if edit.geometry.flipHorizontal { photo.x = 1 - photo.x }
            if edit.geometry.flipVertical { photo.y = 1 - photo.y }
            let px = (x: photo.x * Double(oriented.width), y: photo.y * Double(oriented.height))
            let pivot = (x: Double(oriented.width) / 2, y: Double(oriented.height) / 2)
            let radians = edit.geometry.straightenDegrees * .pi / 180
            let c = cos(radians), s = sin(radians)
            let dx = px.x - pivot.x, dy = px.y - pivot.y
            cropped = ((dx * c - dy * s + pivot.x) / Double(oriented.width),
                       (dx * s + dy * c + pivot.y) / Double(oriented.height))
        }
        return Self.unturn(cropped, turns: turns)
    }

    private func rawSourceSize(_ session: CatalogSession) throws -> ImageSize {
        try XCTUnwrap(session.ingestedSourceFrame?.size)
    }

    // MARK: - 1. the spot lands where the user clicked

    func testTheSpotLandsWhereTheUserClicked() throws {
        let h = try makeLoupe()
        h.session.healTool = true
        h.session.setHealRadiusPoints(24, reselectSource: false)

        // keystone strength 0.15 (the slider is −71.428… = 0.15 / 0.21 × 100), shear coefficient 0.2.
        let keystone = PerspectiveMap(vertical: -0.15 * 100 / 0.21, horizontal: 0)
        XCTAssertEqual(keystone.verticalStrength, 0.15, accuracy: 1e-12)
        XCTAssertEqual(PerspectiveMap(vertical: 0, horizontal: 0, shear: 0.2).shear, 0.2)

        let states: [(String, GeometryGroup, () -> Void)] = [
            ("fit", EditModel.neutral.geometry, {}),
            ("100%", EditModel.neutral.geometry, { self.setActualZoom(h.loupe, 1) }),
            ("400%", EditModel.neutral.geometry, { self.setActualZoom(h.loupe, 4) }),
            ("裁切", EditModel.neutral.geometry, {
                h.loupe.zoomToFit()
                CropUITestSupport.pump(0.05)
                XCTAssertTrue(h.loupe.beginCropTool())
                CropUITestSupport.pump(0.05)
            }),
            ("keystone 0.15",
             GeometryGroup(crop: .full, perspectiveVertical: keystone.vertical), {
                 _ = h.loupe.setCropWorkspaceActive(false)
                 h.loupe.zoomToFit()
                 CropUITestSupport.pump(0.05)
             }),
            ("shear 0.2",
             GeometryGroup(crop: .full, perspectiveShear: 0.2), {
                 _ = h.loupe.setCropWorkspaceActive(false)
                 h.loupe.zoomToFit()
                 CropUITestSupport.pump(0.05)
             }),
        ]
        // Fractions of the canvas: all three are inside the picture in every state on a square RAW.
        let fractions: [CGPoint] = [CGPoint(x: 0.40, y: 0.45),
                                    CGPoint(x: 0.50, y: 0.55),
                                    CGPoint(x: 0.60, y: 0.35)]

        let raw = try rawSourceSize(h.session)
        // §5.1③ — both are per-channel radial maps about the optical/source axis, so they are the
        // identity at the centre and must not be applied twice to a centre point. They are shown
        // here so the table states their enabling, not silently omits them.
        print("HEAL610 OPTICS caRed=\(h.session.edit.optics.caRed) "
              + "caBlue=\(h.session.edit.optics.caBlue) lensPlane=none (test frame)")
        var rows: [String] = []
        var worst = 0.0
        for (name, geometry, apply) in states {
            apply()
            // Exiting 裁切 can restore the document geometry, so the state's geometry is written
            // **after** the state's own setup, not before it.
            h.session.applyEdit { $0.geometry = geometry; $0.healSpots = [] }
            h.session.selectedHealSpotID = nil
            CropUITestSupport.pump(0.05)
            let framing = try XCTUnwrap(h.loupe.framing())
            let mapping = framing.mapping(of: h.loupe.viewState)
            let scale = h.loupe.backingScale
            let bounds = h.loupe.canvasView.bounds

            for fraction in fractions {
                let view = CGPoint(x: bounds.width * fraction.x, y: bounds.height * fraction.y)
                let expectedNorm = try s0Source(view, mapping: mapping, edit: h.session.edit,
                                                backingScale: scale)
                let expected = (x: expectedNorm.x * Double(raw.width),
                                y: expectedNorm.y * Double(raw.height))
                let spot = try XCTUnwrap(h.loupe.addHealSpot(atViewPoint: view))
                let landed = (x: spot.center.x * Double(raw.width),
                              y: spot.center.y * Double(raw.height))
                let dx = abs(landed.x - expected.x), dy = abs(landed.y - expected.y)
                worst = max(worst, dx, dy)
                let ring = h.loupe.canvasView.brushRing.ringCenter
                let ringDx = abs(ring.x - view.x), ringDy = abs(ring.y - view.y)
                rows.append(String(format: "%@ view=(%.1f,%.1f) photo=(%.2f,%.2f) "
                                   + "landed=(%.2f,%.2f) d=(%.2f,%.2f) ring=(%.1f,%.1f) ringD=(%.2f,%.2f)",
                                   name, view.x, view.y, expected.x, expected.y,
                                   landed.x, landed.y, dx, dy, ring.x, ring.y, ringDx, ringDy))
                XCTAssertLessThanOrEqual(dx, 2, "\(name): 落点 x 差 \(dx) px > 2 px — \(rows.last!)")
                XCTAssertLessThanOrEqual(dy, 2, "\(name): 落点 y 差 \(dy) px > 2 px — \(rows.last!)")
                XCTAssertLessThanOrEqual(ringDx, 1, "\(name): 环心 x 与点击差 \(ringDx) pt — \(rows.last!)")
                XCTAssertLessThanOrEqual(ringDy, 1, "\(name): 环心 y 与点击差 \(ringDy) pt — \(rows.last!)")

                // §5.3 reverse evidence: the simplified (crop + straighten only) inverse is what the
                // keystone/shear states would use if the 3×3 were missing. It must be > 2 px off.
                if name.hasPrefix("keystone") || name.hasPrefix("shear") {
                    let simplifiedNorm = try s0Source(view, mapping: mapping, edit: h.session.edit,
                                                      backingScale: scale, includePerspective: false)
                    let simplified = (x: simplifiedNorm.x * Double(raw.width),
                                      y: simplifiedNorm.y * Double(raw.height))
                    let simplifiedMiss = max(abs(simplified.x - expected.x),
                                             abs(simplified.y - expected.y))
                    XCTAssertGreaterThan(simplifiedMiss, 2,
                                         "\(name): 简化逆映射（漏 keystone 3×3）必须 >2 px 红，实测 \(simplifiedMiss)")
                    rows.append(String(format: "%@ simplified-miss=%.2f px", name, simplifiedMiss))
                }
            }
        }
        for row in rows { print("HEAL610 PLACEMENT \(row)") }
        print(String(format: "HEAL610 PLACEMENT worst=%.3f px over %d states × 3 points",
                     worst, states.count))
    }

    // MARK: - 6.2 an existing spot's source area is zoom-independent

    /// The source-space heal mask at this document: the S1.9 output (before S0) against the same
    /// document with no spot. This is a **render**, not a struct comparison; S1.9 runs on the source
    /// grid, so its area must be the same at every camera zoom.
    private func sourceHealArea(_ graph: RenderGraph, edit: EditModel) throws -> Int {
        var options = RenderOptions(scale: 1, useCache: false, wantsPixels: true,
                                    stopBefore: .geometry)
        options.useCache = false
        var plain = edit
        plain.healSpots = []
        let healed = try XCTUnwrap(graph.render(edit, options: options).display)
        let baseline = try XCTUnwrap(graph.render(plain, options: options).display)
        XCTAssertEqual(healed.width, baseline.width)
        XCTAssertEqual(healed.height, baseline.height)
        var changed = 0
        for y in 0..<min(healed.height, baseline.height) {
            for x in 0..<min(healed.width, baseline.width) {
                let o = (y * healed.width + x) * 4
                var differs = false
                for c in 0..<3 where abs(Double(healed.rgba[o + c])
                                         - Double(baseline.rgba[o + c])) > 1e-4 {
                    differs = true
                }
                if differs { changed += 1 }
            }
        }
        return changed
    }

    func testAnExistingSpotKeepsItsSourceAreaAcrossZoom() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        let h = try makeLoupe()
        let graph = try RenderGraph(input: RenderInput(image: h.image, identity: "610-zoom-area"))
        h.session.healTool = true
        h.session.healMode = .clone
        h.session.autoHealSource = false
        h.session.setHealRadiusPoints(24, reselectSource: false)

        setActualZoom(h.loupe, 1)
        h.session.selectedHealSpotID = nil
        let spot = try XCTUnwrap(h.loupe.addHealSpot(atViewPoint: centre(h.loupe)))
        let radius = spot.radius
        let center = spot.center
        h.session.selectedHealSpotID = spot.id
        h.loupe.pointerMoved(to: centre(h.loupe))

        var areas: [Double: Int] = [:]
        var diameters: [Double: Double] = [:]
        for zoom in [1.0, 4.0, 0.25] {
            setActualZoom(h.loupe, zoom)
            h.loupe.pointerMoved(to: centre(h.loupe))
            h.loupe.refreshHealRing()
            CropUITestSupport.pump(0.01)
            let current = try XCTUnwrap(h.session.edit.healSpots.first { $0.id == spot.id })
            XCTAssertEqual(current.radius, radius, accuracy: 1e-12, "zooming must not rewrite the spot")
            XCTAssertEqual(current.center, center, "zooming must not move the spot")
            let area = try sourceHealArea(graph, edit: h.session.edit)
            let diameter = Double(h.loupe.canvasView.brushRing.ringDiameter)
            areas[zoom] = area
            diameters[zoom] = diameter
            print(String(format: "HEAL610 ZOOM zoom=%.2f sourceArea=%d px² ringDiameter=%.2f pt",
                         zoom, area, diameter))
        }

        let a1 = try XCTUnwrap(areas[1.0])
        XCTAssertEqual(try XCTUnwrap(areas[4.0]), a1, accuracy: 1,
                       "400 %: source-space mask area must be unchanged")
        XCTAssertEqual(try XCTUnwrap(areas[0.25]), a1, accuracy: 1,
                       "25 %: source-space mask area must be unchanged")

        let d1 = try XCTUnwrap(diameters[1.0])
        for zoom in [4.0, 0.25] {
            let d = try XCTUnwrap(diameters[zoom])
            let ratio = d / d1
            print(String(format: "HEAL610 ZOOM ratio zoom=%.2f ring=%.4f (want %.4f)", zoom, ratio, zoom))
            XCTAssertEqual(ratio, zoom, accuracy: 0.02,
                           "610: the ring is the same source circle, so its screen radius scales with zoom")
        }

        // Reverse gate: reading the preset (`lastHealSizePoints`) instead of the selected spot's
        // radius makes the ring a constant number of points — the symptom in the report.
        HealBrush607.ringUsesPreset = true
        defer { HealBrush607.ringUsesPreset = false }
        setActualZoom(h.loupe, 4)
        h.loupe.pointerMoved(to: centre(h.loupe))
        h.loupe.refreshHealRing()
        let presetAt400 = Double(h.loupe.canvasView.brushRing.ringDiameter)
        setActualZoom(h.loupe, 0.25)
        h.loupe.pointerMoved(to: centre(h.loupe))
        h.loupe.refreshHealRing()
        let presetAt25 = Double(h.loupe.canvasView.brushRing.ringDiameter)
        let presetRatio = presetAt25 / presetAt400
        print(String(format: "HEAL610 ZOOM gate d400=%.2f pt d25=%.2f pt ratio=%.3f",
                     presetAt400, presetAt25, presetRatio))
        // The preset is 24 pt at every zoom (25 % is additionally capped at 150 photo px), so its
        // screen diameter does **not** follow the zoom the way the selected spot's source circle
        // does. That is the reverse gate: this ratio is far from 0.25.
        XCTAssertGreaterThan(abs(presetRatio - 0.25), 0.25,
                             "610 reverse gate: preset ring is NOT proportional to zoom")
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
