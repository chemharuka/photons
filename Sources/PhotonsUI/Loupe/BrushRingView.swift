import AppKit
import QuartzCore
import PhotonsCore

// MARK: - 611 · the source-space circle → S0 forward map

/// One place that turns a **source-space circle** into its image on the canvas, and the canvas
/// point back into the source. 611 asks for exactly this because a brush ring drawn as a screen
/// circle stops agreeing with the pixels the heal touches the moment S0 is not a similarity.
///
/// The geometry is **not re-derived here**. `FrameTransform` (the same value `RenderGraph.plan`
/// and the loupe's hit test use) owns crop → straighten → flip → quarter turn → keystone
/// (vertical/horizontal/shear/aspect). This type only adds the two radial sample terms that S0
/// applies *after* that walk — the file's DNG warp and the manual lateral CA — and then calls
/// `sourceToView` / `viewPointToSource`. Keeping the composition here means the landing point and
/// the ring use one arithmetic, not two slightly different ones.
///
/// The ring is the image of a source circle, sampled at `segments` points; a similarity (rotation,
/// mirror, quarter turn) naturally leaves it a circle, while a keystone/shear/aspect makes it an
/// ellipse/curve. No special case forces either answer.
struct HealSourceMapping {

    /// 64 points: the chord error of a circle of radius 1 is `1 − cos(π/64) ≈ 0.12 %`, below a
    /// device pixel at every shipped zoom; the cost is 64 matrix multiplies per pointer move.
    static let segmentCount = 64

    enum Channel {
        case red, green, blue

        func alpha(in optics: OpticsGroup) -> Double {
            switch self {
            case .red: return optics.caRed
            case .green: return 0
            case .blue: return optics.caBlue
            }
        }
    }

    let transform: FrameTransform
    /// View points → device pixels, exactly the divisor the controller uses everywhere else.
    let backingScale: Double
    /// The file's own lens profile, when the decode carried one. S0 warps only when
    /// `requiresOwnWarp`; the same predicate is applied here.
    let lensProfile: LensProfile?
    let optics: OpticsGroup
    let segments: Int

    init(transform: FrameTransform, backingScale: Double,
         lensProfile: LensProfile? = nil, optics: OpticsGroup = .identity,
         segments: Int = HealSourceMapping.segmentCount) {
        self.transform = transform
        self.backingScale = max(backingScale, 1e-9)
        self.lensProfile = lensProfile
        self.optics = optics
        self.segments = max(segments, 3)
    }

    // MARK: sizes / turns

    /// S1 **turned** source pixels — `FrameTransform.source` already has the quarter turn applied.
    private var turnedSize: SIMD2<Double> {
        SIMD2(Double(transform.source.width), Double(transform.source.height))
    }

    /// The file's own grid. S0's lens/CA arithmetic is written against `p.b.zw`, which is the raw
    /// decoded size (the odd quarter-turn swap is undone before the warp).
    private var rawSize: SIMD2<Double> {
        transform.quarterTurns % 2 == 0
            ? turnedSize
            : SIMD2(turnedSize.y, turnedSize.x)
    }

    private var turns: Int { transform.quarterTurns }

    // MARK: public walks

    /// View point → **turned** S1 source normalized point — the space `HealSpot.sourcePoint`
    /// consumes and the ring is drawn in. Green is the geometry reference (S0's CA leaves it at
    /// the unwarped radius); the red/blue shifts are per-channel and sub-pixel at the shipped
    /// ±0.005 travel.
    func turnedSourcePoint(forViewPoint point: CGPoint) -> NormalizedPoint? {
        let view = SIMD2(Double(point.x) * backingScale, Double(point.y) * backingScale)
        let turnedPx = transform.viewPointToSource(view)
        guard turnedPx.x.isFinite, turnedPx.y.isFinite else { return nil }
        let turnedNorm = NormalizedPoint(turnedPx.x / turnedSize.x,
                                         turnedPx.y / turnedSize.y)
        let raw = sampleSourcePixel(fromTurned: turnedNorm, channel: .green)
        let rawNorm = NormalizedPoint(raw.x / max(rawSize.x, 1e-9),
                                      raw.y / max(rawSize.y, 1e-9))
        let turned = HealSpot.turnedPoint(fromSource: rawNorm, quarterTurns: turns)
        return turned.x.isFinite && turned.y.isFinite ? turned : nil
    }

