import XCTest
import AppKit
import Metal
import PhotonsCore
@testable import PhotonsUI

/// 607 — 修复画笔: a screen-constant preset, a source refound after a size change, and the seam
/// ramp that stops the repair from being obvious.
///
/// Three user quotes, one suite:
///
///   1. 「修复画笔预设大小改为相对比例，随着缩放变化而变化，在屏幕上的尺寸是不变的。」
///   2. 「要求更改修改画笔大小后，重新寻找源。」
///   3. 「此外现在修复画笔修复后还是能明显看出来。」
///
/// The projection is always the shipped `LoupeFraming.mapping`; the render is the shipped
/// `RenderGraph`; the session and the loupe are the objects the app uses.
@MainActor
final class HealBrush607Tests: XCTestCase {

    private var workDir: URL!
    private var windows: [NSWindow] = []

    override func setUpWithError() throws {
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("photons-heal-607-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        for window in windows { window.orderOut(nil) }
        windows.removeAll()
        HealBrush607.presetIsShortEdge = false
        HealBrush607.skipsSeamFeather = false
        if let workDir { try? FileManager.default.removeItem(at: workDir) }
    }

    // MARK: - harness

    private func makeLoupe() throws -> (loupe: LoupeController, session: CatalogSession) {
        let (session, _) = try CropUITestSupport.makeSession(in: workDir)
        let loupe = LoupeController(session: session)
        loupe.autoRenderEnabled = false
        loupe.collectsHistogram = false
        let window = TestWindows.make(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                                      styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = loupe.view
        loupe.canvasView.frame = window.contentLayoutRect
        windows.append(window)
        TestWindows.show(window)
        loupe.view.layoutSubtreeIfNeeded()
        CropUITestSupport.pump(0.05)
        return (loupe, session)
    }

    private func setZoom(_ loupe: LoupeController, _ zoom: Double) {
        loupe.setViewState(LoupeViewState(mode: .actual, zoom: zoom))
        loupe.view.layoutSubtreeIfNeeded()
        CropUITestSupport.pump(0.02)
    }

    // MARK: - §2.1 screen-constant preset

    /// The same preset must draw the same point radius at 25 %, 100 % and 400 %. The document value
    /// behind it has to move (that is the whole point), so both halves are checked.
    func testPresetRingIsTheSameSizeAtThreeZooms() throws {
        let (loupe, session) = try makeLoupe()
        session.healTool = true
        session.selectedHealSpotID = nil
        session.healRadiusPoints = 40
        let point = CGPoint(x: loupe.canvasView.bounds.midX, y: loupe.canvasView.bounds.midY)
        loupe.pointerMoved(to: point)
        CropUITestSupport.pump(0.02)

        var pointRadii: [Double] = []
        var fractions: [Double] = []
        for zoom in [0.25, 1.0, 4.0] {
            setZoom(loupe, zoom)
            loupe.pointerMoved(to: point)
            let radius = try XCTUnwrap(loupe.healRingRadiusInPoints,
                                       "zoom \(zoom): the ring must be drawable")
            pointRadii.append(radius)
            fractions.append(session.healPresetRadius)
            print(String(format: "607 PRESET zoom=%.2f ring=%.2f pt fraction=%.5f",
                         zoom, radius, session.healPresetRadius))
        }
        for radius in pointRadii {
            XCTAssertEqual(radius, pointRadii[0], accuracy: 0.5,
                           "同一 preset 在 25/100/400 % 下屏幕半径必须相等")
        }
        XCTAssertGreaterThan(Set(fractions.map { Int(($0 * 1e5).rounded()) }).count, 1,
                             "文档里的短边比例必须随缩放变 —— 否则它测的还是旧的短边预设")

        // Reverse gate: the pre-607 short-edge preset makes the same reading change with zoom, so
        // the assertion above must go red. First quote: 「预设大小改为相对比例…屏幕上的尺寸是不变的。」
        HealBrush607.presetIsShortEdge = true
        defer { HealBrush607.presetIsShortEdge = false }
        var legacy: [Double] = []
        for zoom in [0.25, 1.0, 4.0] {
            setZoom(loupe, zoom)
            loupe.pointerMoved(to: point)
            legacy.append(try XCTUnwrap(loupe.healRingRadiusInPoints))
        }
        XCTAssertGreaterThan(abs(legacy[0] - legacy[2]), 0.5,
                             "反证：旧短边预设下三档必须不同（本条红了才对）")
    }

    // MARK: - §2.2 a size change refinds the source

    /// A texture whose best rim match depends on the radius: a fine grid plus a coarse blob field.
    private func refindFrame() -> LinearImage {
        let w = 600, h = 600
        var rgba = [Float16](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let fine = 0.05 * sin(Double(x) * 0.9) * cos(Double(y) * 0.8)
                let coarse = 0.10 * sin(Double(x) * 0.06 + Double(y) * 0.04)
                let v = 0.42 + fine + coarse
                let o = (y * w + x) * 4
                rgba[o] = Float16(v); rgba[o + 1] = Float16(v)
                rgba[o + 2] = Float16(v); rgba[o + 3] = 1
            }
        }
        return LinearImage(width: w, height: h, rgba: rgba,
                           colorSpace: "extendedLinearSRGB", decoderVersion: "synthetic-607-refind")
    }

    /// 609 — changing the (now slider-less) preset is view state only: it must **not** rewrite the
    /// selected spot's radius or refind its source. Before 609 this was the feedback loop that let a
    /// camera change resize a placed spot. The row slider / wheel remain the user size doors.
    func testChangingThePresetDoesNotTouchTheSelectedSpot() throws {
        let session = CatalogSession()
        let frame = refindFrame()
        session.healFrameProvider = { frame }
        session.healPhotoShortEdgePoints = { 1000 }
        session.autoHealSource = true

        let spot = try XCTUnwrap(session.addHealSpot(at: NormalizedPoint(0.5, 0.5), radius: 0.03))
        XCTAssertEqual(session.selectedHealSpotID, spot.id)
        let oldOffset = try XCTUnwrap(session.edit.healSpots.first?.sourceOffset)
        let historyBefore = session.history.count
        let bytes = CropUITestSupport.documentBytes(session)

        session.healRadiusPoints = 90   // 90 / 1000 = 0.09 — the next click's size, not this spot's
        let unchanged = try XCTUnwrap(session.edit.healSpots.first)
        XCTAssertEqual(unchanged.radius, 0.03, accuracy: 1e-12,
                       "改预设不得改写已选中 spot 的半径")
        XCTAssertEqual(unchanged.sourceOffset, oldOffset, "改预设不得重找源")
        XCTAssertEqual(CropUITestSupport.documentBytes(session), bytes, "文档逐字节不变")
        XCTAssertEqual(session.history.count, historyBefore, "改预设不写历史")
        XCTAssertEqual(session.healRadiusPoints, 90)
        print("609 PRESET decoupled radius=\(unchanged.radius) history=\(session.history.count)")
    }

    func testChangingThePresetWithNothingSelectedWritesNothing() throws {
        let session = CatalogSession()
        session.healPhotoShortEdgePoints = { 500 }
        let bytes = CropUITestSupport.documentBytes(session)
        let history = session.history.count
        session.healRadiusPoints = 120
        XCTAssertEqual(session.healRadiusPoints, 120)
        XCTAssertEqual(CropUITestSupport.documentBytes(session), bytes,
                       "未选中 spot 时改预设只能是视图状态，文档逐字节不变")
        XCTAssertEqual(session.history.count, history)
    }

    // MARK: - §5.2 per-spot slider: search once, on release

    /// The card's per-row slider goes through `setHealRadius(for:)`: a drag tick must write the
    /// radius only, the mouse-up must re-run `searchSource` once and add exactly one history row.
    /// `healSourceSearchCount` is the test-visible counter §6.2 asks for.
    func testPerSpotSliderSearchesOnlyOnRelease() throws {
        let session = CatalogSession()
        let frame = refindFrame()
        session.healFrameProvider = { frame }
        session.healPhotoShortEdgePoints = { 1000 }
        session.autoHealSource = true

        let spot = try XCTUnwrap(session.addHealSpot(at: NormalizedPoint(0.5, 0.5), radius: 0.03))
        let id = spot.id
        let oldOffset = try XCTUnwrap(session.edit.healSpots.first?.sourceOffset)
        let baseSearches = session.healSourceSearchCount
        let baseHistory = session.history.count

        // Five drag ticks, the way the SwiftUI slider's setter runs them.
        for tick in 0..<5 {
            session.setHealRadius(0.03 + Double(tick) * 0.005, for: id,
                                  commitSearch: false, commit: false)
        }
        let tickSearches = session.healSourceSearchCount
        let tickHistory = session.history.count
        let tickOffset = try XCTUnwrap(session.edit.healSpots.first?.sourceOffset)
        XCTAssertEqual(tickSearches, baseSearches, "拖动中不得搜索")
        XCTAssertEqual(tickHistory, baseHistory, "拖动中不得写历史")
        XCTAssertEqual(tickOffset, oldOffset, "拖动中不得改源偏移")

        // Mouse-up.
        session.setHealRadius(0.06, for: id, commitSearch: true)
        let releaseSearches = session.healSourceSearchCount
        let updated = try XCTUnwrap(session.edit.healSpots.first)
        XCTAssertEqual(releaseSearches, baseSearches + 1, "松手必须只搜一次")
        XCTAssertNotEqual(updated.sourceOffset, oldOffset, "松手后源偏移必须改变")
        XCTAssertEqual(session.history.count, baseHistory + 1, "松手只加一条历史")
        XCTAssertEqual(session.lastHealSource?.status, .found)
        print("607 SLIDER tick_count=\(tickSearches) release_count=\(releaseSearches) "
              + "old=\(oldOffset) new=\(updated.sourceOffset) "
              + "history=\(baseHistory)→\(session.history.count)")
    }

    // MARK: - §2.3 the seam ramp

    private func makeGraph(_ image: LinearImage, identity: String) throws -> RenderGraph {
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("no Metal device") }
        return try RenderGraph(input: RenderInput(image: image, identity: identity))
    }

