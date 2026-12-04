import AppKit
import QuartzCore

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

    /// Diameter in **view points**. Live when the controller can answer (so a value written by the
    /// card's slider is visible without waiting for a draw), otherwise the last `show(...)` value.
    public var ringDiameter: CGFloat {
        if let live = controller?.liveHealRingDiameterInPoints, live.isFinite, live > 0 {
            return CGFloat(live)
        }
        return storedDiameter
    }

    public var isRingVisible: Bool { !isHidden && ringDiameter > 0 }

    public func show(center: CGPoint, diameter: CGFloat) {
        guard center.x.isFinite, center.y.isFinite,
              diameter.isFinite, diameter > 0 else {
            hide()
            return
        }
        storedCenter = center
        storedDiameter = diameter
        isHidden = false
        // `layout()` is not guaranteed to run when a hidden view is shown; the geometry the draw
        // needs is therefore established here, on every move, not only in the layout pass.
        syncLayerGeometry()
        updatePaths()
    }

    public func hide() {
        storedDiameter = 0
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
}