    /// **Turned** S1 source point → view point, through S0's forward walk.
    func viewPoint(forTurnedSourcePoint point: NormalizedPoint,
                   channel: Channel = .green) -> CGPoint? {
        guard let view = viewDevice(forTurnedSourcePoint: point, channel: channel) else {
            return nil
        }
        return CGPoint(x: view.x / backingScale, y: view.y / backingScale)
    }

    /// The source circle's image in **view points**. `center` is turned-source normalized and
    /// `radius` is a fraction of the S1 short edge (the document's `HealSpot.radius` unit).
    func ringPolygonInViewPoints(center: NormalizedPoint, radius: Double,
                                 channel: Channel = .green) -> [CGPoint] {
        ringPolygonInDevicePixels(center: center, radius: radius, channel: channel)
            .map { CGPoint(x: $0.x / backingScale, y: $0.y / backingScale) }
    }

    /// The same polygon in **device pixels** — the space `FrameTransform` speaks, and the space a
    /// rendered canvas' pixel centres live in.
    func ringPolygonInDevicePixels(center: NormalizedPoint, radius: Double,
                                   channel: Channel = .green) -> [SIMD2<Double>] {
        let shortEdge = Double(min(transform.source.width, transform.source.height))
        // The heal writes **source texels**; S0's bilinear sampler then mixes a changed texel with
        // its neighbours, so the changed canvas region extends about half a source pixel past the
        // mathematical rim. The 1.25-texel halo is the honest indicator of that footprint (and is
        // what makes the polygon contain every changed pixel rather than almost all of them).
        let halo = radius > 0 ? 1.25 : 0
        let radiusPx = max(radius, 0) * shortEdge + halo
        let centre = SIMD2(center.x * turnedSize.x, center.y * turnedSize.y)
        var points: [SIMD2<Double>] = []
        points.reserveCapacity(segments)
        for i in 0..<segments {
            let angle = 2 * Double.pi * Double(i) / Double(segments)
            let turnedPx = SIMD2(centre.x + radiusPx * cos(angle),
                                 centre.y + radiusPx * sin(angle))
            let turnedNorm = NormalizedPoint(turnedPx.x / max(turnedSize.x, 1e-9),
                                             turnedPx.y / max(turnedSize.y, 1e-9))
            guard let view = viewDevice(forTurnedSourcePoint: turnedNorm, channel: channel),
                  view.x.isFinite, view.y.isFinite else { return [] }
            points.append(view)
        }
        return points
    }

    // MARK: the S0 sample arithmetic, in Swift

    /// The sample pixel S0 reads for a canvas point: unturn → DNG warp → lateral CA.
    private func sampleSourcePixel(fromTurned point: NormalizedPoint,
                                   channel: Channel) -> SIMD2<Double> {
        let rawNorm = HealSpot.sourcePoint(fromTurned: point, quarterTurns: turns)
        var px = SIMD2(rawNorm.x * rawSize.x, rawNorm.y * rawSize.y)
        px = lensWarp(px, plane: plane(for: channel))
        px = caWarp(px, alpha: channel.alpha(in: optics))
        return px
    }

    /// The inverse of `sampleSourcePixel`: where a source pixel at `point` is shown.
    private func viewDevice(forTurnedSourcePoint point: NormalizedPoint,
                            channel: Channel) -> SIMD2<Double>? {
        let rawNorm = HealSpot.sourcePoint(fromTurned: point, quarterTurns: turns)
        var px = SIMD2(rawNorm.x * rawSize.x, rawNorm.y * rawSize.y)
        px = caUnwarp(px, alpha: channel.alpha(in: optics))
        px = lensUnwarp(px, plane: plane(for: channel))
        let back = NormalizedPoint(px.x / max(rawSize.x, 1e-9),
                                   px.y / max(rawSize.y, 1e-9))
        let turned = HealSpot.turnedPoint(fromSource: back, quarterTurns: turns)
        let turnedPx = SIMD2(turned.x * turnedSize.x, turned.y * turnedSize.y)
        let view = transform.sourceToView(turnedPx)
        return view.x.isFinite && view.y.isFinite ? view : nil
    }