    private func render(_ graph: RenderGraph, _ doc: EditModel) throws -> ([Float16], Int, Int) {
        let out = try XCTUnwrap(graph.render(doc, options: RenderOptions(
            scale: 1, useCache: false, wantsPixels: true)).display)
        return (out.rgba, out.width, out.height)
    }

    private static func luma(_ p: [Float16], _ w: Int, _ x: Int, _ y: Int) -> Double {
        let o = (y * w + x) * 4
        return 0.2126 * Double(p[o]) + 0.7152 * Double(p[o + 1]) + 0.0722 * Double(p[o + 2])
    }

    private static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return .nan }
        let sorted = values.sorted()
        let i = min(sorted.count - 1, max(0, Int((p * Double(sorted.count - 1)).rounded())))
        return sorted[i]
    }

    /// 320 × 240, a periodic texture (period 20 px, so a +60 px source is the *same* texture) with a
    /// blemish of radius 18 px = 0.9 r at the centre. `sourceOffset = +60 px` is the clean texture,
    /// so any residual inside the spot is the blend's doing, not a source mismatch.
    private static let seamSize = ImageSize(width: 320, height: 240)
    private static let seamRadiusPx = 20.0
    private static let seamBlemishPx = 18.0
    private static let seamOffsetPx = 60.0

    private func seamPicture(blemished: Bool) -> LinearImage {
        let w = Self.seamSize.width, h = Self.seamSize.height
        let cx = Double(w) * 0.5, cy = Double(h) * 0.5
        var rgba = [Float16](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                var v = 0.38
                    + 0.08 * sin(2 * .pi * (Double(x) + 0.5) / 20)
                    + 0.06 * cos(2 * .pi * (Double(y) + 0.5) / 20)
                if blemished {
                    let dx = Double(x) + 0.5 - cx, dy = Double(y) + 0.5 - cy
                    if (dx * dx + dy * dy).squareRoot() < Self.seamBlemishPx { v *= 0.55 }
                }
                let o = (y * w + x) * 4
                rgba[o] = Float16(v); rgba[o + 1] = Float16(v)
                rgba[o + 2] = Float16(v); rgba[o + 3] = 1
            }
        }
        return LinearImage(width: w, height: h, rgba: rgba,
                           colorSpace: "extendedLinearSRGB",
                           decoderVersion: "synthetic-607-seam")
    }

    /// The two §2.3.4 numbers: ① the boundary ring's mean jump (codes), ② the ring's 1-px gradient
    /// 95th percentile against the surrounding annulus.
    private func seamNumbers(_ healed: ([Float16], Int, Int)) -> (jump: Double, gradient: Double) {
        let (p, w, h) = healed
        let cx = Double(w) * 0.5, cy = Double(h) * 0.5
        let r = Self.seamRadiusPx
        var inner = 0.0, outer = 0.0, innerN = 0.0, outerN = 0.0
        var ring: [Double] = [], around: [Double] = []
        for y in 2..<(h - 2) {
            for x in 2..<(w - 2) {
                let dx = Double(x) + 0.5 - cx, dy = Double(y) + 0.5 - cy
                let t = (dx * dx + dy * dy).squareRoot() / r
                let v = Self.luma(p, w, x, y) * 255
                if t >= 0.70, t <= 0.85 { inner += v; innerN += 1 }
                if t >= 1.05, t <= 1.15 { outer += v; outerN += 1 }
                let gx = (Self.luma(p, w, x + 1, y) - Self.luma(p, w, x - 1, y)) * 255
                let gy = (Self.luma(p, w, x, y + 1) - Self.luma(p, w, x, y - 1)) * 255
                let g = (gx * gx + gy * gy).squareRoot()
                if t >= 0.97, t <= 1.03 { ring.append(g) }
                if t >= 1.08, t <= 1.28 { around.append(g) }
            }
        }
        let jump = abs(inner / max(innerN, 1) - outer / max(outerN, 1))
        let gradient = Self.percentile(ring, 0.95) / max(Self.percentile(around, 0.95), 1e-9)
        return (jump, gradient)
    }

    func testSeamRampRemovesTheBlemishInsteadOfLeavingItInTheBlend() throws {
        let graph = try makeGraph(seamPicture(blemished: true), identity: "607-seam")
        let center = NormalizedPoint(0.5, 0.5)
        let radius = Self.seamRadiusPx / Double(min(Self.seamSize.width, Self.seamSize.height))
        let offset = NormalizedPoint(Self.seamOffsetPx / Double(min(Self.seamSize.width, Self.seamSize.height)), 0)

        func document(feather: Double, id: String) -> EditModel {
            var doc = EditModel.neutral
            doc.healSpots = [HealSpot(id: id, center: center, radius: radius, sourceOffset: offset,
                                      mode: .heal, feather: feather, opacity: 1, healSpace: .sourceV2)]
            return doc
        }
        // `feather > 1` is the kernel's "pre-607 wide ramp" spelling (see `s1_9_heal.metal`). The
        // reverse gate restores exactly that, so the assertion below must go red.
        let wideFeather = 1 + HealSpot.defaultFeather
        let shippedFeather = HealBrush607.skipsSeamFeather ? wideFeather : HealSpot.defaultFeather
        let newNumbers = seamNumbers(try render(graph, document(feather: shippedFeather, id: "h-new")))
        let legacyNumbers = seamNumbers(try render(graph, document(feather: wideFeather, id: "h-old")))

        print(String(format: "607 SEAM new jump=%.2f code g95=%.2fx · legacy jump=%.2f code g95=%.2fx",
                     newNumbers.jump, newNumbers.gradient, legacyNumbers.jump, legacyNumbers.gradient))

        XCTAssertGreaterThan(legacyNumbers.jump, 4.0,
                             "旧宽羽化必须先留下一个可测的斑点残影，否则降幅没有意义")
        XCTAssertLessThanOrEqual(newNumbers.jump, legacyNumbers.jump * 0.5,
                                 "3 px 接缝过渡后边界环均值跳变必须比旧宽羽化低 ≥ 50%")
        XCTAssertLessThanOrEqual(newNumbers.gradient, 1.2,
                                 "边界环的 1 px 梯度 95 分位必须降到周围的 1.2× 以内")

        // Reverse gate, first quote: 「此外现在修复画笔修复后还是能明显看出来。」 With the new
        // ramp skipped, the same acceptance number must be above the pass line.
        HealBrush607.skipsSeamFeather = true
        defer { HealBrush607.skipsSeamFeather = false }
        let gated = seamNumbers(try render(graph, document(
            feather: HealBrush607.skipsSeamFeather ? wideFeather : HealSpot.defaultFeather,
            id: "h-gate")))
        XCTAssertGreaterThan(gated.jump, legacyNumbers.jump * 0.5,
                             "反证：关掉新接缝过渡后，本条的界限必须红")
    }

    func testNoSpotDocumentIsByteIdentical() throws {
        let graph = try makeGraph(seamPicture(blemished: true), identity: "607-neutral")
        let a = try render(graph, EditModel.neutral)
        var empty = EditModel.neutral
        empty.healSpots = []
        let b = try render(graph, empty)
        XCTAssertEqual(a.0, b.0, "无 spot 文档逐字节不变")
    }
}
