import AppKit
import Metal
import PhotonsCore
import PhotonsLocalization
import PhotonsCatalog

/// 573-B — `LoupeController` 的画布交互面：指针与取色、蒙版与画笔、裁切与变换、
/// 画布上的卡片与描边、直方图与测量、白平衡预览、原图对比。
/// 与主文件是**同一个类**的两个文件（Swift extension）；没有任何新的对象、协议或转发属性。
extension LoupeController {
    // MARK: - 080 · 原图 / 前后对比 (state)

    /// 「显示原图」(`\`). True while the canvas is showing the **decode** rather than the document.
    ///
    /// Nothing about this reaches `EditModel`, `CatalogSession` or the history: it is a fact about
    /// what the next frame is *of*, and the only thing it changes is `frameMode` — which the frame
    /// builder reads. That is the whole mechanism behind 「显示原图不写文档、不产生历史」.
    public var showOriginal: Bool { compare.showOriginal }

    /// The 前后对比 split, or `nil` when 对比 is off.
    ///
    /// Kept as a `CompareSplit` (axis + fraction) rather than a pair of numbers because the drag
    /// hands exactly that value to the composite, and the axis and the position have to travel
    /// together or a horizontal split can be dragged with the vertical arithmetic.
    public var compareSplit: CompareSplit? { compare.split }

    /// What the next frame will be of. `showOriginal` wins over 对比 (see `LoupeFrameMode`).
    public var frameMode: LoupeFrameMode { compare.frameMode }

    /// How many times the frame mode changed, and how many frames each mode produced — the numbers a
    /// test reads to tell "the toggle re-rendered once" from "the toggle started a loop".
    public var frameModeChanges: Int { compare.modeChanges }

    /// `\` — show the decode, or go back to the document.
    ///
    /// A toggle rather than a press-and-hold because AppKit cannot report a key *release* for a menu
    /// key equivalent: LR's `\` is a toggle too (press to see, press again), and the same verb is
    /// what the menu row offers. Returns the new state so a caller can assert it.
    @discardableResult
    public func toggleShowOriginal() -> Bool {
        // 547 — 变换模式 owns the canvas' geometry; showing the decode there would put a picture the
        // frame cannot be drawn on under the crop overlay. The guard is the behaviour, not a hint.
        guard !isTransformModeActive else { return false }
        return compare.toggleShowOriginal()
    }

    /// 547 — refused while 变换 is up, including for callers that name the state directly (`set` is
    /// the door behind the menu, the key and the tests, so the guard lives here as well as in the
    /// toggle). Turning it *off* is always allowed.
    @discardableResult
    public func setShowOriginal(_ on: Bool) -> Bool {
        guard !(on && isTransformModeActive) else { return false }
        return compare.setShowOriginal(on)
    }

    /// Y — before/after. Off → on splits the canvas at the current fraction (50 % the first time).
    @discardableResult
    public func toggleCompare() -> Bool {
        compare.toggleCompare()
    }

    @discardableResult
    public func setCompare(_ on: Bool) -> Bool {
        compare.setCompare(on)
    }

    /// ⇧Y — 左右 ↔ 上下. Keeps the fraction, because the user is asking about the *layout* of the
    /// line they already placed.
    public func toggleCompareAxis() {
        compare.toggleCompareAxis()
    }

    public func setCompareAxis(_ axis: CompareSplit.Axis) {
        compare.setCompareAxis(axis)
    }

    /// Move the line. Called by the drag (and by the menu's 50 % row): **no document, no history, no
    /// decode** — a new line is a new composite of two textures that already exist, so it costs one
    /// render of the pair and nothing else.
    public func setCompareFraction(_ fraction: Double) {
        compare.setCompareFraction(fraction)
    }

    /// A mode change is a new intent for the canvas: the in-flight frame (if any) belongs to the old
    /// one, so the generation moves and a frame is asked for. `autoRenderEnabled == false` (tests,
    /// `--ui-smoke`) means the caller drives the frames itself, and nothing is asked for here.
    ///
    /// The request is the camera path, not the edit path: 对比 and `\` change what a frame is *of*,
    /// never the document, so a mode change must not look like an edit (no latency sample, no
    /// settle frame) — and `requestViewportRender` coalesces, so a drag's hundreds of line positions
    /// cost one render at a time.
    ///
    /// The count lives in `compare` (P5a); this method only moves the generation.
    func frameModeDidChange() {
        // 547 — the readout's `修改前` row follows `showOriginal` (the mode change is the only writer,
        // and it also runs before the view is on screen for a test that drives the state directly).
        statusChip.showsOriginal = showOriginal
        layoutStatusChip()
        generation += 1
        guard autoRenderEnabled else { return }
        requestViewportRender()
    }
    // MARK: - 080 · the divider drag

    /// True while the pointer is dragging the 分屏 line.
    public var isDraggingCompare: Bool { compare.isDragging }

    /// How many times the line moved — the counter 「拖动分界线不写文档」 is stated against.
    public var compareSplitDrags: Int { compare.splitDrags }

    /// Where along the split axis a canvas point sits, 0…1.
    ///
    /// The canvas is drawn in **device pixels** (`viewportPixels`) and hit-tested in points
    /// (`LoupeCanvasView.isFlipped`, so view `y = 0` is the picture's top row). One conversion, used
    /// by the hit test and by the drag, so a line that is grabbable is also a line that moves where
    /// the hand is.
    public func compareFraction(atViewPoint point: CGPoint) -> Double {
        compare.fraction(atViewPoint: point, in: canvasView.bounds)
    }

    /// Is this click on the line? `nil` (对比 off) is never a hit.
    public func compareDividerHit(atViewPoint point: CGPoint) -> Bool {
        compare.dividerHit(atViewPoint: point, bounds: canvasView.bounds,
                           canvas: viewportPixels, backingScale: backingScale)
    }

    /// A click on the line takes the drag. Returns `false` so the canvas's other gestures (pan, crop,
    /// paint) are untouched when the click was not on it.
    @discardableResult
    public func beginCompareDrag(atViewPoint point: CGPoint) -> Bool {
        compare.beginDrag(atViewPoint: point, bounds: canvasView.bounds,
                          canvas: viewportPixels, backingScale: backingScale)
    }

    /// Move the line. Nothing is written: the document, the history and the decode ladder are not
    /// touched, and the frame that follows is a composite of two renders whose keys did not move.
    public func continueCompareDrag(atViewPoint point: CGPoint) {
        compare.continueDrag(atViewPoint: point, bounds: canvasView.bounds)
    }

    public func endCompareDrag() {
        compare.endDrag()
    }
    // MARK: 045 — the whole-picture measurement for a zoomed edit
    /// 534 — the catalog's misses, by reason. `documentChanged` is the assertion that a digest change
    /// is a **miss** rather than an approximate hit; `noEntry` is a first visit. Main thread only
    /// (the publish path that reads the catalog runs there).
    public struct HistogramPersistenceMissReasons: Equatable, Sendable {
        public var noEntry = 0
        public var documentChanged = 0
    }
    /// 457 — the publish count under the name the switch acceptance reads. One writer (`publish`), so
    /// "one publish on a switch to a measured photo" cannot be satisfied by a second counter drifting.
    public var histogramPublishedCount: Int { histogramPublishCount }

    /// Read-only, for the cadence tests: **nothing is measuring and nothing is on its way to the
    /// card**, so a counter read now is the settled answer and not a sample taken mid-flight.
    ///
    /// It exists so the tests can say "wait until the card is quiet" instead of "sleep 300 ms and
    /// hope": a `sleep` is the wall clock in a test, and this is a fact about the object. Since 034
    /// there is no debounce to wait out and no second render in flight — a measurement happens inside
    /// the frame — so the only thing left is the main-queue hop that applies a frame's step.
    ///
    /// 045 added the second kind of work: a zoomed edit's whole-picture measurement runs on
    /// `pictureQueue`, so "quiet" also means "nothing armed, nothing running, nothing to apply".
    public var histogramIsIdle: Bool {
        histogramLock.lock()
        defer { histogramLock.unlock() }
        return histogramInFlight == 0 && picturePending == nil && pictureRunning == 0
    }

    /// How many whole-picture measurements read the **injected base** (045) — the ≈1 ms path.
    public var pictureFrameMeasurementCount: Int {
        histogramLock.lock()
        defer { histogramLock.unlock() }
        return pictureFrameUses
    }

    /// How many whole-picture measurements had to **render the picture** (`measureHistogram`, 11–24 ms)
    /// because no base for this edit was available — the fallback path.
    public var pictureRenderMeasurementCount: Int {
        histogramLock.lock()
        defer { histogramLock.unlock() }
        return pictureRenderUses
    }

    /// Requests cancelled before they started, because a newer edit replaced them. Zero while the loupe
    /// settles one edit at a time; a burst of slider ticks replaces instead of queueing.
    public var pictureMeasurementDropCount: Int {
        histogramLock.lock()
        defer { histogramLock.unlock() }
        return pictureDrops
    }

    /// Measured outcomes discarded because a newer edit was armed while they measured. They cost one
    /// measurement each and moved nothing — the plot never shows an intermediate document.
    public var pictureStaleOutcomeCount: Int {
        histogramLock.lock()
        defer { histogramLock.unlock() }
        return pictureStales
    }

    /// Requests armed for a whole-picture measurement — one per zoomed edit, and never one per frame
    /// of a pan (`testAPanAtOneToOneStillPublishesNothing`).
    ///
    /// Together with the two measurement counts and the drop count it says what happened to every
    /// request: `arms == measurements + drops + still running`, which is how "at most one runs and a
    /// newer edit replaces an older one" is checkable without a clock.
    public var pictureArmCount: Int {
        histogramLock.lock()
        defer { histogramLock.unlock() }
        return pictureArms
    }
    // MARK: 143b — the white-balance preview is a real render

    /// One drag's virtual white balance. Unlike 118/143 this is **not** a display-domain multiplier:
    /// a tick renders the resident decoded buffer through the normal `RenderGraph` with the target
    /// pair in S1, so the preview frame and the settled frame are the same pipeline, the same stage
    /// list and the same gain triple.
    ///
    /// This is still view state: it never reaches `EditModel`, a `RenderKey`, a decode key, the
    /// history or an export. The document keeps the old pair until the hand lets go.
    public struct WhiteBalancePreviewState: Equatable, Sendable {
        /// The pair being previewed (`nil` axes still mean as shot).
        public internal(set) var target: WhiteBalance
        /// The settled render's own gain for `target` — bit-for-bit what S1 applies.
        public internal(set) var targetGain: SIMD3<Double>
        /// Set on release: the frame whose `editRevision` is at least this one is the real render,
        /// and presenting it is what clears the preview. `nil` while the hand is still moving.
        public internal(set) var awaitingRevision: Int?

        /// The settled render's gain in the shader's precision (for tests/diagnostics).
        public var simdTargetGain: SIMD3<Float> {
            SIMD3(Float(targetGain.x), Float(targetGain.y), Float(targetGain.z))
        }
    }
    public var isWhiteBalancePreviewActive: Bool { whiteBalancePreview != nil }

    /// The illuminant the frame on screen was measured to have (143). The graph caches the estimate,
    /// so a drag reads one number instead of re-scanning the buffer; a graph that does not exist yet
    /// means the first development has not landed and there is nothing to preview against.
    private var previewIlluminant: WhiteBalanceEstimate.Illuminant {
        // 340 — one snapshot for the read: the graph is the frame's, and it can be replaced at any
        // instant by the render queue.
        frameState.graph?.measuredAsShotIlluminant ?? .neutral
    }

    /// One preview render, snapshotted on the main thread. The render queue must never read
    /// `session.edit` itself.
    struct WhiteBalancePreviewRequest {
        var target: WhiteBalance
        var token: Int
        var tickTime: CFAbsoluteTime
        let edit: EditModel
        let url: URL
        let baseIdentity: String
        let viewport: ImageSize
        let decodeScale: Float
        let state: LoupeViewState
        var useCache: Bool
        /// The decode inputs of the buffer **on screen** (194) — not the document's, which may already
        /// name a pair this buffer does not carry (the release that is still developing, or the frame
        /// after a settle whose ladder rung replaced the as-shot one). The drag draws that buffer.
        let rungInputs: DecodeInputs
        /// 333 — the same view + session facts `RenderJob` carries, for the same reason: this request
        /// is performed on `photons.loupe.render` and must not read `cropTool` / `session` there.
        let canvasRole: CanvasRole
        let cropIsActive: Bool
        let editRevision: Int
        let highlightWarning: Bool
    }
    /// True while a preview frame is rendering on the render queue (tests wait on this).
    public var isRenderingWhiteBalancePreview: Bool { whiteBalancePreviewInFlight }

    public func resetWhiteBalancePreviewLatencies() { whiteBalancePreviewLatencies.removeAll() }