    // MARK: lens (097) — the same even-power radial polynomial as s0_geometry.metal

    private var activeLensPlanes: [LensWarpPlane]? {
        guard let lensProfile, lensProfile.requiresOwnWarp,
              lensProfile.planes.count >= 3 else { return nil }
        return lensProfile.planes
    }

    private func plane(for channel: Channel) -> LensWarpPlane? {
        guard let planes = activeLensPlanes else { return nil }
        switch channel {
        case .red: return planes[0]
        case .green: return planes[1]
        case .blue: return planes[2]
        }
    }

    private var lensCenter: SIMD2<Double> {
        let profile = lensProfile
        return SIMD2((profile?.centerX ?? 0.5) * rawSize.x,
                     (profile?.centerY ?? 0.5) * rawSize.y)
    }

    /// S0's `p_c = center + (px − center) · s(r)`, `s = kr0 + kr1·r² + kr2·r⁴ + kr3·r⁶`.
    private func lensWarp(_ px: SIMD2<Double>, plane: LensWarpPlane?) -> SIMD2<Double> {
        guard let plane else { return px }
        let d = px - lensCenter
        let halfDiagonal = max(0.5 * (rawSize * rawSize).sum().squareRoot(), 1)
        let r = (d * d).sum().squareRoot() / halfDiagonal
        return lensCenter + d * plane.radialScale(at: r)
    }

    /// The inverse of `lensWarp`, solved radially: `rd · s(rd / halfDiagonal) = |q − center|`.
    /// A fixed-point iteration is enough because `s ≈ 1` over the photograph; it is capped so a
    /// pathological profile cannot spin per pointer move.
    private func lensUnwarp(_ q: SIMD2<Double>, plane: LensWarpPlane?) -> SIMD2<Double> {
        guard let plane else { return q }
        let d = q - lensCenter
        let target = (d * d).sum().squareRoot()
        guard target > 0 else { return lensCenter }
        let halfDiagonal = max(0.5 * (rawSize * rawSize).sum().squareRoot(), 1)
        var rd = target
        for _ in 0..<16 {
            let scale = plane.radialScale(at: rd / halfDiagonal)
            guard abs(scale) > 1e-9 else { break }
            let next = target / scale
            if abs(next - rd) <= 1e-12 * max(target, 1) { rd = next; break }
            rd = next
        }
        return lensCenter + d * (rd / target)
    }

    // MARK: CA (029) — R/B sampled at a radius scaled about the source centre, green untouched

    private func caWarp(_ px: SIMD2<Double>, alpha: Double) -> SIMD2<Double> {
        guard alpha != 0, alpha.isFinite else { return px }
        let axis = rawSize * 0.5
        return axis + (px - axis) * (1 + alpha)
    }

    private func caUnwarp(_ q: SIMD2<Double>, alpha: Double) -> SIMD2<Double> {
        guard alpha != 0, alpha.isFinite else { return q }
        let axis = rawSize * 0.5
        return axis + (q - axis) / (1 + alpha)
    }
}

extension SIMD2 where Scalar == Double {
    fileprivate func sum() -> Double { x + y }
}

/// 247 — the brush-size circle the canvas draws for 修复.
///
/// It is a **pure overlay**: two `CAShapeLayer`s over the canvas, no draw calls, no render request
/// and no hit testing. Every pointer move only rewrites a path; the picture, the decode ladder and
/// the history never hear about it.
public final class BrushRingView: NSView {

    private let outer = CAShapeLayer()
    private let inner = CAShapeLayer()
    private var storedCenter: CGPoint = .zero
    private var storedDiameter: CGFloat = 0
    /// 611 — the image of the source circle under S0, in view points. `nil` is the legacy screen
    /// circle (kept for callers/tests that ask for one); the heal tool always supplies this.
    private var storedPolygon: [CGPoint]?

    /// Set by `LoupeCanvasView`; lets the getters answer with the controller's live radius even
    /// when the value was written through another door (the card's slider writes the document
    /// directly). The drawn path still follows `show(...)` / `refreshHealRing()`.
    weak var controller: LoupeController?

