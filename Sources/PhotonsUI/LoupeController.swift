import PhotonsLocalization
import AppKit
import Observation
import QuartzCore
import CryptoKit
import Metal
import PhotonsCore
import PhotonsCatalog

/// 539 — whether opening a library warms the anchor photo's v9 development in the background.
///
/// One switch, one constant. `PHOTONS_WARM_V9=0` (or any leading `0`) turns it off; absent means on,
/// which is the owner's default. When off, the open path makes no decode request here at all — the
/// bytes and the behaviour are exactly the pre-539 ones.
public enum V9PrewarmConfiguration {
    public static let environmentKey = "PHOTONS_WARM_V9"
    /// The default the owner chose: an open library warms one photo.
    public static let enabledByDefault = true

    public static func isEnabled(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let raw = environment[environmentKey] else { return enabledByDefault }
        return !raw.hasPrefix("0")
    }
}

/// Fits or zooms the anchor photo through `RenderGraph` and presents the S4 texture.
///
/// One ladder, keyed on `LoupeViewState` (a camera position in **source pixels**) and on the
/// *rung* the frame is rendered from (`DecodeLadder`, §11.10):
///
///   · **fit** and **1:1 and beyond** ask the ladder for the same target rung, the full decode; a
///     window (`RenderOptions.outputWindow`) is what makes 1:1 cheap to *render*, and the rung is
///     what makes it expensive to *develop*. Neither is scaled by the layer, and panning re-renders
///     the window — it never moves a layer around.
///   · **The first frame never waits for a development.** If the full rung is not resident yet the
///     ladder hands over the 0.5 rung that is, so 1:1 opens on a magnified preview in one render and
///     the full-resolution frame replaces it when ImageIO is done. That preview is a *stage*, not a
///     steady state: a resident full rung is what every later frame (pan, pinch, edit) renders from.
///
/// **Two queues (Q29).** Developments run on `DecodeQueue`'s own serial queue; frames run on `queue`.
/// A 60 MP development is 800–1400 ms, and while it runs the camera keeps moving: every frame renders
/// from whatever rung the ladder already has (0.5 while the full one is being made), and the moment a
/// bigger rung lands the ladder stores it and **one** replacement frame goes up. A frame never
/// develops, so it is never queued behind ImageIO — which is the difference between "the picture
/// freezes for a second" and "the picture is briefly soft".

/// 463 — the loupe's visible answer to "the file is not where the library says".
///
/// A banner, not a sheet: the user is deleting photos in a row, and a modal would interrupt every
/// one of them. One sentence plus the two verbs that already exist in the context menu (search for
/// the lost file / remove the entry, recycling the original). It is a real view with real buttons,
/// so a click works and a test can ask whether it is on screen instead of trusting an `if`.
final class MissingFileBannerView: NSView {
    static let height: CGFloat = 46
    static let maxWidth: CGFloat = 620

    let titleField = NSTextField(labelWithString: MissingMarkText.fileGone)
    let findButton = NSButton(title: MissingFileText.findMenuTitle, target: nil, action: nil)
    let removeButton = NSButton(title: MissingMarkText.removeFromLibrary, target: nil, action: nil)

    var onFind: (() -> Void)?
    var onRemove: (() -> Void)?

    /// What the banner says — the acceptance reads this string, not the pixels.
    var titleText: String { titleField.stringValue }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.94).cgColor
        layer?.cornerRadius = 10
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.55).cgColor

        titleField.font = .systemFont(ofSize: 13, weight: .semibold)
        titleField.textColor = .labelColor
        titleField.lineBreakMode = .byTruncatingTail
        addSubview(titleField)

        for button in [findButton, removeButton] {
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.target = self
            addSubview(button)
        }
        findButton.action = #selector(findPressed)
        removeButton.action = #selector(removePressed)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("no nibs in this app") }

    override var isFlipped: Bool { true }

    /// Place the banner at the top centre of its host, never wider than the canvas. Slide (never
    /// resize) for a narrow canvas, the same rule the progress cards use.
    func layout(in host: CGRect) {
        guard host.width > 1, host.height > 1 else { return }
        let width = min(Self.maxWidth, max(280, host.width - 32))
        let x = host.minX + (host.width - width) / 2
        let y = (superview?.isFlipped ?? false)
            ? host.minY + 12
            : host.maxY - Self.height - 12
        frame = NSRect(x: x, y: y, width: width, height: Self.height)

        let inset: CGFloat = 12
        let buttonHeight: CGFloat = 22
        let buttonY = (Self.height - buttonHeight) / 2
        removeButton.sizeToFit()
        findButton.sizeToFit()
        let removeWidth = max(96, removeButton.frame.width)
        let findWidth = max(104, findButton.frame.width)
        removeButton.frame = NSRect(x: bounds.width - inset - removeWidth, y: buttonY,
                                    width: removeWidth, height: buttonHeight)
        findButton.frame = NSRect(x: removeButton.frame.minX - 8 - findWidth, y: buttonY,
                                  width: findWidth, height: buttonHeight)
        let titleWidth = max(10, findButton.frame.minX - inset - 8)
        titleField.frame = NSRect(x: inset, y: (Self.height - 18) / 2,
                                  width: titleWidth, height: 18)
    }

    override func draw(_ dirtyRect: NSRect) {
        // The rounded background is the layer's; drawing here is only the orange leading rule, which
        // keeps the card readable on both the matte and a bright photograph.
        NSColor.systemOrange.setFill()
        NSRect(x: 0, y: 0, width: 3, height: bounds.height).fill()
    }

    @objc private func findPressed() { onFind?() }
    @objc private func removePressed() { onRemove?() }
}

public final class LoupeController: NSViewController, HeadroomSource {

    public struct FrameResult {
        public let texture: MTLTexture
        /// 440 — who owns `texture`. A rendered frame's texture came out of its graph's pool
        /// (`.graph`); a canvas-cache hit's is 434's own blit copy (`.cacheCopy`). The present path
        /// recycles through this field, never through a caller-side guess. Defaults to `.cacheCopy`
        /// because that is the only construction site that does not pass one
        /// (`CanvasFrameCache.CachedCanvas.frameResult()`), and the wrong direction there is a leak,
        /// not a corrupted pool.
        public private(set) var owner: CanvasTextureOwner = .cacheCopy
        /// 443 — **whose** picture this frame is: the photo identity (`contentHash|assetID`, or a
        /// harness `FrameSource.identity`). A frame can outlive its photo's anchor (a switch lands
        /// while it renders), so the identity travels with the pixels instead of being re-read from
        /// the session at present time. `private(set)` + `stamp(photo:)` because the canvas-cache
        /// construction path has no session to ask and names it from its key.
        public private(set) var photo: String = ""
        /// 443 — the **rung's** upright source size: the buffer this frame was rendered from, before
        /// the `decodeScale` division `publishIngestedSource` does. `nil` on a canvas-cache hit —
        /// those pixels came from no graph and no ingest, so they have no size to publish.
        public private(set) var sourceSize: ImageSize? = nil
        public let canvas: ImageSize
        public let content: ImageSize
        /// 054: where the photograph sits inside `texture`, in canvas pixels — `RenderResult.photoRect`,
        /// carried so the present pass can paint the canvas matte (`#202020`) around the picture and
        /// never over it. The letterbox bands are *in* the texture (S2/S4 write 0 outside the picture), so
        /// this rect is the only thing that says where they are.
        public let photoRect: ImageRect
        /// 192: the rect this texture's **canvas** occupies — what the present pass must paint, as
        /// opposed to `photoRect` (where the photograph is). They differ exactly when the document is
        /// straightened *and* the frame is a window (1:1 and beyond, or zoomed out): there the canvas
        /// is the turned crop's bounding box, and painting only the picture left its margin to the
        /// clear colour `#202020` — 「旋转后缩小，画布外的遮罩侵入了画布」. Equal to `photoRect` at
        /// every right angle and at 适应, where the picture *is* the whole canvas.
        public let presentRect: ImageRect
        /// The output window this frame was rendered for, in **content pixels** of the whole frame
        /// (`RenderResult.outputWindow`); `nil` when the frame is the whole picture. The point-colour
        /// probe needs it to turn the canvas texel under the click into the render's content pixel.
        public let outputWindow: ImageRect?
        public let decodeScale: Float
        public let decodeMilliseconds: Double
        public let renderMilliseconds: Double
        public let usedCachedDecode: Bool
        public let capabilities: DecoderCapabilities?
        public let primaries: OutputPrimaries
        public let editRevision: Int
        /// The document this frame was rendered from. 256's point-colour probe re-runs the pipeline
        /// with **this** edit, not a newer one the session may already hold: the answer must describe
        /// the frame on screen.
        public let edit: EditModel
        /// SHA-256 of the presented pixels, captured before the texture goes back to the pool.
        /// Only computed when `hashesFrames` is on (it costs a 16-bit readback), which is how
        /// `--ui-smoke` asserts "undo returned to the previous pixels" rather than "a frame arrived".
        public let displayHash: String?
        /// Canvas pixels per source pixel this frame was rendered at (1 = 1:1).
        public let zoom: Double
        /// The live display headroom this frame was rendered under (`DisplayOptions.headroom`).
        ///
        /// 544 — since the panel's bound moved to the present pass, this is **not** what the pixels
        /// are clamped at any more; it is the reading that was live when the frame was made. What the
        /// screen actually shows is clamped at the live reading at present time
        /// (`lastPresentedHeadroomForTesting`).
        public let headroom: Double
        /// The visible window in source pixels.
        public let window: ImageSize

        // There is deliberately no `histogram` field (005; 034 kept the rule and changed who measures
        // it). A frame is the window the camera is showing and the card's numbers are of the
        // *picture*: carrying one here would make it possible for a later caller to publish a
        // per-frame plot. Since 034 the controller measures the frame **on its way out**
        // (`histogramStep`), measures only frames that hold the whole picture, and publishes to
        // `LoupeController.lastHistogram` — the field would only be a second, staler copy.
        /// Clipped-pixel grid (the highlight warning's input), when the warning was armed. `nil`
        /// otherwise — the readback only happens when someone is looking at it.
        public let clipped: ClippedGrid?
        /// The **scene-linear sample the histogram was counted from** (2026-10-27), i.e. the picture's
        /// pixels before S4 at the measurement's ≤ 256-long-edge lattice. The pointer's readout reads
        /// this instead of `texture`, because `texture` is S4's output and S4 is
        /// `encode(min(v, headroom))`: on this panel everything above +1.98 stop left the frame as
        /// white. `nil` when no grid was asked for (nobody is reading the pointer, or the render had no
        /// picture rect), in which case the readout falls back to `texture` and says so
        /// (`PointerPixel.source`).
        public let sceneLinearSample: LinearSample?
        /// 080: what this frame is **of** — the document, the decode (`\`), or a before/after
        /// composite of the two. A frame's pixels are only half of what a caller needs to know: the
        /// pointer readout, the status strip and the tests all have to say whether the picture on the
        /// canvas is the edit or the original (`BeforeAfterUITests` reads this instead of inferring it
        /// from a hash).
        public let mode: LoupeFrameMode
        /// 143b — which stages this frame actually executed (S1/S2/…, or skipped as cache hits).
        /// A preview that re-used the frame already on the canvas would show zero executed stages;
        /// the drag must show the same stage list as the settled render.
        public let trace: RenderTrace
        /// 143b — the white-balance triple S1 applied, straight from the render. The preview and the
        /// settled frame must agree on it bit for bit.
        public let whiteBalanceGain: SIMD3<Double>
        /// 258 — the render plan's letterbox answer, carried for the photo-switch trace: whether the
        /// frame filled the canvas or was drawn at `content`, S0's content origin, whether an angle
        /// expanded the canvas, and whether the request kept a fitting content rect instead of
        /// upscaling it. No drawing path reads these; they are the acceptance's per-frame evidence.
        public let frameInCanvas: ImageSize
        public let frameOrigin: SIMD2<Float>
        public let expandedCanvas: ImageSize?
        public let neverUpscalesContent: Bool

        /// 443 — name the photo on a frame that was built without one. The render path passes
        /// `photo:` to the memberwise init; the canvas cache builds its frame from a key and stamps
        /// the key's photo through this door (`CachedCanvas.frameResult(photo:)`).
        mutating func stamp(photo: String) { self.photo = photo }
    }

    /// One frame's cost, in milliseconds, as measured on the render queue.
    public struct FrameTimings: Sendable {
        public var decode: Double
        public var render: Double
        /// Hand-off to the layer (encoding + commit), not GPU completion.
        public var present: Double
        public var total: Double
        public var decodeScale: Float
        public var zoom: Double
        public var window: ImageSize
    }

    // MARK: where a frame's pixels come from

    /// A viewport request that does not come from the catalog.
    ///
    /// The shipped path names a photo through `CatalogSession` (an `Asset`, its `contentHash`, the
    /// catalog's file URL). The Q29 bench and the unit tests have no catalog row — they have a file —
    /// and a future import preview would have the same shape. Rather than a second render path (and a
    /// second set of bugs), they hand the loupe this, and `scheduleRender` /
    /// `requestViewportRender` build their job from it instead of the session.
    public struct FrameSource {
        public let url: URL
        /// The ladder key. Anything stable per photo and per file will do; the app uses
        /// `contentHash|assetID`.
        public let identity: String
        public let viewport: ImageSize
        /// The camera this file is rendered at. `var` because the loupe's own camera commands are
        /// what move it: `setViewState` writes the new state back here, so a harness that says "show
        /// this file" is not frozen at the camera it was constructed with (a `zoom(to:)` would
        /// otherwise change `viewState` and render the old one, silently).
        public var state: LoupeViewState
        public let edit: EditModel

        public init(url: URL, identity: String, viewport: ImageSize,
                    state: LoupeViewState = .fit, edit: EditModel = .neutral) {
            self.url = url
            self.identity = identity
            self.viewport = viewport
            self.state = state
            self.edit = edit
        }
    }

    /// When set, frames are made for this URL instead of the session's anchor photo (tests, the
    /// bench, an import preview). `nil` in the app.
    ///
    /// 派单 031 / 571-A: writing a frame source whose **detail amounts moved** is the harness spelling
    /// of "the user moved a 细节 slider". It only arms the "hand stopped" timer; the canvas is not
    /// re-rendered while the slider is held (571-A: no half-resolution canvas frame exists to draw).
    public var frameSource: FrameSource? {
        didSet {
            // 583 — a harness that spells a pan as "the same file at another camera" moves the camera
            // just as `setViewState` does. Not moving the counter here would leave frames for the
            // previous camera looking current (the harness is the only writer of `source.state`).
            if frameSource?.state != oldValue?.state { cameraGeneration &+= 1 }
            // 039 / 065: a different **photo** is a different picture, so the low-resolution backdrop is
            // released here (and, since 065b, the new photo's is asked for at once). An edit keeps the
            // identity (`contentHash|assetID`), so a slider never reaches this line — the digest half of
            // the key moves and only marks the texture stale.
            //
            // 065: releasing the texture was not enough. The same change also has to end whatever was
            // still running for the old picture — a development, a zoom bridge carrying its frame, the
            // frame that bridge is holding — which is exactly what `cancelPendingFrames` does, and it
            // is the one path both spellings of "a different photo" (this one, and the session's
            // anchor) go through.
            notePhotoIdentity(backdropPhotoKey)
            guard detailGesturing,
                  frameSource?.edit.detailSettings != oldValue?.edit.detailSettings else { return }
            scheduleDetailSettle()
        }
    }

    /// Everything one frame needs, snapshotted on the main thread: the render queue must never read
    /// `session` itself (a slider would race it) and the decode queue must never read a view state.
    struct RenderJob {
        /// Who asked for this frame. It decides which counter it lands in and — the part that is easy
        /// to get wrong — which single-flight flag it is allowed to release: a scheduled frame must not
        /// release a pan's flag, or a second pan frame could start while the first is still rendering
        /// and the newest camera would stop winning.
        enum Kind {
            case scheduled, view, edit
            /// 067: a frame the layout asked for because the canvas changed. Its own kind so it can be
            /// single-flight — one render at a time, at most one follow-up at the final size — while a
            /// *live* drag (which is the storm) asks for nothing at all.
            case resize

            /// 532 — the spelling `presentRecords` carries, so a sequence can say *which* request a
            /// frame answered.
            var label: String {
                switch self {
                case .scheduled: return "scheduled"
                case .view: return "view"
                case .edit: return "edit"
                case .resize: return "resize"
                }
            }
        }

        let kind: Kind
        let url: URL
        /// The **photo** identity — `contentHash|assetID`, with no decode component.
        ///
        /// 派单 011 A: the decode inputs are appended by `makeFrame` (one place, `DecodeInputs
        /// .appending(to:)`), so a job must carry the bare photo identity or the component lands
        /// twice. It did land twice before this split (`…|wb=5500K/+0|wb=5500K/+0`): the development
        /// was written under the queue's key while every frame looked itself up under the doubled
        /// one, so the white balance developed and the canvas never showed it — "改白平衡画面不变".
        let baseIdentity: String
        let viewport: ImageSize
        /// 344 — `var` so the low-resolution whole picture can render **this job's** document (the
        /// backdrop's own derives from it) without a second parameter assembly. Every other field is
        /// inherited by value, which is what makes 「预览 job 与画布 job 同源」 a property of the type
        /// instead of a comment: a new snapshot field (340's `canvasRole`, `cropIsActive`, …) reaches
        /// the backdrop without anyone remembering to copy it.
        var edit: EditModel
        let state: LoupeViewState
        /// The rung this frame wants. `DecodeLadder.fullScale` for everything except a frame drawn
        /// while a 细节/降噪 slider is moving (派单 031): a detail change is a **new development**, so
        /// following the thumb at full size would put a 1–5 s 60 MP decode behind every tick. While
        /// the drag lasts the ladder is asked for the 0.5 rung only; 200 ms after the hand stops, a
        /// full-size frame is requested and replaces it.
        let target: Float
        /// The caller's frame generation. `var` because `scheduleRender` bumps the counter *after* it
        /// has decided there is something to draw, and the job it just built has to carry the new one.
        var generation: Int
        /// 583 — the camera this job was built for, as a monotone counter. `generation` moves for a
        /// document/photo/resize intent; a **camera** change (pan, pinch, stop) deliberately does not
        /// move it, so without this a frame rendered for the previous camera reached the layer. A
        /// frame whose camera generation is no longer the controller's is the same kind of stale
        /// frame as a `generation` mismatch and is dropped at the same place.
        var cameraGeneration: Int
        /// Only edit frames carry a slider timestamp.
        let changedAt: CFAbsoluteTime
        /// 080: what the frame is of, snapshotted with the document and the camera. A `\` or a
        /// 对比 drag that lands while a frame is in flight must not be undone by that frame
        /// presenting — the generation gate drops it, and this field is why the follow-up renders
        /// the right thing without reading the controller from the render queue.
        var mode: LoupeFrameMode = .edited
        /// 162 §2.2 — the crop workspace's fit multiplier, snapshotted on the main actor with the
        /// camera. The render queue must not read `cropTool.isActive` itself (that is a main-actor
        /// view state); this is the render half of the same entry zoom.
        var fitScale: Double = 1
        /// 307 — which canvas the frame is of, snapshotted on the main thread with the camera. Before
        /// 333 the render queue asked `cropTool.canvasRole` itself, i.e. it read a live object the main
        /// thread edits while a crop box is dragged (`Retired/Photons-2026-11-09-155612.ips`: the
        /// over-release that killed the process on `photons.loupe.render`).
        var canvasRole: CanvasRole = .export
        /// 162 / 258 — the crop workspace half of `neverUpscalesContent`, snapshotted for the same
        /// reason (`cropTool.isActive` is main-actor view state).
        var cropIsActive: Bool = false
        /// 333 — the session facts `makeFrame` stamps on the frame it returns, snapshotted with the
        /// rest of the job so the render queue never touches `CatalogSession`.
        var editRevision: Int = 0
        var highlightWarning: Bool = false
        /// 434 — may this frame be kept in the window canvas cache? A rung arrival is a settled frame
        /// (the decode has landed, the camera is still); a pan is not. `.scheduled` / `.resize` are
        /// settled by construction, `.edit` never is.
        var cacheable: Bool = false

        /// The rung identity this job develops and renders from: the document's decode key on top of
        /// the photo identity. Derived from `edit`, never stored, so the two cannot drift.
        var identity: String { edit.decodeInputs.appending(to: baseIdentity) }
    }

    // MARK: views

    public let canvasView = LoupeCanvasView()
    let container = NSView()
    let statusChip = LoupeStatusChip()
    /// 画布右下角的**固定档位**缩放拖动条（液态玻璃药丸）。
    ///
    /// It names a rung and nothing else: its only way out is `onZoom`, wired to `zoom(to:)` — the
    /// same command the 倍率 menu and ⌘= use, bridge included. So the pill adds an input device,
    /// not a second zoom model.
    public let zoomSlider = ZoomGlassSlider()
    /// The two UI-only overlays. Both are transparent siblings of the `CAMetalLayer`, both refuse
    /// hit tests, and neither is part of a document or of any cache key.
    let highlightOverlay = HighlightOverlayView()
    let draftOverlay = MaskDraftOverlayView()
    /// The selected mask's control points (task 032) — grips and guides, drawn over the canvas and
    /// hit-tested by the controller (never by this view: `hitTest` is nil).
    let maskHandlesOverlay = MaskHandlesOverlayView()
    /// 裁切框 (task 035) — the dimmed outside, the frame, its eight grips and the thirds grid. Same
    /// contract as the two above: `hitTest → nil`, and the positions come from `CropTool.layout`,
    /// i.e. from the one projection.
    let cropOverlay = CropToolOverlayView()
    /// 387 — 「降噪中」 的居中卡片: a fixed 180×74 box with three lines (降噪中 / 宽×高 / 分:秒).
    /// Same contract as the three above (transparent, `hitTest → nil`, drawn in `draw(_:)`), and it
    /// starts hidden — `refreshDenoiseHUD` is its only writer.
    let denoiseHUD = DenoiseProgressOverlay()
    /// 392 — 「HDR 合成」 的居中卡片: the same fixed 180×74 box, three lines
    /// (HDR 合成 / N 张 / 分:秒). Same contract as the two above (transparent, `hitTest → nil`,
    /// drawn in `draw(_:)`), starts hidden, and `refreshHDRMergeHUD` is its only writer.
    ///
    /// It is a **separate view** from `denoiseHUD` on purpose: the two cards overlap geometrically, and
    /// two states in one view would mean 「hide the denoise card」 and 「show the merge card」 sharing a
    /// single `state` field. 392 §7.3 says a simultaneous pair is not a case this ticket solves.
    let hdrHUD = HDRMergeProgressOverlay()
    /// 裁切工具条: 比例 / 拉直 / 翻转 / 九宫格 / 应用 / 取消. The only chrome on the canvas that takes
    /// clicks, and it exists only while the tool is on.
    let cropBar = CropToolBar()
    /// 463 — 「文件不在原位置」, with the two verbs the context menu already owns. Hidden unless the
    /// anchor itself is flagged missing; `refreshMissingBanner` is its only writer.
    let missingBanner = MissingFileBannerView()

    /// The mask painter: pointer → sampled points → `Stroke` (Q22). Owned here because the paint
    /// gesture is a canvas gesture, and handed to the view so `mouseDown` knows which of the two
    /// gestures a drag is.
    public let maskCanvas: MaskCanvasController

    /// 旋转/裁切 (task 035). Owned here because the frame is a canvas gesture; the draft it edits is
    /// view state and never enters `EditModel` until 应用.
    public let cropTool: CropToolController

    // MARK: render plumbing

    let queue = DispatchQueue(label: "photons.loupe.render", qos: .userInitiated)
    /// Developments, on their own serial queue (Q29). Nothing about a frame waits for it: this queue
    /// owns `RAWDecoder`, the render queue owns `RenderGraph`, and the only thing they share is the
    /// ladder's buffers (guarded by its own lock).
    private let decodeQueue = DecodeQueue(label: "photons.loupe.decode")

    // MARK: - 539 · v9 prewarm

    /// The switch the open path reads. Initialised from `PHOTONS_WARM_V9`; tests set it before an
    /// open to pin either side, and the app never changes it.
    public var warmsV9OnLibraryOpen = V9PrewarmConfiguration.isEnabled()

    /// Test seam: hold the prewarm inside the **same** `develop` path long enough for a switch to
    /// happen. Production leaves it at 0, so the closure below is exactly `Self.develop`.
    public var v9PrewarmDelayForTesting: TimeInterval = 0

    /// All prewarm state is written from the main thread (trigger and completion) and read by the
    /// render queue when a frame asks whether the user is reusing the decode, so it lives behind one
    /// lock. The ladder has its own.
    private struct PrewarmState {
        /// The rung identity whose background development is on the queue right now.
        var activeIdentity: String?
        /// The rung identity that has landed in the ladder and can answer a first frame.
        var readyIdentity: String?
        var startedAt: CFAbsoluteTime?
        var finishedAt: CFAbsoluteTime?
        /// How many first frames reused a prewarm. Cumulative across libraries in this controller.
        var reused = 0
        /// A prewarm is reused once, not once per frame of the same visit.
        var reuseCounted = false
        var failures = 0
        /// Switches that made a running prewarm give way (the acceptance's cancellation reading).
        var gaveWay = 0
    }
    private let prewarmLock = NSLock()
    private var prewarmState = PrewarmState()

    private func lockedPrewarm<T>(_ body: (inout PrewarmState) -> T) -> T {
        prewarmLock.lock(); defer { prewarmLock.unlock() }
        return body(&prewarmState)
    }

    /// The moment the last background warm was requested — `nil` when `PHOTONS_WARM_V9` is off or no
    /// library has opened yet.
    public var v9PrewarmStartedAt: CFAbsoluteTime? { lockedPrewarm { $0.startedAt } }
    /// The moment it succeeded **or** failed. `nil` while it is still on the queue.
    public var v9PrewarmFinishedAt: CFAbsoluteTime? { lockedPrewarm { $0.finishedAt } }
    /// First frames that were answered by a prewarm instead of a second development.
    public var v9PrewarmReused: Int { lockedPrewarm { $0.reused } }
    /// Failed warms. One count, no alert: a library whose anchor cannot decode still opens.
    public var v9PrewarmFailureCount: Int { lockedPrewarm { $0.failures } }
    /// Switches that cancelled a warm (its slots were handed back to the photo on screen).
    public var v9PrewarmGaveWayCount: Int { lockedPrewarm { $0.gaveWay } }
    public var isV9Prewarming: Bool { lockedPrewarm { $0.activeIdentity != nil } }

    var presenter: CanvasPresenter?
    /// The layer's presenter, for a test that asserts on what reached the drawable (068). Read-only and
    /// `nil` only before `viewDidLoad` — the app never reaches for it.
    public var canvasPresenter: CanvasPresenter? { presenter }
    // 340 — `graph / graphIdentity / graphPhoto / graphDecodeVersion / graphDetail` used to sit here
    // as five bare fields: `makeFrame` wrote them on `photons.loupe.render`, and `anchorBaseWhiteBalance`,
    // `measuredAsShotIlluminant`, `sampleForPointColor`, `present` and `measureHistogramNow` read them on
    // the main thread. Same race as 333's `decoded*`, same kind of `.ips` (an over-release on a `RenderGraph`
    // reference instead of a `LinearImage`). They are the second half of `FrameSnapshot` now — one box,
    // one store, and a frame can never be seen beside another frame's graph.

    /// 037 ② / 039 — the low-resolution **whole picture** the canvas draws outside a shrinking frame.
    ///
    /// Public so a test can read the state machine it is asserting (`generationCount`, `key`,
    /// `isIdle`); the GPU work stays in `renderBackdrop` because this class owns the graph and the
    /// queue. Nothing in the app reads it, and nothing here is a second render path: it is the same
    /// `RenderGraph.render`, at a smaller scale, once per dirty pointer entry.
    public let backdrop = BackdropCache()

    /// 434 — the window canvas cache: up to ten settled canvas frames while browsing, three after
    /// the first edit of this session. Public so the acceptance can read `count` / `bytes` /
    /// `contains` / `isIdle`; the GPU blit lives in that type, and the single present path stays here.
    public let canvasFrameCache = CanvasFrameCache()

    /// The key `scheduleRender` last looked up. Exposed so a test can ask the same question the
    /// controller asked (`canvasFrameCache.contains(controller.lastCanvasFrameCacheKey!)`).
    public private(set) var lastCanvasFrameCacheKey: CanvasFrameCache.Key?

    /// 434 — 「命中即上屏」 happens at most once per key here: the real frame that follows presents the
    /// identical pixels, and re-presenting the cached copy on every scheduled request would only add
    /// draws. A photo switch always changes the key.
    private var lastCanvasCachePresentedKey: String?
    /// 458/544 — the primaries the cache entries were last known to be rendered under. A primaries
    /// move clears the table (`refreshDisplay`); headroom is not here any more (544), because the
    /// panel's bound is applied at present time. It is never compared with a tolerance at lookup.
    private var canvasCachePrimaries: OutputPrimaries?
    /// 458/544 — what the last present actually used. 544: `headroom` is the **live reading at the
    /// moment of the draw** (the bound `present.metal` applied), not the value the texture was
    /// rendered under. `primaries` is still the entry's own S4 matrix.
    public private(set) var lastPresentedHeadroomForTesting: Double?
    public private(set) var lastPresentedPrimariesForTesting: OutputPrimaries?
    /// Document digests last seen per photo, so a digest move is recognised as an edit landing even
    /// on the harness' `frameSource` path (which has no `CatalogSession.editRevision`).
    private var canvasCacheSeenDigest: [String: String] = [:]
    /// The library whose cache table this is; opening another one releases it.
    private var canvasCacheLibraryURL: URL?
    /// 434 — cache frames that reached the layer (A②b's first half).
    public private(set) var canvasCachePresents = 0
    /// 434 — settled `.scheduled` / `.resize` / rung-arrival frames that were stored (A②b's second half).
    public private(set) var settledFramePresents = 0
    /// ⑧c reverse gate: with this off a cache hit skips the whole scheduled render. Shipped `true`
    /// (命中只决定先看到什么，不决定做不做工作).
    var rendersAfterCanvasCacheHit = true

    /// 535 — why a frame that reached the present path did not enter the window cache.
    ///
    /// The user's report was **intermittent** (「多试几次后发现有缓存」), so a boolean is not
    /// evidence: every attempt names the one component that stopped it. The settledness/quality gates
    /// the writer already had and `present`'s early exits — where the frame is not drawn at all and
    /// therefore had nowhere to be copied from — each get their own case.
    public enum CanvasCacheStoreSkipReason: String, CaseIterable, Sendable, Hashable {
        /// `.edit` (a slider drag), or a `.view` that is neither cacheable nor the settled camera.
        case notSettledKind
        /// The frame on screen is a coarser rung than the job's target.
        case belowTarget
        /// The zoom bridge is still moving and holds the frame for its end.
        case heldByZoomBridge
        /// A live resize/gesture froze the canvas.
        case heldByFrozenCanvas
        /// The frame was rendered for another canvas and drawn frozen/stretched.
        case staleCanvas
        /// 583 — the frame was rendered for another camera and never reached the layer.
        case staleCamera
        /// The GPU copy failed (no device/queue/buffer or a refused blit).
        case copyFailed
    }

    /// 535 — the last refusal, with the facts the user's reproduction needs to attribute it.
    public struct CanvasCacheStoreSkip: Equatable, Sendable {
        public let reason: CanvasCacheStoreSkipReason
        public let kind: String
        public let decodeScale: Float
        public let target: Float
        public let camera: String
    }

    /// 535 — one count per attempt that reached a real frame (cache-hit presents are not attempts).
    public private(set) var canvasCacheStoreAttempts = 0
    /// 535 — refusals by cause. A dictionary so a test can say `skips[.belowTarget] == 0`.
    public private(set) var canvasCacheStoreSkips: [CanvasCacheStoreSkipReason: Int] = [:]
    /// 535 — the most recent refusal, for the "which one blocked it this time" line.
    public private(set) var canvasCacheLastSkip: CanvasCacheStoreSkip?
    /// 535 — `CanvasFrameCache.stores` under the name the acceptance uses.
    public var canvasCacheStores: Int { canvasFrameCache.stores }

    /// The decoded buffers of the photo on screen, keyed by rung (§11.10). A single `(key, buffer)`
    /// slot here is what made `fit → 1:1 → fit → 1:1` develop the same 60 MP file three times: the
    /// preview rung and the full rung evicted each other, so every visit to either paid ImageIO
    /// again. The ladder keys on (photo, scale) and keeps one photo resident.
    let ladder = DecodeLadder()

    /// **333 — the frame state: which pixels the canvas has, whose they are, at what rung.**
    ///
    /// 340 — and now also **the graph that draws them**: `graph / graphIdentity / graphPhoto /
    /// graphDecodeVersion / graphDetail` were a second set of bare fields with the same defect, written
    /// by the same `makeFrame` and read by the same main thread. They live in this one struct because
    /// they are the same frame's — a reader that sees a new buffer must see the graph built for it, not
    /// the previous picture's.
    ///
    /// Five bare fields (`decoded / decodedIdentity / decodedURL / decodedScale / decodedCaps`) were
    /// written by `makeFrame` on `photons.loupe.render` and read by the main thread — `framing()`,
    /// `backdropPhotoKey`, `hasIngestedPlaceholderSource`, the droppers, the heal source — with no lock
    /// between them. Three `.ips` (`Photons-2026-11-10-113046.ips` and two in `Retired/`) are the same
    /// over-release: the main thread retained a `LinearImage` or a String the render queue had just
    /// released, and the release that followed was `EXC_BAD_ACCESS` inside `framing(viewport:)`.
    ///
    /// One value behind one `NSLock`, the same shape as `CanvasSizeBox` / `FullPictureBox`. A store and
    /// a read are each one lock around a struct copy: pointers and numbers only, never pixels (a
    /// `LinearImage` is a `[Float16]` reference, so copying the struct is one retain). The lock never
    /// allocates, never calls out and never reads `cropTool` / `session` / `viewState` — a caller takes
    /// a snapshot **once** and works from it, so a frame landing mid-way cannot make one computation
    /// read two different pictures.

    private final class FrameSnapshotBox {
        private let lock = NSLock()
        private var value = FrameSnapshot()
        func store(_ new: FrameSnapshot) { lock.lock(); value = new; lock.unlock() }
        func current() -> FrameSnapshot { lock.lock(); defer { lock.unlock() }; return value }
    }
    private let frameBox = FrameSnapshotBox()
    /// One read of the frame state. Every reader keeps the value for its whole computation.
    // 572: widened for AutoAdjustService (the move is mechanical; the next lane removes the host back-reference)
    var frameState: FrameSnapshot { frameBox.current() }

    /// Test seam (094): a synthetic buffer with the two classes of points (all-negative vs a single
    /// negative channel) is the only way to prove `autoBlackOffset()` end to end without a real RAW
    /// that happens to carry a −0.018 outlier. Production never sets this; same `...ForTesting`
    /// convention as the overlay layouts below.
    var decodedForTesting: LinearImage? {
        get { frameState.image }
        set {
            var next = frameState
            next.image = newValue
            frameBox.store(next)
        }
    }
    /// 333 probe seam — the identity `makeFrame` stamps on the frame state, read on the main thread
    /// (the probe must not read `session` from its own queue: that would be a second race).
    var backdropPhotoKeyForTesting: String? { backdropPhotoKey }
    /// 444 / §20 P1 — the only readers of `presentation`: the state is written, never obeyed.
    var presentationForTesting: CanvasPresentation { presentation }
    var presentationContentForTesting: String { presentation.content.label }
    /// 333 test seam — whose pixels the frame state holds (`202 ④`'s gate). The ③ equivalence suite
    /// transcribes the pre-333 `framing()` and needs this value by name.
    var decodedIdentityForTesting: String? { frameState.identity }
    /// 448 — the rung the resident frame came from, read the same way the gate reads it.
    var frameScaleForTesting: Double { frameState.scale }
    /// 333 probe seam — the other main-thread reader in the crash chain (`290`).
    var hasIngestedPlaceholderSourceForProbe: Bool { hasIngestedPlaceholderSource }
    /// 340 probe / acceptance seam — the **graph group** (`graph / graphIdentity / graphPhoto /
    /// graphDecodeVersion / graphDetail`), read on the caller's thread.
    ///
    /// 340 之前这五个是 `makeFrame` 在 `photons.loupe.render` 上写的裸字段，而主线程的
    /// `anchorBaseWhiteBalance` / `measuredAsShotIlluminant` / `sampleForPointColor` / `present` /
    /// `measureHistogramNow` 也在读它们 —— 与 333 的 `decoded*` 是同一类竞态。340 之后它们与
    /// `decoded*` 在**同一个** `FrameSnapshot` 里，这条 seam 因此只做一件事：取**一次**快照，再把五个
    /// 字段一起交出去（与那些读点的「先取后比」完全同形）。
    var graphGroupForTesting: (photo: String?, decodeVersion: String?, detail: DetailSettings,
                               identity: String?, hasGraph: Bool) {
        let frame = frameState
        return (frame.graphPhoto, frame.graphDecodeVersion, frame.graphDetail,
                frame.graphIdentity, frame.graph != nil)
    }
    /// 340 — the frame's own cache key (`makeFrame`'s `cacheIdentity`), so the ④ equivalence suite can
    /// pin the **key** beside the projection. A pure function of the photo and the document's decode
    /// inputs — the same two things `makeFrame` keys a rung on.
    func frameCacheKeyForTesting(url: URL, edit: EditModel) -> String {
        Self.rungIdentity(url.lastPathComponent, inputs: edit.decodeInputs)
    }
    /// 333 diagnostic counter — how many `framing()` calls one gesture costs. The crash chain
    /// amplified itself by calling it **4–5×** per wheel event; the acceptance reads this number.
    public internal(set) var framingCalls = 0
    private var decodeMilliseconds: Double = 0
    var generation = 0
    /// 583 — every camera write (`setViewState`'s one line) moves this. It answers "is this frame's
    /// camera still the one on screen?" without overloading `generation`, whose moves are document,
    /// photo and canvas intents (the crop overlay and the canvas cache both key on those). A pan must
    /// not invalidate a document intent, and a document intent must not make a stale camera current.
    public private(set) var cameraGeneration = 0
    /// **592 reverse gate — never false in the app.** With it off, a frame whose only difference from
    /// the live camera is its pan centre is dropped exactly as before 592; the acceptance turns it off
    /// to show the pan test depends on this path. Read by `isStalePanOnly` and `present`'s same-scale
    /// branch, i.e. by both gates this change relaxes.
    nonisolated(unsafe) static var allowStalePanFrames = true
    /// **599 reverse gate — never false in the app.** With it off, a bare Escape in the loupe with a
    /// multi-selection keeps the selection and falls through to `zoomToFit()` (the pre-599 behaviour),
    /// so the acceptance can show the new branch is load-bearing. Read only by
    /// `LoupeCanvasView.keyDown`.
    nonisolated(unsafe) static var escapeDeselectsInLoupe = true
    // 572: widened for AutoAdjustService (the move is mechanical; the next lane removes the host back-reference)
    weak var session: CatalogSession?
    private let bridge = ObservationBridge()

    /// `--ui-smoke` turns this off so its synchronous frame does not race the automatic ladder.
    public var autoRenderEnabled = true

    /// Read back every presented frame and hash it. Off by default: a 2560×1600 readback is 32 MB.
    public var hashesFrames = false


    /// P5a: the 原图 / 前后对比 state machine. It answers only what the next frame is *of*; the
    /// document, the history and the decode ladder are untouched. `onChange` is wired in `init` to
    /// `frameModeDidChange`, the one place that moves the generation and asks for a frame.
    public let compare = LoupeCompareSession()

    public private(set) var originalFrames = 0
    public private(set) var compareFrames = 0


    /// How close to the line a click has to land, in points. Wide enough to grab with a mouse, narrow
    /// enough that a click meant for the picture (a pan, a mask) is not taken by the line.
    ///
    /// `LoupeCompareSession.dividerHit` uses the same 9.0 literal; keep the two in step.
    public static let compareGrabPoints = 9.0

    /// Ask for a histogram at all — the inspector card's switch.
    ///
    /// On by default because the card is always on screen in this build. What it does *not* mean is
    /// "measure every frame": since 005 the histogram is a measurement of the **picture**, so it is
    /// re-measured only when the picture's *key* changes — a new photo, a new decode rung, or an edit
    /// — and never because the viewport moved. Panning and zooming measure nothing at all
    /// (`histogramStep(for:from:...)`).
    ///
    /// Since 034 there is no debounce between the key change and the measurement: the numbers are
    /// read out of the frame that key change already produced (`RenderGraph.measureFrameHistogram`),
    /// so a slider drag moves the plot on the frame it draws. What is still skipped is everything a
    /// frame can be that is not news: the same key (a pan), or a frame that is only a *window* into
    /// the picture (1:1 and beyond).
    public var collectsHistogram = true

    /// Frames that **published nothing**: the picture's key had not moved (a pan or a zoom), the
    /// frame was a window into the picture, or the measurement failed.
    ///
    /// Kept as a counter (and asserted by the cadence tests) because "a gesture costs no histogram"
    /// is the claim this whole design rests on, and a counter cannot be talked out of the answer the
    /// way a frame time can.
    ///
    /// **034 changed what is counted.** It used to count *every* frame, because every frame measured
    /// nothing (the measurement was a separate render behind a debounce). Now a frame that measured
    /// its picture is not skipped, so for the frames a loupe drew: `frames == refreshed + cache hits
    /// + skipped`.
    ///
    /// **045**: a window frame is still counted here — *this frame* published nothing — but it now
    /// arms the background whole-picture measurement (`fullPictureSource` / `measureHistogram`) that
    /// follows the edit. So `histogramRefreshCount` can move without a frame, and the sum above is a
    /// claim about frames only.
    public internal(set) var histogramSkippedFrames = 0
    /// Frames whose numbers **reached the card** — measured on that frame, or reused from the cache.
    public internal(set) var histogramCollectedFrames = 0
    /// Frames that actually **ran a measurement** (`measureFrameHistogram`). A cache hit for a
    /// picture that was already measured is not one, and a frame whose key had not moved never gets
    /// that far.
    ///
    /// 045: a zoomed edit's whole-picture measurement counts here too, because it *is* a measurement —
    /// so this is "measurements of the picture", not "frames that measured".
    public internal(set) var histogramRefreshCount = 0
    /// 457 — measurements a **frame** ran (`histogramStep`'s `measured == true`).
    ///
    /// The acceptance for a photo switch reads the delta across the switch: a photo whose numbers are
    /// already in the cache must be `0` here. Different from `histogramRefreshCount` on purpose — the
    /// latter also counts 045's background whole-picture measurement, and the switch claim is about
    /// the frame that carries the plot.
    public internal(set) var histogramMeasurementCount = 0
    /// The last measurement's own cost (frame readback + binning + the GPU wait), in milliseconds.
    ///
    /// **034 changed what it measures**: it used to be a whole extra thumbnail render (≈11 ms), now it
    /// is the readout of a frame that was drawn anyway (≈1.4 ms engine-side).
    public internal(set) var lastHistogramMilliseconds: Double = 0
    /// The last measurement's latency: "this frame started drawing" → "the card has new numbers".
    public internal(set) var lastHistogramLatency: Double = 0
    /// Why the last measurement did not run (`nil` when it did).
    ///
    /// Two values matter: `"window frame"` (034 — the frame is a crop of the picture, so its pixels
    /// are not the picture's and the card keeps the whole-picture numbers it has) and a decoder's
    /// message (a development that had not landed). A successful publish clears it.
    public internal(set) var lastHistogramError: String?

    /// Guards `histogramCache`/`histogramCacheOrder`, `histogramFrameKey` and `histogramInFlight`.
    ///
    /// The cache used to be touched from main (`measureHistogramNow`) and from the render queue (the
    /// debounced measurement) with nothing between them. 034 measures on the render queue on *every*
    /// frame that changes the picture, so the two sides are now genuinely concurrent: one lock, one
    /// scope.
    let histogramLock = NSLock()
    /// The key `lastHistogram` belongs to. Main thread.
    var histogramMeasuredKey: String?
    /// The key of the last frame that measured (or cache-hit) the picture — the dedupe that makes a
    /// pan free. Guarded by `histogramLock`: `cancelPendingFrames` clears it on main while a frame may
    /// be comparing it on the render queue.
    var histogramFrameKey: String?
    /// Histogram steps handed to main but not applied yet. Guarded by `histogramLock`; since 045 it is
    /// no longer the only thing `histogramIsIdle` reports on (a windowed edit's background measurement
    /// is the other), but it is still the main-queue hop.
    var histogramInFlight = 0

    //
    // 034's rule was "only a frame that holds the whole picture may publish", because a 1:1 frame is a
    // *crop* and its bins are the crop's. That answer left the card standing still for the whole of a
    // zoomed drag (the owner's report: 「拖动黑色/白色 后 直方图就不更新了」). The picture did change —
    // only the frame stopped being the picture — so the fix is to measure the **picture** off the frame
    // path, as Lightroom does, instead of measuring the frame.
    //
    // Three properties, and each one is why the machinery below looks the way it does:
    //
    //   · **the frame path never waits for it.** The window frame hands its pixels to the canvas and
    //     returns; the measurement runs on `pictureQueue` with its own `RenderGraph`. Sharing the frame
    //     graph would mean sharing its `TexturePool` (a plain dictionary, not thread-safe) with a
    //     render, and serialising the two would put 11–24 ms of measurement in front of the next
    //     frame;
    //   · **at most one runs, and a newer edit replaces an older one.** One pending slot, overwritten
    //     by every newer key; an outcome for a picture the card has moved past is dropped, so the plot
    //     never flashes an intermediate document;
    //   · **a frame and an edit can never cross.** The injected base (`fullPictureSource`) carries the
    //     digest of the edit it was rendered with, and it is only read when that digest *is* this
    //     edit's. Everything else falls back to a whole-picture render of the edit that is being
    //     measured — never to a frame that holds an older document.

    /// Where a **whole-picture** measurement may read the picture from, instead of rendering one here.
    ///
    /// The cheapest whole picture available in this app is the low-res full-picture base the canvas
    /// already keeps for a shrinking zoom (037/039). Handing it over is one `measureFrameHistogram`
    /// call — 256 on the long edge, ≈1 ms — where rendering the picture costs 11–24 ms.
    ///
    /// - Parameters (returned): `texture` the display-encoded rgba16f base; `content` the picture's
    ///   rect inside it, in texture pixels; `digest` the edit it was rendered with
    ///   (`Histogram.editDigest`).
    ///
    /// **The digest is the whole contract.** A base rendered for another document is not this
    /// picture, and a caller with nothing current returns a digest that cannot match (or `nil`); the
    /// measurement then falls back to `RenderGraph.measureHistogram` on the same background queue.
    /// `nil` (the default) means the base is not wired and every zoomed edit takes the render path.
    ///
    /// **Threading.** The closure is called on the measurement queue
    /// (`photons.loupe.picture`, utility), never on main and never on the render queue, so it may not
    /// block on the main thread (a `DispatchQueue.main.sync` inside it would deadlock a slider drag).
    /// The texture it returns is read *after* the closure returns, on that same queue: do not hand over
    /// a texture another thread is writing at the time.
    public var fullPictureSource: ((EditModel) -> (texture: MTLTexture, content: ImageRect,
                                                   digest: String,
                                                   ceiling: Double,
                                                   histogram: Histogram?)?)?

    /// The serial queue a windowed edit's whole-picture measurement runs on.
    ///
    /// Deliberately **not** `queue`: see the note above — a graph owns one command queue and one
    /// texture pool, so this path has its own graph (`pictureGraph`) and its own thread. Utility QoS
    /// because nothing is waiting on it: the user is dragging a slider, and the plot is allowed to
    /// arrive one measurement late.
    let pictureQueue = DispatchQueue(label: "photons.loupe.picture", qos: .utility)

    /// The newest armed request (`nil` once a worker has taken it). Guarded by `histogramLock`.
    var picturePending: PictureRequest?
    /// The key of the newest picture armed — the staleness test an outcome is checked against.
    var pictureLatestKey: String?
    /// The key of the picture a window frame has already asked for, so twenty pan frames at 1:1 ask
    /// once. Cleared when it lands (or fails, so a transient failure is retried).
    var pictureArmedKey: String?
    /// Measurements running on `pictureQueue` right now. Guarded by `histogramLock`.
    var pictureRunning = 0
    /// Whether a drain is already scheduled on `pictureQueue`. Guarded by `histogramLock`.
    var pictureScheduled = false
    /// Measurements that read the injected base, and that rendered the picture instead (045's two
    /// paths, counted for the tests and for the claim "the base is used when it is current").
    var pictureFrameUses = 0
    var pictureRenderUses = 0
    /// Requests **cancelled before they started** — replaced in the pending slot by a newer edit. This
    /// is the counter that makes "at most one measurement runs" checkable: `pictureArms ==
    /// (pictureFrameUses + pictureRenderUses) + pictureDrops` once the queue is quiet.
    var pictureDrops = 0
    /// Measured outcomes whose numbers were thrown away because a newer edit had been armed while they
    /// measured. Those *did* measure (they are in `pictureFrameUses`/`pictureRenderUses`); the plot just
    /// does not flash them.
    var pictureStales = 0
    /// Requests actually armed (a frame that asked for a picture nobody had asked for yet).
    var pictureArms = 0
    /// The graph the background measurement renders on, and the source identity it was built for.
    ///
    /// Guarded by `histogramLock`: the picture queue builds and uses it, `cancelPendingFrames` drops
    /// it on main. Holding the lock only long enough to hand the reference out is safe — an in-flight
    /// use keeps the graph alive through ARC.
    var pictureGraph: RenderGraph?
    var pictureGraphIdentity: String?

    /// `Histogram.cacheKey` → the numbers. The current picture's edit chain, so sliding back is
    /// instant, and one entry per photo the user has visited — 428 raised this from 8 to 64 so a pass
    /// through a grid row does not evict the photo they came from.
    ///
    /// The price, measured rather than estimated (`HistogramStoreTests.testInMemorySizeOfOneHistogram`):
    /// one `Histogram` is 8 × 256 bins as `Int` = **16 384 B** of counters (plus 12 ratios and the
    /// labels), so 64 of them is **1.00 MB** — the task's 750 KB estimate came from the serialised
    /// file (8.5 KB), and `Int` is 8 bytes here. 1 MB is the ceiling, the LRU still evicts, and the
    /// disk half means an evicted entry is a 0.5 ms read rather than a re-measurement.
    var histogramCache: [String: Histogram] = [:]
    var histogramCacheOrder: [String] = []
    var histogramCacheLimit = 64

    /// 428 — the disk half of the cache: one file per key, so a photo's numbers survive the memory
    /// window and the process. `nil` until a library is open (there is nowhere to put it), and a
    /// test/bench may hand in its own root. See `HistogramStore` for the format.
    public var histogramStore: HistogramStore?
    /// The store derived from the open library, memoised: building one hashes the library path.
    /// Guarded by `histogramLock`.
    var resolvedHistogramStore: (root: URL?, store: HistogramStore?)?
    /// 534 — the **catalog** half: bins stored with the photo in `asset_histograms`, keyed by
    /// `(assetID, pixel digest, measurement scale, ceiling)`. An injected value always wins, so a
    /// test can point the controller at its own library; the app resolves it from the open library.
    ///
    /// Why both this and `histogramStore`: the file cache is keyed by the **rung identity** (content
    /// hash + decode recipe), which is enough for a warm process but is not a row a library owns.
    /// The catalog row is the durable copy the next launch publishes before decoding — see
    /// `CatalogHistogramStore`. They are independent on purpose: one failing must not disable the
    /// other.
    public var histogramPersistence: CatalogHistogramStore?
    /// The catalog store derived from the open library, memoised by library path. Guarded by
    /// `histogramLock`.
    var resolvedHistogramPersistence: (root: URL?, store: CatalogHistogramStore?)?

    public internal(set) var histogramMissReasons = HistogramPersistenceMissReasons()
    /// A measurement handed here after it has reached the card, so the frame never waits for a
    /// write (0.35 ms measured) and a disk failure can never fail a render.
    let histogramDiskQueue = DispatchQueue(label: "photons.loupe.histogram-disk",
                                                   qos: .utility)
    /// 534 — the document digest memo for the histogram path: `CanvasFrameCache.pixelEditDigest` is a
    /// JSON encode plus a SHA-256, and `histogramStep` runs on every frame. Render-queue only (the
    /// synchronous test path runs on main with no render queue active).
    var lastHistogramDigestMemo: (edit: EditModel, digest: String)?

    /// The camera the *previous* frame was rendered at. `nil` after a new photo, so its first frame
    /// measures instead of being mistaken for a gesture.
    private var lastFrameState: LoupeViewState?

    /// The numbers the card is showing: the last measurement that reached the session.
    ///
    /// Kept here as well as on the session because a measurement that *failed* (a rung that had not
    /// landed) must leave it alone instead of blanking the plot, and "what did the card last get" is
    /// the fact that tells the two cases apart.
    public internal(set) var lastHistogram: Histogram?

    /// The last clipping grid the warning produced (nil while the warning is off or before a frame).
    public internal(set) var lastClipped: ClippedGrid?
    /// Frames whose histogram reached the session — the smoke asserts it is not a second render.
    public internal(set) var histogramPublishCount = 0

    // MARK: camera (fit / 1:1 / pan / pinch)

    /// Where the loupe is looking, in source pixels. The only view-state this type keeps.
    public private(set) var viewState = LoupeViewState.fit
    /// 583 — the camera the loupe is asking the renderer for. In the app that is `viewState`
    /// (`setViewState` writes it, and nothing else does). The `frameSource` harness names a camera of
    /// its own (`FrameSource.state`, written by `setViewState` in the app-shaped tests and directly by
    /// the queue/bench harnesses), so the invariant must read the same value `makeJob` puts on a job.
    var currentCamera: LoupeViewState { frameSource?.state ?? viewState }
    /// The camera the 裁切 tool borrowed: restored on 应用/取消, so a precision tool never leaves the
    /// user at a zoom they did not choose (`WINDOW_INTEGRATION.md:14` — 临时fit，退出恢复会话视口).
    var cropEntryState: LoupeViewState?
    /// 072 §E1/§E2 — 「裁切模式打开 / 关闭」, published exactly once per change.
    ///
    /// The workspace hangs the inspector's event layer on this: while the frame owns the canvas the
    /// right-hand panel is **inert** (its hosting view answers `hitTest → nil`), not merely greyed, and
    /// the moment the tool closes the panel is live again. View state, like the mode itself.
    public var onCropModeChange: ((Bool) -> Void)?
    /// 123 — a transform was **confirmed** (↵ / 完成): the workspace can now leave 变换 (the
    /// acceptance asks the panel to return to `.adjust`). Esc does not call this.
    public var onTransformConfirmed: (() -> Void)?
    /// 202 ① — **裁切 ended, whichever door**: ↵, 完成, Esc and the card's 取消 all call this, after
    /// the mode has left and the camera is heading back. The panel hangs its 「回到上一个非裁切工作区」
    /// on it, so the exit route no longer decides where the inspector lands (123's
    /// `onTransformConfirmed` stays the *document* signal; this one is the *mode* signal).
    public var onCropToolExit: (() -> Void)?
    /// What the callback was last told, so a drag tick cannot republish it.
    var publishedCropModeActive = false
    /// 072 §A1 — 确认/取消裁切后, the picture is carried from the crop framing to the entry framing by
    /// the stop-change bridge. That is the one animation in the loupe, so leaving the tool forces it on
    /// even when the *scale* happens to match (a crop change moves the picture's content, not only its
    /// ratio), instead of cutting.
    public internal(set) var cropExitAnimations = 0
    /// The continuous value a *pinch* has accumulated, in the same units as `viewState.zoom`.
    ///
    /// The camera itself is always on a rung (`LoupeViewState.snappedLevel`), which would otherwise
    /// round every 1–5 % pinch event straight back to the rung the gesture started on. Cleared by every
    /// command that names a rung outright — those are not a pinch continuing.
    private var pinchZoom: Double?
    /// What the window's screen can do; `headroom` is what S4 clamps at.
    public private(set) var displayHeadroom = DisplayHeadroom.sdr
    /// Set while the canvas layer is actually carrying extended-range values.
    public private(set) var wantsExtendedDynamicRange = false

    // MARK: edit re-render (slider → frame)

    /// 50 ms: long enough that a 30–120 Hz slider stream collapses into one render, short enough
    /// that the frame still feels attached to the hand.
    public var debounceInterval: TimeInterval = 0.05
    private var editDebounce: DispatchWorkItem?
    /// Single-flight: at most one edit render in the queue. Requests that arrive while it runs are
    /// *collapsed* into one follow-up with the newest document (never queued individually).
    private var editInFlight = false
    private var editPending = false
    private var lastHandledRevision = 0
    /// The photo the 裁切 frame belongs to. `nil` until the loupe has seen an anchor; then it is
    /// kept in step with the session on every observation. A *change* while the frame is up is what
    /// re-arms or drops the tool — never a difference caused by this field lagging the session.
    var lastHandledAnchorID: String?
    /// 169 §2b — the 变换 workspace still wants a frame. Set by `setCropWorkspaceActive`, read by the
    /// photo-change path: staying on 裁切 and clicking another picture re-arms instead of dropping.
    var cropWorkspaceWantsFrame = false
    public private(set) var editRenderCount = 0
    /// How many edit renders the debounce actually **started**.
    ///
    /// `editRenderCount` counts frames that reached the screen, which is zero while the decode ladder
    /// has no rung to draw from — a property of the ladder, not of the debounce. "Ten ticks, one
    /// render" is about this counter, and it is what the smoke asserts.
    public private(set) var editRenderStarts = 0
    public private(set) var editRenderCoalesced = 0
    /// Slider tick → new pixels, in ms. Includes the debounce window on purpose.
    public private(set) var editLatencies: [Double] = []
    /// Decode scale the current `decoded` buffer was made at; edit renders reuse it so a slider
    /// never pays for ImageIO again.
    public private(set) var currentDecodeScale: Float = 0.5


    /// The live preview, or `nil` when the canvas is showing a real frame.
    public internal(set) var whiteBalancePreview: WhiteBalancePreviewState?

    /// Called when a real frame lands and the preview is cleared — the inspector's 「模拟预览」 badge
    /// listens to this instead of polling the loupe.
    public var onWhiteBalancePreviewSettled: (() -> Void)?

    var whiteBalancePreviewToken = 0
    var whiteBalancePreviewInFlight = false
    var pendingWhiteBalancePreview: WhiteBalancePreviewRequest?
    /// The target the frame on the canvas was last preview-rendered for (`nil` = the settled frame).
    var whiteBalancePreviewShownTarget: WhiteBalance?

    /// A drag's renders, for the acceptance measurement: how many reached the canvas, how many were
    /// folded into the next one, and tick → pixels in ms.
    public internal(set) var whiteBalancePreviewRenderCount = 0
    public internal(set) var whiteBalancePreviewCoalesced = 0
    public internal(set) var whiteBalancePreviewLatencies: [Double] = []

    /// 229 — last point a 红眼 drag placed a spot at, in **source** coordinates. Only spacing is
    /// measured against it; it is cleared on mouse-up / cancel.
    var redEyeDragLast: NormalizedPoint?

    // Pan/zoom single-flight: a drag emits 60–120 events/s, a window frame costs more than that.
    var viewInFlight = false
    var viewPending = false
    /// 434 — a coalesced viewport request came from a decode arrival (a settled frame), so the frame
    /// that replaces it may enter the canvas cache.
    var viewPendingCacheable = false

    /// How many pan/pinch requests were folded into a later frame (the never-a-backlog counter).
    public internal(set) var viewRenderCoalesced = 0
    public private(set) var viewRenderCount = 0
    /// Requests that reached `requestViewportRender` past its guards, and how many of them started a
    /// frame (diagnostics: a request that starts nothing is the interesting case).
    public internal(set) var viewRenderRequests = 0
    public private(set) var viewRenderStarts = 0
    /// Frames that were rendered but thrown away because the generation moved on (a newer request
    /// superseded them) — a normal outcome during a gesture, a *bug signal* when nothing moved.
    public private(set) var staleFrameDrops = 0
    /// 583 — frames that reached `present` for a camera other than the one on screen and were
    /// recycled before the layer (the present-side half of the camera invariant).
    public private(set) var staleCameraDrops = 0
    /// 592 — frames that reached `present` one pan tick behind (same mode and zoom, older centre) and
    /// were presented instead of dropped. `staleCameraDrops` keeps its 583 meaning: frames refused
    /// because they belong to another **scale**, mode or document.
    public internal(set) var stalePanPresents = 0
    /// Frames that had nothing to draw: no decoded rung was resident when they ran.
    public private(set) var emptyFrameDrops = 0

    /// Last measured frames — printed by `--ui-smoke` and the 10k bench.
    public private(set) var firstFrameMilliseconds: Double = 0
    public private(set) var secondFrameMilliseconds: Double = 0
    public private(set) var lastFrame: FrameResult?
    /// 583 — the camera the frame on the layer was rendered for. The read-only companion to
    /// `lastFrame`: a settle test asks "is the picture on screen the current camera's?" without
    /// re-deriving it from a `FrameResult` that carries no camera.
    public private(set) var lastPresentedState: LoupeViewState?
    public private(set) var lastTimings: FrameTimings?
    public internal(set) var lastPresentError: String?

    /// 546 — the picture quads of the two renders a **compare** frame is made of, in the composite's
    /// canvas pixels (original first: left / top of the line). `nil` until a compare frame runs, and
    /// never set by a plain frame. It is the only observable evidence for 「对比的原图侧也带几何」:
    /// the two sides are separate renders, so their corners have to be compared as numbers.
    public private(set) var lastCompareQuadsForTesting: (original: [CGPoint], edited: [CGPoint])?
    /// 546 — the two canvases the compare frame's renders were made for. Same size is the other half
    /// of 「四角坐标逐点相等」: equal corners on two differently sized canvases would still be a lie.
    public private(set) var lastCompareCanvasesForTesting: (original: ImageSize, edited: ImageSize)?
    /// 546 — the picture quad of the one render this frame is of (the decode under `\`). Recorded so
    /// 「显示原图」's geometry can be pinned as *unchanged* while the compare side changed.
    public private(set) var lastFrameQuadForTesting: [CGPoint]?

    // MARK: 235 — what the editor showed before the first frame

    /// The one enum the cold-start acceptance reads. It is deliberately about **what the eye saw**,
    /// not about which renderer produced it:
    ///
    ///   · `blank` — the matte alone (the reported 「首帧空白」);
    ///   · `previousPhoto` — the previous photo's frame was still on the layer;
    ///   · `displayThumbnail` — the grid/filmstrip thumbnail stood in;
    ///   · `lowResFullFrame` — a cached whole-picture backdrop was already available.
    ///   · `canvasCache` — 434: a cached settled canvas frame was already available, so the switch
    ///     never showed the 1920 px stand-in.
    public enum FirstFrameContent: String, Sendable {
        case blank
        case previousPhoto
        case displayThumbnail
        case lowResFullFrame
        case canvasCache
    }

    /// What was on the canvas when the first frame for the current photo was actually presented.
    public internal(set) var firstFrameContent: FirstFrameContent = .blank
    /// Intentionally false only in the reverse-gate test: with it off the cold open is the old blank.
    var armsColdStartPlaceholder = true
    /// 258 — the reverse gate for the **geometry** half: with this off a 适应 frame is the old
    /// full-canvas draw (100 %), which is how the acceptance proves the 90 % assertion can go red.
    /// The shipped path is `true`; nothing in the app writes it.
    var neverUpscalesFitContent = true
    /// 258 — the reverse gate for the **content** half: with this off the previous photo's texture is
    /// left on the layer (and `presentedPhoto` keeps its identity), reproducing 「残留上一张」.
    var clearsPresentedFrameOnPhotoSwitch = true
    /// **600 reverse gate — never true in the app.** The loupe can come back to a canvas whose
    /// drawable still belongs to the previous photo because the identity moved while the **grid** was
    /// on screen (the first click of a double-click). `notePhotoIdentity` re-covers that drawable when
    /// the module is entered again; with this on it does not, so ①'s invariant must go red.
    nonisolated(unsafe) static var keepsThePreviousFrameOnSwitch = false
    /// Milliseconds from the photo change (cold open included) to the stand-in being installed.
    public private(set) var firstFramePlaceholderMilliseconds: Double = 0
    /// 344 — the stand-in's **own** pixel size, so the acceptance can say "1920 on the long edge"
    /// instead of inferring it from the canvas rectangle.
    public var firstFramePlaceholderPixels: ImageSize? { firstFramePlaceholderPixelSize }
    /// `true` while the stand-in is on screen and no frame has replaced it.
    public var firstFramePlaceholderVisible: Bool { canvasView.isShowingFirstFramePlaceholder }

    // MARK: 533 — where the stand-in path went (counters, never timings)
    //
    // The user's 「缓存丢了以后切图只剩背景色」 can only be one of four branches. They are counted
    // here so the acceptance can say *which* one fired instead of guessing from a screenshot:
    //   · `standinArmSkips` — the idempotent guard saw this photo as already presented;
    //   · `standinArmReuses` — the same photo's stand-in is already up / on its way;
    //   · `standinCacheMisses` — the cache-only read had nothing;
    //   · `standinFallbackRefusals` — the 1024 fallback was not asked for (`size <= 1024`, no URL);
    //   · `standinRefusedAfterPresented` — an image arrived but a present had claimed the photo;
    //   · `standinRefusedForOtherPhoto` — the photo changed while the thumbnail was being read.
    public private(set) var standinArmCalls = 0
    public private(set) var standinArmSkips = 0
    public private(set) var standinArmReuses = 0
    public private(set) var standinCacheMisses = 0
    /// 533 — the exact (photo, document) key missed but the photo's one 1920 HD file was found by
    /// content hash, so the switch still showed the picture the user expects.
    public private(set) var standinHDRecoveries = 0
    public private(set) var standinFallbackRefusals = 0
    public private(set) var standinFallbackRequests = 0
    public private(set) var standinInstalls = 0
    public private(set) var standinRefusedAfterPresented = 0
    public private(set) var standinRefusedForOtherPhoto = 0
    /// Hops that changed the canvas from a frame/backdrop back to a stand-in or to nothing while
    /// this photo had no frame — the "picture replaced by background" the ticket is about.
    public private(set) var standinWithdraws = 0

    /// The photo the stand-in belongs to, and the request that may still be fetching one.
    var firstFramePlaceholderPhoto: String?
    var firstFramePlaceholderToken: ThumbnailRequest?
    /// 591 — the **document** key the installed stand-in was read from. "Same photo, same key, still
    /// on screen" is the idempotence `installStandInForCurrentDocument` asks; a commit moves the key
    /// and the same photo's stand-in must be replaced, not reused.
    var firstFramePlaceholderDocumentDigest: String?
    /// 283 — the thumbnail's own pixel size, kept so a canvas resize can re-derive the same fallback
    /// rectangle when the projection is still unavailable (`framing() == nil`).
    var firstFramePlaceholderPixelSize: ImageSize?
    /// 290 — the EXIF orientation read once per stand-in (`nil` = the row has no metadata), so a
    /// live resize of the canvas does not query the catalog for the same photo again.
    var firstFramePlaceholderOrientation: (assetID: String, value: ImageOrientation?)?
    /// Set on a photo change; cleared by the first successful `present` for that photo, which is the
    /// only moment `firstFrameContent` is meaningful.
    var awaitingFirstFrameContent = false
    /// The photo whose frame is actually on the layer (nil before the first present).
    private var presentedPhoto: String?

    // MARK: 258 — photo-switch trace (internal, for the acceptance)

    /// The identity `presentedPhoto` currently holds; `nil` from a photo change until the new photo's
    /// first successful present.
    var currentPresentedPhotoForTesting: String? { presentedPhoto }
    /// The photo every piece of in-flight work belongs to — set at the instant the switch is noticed.
    var currentRenderedPhotoForTesting: String? { renderedPhoto }
    /// The texture the canvas layer is carrying, or `nil` when the switch has removed it.
    var currentCanvasTextureIDForTesting: ObjectIdentifier? { canvasTexture.map { ObjectIdentifier($0.texture) } }
    /// The photo the stand-in belongs to, while it is up or being fetched.
    var currentPlaceholderPhotoForTesting: String? { firstFramePlaceholderPhoto }
    /// The matte sheet that hides the previous photo between the switch and the first new present.
    var isCanvasCoveredForTesting: Bool { canvasView.isCoveringCanvas }
    /// The stand-in's rect in canvas points (the 90 % content rectangle it shares with the real frame).
    var placeholderRectForTesting: CGRect { canvasView.firstFramePlaceholderRect }

    /// True between a `scheduleRender` and the first frame it puts up. A cold open presents nothing
    /// until the preview rung lands (there is no buffer to draw), so "first frame" cannot be "index
    /// 0 of a loop" any more — it is the first frame after a request, whenever that arrives.
    private var awaitingFirstFrame = false
    /// Rungs a development delivered into the ladder, and deliveries that were **not painted**
    /// because the frame (or the photo) they were made for was gone. Both are counters rather than
    /// timings: "an old result never reached the canvas" is a claim about a count.
    public private(set) var rungArrivals = 0
    public private(set) var staleRungDrops = 0
    /// The identity the last `scheduleRender` was for — a photo change cancels the previous photo's
    /// queued developments instead of paying for pixels nobody will see.
    private var pendingIdentity: String?
    /// **323 — one scheduled frame in flight, and only the newest request behind it.**
    ///
    /// `scheduleRender()` used to queue a render per call, so a slider that posts one change per tick
    /// (「最高亮度」 does: the row writes the preference and the notification schedules a frame) built a
    /// queue of ten renders of ten different ceilings, each one paying the full pipeline to be dropped
    /// at the generation gate. Measured: ten ticks 16 ms apart put the last change on screen **57.6 ms**
    /// after the release — nearly four frames, on a queue whose newest entry could not start until nine
    /// stale ones had finished. The rule here is the one the white-balance preview and the pan/zoom
    /// loops already use: the newest request always wins, and a request that arrives while a frame is
    /// running replaces any earlier pending one instead of queueing behind it.
    private var scheduledRenderInFlight = false
    private var pendingScheduledJob: RenderJob?
    /// How many scheduled requests were folded into a newer one (diagnostics and the tests).
    public private(set) var scheduledRenderCoalesced = 0
    /// The rung the last frame that reached the canvas was rendered from. Set when the frame is
    /// *handed over*, before the layer is asked for a drawable: a headless test can still say which
    /// buffer the canvas was given, which is what the acceptance numbers are about.
    public private(set) var lastPresentedScale: Float?

    public init(session: CatalogSession) {
        self.session = session
        self.maskCanvas = MaskCanvasController(session: session)
        self.cropTool = CropToolController(session: session)
        super.init(nibName: nil, bundle: nil)

        // P5a: the 原图 / 对比 state machine has no frame path of its own. Every change comes back
        // here, where the generation moves and one (coalesced) frame is asked for.
        compare.onChange = { [weak self] in self?.frameModeDidChange() }

        // 184: the heal source search reads the decoded, upright buffer. Installing the closure once
        // (not per frame) keeps this out of the frame path; the box's `image` is read when the user
        // clicks (333: a snapshot, not a bare field — the render queue writes it).
        session.healFrameProvider = { [weak self] in self?.frameState.image?.oriented() }
        // 607 — the preset is in view points; the conversion to short-edge units needs the photo's
        // short edge **in points**, which only the live `LoupeFraming` knows. One closure, read at
        // placement/ring time (not per frame).
        session.healPhotoShortEdgePoints = { [weak self] in self?.healPhotoShortEdgePoints }

        // 045 × 039: the histogram's whole-picture source **is** the backdrop cache — same render,
        // two purposes. `nil` when no backdrop for the current document exists, and always digest
        // gated: measuring a frame rendered from another edit is worse than not updating at all.
        fullPictureSource = { [box = fullPictureBox] edit in
            guard let frame = box.current(), frame.digest == Histogram.editDigest(edit) else { return nil }
            return (frame.texture, frame.content, frame.digest, frame.ceiling, frame.histogram)
        }
    }

    public required init?(coder: NSCoder) { fatalError("no nibs in this app") }

    deinit {
        for token in screenTokens { NotificationCenter.default.removeObserver(token) }
        // A monitor is a block the event loop holds; without this the loupe would be kept alive by it.
        if let monitor = cropReturnMonitor { NSEvent.removeMonitor(monitor) }
        // §387 §5.4: closing the window (or switching libraries) must not leave a 0.5 s timer ticking
        // against a dead controller, nor a bridge re-arming an observation on a released session.
        denoiseTicker?.invalidate()
        denoiseTicker = nil
        // 392 — same rule for the merge card's ticker.
        hdrMergeTicker?.invalidate()
        hdrMergeTicker = nil
        bridge.cancel()
    }

    // MARK: lifecycle

    public override func loadView() {
        container.wantsLayer = true
        // 054: the view behind the canvas is the same matte the pass paints, so a resize that exposes
        // it for a frame shows grey, not a black edge. 315: it follows `CanvasBackdrop.current` and is
        // re-read on `.canvasBackdropDidChange` (`observeCanvasBackdrop`).
        container.layer?.backgroundColor = NSColor.canvasMatte.cgColor
        // 2026-11-27 — stand-in 被拿掉（真帧上屏 / 换图 / 换照片）时，那段 180 ms 的 own-bridge 立刻作废。
        canvasView.onFirstFramePlaceholderHidden = { [weak self] in
            guard let self else { return }
            self.stopStandInBridge()
            // 2026-11-28 — 真帧上屏（或换照片/离开放大器）：撤下「低清预览」这一行。
            self.statusChip.showsLowResPreview = false
            self.layoutStatusChip()
        }
        canvasView.frame = container.bounds
        canvasView.autoresizingMask = [.width, .height]
        canvasView.controller = self
        canvasView.maskPainter = maskCanvas
        container.addSubview(canvasView)
        // Over the canvas, under the readout: the clipping wash, the shape-drag rubber band, and the
        // selected mask's control points. All three are `hitTest → nil`, so every click still belongs
        // to the canvas.
        //
        // 387 — the 「降噪中」 card rides the same stack, **before** the crop overlay so the crop frame
        // is still the topmost chrome.
        for overlay in [highlightOverlay as NSView, draftOverlay as NSView,
                        maskHandlesOverlay as NSView, denoiseHUD as NSView,
                        hdrHUD as NSView, cropOverlay as NSView] {
            overlay.frame = container.bounds
            overlay.autoresizingMask = [.width, .height]
            container.addSubview(overlay)
        }
        // 169 §0: visibility is owned by `armCropFrame` (called at the end of this method), so this
        // file does not write the crop chrome's `isHidden` a second way.
        // The mask chrome belongs to the inspector's 蒙版 workspace, so it starts away — and
        // `setMasksWorkspaceActive` is what puts it up (2026-10-27: 「退出蒙版菜单栏后应该隐藏」).
        draftOverlay.isHidden = true
        maskHandlesOverlay.isHidden = true
        // The tool strip. Above the overlays (it takes clicks), below the zoom pill (which stays the
        // topmost chrome), and hidden until 裁切 mode is on — `refreshCropTool` (the arm entry) sets
        // both visibilities.
        container.addSubview(cropBar)
        // 082: the bar is **three read-only numbers** now — no apply/cancel, no slider, no flips. The
        // controls (and the draft's own write paths) live in the 裁切 card, so there is nothing for
        // the canvas to wire back beyond the controller it reads.
        cropBar.controller = cropTool
        // 082: the card is the control surface now, so a draft edit it makes has to reach the canvas —
        // the overlay's frame and the bar's three readouts are redrawn on the same tick, and one render
        // is asked for (a straighten moves the picture).
        cropTool.onDraftChange = { [weak self] in
            guard let self else { return }
            // 547 — every door into 变换 (the workspace, the menu, a direct `cropTool.begin`) publishes
            // the open draft here, so this is where the decode view can never stay on beside it.
            if self.cropTool.isActive, self.compare.showOriginal {
                _ = self.compare.setShowOriginal(false)
            }
            // 088: a draft change moves the **frame**, not the picture. Rendering follows the
            // document (a released 转动 writes it), so this must not request a frame per tick.
            self.refreshCropTool()
        }
        // 328 — the 画线拉直 stroke goes to the overlay **on its own path**: the frame's layout pass
        // (`refreshCropTool` → `clampToView`) must not run while a line is being drawn, or a stroke
        // could move the very frame §2 says it may not touch.
        cropTool.onStraightenStrokeChange = { [weak self] in
            self?.syncStraightenStroke()
        }
        // 337 — 引导线 travels the same way (the fit must never run through a layout pass), and its
        // own overlay half carries the accepted lines, the live stroke and the red rejection.
        cropTool.onGuideLineChange = { [weak self] in
            self?.syncGuideLines()
        }
        container.addSubview(statusChip)
        // Topmost chrome on the canvas, and the only piece of it that takes clicks (inside its own
        // pill — outside, `hitTest` is nil so a pan starting next to it still belongs to the canvas).
        container.addSubview(zoomSlider)
        zoomSlider.onZoom = { [weak self] stop in self?.zoomFromSlider(to: stop) }
        zoomSlider.onFit = { [weak self] in self?.zoomToFit() }
        // The wheel and the pinch stay the canvas' gestures even over the pill.
        zoomSlider.wheelTarget = canvasView
        // 463 — above the canvas and the crop chrome: a missing file is the one thing the user must
        // act on, so its two verbs cannot be covered by a tool strip. Starts hidden; only
        // `refreshMissingBanner` shows it.
        missingBanner.isHidden = true
        missingBanner.onFind = { [weak self] in
            guard let self, let session, let id = session.anchorID else { return }
            MissingFilesActions.findLost([id], session: session, window: self.view.window)
        }
        missingBanner.onRemove = { [weak self] in
            guard let self, let session, let id = session.anchorID else { return }
            MissingFilesActions.removeAndDelete([id], session: session, window: self.view.window)
        }
        container.addSubview(missingBanner)
        layoutZoomSlider()
        view = container
        highlightOverlay.isArmed = session?.highlightWarning ?? false
        // 169 §0 — the arm entry initialises the crop chrome (hidden while the tool is off).
        armCropFrame(.mounted)
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        presenter = try? CanvasPresenter()
        if let p = presenter {
            CanvasPresenter.configure(canvasView.metalLayer, storage: p.storage, wantsEDR: false)
        }
        observeModel()
        observeScreenChanges()
        observeCanvasBackdrop()
        observeHighlightCeiling()
        refreshDisplay()
        syncZoomSlider()
        refreshMissingBanner()
    }

    public override func viewDidAppear() {
        super.viewDidAppear()
        refreshDisplay()
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        layoutStatusChip()
        layoutZoomSlider()
        layoutMissingBanner()
        // The control points live in view points, so a resize moves them: rebuild rather than let the
        // overlay keep the old canvas' coordinates.
        refreshMaskHandles()
        // Same for the crop frame: a resize is a new projection, and both the frame and the tool strip
        // are laid out in view points.
        refreshCropTool()
        // 247 — the ring's points-per-radius follows the new projection too.
        refreshHealRing()
        // 387 — a resize is a new canvas: the box' 8 pt clamp is measured against `container.bounds`,
        // so the card has to be re-laid out (and re-centred on the photo) with the new one.
        refreshDenoiseHUD()
        // 392 — same reason for the other card: its clamp host is `container.bounds`.
        refreshHDRMergeHUD()
        // 258 — the stand-in occupies the same `content` rect as the real frame, so a resize while it
        // is up has to re-place it too. No-op when nothing is standing in.
        refreshFirstFramePlaceholderGeometry()
        // A resize is a new canvas: every pixel is re-rendered into it, and a bridge measured against
        // the old one would scale the picture about the wrong centre. Tear the transition down rather
        // than leave the transform in a mid-flight state nobody will ever finish.
        let size = viewportPixels
        if size != lastLaidOutViewport {
            let canvasChanged = lastLaidOutViewport != nil && zoomBridgeCanvas != nil
                && zoomBridgeCanvas != size
            lastLaidOutViewport = size
            // 067: the teardown re-presents the frame that is on the canvas **with the geometry it was
            // drawn with** (`rePresentFrozen`), not with a fresh `.whole` window — the latter maps the
            // old frame across a new canvas, which is the stretch this task exists to remove.
            if canvasChanged { cancelZoomBridge(rePresent: false) }
        }
        // 068: **one** rule for every gesture that moves the canvas — a window edge, the inspector's
        // divider, the browser's divider — because the canvas sees one thing from all of them: bounds
        // changing many times, faster than a frame can be presented.
        //
        // Inside the gesture a layout pass draws the frame already on the canvas at its own geometry
        // and asks for no render, and the **draw is coalesced to one per runloop tick**. The draw is
        // what costs, not the quad: `present` takes a drawable with `displaySyncEnabled`, i.e.
        // `nextDrawable()` on the main thread waits for the next vsync. A drag that is laid out twice
        // per display frame therefore made one of the two presents wait for a vsync it had already
        // missed — the window server showed the layer at the last size it had, then the late present
        // moved it, twice per frame. That alternation is the 「果冻」.
        if isCanvasGeometryFrozen {
            liveResizeLayouts += 1
            scheduleFrozenPresent()
            return
        }
        // The hand let go: the last size never got a frame of its own, so exactly one render is asked
        // for, at the canvas that is on screen now. `releaseFrozenCanvasIfNeeded` is the same funnel
        // the gesture's own end uses, so the two callers cost one request between them.
        if releaseFrozenCanvasIfNeeded() { return }
        requestResizeRender()
    }

    private func observeModel() {
        lastHandledRevision = session?.editRevision ?? 0
        lastHandledAnchorID = session?.anchorID
        // 428 — the disk cache belongs to the open library. Resolved before the first frame, so the
        // very first measurement of a session already has somewhere to land.
        refreshHistogramStore()
        bridge.observe({ [weak self] in
            guard let self else { return }
            _ = self.session?.libraryURL
            _ = self.session?.anchorID
            _ = self.session?.mode
            _ = self.session?.editRevision
        }, { [weak self] in
            guard let self else { return }
            // 434 — another library is another cache table.
            let library = self.session?.libraryURL
            if library != self.canvasCacheLibraryURL {
                self.canvasCacheLibraryURL = library
                self.canvasFrameCache.cleanup()
                self.lastCanvasCachePresentedKey = nil
                self.canvasCacheSeenDigest.removeAll()
            }
            // 428: 打开另一个库 is another cache directory.
            self.refreshHistogramStore()
            // 065: the photo on screen first, because everything below assumes the work in flight
            // belongs to it. In the app this is the **only** place a switch is noticed: `frameSource`
            // is nil there, and `cancelPendingFrames` used to run on leaving the loupe only — so a
            // switch from photo A to photo B kept A's backdrop, A's histogram snapshot and A's zoom
            // bridge, which is `「背景用的低清渲染图还是上一张的」`.
            self.notePhotoIdentity(self.backdropPhotoKey)
            // 463 — the switch is also when the banner can appear/disappear. The stat itself ran in
            // `CatalogSession.loadEditForAnchor`; this only reflects the resulting flag.
            self.refreshMissingBanner()
            // One observer, two jobs: a document change re-renders the current decode (cheap,
            // ~ms); a photo change needs a new decode (expensive, the 0.5 → 1.0 ladder).
            let revision = self.session?.editRevision ?? 0
            // 169: a photo switch in 裁切 keeps the frame (and re-arms it for the new picture); a
            // switch outside the workspace drops it. The decision is one function.
            self.handleCropPhotoChange()
            if revision != self.lastHandledRevision {
                self.lastHandledRevision = revision
                // 448 ④ — the document moved while a click was waiting: the full rung it was waiting
                // for no longer describes this edit, so the queue is dropped instead of measuring the
                // wrong document. (The action itself clears `pendingAuto` before it writes, so its own
                // commit never gets here with a pending click.)
                self.clearPendingAuto()
                self.requestEditRender()
                // 344 — **any** document write, from any door (裁切应用, 透视/拉直, ⌘Z, 粘贴, a preset,
                // a history jump), moves what the whole picture is of. One call, coalesced by the
                // 0.25 s window, so a drag costs nothing and a commit costs one render.
                self.noteLowResFullFrameStale()
                // 591 — the same doors need the new document's **1920 stand-in** on the canvas, not
                // only a new whole-picture render (which is a development away). The observer window
                // is shared with the workspace's own warm, and the provider joins the two requests,
                // so a slider drag still costs one settled ask.
                self.scheduleStandInInstallAfterEdit()
            } else {
                // Leaving the loupe (or switching photo) is a cancellation: a development already
                // running belongs to a picture nobody is looking at, and finishing the next one would
                // steal ImageIO from the one they are. `scheduleRender` no-ops outside the loupe, so
                // this is the only thing that has to run there.
                if self.session?.mode != .loupe { self.cancelPendingFrames() }
                self.scheduleRender()
            }
        })
        // 165: a command outside the edit path (⌘V, ⌘Z, ⇧⌘Z, a history-row jump) wrote a document.
        // The frame path's own invalidation only marks a backdrop stale (039), so the command signal
        // is what asks for the replacement immediately — for the photo on screen only.
        bridge.observe({ [weak self] in
            _ = self?.session?.backdropInvalidationRevision
        }, { [weak self] in
            guard let self, let session = self.session else { return }
            self.noteBackdropInvalidation(for: session.backdropInvalidationAssetIDs)
        })
        // The clipping warning is a display preference, not an edit: it has its own signal, so
        // arming it never looks like a document change to the renderer (`editRevision` stays put).
        bridge.observe({ [weak self] in
            _ = self?.session?.highlightWarningRevision
        }, { [weak self] in
            self?.applyHighlightWarning()
        })
        // 247 — the ring is view state plus the selected spot's radius. It has its own signal so a
        // radius tick never reaches the render path; the picture only re-renders when the spot's own
        // document change bumps `editRevision`, exactly as it did before the ring existed.
        // 609 — `lastHealSizePoints` is the next-click size; it is read so a placement/row-slider
        // write refreshes the ring too.
        bridge.observe({ [weak self] in
            _ = self?.session?.healTool
            _ = self?.session?.selectedHealSpotID
            _ = self?.session?.healRadius
            _ = self?.session?.healRadiusPoints
            _ = self?.session?.lastHealSizePoints
            _ = self?.session?.editRevision
        }, { [weak self] in
            self?.refreshHealRing()
        })
        // 387 — the 「降噪中」 card. Three reads, and every one of them is load-bearing:
        //   · `isDenoiseRunning` — a run started or ended (success and failure both end it);
        //   · `denoiseAssetID`   — **which** photo the run belongs to;
        //   · `anchorID`         — the photo the single-photo view is showing, so switching photos
        //                          must take the card down even while the run keeps going (⑦).
        // `refreshDenoiseHUD` does the rest, including starting and invalidating the 0.5 s ticker.
        bridge.observe({ [weak self] in
            guard let self else { return }
            _ = self.session?.isDenoiseRunning
            _ = self.session?.denoiseAssetID
            _ = self.session?.denoiseQueuedAssetIDs
            _ = self.session?.denoiseBatchIsActive
            _ = self.session?.anchorID
        }, { [weak self] in
            self?.refreshDenoiseHUD()
        })
        // 392 — the 「HDR 合成」 card. Two reads, both load-bearing and different from 387's:
        //   · `hdrMergingParticipantIDs` — is a merge in flight, and **which** photos are in it;
        //   · `anchorID`                 — the photo the single-photo view is showing, because the user's
        //                                  rule is 「参与合成的那几张都显示」 ⇒ switch to another
        //                                  participant and the card stays, switch out of the batch and
        //                                  it goes away.
        // It is a **membership** test (`participants.contains(anchorID)`), never `anchorID == 某一个`.
        bridge.observe({ [weak self] in
            guard let self else { return }
            _ = self.session?.hdrMergingParticipantIDs
            _ = self.session?.anchorID
        }, { [weak self] in
            self?.refreshHDRMergeHUD()
        })
        // 463 — one missing flag moved (the per-switch stat or the decode fallback). Only the banner
        // moves here; the frame itself will be requested by the ordinary photo-switch path.
        bridge.observe({ [weak self] in
            _ = self?.session?.availabilityRevision
        }, { [weak self] in
            self?.refreshMissingBanner()
        })
    }

    /// The warning was switched on the session. Nothing in the document moved; the canvas just needs
    /// a frame to read the grid from (the previous texture is already back in the graph's pool).
    private func applyHighlightWarning() {
        let armed = session?.highlightWarning ?? false
        highlightOverlay.isArmed = armed
        if !armed {
            lastClipped = nil
            highlightOverlay.grid = nil
        }
        // One frame, no document change: the same `editRevision`, the same pixels, one readback.
        if armed, autoRenderEnabled { requestViewportRender() }
    }

    public var showsHighlightWarning: Bool { session?.highlightWarning ?? false }

    // MARK: display / EDR (screen by screen, with degradation)

    private var screenTokens: [NSObjectProtocol] = []

    /// Two signals: the window moved to another screen, and the screen set itself changed
    /// (brightness, HDR mode, a display plugged in). Both can move the EDR budget, so both re-read.
    private func observeScreenChanges() {
        let center = NotificationCenter.default
        screenTokens.append(center.addObserver(forName: NSWindow.didChangeScreenNotification,
                                              object: nil, queue: .main) { [weak self] note in
            guard let self, let window = self.view.window else { return }
            guard (note.object as? NSWindow) === window else { return }
            self.refreshDisplay()
        })
        screenTokens.append(center.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                              object: nil, queue: .main) { [weak self] _ in
            self?.refreshDisplay()
        })
        // 068: the window's own two edges of a live resize, observed rather than only overridden. The
        // `NSView` pair (`viewWillStartLiveResize`) is sent down the hierarchy, but the canvas is three
        // levels below the content view and the freeze must not depend on that delivery: the release is
        // what puts a correct frame on the final size, and a missed `viewDidEndLiveResize` would leave
        // the picture frozen at its pre-drag geometry. `beginCanvasGeometryGesture` is idempotent per
        // source, so a double delivery costs nothing.
        screenTokens.append(center.addObserver(forName: NSWindow.willStartLiveResizeNotification,
                                              object: nil, queue: .main) { [weak self] note in
            guard let self, let window = self.view.window else { return }
            guard (note.object as? NSWindow) === window else { return }
            self.beginLiveResize()
        })
        screenTokens.append(center.addObserver(forName: NSWindow.didEndLiveResizeNotification,
                                              object: nil, queue: .main) { [weak self] note in
            guard let self, let window = self.view.window else { return }
            guard (note.object as? NSWindow) === window else { return }
            self.endLiveResize()
        })
    }

    /// 315 — the canvas colour is a preference now. Two things in this controller **store** it: the
    /// container layer behind the canvas (what a resize exposes for a frame). The canvas' own layers
    /// observe the notification themselves (`LoupeCanvasView.applyCanvasBackdrop`), and the pass's
    /// clear colour is recomputed per present — but the frame already on the screen was cleared with
    /// the old stop, so it is re-presented: same texture, same geometry, only the clear colour differs,
    /// and the photograph's pixels are untouched (`rePresentFrozen` draws the frozen frame again).
    private func observeCanvasBackdrop() {
        screenTokens.append(NotificationCenter.default.addObserver(
            forName: .canvasBackdropDidChange, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.container.layer?.backgroundColor = NSColor.canvasMatte.cgColor
                self.rePresentFrozen()
            })
    }

    /// 320 — **the picture's ceiling is a preference too.** Unlike the canvas colour this one is in
    /// the render (S2 clamps at it) and in the histogram's cache key, so the change means: drop the
    /// measured numbers, re-render the frame and re-arm the picture's measurement. `pointerExited` is
    /// not called — the pointer row's reading is recomputed with the next frame, and this is one
    /// document's setting, not a different picture.
    private func observeHighlightCeiling() {
        screenTokens.append(NotificationCenter.default.addObserver(
            forName: .highlightCeilingDidChange, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.histogramLock.lock()
                self.histogramCache.removeAll()
                self.histogramCacheOrder.removeAll()
                self.histogramFrameKey = nil
                self.pictureArmedKey = nil
                self.pictureLatestKey = nil
                self.histogramLock.unlock()
                self.histogramMeasuredKey = nil
                // 323 — the low-resolution whole picture is a **rendered** picture too, and its key
                // now carries the ceiling; retire the held one and let the next landed frame serve
                // its replacement (the same two steps 039's `noteBackdropKeyMoved` uses for an edit,
                // so a drag tick costs one mark and not one render per tick).
                self.noteBackdropKeyMoved()
                self.scheduleRender()
            })
    }

    /// Re-read the screen's EDR budget and apply it to the layer. A no-op when nothing moved, so a
    /// notification storm cannot turn into a render storm.
    public func refreshDisplay() {
        noteCanvasCachePrimariesIfChanged()
        let screen = view.window?.screen ?? NSScreen.main
        let layerAcceptsEDR = (presenter?.storage ?? .linear16) == .linear16
        let next = DisplayHeadroom.current(for: screen, layerAcceptsEDR: layerAcceptsEDR)
        if next == displayHeadroom { return }
        setDisplayHeadroom(next)
    }

    /// 458 — the presenter can fall back from 16-bit to 8-bit sRGB when the layer refuses a drawable.
    /// That is a primaries move even when the headroom number does not change, so the cache is
    /// released here as well.
    private func noteCanvasCachePrimariesIfChanged() {
        let current = currentCanvasPrimaries
        if let previous = canvasCachePrimaries, previous != current {
            canvasFrameCache.invalidateForDisplayChange()
            lastCanvasCachePresentedKey = nil
        }
        canvasCachePrimaries = current
    }

    /// 544 — **a headroom change no longer clears the window canvas cache.** The frame texture now
    /// carries only the picture (matrix + 503 ceiling), and the panel's bound is applied by the
    /// present pass from the live reading. Updating the reading and re-presenting the same entry is
    /// therefore enough: `lastCanvasCachePresentedKey = nil` lets the next `scheduleRender` hit that
    /// entry and draw it at the new headroom immediately.
    ///
    /// (`invalidateForDisplayChange()` is still the rule for a **primaries** move: the S4 matrix is
    /// baked into the texture and the old pixels would be the wrong colours.)
    public func setDisplayHeadroom(_ next: DisplayHeadroom) {
        guard next != displayHeadroom else { return }
        displayHeadroom = next
        lastCanvasCachePresentedKey = nil
        applyLayerEDR()
        updateStatusChip()
        if lastFrame != nil || autoRenderEnabled { scheduleRender() }
    }

    private func applyLayerEDR() {
        guard let presenter else { return }
        wantsExtendedDynamicRange = displayHeadroom.isHDR && presenter.storage == .linear16
        // The canvas contract in one call (§11.8 item 3): 16-bit float drawable +
        // `wantsExtendedDynamicRangeContent` + the extended-range colour space.
        CanvasPresenter.configure(canvasView.metalLayer,
                                  storage: presenter.storage,
                                  wantsEDR: wantsExtendedDynamicRange)
    }

    /// The headroom the *next* frame will be rendered with. `1` whenever EDR is unavailable.
    public var headroom: Double { displayHeadroom.headroom }

    /// The display, asked again — `HeadroomSource` for the histogram card's ceiling (2026-10-27).
    ///
    /// **One reader of the screen for the whole app.** `refreshDisplay()` re-reads
    /// `window.screen?.maximumExtendedDynamicRangeColorComponentValue` (the property that moves when the
    /// brightness slider moves) and applies it, including the layer's `layerAcceptsEDR` answer — which a
    /// bare `NSScreen` read cannot know. It is a no-op when nothing moved, so the card's poll costs a
    /// property read and a comparison on a settled window.
    ///
    /// A moved budget also means a **re-render at the new ceiling** (`setDisplayHeadroom` schedules
    /// one): the tick and the pixels must describe the same screen, and a frame measured at the old
    /// budget would leave 削顶 describing a display that no longer exists.
    public func readHeadroom() -> DisplayHeadroom {
        refreshDisplay()
        return displayHeadroom
    }

    /// Called after every frame that reached the layer — the histogram card's ceiling re-read, and
    /// nothing else (2026-10-27). One place, because `presentCanvas` is the only path to the layer.
    ///
    /// A brightness change moves the screen's EDR budget and posts no notification, so a presented
    /// frame is the cheapest chance to notice it; the card's own 0.5 s poll covers the frames that never
    /// come. `nil` (no card) costs one branch.
    public var onFramePresented: (() -> Void)?

    /// What the status strip shows: display class, headroom, and where the camera is — in percent,
    /// with the fit rung's real ratio (`适应 31%`), so the number moves with the window.
    public var statusText: String { statusText(projection: framing()) }

    /// 333 ④ — the same string for a projection the caller already has (`setViewState` runs this chain
    /// once per camera change; it used to build the projection again at every hop).
    private func statusText(projection: LoupeFraming?) -> String {
        "\(displayHeadroom.displayText) · \(zoomLabel(projection: projection))"
    }

    // MARK: camera state changes

    /// The camera for the current projection — the pure value the camera-changing commands ask for
    /// their target state, so `setViewState` stays the only place a change is applied.
    private func camera() -> LoupeCamera? { camera(projection: framing()) }

    /// 333 ④ — the same camera for a projection the caller **already has**.
    ///
    /// Every command that needs both (the wheel, the drag pan, the pinch, the menu stops, the status
    /// strip) computes `framing()` once and passes it in. Before this a single wheel event built the
    /// same projection four times — and each build retains the 480 MB decoded buffer while the render
    /// queue is replacing it, which is the amplifier behind the `.ips` chain.
    private func camera(projection: LoupeFraming?) -> LoupeCamera? {
        guard let projection else { return nil }
        return LoupeCamera(viewport: LoupeViewport(framing: projection, state: viewState),
                           backingScale: backingScale,
                           cropLimit: cropZoomLimit(projection: projection))
    }

    /// Z / space.
    public func toggleActualSize() {
        if viewState.isActualSize { zoomToFit() } else { zoomToActualSize() }
    }

    /// Fit → 100 % around **the pointer**. Already zoomed → back to exactly 100 %.
    ///
    /// Both directions anchor on the pointer where there is one: leaving `fit` magnifies about the
    /// pixel under the cursor, and coming back from 300 % keeps that pixel in view instead of
    /// re-centring the picture on the crop's middle. `zoomToFit` is the one command with no anchor to
    /// honour — the whole frame is the whole frame.
    public func zoomToActualSize() {
        zoomToActualSize(aroundView: cursorAnchor())
    }

    /// The anchored form, for callers that know the point (the double-click, the tests).
    public func zoomToActualSize(aroundView point: CGPoint?) {
        let projection = framing()
        guard let camera = camera(projection: projection) else { return }
        pinchZoom = nil
        // 082: 1:1 is a *stop* like any other — a crop session whose frame is smaller than the canvas
        // at 1:1 stops at the frame-inscribed level instead.
        let anchor = point ?? canvasCentrePoint()
        setViewState(camera.actualSize(aroundView: anchor),
                     anchor: .pointer(viewPoint: anchor, backingScale: backingScale),
                     projection: projection)
    }

    /// Back to the whole frame — **whole and centred**, which is the one camera change with no anchor
    /// to honour: at `fit` the entire picture is on screen and there is nowhere else for it to be. The
    /// last centre is kept, so Z‑Z returns to where the user was.
    public func zoomToFit() {
        pinchZoom = nil
        let projection = framing()
        guard let camera = camera(projection: projection) else {
            var next = viewState
            next.mode = .fit
            setViewState(next, projection: projection)
            return
        }
        setViewState(camera.fitted(), projection: projection)
    }

    // MARK: the zoom ladder (显示 ▸ 倍率)

    /// The nine numeric stops, in order — `LoupeViewState.zoomStops`, `0.125 … 4` with the thirds
    /// exact (`1.0/3.0`, `2.0/3.0`). `fit` is **not** one of them; it is a mode with its own entry
    /// point (`zoomFitEntryPoint`).
    public static let zoomStops: [Double] = LoupeViewState.zoomStops

    /// What the 倍率 menu can name: the same nine stops, at the same indices.
    ///
    /// The menu item's **tag is the index into this array**, not a percentage. That is the only
    /// identity that survives `1/3 → "33.3%" → 0.333` intact: a hundredths tag would round the third
    /// to 33 % and land the action on a stop the item never named. `EditorWindowController.zoomStopAction`
    /// reads `menuZoomStops[item.tag]`, so the value is exact and the label is only a label.
    public static let menuZoomStops: [Double] = LoupeViewState.zoomStops

    /// The ladder the menu and the readout print: nine numeric stops, ascending, no fit rung.
    public var zoomLevels: [LoupeZoomLevel] { LoupeViewState.levels }

    /// Where 适应窗口 is reachable from — **the single switch point** for `fit`.
    ///
    /// `fit` is not a rung: its ratio is a property of the window (0.31 on a 60 MP frame in a 2560-px
    /// viewport, 0.72 on a 24 MP one, above 1 on a small file), so it cannot sit in a table of fixed
    /// percentages, and the user has not said yet whether it wants its own menu row, a bare shortcut
    /// or a toolbar button. Everything that offers `fit` asks this one constant, so moving it is a
    /// one-line change here and no other code learns about the decision.
    ///
    /// TODO: fit 的位置待定，用户会指定（菜单单独一行 / 快捷键 / 工具栏）。在此之前它只是
    /// `zoomToFit()` 这个**独立动作**：不进档位表、不参与 ⌘=/⌘− 的档位循环、不参与捏合取档。
    public static let zoomFitEntryPoint: ZoomFitEntryPoint = .menuItem

    public enum ZoomFitEntryPoint: Sendable {
        /// Its own row in 显示 (what ships now): 显示 ▸ 适应窗口, ⌘0.
        case menuItem
        /// A shortcut with no menu row.
        case shortcutOnly
        /// A toolbar button.
        case toolbar
    }

    /// Canvas pixels per source pixel the frame is being drawn at — `fit`'s own ratio included, so a
    /// readout can say "适应 31%" without a special case.
    public var effectiveZoom: Double { framing()?.zoom(of: viewState) ?? 1 }

    /// `"适应 31%"` / `"50%"` / `"33.3%"` — the number the status chip and the menu tick both use.
    ///
    /// The fit ratio is printed to whole percent (it moves with the window; a tenth of a percent of a
    /// 0.31 viewport is noise), while the stops use `percentLabel`'s one-decimal rule for the thirds.
    public var zoomLabel: String { zoomLabel(projection: framing()) }

    private func zoomLabel(projection: LoupeFraming?) -> String {
        camera(projection: projection)?.label ?? viewState.zoomLabel
    }

    /// The menu stop the camera is exactly on, or nil (fit) — what the View menu ticks.
    ///
    /// `1e-9`, not a fudge factor: the camera is only ever parked on a table value, so "on a stop" is
    /// an equality question about the table's own doubles.
    public var currentZoomStop: Double? { currentZoomStop(projection: framing()) }

    private func currentZoomStop(projection: LoupeFraming?) -> Double? {
        camera(projection: projection)?.currentStop
    }

    /// A menu stop (1 / 2 / 3 / 4): same **anchor**, new scale, one re-render.
    ///
    /// The anchor is the pointer (`cursorAnchor()`), not the middle of the picture. A zoom is a
    /// question about *this* pixel: moving it out from under the cursor is what makes a stop change
    /// feel like a different photograph rather than a bigger one. When the pointer is not over the
    /// canvas (a menu command, a shortcut pressed while it sits on the inspector) the picture's own
    /// centre is the anchor, which is the behaviour this command had.
    ///
    /// The maths is `LoupeFraming.zooming` — the same one the pinch uses, exact because the centre
    /// enters the mapping with slope 1 — so the anchored pixel does not move at all, not "by less than
    /// a pixel": the two projections are one similarity and the anchor is its fixed point. The picture
    /// is allowed to leave the frame for exactly this reason (the canvas shows background outside it,
    /// `s0_geometry`), so the only case that can still push the pixel is the excursion limit in
    /// `LoupeFraming.minimumPictureCoverage`, where the window would stop being half photograph.
    public func zoom(to stop: Double) {
        zoom(to: stop, aroundView: cursorAnchor())
    }

    /// The anchored form, for callers that know the point (the tests).
    ///
    /// The target is snapped **to a rung** (`LoupeViewState.snappedLevel`): the camera must never come
    /// to rest between stops, so a value that is not in the table is floored onto the one below it
    /// before anything is set. For a caller that names a table value this is the identity.
    public func zoom(to stop: Double, aroundView point: CGPoint?) {
        let projection = framing()
        guard let camera = camera(projection: projection) else { return }
        pinchZoom = nil
        // 082: a crop session's ceiling is 「框恰好内接于画布」 — clamped **before** the anchor maths,
        // so the pixel under the cursor is kept for the zoom that actually lands.
        let anchor = point ?? canvasCentrePoint()
        setViewState(camera.zoomed(to: stop, aroundView: anchor),
                     anchor: .pointer(viewPoint: anchor, backingScale: backingScale),
                     projection: projection)
    }

    /// ⌘+ / ⌘=: the next stop up, or 4:1 from anything between. From `fit` it lands on 100 % — the
    /// same destination as Z, because "zoom in from the whole frame" means full size first.
    public func zoomIn() {
        guard let camera = camera() else { return }
        switch camera.stepped(inward: true) {
        case .actualSize: zoomToActualSize()
        case .stop(let stop): zoom(to: stop)
        case .fit: zoomToFit()
        case .none: break
        }
    }

    /// ⌘−: the next stop down — 100 % → 66.7 % → 50 % → 33.3 % → 25 % → 12.5 %. Below the lowest
    /// **numeric** stop the whole frame is the next step out; `fit` is outside the ladder and is reached
    /// here rather than by a snap, so one more ⌘− from 12.5 % always gives the same picture.
    public func zoomOut() {
        guard let camera = camera() else { return }
        switch camera.stepped(inward: false) {
        case .stop(let stop): zoom(to: stop)
        case .fit: zoomToFit()
        case .actualSize, .none: break
        }
    }

    /// Double-click: into 1:1 **at the clicked pixel**, or back to fit. (Both halves of the brief:
    /// a double-click is the "show me this at full size" gesture, and its inverse when already there.)
    ///
    /// The clicked pixel is the anchor, not the destination: it stays under the pointer, and the
    /// picture grows around it. Putting it in the middle of the viewport is the thing this used to do
    /// and exactly what the user reported as "光标位置动了".
    public func handleDoubleClick(at point: CGPoint) {
        guard framing() != nil else { return }
        pinchZoom = nil
        if viewState.isActualSize {
            zoomToFit()
            return
        }
        zoomToActualSize(aroundView: point)
    }

    /// Drag pan. `delta` is the delta the event reported, in **window** points — the space
    /// `NSEvent.locationInWindow` is in, y up. The picture follows the hand: the pixel grabbed at
    /// `mouseDown` stays under the cursor, so the camera moves the other way. The y term is the one
    /// place the two conventions meet — window coordinates are y **up**, the projection is y **down**
    /// (`LoupeCanvasView.isFlipped`) — so it is negated on the way in; without that a drag downwards
    /// moved the picture upwards, which is the bug the user reported.
    public func panImage(byPoints delta: CGSize) {
        let projection = framing()
        guard let camera = camera(projection: projection), viewState.isActualSize else { return }
        let next = camera.panned(byWindowPoints: delta)
        guard next != viewState else { return }
        setViewState(next, projection: projection)
    }

    /// Wheel / two-finger scroll. A wheel notch reports ~1 point; a trackpad reports pixels, so the
    /// two are scaled differently instead of one of them feeling like glue.
    ///
    /// `inverted` is `NSEvent.isDirectionInvertedFromDevice`, and it is **not** a hint — it is the
    /// whole rule. With 「自然滚动」 on (the macOS default) the system has already inverted
    /// `scrollingDelta*` so that they describe the movement of the **content**
    /// (`NSEvent.isDirectionInvertedFromDevice`: "the values are automatically inverted according to
    /// the user's preferences … such that it feels like they are moving the content"), so the picture
    /// moves by `+delta`. With it off the deltas are the **device's** own direction, and the picture
    /// moves by `−delta`. Reading `scrollingDeltaY` and negating it — what this did — makes the two
    /// settings behave differently; normalising on the flag is what makes the result depend only on
    /// which way the fingers went.
    public func scrollPan(deltaX: CGFloat, deltaY: CGFloat, precise: Bool, inverted: Bool) {
        // 333 ④ — the whole event on **one** projection: the camera, the clamped state, the status
        // strip, the zoom pill and the bridge all reuse this one value (was 4–5 builds per event).
        let projection = framing()
        guard let camera = camera(projection: projection), viewState.isActualSize else { return }
        let next = camera.scrolled(deltaX: deltaX, deltaY: deltaY, precise: precise, inverted: inverted)
        guard next != viewState else { return }
        setViewState(next, projection: projection)
    }

    /// Trackpad pinch: a **continuous accumulator feeding a discrete ladder**.
    ///
    /// A pinch event is 1–5 %; if the camera's own (already snapped) zoom were the base, every event
    /// would floor back to the rung the gesture started on and the pinch could never leave it. So the
    /// accumulator carries the continuous value, the camera stays on a rung, and the source pixel under
    /// the cursor stays where it is (`LoupeFraming.zooming`). Any command that names a rung outright
    /// (menu, ⌘=, ⌘−, Z, double-click) clears the accumulator: that is not a pinch continuing.
    public func magnify(by factor: CGFloat, at point: CGPoint) {
        let projection = framing()
        guard let camera = camera(projection: projection), factor.isFinite, factor > 0 else { return }
        // The floor of the ladder is 25 %, and 25 % is where a pinch out stops: `fit` is a different
        // mode, entered by its own action, so a gesture cannot slide the camera into it by accident.
        //
        // 082: a crop session's pinch stops at 「框恰好内接于画布」 (the accumulator keeps running, so a
        // pinch back in leaves on the next event).
        let (next, accumulated) = camera.pinched(by: factor, aroundView: point,
                                                 accumulated: pinchZoom)
        pinchZoom = accumulated
        setViewState(next, anchor: .pointer(viewPoint: point, backingScale: backingScale),
                     projection: projection)
    }

    func setViewState(_ requested: LoupeViewState, anchor: LoupeZoomAnchor = .center,
                              forceAnimation: Bool = false,
                              projection: LoupeFraming? = nil) {
        // 333 ④ — **one** projection for the whole change: the crop clamp, the status strip, the zoom
        // pill, the scale comparison and the bridge all read this value. It is computed here only when
        // the caller has none, so a wheel event cannot build the same projection four times.
        let projection = projection ?? framing()
        // 082 — **the** one gate: every camera change (wheel, pinch, pill, ⌘=/⌘−, double-click, drag
        // pan, two-finger scroll, the crop entry's own `zoomToFit`) is written on the two lines below,
        // so a crop session's 「裁切框 ⊆ 画布」 is decided here and nowhere else. Outside 裁切 mode, and
        // for `.fit`, this is the identity — which is what makes the clamp belong to the tool only.
        let next = clampedToCropCanvas(requested, projection: projection)
        guard next != viewState else { return }
        let previous = viewState
        viewState = next
        // 583 — the camera is a new intent of its own. `generation` is deliberately not moved here:
        // it belongs to document/photo/canvas intents (the crop overlay and the canvas cache read its
        // moves). This counter is what makes a frame rendered for the previous camera unable to land
        // on this one (`present` and `renderFrame` both compare it).
        cameraGeneration &+= 1
        // One camera, one place it is stored: a `FrameSource` names a file *and* the camera to render
        // it from, so a zoom that did not travel into it would leave `viewState` and the rendered
        // frames disagreeing (the trap for every "zoom, then look at the frame" test).
        if var source = frameSource {
            source.state = next
            frameSource = source
        }
        updateStatusChip(projection: projection)
        // ① — the **one** place a camera change reaches the crop overlay.
        //
        // `viewState` is written here and nowhere else (that is the invariant `updateStatusChip`
        // already relies on), so a zoom from the pill, ⌘= / ⌘−, a double-click, a touchpad scroll or
        // a pinch — and a pan from a two-finger scroll or a drag — all pass through this line. The
        // frame is a rect of the *projection*, so it has to be re-laid-out in the same turn the
        // projection changed: before this, `refreshCropTool()` only ran on draft changes and mode
        // changes, and the overlay kept drawing the fit-time rectangle after a zoom.
        //
        // ② (2026-10-27) — **unless a stop change is about to animate**. Then the picture is still the
        // old one for the next 180 ms, and the frame must travel with it instead of jumping to the
        // target on this line; the bridge's own tick lays it out (see `presentZoomBridgeFrame`), and
        // the call here only puts it on frame 0 of that same animation. The arm therefore runs first:
        // whether a bridge exists is what decides between "follow the animation" and "the cut is the
        // change".
        view.window?.invalidateCursorRects(for: canvasView)
        // **Every** stop change is bridged — fit ↔ a numeric stop, and numeric stop ↔ numeric stop
        // (`12.5 ↔ 25 ↔ 33.3 ↔ 50 ↔ 66.7 ↔ 100 ↔ 200 ↔ 300 ↔ 400`). The camera jumps here and the pixels
        // follow when they are rendered; between the two the canvas still holds the old picture, so
        // without the bridge the change is a cut at whatever ratio the two stops differ by.
        //
        // The user's constraint is not "never animate" but "**never come to rest between stops**":
        // `viewState.zoom` is already the target stop on this line (snapped by `zoom(to:)`,
        // `magnify(by:)` and the `⌘=`/`⌘−` walk), so the model is never 137 %, and the bridge only
        // ever interpolates the *presentation* of the old picture on its way to that stop.
        //
        // A pan is not a stop change — `zoom` is untouched — and it keeps its hard per-frame cut:
        // animating a drag would leave the picture behind the hand.
        var bridging = false
        if let framing = projection,
           forceAnimation || movesScale(from: previous, to: next, framing: framing) {
            bridging = armZoomBridge(from: previous, to: next, framing: framing, anchor: anchor)
            // 2026-11-27（用户口径）：「移动和缩放时也要用 1920px 画面做过渡」。
            // `armZoomBridge` 没有帧纹理就拒绝接管（只有 stand-in 时就是这样），于是档位切换会变成
            // 一次硬跳。这里让 **stand-in 自己**走同一段 180 ms，逐帧重铺矩形。
            if !bridging, !reducesMotion, canvasView.isShowingFirstFramePlaceholder {
                bridging = startStandInBridge(from: previous, to: next)
            }
        }
        // 没有过渡时 stand-in 立刻铺到目标镜头（平移与所有非档位变化都走这条）。
        if !bridging { repositionFirstFramePlaceholder(state: next) }
        if syncsCropOverlayOnCameraChange {
            // A bridge owns the next 180 ms: the frame is drawn at its frame 0 here, which is the
            // picture that is on screen right now. With no bridge the target geometry *is* the picture.
            syncCropOverlay(progress: bridging ? 0 : nil)
        }
        // ③ (2026-10-27) — the mask chrome rides the **same** camera callback. A pan moves the picture
        // on this line (no animation), so the grips and the rubber band are re-projected on this line;
        // a stop change puts them on frame 0 of the bridge, and the bridge's own tick carries them the
        // rest of the way (`presentZoomBridgeFrame`). No second timeline, for the same reason there is
        // no second camera.
        if syncsMaskOverlaysOnCameraChange {
            syncMaskOverlays(progress: bridging ? 0 : nil)
        }
        // 387 — the card is centred on the **photo**, so a pan or a zoom moves it. Cheap when no run is
        // going (it reads two session flags and returns before touching the projection).
        refreshDenoiseHUD()
        // 392 — the same refresh hook for the other card. Its centre is the canvas', so a pan cannot move
        // it; it is here for the one thing that *does* change — the clamp host after a canvas resize.
        refreshHDRMergeHUD()
        requestViewportRender()
    }

    /// Did this change move the picture's *scale*? A pan moves it too, and must not animate.
    private func movesScale(from old: LoupeViewState, to new: LoupeViewState,
                            framing: LoupeFraming) -> Bool {
        let o = framing.zoom(of: old), n = framing.zoom(of: new)
        guard o > 0, n > 0, o.isFinite, n.isFinite else { return false }
        return abs(n / o - 1) > 1e-6
    }

    // MARK: the stop-change bridge

    /// The bridge composited over the canvas right now, if any (`nil` = the canvas is the frame).
    public internal(set) var zoomBridge: LoupeZoomBridge?
    /// Stop changes that armed a bridge — one per change with a picture on screen.
    public private(set) var zoomBridgeArmedCount = 0
    /// Frames that arrived while a bridge was moving. They are **held**, not presented (see
    /// `present(frame:renderMilliseconds:state:)`), and handed over when the geometry arrives.
    public private(set) var zoomBridgeCoveredPresents = 0
    /// Bridges that replaced a running one — a held ⌘= or ⌘−. Each of those starts from the
    /// presentation's current transform, which is what stops the picture jumping back.
    public private(set) var zoomBridgeRetargets = 0
    /// Bridges that reached their target geometry (and presented whatever frame was waiting).
    public internal(set) var zoomBridgeCompletedCount = 0
    /// Held frames thrown away because the camera moved on before they could be shown.
    public internal(set) var zoomBridgePendingDrops = 0
    /// 583 — stop changes that refused to animate because the frame on the canvas belonged to another
    /// document (typically the pre-显示蒙版 picture). The new document's frame is the change.
    public private(set) var zoomBridgeStaleDocumentRefusals = 0
    /// 583 — may a frame of the current camera cut a running bridge short?
    ///
    /// Only a **continuous** gesture gets this: a bridge that replaced a running one (each magnify
    /// event retargets it) is one of a rapid series, and holding every new frame until the 180 ms
    /// timer would leave the whole gesture on one texture. A discrete stop change keeps its old
    /// behaviour — the target's frame is held and handed over by `finishZoomBridge`, so the slide is
    /// still 180 ms and ends at `.whole` (370 ③).
    var zoomBridgeAllowsFreshPresentation = false

    /// One presented frame of a stop change: the progress it was drawn at, the sampling window it
    /// was drawn with, and the drawable it went into (025 — the evidence lives here).
    public struct ZoomBridgeFrame: Equatable, Sendable {
        /// The bridge that drew it (`zoomBridgeArmedCount` when it was armed). A retarget keeps the
        /// log growing, so this is what tells one bridge's frames from the next one's.
        public let serial: Int
        public let progress: Double
        public let window: PresentWindow
        public let drawable: ImageSize
        public let canvas: ImageSize
        /// 065: **which texture** the bridge sampled — the frame the canvas was holding when it was
        /// armed. A bridge that outlives its photo keeps presenting that texture, so "no bridge frame
        /// after a switch samples the previous photo's texture" is a question only identity answers.
        public let source: ObjectIdentifier?

        public init(serial: Int, progress: Double, window: PresentWindow,
                    drawable: ImageSize, canvas: ImageSize,
                    source: ObjectIdentifier? = nil) {
            self.serial = serial
            self.progress = progress
            self.window = window
            self.drawable = drawable
            self.canvas = canvas
            self.source = source
        }
    }
    /// Every frame of every bridge, in the order it was presented — append-only, so a retarget adds
    /// to the record instead of erasing what the eye already saw. Capped, because it is a log.
    public private(set) var zoomBridgeFrames: [ZoomBridgeFrame] = []
    private static let zoomBridgeFrameLimit = 512

    /// The projection the pixels **on the canvas** were laid out with, and where those pixels sit on
    /// the whole picture (058). A bridge always starts from these pixels, whatever the camera has done
    /// since.
    var canvasContent: (mapping: LoupeMapping, content: ImageSize,
                                placement: FramePlacement)?
    /// A frame that arrived while the bridge was still moving: kept, and presented the moment the
    /// geometry is at the target. Not a dropped frame — the generation gate upstream has already
    /// decided it is the current one.
    var pendingFrame: (frame: FrameResult, canvas: OwnedCanvasTexture, milliseconds: Double,
                               state: LoupeViewState, storeKey: CanvasFrameCache.Key?,
                               attempt: CanvasCacheStoreAttempt?)?
    /// Which bridge the completion timer belongs to: a superseded one must present nothing.
    var zoomBridgeSerial = 0
    /// The canvas size the bridge was armed against; a resize invalidates it.
    var zoomBridgeCanvas: ImageSize?
    private var lastLaidOutViewport: ImageSize?

    // MARK: the texture the canvas is showing (025)
    //
    // The stop change no longer moves the layer: it re-presents **this** texture with a different
    // sampling window on every display frame. That needs the texture to stay out of the render pool
    // for as long as it is on the layer, so ownership moved here: the frame that lands becomes
    // `canvasTexture`, and the one it replaced is recycled when the new drawable is committed
    // (instead of the landing frame being recycled the moment it is presented).
    var canvasTexture: OwnedCanvasTexture?

    /// 444 / §20 P1 — 画布上此刻是什么。**只写不读**：没有任何绘制路径读它，
    /// 只有 `show` / `hold` 两处写入和两个 `*ForTesting` 访问器。先让状态「写得对」，
    /// 让状态机做决定是 P2。
    var presentation = CanvasPresentation()

    /// The present sequence: `(kind, decodeScale, fromCanvasCache)` for every frame that actually
    /// reached the layer. Capped at 512 so a long session cannot grow it without bound; the tests
    /// snapshot `count` per switch. (The geometry log above is `presentRecords`; this one is about
    /// the *rung* each present carried.)
    public struct FramePresentRecord: Equatable, Sendable {
        public let photo: String
        public let kind: String
        public let decodeScale: Float
        public let fromCanvasCache: Bool
        /// 583 — the frame's own camera and the camera that was on screen at the instant it reached
        /// the layer. They are equal for every frame except the explicitly-marked frozen/bridge ones;
        /// the acceptance reads the pair, not a reconstruction from later state.
        public let camera: LoupeViewState
        public let liveCamera: LoupeViewState
        /// The document the pixels carry, so "an unmasked frame during 显示蒙版" is a recorded fact.
        public let showMaskID: String?
        public let staleCameraAllowed: Bool
    }
    public private(set) var framePresentLog: [FramePresentRecord] = []

    /// 054: where the photograph sat inside `canvasTexture`, in canvas pixels, and the canvas it was
    /// normalised against. `cancelZoomBridge` re-presents that same texture with `window: .whole`; without
    /// this the matte it paints would cover the photograph, because a canvas-sized frame's letterbox is
    /// inside the texture and the rect is the only thing that says where the picture is.
    /// 192: `rect` is the **canvas'** rect (what a replay paints), `picture` is the photograph's —
    /// the two differ at θ ≠ 0, and 169's crop-workspace rescale measures the picture.
    var canvasPicture: (rect: ImageRect, picture: ImageRect, canvas: ImageSize)?

    /// 188 — the canvas geometry the last present was composed for. `invalidateCanvasGeometryIfMoved`
    /// compares the current document's answer against it and drops the frozen frame when it moves (a
    /// 拉直 that grows the canvas makes every frozen quad stale).
    ///
    /// **188b — the key is the *shape*, not the pixel count.** The canvas is
    /// `CropMath.canvasSize(crop, in: source, straighten, …)`, and `source` here is
    /// `cropSourceSize`, which since 231 is the **whole file's S1 source size**:
    /// `publishIngestedSource(_:decodeScale:)` divides the resident rung by the scale it was decoded
    /// at, so a 0.5 rung reports the same `1200 × 800` a full rung does. That division is
    /// load-bearing: without it the crop tool measured the 600 × 400 buffer while `framing()`
    /// described the 1200 × 800 file, and a `.full` frame on the 0.5 rung was drawn as the top-left
    /// 1/4 of the picture until the full rung landed (231's bug — see
    /// `docs/tasks/231-crop-enter-flash.md`). Because the published size no longer moves with a
    /// rung, comparing the *pixels* is safe for a rung change; it is only the first refresh after a
    /// present, when no size had been recorded yet, that used to drop a perfectly good frozen frame.
    /// Inside a live resize nothing re-renders by design, so nothing rebuilt it and the layer kept the
    /// old canvas while the overlay followed the new one — 「帧与画布不一致」 (169 ④).
    /// The angle and the keystone are the only inputs that change the canvas *shape* at a fixed crop
    /// (the tool's preview crop is always `.full`), and neither moves with a rung.
    var lastCanvasGeometry: CanvasGeometryKey?

    /// The geometry the crop canvas is a function of at a fixed crop: the angle the frame is drawn at
    /// and the keystone. `Equatable`, so the gate is an exact comparison rather than a tolerance on
    /// rounded pixels.
    struct CanvasGeometryKey: Equatable {
        var straightenDegrees: Double
        var perspective: PerspectiveMap?
    }

    /// `nil` when there is no document to answer for (nothing is stale then — there is nothing to
    /// compare against and no frame of ours to trust).
    func canvasGeometryKey() -> CanvasGeometryKey? {
        guard let edit = session?.edit, cropSourceSize.width > 1 else { return nil }
        let geometry = cropTool.previewEdit(from: edit).geometry
        return CanvasGeometryKey(straightenDegrees: geometry.straightenDegrees,
                                 perspective: geometry.perspective)
    }

    /// The bridge's display-cadence driver. A `Timer` on the main run loop in `.common` mode, at
    /// 120 Hz: the window is a *parameter of the present pass*, not a layer property, so nothing in
    /// Core Animation can interpolate it for us — and a present is a full-screen quad, i.e. the same
    /// cost as one blit.
    private var zoomBridgeTicker: Timer?
    /// When the running bridge started, `CACurrentMediaTime()`.
    private var zoomBridgeStart: CFTimeInterval = 0
    /// Presents in flight. Two, not one: a single slot would make the transition's frame rate collapse
    /// to the GPU's completion rate the moment anything else is busy, and one slot would also serialise
    /// the pipeline for no reason. More than two would starve `nextDrawable()` and block the main
    /// thread, which is worse than a dropped frame.
    private var zoomBridgePresentsInFlight = 0

    private static let zoomBridgeInterval: TimeInterval = 1.0 / 120

    /// System setting ▸ 辅助功能 ▸ 显示 ▸ 减弱动态效果. The geometry still has to be right, so the
    /// bridge still holds the arriving frame; it snaps to the target instead of sliding there.
    public var reducesMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

    /// Carry the picture already on screen from the projection of the camera that produced it to the
    /// projection of the new camera in 180 ms easeOut, and hand the canvas over to the real frame when
    /// it arrives.
    ///
    /// **The carry is a sampling window, not a layer transform** (025). A `CATransform3D` on the
    /// canvas's layer scales the layer itself: the drawable grows past the view's bounds and paints
    /// over the browser pane (bug 2), and when it shrinks it leaves the canvas uncovered, so the
    /// window behind shows through as black until the new frame lands (bug 3). The window keeps the
    /// drawable at the canvas size and moves only *which part of the texture it reads*, so neither can
    /// happen: a growing picture is cropped at the canvas edge by construction, and a shrinking one
    /// samples past the texture's edge, where `clamp_to_edge` extends the picture's own border pixels.
    ///
    /// Retargeting: a second ⌘= starts from the map the eye is currently looking at (read off the
    /// running bridge, not off a presentation tree), so nothing jumps back and nothing is added twice.
    ///
    /// Returns whether a bridge is **running** after the call — that is what tells `setViewState`
    /// whether the crop overlay must follow an animation or may cut straight to the target geometry.
    /// 583 — the document the canvas is supposed to render right now, from the same two inputs
    /// `makeJob` uses (a harness `frameSource`, or the session through the crop workspace's canvas
    /// edit). The bridge's animation source must be a frame of **this** document.
    private var currentCanvasDocumentEdit: EditModel? {
        if let source = frameSource { return source.edit }
        guard let session, session.mode == .loupe else { return nil }
        return cropTool.canvasEdit(from: session.edit)
    }

    @discardableResult
    private func armZoomBridge(from old: LoupeViewState, to new: LoupeViewState,
                               framing: LoupeFraming, anchor: LoupeZoomAnchor) -> Bool {
        guard lastFrame != nil, let onCanvas = canvasTexture else { return false }  // nothing to carry
        // 583 — the picture on the canvas is the animation's only source, so if its document is not
        // the one on screen (the typical case: 显示蒙版 was just enabled and its frame has not landed
        // yet) animating it would slide the **un-overlaid** picture through the new camera and hold
        // it there for 180 ms. There is nothing honest to carry: refuse the bridge, and let the new
        // document's frame arrive and cut straight to the new camera. The comparison is the pixel
        // digest on purpose — a crop/straighten change inside the same document must still animate,
        // and `editRevision` would also refuse a slider drag that changes a pixel the bridge can show.
        if let onScreen = lastFrame, let document = currentCanvasDocumentEdit,
           CanvasFrameCache.pixelEditDigest(onScreen.edit)
               != CanvasFrameCache.pixelEditDigest(document) {
            zoomBridgeStaleDocumentRefusals += 1
            return false
        }
        let canvas = viewportPixels
        let texture = ImageSize(width: onCanvas.texture.width, height: onCanvas.texture.height)
        let fromMapping = canvasContent?.mapping ?? framing.mapping(of: old)
        // 213: the render's `content` is the aspect-fit *box* (100 % of the viewport), which no
        // longer equals the 90 % picture at 适应. The bridge's `fromContent` must describe the
        // camera that is actually on screen, so take it from the projection, not the box.
        let fromContent = framing.contentPixels(of: old)
        let toMapping = framing.mapping(of: new)
        // Where the composite already is: identity for a bridge armed from rest, and the running
        // bridge's own map for one that replaces it (read off the bridge, which is the value that was
        // actually presented — the eye is looking at exactly this).
        let wasBridging = zoomBridge != nil
        let start: (scale: Double, x: Double, y: Double)
        if let running = zoomBridge {
            start = running.map(atProgress: zoomBridgeProgress())
        } else {
            start = (1, 0, 0)
        }
        let bridge = LoupeZoomBridge(
            fromContent: fromContent,
            toContent: framing.contentPixels(of: new),
            fromMapping: fromMapping,
            toMapping: toMapping,
            canvas: canvas,
            startScale: start.scale, startOffsetX: start.x, startOffsetY: start.y,
            layerAnchorPoint: canvasView.metalLayer.anchorPoint,
            layerIsFlipped: canvasView.metalLayer.isGeometryFlipped,
            anchor: anchor)
        guard bridge.isVisible else {
            // Nothing geometric moved (fit and 100 % coincide on a small file, or the window was
            // clamped to the same rect): the arriving frame *is* the whole change.
            zoomBridgeSerial += 1
            zoomBridge = nil
            zoomBridgeAllowsFreshPresentation = false
            stopZoomBridgeTicker()
            return false
        }
        if wasBridging { zoomBridgeRetargets += 1 }
        // 583 — see the flag: only a replacement bridge that arrives within a few display frames of
        // the previous one is a touchpad/pinch series and may be cut short by the current camera's
        // frame. ⌘= pressed 70 ms apart is a series of **stop changes** and keeps the 180 ms slide
        // and its retarget-from-the-running-map arithmetic (370's monotone run).
        let sincePreviousArm = CACurrentMediaTime() - zoomBridgeStart
        zoomBridgeAllowsFreshPresentation = wasBridging && sincePreviousArm < 0.024
        // A held frame for a camera we are no longer going to belongs nowhere: recycle it and let the
        // render that this stop change asks for take its place.
        if let pending = pendingFrame, pending.state != new {
            pending.canvas.recycle(on: queue)
            pendingFrame = nil
            zoomBridgePendingDrops += 1
            // 535 — this frame never reached the layer, so its write is genuinely lost (a newer
            // camera's render replaces it). Name that, so a skipped write is never silent.
            if let attempt = pending.attempt, attempt.reason == nil {
                recordCanvasCacheStoreSkip(.heldByZoomBridge, attempt)
            }
        }
        zoomBridge = bridge
        zoomBridgeArmedCount += 1
        let serial = zoomBridgeArmedCount
        zoomBridgeCanvas = canvas
        zoomBridgeSerial += 1
        zoomBridgeStart = CACurrentMediaTime()
        // Frame 0 is the picture as it is. For a bridge armed from rest that is the identity window
        // (the canvas was last presented with it); for a retarget it is the window the running bridge
        // had reached, because that is what the eye is looking at.
        recordZoomBridgeFrame(ZoomBridgeFrame(serial: serial, progress: 0,
                                              window: bridge.window(atProgress: 0, textureSize: texture),
                                              drawable: canvas, canvas: canvas,
                                              source: ObjectIdentifier(onCanvas.texture)))
        guard !reducesMotion, bridge.duration > 0 else {
            // Reduce Motion: no slide — one present at the stop's own geometry, then hand over.
            presentZoomBridgeFrame(progress: 1, bridge: bridge, texture: onCanvas.texture, serial: serial)
            finishZoomBridge()
            return true
        }
        startZoomBridgeTicker()
        let armSerial = zoomBridgeSerial
        DispatchQueue.main.asyncAfter(deadline: .now() + bridge.duration + 0.002) { [weak self] in
            guard let self, self.zoomBridgeSerial == armSerial else { return }
            self.finishZoomBridge()
        }
        return true
    }

    func recordZoomBridgeFrame(_ frame: ZoomBridgeFrame) {
        zoomBridgeFrames.append(frame)
        if zoomBridgeFrames.count > Self.zoomBridgeFrameLimit {
            zoomBridgeFrames.removeFirst(zoomBridgeFrames.count - Self.zoomBridgeFrameLimit)
        }
    }


    /// Every bridge frame's overlay, in order, append-only and capped like the frame log.
    public internal(set) var cropOverlayFollowFrames: [CropOverlayFollowFrame] = []
    static let cropOverlayFollowFrameLimit = 512

    // MARK: the bridge's display-cadence driver

    private func startZoomBridgeTicker() {
        stopZoomBridgeTicker()
        let timer = Timer(timeInterval: Self.zoomBridgeInterval, repeats: true) { [weak self] _ in
            self?.tickZoomBridge()
        }
        timer.tolerance = 0
        RunLoop.main.add(timer, forMode: .common)
        zoomBridgeTicker = timer
        tickZoomBridge()                      // frame 0 immediately: a transition must not start late
    }

    func stopZoomBridgeTicker() {
        zoomBridgeTicker?.invalidate()
        zoomBridgeTicker = nil
        zoomBridgePresentsInFlight = 0
    }

    private func tickZoomBridge() {
        guard let bridge = zoomBridge, let onCanvas = canvasTexture else {
            stopZoomBridgeTicker()
            return
        }
        let progress = zoomBridgeProgress()
        presentZoomBridgeFrame(progress: progress, bridge: bridge, texture: onCanvas.texture,
                               serial: zoomBridgeArmedCount)
        if progress >= 1 { stopZoomBridgeTicker() }   // the stop's own geometry, held
    }

    /// The progress the picture is drawn at: `elapsed / duration` through the transition's curve.
    func zoomBridgeProgress() -> Double {
        guard let bridge = zoomBridge, bridge.duration > 0 else { return 1 }
        let raw = (CACurrentMediaTime() - zoomBridgeStart) / bridge.duration
        return LoupeZoomCurve.easeOut(min(max(raw, 0), 1))
    }

    /// Present the frame on the canvas through `progress` of the transition.
    ///
    /// One present in flight at a time: `nextDrawable()` blocks once the queue is empty, and stalling
    /// the main thread to draw a transition is worse than drawing it at the display's own rate.
    private func presentZoomBridgeFrame(progress: Double, bridge: LoupeZoomBridge, texture: MTLTexture,
                                        serial: Int) {
        guard let presenter, zoomBridgePresentsInFlight < 2 else { return }
        // 370 ③ — **the transition's end is the identity, so it is not drawn here.** At `p = 1`
        // `bridge.window(atProgress:)` is a *second* walk to the point the settled present already
        // stands on: it divides the photograph's rect by **this texture's** size and rounds each edge,
        // so a picture whose letterbox edge is exactly `n + 0.5` lands on `n + 1` here and on `n` in the
        // settled frame — whose texture *is* the canvas (ratio 1, rect exact). One pixel of the matte,
        // permanently, at the instant the transition lands (`370 app · end … y:133 · settled … y:132`).
        // The stop is therefore left to the settled path — the pending frame the render delivers, or
        // `finishZoomBridge`'s stop below — which presents the frame through `.whole` and is therefore
        // bit-identical to it by construction rather than by tolerance.
        if progress >= 1 { return }
        let canvas = viewportPixels
        let window = bridge.window(atProgress: progress,
                                   textureSize: ImageSize(width: texture.width, height: texture.height))
        zoomBridgePresentsInFlight += 1
        // A shrinking frame does not reach the canvas: this is the call the user's 「用低清预览做界面外
        // 背景」 is about. A growing one covers it, and gets `nil` instead.
        let drawn = backdropTexture(for: window)
        // 058: the backdrop is the **whole picture**, the frame texture is one part of it — the frame's
        // window has to be read in the picture's coordinates before the backdrop is sampled through it.
        let placement = canvasPlacement
        let backdropWindow = backdropWindow(for: window, placement)
        // 067: the photograph's rect inside the held texture, read through **this frame's** window.
        // The quad therefore moves with the bridge: a zoom no longer draws the old matte at the old,
        // unscaled rect (the user's 「边缘 0f 的遮罩固定住，等渲染完了突然消失」).
        let picture = canvasPicture?.rect
            ?? ImageRect(x: 0, y: 0, width: texture.width, height: texture.height)
        let ok = presentCanvas(presenter, texture: texture, photoRect: picture,
                               pictureRect: canvasPicture?.picture ?? picture,
                               frameCanvas: canvasPicture?.canvas ?? canvas, window: window,
                               placement: placement, backdrop: drawn,
                               backdropWindow: backdropWindow, canvas: canvas, serial: serial,
                               zoom: lastFrame?.zoom ?? 0) { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.zoomBridgePresentsInFlight = max(0, self.zoomBridgePresentsInFlight - 1)
            }
        }
        if !ok {
            zoomBridgePresentsInFlight = max(0, zoomBridgePresentsInFlight - 1)
            return
        }
        recordZoomBridgeFrame(ZoomBridgeFrame(serial: serial, progress: progress, window: window,
                                              drawable: canvas, canvas: canvas,
                                              source: ObjectIdentifier(texture)))
        // ② (2026-10-27) — the overlay moves on the **same tick, the same progress, the same curve** as
        // the pixels that just went up. Not a second timer and not a poll of `viewState`: `progress`
        // here is the value this present was drawn at, so the frame, its eight grips and its grid are
        // laid out on the picture the eye is looking at, not on where the picture will be in 180 ms.
        if followsCropOverlayDuringBridge {
            syncCropOverlay(progress: progress)
        }
        recordCropOverlayFollowFrame(serial: serial, progress: progress)
        // ③ (2026-10-27) — the mask chrome moves on the same tick, at the same progress, through the
        // same curve as the pixels that just went up. The grips go back with the frame, so they sit on
        // the picture the eye is looking at rather than on where it will be in 180 ms.
        if followsMaskOverlaysDuringBridge {
            syncMaskOverlays(progress: progress)
        }
        recordMaskOverlayFrame(serial: serial, progress: progress)
    }

    /// A new canvas (resize, a new window, a new screen): the pixels are re-rendered for a different
    /// viewport, and a bridge measured against the old one is a window in the wrong space. Tear it
    /// down instead of leaving the picture somewhere in between.
    ///
    /// `rePresent` says whether this call should put the frame back on the canvas. `viewDidLayout`
    /// passes `false` during a live resize, because `rePresentFrozen` is about to draw the same frame
    /// with the same (stretched) geometry — two presents of one frame is one too many, and they would
    /// fight over which canvas they were built for.
    public func cancelZoomBridge(rePresent: Bool = true) {
        guard zoomBridge != nil || pendingFrame != nil || zoomBridgeTicker != nil else { return }
        presentation.show(.empty, reason: "teardown")
        if let pending = pendingFrame {
            pending.canvas.recycle(on: queue)
            zoomBridgePendingDrops += 1
            // 535 — dropped before it could reach the layer: the write is lost with the frame.
            if let attempt = pending.attempt, attempt.reason == nil {
                recordCanvasCacheStoreSkip(.heldByZoomBridge, attempt)
            }
        }
        pendingFrame = nil
        zoomBridgeSerial += 1
        stopZoomBridgeTicker()
        let wasBridging = zoomBridge != nil
        zoomBridge = nil
        zoomBridgeAllowsFreshPresentation = false
        zoomBridgeCanvas = nil
        // ② (2026-10-27) — a torn-down bridge (resize, photo switch, leaving the tool) leaves the
        // overlay at a mid-transition rect nobody is going to animate away. Put it back on the current
        // camera's projection in the same turn, so a switch can never leave the old photo's frame on
        // screen: the same gate that ends the pixels ends the overlay.
        if wasBridging { syncCropOverlay() }
        // ③ — the same gate ends the mask chrome: a torn-down bridge must not leave a grip at a
        // mid-transition coordinate nobody is going to animate away.
        if wasBridging { syncMaskOverlays() }
        // The canvas still holds the old picture seen through whatever window the bridge had reached:
        // put it back at the geometry it was drawn with, or a resize would leave the picture stuck at a
        // mid-transition scale until the next frame lands. Deferred — this is called from
        // `viewDidLayout`, and taking a drawable mid-layout is asking for trouble. Guarded by identity,
        // so a frame that arrived in the meantime wins.
        //
        // 067: go through `rePresentFrozen` rather than re-presenting with a fresh `.whole` window.
        // `.whole` maps the held frame across whatever canvas is current — which is the stretch
        // (「变扁」) this task removes; the frozen geometry keeps the picture's pixel size and lets the
        // surface crop or extend it.
        guard rePresent, let stuck = canvasTexture?.texture else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.zoomBridge == nil, self.canvasTexture?.texture === stuck else { return }
            self.rePresentFrozen()
        }
    }

    /// Where the pointer is, in canvas **points** (y down — the space `NSEvent` and
    /// `handleDoubleClick` use), or `nil` when it is not over the canvas: a menu command chosen from
    /// the menu bar, a shortcut pressed while the pointer sits on the inspector.
    ///
    /// Two answers, one pointer. The **tracking area** (`LoupeCanvasView.updateTrackingAreas`) is the
    /// primary source: it is the same value the histogram's pixel readout uses, so the pixel the zoom
    /// anchors on and the brightness the card reports are the same pixel by construction. The live
    /// `mouseLocationOutsideOfEventStream` query is the fallback for the one case tracking cannot
    /// cover — a pointer that was already over the canvas before any move event was delivered (the
    /// first ⌘= after launch, a loupe that just appeared under a resting cursor).
    ///
    /// The conversion is `NSView.convert(_:from: nil)`, i.e. "from window base coordinates" (y **up**),
    /// into this view's flipped space (y **down**). Doing it by hand — subtracting `frame.origin` —
    /// is the y-flip bug this method is one `convert` call away from; `PointerAnchorTests` asserts the
    /// flipped answer against a hand conversion of a known window point.
    public func cursorAnchor() -> CGPoint? {
        if let tracked = pointerCanvasPoint { return tracked }
        guard let window = canvasView.window else { return nil }
        let point = canvasView.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let bounds = canvasView.bounds
        guard bounds.width > 1, bounds.height > 1, bounds.contains(point) else { return nil }
        return point
    }

    //
    // `LoupeCanvasView` owns a single tracking area and calls these. Everything downstream — the zoom
    // anchor above and the histogram card's bottom row — reads what they store, so there is exactly one
    // "current mouse position" in the app.

    /// The last pointer position the tracking area reported, in canvas points (y down), or `nil` when
    /// the pointer is not over the canvas. **The** current mouse position, as far as the loupe goes.
    public internal(set) var pointerCanvasPoint: CGPoint?
    /// 612 — while the selected spot's size is being adjusted (row slider / wheel / keys) the ring
    /// keeps showing **that** spot; the next pointer move returns to the next-click preview.
    var healRingFollowsSelectedSpot = false
    /// The pixel the row is currently reporting, `nil` when nothing is painted.
    public internal(set) var pointerReadout: PointerPixel?
    /// Which source the current reading came from — the readback the acceptance numbers are about
    /// (`sceneLinear` in the app; `presented` only when the frame carried no measurement grid).
    public internal(set) var pointerReadoutSource: PointerSampleSource?
    /// How many 1×1 texture readbacks the pointer has cost. The throttle is asserted from this number:
    /// a still pointer must not read, and 100 moves must not read 100 times.
    public internal(set) var pointerReadbackCount = 0
    /// Where the reading is published (the histogram card). `weak`: a rebuilt inspector releases the
    /// old card, and the loupe must not write into it.
    public weak var pointerReadoutTarget: (any PointerReadoutTarget)? {
        didSet {
            // A plain bool mirror, because the decision is made on the **render** queue and a weak
            // reference may not be loaded from there: `makeFrame` reads this flag, main writes it here.
            pointerReadoutWanted = pointerReadoutTarget != nil
            publishPointerReadout()
            // A card that appears after the picture did needs a frame that **carries the sample**: the
            // frames rendered before it existed asked for no grid, and without this the row would keep
            // reading S4's clamped white until some unrelated render happened. One extra frame, once.
            if pointerReadoutTarget != nil, let frame = lastFrame, frame.sceneLinearSample == nil {
                scheduleRender()
            }
        }
    }
    /// Does anyone want a pointer reading? Main-thread written, render-queue read (see above). It is
    /// what asks a frame for the scene-linear sample even when the frame measures nothing.
    private var pointerReadoutWanted = false

    /// Which frame the last readback was taken from, and from which texel — together they are the
    /// throttle: the same texel of the same frame is never read twice.
    var pointerSampleFrame = -1
    var pointerSampleTexel: (x: Int, y: Int)?
    /// Bumped on every `present`. A readback belongs to a frame, not to a mouse event.
    var frameSerial = 0
    /// Readbacks the throttle refused — the other half of "it did not read".
    public internal(set) var pointerReadbacksSkipped = 0



    /// True between arming the tool and the disarming sample (white balance / point colour) or
    /// until Esc / the inspector's toggle (mask pickers, `staysArmed`).
    public internal(set) var isEyedropperArmed = false

    var eyedropperRoute: EyedropperRoute?
    /// 256 — how many 1 × 1 point-colour probes have run, and how long the last one took. The cost
    /// gate is asserted from these numbers rather than from a stopwatch around the click (the queue
    /// wait is not the probe).
    public internal(set) var pointColorProbeCount = 0
    public internal(set) var lastPointColorProbeMilliseconds: Double = 0
    /// False for the one-shot droppers; true for the mask pickers, which keep sampling until Esc /
    /// the inspector's toggle / a photo switch (多采样点 needs more than one click).
    var eyedropperStaysArmed = false





    /// The drag's first point, in view points and in normalised source coordinates. Both are kept:
    /// the overlay draws in view space, the document is written in source space.
    var shapeDragStartView: CGPoint?
    var shapeDragStartSource: NormalizedPoint?

    /// The rubber band **in source pixels** — the space the projection maps *from*. Stored here and
    /// re-projected on every frame (`syncMaskOverlays`) instead of as view points, which is what makes
    /// a pan or a zoom carry the band with the picture: a band kept in view points is frozen at the
    /// coordinates of the mouse-down, and that was the reported 「不跟手」.
    var shapeDraft: (kind: MaskCreationKind,
                             start: (x: Double, y: Double),
                             current: (x: Double, y: Double))?

    /// Gestures that landed a new mask / a new geometry, and gestures that were refused because the
    /// drag was shorter than a click (the smoke prints both; a refused gesture is not a failure).
    public internal(set) var shapeDragsCreated = 0
    public internal(set) var shapeDragsAdjusted = 0
    public internal(set) var shapeDragsRefused = 0




    /// True while the inspector is showing the **蒙版** workspace. The canvas' mask chrome belongs to
    /// that panel: grips and the rubber band are drawn only while it is up, and a workspace switch
    /// takes them away instead of leaving them floating over a 调节 panel the user is reading.
    ///
    /// View state, and the loupe's own copy of it — `WorkspaceRootView` publishes the panel's selection
    /// (`InspectorWorkspaceState.onChange` → `setMasksWorkspaceActive`).
    public internal(set) var masksWorkspaceActive = false

    /// How many times the overlays were **laid out** (geometry computed and assigned). A hidden
    /// overlay must not appear here at all, which is the number 「隐藏期间更新计数 == 0」 is about.
    public internal(set) var maskOverlaySyncCount = 0
    /// Updates refused because the mask workspace is not on screen — the geometry computations the
    /// gate saved. Counted separately so "it did not update" is a claim about a count, not a silence.
    public internal(set) var maskOverlayHiddenSkips = 0

    /// Test seams, the same pair the crop overlay has: `false` reproduces the two defects being fixed
    /// (the chrome that only moved when the document changed, and one that cut straight to the target
    /// instead of travelling with the animation), so the reverse evidence is a measurement.
    public var syncsMaskOverlaysOnCameraChange = true
    public var followsMaskOverlaysDuringBridge = true

    /// Every bridge frame's mask chrome, in order — append-only and capped like the frame log.
    public internal(set) var maskOverlayFollowFrames: [MaskOverlayFrame] = []
    static let maskOverlayFollowFrameLimit = 512



    /// The window-level `↵` (and keypad Enter) while the frame is up — the second half of
    /// `focusCanvasForCrop`.
    ///
    /// A local monitor sees the event **before** it is dispatched, so `↵` applies the frame whichever
    /// control happens to hold the focus, and the answer does not depend on AppKit's responder chain
    /// being rebuilt after every card redraw. It is removed the moment the tool closes, and it stands
    /// aside for a field editor (`NSTextView`) so the card's `W:H` field still commits itself.
    var cropReturnMonitor: Any?

    /// Historical alias (132 §9): the crop workspace used to ask for `fit × 0.90` through this
    /// multiplier. 213 moved the single 90 % into `LoupeFraming.fitMargin` / `fitZoom`, so the
    /// workspace no longer scales the camera a second time; kept as `1` so the call sites and the
    /// render job keep one spelling.
    static let cropWorkspaceFitScale: Double = 1

    /// 245 — test-only injection point for the 适应 margin. `nil` is `LoupeFraming.fitMargin` on
    /// every production path; the framing (camera/readout) and the drawn frame both read it here, so
    /// the reverse gate can make the *drawn* 90 % go red without a second source of truth.
    var fitMarginOverride: Double?

    /// With this `false`, the workspace stops driving the mode — 082's anti-proof. A test flips it to
    /// show that 「切到变换 → 选框出现」 goes red without the hook; nothing in the app touches it.
    var workspaceDrivesCropMode = true


    @discardableResult
    func flip(horizontal: Bool) -> Bool {
        guard let session, session.mode == .loupe, session.anchorID != nil else {
            NSSound.beep()          // nothing to flip: say so instead of a silent no-op
            return false
        }
        let before = session.edit.geometry
        let operation: GeometryGroup.QuarterTurnOperation = horizontal ? .mirrorH : .mirrorV
        session.applyEdit { model in
            model.geometry = model.geometry.remapped(for: operation)
        }
        cropTool.remapDraft(for: operation, from: before)
        // The picture changed, so the frame the crop tool draws must follow it (the overlay is built
        // from the same flips) — and a mode that is on gets one render.
        if cropTool.isActive { refreshCropTool() }
        requestEditRender()
        return session.commitEdit(label: horizontal ? Loc.t("水平翻转") : Loc.t("垂直翻转"))
    }




    lazy var autoAdjustService = AutoAdjustService(host: self)

    public func blackOffsetCandidate() -> Double? {
        // 572: moved verbatim; the `AUTO BLACK · min` and
        // `AUTO BLACK · measurement decode failed, falling back` log lines now live in `AutoAdjustService`.
        autoAdjustService.blackOffsetCandidate()
    }

    @discardableResult
    public func autoLight() -> AutoLight.Plan? {
        // 572: moved verbatim. `AutoLight.plan(for: session.edit, gates:)` and the one
        // `session.applyEdit` / one `session.commitEdit` / `requestEditRender()` now live in
        // `AutoAdjustService`; this forward keeps the old door for the card and the 448 queue.
        autoAdjustService.autoLight()
    }







    /// The document's flips — what the menu ticks and the bar's two switches show.

    /// The crop frame's layout in view points, for the overlay and for the tests.
    ///
    /// `viewport`/`backingScale` exist for the headless tests, exactly as they do for
    /// `maskHandlesLayout`: without a window the canvas has no size, and a hit test must still be
    /// able to say "this point, in this frame".
    public func cropToolLayout(viewport: ImageSize? = nil,
                               backingScale scaleOverride: Double? = nil) -> CropToolLayout? {
        guard cropTool.isActive else { return nil }
        let scale = scaleOverride ?? backingScale
        guard let mapping = cropMapping(viewport: viewport) else { return nil }
        return cropTool.layout(mapping: mapping, source: cropSourceSize, pointScale: scale)
    }


    /// 453 — the loupe canvas' right-click menu. The canvas view forwards `menu(for:)` here; a photo
    /// and the loupe are the only requirements, and the row calls this controller's own verb.
    private lazy var autoAdjustMenuTarget = AutoAdjustMenuTarget(
        session: session,
        perform: { [weak self] in _ = self?.autoDevelop() })


    /// The camera `syncGuideLines` last projected with — `cropMapping()` at that instant. Recorded so
    /// the acceptance can compare the drawn segments against the very map that produced them (and so
    /// 「变化之后必定重投影」 is a number, not a reading of the code).
    public internal(set) var guideLineSyncMapping: LoupeMapping?

    /// **361 reverse gate ③** — `true` skips the device-pixel → point conversion in `syncGuideLines`
    /// (354's hand-off). Only a test turns it on.
    var guideLinesSkipPointScale = false


    // The whole ticket is three sentences of the user's, and this section is their only implementation:
    //
    //   1. **只有单图视图正在看的那一张**在降噪时才显示 —— 切到别的照片立刻看不到（⑦）。判据是
    //      `isDenoiseRunning && denoiseAssetID != nil && anchorID == denoiseAssetID`；383 的锚点
    //      语义没有第二个入口，`anchorID` 就是「单图视图在看的那张」，所以不改它。
    //   2. 框是**固定尺寸**的（`DenoiseProgressOverlay.boxSize`），位置是照片中心，夹进画布内缩 8pt。
    //   3. 三行只有 降噪中 / 宽×高 / 分:秒 —— 分块数量与预估时间不进 UI（用户原话：「现在不考虑
    //      加入分块数量以及预估时间的接口」）。
    //
    // 时钟：`denoiseStartedAt` 在 `isDenoiseRunning` false→true 时设，回落时清；`Timer` 0.5 s，
    // **`.common` 模式**（否则拖滑杆时冻结，§5.2），结束 `invalidate()`（⑫ 反向门 ⑲）。

    /// 正在降噪的那一次从什么时候开始。`nil` = 没有在跑。
    var denoiseStartedAt: Date?
    /// 这个开始时间属于**哪一张**。479：批量推进到下一张时 id 变了，计时必须从 0 重新开始。
    var denoiseClockAssetID: String?
    /// 0.5 s 的**已用时间**驱动器。`nil` = 没有在跑（结束后必须回到 `nil`，⑧/⑫）。
    var denoiseTicker: Timer?
    /// 这一轮创建过的 ticker **对象**本身。
    ///
    /// ⑫ 要量的是「timer 真的作废了」，而 `denoiseTicker = nil` 也能让字段读起来是空的 —— 一个忘掉
    /// `invalidate()` 的写法（反向门 ⑲）在字段上看不出来，runloop 却还在每 0.5 s 调一次闭包。所以这里
    /// 留着对象引用，按 `isValid` 数**活的** ticker：不 `invalidate()` 就一定是 1。
    var denoiseTickerAudit: [Timer] = []
    /// 卡片一共被铺下去几次。⑫ 用它在运行期数「1 s 内至少 2 次」，不靠数屏幕。
    var denoiseLaydownCount = 0
    /// 每次铺卡片的时刻。⑫ 量的是**相邻两次的间隔**（≤1 s 即「1 s 内至少刷新 2 次」），
    /// 所以数次数之外还要有时间戳 —— 次数会在切照片后重开，时间戳不会撒谎。
    var denoiseLaydownTimes: [Date] = []


    //
    // 和 387 同一张卡、同一套算术，只有三行内容不同（`HDRMergeProgressOverlay`）。显示条件与 387
    // **方向相同、判据不同**：
    //
    //   · 降噪是单张：`isDenoiseRunning && anchorID == denoiseAssetID`；
    //   · HDR 合成是多张，所以没有「一张结果照片」可以当锚点。2026-11-12（用户）：
    //     「HDR 合成是多张参与，所以设计的那些图片都显示」 ⇒ 条件是
    //     **「有合成在跑」且「当前显示的照片属于参与的那一批」**，即
    //     `anchorID ∈ participants`，不是 `anchorID == 某一个 id`。
    //     切到参与者中的任意一张 → 卡片在；切到不参与的照片 → 卡片消失。
    //
    // 时钟与 387 同一套：`startedAt` + 0.5 s `Timer` + **`.common` 模式**（`.default` 会在拖滑杆的
    // event-tracking 里冻住，§2.3），运行结束立刻 `invalidate()`。

    /// 正在合成的这一次从什么时候开始。`nil` = 没有在跑。
    var hdrMergeStartedAt: Date?
    /// 0.5 s 的**已用时间**驱动器。结束后必须回到 `nil`（⑤/⑥）。
    var hdrMergeTicker: Timer?
    /// 这一轮创建过的 ticker 对象。`hdrMergeTicker = nil` 也能让字段读起来是空的，而一个忘掉
    /// `invalidate()` 的写法在字段上看不出来 —— runloop 还在每 0.5 s 叫一次闭包。按 `isValid` 数。
    var hdrMergeTickerAudit: [Timer] = []
    /// 卡片一共被铺下去几次。测试用它证明 0.5 s 的 tick 真的在走。
    var hdrMergeLaydownCount = 0

    // MARK: 082 (追加) — 裁切模式的相机边界：任何时候「裁切框 ⊆ 画布」
    //
    // 用户 2026-10-28 的两条追加要求合成一条不变式：裁切模式下缩放不许把裁切框放大到画布之外，平移
    // 不许把裁切框推出画布；越界的请求不是被弹回、不是被惯性吃掉，而是**钳住**（缩放停在
    // `maxZoom`，平移停在框贴边的那一格）。几何全部在 `CropCanvasClamp` 里，这里只做三件事：
    //
    //   · 把草稿的四条边（源像素）交给它 —— `cropFrameRect`；
    //   · 在相机写入的唯一入口（`setViewState`）套用它 —— 滚轮、捏合、pill、⌘=/⌘−、双击、拖拽平移、
    //     两指滚动全都经过那一行，所以没有第二条路径能绕过；
    //   · 在**算锚点之前**先把请求的 zoom 钳住（`zoom(to:)` / `zoomToActualSize` / `magnify`），否则
    //     指针锚定算的是用户请求的那个级别，落地却是另一个。
    //
    // 框**不动**：被挪的是画面（相机的 centre）。这与 ⑦ `clampToView` 不同，⑦ 是「框太大→缩小框」的
    // 兜底（拖手柄仍需要它），这里是把相机挡在「框刚好内接于画布」那一级之前。

    /// With this `false`, the crop session's camera clamp does nothing — 082 (追加)'s anti-proof. A test
    /// flips it to show that 「框 ⊆ 画布」 and 「钳位后不再变化」 go red without it; the app never does.
    var clampsCropCamera = true

    /// The crop frame in **source pixels** — the four edges the draft is drawing right now.
    public func cropFrameRect(source: ImageSize? = nil) -> CGRect? {
        guard cropTool.isActive else { return nil }
        let src = source ?? cropSourceSize
        let w = Double(max(src.width, 1)), h = Double(max(src.height, 1))
        let c = cropTool.effectiveCrop(source: src)
        return CGRect(x: c.left * w, y: c.top * h, width: c.width * w, height: c.height * h)
    }

    /// 「框恰好内接于画布」那一级 —— 裁切模式允许的最大缩放（canvas px per source px）。
    ///
    /// **188 — an angle relaxes it.** An upright document keeps this ceiling exactly (`CropWorkspaceLayout.maxZoom`,
    /// values and all): at θ = 0 the canvas contains the frame and the camera stopping there is what keeps
    /// the crop the user drew from being shrunk instead. Once the frame is **turned** — a draft angle or a
    /// document straighten — the frame is allowed to leave the canvas (user's 「旋转后裁切框可以出画布」),
    /// so the ceiling becomes the camera's own 400 % and `clampedToCropCanvas` keeps the frame reachable.
    ///
    /// `nil` when there is no frame to measure (the tool is off) or the projection is degenerate.
    public func cropZoomLimit(viewport: ImageSize? = nil,
                              projection: LoupeFraming? = nil) -> Double? {
        guard clampsCropCamera else { return nil }
        guard let frame = cropFrameRect(),
              let framing = projection ?? framing(viewport: viewport) else { return nil }
        guard !cropFrameIsTurned else { return LoupeViewState.maximumZoom }
        let canvas = CGSize(width: Double(framing.viewport.width),
                            height: Double(framing.viewport.height))
        let limit = CropWorkspaceLayout.maxZoom(canvas: canvas, frame: frame)
        guard limit > 0 else { return nil }
        return min(limit, LoupeViewState.maximumZoom)
    }

    /// 188 — is the frame the user is looking at **turned**? Either the draft carries an angle the
    /// document does not (a drag in flight) or the document itself is straightened (committed): both
    /// make the drawn frame a quad rather than the rect the projection contains, and both are what the
    /// user means by 「旋转后」. At 0/0 this is `false`, which is the whole reverse gate.
    private var cropFrameIsTurned: Bool {
        abs(cropTool.draft.straighten) > 1e-9
            || abs(session?.edit.geometry.straightenDegrees ?? 0) > 1e-9
    }

    /// A requested camera, as the crop session allows it: zoom within the workspace's ceiling, then the
    /// window centre moved (never the frame) until the frame is back where the rule says it belongs.
    ///
    /// **188 — upright keeps containment, turned goes to reachability.** At θ = 0 the camera still
    /// keeps the frame **inside** the canvas (`CropCanvasClamp.clampCenter`, the pre-188 interval, value
    /// for value); once the frame is turned it may hang over the canvas (user's 「旋转后裁切框可以出画布」)
    /// and the only thing the camera guarantees is that the quad's **centre** is still on the canvas, so
    /// the frame can always be grabbed again. The turned interval (`frameCentre ± halfWindow`) is a
    /// superset of the upright one, so nothing that used to be legal became illegal.
    ///
    /// The identity outside 裁切 mode, and the identity for `.fit` (at fit the whole frame is
    /// inscribed in the viewport by construction, so there is nothing to clamp). That is what makes
    /// 「退出裁切后缩放/平移恢复自由」 true without a second rule.
    public func clampedToCropCanvas(_ state: LoupeViewState,
                                    viewport: ImageSize? = nil,
                                    projection: LoupeFraming? = nil) -> LoupeViewState {
        guard clampsCropCamera, cropTool.isActive, state.mode == .actual,
              let frame = cropFrameRect(),
              let framing = projection ?? framing(viewport: viewport) else { return state }
        let canvas = CGSize(width: Double(framing.viewport.width),
                            height: Double(framing.viewport.height))
        let limit = min(CropWorkspaceLayout.maxZoom(canvas: canvas, frame: frame),
                        LoupeViewState.maximumZoom)
        guard cropFrameIsTurned else {
            guard limit > 0 else { return state }
            var next = state
            next.zoom = limit < LoupeViewState.minimumZoom
                ? limit
                : min(LoupeViewState.clampZoom(state.zoom), limit)
            let centre = CropCanvasClamp.clampCenter(x: state.centerX, y: state.centerY,
                                                     canvas: canvas, frame: frame, zoom: next.zoom)
            next.centerX = centre.x
            next.centerY = centre.y
            return next
        }
        guard canvas.width > 0, canvas.height > 0, frame.width > 0, frame.height > 0 else { return state }
        var next = state
        next.zoom = min(LoupeViewState.clampZoom(state.zoom), LoupeViewState.maximumZoom)
        // Half the window, in source pixels: how far the window centre may sit from the frame's own
        // centre before the frame's centre leaves the canvas.
        let halfW = Double(canvas.width) / 2 / max(next.zoom, 1e-9)
        let halfH = Double(canvas.height) / 2 / max(next.zoom, 1e-9)
        let midX = Double(frame.midX), midY = Double(frame.midY)
        next.centerX = min(max(state.centerX, midX - halfW), midX + halfW)
        next.centerY = min(max(state.centerY, midY - halfH), midY + halfH)
        return next
    }

    /// ⑦ — the model-layer clamp, run before anything reads the layout (and after any gesture that
    /// could have put the frame outside the canvas: a drag, a zoom, a pan, a straighten).
    @discardableResult
    private func clampCropFrameToCanvas() -> Bool {
        guard cropTool.isActive, let framing = framing() else { return false }
        return cropTool.clampToView(mapping: framing.mapping(of: viewState), source: cropSourceSize)
    }

    /// ① — the overlay from the **current** projection: the frame quad, the eight grips and the
    /// nine-square grid, in one assignment, so nothing on screen can be half-updated.
    ///
    /// Called from `setViewState` (every zoom and pan), from `refreshCropTool` (every draft and mode
    /// change) and from `viewDidLayout` (a resize is a new projection). One function, so "framing
    /// changed → overlay follows" is a single place to look — the wheel, the pinch, the pill, ⌘=/⌘−,
    /// the double-click and the two-finger scroll all end here.
    func syncCropOverlay(progress: Double? = nil) {
        guard cropTool.isActive else {
            if cropOverlay.layout != nil {
                cropOverlay.layout = nil
                cropOverlay.active = nil
            }
            return
        }
        // 202 ④ — **a draft that belongs to the previous photo is never laid out.** A photo switch
        // publishes the new anchor and the new source size before the observation that re-seeds the
        // draft runs; the turns in between projected the old rect through the new framing, which is
        // the small box in the corner the report describes. The re-seed is synchronous and happens
        // here — the one place the overlay is built — so there is no window in which a wrong frame
        // can reach the screen (the ask's preferred fix: 「同步种好…在第一次 present 之前」).
        if cropTool.reseedIfPhotoMoved() { cropBar.sync() }
        // 341 — **the document's keystone, before the frame is built.** A reset (双击「垂直透视」 /
        // 滑杆归零 / ⌘Z / 预设) writes the document and leaves the draft's copy at the value the
        // session was seeded with; every reader now asks the document (`livePerspective`), and this
        // keeps the copy itself honest so the bar, the readout and 应用 cannot print a keystone the
        // document no longer has. Same place and same shape as 202 ④'s re-seed above: the one turn
        // the overlay is rebuilt, synchronously, before anything is laid out.
        if cropTool.adoptDocumentKeystone() { cropBar.sync() }
        // ② (2026-10-27) — mid-animation the frame is a rect of the *picture on the canvas*, not of the
        // camera: project it with the bridge's own mapping and carry it by that frame's own similarity.
        // No clamp and no bar sync here: the draft is already lawful (it was clamped when the stop
        // change started, against the target geometry) and the bar's numbers describe the draft, not
        // the transient picture. The one assignment keeps quad, eight grips and grid on one projection.
        //
        // `progress` names the frame explicitly; left out, a running bridge is read at the progress it
        // has reached right now — so a draft change or a mode refresh during a transition cannot jump
        // the frame to the target either.
        if let bridge = zoomBridge {
            setCropOverlayLayout(cropToolLayout(bridge: bridge,
                                                progress: progress ?? zoomBridgeProgress()))
            cropOverlay.active = cropTool.isDragging ? cropTool.lastHandle : nil
            return
        }
        // ⑦ first: a zoom or a pan is exactly what can put the frame outside the canvas, so the
        // clamp belongs on this path and not only on the drag paths. When it moves the draft the bar's
        // numbers move with it, or the readout would describe a rect that is no longer on screen.
        if clampCropFrameToCanvas() { cropBar.sync() }
        setCropOverlayLayout(cropToolLayout())
        cropOverlay.active = cropTool.isDragging ? cropTool.lastHandle : nil
    }

    /// 202 ④ — **the overlay's layout log**, one entry per frame the overlay is given.
    ///
    /// Each entry names the photo the draft belongs to, so a test can say 「the first layout after the
    /// switch is the new photo's rect」 instead of reading the view at some wall-clock instant (which
    /// is neither a frame nor a guarantee). Capped like the other per-frame logs.
    public struct CropOverlayLayoutFrame: Equatable, Sendable {
        public let photoID: String?
        public let crop: CropRect
        public let corners: CGRect?
    }
    public private(set) var cropOverlayLayoutFrames: [CropOverlayLayoutFrame] = []
    private static let cropOverlayLayoutFrameLimit = 256

    private func setCropOverlayLayout(_ layout: CropToolLayout?) {
        cropOverlay.layout = layout
        // 354 — the lines ride the **same** projection as the frame they sit under: every zoom, pan,
        // fit and bridge frame that rebuilds the layout rebuilds them too, from source pixels. This
        // is the line the user reported missing (「尺寸缩放后引导线还保持不变」): the overlay used to
        // be handed a view point captured at draw time and never saw a new camera.
        syncGuideLines()
        let rect = layout.map { l -> CGRect in
            let xs = l.corners.map(\.x), ys = l.corners.map(\.y)
            guard let minX = xs.min(), let maxX = xs.max(),
                  let minY = ys.min(), let maxY = ys.max() else { return .zero }
            return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }
        cropOverlayLayoutFrames.append(CropOverlayLayoutFrame(photoID: cropTool.draftPhotoID,
                                                              crop: cropTool.draft.crop,
                                                              corners: rect))
        if cropOverlayLayoutFrames.count > Self.cropOverlayLayoutFrameLimit {
            cropOverlayLayoutFrames
                .removeFirst(cropOverlayLayoutFrames.count - Self.cropOverlayLayoutFrameLimit)
        }
    }

    /// 169 §0 — the bar is laid out against the **layout's** canvas, not a second reading of
    /// `container.bounds`. The overlay, the bar and the camera clamp therefore answer from one place.
    /// The layout is in the projection's pixels (device pixels); AppKit frames are points.
    func layoutCropBar(_ entry: CropWorkspaceLayout.Entry?) {
        guard !cropBar.isHidden, let entry else { return }
        let scale = backingScale > 0 ? backingScale : 1
        cropBar.layout(in: CGRect(x: 0, y: 0,
                                  width: entry.canvas.width / scale,
                                  height: entry.canvas.height / scale))
    }

    // MARK: edit re-render (50 ms debounce, single-flight)

    /// 派单 031: how long after the hand stops a detail change is re-developed at **full** size.
    ///
    /// The window the task asks for is 150–250 ms; 200 ms sits in the middle. Shorter and a drag
    /// with a stutter starts a 60 MP development it will have to throw away; longer and the picture
    /// stays soft after the user has visibly stopped.
    public static let detailSettleInterval: TimeInterval = 0.2

    /// True while a 细节/降噪 slider is held. 571-A: a held slider **requests no canvas frame at all**
    /// — it only re-arms the "hand stopped" timer. The canvas keeps the last whole-picture frame (or
    /// the 1920 px stand-in) instead of dropping to a half-resolution one.
    var detailGesturing = false
    /// The pending "the hand stopped" re-development.
    private var detailSettle: DispatchWorkItem?
    /// True for the one request the settle timer makes, which is the exception to "no frames while the
    /// hand is down" (`detailGesturing` is still set by a paused drag).
    var detailSettleIsPresenting = false

    /// A 细节/降噪 slider was grabbed: nothing is redeveloped until the hand stops.
    public func beginDetailAdjustment() {
        detailGesturing = true
        detailSettle?.cancel()
        detailSettle = nil
    }

    /// The slider was released: commit-time work is the caller's; this only schedules the full-size
    /// re-development for `detailSettleInterval` later (the same "hand stopped" timer a paused drag
    /// gets, so holding still and letting go behave identically).
    public func endDetailAdjustment() {
        detailGesturing = false
        scheduleDetailSettle()
    }

    /// Arm (or re-arm) the "the hand stopped" timer. Every detail tick re-arms it, so a drag produces
    /// exactly one full-size development — after the last movement, not during it.
    func scheduleDetailSettle() {
        detailSettle?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.detailSettle = nil
            // The hand stopped: this is the one whole-picture development the drag costs.
            self.detailSettleIsPresenting = true
            self.requestSettleFrame()
            self.detailSettleIsPresenting = false
        }
        detailSettle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.detailSettleInterval, execute: work)
    }

    /// Ask for one frame at the current camera, on whichever path this loupe is running.
    ///
    /// In the app that is an **edit** frame (`requestEditRender`, with the slider timestamp that feeds
    /// the latency counters). A loupe with a `frameSource` — `--ui-smoke`, the tests, an import
    /// preview — has no catalog session to be "in the loupe of", so it asks for a viewport frame
    /// instead; both end in `renderFrame`, which is where the rung decision actually lives.
    func requestSettleFrame() {
        if frameSource != nil { requestViewportRender() } else { requestEditRender() }
    }

    /// A slider tick landed. Coalesce for `debounceInterval`; if the loupe is not on screen this
    /// costs nothing at all (no decode, no render, no queue entry).
    public func requestEditRender() {
        guard autoRenderEnabled, let session, session.mode == .loupe else { return }
        guard session.anchorAsset != nil else { return }
        // 派单 031 / 571-A: while a 细节 slider is held nothing is redeveloped — no half-resolution
        // canvas frame exists any more — only the "hand stopped" timer is re-armed. The settle's own
        // request bypasses this (a paused drag still gets its one full frame).
        if detailGesturing, !detailSettleIsPresenting {
            scheduleDetailSettle()
            return
        }
        editDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.startEditRender() }
        editDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + debounceInterval, execute: work)
    }

    private func startEditRender() {
        guard autoRenderEnabled else { return }
        if frameSource == nil {
            guard let session, session.mode == .loupe, session.anchorAsset != nil else { return }
        }
        if editInFlight {
            // Only the newest document survives: the follow-up render reads `session.edit` itself.
            editPending = true
            editRenderCoalesced += 1
            return
        }
        guard let job = makeJob(kind: .edit, changedAt: session?.lastEditChangedAt ?? 0) else { return }
        editRenderStarts += 1
        editInFlight = true
        queue.async { [weak self] in self?.renderFrame(job) }
    }

    private func finishEditRender() {
        editInFlight = false
        guard editPending else { return }
        editPending = false
        // The latest edit wins; no fresh debounce wait, this request is already old enough.
        startEditRender()
    }

    /// Slider→pixels distribution, computed the way the other benches do it (sorted, nearest-rank).
    public func editLatencyPercentiles() -> (p50: Double, p95: Double, count: Int) {
        let sorted = editLatencies.sorted()
        guard !sorted.isEmpty else { return (0, 0, 0) }
        func pct(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))] }
        return (pct(0.5), pct(0.95), sorted.count)
    }

    public func resetEditLatencies() { editLatencies.removeAll() }

    /// One synchronous frame with the given document, on the caller's thread. `--ui-smoke` uses it
    /// to prove pixel-sensitivity without a window animation in the way.
    public func renderEditNow(asset: Asset, url: URL, viewport: ImageSize, decodeScale: Float,
                              edit: EditModel) throws -> FrameResult {
        try makeFrame(asset: asset, url: url, viewport: viewport, decodeScale: decodeScale,
                      edit: edit, hashPixels: true)
    }

    /// Put a frame through the **real** present path without a render request. Tests use it to
    /// observe `lastPresentRequest` — the geometry the layer was handed — because a
    /// `framebufferOnly` drawable cannot be read back. It is the same `present(frame:)` the
    /// render queue calls, not a copy.
    func presentForTesting(_ frame: FrameResult, state: LoupeViewState? = nil) {
        present(frame: frame, renderMilliseconds: 0, state: state ?? viewState)
    }

    /// 256 test seam — install the frame the loupe should treat as "on screen" without a Metal
    /// drawable. The point-colour probe reads `lastFrame` (the presented frame), and a headless test
    /// has no layer that can accept a present; this is the same value `present` stores on success.
    func installFrameForTesting(_ frame: FrameResult) {
        lastFrame = frame
    }


    // MARK: resize (066 / 067)

    /// Counters a resize test reads instead of watching the picture.
    ///
    /// `decodeRequests` is the decode storm's own number: every request that reaches `DecodeQueue`
    /// (a joined one included — the count is of *requests*, so a storm is visible even when the queue
    /// dedupes it). `resizeRequests` is what a live drag must leave at **zero**.
    public private(set) var decodeRequests = 0
    /// Frames the layout asked for (`requestResizeRender`), and how many of those were folded into the
    /// frame already running. A programmatic resize storm is "twelve layout passes, two renders".
    public private(set) var resizeRequests = 0
    public private(set) var resizeCoalesced = 0
    public private(set) var resizeRenderStarts = 0
    /// Queued frames that never rendered: their canvas had moved before the render queue reached them.
    public private(set) var staleCanvasDrops = 0
    /// Frames the presenter refused because they were rendered for another canvas.
    public private(set) var canvasMismatchDrops = 0

    /// Counter-proof switch for `WindowResizeTests`: `true` reproduces the pre-066 behaviour — every
    /// layout pass renders, and a frame for an old canvas is presented anyway. Off in the app and in
    /// every other test; it exists so the acceptance assertions can be shown to go red for the reason
    /// they name (a test that cannot go red is not a test).
    public var disableResizeCoalescing = false
    /// Second half of the same counter-proof: present a frame into the drawable of the *previous*
    /// present, which is how the photograph came out stretched (「变扁」).
    public var forceStaleCanvasPresent = false

    private var resizeInFlight = false
    private var resizePending = false

    /// The canvas a queued frame was made for, readable from the render queue (main writes it, the
    /// queue reads it). A job whose viewport is not this one is already wrong: rendering it spends GPU
    /// time on pixels that cannot be presented.
    private final class CanvasSizeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: ImageSize?
        func store(_ new: ImageSize?) { lock.lock(); value = new; lock.unlock() }
        func current() -> ImageSize? { lock.lock(); defer { lock.unlock() }; return value }
    }
    private let canvasSizeBox = CanvasSizeBox()

    /// The canvas a job should be made for: the frame source's declared viewport in the harness, the
    /// live viewport in the app, and `nil` when there is not enough of a canvas to render into.
    func jobViewport() -> ImageSize? {
        if let source = frameSource { return source.viewport }
        let viewport = viewportPixels
        guard viewport.width > 8, viewport.height > 8 else { return nil }
        return viewport
    }

    /// The layout changed the canvas outside a live drag (a programmatic resize, a screen change, the
    /// pane appearing): re-render **once** for the canvas that is here, with at most one follow-up.
    ///
    /// A *live* drag does not come here at all — `viewDidLayout` returns before this while
    /// `isLiveResizing`, which is 067's rule: no request is made while the hand is moving. This path
    /// exists for the changes that have no beginning and no end to hang a freeze on, and it must not
    /// be a storm: one frame in flight, one more at the final size, and the follow-up is guaranteed
    /// (unlike a debounce, which is a timer the user can outrun).
    public func requestResizeRender() {
        guard autoRenderEnabled else { return }
        resizeRequests += 1
        if isCanvasGeometryFrozen {
            // Belt and braces: nothing inside a gesture may reach the render queue, however it got
            // here. Counted, because "0" is the number the acceptance test asserts.
            liveResizeRenderRequests += 1
            return
        }
        if disableResizeCoalescing {
            // The 066 counter-proof: the pre-fix shape — every layout pass renders.
            scheduleRender()
            return
        }
        if resizeInFlight {
            resizePending = true
            resizeCoalesced += 1
            return
        }
        startResizeRender()
    }

    private func startResizeRender() {
        guard let viewport = jobViewport(), var job = makeJob(kind: .resize) else {
            // No canvas big enough to render into (a collapsed pane): nothing to do, and nothing left
            // in flight — the next layout will ask again.
            resizeInFlight = false
            return
        }
        // 068: the canvas already holds a frame made for exactly this viewport — a follow-up that was
        // only queued because the layout pass arrived before the previous render landed. Rendering it
        // again would produce the same pixels at the same size: this is what keeps a gesture's release
        // to **one** render instead of one plus the follow-up the coalescer had already armed.
        if let frame = lastFrame, frame.canvas == viewportPixels, !disableResizeCoalescing {
            resizeInFlight = false
            resizePending = false
            return
        }
        canvasSizeBox.store(viewport)
        // A resize is a new intent like any other: a frame or a development still on its way belongs
        // to the canvas that no longer exists.
        generation += 1
        job.generation = generation
        resizeRenderStarts += 1
        resizeInFlight = true
        queue.async { [weak self] in self?.renderFrame(job) }
    }

    private func finishResizeRender() {
        resizeInFlight = false
        guard resizePending else { return }
        resizePending = false
        startResizeRender()
    }

    func startViewportRender(cacheable: Bool = false) {
        guard let job = makeJob(kind: .view, cacheable: cacheable || viewPendingCacheable) else { return }
        viewPendingCacheable = false
        viewRenderStarts += 1
        viewInFlight = true
        queue.async { [weak self] in self?.renderFrame(job) }
    }

    private func finishViewRender() {
        viewInFlight = false
        guard viewPending else { return }
        viewPending = false
        startViewportRender()
    }

    // MARK: one frame, two queues

    /// Everything one request needs, snapshotted on the main thread — or `nil` when there is nothing
    /// to draw (no photo, no viewport yet).
    func makeJob(kind: RenderJob.Kind,
                         changedAt: CFAbsoluteTime = 0,
                         cacheable: Bool = false) -> RenderJob? {
        let gen = generation
        // 571-A: the canvas is two-valued — the 1920 px stand-in, or the whole picture. Every frame
        // this controller makes asks for the full rung; there is no preview target any more.
        let target = DecodeLadder.fullScale
        // 333 — the crop tool's two view facts and the two session facts, taken **here**, on the main
        // thread, so `renderFrame → makeFrame` only ever reads the job.
        let role = cropTool.canvasRole
        let cropActive = cropTool.isActive
        let revision = session?.editRevision ?? 0
        let warning = session?.highlightWarning ?? false
        if let source = frameSource {
            // 067/066: the canvas this job is for, published to the render queue so a job overtaken by
            // a resize is dropped instead of rendered.
            canvasSizeBox.store(source.viewport)
            var job = RenderJob(kind: kind, url: source.url, baseIdentity: source.identity,
                                viewport: source.viewport, edit: source.edit, state: source.state,
                                target: target, generation: gen,
                                cameraGeneration: cameraGeneration, changedAt: changedAt)
            job.mode = frameMode
            job.fitScale = currentCropWorkspaceFitScale
            job.canvasRole = role
            job.cropIsActive = cropActive
            job.editRevision = revision
            job.highlightWarning = warning
            job.cacheable = cacheable
            if kind != .view { noteCanvasCacheDocument(photo: job.baseIdentity, edit: job.edit) }
            return job
        }
        guard let session, session.mode == .loupe,
              let asset = session.anchorAsset, let url = session.fileURL(for: asset) else { return nil }
        guard let viewport = jobViewport() else { return nil }
        canvasSizeBox.store(viewport)
        // 088: 裁切 mode renders the **document**. A 转动 tick only turns the frame quad, so the
        // pixels stay exactly the ones the drag started on; the release writes the angle once and
        // this line is what makes that write the one frame it costs.
        //
        // 197 — the document **as the crop workspace draws it**: crop `.full` while the tool is on
        // (`CropToolController.canvasEdit`). Rendering the document itself is what made 应用 → 再进
        // 裁切 show only the kept rectangle: the job's edit carries the applied crop, so the canvas
        // was `CropMath.canvasSize(crop:)` of the crop instead of of the frame. The crop never enters
        // the decode key (`DecodeInputs` has no crop), so the rung is the same one as before — only
        // the render key moves, which is what a canvas change should do.
        let edit = cropTool.canvasEdit(from: session.edit)
        var job = RenderJob(kind: kind, url: url, baseIdentity: ladderIdentity(asset), viewport: viewport,
                            edit: edit, state: viewState, target: target, generation: gen,
                            cameraGeneration: cameraGeneration, changedAt: changedAt)
        // 080: the mode is snapshotted with the camera and the document, so the frame the queue
        // renders is the frame the user asked for even if `\` is pressed again while it is in flight.
        job.mode = frameMode
        job.fitScale = currentCropWorkspaceFitScale
        job.canvasRole = role
        job.cropIsActive = cropActive
        job.editRevision = revision
        job.highlightWarning = warning
        job.cacheable = cacheable
        if kind != .view { noteCanvasCacheDocument(photo: job.baseIdentity, edit: job.edit) }
        return job
    }

    /// 592 — may a frame that lost the race with a **pan** still be presented?
    ///
    /// A pan does not move the scale: `LoupeViewState` is `(mode, zoom, centerX, centerY)`, and a
    /// drag/scroll only moves the centre. The texture is a canvas-sized picture whose own centre was
    /// baked in when it was rendered, and `present` lays it out from the frame's own `state`, so a
    /// frame one tick behind draws the picture one tick behind — it is not another zoom level's crop
    /// (the 583 report). Anything that moves `mode`/`zoom` (a pinch or a stop change), plus every
    /// document/canvas job (`.edit` / `.resize` / `.scheduled`), still drops at the same gates.
    ///
    /// `allowStalePanFrames` is the reverse gate: **never false in the app**, only a test sets it so
    /// the acceptance can show it depends on this path.
    private func isStalePanOnly(_ job: RenderJob) -> Bool {
        guard Self.allowStalePanFrames, job.kind == .view else { return false }
        return job.state.sameScale(as: currentCamera)
    }

    /// One frame, on the render queue. It **never develops**: it renders from the rung the ladder
    /// already has and asks the decode queue for the one the camera wants. That is the difference
    /// between a pan that costs 5 ms while a 60 MP development runs and a pan that costs 800 ms
    /// because the development was dispatched first on the same queue.
    private func renderFrame(_ job: RenderJob) {
        // 066/067: a frame made for a canvas that has since moved cannot be presented — the quads are
        // pixel rectangles of the canvas the frame was rendered for, so an old-canvas texture in a new
        // drawable is the picture **stretched** (the reported 「变扁」). Dropped here, before the GPU work
        // and before the development request, so a drag's backlog costs nothing instead of draining
        // stale frames. 067 does not make this redundant: the live-resize path renders nothing, but a
        // render already queued when the drag started still has to die here.
        if !disableResizeCoalescing, let live = canvasSizeBox.current(), live != job.viewport {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.staleCanvasDrops += 1
                self.releaseFlight(for: job.kind)
            }
            return
        }
        requestDevelopment(ladder.plan(identity: job.identity, target: job.target), job: job)

        let t0 = CFAbsoluteTimeGetCurrent()
        let frame = residentFrame(job)
        let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // A frame whose generation moved on is not presented: the document (or the photo, or the
            // canvas) is not the one this frame was rendered for. 583 adds the camera's own counter:
            // a pan/pinch/stop change does not move `generation` by design, so without this check a
            // frame rendered for the previous camera still reached the layer. The single-flight flag
            // is released either way.
            //
            // 592 — a `.view` frame whose only difference is the pan centre is not stale in the 583
            // sense: it is the same mode and stop one tick behind, so it is presented (explicitly
            // marked) instead of being thrown away. A zoom/document/canvas change still fails here.
            // Only a frame that actually lost the camera race may use the pan allowance: a **fresh**
            // frame at the same scale must keep its normal present path (the bridge hold, the gate),
            // or every zoom frame would be marked as an allowed stale one.
            let stalePan = self.cameraGeneration != job.cameraGeneration && self.isStalePanOnly(job)
            if self.generation == job.generation,
               (self.cameraGeneration == job.cameraGeneration || stalePan), let frame {
                self.lastPresentedScale = frame.decodeScale
                // 434 — a settled frame for the whole document goes into the window canvas cache.
                // A pan (`.view` without `cacheable`), a slider drag (`.edit`) and a preview rung
                // (detail drag / a 0.5 rung on the way to the full one) do not.
                //
                // 535 — the decision is now one named value, so a frame that did not make it says
                // *why* (`canvasCacheLastSkip`) instead of leaving the user's intermittent
                // 「多试几次才有缓存」 unexplained.
                let attempt = self.canvasCacheStoreAttempt(for: job, frame: frame)
                self.present(frame: frame, renderMilliseconds: ms, state: job.state,
                             storeKey: attempt.key, storeAttempt: attempt,
                             origin: job.kind.label,
                             allowStaleCamera: stalePan)
                switch job.kind {
                case .edit:
                    self.editRenderCount += 1
                    if job.changedAt > 0 {
                        self.editLatencies.append((CFAbsoluteTimeGetCurrent() - job.changedAt) * 1000)
                    }
                case .view, .scheduled, .resize:
                    self.viewRenderCount += 1
                }
            } else if frame != nil {
                self.staleFrameDrops += 1
            } else {
                self.emptyFrameDrops += 1
            }
            self.releaseFlight(for: job.kind)
        }
    }

    /// Release the single-flight flag a frame owns. One function, so a dropped frame (a stale canvas,
    /// an empty rung) cannot leave its kind's flag set and stall every later frame of that kind.
    private func releaseFlight(for kind: RenderJob.Kind) {
        switch kind {
        case .edit: finishEditRender()
        case .view: finishViewRender()
        case .resize: finishResizeRender()
        case .scheduled: finishScheduledRender()
        }
    }

    /// The frame the ladder can produce **now**, from the biggest rung it has.
    ///
    /// `nil` before the first development of a photo lands: there is nothing honest to draw, and the
    /// canvas keeps the previous picture rather than flashing black. The development that fixes it has
    /// already been queued by `requestDevelopment`.
    private func residentFrame(_ job: RenderJob, reportingFailure: Bool = true) -> FrameResult? {
        guard let rung = ladder.best(identity: job.identity, atOrBelow: job.target) else { return nil }
        do {
            // `baseIdentity`, not `job.identity`: `makeFrame` appends the document's decode inputs
            // itself, and this is the same derivation the job's `identity` uses — so the rung this
            // frame looks up is the rung the arrival was stored under.
            let frame = try makeFrame(url: job.url, cacheIdentity: job.baseIdentity,
                                      viewport: job.viewport, decodeScale: rung.scale,
                                      edit: job.edit, state: job.state, mode: job.mode,
                                      fitScale: job.fitScale,
                                      hashPixels: hashesFrames, resolve: .residentOnly,
                                      targetScale: job.target,
                                      // 333 — the render queue reads the job and nothing else.
                                      canvasRole: job.canvasRole,
                                      cropIsActive: job.cropIsActive,
                                      editRevision: job.editRevision,
                                      highlightWarning: job.highlightWarning)
            decodeMilliseconds = rung.milliseconds
            return frame
        } catch {
            // A deferred measurement (Q30) is not a frame the user asked for: it must not put "no
            // decoded rung" in the status strip when it loses a race with a photo switch.
            if reportingFailure { lastPresentError = "\(error)" }
            return nil
        }
    }

    /// Ask the decode queue for every rung the camera needs and the ladder does not have. Since
    /// 571-A a plan is always the single full rung.
    ///
    /// The queue dedupes by `(photo, rung)`, so twenty pans during one development cost **one** decode
    /// and twenty deliveries; `rungArrived` then ignores the duplicates because the rung is resident.
    private func requestDevelopment(_ plan: DecodeLadderPlan, job: RenderJob) {
        // 539 — the full rung already resident is the prewarm being reused; no request is made at all.
        if ladder.resident(identity: job.identity, scale: job.target) != nil {
            noteV9PrewarmReuse(identity: job.identity, scale: job.target)
        }
        for scale in plan.rungs where ladder.resident(identity: job.identity, scale: scale) == nil {
            // 067: counted where the request is made, not where the queue accepts it — a joined
            // request is still a request, and "twelve resizes, no decode storm" needs the number that
            // a dedupe would hide.
            decodeRequests += 1
            let outcome = decodeQueue.request(identity: job.identity, scale: scale,
                                              generation: job.generation,
                                              work: { try Self.develop(url: job.url,
                                                                       scale: scale,
                                                                       inputs: job.edit.decodeInputs) },
                                              completion: { [weak self] result, generation in
                guard let self else { return }
                DispatchQueue.main.async {
                    self.rungArrived(result, identity: job.identity, generation: generation,
                                     url: job.url)
                }
            })
            // 539 — a request that joined the background warm is the first frame reusing it.
            if outcome == .coalesced {
                noteV9PrewarmReuse(identity: job.identity, scale: scale)
            }
        }
    }

    /// A development landed. The **only** way a rung enters the ladder in the loupe, which is what
    /// makes "one replacement frame per rung" a property of this function instead of a hope.
    ///
    /// Three rules, in order:
    ///  1. **Another photo's buffer is dropped outright.** Storing it would evict the rungs of the
    ///     photo on screen (`DecodeLadder.store` clears on a new identity) — the old single-slot
    ///     eviction bug, one queue later.
    ///  2. **A rung that is already resident is not news.** Two pans can join one development; only
    ///     the first arrival may repaint.
    ///  3. **A stale generation caches the buffer and asks for one frame at the current camera.**
    ///     The buffer is this photo's and was paid for, so it lands in the ladder; the *frame* it was
    ///     meant for is gone, so its pixels are never painted — but a request is made, because
    ///     otherwise nothing would ever paint it (2026-10-26: a photo opened while the display was
    ///     settling stayed black until the user touched the camera, and a full rung could land behind
    ///     a preview that stayed on screen).
    private func rungArrived(_ result: Result<DecodeRung, Error>, identity: String,
                             generation gen: Int, url: URL) {
        let isCurrentFrame = gen == generation
        switch result {
        case .failure(let error):
            if isCurrentFrame { lastPresentError = "\(error)" }
            // 463 — the second trigger. The stat can miss (the file was deleted after the switch)
            // or be skipped (an offline root); the driver saying "there is no file at this URL" is
            // still the truth, so the row is flagged and the banner comes up.
            if !FileManager.default.fileExists(atPath: url.path) {
                session?.markMissingAfterDecodeFailure(url: url)
            }
        case .success(let rung):
            guard isCurrentPhoto(identity) else {
                staleRungDrops += 1
                return
            }
            if ladder.resident(identity: identity, scale: rung.scale) != nil { return }
            ladder.store(rung, identity: identity)
            rungArrivals += 1
            guard isCurrentFrame else {
                staleRungDrops += 1
                // The *frame* this development was started for is gone, so its pixels are not painted
                // (rule 3). But the **buffer** is this photo's and the current camera needs it: ask
                // for a frame at the camera that is on screen now, which will find the rung resident
                // and paint it. Without this, a photo opened while the display was still settling (the
                // headroom re-read bumps the generation twice on the way into the loupe) left the
                // canvas black until the user touched the camera — the reported "得缩放一下才出来".
                requestViewportRender(cacheable: true)
                return
            }
            // Exactly one replacement: this render finds the rung resident and asks for nothing.
            requestViewportRender(cacheable: true)
        }
    }

    /// Is `identity` the photo this loupe is showing *now*?
    ///
    /// A rung identity, not a photo identity: it carries the document's decode inputs, so a rung
    /// developed for an older white balance is not the current picture (派单 011 A).
    private func isCurrentPhoto(_ identity: String) -> Bool {
        if let source = frameSource {
            return source.edit.decodeInputs.appending(to: source.identity) == identity
        }
        guard let asset = session?.anchorAsset else { return false }
        return currentRungIdentity(asset) == identity
    }

    /// Stop paying for a picture nobody is looking at: leaving the loupe, or switching to another
    /// photo, drops the queued developments and refuses the delivery of one already running.
    ///
    /// Bumping the generation is the whole mechanism — every arrival and every frame compares against
    /// it — so a cancelled photo cannot paint over its successor even when ImageIO is already busy
    /// with it and cannot be aborted.
    public func cancelPendingFrames() {
        generation += 1
        // 448 ④ — the queued 自动 click belongs to the photo (and the loupe) that is going away. A
        // switch or leaving the module must not let the new photo's full frame run the old click.
        clearPendingAuto()
        // P1b — the document this graph was feeding is going away (leaving the loupe, another module,
        // another photo), so its idle textures are for a canvas no frame will ask for. Trimmed on the
        // render queue because the pool belongs to that queue; a queued frame still runs unchanged.
        reclaimIdleTextures()
        // 037 ②: the low-resolution whole picture belongs to the photo going away. Released here (and
        // not re-rendered) — the next pointer entry on the new photo generates its own. The histogram's
        // snapshot goes with it, so a background measurement can never read the old photo's picture.
        invalidateBackdrop()
        // 派单 031: a pending detail settle belongs to the photo that is going away; firing it at the
        // next one would develop a 60 MP frame nobody asked for.
        detailSettle?.cancel()
        detailSettle = nil
        detailGesturing = false
        detailSettleIsPresenting = false
        // 143b: a preview belongs to the photo and the buffer it was rendered from. Switching the
        // picture (or leaving the loupe) must not let a queued preview render paint the new one;
        // the inspector's badge goes with it.
        if whiteBalancePreview != nil {
            invalidateWhiteBalancePreviewRender()
            finishWhiteBalancePreview()
        }
        // Nothing that was in flight belongs to the camera that is now on screen: a bridge would
        // carry the old picture over the new one.
        cancelZoomBridge()
        // The pointer's reading is a pixel of the picture that is going away: clear the row rather
        // than let it keep reporting a brightness nobody is looking at.
        pointerExited()
        viewPending = false
        editPending = false
        // 323: a scheduled frame waiting for the slot belongs to the photo going away too. The
        // running one finishes and releases the flag; this one would only render to be dropped.
        pendingScheduledJob = nil
        // 428 — a measurement belongs to the picture it was measured for, but **the cache does not**:
        // every entry is keyed by the document + recipe (`store(histogram:for:)`,
        // `Histogram.cacheKey`: rung identity + edit digest + bins + ceiling), so another photo's
        // entry can never be read for this one. Only the de-dupe key has to go, otherwise the new
        // picture's first frame would match a stale key and publish nothing.
        histogramLock.lock()
        histogramFrameKey = nil
        // 045: the background whole-picture measurement goes with it. A request nobody will read any
        // more is dropped, an outcome already in flight is refused (its key can no longer be the
        // newest), and the measurement graph — one full-scale buffer — is released with the photo.
        picturePending = nil
        // 065: a re-arm that was waiting for the previous photo's graph is not this photo's entry.
        backdropWanted = false
        pictureLatestKey = nil
        pictureArmedKey = nil
        pictureGraph = nil
        pictureGraphIdentity = nil
        histogramLock.unlock()
        histogramMeasuredKey = nil
        lastFrameState = nil
        let identity = frameSource.map({ $0.edit.decodeInputs.appending(to: $0.identity) })
            ?? session?.anchorAsset.map({ currentRungIdentity($0) })
        // 539 — entering the warmed photo must **join** its background development, not cancel it,
        // while any other photo (or leaving the loupe) makes it give way. `giveWayToV9Prewarm`
        // decides; the ordinary cancel below then handles every non-prewarm development as before.
        giveWayToV9Prewarm(incoming: identity, leaving: session?.mode != .loupe)
        if let identity, !isV9PrewarmActive(identity) {
            decodeQueue.cancel(identity: identity)
        }
        // 258 — a switch keeps the matte cover (the new photo has not presented yet); leaving the
        // loupe, or having no photo at all, ends it. The stand-in goes with it so it can never be the
        // thing the grid comes back to.
        if session?.mode != .loupe || session?.anchorAsset == nil {
            canvasView.endPhotoSwitchCover()
            canvasView.hideFirstFramePlaceholder()
            presentation.show(.empty, reason: "teardown")
            firstFramePlaceholderToken?.cancel()
            firstFramePlaceholderToken = nil
            firstFramePlaceholderPhoto = nil
            // 434 — leaving the loupe (the harness names its photo through `frameSource`, so this is
            // the app's path) releases the window canvas cache: it belongs to the open loupe, and a
            // return is a new session's first look.
            if frameSource == nil {
                canvasFrameCache.cleanup()
                lastCanvasCachePresentedKey = nil
            }
        }
    }

    /// 584 — the diagnostics the bench and the lifecycle acceptance read.
    ///
    /// `heldGraphBytesBySlot` is the current frame graph's own accounting (source pass, GMW memos,
    /// stage cache, atlas, pool, scratch); `liveRenderGraphCount` is the process-wide count. Both are
    /// read-only and cheap; neither allocates or renders.
    public var heldGraphBytesBySlot: [String: Int] { frameState.graph?.heldBytesBySlot ?? [:] }
    public var liveRenderGraphCount: Int { RenderGraph.liveGraphCount }
    public var peakLiveRenderGraphCount: Int { RenderGraph.peakLiveGraphCount }
    public var textureAllocatedBytes: Int { frameState.graph?.textureAllocatedBytes ?? 0 }

    /// P1b — give this graph's **idle** textures back to the device.
    ///
    /// The idle list exists for one reason: the next frame of the same canvas reuses a texture instead
    /// of paying `makeTexture`. When the picture is going away (leaving the loupe, another module,
    /// another photo, the document closed) there is no next frame, so the list is pure footprint — a
    /// 60 Mpx canvas makes each entry 483 MB.
    ///
    /// On the render queue, because the pool is that queue's (`TexturePool` is a plain dictionary; see
    /// the note above `pictureMeasurementGraph`). Trimming only drops idle textures, so a frame that
    /// is already queued renders exactly as it would have.
    ///
    /// `completion` runs on main **after** the trim (a test's handle on "it has happened"; the app
    /// passes nothing).
    public func reclaimIdleTextures(completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            let bytes = self?.frameState.graph?.releaseIdleTextures() ?? 0
            guard let self else { return }
            if bytes > 0 { self.reclaimedIdleTextureBytes += bytes }
            if let completion { DispatchQueue.main.async(execute: completion) }
        }
    }

    /// Bytes `reclaimIdleTextures()` has handed back over this controller's life — the number
    /// `LoupeTextureReclaimTests` reads, so "the pool is empty after the photo went away" is an
    /// assertion and not a claim.
    public private(set) var reclaimedIdleTextureBytes = 0

    /// The photo every piece of the loupe's in-flight work belongs to, as `backdropPhotoKey` spells it
    /// (`contentHash|assetID`, or a frame source's identity in the harness).
    private var renderedPhoto: String?

    /// 065: **the** photo-switch path, whichever way the photo is named — `frameSource` in the tests
    /// and the bench, the session's anchored asset in the app.
    ///
    /// A different photo is not a different document: nothing made for the old picture may reach the
    /// new one, and `cancelPendingFrames` is already the function that says so in one place — it bumps
    /// the generation (a development or a frame in flight can no longer land), releases the
    /// low-resolution backdrop **and the histogram's snapshot of it**, ends any zoom bridge, and throws
    /// away the frame that bridge was holding.
    ///
    /// All three of those were reachable with the old picture still on screen, which is the user's
    /// 「在放大视图切换照片，背景用的低清渲染图还是上一张的」:
    ///
    ///   · a running bridge keeps compositing the old frame texture (and, through it, the old
    ///     backdrop) at whatever scale the eye was looking at, and `finishZoomBridge` presents the
    ///     frame it was holding — the last photo, drawn after the switch;
    ///   · the histogram's whole-picture snapshot is gated on a **digest of the `EditModel`** and the
    ///     digest does not contain the photo, so an untouched document hands the histogram thread the
    ///     previous picture's pixels the moment the photo changes;
    ///   · a frame or development in flight lands because nothing moved the generation.
    private func notePhotoIdentity(_ identity: String?) {
        // 600 — the identity may already have moved while the grid was on screen (the first click of
        // the double-click), and that turn's teardown removed the cover. Re-cover the layer's
        // previous drawable before the identity guard can return.
        coverThePreviousPhotoIfNeeded(for: identity)
        guard identity != renderedPhoto else { return }
        renderedPhoto = identity
        // 491 — "already presented this key from the cache" is a fact about **this** photo's stay,
        // not about the session. Leaving it set when the photo changes made a return to a photo
        // that had been a cache hit skip the lookup entirely: the canvas cache held the frame and
        // `hits` did not move, so the user saw the previous photo until a fresh decode landed.
        lastCanvasCachePresentedKey = nil
        // 258 — **the previous photo's pixels leave the layer at this instant.** The canvas is a
        // `CAMetalLayer`, so its last drawable keeps showing A until something replaces it, and the
        // new photo's first real frame is at least one development away. Clearing the controller's
        // ownership alone was not enough: `presentedPhoto` still said A and nothing covered the
        // drawable, so the switch showed A until B's thumbnail (or frame) arrived. Cover it
        // synchronously, drop the old frame's texture and identity, and let 235's stand-in or the
        // first present for B end the cover.
        if clearsPresentedFrameOnPhotoSwitch {
            canvasView.beginPhotoSwitchCover()
            presentedPhoto = nil
            // The texture stays owned by `canvasTexture` until the new photo's present recycles it
            // through the presenter's own completion: the last drawable may still be sampling it on
            // the GPU, and the present path is the one place that knows when that is finished. What
            // must not survive is the *identity* and the geometry a replay would use.
            canvasPicture = nil
            canvasContent = nil
            frozenFrame = nil
            presentation.hold(nil, reason: "gesture")
            // No frame of the *new* photo is on the canvas yet: a resize must ask for one instead of
            // matching the previous photo's canvas.
            //
            // 277 — only the app's session-named switch drops `lastFrame` here. A controller driven
            // through `frameSource` (the switch harness, the bench) names photos explicitly and reads
            // `lastFrame` as "the new photo's first frame has reached the layer"; clearing it made
            // that wait true at the instant of the switch, so the 065 acceptance ran before the
            // first frame and saw neither the regenerated backdrop nor the present that follows it.
            // The canvas is still covered and `presentedPhoto`/`canvasPicture`/`canvasContent` are
            // still dropped on both paths, so the previous photo is never shown either way.
            if frameSource == nil { lastFrame = nil }
        }
        // A picker is aimed at one picture; a different one is a cancellation, like the crop frame.
        if isEyedropperArmed { cancelEyedropper() }
        cancelPendingFrames()
        // 457 — 「切到已测过的照片」 publishes **at the switch**, before the new photo's first frame
        // exists. The key is the canonical one (`…-s1.0`), so an entry measured by another visit (or
        // another launch) is a hit even though the ladder holds nothing of this photo yet. A miss
        // leaves the card empty rather than the previous photo's numbers: the first frame that can
        // measure will fill it.
        let switchEdit = frameSource?.edit ?? session?.edit ?? .neutral
        if let identity {
            publishHistogramIfCached(forPhoto: identity, edit: switchEdit)
        } else {
            lastHistogram = nil
            histogramMeasuredKey = nil
            session?.recordHistogram(nil)
        }
        // 065b: 「低清照片渲染在切换/打开照片的一瞬间就要完成并且换进来」. The ask is armed here, at the
        // instant the photo changes, and **served by the first frame of that photo** — the render queue
        // is serial, so nothing this asks for can be queued in front of the frame the user is waiting
        // for. The old gate (a pointer entry once the document was dirty) survives for edits; it is no
        // longer what decides whether an opened photo has a bottom image at all.
        backdropWanted = true
        let now = CACurrentMediaTime()
        photoSwitchTime = now
        backdropWantedAt = now
        awaitingFirstFrameContent = true
        // 235: on a cold start the first frame is still a full development away, so the canvas would
        // be the matte alone. Put the photo's already-cached thumbnail up **now** — same photo, same
        // aspect — and let the first `present` replace it. This is the same instant an open/switch is
        // noticed, so there is no second path that could disagree about which photo is on screen.
        armFirstFramePlaceholder()
    }

    /// 600 — cover the layer's previous drawable when the photo identity did **not** move in this
    /// pass.
    ///
    /// A selection in the grid moves `anchorID` while the module is on screen. `notePhotoIdentity`
    /// clears the ownership then, but `cancelPendingFrames`' teardown (the grid is not the loupe)
    /// removes the cover in the same turn. Entering the loupe afterwards reaches `scheduleRender`
    /// with `renderedPhoto` already equal to the new photo, so the ordinary identity guard returns
    /// without covering anything — and the `CAMetalLayer` keeps showing the previous photo until the
    /// new photo's first present. The invariant is about the **layer**, not the identity: a drawable
    /// is still owned by `canvasTexture` and it is not this photo's frame (`presentedPhoto`). Cover
    /// it again; the first present for this photo (or leaving the loupe) ends it.
    private func coverThePreviousPhotoIfNeeded(for identity: String?) {
        guard clearsPresentedFrameOnPhotoSwitch, !Self.keepsThePreviousFrameOnSwitch else { return }
        guard canvasTexture != nil, presentedPhoto != identity else { return }
        canvasView.beginPhotoSwitchCover()
    }

    /// 235 — the picture between 「enter the editor」 and the first real frame.
    ///
    /// `065b` made the *low-resolution whole picture* start at the open, but that render is served by
    /// the first frame (it needs the frame graph), so it cannot cover the cold start: before the first
    /// frame there is nothing at all. The grid and filmstrip already have a thumbnail for this photo,
    /// so this reads that cache synchronously (a few ms, once per open) and draws it aspect-fit.
    ///
    /// Two rules keep it a stand-in rather than a second picture path:
    ///   · it never generates a thumbnail ahead of the frame — cache hit or an `onScreen` request that
    ///     the grid would have made anyway, never a synchronous render;
    ///   · the first `present` for this photo takes it down, so it can never outlive the real frame.
    private func armFirstFramePlaceholder() {
        guard armsColdStartPlaceholder else { return }
        // Only the module that is actually on screen: a selection in the grid must not decode a
        // thumbnail for a canvas nobody is looking at.
        guard session?.mode == .loupe else { return }
        // The tests and the bench name their photo through `frameSource`; this stand-in is the
        // catalog path (grid/filmstrip thumbnails keyed by an `Asset`).
        guard frameSource == nil, let session, let asset = session.anchorAsset else { return }
        standinArmCalls += 1
        // 463 — a missing file has no picture to stand in for. The cached 1920 JPEG is exactly what
        // the user mistook for a healthy photo; the banner is the honest answer instead.
        guard !asset.isMissing else {
            if firstFramePlaceholderPhoto != nil {
                firstFramePlaceholderToken?.cancel()
                firstFramePlaceholderToken = nil
                canvasView.hideFirstFramePlaceholder()
                firstFramePlaceholderPhoto = nil
            }
            return
        }
        let identity = ladderIdentity(asset)
        // A frame for this photo is already on the layer, or the stand-in is already up/on its way.
        //
        // 533 — **the guard asks whose frame it is.** A frame of the *previous* photo is exactly the
        // picture the switch must not keep showing (`clearsPresentedFrameOnPhotoSwitch` drops the
        // ownership, but the layer's last drawable and `presentation` still name it until the cover
        // and the first present). Treating "a frame exists" as idempotence — the pre-fix shape, kept
        // behind `armStandInIdempotentGuardIgnoresPhoto` — is what left the canvas on the matte after
        // a switch whose window-cache entry had been lost to a zoom/pan.
        guard !frameOnCanvasClaims(identity) else {
            standinArmSkips += 1
            return
        }
        if firstFramePlaceholderPhoto == identity,
           canvasView.isShowingFirstFramePlaceholder || firstFramePlaceholderToken != nil {
            standinArmReuses += 1
            return
        }
        // A new photo invalidates the previous stand-in immediately; the old completion is guarded by
        // `firstFramePlaceholderPhoto`.
        firstFramePlaceholderToken?.cancel()
        firstFramePlaceholderToken = nil
        firstFramePlaceholderPhoto = identity
        firstFramePlaceholderPixelSize = nil
        firstFramePlaceholderOrientation = nil
        canvasView.hideFirstFramePlaceholder()
        standinWithdraws += 1
        presentation.show(.empty, reason: "standin withdrawn")
        let started = CACurrentMediaTime()
        guard let cache = session.thumbnailCache else { return }
        let provider = ThumbnailProvider.shared(for: cache)
        // 533 — read first, ask after: when the photo's 1920 file is on disk the stand-in *is* the
        // HD picture and a warm would be a 60 MP render for nothing (and on a switch-heavy session,
        // one per switch). The ask still happens before the **fallback** request below, so a cold
        // switch overlaps the 1920 render with the 512 preview it is about to ask for.
        let exact = provider.cachedCanvasPlaceholder(for: asset, document: session.edit)
        var image = exact
        // The exact-key read may itself have fallen back to a 1024/512 legacy preview while the
        // photo's 1920 file sits under another document's key; the 1920 is the picture the stand-in
        // promises (308/311), so it wins over the smaller preview.
        if image == nil || max(image!.width, image!.height) < ThumbSpec.hdJPEG.longEdge {
            if let hd = cachedHDStandIn(for: asset) {
                image = hd
                standinHDRecoveries += 1
            }
        }
        if let image {
            installFirstFramePlaceholder(image, photo: identity, startedAt: started)
            // 344 — 1920 is the stand-in's **stable** size (308/311). A photo that has never been
            // rendered at the document it opens with has no HD file yet, so the read above fell back
            // to the 1024 preview; that fallback is transient only if someone asks for the 1920, and
            // on a plain 切图 nobody does (`warmAnchorHDPreview` used to be called only by a commit).
            // `upgradeStandIn` is a no-op once the image is already the HD size.
            upgradeStandIn(photo: identity, startedAt: started, image: image)
            return
        }
        standinCacheMisses += 1
        // A photo with no picture in any cache: ask for the 1920 file now, before the cheap preview,
        // so the two renders can overlap (`upgradeStandIn(nil)` is the un-sized ask).
        upgradeStandIn(photo: identity, startedAt: started, image: nil)
        // Cache is cold (a library's first scan): ask for the cheap embedded preview. It shares the
        // grid's service, so this is an `onScreen` request, not a competing decode of its own. A row
        // with a handful of bytes cannot carry a preview (the fixture libraries use such rows), so it
        // asks for nothing rather than queueing a decode that can only fail.
        guard asset.size > 1024, let url = session.fileURL(for: asset) else {
            standinFallbackRefusals += 1
            return
        }
        let tier = ThumbnailProvider.effectiveTier(requested: .t1024, ext: asset.ext).tier
        standinFallbackRequests += 1
        firstFramePlaceholderToken = provider.request(index: 0, asset: asset, fileURL: url,
                                                      document: session.edit, tier: tier,
                                                      spec: .legacy, priority: .onScreen) {
            [weak self] _, _, image in
            guard let self else { return }
            if self.firstFramePlaceholderPhoto == identity { self.firstFramePlaceholderToken = nil }
            guard let image else { return }
            self.installFirstFramePlaceholder(image, photo: identity, startedAt: started)
            // 344/533 — the cheap preview is a transient: keep the 1920 ask attached to it as well,
            // in case the first (un-sized) warm was coalesced or refused.
            self.upgradeStandIn(photo: identity, startedAt: started, image: image)
        }
    }

    /// **344 reverse gate — never false in the app.** With it off, a 1024 fallback stays on the canvas
    /// for the whole development (the pre-344 behaviour), which is what 验收 ④ must catch.
    nonisolated(unsafe) static var armsColdStartUpgrade = true

    /// **591 reverse gate — never false in the app.** With it off, `installFirstFramePlaceholder`
    /// keeps the pre-591 veto ("this photo already owns the canvas" without asking **which
    /// document**), so a stand-in is never installed over the frame a transform commit just
    /// superseded — the reported 「应用引导线后 1920 不生效，缩放没有过渡」. The test turns it off to
    /// prove its install assertion can go red, then restores it.
    nonisolated(unsafe) static var installsStandInAfterCommit = true

    /// **533 reverse gate — never true in the app.** The pre-fix idempotent guard treated a photo
    /// switch as "the same photo" (it was written for a re-arm, not for a switch), so the stand-in
    /// was never even looked for and the canvas stayed the background colour for the whole
    /// development. With this on, `CanvasStandInAfterCacheLoss533Tests` ① must go red.
    nonisolated(unsafe) static var armStandInIdempotentGuardIgnoresPhoto = false

    /// 344 — the stand-in's 1024 fallback is a **transient**, not the answer.
    ///
    /// Called with the image the cache-only read produced. When it is already the HD family's own
    /// size (1920 long edge) there is nothing to do; otherwise this asks for the 1920 file under the
    /// document on screen and re-installs the stand-in when the warm lands, so the picture behind the
    /// development is the resolution 308/311 promised. Bounded by the two rules the stand-in already
    /// obeys: the photo must still be the one on screen, and a presented frame takes it down first
    /// (`installFirstFramePlaceholder` refuses after `presentedPhoto == photo`).
    private func upgradeStandIn(photo: String, startedAt: CFTimeInterval, image: CGImage?) {
        guard Self.armsColdStartUpgrade else { return }
        if let image {
            let size = ImageSize(width: image.width, height: image.height)
            if max(size.width, size.height) >= ThumbSpec.hdJPEG.longEdge { return }
        }
        guard let session, let asset = session.anchorAsset,
              let cache = session.thumbnailCache else { return }
        let provider = ThumbnailProvider.shared(for: cache)
        let document = session.edit
        provider.warmHDPreview(for: asset, fileURL: session.fileURL(for: asset),
                               document: document) { [weak self] in
            // 533 — `installFirstFramePlaceholder` decides whether the stand-in is still owed (this
            // photo's frame must be *on the canvas*, not merely named by a present).
            guard let self, self.firstFramePlaceholderPhoto == photo else { return }
            guard let upgraded = provider.cachedCanvasPlaceholder(for: asset, document: document)
            else { return }
            self.installFirstFramePlaceholder(upgraded, photo: photo, startedAt: startedAt)
        }
    }

    // MARK: - 311: warm the stand-in for the document that is open now

    /// Ask the shared provider for the anchor photo's HD thumbnail under its **current** document,
    /// and put it on the canvas as the stand-in when it lands.
    ///
    /// The stand-in `armFirstFramePlaceholder` installs is cache-only on purpose (generating one
    /// there would put a decode in front of the frame the user is waiting for). After a transform
    /// commit the key moves and that cache is empty, so the loupe showed the matte until some other
    /// surface re-rendered the photo. This is the "render it now" call — asynchronous, summary-only
    /// (no decode, no memory entry), deduped and cancellable inside the provider.
    ///
    /// **591** — this is also the one commit door. Every caller (the crop finish, the workspace's
    /// edit observer) reaches `installStandInForCurrentDocument`, so "a commit wakes the warm" and
    /// "the canvas gets the new document's 1920 picture" cannot drift into two trigger chains. While
    /// 裁切 mode is open the file is warmed but not installed: the canvas there is the full-frame
    /// draft, not the committed crop (the exit door installs it).
    func warmAnchorHDPreview() {
        installStandInForCurrentDocument()
    }

    /// The settled-edit window for the 591 install gate. The workspace already coalesces its own HD
    /// warm behind one 0.25 s window; this is the same window for the loupe's own observer, so a
    /// slider drag asks for the stand-in once (the last document) instead of once per tick.
    private var standInInstallGeneration = 0

    private func scheduleStandInInstallAfterEdit() {
        standInInstallGeneration &+= 1
        let generation = standInInstallGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.standInInstallGeneration == generation,
                  self.session?.mode == .loupe else { return }
            self.installStandInForCurrentDocument()
        }
    }

    /// 591 — **the missing gate**: after a document write, the canvas may still be carrying the
    /// *previous* document's real frame. Its pixels are honest (that is what 583's texture bridge
    /// refuses to animate), but there is nothing for the stand-in bridge to carry either, so a stop
    /// change is a hard cut. Read the **exact key** of `session.edit` and install it over whatever is
    /// on the canvas; when the file is not on disk yet, attach "install it when it lands".
    ///
    /// Idempotence is keyed by `(photo, document digest)` and the photo bookkeeping is the stand-in's
    /// existing one (`firstFramePlaceholderPhoto`): a switch, or a real frame presenting, invalidates
    /// a callback exactly as it invalidates the cold-start arm.
    func installStandInForCurrentDocument() {
        guard frameSource == nil, let session, session.mode == .loupe,
              let asset = session.anchorAsset, !asset.isMissing,
              let cache = session.thumbnailCache else { return }
        let document = session.edit
        let provider = ThumbnailProvider.shared(for: cache)
        let key = ThumbnailProvider.hdJPEGKey(for: asset, document: document)
        // 088 — while 裁切 mode owns the canvas the picture is the **full-frame draft**, and the
        // stand-in's key is the committed document (its crop). Installing it now would slide a
        // differently-cropped picture under the frame. Keep the 311 warm; `finishCropTool` installs.
        if cropTool.isActive {
            provider.warmHDPreview(for: asset, fileURL: session.fileURL(for: asset),
                                   document: document)
            return
        }
        let photo = ladderIdentity(asset)
        if firstFramePlaceholderPhoto == photo,
           firstFramePlaceholderDocumentDigest == key.digest,
           canvasView.isShowingFirstFramePlaceholder {
            return
        }
        let docDigest = CanvasFrameCache.pixelEditDigest(document)
        let started = CACurrentMediaTime()
        if let image = exactStandInImage(key: key, cache: cache) {
            installCurrentDocumentStandIn(image, photo: photo, keyDigest: key.digest,
                                          startedAt: started)
            return
        }
        // The photo's stand-in is now owed for **this** document: the existing photo bookkeeping is
        // what makes a switch (or a real present) invalidate this callback.
        let hadStandInForAnotherDocument = firstFramePlaceholderPhoto == photo
        firstFramePlaceholderToken?.cancel()
        firstFramePlaceholderToken = nil
        firstFramePlaceholderPhoto = photo
        if !hadStandInForAnotherDocument { firstFramePlaceholderDocumentDigest = nil }
        let requested = provider.warmHDPreview(for: asset,
                                               fileURL: session.fileURL(for: asset),
                                               document: document) { [weak self] in
            guard let self else { return }
            // Both halves of "this is still the request the commit made": whose photo, which document.
            guard self.firstFramePlaceholderPhoto == photo,
                  let session = self.session, session.mode == .loupe,
                  let current = session.anchorAsset,
                  self.ladderIdentity(current) == photo,
                  CanvasFrameCache.pixelEditDigest(session.edit) == docDigest,
                  let cache = session.thumbnailCache,
                  let image = self.exactStandInImage(key: key, cache: cache) else { return }
            self.installCurrentDocumentStandIn(image, photo: photo, keyDigest: key.digest,
                                               startedAt: started)
        }
        // The provider may dedupe a warm that was already running (the workspace's observer woke it
        // first). Its callbacks now join that request; this second read only covers the race where
        // the file landed between the read above and the ask.
        if !requested, let image = exactStandInImage(key: key, cache: cache) {
            installCurrentDocumentStandIn(image, photo: photo, keyDigest: key.digest,
                                          startedAt: started)
        }
    }

    /// The exact-key read `installStandInForCurrentDocument` promises: **no fallback rung**. A 1024
    /// preview under the same photo belongs to the cold-start path, not to "the committed document's
    /// 1920 picture" this gate is about.
    private func exactStandInImage(key: ThumbKey, cache: ThumbnailCache) -> CGImage? {
        guard cache.exists(key), let data = cache.data(for: key) else { return nil }
        return ThumbnailProvider.decodeHDForPlaceholder(data)
    }

    private func installCurrentDocumentStandIn(_ image: CGImage, photo: String, keyDigest: String,
                                               startedAt: CFTimeInterval) {
        guard firstFramePlaceholderPhoto == photo else {
            standinRefusedForOtherPhoto += 1
            return
        }
        if firstFramePlaceholderDocumentDigest == keyDigest,
           canvasView.isShowingFirstFramePlaceholder {
            return
        }
        installFirstFramePlaceholder(image, photo: photo, startedAt: startedAt)
    }

    /// 533 — **whose** frame the layer is carrying, for the arming decision.
    ///
    /// The shipped answer is "`presentedPhoto == identity`": a frame of this picture owns the layer,
    /// so there is nothing to stand in for. The reverse gate
    /// (`armStandInIdempotentGuardIgnoresPhoto`) is the pre-fix answer the user hit: *any* frame on
    /// the canvas satisfies the guard, so a switch inherits the previous photo's idempotence and its
    /// stand-in is never armed.
    private func frameOnCanvasClaims(_ identity: String) -> Bool {
        if Self.armStandInIdempotentGuardIgnoresPhoto {
            // The pre-fix answer: **a picture is on the canvas**, never mind whose.
            return presentedPhoto != nil || !canvasHasNoFramePixels
        }
        return presentedPhoto == identity
    }

    /// 591 — the frame on the canvas and the document the session holds now render the same pixels.
    /// The comparison is the same digest 583's texture bridge uses, so the two doors agree on
    /// "different document" and a crop/straighten change inside one document still counts as the
    /// same picture.
    private func frameOnCanvasIsCurrentDocument() -> Bool {
        guard let frame = lastFrame, let document = session?.edit else { return false }
        return CanvasFrameCache.pixelEditDigest(frame.edit)
            == CanvasFrameCache.pixelEditDigest(document)
    }

    /// `true` when the layer has no picture of its own — only the matte, or a stand-in. Both
    /// `.frame` and `.lowRes` mean real pixels were presented (a backdrop is adopted **behind** the
    /// frame), so they count as "a picture is on the canvas" for the guards above.
    private var canvasHasNoFramePixels: Bool {
        switch presentation.content {
        case .empty, .placeholder: return true
        case .frame, .lowRes: return false
        }
    }

    /// 533 — the photo's **one** 1920 HD JPEG, whatever document it was rendered under.
    ///
    /// `cachedCanvasPlaceholder` asks for the key of the document on screen, and since 308 the three
    /// browsers write the HD family instead of legacy previews, so the old 1024/512 ladder is empty
    /// in a current library. The HD tree is sharded by **content hash** (`thumbs/hd/<ch0..2>/<ch2..4>/`),
    /// so every document of one photo sits in one directory; a photo whose document moved (an edit
    /// whose warm has not landed, a switch right after one) still has its 1920 picture there. This
    /// reads it cache-only — one `readdir` and one decode, never a render — so the switch shows the
    /// picture instead of the matte. The first real frame replaces it as usual.
    ///
    /// The file is the *photo's*, not the document's: a stand-in does not claim the unsaved document,
    /// and `warmHDPreview` (already asked above) puts the current document's file in place next.
    private func cachedHDStandIn(for asset: Asset) -> CGImage? {
        guard let cache = session?.thumbnailCache else { return nil }
        let dir = cache.root
            .appendingPathComponent(ThumbNamespace.hd, isDirectory: true)
            .appendingPathComponent(String(asset.contentHash.prefix(2)), isDirectory: true)
            .appendingPathComponent(String(asset.contentHash.dropFirst(2).prefix(2)), isDirectory: true)
        let suffix = "." + ThumbSpec.hdJPEG.fileExtension
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else {
            return nil
        }
        let files = names
            .filter { $0.hasSuffix(suffix) && !$0.hasPrefix(".") }
            .map { dir.appendingPathComponent($0) }
            // A content shard is four hex characters, so a real library has shards shared by several
            // photos. The cache tags every HD file with its owner (`ThumbnailCache.store`), and that
            // tag — not the directory — is what says this file is *this* photo's: picking the newest
            // file in a shared shard could stand in with another picture's pixels, the exact class of
            // bug 373 removed.
            .filter { Self.hdOwner(ofFileAt: $0.path) == asset.contentHash }
            .sorted { a, b in
                let ma = (try? FileManager.default.attributesOfItem(atPath: a.path))?[.modificationDate]
                    as? Date ?? .distantPast
                let mb = (try? FileManager.default.attributesOfItem(atPath: b.path))?[.modificationDate]
                    as? Date ?? .distantPast
                return ma > mb
            }
        for file in files {
            guard let data = try? Data(contentsOf: file) else { continue }
            if let image = ThumbnailProvider.decodeHDForPlaceholder(data) { return image }
        }
        return nil
    }

    /// The owner tag `ThumbnailCache.store` writes on every HD file (`com.photons.contentHash`).
    /// Mirrors `ThumbnailCache.hdOwnerAttribute`, which is not public; the on-disk name is the
    /// contract (308's one-file-per-photo prune keys on it too).
    private static func hdOwner(ofFileAt path: String) -> String? {
        let name = "com.photons.contentHash"
        let size = getxattr(path, name, nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size + 1)
        let read = getxattr(path, name, &buffer, size, 0, 0)
        guard read > 0 else { return nil }
        return String(decoding: buffer.prefix(read).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private func installFirstFramePlaceholder(_ image: CGImage, photo: String,
                                              startedAt: CFTimeInterval) {
        // The photo may have moved on while the thumbnail was being read or generated.
        guard firstFramePlaceholderPhoto == photo else {
            standinRefusedForOtherPhoto += 1
            return
        }
        // 533 — refuse only when **this photo's** frame is really on the canvas. A present that
        // claimed the photo but left the canvas empty (a refused drawable, a present that drew
        // nothing) must not be allowed to keep the stand-in down: with no real pixels to look at,
        // the stand-in is the only picture there is.
        //
        // 591 — **whose document** is that frame? After a transform commit the same photo's frame is
        // still the *previous* document's pixels: 583's texture bridge correctly refuses to animate
        // them, and the stand-in that would carry the transition must be allowed to cover them.
        // Only a frame of the document on screen now still vetoes (the pre-591 answer for every
        // same-photo frame is the reverse gate).
        if presentedPhoto == photo, !canvasHasNoFramePixels {
            if !Self.installsStandInAfterCommit || frameOnCanvasIsCurrentDocument() {
                standinRefusedAfterPresented += 1
                return
            }
        }
        standinInstalls += 1
        firstFramePlaceholderToken = nil
        // 591 — remember the **document** this bitmap is of, so "same photo, same key, still up" is
        // the idempotence the commit gate asks (a commit moves the key and must replace it).
        if let session, let asset = session.anchorAsset {
            firstFramePlaceholderDocumentDigest =
                ThumbnailProvider.hdJPEGKey(for: asset, document: session.edit).digest
        }
        stopStandInBridge()      // 新位图接管，旧的那段过渡作废
        // 284 — a legacy preview (and the empty-cache path's generated JPEG) is 8-bit sRGB. Redraw
        // it into Display P3 so every stand-in bitmap is in the same space as the HD cache; the
        // EDR surface would colour-manage it anyway, but keeping the bitmap honest is what the
        // acceptance can count.
        let placeholder = image.bitsPerComponent == 16
            ? image
            : (ThumbnailProvider.displayP3Image(image) ?? image)
        let pixels = ImageSize(width: placeholder.width, height: placeholder.height)
        firstFramePlaceholderPixelSize = pixels
        canvasView.showFirstFramePlaceholder(placeholder,
                                            contentRect: firstFramePlaceholderContentRect(imageSize: pixels))
        // 2026-11-28（用户口径）：「全尺寸照片未加载时，要出『低清预览』的提示」——画布上此刻是 1920
        // stand-in，状态条加一行说明；真帧上屏时由 `onFirstFramePlaceholderHidden` 撤下。
        statusChip.showsLowResPreview = true
        layoutStatusChip()
        presentation.show(.placeholder(ThumbFrame(photo: photo, pixelSize: pixels)), reason: "standin")
        firstFramePlaceholderMilliseconds = (CACurrentMediaTime() - startedAt) * 1000
    }

    // MARK: - the stand-in's own stop-change animation

    /// 2026-11-27 — `true` 期间画布上是一张随镜头走的 1920 stand-in，没有帧纹理可给 `LoupeZoomBridge`。
    private var standInBridge: (start: CFTimeInterval, from: CGRect, to: CGRect, duration: CFTimeInterval)?
    private var standInBridgeTicker: Timer?
    /// 591 — stand-in bridges that actually took over a stop change. The texture bridge's own
    /// `zoomBridgeArmedCount` must **not** move for the same change (583 refuses the stale frame);
    /// this counter is what the acceptance reads to say the过渡 came from the 1920 picture.
    public private(set) var standInBridgeArmedCount = 0

    /// Animate the stand-in from `old` to `new` over the stop bridge's own 180 ms.
    ///
    /// Returns `true` when the animation took over (the caller then must **not** also snap the rect).
    /// The rect comes from the same `firstFramePlaceholderContentRect`, so the stand-in's start and
    /// end are exactly what a snap would have produced — only the 180 ms in between is new.
    private func startStandInBridge(from old: LoupeViewState, to new: LoupeViewState) -> Bool {
        guard canvasView.firstFramePlaceholderImage != nil else { return false }
        let from = firstFramePlaceholderContentRect(imageSize: firstFramePlaceholderPixelSize, state: old)
        let to = firstFramePlaceholderContentRect(imageSize: firstFramePlaceholderPixelSize, state: new)
        guard from != to else { return false }
        stopStandInBridge()
        standInBridgeArmedCount += 1
        standInBridge = (CACurrentMediaTime(), from, to, LoupeZoomBridge.defaultDuration)
        let timer = Timer(timeInterval: Self.zoomBridgeInterval, repeats: true) { [weak self] _ in
            self?.tickStandInBridge()
        }
        timer.tolerance = 0
        RunLoop.main.add(timer, forMode: .common)
        standInBridgeTicker = timer
        tickStandInBridge()
        return true
    }

    /// One tick: smoothstep like the texture bridge's feel, then hand over at `p = 1`.
    private func tickStandInBridge() {
        guard let bridge = standInBridge,
              let image = canvasView.firstFramePlaceholderImage else {
            stopStandInBridge()
            return
        }
        let raw = (CACurrentMediaTime() - bridge.start) / max(bridge.duration, 1e-6)
        let p = min(max(raw, 0), 1)
        let e = p * p * (3 - 2 * p)
        func lerp(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * CGFloat(e) }
        let rect = CGRect(x: lerp(bridge.from.minX, bridge.to.minX),
                          y: lerp(bridge.from.minY, bridge.to.minY),
                          width: lerp(bridge.from.width, bridge.to.width),
                          height: lerp(bridge.from.height, bridge.to.height))
        _ = image                     // 位图不变，只挪框（同上：重装会白一帧）
        canvasView.setFirstFramePlaceholderContentRect(rect)
        if p >= 1 { stopStandInBridge() }
    }

    private func stopStandInBridge() {
        standInBridgeTicker?.invalidate()
        standInBridgeTicker = nil
        standInBridge = nil
    }

    /// 2026-11-27 — 「1:1 还没解出来时，1920 低清图也要能缩放」。
    ///
    /// 装上去那一刻算出的矩形只对那一刻的镜头成立；之后每一次镜头变化（滚轮、捏合、倍率档、
    /// 拖拽平移、双击、⌘=/⌘−）都走 `setViewState`，所以在这里把同一张位图重新铺到新取景上。
    /// 不重新解码、不请求帧 —— 就是一次 `contentRect` 的重算；没有 stand-in 时零成本返回。
    private func repositionFirstFramePlaceholder(state: LoupeViewState) {
        guard canvasView.isShowingFirstFramePlaceholder else { return }
        let rect = firstFramePlaceholderContentRect(imageSize: firstFramePlaceholderPixelSize, state: state)
        // **只挪框，不重装图**：`showFirstFramePlaceholder` 会 `installSurface()` 换一张新图层，
        // 每拖一格都换 = 画布反复空一帧（用户看到的「像素全丢、只剩空白」）。`setContentRect`
        // 只改 frame，图层与已经上传的位图都不动。
        canvasView.setFirstFramePlaceholderContentRect(rect)
    }

    /// 283 — the rectangle the stand-in occupies, in canvas points. It is the **photograph's** rect
    /// on S5, from the one `FrameTransform` the real frame is composed with, and it is deliberately
    /// **not** clamped to the canvas: at 12.5 % the picture is smaller than the window, at 400 % only
    /// its centre is on screen, and in both cases the stand-in must show exactly that (the layer's
    /// own `masksToBounds` is what crops the overflow, not a second geometry).
    ///
    /// 258's 适应 case is the same line: at `fit` the crop's rect *is* the 0.90 content rect, so
    /// existing acceptance keeps its number.
    ///
    /// 290 — before the first ingest the catalog's `width/height` are the **stored** (sensor)
    /// dimensions, which are transposed for EXIF 5…8 while the thumbnail is already upright. The
    /// fallback therefore builds its projection from `placeholderSourceSize(thumbnail:)` (the stored
    /// dimensions after the EXIF swap, or the thumbnail's own aspect when the row has no
    /// orientation). Once `publishIngestedSource` lands, `framing()` is the authority again.
    ///
    /// `imageSize` is only the fallback when the projection is not available yet (no asset
    /// dimensions, no decode): the thumbnail is then treated as the photo's own S1 size, which keeps
    /// its aspect and the current camera instead of collapsing to the canvas' shape.
    private func firstFramePlaceholderContentRect(imageSize: ImageSize? = nil,
                                                  state: LoupeViewState? = nil) -> CGRect {
        let canvas = canvasView.bounds.size
        guard canvas.width > 1, canvas.height > 1 else { return canvasView.bounds }
        let scale = CGFloat(max(1, backingScale))
        let viewport = ImageSize(width: max(1, Int((canvas.width * scale).rounded())),
                                 height: max(1, Int((canvas.height * scale).rounded())))
        let layout: LoupeFraming
        if hasIngestedPlaceholderSource, let current = framing(viewport: viewport) {
            layout = current
        } else if let source = placeholderSourceSize(thumbnail: imageSize) {
            layout = LoupeFraming(viewport: viewport,
                                  decoded: source,
                                  decodeScale: 1,
                                  edit: cropTool.canvasEdit(from: session?.edit ?? .neutral),
                                  fitScale: currentCropWorkspaceFitScale,
                                  fitMargin: fitMarginOverride)
        } else if let current = framing(viewport: viewport) {
            layout = current
        } else {
            return canvasView.bounds
        }
        let pixels = layout.contentRectInS5(of: state ?? viewState)
        return CGRect(x: pixels.minX / scale, y: pixels.minY / scale,
                      width: pixels.width / scale, height: pixels.height / scale)
    }

    /// 290 — whether the photo's **upright** source is already known from a decode or the ingest
    /// publication. Only then may the stand-in defer to `framing()`; before that its stored
    /// dimensions are not the frame the user sees.
    private var hasIngestedPlaceholderSource: Bool {
        guard let asset = session?.anchorAsset else { return false }
        if frameState.image != nil, frameState.identity == backdropPhotoKey { return true }
        return session?.ingestedSourceFrame?.assetID == asset.id
    }

    /// 290 / 436 — the upright source size for the fallback projection.
    ///
    /// **`assets.width/height` are display pixels** since 436: import applies the EXIF quarter turn
    /// (`ImportService`) and schema v7 backfilled every row that had not been swapped. The row is
    /// therefore already the frame the user sees, and applying `ImageOrientation.uprightSize` to it a
    /// second time transposed every portrait shot — the stand-in was laid out as a landscape picture
    /// inside a portrait frame, so a portrait photo opened as "a landscape, truncated, low-res"
    /// (2026-11-19). The row is returned **unchanged**.
    ///
    /// The one case that still needs an inference is a row with **no recorded orientation**: its
    /// dimensions may be stored (sensor) pixels with a quarter turn the catalog never learned. There the
    /// thumbnail's own (already upright) aspect decides *which way up* the picture is, while the stored
    /// magnitude is kept so 100 % and 400 % still use the file's pixel scale rather than the preview's.
    private func placeholderSourceSize(thumbnail: ImageSize?) -> ImageSize? {
        guard let asset = session?.anchorAsset else { return thumbnail }
        guard let width = asset.width, let height = asset.height,
              width > 0, height > 0 else { return thumbnail }
        if placeholderOrientation(for: asset) != nil {
            return ImageSize(width: width, height: height)
        }
        guard let thumbnail else {
            return ImageSize(width: width, height: height)
        }
        let rowIsPortrait = height > width
        let thumbnailIsPortrait = thumbnail.height > thumbnail.width
        return rowIsPortrait == thumbnailIsPortrait
            ? ImageSize(width: width, height: height)
            : ImageSize(width: height, height: width)
    }

    private func placeholderOrientation(for asset: Asset) -> ImageOrientation? {
        if let cached = firstFramePlaceholderOrientation, cached.assetID == asset.id {
            return cached.value
        }
        let value = session?.sourceOrientation(of: asset.id)
        firstFramePlaceholderOrientation = (asset.id, value)
        return value
    }

    /// 283 — the acceptance's seam: the same rectangle the install path uses, for an explicit camera
    /// and/or thumbnail size. Internal so the eight cells can be measured without eight decodes.
    func placeholderContentRectForTesting(state: LoupeViewState? = nil,
                                          imageSize: ImageSize? = nil) -> CGRect {
        firstFramePlaceholderContentRect(imageSize: imageSize, state: state)
    }

    /// 258 — a canvas resize while the stand-in is up re-places it on the same content rect.
    ///
    /// 373 — **the stand-in is only ever placed for the photo it is of.** The photo change reaches the
    /// loupe through a dispatched observation, and AppKit can run a canvas layout in between: the old
    /// (landscape) thumbnail was then re-projected through the new (portrait) photo's upright aspect,
    /// which is exactly the 「先出现被放大成竖幅的横拍照片」 the user reported. When the owner has moved,
    /// withdraw it in this pass — cover first, so the previous drawable never shows — and arm the new
    /// photo's stand-in through the same synchronous, cache-only path the switch uses.
    private func refreshFirstFramePlaceholderGeometry() {
        guard canvasView.isShowingFirstFramePlaceholder else { return }
        if Self.reclaimsStandInOnPhotoChange, let photo = backdropPhotoKey,
           firstFramePlaceholderPhoto != photo, session?.mode == .loupe, frameSource == nil {
            canvasView.beginPhotoSwitchCover()
            canvasView.hideFirstFramePlaceholder()
            firstFramePlaceholderToken?.cancel()
            firstFramePlaceholderToken = nil
            firstFramePlaceholderPhoto = nil
            firstFramePlaceholderPixelSize = nil
            firstFramePlaceholderOrientation = nil
            armFirstFramePlaceholder()
            return
        }
        canvasView.setFirstFramePlaceholderContentRect(
            firstFramePlaceholderContentRect(imageSize: firstFramePlaceholderPixelSize))
    }

    /// **373 reverse gate — never false in the app.** With it off, a layout pass between the photo
    /// change and the observation that re-arms the stand-in re-places the previous photo's bitmap
    /// through the new photo's aspect — the 「被放大成竖幅的横拍照片」. It exists so 验收 ⑥ can turn the
    /// invariant red on purpose.
    nonisolated(unsafe) static var reclaimsStandInOnPhotoChange = true

    /// Developments the queue has run, requests it has folded into one, deliveries it made and
    /// results it dropped. Diagnostics: the pan budget is a timing, the decode *count* is this.
    public var developmentStats: (decodes: Int, coalesced: Int, deliveries: Int, drops: Int) {
        (decodeQueue.decodes, decodeQueue.coalesced, decodeQueue.deliveries, decodeQueue.drops)
    }

    /// The rungs this loupe's ladder has taken delivery of, and how many times each — the
    /// **attributable** decode count.
    ///
    /// `RAWDecoder.decodeCounts()` is process-global and keyed by scale only, so in a suite that runs
    /// every class in one process it also counts a controller from an *earlier* class that was still
    /// developing the same fixture: measured in the gate as `[0.5: 1, 1.0: 2]` while this controller
    /// had developed exactly two rungs. "did the fit ↔ 1:1 switch develop the file again" is a
    /// question about *this* ladder, and every development passes through `store`, so this is the
    /// same fact with an owner on it.
    public var developedRungs: [Float: Int] { ladder.developedRungs }

    /// Block until every queued development has finished — tests and the bench only. The loupe never
    /// waits for one; that is the point of the split.
    @discardableResult
    public func awaitPendingDevelopments(timeout: TimeInterval = 60) -> Bool {
        decodeQueue.waitUntilIdle(timeout: timeout)
    }



    /// With this `false`, a camera change does **not** re-lay-out the crop overlay — the pre-①
    /// behaviour. It exists so the follow tests can show their own assertion going red; nothing in
    /// the app sets it.
    var syncsCropOverlayOnCameraChange = true

    /// With this `false`, the crop overlay is laid out on **frame 0 and at rest only** — the pre-②
    /// behaviour, where an animating stop change left the frame where it was until the target frame
    /// landed. It exists so the follow tests can show their own per-frame assertion going red; nothing
    /// in the app sets it.
    var followsCropOverlayDuringBridge = true

    /// **344 reverse gate — never true in the app.** With it set, the whole-picture key is built from
    /// a keystone-free copy of the document (both halves: the digest *and* the spelled geometry), i.e.
    /// the pre-344 key. A document that grows a keystone then keeps its key, `needsGeneration` is
    /// false, the held texture is served — which is exactly 「应用透视后低清预览还是旧的那张」. It
    /// exists so 验收 ①/② can be turned red on purpose, from a test, without editing the
    /// implementation (the `CropGeometry.pre330SourceSpace` / `RenderKeyChain` discipline).
    nonisolated(unsafe) static var backdropKeyIgnoresPerspective = false

    /// **366 reverse gate — never true in the app.** The same shape, one dimension over: the key is
    /// built from a **full-crop** copy of the document, so the crop is gone from both halves — the
    /// spelled geometry *and* the digest that names the rect. That is what "the fingerprint without
    /// its crop" has to mean for the gate to prove anything: `Histogram.editDigest` hashes the whole
    /// document, so a gate that only dropped `crop=…` from the string would leave the digest moving
    /// and the old texture would still be retired. With it set, a plain crop keeps the previous
    /// key, `needsGeneration` is false and the stale whole picture is served — 验收 ④/① red.
    nonisolated(unsafe) static var backdropKeyIgnoresCrop = false

    /// The source half of a preview backdrop's digest (144). Internal so a test can say what it
    /// expects without re-encoding the whole document.
    static let backdropPreviewMarker = "|source=preview"

    // MARK: - 344 · one door for "the whole picture is for another document now"

    /// The 303 window, applied to the whole picture: **0.25 s, generation-guarded**.
    ///
    /// A slider tick bumps `editRevision` on every mouse move and one whole-picture render is ~35 ms
    /// at 4096 px, so a document write only **arms** the window. A drag therefore renders nothing
    /// (each tick restarts the window), a release renders **once**, and 验收 ⑤ measures exactly
    /// 「≤ 1 个合并窗口 + 一次渲染」. Injected so a test can fire the window by hand instead of sleeping
    /// — the door `EditThumbnailRefresher` opened for the three browsers.
    var lowResRefreshWindow: TimeInterval = 0.25
    var lowResRefreshScheduler: ((TimeInterval, @escaping () -> Void) -> Void) = { delay, action in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
    }
    private var lowResRefreshGeneration = 0
    /// `true` while a window is open and no rebuild has run for it yet.
    private(set) var lowResRefreshArmed = false
    /// Windows that reached `ensureLowResFullFrame` (a drag leaves this at 0, a release moves it by 1).
    private(set) var lowResRefreshRuns = 0

    /// **The** entry point for every document write that moves what the whole picture is *of*:
    /// 裁切应用 (crop apply), 透视 松手/复位, 拉直 提交, ⌘Z / ⇧⌘Z, 粘贴设置, 切图, 换解码版本, 最高亮度.
    ///
    /// One door, so no trigger can be forgotten and no trigger needs its own render call: the caller
    /// says "the document moved" and this decides whether anything is rendered at all (it usually is
    /// not — the window swallows a drag, and a rebuild for the document already cached is a no-op).
    func noteLowResFullFrameStale() {
        guard presenter != nil, autoRenderEnabled else { return }
        lowResRefreshGeneration &+= 1
        let generation = lowResRefreshGeneration
        lowResRefreshArmed = true
        let scheduler = lowResRefreshScheduler
        let delay = lowResRefreshWindow
        scheduler(delay) { [weak self] in self?.closeLowResRefreshWindow(generation) }
    }

    /// The window closed: rebuild **one** generation for the document on screen.
    private func closeLowResRefreshWindow(_ generation: Int) {
        guard generation == lowResRefreshGeneration else { return }  // a later write superseded it
        lowResRefreshArmed = false
        guard presenter != nil, autoRenderEnabled, let key = backdropKey else { return }
        // The whole picture is already this document's, or a generation for this exact source is
        // already on its way: nothing to do (idempotent — a commit that did not move the geometry
        // costs nothing, and a render that is already running is the answer). Without the second
        // half, the command path's immediate rebuild would be cancelled by the edit observer's own
        // window and replaced by a second render.
        if backdrop.key == key || backdrop.inFlight == key { return }
        // The held texture is another document's. Releasing it first is what makes a superseded
        // render refuse to adopt (it carries the old serial) and what keeps `backdropTexture(for:)`
        // from drawing the old picture behind the new frame.
        invalidateBackdrop()
        if ensureLowResFullFrame() {
            lowResRefreshRuns += 1
        } else {
            // A render is still in flight for this photo: `present` serves the wanted one as soon as
            // it lands, so this is one generation, not two.
            backdropWanted = true
        }
    }

    /// ④ — the low-resolution whole picture is made from the **effective** edit, so when that edit
    /// moves (the draft's 拉直 / 裁切 / 翻转 in 裁切 mode) the cached texture is retired instead of
    /// drawn at the old angle. `backdropWanted` hands the replacement to the next landed frame
    /// (`serveWantedBackdrop`), which is the same path an open/photo switch already uses — one render,
    /// not one per slider tick: `ensureLowResFullFrame` refuses while another generation is running and
    /// the key comparison below is what makes a repeat call a no-op.
    ///
    /// 344 — it delegates to the one door above, so the crop overlay's own sync, the ceiling change
    /// and a document commit cannot arm three different paths.
    func noteBackdropKeyMoved() {
        guard presenter != nil else { return }
        guard let key = backdropKey else { return }
        guard backdrop.key != key || backdrop.inFlight != nil else { return }
        noteLowResFullFrameStale()
    }

    /// Release the texture and the histogram's snapshot together (144).
    ///
    /// `BackdropCache.invalidate()` alone leaves `fullPictureBox` pointing at the old texture, which a
    /// background histogram measurement can still read. The digest gate would usually refuse it, but
    /// the box is a second copy of "what the bottom image is" and the two must not disagree.
    func invalidateBackdrop() {
        backdrop.invalidate()
        fullPictureBox.store(nil)
    }

    /// 165: a command (⌘V / ⌘Z / ⇧⌘Z / a history-row jump) moved the document outside the pointer
    /// path. 039's rule for an *edit* is "mark it stale, the next pointer entry pays"; a command is
    /// different — the user is already looking at the result and did not move the pointer — so the
    /// bottom image for the document on screen is rebuilt now, in one generation: the same
    /// `invalidateBackdrop` + `ensureLowResFullFrame` the 344 window runs, with the window closed on
    /// the command's own turn instead of 0.25 s later.
    ///
    /// Only the photo on screen qualifies. A paste onto unopened photos writes their rows and names
    /// them in `assetIDs`; their backdrops do not exist yet and are made when they are opened
    /// (`notePhotoIdentity`), so returning here is what keeps "paste to 5, open 1" from rendering 5.
    private func noteBackdropInvalidation(for assetIDs: Set<String>) {
        guard presenter != nil else { return }
        guard let currentID = session?.loadedEditAssetID ?? session?.anchorAsset?.id,
              assetIDs.contains(currentID) else { return }
        guard let key = backdropKey else { return }
        // A generation for this exact source is already on its way: it is the replacement.
        if backdrop.inFlight == key { return }
        guard backdrop.needsGeneration(for: key) else { return }
        // 165 — a paste / undo / redo / history jump is a **command**, not a slider tick: the user is
        // looking at the result and no pointer entry will come. 344 folded this path into the 0.25 s
        // coalescing window, which put the replacement ~250 ms after the command — past 165's 200 ms
        // contract and, worse, after the edit frame had already retired the old texture. Close the
        // window now: a discrete command has nothing to coalesce. The edit observer's own window (it
        // fires in the same turn) is superseded by this generation bump and becomes a no-op.
        lowResRefreshGeneration &+= 1
        closeLowResRefreshWindow(lowResRefreshGeneration)
    }

    /// 144: a frame landed for another source than the cached backdrop names.
    ///
    /// Returns `true` when a texture was released. It deliberately **does not** render: an edit still
    /// only marks the backdrop dirty (039), and the next pointer entry (or an explicit
    /// `ensureLowResFullFrame`) pays for the new one. A preview turn (143b) is the case that used to
    /// leave the old digest in place: the preview key is `source=preview`, so the settled frame's key
    /// differs even when it names the same pair, and this is where the cache stops claiming it.
    @discardableResult
    private func invalidateBackdropIfSourceMoved() -> Bool {
        guard let key = backdropKey else { return false }
        // A generation for **this** source is already on its way: it will replace whatever is held
        // when it lands, so releasing the cache now would only cancel the right render (a late frame
        // of the previous document must not kill a preview generation that started after it).
        if backdrop.inFlight == key { return false }
        let staleHeld = backdrop.key.map { $0 != key } ?? false
        // A generation that has not landed yet is the same hazard: a preview render started before
        // the release would otherwise be adopted **after** the settled frame and claim its digest.
        let staleInFlight = backdrop.inFlight != nil
        guard staleHeld || staleInFlight else { return false }
        invalidateBackdrop()
        return true
    }

    /// The document on screen as this class sees it (a frame source names its own document).
    var currentEdit: EditModel? {
        if let source = frameSource { return source.edit }
        return session?.edit
    }

    /// Start the one render. Shared by the pointer-entry gate and the explicit request below, so the
    /// two cannot disagree about the key or about what a generation is.
    ///
    /// 344 — the job is the **canvas job**, not a second assembly: `template` carries every snapshot
    /// field (`state`, `canvasRole`, `cropIsActive`, `mode`, `fitScale`, the revision) and only the
    /// document is replaced with the one the key was built from. Before this the job was rebuilt from
    /// a hand-written list of nine fields, so 340's `canvasRole`/`cropIsActive` (and anything added
    /// later) silently defaulted here — the low-resolution picture was rendered as an `.export`
    /// canvas at `fitScale 1` whatever the crop workspace was doing.
    ///
    /// **366 — one source.** The key is computed from `job.edit` *after* it has been resolved
    /// (`backdropEdit`), not from an edit that travelled beside it. There is therefore no way for the
    /// file to be rendered from one geometry and filed under another: the digest **and**
    /// `edit.geometryFingerprint` (which names `crop/rot/flip/q/pvy/phx/cs`) are taken from exactly
    /// the value `graph.render` receives.
    @discardableResult
    func requestLowResFullFrame(edit: EditModel, template: RenderJob) -> Bool {
        // 144: the key may name a preview source, so the render must use the same edit the key was
        // built from. `backdropEdit` is that one function; a job built before a tick cannot drift.
        var job = template
        job.edit = backdropEdit(edit)
        guard let key = backdropKey(edit: job.edit) else { return false }
        let serial = backdrop.begin(key)
        queue.async { [weak self] in self?.renderBackdrop(key: key, serial: serial, job: job) }
        return true
    }

    let fullPictureBox = FullPictureBox()

    /// 065: the diagnostics the photo switch is asserted from.
    ///
    /// `lastBackdropRenderedPhoto` is the photo whose pixels the last **adopted** generation actually
    /// rendered — the frame graph's own photo, which is not the key's when a request outlived its
    /// picture. It equals `backdrop.key?.photo` exactly when the flow is honest.
    public internal(set) var lastBackdropRenderedPhoto: String?
    /// Generations refused because the frame graph still belonged to the previous photo (065, H2).
    public internal(set) var backdropStaleGraphRefusals = 0
    /// A bottom image is wanted for the photo on screen and has not been made yet: armed by an
    /// open/photo switch (065b) or by a refusal, served by the first frame that lands.
    var backdropWanted = false
    /// 065b / 065, the two timings the "generate at the open, never instead of the first frame" rule is
    /// accountable for: 切换/打开 → 首帧 on screen, and → 低清全图 available. Milliseconds, measured from
    /// the instant the photo identity changed.
    public private(set) var lastPhotoSwitchFirstFrameMilliseconds: Double = 0
    public internal(set) var lastPhotoSwitchBackdropMilliseconds: Double = 0
    private var photoSwitchTime: CFTimeInterval?
    var backdropWantedAt: CFTimeInterval?

    /// **344 reverse gate — never true in the app.** With it set, the low-resolution whole picture is
    /// drawn **spread over the viewport** (`PresentWindow.whole`) instead of where the frame is — 053's
    /// bug, and exactly what 验收 ④ must catch. It exists so the placement check can be turned red on
    /// purpose from a test.
    nonisolated(unsafe) static var backdropSpreadsOverViewport = false

    /// **366 reverse gate — never true in the app.** With it set, the frame's window is handed to the
    /// backdrop pass **in its own coordinates** instead of being composed with the placement, i.e. the
    /// crop frame is ignored (053's pre-058 reading). On a cropped document the transition then
    /// samples the wrong part of the low picture — the 「过渡帧」 and the settled frame disagree — which
    /// is what the display-side half of 验收 ④ has to catch.
    nonisolated(unsafe) static var backdropPlacementIgnoresCrop = false

    // MARK: rendering

    /// Viewport in device pixels; the metal layer is the owner of that number.
    public var viewportPixels: ImageSize {
        let scale = canvasView.window?.backingScaleFactor ?? 2
        let size = canvasView.bounds.size
        return ImageSize(width: max(1, Int((size.width * scale).rounded())),
                         height: max(1, Int((size.height * scale).rounded())))
    }

    /// A new photo, a resize, fit ↔ 1:1, a new headroom: one frame from what the ladder has, plus a
    /// development request for what it does not.
    public func scheduleRender() {
        // 065b: opening the loupe on a photo is an open like any other, and it may become known without
        // a model change (a window created with the photo already anchored). Cheap and idempotent: it
        // returns immediately unless the photo actually moved.
        notePhotoIdentity(backdropPhotoKey)
        // 235: entering the module is itself a cold open even when the identity did not move (the
        // selection was made in the grid). This is the shipped entry point `showModule` calls, so the
        // stand-in is armed here as well as on a photo change.
        armFirstFramePlaceholder()
        guard autoRenderEnabled else { return }
        guard var job = makeJob(kind: .scheduled) else { return }
        // A different photo: the old one's queued developments are waste, and finishing them would
        // steal ImageIO from the picture that is on screen now. (A running one cannot be aborted; its
        // delivery is refused instead — see `DecodeQueue.cancel`.)
        if let previous = pendingIdentity, previous != job.identity {
            decodeQueue.cancel(identity: previous)
        }
        pendingIdentity = job.identity
        // A scheduled render is a new intent: any frame or development still on its way was for the
        // previous one. The *buffers* survive (the ladder is keyed by photo); the *frames* do not.
        generation += 1
        job.generation = generation
        awaitingFirstFrame = true
        // 434 — the canvas for this job may already exist. The key covers every input that reaches
        // the pixels (photo, decode recipe, document digest/geometry, camera, canvas, mode, fit,
        // role, crop, warning, headroom, rung, primaries), so a hit is the same canvas byte for byte.
        if let predictedScale = predictedDecodeScale(for: job) {
            let key = canvasFrameCacheKey(for: job, decodeScale: predictedScale)
            lastCanvasFrameCacheKey = key
            // One immediate present per key. The real frame that follows draws the same pixels; a
            // second cached present would only add a draw.
            //
            // 458 — the display facts are passed **here** from the same source the writer used
            // (`headroom` / `currentCanvasPrimaries`). 544 — headroom is no longer part of the match:
            // the texture is the picture, and the live reading is applied by the present pass.
            if key.identity != lastCanvasCachePresentedKey,
               let cached = canvasFrameCache.lookup(key, headroom: headroom,
                                                    primaries: currentCanvasPrimaries,
                                                    decodeScale: predictedScale) {
                lastCanvasCachePresentedKey = key.identity
                lastPresentedPrimariesForTesting = cached.primaries
                canvasCachePresents += 1
                // 5.1 (口径修正 18:1x): the cached frame takes the place of the 1920 px stand-in
                // *now*; the scheduled render below still develops and renders as usual.
                // 443 — the cache's key is the only thing that knows whose canvas this is; the frame
                // must carry that photo too, exactly as a rendered frame carries its own.
                present(frame: cached.frameResult(photo: key.photo), renderMilliseconds: 0,
                        state: job.state, fromCanvasCache: true, cachePhoto: key.photo,
                        origin: "cache")
                if !rendersAfterCanvasCacheHit { return }
            }
        }
        // 323: single-flight. A request that arrives while a scheduled frame is rendering is the
        // **next** frame, not a second render of an older one — see `scheduledRenderInFlight`.
        if scheduledRenderInFlight {
            pendingScheduledJob = job
            scheduledRenderCoalesced += 1
            return
        }
        startScheduledRender(job)
    }

    /// Start one scheduled frame and own the single-flight flag until it lands.
    private func startScheduledRender(_ job: RenderJob) {
        scheduledRenderInFlight = true
        queue.async { [weak self] in self?.renderFrame(job) }
    }

    /// The flag's release: hand the slot to the newest request that arrived while this one ran.
    private func finishScheduledRender() {
        scheduledRenderInFlight = false
        guard let next = pendingScheduledJob else { return }
        pendingScheduledJob = nil
        startScheduledRender(next)
    }

    // MARK: 434 — the window canvas cache's wiring

    /// 535 — one present's relationship to the window cache, decided on the main thread.
    ///
    /// `reason` is non-nil when the frame is entitled to reach the layer but not entitled to be
    /// kept; `key` is the key it would have been stored under, and is what a held frame needs to
    /// keep so the write can happen when it finally reaches the layer.
    struct CanvasCacheStoreAttempt {
        let kind: String
        let decodeScale: Float
        let target: Float
        let camera: String
        let reason: CanvasCacheStoreSkipReason?
        let key: CanvasFrameCache.Key?
    }

    /// 535 — is this `.view` job the **settled** camera? A pan/zoom tick asks for a frame at the
    /// camera it snapshotted; only the one whose camera is still the controller's and that has no
    /// newer view request waiting is the hand-stopped frame the user means by 「落定」. Deciding
    /// this at present time is what keeps a drag's intermediate frames out of the ten slots
    /// without adding a render to announce the end of the gesture.
    private func isSettledViewportJob(_ job: RenderJob) -> Bool {
        guard job.kind == .view, !job.cacheable else { return false }
        guard job.state == viewState else { return false }
        return !viewPending
    }

    /// 434/535 — what this frame is allowed to contribute to the window cache.
    ///
    /// 535 §5 — **the frame on screen is the cache entry**, whatever rung it was rendered from.
    /// Requiring `decodeScale >= target` made the 0.5 frame wait for the whole 60 MP development:
    /// the screen frame is viewport-sized and ready long before the whole picture is, so a switch
    /// that happened in that window wrote nothing (「多试几次后发现有缓存」). The key already
    /// carries the rung, so a 0.5 entry describes exactly its own pixels.
    ///
    /// The two noise exclusions stay: a slider drag (`.edit`) and a live resize are streams, not the
    /// settled canvas. 571-A removed the preview-rung exclusion because there is no preview rung.
    /// `.view` is eligible when it is cacheable (a rung arrival) or when it is the settled camera —
    /// no new request is made for either; the write is a by-product of the frame that was going to be
    /// drawn anyway.
    private func canvasCacheStoreAttempt(for job: RenderJob,
                                         frame: FrameResult) -> CanvasCacheStoreAttempt {
        let camera = Self.canvasCacheCameraToken(job.state)
        let reason: CanvasCacheStoreSkipReason?
        if job.kind == .edit
            || !(job.kind == .scheduled || job.kind == .resize || job.cacheable
                 || isSettledViewportJob(job)) {
            reason = .notSettledKind
        } else {
            reason = nil
        }
        let key = reason == nil
            ? canvasFrameCacheKey(for: job, decodeScale: Double(frame.decodeScale))
            : nil
        return CanvasCacheStoreAttempt(kind: job.kind.label, decodeScale: frame.decodeScale,
                                       target: job.target, camera: camera, reason: reason, key: key)
    }

    /// 535 — one refusal, counted and named. Called once per attempt, on the main thread.
    func recordCanvasCacheStoreSkip(_ reason: CanvasCacheStoreSkipReason,
                                            _ attempt: CanvasCacheStoreAttempt) {
        canvasCacheStoreSkips[reason, default: 0] += 1
        canvasCacheLastSkip = CanvasCacheStoreSkip(reason: reason, kind: attempt.kind,
                                                   decodeScale: attempt.decodeScale,
                                                   target: attempt.target,
                                                   camera: attempt.camera)
    }

    /// The rung this job will render from *if it renders now*: the biggest resident rung at or below
    /// the target. Before the first development of a photo it is the target itself — the value the
    /// stored key will have once that development lands.
    private func predictedDecodeScale(for job: RenderJob) -> Double? {
        guard job.target > 0 else { return nil }
        return Double(ladder.best(identity: job.identity, atOrBelow: job.target)?.scale ?? job.target)
    }

    /// Everything that reaches the canvas pixels, spelled. See `CanvasFrameCache.Key`.
    ///
    /// 458 — `headroom` and `primaries` here are the **live** display facts, the same source for the
    /// store and the lookup. The entry keeps what the GPU actually rendered under; `lookup` compares
    /// the two and misses (never approximates) when they moved.
    private func canvasFrameCacheKey(for job: RenderJob,
                                     decodeScale: Double) -> CanvasFrameCache.Key {
        // 491 — the digest names the pixels, not the UI's cursor in the document (see
        // `CanvasFrameCache.pixelCanonicalEdit`). The same projection is used by the edit-landed hook.
        let edit = CanvasFrameCache.pixelCanonicalEdit(job.edit)
        return CanvasFrameCache.Key(facts: LoupeFrameFacts(
            canvas: job.baseIdentity,
            edit: edit,
            camera: job.state,
            viewport: job.viewport,
            mode: job.mode,
            fitScale: job.fitScale,
            canvasRole: job.canvasRole,
            cropIsActive: job.cropIsActive,
            highlightWarning: job.highlightWarning,
            headroom: headroom,
            decodeScale: decodeScale,
            primaries: currentCanvasPrimaries,
            ceiling: HighlightCeiling.current,
            digestSuffix: ""), quantizeCamera: true)
    }

    /// The presenter's storage decides the S4 matrix. One function, because the writer and the
    /// reader must ask the same question (458).
    private var currentCanvasPrimaries: OutputPrimaries {
        (presenter?.storage ?? .linear16) == .srgb8 ? .sRGB : .displayP3
    }

    /// A document write landed for `photo` since the last job. That is the edit-landing hook (the
    /// `frameSource` harness has no `session.editRevision`, so the digest is the one signal both
    /// spellings share): delete the photo's old-digest entries and move to three-slot editing.
    private func noteCanvasCacheDocument(photo: String, edit: EditModel) {
        // 491 — the same pixel-only projection the key spells: selecting another point-colour swatch
        // moves `EditModel` but not a texel, and must not invalidate this photo's canvas.
        // 534 — the histogram key and its catalog row use the same projection (`histogramPixelDigest`),
        // so the two caches agree about which document fields reach a pixel.
        let digest = CanvasFrameCache.pixelEditDigest(edit)
        if let seen = canvasCacheSeenDigest[photo], seen != digest {
            canvasFrameCache.noteEditLanded(photo: photo, digest: digest)
        }
        canvasCacheSeenDigest[photo] = digest
    }

    static func canvasCacheCameraToken(_ state: LoupeViewState) -> String {
        LoupeFrameFacts.canvasCacheCameraToken(state)
    }

    static func canvasCacheModeToken(_ mode: LoupeFrameMode) -> String {
        LoupeFrameFacts.canvasCacheModeToken(mode)
    }

    /// 434 — the diagnostics the acceptance prints, plus the regime name (`browsing` / `editing`).
    public var canvasFrameCacheDiagnostics: (capacity: Int, count: Int, bytes: Int,
                                             hits: Int, misses: Int, stores: Int,
                                             evictions: Int) {
        canvasFrameCache.diagnostics
    }

    public var canvasCacheRegime: String { canvasFrameCache.regime.rawValue }

    /// 458 — why the lookups missed, by component. Surfaced unchanged on `--ui-smoke`'s report.
    public var canvasCacheMissReasons: CanvasFrameCache.MissReasons {
        canvasFrameCache.missReasons
    }

    /// Which rungs are in memory right now (diagnostics and the first-frame test).
    public var residentRungScales: [Float] { ladder.residentScales }

    /// The ladder identity of an asset: the same string `makeFrame` keys its graph on, so a plan can
    /// never be made for one photo and applied to another.
    // 572: widened for AutoAdjustService (the move is mechanical; the next lane removes the host back-reference)
    func ladderIdentity(_ asset: Asset) -> String { "\(asset.contentHash)|\(asset.id)" }

    /// The identity of one **rung** of one photo, including the document's decode inputs (派单 009/011).
    ///
    /// 194: the **settled** white balance is a decode input again (`CIRAWFilter.neutralTemperature`), so
    /// two documents that differ only in Kelvin are two different buffers — the ladder must not answer
    /// `2850 K` with the buffer it developed as shot. That is also what lets the drag be free: while the
    /// hand moves the document keeps its old pair, so the rung it renders is the one already resident.
    /// `DecodeInputs.appending(to:)` is the one spelling of the rule; as shot appends nothing, so every
    /// pre-009 identity (and every cache key built from it) is byte-for-byte the old string.
    // 572: widened for AutoAdjustService (the move is mechanical; the next lane removes the host back-reference)
    static func rungIdentity(_ base: String, inputs: DecodeInputs) -> String {
        inputs.appending(to: base)
    }

    /// The identity of the rung this loupe would develop right now, for the document on screen.
    private func currentRungIdentity(_ asset: Asset) -> String {
        Self.rungIdentity(ladderIdentity(asset),
                          inputs: session?.edit.decodeInputs ?? .asShot)
    }

    /// 派单 031: the four decoder-side detail values of the buffer on screen, so the 细节 card can print
    /// what its 0 position means for this body. `nil` before the first development lands.
    public var currentDetailBaseline: DetailBaseline? { ladder.best?.detailBaseline }

    /// The rung key, the decode inputs and the scale of the development this loupe would ask for
    /// right now — the diagnostic line `--ui-smoke` prints to tell "the development happened" from
    /// "the frame looked itself up under another key" (派单 011).
    public var currentDevelopmentDescription: String? {
        let base: String
        if let source = frameSource {
            base = source.identity
        } else if let asset = session?.anchorAsset {
            base = ladderIdentity(asset)
        } else {
            return nil
        }
        let inputs = (frameSource?.edit ?? session?.edit ?? .neutral).decodeInputs
        return "\(inputs.appending(to: base)) · wb=\(inputs.whiteBalance.summary)"
            + " · key=\(inputs.key)"
    }

    // MARK: frame

    // MARK: - 539 · v9 prewarm

    /// Warm the anchor photo once, after a library has opened successfully.
    ///
    /// The point is the **first** v9 development of the process: the ML program table load costs
    /// seconds on a 60 MP file and is paid again for the first frame the user opens. This starts that
    /// development on the loupe's own decode queue while the grid is up, through the same
    /// `Self.develop` every frame uses — no second decoder, no second develop path — and stores the
    /// full rung in the ladder without rendering or presenting it.
    ///
    /// Called by the two library-open wiring points (`EditorWindowController.openLibrary` and the
    /// open panel). A failed or absent anchor is a no-op, and a failed decode only increments a count.
    public func prewarmV9ForAnchor() {
        guard warmsV9OnLibraryOpen, let session, session.isOpen,
              let asset = session.anchorAsset, let url = session.fileURL(for: asset) else { return }
        prewarmV9(asset: asset, url: url, edit: session.edit)
    }

    /// Start the background development for one photo. Returns `false` when the switch is off, a warm
    /// is already running, or this exact rung is already ready — so a second open never duplicates.
    @discardableResult
    public func prewarmV9(asset: Asset, url: URL, edit: EditModel? = nil) -> Bool {
        guard warmsV9OnLibraryOpen else { return false }
        // A row whose original moved away is a **failure count**, not a file handed to ImageIO:
        // `CIRAWFilter(imageURL:)` on a missing path does not return promptly on this machine, and a
        // background warm must never pin the decode queue on it.
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            let now = CFAbsoluteTimeGetCurrent()
            lockedPrewarm { state in
                state.startedAt = now
                state.finishedAt = now
                state.failures += 1
            }
            return true
        }
        let inputs = (edit ?? session?.edit ?? .neutral).decodeInputs
        let identity = Self.rungIdentity(ladderIdentity(asset), inputs: inputs)

        // Opening another library while a warm is still running: the old anchor's development is
        // waste, and the new library deserves its own warm. Same identity is a join, not a cancel.
        let stale = lockedPrewarm { state -> String? in
            guard let active = state.activeIdentity, active != identity else { return nil }
            state.activeIdentity = nil
            state.gaveWay += 1
            return active
        }
        if let stale { decodeQueue.cancel(identity: stale) }

        let accepted = lockedPrewarm { state -> Bool in
            if state.activeIdentity != nil || state.readyIdentity == identity { return false }
            state.activeIdentity = identity
            state.readyIdentity = nil
            state.startedAt = CFAbsoluteTimeGetCurrent()
            state.finishedAt = nil
            state.reuseCounted = false
            return true
        }
        guard accepted else { return false }

        let generation = self.generation
        let delay = v9PrewarmDelayForTesting
        decodeQueue.request(identity: identity, scale: DecodeLadder.fullScale,
                            generation: generation, work: { [delay] in
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            return try Self.develop(url: url, scale: DecodeLadder.fullScale, inputs: inputs)
        }, completion: { [weak self] result, _ in
            guard let self else { return }
            DispatchQueue.main.async {
                self.finishV9Prewarm(result, identity: identity)
            }
        })
        return true
    }

    /// The warm landed (or failed). A buffer is stored only for the photo this loupe would still show;
    /// a failure is one count and nothing else — opening a library must never depend on it.
    private func finishV9Prewarm(_ result: Result<DecodeRung, Error>, identity: String) {
        prewarmLock.lock()
        guard prewarmState.activeIdentity == identity else {
            prewarmLock.unlock()
            return
        }
        prewarmState.activeIdentity = nil
        prewarmState.finishedAt = CFAbsoluteTimeGetCurrent()
        switch result {
        case .failure:
            prewarmState.failures += 1
            prewarmLock.unlock()
        case .success(let rung):
            let stillWanted = isCurrentPhoto(identity)
            if stillWanted { prewarmState.readyIdentity = identity }
            prewarmLock.unlock()
            if stillWanted, ladder.resident(identity: identity, scale: rung.scale) == nil {
                ladder.store(rung, identity: identity)
            }
        }
    }

    /// Count one user first frame that was served by a prewarm, at most once per warm.
    private func noteV9PrewarmReuse(identity: String, scale: Float) {
        guard scale == DecodeLadder.fullScale else { return }
        lockedPrewarm { state in
            guard !state.reuseCounted,
                  state.readyIdentity == identity || state.activeIdentity == identity else { return }
            state.reuseCounted = true
            state.reused += 1
        }
    }

    /// Hand a running warm back when the user asks for a different photo (or leaves the loupe).
    /// `DecodeQueue.cancel` is the existing mechanism; its queued work is skipped and an in-flight
    /// ImageIO call finishes but is never delivered. The ML slot therefore never has two owners.
    private func giveWayToV9Prewarm(incoming: String?, leaving: Bool) {
        prewarmLock.lock()
        guard let active = prewarmState.activeIdentity,
              leaving || incoming == nil || incoming != active else {
            prewarmLock.unlock()
            return
        }
        prewarmState.activeIdentity = nil
        prewarmState.gaveWay += 1
        prewarmLock.unlock()
        decodeQueue.cancel(identity: active)
    }

    private func isV9PrewarmActive(_ identity: String) -> Bool {
        lockedPrewarm { $0.activeIdentity == identity }
    }

    /// One development, wrapped as a rung.
    ///
    /// This is the decode queue's unit of work and the only place the loupe opens a file: a frame
    /// calls it only on the synchronous path (`--ui-smoke`, tests), never from the render queue. A
    /// fresh `RAWDecoder` per development is deliberate — one `CIContext` and one Metal command queue
    /// per development, so the decode queue never shares GPU state with the render queue.
    ///
    /// 派单 011: `inputs` is **not** defaulted. It used to be `whiteBalance: WhiteBalance = .asShot`,
    /// and a call site that forgot it developed the as-shot buffer while the document asked for
    /// 5500 K — the failure looked exactly like "the decoder ignored the white balance". The decode
    /// inputs now come from the job's document, and a missing argument is a compile error.
    static func develop(url: URL, scale: Float, inputs: DecodeInputs) throws -> DecodeRung {
        let decoder = try RAWDecoder()
        let t0 = CFAbsoluteTimeGetCurrent()
        let developed = try decoder.decodeDetailed(url, options: DecodeOptions(
            decoderVersion: inputs.decoderVersion,
            decoderVersionPolicy: inputs.decoderVersionPolicy,
            decoderStoredVersion: inputs.decoderStoredVersion,
            decoderResolvedVersion: inputs.decoderResolvedVersion,
            decoderVersionPreference: DecoderVersionPreference.setting,
            exposureEV: 0,
            scale: scale,
            whiteBalance: inputs.whiteBalance,
            detail: inputs.detail))
        return DecodeRung(scale: scale, image: developed.image,
                          capabilities: developed.capabilities,
                          milliseconds: (CFAbsoluteTimeGetCurrent() - t0) * 1000,
                          detailBaseline: developed.detailBaseline,
                          lensProfile: developed.lensProfile)
    }

    /// The whole GPU path for one frame, callable synchronously (ui-smoke uses this).
    ///
    /// `edit` defaults to the live document; passing it explicitly is what makes an edit frame
    /// deterministic (the caller snapshotted the document on the main thread — the render queue
    /// must never read `session.edit` itself and race a slider).
    public func makeFrame(asset: Asset, url: URL, viewport: ImageSize, decodeScale: Float,
                          edit: EditModel? = nil, state: LoupeViewState? = nil,
                          mode: LoupeFrameMode = .edited,
                          hashPixels: Bool = false) throws -> FrameResult {
        try makeFrame(url: url,
                      cacheIdentity: "\(asset.contentHash)|\(asset.id)",
                      viewport: viewport, decodeScale: decodeScale,
                      edit: edit ?? session?.edit ?? .neutral,
                      state: state ?? viewState, mode: mode,
                      fitScale: currentCropWorkspaceFitScale,
                      hashPixels: hashPixels,
                      // 333 — the synchronous path runs on the main thread, so it snapshots the live
                      // tool here and hands the render path the same four values a `RenderJob` carries.
                      canvasRole: cropTool.canvasRole, cropIsActive: cropTool.isActive,
                      editRevision: session?.editRevision ?? 0,
                      highlightWarning: session?.highlightWarning ?? false)
    }

    /// Same frame, without a catalog row — what the unit tests and a future import preview use.
    /// `cacheIdentity` only has to be stable per file; anything that changes pixels is in the key
    /// chain already.
    public func makeFrame(url: URL, viewport: ImageSize, decodeScale: Float, edit: EditModel,
                          state: LoupeViewState = .fit, mode: LoupeFrameMode = .edited,
                          hashPixels: Bool = false, useCache: Bool = true,
                          targetScale: Float? = nil) throws -> FrameResult {
        try makeFrame(url: url, cacheIdentity: url.lastPathComponent,
                      viewport: viewport, decodeScale: decodeScale, edit: edit,
                      state: state, mode: mode,
                      fitScale: currentCropWorkspaceFitScale,
                      hashPixels: hashPixels, useCache: useCache,
                      targetScale: targetScale,
                      canvasRole: cropTool.canvasRole, cropIsActive: cropTool.isActive,
                      editRevision: session?.editRevision ?? 0,
                      highlightWarning: session?.highlightWarning ?? false)
    }

    /// 333 probe seam — the same frame with the render-queue snapshot **supplied by the caller**, so a
    /// second queue can exercise the shipped write path (`frameBox.store`) without reading main-thread
    /// view state (`cropTool` / `session`). Everything else is the shipped code.
    func makeFrame(url: URL, viewport: ImageSize, decodeScale: Float, edit: EditModel,
                   state: LoupeViewState, canvasRole: CanvasRole, cropIsActive: Bool)
        throws -> FrameResult {
        try makeFrame(url: url, cacheIdentity: url.lastPathComponent,
                      viewport: viewport, decodeScale: decodeScale, edit: edit,
                      state: state, fitScale: currentCropWorkspaceFitScale,
                      hashPixels: false, useCache: true,
                      canvasRole: canvasRole, cropIsActive: cropIsActive,
                      editRevision: 0, highlightWarning: false)
    }

    /// Whether a frame may develop the rung it wants.
    enum RungResolution {
        /// Develop on a miss. The synchronous path: `--ui-smoke`, the tests, an import preview — a
        /// caller that has nothing else to put on screen and is willing to wait for ImageIO.
        case developIfMissing
        /// Ride what the ladder already has; a miss is a `LoupeFrameError.notResident`, never a
        /// development. This is the loupe's own frame path: developing there would put a 60 MP
        /// development back in front of every pan, which is the defect Q29 removed.
        case residentOnly
    }

    func makeFrame(url: URL, cacheIdentity baseIdentity: String, viewport: ImageSize,
                           decodeScale: Float, edit model: EditModel, state: LoupeViewState,
                           mode: LoupeFrameMode = .edited,
                           fitScale: Double = 1,
                           hashPixels: Bool, resolve: RungResolution = .developIfMissing,
                           useCache: Bool = true, measurement: Bool = true,
                           // 457 — the rung this frame is the **target** of (`RenderJob.target`), which
                           // is what the histogram key names. `nil` means a synchronous caller asked
                           // for exactly `decodeScale`, so that rung is the target.
                           targetScale: Float? = nil,
                           rungInputs: DecodeInputs? = nil,
                           // 571-A — the canvas only makes whole-picture frames, so there is no
                           // preview rung that could publish an early histogram: the card is measured
                           // from the full frame, one development later than 534's preview publish.
                           // (The synchronous test/smoke path still measures exactly the rung it was
                           // asked for; `canonicalScale == decodeScale` there.)
                           // 333 — every caller on the render queue passes these from its job /
                           // request snapshot; the synchronous callers pass the live tool's values
                           // from the main thread. There is deliberately **no** default: a frame
                           // rendered on the wrong canvas is the 307 bug with no error to see.
                           canvasRole: CanvasRole,
                           cropIsActive: Bool,
                           editRevision: Int,
                           highlightWarning: Bool) throws -> FrameResult {
        let ds = Double(max(decodeScale, 0.01))
        // 457 — the picture's canonical rung: what the caller asked the loupe for, not the rung this
        // particular frame could render. A preview frame is drawn from 0.5 while the target is 1.0; the
        // histogram key must say 1.0 in both cases, so a switch to a measured photo is a cache read
        // instead of a second measurement.
        let canonicalScale = max(targetScale ?? decodeScale, 0.01)
        // 194: the white balance is a **decode** input for the *settled* frame, so a 2850 K document
        // is its own development — and S1 is identity on that buffer because the decoder already
        // baked the pair (`RenderInput.whiteBalance`). `DecodeInputs` is still the only thing allowed
        // to name a buffer; exposure/contrast/curve/colour never enter this identity, which is why
        // changing them can never develop.
        //
        // The drag is the one caller that asks for a buffer it is *not* about to draw from the
        // document's own pair: it renders the resident rung (one settled step behind) through S1 with
        // a `WhiteBalanceEstimate` gain, so it passes that rung's inputs explicitly rather than
        // developing the target — `rungInputs`.
        let inputs = rungInputs ?? model.decodeInputs
        let cacheIdentity = Self.rungIdentity(baseIdentity, inputs: inputs)
        // ── the decode ladder (§11.10) ───────────────────────────────────────────────────────
        // One photo, one development per rung. Keyed by (photo, scale), so the second visit to fit
        // or to 1:1 is a render and nothing else. `residentOnly` frames (every frame the loupe's
        // queues produce) never develop: the rung they want was requested from the decode queue by
        // the caller, and a miss here means the very first development of a photo has not landed.
        let outcome: (rung: DecodeRung, cached: Bool)
        switch resolve {
        case .developIfMissing:
            outcome = try ladder.rung(identity: cacheIdentity, scale: decodeScale) {
                try Self.develop(url: url, scale: decodeScale, inputs: inputs)
            }
            // 570 — a fresh development of an **automatic** document is filed under the spelling it
            // was asked for (`ver=auto` → no version component). `present` later installs the
            // decoder's read-back spelling into the document (`resolvedDecoderVersion`), so from the
            // next frame on the same buffer is named `…|ver=8`. Register that spelling as an alias of
            // this one development, so the first real render (and the white-balance drag that rides
            // this rung) still hits it. A hand pick or a legacy document already carries a version
            // in `inputs`, so the condition is false and its identity is byte-for-byte unchanged.
            let effectiveVersion = outcome.rung.capabilities.effectiveVersion
            if !outcome.cached, !effectiveVersion.isEmpty,
               effectiveVersion != inputs.decoderVersion {
                var spelled = inputs
                spelled.decoderVersion = effectiveVersion
                ladder.alias(Self.rungIdentity(baseIdentity, inputs: spelled), for: cacheIdentity)
            }
        case .residentOnly:
            guard let resident = ladder.resident(identity: cacheIdentity, scale: decodeScale) else {
                throw LoupeFrameError.notResident(scale: decodeScale)
            }
            outcome = (resident, true)
        }
        let image = outcome.rung.image
        // 333 / 340 — **one** store, not nine. The frame's facts leave the render queue as a single
        // value: the decoded group (which pixels, whose, at what rung) **and** the graph group (the
        // graph drawn from them, and what it was built for). `previous` is what the last frame stored —
        // this queue is the only writer — so a cached rung carries its graph forward untouched instead
        // of the graph flashing to `nil` while that rung is still on screen.
        let previous = frameState
        if !outcome.cached {
            decodeMilliseconds = outcome.rung.milliseconds
            // P1b: a different rung of this picture (or another picture) means the graph's idle
            // textures are for a canvas nobody will ask for again. Hand them back *before* the new
            // source is built, not at the same moment as its 483 MB source texture.
            //
            // 584 — and "idle" is not enough for the old graph: the canvas texture the layer is
            // still showing holds it alive through `canvasTexture`/`lastFrame`, so its stage cache
            // (≤1.5 GB), atlas and GMW result would ride along beside the new graph. `releaseAll`
            // drops every cache slot and every *idle* pool texture; the pixels on screen are not in
            // either (the S4 output is a live frame, not an idle entry), so the present still works.
            previous.graph?.releaseAllTextures()
        }
        let capabilities = outcome.rung.capabilities
        let usedCache = outcome.cached
        var next = FrameSnapshot(image: image, identity: baseIdentity, url: url,
                                 scale: ds, capabilities: capabilities)
        if outcome.cached {
            next.graph = previous.graph
            next.graphIdentity = previous.graphIdentity
            next.graphPhoto = previous.graphPhoto
            next.graphDecodeVersion = previous.graphDecodeVersion
            next.graphDetail = previous.graphDetail
        }
        currentDecodeScale = decodeScale

        let identity = "\(cacheIdentity)-s\(decodeScale)"
        if next.graph == nil || next.graphIdentity != identity {
            next.graph = try RenderGraph(input: RenderInput(
                image: image, identity: identity, sourceURL: url,
                lensProfile: outcome.rung.lensProfile,
                whiteBalance: inputs.whiteBalance,
                // 195 — the drag's matrix is a ratio against the balance these pixels are already
                // at, and for an as-shot buffer it is the **file's** pair (measured 5872 K/+20 and
                // 5552 K/+24 on two fixtures), never the nominal 6500 K.
                asShotPair: outcome.rung.capabilities.asShotWhiteBalance))
            next.graphIdentity = identity
            next.graphPhoto = baseIdentity
            next.graphDecodeVersion = inputs.decoderVersion
            next.graphDetail = inputs.detail
            // A new photo (or a new rung of it): its key is a different picture, so the measurement
            // armed below is a fresh one — the card must not keep the previous picture's numbers.
            lastFrameState = nil
        }
        // The one publication point for the whole frame. On a failed `RenderGraph` allocation nothing
        // is stored: the previous frame state stays (it is the frame the canvas is still showing), and
        // `RenderError.allocationFailed` goes up the same path it always did.
        frameBox.store(next)
        guard let graph = next.graph else { throw RenderError.allocationFailed("loupe graph") }

        // The camera. 080: 「显示原图」 shows the **whole decode**, so its framing is the whole decode's
        // — the crop is a property of the document, and a frame of the decode that framed itself with
        // the crop would be the right pixels of the wrong picture (it would take the crop's rectangle
        // out of a whole frame, or letterbox a whole frame into a crop's aspect).
        struct Shot {
            let projected: LoupeFraming
            let window: ImageRect?
            let scale: Double
            let pixels: ImageSize
        }
        func shot(_ cameraEdit: EditModel) -> Shot {
            // 1:1 (or beyond) is an **output window** into the frame: S0 cropped/straightened/flipped
            // the whole frame and hands back that rectangle, so the projection, the vignette and the
            // mask feather are the frame's, not the window's. `fit` names no window.
            //
            // 162 §2.2 — the crop workspace's 90 % fit is part of the **render** projection, not only
            // of the overlay's `framing()`. Without `fitScale` here the frame was drawn at 90 % while
            // the pixels stayed at the ordinary fit: the user's 「裁剪框 90% 但画面没跟着缩放到 90%」.
            let projected = LoupeFraming(viewport: viewport,
                                         decoded: ImageSize(width: image.width, height: image.height),
                                         decodeScale: ds,
                                         edit: cameraEdit,
                                         fitScale: fitScale,
                                         fitMargin: fitMarginOverride,
                                         // 307 — the same canvas the overlay is projected through.
                                         // 333: snapshotted by the caller, never read off `cropTool`
                                         // here (this runs on `photons.loupe.render`).
                                         canvasRole: canvasRole)
            // 176: the window indexes the **expanded canvas** (the rotated crop's bounding box), so it
            // carries the canvas origin `(canvas − frame)/2` — measured on this rung's grid, which is
            // why the decode scale goes with it.
            return Shot(projected: projected,
                        window: projected.outputWindow(of: state, decodeScale: ds),
                        scale: max(0.01, projected.renderScale(of: state, decodeScale: ds)),
                        pixels: projected.windowPixels(of: state))
        }
        let editedShot = shot(model)
        let originalShot = shot(model.disregardingGeometry)
        let primaries: OutputPrimaries = (presenter?.storage ?? .linear16) == .linear16 ? .displayP3 : .sRGB
        let ceiling = displayHeadroom.headroom
        // The histogram's trigger (005, 034): keyed by the picture, not by the camera. 080: a `\` frame
        // measures nothing — the plot is of the **document's** picture, and republishing the decode's
        // numbers over it would be the card lying about what the sliders are doing.
        let coverage = pictureCoverage(editedShot.projected, state: state)
        // A preview frame is thrown away a tick later; the histogram card is measured from the
        // settled frame instead of paying a readback+binned grid on every slider tick.
        let wantsPointerSample = measurement && pointerReadoutWanted
        let measureHistogram = measurement && mode != .original
            && wantsHistogramMeasurement(photo: baseIdentity, edit: model,
                                         identity: cacheIdentity,
                                         decodeScale: decodeScale,
                                         fallbackScale: canonicalScale,
                                         coverage: coverage)

        // One render over the resident rung. `useCache: true` in both sources: the edited pipeline's
        // keys are the document's, so a compare frame hits S1…S3 exactly where the plain frame did and
        // leaving 对比 asks for nothing new.
        func renderOne(_ source: RenderSource, _ s: Shot, _ editForRender: EditModel,
                       measure: Bool, clearsParameters: Bool = false)
            throws -> (result: RenderResult, ms: Double) {
            let t = CFAbsoluteTimeGetCurrent()
            // 一次请求 = 一个值：字段和 `RenderOptions` 一一对应，映射只在 `LoupeFrameRequest` 里有一份。
            // 132 §9 / 234: 适应 in **both** workspaces is a deliberate 90 % of the viewport fit.
            // The camera has always asked for that size (`fitZoom` → `scale` → `frame`), but the
            // renderer's default branch treats the request as content to fill the canvas and scales
            // it back up to 100 % — the user's 「动画按 90 %，适应看到的还是全屏」. `neverUpscalesContent`
            // keeps the requested rect (centred, letterboxed) when it already fits, and still shrinks
            // it if the canvas is genuinely smaller. The crop workspace had this since 162; ordinary
            // 适应 needs the same rule now that 213 made it 90 %.
            // 258 — the reverse gate turns only the 适应 half off (`neverUpscalesFitContent`), so the
            // acceptance can show the 90 % assertion going red at 100 % without touching the crop
            // workspace's rule.
            let neverUpscales = cropIsActive
                || (state.mode == .fit && neverUpscalesFitContent)
            let request = LoupeFrameRequest(
                identity: cacheIdentity,
                documentHash: "",
                revision: 0,
                source: source == .edited ? .edited : .decoded,
                rungScale: decodeScale,
                contentRect: s.window,
                canvas: viewport,
                scale: s.scale,
                // 320 — the picture's ceiling travels with the frame's display options: it is part of
                // the render (S2 clamps at it) and of the key, so moving the row re-renders instead of
                // serving a cached frame with the old top.
                display: DisplayOptions(primaries: primaries, bitDepth: 8, headroom: ceiling,
                                        highlightCeiling: HighlightCeiling.current),
                neverUpscalesContent: neverUpscales,
                // 307 — one value for the pixels, the projection and the overlay.
                canvasRole: canvasRole)
            var options = request.renderOptions()
            options.useCache = useCache
            // 546 — 对比的原图侧 is the **same document with its parameters cleared**, not the decode:
            // the crop / straighten / turn / keystone are geometry, and a comparison against the whole
            // decode is a comparison of two differently placed pictures (`composite` rejects different
            // canvases, so the shipped spelling could only ever scale one side into the other).
            options.originalRendersAsParametersCleared = clearsParameters
            options.collectHistogram = measure
            options.histogramSampleLongEdge = (measure || wantsPointerSample)
                ? Histogram.frameSampleLongEdge : 0
            let r = try graph.render(editForRender, options: options)
            return (r, (CFAbsoluteTimeGetCurrent() - t) * 1000)
        }

        let t1 = CFAbsoluteTimeGetCurrent()
        // The document's frame is rendered in every mode but `\`: 对比 needs it on one side of the
        // line, and 原图 does not — which is why `\` costs one pass and 对比 costs two plus the
        // composite.
        var editedShotResult: (result: RenderResult, ms: Double)?
        if mode != .original {
            editedShotResult = try renderOne(.edited, editedShot, model, measure: measureHistogram)
        }

        let texture: MTLTexture
        let drawing: RenderResult
        let renderMs: Double
        var photoRect: ImageRect
        /// 192 — the rect the present pass paints: the canvas (the turned crop's bounding box at
        /// θ ≠ 0), not just the photograph. `photoRect` stays the picture's, because a measurement,
        /// the pointer lattice and the crop overlay all ask about *the photograph*.
        var presentRect: ImageRect
        switch mode {
        case .edited:
            guard let e = editedShotResult, let out = e.result.output else {
                throw RenderError.executeFailed("loupe produced no texture")
            }
            drawing = e.result
            texture = out
            renderMs = e.ms
            photoRect = e.result.drawnRect
            presentRect = e.result.canvasRect
        case .original:
            let o = try renderOne(.decoded, originalShot, model.disregardingGeometry, measure: false)
            guard let out = o.result.output else {
                throw RenderError.executeFailed("loupe produced no texture")
            }
            drawing = o.result
            texture = out
            renderMs = o.ms
            photoRect = o.result.drawnRect
            presentRect = o.result.canvasRect
            originalFrames += 1
        case .compare(let split):
            guard let e = editedShotResult, let editedTexture = e.result.output else {
                throw RenderError.executeFailed("loupe produced no texture")
            }
            // 546 — the original side is *the same camera and the same geometry* as the edit, with
            // only the parameters zeroed (`originalRendersAsParametersCleared`). Passing `editedShot`
            // rather than a shot of the geometry-stripped document is what makes the two canvases and
            // the two picture quads equal — 「原图要包含透视校正，否则比较无意义」.
            let o = try renderOne(.decoded, editedShot, model, measure: false,
                                  clearsParameters: true)
            guard let originalTexture = o.result.output else {
                graph.recycle(output: editedTexture)
                throw RenderError.executeFailed("loupe produced no original texture")
            }
            lastCompareQuadsForTesting = (o.result.photoQuad ?? [], e.result.photoQuad ?? [])
            lastCompareCanvasesForTesting = (o.result.canvas, e.result.canvas)
            // The two frames are recycled the moment the composite has read them: the composite is
            // what the canvas presents, and it came from the same pool.
            let composed: MTLTexture
            do {
                composed = try graph.composite(original: originalTexture, edited: editedTexture,
                                               split: split)
            } catch {
                graph.recycle(output: originalTexture)
                graph.recycle(output: editedTexture)
                throw error
            }
            graph.recycle(output: originalTexture)
            graph.recycle(output: editedTexture)
            drawing = e.result
            texture = composed
            renderMs = e.ms + o.ms
            // The matte is painted only outside **both** pictures: a comparison of a cropped document
            // with the whole frame is two differently-placed photographs inside one canvas, and the
            // union is the only rect that is outside neither.
            photoRect = Self.union(e.result.drawnRect, o.result.drawnRect, in: e.result.canvas)
            // Same rule for the canvas: the union of what each side painted as canvas, so a
            // comparison of a straightened document with its decode still paints every canvas pixel.
            presentRect = Self.union(e.result.canvasRect, o.result.canvasRect, in: e.result.canvas)
            compareFrames += 1
        }

        // The histogram, out of the edited render: `result.histogram` is measured on the **scene-linear**
        // texture S4 read (not on S4's clamped output, which stops at the panel's headroom — 070), so
        // a picture with three stops of highlight above white plots three stops above white.
        if let e = editedShotResult {
            deliver(histogramStep(for: model, photo: baseIdentity,
                                  measured: e.result.histogram,
                                  milliseconds: e.result.histogramMilliseconds,
                                  identity: cacheIdentity,
                                  decodeScale: decodeScale,
                                  coverage: coverage, primaries: primaries, ceiling: ceiling,
                                  fallbackScale: canonicalScale,
                                  sourceURL: url,
                                  startedAt: t1))
        }
        let hash = hashPixels ? LoupeController.hash(texture) : nil
        // The clipping warning's input. Only read while the warning is on: it is a UI aid, and a
        // readback nobody looks at is a millisecond nobody asked for.
        let clipped = highlightWarning
            ? HighlightWarning.grid(of: texture) : nil
        // The pointer's readout rides a stride sample of the picture **before S4**, and the lattice it
        // is indexed with is the frame's picture rect. A compare frame's rect is the union of two
        // pictures (the presenter's matte rule), so that lattice would describe a rectangle the grid
        // was not sampled over — the readout falls back to the presented bytes instead, which for a
        // composite is the only honest answer.
        let pointerSample: LinearSample? = {
            if case .compare = mode { return nil }
            return drawing.histogramSample
        }()
        let shotForFrame = mode == .original ? originalShot : editedShot
        // 546 — the frame's own picture quad, from the render that produced it (`\` keeps its decode
        // geometry here; a compare frame records both sides above).
        lastFrameQuadForTesting = drawing.photoQuad
        return FrameResult(texture: texture, owner: .graph(graph),
                           photo: baseIdentity, sourceSize: graph.sourceSize,
                           canvas: drawing.canvas, content: drawing.content,
                           photoRect: photoRect, presentRect: presentRect,
                           outputWindow: drawing.outputWindow,
                           decodeScale: decodeScale, decodeMilliseconds: decodeMilliseconds,
                           renderMilliseconds: renderMs, usedCachedDecode: usedCache,
                           capabilities: capabilities, primaries: primaries,
                           editRevision: editRevision, edit: model,
                           displayHash: hash,
                           zoom: shotForFrame.projected.zoom(of: state), headroom: ceiling,
                           window: shotForFrame.pixels,
                           clipped: clipped,
                           sceneLinearSample: pointerSample,
                           mode: mode,
                           trace: drawing.trace,
                           whiteBalanceGain: drawing.whiteBalanceGain,
                           frameInCanvas: drawing.frameInCanvas,
                           frameOrigin: drawing.frameOrigin,
                           expandedCanvas: drawing.expandedCanvas,
                           neverUpscalesContent: drawing.neverUpscalesContent)
    }

    /// The bounding box of two rects, clipped to the canvas — the matte rule for a compare frame.
    static func union(_ a: ImageRect, _ b: ImageRect, in canvas: ImageSize) -> ImageRect {
        let x0 = min(a.x, b.x), y0 = min(a.y, b.y)
        let x1 = max(a.maxX, b.maxX), y1 = max(a.maxY, b.maxY)
        return ImageRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
            .intersected(in: canvas)
    }

    /// SHA-256 of an rgba16f texture's bytes, taken while it is still out of the pool.
    static func hash(_ texture: MTLTexture) -> String {
        let w = texture.width, h = texture.height
        var raw = [UInt16](repeating: 0, count: w * h * 4)
        raw.withUnsafeMutableBytes { buf in
            texture.getBytes(buf.baseAddress!, bytesPerRow: w * 4 * MemoryLayout<UInt16>.size,
                             from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        return raw.withUnsafeBytes { buf in
            let digest = SHA256.hash(data: Data(bytes: buf.baseAddress!, count: buf.count))
            return digest.map { String(format: "%02x", $0) }.joined()
        }
    }


    /// Every present, in order (capped; it is a log).
    public internal(set) var backdropPresents: [BackdropPresent] = []

    /// Presents that carried a backdrop, and presents that did not.
    public internal(set) var backdropDrawCount = 0
    public internal(set) var backdroplessDrawCount = 0
    static let backdropPresentLimit = 512

    // MARK: - the one present path (067)

    /// One settled present, as a resize test reads it: the drawable the quads were computed for, and
    /// the canvas the frame texture was **rendered** for. `drawable == frameCanvas` is the invariant
    /// that 066's 「变扁」 violates (a frame for a 1200×800 canvas drawn into a 1600×500 one is the
    /// photograph at another aspect); the only presents where the two differ on purpose are the ones
    /// a live resize makes, and those keep the picture's pixel geometry (`pictureQuad` unchanged)
    /// instead of re-deriving it.
    public struct PresentRecord: Equatable, Sendable {
        public let drawable: ImageSize
        public let frameCanvas: ImageSize
        public let pictureQuad: ImageRect
        public let backdropQuad: ImageRect?
        public let zoom: Double
        /// 067: this present drew the frame that was already on the canvas at its own geometry,
        /// because a window drag is in progress. No render was asked for.
        public let frozen: Bool
    }
    /// Every present, in order (capped; it is a log).
    public private(set) var presentRecords: [PresentRecord] = []
    private static let presentRecordLimit = 256
    /// The last present: what the layer was handed, and what the frame inside it was made for.
    public var lastPresented: PresentRecord? { presentRecords.last }
    /// The exact request handed to the present pass (geometry). Public
    /// read-only because a test cannot read a `framebufferOnly` drawable back, and "the gain reached
    /// the pass" is a fact about this value, not about the drawing.
    public private(set) var lastPresentRequest: PresentRequest?

    /// 373 — **which texture** each present sampled, next to the geometry it was laid out for.
    ///
    /// `PresentRecord` says where the picture went, and `lastFrame` says what the newest render was
    /// of, but neither names the pixels the layer actually read. A switch defect is exactly a pairing
    /// of two facts — the previous photo's texture with the new photo's framing — so the probe needs
    /// them from the same present. Append-only, capped, like `presentRecords`.
    public struct PresentTrace: Equatable, Sendable {
        public let texture: ObjectIdentifier
        public let frameCanvas: ImageSize
        public let pictureQuad: ImageRect
        public let canvas: ImageSize
    }
    public private(set) var presentTrace: [PresentTrace] = []
    private static let presentTraceLimit = 256

    private func recordPresentTrace(_ texture: MTLTexture, frameCanvas: ImageSize,
                                    pictureQuad: ImageRect, canvas: ImageSize) {
        presentTrace.append(PresentTrace(texture: ObjectIdentifier(texture),
                                         frameCanvas: frameCanvas,
                                         pictureQuad: pictureQuad, canvas: canvas))
        if presentTrace.count > Self.presentTraceLimit {
            presentTrace.removeFirst(presentTrace.count - Self.presentTraceLimit)
        }
    }

    /// Where the photograph sits on the canvas, in drawable pixels, as the layer was last given it.
    public var presentedPictureQuad: ImageRect? { lastPresented?.pictureQuad }

    private func recordPresent(_ record: PresentRecord) {
        presentRecords.append(record)
        if presentRecords.count > Self.presentRecordLimit {
            presentRecords.removeFirst(presentRecords.count - Self.presentRecordLimit)
        }
    }

    /// **The only call into `CanvasPresenter`.** Every path — settled frame, bridge frame, the stop the
    /// bridge lands on, the teardown after a resize, and the frozen frame a live resize re-draws — comes
    /// through here, which is what makes "somebody forgot to hand the geometry over" a compile error
    /// rather than a black band: there is no overload without a picture rect and a window.
    ///
    /// The quad is not passed: `PresentRequest` inverts the window onto the photograph's own rect, so
    /// the geometry follows the map. A bridge frame's picture therefore moves with the bridge, which is
    /// exactly the bug the user reported (「放大时边缘 0f 的遮罩会固定住，渲染完了突然消失」— the old matte
    /// sat at the held frame's unscaled rect while the picture moved).
    @discardableResult
    func presentCanvas(_ presenter: CanvasPresenter, texture: MTLTexture,
                               photoRect: ImageRect, pictureRect: ImageRect? = nil,
                               frameCanvas: ImageSize,
                               window: PresentWindow, placement: FramePlacement,
                               backdrop: MTLTexture?, backdropWindow: PresentWindow,
                               canvas: ImageSize, serial: Int, zoom: Double, frozen: Bool = false,
                               completion: (() -> Void)? = nil) -> Bool {
        let request = PresentRequest(picture: texture, photoRect: photoRect, window: window,
                                     canvas: canvas, backdrop: backdrop,
                                     backdropWindow: backdropWindow)
        // The request is the exact thing the layer is asked to draw (geometry), kept
        // for tests that cannot read a `framebufferOnly` drawable back — and for the failure path,
        // which needs the geometry it tried.
        lastPresentRequest = request
        let ok = presenter.present(request, in: canvasView.metalLayer,
                                   wantsEDR: wantsExtendedDynamicRange,
                                   drawableSize: canvas, headroom: headroom,
                                   onComplete: completion)
        guard ok else { return false }
        // 544 — the reading that was actually applied to the pixels, on every path (settled frame,
        // frozen re-present, cache hit). This is the present-time number, not the one the texture was
        // rendered under.
        lastPresentedHeadroomForTesting = headroom
        recordBackdropPresent(window: window, backdropWindow: backdropWindow, drawn: backdrop,
                              placement: placement, pictureQuad: request.pictureQuad, serial: serial)
        recordPresent(PresentRecord(drawable: canvas, frameCanvas: frameCanvas,
                                    pictureQuad: request.pictureQuad,
                                    backdropQuad: request.backdropQuad, zoom: zoom,
                                    frozen: frozen))
        recordPresentTrace(texture, frameCanvas: frameCanvas,
                           pictureQuad: request.pictureQuad, canvas: canvas)
        // 068: the canvas the layer is now showing something for. A frozen draw is skipped when this is
        // already the canvas on screen — a gesture that stopped moving must stop drawing.
        lastPresentCanvas = canvas
        // 192: the frozen frame keeps the two rects apart — `presentRect` is the quad a replay paints
        // (the canvas), `photoRect` is where the picture is inside the texture, which is what 169's
        // crop-workspace rescale has to measure for the overlay to land on the picture edge.
        frozenFrame = FrozenFrame(texture: texture, photoRect: pictureRect ?? photoRect,
                                  presentRect: photoRect,
                                  frameCanvas: frameCanvas, canvas: canvas, window: window,
                                  backdropWindow: backdropWindow, placement: placement, zoom: zoom)
        // 188b — a real render *is* the frame's statement about the canvas geometry it was composed for.
        // A frozen re-present draws an older texture at a stretched window, so it must not claim the
        // current geometry; only the render that just landed can.
        if !frozen { lastCanvasGeometry = canvasGeometryKey() }
        // 2026-10-27: a frame that reached the layer is a free chance to re-read the screen's EDR budget
        // (the brightness slider moves it and posts no notification). One property read that ends in
        // "nothing changed" nine times out of ten — the histogram card's ceiling is the consumer.
        onFramePresented?()
        // 448 — a queued 自动 click runs **after** the frame that made the gate true reached the
        // layer, so its measurement is of the pixels the user is looking at.
        runPendingAutoIfReady()
        return true
    }

    /// The canvas of the last present that reached the layer.
    private var lastPresentCanvas: ImageSize?

    /// The frame on the canvas, with the geometry it was drawn with: what a live resize re-draws.
    ///
    /// It is deliberately **not** a `PresentRequest`: the request's quads belong to one canvas, and the
    /// whole point of freezing is that the canvas may change under it. Holding the *window* instead
    /// means `PresentWindow.stretched(to:from:)` can say "the same picture, on a different surface",
    /// and the quads come out of the same derivation as everything else.
    struct FrozenFrame {
        /// 借用：冻结期间由 `canvasTexture` 保活。**不要**套 `OwnedCanvasTexture` —— 冻结期间不能
        /// 被回收，类型上带一个 `recycle()` 只会诱人误调。
        let texture: MTLTexture
        /// Where the photograph is inside `texture` (the picture, not the canvas).
        let photoRect: ImageRect
        /// 192 — the quad the replay paints: the canvas' rect, which is the picture's at θ = 0.
        let presentRect: ImageRect
        let frameCanvas: ImageSize
        let canvas: ImageSize
        let window: PresentWindow
        let backdropWindow: PresentWindow
        let placement: FramePlacement
        let zoom: Double
    }
    var frozenFrame: FrozenFrame?

    // MARK: - geometry gestures (068)

    /// A gesture that moves the canvas. Two entry points the user names — dragging the window's edge
    /// and dragging the inspector's divider — plus the browser's divider, which is the same event
    /// stream one pane over.
    ///
    /// They are *one* type and *one* freeze, not two implementations: a divider drag does not start a
    /// window live resize (AppKit has no idea a plain `mouseDown` loop is resizing anything), so the
    /// workspace tells the canvas, and from there the rule is identical — no render while the hand is
    /// moving, one per runloop tick to follow it, one render at the size it stops on.
    public enum CanvasGeometryGesture: Hashable, Sendable {
        /// A window edge, held. Also implied by `NSWindow.inLiveResize`, so this one is a convenience.
        case windowLiveResize
        /// The inspector's (or the browser's) divider, held.
        case panelDivider
    }

    private var activeGeometryGestures: Set<CanvasGeometryGesture> = []
    /// How many gestures are held right now (a window edge and a divider at once is a real state).
    public var activeGeometryGestureCount: Int { activeGeometryGestures.count }
    /// Layout passes that fell inside a gesture (they drew a frozen frame and asked for no render).
    public private(set) var liveResizeLayouts = 0
    /// Render requests a gesture made while the hand was moving — the number a regression shows up in,
    /// and the one the acceptance test asserts is 0.
    public private(set) var liveResizeRenderRequests = 0
    /// Frozen draws the layer was actually handed, and the ones folded into a draw already queued for
    /// this runloop tick. "Forty layout passes, twenty draws" is these two numbers.
    public private(set) var frozenDrawCount = 0
    public private(set) var coalescedDrawCount = 0
    /// Frames that arrived while the hand was moving and were **not** drawn (068). A resize is not a new
    /// picture: the canvas is moving, so any frame landing now would re-fit the photograph under the hand
    /// into a size the next layout pass replaces. The release renders the exact final size instead.
    public private(set) var framesHeldDuringGesture = 0

    /// Is a gesture moving the canvas right now?
    ///
    /// `NSWindow.inLiveResize` is asked directly rather than trusted from the view messages: it is the
    /// documented source of truth (NSView.h: "inLiveResize can be called at any time to determine if
    /// the window is performing a live resize"), it costs nothing, and it makes the freeze independent
    /// of whether AppKit delivered `viewWillStartLiveResize` to a view this far down the hierarchy.
    public var isCanvasGeometryFrozen: Bool {
        if disableResizeCoalescing { return false }
        if !activeGeometryGestures.isEmpty { return true }
        return view.window?.inLiveResize ?? false
    }

    /// The window drag is in progress. Kept as the 067 name so the existing resize tests read the same,
    /// and implemented as the `.windowLiveResize` gesture so there is one code path.
    public var isLiveResizing: Bool { activeGeometryGestures.contains(.windowLiveResize) }

    public func beginLiveResize() { beginCanvasGeometryGesture(.windowLiveResize) }
    public func endLiveResize() { endCanvasGeometryGesture(.windowLiveResize) }

    public func beginCanvasGeometryGesture(_ gesture: CanvasGeometryGesture) {
        guard activeGeometryGestures.insert(gesture).inserted else { return }
        guard activeGeometryGestures.count == 1 else { return }
        liveResizeLayouts = 0
        releasedForCanvas = nil
        // The transition is measured against the canvas that is about to move: it cannot continue. The
        // teardown does not re-present here — the next layout pass draws the frozen frame, and it is
        // the pass that knows the new canvas.
        cancelZoomBridge(rePresent: false)
    }

    /// The hand let go. One render, at the canvas that is on screen now — see
    /// `releaseFrozenCanvasIfNeeded`.
    public func endCanvasGeometryGesture(_ gesture: CanvasGeometryGesture) {
        guard activeGeometryGestures.remove(gesture) != nil else { return }
        releaseFrozenCanvasIfNeeded()
    }

    /// The canvas the release already asked a frame for. Two callers can reach a release for the same
    /// final size (the gesture's own end, and the first layout pass after it); the canvas is the key,
    /// so the second one is the same intent and costs nothing.
    private var releasedForCanvas: ImageSize?

    /// A gesture ended: one render request, and only for a canvas that has not already been asked for.
    ///
    /// Deliberately not debounced: the final size always gets a frame, which a timer cannot promise
    /// (the user can outrun it). At 适应 the frame that comes back is laid out for the new viewport, so
    /// the picture re-fits by itself — that is the one camera change a gesture is allowed to cause.
    @discardableResult
    func releaseFrozenCanvasIfNeeded() -> Bool {
        guard liveResizeLayouts > 0, !isCanvasGeometryFrozen else { return false }
        liveResizeLayouts = 0
        guard let canvas = jobViewport(), canvas != releasedForCanvas else { return false }
        releasedForCanvas = canvas
        requestResizeRender()
        return true
    }

    /// One frozen draw per runloop tick, for the size the canvas has **when the tick runs** — which is
    /// the whole point: the passes in between are sizes nobody will ever see.
    private var frozenPresentQueued = false

    func scheduleFrozenPresent() {
        guard frozenFrame != nil else { return }
        if frozenPresentQueued {
            coalescedDrawCount += 1
            return
        }
        frozenPresentQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.frozenPresentQueued = false
            self.rePresentFrozenOnce()
        }
    }

    /// The frozen frame at the canvas on screen now — skipped when the last present already drew this
    /// canvas, so a gesture that stops moving stops drawing.
    @discardableResult
    private func rePresentFrozenOnce() -> Bool {
        guard viewportPixels != lastPresentCanvas else { return false }
        return rePresentFrozen()
    }

    /// Draw the frame that is on the canvas again, with the geometry it was drawn with, on the canvas
    /// that is on screen now (067).
    ///
    /// This is the whole of what a gesture does to the picture:
    ///
    ///   · **smaller canvas** → the same picture at the same pixels, cropped by the surface. No
    ///     rescaling, because the window is stretched by the canvas ratio and the quad comes out
    ///     unchanged (`PresentWindow.stretched`).
    ///   · **larger canvas** → the same picture at the same pixels, and the area the surface grew by is
    ///     filled by the **low-resolution whole picture through the same map** — the backdrop's quad is
    ///     derived from the backdrop window, which is stretched alongside, so its content lands where
    ///     that content belongs. So a grown window shows more of the photograph's surroundings at
    ///     preview resolution instead of a grey or black band.
    ///   · **no backdrop cached yet** (a document opened seconds ago) → that area is the canvas colour
    ///     `#202020`. Never black, never stretched: the fallback is the clear colour, in that order.
    @discardableResult
    func rePresentFrozen() -> Bool {
        guard let frozen = frozenFrame, let presenter else { return false }
        let canvas = viewportPixels
        var window = frozen.window.stretched(to: canvas, from: frozen.canvas)
        var backdropWindow = frozen.backdropWindow.stretched(to: canvas, from: frozen.canvas)
        // 169 §1 — 裁切 is a *precision* view of the whole picture: a window drag must scale the
        // picture and the crop frame by the **same** ratio in every pass. 067's frozen present keeps
        // the picture's pixel geometry (correct for the loupe, where a drag must not stretch the
        // photo), which left the frame re-projected against the new viewport while the picture was
        // still the old one — 「画布不动但裁切框被限制 90%，松手才一起跳」. In the crop workspace only,
        // re-present the frozen picture through the ratio of the two projections, about the picture's
        // own centre, and hand the overlay the same geometry (it already uses the new framing).
        if cropTool.isActive,
           let scaled = cropFrozenScale(frozen, canvas: canvas) {
            window = scaled.window
            backdropWindow = scaled.backdrop
        }
        // The gate is geometric and is asked about the **stretched** window: a frame that covered the
        // canvas at the old size may no longer cover it at the new one, and that is exactly when the
        // backdrop is wanted. `nil` (nothing cached for this document) leaves the clear colour.
        let drawn = backdropTexture(for: window)
        let ok = presentCanvas(presenter, texture: frozen.texture, photoRect: frozen.presentRect,
                               pictureRect: frozen.photoRect,
                               frameCanvas: frozen.frameCanvas, window: window,
                               placement: frozen.placement,
                               backdrop: drawn, backdropWindow: backdropWindow, canvas: canvas,
                               serial: 0, zoom: frozen.zoom, frozen: true)
        if ok { frozenDrawCount += 1 }
        return ok
    }

    /// 169 §1 — the frozen picture's new window, as the ratio between the **new** projection's
    /// picture rect and the one that is already on the layer. `nil` when the two agree (a pan, or a
    /// resize that did not move the picture) or the geometry is degenerate.
    ///
    /// Uniform by construction (`min` of the two axis ratios): a frozen texture must never be
    /// stretched (「变扁」), and the workspace's fit is uniform anyway. The origin centres the old
    /// picture on the new one, so the frame — which the overlay projects from the same new viewport —
    /// lands on it edge for edge.
    private func cropFrozenScale(_ frozen: FrozenFrame, canvas: ImageSize)
        -> (window: PresentWindow, backdrop: PresentWindow)? {
        guard let framing = framing() else { return nil }
        let mapping = framing.mapping(of: viewState)
        let a = mapping.frameView(frameX: 0, frameY: 0)
        let b = mapping.frameView(frameX: framing.sourceWidth, frameY: framing.sourceHeight)
        let newRect = CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
                             width: abs(b.x - a.x), height: abs(b.y - a.y))
        let q = frozen.photoRect
        let texW = Double(max(frozen.frameCanvas.width, 1))
        let texH = Double(max(frozen.frameCanvas.height, 1))
        let oldCanvasW = Double(max(frozen.canvas.width, 1))
        let oldCanvasH = Double(max(frozen.canvas.height, 1))
        guard let shown = frozen.window.canvasRect(ofTexture: Double(q.x) / texW,
                                                   Double(q.y) / texH,
                                                   Double(q.width) / texW,
                                                   Double(q.height) / texH) else {
            return nil
        }
        let oldRect = CGRect(x: shown.x * oldCanvasW, y: shown.y * oldCanvasH,
                             width: shown.width * oldCanvasW, height: shown.height * oldCanvasH)
        guard oldRect.width > 1e-6, oldRect.height > 1e-6,
              newRect.width > 1e-6, newRect.height > 1e-6 else { return nil }
        let rx = Double(newRect.width) / Double(oldRect.width)
        let ry = Double(newRect.height) / Double(oldRect.height)
        guard rx.isFinite, ry.isFinite, rx > 0, ry > 0 else { return nil }
        let r = min(rx, ry)
        guard abs(r - 1) > 1e-9 else { return nil }
        let originX = Double(newRect.midX) - r * Double(oldRect.midX)
        let originY = Double(newRect.midY) - r * Double(oldRect.midY)
        return (Self.scaledWindow(frozen.window, scale: r, originX: originX, originY: originY,
                                  canvas: canvas, oldCanvas: frozen.canvas),
                Self.scaledWindow(frozen.backdropWindow, scale: r,
                                  originX: originX, originY: originY,
                                  canvas: canvas, oldCanvas: frozen.canvas))
    }

    /// Apply the canvas map `p_old = (p_new − origin) / r` to a window that was expressed on the old
    /// canvas. `PresentWindow`'s own `stretched` does the `r == 1` case (a pure resize of the canvas
    /// around the picture); this is its uniform-scale sibling.
    private static func scaledWindow(_ window: PresentWindow, scale r: Double,
                                     originX: Double, originY: Double,
                                     canvas: ImageSize, oldCanvas: ImageSize) -> PresentWindow {
        let ow = Double(max(oldCanvas.width, 1)), oh = Double(max(oldCanvas.height, 1))
        let nw = Double(max(canvas.width, 1)), nh = Double(max(canvas.height, 1))
        guard r.isFinite, r > 0 else { return window }
        let u0 = Double(window.u0) - originX * Double(window.du) / (r * ow)
        let v0 = Double(window.v0) - originY * Double(window.dv) / (r * oh)
        let du = Double(window.du) * nw / (r * ow)
        let dv = Double(window.dv) * nh / (r * oh)
        return PresentWindow(u0: Float(u0), v0: Float(v0), du: Float(du), dv: Float(dv))
    }

    func present(frame: FrameResult, renderMilliseconds: Double, state: LoupeViewState,
                         storeKey: CanvasFrameCache.Key? = nil,
                         storeAttempt: CanvasCacheStoreAttempt? = nil,
                         fromCanvasCache: Bool = false,
                         cachePhoto: String? = nil,
                         origin: String = "render",
                         allowStaleCamera: Bool = false) {
        guard let presenter else {
            lastPresentError = "no Metal presenter"
            return
        }
        // 535 — this frame is on its way to the layer, so it is one store attempt. A refusal that
        // the request already decided (edit drag / preview rung) is counted here,
        // once; the early exits below count themselves only when the frame was otherwise eligible.
        if let storeAttempt {
            canvasCacheStoreAttempts += 1
            if let reason = storeAttempt.reason {
                recordCanvasCacheStoreSkip(reason, storeAttempt)
            }
        }
        // 440 — the ownership travels **with** the texture. `makeFrame` stamped `.graph(the graph)`;
        // a canvas-cache hit's `frameResult()` carries `.cacheCopy`. Nothing below decides it again.
        let frameCanvas = OwnedCanvasTexture(texture: frame.texture, owner: frame.owner)
        // 583 — **the canvas is the camera, not just the document.** A frame rendered for another
        // camera is another zoom level's pixels: presenting it would put an old crop up while the
        // percentage, the mask chrome and the projection are already the new camera's (the user's
        // 「显示的是另一个缩放级别下的蒙版区域」). This is the one gate every present path goes
        // through, so an in-flight frame that lost the race with a pan, a pinch or a stop change is
        // recycled here instead of reaching the layer.
        //
        // `allowStaleCamera` is the explicit marker for the two frames that are *meant* to be old
        // (the frozen/stale-canvas replay, and the bridge's held frame when it is legitimate). The
        // counter-proof switch `forceStaleCanvasPresent` keeps its old meaning for 066's test.
        //
        // 592 — one more legitimate late frame: a frame from the same mode and stop whose only
        // difference is the pan centre. It is the picture one tick behind, not another zoom level's
        // crop; it is presented and counted in `stalePanPresents`. `staleCameraDrops` keeps its 583
        // meaning (another scale/mode/document), so its observation surface is unchanged.
        //
        // 592b — the count belongs here, *before* the gate: a pan frame comes in marked
        // `allowStaleCamera == true`, so the gate below is skipped entirely. Counting inside it made
        // `stalePanPresents` stay at 0 on the shipped path.
        if allowStaleCamera, state != currentCamera, state.sameScale(as: currentCamera) {
            stalePanPresents += 1
        }
        if !allowStaleCamera, !forceStaleCanvasPresent, state != currentCamera {
            if !(Self.allowStalePanFrames && state.sameScale(as: currentCamera)) {
                // Same-scale late frames are presented by the 592 allowance; their count is taken
                // above, where the marked (`allowStaleCamera`) pan frames are counted.
                staleCameraDrops += 1
                if let storeAttempt, storeAttempt.reason == nil {
                    recordCanvasCacheStoreSkip(.staleCamera, storeAttempt)
                }
                frameCanvas.recycle(on: queue)
                // The camera on screen still needs its own frame: one request, coalesced with whatever
                // is already in flight by the viewport renderer.
                requestViewportRender()
                return
            }
        }
        // 340 — **one** snapshot for the whole present. The graph this frame's texture belongs to and
        // the photo it is of are two facts of the same frame: reading them separately let a frame land
        // in between and pair this texture with the next picture's graph.
        let presented = frameState
        // 065 (H2) / 065b: a frame landing is the frame graph moving on — the new photo's first frame,
        // which is exactly when the bottom image this photo asked for at the open can be made. The
        // request is answered here, behind that frame, never in front of it.
        //
        // 235: the ask must survive the open itself. A cold start can run `cancelPendingFrames` from
        // the grid-mode observation *after* the open armed it (the module switch and the selection
        // arrive in two turns), and that function clears `backdropWanted`. The first frame of the
        // photo is the moment the ask is due, so it is re-stated here — one render, not a loop.
        if awaitingFirstFrameContent { backdropWanted = true }
        serveWantedBackdrop()
        if let at = photoSwitchTime {
            photoSwitchTime = nil
            lastPhotoSwitchFirstFrameMilliseconds = (CACurrentMediaTime() - at) * 1000
        }
        // 583 — a frame for **the camera on screen** is better than the picture the bridge is
        // carrying: the old frame was rendered before the document (a just-enabled 显示蒙版) or the
        // camera moved on, and holding it until the animation's end is how a continuous gesture spent
        // its whole length on one stale texture. End the bridge without drawing its stop, then let
        // the frame below take the layer through the normal path.
        //
        // Anything else (a frame for a camera we have already left) was dropped by the gate above;
        // the only frames that can still arrive here with the bridge up are the explicit frozen ones,
        // and those go straight to the layer as before.
        if zoomBridge != nil, !allowStaleCamera {
            if zoomBridgeAllowsFreshPresentation {
                endZoomBridgeForIncomingFrame()
            } else {
                // A click's stop change is still the old 180 ms slide: the target's frame is held and
                // handed over by `finishZoomBridge` at `.whole` (the 370 ③ bit-exact end). Only a
                // bridge that replaced another one — a continuous gesture — lets it cut in early.
                if let old = pendingFrame {
                    // Superseded either way: a frame for the same camera that arrived later is the
                    // better one, and a frame for a camera we are no longer going to is not ours.
                    if old.state != state {
                        zoomBridgePendingDrops += 1
                        if let attempt = old.attempt, attempt.reason == nil {
                            recordCanvasCacheStoreSkip(.heldByZoomBridge, attempt)
                        }
                    }
                    old.canvas.recycle(on: queue)
                }
                pendingFrame = (frame, frameCanvas, renderMilliseconds, state, storeKey: storeKey,
                                attempt: storeAttempt)
                zoomBridgeCoveredPresents += 1
                return
            }
        }
        // 438 — **a canvas-cache copy is not a render-graph texture.** On a cache hit there is no graph
        // that produced this frame; `presented.graph` is whatever picture was on the canvas before (the
        // previous photo's, mid-switch). Recording that pair as `canvasTexture` and recycling it when
        // the next frame landed handed the cache's own copy to a pool — and a pool hands its idle
        // textures out as stage destinations, so the cache entry's pixels became whatever the last
        // render wrote there. That is the black canvas with a 1 px ring of the previous occupant's
        // pixels, and why a re-decode (a new, empty pool) repaired it until the next edit render.
        //
        // 440 — that rule is now a field: `frame.owner` is `.cacheCopy` on the cache path, so
        // `frameCanvas.recycle()` is a no-op there. Nothing is left for a caller to decide.
        // 118: the new frame landed. If it carries the revision the release committed — or anything
        // newer — this is the real white balance, so the simulation is dropped **before** the draw:
        // one atomic switch from old-frame×gain to the new frame, never a flash of the old pair.
        //
        // 144: dropping the simulation is also the moment the backdrop's source changes. The cache is
        // keyed by `source=preview` while the drag is live; the settled frame's key is the document's,
        // so a stale preview texture is released here rather than left to claim a digest the pixels on
        // screen no longer have. One generation is asked for **now**, behind the settled frame: that
        // is the next time the bottom image is needed, and it is once per gesture rather than once per
        // preview tick or per frame.
        let settledWhiteBalancePreview = whiteBalancePreview?.awaitingRevision.map {
            frame.editRevision >= $0
        } ?? false
        if settledWhiteBalancePreview {
            finishWhiteBalancePreview()
            backdropWanted = true
        }
        // 144: any frame whose source differs from the cached bottom image retires it. This is the
        // generic half of "a formal frame replaces a preview": an undo/redo or a rung switch lands
        // with a digest the cache cannot honestly answer for.
        invalidateBackdropIfSourceMoved()
        // Serve the request the settle just armed, behind the frame that is about to reach the canvas.
        if backdropWanted { serveWantedBackdrop() }
        // Task 028: the mask UI measures its normalised geometry against the frame the renderer
        // actually ingested (upright, EXIF orientation already applied). Published here — on the main
        // thread, next to the pixels it belongs to — because the catalog row describes the whole file,
        // not the rung this frame was made from, and mixing the two made a serial portrait drag render
        // as a landscape-shaped ellipse.
        //
        // 231 — **full-resolution source pixels, not the rung's.** `frame.sourceSize` is the
        // size of the *buffer* this frame was made from (the 0.5 preview rung is half-size), while
        // `framing()` divides by `decodeScale` and describes the whole file. The crop tool takes its
        // frame from this publication (`maskSourceSize`) and its projection from `framing()`, so
        // publishing the rung's size made the two disagree by exactly the rung's scale factor: on the
        // 0.5 rung a `.full` crop was projected as a top-left quarter and only jumped to the whole
        // picture once the 1.0 rung landed. Dividing here makes the publication rung-independent and
        // value-for-value the same frame `framing()` draws.
        //
        // 298 — **published after the stand-in and the matte come down, not before.** The publication
        // re-places the stand-in through `framing()`, and on the 0.5 rung the old mapping measured it
        // half-size; doing that before this present's `presentCanvas` left the wrong rect on screen
        // for the drawable wait. Publishing once the photo is actually on the layer means no frame is
        // ever drawn with a stand-in rect that disagrees with the photograph's quad.
        let canvas = viewportPixels
        // 068: **while the hand is moving, nothing new goes on the canvas.** A frame that lands now was
        // either rendered for a canvas the hand has already left, or for this one — but fitted into a
        // size the next tick replaces. Drawing either re-fits the photograph under the hand, which is
        // the movement being reported; the frozen frame stays where it is and the release renders the
        // exact final size. A canvas with nothing on it is the one exception: with no frame to hold, the
        // arriving frame is the best picture there is.
        if !forceStaleCanvasPresent, isCanvasGeometryFrozen, frozenFrame != nil {
            framesHeldDuringGesture += 1
            frameCanvas.recycle(on: queue)
            // 535 — the hand is still moving; the frame is dropped before the layer, so there is
            // nothing to copy. The release's own frame will make a fresh attempt.
            if let storeAttempt, storeAttempt.reason == nil {
                recordCanvasCacheStoreSkip(.heldByFrozenCanvas, storeAttempt)
            }
            return
        }
        // 066's stale-canvas rule, kept (067 does not make it unnecessary): a frame rendered for another
        // canvas cannot be drawn here **as if it filled this one** — the quads are pixel rectangles of
        // the canvas the frame was rendered for, so a full-bleed present of an old-canvas frame is the
        // photograph at another aspect, the reported 「变扁」.
        //
        // What it *can* do is what a live resize does: keep its own pixel geometry and let this surface
        // crop or extend it (`PresentWindow.stretched`). That is the difference between "the picture is
        // stretched into the window" and "the window changed around the picture" — and it means a frame
        // that lost the race with a resize is one correct frame rather than a blank canvas. A frame for
        // this canvas is requested on top; only if one can be made, since re-requesting the same canvas
        // would be a loop.
        let staleCanvas = !forceStaleCanvasPresent && canvas != frame.canvas
        if staleCanvas {
            canvasMismatchDrops += 1
            // 535 — a stretched redraw of another canvas' pixels is not this canvas' frame.
            if let storeAttempt, storeAttempt.reason == nil {
                recordCanvasCacheStoreSkip(.staleCanvas, storeAttempt)
            }
        }
        // The frame that is about to be replaced: it stays out of the render pool until this one's
        // drawable is committed (the bridge may still be sampling it), and is recycled then.
        let replaced = canvasTexture
        let t0 = CFAbsoluteTimeGetCurrent()
        // A settled frame is the whole picture at the canvas size, so `window: .whole` covers the
        // canvas and the pass gets no backdrop — the rule is the window's, not this call site's.
        let settledWindow = staleCanvas
            ? PresentWindow.whole.stretched(to: canvas, from: frame.canvas)
            : PresentWindow.whole
        // 058: which part of the picture this frame holds and where the photograph sits inside it —
        // the camera's own mapping, the same one `canvasContent` stores below. Recorded even though a
        // covering present draws no backdrop: the record must still say what a backdrop *would* have
        // been read through, and the settled present is where `.whole` frame and picture windows coincide.
        let settledPlacement = framing(viewport: frame.canvas)
            .map { $0.framePlacement(of: $0.mapping(of: state)) } ?? .whole
        let settledBackdropWindow = backdropWindow(for: settledWindow, settledPlacement)
        let drawn = backdropTexture(for: settledWindow)
        // 067: the photograph's rect inside the frame texture is the *only* geometry this present
        // supplies — the quad on the canvas follows from it and from the window. There is no optional
        // "pass the rect if you remember" argument any more, which is what used to turn a letterboxed
        // frame into a black band.
        let ok = presentCanvas(presenter, texture: frame.texture, photoRect: frame.presentRect,
                               pictureRect: frame.photoRect,
                               frameCanvas: frame.canvas, window: settledWindow,
                               placement: settledPlacement, backdrop: drawn,
                               backdropWindow: settledBackdropWindow, canvas: canvas, serial: 0,
                               zoom: frame.zoom, frozen: staleCanvas) { [weak self] in            guard let self else { return }
            replaced?.recycle(on: queue)
        }
        let presentMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        // The layer refused the 16-bit drawable and fell back to 8-bit sRGB: re-render once with
        // sRGB primaries so the colours match the layer's colour space.
        if presenter.storage == .srgb8, frame.primaries != .sRGB {
            frameCanvas.recycle(on: queue)
            lastPresentError = presenter.lastFailure
            // An 8-bit drawable cannot carry values above 1 either: drop the ceiling back to SDR
            // before the next render instead of presenting clipped highlights.
            refreshDisplay()
            scheduleRender()
            return
        }
        if !ok {
            lastPresentError = presenter.lastFailure
            frameCanvas.recycle(on: queue)
            retryPresentLater()
            return
        }
        // 235 — the real frame is on the layer. Record what the eye saw until this instant (the
        // acceptance's content enum) and then take the stand-in down. Both happen only on a
        // successful present: a refused drawable must keep the thumbnail, not uncover the matte.
        // 434 — a cached canvas is the new photo's own pixels, even though `frameState`'s graph still
        // belongs to the previous picture (no render has run yet). Naming the photo from the key keeps
        // `presentedPhoto` from claiming the old one.
        let currentPhoto = cachePhoto ?? presented.graphPhoto ?? backdropPhotoKey
        if awaitingFirstFrameContent {
            if fromCanvasCache {
                // 5.1 — the cached canvas replaces the 1920 px stand-in, so it must not be recorded
                // as what the eye saw.
                firstFrameContent = .canvasCache
            } else if firstFramePlaceholderPhoto != nil, canvasView.isShowingFirstFramePlaceholder {
                firstFrameContent = .displayThumbnail
            } else if let presented = presentedPhoto, presented != currentPhoto {
                firstFrameContent = .previousPhoto
            } else if lowResFullFrame != nil {
                firstFrameContent = .lowResFullFrame
            } else {
                firstFrameContent = .blank
            }
            awaitingFirstFrameContent = false
        }
        if firstFramePlaceholderPhoto != nil {
            canvasView.hideFirstFramePlaceholder()
            firstFramePlaceholderToken?.cancel()
            firstFramePlaceholderToken = nil
            firstFramePlaceholderPhoto = nil
            firstFramePlaceholderPixelSize = nil
            firstFramePlaceholderOrientation = nil
        }
        // 258 — the new photo's pixels are on the layer now; the matte cover is no longer hiding
        // anything (and leaving it up would hide the picture itself).
        canvasView.endPhotoSwitchCover()
        // 298 — the new ingested source is published only now: the stand-in is down, so the
        // re-placement inside cannot paint a half-size rect between this present and the matte's
        // teardown. `presentCanvas` above still ran on the frame's own geometry (settledPlacement).
        //
        // 443 — **only a frame the graph rendered has an ingest to publish.** A canvas-cache hit
        // carries `.cacheCopy` and `sourceSize == nil`; registering the snapshot's graph (the
        // previous picture's, mid-switch) as this photo's source was exactly the bug. The real frame
        // that follows publishes normally. The photo travels on the frame, so a late frame of the
        // previous picture is refused by `publishIngestedSource` even if it arrives after the switch.
        if case .graph = frame.owner {
            publishIngestedSource(frame.sourceSize, decodeScale: Double(frame.decodeScale),
                                  photo: frame.photo)
        }
        presentedPhoto = currentPhoto
        // The pixels on the layer are `frame.texture` now, and they must stay alive for as long as a
        // bridge may re-sample them.
        canvasTexture = frameCanvas
        presentation.hold(frameCanvas, reason: "gesture")
        presentation.show(.frame(frameCanvas, settled: !fromCanvasCache), reason: "present")
        // 067: kept — not for the matte (there is none any more) but because it is the **only** thing
        // that says where the photograph is inside the texture on the canvas. Every present that
        // re-draws this frame (a bridge, a teardown, a window drag) derives its quad from it.
        // 192: the *canvas'* rect, because every later present that re-draws this frame (a bridge,
        // a teardown, a window drag) asks this number "how much of the layer is canvas".
        canvasPicture = (frame.presentRect, frame.photoRect, canvas)
        // The frame landed at its own canvas: ask for one for the canvas that is on screen, if the
        // renderer can produce it. (A stale frame is presented frozen, not dropped — see above.)
        if staleCanvas, jobViewport() != frame.canvas { requestResizeRender() }
        presentRetries = 0
        // A new frame is a new answer for whatever the pointer is over: the readback throttle is keyed
        // on this serial, so the next move re-reads instead of trusting the previous picture's texel.
        frameSerial += 1
        // These pixels are now what the canvas carries, and they were laid out for `state` — the
        // projection a later bridge has to start from.
        if let framing = framing(viewport: frame.canvas) {
            let mapping = framing.mapping(of: state)
            canvasContent = (mapping, frame.content, framing.framePlacement(of: mapping))
        }
        lastFrame = frame
        lastPresentError = nil
        // A new frame is a new answer for the pixel under the pointer, and since 2026-10-27 it is also
        // a new `sceneLinearSample`: the row must follow the picture without waiting for the next mouse
        // move, or a pan would leave the previous frame's numbers on screen while the pixels move under
        // a still cursor. The (frame, texel) throttle makes this one read per frame.
        if pointerCanvasPoint != nil { refreshPointerReadout() }
        recordMeasurements(frame)
        // 434 — the frame is on the layer and this is a settled canvas: keep a copy. A stale-canvas
        // frozen present is a stretched redraw, not this canvas' pixels, so it is never stored.
        if !fromCanvasCache, !staleCanvas, let key = storeKey ?? storeAttempt?.key {
            if canvasFrameCache.store(frame, key: key) {
                settledFramePresents += 1
            } else if let storeAttempt {
                recordCanvasCacheStoreSkip(.copyFailed, storeAttempt)
            }
        }
        lastTimings = FrameTimings(decode: frame.decodeMilliseconds,
                                   render: frame.renderMilliseconds,
                                   present: presentMs,
                                   total: frame.decodeMilliseconds + frame.renderMilliseconds,
                                   decodeScale: frame.decodeScale,
                                   zoom: frame.zoom,
                                   window: frame.window)
        if awaitingFirstFrame {
            firstFrameMilliseconds = renderMilliseconds
            awaitingFirstFrame = false
        } else {
            secondFrameMilliseconds = renderMilliseconds
        }
        if let caps = frame.capabilities { session?.recordCapabilities(caps) }
        // 532 — the frame is on the layer: record which frame it was, in order. The sequence is the
        // observation surface the present-order suites read; it is written here, on the one path
        // every present goes through.
        lastPresentedScale = frame.decodeScale
        lastPresentedState = state
        framePresentLog.append(FramePresentRecord(photo: frame.photo, kind: origin,
                                                  decodeScale: frame.decodeScale,
                                                  fromCanvasCache: fromCanvasCache,
                                                  camera: state, liveCamera: currentCamera,
                                                  showMaskID: frame.edit.showMaskID,
                                                  staleCameraAllowed: allowStaleCamera
                                                      || forceStaleCanvasPresent))
        if framePresentLog.count > 512 {
            framePresentLog.removeFirst(framePresentLog.count - 512)
        }
        canvasView.metalLayer.setNeedsDisplay()
    }

    /// 231 — the rung-free version of the size above: the buffer's pixels divided by
    /// the scale it was decoded at, i.e. the **whole file's** upright frame. That is the frame
    /// `framing()` already describes (`decoded / decodedScale`), so publishing this makes the crop
    /// tool's source and the projection's source the same number at every rung.
    static func fullSourceSize(rung: ImageSize, decodeScale: Double) -> ImageSize {
        let ds = decodeScale.isFinite && decodeScale > 0 ? decodeScale : 1
        return ImageSize(width: max(1, Int((Double(rung.width) / ds).rounded())),
                         height: max(1, Int((Double(rung.height) / ds).rounded())))
    }

    /// The one writer of `session.ingestedSourceFrame`, so the rung → source division cannot be
    /// forgotten on one path and remembered on another.
    ///
    /// 443 — **the size is registered only for the photo it describes.** `photo` is the frame's own
    /// identity, not the live anchor: a frame that was rendered for the previous picture can land
    /// after the switch, and reading `anchorAsset` at publication time was what filed its size under
    /// the new photo (a portrait stand-in placed through a landscape source rect). The guard drops
    /// that late frame instead; the new photo's real frame publishes when it lands.
    private func publishIngestedSource(_ rung: ImageSize?, decodeScale: Double, photo: String) {
        guard let rung, let anchor = session?.anchorAsset,
              photo == ladderIdentity(anchor) else { return }
        let assetID = anchor.id
        let size = Self.fullSourceSize(rung: rung, decodeScale: decodeScale)
        session?.ingestedSourceFrame = (assetID, size)
        // 290 — a stand-in that is still up was placed from the fallback (stored dimensions after the
        // EXIF swap). Now the real upright frame is known; re-place it through the same resize path so
        // a decode's one-pixel difference cannot leave it a hair off the frame that follows.
        refreshFirstFramePlaceholderGeometry()
        // 249 — canvasV1 heal spots are converted once the **exact** S1 frame is known. Doing it here
        // (instead of inside `EditModel.init(from:)`) is what lets radius/offset scale by the real
        // frame short edge; the renderer also converts on the fly for documents that never enter the
        // loupe (thumbnails, export, `photonsctl`).
        session?.migrateHealSpots(sourceSize: size)
        // 330 — same door, one space over: a pre-330 crop is a rect of the photograph; on a keystoned
        // document that rect's image on screen is a quadrilateral. The conversion needs the exact
        // frame, so it happens here and not at decode.
        session?.migrateCropToCanvasSpace(sourceSize: size)
    }

    /// 231 test seam — drive the **shipped** publication without a Metal present (the harness has no
    /// presenter), so a test can prove the crop entry sees the full frame on the 0.5 rung.
    ///
    /// 443 — `photo` defaults to the live anchor so the 231/290 callers keep describing the photo they
    /// are on; a test passes a **different** identity to prove the publication refuses it.
    func publishIngestedSourceForTesting(rung: ImageSize, decodeScale: Double,
                                         photo: String? = nil) {
        let name = photo ?? session?.anchorAsset.map(ladderIdentity) ?? ""
        publishIngestedSource(rung, decodeScale: decodeScale, photo: name)
    }

    /// 231 test seam — install a decoded rung (and the identity it belongs to) the way `makeFrame`
    /// leaves it, so `framing()` can describe a real file from a tiny synthetic buffer.
    func installDecodedRungForTesting(_ image: LinearImage, scale: Double) {
        installDecodedRungForTesting(image, scale: scale, identity: backdropPhotoKey)
    }

    /// 333 probe seam — the same write with the identity passed in, so a **second queue** can land a
    /// rung without reading `session` (`backdropPhotoKey`) off the main thread. Exactly the fields
    /// `makeFrame` writes at 6415–6419.
    func installDecodedRungForTesting(_ image: LinearImage, scale: Double, identity: String?) {
        var next = frameState
        next.image = image
        next.scale = scale
        next.identity = identity
        frameBox.store(next)
    }

    public var decodeSeconds: Double { decodeMilliseconds / 1000 }

    /// Retries already spent on a frame the canvas refused to take.
    private var presentRetries = 0
    /// Hard cap: a canvas that never becomes drawable (a headless test surface, a window that is
    /// never ordered in) must not keep a render loop alive.
    private static let maxPresentRetries = 4

    /// The canvas had no drawable yet — which is what the **first** frame after entering the loupe
    /// meets, because a `CAMetalLayer` hands out drawables only once it is in a visible window with a
    /// size. Without this the photo stayed black until any camera change re-rendered it (the reported
    /// bug: "点进编辑界面不会自动加载照片，得缩放一下"), since a settled layout schedules no further
    /// frame.
    ///
    /// Four attempts, 120 ms apart, the same frame each time: long enough for a window being ordered
    /// in or a resize to settle, short enough that it never competes with a real gesture (any new
    /// request goes through the normal single-flight path and the counter resets on success).
    private func retryPresentLater() {
        guard presentRetries < Self.maxPresentRetries, autoRenderEnabled else { return }
        presentRetries += 1
        let attempt = presentRetries
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12 * Double(attempt)) { [weak self] in
            guard let self, self.lastFrame == nil || self.lastPresentError != nil else { return }
            self.scheduleRender()
        }
    }



    /// The fraction of the picture a frame must hold before its pixels may be published as the
    /// picture's histogram. 0.999 leaves room for the integer rounding the renderer does on a window
    /// rect — `RenderGraph.plan` already normalizes a window that covers the whole frame to "no
    /// window", so a frame this close is the whole picture by the renderer's own reckoning.
    static let histogramWholePictureCoverage = 0.999

    /// 534 — how close a **0.5-rung** measurement has to be to the full-rung one before the early
    /// publish is allowed. The dispatch's defaults: bucket counts within 2 %, and the 削顶 fraction
    /// (read off the bins, 464) within 0.1 percentage point.
    ///
    /// "Bucket-count relative error" is measured the way `HistogramTests` measures the GPU
    /// reduction's error: a bucket's count relative to the **picture's own total**, i.e. how much of
    /// the photograph moved out of (or into) one bucket. Raw per-bin ratios against the full count
    /// are dominated by v9's resolution-dependent denoise, not by the plot's shape, and would reject
    /// the preview even when no bucket moves by a visible amount.
    ///
    /// These are asserted by `HistogramPersist534Tests` against real fixtures (a portrait, a
    /// landscape and a high-contrast picture). If a future renderer change breaks them the test says
    /// so instead of the card quietly showing an approximate plot.
    static let histogramPreviewBinRelativeTolerance = 0.02
    static let histogramPreviewClippedAbsoluteTolerance = 0.001

    /// 534 — reverse gate ①: replace the pixel digest with another algorithm. Production leaves it
    /// `nil`, so the only digest is `CanvasFrameCache.pixelEditDigest`.
    var histogramPixelDigestForTesting: ((EditModel) -> String)?


    /// 457 — the reverse gate: make `histogramRungScale` answer with the frame's old behaviour (the
    /// preview rung) so a test can show that this is exactly what measured twice and wrote
    /// `…-s0.5`. `nil` in production.
    var histogramCanonicalRungOverrideForTesting: Float?

    // MARK: status strip

    /// 547 — the acceptance reads the two real labels (their frames and their styles), not a copy.
    var statusChipForTesting: LoupeStatusChip { statusChip }

    private func updateStatusChip(projection: LoupeFraming? = nil) {
        // 333 ④ — one projection for the chip **and** the pill: `statusText → zoomLabel → camera` and
        // `syncZoomSlider → currentZoomStop → camera` used to build it twice more per camera change.
        let projection = projection ?? framing()
        statusChip.text = statusText(projection: projection)
        statusChip.showsOriginal = showOriginal
        statusChip.tooltip = displayHeadroom.detailText
        layoutStatusChip()
        syncZoomSlider(projection: projection)
    }

    func layoutStatusChip() {
        statusChip.layout(in: container.bounds)
    }

    // MARK: the fixed-stop zoom slider (canvas, top-right)

    func layoutZoomSlider() {
        // 2026-10-27 用户要求普通模式也放上方: the pill is in the **top-right** corner in *both*
        // modes — ordinary and 裁切. The branch that used to send ordinary mode to the bottom-right is
        // gone, and so is the reason it existed: the crop bar is centred at the bottom of the canvas,
        // so the bottom-right corner is exactly where two chrome rectangles overlap. One corner for
        // every mode means the reader never has to look for the control after entering the tool.
        zoomSlider.placement = .topRight
        zoomSlider.layout(in: container.bounds)
    }

    /// Push the camera into the pill: the readout, the tick tints and the thumb.
    ///
    /// Every camera change already runs through `updateStatusChip()` (`setViewState` is the single
    /// writer of `viewState`), so ⌘=, ⌘−, the wheel, a pinch and ⌘0 all land here — the pill can
    /// never disagree with the canvas about where the camera is.
    private func syncZoomSlider(projection: LoupeFraming? = nil) {
        let projection = projection ?? framing()
        // `currentZoomStop` is nil exactly in fit; the fit ratio is passed only so the thumb can be
        // *displayed* at its continuous position — it is never a snap target.
        //
        // 082: `zoom` is the camera's own number, so a crop session's frame-inscribed ceiling (which is
        // not a rung) prints as itself on the chip instead of the neighbouring stop's label.
        zoomSlider.update(zoomStop: currentZoomStop(projection: projection),
                          fitZoom: projection?.fitZoom,
                          zoom: viewState.isActualSize ? viewState.zoom : nil)
    }

    /// Slider-originated zoom: **always around the canvas centre**.
    ///
    /// Deliberately *not* `zoom(to:)`: that one anchors on `cursorAnchor()`, and while the pointer
    /// is on the slider it is not over the canvas at all, so a cursor anchor would name a stale or
    /// nonsense pixel. "通过滑动条缩放默认从中心" — the picture grows around the middle of the
    /// viewport.
    ///
    /// ⌘= / ⌘− / 显示 ▸ 倍率 / the wheel / the pinch keep their cursor anchor (the behaviour the
    /// user has already signed off on). This is the only entry point that is centred — do not
    /// "unify" the two.
    public func zoomFromSlider(to stop: Double) {
        // `nil` → `canvasCentrePoint()` inside `zoom(to:aroundView:)`.
        zoom(to: stop, aroundView: nil)
    }
}

extension CanvasFrameCache.CachedCanvas {
    /// 443 — 434's cached frame, told which photo it is of. The cache entry's own value has no
    /// session to ask (`frameResult()` builds it from pixels and geometry alone); its **key** names
    /// the photo, so the caller hands it over here instead of present guessing from the live anchor.
    func frameResult(photo: String) -> LoupeController.FrameResult {
        var frame = frameResult()
        frame.stamp(photo: photo)
        return frame
    }
}

/// A frame the loupe's queue path could not produce — because it must never develop one itself.
///
/// This is not a failure in the shipped flow: it means "no rung is resident yet", i.e. the very
/// first development of a photo is still on its way, and the canvas is right to keep the previous
/// picture. `rungArrived` will repaint when it lands.
public enum LoupeFrameError: LocalizedError, Equatable {
    case notResident(scale: Float)

    public var errorDescription: String? {
        switch self {
        case .notResident(let scale):
            return "no decoded rung at scale \(scale) is resident; the development is on the decode queue"
        }
    }
}