    public func whiteBalancePreviewLatencyPercentiles() -> (p50: Double, p95: Double, count: Int) {
        let sorted = whiteBalancePreviewLatencies.sorted()
        guard !sorted.isEmpty else { return (0, 0, 0) }
        func pct(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))] }
        return (pct(0.5), pct(0.95), sorted.count)
    }

    public func beginWhiteBalancePreview() {
        guard whiteBalancePreview == nil else { return }
        let current = previewDocumentWhiteBalance
        whiteBalancePreview = WhiteBalancePreviewState(
            target: current, targetGain: previewGain(for: current), awaitingRevision: nil)
        // The canvas currently holds the document's own frame; nothing needs rendering until a tick.
        whiteBalancePreviewShownTarget = current
    }

    /// One slider tick: render the resident buffer with the target pair in S1. It never decodes and
    /// never touches the document.
    public func updateWhiteBalancePreview(temperature: Double?, tint: Double?) {
        if whiteBalancePreview == nil { beginWhiteBalancePreview() }
        guard var preview = whiteBalancePreview else { return }
        let target = WhiteBalance(temperature: temperature, tint: tint).clamped()
        preview.target = target
        preview.targetGain = previewGain(for: target)
        preview.awaitingRevision = nil
        whiteBalancePreview = preview
        scheduleWhiteBalancePreviewRender(target)
    }

    /// The hand let go. `revision` is the document revision the committed pair produced: the preview
    /// stays on screen (already the target's real pixels) until a frame carrying that revision or
    /// newer is presented. `nil` means nothing was written, so the preview ends and the document's
    /// frame is asked for again.
    public func releaseWhiteBalancePreview(awaiting revision: Int?) {
        guard var preview = whiteBalancePreview else { return }
        guard let revision else {
            cancelWhiteBalancePreview()
            return
        }
        preview.awaitingRevision = revision
        whiteBalancePreview = preview
    }

    /// Drop the preview immediately and put the real frame back. Used when a release wrote nothing.
    public func cancelWhiteBalancePreview() {
        guard whiteBalancePreview != nil else { return }
        let shown = whiteBalancePreviewShownTarget
        // 144: a backdrop made during the drag is of the preview source, not of the document that is
        // on screen again. Release it here so a cancelled gesture cannot leave a digest behind.
        let hadPreviewBackdrop = backdrop.key?.digest.hasSuffix(Self.backdropPreviewMarker) ?? false
        invalidateWhiteBalancePreviewRender()
        finishWhiteBalancePreview()
        if hadPreviewBackdrop {
            invalidateBackdrop()
            // 144: the document's own bottom image is the picture on screen again; ask for it now,
            // one generation, instead of leaving the cancel as a hole the next pointer entry fills.
            backdropWanted = true
            serveWantedBackdrop()
        }
        if shown != previewDocumentWhiteBalance { requestSettleFrame() }
    }

    /// One clearing path: state, the inspector's badge callback (released after firing, so the
    /// controller does not keep a SwiftUI view alive past the gesture) and the pixels it owns.
    func finishWhiteBalancePreview() {
        let settled = onWhiteBalancePreviewSettled
        onWhiteBalancePreviewSettled = nil
        whiteBalancePreview = nil
        whiteBalancePreviewShownTarget = nil
        settled?()
    }

    /// A pending or running preview belongs to a gesture that is over (or to a photo that is gone).
    /// Its result must not reach the canvas; the completion recycles it.
    func invalidateWhiteBalancePreviewRender() {
        whiteBalancePreviewToken += 1
        pendingWhiteBalancePreview = nil
    }

    private var previewDocumentWhiteBalance: WhiteBalance {
        if let session { return session.edit.light.whiteBalance }
        return frameSource?.edit.light.whiteBalance ?? .asShot
    }

    /// **路线 B's drag base `W₀` — the pair the frame on screen was developed at.**
    ///
    /// This is the anchor the drag's relative matrix is written against
    /// (`M_rel(W₀ → Wₜ) = M_anchor(Wₜ) · M_anchor(W₀)⁻¹`), and it is read off the graph rather than
    /// remembered as a number, which is what makes its lifetime correct by construction:
    ///
    ///   · a **settle** develops a new rung → a new graph → `W₀` is the pair that rung carries;
    ///   · a **drag tick** renders the same graph, so `W₀` does not move and no error accumulates
    ///     (the base is never "the last preview", which would drift and could never return to the
    ///     identity);
    ///   · a **photo switch** clears the graph (`graph = nil`), so there is no stale base to transform
    ///     against — `.asShot` here means "nothing is on screen yet", and the preview refuses to render
    ///     for the same reason (`makeWhiteBalancePreviewRequest` returns `nil`);
    ///   · an **undo**/edit change moves the decode identity, so the next frame is a different graph
    ///     and therefore a different base.
    ///
    /// Nothing else reads it: it is not part of a render key, a decode key or an export.
    public var anchorBaseWhiteBalance: WhiteBalance {
        frameState.graph?.bufferWhiteBalance ?? .asShot      // 340 — one snapshot, then the graph
    }

    /// S1's own triple for `whiteBalance` — the same call the settled render makes, so the two cannot
    /// disagree.
    private func previewGain(for whiteBalance: WhiteBalance) -> SIMD3<Double> {
        // 194: the drag's number is the move from **the buffer that is on screen** to the target, which
        // is identity exactly when the buffer already carries the target (after a settle, a drag that
        // has not left the current value must leave the frame alone). Before 194 this was `gain(for:)`
        // — the gain from as shot — which is the same number only while the resident buffer *is* the
        // as-shot one. When there is no graph yet there is nothing to preview against; the caller's
        // `makeWhiteBalancePreviewRequest` refuses in the same situation.
        let frame = frameState                                  // 340 — the graph group is the frame's
        guard let graph = frame.graph else {
            let g = WhiteBalanceEstimate.gain(for: whiteBalance, asShot: previewIlluminant)
            return SIMD3(g.r, g.g, g.b)
        }
        let g = graph.whiteBalanceGain(from: graph.bufferWhiteBalance, to: whiteBalance)
        return SIMD3(g.r, g.g, g.b)
    }

    /// Render one preview frame through the **same** `RenderGraph` path as a settled frame, from the
    /// resident decoded buffer, with the target pair in S1. The drag reuses the geometry the settled
    /// frame already produced (`useCache: true`); S1 and everything downstream miss because the pair
    /// moved, so the tick really runs the render. Tests ask for `useCache: false` when they want to
    /// compare the stage list itself.
    private func makeWhiteBalancePreviewRequest(_ target: WhiteBalance,
                                                viewport: ImageSize? = nil)
        -> WhiteBalancePreviewRequest? {
        // 333 — one snapshot for the whole request: the buffer, the file it came from and the rung it
        // was developed at travel together, so a frame landing mid-way cannot mix two of them.
        let frame = frameState
        guard let url = frame.url, let image = frame.image, frame.graph != nil else { return nil }
        // The buffer must be the photo the document belongs to: after a switch the controller can
        // still hold the previous picture until the first frame of the new one lands, and rendering
        // that through the new document's pair would paint the wrong photo.
        if let photo = frame.graphPhoto {
            let current = frameSource?.identity
                ?? session?.anchorAsset.map { ladderIdentity($0) }
            if let current, current != photo { return nil }
        }
        let camera = viewport ?? jobViewport()
            ?? ImageSize(width: image.width, height: image.height)
        let document = session?.edit ?? frameSource?.edit ?? .neutral
        // A changed decoder or detail setting may still be rendering. A
        // cache-only drag needs the exact inputs of the frame on screen.
        var rungInputs = document.decodeInputs
        rungInputs.whiteBalance = frame.graph?.bufferWhiteBalance ?? .asShot
        rungInputs.decoderVersion = frame.graphDecodeVersion
        rungInputs.detail = frame.graphDetail
        return WhiteBalancePreviewRequest(
            target: target, token: 0, tickTime: CACurrentMediaTime(),
            edit: document,
            url: url, baseIdentity: frame.graphPhoto ?? url.lastPathComponent,
            viewport: camera, decodeScale: Float(frame.scale), state: viewState,
            useCache: true, rungInputs: rungInputs,
            canvasRole: cropTool.canvasRole, cropIsActive: cropTool.isActive,
            editRevision: session?.editRevision ?? 0,
            highlightWarning: session?.highlightWarning ?? false)
    }

    private func performWhiteBalancePreviewRender(_ request: WhiteBalancePreviewRequest) throws
        -> FrameResult {
        var edit = request.edit
        edit.light.temperature = request.target.temperature
        edit.light.tint = request.target.tint
        // 194: the **buffer** is the document's settled development, not the target's — the target is
        // drawn onto it as an S1 gain. Naming that rung's own inputs is what keeps the drag on the
        // resident buffer and makes "a drag develops nothing" true by construction rather than by cache
        // luck.
        return try makeFrame(url: request.url, cacheIdentity: request.baseIdentity,
                             viewport: request.viewport, decodeScale: request.decodeScale,
                             edit: edit, state: request.state, hashPixels: false,
                             resolve: .residentOnly, useCache: request.useCache,
                             measurement: false,
                             rungInputs: request.rungInputs,
                             canvasRole: request.canvasRole, cropIsActive: request.cropIsActive,
                             editRevision: request.editRevision,
                             highlightWarning: request.highlightWarning)
    }

    /// **The drag path.** One real render per tick, single-flight: a tick that arrives while one is
    /// in flight is folded into the next frame, so the newest target always wins and a queue of
    /// stale documents never builds.
    private func scheduleWhiteBalancePreviewRender(_ target: WhiteBalance) {
        guard var request = makeWhiteBalancePreviewRequest(target) else { return }
        whiteBalancePreviewToken += 1
        request.token = whiteBalancePreviewToken
        if whiteBalancePreviewInFlight {
            pendingWhiteBalancePreview = request
            whiteBalancePreviewCoalesced += 1
            return
        }
        startWhiteBalancePreviewRender(request)
    }

    private func startWhiteBalancePreviewRender(_ request: WhiteBalancePreviewRequest) {
        whiteBalancePreviewInFlight = true
        let started = CFAbsoluteTimeGetCurrent()
        // The texture this frame comes from is this graph's; a photo switch can replace `graph`
        // before the completion runs, and the old texture must go back to the pool it came from.
        let graph = self.frameState.graph      // 340 — the texture is that graph's; one snapshot
        queue.async { [weak self] in
            guard let self else { return }
            let outcome: Result<FrameResult, Error>
            do { outcome = .success(try self.performWhiteBalancePreviewRender(request)) }
            catch { outcome = .failure(error) }
            let renderMs = (CFAbsoluteTimeGetCurrent() - started) * 1000
            DispatchQueue.main.async {
                self.whiteBalancePreviewInFlight = false
                switch outcome {
                case .success(let frame):
                    if self.whiteBalancePreviewToken == request.token,
                       self.whiteBalancePreview != nil {
                        // Slider tick → pixels ready. The present is a commit after this point; on a
                        // real window it does not wait, and a headless test has no drawable to wait
                        // for, so counting it here is the honest end-to-end number.
                        self.whiteBalancePreviewRenderCount += 1
                        self.whiteBalancePreviewLatencies.append(
                            (CACurrentMediaTime() - request.tickTime) * 1000)
                        self.whiteBalancePreviewShownTarget = request.target
                        self.present(frame: frame, renderMilliseconds: renderMs,
                                     state: request.state)
                    } else {
                        // The gesture moved on (or ended) while this frame rendered.
                        self.queue.async { graph?.recycle(output: frame.texture) }
                    }
                case .failure(let error):
                    self.lastPresentError = Loc.t("白平衡预览: {0}", String(describing: (error)))
                }
                if let pending = self.pendingWhiteBalancePreview {
                    self.pendingWhiteBalancePreview = nil
                    self.startWhiteBalancePreviewRender(pending)
                }
            }
        }
    }

    /// Render one preview frame synchronously — the tests' deterministic door into the same path the
    /// drag uses. Does not present and does not touch the preview state.
    @discardableResult
    public func renderWhiteBalancePreview(_ target: WhiteBalance,
                                          viewport: ImageSize? = nil,
                                          useCache: Bool = false) throws -> FrameResult {
        guard var request = makeWhiteBalancePreviewRequest(target, viewport: viewport) else {
            throw LoupeFrameError.notResident(scale: currentDecodeScale)
        }
        request.useCache = useCache
        return try performWhiteBalancePreviewRender(request)
    }
    /// True while a pan/zoom frame has been started and not yet reached the canvas.
    ///
    /// Read-only diagnostic, used by tests only: a frame that is *in flight* moves no paint counter,
    /// and a 60 MP frame under load can take seconds, so "the counters stopped moving" is not
    /// quiescence. Nothing in the app reads this.
    public var isRenderingViewportFrame: Bool { viewInFlight }

    /// Read-only, for the cadence tests: no viewport frame is rendering, and none is waiting for the
    /// queue. "The pans have landed" is a fact, not a duration — this is that fact.
    public var viewportRenderInFlight: Bool { viewInFlight || viewPending }
    // MARK: what the crop overlay drew, frame by frame (②, 2026-10-27)

    /// The overlay as it was **drawn** after one bridge frame: which bridge, at what progress, and the
    /// whole layout (quad, eight grips, nine-square grid) the view was left holding.
    ///
    /// Recorded by the present tick itself (not reconstructed in a test), because the claim is about
    /// what the eye saw: the same tick, the same progress, the same curve.
    public struct CropOverlayFollowFrame: Equatable, Sendable {
        public let serial: Int
        public let progress: Double
        public let layout: CropToolLayout?
    }

    /// The overlay as it was drawn for the bridge frame that just went up: recorded by the tick itself,
    /// because the claim (②) is about what the eye saw, at that frame's progress.
    func recordCropOverlayFollowFrame(serial: Int, progress: Double) {
        guard cropTool.isActive else { return }
        cropOverlayFollowFrames.append(CropOverlayFollowFrame(serial: serial, progress: progress,
                                                              layout: cropOverlay.layout))
        if cropOverlayFollowFrames.count > Self.cropOverlayFollowFrameLimit {
            cropOverlayFollowFrames
                .removeFirst(cropOverlayFollowFrames.count - Self.cropOverlayFollowFrameLimit)
        }
    }

    /// 583 — a frame for the camera on screen arrived while the bridge was still moving. The real
    /// pixels are better than the picture the animation is carrying, so the bridge ends here: no stop
    /// present (the caller's frame is about to become the canvas), no waiting frame left behind.
    ///
    /// This is deliberately not `finishZoomBridge()`: that function's job is to *draw* the stop when
    /// nothing is waiting, which would put the old texture up one more time immediately before the
    /// new one replaces it.
    func endZoomBridgeForIncomingFrame() {
        guard zoomBridge != nil else { return }
        zoomBridgeSerial += 1                 // any timer still in flight is stale now
        stopZoomBridgeTicker()
        zoomBridge = nil
        zoomBridgeAllowsFreshPresentation = false
        zoomBridgeCompletedCount += 1
        if let pending = pendingFrame {
            pendingFrame = nil
            pending.canvas.recycle(on: queue)
            // The incoming frame is newer than anything held, so the held one is superseded either
            // way — but only a camera change is a "drop" in the counter's sense.
            if pending.state != currentCamera { zoomBridgePendingDrops += 1 }
            // 535 — it never reached the layer: its cache write is lost with it.
            if let attempt = pending.attempt, attempt.reason == nil {
                recordCanvasCacheStoreSkip(.heldByZoomBridge, attempt)
            }
        }
        // The picture that just landed is at the current camera, so the chrome goes back to that
        // projection in this same turn rather than waiting for the next event.
        syncCropOverlay()
        syncMaskOverlays()
    }

    /// The geometry has arrived (or the clock has run out): stop driving the window and hand the
    /// waiting frame over.
    ///
    /// The stop's own window is left on the canvas when nothing is waiting, so a development that
    /// outlives the 180 ms is a still frame at the new camera's geometry rather than a jump back.
    /// No ordering dance is needed any more: the frame is presented with the identity window, so its
    /// drawable is already the new camera's — there is no held transform to drop afterwards.
    func finishZoomBridge() {
        zoomBridgeSerial += 1                 // any timer still in flight is stale now
        stopZoomBridgeTicker()
        let wasBridging = zoomBridge != nil
        let serial = zoomBridgeArmedCount
        let texture = canvasTexture?.texture
        let reached = zoomBridgeFrames.last(where: { $0.serial == serial }).map { $0.progress >= 0.999 }
            ?? false
        zoomBridge = nil
        zoomBridgeAllowsFreshPresentation = false
        guard wasBridging else { return }
        zoomBridgeCompletedCount += 1
        // ② (2026-10-27) — the picture on the canvas is the stop's own geometry now, so the overlay
        // lands on the same projection in the same call. At rest the error is exactly zero, because
        // this is the non-animating path's own layout function (`cropToolLayout()`).
        defer {
            syncCropOverlay()
            // ③ — and the mask chrome lands with it: the same end of the same bridge.
            syncMaskOverlays()
        }
        if let pending = pendingFrame {
            pendingFrame = nil
            // 583 — the held frame is only the bridge's ending if it is still the camera's frame. A
            // pan or a stop change that arrived during the 180 ms leaves it rendered for a camera
            // nobody is looking at; handing it over here is the user's second symptom (the mask area
            // of another zoom level). Recycle it, and ask for the camera that is on screen now.
            guard pending.state == currentCamera else {
                pending.canvas.recycle(on: queue)
                zoomBridgePendingDrops += 1
                // 535 — it never reached the layer, so its cache write is genuinely lost.
                if let attempt = pending.attempt, attempt.reason == nil {
                    recordCanvasCacheStoreSkip(.heldByZoomBridge, attempt)
                }
                requestViewportRender()
                return
            }
            // 535 — the held frame is reaching the layer now, so this is where its cache write
            // belongs. `pending.attempt` is not passed: it was already counted when the frame was
            // first offered to `present`.
            present(frame: pending.frame, renderMilliseconds: pending.milliseconds,
                    state: pending.state, storeKey: pending.storeKey)
            return
        }
        // Nothing waiting: sit on the stop. (The ticker normally got there already; this covers Reduce
        // Motion and a bridge that ended between two ticks.)
        if !reached, let texture, let presenter {
            let canvas = viewportPixels
            // 370 ③ — the stop is drawn with the **settled** frame's own geometry, not with the
            // bridge's `p = 1` window. `.whole` over the canvas-sized texture the settle path presents
            // (with the `stretched` correction a frame for another canvas gets) is the same call that
            // produced the settled rect — the same `canvasRect(of:texture:canvas:)`, with the texture and
            // the canvas the same size — so the last frame of the transition and the frame that settles
            // are the same rect, bit for bit, instead of two walks that differ where a `.rounded()` meets
            // `n + 0.5`.
            let heldCanvas = canvasPicture?.canvas ?? canvas
            let window = heldCanvas == canvas
                ? PresentWindow.whole
                : PresentWindow.whole.stretched(to: canvas, from: heldCanvas)
            let drawn = backdropTexture(for: window)
            let backdropWindow = backdropWindow(for: window, canvasPlacement)
            // 067: the held frame's own picture rect, read through the stop's window — so the
            // photograph lands where the *stop's* map puts it. This is the call that used to pass no
            // rect at all: 054's matte needs one, and without it the frame's `float4(0)` letterbox was
            // drawn as **pure black** (the user's 「缩小时，如果画面在边缘，纯黑色背景还是存在」).
            let picture = canvasPicture?.rect
                ?? ImageRect(x: 0, y: 0, width: texture.width, height: texture.height)
            presentCanvas(presenter, texture: texture, photoRect: picture,
                          pictureRect: canvasPicture?.picture ?? picture,
                          frameCanvas: heldCanvas, window: window,
                          placement: canvasPlacement, backdrop: drawn,
                          backdropWindow: backdropWindow, canvas: canvas, serial: serial,
                          zoom: lastFrame?.zoom ?? 0)
            recordZoomBridgeFrame(ZoomBridgeFrame(serial: serial, progress: 1, window: window,
                                                  drawable: canvas, canvas: canvas,
                                                  source: ObjectIdentifier(texture)))
        }
    }
    // MARK: the pointer (the one source both features read)

    /// The pointer moved to `point` (canvas points, y down) — the tracking area's `mouseMoved`.
    public func pointerMoved(to point: CGPoint) {
        let bounds = canvasView.bounds
        guard bounds.width > 1, bounds.height > 1, bounds.contains(point) else {
            pointerExited()
            return
        }
        // 037 ②: **one** of the two conditions for a low-resolution backdrop is "the pointer came into
        // the canvas from the inspector or from outside it". A `mouseEntered` routes here too
        // (`LoupeCanvasView` hands both events to this one function), so a single read of "was there
        // no pointer a moment ago" covers both spellings the task names — and a pointer that is
        // already on the canvas never re-triggers it, however many move events arrive.
        let entered = pointerCanvasPoint == nil
        pointerCanvasPoint = point
        // 612 — a move is the user hovering for the next placement. Stop showing the selected spot's
        // size; the ring goes back to the next-click preview (or the spot actually under the pointer).
        healRingFollowsSelectedSpot = false
        if entered { notePointerEnteredCanvas() }
        refreshPointerReadout()
        // A move is the moment before a grab: the selected mask's grips are re-projected here (and
        // only redrawn if a grip actually moved), so picking a gradient in the list shows its
        // control points without waiting for an edit.
        refreshMaskHandles()
        // 247 — the ring follows the pointer and the current radius every move; a path rewrite only.
        refreshHealRing()
    }

    /// The pointer left the canvas (a tracking-area exit, the view leaving its window, a photo switch):
    /// the row goes back to idle and the anchor falls back to the centre.
    public func pointerExited() {
        let had = pointerCanvasPoint != nil || pointerReadout != nil
        pointerCanvasPoint = nil
        healRingFollowsSelectedSpot = false
        pointerSampleTexel = nil
        pointerSampleFrame = -1
        if pointerReadout != nil { pointerReadout = nil }
        if had { pointerReadoutTarget?.clearPointerReadout() }
        // 247 — no pointer, no ring.
        refreshHealRing()
    }

    /// Read the pixel under the pointer, once per (frame, texel).
    ///
    /// The cost model is the point: a 1×1 `getBytes` is a synchronisation with the GPU, so it happens
    /// **only when the answer can have changed** — a different texel, or a different frame. A resting
    /// pointer and a stream of move events in the same pixel both cost nothing, which is what keeps the
    /// readout off the frame-time budget.
    ///
    /// **What is read** (2026-10-27): the frame's `sceneLinearSample` — the measurement's own grid, the
    /// pixels the plot counted, before S4 — mapped through `PointerSampleLattice`. That is the fix for
    /// the owner's 「上限就是屏幕亮度」: the presented frame is `encode(min(v, headroom))`, so a pixel
    /// the picture holds at +2.3 stops is white in it and can never print `+2.3`. Only a frame with no
    /// grid (nobody reading, or a render without a picture rect) falls back to the frame texture, and the
    /// resulting pixel says `source == .presented` so the two can never be confused.
    func refreshPointerReadout() {
        guard let point = pointerCanvasPoint, let frame = lastFrame else {
            pointerReadoutTarget?.clearPointerReadout()
            pointerReadout = nil
            pointerReadoutSource = nil
            return
        }
        guard let texel = textureTexel(forViewPoint: point) else {
            pointerReadoutTarget?.clearPointerReadout()
            pointerReadout = nil
            pointerReadoutSource = nil
            return
        }
        if pointerSampleFrame == frameSerial, let last = pointerSampleTexel,
           last.x == texel.x, last.y == texel.y {
            pointerReadbacksSkipped += 1
            return
        }
        pointerSampleFrame = frameSerial
        pointerSampleTexel = texel
        pointerReadbackCount += 1
        let pixel = Self.sample(frame, x: texel.x, y: texel.y, histogram: lastHistogram)
        guard let pixel else {
            pointerReadout = nil
            pointerReadoutSource = nil
            pointerReadoutTarget?.clearPointerReadout()
            return
        }
        pointerReadout = pixel
        pointerReadoutSource = pixel.source
        pointerReadoutTarget?.showPointerReadout(pixel)
    }

    /// Canvas point (points, y down) → the texel of the presented frame that is under it.
    ///
    /// `frame.texture` is the canvas: the frame is rendered **at the viewport's device-pixel size**, so
    /// a canvas pixel *is* a texel (the `× backingScale` is the whole of the conversion), and while a
    /// bridge is moving the texture on screen is still the *old* frame seen through a sampling window —
    /// so the point goes through the inverse of that window first, or the row would read the pixel that
    /// is about to arrive instead of the one the eye is on.
    public func textureTexel(forViewPoint point: CGPoint) -> (x: Int, y: Int)? {
        guard let frame = lastFrame else { return nil }
        let k = backingScale
        var v = (x: Double(point.x) * k, y: Double(point.y) * k)
        let canvas = frame.canvas
        if let bridge = zoomBridge, zoomBridgeCanvas == canvas {
            // The pixels on screen are the *old* frame seen through the running bridge's window.
            let live = bridge.map(atProgress: zoomBridgeProgress())
            if live.scale > 1e-6 {
                v = (x: (v.x - live.x) / live.scale, y: (v.y - live.y) / live.scale)
            }
        }
        let w = Double(canvas.width), h = Double(canvas.height)
        guard v.x >= 0, v.y >= 0, v.x < w, v.y < h else { return nil }
        let tx = v.x * Double(frame.texture.width) / w
        let ty = v.y * Double(frame.texture.height) / h
        return (x: min(frame.texture.width - 1, max(0, Int(tx))),
                y: min(frame.texture.height - 1, max(0, Int(ty))))
    }

    /// One texel of a frame, as a `PointerPixel` — **the scene-linear grid when the frame has one**,
    /// the presented texture otherwise.
    ///
    /// This is the shipped entry point (`refreshPointerReadout`). The grid is the histogram's own
    /// sample, so the reading is the light the *picture* holds — `+2.3` on a panel that renders it as
    /// white — and the frame texture is only the fallback for a frame that carried no grid.
    /// Static and public so the tests can call it on a frame they built themselves, and assert which
    /// source answered (`PointerPixel.source`).
    public static func sample(_ frame: FrameResult, x: Int, y: Int,
                              histogram: Histogram?) -> PointerPixel? {
        if let grid = frame.sceneLinearSample {
            let lattice = PointerSampleLattice(picture: frame.photoRect, grid: grid.size)
            let cell = lattice.gridTexel(forTextureX: x, y: y)
            // 812 — a texel outside the photograph's coverage is the sample lattice's `−65504`
            // sentinel; `LinearSample.texel` returns nil for it. Do not fall through to the
            // presented texture (the matte there is not a picture pixel either): no reading.
            guard let texel = grid.texel(x: cell.x, y: cell.y) else { return nil }
            return PointerPixel(linearRed: texel.red, green: texel.green, blue: texel.blue,
                                histogram: histogram)
        }
        return sample(frame.texture, x: x, y: y, histogram: histogram)
    }

    /// One texel of an rgba16f **presented** frame, as a `PointerPixel` — the fallback path.
    ///
    /// Static and public so the tests can call it on a texture they built themselves — the acceptance
    /// test reads the same texel a second way and compares, which is only meaningful if both sides are
    /// the same code path. What it cannot do is recover light above the panel's headroom: S4 already
    /// clamped it, which is why the frame path also carries the scene-linear grid.
    public static func sample(_ texture: MTLTexture, x: Int, y: Int,
                              histogram: Histogram?) -> PointerPixel? {
        // A **private** texture has no CPU-readable backing, and `getBytes` on one is not a failed read
        // — it is unmapped memory: the 437 crash was `EXC_BAD_ACCESS` inside
        // `-[AGXG13XFamilyTexture getBytes:…]`, reached from this line for a frame the canvas cache had
        // copied (its copies were `.private`). Degrading to "no reading" is the honest answer for a
        // texture the CPU cannot see; the cache now copies into `.shared`, so a cached canvas still
        // reads. This guard is the invariant, so a future private surface cannot turn the row into a
        // segfault again.
        guard texture.storageMode != .private else { return nil }
        guard texture.pixelFormat == .rgba16Float,
              x >= 0, y >= 0, x < texture.width, y < texture.height else { return nil }
        var raw = [UInt16](repeating: 0, count: 4)
        raw.withUnsafeMutableBytes { buffer in
            texture.getBytes(buffer.baseAddress!,
                             bytesPerRow: 4 * MemoryLayout<UInt16>.size,
                             from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        }
        func channel(_ i: Int) -> Float { Float(Float16(bitPattern: raw[i])) }
        return PointerPixel(encodedRed: channel(0), green: channel(1), blue: channel(2),
                           histogram: histogram)
    }

    func publishPointerReadout() {
        guard let target = pointerReadoutTarget else { return }
        if let pixel = pointerReadout { target.showPointerReadout(pixel) }
        else { target.clearPointerReadout() }
    }

    /// The middle of the canvas: the anchor a command falls back to when the pointer is elsewhere.
    func canvasCentrePoint() -> CGPoint {
        CGPoint(x: canvasView.bounds.midX, y: canvasView.bounds.midY)
    }

    /// Canvas points → device pixels for this window. Internal because the projection is published in
    /// device pixels (`LoupeMapping`) and a test that reads a screen rect back into points needs the
    /// same divisor the controller used.
    var backingScale: Double {
        Double(canvasView.window?.backingScaleFactor ?? 2)
    }

    /// The projection for the *current* decode buffer (or the asset's own size before the first
    /// decode lands). Hit-testing must work before the first frame: a double-click queues one.
    ///
    /// The projection is always the **document's** — 088 made a 转动 tick a draft-only write, so the
    /// picture (and this framing) keep the released angle while the crop quad turns on its own. The
    /// frame on screen, the crop box drawn on it and every hit test are still one geometry (task 035).
    public func framing(viewport: ImageSize? = nil) -> LoupeFraming? {
        framingCalls += 1
        let size = viewport ?? viewportPixels
        // 088: the canvas always shows the **document** while 裁切 is on — a 转动 tick is a draft-only
        // write and must not re-render (or re-frame) the picture. The frame quad is what turns.
        //
        // 197 — the *whole* document: the crop workspace draws the frame, not the kept rectangle, so
        // the camera has to describe the same picture the frame job renders (`canvasEdit`), or the
        // overlay would be projected through a crop the pixels no longer have.
        let edit = cropTool.canvasEdit(from: session?.edit ?? .neutral)
        // 307 — the projection's canvas follows the tool: 裁切 shows the **document** canvas (the turned
        // whole photograph's AABB), everything else the export canvas (the crop frame, 301).
        let role = cropTool.canvasRole
        // 202 ④ — only a buffer of **this** photo may describe this photo's projection. 333 — the
        // buffer, its identity and its rung come from **one** snapshot: read as three fields, a frame
        // landing between them could describe the new buffer at the old scale (or vice versa), and the
        // main thread could retain a buffer whose last release the render queue had already done.
        let frame = frameState
        if let image = frame.image, frame.identity == backdropPhotoKey {
            return LoupeFraming(viewport: size,
                                decoded: ImageSize(width: image.width, height: image.height),
                                decodeScale: frame.scale,
                                edit: edit,
                                fitScale: currentCropWorkspaceFitScale,
                                fitMargin: fitMarginOverride,
                                canvasRole: role)
        }
        if let asset = session?.anchorAsset, asset.width != nil, asset.height != nil {
            // No decoded rung yet: the frame comes from the **same** authority the mask drag maths
            // uses (`maskSourceSize`, task 028). It stops disagreeing with the decoded framing the
            // moment this photo's first frame is ingested, and both sides are display-oriented (436
            // made the catalog row upright, so the fallback cannot flip a portrait into a landscape).
            let source = session?.maskSourceSize
                ?? ImageSize(width: max(1, asset.width ?? 1), height: max(1, asset.height ?? 1))
            return LoupeFraming(viewport: size,
                                decoded: source,
                                decodeScale: 1,
                                edit: edit,
                                fitScale: currentCropWorkspaceFitScale,
                                fitMargin: fitMarginOverride,
                                canvasRole: role)
        }
        return nil
    }

    /// Source pixel under a view point (points, y down). Exposed for the round-trip test and for the
    /// inspector's future "read pixel here".
    public func sourcePoint(forViewPoint point: CGPoint) -> (x: Double, y: Double)? {
        guard let framing = framing() else { return nil }
        let p = framing.mapping(of: viewState)
            .sourcePoint(viewX: Double(point.x) * backingScale, viewY: Double(point.y) * backingScale)
        return (p.x, p.y)
    }

    /// View point (points) of a source pixel.
    public func viewPoint(forSourcePoint source: (x: Double, y: Double)) -> CGPoint? {
        guard let framing = framing() else { return nil }
        let p = framing.mapping(of: viewState).viewPoint(sourceX: source.x, sourceY: source.y)
        return CGPoint(x: p.x / backingScale, y: p.y / backingScale)
    }
    // MARK: white-balance eyedropper (派单 009 C)

    /// One pixel of the **resident decode buffer**, resolved from a click.
    ///
    /// Everything the inspector needs to explain itself: the source pixel (so the report can say
    /// where the sample came from), the buffer pixel it was read at (the rung is usually not 1:1),
    /// and the colour. Read from the buffer — never from the presented texture: the canvas has been
    /// through S0–S4 (crop, tone map, output primaries), and a white balance solved on display
    /// pixels would bake the tone curve into the Kelvin.
    public struct DropperSample: Equatable, Sendable {
        public let sourceX: Double
        public let sourceY: Double
        public let bufferX: Int
        public let bufferY: Int
        public let decodeScale: Double
        public let rgb: RGBSample

        public var text: String {
            String(format: "src %.0f,%.0f → buf %d,%d @%.2f× · RGB %@",
                   sourceX, sourceY, bufferX, bufferY, decodeScale, rgb.text)
        }
    }

    /// What a click on the canvas produced. Three cases, because the caller must be able to say
    /// *why* nothing happened without writing anything.
    public enum DropperOutcome: Equatable, Sendable {
        /// A sample, and the (approximate) balance that makes it neutral.
        case sampled(DropperSample)
        /// The click landed on the letterbox — outside the picture. No document write.
        case outsideImage
        /// There is no decode buffer yet (the first development has not landed). No document write.
        case notReady

        public var hint: String {
            switch self {
            case .sampled: return Loc.t("取色完成")
            case .outsideImage: return Loc.t("点在照片外（letterbox），未取样")
            case .notReady: return Loc.t("画面尚未就绪，未取样")
            }
        }
    }
    // MARK: - 256 point-colour dropper (S3.6b input, one pixel)

    /// One point-colour probe: the pixel **S3.6b is about to read**, in linear working primaries.
    ///
    /// `rgb` is not a decoded-buffer sample. It is the output of the last stage before
    /// `.pointColour` (S1/S2/S3.4/S3.5/S3.6, whichever the document has), read from a 1 × 1 probe
    /// at the clicked pixel. The card converts it with `PointColor.sampleYUV(fromWorkingLinear:)`,
    /// the same conversion the kernel applies.
    public struct PointColorDropperSample: Equatable, Sendable {
        /// The pixel inside the render's own content grid at the frame's scale.
        public let contentX: Int
        public let contentY: Int
        public let rgb: RGBSample
        /// Wall time of the 1 × 1 probe (render + readback), in milliseconds.
        public let milliseconds: Double

        public var text: String {
            String(format: Loc.t("读数 1 px · S3.6b 输入 · @%d,%d · RGB %@"),
                   contentX, contentY, rgb.text)
        }
    }

    /// What one point-colour click produced. Deliberately a separate type from `DropperOutcome`:
    /// white balance reads the decode, point colour reads S3.6b's input, and the two must not be
    /// interchangeable by accident.
    public enum PointColorDropperOutcome: Equatable, Sendable {
        case sampled(PointColorDropperSample)
        case outsideImage
        case notReady

        public var hint: String {
            switch self {
            case .sampled: return Loc.t("读数 1 px · S3.6b 输入")
            case .outsideImage: return Loc.t("点在照片外（letterbox），未取样")
            case .notReady: return Loc.t("画面尚未就绪，未取样")
            }
        }
    }
    /// The armed tool's own handler. Two cases because the two samplers read different domains
    /// (256): white balance reads the decode, point colour reads S3.6b's input.
    enum EyedropperRoute {
        case whiteBalance((DropperOutcome, Bool) -> Void)
        case pointColor((PointColorDropperOutcome) -> Void)
    }

    /// Arm the one-shot picker. The next click on the canvas samples and disarms; a click that lands
    /// outside the picture reports `.outsideImage` and **stays armed**, so a user who missed does not
    /// have to re-arm (Lightroom behaves the same way).
    ///
    /// The second closure argument is the ⌥ key at the click (the luminance picker's "move only the
    /// nearer edge" gesture). One-argument callers keep the white-balance semantics through the
    /// overload below.
    public func armEyedropper(staysArmed: Bool = false,
                              _ handler: @escaping (DropperOutcome, Bool) -> Void) {
        isEyedropperArmed = true
        eyedropperStaysArmed = staysArmed
        eyedropperRoute = .whiteBalance(handler)
        // One canvas gesture at a time: arming the picker disarms the spot tool and the mask brush.
        if let session {
            session.healTool = false
            session.maskTool = .off
        }
        refreshEyedropperCursor()
    }

    /// The one-shot spelling used by the white-balance dropper.
    public func armEyedropper(_ handler: @escaping (DropperOutcome) -> Void) {
        armEyedropper(staysArmed: false) { outcome, _ in handler(outcome) }
    }

    /// 256 — arm the **point-colour** dropper. It samples S3.6b's input, not the decode buffer, so
    /// it has its own route and its own outcome type; arming it disarms any other eyedropper.
    public func armPointColorEyedropper(_ handler: @escaping (PointColorDropperOutcome) -> Void) {
        isEyedropperArmed = true
        eyedropperStaysArmed = false
        eyedropperRoute = .pointColor(handler)
        // Same mutual exclusion as the white-balance picker: only one canvas tool can be armed.
        if let session {
            session.healTool = false
            session.maskTool = .off
        }
        refreshEyedropperCursor()
    }

    /// Esc, or the inspector's toggle going off.
    public func cancelEyedropper() {
        guard isEyedropperArmed else { return }
        isEyedropperArmed = false
        eyedropperStaysArmed = false
        eyedropperRoute = nil
        refreshEyedropperCursor()
    }

    private func refreshEyedropperCursor() {
        canvasView.window?.invalidateCursorRects(for: canvasView)
    }

    /// 253 / ④ — **the one exit for every canvas tool.**
    ///
    /// The user's ask (2026-11-03): 「各种画笔/吸管在切换工作栏后就退出」. A workspace switch (or
    /// leaving the editor for 网格) calls this, so a tool the user can no longer see cannot keep the
    /// next canvas click: the white-balance / point-colour / mask eyedropper, the 修复 / 红眼 spot
    /// tool, the mask brush or eraser, a control-point drag and — when the canvas itself goes away —
    /// an armed 新建 gradient all return to browse.
    ///
    /// `clearingArmedCreation` is the ④ boundary, not a switch of convenience. The armed 新建 is the
    /// **panel's** state (which gradient the user just picked in 蒙版), and ④'s contract says a glance
    /// at 色彩 must not cost re-choosing it: 「切工作区后武装的创建还在」. Leaving the editor for 网格
    /// takes the canvas away entirely, so there the arm goes too (the default). Each caller says which
    /// door it is instead of both inheriting one answer.
    ///
    /// View state only: no `commitEdit`, no snapshot, no history row. A stroke or handle drag that is
    /// in flight is thrown away exactly like Esc (`maskCanvas.cancel()` / `cancelHandleDrag()`), not
    /// committed on the way out.
    public func disarmAllTools(clearingArmedCreation: Bool = true) {
        cancelEyedropper()
        // Drop a half-painted mask stroke instead of committing it: leaving is a cancellation.
        maskCanvas.cancel()
        cancelMaskHandleDrag()
        cancelShapeDrag()
        endRedEyeDrag()
        if let session {
            session.healTool = false
            session.maskTool = .off
            if clearingArmedCreation { session.pendingMaskShape = nil }
        }
        // The brush / shape / eyedropper cursor all read these flags, so a plain arrow has to be
        // re-asked for even when the eyedropper was not the armed tool.
        canvasView.window?.invalidateCursorRects(for: canvasView)
    }

    /// The click route. `LoupeCanvasView` calls it on mouse-down while the tool is armed; the tests
    /// call it directly (there is no window in `swift test`).
    ///
    /// Returns `nil` when the tool is not armed — a plain click on the canvas is a pan, not a probe.
    /// A **point-colour** click also returns `nil` (its answer belongs to `PointColorDropperOutcome`;
    /// the inspector receives it through the armed closure).
    @discardableResult
    public func handleEyedropperClick(atViewPoint point: CGPoint,
                                      option: Bool = false) -> DropperOutcome? {
        guard isEyedropperArmed, let route = eyedropperRoute else { return nil }
        switch route {
        case .whiteBalance(let handler):
            let outcome = sampleForWhiteBalance(atViewPoint: point)
            if case .sampled = outcome, !eyedropperStaysArmed {
                isEyedropperArmed = false  // one-shot: Lightroom's dropper is a click, not a mode
                eyedropperRoute = nil
                refreshEyedropperCursor()
            }
            handler(outcome, option)
            return outcome
        case .pointColor(let handler):
            let outcome = sampleForPointColor(atViewPoint: point)
            if case .sampled = outcome {
                isEyedropperArmed = false
                eyedropperRoute = nil
                refreshEyedropperCursor()
            }
            handler(outcome)
            return nil
        }
    }

    /// Read the buffer pixel under a view point (points, y down) for the **white-balance** dropper.
    ///
    /// This is deliberately the **decode domain**: the white balance solves an illuminant from the
    /// light the file recorded, before S0–S4 (crop, tone map, output primaries). Point colour must
    /// not use it — 256 split the two paths into `sampleForWhiteBalance` and
    /// `sampleForPointColor`.
    public func sampleForWhiteBalance(atViewPoint point: CGPoint,
                                      viewport: ImageSize? = nil,
                                      backingScale scaleOverride: Double? = nil) -> DropperOutcome {
        let sample = frameState
        guard let image = sample.image else { return .notReady }
        guard let framing = framing(viewport: viewport) else { return .notReady }
        let scale = scaleOverride ?? backingScale
        let mapping = framing.mapping(of: viewState)
        let viewX = Double(point.x) * scale
        let viewY = Double(point.y) * scale
        // The letterbox is `content` inside `viewport`: outside it there is no pixel to read, and
        // clamping would silently sample the nearest edge of the picture instead.
        let eps = 0.5
        let inside = viewX >= mapping.originX - eps
            && viewX <= mapping.originX + mapping.contentWidth + eps
            && viewY >= mapping.originY - eps
            && viewY <= mapping.originY + mapping.contentHeight + eps
        guard inside else { return .outsideImage }

        let source = mapping.sourcePoint(viewX: viewX, viewY: viewY)
        guard source.x.isFinite, source.y.isFinite else { return .outsideImage }
        let ds = sample.scale > 0 ? sample.scale : 1
        let bx = Int((source.x * ds).rounded(.down))
        let by = Int((source.y * ds).rounded(.down))
        let (w, h) = image.uprightSize
        guard bx >= 0, by >= 0, bx < w, by < h else { return .outsideImage }
        return .sampled(DropperSample(sourceX: source.x, sourceY: source.y,
                                      bufferX: bx, bufferY: by, decodeScale: ds,
                                      rgb: image.averageRGB(x: bx, y: by)))
    }

    /// The pre-256 spelling, kept because the white-balance dropper and its tests call it. It is the
    /// **white-balance** path, not a shared one: point colour has its own `sampleForPointColor`.
    public func samplePixel(atViewPoint point: CGPoint,
                            viewport: ImageSize? = nil,
                            backingScale scaleOverride: Double? = nil) -> DropperOutcome {
        sampleForWhiteBalance(atViewPoint: point, viewport: viewport,
                              backingScale: scaleOverride)
    }

    /// 256 — the point-colour dropper: **one pixel of the frame on screen, at S3.6b's input**.
    ///
    /// The click is resolved to a texel of the presented frame (the same `textureTexel` the pointer
    /// readout uses), then to the render's own content pixel through the frame's `outputWindow` /
    /// `drawnRect`. The probe re-runs the pipeline for that **one** pixel and stops before
    /// `.pointColour`, so the answer includes S1/S2/S3.4/S3.5/S3.6 exactly as the kernel will see
    /// them — and costs no whole-frame render and no decode.
    ///
    /// It deliberately does **not** fall back to `decoded`: a frame that is not ready reports
    /// `.notReady`.
    public func sampleForPointColor(atViewPoint point: CGPoint) -> PointColorDropperOutcome {
        guard frameState.graph != nil, let frame = lastFrame else { return .notReady }
        if case .edited = frame.mode {} else { return .notReady }
        guard let texel = textureTexel(forViewPoint: point) else { return .outsideImage }
        let picture = frame.photoRect
        guard texel.x >= picture.x, texel.y >= picture.y,
              texel.x < picture.maxX, texel.y < picture.maxY else { return .outsideImage }

        // A windowed frame's texture is the window, whose origin is `outputWindow` in the whole
        // frame's content pixels. A whole-frame texture is the letterboxed canvas, so the picture's
        // own origin is what turns the texel into a content pixel.
        let content: (x: Int, y: Int)
        if let window = frame.outputWindow {
            content = (window.x + texel.x, window.y + texel.y)
        } else {
            content = (texel.x - picture.x, texel.y - picture.y)
        }

        let ds = Double(frame.decodeScale)
        guard ds.isFinite, ds > 0, frame.zoom > 0 else { return .notReady }
        let scale = frame.zoom / ds
        guard let probed = probePointColorInput(contentX: content.x, contentY: content.y,
                                                scale: scale, edit: frame.edit) else {
            return .notReady
        }
        return .sampled(PointColorDropperSample(contentX: content.x, contentY: content.y,
                                                rgb: probed.rgb,
                                                milliseconds: probed.milliseconds))
    }

    /// Run the 1 × 1 probe on the render queue (the graph is not safe to call from two threads).
    /// Clicks are user-paced, so waiting one frame's worth of queue is the honest cost of "read the
    /// frame that is actually on screen"; the probe itself is a tiny render, not a frame.
    private func probePointColorInput(contentX: Int, contentY: Int, scale: Double,
                                      edit: EditModel) -> (rgb: RGBSample, milliseconds: Double)? {
        // 340 — the graph this click is probed through, taken once (the render queue may replace it).
        guard let graph = frameState.graph else { return nil }
        var result: RGBSample?
        var milliseconds = 0.0
        queue.sync {
            let t0 = CFAbsoluteTimeGetCurrent()
            result = try? graph.samplePointColorInput(edit, contentPixel: (x: contentX, y: contentY),
                                                      scale: scale)
            milliseconds = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        }
        pointColorProbeCount += 1
        lastPointColorProbeMilliseconds = milliseconds
        guard let result else { return nil }
        return (result, milliseconds)
    }

    /// 236 — the **native** eyedropper probe: the file and the uncropped upright source pixel.
    ///
    /// `CIRAWFilter.neutralLocation` works in the filter's upright output pixels (bottom-left), not
    /// in the decoded rung, so this deliberately uses `sample.sourceX/sourceY` (full-resolution,
    /// uncropped) and `uprightHeight / decodeScale` rather than the buffer pixel. That is the same
    /// source frame the mask coordinates use; a click at fit, at 1:1 and at 8:1 therefore names the
    /// same point in the file.
    ///
    /// `nil` when no buffer is resident. A resident buffer is not proof the filter will accept the
    /// file, so the caller must still handle `WhiteBalanceNativeDropper.whiteBalance(at:) == nil`
    /// and fall back to `dropperProbe` + `WhiteBalanceDropperRefiner`.
    public func dropperNativeProbe(for sample: DropperSample) -> WhiteBalanceNativeDropper.Probe? {
        let frame = frameState
        guard let url = frame.url, let image = frame.image else { return nil }
        let ds = frame.scale > 0 ? frame.scale : 1
        let height = Int((Double(image.uprightSize.height) / ds).rounded())
        guard height > 0 else { return nil }
        return WhiteBalanceNativeDropper.Probe(url: url,
                                               sourceX: Int(sample.sourceX.rounded(.down)),
                                               sourceY: Int(sample.sourceY.rounded(.down)),
                                               uprightHeight: height)
    }

    /// Where the refinement loop should read: the file, the rung on screen, and the buffer pixel the
    /// click resolved to. `nil` when no buffer is resident (nothing to iterate against).
    public func dropperProbe(for sample: DropperSample) -> WhiteBalanceDropperRefiner.Probe? {
        let frame = frameState
        guard let url = frame.url, frame.image != nil else { return nil }
        return WhiteBalanceDropperRefiner.Probe(url: url,
                                                scale: Float(frame.scale > 0 ? frame.scale : 1),
                                                x: sample.bufferX, y: sample.bufferY)
    }

    /// The scene illuminant measured from the resident decoded buffer (143). The eyedropper's test
    /// applies the same gain the settled render will apply; the app itself never reads this (the
    /// render does, through the graph).
    public var measuredAsShotIlluminant: WhiteBalanceEstimate.Illuminant {
        frameState.graph?.measuredAsShotIlluminant ?? .neutral     // 340 — one snapshot
    }

    /// The picture's mean colour, for the 自动 preset. The same grey-world input Lightroom's Auto WB
    /// uses, measured on the resident buffer so it costs a strided scan and no development.
    public func averageSceneRGB(stride: Int = 8) -> RGBSample? {
        frameState.image?.meanRGB(stride: stride)
    }

    /// The as-shot pair the **resident buffer** was developed with. The white-balance solve is relative
    /// to it, and it has to come from the decode rather than from the asset row: it is a fact about the
    /// file that only `CIRAWFilter` knows.
    public var asShotWhiteBalance: WhiteBalance? { frameState.capabilities?.asShotWhiteBalance }
    // MARK: painting (Q22)

    /// View point → normalised **uncropped source** coordinates, which is the space every mask
    /// parameter lives in (§2/§4): the crop, the straighten angle and the flips are undone here, so
    /// the same stroke is the same shape at fit, at 1:1 and at 8:1.
    ///
    /// **611 — one map for the landing point and the ring.** The walk is `HealSourceMapping`, i.e.
    /// `FrameTransform.viewPointToSource` (crop · straighten · flip · quarter turn · keystone/include
    /// shear/aspect) plus S0's two radial sample terms (DNG warp/CA). The old spelling is retained
    /// only as a fallback for a projection built without a `FrameTransform` (a legacy test mapping).
    public func normalizedSourcePoint(forViewPoint point: CGPoint) -> NormalizedPoint? {
        if let mapped = healSourceMapping()?.turnedSourcePoint(forViewPoint: point) {
            return mapped
        }
        guard let framing = framing() else { return nil }
        let p = framing.mapping(of: viewState)
            .sourcePoint(viewX: Double(point.x) * backingScale,
                         viewY: Double(point.y) * backingScale)
        guard p.x.isFinite, p.y.isFinite else { return nil }
        return NormalizedPoint(p.x / max(framing.sourceWidth, 1), p.y / max(framing.sourceHeight, 1))
    }

    /// 611 — the one source ↔ canvas map both the heal click and the brush ring read. `nil` only
    /// when there is no projection yet (a legacy `LoupeMapping` without its `FrameTransform`).
    func healSourceMapping() -> HealSourceMapping? {
        guard let framing = framing() else { return nil }
        let mapping = framing.mapping(of: viewState)
        guard let transform = mapping.transform else { return nil }
        return HealSourceMapping(
            transform: transform,
            backingScale: backingScale,
            // 613 — the same `min(frameWidth, frameHeight)` the card and the 610 cap read.
            sourceShortEdgePixels: min(mapping.frameWidth, mapping.frameHeight),
            lensProfile: frameState.graph?.lensProfileForSourceMapping,
            optics: session?.edit.optics ?? .identity)
    }

    /// 2026-10-28 (078 P0-1) — one click, one spot. **249:** the click is mapped to **S1 source
    /// pixels**, not to the cropped frame.
    ///
    /// `normalizedSourcePoint` already undoes crop/straighten/perspective through the one
    /// `FrameTransform` inverse, and returns the **turned** source frame (`CropGeometry.source`).
    /// The stored spot lives in the raw decoded frame — before the 90° turn — so pressing 旋转 cannot
    /// move it; `HealSpot.sourcePoint(fromTurned:quarterTurns:)` is the axis rename, not a second
    /// geometry inverse. A click outside the photograph places nothing: S1 has no pixels there.
    ///
    /// The mode and radius come from the panel's view state, and the source is the default one — one
    /// radius to the right, which is Lightroom's own first guess.
    @discardableResult
    public func addHealSpot(atViewPoint point: CGPoint) -> HealSpot? {
        guard let session else { return nil }
        // 247 — a click is a pointer position too; the ring must be at the spot that just landed even
        // if the tracking area has not delivered a move yet (tests and the first click after entering).
        if canvasView.bounds.contains(point) { pointerCanvasPoint = point }
        if session.healToolMode == .redeye {
            let landed = addRedEyeSpot(atViewPoint: point)
            refreshHealRing()
            return landed
        }
        guard let p = normalizedSourcePoint(forViewPoint: point) else { return nil }
        let source = HealSpot.sourcePoint(fromTurned: p,
                                          quarterTurns: session.edit.geometry.quarterTurns)
        let landed = session.addHealSpot(at: source)
        refreshHealRing()
        return landed
    }
    // MARK: 229 — 红眼 clicks and drags

    /// True while the 修复 card is on its 红眼 segment; the canvas uses it to arm the drag path.
    public var isRedEyeMode: Bool { session?.healToolMode == .redeye }
    // MARK: 247 — the 修复 brush-size ring

    /// True while the 修复 tool owns the canvas. The view reads it for ⌥+wheel and `[` / `]`.
    var healToolIsActive: Bool { session?.healTool == true }

    /// The selected spot, if the panel names one that still exists.
    private var selectedHealSpot: HealSpot? {
        guard let session, let id = session.selectedHealSpotID else { return nil }
        return session.edit.healSpots.first { $0.id == id }
    }

    /// 607 — the photo's short edge in **view points**, the divisor that turns the card's point
    /// preset into the document's short-edge fraction. It is the same projection the ring and the
    /// hit test use (`LoupeFraming.mapping`), not a second conversion: at fit the short edge is the
    /// letterboxed picture's, at 400 % it is four times larger, so the fraction shrinks and the
    /// circle keeps its point radius.
    var healPhotoShortEdgePoints: Double? {
        guard let framing = framing() else { return nil }
        let mapping = framing.mapping(of: viewState)
        let shortEdge = min(mapping.frameWidth, mapping.frameHeight)
        let scale = backingScale > 0 ? backingScale : 1
        let points = shortEdge * mapping.canvasPerSource / scale
        return points.isFinite && points > 0 ? points : nil
    }

    /// The projection the ring and its hit test share: the same `LoupeMapping` the click uses, the
    /// S1 frame size, and the photograph's short edge in view points.
    private func healRingProjection() -> (mapping: LoupeMapping, frameSize: ImageSize,
                                          shortEdgePoints: Double)? {
        guard let framing = framing() else { return nil }
        let mapping = framing.mapping(of: viewState)
        let frameSize = ImageSize(width: max(1, Int(mapping.frameWidth.rounded())),
                                  height: max(1, Int(mapping.frameHeight.rounded())))
        let scale = backingScale > 0 ? backingScale : 1
        let shortEdgePoints = min(mapping.frameWidth, mapping.frameHeight)
            * mapping.canvasPerSource / scale
        guard shortEdgePoints.isFinite, shortEdgePoints > 0 else { return nil }
        return (mapping, frameSize, shortEdgePoints)
    }

    /// 612 — the spot whose **screen circle** contains `point`, if any. A click there selects/drags
    /// that spot, so the hover ring must show its own radius, not the next click's size. The nearest
    /// centre wins when two circles overlap.
    private func healSpot(under point: CGPoint, mapping: HealSourceMapping,
                          shortEdgePoints: Double) -> HealSpot? {
        guard let session else { return nil }
        let turns = session.edit.geometry.quarterTurns
        var best: (spot: HealSpot, distance: Double)?
        for spot in session.edit.healSpots {
            let turned = HealSpot.turnedPoint(fromSource: spot.center, quarterTurns: turns)
            guard let centre = mapping.viewPoint(forTurnedSourcePoint: turned) else { continue }
            let dx = centre.x - point.x
            let dy = centre.y - point.y
            let distance = (dx * dx + dy * dy).squareRoot()
            let radius = spot.clampedRadius * shortEdgePoints
            guard radius.isFinite, radius > 0, distance <= radius + 0.5 else { continue }
            if best == nil || distance < best!.distance { best = (spot, distance) }
        }
        return best?.spot
    }

    /// 612 — **one fraction for the ring's diameter and its polygon.** The rule, in order:
    ///
    /// 1. the 610 reverse gate forces the next-click preset;
    /// 2. the 612 reverse gate restores "selected spot always wins";
    /// 3. a pointer over an existing spot shows **that spot's** radius (a click there selects/drags
    ///    it, not creates a new one);
    /// 4. a spot whose size was just changed by the wheel/keys keeps its own radius on screen;
    /// 5. otherwise the hover ring is the **next click's** size — the constant 24 pt converted at the
    ///    current zoom, which is exactly what `addHealSpot` will write.
    private func healRingFraction(at point: CGPoint, mapping: HealSourceMapping,
                                  shortEdgePoints: Double) -> Double {
        guard let session else { return 0 }
        if HealBrush607.ringUsesPreset { return session.healPresetRadius }
        if HealBrush612.hoverUsesSelectedSpot, let spot = selectedHealSpot {
            return spot.clampedRadius
        }
        if let spot = healSpot(under: point, mapping: mapping, shortEdgePoints: shortEdgePoints) {
            return spot.clampedRadius
        }
        if healRingFollowsSelectedSpot, let spot = selectedHealSpot {
            return spot.clampedRadius
        }
        return session.healPresetRadius
    }

    /// The ring's radius in **view points**, or `nil` when no ring should be drawn now: the tool is
    /// off, the pointer is not on the canvas, or there is no projection yet.
    ///
    /// 612 — the fraction is the one `refreshHealRing` draws with (`healRingFraction`), so the
    /// getter, the drawn polygon and the card cannot disagree. A selected spot is **not** used just
    /// because it is selected: only when the pointer is over it or it is being adjusted.
    public var healRingRadiusInPoints: Double? {
        guard let session, session.healTool,
              let point = pointerCanvasPoint,
              let projection = healRingProjection(),
              let mapping = healSourceMapping() else { return nil }
        let fraction = healRingFraction(at: point, mapping: mapping,
                                        shortEdgePoints: projection.shortEdgePoints)
        let radius = BrushRing.radiusInPoints(shortEdgeFraction: fraction,
                                              frameSize: projection.frameSize,
                                              mapping: projection.mapping,
                                              backingScale: CGFloat(backingScale))
        return radius.isFinite && radius > 0 ? radius : nil
    }

    /// The live diameter the ring view exposes (points), so its getter can follow a value written
    /// through `session.setHealRadius` without waiting for an observation turn.
    var liveHealRingDiameterInPoints: Double? {
        healRingRadiusInPoints.map { $0 * 2 }
    }

    /// 612 — the **drawn** ring's diameter. 613 — it is the **nominal** `2 × fraction × shortEdgePoints`
    /// (the card's diameter), not the polygon's bounding-box diagonal. The diagonal of a circle is
    /// `√2 ×` its diameter, and the containment halo added the rest of the old 1.4510 factor; reading
    /// the diagonal is what made the ring look 45 % larger than the card. Reverse gate
    /// `HealRingScale613.reportsBoundingBoxDiagonal` restores that old reading.
    public var healRingDiameter: Double? {
        let value: Double
        if HealRingScale613.reportsBoundingBoxDiagonal {
            value = Double(BrushRingView.boundingBoxDiagonal(of: canvasView.brushRing.ringPolygon))
        } else {
            value = Double(canvasView.brushRing.drawnDiameter)
        }
        return value.isFinite && value > 0 ? value : nil
    }

    /// §3.4 — the ring exists only while the tool is armed and the pointer is over the canvas. Reading
    /// this also takes a stale ring down, so "switched tools" reads as gone on the first query.
    public var healRingIsVisible: Bool {
        guard session?.healTool == true, canvasView.isHealPointerInside else {
            canvasView.brushRing.hide()
            return false
        }
        return canvasView.brushRing.isRingVisible
    }

    /// The one radius write entry the canvas' three gestures share (⌥+wheel, `[`/`]`, and any future
    /// one). `radius` is in **short-edge units** — the document's unit.
    ///
    /// 609 — it is a **user** size command: with a spot selected it writes that spot (one applyEdit,
    /// one coalesced history row labelled 「重新寻找源」); with nothing selected it writes only the
    /// next-click preset. It is never called from a camera/projection refresh, so zooming a placed
    /// spot cannot rewrite its radius.
    public func setHealRadius(_ radius: Double) {
        guard let session, radius.isFinite else { return }
        let clamped = min(max(radius, HealSpot.radiusRange.lowerBound),
                          HealSpot.radiusRange.upperBound)
        if let spot = selectedHealSpot {
            // 612 — this is a size adjustment of *that* spot, so the ring keeps showing its radius
            // until the next pointer move (the hover preview takes over again).
            healRingFollowsSelectedSpot = true
            session.setHealRadius(clamped, for: spot.id, commitSearch: true)
        } else {
            session.healRadius = clamped
        }
        refreshHealRing()
    }

    /// Multiply the current radius by `factor` — the wheel and the two keys both land here.
    ///
    /// With a selected spot the change is a document edit: every tick commits with coalescing, so a
    /// run of wheel events is **one** history row, not one per event. Unselected it never commits.
    public func adjustHealRadius(by factor: Double) {
        guard factor.isFinite, factor > 0, let session else { return }
        // 609 — the base is the selected spot's short-edge fraction, or the next-click fraction; the
        // factor is linear in screen points either way, so no projection round-trip is needed here.
        let current = selectedHealSpot?.clampedRadius ?? session.healPresetRadius
        setHealRadius(current * factor)
    }

    /// Redraw the ring from the current radius and pointer. Pure overlay work: no render request,
    /// no decode, no history.
    ///
    /// **611 — the ring is the image of the source-space circle, not a screen circle.** The pointer
    /// is mapped to the source with the same `HealSourceMapping` a click uses, 64 points around the
    /// brush disk are pushed back through S0's forward walk, and the resulting polygon is what the
    /// overlay strokes. A pure rotation/mirror/turn leaves that polygon a circle; a keystone, shear
    /// or aspect makes it the ellipse the pixels actually follow.
    func refreshHealRing() {
        // 615 — the clone-source marker is independent of the pointer: it shows the picked source
        // while the clone brush is armed, and hides as soon as that state changes.
        refreshCloneSourceMarker()
        // 587 — `viewPoint → canvasPoint` is the event's `convert(_:from: nil)`, already applied when
        // `pointerMoved(to:)` stored `pointerCanvasPoint`: both sides are view points, y **down**.
        // `BrushRingView` shares that same flipped space (its own layers contribute no flip), so the
        // stored point is used as-is — one conversion, no `height - y`.
        guard session?.healTool == true,
              let point = pointerCanvasPoint,
              let projection = healRingProjection(),
              let mapping = healSourceMapping(),
              let center = mapping.turnedSourcePoint(forViewPoint: point) else {
            canvasView.brushRing.hide()
            return
        }
        // 612 — the polygon and the diameter are **one fraction**. 613 — the diameter is the card's
        // nominal `2 × fraction × shortEdgePoints`, **not** the polygon's bounding-box diagonal: for
        // a circle the diagonal is `√2 ×` the diameter (and the halo added the rest), which is the
        // hidden 1.4510 the report measured. The polygon still carries the S0 shape for drawing.
        let fraction = healRingFraction(at: point, mapping: mapping,
                                        shortEdgePoints: projection.shortEdgePoints)
        let polygon = mapping.ringPolygonInViewPoints(center: center, radius: fraction)
        guard polygon.count >= 3 else {
            canvasView.brushRing.hide()
            return
        }
        let nominalDiameter = 2 * fraction * projection.shortEdgePoints
        guard nominalDiameter.isFinite, nominalDiameter > 0 else {
            canvasView.brushRing.hide()
            return
        }
        canvasView.brushRing.show(center: point,
                                  diameter: CGFloat(nominalDiameter),
                                  polygon: polygon)
    }

    /// 615 — draw the hand-picked clone source: a dashed, unfilled source ring at the clone point,
    /// radius = the next stroke's preset, mapped through the same S0 source-circle walk as the
    /// hover ring (`HealSourceMapping.ringPolygonInViewPoints`). Hidden unless the clone brush is
    /// armed, a source has been picked and the manual-source gate is on.
    private func refreshCloneSourceMarker() {
        guard HealClone615.usesManualSource,
              let session,
              session.healTool,
              session.healToolMode == .heal,
              session.healMode == .clone,
              let cloneSource = session.healCloneSource,
              let mapping = healSourceMapping() else {
            canvasView.brushRing.hideCloneMarker()
            return
        }
        let turns = session.edit.geometry.quarterTurns
        let turned = HealSpot.turnedPoint(fromSource: cloneSource, quarterTurns: turns)
        guard let center = mapping.viewPoint(forTurnedSourcePoint: turned) else {
            canvasView.brushRing.hideCloneMarker()
            return
        }
        let polygon = mapping.ringPolygonInViewPoints(center: turned,
                                                       radius: session.healPresetRadius)
        guard polygon.count >= 3 else {
            canvasView.brushRing.hideCloneMarker()
            return
        }
        canvasView.brushRing.showCloneMarker(center: center, polygon: polygon)
    }

    /// 615 — test readback: is the clone-source marker currently drawn?
    public var cloneSourceMarkerIsVisible: Bool {
        refreshCloneSourceMarker()
        return canvasView.brushRing.isCloneMarkerVisible
    }

    /// 615 — test readback: the clone-source marker's centre in view points.
    public var cloneSourceMarkerCenter: CGPoint {
        refreshCloneSourceMarker()
        return canvasView.brushRing.cloneMarkerCenter
    }

    /// 615 — test readback: the clone-source ring's polygon in view points.
    public var cloneSourceMarkerPolygon: [CGPoint] {
        refreshCloneSourceMarker()
        return canvasView.brushRing.cloneMarkerPolygon
    }

    /// The card's 0.5…8 pt slider → short-edge units through the **live projection**, so 3 pt is
    /// the same distance on screen at fit and at 1:1. Falls back to `points / 100` when no framing
    /// exists (a headless call), which is the same click-sized unit the session defaults to.
    private func redEyeSearchRadius(atViewPoint point: CGPoint, session: CatalogSession) -> Double {
        let points = min(max(session.redEyeRadiusPoints,
                             RedEye.radiusPointsRange.lowerBound),
                         RedEye.radiusPointsRange.upperBound)
        guard let a = normalizedSourcePoint(forViewPoint: point),
              let b = normalizedSourcePoint(forViewPoint: CGPoint(x: point.x + CGFloat(points),
                                                                 y: point.y)) else {
            return points / 100
        }
        // `normalizedSourcePoint` returns the **turned** S1 frame, so its dimensions are the
        // oriented source's (a quarter turn swaps them).
        let source = session.edit.geometry.orientedSource(session.maskSourceSize)
        let shortEdge = Double(max(min(source.width, source.height), 1))
        let dx = (b.x - a.x) * Double(source.width) / shortEdge
        let dy = (b.y - a.y) * Double(source.height) / shortEdge
        let distance = (dx * dx + dy * dy).squareRoot()
        return distance > 1e-6 ? distance : points / 100
    }

    /// One 红眼 click. **249:** the click is mapped to S1 source pixels (raw decoded frame, before the
    /// 90° turn) with the same `FrameTransform` inverse as a heal click; the search radius is the
    /// card's slider, and the session's detector decides whether a pupil is there.
    @discardableResult
    public func addRedEyeSpot(atViewPoint point: CGPoint,
                              requireDetection: Bool = false) -> HealSpot? {
        guard let session, let p = normalizedSourcePoint(forViewPoint: point) else { return nil }
        let source = HealSpot.sourcePoint(fromTurned: p,
                                          quarterTurns: session.edit.geometry.quarterTurns)
        let radius = redEyeSearchRadius(atViewPoint: point, session: session)
        return session.addRedEyeSpot(at: source, searchRadius: radius,
                                     requireDetection: requireDetection)
    }

    /// A red-eye drag places spots at the same spacing the brush uses (two search radii), and only
    /// where a pupil was actually found — dragging across a cheek must not fill the history with
    /// no-op rows. Each landed spot is still one ⌘Z.
    @discardableResult
    public func continueRedEyeDrag(atViewPoint point: CGPoint) -> HealSpot? {
        guard let session, session.healToolMode == .redeye,
              let p = normalizedSourcePoint(forViewPoint: point) else { return nil }
        let spacing = max(0.003, 2 * redEyeSearchRadius(atViewPoint: point, session: session))
        if let last = redEyeDragLast {
            let source = session.edit.geometry.orientedSource(session.maskSourceSize)
            let shortEdge = Double(max(min(source.width, source.height), 1))
            let dx = (p.x - last.x) * Double(source.width) / shortEdge
            let dy = (p.y - last.y) * Double(source.height) / shortEdge
            if (dx * dx + dy * dy).squareRoot() < spacing { return nil }
        }
        redEyeDragLast = p
        return addRedEyeSpot(atViewPoint: point, requireDetection: true)
    }

    public func endRedEyeDrag() { redEyeDragLast = nil }

    public func beginPaint(at point: CGPoint, pressure: Double? = nil) {
        guard let p = normalizedSourcePoint(forViewPoint: point) else { return }
        maskCanvas.begin(at: p, pressure: pressure)
    }

    public func continuePaint(at point: CGPoint, pressure: Double? = nil) {
        guard let p = normalizedSourcePoint(forViewPoint: point) else { return }
        maskCanvas.extend(to: p, pressure: pressure)
    }

    public func endPaint() {
        maskCanvas.end()
    }
    // MARK: shape masks drawn by hand (linear / radial)

    /// What a drag on the canvas means while a gradient is armed. Two cases, one gesture handler:
    /// a **creation** armed from the inspector's 新建 menu (no mask exists yet), and an
    /// **adjustment** of the selected mask's own geometry.
    private enum ShapeDragMode {
        case create(MaskCreationKind)
        case adjust(maskID: String, component: Int, kind: MaskCreationKind)

        var kind: MaskCreationKind {
            switch self {
            case .create(let kind): return kind
            case .adjust(_, _, let kind): return kind
            }
        }
    }

    /// True when a drag should draw a gradient instead of panning — what `LoupeCanvasView` asks.
    public var isShapeDragArmed: Bool { shapeDragMode != nil }

    private var shapeDragMode: ShapeDragMode? {
        guard let session, session.anchorAsset != nil else { return nil }
        if let kind = session.pendingMaskShape, kind.isDragCreated { return .create(kind) }
        // An armed brush outranks an armed gradient: if the user picked 画笔, a drag paints — a
        // selected ellipse must not steal the gesture from the tool they just chose.
        guard !session.maskTool.isPainting else { return nil }
        guard session.adjustShapeOnDrag,
              let target = session.selectedAdjustableShape() else { return nil }
        return .adjust(maskID: target.maskID, component: target.component, kind: target.kind)
    }

    public func beginShapeDrag(at point: CGPoint) {
        guard let mode = shapeDragMode,
              let source = normalizedSourcePoint(forViewPoint: point),
              let pixels = sourcePoint(forViewPoint: point) else { return }
        shapeDragStartView = point
        shapeDragStartSource = source
        shapeDraft = (kind: mode.kind, start: pixels, current: pixels)
        syncMaskOverlays()
    }

    public func continueShapeDrag(at point: CGPoint) {
        guard shapeDragStartView != nil, let mode = shapeDragMode else { return }
        // The band moves in **source** space, so the next frame (a pan, a zoom, a resize) can put it
        // back on the picture: the hand's view point is converted once, here.
        if var draft = shapeDraft, let pixels = sourcePoint(forViewPoint: point) {
            draft.current = pixels
            shapeDraft = draft
            syncMaskOverlays()
        }
        // An adjustment follows the hand live (the same rule as a brush stroke: the pixels move
        // while the mouse is down, the history grows once on mouse-up).
        guard case .adjust(let maskID, let component, let kind) = mode,
              let startSource = shapeDragStartSource,
              let end = normalizedSourcePoint(forViewPoint: point) else { return }
        guard let shape = draggedShape(kind: kind, from: startSource, to: end) else { return }
        session?.setMaskComponentShape(maskID, component: component, shape: shape,
                                       commit: false, label: "")
    }

    /// Mouse-up: the geometry becomes the document — **one** commit, so ⌘Z takes the whole gesture
    /// back (for a creation that means the mask itself disappears).
    public func endShapeDrag(at point: CGPoint? = nil) {
        defer {
            shapeDragStartView = nil
            shapeDragStartSource = nil
            shapeDraft = nil
            syncMaskOverlays()
        }
        guard let mode = shapeDragMode, let start = shapeDragStartSource else { return }
        let endPoint = point ?? shapeDragStartView ?? .zero
        guard let end = normalizedSourcePoint(forViewPoint: endPoint),
              let shape = draggedShape(kind: mode.kind, from: start, to: end) else {
            shapeDragsRefused += 1
            // A refused creation must not stay armed forever: the next drag would be refused too.
            if case .create = mode { session?.pendingMaskShape = nil }
            return
        }
        switch mode {
        case .create(let kind):
            if session?.addShapeMask(kind, from: start, to: end) != nil {
                shapeDragsCreated += 1
            } else {
                shapeDragsRefused += 1
            }
        case .adjust(let maskID, let component, let kind):
            session?.setMaskComponentShape(maskID, component: component, shape: shape,
                                           commit: false, label: "")
            session?.commitEdit(label: Loc.t("调整{0}蒙版", String(describing: (kind.label))))
            shapeDragsAdjusted += 1
        }
    }

    /// Escape during a shape drag: nothing is written and nothing is committed.
    public func cancelShapeDrag() {
        shapeDragStartView = nil
        shapeDragStartSource = nil
        shapeDraft = nil
        syncMaskOverlays()
    }

    /// The shape a drag means, or nil when it is too short to be one (a click, not a gradient).
    private func draggedShape(kind: MaskCreationKind, from start: NormalizedPoint,
                              to end: NormalizedPoint) -> MaskShape? {
        guard let session else { return nil }
        let source = session.maskSourceSize
        guard MaskDragGeometry.isMeaningful(from: start, to: end, source: source) else { return nil }
        switch kind {
        case .linearGradient:
            return .linearGradient(MaskDragGeometry.linear(from: start, to: end))
        case .radialGradient:
            return .radialGradient(MaskDragGeometry.radial(center: start, to: end, source: source))
        default:
            return nil
        }
    }

    /// True when the armed drag is a **creation** (the inspector's 新建 menu is waiting for a
    /// gesture). Kept apart from `isShapeDragArmed` because the two now sit at different depths of
    /// the gesture stack: a creation outranks the control points (there is no mask yet), while the
    /// blanket adjust-drag ranks **behind** them (task 032).
    public var isShapeCreateArmed: Bool {
        if case .create = shapeDragMode { return true }
        return false
    }
    // MARK: mask control points (task 032)
    //
    // The canvas half of 「蒙版创建后应该产生多个控制点」. Three small pieces:
    //
    //   · the **grips** come from `MaskHandles.handles` (normalised, upright source frame) and are
    //     projected here — the only place that knows the crop, the straighten angle, the flips, the
    //     backing scale and the zoom, i.e. `LoupeFraming`/`LoupeMapping`. No second projection.
    //   · the **hit test** is `MaskHandles.hit`, in view **points**: the radius is the same on screen
    //     at 25 % and at 400 %.
    //   · the **drag** is `MaskCanvasController`'s (the same object that turns a drag into a stroke,
    //     so the "one gesture, one commit" rule is in one place), with
    //     `session.maskSourceSize` as its frame.

    /// The selected mask's adjustable component, with everything a grip needs.
    public struct MaskHandleTarget: Equatable {
        public var maskID: String
        public var component: Int
        public var shape: MaskShape
        public var feather: Double
    }

    /// The selected mask's drawn geometry, or nil when it has none (brush, colour, luminance,
    /// semantic — and no selection at all).
    public func maskHandleTarget() -> MaskHandleTarget? {
        guard let session, let target = session.selectedAdjustableShape(),
              let mask = session.edit.masks.first(where: { $0.id == target.maskID }),
              mask.components.indices.contains(target.component) else { return nil }
        return MaskHandleTarget(maskID: target.maskID, component: target.component,
                                shape: target.shape,
                                feather: mask.components[target.component].feather)
    }
    // MARK: the projection the mask chrome is drawn in (2026-10-27)

    /// The projection the **pixels on the canvas** are drawn with right now, plus the carry from it to
    /// what the eye is looking at.
    ///
    /// At rest it is the camera's own mapping and the identity carry — bit-for-bit the arithmetic this
    /// file always used (`1·p + 0` is `p`). During a stop change the canvas holds the *old* picture
    /// re-presented every display tick through a sampling window, which is **one similarity**
    /// (`LoupeZoomBridge.map(atProgress:)`) and not any camera's projection: the grips have to be
    /// projected by `bridge.fromMapping` — the mapping those pixels were laid out with — and then
    /// carried by that frame's own map. Exactly the rule `cropToolLayout(bridge:progress:)` follows
    /// for the crop frame, so the two overlays cannot disagree about where the picture is.
    public struct MaskPictureProjection: Equatable, Sendable {
        /// The mapping the pixels on the canvas were laid out with.
        public var mapping: LoupeMapping
        /// `p ↦ scale·p + offset`, in **device pixels**, y down. Identity when nothing is animating.
        public var carry: CropCarry
        /// Device pixels per point.
        public var pointScale: Double
    }

    /// Where the mask chrome belongs this instant, in the projection the canvas pixels are in.
    ///
    /// `progress` names the frame of a running bridge explicitly; left out, the progress the bridge has
    /// reached right now is used. A `viewport` override (the headless tests) is always the idle path:
    /// a bridge is measured against the live canvas, never against a size someone made up.
    public func maskPictureProjection(viewport: ImageSize? = nil,
                                      backingScale scaleOverride: Double? = nil,
                                      progress: Double? = nil) -> MaskPictureProjection? {
        let scale = scaleOverride ?? backingScale
        if viewport == nil, let bridge = zoomBridge {
            let frame = progress ?? zoomBridgeProgress()
            return MaskPictureProjection(mapping: bridge.fromMapping,
                                         carry: CropCarry(bridge.map(atProgress: frame)),
                                         pointScale: scale)
        }
        guard let framing = framing(viewport: viewport) else { return nil }
        return MaskPictureProjection(mapping: framing.mapping(of: viewState),
                                     carry: .identity, pointScale: scale)
    }
    // MARK: when the mask chrome is on the canvas at all

    /// One frame of a bridge, as the mask chrome was **drawn** on it: which bridge, at what progress,
    /// and the whole thing the overlay views were left holding.
    ///
    /// Recorded by the present tick itself (not reconstructed in a test), because the claim is about
    /// what the eye saw: the same tick, the same progress, the same curve.
    public struct MaskOverlayFrame: Equatable, Sendable {
        public let serial: Int
        public let progress: Double
        public let handles: MaskHandlesLayout?
        public let draft: MaskDraftShape?
    }

    /// The inspector switched to (or away from) the 蒙版 workspace.
    ///
    /// Away hides **for real**: both overlays stop drawing and are emptied, every gesture that was
    /// pointing at a canvas coordinate is dropped, and `syncMaskOverlays` refuses to compute anything
    /// (so a 120 Hz bridge cannot spend a line of arithmetic on chrome nobody can see).
    ///
    /// The armed 新建 state is deliberately **not** cleared — that is the panel's state, not a
    /// gesture's, and losing it would mean re-choosing 线性渐变 after a glance at 色彩. What is dropped
    /// is the rubber band and the drag, so coming back finds no half-drawn shape from another tab.
    public func setMasksWorkspaceActive(_ active: Bool) {
        guard masksWorkspaceActive != active else { return }
        masksWorkspaceActive = active
        guard !active else {
            syncMaskOverlays()
            return
        }
        // A grip drag in flight puts the shape back to what it was at mouse-down and commits nothing,
        // so a switch mid-drag leaves the document and the history exactly as they were.
        if maskCanvas.isDraggingHandle { maskCanvas.cancelHandleDrag() }
        shapeDragStartView = nil
        shapeDragStartSource = nil
        shapeDraft = nil
        maskHandlesOverlay.active = nil
        syncMaskOverlays()          // the gate now hides, empties and skips
    }

    /// **The only writer** of the mask overlays (2026-10-27).
    ///
    /// Six callers, one function: `setViewState` (every pan tick and every zoom tick), the bridge's own
    /// present tick (`presentZoomBridgeFrame`, with the very progress the pixels went up at),
    /// `finishZoomBridge`, `cancelZoomBridge`, `viewDidLayout` (a resize is a new projection) and
    /// `refreshMaskHandles` (a document or drag change). No timer of its own — the picture already has
    /// one, and a second timeline would drift against it.
    func syncMaskOverlays(progress: Double? = nil) {
        // 615 — the clone-source marker is a source-space overlay: it follows the same camera
        // callback (zoom, pan, projection changes) as the mask chrome.
        refreshCloneSourceMarker()
        guard masksWorkspaceActive else {
            maskOverlayHiddenSkips += 1
            hideMaskOverlays()
            return
        }
        guard let projection = maskPictureProjection(progress: progress) else {
            // No projection at all (no photo): draw nothing rather than something made up.
            maskHandlesOverlay.layout = nil
            draftOverlay.draft = nil
            return
        }
        maskOverlaySyncCount += 1
        maskHandlesOverlay.isHidden = false
        draftOverlay.isHidden = false
        maskHandlesOverlay.layout = maskHandlesLayout(projection)
        // The rubber band lives in **source pixels**; the projection is applied here, on every frame,
        // which is what makes it travel with a pan and with a zoom animation.
        if let draft = shapeDraft {
            func point(_ p: (x: Double, y: Double)) -> CGPoint {
                let v = projection.mapping.viewPoint(sourceX: p.x, sourceY: p.y)
                return CGPoint(x: projection.carry.applyX(v.x) / projection.pointScale,
                               y: projection.carry.applyY(v.y) / projection.pointScale)
            }
            draftOverlay.draft = MaskDraftShape(kind: draft.kind,
                                                start: point(draft.start),
                                                current: point(draft.current))
        } else {
            draftOverlay.draft = nil
        }
    }

    /// Leave nothing on screen and nothing to hit: no layout, no band, no highlight, not drawn.
    private func hideMaskOverlays() {
        if maskHandlesOverlay.layout != nil { maskHandlesOverlay.layout = nil }
        if draftOverlay.draft != nil { draftOverlay.draft = nil }
        if maskHandlesOverlay.active != nil { maskHandlesOverlay.active = nil }
        if !maskHandlesOverlay.isHidden { maskHandlesOverlay.isHidden = true }
        if !draftOverlay.isHidden { draftOverlay.isHidden = true }
    }

    func recordMaskOverlayFrame(serial: Int, progress: Double) {
        guard masksWorkspaceActive else { return }
        maskOverlayFollowFrames.append(MaskOverlayFrame(serial: serial, progress: progress,
                                                        handles: maskHandlesOverlay.layout,
                                                        draft: draftOverlay.draft))
        if maskOverlayFollowFrames.count > Self.maskOverlayFollowFrameLimit {
            maskOverlayFollowFrames
                .removeFirst(maskOverlayFollowFrames.count - Self.maskOverlayFollowFrameLimit)
        }
    }

    /// The views themselves, for the tests that measure what was **drawn** (`isHidden`, `frame`,
    /// `layout`, `draft`). A copy would be a second thing that could be right while the screen is wrong.
    var maskHandlesOverlayView: MaskHandlesOverlayView { maskHandlesOverlay }
    var maskDraftOverlayView: MaskDraftOverlayView { draftOverlay }
    var maskHandlesLayoutForTesting: MaskHandlesLayout? { maskHandlesOverlay.layout }
    var maskDraftForTesting: MaskDraftShape? { draftOverlay.draft }

    /// Grips and guides in view points for the overlay (and for the tests: this is what a click is
    /// hit-tested against).
    ///
    /// `viewport`/`backingScale` exist for the headless tests — without a window the canvas has no
    /// size and no scale, and a hit test must still be able to say "this point, in this frame".
    ///
    /// `nil` while the inspector is **not** showing the 蒙版 workspace: hidden chrome is not drawn, not
    /// hit-testable and not computed (see `setMasksWorkspaceActive`). A click where a grip used to be
    /// therefore belongs to the canvas — a pan — which is the second half of the report
    /// 「蒙版控件在退出蒙版菜单栏后应该隐藏」.
    public func maskHandlesLayout(viewport: ImageSize? = nil,
                                  backingScale scaleOverride: Double? = nil)
        -> MaskHandlesLayout? {
        guard masksWorkspaceActive,
              let projection = maskPictureProjection(viewport: viewport,
                                                     backingScale: scaleOverride) else { return nil }
        return maskHandlesLayout(projection)
    }

    /// The layout in one explicit projection — the projection is the *only* variable, so what is
    /// drawn, what is hit and what the tests measure cannot drift apart.
    private func maskHandlesLayout(_ projection: MaskPictureProjection) -> MaskHandlesLayout? {
        guard let target = maskHandleTarget() else { return nil }
        return MaskHandles.layout(shape: target.shape, feather: target.feather,
                                  source: cropSourceSize,
                                  mapping: projection.mapping,
                                  pointScale: projection.pointScale,
                                  carry: projection.carry)
    }

    /// The grip under `point` (view points), or nil.
    public func hitMaskHandle(atViewPoint point: CGPoint) -> MaskHandleKind? {
        guard let layout = maskHandlesLayout() else { return nil }
        return MaskHandles.hit(point, in: layout)
    }

    /// Pure version of "is a grip under this point" — what `gestureOwner` asks before
    /// `beginMaskHandleDrag` takes it (task 035 folded the canvas' priority chain into one function,
    /// and a router that began a drag as a side effect of being asked would fire twice).
    public func isMaskHandleArmed(atViewPoint point: CGPoint) -> Bool {
        hitMaskHandle(atViewPoint: point) != nil
    }

    /// Take the grip under the click. `true` means the click belongs to a control point and **must
    /// not** also start a pan or a shape-adjust drag — the caller returns on `true`.
    @discardableResult
    public func beginMaskHandleDrag(atViewPoint point: CGPoint,
                                    viewport: ImageSize? = nil,
                                    backingScale scaleOverride: Double? = nil) -> Bool {
        guard let framing = framing(viewport: viewport) else { return false }
        let scale = scaleOverride ?? backingScale
        let mapping = framing.mapping(of: viewState)
        guard let layout = maskHandlesLayout(viewport: viewport, backingScale: scale),
              let kind = MaskHandles.hit(point, in: layout) else { return false }
        let source = mapping.sourcePoint(viewX: Double(point.x) * scale,
                                         viewY: Double(point.y) * scale)
        guard source.x.isFinite, source.y.isFinite else { return false }
        let normalized = NormalizedPoint(source.x / max(framing.sourceWidth, 1),
                                        source.y / max(framing.sourceHeight, 1))
        guard maskCanvas.beginHandleDrag(kind, at: normalized) else { return false }
        maskHandlesOverlay.active = kind
        refreshMaskHandles()
        return true
    }

    /// One tick of a control-point drag. ⇧ = uniform (an ellipse keeps its aspect).
    public func continueMaskHandleDrag(atViewPoint point: CGPoint, uniform: Bool = false,
                                       viewport: ImageSize? = nil,
                                       backingScale scaleOverride: Double? = nil) {
        guard maskCanvas.isDraggingHandle, let framing = framing(viewport: viewport) else { return }
        let scale = scaleOverride ?? backingScale
        let source = framing.mapping(of: viewState)
            .sourcePoint(viewX: Double(point.x) * scale, viewY: Double(point.y) * scale)
        guard source.x.isFinite, source.y.isFinite else { return }
        maskCanvas.extendHandleDrag(to: NormalizedPoint(source.x / max(framing.sourceWidth, 1),
                                                       source.y / max(framing.sourceHeight, 1)),
                                    uniform: uniform)
        refreshMaskHandles()
    }

    /// Mouse-up: one commit, one ⌘Z.
    public func endMaskHandleDrag() {
        maskCanvas.endHandleDrag()
        maskHandlesOverlay.active = nil
        refreshMaskHandles()
    }

    /// Escape: the shape goes back, the history does not grow.
    public func cancelMaskHandleDrag() {
        maskCanvas.cancelHandleDrag()
        maskHandlesOverlay.active = nil
        refreshMaskHandles()
    }

    /// Rebuild the overlays from the live document and the current projection. Cheap (a dozen points)
    /// and idempotent: the overlay's setter compares before it redraws, so calling it on every mouse
    /// move is free. A document change does **not** move the picture, so the projection is the idle one
    /// unless a stop change happens to be travelling (then the running bridge's frame is used).
    public func refreshMaskHandles() {
        syncMaskOverlays()
    }

    /// Control-point drags committed through the canvas (one per ⌘Z).
    public var maskHandleDrags: Int { maskCanvas.maskHandleDrags }
    /// The grip the last drag took, for the status/QA line.
    public var lastMaskHandleLabel: String? { maskCanvas.lastHandleLabel }
    public var isMaskHandleDragging: Bool { maskCanvas.isDraggingHandle }
    // MARK: 旋转 / 裁切 (task 035)
    //
    // The canvas half of 「添加旋转/裁切工具」. Four small pieces, and none of them renders anything:
    //
    //   · the **frame** comes from `CropTool.layout` (the draft rect through the one projection), so a
    //     portrait file, a straightened frame and a flipped one are the same code path;
    //   · the **hit test** is `CropTool.hit`, in view points (the same size on screen at every zoom);
    //   · the **draft** lives in `CropToolController` — view state, never written to the document
    //     until 应用 (one `applyEdit`, one `commitEdit`, so one ⌘Z); a released 转动 is the one draft
    //     field that writes immediately (§088);
    //   · the **canvas** renders the document while the tool is on — the draft angle never reaches
    //     pixels, only `CropTool.layout`'s quad — which is what makes 「进入时显示完整图像」 true without
    //     touching the document.
    //
    // The frame is `session.maskSourceSize` — the upright frame the renderer ingested (task 028) —
    // and never `asset.width/height`, which are the whole file's display pixels, not the rung the
    // crop is measured in.

    public var isCropToolActive: Bool { cropTool.isActive }
    /// 123 — the acceptance's name for the same view state.
    public var isCropping: Bool { cropTool.isActive }
    /// 547 — 「变换模式」 is exactly the crop tool's open draft (the workspace enters it on seeing the
    /// card and leaves it through `endToolSession`/finish). One name for the gate and the menu row.
    public var isTransformModeActive: Bool { cropTool.isActive }

    /// What a press at `point` belongs to — **one** decision, in one place.
    ///
    /// The order is the gesture's depth: the crop tool first, because while it is on the canvas is a
    /// crop frame and nothing else (Phos gates every other canvas gesture on `cropMode` for the same
    /// reason, `local/src/swift-raw/Zenodeng_Phos/Sources/Phos/WorkspaceCanvasInput.swift:32`); then
    /// a mask's creation — an explicit 新建 outranks a sticky 修复/吸管 arm; then the eyedropper's
    /// one-shot, the mask's grips and its adjust drag; then the paint drag; then double-click; and
    /// last the pan. `LoupeCanvasView.mouseDown` switches on
    /// exactly this value, so a test can ask "who owns this click?" without synthesising an `NSEvent`
    /// — and the answer cannot drift from the shipped path.
    public func gestureOwner(atViewPoint point: CGPoint, clickCount: Int = 1) -> LoupeCanvasGesture {
        if isCropToolActive {
            // 354 — a double-click **on a guide line** is 「删除这一条」, not 「双击框内 = 应用」. The
            // line is drawn over the picture, so it is the innermost thing under the hand; every
            // other point keeps 337's rule.
            if clickCount >= 2, let mapping = cropMapping(),
               cropTool.guideLineHit(atViewPoint: CGPoint(x: Double(point.x) * backingScale,
                                                          y: Double(point.y) * backingScale),
                                     mapping: mapping) != nil {
                return .cropTool
            }
            return LoupeCanvasGesture.crop(clickCount: clickCount, hit: cropHit(atViewPoint: point))
        }
        if isShapeCreateArmed { return .maskCreate }
        if isEyedropperArmed { return .eyedropper }
        if session?.healTool == true { return .healClick }
        if isMaskHandleArmed(atViewPoint: point) { return .maskHandle }
        if isShapeDragArmed { return .maskShape }
        if maskCanvas.isArmed { return .paint }
        // 415 — in one click chain only the **even** press is a double-click.
        //
        // The zoom is a **stateless toggle** (`handleDoubleClick`: actual ⇄ fit), so `>= 2` made
        // every press after the second act: three clicks zoomed in then back out, four zoomed out
        // then in — the 「放大动画后立刻跳回适应」 the user reported. The owner's rule is
        // 「连续三次视为误触，按双击处理；2 次 + 2 次 = 放大又退回适应」, which is exactly the
        // parity law: 2 fires, 3 is ignored, 4 fires again.
        //
        // No counter and no interval constant: AppKit's `clickCount` already climbs monotonically
        // inside one chain and restarts at 1 once the chain breaks (`NSEvent.doubleClickInterval`
        // or a moved pointer), so a pause followed by another double-click needs no state here.
        //
        // The two other `>= 2` rules (the guide-line delete above, `LoupeCanvasGesture.crop`) are
        // **not** parity rules on purpose: each action changes its own precondition, so pressing a
        // third time cannot repeat it.
        if clickCount >= 2, clickCount.isMultiple(of: 2) { return .doubleClick }
        return .pan
    }

    /// The one frame the crop tool measures with. Same authority as the mask drag maths, so a portrait
    /// file's frame lands on its picture (task 028) and a review of this file can grep one call site.
    ///
    /// 2026-10-28 (P0-10): this is the frame **in the document's direction** — the crop tool's rect is
    /// measured in the turned frame (schema 9), so a 90° turn swaps the two numbers here and every
    /// consumer of this property (layout, `effectiveCrop`, the pixel readout, the clamp) is measuring
    /// the frame the user sees. At `quarterTurns == 0` it is `maskSourceSize` unchanged.
    public var cropSourceSize: ImageSize {
        let stored = session?.maskSourceSize ?? ImageSize(width: 1, height: 1)
        return (session?.edit.geometry ?? .identity).orientedSource(stored)
    }

    /// 显影 ▸ 裁切与旋转 (⌘R): enter, or — if it is already on — 应用 and leave.
    ///
    /// Entering does three things beyond the mode switch, and each is load-bearing: the mask tools are
    /// disarmed (they are canvas gestures too, and the frame owns every drag now), the camera goes to
    /// **fit** (the whole picture has to be visible to be cropped), and one render is requested for
    /// the preview document.
    @discardableResult
    public func toggleCropTool() -> Bool {
        if cropTool.isActive { return applyCropTool() }
        return beginCropTool()
    }

    @discardableResult
    public func beginCropTool() -> Bool {
        guard let session, session.mode == .loupe, session.anchorAsset != nil else {
            // A silent `false` here is indistinguishable from a broken shortcut: the menu item is greyed
            // by the same two conditions (`EditorWindowController.validateMenuItem`), so ⌘R in a window
            // with no anchor does *nothing at all*. Say so out loud instead.
            NSSound.beep()
            return false
        }
        guard cropTool.begin() else { return false }
        // 547 — 变换 and 「显示原图」 cannot both own the canvas: entering the frame leaves the decode
        // view *first*, so every later gate (`\`, the menu) sees a consistent state.
        if compare.showOriginal { _ = compare.setShowOriginal(false) }
        // 169: the bookkeeping starts on the photo the frame was opened on. Without this, the first
        // document write (the first straighten release) looked like a photo switch and detached.
        lastHandledAnchorID = session.anchorID
        // The camera is remembered and restored on exit: a precision tool is a temporary fit over the
        // session viewport (`local/src/swift-raw/Zenodeng_Phos/WINDOW_INTEGRATION.md:14`).
        cropEntryState = viewState
        // One gesture owner while the frame is up: no eyedropper, no shape drag, no brush.
        cancelEyedropper()
        if isShapeDragArmed { cancelShapeDrag() }
        session.pendingMaskShape = nil
        session.maskTool = .off
        // 213 — 适应 (and therefore the crop workspace's entry framing) is now `LoupeFraming.fitMargin`
        // inside `fitZoom`, so entering 裁切 no longer rescales the camera a second time.
        zoomToFit()
        armCropFrame(.entered)
        requestEditRender()
        focusCanvasForCrop()
        installCropReturnMonitor()
        return true
    }
    // MARK: ↵ applies the frame (2026-11-02)

    /// The frame is a canvas tool, so entering it gives the **canvas** the keyboard: `↵` / `Esc` then
    /// reach `LoupeCanvasView.keyDown`, which is where they have always been handled.
    ///
    /// The user's report was that `↵` did nothing: the workspace tab and the 裁切 card are AppKit/
    /// SwiftUI controls *beside* the canvas, and a click on one of them (or the card's own re-layout)
    /// can leave the first responder somewhere that is not the canvas — then the key is swallowed by a
    /// view that has no idea what a crop frame is. Focus is restored here, and [`cropReturnMonitor`]
    /// covers the case where the hand went back to a control list afterwards.
    private func focusCanvasForCrop() {
        guard cropTool.isActive, let window = canvasView.window else { return }
        if window.firstResponder is NSTextView { return }   // don't steal a field being typed in
        window.makeFirstResponder(canvasView)
    }

    private func installCropReturnMonitor() {
        guard cropReturnMonitor == nil else { return }
        cropReturnMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.handleCropReturn(event) else { return event }
            return nil
        }
    }

    private func removeCropReturnMonitor() {
        if let monitor = cropReturnMonitor { NSEvent.removeMonitor(monitor) }
        cropReturnMonitor = nil
    }

    /// Whether the window-level `↵` monitor is installed — the acceptance reads it to prove the
    /// monitor's lifetime is the frame's.
    var hasCropReturnMonitorForTesting: Bool { cropReturnMonitor != nil }

    /// `↵` applies the draft when the crop frame is up in this view's window. Internal for the test
    /// that pins the key binding without synthesising a whole event loop.
    func handleCropReturn(_ event: NSEvent) -> Bool {
        guard cropTool.isActive, event.type == .keyDown else { return false }
        guard event.window == nil || event.window === canvasView.window else { return false }
        let key = event.charactersIgnoringModifiers ?? ""
        guard key == "\r" || key == "\u{3}" else { return false }
        // A bare `↵`, or the keypad's Enter (which AppKit also tags `.numericPad` — and, on some
        // keyboards, `.function`). Anything the user *held* — ⌘, ⌥, ⇧, ⌃ — is not this binding.
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function])
        guard flags.isEmpty else { return false }
        if canvasView.window?.firstResponder is NSTextView { return false }
        // `true` = *consumed*, not "the document changed": an apply with nothing to write still closes
        // the frame, and the event must not fall through to a control that would beep.
        applyCropTool()
        return true
    }

    /// 213 — the camera is the same in and out of the crop workspace: `fitZoom` owns the 90 %. The
    /// property stays so the projection, the render job and `makeFrame` read one name.
    var currentCropWorkspaceFitScale: Double { Self.cropWorkspaceFitScale }

    /// 082 — the card's section resets (and its title) write the document; the frame on screen is the
    /// draft, so it is re-seeded from the new document and re-laid-out in the same turn.
    public func afterCropGeometryReset() {
        cropTool.reseedDraftFromDocument()
        if cropTool.isActive {
            refreshCropTool()
            requestEditRender()
        }
    }

    /// 086 — the **idempotent** entry the workspace switch uses: entering 变换 with the frame already
    /// up does nothing (the old `toggle` would have closed it). No document write, no history row and
    /// no camera change when it is already active.
    ///
    /// Silently does nothing when there is nothing to crop (no anchor, not in 单图 mode): a workspace
    /// click must not beep because the library is still loading. `workspaceDrivesCropMode` stays the
    /// 082 anti-proof switch.
    @discardableResult
    public func enterCropToolIfNeeded() -> Bool {
        guard workspaceDrivesCropMode else { return false }
        guard !cropTool.isActive else { return false }
        guard let session, session.mode == .loupe, session.anchorAsset != nil else { return false }
        return beginCropTool()
    }

    /// 082 — the **workspace** drives the mode: seeing the 裁切 card (变换) *is* being in 裁切 mode.
    ///
    /// 086 changed the leaving half: the user only asked for the frame to be there when 变换 is on and
    /// explicitly said not to add behaviour on the way out, so this no longer cancels the draft and
    /// leaving 变换 leaves the mode as it was. Still **view state**: entering writes neither the
    /// document nor the history.
    @discardableResult
    public func setCropWorkspaceActive(_ active: Bool) -> Bool {
        guard workspaceDrivesCropMode else { return false }
        // 169 §2b — the workspace's intent is remembered, because a photo switch has no tab change
        // to tell it what to do.
        cropWorkspaceWantsFrame = active
        if active { return enterCropToolIfNeeded() }
        // 086 keeps 082's leaving half: a workspace switch is not 「应用」, so it cancels the draft
        // rather than committing it, and the frame goes away with the card.
        guard cropTool.isActive else { return false }
        cancelCropTool()
        return true
    }

    /// ↵ (and 双击框内): the draft becomes the document, once.
    @discardableResult
    public func applyCropTool() -> Bool {
        finishCropTool(.confirm)
    }

    /// The card's 完成 button: the same write as ↵, through the same finish path.
    @discardableResult
    public func completeCropTool() -> Bool {
        finishCropTool(.done)
    }

    /// Esc: the frame goes away and **nothing** is written — the document, its revision and its
    /// history are exactly what they were before ⌘R.
    public func cancelCropTool() {
        finishCropTool(.cancel)
    }

    /// 123 — ↵, Esc and 完成 all arrive here. The three doors differ only in the `TransformFinish`
    /// they hand to `CropToolController.finish(_:)`; the mode, the camera and the workspace are
    /// handled once.
    @discardableResult
    public func finishCropTool(_ outcome: TransformFinish) -> Bool {
        guard cropTool.isActive else { return false }
        let applied = cropTool.finish(outcome)
        leaveCropTool()
        // 311 — the frame just committed a new document, so the loupe's stand-in key moved and the
        // cache has nothing under it. Warm it here as well as in the workspace's edit observer: a
        // loupe without that observer (a headless render, a detached canvas) still gets the fill,
        // and the provider's key set makes the second call free.
        if applied { warmAnchorHDPreview() }
        // 344 — 「每次裁切应用后都需要跟着更新 LowResFullFrame」. The commit above wrote the document
        // (crop, and whatever 拉直/透视/比例 travelled with it), so the one door is told here as well
        // as by the revision observer: a loupe without the session observer (a headless render, a
        // detached canvas) still gets the new whole picture, and the window makes the second call
        // free.
        if applied { noteLowResFullFrameStale() }
        if outcome != .cancel { onTransformConfirmed?() }
        // 202 ① — the **mode** left, whichever door was used. Published after the mode and the camera,
        // so a listener that switches the panel cannot race a still-open tool (a workspace switch
        // back with the frame up would cancel it a second time).
        onCropToolExit?()
        return applied
    }

    private func leaveCropTool() {
        removeCropReturnMonitor()
        if let previous = cropEntryState {
            // 072 §A1 — **动画**回到进入前 framing, not a cut. The endpoint is the entry camera
            // itself (`previous`, restored verbatim: same rung, same pan — nothing is re-fitted or
            // re-centred), and the travel there is the loupe's own stop-change bridge, forced on
            // because a crop change moves the picture's *content* as well as its ratio.
            let leaving = viewState
            setViewState(previous, forceAnimation: true)
            if viewState == previous, leaving != previous {
                cropExitAnimations += 1
            }
        }
        cropEntryState = nil
        refreshCropTool()
        requestEditRender()
    }

    /// 169 — **the photo-change decision**, in one place.
    ///
    /// `lastHandledAnchorID` is bookkeeping, not a trigger: it starts `nil` (the loupe exists before
    /// a photo is selected) and is synced whenever the tool opens. A document write (the first
    /// straighten release) must not look like a photo switch — that mismatch is the old
    /// 「第一次拖动旋转就丢框」. Only an actual anchor change or leaving the loupe acts.
    func handleCropPhotoChange() {
        let anchor = session?.anchorID
        let leftLoupe = session?.mode != .loupe
        let changedPhoto = anchor != lastHandledAnchorID
        guard changedPhoto || leftLoupe else { return }
        lastHandledAnchorID = anchor

        guard cropTool.isActive else { return }

        // Outside 裁切, or the module went away: the frame goes away without writing (task 035).
        guard changedPhoto, !leftLoupe, cropWorkspaceWantsFrame else {
            cropTool.detach()
            cropEntryState = nil
            refreshCropTool()
            return
        }

        // Staying on 裁切 and clicking another photo: the frame belongs to the new picture, so it is
        // re-seeded and re-armed in the same turn — no tab switch needed.
        cropEntryState = nil
        zoomToFit()
        armCropFrame(.photoChanged)
    }
    // MARK: 变换 ▸ 水平翻转 / 垂直翻转 (072 §F)

    /// 菜单 ▸ 变换 ▸ 水平翻转 (⌥⌘H) and 裁切工具栏的 水平 switch — **one** action, one field.
    ///
    /// The flip is a **document-level geometry action**: `GeometryGroup.flipHorizontal` is written
    /// through `applyEdit`, committed once, and undone by one ⌘Z. It used to be a *draft* flag of the
    /// crop tool, which meant the bar and the menu could disagree about it and the bar's switch was
    /// invisible to ⌘Z until the crop was applied. Now the document is the only place a flip lives, so
    /// the menu's tick, the bar's switch and S0's `uv` flip all read the same bit.
    @discardableResult
    public func flipHorizontal() -> Bool { flip(horizontal: true) }

    /// 菜单 ▸ 变换 ▸ 垂直翻转 (⌥⌘V) / 裁切工具栏的 垂直 switch.
    @discardableResult
    public func flipVertical() -> Bool { flip(horizontal: false) }

    /// The document's flips — what the menu ticks and the bar's two switches show.
    public var isFlippedHorizontally: Bool { session?.edit.geometry.flipHorizontal ?? false }
    public var isFlippedVertically: Bool { session?.edit.geometry.flipVertical ?? false }
    // MARK: 变换 ▸ 顺时针/逆时针旋转 90° (P0-10)

    /// 顺时针旋转 90° (⌘]) — the card's 右 button, the menu row and the shortcut, **one** verb.
    ///
    /// The document's geometry is the whole state: `quarterTurns` (0…3) turns the frame, the crop
    /// rect turns with it (`GeometryGroup.turn` → `CropMath.turnedClockwise`), and the straighten
    /// angle and the flips keep their numbers because they are measured in the frame the user sees.
    /// One `applyEdit` + one `commitEdit(coalesce: false)`, so ⌘Z takes a turn back in one press —
    /// a turn is a **discrete command**, never the continuation of whatever slider was last dragged.
    ///
    /// Four presses are the identity: the rect's edge arithmetic is exact (`1 − x` and a
    /// permutation), so turn 4 hands the renderer the same document it had at turn 0, and the frame
    /// comes back byte for byte (`QuarterTurnTests.testFourTurnsReturnTheSameFrame`).
    @discardableResult
    public func rotateQuarterClockwise() -> Bool { rotateQuarter(clockwise: true) }

    /// 逆时针旋转 90° (⌘[).
    @discardableResult
    public func rotateQuarterCounterClockwise() -> Bool { rotateQuarter(clockwise: false) }

    @discardableResult
    public func rotateQuarter(clockwise: Bool) -> Bool {
        guard let session, session.mode == .loupe, session.anchorID != nil else {
            NSSound.beep()      // nothing to turn: say so instead of a silent no-op
            return false
        }
        // 072's rule for a discrete geometry action: the turn is a click, not a gesture. 356 — it
        // **closes** a gesture's session (one row for the crop-so-far, or nothing) and never reopens
        // one, so a second press cannot take a different door because of what the first left behind;
        // and the row is committed before anything else can be, because `commitEdit` answers `nil`
        // inside a session (082 measured that on the shipped path: one press left `quarterTurns` at 0
        // and added no row).
        session.endToolSession(label: Loc.t("裁切与旋转"))
        // The frame the camera is measured in, **before** the turn — the picture is about to swap its
        // two dimensions, so a window centre in the old frame means something else in the new one.
        //
        // The unit matters: `viewState.centerX/Y` are **full-resolution turned-frame pixels**
        // (`LoupeFraming.sourceWidth`, i.e. the decode divided by its scale). `cropSourceSize` is
        // published the same way since 231 — `publishIngestedSource(_:decodeScale:)` divides the rung
        // by the scale it was decoded at, so the crop tool and the projection both describe the whole
        // file in **S1 source pixels**. That division is required: without it the 0.5 rung's `.full`
        // frame was drawn as the top-left 1/4 of the picture until the full rung landed (see
        // `docs/tasks/231-crop-enter-flash.md`). The framing is still the authority the camera itself
        // is laid out with, so the swap reads its dimensions.
        let framingBeforeTurn = framing()
        let frameBeforeTurn = ImageSize(width: Int((framingBeforeTurn?.sourceWidth ?? 1).rounded()),
                                        height: Int((framingBeforeTurn?.sourceHeight ?? 1).rounded()))
        let beforeTurn = session.edit.geometry
        var turned = false
        session.applyEdit { model in turned = model.turn(clockwise: clockwise) }
        guard turned else { return false }
        cropTool.remapDraft(for: clockwise ? .rotateCW : .rotateCCW, from: beforeTurn)
        // **The row is committed here, before anything else can be.** `commitEdit` answers `nil`
        // inside a tool session (the session owns the next snapshot), and a turn that lived only in
        // memory until 应用 is the 「点了一下没反应」 a crop session showed (082 measured it:
        // `quarterTurns` stayed 0 and no row was added). Writing the row first is also what P0-10
        // promised: one press, one snapshot, with or without the frame up.
        let committed = session.commitEdit(label: clockwise ? Loc.t("顺时针旋转 90°") : Loc.t("逆时针旋转 90°"),
                                           coalesce: false)
        // **The picture turned, so the camera turns with it** (2026-11-02). The window centre is stored
        // in the photograph's own (turned) pixels; a quarter turn renames those axes, so leaving the
        // number alone points the window at another part of the photograph — the picture jumps to one
        // side and, at a zoom where the canvas is smaller than the viewport, the rest of the canvas is
        // the matte. 「旋转后照片被推到左边、右边纯黑，缩放一下才对」 was exactly this: `⌘0` recomputes
        // the centre from the crop, so it looked like the zoom 「fixed」 the render.
        //
        // Clockwise: `(x, y) ↦ (H − y, x)`; counter-clockwise: `(x, y) ↦ (y, W − x)`, with `W × H` the
        // frame the camera was measured in before the press. `.fit` derives its centre from the crop,
        // so nothing is stored there to move.
        if viewState.mode == .actual {
            var next = viewState
            if clockwise {
                next.centerX = Double(frameBeforeTurn.height) - viewState.centerY
                next.centerY = viewState.centerX
            } else {
                next.centerX = viewState.centerY
                next.centerY = Double(frameBeforeTurn.width) - viewState.centerX
            }
            setViewState(next)
        }
        if cropTool.isActive { refreshCropTool() }
        requestEditRender()
        return committed
    }
    // MARK: 489 — 自动裁剪
    // MARK: 572 — 自动调整转发（AutoAdjustService）

    public typealias PendingAuto = AutoAdjustService.PendingAuto
    public typealias AutoAdjustWaitState = AutoAdjustService.AutoAdjustWaitState
    typealias AutoColorNoOpReason = AutoAdjustService.AutoColorNoOpReason
    typealias ColorCandidate = AutoAdjustService.ColorCandidate

    public var autoAdjustWait: AutoAdjustWaitState { autoAdjustService.autoAdjustWait }
    public var isWaitingForDecode: Bool { autoAdjustService.isWaitingForDecode }
    public var pendingAuto: PendingAuto? { autoAdjustService.pendingAuto }

    var lastAutoLightSampleIdentityForTesting: String? {
        autoAdjustService.lastAutoLightSampleIdentityForTesting
    }
    var lastAutoLightBlackOffsetInputForTesting: Double? {
        autoAdjustService.lastAutoLightBlackOffsetInputForTesting
    }
    var lastAutoColorMetricsForTesting: AutoColor.Metrics? {
        autoAdjustService.lastAutoColorMetricsForTesting
    }
    var lastAutoColorPlanForTesting: AutoColor.Plan? {
        autoAdjustService.lastAutoColorPlanForTesting
    }
    var lastAutoColorNoOpReasonForTesting: AutoColorNoOpReason? {
        autoAdjustService.lastAutoColorNoOpReasonForTesting
    }
    var lastAutoCompositePassCountForTesting: Int {
        autoAdjustService.lastAutoCompositePassCountForTesting
    }
    var measurementDecodeForTesting: ((URL, Double) throws -> LinearImage)? {
        get { autoAdjustService.measurementDecodeForTesting }
        set { autoAdjustService.measurementDecodeForTesting = newValue }
    }

    nonisolated(unsafe) static var autoLightGates: AutoLight.Gates {
        get { AutoAdjustService.autoLightGates }
        set { AutoAdjustService.autoLightGates = newValue }
    }

    static func autoBlackRawValue(min: Float, p001: Float, extremeCount: Int) -> Float {
        AutoAdjustService.autoBlackRawValue(min: min, p001: p001, extremeCount: extremeCount)
    }

    static func autoBlackOffset(for minChannel: Float) -> Double {
        AutoAdjustService.autoBlackOffset(for: minChannel)
    }

    @discardableResult
    public func autoCrop() -> Bool { autoAdjustService.autoCrop() }

    @discardableResult
    public func autoBlackOffset() -> Double? { autoAdjustService.autoBlackOffset() }

    public func lightPlanCandidate() -> AutoLight.Plan? { autoAdjustService.lightPlanCandidate() }

    func lightPlanCandidate(from document: EditModel?) -> AutoLight.Plan? {
        autoAdjustService.lightPlanCandidate(from: document)
    }

    @discardableResult
    public func autoWhiteBalance() -> WhiteBalanceSolve? { autoAdjustService.autoWhiteBalance() }

    func colorCandidate() -> ColorCandidate? { autoAdjustService.colorCandidate() }

    func colorCandidate(from document: EditModel?) -> ColorCandidate? {
        autoAdjustService.colorCandidate(from: document)
    }

    @discardableResult
    public func autoColor() -> Double? { autoAdjustService.autoColor() }

    @discardableResult
    public func autoLateralCA() -> LateralCAEstimate? { autoAdjustService.autoLateralCA() }

    @discardableResult
    public func autoVignette() -> VignetteEstimate? { autoAdjustService.autoVignette() }

    var opticsEstimateImageForTesting: LinearImage? {
        get { autoAdjustService.opticsEstimateImageForTesting }
        set { autoAdjustService.opticsEstimateImageForTesting = newValue }
    }

    var opticsEstimateProfileForTesting: LensProfile? {
        get { autoAdjustService.opticsEstimateProfileForTesting }
        set { autoAdjustService.opticsEstimateProfileForTesting = newValue }
    }

    var lastLateralCAEstimateForTesting: LateralCAEstimate? {
        autoAdjustService.lastLateralCAEstimateForTesting
    }

    var lastVignetteEstimateForTesting: VignetteEstimate? {
        autoAdjustService.lastVignetteEstimateForTesting
    }

    @discardableResult
    public func autoDevelop() -> Bool { autoAdjustService.autoDevelop() }

    @discardableResult
    public func autoAll() -> Bool { autoAdjustService.autoAll() }

    func runPendingAutoIfReady() { autoAdjustService.runPendingAutoIfReady() }

    func clearPendingAuto() { autoAdjustService.clearPendingAuto() }


    /// The document's quarter turn and the badge the 变换 card prints for it.
    public var quarterTurns: Int { session?.edit.geometry.quarterTurns ?? 0 }
    public var quarterTurnBadge: String { Self.quarterTurnBadge(for: quarterTurns) }

    /// `0°` / `90°` / `180°` / `270°` — clockwise, the number the badge shows and the one
    /// `tiff:Orientation` is derived from (`XMPOrientation`), so the panel and the sidecar agree.
    public static func quarterTurnBadge(for turns: Int) -> String {
        "\(GeometryGroup.normalizedQuarterTurns(turns) * 90)°"
    }

    public func canvasContextMenu(for event: NSEvent) -> NSMenu? {
        _ = event
        // 2026-11-28（用户口径）：「对着画布右键，不要出现『自动调整』，暂时不提供对画布右键的选项」。
        // 整个画布右键菜单**暂时关掉**：`LoupeCanvasView.menu(for:)` 拿到 nil 会落到 `super`（同样是
        // nil），所以右键在画布上什么都不弹。`autoAdjustMenuTarget` / `AutoAdjustMenuBuilder` 原样留着
        // ——网格、胶片条、浏览器那三个面的右键菜单不经过这里，不受影响。
        // 恢复时把下面这行换回：guard … → NSMenu → `AutoAdjustMenuBuilder.attach(to:session:target:)`。
        return nil
    }

    /// The projection the crop layout is built from at the current camera.
    func cropMapping(viewport: ImageSize? = nil) -> LoupeMapping? {
        if let framing = framing(viewport: viewport) {
            return framing.mapping(of: viewState)
        }
        // No projection yet (no photo at all): draw the frame against the session's own upright
        // frame same as everything else, rather than return nothing. Same authority, same maths.
        // 088: the angle here is the **document's**, not the draft's — drawing the frame is the only
        // thing the draft angle moves while the slider is held.
        let size = viewport ?? viewportPixels
        let frame = cropSourceSize
        return LoupeFraming(viewport: size,
                            sourceWidth: Double(frame.width),
                            sourceHeight: Double(frame.height),
                            crop: .full,
                            straightenDegrees: session?.edit.geometry.straightenDegrees ?? 0,
                            flipH: isFlippedHorizontally,
                            flipV: isFlippedVertically).mapping(of: viewState)
    }

    /// The layout the **pixels on the canvas** are drawn at, `progress` of the way through a stop
    /// change (2026-10-27 ②: 「裁切框在缩放动画中不跟着动」).
    ///
    /// A bridge frame is not a camera: the pixels are the *previous* projection's picture carried by
    /// one similarity (`LoupeZoomBridge.map(atProgress:)`). So the frame is projected by the very
    /// mapping those pixels were laid out with (`bridge.fromMapping`) and then carried by that same
    /// map — one transform, the same one the present pass drew with, in the same tick. At `progress 0`
    /// the carry is the identity (the frame does not move on the first frame); at `progress 1` it is
    /// the target camera's, value for value.
    func cropToolLayout(bridge: LoupeZoomBridge, progress: Double) -> CropToolLayout? {
        guard cropTool.isActive else { return nil }
        return cropTool.layout(mapping: bridge.fromMapping, source: cropSourceSize,
                               pointScale: backingScale,
                               carry: CropCarry(bridge.map(atProgress: progress)))
    }

    /// The grip under `point` (view points): corner, edge, `.inside` or `.outside`. `nil` only when
    /// the tool is off.
    public func cropHit(atViewPoint point: CGPoint) -> CropToolHandle? {
        // 489 — while 引导线 is armed the frame is not drawn and does not take a press: the whole
        // canvas belongs to the line gesture (`beginCropDrag`'s guide branch).
        guard !cropTool.isGuideLinesArmed, let layout = cropToolLayout() else { return nil }
        return CropHitTester.hit(at: point, in: layout)
    }

    /// The layout the overlay view is **drawing** at this instant (`nil` when the tool is off).
    ///
    /// ① is a claim about the view and the camera agreeing, so the number has to come from the view —
    /// recomputing `cropToolLayout()` in the test would pass even if `syncCropOverlay` were never
    /// called.
    var cropOverlayLayoutForTesting: CropToolLayout? { cropOverlay.layout }
    // MARK: - 361 — what the overlay is actually stroking, and where it sits

    /// The segments the overlay is **drawing** — points, in the overlay's own space. Read straight off
    /// the view (like `cropOverlayLayoutForTesting`), so an acceptance that says 「画完可见」 measures
    /// the drawing and not a re-derivation of it.
    public var cropOverlayGuideLines: [CropToolSegment] { cropOverlay.guideLines }

    /// The camera the *next* sync would use, for a test that wants to express a gesture in **source
    /// pixels** and press at the right view point. Nothing in the app reads it.
    public var guideLineMapping: LoupeMapping? { cropMapping() }

    /// 361 — **the occlusion audit.** The overlay view itself, so a test can print its sibling index
    /// among the canvas' layers, its frame, `isHidden`, `alphaValue` and `wantsLayer` — the four
    /// answers to 「线画了但被挡住了 / 被裁掉了」. `private` stays `private` for every other reader.
    public var cropOverlayViewForAudit: NSView { cropOverlay }

    /// 197 — the document the **frame job** would render at this instant, read out of `makeJob`
    /// itself: the queue gets exactly this edit, so a test cannot pass on a re-derivation of it.
    var frameJobEditForTesting: EditModel? { makeJob(kind: .scheduled)?.edit }

    /// **Is the frame really on screen?** — the 2026-10-27 card's acceptance.
    ///
    /// `isCropToolActive` is a fact about the tool; it says nothing about the overlay the user is
    /// supposed to see. This asks the view itself: it is not hidden, it is in a parent, that parent has
    /// a window, it has a laid-out rect, and it is drawing a frame (`layout != nil`). A tool that went
    /// active while the overlay stayed hidden fails here, which is exactly the failure a "点图标就进入
    /// 裁切模式" claim can hide.
    var isCropOverlayOnScreenForTesting: Bool {
        !cropOverlay.isHidden
            && cropOverlay.superview != nil
            && cropOverlay.window != nil
            && cropOverlay.layout != nil
            && cropOverlay.frame.width > 1
            && cropOverlay.frame.height > 1
    }

    /// Take the press. `true` means the canvas is dragging the frame and must not pan.
    @discardableResult
    public func beginCropDrag(atViewPoint point: CGPoint, rotate: Bool = false,
                              viewport: ImageSize? = nil,
                              backingScale scaleOverride: Double? = nil,
                              clickCount: Int = 1) -> Bool {
        guard cropTool.isActive, let framing = framing(viewport: viewport) else { return false }
        let scale = scaleOverride ?? backingScale
        // 354 — the lines come **first**: they are drawn on top of the picture, and with the tool
        // armed 337's rule was 「按哪儿都开始新线」, which made an existing line impossible to grab.
        // A press on a line is now 「move it」 (body) / 「move this end」 (endpoint), and a
        // double-click on it is 「删除这一条」 — every press that misses a line falls through to the
        // two stroke branches below, unchanged.
        let devicePoint = CGPoint(x: Double(point.x) * scale, y: Double(point.y) * scale)
        let guideMapping = framing.mapping(of: viewState)
        // 489 — **the frame's resize grips win an overlap.** While 引导线 is armed the whole canvas
        // is the line tool (the branch below); with it off the frame is on top both in `draw` and
        // here, so a press that lands on a corner/edge handle drags the frame even if a guide line's
        // endpoint or body is under the same pixel. Inside/outside still fall through to the line:
        // the request was about the controls, not about swallowing the whole frame interior.
        if !cropTool.isGuideLinesArmed, !cropTool.isDrawStraightenArmed {
            let layout = cropTool.layout(mapping: guideMapping, source: cropSourceSize,
                                         pointScale: scale)
            if CropHitTester.hit(at: point, in: layout).isResizing {
                let started = cropTool.beginDrag(atViewPoint: point,
                                                 mapping: guideMapping,
                                                 source: cropSourceSize, pointScale: scale,
                                                 rotate: rotate)
                refreshCropTool()
                return started
            }
        }
        if !cropTool.isDrawStraightenArmed {
            if clickCount >= 2 {
                if cropTool.deleteGuideLine(atViewPoint: devicePoint, mapping: guideMapping) {
                    syncGuideLines()
                    refreshCropTool()
                    return true
                }
            } else if cropTool.beginGuideLineDrag(atViewPoint: devicePoint, mapping: guideMapping) {
                syncGuideLines()
                return true
            }
        }
        // 328 — armed with 画线拉直, a press on **any** point starts a line: no grip is taken, no
        // frame is drawn, and `⌘` is not a rotation (the whole canvas is the straighten tool while
        // the button is on, exactly like Lightroom's 拉直工具). The mapping is not needed until the
        // release — the stroke is in view points.
        if cropTool.isDrawStraightenArmed {
            let started = cropTool.beginDrawStraighten(atViewPoint: point)
            if started { syncStraightenStroke() }
            return started
        }
        // 337 — armed with 引导线, a press starts a guide-line stroke on the same terms: no grip is
        // taken, no frame is redrawn, and `⌘` is not a rotation.
        if cropTool.isGuideLinesArmed {
            let started = cropTool.beginGuideLine(atViewPoint: point)
            if started { syncGuideLines() }
            return started
        }
        let started = cropTool.beginDrag(atViewPoint: point,
                                         mapping: framing.mapping(of: viewState),
                                         source: cropSourceSize, pointScale: scale,
                                         rotate: rotate)
        refreshCropTool()
        return started
    }

    /// One tick of a frame drag (or of a ⌘-rotation). No render is requested per tick: a crop drag
    /// only moves the overlay, which is AppKit, not the graph. The exception is the rotation, which
    /// moves the *picture* — the bar's `onChange` asks for that frame.
    public func continueCropDrag(atViewPoint point: CGPoint,
                                 viewport: ImageSize? = nil,
                                 backingScale scaleOverride: Double? = nil) {
        // 328 — a stroke only moves the line: no clamp, no layout, so the frame is byte-identical
        // from mouse-down to mouse-up (§2 / §4.4).
        if cropTool.isDrawingStraighten {
            cropTool.continueDrawStraighten(atViewPoint: point)
            syncStraightenStroke()
            return
        }
        if cropTool.isDrawingGuideLine {
            cropTool.continueGuideLine(atViewPoint: point)
            syncGuideLines()
            return
        }
        // 354 — a hand on a guide line: screen point → source pixel → stored. No solve, no write:
        // one drag is one history row, and it is written on the release.
        if cropTool.isDraggingGuideLine {
            guard let framing = framing(viewport: viewport) else { return }
            let scale = scaleOverride ?? backingScale
            cropTool.continueGuideLineDrag(atViewPoint: CGPoint(x: Double(point.x) * scale,
                                                                y: Double(point.y) * scale),
                                           mapping: framing.mapping(of: viewState))
            syncGuideLines()
            return
        }
        guard cropTool.isActive, cropTool.isDragging, let framing = framing(viewport: viewport) else {
            return
        }
        let scale = scaleOverride ?? backingScale
        // 088: a tick changes the draft only — the frame turns, the picture does not re-render.
        cropTool.continueDrag(atViewPoint: point, mapping: framing.mapping(of: viewState),
                              source: cropSourceSize, pointScale: scale)
        refreshCropTool()
    }

    /// Mouse-up: the draft stays; a 转动 gesture writes its angle **once** (one history row and one
    /// frame), a crop gesture writes nothing (the draft still waits for 应用).
    public func endCropDrag() {
        // 328 — the release of a 画线拉直 stroke: measure, apply once, and leave the line up for 0.3 s.
        if cropTool.isDrawingStraighten {
            if let framing = framing() {
                _ = cropTool.endDrawStraighten(mapping: framing.mapping(of: viewState),
                                               pointScale: backingScale)
            } else {
                cropTool.cancelDrawStraighten()
            }
            syncStraightenStroke()
            refreshCropTool()
            return
        }
        // 337 — the release of a guide-line stroke: fit, and (only if every residual is inside
        // 0.05°) one document write and one row. The line stays up for its 0.3 s flash.
        if cropTool.isDrawingGuideLine {
            if let framing = framing() {
                _ = cropTool.endGuideLine(mapping: framing.mapping(of: viewState),
                                          pointScale: backingScale)
            } else {
                cropTool.cancelGuideLines()
            }
            syncGuideLines()
            refreshCropTool()
            return
        }
        // 354 — the release of a guide-line **edit** (body or endpoint): re-solve once, one row.
        if cropTool.isDraggingGuideLine {
            if let framing = framing() {
                _ = cropTool.endGuideLineDrag(mapping: framing.mapping(of: viewState))
            } else {
                _ = cropTool.cancelGuideLineDrag()
            }
            syncGuideLines()
            refreshCropTool()
            return
        }
        let angle = cropTool.draft.straighten
        let committed = session?.edit.geometry.straightenDegrees ?? angle
        cropTool.endDrag()
        if cropTool.isActive, angle != CropTool.clampStraighten(committed) {
            _ = cropTool.commitStraighten()
        }
        refreshCropTool()
    }

    /// Escape mid-drag.
    public func cancelCropDrag() {
        // 354 — a hand on a guide line: Esc puts the endpoints back where the drag found them.
        if cropTool.cancelGuideLineDrag() {
            syncGuideLines()
            refreshCropTool()
            return
        }
        if cropTool.isDrawingStraighten || cropTool.isDrawStraightenArmed {
            cropTool.cancelDrawStraighten()
            syncStraightenStroke()
            refreshCropTool()
            return
        }
        if cropTool.isDrawingGuideLine || cropTool.isGuideLinesArmed {
            cropTool.cancelGuideLines()
            syncGuideLines()
            refreshCropTool()
            return
        }
        cropTool.cancelDrag()
        refreshCropTool()
    }

    /// 328 — §2's 「Esc 或再点按钮 = 取消」: while 画线拉直 is armed (or a stroke is in flight) Escape
    /// drops **the line**, not the 裁切 draft, and writes nothing. Returns `true` when it consumed the
    /// key, so a second Escape is still the tool's own cancel.
    @discardableResult
    public func cancelStraightenDrawIfArmed() -> Bool {
        // 337 — 引导线 answers the same Escape, and on the same terms: it drops the lines, never the
        // 裁切 draft, and writes nothing.
        if cropTool.isDrawingGuideLine || cropTool.isGuideLinesArmed
            || cropTool.guideLineStroke != nil || !cropTool.guideLines.isEmpty {
            cropTool.cancelGuideLines()
            syncGuideLines()
            refreshCropTool()
            return true
        }
        guard cropTool.isDrawingStraighten || cropTool.isDrawStraightenArmed
                || cropTool.straightenStroke != nil else { return false }
        cropTool.cancelDrawStraighten()
        syncStraightenStroke()
        refreshCropTool()
        return true
    }

    /// 328 — push the stroke the controller is holding at the overlay. One assignment, no layout pass:
    /// this is the only path a live line travels, so a stroke can never reach `clampToView`.
    func syncStraightenStroke() {
        cropOverlay.straightenStroke = cropTool.straightenStroke
        cropOverlay.straightenStrokeAlpha = cropTool.straightenStrokeAlpha
    }

    /// 337 — the accepted lines (dim), the live stroke (white) and the withdrawn one (red).
    ///
    /// 354 — the accepted lines are **re-projected here, from source pixels**, with the camera the
    /// overlay is about to be drawn with; the overlay only ever receives view points it can stroke.
    /// `nil` mapping (no photo yet) draws no line: a view point without a projection would be the
    /// cached coordinate this task removed.
    ///
    /// 361 — **the projection is in device pixels and the overlay strokes in points.** `cropMapping()`'s
    /// viewport is `viewportPixels`, and `guideLineSegments` is documented in device pixels, while the
    /// overlay is an AppKit view whose `frame` is `container.bounds` in points — the same divisor
    /// `cropTool.layout`'s `pointScale` applies to the frame (`cropToolLayout`) and `layoutCropBar`
    /// applies to the bar. Without it every line lands at 2× on a Retina canvas, outside the overlay's
    /// own bounds, and NSView clips to bounds: 「引导线没有显示出来」 with the data present all along.
    /// That is also why the fix is here and not in the projection (354's `P → R → view` is untouched).
    func syncGuideLines() {
        // **One projection per sync** — and none at all when there is nothing to project, so a zoom
        // or a pan on a document without guide lines costs exactly the calls it always did (333's
        // `framingCalls == 1` per wheel event is an assertion about that budget).
        if cropTool.guideLines.isEmpty && cropTool.rejectedGuideLine == nil {
            cropOverlay.guideLines = []
            cropOverlay.rejectedGuideLine = nil
            guideLineSyncMapping = nil
        } else if let mapping = cropMapping() {
            // **361 reverse gate ③** — `true` hands the device-pixel walk straight to the overlay
            // (354's shape, and the bug behind 「跑到画面最下方、出画布」). Shipping is `false`.
            let scale = guideLinesSkipPointScale ? 1 : (backingScale > 0 ? backingScale : 1)
            guideLineSyncMapping = mapping
            cropOverlay.guideLines = cropTool.guideLineSegments(mapping: mapping).map {
                CropToolSegment(a: CGPoint(x: $0.a.x / scale, y: $0.a.y / scale),
                                b: CGPoint(x: $0.b.x / scale, y: $0.b.y / scale))
            }
            if let rejected = cropTool.rejectedGuideLine {
                let p = cropTool.guideLineProjection(mapping: mapping)
                let a = p.screenPoint(rejected.a), b = p.screenPoint(rejected.b)
                cropOverlay.rejectedGuideLine = CropToolSegment(a: CGPoint(x: a.x / scale, y: a.y / scale),
                                                                b: CGPoint(x: b.x / scale, y: b.y / scale))
            } else {
                cropOverlay.rejectedGuideLine = nil
            }
        } else {
            // No projection at all (no photo yet): a view point without a mapping would be the
            // cached coordinate this task removed, so draw nothing.
            cropOverlay.guideLines = []
            cropOverlay.rejectedGuideLine = nil
            guideLineSyncMapping = nil
        }
        cropOverlay.guideLineStroke = cropTool.guideLineStroke
        cropOverlay.guideLineStrokeAlpha = cropTool.guideLineStrokeAlpha
        cropOverlay.rejectedGuideLineAlpha = cropTool.rejectedGuideLineAlpha
        // 489 — the two view-state facts the user asked for: the frame is hidden while the line
        // tool is armed, and the lines drop to 50 % once it is off. Both ride every sync, so a
        // switch, a zoom, a pan and a draft tick all keep them in step.
        cropOverlay.guideLinesArmed = cropTool.isGuideLinesArmed
        cropOverlay.appliedGuideLineAlpha = cropTool.isGuideLinesArmed ? 1 : 0.5
    }

    /// Rebuild the overlay and the bar from the live draft. Cheap (a dozen points) and idempotent.
    ///
    /// 169 §0 — this is now a **thin caller** of `armCropFrame`, the one entry that decides whether
    /// the chrome is visible and re-seeds the draft for the photo it belongs to. Every other caller
    /// (mode change, tab switch, resize, photo switch, draft tick) goes through the same function.
    public func refreshCropTool() {
        // 188 — a draft change may move the **canvas**, and the frozen frame must not outlive it.
        invalidateCanvasGeometryIfMoved()
        armCropFrame(.refresh)
    }
    // MARK: - 387 · 「降噪中」 的居中卡片

    /// The card's own state — the acceptance reads what was **laid down**, not a re-derivation.
    var denoiseHUDStateForTesting: DenoiseProgressOverlay.State { denoiseHUD.state }
    var denoiseLaydownForTesting: DenoiseProgressOverlay.Laydown? { denoiseHUD.lastLaydown }
    var denoiseHUDViewForTesting: DenoiseProgressOverlay { denoiseHUD }
    /// `true` while the 0.5 s ticker is armed. ⑧ needs it `false` the moment the run ends.
    var isDenoiseTimerRunningForTesting: Bool { denoiseTicker?.isValid ?? false }
    /// **The reverse gate ⑲ number**: how many timers this controller ever created are still valid.
    ///
    /// Reading `denoiseTicker` alone cannot see the bug — a controller that forgets `invalidate()`
    /// still sets its own field to `nil`, while the run loop keeps firing the closure every 0.5 s. This
    /// counts the objects, so 「forgot to invalidate」 reads as ≥ 1 and cannot hide.
    var liveDenoiseTickerCountForTesting: Int { denoiseTickerAudit.filter(\.isValid).count }
    /// How many timers were ever created (a run that never started one reads 0).
    var denoiseTickerCountForTesting: Int { denoiseTickerAudit.count }
    /// How many times the card was laid down — the number ⑫ counts over a second.
    var denoiseLaydownCountForTesting: Int { denoiseLaydownCount }
    /// The long-running refresh cadence ⑫ measures: the largest gap between two consecutive laydowns
    /// of the current run. ≤ 1.0 s is 「1 s 内至少刷新 2 次」.
    var denoiseLongestLaydownGapForTesting: TimeInterval {
        guard denoiseLaydownTimes.count >= 2 else { return .infinity }
        var longest: TimeInterval = 0
        for (a, b) in zip(denoiseLaydownTimes, denoiseLaydownTimes.dropFirst()) {
            longest = max(longest, b.timeIntervalSince(a))
        }
        return longest
    }
    /// Reset the cadence measurement, so a test can time one window instead of the whole run.
    func resetDenoiseLaydownTimesForTesting() { denoiseLaydownTimes = [] }

    /// **The only writer** of the card. Called from the observation bridge (a run started/finished, a
    /// photo switch), from the 0.5 s ticker, and from `viewDidLayout` (a resize is a new canvas).
    ///
    /// Order matters: the session's two flags are read **first** and the ticker's life is settled
    /// against them, so the idle case returns before `framing()` is ever touched. That is not
    /// cosmetic — `framingCalls` is a measured number (333 ④: one wheel event = one projection), and a
    /// hidden card must cost zero.
    func refreshDenoiseHUD() {
        let running = session?.isDenoiseRunning ?? false
        let denoisingID = running ? session?.denoiseAssetID : nil
        let anchorID = session?.anchorID

        // 479 §2.3 — three states, in this order:
        //   · the anchor **is** the photo being denoised ⇒ 「降噪中」 with a live clock (387's rule);
        //   · the anchor is still **waiting** in the batch  ⇒ 「等待降噪」, elapsed `0:00`, ticker dead;
        //   · anything else                                     ⇒ hidden (387's resting state).
        if let denoisingID, anchorID == denoisingID {
            syncDenoiseClock(running: running, assetID: denoisingID, ticking: true)
            let asset = session?.assets.first { $0.id == denoisingID }
            let lines = DenoiseProgressOverlay.lines(state: .running,
                                                     width: asset?.width, height: asset?.height,
                                                     elapsed: denoiseElapsed())
            layDownDenoiseHUD(lines: lines, state: .running)
            return
        }
        if running, let anchorID, session?.denoiseQueuedAssetIDs.contains(anchorID) == true {
            // 479 ② — a queued photo is not ticking. The timer is invalidated **here**, not left to a
            // ticker nobody draws: 「0:00 一直是 0:00」 is measured by the absence of that timer.
            syncDenoiseClock(running: true, assetID: denoisingID, ticking: false)
            let asset = session?.assets.first { $0.id == anchorID }
            let lines = DenoiseProgressOverlay.lines(state: .queued,
                                                     width: asset?.width, height: asset?.height,
                                                     elapsed: 0)
            layDownDenoiseHUD(lines: lines, state: .queued)
            return
        }
        // Hidden. A live run keeps its start time (switching away and back does not restart the clock),
        // but no card ⇒ no ticker: the queued/hidden spell is exactly zero timer.
        if running {
            syncDenoiseClock(running: true, assetID: denoisingID, ticking: false)
        } else {
            syncDenoiseClock(running: false, assetID: nil, ticking: false)
        }
        denoiseHUD.state = .hidden
        denoiseHUD.lastLaydown = nil
    }

    /// The one place a visible card is built: centre it on the canvas, clamp it inside the container,
    /// then hand the frame to the view. Size and position are 387's, unchanged — only the strings and
    /// the state differ between 「降噪中」 and 「等待降噪」.
    private func layDownDenoiseHUD(lines: [String], state: DenoiseProgressOverlay.State) {
        // The overlay is pinned to `container.bounds` (same origin, same size, `autoresizingMask`), so
        // the clamp host is the container's own rect — the same one every other canvas overlay is laid
        // out in, and the rect §2.5 names.
        let laydown = DenoiseProgressOverlay.laydown(lines: lines,
                                                   center: canvasBoxCenter(),
                                                   containerBounds: container.bounds)
        denoiseHUD.lastLaydown = laydown
        denoiseHUD.state = state
        denoiseLaydownCount += 1
        denoiseLaydownTimes.append(Date())
    }

    /// Start / stop the clock and the ticker.
    ///
    /// 479 — `assetID` is part of the clock's identity now: when a batch advances, the next item has a
    /// different id and its clock must start at `0:00`, not inherit the previous photo's seconds. A
    /// change of id invalidates the old ticker and re-seeds `denoiseStartedAt`.
    ///
    /// `ticking` is the card's visibility: only a `.running` card needs the 0.5 s timer. A queued or
    /// hidden card keeps `denoiseStartedAt` (so returning to the running photo resumes the real elapsed
    /// time) but has **no** live timer.
    private func syncDenoiseClock(running: Bool, assetID: String?, ticking: Bool) {
        guard running, let assetID else {
            denoiseStartedAt = nil
            denoiseClockAssetID = nil
            // ⑧ reverse gate ⑲: a hidden card is not enough — the timer has to die, or a 0.5 s
            // closure keeps a dead run alive.
            denoiseTicker?.invalidate()
            denoiseTicker = nil
            return
        }
        if denoiseClockAssetID != assetID || denoiseStartedAt == nil {
            denoiseStartedAt = Date()
            denoiseClockAssetID = assetID
            denoiseTicker?.invalidate()
            denoiseTicker = nil
        }
        guard ticking else {
            denoiseTicker?.invalidate()
            denoiseTicker = nil
            return
        }
        guard denoiseTicker == nil else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.refreshDenoiseHUD()
        }
        timer.tolerance = 0
        // `.common`, not `.default`: otherwise every slider drag (event tracking mode) freezes the
        // elapsed time — §5.2 of the ticket, and the reason the zoom bridge's ticker does the same.
        RunLoop.main.add(timer, forMode: .common)
        denoiseTicker = timer
        denoiseTickerAudit.append(timer)
    }

    /// Seconds since this run started, and `0` when there is no run (a defensive answer, never drawn).
    private func denoiseElapsed() -> Double {
        guard let started = denoiseStartedAt else { return 0 }
        return max(0, Date().timeIntervalSince(started))
    }

    /// 已用时间的格式：`分:秒`，分钟不补零、秒两位、**不转小时**（3665 s ⇒ `61:05`，⑪）。
    static func denoiseElapsed(_ seconds: Double) -> String {
        DenoiseProgressOverlay.elapsedText(seconds)
    }

    /// 387/392 — **the card sits in the middle of the UI, not on the photograph.**
    ///
    /// 2026-11-12（用户）：「降噪中的提示目前会随着界面缩放而修改位置？降噪中固定在UI的中间」。
    /// 之前这里优先返回 `photoRect` 的中心，于是缩放/平移照片时卡片跟着跑 —— 用户要的是它钉在
    /// 画布可视区正中。`framing()` 因此不再参与，`denoisePhotoRectInView()` 一并删掉。
    ///
    /// 画布中心在窗口 resize 时会动，那是应该的：它跟的是 **UI**，不是照片。
    ///
    /// 392 的两张卡（降噪 / HDR 合成）走**同一个函数**：卡片的居中规则只有一条，写在两处就会
    /// 有一天只改一处。
    private func canvasBoxCenter() -> CGPoint {
        CGPoint(x: container.bounds.midX, y: container.bounds.midY)
    }
    // MARK: - 463 · 「文件不在原位置」 横幅

    /// **The only writer** of the banner. Called from the observation bridge (a missing flag moved,
    /// the anchor changed), `viewDidLoad` and `viewDidLayout`.
    ///
    /// The condition is deliberately the **anchor's own** flag: a stack member's missing file is a
    /// badge on the representative, not a banner over a different photo. The banner disappears the
    /// moment a re-stat finds the file again — no dismissal needed, the fact changed.
    func refreshMissingBanner() {
        let missing = session?.mode == .loupe && session?.anchorAsset?.isMissing == true
        missingBanner.isHidden = !missing
        guard missing else { return }
        // The 1920 px stand-in answers "what did this photo look like"; it must not answer for a
        // file that no longer exists. Taking it down here is what makes the user see the matte plus
        // the sentence instead of a stale HD JPEG.
        if firstFramePlaceholderPhoto != nil {
            firstFramePlaceholderToken?.cancel()
            firstFramePlaceholderToken = nil
            canvasView.hideFirstFramePlaceholder()
            firstFramePlaceholderPhoto = nil
            firstFramePlaceholderPixelSize = nil
            firstFramePlaceholderOrientation = nil
        }
        if awaitingFirstFrameContent { firstFrameContent = .blank }
        layoutMissingBanner()
    }

    func layoutMissingBanner() {
        guard !missingBanner.isHidden else { return }
        missingBanner.layout(in: container.bounds)
    }

    /// The acceptance reads what is on screen, including the buttons' titles and whether the card
    /// is up at all. Internal: only tests and this file ask.
    var missingBannerForTesting: MissingFileBannerView { missingBanner }
    // MARK: - 392 · 「HDR 合成」 的居中卡片

    /// 卡片自己的状态 —— 验收读的是**真正铺下去的那一帧**，不是重新推导一遍。
    var hdrHUDStateForTesting: ProgressCardOverlay.State { hdrHUD.state }
    var hdrLaydownForTesting: ProgressCardOverlay.Laydown? { hdrHUD.lastLaydown }
    var hdrHUDViewForTesting: HDRMergeProgressOverlay { hdrHUD }
    /// `true` 表示那个 0.5 s ticker 还活着。⑤/⑥ 要求合成结束的瞬间它是 `false`。
    var isHDRMergeTimerRunningForTesting: Bool { hdrMergeTicker?.isValid ?? false }
    /// 创建过的 timer 里**还活着**的个数。⑥ 的反向门：忘掉 `invalidate()` 就一定是 1。
    var liveHDRMergeTickerCountForTesting: Int { hdrMergeTickerAudit.filter(\.isValid).count }
    /// 一共起过几个 timer（没起过读 0）。
    var hdrMergeTickerCountForTesting: Int { hdrMergeTickerAudit.count }
    /// 卡片铺下去的次数 —— 证明 ticker 在跑，而不是只在开始/结束时各铺一次。
    var hdrMergeLaydownCountForTesting: Int { hdrMergeLaydownCount }

    /// **The only writer** of the HDR card. 四个调用点，和 387 一致：观察桥（合成开始/结束）、
    /// 0.5 s ticker、`viewDidLayout`（窗口 resize 是新的画布）以及相机变化的回调。
    ///
    /// 顺序也是有意的：先读 session 的那一个派生量、先把 ticker 的生死定下来，静止态在这之前返回，
    /// 所以没有合成时这张卡是**零成本**。
    func refreshHDRMergeHUD() {
        let participants = session?.hdrMergingParticipantIDs
        // 时钟跟的是**这一次合成**，不是「卡片这一帧可见」：切到不参与的照片时卡片消失，
        // 但时间不能归零 —— 合成还在跑，切回去它得接着数。
        syncHDRMergeClock(running: participants != nil)
        guard let participants, !participants.isEmpty else {
            hdrHUD.state = .hidden
            hdrHUD.lastLaydown = nil
            return
        }
        // 显示条件（用户 2026-11-12 补充）：当前显示的那张**属于这一批**。
        guard let anchorID = session?.anchorID, participants.contains(anchorID) else {
            hdrHUD.state = .hidden
            hdrHUD.lastLaydown = nil
            return
        }
        let lines = HDRMergeProgressOverlay.lines(frameCount: participants.count,
                                                  elapsed: hdrMergeElapsed())
        // 位置与降噪卡**同一个函数**：钉在画布（UI）中心，不跟照片走（§2.2）。
        let laydown = HDRMergeProgressOverlay.laydown(lines: lines,
                                                      center: canvasBoxCenter(),
                                                      containerBounds: container.bounds)
        hdrHUD.lastLaydown = laydown
        hdrHUD.state = .running
        hdrMergeLaydownCount += 1
    }

    /// 让时钟和 ticker 跟着这一次合成一起生灭。
    private func syncHDRMergeClock(running: Bool) {
        guard running else {
            hdrMergeStartedAt = nil
            // ⑥ / 反向门 ⑫：光把卡片藏起来不算数，timer 必须作废，否则一个死掉的运行还在每
            // 0.5 s 叫一次。
            hdrMergeTicker?.invalidate()
            hdrMergeTicker = nil
            return
        }
        if hdrMergeStartedAt == nil { hdrMergeStartedAt = Date() }
        guard hdrMergeTicker == nil else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.refreshHDRMergeHUD()
        }
        timer.tolerance = 0
        // `.common`，不是 `.default`：否则拖滑杆（event tracking mode）时时间会冻住（§2.3）。
        RunLoop.main.add(timer, forMode: .common)
        hdrMergeTicker = timer
        hdrMergeTickerAudit.append(timer)
    }

    /// 这一轮已经过去的秒数；没有在跑时是 `0`（一个防御性答案，永远不画）。
    private func hdrMergeElapsed() -> Double {
        guard let started = hdrMergeStartedAt else { return 0 }
        return max(0, Date().timeIntervalSince(started))
    }

    /// 188 — **the stale rectangle's one gate.**
    ///
    /// `frozenFrame` and `canvasPicture` are textures plus the geometry they were drawn with, and that
    /// geometry is `CropMath.canvasSize` — which *moves with the straighten*. Dragging 拉直 from 0° to
    /// 5.4° therefore leaves a frozen canvas quad that describes a canvas nobody has any more, and every
    /// replay of it (`rePresentFrozen`, a bridge thinned out by `cancelZoomBridge`) drew the old
    /// rectangle over a new picture. The rule kept here is the cheap one: when the canvas the current
    /// document calls for differs from the one the held frame was composed for, drop both. One render
    /// later there is a frame with the right geometry; until then the layer keeps its last drawable,
    /// which is honest, where the old quad was not.
    ///
    /// The draft's **crop** does not enter this number (`CropToolController.previewEdit` renders the
    /// whole frame while the tool is on), so dragging the frame's own handles does not throw the frozen
    /// image away — only an angle that actually changes `canvasSize` does.
    ///
    /// 188b — the comparison is `CanvasGeometryKey` (angle + keystone), and it is seeded where the frame
    /// is: see `presentCanvas`. A decode rung change is not a geometry change, so it no longer throws
    /// the frame the resize needs.
    private func invalidateCanvasGeometryIfMoved() {
        guard let key = canvasGeometryKey() else {
            lastCanvasGeometry = nil
            return
        }
        // No frame of ours has registered its geometry yet: nothing can be stale, so **adopt** the
        // current one instead of dropping what is on the layer (188b — dropping here cost the resize).
        guard let held = lastCanvasGeometry else {
            lastCanvasGeometry = key
            return
        }
        guard held != key else { return }
        lastCanvasGeometry = key
        frozenFrame = nil
        presentation.hold(nil, reason: "gesture")
        canvasPicture = nil
    }

    /// Why the frame is being armed. Only `.photoChanged` re-seeds the draft; the others are
    /// re-projections of the draft that is already open.
    enum CropArmReason {
        /// Mounted into a view / no photo yet — the inert case.
        case mounted
        /// The tool was just opened (`CropToolController.begin` seeded the draft).
        case entered
        /// A camera/draft/layout change: re-project, never re-seed.
        case refresh
        /// 169 §2b — the anchor moved while the workspace stayed on 裁切.
        case photoChanged
    }

    /// 169 §0 — **the only writer of the crop chrome's visibility**, and the only gate that arms a
    /// frame. Entering the workspace, a tab switch, a window resize, a photo switch and every draft
    /// tick call it; nothing else writes `cropOverlay.isHidden` / `cropBar.isHidden`.
    @discardableResult
    func armCropFrame(_ reason: CropArmReason) -> Bool {
        let active = cropTool.isActive
        cropOverlay.isHidden = !active
        cropBar.isHidden = !active
        // 072 §E4 — the zoom pill is **not** a sidebar 调节, and the user asked for it explicitly:
        // 「进入裁切模式的缩放功能也要保留」. Nothing hides it here any more (it used to be hidden while
        // the frame was up). It is canvas chrome: the frame owns the *picture* gestures, the pill owns
        // the camera, and neither can move the other's number.
        // 072 §E1/§E2 — the mode change is published once, so the workspace can put the inspector's
        // event layer away (and hand it back on exit) instead of merely greying its rows.
        if publishedCropModeActive != active {
            publishedCropModeActive = active
            onCropModeChange?(active)
        }
        // ② — the pill lives in a different corner while the frame is up (the bar is centred at the
        // bottom of the canvas). Set **before** the `guard`, because leaving the tool is the case that
        // has to put it back.
        layoutZoomSlider()
        guard active else {
            cropOverlay.layout = nil
            cropOverlay.active = nil
            return false
        }
        if reason == .photoChanged {
            cropTool.reseedForPhotoChange()
        }
        syncCropOverlay()
        cropBar.sync()
        // 169 §0 — one layout truth: the bar's canvas and the frame's canvas are the same answer.
        layoutCropBar(cropWorkspaceEntryLayout())
        // ④ — the draft's own geometry (拉直 / 裁切 / 翻转) is part of the document the low-resolution
        // whole picture is made from, so a change to it retires the cached one.
        noteBackdropKeyMoved()
        return true
    }

    /// 169 §0 — the workspace's layout for the camera the overlay is drawing **right now**. The
    /// pure function owns the arithmetic; this is only the session → input adapter.
    func cropWorkspaceEntryLayout(viewport: ImageSize? = nil) -> CropWorkspaceLayout.Entry? {
        guard let framing = framing(viewport: viewport) else { return nil }
        let stored = session?.maskSourceSize ?? ImageSize(width: 1, height: 1)
        let layout = CropWorkspaceLayout(
            source: stored,
            quarterTurns: session?.edit.geometry.quarterTurns ?? 0,
            straighten: session?.edit.geometry.straightenDegrees ?? 0,
            canvas: CGRect(x: 0, y: 0,
                           width: Double(framing.viewport.width),
                           height: Double(framing.viewport.height)))
        return layout.entry(crop: cropTool.draft.crop)
    }
    // MARK: pan / pinch render loop (single-flight)

    /// A pan/zoom request. Collapsed like the edit path: at most one frame in flight, and the newest
    /// camera wins the follow-up. A drag therefore renders as fast as the GPU allows instead of
    /// building a backlog it would then have to drain after the hand stops.
    ///
    /// Nothing here waits for a development: 571-A made the canvas two-valued, so a pan draws from
    /// the whole-picture rung when it is resident and draws nothing while that rung is still being
    /// developed (the 1920 px stand-in stays on screen). That is the whole point of the split — a pan
    /// is a *frame*, not a decode.
    public func requestViewportRender(cacheable: Bool = false) {
        guard autoRenderEnabled else { return }
        if frameSource == nil {
            guard let session, session.mode == .loupe, session.anchorAsset != nil else { return }
        }
        // 571-A: a held 细节 slider does not ask for a canvas frame. The harness spells a detail tick
        // as a new `frameSource` + this call, and the settle's own request is the one exception.
        if detailGesturing, !detailSettleIsPresenting {
            scheduleDetailSettle()
            return
        }
        viewRenderRequests += 1
        if viewInFlight {
            viewPending = true
            viewPendingCacheable = viewPendingCacheable || cacheable
            viewRenderCoalesced += 1
            return
        }
        startViewportRender(cacheable: cacheable)
    }
    // MARK: the low-resolution whole picture (037 ② / 039)

    /// The gate, and the whole of "不影响性能": a backdrop is rendered when the pointer comes into the
    /// canvas **and** the document has moved since the last one. No other function in this file starts
    /// it, so a stop change, a slider drag, a pan and every frame of a zoom transition cost nothing —
    /// and an edit only moves the key (`backdropKey` carries the document digest), which marks the
    /// texture stale without rendering anything.
    private func notePointerEnteredCanvas() {
        guard autoRenderEnabled, presenter != nil else { return }
        guard let key = backdropKey else { return }
        guard backdrop.shouldGenerate(onPointerEnter: key) else { return }
        guard let job = makeJob(kind: .scheduled) else { return }
        requestLowResFullFrame(edit: job.edit, template: job)
    }

    /// What the cached texture is of: the photo, plus the develop key and the edit digest.
    ///
    /// Three things have to move it, and each is a different kind of change: a different photo (the
    /// picture on screen), a different `DecodeInputs.key` (white balance, detail, decoder version —
    /// the same rules the decode ladder uses), and a different `EditModel` (everything S1–S3 does,
    /// through `Histogram.editDigest`).
    ///
    /// ④ — **the edit is the one the canvas renders.** Since 088 that is the document even while 裁切
    /// mode is on: a held 转动 slider only turns the crop quad, so the low-resolution whole picture and
    /// its key must keep the released angle too (and follow it on the release, when the document is
    /// written once and `makeJob` re-renders).
    var backdropKey: BackdropCache.Key? {
        guard let edit = effectiveEdit else { return nil }
        return backdropKey(edit: edit)
    }

    /// The document the **canvas** renders — the document itself, in and out of 裁切 mode. One
    /// property so the backdrop, its key and `makeJob` cannot disagree about which edit is on screen.
    private var effectiveEdit: EditModel? {
        // 088: the low-resolution whole picture is made from the **document** too. The draft angle
        // never reaches pixels any more (a drag re-renders nothing), so carrying the draft here would
        // show a straightening the sharp frame does not have.
        currentEdit
    }

    /// 144: the document the **pixels on the canvas** are from, which is not always the document.
    ///
    /// While a white-balance drag is live, the canvas holds a real render of the target pair (143b)
    /// made from the resident buffer; the document keeps the old pair until the hand lets go. A
    /// backdrop keyed only by the document would therefore describe a picture the eye is not looking
    /// at — the 「实时预览结束后底图没更新」 this task fixes. The target pair is folded into the edit
    /// the backdrop is rendered from *and* into its digest (below), so the preview and the settled
    /// frame are two different sources even when they happen to name the same pair.
    func backdropEdit(_ document: EditModel) -> EditModel {
        var edit = document
        guard let target = backdropPreviewTarget else {
            // 202 ③ — **the backdrop is the same document the frame is.** Since 197 the frame job and
            // the camera are the *whole frame* in 裁切 mode (`cropTool.canvasEdit`), and
            // `framePlacement.region` normalises against that canvas. Rendering the backdrop from the
            // document's own crop made the texture hold the kept rectangle while the sampler read it
            // as the picture: on a 9520 × 6336 frame at 5.4° the texture's canvas came out
            // 4149 × 4144 against the frame's 10075 × 7204 (0.412×), and the crop's centre landed at
            // the picture's middle — 160 / 100 px of 「偏贴」 on the off-centre crop
            // (`x 0.2–0.6, y 0.1–0.7`), 0 px on a centred one, which is why only the off-centre case
            // was reported. One edit, one picture: the low-res layer is the whole frame, exactly as
            // the sharp one is.
            return cropTool.canvasEdit(from: edit)
        }
        edit.light.temperature = target.temperature
        edit.light.tint = target.tint
        return cropTool.canvasEdit(from: edit)
    }

    /// The target pair a live preview frame is actually showing, or `nil` when the canvas is a settled
    /// frame. Beginning a drag puts the document's own pair in the preview state (`beginWhiteBalance-
    /// Preview`), so the key stays the settled one until a tick moves it — entering the canvas on the
    /// un-moved slider must not retire a perfectly good bottom image.
    private var backdropPreviewTarget: WhiteBalance? {
        guard let preview = whiteBalancePreview, let document = currentEdit else { return nil }
        return preview.target == document.light.whiteBalance ? nil : preview.target
    }
    // MARK: the anti-proof switches (tests only)

    func backdropKey(edit: EditModel) -> BackdropCache.Key? {
        guard let photo = backdropPhotoKey else { return nil }
        var edit = backdropEdit(edit)
        if Self.backdropKeyIgnoresPerspective {
            edit.geometry.perspectiveVertical = 0
            edit.geometry.perspectiveHorizontal = 0
        }
        if Self.backdropKeyIgnoresCrop {
            edit.geometry.crop = .full
            edit.geometry.aspectLock = .original
        }
        // 144: the digest names **what was rendered**, not just the document. A preview frame is a
        // real render of the target pair but not a settled document yet; giving it the document's own
        // digest would make the cache claim a picture it does not hold (and make the settled frame
        // look like a hit for the preview's texture). The settled digest stays exactly
        // `Histogram.editDigest(edit)` so every existing key — and the histogram's whole-picture
        // source — keeps its meaning.
        // 323: the ceiling is the third half. It is a preference (not in the digest) that S2 clamps
        // the pixels at, and this texture is a rendered picture — so a ceiling change must retire it
        // exactly like an edit does, or the letterbox backdrop and the histogram's whole-picture
        // source keep the previous top.
        //
        // 344: the **geometry** is the fourth. It is `""` only for a *neutral* geometry (full crop,
        // no angle, no flip, no turn, no keystone, source-spaced: `identity` then appends nothing, so
        // the pre-344 key bytes hold) and otherwise spells `crop`/`rot`/`flip`/`q`/`pvy`/`phx`/`cs`.
        //
        // 366: the crop is part of that fingerprint **always**, not only when it is canvas-spaced.
        // A plain source-spaced crop used to move the key through the opaque digest alone; the
        // spelled half — the only half a human (or a cache directory) can read — said nothing about
        // it. `EditModel.geometryFingerprint` is now the one function that names every dimension the
        // render consumes, and `requestLowResFullFrame` computes it from the very value it renders.
        return BackdropCache.Key(facts: LoupeFrameFacts(
            documentOnly: photo, edit: edit,
            digestSuffix: backdropPreviewTarget == nil ? "" : Self.backdropPreviewMarker))
    }

    /// The photo half of the key: `contentHash|assetID` in the app, a frame source's identity in the
    /// tests and the bench — the same strings the decode ladder keys on.
    var backdropPhotoKey: String? {
        if let source = frameSource { return source.identity }
        guard let session, let asset = session.anchorAsset else { return nil }
        return ladderIdentity(asset)
    }

    /// The whole document in one string — what the cached low-resolution picture is filed under right
    /// now. Internal: the ④ suite compares it with `editDigest` of the edit the sharp frame renders.
    var backdropKeyIdentity: String? { backdropKey?.identity }

    /// Just the digest half of the key (the document the low-resolution frame is of).
    var backdropDigestForTesting: String? { backdropKey?.digest }

    /// The whole key, for a test that has to file a texture under it.
    var backdropKeyForTesting: BackdropCache.Key? { backdropKey }

    /// The texture a present would draw behind `window` at this instant (④'s stale refusal is
    /// measured through the shipped accessor, not a re-implementation of it).
    func backdropTextureForTesting(for window: PresentWindow) -> MTLTexture? {
        backdropTexture(for: window)
    }

    /// A decoder-version command (解码模型) is not a slider tick: the user is looking at the result,
    /// there is no pointer entry, and the frame that follows is a new development. Ask for the
    /// replacement now so the next landed frame serves it, instead of leaving the old version's
    /// bottom image until the pointer happens to leave and come back.
    ///
    /// It only arms `backdropWanted`; the render itself waits for that frame (`serveWantedBackdrop`
    /// is called from `present`), so the backdrop is made from the new buffer, never the old one.
    func refreshLowResFullFrameForDecodeInputs() {
        guard presenter != nil else { return }
        guard let key = backdropKey else { return }
        guard backdrop.key != key || backdrop.inFlight != nil else { return }
        backdropWanted = true
    }
    // MARK: the read-only accessor (for the histogram's whole-picture source)

    /// The whole picture at low resolution, with the document it was rendered from.
    ///
    /// **Read-only and side-effect free**: it never starts a render. The consumer (the histogram's
    /// whole-picture measurement, 040) may look at this once per frame, and a getter that could queue a
    /// render is a render loop with extra steps. Call `ensureLowResFullFrame(edit:)` when a *specific*
    /// document is needed and a pointer entry is not going to happen.
    ///
    /// The pixels are a frame-like `rgba16Float` texture in the same display space frames are made in
    /// (linear P3 or sRGB, current headroom), so `RenderGraph.measureFrameHistogram(fromFrame:…)` reads
    /// it the way it reads a frame; `content` is the picture's rect inside it (the whole texture).
    /// The histogram's background measurement runs on `pictureQueue`, **not** on the main actor
    /// (`main.sync` there would deadlock a slider drag), so it cannot read `lowResFullFrame` — that is
    /// main-actor state. This box is the snapshot it reads instead: one texture reference, replaced
    /// whenever the backdrop is published or released, guarded by a lock.
    ///
    /// 039 × 045: **one** low-res whole picture serves two purposes — the letterbox backdrop while
    /// shrinking, and the whole-picture source for the histogram of a zoomed-in frame. Without this the
    /// histogram would render the picture a second time (11–24 ms) on every edit.
    final class FullPictureBox: @unchecked Sendable {
        private let lock = NSLock()
        private var frame: LowResFullFrame?
        func store(_ new: LowResFullFrame?) { lock.lock(); frame = new; lock.unlock() }
        func current() -> LowResFullFrame? { lock.lock(); defer { lock.unlock() }; return frame }
    }

    public struct LowResFullFrame {
        public let texture: MTLTexture
        /// The picture's rect inside `texture` — the whole texture for this render.
        public let content: ImageRect
        /// `Histogram.editDigest(edit)` of the document this texture was rendered from.
        public let digest: String
        /// `DecodeInputs.key` of the same document (white balance / detail / decoder version).
        public let develop: String
        /// The photo half of the key (`contentHash|assetID` or a frame source's identity).
        public let photo: String
        /// 070: the scene-linear measurement that came out of the same render (`nil` when it did not
        /// measure one — the consumer then renders its own picture).
        public let histogram: Histogram?
        /// 323: the picture's ceiling this texture and its measurement were made with, in linear
        /// light. The consumer compares it with the ceiling it wants **before** trusting the base:
        /// the bins are the picture's, and the picture's top is a preference that can move without
        /// the edit digest moving.
        public let ceiling: Double
    }

    /// `nil` until a backdrop has been generated for the document on screen — and immediately after a
    /// photo switch (`cancelPendingFrames` releases it).
    public var lowResFullFrame: LowResFullFrame? {
        guard let texture = backdrop.texture, let key = backdrop.key,
              let content = backdrop.content else { return nil }
        return LowResFullFrame(texture: texture, content: content, digest: key.digest,
                               develop: key.develop, photo: key.photo,
                               histogram: backdrop.histogram, ceiling: key.ceiling)
    }

    /// An **explicit** request for the whole picture at low resolution, for a caller that cannot wait
    /// for a pointer entry (the histogram of a zoomed-in frame).
    ///
    /// It is the same gate as the pointer entry — one render, only when the requested document is not
    /// the one already cached, and refused while another generation is in flight — and it says so. It
    /// is **not** wired to any frame, camera or edit path: nothing in this file calls it, and calling it
    /// from a per-frame hook would be exactly the render loop the design forbids. Returns `true` when a
    /// render was started (the result arrives through `lowResFullFrame`).
    @discardableResult
    public func ensureLowResFullFrame(edit: EditModel? = nil) -> Bool {
        guard autoRenderEnabled, presenter != nil else { return false }
        guard let edit = edit ?? currentEdit, let key = backdropKey(edit: edit) else { return false }
        guard backdrop.needsGeneration(for: key), backdrop.isIdle else { return false }
        guard let job = makeJob(kind: .scheduled) else { return false }
        return requestLowResFullFrame(edit: edit, template: job)
    }

    /// The window a backdrop is read through: the frame's own window, composed with where the frame
    /// sits on the whole picture (058). **One function**, so the settled present, the bridge tick and
    /// the bridge's stop cannot disagree — and so the reverse gates above have one place to act.
    func backdropWindow(for window: PresentWindow,
                                _ placement: FramePlacement) -> PresentWindow {
        if Self.backdropSpreadsOverViewport { return .whole }
        if Self.backdropPlacementIgnoresCrop { return window }
        return window.onWholePicture(placement)
    }

    /// 065b: serve the request an open or a switch armed, **after** the frame that brings the graph for
    /// that photo. Called from `present` — a landed frame is exactly the moment the render queue is free
    /// and the graph is the current photo's, so the generation is enqueued behind the picture and in
    /// front of nothing.
    ///
    /// It is not a render loop: the flag is set by an open/switch or by one refusal, and cleared as soon
    /// as a request is started. A stop change, a pan and an edit still generate nothing (039's rule).
    func serveWantedBackdrop() {
        guard backdropWanted else { return }
        guard let key = backdropKey else { return }
        guard backdrop.needsGeneration(for: key) else {
            backdropWanted = false
            return
        }
        guard ensureLowResFullFrame() else { return }
        backdropWanted = false
    }

    /// Render the whole picture at `BackdropScale` on the render queue and hand it to main.
    ///
    /// `useCache: false` on purpose. This is a one-off at a scale no frame uses, and the stage cache is
    /// keyed by canvas: storing it would evict the entries the viewport's *next* frame wants (the same
    /// reason `RenderGraph.measureHistogram` asks for a cold render). The pixels are the same either
    /// way — the cache is a cost knob, never a quality knob.
    func renderBackdrop(key: BackdropCache.Key, serial: Int, job: RenderJob) {
        // 065: 「可取消」. A switch has already bumped the serial, so this generation is nobody's: do not
        // render it, and do not leave it queued in front of the new photo's bottom image.
        guard backdrop.isCurrent(serial) else { return }
        // 340 — one snapshot for the whole generation: the graph, the photo it was built from and the
        // decode inputs it carries are the *same frame's* facts, so a frame landing mid-way can no
        // longer make this render A's pixels and file them under B's key with B's version.
        let frame = frameState
        guard let graph = frame.graph else {
            DispatchQueue.main.async { [weak self] in
                self?.backdrop.fail(key, error: "no frame yet (nothing decoded)")
            }
            return
        }
        // 065 (H2): the graph is the **frame** path's, and it only moves to the new photo when a frame
        // of it is rendered. A request that outlived its photo would otherwise render the previous
        // picture through the new document's edit and be adopted under the new key — a backdrop that
        // says B and is A's pixels, i.e. exactly 「背景还是上一张」 with a key that looks right.
        // Refusing is the honest answer: no backdrop is 025's edge extrapolation, the old picture is
        // not shown. The request is re-armed once this photo's own graph exists (see
        // `retryBackdropAfterPhotoSwitch`), so the flow does finish without a second pointer entry.
        let photo = frame.graphPhoto ?? ""
        guard photo == key.photo else {
            let reason = "the frame graph is still \(photo.isEmpty ? "unset" : photo)"
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.backdrop.fail(key, error: "\(reason), not \(key.photo)")
                self.backdropStaleGraphRefusals += 1
                self.backdropWanted = true
            }
            return
        }
        // The same refusal for a decode input: between a decoder switch and its frame, the graph is
        // still the old version's buffer. Rendering it through the new document and filing it under
        // the new key would be a backdrop that says v9 and shows v8. Wait for the frame (the guard
        // re-arms `backdropWanted`, and `present` serves it once the graph has developed).
        let requested = job.edit.decodeInputs
        guard frame.graphDecodeVersion == requested.decoderVersion,
              frame.graphDetail == requested.detail else {
            let reason = "the frame graph is still"
                + " \(frame.graphDecodeVersion ?? "auto")/\(frame.graphDetail.summary)"
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.backdrop.fail(key, error: "\(reason), not the requested decode")
                self.backdropStaleGraphRefusals += 1
                self.backdropWanted = true
            }
            return
        }
        // 369 — the **white balance** is a decode input since 194, so the same rule applies to it: a
        // graph still built from the pre-settle buffer must not be painted through the settled
        // document and filed under the settled key (the "says B, shows A" shape). A preview request is
        // the one exception by construction: its whole point is the target pair drawn as an S1 gain on
        // the resident buffer, so its key carries `|source=preview` and the buffer is deliberately old.
        if !key.digest.hasSuffix(Self.backdropPreviewMarker),
           graph.bufferWhiteBalance != requested.whiteBalance {
            let reason = "the frame graph is still balanced at \(graph.bufferWhiteBalance)"
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.backdrop.fail(key, error: "\(reason), not the settled \(requested.whiteBalance)")
                self.backdropStaleGraphRefusals += 1
                self.backdropWanted = true
            }
            return
        }
        let source = graph.sourceSize
        // 376 — the denominator is the canvas **this render will allocate**, not the crop frame.
        // `plan` sizes a `.document` render to the turned photograph's AABB (`photoQuadExtent`), so a
        // small crop of a strongly keystoned picture asked for `previewLongEdge × (canvas/frame)` —
        // unbounded, and past Metal's 16384 it is an abort, not a nil texture. Taking the ratio
        // against the same rectangle the renderer multiplies by makes `canvas × scale` the preview
        // long edge for every role, crop and angle.
        let canvas = CropGeometry(geometry: job.edit.geometry, source: source).canvas(job.canvasRole)
        // Two pixel grids are in play, and confusing them is a half-resolution bug: the graph renders
        // from the **decoded rung** (`graph.sourceSize` is that buffer's size), while the rule is
        // written against the **original** (`min(imageLongEdge / 2, 4096)`). The rung's scale is what
        // converts between them, so the ceiling is computed on the original and divided by the rung's
        // own canvas — without this, a 0.5 rung of a 9520 px file asks for 2380 px (half of the preview
        // the user asked for) instead of 4096.
        let rungScale = frameState.scale.isFinite && frameState.scale > 0 ? frameState.scale : 1
        let originalLongEdge = Int((Double(max(source.width, source.height)) / rungScale).rounded())
        let scale = BackdropScale.renderScale(imageLongEdge: originalLongEdge,
                                              contentLongEdge: max(canvas.width, canvas.height))
        // The same display space the frame textures are made in (`makeFrame` reads these two the same
        // way, on this queue): the pass samples the backdrop with the same linearise as the frame, so
        // a mismatch here would show as a colour step at the feather band.
        let primaries: OutputPrimaries = (presenter?.storage ?? .linear16) == .linear16 ? .displayP3 : .sRGB
        let headroom = displayHeadroom.headroom
        let t0 = CFAbsoluteTimeGetCurrent()
        do {
            let result = try graph.render(job.edit, options: RenderOptions(
                // 344 — the canvas role the **canvas job** carries, not a defaulted `.export`: the
                // backdrop is the same document seen at another scale, so it must be the same canvas.
                canvasRole: job.canvasRole,
                scale: scale,
                display: DisplayOptions(primaries: primaries, bitDepth: 16, headroom: headroom,
                                        highlightCeiling: HighlightCeiling.current),
                useCache: false, wantsPixels: false,
                // 070: the backdrop render is the whole picture, so it also produces the histogram
                // the loupe needs when a **windowed** frame cannot measure one itself. The measurement
                // is taken on this render's scene-linear texture — never on S4's clamped output — and
                // costs one 256-grid stride pass plus a 0.29 MB readback, once per backdrop.
                collectHistogram: true,
                histogramSampleLongEdge: Histogram.frameSampleLongEdge))
            let milliseconds = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            guard let texture = result.output else {
                throw RenderError.executeFailed("the backdrop render produced no texture")
            }
            let measured = result.histogram
            // 132: no canvas was asked for, but the output can be wider than the picture (the rotated
            // crop's bounding box). The picture's own rect is the receipt, not `(0, 0)` — a centred
            // photo described as starting at the origin is the bug this one line exists to avoid.
            let content = result.drawnRect
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let adopted = self.backdrop.finish(texture, key: key, content: content,
                                                   histogram: measured,
                                                   milliseconds: milliseconds, serial: serial,
                                                   scale: scale, rungScale: Float(rungScale))
                if adopted { self.lastBackdropRenderedPhoto = photo }
                if adopted {
                    self.presentation.show(
                        .lowRes(BackdropFrame(photo: self.backdropPhotoKey,
                                              key: self.backdropKey?.identity)),
                        reason: "backdrop")
                }
                if adopted, let at = self.backdropWantedAt {
                    self.backdropWantedAt = nil
                    self.lastPhotoSwitchBackdropMilliseconds = (CACurrentMediaTime() - at) * 1000
                }
                if !adopted {
                    // The photo moved on while this rendered: the texture is nobody's, so it goes back
                    // to the pool it came from instead of being drawn over the new picture.
                    self.queue.async { graph.recycle(output: texture) }
                }
                // Hand the histogram thread the picture it may measure (nil when this render lost).
                self.fullPictureBox.store(adopted ? self.lowResFullFrame : nil)
            }
        } catch {
            DispatchQueue.main.async { [weak self] in
                self?.backdrop.fail(key, error: "\(error)")
            }
        }
    }
    // MARK: - the backdrop on the canvas (037 ② / 039)

    /// One present of the canvas as the backdrop saw it.
    ///
    /// The on-screen drawable cannot be read back (`framebufferOnly`), so the *parameters* of the pass
    /// are the only observable evidence that the wiring is right — and they are recorded for every
    /// present, not only while a bridge runs, because both rules of `039` have to be pinned:
    /// a shrinking frame is drawn **with** the low-resolution picture and a frame that covers the
    /// canvas is drawn **without** it (the engine feathers 2 px of low resolution into the frame's own
    /// edge otherwise).
    public struct BackdropPresent: Equatable, Sendable {
        /// The bridge that drew it (`zoomBridgeArmedCount`), or 0 for a settled frame or a teardown.
        public let serial: Int
        public let window: PresentWindow
        /// The window the **low-resolution picture** was read through.
        ///
        /// Since 058 this is the frame's window **composed with where the frame texture sits on the
        /// whole picture** (`FramePlacement` / `PresentWindow.onWholePicture`), so it is a window in the
        /// picture's coordinates. 053 used to pass `window` itself here, which is only the same number
        /// when the texture *is* the picture — at 300 % it is a ninth of it, and reading the frame's
        /// window as picture coordinates put the backdrop's UVs far outside `[0, 1]` and turned the
        /// band into one column of the picture's edge. `windowsMatch` is the relationship, the pair of
        /// fields is the evidence.
        public let backdropWindow: PresentWindow
        /// The backdrop's pixel size — `nil` when the pass was given none.
        public let backdrop: ImageSize?
        /// 065: **which texture** the pass was given, not how big it was.
        ///
        /// The size cannot tell two photos apart: an untouched document's preview is the same
        /// `min(longEdge / 2, 4096)` for every file, so 「A 的纹理 and B's」 compare equal by size — and
        /// the bug this pins is a present carrying the **previous** photo's texture. Identity is the
        /// only question that catches it, so every present records it.
        public let backdropIdentity: ObjectIdentifier?
        /// Whether the window already reached every canvas pixel.
        public let coversCanvas: Bool
        /// Where the frame texture sat on the whole picture (058) — what `backdropWindow` was computed
        /// from, recorded so the conversion can be checked field by field rather than trusted.
        public let placement: FramePlacement

        /// Are the two textures read through one mapping? 053's claim, in the form that survives the
        /// coordinate change: the backdrop's window is the frame's window *read on the picture*.
        public var windowsMatch: Bool { window.onWholePicture(placement) == backdropWindow }

        /// Are the two windows literally the same numbers? True exactly when the frame texture holds
        /// the whole picture (适应 with no letterbox, a texture rendered without a canvas) — 053's
        /// literal rule, kept as the special case it always was.
        public var windowsAreIdentical: Bool { window == backdropWindow }

        /// 067: where the photograph was drawn on the canvas, in canvas pixels — the quad the pass was
        /// handed, derived from `window` and the frame's own picture rect. It is the number that makes
        /// a present correct or not, so it is recorded rather than inferred from the window.
        public let pictureQuad: ImageRect
    }
    /// The last present, with both windows it was given — read-only, for a caller (or a test) that
    /// wants the current mapping without copying the log (053).
    public var lastBackdropPresent: BackdropPresent? { backdropPresents.last }

    /// The texture to draw behind `window`: the whole picture when the frame does **not** reach the
    /// canvas, and `nil` whenever it does.
    ///
    /// Deliberately geometric — it asks nothing about bridges, gestures or zoom state. A covering frame
    /// therefore can never pick up the low-resolution edge, and a shrinking frame drawn for any reason
    /// (a transition, a teardown) gets the same honest background. `nil` while no backdrop has been
    /// generated: the pass then falls back to 025's edge extrapolation, which is what keeps 「没有未渲染
    /// 的黑」 true even before the first pointer entry.
    func backdropTexture(for window: PresentWindow) -> MTLTexture? {
        guard !window.coversCanvas else { return nil }
        // A backdrop belongs to one photo. Between a switch and the next pointer entry the cached
        // texture is still the **previous** picture's, and drawing it behind a shrinking frame would
        // show the old photograph's edge around the new one — a worse artefact than 025's extrapolation.
        // The key carries the photo (`contentHash|assetID`), so the check is the same one that makes the
        // next entry regenerate.
        //
        // ④ — and it carries the **edit** too. A texture whose key is not the document on screen (a
        // 拉直 in the crop draft, an edit applied while a low-resolution frame was cached) is refused
        // here rather than drawn: a backdrop at another angle is the 「缩放时画面会变」, and no backdrop
        // at all — 025's edge extrapolation — is the honest picture until the replacement lands.
        guard let key = backdrop.key, key == backdropKey else { return nil }
        return backdrop.texture
    }

    func recordBackdropPresent(window: PresentWindow, backdropWindow: PresentWindow,
                                       drawn: MTLTexture?, placement: FramePlacement,
                                       pictureQuad: ImageRect, serial: Int) {
        let size = drawn.map { ImageSize(width: $0.width, height: $0.height) }
        if size == nil { backdroplessDrawCount += 1 } else { backdropDrawCount += 1 }
        backdropPresents.append(BackdropPresent(serial: serial, window: window,
                                                backdropWindow: backdropWindow, backdrop: size,
                                                backdropIdentity: drawn.map(ObjectIdentifier.init),
                                                coversCanvas: window.coversCanvas,
                                                placement: placement, pictureQuad: pictureQuad))
        if backdropPresents.count > Self.backdropPresentLimit {
            backdropPresents.removeFirst(backdropPresents.count - Self.backdropPresentLimit)
        }
    }

    /// 058: where the pixels **on the canvas** sit on the whole picture.
    ///
    /// The backdrop is the whole picture; the frame texture is a canvas-sized render of one part of it
    /// with the photograph letterboxed inside. Composing the frame's window with this is what makes
    /// `backdropUV` a picture coordinate — `.whole` (identity) only while no frame has been presented,
    /// which is also the only case where 053's rule would have been right.
    var canvasPlacement: FramePlacement {
        canvasContent?.placement ?? .whole
    }
    // MARK: measurements (histogram + clipping warning)
    //
    // Two cadences live here, and 034 moved the histogram's onto the frame:
    //
    //   · the **clipping grid** is a property of the frame on screen — it marks *these* pixels — so it
    //     rides with the frame, and `recordMeasurements` publishes it from the presenting frame;
    //   · the **histogram** is a property of the picture. It used to be a second, thumbnail-sized
    //     render behind a 120 ms edit debounce (005); since 034 it is measured from the texture S4 has
    //     already written for this frame (`RenderGraph.measureFrameHistogram(fromFrame:)`, engine-side
    //     p50 1.38 / p95 3.21 ms), so a drag moves the plot on the frame it draws.
    //
    // Called from `present`; `--ui-smoke` calls the same function for a frame it rendered
    // synchronously, so the card is asserted through the shipped path rather than a test-only one.

    public func recordMeasurements(_ frame: FrameResult) {
        if let clipped = frame.clipped {
            lastClipped = clipped
            highlightOverlay.grid = clipped
        } else if !(session?.highlightWarning ?? false) {
            lastClipped = nil
            highlightOverlay.grid = nil
        }
        highlightOverlay.isArmed = session?.highlightWarning ?? false
    }

    /// Hand a measurement to the card. One function, so "the session has new numbers", "the card has
    /// them" and the publish count cannot disagree.
    ///
    /// - Parameter frame: whether the numbers came from a **frame** (`histogramCollectedFrames` counts
    ///   those). A zoomed edit's whole-picture measurement is not one — it measured the picture while
    ///   no frame was the picture — so it passes `false` and moves the plot without moving that count.
    private func publish(histogram: Histogram, key: String, frame: Bool = true) {
        session?.recordHistogram(histogram)
        lastHistogram = histogram
        histogramMeasuredKey = key
        histogramPublishCount += 1
        if frame { histogramCollectedFrames += 1 }
        // The card now has numbers of the picture that is on screen, so any "why nothing published"
        // mark (a `window frame` from a zoom the user has since left) is answered and must go.
        lastHistogramError = nil
    }
    // MARK: the histogram's key, cache and per-frame measurement (005, 034)
    //
    // Q30 measured a *frame* and had to answer "is the camera still?" with 60 ms of quiet. The
    // measurement is of the picture, so the question is "is the picture still?" — and a picture is
    // named by a key, not by a camera. Three rules, and no timestamps in the frame path:
    //
    //   · a frame computes the key of the picture it drew (`Histogram.cacheKey`: rung identity + edit
    //     digest + bins) and compares it with the key of the last frame that measured one
    //     (`histogramFrameKey`);
    //   · a *different* key is measured **on that frame**, from that frame's own texture. 034 removed
    //     the 120 ms settle that used to collapse a drag into one measurement: a drag renders ~20
    //     frames a second and each one now carries the plot's new numbers (≤ 1 frame of lag, which is
    //     what "like the picture" means);
    //   · the same key measures nothing — which is why panning and zooming, which cannot change the
    //     key, cost no measurement at all (they used to cost 8 ms per frame in release, 104 ms in a
    //     debug build, and one extra render per edit).
    //
    // Two guards stand in front of the measurement, and both are about *which pixels* a frame holds:
    //   · a frame that is a **window** into the picture (1:1, 200 %, 400 %) is not the picture, so it
    //     publishes nothing and marks `lastHistogramError == "window frame"`. The card keeps the
    //     whole-picture numbers it already has — a zoom must not move the plot (Lightroom behaves the
    //     same way) and must not blank it either, which is why the mark is the *only* thing a window
    //     frame does. **045**: the frame still publishes nothing, but it now arms a background
    //     measurement of the *picture* (`drainPictureMeasurements`), so a drag at 1:1 does move the
    //     plot — one measurement later, and never at the cost of a frame;
    //   · a key already in `histogramCache` publishes without measuring, so A → B → A is two
    //     measurements, not three.
    //
    // The measurement runs on the render queue (that graph's pool and that graph's queue — the engine
    // says it must), before the frame's texture goes back to the pool. Everything else — counters,
    // the cache, the card — is applied on main by `apply(_:)`.

    /// The identity a measurement of this picture at `scale` is filed under.
    ///
    /// **534 changed what the scale means.** 457 keyed every measurement by the picture's canonical
    /// rung (the requested target), because the 0.5 preview used to be a temporary buffer that was
    /// never allowed to measure. 534 does allow the first whole-picture preview to measure, so the
    /// key now names the scale the **bins actually came from**: a preview measurement and its later
    /// full-rung refresh are two rows, and `loadNearest` prefers the full one on the next open.
    ///
    /// The digest half is `CanvasFrameCache.pixelEditDigest` — 491's one definition of which
    /// document fields reach a pixel. It is deliberately *not* `LoupeFrameFacts.editDigest` (the
    /// whole document): moving the point-colour cursor must not invalidate a measurement of the same
    /// pixels. A digest change is a **miss**, never an approximate hit.
    private func histogramIdentity(photo: String, identity: String, pixelDigest: String,
                                   scale: Float, ceiling: Double) -> HistogramIdentity {
        let scale = max(scale, 0.01)
        let key = Histogram.cacheKey(rungIdentity: "\(identity)-s\(scale)",
                                     editDigest: pixelDigest, bins: 256, ceiling: ceiling)
        return HistogramIdentity(assetID: Self.catalogAssetID(fromPhoto: photo),
                                 pixelDigest: pixelDigest, scale: scale,
                                 ceiling: ceiling, key: key)
    }

    /// The asset half of a photo identity: `contentHash|assetID` in the app, or a harness identity.
    ///
    /// The catalog's rows are per **asset**, while the histogram's memory key is per rung. Taking the
    /// last `|`-separated component is the one place those two spellings meet; a harness identity
    /// with no separator is used as-is, which is what lets a test name a photo that has no catalog
    /// row (the table deliberately has no foreign key).
    static func catalogAssetID(fromPhoto photo: String) -> String {
        guard let bar = photo.lastIndex(of: "|") else { return photo }
        let tail = String(photo[photo.index(after: bar)...])
        return tail.isEmpty ? photo : tail
    }

    /// The scale a measurement may be taken at, given which pixels a frame holds.
    ///
    /// A **whole-picture** frame's numbers come from its own pixels, so the scale is the frame's rung
    /// (0.5 early, 1.0 when the full development lands). A **window** frame (1:1 and beyond) is a
    /// crop, so its numbers may only come from the picture's canonical rung (045's background
    /// measurement) — keying them by the window's own rung would file a plot nobody measured.
    private func histogramMeasurementScale(decodeScale: Float, coverage: Double,
                                           canonicalScale: Float) -> Float {
        coverage >= Self.histogramWholePictureCoverage
            ? max(decodeScale, 0.01) : max(canonicalScale, 0.01)
    }

    /// `CanvasFrameCache.pixelEditDigest`, memoised for the render queue. The reverse-gate hook is
    /// checked first so a test can replace the algorithm without touching `CanvasFrameCache`.
    private func histogramPixelDigest(_ edit: EditModel) -> String {
        if let override = histogramPixelDigestForTesting { return override(edit) }
        if let cached = lastHistogramDigestMemo, cached.edit == edit { return cached.digest }
        let digest = CanvasFrameCache.pixelEditDigest(edit)
        lastHistogramDigestMemo = (edit, digest)
        return digest
    }

    /// The canonical rung a picture's histogram belongs to.
    ///
    /// 457 — **decoupled from the frame's rung**. A photo switch starts with the 0.5 preview rung in
    /// the ladder (or with no rung of the new photo at all), while every cached entry was measured
    /// from the full-scale buffer. Deriving the key from the biggest resident rung therefore made the
    /// preview frame a miss, measured it, and stored `…-s0.5`; when the full rung landed the key moved
    /// to `…-s1.0` and the picture was measured a second time. The canonical rung is the one the
    /// frame was **asked for** (`RenderJob.target`, full scale in production), so the preview and the
    /// settled frame name the same cache entry and only the settled frame may measure it.
    ///
    /// `fallbackScale` is that requested target (the historical name is kept because 045's
    /// `PictureRequest` already carries this value). The synchronous `makeFrame` paths pass the rung
    /// they explicitly asked ImageIO for, which keeps tests and `--ui-smoke` honest about the buffer
    /// they rendered.
    private func histogramRungScale(identity: String, fallbackScale: Float) -> Float {
        if let override = histogramCanonicalRungOverrideForTesting { return override }
        // 457 — the ladder is deliberately not consulted: `best(atOrBelow:)` answers with the preview
        // rung while the full one is still developing, which is exactly the answer that poisoned the
        // key. The target rung is the picture; the resident rung is only what can be drawn yet.
        _ = identity
        return fallbackScale
    }

    /// How much of the picture this camera actually holds — `1` at fit, ~0.16 at 1:1 on a 24 MP file,
    /// ~0.06 at 400 % (a 2560×1600 viewport against a 6208×4144 crop).
    ///
    /// 034's rule is "publish only a frame that covers the picture", and the honest measure of that is
    /// the camera's window against the document's crop, in source pixels: at fit `windowSize` *is* the
    /// crop, so this is exactly 1.
    ///
    /// **`Histogram.sampleFraction` cannot serve as that signal**, which is why it is not used here:
    /// it is a sampling *density* (`sampleCount / roi.area`), and a ≤ 256-long-edge grid over a 25 Mpx
    /// picture reads ≈ 0.17 % at every zoom — a "≥ 0.999" test on it would reject the fit frame too.
    /// The spec for this wiring asked for `sampleFraction ≥ 0.999`; the number that means "the frame
    /// is the whole picture" is this one, and it is what the 0.999 threshold below is applied to.
    func pictureCoverage(_ framing: LoupeFraming, state: LoupeViewState) -> Double {
        let window = framing.windowSize(of: state)
        let pictureWidth = framing.cropWidthPixels, pictureHeight = framing.cropHeightPixels
        guard pictureWidth > 0, pictureHeight > 0 else { return 0 }
        // Per axis, then multiplied: a window can be wider than the crop and still miss half of it,
        // and a plain area ratio would call that "most of the picture".
        return min(1, window.width / pictureWidth) * min(1, window.height / pictureHeight)
    }

    /// 534 — one measurement's identity, carried together so the memory key, the catalog row and the
    /// publish cannot disagree about which picture/scale they describe.
    struct HistogramIdentity {
        var assetID: String
        var pixelDigest: String
        var scale: Float
        var ceiling: Double
        var key: String

        var recordKey: HistogramRecordKey {
            HistogramRecordKey(assetID: assetID, pixelDigest: pixelDigest,
                               scale: scale, ceiling: ceiling)
        }
    }

    /// What one frame's histogram step came to. Built on the render queue, applied on main.
    struct HistogramStep {
        /// The picture this step is about (`Histogram.cacheKey`).
        var key: String
        /// The numbers to publish, or `nil` when this frame publishes nothing.
        var histogram: Histogram?
        /// `true` only when this frame ran a measurement (a cache hit is not one).
        var measured = false
        /// The measurement's own cost in milliseconds (GPU downsample + readback + CPU binning).
        var milliseconds: Double = 0
        /// Why nothing was published, when that is a fact worth keeping (`"window frame"`).
        var failure: String?
        /// Frame start → measurement in hand, in milliseconds.
        var latency: Double = 0
    }

    /// What this frame's histogram step came to — decided and executed on the render queue.
    ///
    /// This is 034's replacement for `noteHistogramKey` + `scheduleHistogramRefresh` +
    /// `renderHistogramRefresh`: the key is compared with the last frame that measured one, and a
    /// different key is measured **now**, out of the texture `makeFrame` has just rendered. Nothing
    /// about the camera is in the comparison, so twenty pan frames arrive here, match the key and
    /// leave without touching the GPU.
    ///
    /// A step is returned for **every** frame, including the ones that publish nothing: `apply(_:)`
    /// is what counts them, and "the pan frames measured nothing" is a claim the cadence tests make
    /// out of that counter.
    ///
    /// 070: the numbers arrive **already measured** (`RenderResult.histogram`), taken on the
    /// scene-linear texture inside the frame's own command buffer. This function no longer takes a
    /// texture at all, and nothing here reads pixels.
    func histogramStep(for edit: EditModel, photo: String,
                               measured: Histogram?, milliseconds: Double,
                               identity: String, decodeScale: Float, coverage: Double,
                               primaries: OutputPrimaries, ceiling: Double,
                               fallbackScale: Float,
                               sourceURL: URL,
                               startedAt: CFAbsoluteTime) -> HistogramStep {
        // The card is off: this frame is a non-measurement, like every other.
        guard collectsHistogram else { return HistogramStep(key: "") }
        let latency = { (CFAbsoluteTimeGetCurrent() - startedAt) * 1000 }
        let canonicalScale = histogramRungScale(identity: identity, fallbackScale: fallbackScale)
        let pixelDigest = histogramPixelDigest(edit)
        let scale = histogramMeasurementScale(decodeScale: decodeScale, coverage: coverage,
                                              canonicalScale: canonicalScale)
        let measurement = histogramIdentity(photo: photo, identity: identity,
                                            pixelDigest: pixelDigest, scale: scale,
                                            ceiling: HighlightCeiling.current)
        let key = measurement.key
        // The picture's key has not moved: a pan, a zoom, a mask-visibility toggle. Nothing to measure
        // and nothing to publish — the card already has this picture's numbers.
        guard !frameAlreadyMeasured(key) else { return HistogramStep(key: key) }

        // A frame whose rung is not the canonical one is a preview on its way to a full development.
        // 571-A — the canvas no longer produces one, so such a frame may only show numbers already
        // measured from the canonical rung (457's rule); the full frame publishes the picture.
        let isPreview = abs(canonicalScale - decodeScale) >= 1e-6
        if isPreview {
            // The canonical picture is already on the card (a switch hit, the catalog, or a full
            // frame that landed first): a preview has nothing better to say.
            let canonical = histogramIdentity(photo: photo, identity: identity,
                                              pixelDigest: pixelDigest, scale: canonicalScale,
                                              ceiling: HighlightCeiling.current)
            if frameAlreadyMeasured(canonical.key) { return HistogramStep(key: key) }
            if let cached = cachedHistogram(for: canonical.key) {
                rememberMeasuredFrame(canonical.key)
                return HistogramStep(key: canonical.key, histogram: cached, latency: latency())
            }
            // Not an error: the canonical frame has not arrived yet. `apply` counts it as a
            // skipped frame, and the settled frame publishes the picture's numbers.
            return HistogramStep(key: key, latency: latency())
        }
        // The frame is a window into the picture (1:1 or beyond): its pixels are a *crop*, so any
        // numbers read out of it would be the crop's. This frame publishes nothing and says why — but
        // the *picture* may well have changed (an edit made at 1:1 or 400 %), so 045 answers it in the
        // background: numbers already measured under this key come out of the cache at once, and
        // otherwise one whole-picture measurement is armed. The key is not remembered by the frame
        // itself, so the edit is still measured when the camera returns to fit — that is the "no
        // flash, no blank plot" half of the rule.
        guard coverage >= Self.histogramWholePictureCoverage else {
            if let cached = cachedHistogram(for: key) {
                rememberMeasuredFrame(key)
                return HistogramStep(key: key, histogram: cached, latency: latency())
            }
            // 534 — the picture may already have numbers from its **preview** rung while the full
            // development is still on its way. A pan at 1:1 in that window must not arm a second
            // measurement of the same picture: the preview's numbers are on the card and the full
            // frame is about to replace them. (A zoomed *edit* has no preview measurement for its
            // digest, so 045's background path still runs below.)
            let preview = histogramIdentity(photo: photo, identity: identity,
                                            pixelDigest: pixelDigest,
                                            scale: DecodeLadder.previewScale,
                                            ceiling: HighlightCeiling.current)
            if preview.key != key, cachedHistogram(for: preview.key) != nil {
                return HistogramStep(key: key, failure: "window frame", latency: latency())
            }
            armPictureMeasurement(PictureRequest(edit: edit, key: key,
                                                 measurement: measurement, identity: identity,
                                                 rungScale: canonicalScale,
                                                 sourceURL: sourceURL, primaries: primaries,
                                                 ceiling: ceiling, armedAt: startedAt))
            return HistogramStep(key: key, failure: "window frame", latency: latency())
        }
        // Measured before (A → B → A): publish the numbers we have, do not measure again.
        if let cached = cachedHistogram(for: key) {
            rememberMeasuredFrame(key)
            return HistogramStep(key: key, histogram: cached, latency: latency())
        }
        if let histogram = measured {
            // The render measured this frame's picture, on the scene-linear texture S4 was about to
            // read — the rect is `plan.drawnRect` (S0's own layout, so no matte probe and no
            // background in bin 0) and the domain is light, not codes (070).
            store(histogram: histogram, for: measurement)
            rememberMeasuredFrame(key)
            return HistogramStep(key: key, histogram: histogram, measured: true,
                                 milliseconds: milliseconds, latency: latency())
        }
        // `wantsHistogramMeasurement` asked this frame for numbers, so `nil` here means the graph
        // could not produce a grid (a degenerate layout, a Metal failure). Answer it in the
        // background — that path renders the picture itself — rather than leave the card on another
        // document's numbers.
        armPictureMeasurement(PictureRequest(edit: edit, key: key,
                                             measurement: measurement, identity: identity,
                                             rungScale: canonicalScale,
                                             sourceURL: sourceURL, primaries: primaries,
                                             ceiling: ceiling, armedAt: startedAt))
        return HistogramStep(key: key, failure: "no measurement", latency: latency())
    }

    /// Does this frame need to carry a histogram? — the **pre-render** half of `histogramStep`.
    ///
    /// 070 moved the measurement into the frame's own command buffer, so the decision has to be made
    /// before `render` is called rather than after: a `collectHistogram` frame pays a 36 k-thread pass
    /// and a 0.29 MB readback, and a pan or a zoom (which cannot change the picture's key) must not pay
    /// either. The guards are exactly `histogramStep`'s, in the same order, so the two cannot disagree:
    ///
    ///   · the card's switch is off → no measurement (`collectsHistogram`);
    ///   · the frame is a window into the picture → no measurement (a crop's numbers are the crop's);
    ///   · 534 — a preview frame (not the canonical rung) may not measure: 571-A removed the canvas
    ///     preview, so the card is measured from the full frame;
    ///   · this key was already measured, or its numbers are in the cache → no measurement (A → B → A
    ///     publishes the cache and nothing needs re-counting).
    func wantsHistogramMeasurement(photo: String, edit: EditModel, identity: String,
                                           decodeScale: Float, fallbackScale: Float,
                                           coverage: Double) -> Bool {
        guard collectsHistogram else { return false }
        let canonicalScale = histogramRungScale(identity: identity, fallbackScale: fallbackScale)
        let isPreview = abs(canonicalScale - decodeScale) >= 1e-6
        if isPreview { return false }
        guard coverage >= Self.histogramWholePictureCoverage else { return false }
        let pixelDigest = histogramPixelDigest(edit)
        let scale = histogramMeasurementScale(decodeScale: decodeScale, coverage: coverage,
                                              canonicalScale: canonicalScale)
        let measurement = histogramIdentity(photo: photo, identity: identity,
                                            pixelDigest: pixelDigest, scale: scale,
                                            ceiling: HighlightCeiling.current)
        if isPreview {
            let canonical = histogramIdentity(photo: photo, identity: identity,
                                              pixelDigest: pixelDigest, scale: canonicalScale,
                                              ceiling: HighlightCeiling.current)
            if frameAlreadyMeasured(canonical.key) { return false }
        }
        guard !frameAlreadyMeasured(measurement.key) else { return false }
        return cachedHistogram(for: measurement.key) == nil
    }

    /// Hand a step to the main thread, where the counters, the cache and the card live.
    ///
    /// Synchronous when the frame was drawn on main (the tests' and `--ui-smoke`'s synchronous path),
    /// so a caller reads the counters of the frame it just drew; one hop otherwise, and
    /// `histogramIsIdle` is the flag that says a hop is outstanding.
    func deliver(_ step: HistogramStep) {
        if Thread.isMainThread { return apply(step) }
        histogramLock.lock()
        histogramInFlight += 1
        histogramLock.unlock()
        DispatchQueue.main.async { [weak self] in self?.apply(step) }
    }

    /// Apply one frame's histogram step: counters, the error mark, the card.
    private func apply(_ step: HistogramStep) {
        histogramLock.lock()
        histogramInFlight = max(0, histogramInFlight - 1)
        histogramLock.unlock()
        if step.measured {
            histogramRefreshCount += 1
            histogramMeasurementCount += 1
            lastHistogramMilliseconds = step.milliseconds
        }
        if let histogram = step.histogram {
            // A cache hit for the key the card is already showing is not news — publishing it again
            // would only inflate `histogramPublishCount` and make the smoke's "one publish per edit"
            // unreadable.
            if step.key != histogramMeasuredKey { publish(histogram: histogram, key: step.key) }
            lastHistogramLatency = step.latency
            return
        }
        histogramSkippedFrames += 1
        if let failure = step.failure { lastHistogramError = failure }
    }
    // MARK: 045 — the whole-picture measurement a window frame arms
    //
    // The design note is at the state block (`fullPictureSource`). The mechanism: a window frame whose
    // key has moved calls `armPictureMeasurement`, which drops the request into a single slot and makes
    // sure one drain is scheduled on `pictureQueue`. The drain takes the slot, measures (injected base
    // → one 256-grid readback; otherwise a whole-picture render), and hands the outcome to main; a
    // request that arrived meanwhile replaced the slot, so the drain loops instead of returning. An
    // outcome whose key is no longer the newest is dropped — that is what "a newer edit cancels the
    // older one" costs: at most one wasted measurement, never a stale plot.

    /// One request: everything the measurement needs that the frame already knew.
    struct PictureRequest {
        /// The document to measure. "A frame and an edit never cross" is enforced against this, not
        /// against the frame that armed it.
        var edit: EditModel
        /// `Histogram.cacheKey` of the picture — the identity of the numbers.
        var key: String
        /// 534 — the catalog row this measurement belongs to. The frame that armed it knew the
        /// asset/digest/scale; the background worker must store under the same tuple.
        var measurement: HistogramIdentity
        /// The rung identity (photo content + decode inputs), so the measurement can build its own
        /// graph from the picture's own buffer.
        var identity: String
        /// The rung the key names (`histogramRungScale` at arm time): the measurement builds its graph
        /// from that buffer, so the labels, the key and the numbers cannot disagree about the picture.
        var rungScale: Float
        /// Where the picture came from, for the fallback's development.
        var sourceURL: URL
        /// What the frame was rendered with, so the codes it measures are labelled truthfully.
        var primaries: OutputPrimaries
        var ceiling: Double
        /// Frame start on the `CFAbsoluteTime` clock, for the latency readout.
        var armedAt: CFAbsoluteTime
    }

    /// What one background measurement came to.
    private struct PictureOutcome {
        var key: String
        var measurement: HistogramIdentity
        var histogram: Histogram?
        var milliseconds: Double = 0
        var latency: Double = 0
        var failure: String?
    }

    /// Arm one whole-picture measurement of `request`, replacing any request not yet started.
    ///
    /// Called from the frame path (the render queue, or main for a synchronous frame), so it does
    /// nothing but take the lock and hand out one block.
    private func armPictureMeasurement(_ request: PictureRequest) {
        histogramLock.lock()
        // The card already has this picture, or has already asked for it: twenty pan frames at 1:1
        // cost one request, not twenty.
        let answered = histogramFrameKey == request.key || pictureArmedKey == request.key
        if answered {
            histogramLock.unlock()
            return
        }
        pictureArmedKey = request.key
        pictureLatestKey = request.key
        // A request that never started is *cancelled* here: replacing it is what keeps the queue at one
        // measurement, and it is counted so `arms == measurements + drops` stays true.
        if picturePending != nil { pictureDrops += 1 }
        picturePending = request
        pictureArms += 1
        let schedule = !pictureScheduled
        if schedule { pictureScheduled = true }
        histogramLock.unlock()
        if schedule { pictureQueue.async { [weak self] in self?.drainPictureMeasurements() } }
    }

    /// Take requests off the slot until it is empty. `pictureQueue` only, at most one of these.
    private func drainPictureMeasurements() {
        while true {
            histogramLock.lock()
            guard let request = picturePending else {
                pictureScheduled = false
                histogramLock.unlock()
                return
            }
            picturePending = nil
            pictureRunning += 1
            histogramLock.unlock()

            let outcome = measurePicture(request)

            histogramLock.lock()
            pictureRunning = max(0, pictureRunning - 1)
            // The main-queue hop below is work the card is waiting for, so it counts as in flight:
            // `histogramIsIdle` is what the tests (and the smoke) call "settled".
            histogramInFlight += 1
            histogramLock.unlock()
            DispatchQueue.main.async { [weak self] in self?.applyPicture(outcome) }
        }
    }

    /// The measurement itself, on `pictureQueue`. Never throws: a failure is an outcome with a mark, so
    /// the card can say why it has nothing instead of keeping a stale plot in silence.
    private func measurePicture(_ request: PictureRequest) -> PictureOutcome {
        let started = CFAbsoluteTimeGetCurrent()
        let latency = { (CFAbsoluteTimeGetCurrent() - request.armedAt) * 1000 }
        do {
            let graph = try pictureMeasurementGraph(for: request)
            // The injected base first: the whole picture for ≈1 ms — and its digest is what says
            // whether it is the picture *of this edit* at all. A base rendered for another document is
            // never measured against this one.
            if let source = fullPictureSource?(request.edit),
               source.digest == Histogram.editDigest(request.edit),
               // 323 — the base is only this measurement's picture when it was **made for the
               // ceiling in force**: the histogram is counted after S2's clamp, so a base rendered at
               // 2.3 EV does not hold the bins of 4.0 EV. 320 compared `histogram.headroom` alone,
               // which is the panel's budget (and `request.ceiling` is that same number — see the
               // measureHistogram call below); nothing compared the picture's own ceiling, and the
               // backdrop's key did not carry one at all.
               abs(source.ceiling - HighlightCeiling.current) < 1e-12,
               let histogram = source.histogram,
               abs(histogram.headroom - request.ceiling) < 1e-9 {
                // 070: that render measured its **own** scene-linear sample (`collectHistogram` +
                // `histogramSampleLongEdge`), so nothing is sampled here — no readback, no second
                // render, and no S4 clamp. Its headroom is the screen's at the time it was made; a
                // screen change would make the ceiling tick stale, so that case falls through to the
                // render below rather than publishing a marker for the wrong panel.
                histogramLock.lock()
                pictureFrameUses += 1
                histogramLock.unlock()
                return PictureOutcome(key: request.key, measurement: request.measurement,
                                      histogram: histogram, latency: latency())
            }
            let histogram = try graph.measureHistogram(request.edit, bins: 256,
                                                       headroom: request.ceiling,
                                                       ceiling: HighlightCeiling.current)
            // 584 — this graph measured a **whole-picture** render, and nothing will ask it for those
            // source-sized memos again until the next measurement: the frame path is a different
            // graph on another queue. Hand its caches and idle pool back now instead of keeping a
            // second 60 MP working set alive beside the frame graph.
            graph.releaseAllTextures()
            histogramLock.lock()
            pictureRenderUses += 1
            histogramLock.unlock()
            return PictureOutcome(key: request.key, measurement: request.measurement,
                                  histogram: histogram,
                                  milliseconds: (CFAbsoluteTimeGetCurrent() - started) * 1000,
                                  latency: latency())
        } catch {
            return PictureOutcome(key: request.key, measurement: request.measurement,
                                  latency: latency(), failure: "\(error)")
        }
    }

    /// The graph the background measurement renders on: built from the picture's **own rung** — the one
    /// `histogramRungScale` named when the request was armed, i.e. the buffer the key is built from. So
    /// the `canvas`/`roi` the numbers are labelled with are the picture's, and the fallback render
    /// samples exactly what `measureHistogramNow` samples (same rung, same options — the two therefore
    /// produce the same bins). Built once per rung identity, on `pictureQueue`; `cancelPendingFrames`
    /// drops it with the photo.
    ///
    /// A second graph rather than the frame's, on purpose: `RenderGraph` owns one command queue and one
    /// `TexturePool`, and a pool shared with the frame path from another thread is a data race.
    private func pictureMeasurementGraph(for request: PictureRequest) throws -> RenderGraph {
        let identity = "\(request.identity)-s\(request.rungScale)"
        histogramLock.lock()
        let cached = pictureGraphIdentity == identity ? pictureGraph : nil
        histogramLock.unlock()
        if let cached { return cached }
        let inputs = request.edit.decodeInputs
        // A miss here is a rung the ladder released under us; developing it again is the only way to
        // measure the picture the key names, and it is a background thread's business either way.
        let outcome = try ladder.rung(identity: request.identity, scale: request.rungScale) {
            try Self.develop(url: request.sourceURL, scale: request.rungScale, inputs: inputs)
        }
        let graph = try RenderGraph(input: RenderInput(image: outcome.rung.image,
                                                       identity: identity,
                                                       sourceURL: request.sourceURL,
                                                       whiteBalance: inputs.whiteBalance,
                                                       asShotPair: outcome.rung.capabilities.asShotWhiteBalance))
        histogramLock.lock()
        pictureGraph = graph                 // an older rung's graph is replaced, not reused
        pictureGraphIdentity = identity
        histogramLock.unlock()
        return graph
    }

    /// Apply one background measurement on main: the counters, the cache, the card.
    private func applyPicture(_ outcome: PictureOutcome) {
        // A frame may have measured the same picture while this was in flight (the camera came back to
        // fit): those numbers are equally the picture's, and publishing the same key twice would only
        // inflate the count.
        let alreadyOnCard = outcome.key == histogramMeasuredKey
        histogramLock.lock()
        histogramInFlight = max(0, histogramInFlight - 1)
        if pictureArmedKey == outcome.key { pictureArmedKey = nil }
        let superseded = outcome.key != pictureLatestKey || alreadyOnCard
        if superseded { pictureStales += 1 }
        histogramLock.unlock()
        if superseded { return }

        guard let histogram = outcome.histogram else {
            // The arm is not remembered, so the next frame of this picture asks again — the same rule
            // as the fit path's `catch`: a transient failure must not freeze the card.
            lastHistogramError = outcome.failure ?? "picture measurement failed"
            return
        }
        histogramRefreshCount += 1
        lastHistogramMilliseconds = outcome.milliseconds
        lastHistogramLatency = outcome.latency
        // Under the picture's own key, so coming back to fit publishes these numbers instead of
        // measuring again, and A → B → A at 1:1 is one measurement.
        store(histogram: histogram, for: outcome.measurement)
        rememberMeasuredFrame(outcome.key)
        publish(histogram: histogram, key: outcome.key, frame: false)
    }

    /// Has this picture already been measured (or taken from the cache) by a frame?
    private func frameAlreadyMeasured(_ key: String) -> Bool {
        histogramLock.lock()
        defer { histogramLock.unlock() }
        return histogramFrameKey == key
    }

    private func rememberMeasuredFrame(_ key: String) {
        histogramLock.lock()
        histogramFrameKey = key
        histogramLock.unlock()
    }

    /// The measurement, synchronously, on the caller's thread — the smoke's and the tests' path into
    /// a whole-picture reading.
    ///
    /// It resolves the rung itself (developing the full one if nothing is resident) and publishes, so
    /// a caller only has to say *what* it wants measured. It is deliberately **not** the frame path:
    /// this one renders the picture at thumbnail scale, independent of any camera, which is what
    /// `--ui-smoke` asserts against (`canvas`/`roi` cover the whole picture, bins are reproducible
    /// across calls). The card no longer waits for it — since 034 the card is fed by the frames' own
    /// pixels — but the two agree because both are keyed by `Histogram.cacheKey` and a publish under
    /// the same key is what the card shows.
    ///
    /// Main thread only: it publishes to the session and to `lastHistogram`.
    @discardableResult
    public func measureHistogramNow(asset: Asset, url: URL, edit: EditModel,
                                    bins: Int = 256) throws -> Histogram {
        // 派单 011 B: the identity below appends the decode inputs **once**. The asset overload used
        // to append them and then hand the result to the `identity:` overload, which appended them
        // again — the card's key was `…|wb=3000K/+0|wb=3000K/+0`. It is the same picture either way,
        // so nothing looked broken, which is exactly why a doubled key survives in a cache.
        try measureHistogramNow(url: url, identity: ladderIdentity(asset), edit: edit, bins: bins)
    }

    @discardableResult
    public func measureHistogramNow(url: URL, identity: String, edit: EditModel,
                                    bins: Int = 256) throws -> Histogram {
        // The measurement is of the *picture*, so it names the buffer the same way a frame does:
        // `DecodeInputs` on top of the bare photo identity.
        let inputs = edit.decodeInputs
        let photo = identity
        let identity = Self.rungIdentity(photo, inputs: inputs)
        let outcome = try ladder.rung(identity: identity, scale: DecodeLadder.fullScale) {
            try Self.develop(url: url, scale: DecodeLadder.fullScale, inputs: inputs)
        }
        let graphIdentityForRung = "\(identity)-s\(outcome.rung.scale)"
        // 340 — the measurer question is answered from **one** snapshot: the identity and the graph are
        // the same frame's, so "this graph is that rung" cannot be decided from two different frames.
        let frame = frameState
        let measurer: RenderGraph
        if frame.graphIdentity == graphIdentityForRung, let existing = frame.graph {
            measurer = existing
        } else {
            measurer = try RenderGraph(input: RenderInput(image: outcome.rung.image,
                                                          identity: graphIdentityForRung,
                                                          sourceURL: url,
                                                          whiteBalance: inputs.whiteBalance))
        }
        let histogram = try measurer.measureHistogram(edit, bins: bins,
                                                     headroom: displayHeadroom.headroom,
                                                     ceiling: HighlightCeiling.current)
        let measurement = histogramIdentity(photo: photo, identity: identity,
                                            pixelDigest: directHistogramPixelDigest(edit),
                                            scale: outcome.rung.scale,
                                            ceiling: HighlightCeiling.current)
        store(histogram: histogram, for: measurement)
        publish(histogram: histogram, key: measurement.key)
        return histogram
    }

    /// Cache one measurement under its key, newest last, at most `histogramCacheLimit` of them.
    ///
    /// Locked: `measureHistogramNow` stores from main while a frame may be storing from the render
    /// queue (034 measures on the frame path).
    ///
    /// 534 — the same value goes to the two durable halves: `HistogramStore` (the old file cache,
    /// keyed by the rung identity) and the catalog row keyed by `(asset, pixel digest, scale,
    /// ceiling)`. Both writes are off the caller's thread; a failing one never fails a render.
    private func store(histogram: Histogram, for measurement: HistogramIdentity) {
        let key = measurement.key
        histogramLock.lock()
        insertMemory(histogram: histogram, for: key)
        let disk = histogramStore ?? resolvedHistogramStore?.store
        let catalog = histogramPersistence ?? resolvedHistogramPersistence?.store
        histogramLock.unlock()
        if let disk {
            histogramDiskQueue.async { disk.write(histogram, for: key) }
        }
        if let catalog {
            let recordKey = measurement.recordKey
            histogramDiskQueue.async { catalog.save(histogram, key: recordKey) }
        }
    }

    /// The histogram catalog of the library that is open right now (`nil` when none is). Guarded by
    /// `histogramLock`: the render queue may be storing while main is publishing a switch.
    private func currentHistogramPersistence() -> CatalogHistogramStore? {
        histogramLock.lock()
        defer { histogramLock.unlock() }
        return histogramPersistence ?? resolvedHistogramPersistence?.store
    }

    /// The memory half of `store`, under the caller's lock.
    private func insertMemory(histogram: Histogram, for key: String) {
        histogramCache[key] = histogram
        histogramCacheOrder.removeAll { $0 == key }
        histogramCacheOrder.append(key)
        while histogramCacheOrder.count > histogramCacheLimit {
            let victim = histogramCacheOrder.removeFirst()
            histogramCache.removeValue(forKey: victim)
        }
    }

    /// The numbers this picture was measured at, if it has been measured before (A → B → A).
    ///
    /// 428 — a memory miss now asks the disk (one `Data(contentsOf:)` plus a flat `Int32` load: tens
    /// of microseconds), which is what makes a photo switch across the 64-entry window — or across a
    /// relaunch — publish instead of measure. A file that is missing, short, another version or
    /// another key is a miss.
    func cachedHistogram(for key: String) -> Histogram? {
        histogramLock.lock()
        if let hit = histogramCache[key] {
            histogramLock.unlock()
            return hit
        }
        let disk = histogramStore ?? resolvedHistogramStore?.store
        histogramLock.unlock()
        guard let disk, let loaded = disk.load(key: key) else { return nil }
        histogramLock.lock()
        // Not a `store`: the bytes are already on disk, and rewriting them would make a hit a write.
        insertMemory(histogram: loaded, for: key)
        histogramLock.unlock()
        return loaded
    }

    /// 457 — the photo switch's cache read: publish the incoming photo's numbers **now**, on main,
    /// before its first frame has been rendered.
    ///
    /// 534 — the search order is memory → `HistogramStore` → the **catalog**. The catalog is the
    /// answer that survives a launch: the row is keyed by the asset and the pixel digest, so an
    /// untouched document publishes its bins before the decoder has produced a single pixel. A digest
    /// change is a miss (never an approximate hit) and is counted as `documentChanged`; the first
    /// frame then measures and writes the new row.
    ///
    /// Main thread only: it publishes to the session and to `lastHistogram`, exactly like `apply`.
    func publishHistogramIfCached(forPhoto photo: String, edit: EditModel) {
        guard collectsHistogram else { return }
        let identity = Self.rungIdentity(photo, inputs: edit.decodeInputs)
        let pixelDigest = directHistogramPixelDigest(edit)
        let canonical = histogramIdentity(photo: photo, identity: identity,
                                          pixelDigest: pixelDigest,
                                          scale: DecodeLadder.fullScale,
                                          ceiling: HighlightCeiling.current)
        if let cached = cachedHistogram(for: canonical.key) {
            rememberMeasuredFrame(canonical.key)
            publish(histogram: cached, key: canonical.key, frame: false)
            return
        }
        if let store = currentHistogramPersistence() {
            if let hit = store.loadNearest(assetID: canonical.assetID,
                                           pixelDigest: canonical.pixelDigest,
                                           ceiling: canonical.ceiling,
                                           preferredScale: DecodeLadder.fullScale) {
                let measurement = histogramIdentity(photo: photo, identity: identity,
                                                    pixelDigest: pixelDigest,
                                                    scale: hit.key.scale,
                                                    ceiling: hit.key.ceiling)
                histogramLock.lock()
                insertMemory(histogram: hit.histogram, for: measurement.key)
                histogramLock.unlock()
                rememberMeasuredFrame(measurement.key)
                publish(histogram: hit.histogram, key: measurement.key, frame: false)
                return
            }
            // Name the miss: another digest for a photo we have measured before is exactly the
            // `documentChanged` fact the acceptance reads; no rows at all is a first visit.
            if store.hasAnyEntry(assetID: canonical.assetID) {
                histogramMissReasons.documentChanged += 1
            } else {
                histogramMissReasons.noEntry += 1
            }
        }
        lastHistogram = nil
        histogramMeasuredKey = nil
        session?.recordHistogram(nil)
    }

    /// `CanvasFrameCache.pixelEditDigest` without the render-queue memo (main-thread callers).
    private func directHistogramPixelDigest(_ edit: EditModel) -> String {
        if let override = histogramPixelDigestForTesting { return override(edit) }
        return CanvasFrameCache.pixelEditDigest(edit)
    }

    /// 428 — what the A② assertion reads: a photo switch must not empty this.
    var histogramCacheCount: Int {
        histogramLock.lock()
        defer { histogramLock.unlock() }
        return histogramCache.count
    }

    /// 457 — the memory entries' keys, so "a preview frame wrote no `…-s0.5` entry" is asserted on the
    /// cache itself rather than inferred from a count.
    var histogramCacheKeysForTesting: [String] {
        histogramLock.lock()
        defer { histogramLock.unlock() }
        return Array(histogramCache.keys)
    }

    /// 428 — the key the card's numbers are filed under, for a test that wants to ask the disk for
    /// exactly what a frame produced. Main thread only (the publish path writes it there).
    var lastHistogramKeyForTesting: String? { histogramMeasuredKey }

    /// The disk cache of the library that is open right now (`nil` when none is), memoised because
    /// deriving it hashes the library path. Main thread only: it reads the session's `libraryURL`.
    ///
    /// An injected `histogramStore` always wins, so a test or a bench can point the controller at its
    /// own temporary root without a library at all.
    ///
    /// 534 — the same function resolves the **catalog** store. Opening a second `Catalog` handle on
    /// the open library is deliberate: the loupe owns no session handle (the catalog is private to
    /// `CatalogSession`), and a `DatabasePool` is exactly what lets a reader coexist with the UI's
    /// writer. The handle is memoised by library path and replaced on a switch.
    func refreshHistogramStore() {
        let library = session?.libraryURL?.standardizedFileURL
        histogramLock.lock()
        let cached = resolvedHistogramStore
        let cachedPersistence = resolvedHistogramPersistence
        histogramLock.unlock()
        if histogramStore == nil, cached?.root != library {
            let store = library.map { url in
                HistogramStore(root: LibraryLayout(packageURL: url).cacheDirectory
                    .appendingPathComponent(HistogramStore.directoryName, isDirectory: true))
            }
            histogramLock.lock()
            resolvedHistogramStore = (library, store)
            histogramLock.unlock()
        }
        if histogramPersistence == nil, cachedPersistence?.root != library {
            let persistence: CatalogHistogramStore? = library.flatMap { url in
                guard let catalog = try? Catalog.open(at: url) else { return nil }
                return CatalogHistogramStore(catalog: catalog)
            }
            histogramLock.lock()
            resolvedHistogramPersistence = (library, persistence)
            histogramLock.unlock()
        }
    }

    /// Where a measurement of `key` would be found on disk (the A③–A⑥ tests read and corrupt this
    /// file instead of trusting a second code path).
    func histogramDiskURL(for key: String) -> URL? {
        histogramLock.lock()
        let disk = resolvedHistogramStore?.store ?? histogramStore
        histogramLock.unlock()
        return disk?.url(for: key)
    }
}