    public override var isFlipped: Bool { true }

    public init() {
        super.init(frame: .zero)
        wantsLayer = true
        isHidden = true
        layer?.masksToBounds = false

        outer.fillColor = BrushRing.color.withAlphaComponent(0.06).cgColor
        outer.strokeColor = BrushRing.color.cgColor
        outer.lineWidth = BrushRing.lineWidth
        outer.contentsScale = window?.backingScaleFactor ?? 2
        outer.isHidden = true

        inner.fillColor = nil
        inner.strokeColor = NSColor.white.withAlphaComponent(0.85).cgColor
        inner.lineWidth = BrushRing.innerLineWidth
        inner.contentsScale = window?.backingScaleFactor ?? 2
        inner.isHidden = true

        layer?.addSublayer(outer)
        layer?.addSublayer(inner)
    }

    public required init?(coder: NSCoder) { fatalError("no nibs in this app") }

    /// The ring never owns a click: the loupe's hit test stays the only one.
    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Centre in **view points** (y down, the canvas' own space).
    public var ringCenter: CGPoint { storedCenter }

    /// Diameter in **view points**, nominally `2 × radius`. Live when the controller can answer (so
    /// a value written by the card's slider is visible without waiting for a draw), otherwise the
    /// last `show(...)` value.
    ///
    /// 612 — the **drawn** shape's own reading is `drawnDiameter` below (the value `show(...)` was
    /// handed, which `refreshHealRing` derives from the polygon). This getter stays the nominal brush
    /// size the old ring tests and the card describe.
    public var ringDiameter: CGFloat {
        if let live = controller?.liveHealRingDiameterInPoints, live.isFinite, live > 0 {
            return CGFloat(live)
        }
        return storedDiameter
    }

    /// 612 — the diameter `show(...)` was actually given. `refreshHealRing` passes the polygon's
    /// bounding-box diagonal, so this is the drawn shape's one reading.
    var drawnDiameter: CGFloat { storedDiameter }

    /// 612 — the diagonal of a polygon's axis-aligned bounding box, in view points. `refreshHealRing`
    /// hands this to `show(...)`, so the drawn shape and `drawnDiameter` come from one arithmetic.
    static func boundingBoxDiagonal(of polygon: [CGPoint]) -> CGFloat {
        guard let first = polygon.first else { return 0 }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for point in polygon.dropFirst() {
            minX = min(minX, point.x); maxX = max(maxX, point.x)
            minY = min(minY, point.y); maxY = max(maxY, point.y)
        }
        let dx = maxX - minX, dy = maxY - minY
        let diagonal = (dx * dx + dy * dy).squareRoot()
        return diagonal.isFinite ? diagonal : 0
    }

    public var isRingVisible: Bool { !isHidden && ringDiameter > 0 }

    /// 611 — the drawn shape in view points (empty when the legacy screen circle is drawn).
    public var ringPolygon: [CGPoint] { storedPolygon ?? [] }

    public func show(center: CGPoint, diameter: CGFloat, polygon: [CGPoint]? = nil) {
        guard center.x.isFinite, center.y.isFinite,
              diameter.isFinite, diameter > 0 else {
            hide()
            return
        }
        storedCenter = center
        storedDiameter = diameter
        // A malformed path is worse than no ring (a NaN segment closes the whole layer): fall back
        // to the screen circle rather than paint a path the controller did not intend.
        storedPolygon = polygon.flatMap { points in
            points.count >= 3 && points.allSatisfy({ $0.x.isFinite && $0.y.isFinite })
                ? points
                : nil
        }
        isHidden = false
        // `layout()` is not guaranteed to run when a hidden view is shown; the geometry the draw
        // needs is therefore established here, on every move, not only in the layout pass.
        syncLayerGeometry()
        updatePaths()
    }

    public func hide() {
        storedDiameter = 0
        storedPolygon = nil
        isHidden = true
        outer.isHidden = true
        inner.isHidden = true
        outer.path = nil
        inner.path = nil
    }

    public override func layout() {
        super.layout()
        syncLayerGeometry()
        updatePaths()
    }

    /// 587 — put the ring in the **canvas' own flipped space**, once.
    ///
    /// `brushRing` is a subview of `LoupeCanvasView` (`frame = canvasView.bounds`), and the canvas'
    /// backing layer is geometry-flipped (`LoupeCanvasView.isFlipped`), so a canvas point with
    /// `y = 0` at the top is already the coordinate the path below is written in. The ring must
    /// therefore contribute **no extra flip of its own**: its backing layer and both shape layers
    /// stay unflipped, and the canvas' flip is the whole `viewPoint → screen` conversion.
    ///
    /// The previous `layer.isGeometryFlipped = isFlipped` was a self-flip on top of the canvas flip.
    /// Measured in the real window (587 round 2): with that flip the ring landed at
    /// `screenY = canvasHeight − pointerY`, i.e. the reported mirror. A subview's backing layer is
    /// also touched by AppKit, so the flip is now forced **false** here and in `show(...)` rather
    /// than left to `layout()` (which does not run when a hidden view is merely made visible).
    private func syncLayerGeometry() {
        layer?.isGeometryFlipped = false
        outer.isGeometryFlipped = false
        inner.isGeometryFlipped = false
        let scale = window?.backingScaleFactor ?? 2
        outer.contentsScale = scale
        inner.contentsScale = scale
        outer.frame = bounds
        inner.frame = bounds
    }

    private func updatePaths() {
        guard !isHidden, storedDiameter.isFinite, storedDiameter > 0 else { return }
        // 611 — the shape follows S0. The stroke width stays in view points (screen 1 pt), so only
        // the outline moves; the diameter getter is still the nominal brush size the card reports.
        if let polygon = storedPolygon, polygon.count >= 3 {
            outer.path = closedPath(polygon)
            outer.isHidden = false
            if let inset = insetPolygon(polygon, by: BrushRing.lineWidth),
               let path = insetPath(inset) {
                inner.path = path
                inner.isHidden = false
            } else {
                inner.path = nil
                inner.isHidden = true
            }
            return
        }

        let radius = storedDiameter / 2
        let rect = CGRect(x: storedCenter.x - radius, y: storedCenter.y - radius,
                          width: storedDiameter, height: storedDiameter)
        outer.path = CGPath(ellipseIn: rect, transform: nil)
        outer.isHidden = false

        let innerRadius = max(0, radius - BrushRing.lineWidth)
        if innerRadius > BrushRing.innerLineWidth / 2 {
            let innerRect = CGRect(x: storedCenter.x - innerRadius,
                                   y: storedCenter.y - innerRadius,
                                   width: innerRadius * 2, height: innerRadius * 2)
            inner.path = CGPath(ellipseIn: innerRect, transform: nil)
            inner.isHidden = false
        } else {
            inner.path = nil
            inner.isHidden = true
        }
    }

    private func closedPath(_ points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        path.move(to: points[0])
        for point in points.dropFirst() { path.addLine(to: point) }
        path.closeSubpath()
        return path
    }

    private func insetPath(_ points: [CGPoint]) -> CGPath? {
        points.count >= 3 ? closedPath(points) : nil
    }

    /// Move every vertex radially toward the polygon's centroid by `inset` — the polygon analogue
    /// of the old `radius − lineWidth` inner circle. It is exact for a circle and close enough for
    /// the shallow ellipses S0 produces; the ring is a guide, not a hit region.
    private func insetPolygon(_ points: [CGPoint], by inset: CGFloat) -> [CGPoint]? {
        guard points.count >= 3 else { return nil }
        let centre = points.reduce(CGPoint.zero) { partial, point in
            CGPoint(x: partial.x + point.x / CGFloat(points.count),
                    y: partial.y + point.y / CGFloat(points.count))
        }
        var result: [CGPoint] = []
        result.reserveCapacity(points.count)
        for point in points {
            let dx = point.x - centre.x
            let dy = point.y - centre.y
            let length = (dx * dx + dy * dy).squareRoot()
            guard length.isFinite else { return nil }
            if length <= inset * 1.5 { return nil }
            let scale = (length - inset) / length
            result.append(CGPoint(x: centre.x + dx * scale, y: centre.y + dy * scale))
        }
        return result
    }
}
