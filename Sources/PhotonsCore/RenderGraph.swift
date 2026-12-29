import Foundation
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Metal
import simd
import CryptoKit

// MARK: - inputs / outputs

public struct RenderInput: @unchecked Sendable {
    public let image: LinearImage
    /// Identity of the decoded buffer (the `DecodeCacheKey.digest`, not a pixel hash — hashing 60 MP
    /// on every render would cost more than the render itself).
    public let identity: String
    /// The file the buffer was decoded from, when the caller knows it.
    ///
    /// 005e uses it for exactly one thing: the `CIRAWFilter` semantic-matte probe, which needs to
    /// open the file (§5.1). Without it a semantic mask still works through Vision — the file is a
    /// route, not a requirement.
    public let sourceURL: URL?

    /// The file's lens profile, when it has one (097 DNG / 103 Panasonic RW2).
    ///
    /// A **decode-time file fact**, carried on the same path as `identity`/`sourceURL` rather than
    /// inside `EditModel`: it describes how the raw pixels must be sampled, not what the user asked
    /// for. When this is nil and `sourceURL` is present, the initializer reads it from the file —
    /// every caller that already hands us a URL (loupe, export, CLI) therefore gets the correction
    /// without a second plumbing path. A caller with a synthetic image can pass it explicitly.
    ///
    /// S0 uses it only when `requiresOwnWarp`: three *different* DNG planes, or any usable Panasonic
    /// warp. A single DNG plane means Apple's own correction already ran and the graph must not warp
    /// twice.
    public let lensProfile: LensProfile?

    /// The balance this buffer was **developed at** (194, two-stage white balance).
    ///
    /// The decoder bakes a settled pair into the pixels, so the graph must not apply the same pair
    /// again in S1 — that would be a double application, and the settled frame would be a *twice*-
    /// corrected picture rather than the colour engine's answer. Carrying the buffer's own pair lets
    /// S1 compute the honest gain: identity when the document asks for the balance the buffer already
    /// has, the relative move otherwise (the drag, on a buffer that is one settled step behind).
    ///
    /// `.asShot` is the default: every caller that decodes without a balance (tests, thumbnails, an
    /// as-shot document) means exactly that, and gets the pre-194 arithmetic byte for byte.
    public let whiteBalance: WhiteBalance

    /// The file's **as-shot pair** — `CIRAWFilter.neutralTemperature`/`neutralTint` with nothing
    /// assigned, i.e. the balance the decoder itself chose (`RAWDecoder.DecodeOutcome.capabilities`).
    ///
    /// 195 needs it because the drag's matrix is a *ratio*: "the request, relative to the balance the
    /// pixels are already at". `.asShot` pixels are at the file's as-shot pair, not at 6500 K — the
    /// probe measured 5872 K/+20 on one file and 5552 K/+24 on another — so anchoring at the nominal
    /// 6500 K makes every drag start from a white the buffer never had. Measured cost of getting this
    /// wrong, in scene-linear ΔE00 (mid band): 9.2 → 6.0 at 6500 K, 7.8 → 7.2 at 3200 K, 14.9 → 11.6
    /// at 6500 K/−30. `.asShot` (the default) means "no pair known": the estimate then falls back to
    /// the nominal 6500 K exactly as 143/194 did, which is what every synthetic image gets.
    public let asShotPair: WhiteBalance

    public init(image: LinearImage, identity: String, sourceURL: URL? = nil,
                lensProfile: LensProfile? = nil,
                whiteBalance: WhiteBalance = .asShot,
                asShotPair: WhiteBalance = .asShot) {
        self.image = image
        self.identity = identity
        self.sourceURL = sourceURL
        self.lensProfile = lensProfile ?? sourceURL.flatMap {
            LensProfile.read(from: $0) ?? LensProfile.readPanasonic(from: $0)
        }
        self.whiteBalance = whiteBalance
        self.asShotPair = asShotPair
    }

    /// Does S0 apply the file's own lens warp? DNG: exactly when it carries three distinct planes;
    /// RW2: whenever a usable Panasonic profile was parsed. Both cases are the ones `RAWDecoder`
    /// turned Apple's correction off for.
    public var hasPerPlaneLensWarp: Bool { lensProfile?.requiresOwnWarp == true }
}

public struct RenderOptions: Sendable {
    /// Output canvas. `nil` = the content size (export). A viewport passes its own size and the
    /// photograph is letterboxed inside it, which is what the screen actually shows.
    public var canvas: ImageSize?
    /// 307 — **which** canvas `canvas`/`outputWindow` name. `.export` (the default) is 301's crop
    /// frame: the output picture, no baseline, no inset. `.document` is the interaction canvas — the
    /// turned whole photograph's AABB (`CropGeometry.canvas(.document)`), with the crop frame centred
    /// inside it at `(canvas − frame)/2`, the photograph turned about that centre and the corners it
    /// does not cover written `000000`. The `202020` matte is then only what lies **outside** the
    /// box, which is the user's 2026-11-09 report: 0F 遮罩没有按旋转后的源画布大小.
    ///
    /// It is one value, not two booleans, and `plan` branches on it in exactly one place, because a
    /// pair of flags is how 301 and 301b came to disagree about which rectangle "the canvas" was.
    public var canvasRole: CanvasRole
    /// Output pixels relative to crop pixels. 1 = 1:1, 0.25 = quarter-size preview.
    public var scale: Double
    /// Render only this part of the canvas, in **content pixels** — the whole output's own pixel grid
    /// at `scale` (`LoupeFraming.outputWindow` computes it for a 1:1 loupe window).
    ///
    /// The grid it indexes is the *whole output*: the cropped picture's own pixels when there is no
    /// angle, and the **expanded canvas** — the rotated crop's bounding box, `CropMath.canvasSize` —
    /// when there is one (176). That is why the loupe adds the canvas origin `(canvas − frame)/2` to
    /// the window it hands over: a straightened picture sits centred in a bigger canvas, and a window
    /// that named picture pixels would cut the frame at a different pivot from the real render.
    ///
    /// `nil` (the default) is the whole output and is what every pre-window caller gets: thumbnails,
    /// fit, export. A window is *not* a crop: S0 still rotates/crops/flips the **whole frame** and
    /// then takes the window out of it, so
    ///
    ///   · a window render is the whole-frame render with a rectangle cut out of it — the same
    ///     projection, not a different one (a crop-shaped window at 9° straighten was ~0.29 % off,
    ///     because S0 rotated in crop space);
    ///   · S3c's vignette and the mask descriptors' feather normalize to the **whole frame**, so a
    ///     vignette or a feather keeps its physical size at 1:1 instead of shrinking to the window.
    ///
    /// The rect is clamped into that grid and a window covering the whole of it is normalized to
    /// `nil`, so "1:1 on an image smaller than the viewport" costs no extra key.
    ///
    /// One honest limitation: the mask atlas is a canvas-sized texture, so a **neighbourhood**
    /// operator (feather blur, guided refine) clamps at the window's edge instead of the frame's.
    /// The radii themselves are the frame's, so the affected band is at most `feather + guided` pixels
    /// wide, at the window's border — the same edge-clamp rule the frame's own border has always had,
    /// measured in `WindowTests.testMaskFeatherKeepsItsPhysicalSizeInsideAWindow`.
    public var outputWindow: ImageRect?
    public var display: DisplayOptions
    /// Stage reuse. Off for benchmarks (otherwise iteration 2 measures a cache hit, not a frame).
    public var useCache: Bool
    /// Copy the result back to the CPU. Off for the on-screen path, where the cost is a real
    /// regression: 2560×1600 rgba16Float is 32 MB per frame.
    public var wantsPixels: Bool
    /// 132 §9 — when the requested content already fits inside `canvas`, **letterbox it instead of
    /// scaling it up**. The loupe's crop workspace asks for this: its "fit" is deliberately 90 % of
    /// the ordinary fit, and the pre-132 `fit()` would blow that 10 % margin back up to the viewport.
    ///
    /// Not a key: it only chooses between two sizes of the same picture (the caller names the scale),
    /// and it is `false` for every pre-existing caller, so nothing moves.
    public var neverUpscalesContent: Bool
    /// Patch-level recomputation of the local stage (005d, §3.4).
    ///
    /// `.off` is the 005c behaviour (one full-canvas dispatch) and is what the recorded goldens were
    /// made with; `.auto` tiles when the mask bounds cover less than half the canvas. The two must
    /// produce the *same bytes* — `MaskTests.testTiledLocalStageIsByteIdenticalToFullFrame` hashes
    /// both — so this is a cost knob, never a quality knob.
    public var maskTiling: MaskTiling

    /// Measure a histogram of the picture, before the display transform (see `Histogram`).
    ///
    /// Off by default and free when off: no readback, no extra texture, no extra key, and the pixels
    /// are bit-identical either way. When on, the frame's own command buffer gains nothing — the
    /// measurement reads the texture S3 wrote *before* S4 encodes it, so a frame render's measurement
    /// describes the frame it drew and costs one readback of that frame
    /// (`testPixelsAndKeysAreIdenticalWithAndWithout`).
    ///
    /// **The card does not set this.** `measureHistogram(_:bins:headroom:)` is the shipped entry: it
    /// renders the whole picture at thumbnail scale and measures that, which is what makes the numbers
    /// independent of the camera and the panel. This flag stays because the measurement has to happen
    /// inside a render (the pre-S4 texture is never handed out), and the CLI and the tests want the
    /// measurement of a render they choose.
    public var collectHistogram: Bool
    /// Bins per channel for `collectHistogram`; 256 is an 8-bit output's own resolution.
    public var histogramBins: Int
    /// Long edge of the grid `collectHistogram` measures, or **0** for the whole-canvas readback.
    ///
    /// The whole-canvas readback is right when the canvas *is* the picture at thumbnail scale
    /// (`measureHistogram`: 0.58 Mpx), and wrong for a frame: a 4.1 Mpx canvas is 33 MB of half float
    /// per frame. With this set, the measurement is a **stride-sampled grid** of the pre-S4 texture
    /// (long edge as asked, 256 = 36 k texels = 0.29 MB), read out of the same command buffer with
    /// `histogram_sample_linear`. Same pixels policy as the frame-sample path: one texel per output
    /// texel on a deterministic stride, over the picture's own rect, so the grid estimates the
    /// distribution instead of averaging it flat (070).
    ///
    /// Only the *sampling* changes: the domain is the scene-linear texture in both cases, so a grid
    /// measurement and a canvas measurement of the same render differ by sampling error and nothing else.
    public var histogramSampleLongEdge: Int

    /// **Tests only.** Render S1.7 with the arithmetic path even when the tables are the identity.
    ///
    /// The identity branch is a byte copy (`s1_7_hdr_curve.metal` rule 1), which is the right thing
    /// for the product and a blind spot for measurement: it is the one way to check that the
    /// identity curve is *arithmetically* the identity too (shaper round trip, table interpolation,
    /// rule 4's slope of exactly 1 above +4 EV). Never part of a key and never set by the app — the
    /// pixels it produces differ from the shipped path by ≤ 2.4e-6 relative, which is the point of
    /// measuring them. **Pair it with `useCache: false`**: a cached texture keyed by the same
    /// document would otherwise be reused across the two paths, which compare equal in every key.
    public var forceCurveArithmetic: Bool

    /// 080 — **which pixels this render is of**: the document (`edited`, the default) or the decode
    /// (`decoded`, i.e. 「显示原图」).
    ///
    /// `.decoded` shortens the pipeline to `S0 → S4` with an **identity geometry**, so the output is
    /// `OETF(M_working→out · M_decoded→working · decode)` — the decode, display-encoded, and nothing
    /// else. It changes no cache key and writes no document; the two sources are two renders over one
    /// resident buffer, which is why showing the original costs a pass and never a decode.
    public var source: RenderSource

    /// **前后对比 (546).** Make `.decoded` render the **parameters-cleared** document through the whole
    /// pipeline instead of the decode — the spelling 「参数清零后的渲染」 that `\` must not be.
    ///
    /// The compare frame sets it, because the original side has to keep the document's **geometry**
    /// (crop, straighten, flip, turn, keystone) for the split line to compare anything: a decode and a
    /// cropped picture are two differently framed pictures, and two canvases of one size can still be
    /// two different rectangles of the world. `\` leaves it false and is still the whole decode.
    ///
    /// It is also what `BeforeAfterTests.testTheRefutationTurnsTheFirstAssertionRed` uses to show the
    /// two spellings really are different: with the flag on, `.decoded` renders the cleared document,
    /// so the assertion 「`\` differs from the parameters-cleared render」 is false.
    public var originalRendersAsParametersCleared: Bool

    /// **Tests only.** Compute S3.4's grey **once per channel** (`L` of `(r,r,r)`, of `(g,g,g)`, of
    /// `(b,b,b)`) instead of once per pixel and writing it three times — the plausible mistake a
    /// monochrome pass can make, and the one the acceptance's "the three channels are equal" assertion
    /// exists for.
    ///
    /// `BlackAndWhiteTests.testTheRefutationTintsTheGrey` turns it on and shows the measured
    /// max-channel-difference going from 0 to something a cast would need — i.e. the assertion is
    /// load-bearing, not a tautology about a kernel that only ever had one number to write. Never set
    /// by the app, never part of a key.
    public var bwIndependentChannels: Bool

    /// **Tests only.** Compute S3.8's region weights as `(1/3, 1/3, 1/3)` for every pixel — i.e. forget
    /// the luminance windows and let every wheel reach the whole frame, which is the plausible mistake
    /// this stage's whole design exists to avoid.
    ///
    /// `ColorGradingTests.testTheRefutationMakesTheIsolationFail` turns it on and measures the
    /// highlight zone of a shadow-only document going from **0** changed pixels to most of them — the
    /// proof that 「只改阴影轮，高光区 0 变化」 is a claim about the windows and not about the maths
    /// happening to be small. `ColorGrade.apply(globalWeights:)` takes the same flag, so the CPU
    /// reference and the kernel can be shown to be wrong in the same way. Never set by the app, never
    /// part of a key.
    public var gradeGlobalWeights: Bool

    /// **Tests only.** Make S1.9's `heal` behave as a plain **copy** — zero the boundary plane, i.e.
    /// skip the Poisson step and keep only the texture. That is the plausible mistake this stage's
    /// whole design exists to avoid: a copy that is masked by a feather looks like a heal in the
    /// middle and is *wrong at the rim*, which is the one place a repair has to be invisible.
    ///
    /// `HealTests.testTheRefutationMakesTheBoundaryJumpFail` turns it on and measures the acceptance's
    /// 「边界跳变 ≤ 2 码」 going from a number to a much larger one — the proof that assertion is about
    /// the arithmetic and not about the blend ramp. The kernel reads it as `HealParamsU.b.y`; it is
    /// never set by the app and never part of a key.
    public var healWithoutBoundaryMatch: Bool

    /// **Tests only.** Dispatch S1.9's apply pass over the **whole canvas** instead of one bounding
    /// box per spot — the pre-257 dispatch. The pixel math is the same kernel; only the grid the
    /// threads start from changes (`HealParamsU.b.zw` is (0, 0) here, the bbox's origin there), and
    /// that is what makes `HealDispatchTests` a proof of byte equivalence rather than a second
    /// implementation to trust. Never set by the app, never part of a key.
    public var healFullCanvasDispatch: Bool

    /// **Tests only.** Override the compile-time heal algorithm (`RenderGraph.healFrequencySeparation`):
    /// `nil` uses the constant, `true` runs the heal path, `false` the pre-257 plane. The A/B tests
    /// render the same document both ways, so the old path's numbers are measured, not hardcoded.
    /// Never part of a key.
    public var healFrequencySeparation: Bool?

    /// **Tests only.** Run S1.9 with the exact `1792ae6a` arithmetic — the true old baseline: an
    /// `n ≤ 1` boundary plane, the document's `feather` used directly as the ramp (no 3 px cap), no
    /// frequency split and no detail gain. `HealBrush607RealPhotoTests` renders the same six cells
    /// through this path, so "better than the old implementation" is measured against the old kernel
    /// rather than against a later build wearing the old name. Never set by the app, never part of a
    /// key.
    public var healLegacy1792: Bool

    /// **Tests only (607c).** Run S1.9 with the exact `607c` heal arithmetic: the outside-only
    /// blurred boundary ring, the `n ≤ 2` harmonic and the 3 px-capped feather ramp (the Legacy
    /// branch preserved behind `HealParamsU.d.z`). The default `false` runs the 616 exact membrane
    /// (bilinear ring, 127 harmonics, hard edge). `HealBrush607RealPhotoTests` renders both arms on
    /// the same document, and `HealHarmonic615.disabled` forces this flag on as the reverse gate.
    /// Never set by the app, never part of a key.
    public var healLegacy607c: Bool

    /// **Internal tests only (751).** Force the pre-751 C0 path that writes each spot through a
    /// whole-source scratch texture and blits its bbox back, so `Opt751HealInplaceTests` can prove
    /// the in-place kernel byte-for-byte identical. Never set by the app, never part of a key.
    var healLegacyScratchApply: Bool = false

    /// **Tests only.** Read the 1 × 1 airlight texture back to the CPU after the frame, into
    /// `RenderGraph.lastDehazeAirlight` (117's acceptance needs to compare the estimated `A` with the
    /// synthetic veil). The shipped path never reads it back: `s1_9_dehaze_apply` samples the texture
    /// on the GPU, and this flag adds only a 4-byte blit when it is on. Never part of a key.
    /// 141: the value is in the **unexposed** space (`A/g`), i.e. the airlight the scene carries
    /// independent of S1's exposure gain.
    public var probesDehazeAirlight: Bool

    /// **Tests only.** Make S1.9's recovery the **pre-130 per-channel** `(I_c − A(1 − t))/t` instead
    /// of the hue-preserving luminance recovery with the `2A` fog-participation fade. It reads
    /// `DehazeParamsU.e.y`; the same `D`, `A` and `t` go through both formulas, so the difference
    /// between the two renders is the formula and nothing else. Used by `DehazeLinearTests`'
    /// counterproof. Never set by the app, never part of a key.
    public var legacyDehazePerChannel: Bool

    /// **Tests only.** Make S1.9's `t` the **pre-2026-10-31** `max(1 − ω·D, t0)` over the raw block
    /// minimum instead of the guided-filter veil + pixel floor. It reads `DehazeParamsU.l.y`, and the
    /// apply pass samples the untouched block texture (slot 5) instead of the veil (slot 1), so the
    /// difference between the two renders is the veil's spatial support and nothing else. Used by
    /// `DehazeLinearTests`' halo counterproof. Never set by the app, never part of a key.
    public var legacyDehazeBlockVeil: Bool

    /// **Tests only.** Render S1.9's participation with the **pre-374** curve,
    /// `w = 1 − smoothstep(A, A+2σ, L)` instead of the C¹ log band. It reads `DehazeParamsU.l.w`;
    /// `t`, `D` and `A` are the same in both renders, so the difference between them is the
    /// participation and nothing else. The `J/I ≥ 0.97` acceptance needs it twice: as the
    /// counterproof (the unbounded recovery is the 20 % sky darkening) and as the only place the
    /// *stage's own* `t` can be read back — the acceptance's bands are §4.2's `t < 0.15` /
    /// `t ∈ 0.3…0.6`, and inverting the bounded render would report 1 wherever the fade reaches
    /// (the correction is zero there, so `t` has nothing to invert). Never set by the app, never
    /// part of a key.
    public var legacyDehazeUnboundedRecovery: Bool

    /// **Internal (160).** A caller that renders the upstream chain at a different rung but asks for
    /// the *same* whole-picture dehaze statistics, so the canonical `DehazeStatsCache` entry may be
    /// reused even though that internal prefix renders with `useCache = false`. Never set by the app,
    /// never part of a key. (228 removed the only caller — the contrast stage's 187 proxy — but the
    /// flag is part of the dehaze contract and stays for any future internal prefix.)
    var reuseDehazeStatistics: Bool = false

    /// 256 — stop the pipeline **before** this stage's position and hand back the texture the
    /// previous stage wrote, instead of running to S4. `nil` is every ordinary render.
    ///
    /// It is a *position*, not a stage membership: a document without `.pointColour` still stops
    /// where that stage would have been (the first stage at or after the cutoff, or the end of the
    /// pipeline). The point-colour dropper uses it to ask for exactly the bytes S3.6b reads, in the
    /// working (display-linear) primaries, without a second whole-frame render.
    ///
    /// A stopped render **reads** the document-level caches (contrast maps, dehaze statistics) but
    /// never writes or resumes the frame's stage cache: it is a 1×1 probe, and its keys belong to a
    /// canvas the next frame must not inherit. Never part of a key.
    public var stopBefore: RenderStage?

    public init(canvas: ImageSize? = nil,
                canvasRole: CanvasRole = .export,
                scale: Double = 1,
                outputWindow: ImageRect? = nil,
                display: DisplayOptions = DisplayOptions(),
                useCache: Bool = true,
                wantsPixels: Bool = true,
                neverUpscalesContent: Bool = false,
                maskTiling: MaskTiling = .auto,
                collectHistogram: Bool = false,
                histogramBins: Int = 256,
                histogramSampleLongEdge: Int = 0,
                forceCurveArithmetic: Bool = false,
                source: RenderSource = .edited,
                originalRendersAsParametersCleared: Bool = false,
                bwIndependentChannels: Bool = false,
                gradeGlobalWeights: Bool = false,
                healWithoutBoundaryMatch: Bool = false,
                healFullCanvasDispatch: Bool = false,
                healFrequencySeparation: Bool? = nil,
                healLegacy1792: Bool = false,
                healLegacy607c: Bool = false,
                probesDehazeAirlight: Bool = false,
                legacyDehazePerChannel: Bool = false,
                legacyDehazeBlockVeil: Bool = false,
                legacyDehazeUnboundedRecovery: Bool = false,
                stopBefore: RenderStage? = nil) {
        self.canvas = canvas
        self.canvasRole = canvasRole
        self.scale = scale
        self.outputWindow = outputWindow
        self.display = display
        self.useCache = useCache
        self.wantsPixels = wantsPixels
        self.neverUpscalesContent = neverUpscalesContent
        self.maskTiling = maskTiling
        self.collectHistogram = collectHistogram
        self.histogramBins = histogramBins
        self.histogramSampleLongEdge = histogramSampleLongEdge
        self.forceCurveArithmetic = forceCurveArithmetic
        self.source = source
        self.originalRendersAsParametersCleared = originalRendersAsParametersCleared
        self.bwIndependentChannels = bwIndependentChannels
        self.gradeGlobalWeights = gradeGlobalWeights
        self.healWithoutBoundaryMatch = healWithoutBoundaryMatch
        self.healFullCanvasDispatch = healFullCanvasDispatch
        self.healFrequencySeparation = healFrequencySeparation
        self.healLegacy1792 = healLegacy1792
        self.healLegacy607c = healLegacy607c
        self.probesDehazeAirlight = probesDehazeAirlight
        self.legacyDehazePerChannel = legacyDehazePerChannel
        self.legacyDehazeBlockVeil = legacyDehazeBlockVeil
        self.legacyDehazeUnboundedRecovery = legacyDehazeUnboundedRecovery
        self.stopBefore = stopBefore
    }
}

/// How the local stage is dispatched: the mask atlas is built first, then the local pass reads it
/// per tile and the combination step folds the result back into the frame.
///
/// The three cases exist because the two dispatches have different economics, and the measurement
/// (see the cost note in `RenderGraph`) is the reason:
///
///   · A **cold** tiled pass has to copy the source into its destination first — the `.load` of
///     §3.4 — and that copy of a full 4.1 Mpx rgba16 frame costs about what the pass it replaces
///     costs. So `.auto` does not tile a cold frame; `.tiles` does, and exists so a test can prove
///     the two are byte-identical.
///   · An **incremental** pass writes into the texture the previous frame produced, so the `.load` is
///     already true and the saving is real (measured: 2.46 ms → 2.34 ms on a slider drag, where most
///     of the frame is the downstream stages the drag dirties anyway).
public enum MaskTiling: String, Sendable, Codable, CaseIterable {
    /// One dispatch over the whole canvas — the 005c path, and the basis of the recorded goldens.
    case off
    /// Update the cached local texture in place inside the changed masks' tiles; cold frames take the
    /// full pass. This is the default because it is the only mode that cannot be slower.
    case auto
    /// Tile every dispatch, cold frames included (over a fresh texture, with the source copied in
    /// first). Byte-identical to `.off`; the mode the tiling tests use.
    case tiles
}

/// 112 — the two numbers that drive the export's SDR tone map, named after toGainMapHDR's flags.
///
/// `measurementRatio` is `-r`: the peak is measured on the frame scaled down by `1/r` (larger =
/// keep less highlight). `maxHeadroom` is `-R`: the most headroom the map will spend, as a linear
/// ratio (6 = three stops above white), not an EV count. The defaults are toGainMapHDR's own.
public struct SDRToneMap: Sendable, Equatable {
    public var measurementRatio: Float
    public var maxHeadroom: Float

    public init(measurementRatio: Float = 3, maxHeadroom: Float = 6) {
        self.measurementRatio = Swift.max(1, measurementRatio)
        self.maxHeadroom = Swift.max(1, maxHeadroom)
    }

    /// `-r 3`, `-R 6` — what the export uses unless a caller says otherwise.
    public static let global = SDRToneMap()
}

/// 100 — extended-range **linear** pixels from `s4_display_linear`: same primaries as the SDR base,
/// values are linear light (no OETF), may exceed 1.
///
/// A distinct type from `DisplayImage` on purpose: the two are the same picture in different
/// domains, and mixing them up (feeding linear pixels to the file encoder or OETF-decoding an
/// already-linear map) is a silent colour error. It also keeps `DisplayImage` non-recursive.
public struct LinearPixels: Sendable {
    public let width: Int
    public let height: Int
    public let rgba: [Float16]
    public let primaries: OutputPrimaries

    public init(width: Int, height: Int, rgba: [Float16], primaries: OutputPrimaries) {
        self.width = width
        self.height = height
        self.rgba = rgba
        self.primaries = primaries
    }

    public init(_ image: DisplayImage) {
        self.init(width: image.width, height: image.height, rgba: image.rgba,
                  primaries: image.primaries)
    }

    /// 113/112 — the **SDR base** of an export: the linear frame first, then the optional global tone
    /// map, then the OETF.
    ///
    /// The order matters. Deriving the base from a separate `s4_display` render would clamp *before*
    /// anything else had a say, so the gain map's ratio would be measured against a picture that was
    /// hard-cut at display white. Here both halves come from the same extended-range frame.
    ///
    /// `toneMap == nil` is the historical path: OETF over `min(v, 1)`, byte-identical to
    /// `s4_display`. `.global` rolls the highlights off with Core Image's `CIToneMapHeadroom`, the
    /// same system filter `toGainMapHDR` uses. A frame whose peak is below 1.05 takes the hard-clamp
    /// path even when `.global` is asked for, so an ordinary SDR document still exports unchanged.
    ///
    /// `srgb_encode` is a function of the half value, so it is table-driven over all 65 536 half bit
    /// patterns: a 60 Mpx frame is 180 M lookups instead of 180 M `pow` calls (measured 0.06 s vs 3.9 s).
    public func displaySDR(bitDepth: Int, toneMap: SDRToneMap? = nil) -> DisplayImage {
        let source = toneMap.flatMap {
            Self.toneMapped(rgba, width: width, height: height, primaries: primaries, map: $0)
        } ?? rgba
        let table = Self.srgbHalfTable
        let n = source.count
        let rowStride = width * 4
        // Rows are disjoint output ranges; small frames keep the serial loop to avoid dispatch
        // overhead. Both paths execute the exact same four-channel expressions.
        let useParallel = height >= 4 && rowStride > 0
            && n == height * rowStride && n >= Self.parallelPixelThreshold
        var out = [Float16](unsafeUninitializedCapacity: n) { dst, initializedCount in
            source.withUnsafeBufferPointer { src in
                if useParallel {
                    DispatchQueue.concurrentPerform(iterations: height) { y in
                        var i = y * rowStride
                        let end = i + rowStride
                        while i < end {
                            // RGB go through the transfer function; alpha is copied verbatim.
                            dst[i] = Float16(bitPattern: table[Int(src[i].bitPattern)])
                            dst[i + 1] = Float16(bitPattern: table[Int(src[i + 1].bitPattern)])
                            dst[i + 2] = Float16(bitPattern: table[Int(src[i + 2].bitPattern)])
                            dst[i + 3] = src[i + 3]
                            i += 4
                        }
                    }
                } else {
                    var i = 0
                    while i < n {
                        // RGB go through the transfer function; alpha is copied verbatim.
                        dst[i] = Float16(bitPattern: table[Int(src[i].bitPattern)])
                        dst[i + 1] = Float16(bitPattern: table[Int(src[i + 1].bitPattern)])
                        dst[i + 2] = Float16(bitPattern: table[Int(src[i + 2].bitPattern)])
                        dst[i + 3] = src[i + 3]
                        i += 4
                    }
                }
            }
            initializedCount = n
        }
        // `linear` stays the **input** frame: for an HDR export it is the gain map's numerator, and
        // the tone map above only ever produced the SDR denominator.
        return DisplayImage(width: width, height: height, rgba: out, primaries: primaries,
                            bitDepth: bitDepth, linear: self)
    }

    /// The global roll-off, kept in the **linear** domain so the OETF above stays the single
    /// implementation.
    ///
    /// Same two numbers as `toGainMapHDR`: the peak is measured on the frame scaled by `1/-r`, capped
    /// at `-R`, then Core Image maps `sourceHeadroom → 1` with `CIToneMapHeadroom`. Returns `nil`
    /// when the frame is already SDR (`P < 1.05`), when the used headroom is 1, or when Core Image
    /// cannot produce the map — all three mean "use the byte-identical hard clamp".
    private static func toneMapped(_ rgba: [Float16], width: Int, height: Int,
                                   primaries: OutputPrimaries, map: SDRToneMap) -> [Float16]? {
        guard #available(macOS 15.0, *) else { return nil }

        var peak: Float = 0
        let rowStride = width * 4
        let useParallel = height >= 4 && rowStride > 0
            && rgba.count == height * rowStride
            && rgba.count >= Self.parallelPixelThreshold
        if useParallel {
            var rowPeaks = [Float](repeating: 0, count: height)
            rgba.withUnsafeBufferPointer { src in
                rowPeaks.withUnsafeMutableBufferPointer { peaks in
                    DispatchQueue.concurrentPerform(iterations: height) { y in
                        var local: Float = 0
                        var i = y * rowStride
                        let end = i + rowStride
                        while i < end {
                            local = Swift.max(local,
                                              Swift.max(Float(src[i]),
                                                        Swift.max(Float(src[i + 1]),
                                                                  Float(src[i + 2]))))
                            i += 4
                        }
                        peaks[y] = local
                    }
                }
            }
            for v in rowPeaks {
                peak = Swift.max(peak, v)
            }
        } else {
            rgba.withUnsafeBufferPointer { src in
                var i = 0
                while i < src.count {
                    peak = Swift.max(peak, Swift.max(Float(src[i]),
                                                     Swift.max(Float(src[i + 1]),
                                                               Float(src[i + 2]))))
                    i += 4
                }
            }
        }
        // toGainMapHDR's warning branch: `picHeadroom < 1.05` means the input is effectively SDR.
        guard peak >= 1.05,
              let space = extendedLinearColorSpace(for: primaries) else { return nil }

        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue
                                | CGBitmapInfo.floatComponents.rawValue
                                | CGBitmapInfo.byteOrder16Little.rawValue)
        // `Data(bytesNoCopy:)` points into `rgba`; both the array and the Data wrapper stay alive
        // through the synchronous `bitmap.draw` below via `withExtendedLifetime`.
        return withExtendedLifetime(rgba) { () -> [Float16]? in
            let data = rgba.withUnsafeBufferPointer { buf in
                Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: buf.baseAddress!),
                     count: rgba.count * MemoryLayout<Float16>.stride, deallocator: .none)
            }
            return withExtendedLifetime(data) { () -> [Float16]? in
                guard let provider = CGDataProvider(data: data as CFData),
                      let image = CGImage(width: width, height: height, bitsPerComponent: 16,
                                          bitsPerPixel: 64, bytesPerRow: width * 8, space: space,
                                          bitmapInfo: info, provider: provider, decode: nil,
                                          shouldInterpolate: false, intent: .defaultIntent) else {
                    return nil
                }
                let context = cachedCIContext(for: primaries, space: space)
                let input = CIImage(cgImage: image)

                // `-r` — measure the peak on the frame shrunk by `1/r`, so a handful of hot pixels
                // cannot spend the whole highlight range. `areaMaximum` is toGainMapHDR's
                // `maxChannelValue`.
                var sampledPeak = peak
                let ratio = CGFloat(map.measurementRatio)
                if ratio > 1.0001 {
                    let scaled = input.transformed(by: CGAffineTransform(scaleX: 1 / ratio,
                                                                        y: 1 / ratio))
                    let area = CIFilter.areaMaximum()
                    area.inputImage = scaled
                    area.extent = scaled.extent
                    if let maximum = area.outputImage {
                        var pixel = [Float](repeating: 0, count: 4)
                        context.render(maximum, toBitmap: &pixel,
                                       rowBytes: 4 * MemoryLayout<Float>.size,
                                       bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                                       format: .RGBAf, colorSpace: nil)
                        sampledPeak = Swift.max(pixel[0], Swift.max(pixel[1], pixel[2]))
                    }
                }
                if !(sampledPeak >= 1) { sampledPeak = 1 }
                // `-R` — the most headroom the map may spend. `-R` is a ratio (6 = three stops), not
                // an EV count; `toGainMapHDR` warns and clips beyond it, which is exactly this `min`.
                let headroom = Swift.min(sampledPeak, map.maxHeadroom)
                guard headroom > 1.0001 else { return nil }

                let filter = CIFilter.toneMapHeadroom()
                filter.inputImage = input
                filter.sourceHeadroom = headroom
                filter.targetHeadroom = 1
                guard let output = filter.outputImage,
                      let mapped = context.createCGImage(output, from: input.extent,
                                                         format: .RGBAh, colorSpace: space) else {
                    return nil
                }
                // Read the filtered linear frame back in the same extended space: `createCGImage`
                // may return a lazily backed image, and the batch worker must not hold the CI
                // context. Keep the zero fill: `noneSkipLast` may leave the unused alpha bytes
                // untouched, and the old path's alpha bytes were deterministically zero.
                var out = [Float16](repeating: 0, count: rgba.count)
                guard let bitmap = CGContext(data: &out, width: width, height: height,
                                             bitsPerComponent: 16, bytesPerRow: width * 8,
                                             space: space, bitmapInfo: info) else { return nil }
                bitmap.draw(mapped, in: CGRect(x: 0, y: 0, width: width, height: height))
                return out
            }
        }
    }

    /// Small frames stay on the serial loops; the concurrent dispatch costs more than it saves.
    private static let parallelPixelThreshold = 4096

    private static let ciContextLock = NSLock()
    private static var ciContexts: [String: CIContext] = [:]

    /// One `CIContext` per extended-linear primaries, shared across calls. `CIContext` is documented
    /// thread-safe; concurrent-call determinism is covered by `Opt773DisplaySDRTests`.
    private static func cachedCIContext(for primaries: OutputPrimaries,
                                        space: CGColorSpace) -> CIContext {
        let key = primaries.rawValue
        ciContextLock.lock()
        defer { ciContextLock.unlock() }
        if let cached = ciContexts[key] { return cached }
        let created = CIContext(options: [.workingColorSpace: space])
        ciContexts[key] = created
        return created
    }

    /// The extended-range linear space matching the output primaries, so Core Image does no colour
    /// conversion — only the headroom roll-off.
    static func extendedLinearColorSpace(for primaries: OutputPrimaries) -> CGColorSpace? {
        switch primaries {
        case .sRGB: return CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        case .displayP3: return CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        case .rec2020: return CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)
        }
    }

    /// `texture → half`, for every half bit pattern: `srgb_encode(min(max(v, 0), 1))`.
    private static let srgbHalfTable: [UInt16] = {
        var table = [UInt16](repeating: 0, count: 1 << 16)
        for bits in 0..<(1 << 16) {
            let v = Float(Float16(bitPattern: UInt16(bits)))
            let clamped = Swift.min(Swift.max(v, 0), 1)
            let encoded: Float
            if clamped <= 0.0031308 {
                encoded = 12.92 * clamped
            } else {
                encoded = 1.055 * powf(clamped, 1.0 / 2.4) - 0.055
            }
            table[bits] = Float16(encoded).bitPattern
        }
        return table
    }()
}

/// Display-encoded pixels (0…1, sRGB transfer already applied) plus the primaries they are in.
public struct DisplayImage: Sendable {
    public let width: Int
    public let height: Int
    public let rgba: [Float16]
    public let primaries: OutputPrimaries
    public let bitDepth: Int
    /// 100 — the **linear** companion for HDR export: the same picture through `s4_display_linear`,
    /// in the same primaries, with extended-range values intact. `nil` for every screen/thumbnail/SDR
    /// render, which is what keeps the default path allocation-free.
    ///
    /// It rides on `DisplayImage` rather than a second return value so the batch engine's
    /// `render -> DisplayImage` closure can carry both halves without a second export pipeline
    /// (`BatchExport.swift` is 099's file and must not be forked).
    public let linear: LinearPixels?

    public init(width: Int, height: Int, rgba: [Float16], primaries: OutputPrimaries, bitDepth: Int,
                linear: LinearPixels? = nil) {
        self.width = width
        self.height = height
        self.rgba = rgba
        self.primaries = primaries
        self.bitDepth = bitDepth
        self.linear = linear
    }

    /// Attach (or clear) the linear companion. Used by the export renderer after the SDR frame.
    public func withLinear(_ image: LinearPixels?) -> DisplayImage {
        DisplayImage(width: width, height: height, rgba: rgba, primaries: primaries,
                     bitDepth: bitDepth, linear: image)
    }

    public var size: ImageSize { ImageSize(width: width, height: height) }

    public func sha256() -> String {
        var hasher = SHA256()
        rgba.withUnsafeBytes { raw in
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: raw.baseAddress, count: raw.count))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// P1d — the two halves of a histogram measurement inside one frame, as nanoseconds.
///
/// Split deliberately: they have nothing in common to fix. `readback` is `getBytes` of the sampled
/// grid (0.29 MB at 256 long edge, a `.shared` texture — memcpy speed, ~0.03 ms and not movable);
/// `binning` is `Histogram.compute`'s counting loop, which is where the 1.4–1.8 ms used to live.
public struct HistogramCost: Sendable, Equatable {
    /// The sample grid's own dispatch: `pool.obtain` + pipeline lookup + one compute encoder + the
    /// 36 k-thread encode. Small, but it is inside the caller's wall and it is not the binning.
    public var encodeNanoseconds: Int = 0
    /// `getBytes` of the sampled grid.
    public var readbackNanoseconds: Int = 0
    /// `Histogram.compute`'s counting sweep.
    public var binningNanoseconds: Int = 0
    public var totalMilliseconds: Double {
        Double(encodeNanoseconds + readbackNanoseconds + binningNanoseconds) / 1e6
    }
    public static let zero = HistogramCost()
    public init(encodeNanoseconds: Int = 0, readbackNanoseconds: Int = 0,
                binningNanoseconds: Int = 0) {
        self.encodeNanoseconds = encodeNanoseconds
        self.readbackNanoseconds = readbackNanoseconds
        self.binningNanoseconds = binningNanoseconds
    }
}

public final class RenderResult {
    public let canvas: ImageSize
    public let content: ImageSize
    /// Where the photograph itself was drawn **inside this frame's texture** — canvas pixels, origin
    /// top-left, half-open on the far edge (048).
    ///
    /// This is the rect a per-frame measurement has to use. `canvas` and `content` alone cannot say
    /// it: they describe the letterbox, and `(canvas − content) / 2` is the picture's rect only when
    /// the window does not reach past the frame. Hand that guess a 1:1 window on a picture smaller
    /// than the viewport — the photograph is drawn at an offset with background around it — and the
    /// measured "picture" is the window, so bin 0 collects every background pixel (measured 37 % of
    /// the sample on a 1600×1002 window over a 2400×800 picture). The graph knows where S0 wrote the
    /// picture (`plan.drawnRect`), so nobody has to infer it.
    public let drawnRect: ImageRect
    /// 192 — the rect of this texture the **canvas** is: the expanded canvas (the rotated crop's
    /// bounding box) inside a windowed render, the picture itself at every other framing.
    ///
    /// `drawnRect` answers "where is the photograph", which is what a measurement wants. The present
    /// pass needs the other question — "how much of the surface is canvas" — because everything the
    /// picture quad does not cover is painted with the pass's clear colour, `#202020`, which belongs
    /// *outside* the canvas only. A windowed (1:1 and beyond) render of a straightened document drew
    /// the picture alone, so the canvas' own margin — the turned crop's bounding box minus the crop,
    /// `(AABB − crop)/2` per side, 33 × 46 px at 25 % of a 2000 px crop — was the matte instead of
    /// `000000`: 「旋转后缩小，画布外的遮罩侵入了画布」. At every right angle the two rects are equal,
    /// so 0° and 适应 keep their old geometry to the pixel.
    public let canvasRect: ImageRect
    /// The part of the frame these pixels are, in content pixels of the full frame at this render's
    /// `scale`; the whole frame when no window was asked for.
    public let window: ImageRect
    /// The window the caller actually got after normalization (`nil` = the whole baseline frame).
    ///
    /// `window` cannot say this: it is a non-optional rect and reads the same for "no window" and
    /// "a window that happens to cover the whole frame". 256's point-colour probe needs the
    /// distinction to turn a canvas texel into a content pixel.
    public let outputWindow: ImageRect?
    public let keys: StageKeys
    public let trace: RenderTrace
    /// Present when `RenderOptions.wantsPixels` was set.
    public let display: DisplayImage?
    /// Present when the caller asked for the GPU texture instead of pixels (the on-screen path).
    /// Hand it back with `RenderGraph.recycle(output:)` or the pool will not get it back.
    public let output: MTLTexture?
    /// 005d: what the mask stages actually did — the kernels they ran and the tile plan they
    /// dispatched. `nil` for a document without masks (the stages do not exist then). 005e adds the
    /// semantic-matte receipts to it.
    public let maskReport: MaskStageReport?
    /// 005e: true when the `showMask` overlay pass actually ran, i.e. `showMaskID` was set **and**
    /// named an enabled mask whose atlas slice existed. False means the pixels are the document's
    /// own, which is what makes "`showMask == nil` changes nothing" checkable per frame rather than
    /// by inspection.
    public let showsMask: Bool
    /// Present when `RenderOptions.collectHistogram` was set: R/G/B/luma over the display-encoded
    /// output, with the clipping ratios and the ROI it was measured over. `nil` otherwise, so
    /// "nothing was measured" and "everything was black" cannot be confused.
    public let histogram: Histogram?
    /// What the histogram cost inside this render: the reduced-grid readback plus the CPU binning
    /// (070 — the GPU pass itself is part of the frame's own command buffer, so its milliseconds are
    /// in `trace.gpuMilliseconds`, not here). 0 when nothing was measured.
    public let histogramMilliseconds: Double
    /// The **scene-linear sample** the histogram was counted from, when the render produced one
    /// (2026-10-27, for the pointer's readout): the ≤ 256-long-edge grid of the picture's pixels
    /// *before* S4, i.e. exactly the bytes `histogram` was binned from.
    ///
    /// It is handed out because a per-pixel question ("what is under the cursor") cannot be answered
    /// from `histogram` — bins are counts, not pixels — and cannot be answered from `output` either,
    /// which S4 has already clamped at the panel's headroom. This is the same lattice the plot draws,
    /// so the number under the pointer and the bin under the pointer are one measurement. `nil` when no
    /// grid was asked for.
    public let histogramSample: LinearSample?
    /// P1d — what the measurement cost, part by part, in this frame. `histogramMilliseconds` is the
    /// sum of the two, kept because the card prints one number; this is what a stopwatch argues with.
    ///
    /// The split exists because the two halves have different fixes: the readback is a fixed 0.29–0.35
    /// MB copy (already at memcpy speed), and the binning was a single-threaded loop with four `pow`
    /// calls per pixel (~1.5 ms at a 43 k-pixel grid) — `Histogram.measure` now spreads the rows over
    /// the cores, and this is the receipt that says which half moved.
    public let histogramCost: HistogramCost
    /// 143b — the **applied** white-balance gains, as S1 multiplied them (green-normalised, `1,1,1`
    /// for as shot). Carried out of the render so "the preview and the settled frame used the same
    /// triple" is a fact about the frame, not a recomputation the caller could get subtly wrong.
    public let whiteBalanceGain: SIMD3<Double>
    /// 258 — the plan's own answer to "did this frame fill the canvas, or was it letterboxed?".
    /// `frameInCanvas` is `plan.frameInCanvas` (the picture's size when the frame is not a window),
    /// `frameOrigin` is S0's content-space origin, and `expandedCanvas` is non-nil only for a
    /// straightened document. Diagnostics for the photo-switch acceptance; no stage reads them.
    public let frameInCanvas: ImageSize
    public let frameOrigin: SIMD2<Float>
    public let expandedCanvas: ImageSize?
    /// 372 — the photograph's four corners in this texture's pixels (top-left, clockwise from the
    /// picture's own top-left), from the plan's own geometry. `measureFrameHistogram` takes this
    /// as `photoQuad:` so a frame rendered with a straighten/keystone measures its picture, not the
    /// `000000` corners. `nil` only when no quad was laid out (a degenerate document).
    public let photoQuad: [CGPoint]?
    public let neverUpscalesContent: Bool

    init(canvas: ImageSize, content: ImageSize, drawnRect: ImageRect, canvasRect: ImageRect? = nil,
         window: ImageRect, outputWindow: ImageRect? = nil,
         keys: StageKeys, trace: RenderTrace, display: DisplayImage?, output: MTLTexture?,
         maskReport: MaskStageReport? = nil, showsMask: Bool = false,
         histogram: Histogram? = nil, histogramMilliseconds: Double = 0,
         histogramSample: LinearSample? = nil, histogramCost: HistogramCost = .zero,
         whiteBalanceGain: SIMD3<Double> = SIMD3(1, 1, 1),
         frameInCanvas: ImageSize? = nil, frameOrigin: SIMD2<Float> = .zero,
         expandedCanvas: ImageSize? = nil, photoQuad: [CGPoint]? = nil,
         neverUpscalesContent: Bool = false) {
        self.canvas = canvas
        self.content = content
        self.drawnRect = drawnRect
        // Default = the picture: every caller that has no canvas margin to report (θ = 0) and every
        // pre-192 construction site keeps exactly the rect it had.
        self.canvasRect = canvasRect ?? drawnRect

        self.window = window
        self.outputWindow = outputWindow
        self.keys = keys
        self.trace = trace
        self.display = display
        self.output = output
        self.maskReport = maskReport
        self.showsMask = showsMask
        self.histogram = histogram
        self.histogramMilliseconds = histogramMilliseconds
        self.histogramSample = histogramSample
        self.histogramCost = histogramCost
        self.whiteBalanceGain = whiteBalanceGain
        self.frameInCanvas = frameInCanvas ?? content
        self.frameOrigin = frameOrigin
        self.expandedCanvas = expandedCanvas
        self.photoQuad = photoQuad
        self.neverUpscalesContent = neverUpscalesContent
    }
}

/// One mask component's semantic outcome, as a value the UI can print verbatim.
///
/// §5.1 requires "zero coverage **and** a reason" — so the unavailable case carries the reason rather
/// than a nil, and the graph never throws for a matte the OS cannot produce.
public enum MaskSemanticEvent: Sendable, Equatable {
    case semanticAvailable(maskID: String, componentID: String, kind: SemanticKind,
                           provider: SemanticProvider, digest: String)
    case semanticUnavailable(maskID: String, componentID: String, kind: SemanticKind,
                             reason: SemanticUnavailableReason)
    /// The document recorded a `rasterDigest` and the OS produced a different one: the model changed
    /// under the selection (§5.3). Reported, never applied silently.
    case semanticDigestChanged(maskID: String, kind: SemanticKind,
                               stored: String, produced: String)

    public var kind: SemanticKind {
        switch self {
        case .semanticAvailable(_, _, let k, _, _): return k
        case .semanticUnavailable(_, _, let k, _): return k
        case .semanticDigestChanged(_, let k, _, _): return k
        }
    }

    public var isAvailable: Bool {
        if case .semanticAvailable = self { return true }
        return false
    }

    /// Canonical text for key material and for a log line; sorted before it enters a key.
    public var keyString: String {
        switch self {
        case .semanticAvailable(let m, let c, let k, let p, let d):
            return "sem=\(k.rawValue)@\(m)/\(c)=\(p.rawValue):\(d.prefix(16))"
        case .semanticUnavailable(let m, let c, let k, let r):
            return "sem=\(k.rawValue)@\(m)/\(c)=unavailable(\(r.rawValue))"
        case .semanticDigestChanged(let m, let k, let stored, let produced):
            return "sem=\(k.rawValue)@\(m)=digest(\(stored.prefix(8))→\(produced.prefix(8)))"
        }
    }
}

/// 005d's receipts: the atlas kernels in execution order and the region the local stage dispatched.
/// A test can (and does) assert on this instead of on a stopwatch, so "the tile path really ran and it
/// really covered less than the frame" is a fact rather than an impression.
public struct MaskStageReport: Sendable {
    /// Atlas kernel functions, in order (`s1_5_mask_atlas`, `s1_7_mask_blur_h`, …).
    public var atlasPasses: [String] = []
    /// Masks with a non-zero feather (a blur pass exists because of them).
    public var featherMaskCount: Int = 0
    /// Masks with `refine > 0`.
    public var refineMaskCount: Int = 0
    /// The neighbourhood the atlas declares: `featherRadius + guidedRadius`.
    public var atlasDependency: TileDependency = .pointwise
    /// Per-mask canvas bounds, halo included.
    public var bounds: [String: MaskRect] = [:]
    /// The local stage's plan: tiles, pixels and the dependency that justifies it.
    public var localPlan: TilePlan = .fullFrame(ImageSize(width: 1, height: 1))
    /// The tile lattice the plan used.
    public var grid: TileGrid = TileGrid()
    /// 005e: one entry per semantic component — resolved with a digest, or unavailable with a reason.
    public var semanticEvents: [MaskSemanticEvent] = []
    /// 005e: the mask the `showMask` overlay painted, and the atlas slice it read (proof that the
    /// overlay and S1.6 consumed the same buffer, §6 005e ⑤).
    public var showMaskID: String?
    public var showMaskSlice: Int?
    /// P1e — true when those pixels came from the reused slot instead of a pass in **this** frame.
    ///
    /// The overlay is one pointwise pass over the display frame (0.46 ms at 4.10 Mpx). Its output is a
    /// pure function of (display frame, atlas slice, mask id), so a frame whose key chain did not move
    /// — no drag, no parameter, no mask switch, no camera move — would compute the same bytes again.
    /// `showMaskReused` is the receipt that it did not: the pass count over a static run is a fact the
    /// report states per frame rather than something a reader has to believe.
    public var showMaskReused: Bool = false

    /// 081 — pixels the S1.5 kernels *evaluated*, summed over slices (`Σ w·h` of each mask's raster
    /// box), next to what the same atlas would have evaluated with a full-canvas dispatch
    /// (`canvas pixels × slices`). The gap is the saving; `testAtlasRasterIsConfinedToMaskBounds`
    /// asserts on both numbers, so reverting the box to the whole canvas turns it red.
    public var atlasRasterPixels: Int = 0
    public var atlasCanvasPixels: Int = 0
    /// Share of a full-canvas dispatch the atlas actually evaluated (0…1).
    public var atlasRasterFraction: Double {
        atlasCanvasPixels > 0 ? Double(atlasRasterPixels) / Double(atlasCanvasPixels) : 0
    }

    public init() {}

    /// Total pixels the S1.6 pass wrote.
    public var localPixelCount: Int { localPlan.pixelCount }
    public var localPixelFraction: Double { localPlan.fraction }

    /// The kinds this frame could not produce a matte for, in report order (deduplicated).
    public var semanticUnavailableKinds: [SemanticKind] {
        var seen = Set<SemanticKind>()
        var out: [SemanticKind] = []
        for e in semanticEvents {
            guard case .semanticUnavailable(_, _, let kind, _) = e else { continue }
            if seen.insert(kind).inserted { out.append(kind) }
        }
        return out
    }

    /// The resolved rasters' digests, in report order — the "did the model change" answer.
    public var semanticDigests: [String] {
        semanticEvents.compactMap { e in
            if case .semanticAvailable(_, _, _, _, let d) = e { return d }
            return nil
        }
    }
}

// MARK: - mask atlas readback

/// The S1.5 output, copied back to the CPU: one slice per enabled mask, in id order.
///
/// This exists for verification (`photonsctl maskdump`, the 005b acceptance tests) and for the
/// `showMask` overlay, which reads the same buffer instead of re-evaluating the predicate a second
/// way: a mask is a predicate over normalised source pixels, evaluated once into an atlas so the
/// local pass never re-evaluates the shape per tile.
public struct MaskAtlasDump: Sendable {
    public let width: Int
    public let height: Int
    /// `Mask.id` per slice, ascending — the order the atlas was built in.
    public let maskIDs: [String]
    /// Slice-major rows: `slices[slice][y * width + x]`, coverage in 0…1.
    public let slices: [[Float]]

    public init(width: Int, height: Int, maskIDs: [String], slices: [[Float]]) {
        self.width = width
        self.height = height
        self.maskIDs = maskIDs
        self.slices = slices
    }

    public func value(slice: Int, x: Int, y: Int) -> Float? {
        guard slices.indices.contains(slice), x >= 0, y >= 0, x < width, y < height else { return nil }
        return slices[slice][y * width + x]
    }

    public func slice(forMask id: String) -> [Float]? {
        guard let i = maskIDs.firstIndex(of: id) else { return nil }
        return slices[i]
    }
}

// MARK: - uniform blocks (must mirror the .metal structs byte for byte)

/// Mirror of `Kernels/s0_geometry.metal`, byte for byte: **7 float4 + float4x4 = 176 bytes** (a
/// mismatch reads the wrong uniform and does not fail, so `ChromaticAberrationTests` asserts the
/// number on both sides).
struct S0Params {
    var a: SIMD4<Float>   // canvasSize.xy, contentOrigin.xy
    var b: SIMD4<Float>   // contentSize.xy, srcSize.xy
    var c: SIMD4<Float>   // crop rect
    var d: SIMD4<Float>   // cos, sin, flipH, flipV
    var e: SIMD4<Float>   // identity, backgroundOutside, pureCA, pad
    var f: SIMD4<Float>   // frameSize.xy, frameOrigin.xy (content pixels of the whole frame)
    var g: SIMD4<Float>   // caRed, caBlue, quarterTurns, pad (029 / P0-10)
    /// 097: columns 0/1/2 = R/G/B radial coefficients (kr0…kr3), column 3 = normalized centre.
    /// Read only by the `_lens` entry points; identity for every other document.
    var lens: simd_float4x4
    /// 183 — the keystone's **sampling** homography, `canvas-normalized → frame-normalized`, row
    /// major, three rows of `(m0, m1, m2)`. `h0.w` is the enable flag: 0 for every document that never
    /// touched the two knobs, and then the kernel's block is skipped entirely (no arithmetic runs, so
    /// the recorded bytes cannot move).
    var h0: SIMD4<Float>
    var h1: SIMD4<Float>
    var h2: SIMD4<Float>
}

private struct S1Params {
    var a: SIMD4<Float>   // gain, wbR, wbG, wbB
    var b: SIMD4<Float>   // recovery, identity, blacks, whites
    // contentOrigin.xy, contentSize.xy in canvas pixels — the letterbox guard (派单 008 B), in S1
    // because the dropper's level moves the matte's 0 (073B's knee keeps 0 at 0). 566-A §24 moved
    // 071's offset to the source buffer *before* S0, so it cannot lift the letterbox any more.
    var c: SIMD4<Float>
    // 566-A §24 — x is reserved and always 0 (071's offset is now `s1_4_black_offset`).
    // 147: y is S1's exposure gain `g` — `s1_end_points` reads whites' EV window on `L − log2 g`.
    // 195: z is 1 when this frame's white balance is the calibrated matrix rather than the diagonal.
    var e: SIMD4<Float>
    // 195 — mirror of `Kernels/s1_scene_linear.metal`'s three rows, byte for byte: the calibrated
    // white-balance matrix, row-major, in working primaries. Identity rows for every frame that is
    // not dragging (and `e.z = 0`), because the matrix is what 194's diagonal could not be: a full
    // colour adaptation, fitted offline against `CIRAWFilter` itself (97 → ≤3 codes).
    var w0: SIMD4<Float>
    var w1: SIMD4<Float>
    var w2: SIMD4<Float>
}

/// 179 — mirror of `CalParams` in `Kernels/s1_scene_linear.metal`, byte for byte: three **row-major**
/// rows of the primaries matrix (`xyz` used, `w` unused) plus the shadows' tint in `t.x`.
///
/// Its own struct, at `buffer(1)`, written only for a document whose `CalibrationGroup` is not the
/// unit matrix — see the type note in the kernel for why this is not five more fields in `S1Params`.
private struct CalParamsU {
    var r0: SIMD4<Float>
    var r1: SIMD4<Float>
    var r2: SIMD4<Float>
    var t: SIMD4<Float>
}

private struct S2Params {
    // 306b — dShadow, dMid, dHigh (EV, already gated by `S2Regions.travelEV`), identity.
    var b: SIMD4<Float>
    // contentOrigin.xy, contentSize.xy in canvas pixels — the letterbox guard (派单 008 B). Without
    // it the region lifts treat the matte's 0 as a picture pixel and the viewport's background bars
    // light up. Same convention as S0's `a`/`b`, S1's `c` and S3c's `c`.
    var c: SIMD4<Float>
    // 306b — `.x` is the 高光 slope `k` (1 = identity); the rest is padding.
    var d: SIMD4<Float>
}

/// 228 — mirror of `ContrastParams` in `Kernels/s1_8_contrast.metal`, byte for byte.
private struct ContrastParamsU {
    var a: SIMD4<Float>    // contrast (−100…100), pivot (linear display light), exposure gain, travel EV
    var luma: SIMD4<Float> // Rec2020 luma weights, pad
    var rect: SIMD4<Float> // contentOrigin.xy, contentSize.xy (canvas pixels)
    var d: SIMD4<Int32>    // canvasW, canvasH, mask count, pad
}

/// Mirror of `HDRCurveParams` in `s1_7_hdr_curve.metal`, byte for byte (派单 030).
///
/// `whiteU` / `hdrPerStop` come from `HDRCurveAxis` — the kernel has no axis constants of its own,
/// so the CPU reference and the GPU shaper cannot drift apart. 062 replaced 044's `x0`/`K` with the
/// two numbers of the histogram-aligned axis (SDR = display code over half of `u`, HDR = 12.5 % of
/// `u` per stop). The slopes are rule 4's continuation: the last segment of each table, so a curve
/// keeps going above +4 EV instead of being clamped.
private struct HDRCurveParams {
    var a: SIMD4<Float>   // identity, tableSize, whiteU, hdrPerStop
    // contentOrigin.xy, contentSize.xy in canvas pixels — the letterbox guard (派单 008 C). A curve
    // with its black end lifted lifts the matte's 0 too, and the bars turn grey. Same convention as
    // S2's `c` and S3c's `c`.
    var b: SIMD4<Float>
    var c: SIMD4<Float>   // slopeW, slopeR, slopeG, slopeB
    var d: SIMD4<Float>   // lumaR, lumaG, lumaB, identity mask (062: bit0 = W, 1 = R, 2 = G, 3 = B)
    // The black point (first control point's x) of each table, W/R/G/B — 派单 061. The kernel takes
    // rule 3's sub-black pass-through only where this is 0, because a raised black point is a clip and
    // the clip has to include the negatives (`s1_7_hdr_curve.metal` rule 3, `CurveLUT.blackPoints`).
    var e: SIMD4<Float>
}

private struct ColorParams {
    var a: SIMD4<Float>   // vibrance, saturation, identity
    var b: SIMD4<Float>   // contentOrigin.xy, contentSize.xy (canvas pixels) — the letterbox guard
}

/// Mirror of `Kernels/s3_6_hsl.metal`'s two structs (派单 076, global triplet 101).
private struct HSLParamsU {
    var a: SIMD4<Float>   // contentOrigin.xy, contentSize.xy (canvas pixels) — the letterbox guard
    var g: SIMD4<Float>   // 101 — global: hue, saturation, luminance (slider units), pad
}

/// Mirror of `Kernels/s3_6b_point_colour.metal`, byte for byte (285).
private struct PointColorParamsU {
    var a: SIMD4<Float>   // contentOrigin.xy, contentSize.xy (canvas pixels) — the letterbox guard
    var b: SIMD4<Float>   // swatch count, chroma floor (0.5 ×), pad, pad
}

/// One point-colour swatch as the kernel reads it (285).
private struct PointColorSwatchU {
    var sample: SIMD4<Float>  // OKLab L, OKLab C, OKLCh hue° (sample), active
    var window: SIMD4<Float>  // hue platform°, hue shoulder° (already capped), chroma tol, L platform
    var adjust: SIMD4<Float>  // hue, saturation, luminance, featherScale
}

/// Mirror of `Kernels/s3_4_bw.metal` (2026-10-28, P0-4). The band table is the **same**
/// `HSLBandU` array S3.6 uploads — one band geometry, two consumers.
private struct BWParamsU {
    var a: SIMD4<Float>   // contentOrigin.xy, contentSize.xy (canvas pixels) — the letterbox guard
    var b: SIMD4<Float>   // perChannelGrey (tests only), stops per full mix, pad, pad
}

/// One band as the kernel reads it: the three slider values in units, and the reach towards the
/// previous/next centre in **OKLCh degrees** (which is what makes the weights a partition of unity).
private struct HSLBandU {
    var v: SIMD4<Float>   // hue, saturation, luminance (units), centre (OKLCh degrees)
    var e: SIMD4<Float>   // halfWidth to the previous centre, halfWidth to the next, pad, pad
}

/// Mirror of `Kernels/s3_8_grade.metal` (2026-10-28, P0 色彩分级), byte for byte.
///
/// Three `float4`s — one per wheel, each `(hue, saturation, lightness)` in slider units — plus the
/// content rect and the one test-only flag. Slider units, not converted values: the kernel converts
/// after blending (`ColorGrade.effective` does the same on the host), which is what makes a neutral
/// wheel deliver exactly zero in its own region.
private struct GradeParams {
    var a: SIMD4<Float>   // contentOrigin.xy, contentSize.xy (canvas pixels) — the letterbox guard
    var b: SIMD4<Float>   // globalWeights (tests only), pad, pad, pad
    var sh: SIMD4<Float>  // shadows:    hue, saturation, lightness, 0
    var mid: SIMD4<Float> // midtones:   hue, saturation, lightness, 0
    var hi: SIMD4<Float>  // highlights: hue, saturation, lightness, 0
}

private struct VignetteParams {
    var a: SIMD4<Float>   // amount, midpoint, feather, pad
    var b: SIMD4<Float>   // frameSize.xy, frameOrigin.xy (the whole frame, in content pixels)
    var c: SIMD4<Float>   // identity, contentOrigin.x, contentOrigin.y, pad
}

/// Mirror of `Kernels/s3_7_grain.metal`, byte for byte — the same geometry convention as S3c's
/// (`p.b`/`p.c` are shared verbatim), so grain is a property of the frame and not of the window.
private struct GrainParams {
    var a: SIMD4<Float>   // amount, size, roughness, seed
    var b: SIMD4<Float>   // frameSize.xy, frameOrigin.xy (the whole frame, in content pixels)
    var c: SIMD4<Float>   // identity, contentOrigin.x, contentOrigin.y, pad
}

/// Mirror of `Kernels/s3_8_detail_fx.metal`, byte for byte. One struct for every pass of the stage:
/// each kernel reads the two or three fields it needs and ignores the rest, so the CPU side has one
/// object to keep in step with one header.
private struct DetailFXParamsU {
    var a: SIMD4<Float>    // texture, clarity amounts (−1…1 = the document's −100…100 /100), pad, pad
    var luma: SIMD4<Float> // Rec.709 luma weights, pad
    var d: SIMD4<Float>    // epsilon (this band's), unread, unread, unread
    var e: SIMD4<Float>    // gradient gate: g0, g1 (luma per 1/q texel), pad, pad
    var b: SIMD4<Int32>    // canvasW, canvasH, q (statistics block), radius in the 1/q domain
    var c: SIMD4<Int32>    // qW, qH, segment length, pad
    var f: SIMD4<Float>    // 164: denoise luma amount, chroma amount (0…1); 553: headroom (0/1 = pre-553)
    /// 181 — local detail: `maskCount, contentOriginX, contentOriginY, 0` and
    /// `contentWidth, contentHeight, 0, 0`. Mirror of `DetailFXParams.g` / `.h`.
    var g: SIMD4<Int32>
    var h: SIMD4<Int32>
}

/// Mirror of `Kernels/s3_10_sharpen.metal`, byte for byte (185). Six `float4`/`int4`, i.e. 96 bytes:
/// the layout the five passes all read.
private struct SharpenParams {
    var a: SIMD4<Float>   // amount (0…1.5) · radius σ (px) · detail (0…1) · masking (0…1)
    var b: SIMD4<Int32>   // canvasW · canvasH · q (block) · useFine
    var c: SIMD4<Int32>   // qW · qH · contentOriginX · contentOriginY
    var d: SIMD4<Int32>   // contentW · contentH · 0 · 0
    var e: SIMD4<Float>   // luma weights · mask knee g0
    var f: SIMD4<Float>   // mask knee g1 · allowance (codes) · 0 · 0
}

/// Mirror of `Kernels/s3_9_denoise.metal`, byte for byte (171). The three passes (sigma, splat,
/// blur) read different fields of the same object, exactly like `DetailFXParamsU`.
private struct DenoiseParamsU {
    var canvas: SIMD4<Int32> // w, h, cell, zBins
    var grid: SIMD4<Int32>   // gW, gH, axis (0 = x, 1 = y), pad
    var n: SIMD4<Float>      // luma amount, chroma amount, 553 headroom (0/1 = pre-553), pad
}

/// 365 — mirror of `Kernels/s1_65_denoise.metal`, byte for byte. `fit` is the **output** of
/// `s1_65_noise_model` and the input of `s1_65_apply`; the CPU never invents its four numbers.
private struct S1_65ParamsU {
    var canvas: SIMD4<Int32> // w, h, cell, zBins
    var grid: SIMD4<Int32>   // gW, gH, pass, pad
    var n: SIMD4<Float>      // amount, eps, logLo, logHi
    var fit: SIMD4<Float>    // a, b, residual, clamped ratio (written by the model pass)
}

/// Mirror of `Kernels/s1_9_dehaze.metal`, byte for byte (117 / 2026-10-31 / 160).
///
/// 160 — the statistics moved to a **fixed 512-long-edge proxy of the whole picture**, so `c`, `d`
/// and the content rect `b` no longer describe the render texture for the estimating passes. They
/// still describe the *canvas* for `apply` (letterbox guard); the proxy grid has its own fields and
/// the frame veil grid has another, because `apply` runs at full resolution and must sample a veil
/// whose texel is `qTex = qCanvas·scale` canvas pixels.
private struct DehazeParamsU {
    var a: SIMD4<Float>   // amount (−1…1), ω, t0, "no haze" threshold for A
    var b: SIMD4<Float>   // canvas content rect: origin x, origin y, width, height (letterbox guard)
    var c: SIMD4<Int32>   // proxyW, proxyH, qProxy (block size on the proxy), proxyQW
    var d: SIMD4<Int32>   // proxyQH, box axis (0 = h, 1 = v), box segment length, box radius in blocks
    var e: SIMD4<Float>   // 130: k (2σ, legacy participation only), legacy switch, 135: κ (A cap), 141: g
    var j: SIMD4<Int32>   // sourceSize.xy, quarterTurns, pad
    var l: SIMD4<Float>   // the knee, legacy block-min t, pad, pre-374 participation switch
    // 160 — apply's picture map: frameOrigin.xy, contentOrigin.xy. `imgPx = px + ½ − zw + xy`.
    var m: SIMD4<Float>
    // 160 — the picture's own grid in content pixels: frameSize.xy, pad, pad.
    var n: SIMD4<Float>
    // 160 — the frame veil grid (`apply` samples it bilinearly): veilW, veilH, qTex, pad.
    var o: SIMD4<Int32>
}

private struct DisplayParams {
    var m: simd_float4x4
    // identityMatrix, headroom, 503 picture ceiling (0 = caller predates 503),
    // 544 presentation-exit flag (1 = no headroom clamp here; present.metal applies it)
    var a: SIMD4<Float>
}

// MARK: - heal uniforms (mirror of s1_9_heal.metal, byte for byte)

/// One spot, in **S1 source pixels** (249): `center = c·sourceSize`, `radius` and the offset scaled
/// by the source short edge (`HealSpotU` in the kernel's own words).
private struct HealSpotU {
    var a: SIMD4<Float>   // centerSource.xy, radiusPx, feather
    var b: SIMD4<Float>   // offsetSource.xy, opacity, mode (0 heal, 1 clone, 2 redeye)
    var c: SIMD4<Float>   // 229 red gate: threshold, softness, 0, 0 (display-encoded redness)
}

private struct HealParamsU {
    var a: SIMD4<Float>   // sourceOrigin.xy, sourceSize.xy — the decoded photograph, no letterbox
    // spotCount, boundaryMatch, dispatchOrigin.xy. The origin is (0, 0) on the pre-257 whole-canvas
    // dispatch and the spot's bbox corner on the 257 per-spot one: the kernel adds it to
    // `thread_position_in_grid`, so the pixel math below is untouched.
    var b: SIMD4<Float>
    // 257 frequency separation: on (1/0), gaussian sigma (source px), lowpass origin.xy. All zero
    // when the switch is off, which is the pre-257 uniform byte for byte.
    var c: SIMD4<Float>
    // 607c / 616: x = frequency separation / heal (1) vs plane (0); y = the test-only 1792ae6a
    // arithmetic; z = the test-only 607c arithmetic (outside-only blurred ring, n ≤ 2, 3 px cap);
    // w = 0. The 616 membrane is x = 1, y = 0, z = 0.
    var d: SIMD4<Float>
}

/// The fitted boundary correction, one record per spot (`HealStatU` in the kernel), unchanged for
/// the 1792 / 607c / redeye paths. The 616 membrane reads its 127 harmonics from the separate 765-
/// float-per-spot `coef` buffer (`c·255 + 0` = a0, `+ 2n−1` = a_n, `+ 2n` = b_n); `d0.w` still
/// carries the 607c detail gain to both heals.
private struct HealStatU {
    var c0: SIMD4<Float>   // R: a0, a1, b1, 0
    var c1: SIMD4<Float>   // G
    var c2: SIMD4<Float>   // B
    // 607 second harmonic: (a2, b2, 0, 0) — the n = 2 Poisson term (`u²−v²`, `2uv`).
    var d0: SIMD4<Float>   // R
    var d1: SIMD4<Float>   // G
    var d2: SIMD4<Float>   // B
}

/// 616 — the reverse gate for the exact-membrane heal. `true` forces the preserved 607c arithmetic
/// (blurred boundary ring, n ≤ 2, 3 px-capped feather) through `RenderOptions.healLegacy607c` in
/// `encodeHeal`, so `HealBrush607RealPhotoTests` and `HealHarmonic615Tests` can show the new
/// acceptance assertions going red rather than claiming they would. The app never touches it.
public enum HealHarmonic615 {
    nonisolated(unsafe) public static var disabled = false
}

/// Mirror of `Kernels/histogram_sample.metal`, byte for byte: the picture's rect inside the frame
/// (in texels), the stride each output texel jumps, and 372's photograph coverage.
struct HistSampleParams {
    var a: SIMD4<Float>   // origin.xy, size.xy
    var b: SIMD4<Float>   // step.xy, dstSize.xy
    var c: SIMD4<Float>   // canvasSize.xy, coverage enabled, 0
    var p0: SIMD4<Float>  // nx, ny, offset, 0 — canvas-normalised half-plane
    var p1: SIMD4<Float>
    var p2: SIMD4<Float>
    var p3: SIMD4<Float>
}

/// **372 — the reverse gate.** `true` restores the pre-372 behaviour (the coverage test is a constant
/// true, i.e. every texel of the picture rect is counted), so the acceptance can show the bin-0 spike
/// coming back rather than claiming it would. The app never touches it; it ships `false`.
public enum HistogramMatte372 {
    nonisolated(unsafe) public static var ignoresPhotoQuad = false
}

/// 372 — the photograph's coverage in the canvas the sample reads, as four half-planes.
///
/// The quad arrives in canvas **pixels** (the photograph's four corners, from the same
/// `CropGeometry` walk that placed S0's picture: `Plan` maps them through the owner's forward map
/// and the plan's integer placement). It is normalised here, once, and shipped to the kernel; the
/// kernel evaluates `dot(n, q) <= offset` per sample.
///
/// `nil` means "nothing to exclude": no quad, a degenerate one, or one that contains the whole
/// canvas. That last case is every neutral document — its quad *is* the canvas rect — and it is why
/// the pre-372 arithmetic and bytes are untouched there.
struct HistogramCoverage {
    /// A value no photograph can hold (see `histogram_matte_sample()` in the kernel).
    static let excludedSample = LinearSample.excludedSample

    let canvas: SIMD2<Float>
    let planes: [SIMD4<Float>]

    init?(quad: [CGPoint]?, canvas: ImageSize) {
        guard let quad, quad.count == 4, !HistogramMatte372.ignoresPhotoQuad else { return nil }
        let w = Float(max(canvas.width, 1)), h = Float(max(canvas.height, 1))
        let points = quad.map { SIMD2<Float>(Float($0.x) / w, Float($0.y) / h) }
        // The quad is convex (a rectangle under a rotation and a homography), so it is the
        // intersection of its four edges. The interior side is resolved from the centroid, which
        // makes the winding irrelevant (a flip mirrors the order).
        var cx: Float = 0, cy: Float = 0
        for p in points { cx += p.x; cy += p.y }
        let centre = SIMD2<Float>(cx / 4, cy / 4)
        var built: [SIMD4<Float>] = []
        for i in 0..<4 {
            let a = points[i], b = points[(i + 1) % 4]
            let ex = b.x - a.x, ey = b.y - a.y
            let len = (ex * ex + ey * ey).squareRoot()
            guard len > 1e-12 else { return nil }
            var n = SIMD2<Float>(ey / len, -ex / len)
            if n.x * (centre.x - a.x) + n.y * (centre.y - a.y) > 0 {
                n = -n
            }
            // A millionth of the canvas is sub-pixel at every render size; it keeps a sample whose
            // centre sits *on* the photograph's edge inside, so the boundary loses no pixels.
            built.append(SIMD4<Float>(n.x, n.y, n.x * a.x + n.y * a.y + 1e-6, 0))
        }
        // If every corner of the canvas is inside, every sample is: the pre-372 path, exactly.
        let canvasCorners = [SIMD2<Float>(0, 0), SIMD2<Float>(1, 0),
                             SIMD2<Float>(1, 1), SIMD2<Float>(0, 1)]
        let containsCanvas = canvasCorners.allSatisfy { c in
            built.allSatisfy { c.x * $0.x + c.y * $0.y <= $0.z }
        }
        guard !containsCanvas else { return nil }
        self.canvas = SIMD2<Float>(w, h)
        self.planes = built
    }

    /// Whether a texel centre `(x, y)` in the render's canvas is inside the photograph's quad —
    /// the CPU mirror of `histogram_sample_covered` in `histogram_sample.metal`. Used by the
    /// whole-canvas `collectHistogram` fallback (no grid) so it excludes the same matte corners.
    func contains(texelX x: Int, texelY y: Int) -> Bool {
        let invX = 1 / max(canvas.x, 1), invY = 1 / max(canvas.y, 1)
        let qx = (Float(x) + 0.5) * invX
        let qy = (Float(y) + 0.5) * invY
        for plane in planes where qx * plane.x + qy * plane.y > plane.z { return false }
        return true
    }

    func params(origin: SIMD4<Float>, step: SIMD4<Float>) -> HistSampleParams {
        HistSampleParams(a: origin, b: step,
                         c: SIMD4<Float>(canvas.x, canvas.y, 1, 0),
                         p0: planes[0], p1: planes[1], p2: planes[2], p3: planes[3])
    }

    /// The readback still contains the excluded texels (written as `excludedSample`). Where they
    /// landed depends on the measurement domain (`encoded`): an **encoded** sample files a negative
    /// into bin 0 (the pre-596 filing), while a **scene-linear** sample counts it in `belowZero` and
    /// in no bin (596). Remove exactly those sentinel samples from the matching counter — bin 0 on
    /// the encoded path, `belowZero` on the linear path — so the plot is the photograph's
    /// distribution, `sampleCount` is the number of photograph samples and `total == sampleCount`
    /// stays true. Never subtract a sentinel from a real black bin on the linear path (812).
    ///
    /// The sentinel is a value the photograph cannot produce, so it is counted from the bytes rather
    /// than re-deriving the geometry on the CPU: the GPU's decision and this subtraction cannot
    /// disagree by even one sample.
    func removingExcludedSamples(from histogram: Histogram, rgba: [Float16],
                                 width: Int, rect: ImageRect, encoded: Bool) -> Histogram {
        var excluded = 0
        for y in rect.y..<rect.maxY {
            let row = y * width
            for x in rect.x..<rect.maxX where rgba[(row + x) * 4] == Self.excludedSample {
                excluded += 1
            }
        }
        guard excluded > 0 else { return histogram }

        let rawCount = Double(histogram.sampleCount)
        let realCount = Double(max(histogram.sampleCount - excluded, 1))
        // A linear sample counts the sentinel in `belowZero`; the encoded sample (and the test-only
        // pre-596 gate, which puts linear negatives back into bin 0) files it in bin 0.
        let sentinelInBelowZero = !encoded && !HistogramBelowZero596.filesNegativesIntoBinZero
        func fixed(_ channel: HistogramChannel) -> HistogramChannel {
            var bins = channel.bins
            var belowZero = channel.belowZero
            if sentinelInBelowZero {
                belowZero = max(0, belowZero - excluded)
            } else if !bins.isEmpty {
                bins[0] = max(0, bins[0] - excluded)
            }
            let lowCount = (channel.clippedBlack * rawCount).rounded() - Double(excluded)
            return HistogramChannel(
                bins: bins, hdrBins: channel.hdrBins,
                clippedHDR: channel.clippedHDR * rawCount / realCount,
                clippedScreen: channel.clippedScreen * rawCount / realCount,
                clippedBlack: max(0, lowCount) / realCount,
                belowZero: belowZero, measuredHeadroom: channel.measuredHeadroom)
        }
        return Histogram(binCount: histogram.binCount,
                         sampleCount: histogram.sampleCount - excluded,
                         canvas: histogram.canvas, roi: histogram.roi,
                         sampleSize: histogram.sampleSize, primaries: histogram.primaries,
                         headroom: histogram.headroom,
                         red: fixed(histogram.red), green: fixed(histogram.green),
                         blue: fixed(histogram.blue), luma: fixed(histogram.luma))
    }
}

/// The parameters of a sample with **no** coverage test — the pre-372 uniform, zero for the planes.
private func uncoveredSampleParams(origin: SIMD4<Float>, step: SIMD4<Float>)
    -> HistSampleParams {
    HistSampleParams(a: origin, b: step, c: SIMD4<Float>(1, 1, 0, 0),
                     p0: .zero, p1: .zero, p2: .zero, p3: .zero)
}

/// 080 — mirror of `CompareParams` in `s5_before_after.metal`, byte for byte.
///
/// The boundary arrives as a **pixel index**, not a fraction: `CompareSplit.dividerPixel(canvas:)`
/// is the one derivation, so the composite cannot put a pixel on the other side of the line than
/// `CompareSplit.side(x:y:canvas:)` says owns it.
private struct CompareParams {
    var a: SIMD4<Float>   // divider index, axis (0 vertical / 1 horizontal), line width, pad
}

// MARK: - mask uniforms (mirror of s1_5_mask_atlas.metal / s1_6_local.metal, byte for byte)

private struct MaskAtlasParams {
    var a: SIMD4<Float>   // canvasSize.xy, contentOrigin.xy
    var b: SIMD4<Float>   // contentSize.xy, sourceSize.xy
    var c: SIMD4<Float>   // crop rect
    var d: SIMD4<Float>   // cos, sin, flipH, flipV
    var e: SIMD4<Int32>   // maskCount
    var f: SIMD4<Float>   // frameSize.xy, frameOrigin.xy (content pixels of the whole frame)
    // 147 — S1's exposure gain (x). The picture predicates divide their sample by it.
    var g: SIMD4<Float>
}

private struct MaskDescU {
    // `w` is 1 when any component reads the picture (kind 3/4) — the kernel's `needsPicture`.
    var meta: SIMD4<Int32>   // firstComponent, componentCount, invert, needsPicture
    var misc: SIMD4<Float>   // opacity
    // 081 — the canvas box this slice can be non-zero in, half-open (`x0, y0, x1, y1`).
    var rect: SIMD4<Int32>
}

private struct MaskShapeDescU {
    var meta: SIMD4<Int32>   // kind (0 linear, 1 radial, 2 brush, 3 colour, 4 luma, 5 semantic, −1 not evaluated), componentInvert, op, pad
    var p0: SIMD4<Float>     // linear: start.xy end.xy | radial: centre.xy radius.xy
                             // brush: firstStroke, strokeCount | colour: firstSample, count, tol, smooth
                             // luma: low, high, lowFeather, highFeather
    var p1: SIMD4<Float>     // linear: midpoint, feather | radial: cos, sin, feather
}

/// One brush stroke, flattened for the GPU. The point list lives in a separate `float4` array
/// (`x, y, pressure`); the document keeps the same three pieces — points, radius, flow — and never a
/// bitmap (§2).
private struct MaskStrokeDescU {
    var meta: SIMD4<Int32>   // pointFirst, pointCount, closed, pad
    var misc: SIMD4<Float>   // radius (short edge), feather, flow, erase
    var bmin: SIMD4<Float>   // bounding box in normalised source, already grown by the radius
    var bmax: SIMD4<Float>
}

private struct LocalParamsU {
    var a: SIMD4<Int32>   // anyActive, maskCount
}

private struct LocalAdjustU {
    var a: SIMD4<Float>   // gainR, gainG, gainB, amountScale
    var b: SIMD4<Float>   // contrast, **dHighlight EV**, **dShadow EV**, whites (085: the two lifts
                          // arrive as gated EV displacements, exactly like S2's `b`)
    // blacks, contrast travel (079 §2.1.2: the EV of bend at |contrast| = 100, `S2Contrast.travel`'s
    // derivation — was a pad until the masked contrast became 0107's bounded bend), pad, enabled.
    var c: SIMD4<Float>
    // 581 — midEV, highSlopeK, pad, pad. 中间调 has its own slot (never `b.x`: that is contrast's),
    // and `highSlopeK` is `S2Regions.highSlope(highlights:)` — the same number S2 receives in `d.x`.
    var d: SIMD4<Float>
}

/// 056 — the mirror of `LocalColorDesc` in `s3_5_local_color.metal`. Its own buffer rather than a
/// reuse of `LocalAdjustU`: S1.6 no longer carries hue/saturation, and a stage that reads two
/// numbers should be handed those two numbers, not a struct it has to interpret.
private struct LocalColorU {
    var a: SIMD4<Float>   // hue (units), saturation (units), amountScale (0…1), enabled
}

/// 181 — mirror of `MaskDetailDesc` in `s3_8_detail_fx.metal`: one mask that carries a local
/// 纹理/锐化 value. Compacted (a mask with both at 0 is absent), so `b.x` — the atlas slice — is the
/// only thing naming which slice it reads.
private struct MaskDetailU {
    var a: SIMD4<Float>   // texture (−1…1), sharpen (0…1), amount scale (0…1), enabled
    var b: SIMD4<Int32>   // atlas slice, 0, 0, 0
}

/// 056 — mirror of `LocalColorParams` in `s3_5_local_color.metal`.
private struct LocalColorParamsU {
    var a: SIMD4<Int32>   // anyActive, maskCount, pad, pad
    var b: SIMD4<Float>   // contentOrigin.xy, contentSize.xy (canvas pixels) — the letterbox guard
}

/// 005e — mirror of `ShowMaskParams` in `s4_show_mask.metal`.
private struct ShowMaskParams {
    var a: SIMD4<Int32>   // slice, pad, pad, pad
    var b: SIMD4<Float>   // strength, red.r, red.g, red.b
}

/// 005d — mirror of `MaskBlurParams` in `s1_7_mask_neighbourhood.metal`.
private struct MaskBlurParams {
    var a: SIMD4<Int32>   // canvasW, canvasH, segment length, sliceCount
    /// 081 — the dispatch window's origin inside the unchanged lattice (see the kernel).
    var b: SIMD4<Int32>   // xFirst, yFirst, pad, pad
}

/// 005d — mirror of `RefineParams` in `s1_7_mask_neighbourhood.metal`.
private struct RefineParams {
    var a: SIMD4<Int32>   // canvasW, canvasH, q, guided radius in the 1/q domain
    var b: SIMD4<Float>   // epsilon, lumaR, lumaG, lumaB
    var c: SIMD4<Float>   // strength, atlas slice, pad, pad
    var d: SIMD4<Int32>   // qW, qH, segment length, pad
}

/// Per-render mask tables, derived from `EditModel.masks` in atlas order. Buffers are cached by the
/// two key materials, so a frame with unchanged masks allocates nothing.
private struct MaskTable {
    let ids: [String]
    let masks: [MaskDescU]
    let shapes: [MaskShapeDescU]
    let adjust: [LocalAdjustU]
    /// 056 — S3.5's per-mask descriptors, same atlas order as `adjust`.
    let colorAdjust: [LocalColorU]
    /// 181 — S3.9's per-mask local detail, **compacted**: only masks that carry a value, in atlas
    /// order, each carrying its own slice index.
    let detailAdjust: [MaskDetailU]
    let strokes: [MaskStrokeDescU]
    let points: [SIMD4<Float>]
    let colours: [SIMD4<Float>]
    /// The atlas's declared neighbourhood: `featherRadius + guidedRadius`, per mask, in series.
    let dependency: TileDependency
    let maskBuffer: MTLBuffer
    let shapeBuffer: MTLBuffer
    let adjustBuffer: MTLBuffer
    let colorAdjustBuffer: MTLBuffer
    let detailAdjustBuffer: MTLBuffer
    let strokeBuffer: MTLBuffer
    let pointBuffer: MTLBuffer
    let colourBuffer: MTLBuffer
}

extension ColorGroup {
    /// The eight band centres, as **hue angles in the graph's working primaries**.
    ///
    /// **076 note.** These are *not* what S3.6 weights against any more: the bands left S3 (linear
    /// light) for S3.6 (OKLCh), and a band's centre is now an **OKLCh** hue —
    /// `HSLBands.centresDegrees`, the same eight physical colours measured in the space the maths runs
    /// in. What survives here is the *wheel*: `LocalColorStageTests` builds its fixture pixels at these
    /// angles (a mask's hue is still an HSL angle, so "the colour Lightroom calls red" has to be
    /// addressable in HSL), and `linearHSL` below is the conversion both derivations share.
    ///
    /// Lightroom's wheel is `[0, 30, 60, 120, 180, 240, 285, 315]` **in sRGB**. A hue angle is not a
    /// physical colour — it is a direction from grey in whatever RGB basis the three numbers happen to
    /// be written in — so the moment the working space became Rec.2020 (075) those eight numbers
    /// stopped naming the colours the bands are named after: measured, a pixel on Lightroom's green
    /// centre reads **102.6°** in Rec.2020, 17.4° away from 120°, which put it at 0.61 of the green
    /// tent's weight and made `hue +100` on the green band do 61 % of what the user asked for
    /// (075 §2.2, `LocalColorStageTests.testFullCanvasHueMatchesTheGlobalBandHue`).
    ///
    /// **The decision (owner, 2026-10-27, option A): the hue controls follow the working space.** So
    /// the centres are re-derived — same eight physical colours, new angles — rather than the hue
    /// being measured in a display-referred space on the side. The price is that an *existing*
    /// document's hue band now acts on a slightly different slice of colour than it did (a saturated
    /// red's band moves by 5.2°, green's by −17.4° in code angle but acts on the same green); the
    /// benefit is that the local and global hue controls stay one control with one definition, and no
    /// second sRGB↔Rec.2020 conversion appears anywhere in a frame.
    ///
    /// **Cost: none per frame.** This is a `static let` evaluated once; the numbers travel in the same
    /// eight `float4`s that already carried the centres (`RenderGraph.bandBuffer`).
    ///
    /// The sample colour is `hsl(h, 0.85, 0.5)` — the middle of the shades the fixtures and the panel
    /// use. The hue spread across saturations is ≈0.3° (a linear basis change keeps the *ordering*
    /// and, nearly, the angle), which is inside the 0.5° the local/global equality test allows.
    public static let bandCentresDegrees: [Double] = {
        let lightroom: [Double] = [0, 30, 60, 120, 180, 240, 285, 315]
        let toWorking = ColorPrimaries.conversion(from: .sRGB, to: ColorPrimaries.working)
        return lightroom.map { degrees in
            let w = toWorking.applying(to: linearHSL(h: degrees / 360, s: 0.85, l: 0.5))
            return linearHSLHue(w) * 360
        }
    }()

    /// `hsl → linear RGB`, the same arithmetic as `color_hsl.metal`'s inverse (and as the colour maths
    /// in `LocalColorStageTests`, which is deliberately an independent implementation).
    ///
    /// Internal since 076: `HSLBands.centresDegrees` builds the eight band colours with it, so the
    /// wheel's colours and the HSL stage's centres are the same eight physical colours by construction.
    static func linearHSL(h: Double, s: Double, l: Double) -> SIMD3<Double> {
        func channel(_ p: Double, _ q: Double, _ t0: Double) -> Double {
            var t = t0
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1.0 / 6.0 { return p + (q - p) * 6 * t }
            if t < 0.5 { return q }
            if t < 2.0 / 3.0 { return p + (q - p) * (2.0 / 3.0 - t) * 6 }
            return p
        }
        if s < 1e-9 { return SIMD3(l, l, l) }
        let q = l < 0.5 ? l * (1 + s) : l + s - l * s
        let p = 2 * l - q
        return SIMD3(channel(p, q, h + 1.0 / 3.0), channel(p, q, h), channel(p, q, h - 1.0 / 3.0))
    }

    /// The hue of a linear RGB triple, in turns — `rgb_to_hsl`'s `h`, which is what the band tent is
    /// measured against (`hueDeg = rgb_to_hsl(v).x * 360`).
    static func linearHSLHue(_ c: SIMD3<Double>) -> Double {
        let mx = max(c.x, max(c.y, c.z)), mn = min(c.x, min(c.y, c.z))
        let d = mx - mn
        if d < 1e-9 { return 0 }
        var h: Double
        if mx == c.x { h = (c.y - c.z) / d + (c.y < c.z ? 6 : 0) }
        else if mx == c.y { h = (c.z - c.x) / d + 2 }
        else { h = (c.x - c.y) / d + 4 }
        return h / 6
    }
}

// MARK: - graph

/// The editing graph: five stages, seven GPU passes, one code path.
///
/// Thumbnail, preview and export all come through here and differ only by `scale` (and the canvas
/// for a viewport). Every stage boundary is a cache key, so a slider that only touches S3 cannot
/// re-run S1 (docs/architecture-decisions.md D5/D6/D12). S1 and S1.6 have slots of their own
/// (`S1Entry`, §073) because the linear pass must be decided by *its own* inputs and its cost is
/// what a red-vs-blue slider step is measured in.
public final class RenderGraph {
    /// 584 — how many graphs are **alive** right now, and the high-water mark.
    ///
    /// The user's arithmetic is `per-graph bytes × graphs alive`: a 60 MP graph is ≈4 GB once its
    /// source, memos, stage cache and pool are counted, so three live graphs is the 12 GB+ he saw.
    /// Counting is the only way to answer "is the lifecycle holding the previous picture?" without
    /// guessing from a footprint. Tests read it; `photonsctl bench` and `ui-smoke` print it.
    private static let liveLock = NSLock()
    private static var _liveGraphCount = 0
    private static var _peakLiveGraphCount = 0
    public static var liveGraphCount: Int {
        liveLock.lock(); defer { liveLock.unlock() }
        return _liveGraphCount
    }
    public static var peakLiveGraphCount: Int {
        liveLock.lock(); defer { liveLock.unlock() }
        return _peakLiveGraphCount
    }
    private static func noteGraphBorn() {
        liveLock.lock()
        _liveGraphCount += 1
        _peakLiveGraphCount = max(_peakLiveGraphCount, _liveGraphCount)
        liveLock.unlock()
    }
    private static func noteGraphDied() {
        liveLock.lock()
        _liveGraphCount = max(0, _liveGraphCount - 1)
        liveLock.unlock()
    }
    /// Tests only — reset the high-water mark so a suite can measure one scenario.
    public static func resetPeakLiveGraphCount() {
        liveLock.lock(); defer { liveLock.unlock() }
        _peakLiveGraphCount = _liveGraphCount
    }

    /// **Tests only** — keep S1.5's work planes between frames, i.e. the pre-584 behaviour. It is the
    /// reverse gate for the scratch release: with this on a 60 MP graph holds ≈5.5 GB more than the
    /// shipped path, and the slot table shows it under `scratch`.
    public nonisolated(unsafe) static var retainsDenoiseScratchForTesting = false
    public let deviceName: String
    /// Upright source dimensions.
    ///
    /// Orientation is applied **before S0** (here, at ingestion), so every stage below sees the
    /// picture the way the photographer saw it: crop math, mask radii, straighten and the canvas
    /// aspect are all expressed in this frame, never in the stored-buffer frame. For `.up` — every
    /// file this build has ever decoded — `oriented()` is `self` and nothing is copied.
    public let sourceSize: ImageSize
    /// 611 — the lens profile this graph's source was decoded with, for the canonical-source map
    /// (`HealSourceMapping`). Read-only and intentionally narrow: the ring and the landing point
    /// need the same 097 warp S0 applies, and the graph is the one object that already holds it.
    public var lensProfileForSourceMapping: LensProfile? { input.lensProfile }
    /// The orientation that ingestion resolved, kept so the render key can name it.
    public let orientation: ImageOrientation

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let kernels: KernelLibrary
    private var filmTables = FilmTables()
    private let input: RenderInput
    private let sourceTexture: MTLTexture
    /// 143 — the illuminant measured from the decoded buffer, computed once per graph.
    ///
    /// The decode is at the file's as-shot balance, so this is the reference an explicit
    /// `(Kelvin, tint)` is divided by. It is a property of the **buffer** (not of the document), which
    /// is why it lives here next to `sourceTexture` and not in `EditModel`.
    private var measuredIlluminantCache: WhiteBalanceEstimate.Illuminant?
    private var measuredIlluminantDone = false
    /// The source after orientation, i.e. exactly what `sourceTexture` holds. Identical to
    /// `input.image` for `.up` (no copy), so the semantic matte raster and the GPU texture can
    /// never disagree about which way up the picture is.
    private let uprightImage: LinearImage
    private let pool: TexturePool
    private let cacheBudgetBytes: Int
    /// 584 — the hard cap on the **source-sized memos** this graph may keep between frames:
    /// `sourcePass` + `gmwCache.base` + `gmwCache.result`. The stage cache has its own budget;
    /// scratch/probe textures are never counted because they are released when the work ends.
    ///
    /// Default 1.2 GB, the number the ticket names. At 60 MP one source pass is 965 MB and one GMW
    /// texture 483 MB, so the default admits `result + base` (966 MB) and drops `sourcePass`; a graph
    /// that wants the source pass too can be built with a larger budget, and a test can set it to 0
    /// (always drop) or `Int.max` (never drop) to prove the memo is only an accelerator.
    private let memoBudgetBytes: Int

    private struct CacheEntry {
        let key: String
        /// 081 — the **same texture**, addressable a second way: by the key of the *composite*, i.e. of
        /// the last stage in the pipeline that owns a generic entry.
        ///
        /// The two keys answer two different questions. `key` is the per-stage key the walk consults
        /// ("would this stage's output be the one this document asks for?"). `resumeKey` is the
        /// question a frame with an unchanged document can ask in one go ("is the *whole chain* up to
        /// here the same?"), and only the last stage stores one. See `compositeKey(_:_:…)`.
        let resumeKey: String?
        let texture: MTLTexture
    }

    private var cache: [RenderStage: CacheEntry] = [:]
    private var cacheOrder: [RenderStage] = []
    /// 081 — **the cache is asked the composite question, and its budget did not move.**
    ///
    /// `local/perf/perf-baseline-2026-10-28.md` §3.3 measured a 60.32 Mpx export frame whose document
    /// was **untouched** at 59 ms against 85 ms with nothing reused: it re-ran **8 of the 11** stages
    /// (`s0 s1.7 s2 s3-color s3.5 s3.6 s3-vignette s4`). The cause was not an algorithm but arithmetic:
    /// the budget was the constant `1_500_000_000` bytes, one intermediate at this canvas is 483 MB, so
    /// three fit while seven stages own an entry — and because a frame inserts as it walks, the three
    /// that survived were the *last* three, with S0 always the first victim. At 4.10 Mpx the same code
    /// is perfect (1.5 GB = forty-five 32.8 MB frames) and the hot frame is S4 alone, 0.38 ms.
    ///
    /// There are two ways to make 60 Mpx behave like that, and they are not equivalent:
    ///
    ///   · **raise the budget** to one frame per stage (3.38 GB at 60 Mpx). Measured: hot 5.47 ms, one
    ///     stage — and **+1.93 GB of Metal** (4.0 more live 483 MB textures, 8.3 → 10.2 GB at the
    ///     steady state), because a retained entry is a texture the pool can no longer hand to the next
    ///     stage. It buys the number with memory at exactly the scale where memory is the constraint.
    ///   · **make the cache answer once what it is about to be asked eight times.** The key chain is a
    ///     hash chain (`RenderKeyChain.links`: each link is `H(digest(previous) | own material)`), so
    ///     "the last stage's composite key is unchanged" *implies* "every upstream stage's key is
    ///     unchanged". A frame can therefore check the composite **before walking**, and if it hits,
    ///     start at S4. The composite entry is the last stage's own texture — no extra texture, no
    ///     budget change, no change at 4.10 Mpx.
    ///
    /// This is the second one. The trade it makes: the win applies to the frame that changed *nothing*
    /// (the one the user sees when they are not dragging: release-after-drag, zoom/pan, a re-paint, the
    /// export's repeat frame), and a frame that changed one slider still runs its suffix — which is
    /// correct, since its suffix genuinely has to be recomputed. It also means the cache can stay
    /// 1.5 GB at every canvas size: nothing here claims a big canvas deserves a bigger cache.
    public private(set) var cacheBytes = 0
    public var cacheEntryCount: Int { cache.count }
    /// How many frames started from the composite instead of walking the pipeline, over this graph's
    /// life. The number the acceptance reads (it must be 1 per unchanged frame after the first).
    public private(set) var compositeResumes = 0

    /// 073 — **S1's output has its own slot**, and it is keyed by S1's own inputs.
    ///
    /// The user's report: 「每次动蓝色滑块，黑电平校准还得跑一次」. S1 is the linear-domain pass
    /// (levels → black trim → exposure gain → highlight recovery), so a *red* change must re-run it
    /// and nothing else should. The chain has had a per-stage cache since D5/D6 — a stage whose key
    /// did not move is a hit — but S1 was sharing the generic slot with six other stages, which made
    /// three things impossible to state or to test:
    ///
    ///   · **how often S1 runs** was only derivable from a frame's trace, never a number;
    ///   · the entry was the **first victim** of the generic budget (`cacheOrder.removeFirst()`), so on
    ///     a canvas big enough to exceed 1.5 GB — a 60 Mpx export is 480 MB *per stage* — S1 was evicted
    ///     on every frame and re-ran even when its key had not moved;
    ///   · the key was "whatever `RenderKeyChain` says", which is right but not *narrow*: this slot
    ///     names the exact inputs S1 reads (`s1Key`) and proves, byte for byte, that dropping any of
    ///     them serves a stale picture (`S1CacheTests.testRedGroupIsLoadBearing`).
    ///
    /// Exactly **one** texture lives here (4.10 Mpx rgba16Float = 33 MB); a key change replaces it and
    /// gives the old one back to the pool, and `invalidateCache()` frees it.
    private struct S1Entry {
        let key: String
        let texture: MTLTexture
    }
    private var s1Entry: S1Entry?
    /// Whether the red group (blacks/whites sliders, the absolute levels and 071's trim) is part of
    /// `s1Key`. **Never false in the app.** `S1CacheTests` sets it to false to demonstrate what a key
    /// that ignores the red group does: it serves a red change the previous linear buffer, and the
    /// byte-identical assertion has to fail. A cache whose key cannot be shown to be load-bearing is a
    /// cache nobody can trust.
    private let s1KeyIncludesRedGroup: Bool

    /// Whether S3.4 is put into the pipeline **even for a colour document**. **Never true in the
    /// app.**
    ///
    /// `BlackAndWhiteTests.testTheRefutationRunsTheKernelWithTheSwitchOff` sets it and shows what the
    /// structural claim buys: the same colour document, with the pass encoded, comes back as a
    /// different frame — so "the frame is byte-identical because the stage does not exist" is a fact
    /// about the pipeline rather than a hope about the kernel's arithmetic. It forces the *key* to say
    /// `bw=1` too (the stage has to exist for the trace, which is what the key set drives), which is
    /// why the forced render also changes the chain: a stage that runs must be a stage that is keyed.
    private let bwStageAlwaysRuns: Bool

    /// 073 — how many times each stage **ran**, and how many times its output came out of a cache,
    /// over the life of this graph. Merged from the frame's own trace at the end of `render`, so the
    /// counters cannot disagree with what the frame reported (`.sceneLinear` and `.localApply`
    /// included, both of which now have slots of their own).
    public private(set) var stageRuns: [RenderStage: Int] = [:]
    public private(set) var stageHits: [RenderStage: Int] = [:]
    /// 417 — the transmission floor **the shipped path passes** (`DehazeParamsU.a.z`, `t0`).
    ///
    /// One number with two readers: `s1_9_dehaze_apply`'s `t0`, and the acceptance tests that state
    /// their bounds in closed form rather than as literals — the adjacent-level slope ceiling
    /// `(1 − kDehazeGainFloor·t0)/(t0·A)` (`DehazeContrast401Tests`) and the model's own slope at `A`
    /// (`DehazeSeamTests`). Reading the literal in a test was what let 374's shoulder hide a slope
    /// that the shipped `t0` does not satisfy; tying both to this constant keeps them from drifting
    /// apart again.
    public static let dehazeTransmissionFloor: Double = 0.05

    /// **Tests only** — the airlight `A` S1.9 estimated on the last frame, when
    /// `RenderOptions.probesDehazeAirlight` asked for it. `nil` when the stage did not run or the flag
    /// is off, which is what makes "the production path never reads it back" checkable.
    public private(set) var lastDehazeAirlight: Double?
    /// The 4-byte readback the probe queues inside the frame's command buffer; consumed after commit.
    private var dehazeAirlightProbe: MTLBuffer?
    /// The number the acceptance of 073 reads: 1 for a burst of blue slider steps, one per red step.
    public var s1Passes: Int { stageRuns[.sceneLinear] ?? 0 }
    public var s1Hits: Int { stageHits[.sceneLinear] ?? 0 }
    /// S1.6 (`localApply`) — the mask stage a blue mask slider re-runs and S1 must not.
    public var s1_6Passes: Int { stageRuns[.localApply] ?? 0 }
    public var s1_7Passes: Int { stageRuns[.curve] ?? 0 }
    /// How many S1 textures are being held (0 or 1) and what they cost.
    public var s1CacheTextures: Int { s1Entry == nil ? 0 : 1 }
    public var s1CacheBytes: Int {
        guard let e = s1Entry else { return 0 }
        return e.texture.width * e.texture.height * 8
    }
    public var s1CacheKey: String? { s1Entry?.key }

    /// 030: **one** 64 KB buffer, rewritten in place per changed table (§6.4).
    ///
    /// The old `lutBuffers: [String: …]` dictionary grew without bound — 16 KB per distinct curve
    /// key, and the curve panel would drag a new key onto it sixty times a second. One buffer plus
    /// four keys answers the same question with a bounded cost: compare four point lists, rebuild
    /// only the slices whose key moved, `copyMemory` 16 KB each.
    private var curveTablesCache: HDRCurveTableCache?

    /// 005e: the semantic routes (system matte, then Vision) and the in-memory raster cache of §5.2.
    /// The cache lives with the graph because its lifetime is the session's, and it is keyed by
    /// `contentHash + kind + modelVersion` — no disk, deliberately.
    private let semanticProvider: SemanticMatteProvider
    private let semanticStore: SemanticMatteStore
    /// One reusable array texture holding the resolved mattes, recreated only when the digests move.
    private var semanticTextureCache: (key: String, texture: MTLTexture)?
    /// A 1×1 stand-in bound when the document has no semantic component. Metal requires a texture at
    /// the binding even when the kernel never samples it.
    private var semanticDummyTexture: MTLTexture?
    /// 171 — the bilateral grid's two bindings when the denoise is off. The apply kernel never reads
    /// them at amount 0, but `setTexture(nil)` is not a legal binding.
    private var denoiseDummy2DTexture: MTLTexture?
    private var denoiseDummy3DTexture: MTLTexture?

    /// The atlas is a side output, so it lives beside the stage cache instead of in it: one slot,
    /// keyed by `maskAtlasKey`. `ids` is the slice order the atlas was built in.
    private struct AtlasEntry {
        let key: String
        let texture: MTLTexture
        let ids: [String]
    }
    private var atlasCache: AtlasEntry?

    /// §3.4 step 3, the "same key" rule taken literally: the local stage's output is updated **in
    /// place** when the *atlas* key — i.e. the selection, the canvas and the tiling — is unchanged and
    /// only some masks' `applyKey` moved. Then the cached texture already holds the right pixels
    /// everywhere outside the changed masks' bounds, and a `.load` is what the texture already has,
    /// not a full-frame copy that must be paid for first (measured: that copy costs as much as the
    /// compute it saves, so without this the tile path is a pessimisation).
    private struct LocalEntry {
        /// `maskAtlasKey`: the region-level key. Everything that determines *where* coverage is.
        let atlasKey: String
        /// Per-mask `applyKey`, so "which masks moved" is answerable without re-deriving the table.
        let applyKeys: [String: String]
        /// The full local key (tiling suffix included) that produced `texture`.
        let key: String
        let texture: MTLTexture
        /// Bounds per mask, at the time it was written.
        let bounds: [String: MaskRect]
    }
    private var localEntry: LocalEntry?
    /// 566-A §12 — **the source-sized S1.5 memo, and the reason every zoom and window agrees.**
    ///
    /// The GMW chain now runs on the decoded `LinearImage` (before S0), not on the frame canvas. Its
    /// σ and flatness quantiles are estimated from the **source buffer**, which is the same buffer for
    /// a fit frame, a 1:1 window and an export, so the denoised pixels are one picture sampled three
    /// ways — invariance is structural, not a tuning trick. S0 and everything below it are unchanged.
    ///
    /// `base` is the operator at its fixed (§13) strength, both axes at 100 %. Any `(nr, cnr)` is one
    /// pointwise `out = in + amount·(base − in)` mix from it, so a slider tick is cheap while every
    /// new `(identity, blackOffset, nr, cnr, tuningVersion)` still has an exact result. The cached
    /// textures are source-sized and graph-owned, not pool textures.
    private struct GMWCache {
        /// `RenderGraph.denoiseBaseKey(identity:blackOffset:)` — everything that moves the
        /// operator's own output, including the source pass's primaries generation (§26). The two
        /// amounts are a pointwise mix on top of `base`, not part of the key.
        let key: String
        let luma: Double
        let chroma: Double
        let width: Int
        let height: Int
        /// The source-sized denoised picture at both strengths (the fixed operator output).
        ///
        /// 584 — `nil` after the base was evicted (an idle graph, a photo/rung switch, or the memo
        /// budget). `result` still carries the picture S0 consumes, so a frame whose amounts did not
        /// move is a hit; only a *new* amount has to recompute the operator. The recompute is
        /// deterministic, so a dropped base is an accelerator, never a pixel.
        let base: MTLTexture?
        /// `in + amount·(base − in)` for `(luma, chroma)`; the picture S0 consumes.
        let result: MTLTexture

        func discardingBase() -> GMWCache {
            GMWCache(key: key, luma: luma, chroma: chroma,
                     width: width, height: height, base: nil, result: result)
        }
    }
    private var gmwCache: GMWCache?
    /// 566-A §26 — the **decoded source converted to the working primaries and lifted by the black
    /// offset**, keyed by `(identity, blackOffset, primariesVersion)`.
    ///
    /// The pass is the same one §24 added, now also carrying 075's exit matrix (`decoded` linear
    /// sRGB → `working` Rec.2020). It is deliberately not part of the decode cache: dragging 黑电平
    /// must not re-decode (1–2 s at 60 MP), it may only re-derive this one pointwise pass. `identity`
    /// is the decoder's own `DecodeInputs` digest, so a new development invalidates it; the offset is
    /// the clamped document value; the primaries generation separates a matrix change from a stale
    /// texture without re-decoding. Two hand-edited out-of-envelope offsets cannot alias either.
    private struct SourcePassCache {
        let identity: String
        let offset: Double
        let primariesVersion: Int
        let width: Int
        let height: Int
        let texture: MTLTexture
    }
    private var sourcePassCache: SourcePassCache?
    /// P1e — the `showMask` overlay's own reuse slot: the display frame with the overlay painted, plus
    /// the key it was painted for.
    ///
    /// The pass is one pointwise compute over the whole canvas reading the atlas slice, and its output
    /// is a pure function of the display frame the key chain already names, the slice, and the mask id.
    /// A frame that moved none of those (a workspace switch, a redraw after the window regained focus,
    /// an animation that never touched the document) used to pay it again — 0.46 ms at 4.10 Mpx, a whole
    /// S4 for pixels that would be byte-identical. This slot is what turns that into a lookup.
    ///
    /// The texture here is the graph's, not the pool's: it is handed out as a frame so the canvas can
    /// present it, and `recycle(output:)` refuses to pool it (see there). Dropped whenever a frame shows
    /// no overlay, so hiding the mask returns the canvas-sized texture instead of holding 32.8 MB.
    private struct ShowMaskEntry {
        /// Everything the pass reads: the upstream chain's resume key, the display key, the atlas key,
        /// the mask id and the slice. Equal key ⇒ equal pixels.
        let key: String
        let texture: MTLTexture
    }
    private var showMaskEntry: ShowMaskEntry?
    /// How many times the overlay pass has actually run on this graph. The counter exists for the same
    /// reason `compositeResumes` does: "it was skipped 20 times" is a measurement, not an opinion.
    public private(set) var showMaskPasses: Int = 0
    /// One reusable array texture (allocation on a size/count change only).
    private var atlasPool: (key: String, texture: MTLTexture)?
    private var maskTables: [String: MaskTable] = [:]

    public init(input: RenderInput, cacheBudgetBytes: Int = 1_500_000_000,
                memoBudgetBytes: Int = 1_200_000_000,
                semanticMatte: SemanticMatteProvider = SystemSemanticMatteProvider(),
                textureRetention: TextureRetention = .oneFrame,
                s1KeyIncludesRedGroup: Bool = true,
                bwStageAlwaysRuns: Bool = false) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw RenderError.noMetalDevice }
        guard let queue = device.makeCommandQueue() else { throw RenderError.noMetalDevice }
        self.device = device
        self.queue = queue
        self.deviceName = device.name
        self.kernels = KernelLibrary(device: device)
        self.input = input
        self.cacheBudgetBytes = cacheBudgetBytes
        self.memoBudgetBytes = memoBudgetBytes
        self.s1KeyIncludesRedGroup = s1KeyIncludesRedGroup
        self.bwStageAlwaysRuns = bwStageAlwaysRuns
        self.pool = TexturePool(device: device, retention: textureRetention)
        self.semanticProvider = semanticMatte
        self.semanticStore = SemanticMatteStore()
        // Orientation is applied here, once, before S0 sees a pixel (§11.2). `oriented()` is
        // identity for `.up`, so the pre-orientation path allocates nothing and its output is
        // byte-identical to before.
        self.orientation = input.image.orientation
        let upright = input.image.oriented()
        self.uprightImage = upright
        self.sourceSize = ImageSize(width: upright.width, height: upright.height)

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float,
                                                            width: upright.width,
                                                            height: upright.height,
                                                            mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw RenderError.allocationFailed(sourceSize.keyString)
        }
        upright.rgba.withUnsafeBytes { raw in
            tex.replace(region: MTLRegionMake2D(0, 0, upright.width, upright.height),
                        mipmapLevel: 0,
                        withBytes: raw.baseAddress!,
                        bytesPerRow: upright.width * 8)
        }
        self.sourceTexture = tex
        RenderGraph.noteGraphBorn()
    }

    deinit {
        // Nothing to tear down explicitly: Metal objects are ARC-managed.
        RenderGraph.noteGraphDied()
    }

    // MARK: - 143 white balance (our own estimate, not the decoder's)

    /// The scene illuminant measured from this graph's decoded buffer. Computed once; the buffer is
    /// immutable for the life of a graph (a new rung gets a new graph — see `LoupeController`).
    public var measuredAsShotIlluminant: WhiteBalanceEstimate.Illuminant {
        if !measuredIlluminantDone {
            measuredIlluminantCache = WhiteBalanceEstimate.estimate(from: uprightImage)
            measuredIlluminantDone = true
        }
        return measuredIlluminantCache ?? .neutral
    }

    /// The balance this graph's buffer was developed at (194). `.asShot` for every decode that asked
    /// for nothing — tests, thumbnails, an as-shot document.
    public var bufferWhiteBalance: WhiteBalance { input.whiteBalance }

    /// **195's A/B hook (tests only).** When set, S1 applies *this* matrix instead of the computed
    /// preview matrix, so one renderer can measure "the full 3×3" against "its diagonal" against
    /// "194's solver gain" with every other stage held still — which is the evidence §3 asks for and
    /// the only way to attribute the residual to the cross terms rather than to something else.
    /// `nil` (the shipped spelling) is always the computed matrix.
    public var previewMatrixOverride: Matrix3?

    /// True when the last `whiteBalanceMatrix(from:to:)` refused the model's matrix and used the
    /// diagonal instead (`WhiteBalanceEstimate.isPlausiblePreviewMatrix`). Reported so a test can say
    /// *which* pairs the valve fired on rather than leaving it invisible.
    public private(set) var whiteBalanceFellBackToDiagonal = false

    /// True when the last `whiteBalanceMatrix(from:to:)` refused `M_anchor(buffer)⁻¹` (|det| < 1e-6)
    /// and used the identity instead — 路线 B's guarded inverse, reported rather than thrown.
    public private(set) var whiteBalanceInverseFellBack = false

    /// The S1 gain for a document's white balance, relative to the buffer's own as-shot estimate.
    public func whiteBalanceGain(for whiteBalance: WhiteBalance)
        -> (r: Double, g: Double, b: Double) {
        WhiteBalanceEstimate.gain(for: whiteBalance, asShot: measuredAsShotIlluminant)
    }

    /// S1's **white-balance matrix** on **this** buffer for a document's pair (194 two-stage, 195
    /// calibrated).
    ///
    /// Three cases, in this order, and the order is the honesty:
    ///
    ///  1. **Both as shot** — the identity, exactly the pre-194 arithmetic (a document that follows the
    ///     file's own balance must keep every pixel and every key it had).
    ///  2. **The buffer was developed at the document's pair** — the identity too: the decoder already
    ///     baked the balance into these pixels, and applying it again would correct the frame twice.
    ///     This is the settled frame, and it is why `whiteBalanceGain` reports `(1, 1, 1)` there.
    ///  3. Otherwise the **calibrated** matrix that moves the buffer's pair to the document's:
    ///     `M(document) · M(buffer)⁻¹` from `WhiteBalanceCalibration` — the table §1.5 asks for, fitted
    ///     against the decoder in scene-linear light, interpolated bilinearly in `(log K, tint)`.
    ///
    /// 195 replaced 143's von Kries diagonal here, with `WhiteBalanceEstimate.relativeMatrix` — the
    /// complete Bradford product the estimate always carried. The diagonal is still in the kernel as
    /// the `e.z == 0` spelling (so an as-shot document's bytes cannot move); the drag multiplies by
    /// the whole 3×3, whose cross terms are what §2's 97 codes at 3200 K were missing.
    public func whiteBalanceMatrix(from buffer: WhiteBalance, to document: WhiteBalance)
        -> Matrix3 {
        if document.isAsShot && buffer.isAsShot { return .identity }
        if document == buffer { return .identity }
        if let override = previewMatrixOverride { return override }
        // 路线 B (2026-10-31): the matrix is the anchor-relative increment
        // `M_anchor(document) · M_anchor(buffer)⁻¹`, where the anchor is 6000 K / tint 0 and
        // `M_anchor(anchor)` is exactly `I`. The buffer here **is** the settled frame — the base the
        // drag starts from — so a light drag only carries the model's error over the distance it
        // travelled, and `document == buffer` above is the byte-identical first frame.
        let relative = WhiteBalanceEstimate.anchorRelativeMatrix(from: buffer, to: document,
                                                                 asShotPair: input.asShotPair)
        whiteBalanceInverseFellBack = relative.inverseFellBack
        let matrix = relative.matrix
        guard WhiteBalanceEstimate.isPlausiblePreviewMatrix(matrix) else {
            // 195's valve: the model extrapolated (measured 4.06× blue at 2850 K/+60, 218 codes), so
            // this frame takes the diagonal the estimate already had instead of a violent matrix.
            whiteBalanceFellBackToDiagonal = true
            let g = WhiteBalanceEstimate.relativeGain(from: buffer, to: document,
                                                      asShot: measuredAsShotIlluminant)
            return Matrix3(rows: [[g.r, 0, 0], [0, 1, 0], [0, 0, g.b]])
        }
        return matrix
    }

    /// The diagonal of `whiteBalanceMatrix` — the number a frame **reports** as its applied gain
    /// (`RenderResult.whiteBalanceGain`), green-normalised exactly as 143's gain was.
    ///
    /// It is derived from the matrix rather than computed beside it so the two cannot disagree; for a
    /// settled frame the matrix is the identity and this is `(1, 1, 1)`, which is 194 §3's contract
    /// ("one application, never two") still holding.
    public func whiteBalanceGain(from buffer: WhiteBalance, to document: WhiteBalance)
        -> (r: Double, g: Double, b: Double) {
        let m = whiteBalanceMatrix(from: buffer, to: document)
        let g = m[1, 1]
        guard g.isFinite, abs(g) > 1e-9 else { return (1, 1, 1) }
        func clamp(_ v: Double) -> Double {
            guard v.isFinite, v > 0 else { return 1 }
            return min(max(v / g, 1.0 / 20), 20)
        }
        return (clamp(m[0, 0]), 1, clamp(m[2, 2]))
    }

    // MARK: plan

    private struct Plan {
        let canvas: ImageSize
        let content: ImageSize
        let origin: SIMD2<Float>
        /// Edge-spelled crop, already resolved from `aspectLock` and clamped: what S0 samples.
        let crop: CropRect
        /// The whole cropped picture's own pixel grid at this render's `scale`. Every spatially
        /// normalized parameter belongs to it. (`RenderOptions.outputWindow` indexes the *canvas*,
        /// which is this grid plus the AABB margin — see `window` and `inset` in `plan`.)
        let frame: ImageSize
        /// 191 — **canvas pixels per image pixel**: `options.scale` times the letterbox squeeze `kx`
        /// (1 on every path that does not rescale the content rect). The picture's own grid is the
        /// unit `EditModel`'s spatially-normalized numbers are written in — S3.10's radius, its mask
        /// knee and its block window are all image pixels — and the kernel runs on the canvas, so
        /// this is the one factor that converts them (`1` at 1:1, `0.293` for a 4 MP fit preview).
        /// Before 191 those parameters were read straight into the canvas: a fit preview was a
        /// 3.45× stronger sharpen than the same document at 1:1.
        let imageScale: Double
        /// The part of the canvas this render produces, or `nil` for all of it (the pre-window
        /// behaviour, and what every caller that does not name a window gets). 176: the grid is the
        /// whole output — `canvasSize`'s AABB at θ ≠ 0, `frame` otherwise.
        let window: ImageRect?
        /// `frame` and the window's origin in **content pixels** — the units S0/S1.5/S3c address a
        /// pixel in. They differ from `frame`'s own units only when letterboxing rescaled the content
        /// rect (`content < requested`), which is the same proportional squeeze the whole-frame path
        /// has always applied.
        let frameSize: SIMD2<Float>
        let frameOrigin: SIMD2<Float>
        /// `frame` in canvas pixels: what mask radii (feather, guided) normalize against (§4.6), so a
        /// feather keeps its physical size inside a window. Equal to `content` without a window, so
        /// the no-window path keeps 005d's exact numbers.
        let frameInCanvas: ImageSize
        /// The window reaches past the frame — the loupe's "let the picture leave the edge" camera.
        /// S0 writes **background** (`float4(0)`) where the window misses the picture instead of
        /// stretching the frame's edge texels outward, which is what bare clamp-to-edge would do.
        /// Always false for a window that names a rect inside the frame, so every pre-existing key,
        /// golden and edge-sample behaviour is untouched.
        let backgroundOutside: Bool
        let keys: StageKeys
        /// S0's two fast paths (029). Decided once, here, so the kernel's branch and the trace cannot
        /// disagree about which one a frame took.
        ///
        /// `s0Identity`: nothing to transform and no CA — copy texels, bit-exact.
        /// `s0PureCA`: nothing to transform **but** α ≠ 0 — the frame *is* the source pixel grid, so
        /// S0 hands `framePx` to the sampler directly instead of round-tripping through uv (which
        /// can lose an ulp at large sizes and would move green).
        let s0Identity: Bool
        let s0PureCA: Bool
        /// 2026-10-28 (P0-10): the document is *only* turned (full crop, no straighten, no flips, no
        /// CA, 1:1, no window), so S0's map is a permutation of the source's texels and the kernel
        /// may index them in integers. `s0_geometry.metal`'s `p.e.w`.
        let s0PureTurn: Bool
        /// 097 / 103: this frame must run the file's own lens warp (DNG per-plane or Panasonic). It
        /// turns the three fast paths off, because each of them is a sampling shortcut that would
        /// bypass the warp.
        let s0LensWarp: Bool
        /// Where the photograph ended up **inside the canvas**, in canvas pixels, origin top-left
        /// (row 0 = texture row 0). One derivation, from the same `origin`/`frameOrigin`/`frameSize`
        /// S0 is handed — see `plan(_:_:)`. This is the rect a measurement of the frame's picture
        /// has to use; `origin + content` is only the same thing when the window does not reach past
        /// the frame.
        let drawnRect: ImageRect
        /// 192 — where the **canvas** was drawn inside the texture, in canvas pixels: the baseline
        /// (the rotated crop's bounding box at θ ≠ 0, the picture otherwise) run through the same map
        /// that placed the picture, i.e. `drawnRect` grown by the AABB inset `(baseline − frame)/2`.
        /// Equal to `drawnRect` without a window and at every right angle, so nothing that reads it
        /// changes at θ = 0 or 适应.
        let canvasRect: ImageRect
        /// 258 — diagnostics: whether this render was of the whole canvas or of a letterboxed
        /// `content` rect, and the expanded canvas when the document is straightened. Carried on the
        /// result so a photo-switch trace can say "the first frame was 90 %, not the canvas" without
        /// re-deriving the plan.
        let expandedCanvas: ImageSize?
        /// 372 — the **photograph's four corners in this canvas' pixels**, top-left, clockwise from
        /// the picture's own top-left. They are the same four corners `CropGeometry.photoQuad()`
        /// names, pushed through the geometry owner's own forward map and then through the plan's
        /// integer placement — the numbers S0 is handed — so the sample kernel's coverage and the
        /// pixels S0 drew cannot describe two different quadrilaterals. `nil` only on a degenerate
        /// document (nothing was laid out).
        let photoQuad: [CGPoint]?

        /// Seven stages, or nine when masks are active. Driven by the key set, so "does this
        /// document have masks" has exactly one answer on the whole render path.
        var stages: [RenderStage] { keys.pipeline }

        var isFullFrame: Bool { window == nil }

        /// The window as pixels, for the result and for the tests.
        var windowRect: ImageRect {
            window ?? ImageRect(x: 0, y: 0, width: frame.width, height: frame.height)
        }
    }

    /// The document the key chain sees. Identical to `edit` except under `bwStageAlwaysRuns`, where it
    /// is the same document with the 黑白 switch forced **on**, so S3.4 gets a link and therefore a
    /// place in `Plan.stages` — the refutation described on that property.
    private func keyEdit(_ edit: EditModel) -> EditModel {
        guard bwStageAlwaysRuns, !edit.hasBlackAndWhite else { return edit }
        var forced = edit
        forced.color.blackAndWhite = true
        return forced
    }

    private func plan(_ edit: EditModel, _ options: RenderOptions) -> Plan {
        // The aspect lock and the ±45 straighten limit are resolved here, once: S0 receives a plain
        // normalized rect plus cos/sin, exactly the shape it always had.
        // Schema 9 (P0-10): the crop rect is measured in the **turned** frame, so the picture's
        // pixel size is the rect against the turned source. For `quarterTurns == 0`
        // `orientedSource` is the identity and this is the pre-9 line, byte for byte.
        let crop = edit.geometry.renderCrop(source: sourceSize)
        let orientedSource = edit.geometry.orientedSource(sourceSize)
        // 132: a crop may extend past the photograph. `allowsOutsideSource` only changes the answer
        // for such a crop; every in-range document takes the same arithmetic as before.
        // 183: the picture's own pixel size is that rect **after the keystone** — the largest
        // axis-aligned rectangle inside the warped quad, from `CropMath`. At 0/0 the optional is nil
        // and this is `outputSize` itself, so every pre-183 document is byte-identical.
        let scale = max(0.01, options.scale)
        // ── 246: P → R → AABB ────────────────────────────────────────────────────────────────────
        // A keystoned document's canvas is the bounding box of the **warped and turned** picture, so
        // the frame the renderer walks is the canvas itself (no separate inset). The continuous
        // extent is what normalizes the sampling map; the integer `ceil` is the texture size.
        let perspectiveMap = edit.geometry.perspective
        // 330 — **one reader.** `CropGeometry.exportPerspectiveCanvas` is the single owner of the
        // export's pixel grid and of the composed `canvas-normalized → photo-normalized` matrix: it
        // answers 246's `P → R → AABB` for a source-space crop and 330's *window on the document
        // canvas* for a canvas-spaced one (`CropMath.canvasCrop`, the same `sampling` with one
        // normalized affine multiplied on the right — no second map to drift).
        let canvasGeometry = CropGeometry(geometry: edit.geometry, source: sourceSize)
        let perspectiveCanvas: PerspectiveCanvas? = canvasGeometry.exportPerspectiveCanvas
        let cropPixels = CropMath.frameSize(crop, in: orientedSource,
                                            allowsOutsideSource: true,
                                            perspective: nil)
        // The frame: the full cropped picture at this scale. Its pixel grid is what a window indexes,
        // which is why the window is resolved after it and not before.
        let frame = perspectiveCanvas.map { pc in
            ImageSize(width: CropGeometry.canvasPixels(pc.extent.width * scale),
                      height: CropGeometry.canvasPixels(pc.extent.height * scale))
        } ?? ImageSize(width: Int((Double(cropPixels.width) * scale).rounded()),
                       height: Int((Double(cropPixels.height) * scale).rounded()))
        // ── 132 / 176: the canvas is the bounding box of the rotated crop, window or not ──────────
        //
        // With no window this render *is* the output picture, so an angle grows the canvas instead of
        // turning the picture inside a fixed one: `canvasSize` returns `outputSize` itself at θ = 0
        // (same function, same arguments), which is what keeps every un-straightened key and golden
        // byte-identical. At θ ≠ 0 S0's pixel-space rotation runs about the canvas' centre
        // (`f.zw = origin + (window − inset)·k`, see below) and its existing "rotated past the
        // picture is background" branch paints the corners 0/0/0.
        //
        // 176 — a **window** render is that same canvas seen through a smaller hole. The window
        // indexes the *baseline* (the whole output at this scale: the AABB when there is an angle,
        // the picture otherwise), the picture sits inside the baseline at
        // `inset = (baseline − frame)/2`, and S0 is handed the picture's place in the canvas. At
        // θ = 0 the baseline *is* the frame and the inset is 0, so that is the pre-176
        // `origin + window·k`, bit for bit; at θ ≠ 0 the window is cut out of the same pivot the
        // settled `fit` frame and `photonsctl render` use. Before 176 this branch was gated on
        // `window == nil`, so a zoomed crop workspace composed its full-size frame on the
        // photograph's own canvas — the crop's pivot instead of the AABB' — and the two pictures
        // disagreed by up to 59 code values (24.8 % of pixels by more than 2).
        // 301 (方案 A, 帧优先): there is no expanded baseline any more. The canvas **is** the rotated
        // crop frame (`CropMath.canvasSize`), so the picture's frame and the canvas are the same
        // rectangle at every angle. `baseline == frame`, `inset == 0`, and `S0` samples `p.c` over
        // the canvas' whole domain. The old AABB branch is what put a tilted black ring around the
        // photograph; the inset quantities below therefore all reduce to zero without a second
        // rule (they still exist for the kind check and the downstream arithmetic).
        //
        // 307 — **except when the caller asked for the document canvas.** The interaction canvas is
        // the turned *whole photograph*'s AABB, so an expanded baseline comes back for that role and
        // only for it: `baseline = photoExtent × scale`, `inset = (baseline − frame)/2`, and S0's
        // existing "sampled past the photograph is background" branch paints the corners `000000`
        // while the `202020` matte is left to the present pass outside this box. The export role is
        // byte-for-byte the 301 line above; the value is a `CanvasRole`, not a flag pair, so a future
        // caller cannot switch half of it.
        let expandedCanvas: ImageSize?
        switch options.canvasRole {
        case .export:
            expandedCanvas = nil
        case .document:
            // 324 — the box is the AABB of the **photograph's quad** after P → R (`photoQuad()`),
            // read from `CropGeometry` so the renderer, the loupe and the crop clamp cannot describe
            // two different canvases. A keyed keystone makes the quad non-rectangular, and the
            // old `rotatedExtent(source)` was the turned *rectangle* — bigger in one axis, smaller in
            // the other, and the corners it left out were photograph.
            let documentExtent = CropGeometry(geometry: edit.geometry, source: sourceSize).photoQuadExtent
            // `cropPixels` is the frame at 1:1; the box can never be smaller than the frame it holds.
            expandedCanvas = ImageSize(width: max(CropGeometry.canvasPixels(documentExtent.width),
                                                  cropPixels.width),
                                       height: max(CropGeometry.canvasPixels(documentExtent.height),
                                                   cropPixels.height))
        }
        // The whole output at this scale: the AABB when there is an angle, the picture otherwise.
        let scaledBaseline = expandedCanvas.map {
            ImageSize(width: max(1, Int((Double($0.width) * scale).rounded())),
                      height: max(1, Int((Double($0.height) * scale).rounded())))
        } ?? frame
        // 307: a keystoned frame can exceed the plain `rotatedExtent` box; the box always holds it.
        let baseline = ImageSize(width: max(scaledBaseline.width, frame.width),
                                 height: max(scaledBaseline.height, frame.height))
        // Where the picture's own frame starts inside the baseline, in baseline pixels.
        //
        // 301b — for `.export` there is nothing to compute: the canvas **is** the frame
        // (`CropMath.canvasSize`), the baseline *is* the frame at every angle, and `s0_geometry`
        // samples `p.c` from canvas pixel 0. `CropGeometry.canvasInset` answers the same `(0, 0)` by
        // name, so the overlay and the renderer cannot disagree.
        // 307 — for `.document` the frame sits centred in the AABB: `(baseline − frame)/2`, integral,
        // the same one snap the pre-301 `centred` branch took. At θ = 0 the AABB *is* the frame, so
        // the value is 0 there and an upright document's bytes cannot move.
        let inset: SIMD2<Float> = expandedCanvas == nil
            ? SIMD2<Float>(0, 0)
            : SIMD2<Float>(Float((baseline.width - frame.width) / 2),
                           Float((baseline.height - frame.height) / 2))
        let baselineRect = ImageRect(x: 0, y: 0, width: baseline.width, height: baseline.height)

        // A window covering the baseline *is* no window: normalizing here means "1:1 on a picture
        // smaller than the viewport" shares the whole-frame key instead of minting one for a
        // full-frame cut.
        //
        // A window that reaches **outside** the baseline is not clamped into it — it is the loupe's
        // canvas-space camera (`LoupeFraming.windowSize` is the viewport at the zoom, unclipped), and
        // clamping it would silently re-frame the picture: the render would come back smaller than
        // the canvas and the canvas would letterbox it, which is a jump, not a crop. Those pixels are
        // background instead (`backgroundOutside`), and a window wholly inside the baseline keeps the
        // `clamped(in:)` rule it has always had.
        let requestedWindow = options.outputWindow
        let backgroundOutside = requestedWindow.map { w in
            w.x < 0 || w.y < 0
                || w.x + w.width > baseline.width || w.y + w.height > baseline.height
        } ?? false
        let window = requestedWindow
            .map { backgroundOutside ? $0 : $0.clamped(in: baseline) }
            .flatMap { $0 == baselineRect ? nil : $0 }

        // 261 — one assembly for the whole S1 → S3 → S5 chain. `plan` no longer re-derives the
        // letterbox or the content scale: `FrameTransform` owns them, and the renderer reads the
        // same struct the loupe and the hit test do.
        let transform = FrameTransform(
            source: orientedSource,
            crop: crop,
            straightenDegrees: edit.geometry.straightenDegrees,
            quarterTurns: 0,
            flipHorizontal: edit.geometry.flipHorizontal,
            flipVertical: edit.geometry.flipVertical,
            perspective: perspectiveMap,
            cropSpace: edit.geometry.cropSpace,
            contentScale: scale,
            viewport: options.canvas,
            zoom: scale,
            cameraOffset: .zero,
            cameraWindowSize: nil,
            cameraWindow: nil,
            cameraWindowInS5: window,
            allowsUpscale: expandedCanvas == nil && !options.neverUpscalesContent,
            // 307 — the plan's own assembly is of the same canvas it is allocating.
            canvasRole: options.canvasRole)
        let requested = transform.requestedInS5
        let canvas = transform.viewport
        // The renderer's own grid is integer: `FrameTransform` reports the letterbox continuously
        // (that is what the overlay and the hit test need), and `plan` rounds it **once** here —
        // the same `ImageSize.fit` rounding and the same integer `(canvas − content)/2` the
        // pre-261 lines used, so every document's pixels are unchanged.
        let content = ImageSize(width: max(1, Int(transform.contentInS5.width.rounded())),
                                height: max(1, Int(transform.contentInS5.height.rounded())))
        let origin = SIMD2<Float>(Float((canvas.width - content.width) / 2),
                                  Float((canvas.height - content.height) / 2))
        let frameSize: SIMD2<Float>
        let frameOrigin: SIMD2<Float>
        let frameInCanvas: ImageSize
        let drawnRect: ImageRect
        /// 192 — the canvas' own rect in this texture (see `Plan.canvasRect`).
        let canvasRect: ImageRect

        // Content pixels per requested pixel: 1 unless letterboxing rescaled the content rect.
        // Pre-scaling the frame here is what lets the kernels stay one add and one divide per pixel.
        let kx = Float(Double(content.width) / Double(max(requested.width, 1)))
        let ky = Float(Double(content.height) / Double(max(requested.height, 1)))
        frameSize = SIMD2<Float>(Float(frame.width) * kx, Float(frame.height) * ky)
        // Where the window's pixel 0 is, in requested pixels at the content's scale.
        let windowOrigin = SIMD2<Float>(Float(window?.x ?? 0) * kx, Float(window?.y ?? 0) * ky)
        // …and where the picture is: the window's place inside the baseline, less the picture's own
        // inset into it (0 at θ = 0). **Both are content-space numbers.**
        //
        // 232 — the baseline's place in a letterboxed canvas is *already* accounted for by S0:
        // `s0_geometry` computes `local = gid − p.a.zw` (the letterbox origin) and only then adds
        // this. Adding `origin` a second time here (the pre-232 spelling) moved the picture up-left
        // by exactly the letterbox offset on every 适应 frame of a straightened document — the
        // reported 「旋转后画面整体往左上移」. A zoom change makes `canvas == requested`, so
        // `origin == 0` and the frame looked correct again (「改缩放即恢复」).
        frameOrigin = expandedCanvas == nil
            ? windowOrigin
            : windowOrigin - SIMD2<Float>(inset.x * kx, inset.y * ky)
        frameInCanvas = (window == nil && expandedCanvas == nil)
            ? content
            : ImageSize(width: max(1, Int(frameSize.x.rounded())),
                        height: max(1, Int(frameSize.y.rounded())))

        // Where the photograph was **drawn**, in canvas pixels — the one place this is worked out
        // (048).
        //
        // S0 writes content pixel `gid` at frame pixel `gid + 0.5 − origin + frameOrigin`
        // (`s0_geometry.metal`), so the frame (i.e. the photograph) occupies content pixels
        // `[−frameOrigin, frameSize − frameOrigin)` and canvas pixels
        // `origin − frameOrigin + frameSize` — origin top-left, row-major, the same space the
        // texture is read back in and `histogram_sample.metal` indexes. With a window that reaches
        // past the picture (`backgroundOutside`) the picture sits *off-centre* inside `content` and
        // the canvas holds background around it, so `origin + content` is the window, not the
        // picture, and measuring over it counts that background into bin 0.
        //
        // Clipped, not moved (`intersected(in:)`): the part of the picture outside the canvas was
        // not drawn, so it is not part of what a measurement can count.
        //
        // 132: the exception is the whole AABB — there the picture *is* the content rect (the
        // rotated photograph plus its black corners), and the margin is part of what is drawn.
        if window == nil, expandedCanvas != nil {
            drawnRect = ImageRect(x: Int(origin.x.rounded()), y: Int(origin.y.rounded()),
                                  width: content.width, height: content.height)
                .intersected(in: canvas)
        } else {
            let pictureRaw = ImageRect(x: Int((origin.x - frameOrigin.x).rounded()),
                                       y: Int((origin.y - frameOrigin.y).rounded()),
                                       width: Int((Double(frameSize.x)).rounded()),
                                       height: Int((Double(frameSize.y)).rounded()))
            drawnRect = pictureRaw.intersected(in: canvas)
        }
        // 192 — the **canvas'** rect, the same map applied to the baseline (the expanded canvas)
        // instead of to the frame: `cropRect = drawnRect + inset`, because the picture sits `inset`
        // into the baseline and the map is the same one. Without a window the picture *is* the
        // whole content at θ ≠ 0, and at every right angle the inset is 0 — both cases are
        // `drawnRect` itself, so this is a no-op everywhere the pre-192 code was already right.
        //
        // It is clipped to the canvas (a canvas bigger than the viewport is cut by it, which is the
        // honest picture) **and to `content`** (beyond the letterbox there is no texel of ours to
        // read; sampling there would clamp the edge and smear the photograph into a band the
        // presenter would then show as canvas).
        if window == nil {
            canvasRect = drawnRect
        } else {
            let outset = SIMD2<Float>(inset.x * kx, inset.y * ky)
            let raw = ImageRect(x: Int((origin.x - frameOrigin.x - outset.x).rounded()),
                                y: Int((origin.y - frameOrigin.y - outset.y).rounded()),
                                width: Int((Double(baseline.width) * Double(kx)).rounded()),
                                height: Int((Double(baseline.height) * Double(ky)).rounded()))
                .intersected(in: canvas)
            let contentRect = ImageRect(x: Int(origin.x.rounded()), y: Int(origin.y.rounded()),
                                        width: content.width, height: content.height)
            let x0 = max(raw.x, contentRect.x), y0 = max(raw.y, contentRect.y)
            let x1 = min(raw.maxX, contentRect.maxX), y1 = min(raw.maxY, contentRect.maxY)
            canvasRect = ImageRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
        }
        // The bounds assertion the派单 asks for, in the form that can fail loudly: a rect that is not
        // inside the canvas would let a measurement read someone else's pixels.
        assert(drawnRect.x >= 0 && drawnRect.y >= 0
               && drawnRect.maxX <= canvas.width && drawnRect.maxY <= canvas.height,
               "the picture's rect \(drawnRect) left the canvas \(canvas)")
        assert(canvas.width > 0 && canvas.height > 0, "a canvas with no pixels")

        // 372 — the photograph's quad **in this canvas**, for the histogram's coverage test. The four
        // corners of the picture S0 samples go through the transform's own S1 → S3 map, then through
        // **the plan's integer placement** (`frameSize`, `origin`, `frameOrigin` — the same numbers
        // S0 is handed), not through `sourceToView`'s continuous letterbox: the half-pixel rounding of
        // the canvas origin is exactly where a continuous quad would leave a sliver of `000000`
        // inside the photograph's edge (14 samples at 15° on a 1200×800 fixture).
        //
        // At a neutral document this is the canvas rect (the coverage test then disables itself),
        // which is what keeps those bytes.
        let exportGrid = canvasGeometry.canvas(.export)
        let s3Inset = canvasGeometry.canvasInset(options.canvasRole)
        let quadScaleX = Double(frameSize.x) / Double(max(exportGrid.width, 1))
        let quadScaleY = Double(frameSize.y) / Double(max(exportGrid.height, 1))
        let quadShift = SIMD2<Double>(Double(origin.x - frameOrigin.x),
                                      Double(origin.y - frameOrigin.y))
        let photoCorners = [(0.0, 0.0),
                            (Double(orientedSource.width), 0.0),
                            (Double(orientedSource.width), Double(orientedSource.height)),
                            (0.0, Double(orientedSource.height))]
        let photoQuad: [CGPoint]
        if let pc = canvasGeometry.exportPerspectiveCanvas {
            // 246's composed map is the one S0 evaluates with `p.h`: photo-normalised → canvas-
            // normalised of the **export AABB**, whose extent is `pc.extent`. S0's `f.xy` is that
            // extent at `plan.imageScale`, so the canvas pixels are one multiply, not the integer
            // `ImageSize` the document role allocates.
            let size = SIMD2<Double>(pc.extent.width, pc.extent.height)
                * (scale * Double(kx))
            photoQuad = photoCorners.map { corner in
                let p = PerspectiveMap.apply(pc.forward,
                                             x: corner.0 / Double(orientedSource.width),
                                             y: corner.1 / Double(orientedSource.height))
                return CGPoint(x: p.x * size.x + quadShift.x, y: p.y * size.y + quadShift.y)
            }
        } else {
            photoQuad = photoCorners.map { corner in
                let s3 = transform.s1ToS3 * SIMD3<Double>(corner.0, corner.1, 1)
                let frameX = (s3.x - s3Inset.x) * quadScaleX
                let frameY = (s3.y - s3Inset.y) * quadScaleY
                return CGPoint(x: frameX + quadShift.x, y: frameY + quadShift.y)
            }
        }

        // 097: the lens profile is a **file** fact that changes which source pixel each channel
        // reads, so it belongs in S0's geometry link when — and only when — we are the ones warping.
        // The Apple path (one plane) and every pre-097 file append nothing, keeping their keys.
        let lensWarp = input.hasPerPlaneLensWarp
        let keys = RenderKeyChain.keys(RenderKeyChain.links(identity: input.identity,
                                                            sourceSize: sourceSize,
                                                            canvas: canvas,
                                                            content: content,
                                                            edit: keyEdit(edit),
                                                            display: options.display,
                                                            outputWindow: window,
                                                            orientation: orientation,
                                                            lens: lensWarp ? input.lensProfile?.recipeComponent : nil),
                                       identity: input.identity)
        // 029: S0's fast paths. "Nothing to transform" is the pre-029 identity condition; on top of
        // it, CA either keeps the frame the identity copy (α = 0) or needs the three-sample branch
        // with `framePx` taken directly (α ≠ 0). A CA document with a crop, a rotation or a scale
        // falls through to the general path — same `px` as before, only R/B from a scaled radius.
        let untransformed = crop == .full
            && edit.geometry.rotationDegrees == 0
            && edit.geometry.quarterTurns == 0
            && !edit.geometry.flipHorizontal && !edit.geometry.flipVertical
            && edit.geometry.perspective == nil
            && content == sourceSize && canvas == sourceSize
            && window == nil
        let caOn = !edit.optics.isIdentity
        // 2026-10-28 (P0-10): the turn's own fast path — the document is *only* turned, full crop,
        // 1:1, no window, no CA. Then S0's map is a lattice permutation of the source and the kernel
        // indexes it in `int`s (`s0_geometry.metal`, `p.e.w`) instead of round-tripping through
        // `uv × srcSize`, which at 9504 px is worth ~1e-3 of a texel: a resample of an operation that
        // has no arithmetic in it, and four of them would not give the original bytes back.
        let s0PureTurn = edit.geometry.quarterTurns != 0
            && crop == .full
            && edit.geometry.rotationDegrees == 0
            && !edit.geometry.flipHorizontal && !edit.geometry.flipVertical
            && !caOn
            && content == orientedSource && canvas == orientedSource
            && window == nil
        return Plan(canvas: canvas, content: content, origin: origin, crop: crop, frame: frame,
                    // 191: canvas px per **image** px — the picture's own grid is what the document's
                    // spatial numbers are written in, and `kx` is the letterbox squeeze already applied
                    // to `content`. Exactly 1 for a 1:1 whole-picture render (the pre-191 arithmetic).
                    imageScale: scale * Double(kx),
                    window: window, frameSize: frameSize, frameOrigin: frameOrigin,
                    frameInCanvas: frameInCanvas, backgroundOutside: backgroundOutside, keys: keys,
                    s0Identity: untransformed && !caOn && !lensWarp,
                    s0PureCA: untransformed && caOn && !lensWarp,
                    s0PureTurn: s0PureTurn && !lensWarp,
                    s0LensWarp: lensWarp, drawnRect: drawnRect, canvasRect: canvasRect,
                    expandedCanvas: expandedCanvas, photoQuad: photoQuad)
    }

    // MARK: - S1's key (073)

    /// 073 — the key of the linear pass: **everything S1 reads, and nothing else**.
    ///
    /// Two halves, and both are already the chain's own words:
    ///
    ///   · `plan.keys.geometry` — the decode identity (`DecodeInputs.key` + photo id), the source and
    ///     canvas sizes, EXIF orientation, the output window, and crop/straighten/flip/CA. This is S0's
    ///     key, and S1 reads S0's output, so it is S1's input too: a crop or a zoom miss is a different
    ///     buffer, not a cache the linear pass may serve from.
    ///   · `edit.keyMaterial(.sceneLinear)` — the levels (`blk`/`wht` sliders), the exposure gain,
    ///     white balance (a decode input, so the identity moves with it) and highlight recovery.
    ///     566-A §24 removed 071's `blackOffset` from this material (S1 no longer adds it); §26's
    ///     source pass names both the primaries generation and the offset in
    ///     `sourcePassMaterialSuffix`, which `s1Key` appends below.
    ///
    /// **What is deliberately absent** is everything from S1.6 down — mask adjustments, the curve, the
    /// tone map's contrast/highlights/shadows, colour, vignette, display — which is why a blue step
    /// reaches this texture instead of re-deriving the linear domain.
    ///
    /// One honest caveat, and it is a fact about where the arithmetic lives rather than about the
    /// cache: the **exposure**, **whites**, **blacks** and **highlight recovery** sliders are blue in
    /// the inspector (they belong to the render, not to the decode) but their arithmetic is inside S1
    /// (`s1_scene_linear.metal` ①②③). Moving them out of the key would serve a stale frame — that is
    /// exactly what `testRedGroupIsLoadBearing` demonstrates — so they are in it, and a step of one of
    /// those sliders costs one S1 pass. `S1CacheTests` prints the measured cost of both kinds.
    ///
    /// `s1KeyIncludesRedGroup: false` (tests only) deletes the red half — the sliders and the two
    /// absolute levels — from the material (and, since 566-A §24, the black offset's own token),
    /// which is the refutation 073 asks for.
    ///
    /// 081 — the key that lets a frame skip the walk: **everything the pipeline's stages are keyed by,
    /// in one string.**
    ///
    /// `RenderKeyChain.links` is a hash chain — each link is `H(digest(previous) | own material)` — so
    /// the last link being equal already implies every earlier one is. This string is written out
    /// explicitly rather than leaned on for two reasons: the walk's own keys are the link **plus** the
    /// environment suffixes (`tilingSuffix`, `semanticSuffix`) that live outside the chain, and S1's slot
    /// key is a *narrowing* of its link (`s1Key`, 073) which the chain cannot be trusted to imply when
    /// the test hook strips the red group. Concatenating both is a few hundred bytes and removes the
    /// question.
    ///
    /// The composite is the **last stage that owns a generic cache entry** — the stage whose output
    /// feeds S4. Its entry is the texture the pipeline already produced, so the resume costs no texture.
    ///
    /// (Separate from `s1Key` below, which is 073's slot key: this one composes that key *with* the
    /// chain's last link; neither replaces the other.)
    private func compositeKey(_ edit: EditModel, _ plan: Plan, stage: RenderStage,
                              tilingSuffix: String, semanticSuffix: String) -> String {
        plan.keys.key(for: stage)
            + (stage.isMaskStage ? tilingSuffix : "")
            + (stage.index >= RenderStage.maskAtlas.index ? semanticSuffix : "")
            + "|s1:" + s1Key(edit, plan)
    }

    /// Whether a stage keeps an entry in the **generic** cache: not S4 (its texture is handed to the
    /// caller), not S1.5 (a side output in `atlasCache`), not S1 (`s1Entry`) and not S1.6 (`localEntry`),
    /// which all have slots of their own.
    private static func ownsGenericCacheEntry(_ stage: RenderStage) -> Bool {
        stage != .display && stage != .sceneLinear && stage != .maskAtlas && stage != .localApply
    }

    /// 753 — the dead-S0 short-circuit is only valid when the stage right after `.geometry` is
    /// `.sceneLinear`: S0's output has exactly one consumer, and if a future stage were inserted
    /// between them it would read S0's texture rather than S1's slot. Checked against
    /// `RenderStage.order` instead of assumed.
    private static let geometryIsImmediatelyFollowedBySceneLinear: Bool = {
        guard let i = RenderStage.order.firstIndex(of: .geometry),
              i + 1 < RenderStage.order.count else { return false }
        return RenderStage.order[i + 1] == .sceneLinear
    }()

    private func s1Key(_ edit: EditModel, _ plan: Plan) -> String {
        guard !s1KeyIncludesRedGroup else {
            return plan.keys.key(for: .sceneLinear) + gmwMaterialSuffix(edit)
                + sourcePassMaterialSuffix(edit)
        }
        var stripped = edit
        stripped.light.blacks = 0
        stripped.light.whites = 0
        stripped.light.blackOffset = 0
        // The same two-step construction `RenderKeyChain.links` + `keys` use, so the neutral red group
        // is the *only* difference: `H(geometryKey | material)` and then the digest.
        let canonical = KeyBuilder(plan.keys.geometry)
            .add(stripped.keyMaterial(.sceneLinear))
            .canonical
        return KeyBuilder.digest(of: canonical) + gmwMaterialSuffix(edit)
            + sourcePassMaterialSuffix(stripped)
    }

    /// 566-A §12 — S1.5 lives before S0, so **S1's own slot** and every stage key must name the two
    /// amounts and the operator generation. Empty at 0/0 (and for a document that never denoises), so
    /// the pre-566 keys and the 0/0 identity are untouched.
    private func gmwMaterialSuffix(_ edit: EditModel) -> String {
        let e = edit.effects
        guard e.nonBayerLuminanceNR != 0 || e.nonBayerColorNR != 0 else { return "" }
        return "|gmw=v\(PostDenoise.tuningVersion):\(e.nonBayerLuminanceNR):\(e.nonBayerColorNR)"
    }

    /// 566-A §24 — the black offset's own token. Empty at 0, so a document that never touched 黑电平
    /// does not name it (and S1's material no longer names the offset at all). Exposed as a `static`
    /// because `BlackLevelTests` asserts both halves: empty at 0, and adjacent slider ticks differ.
    static func blackOffsetKeyToken(_ edit: EditModel) -> String {
        let value = edit.light.clampedBlackOffset
        guard value != 0 else { return "" }
        return "|boff=" + String(format: "%.5f", value)
    }

    /// 566-A §26 — the source pass is **always** in the key now: it carries the decoded → working
    /// primaries matrix, so a primaries-generation change must invalidate every downstream stage
    /// (and S1.5) even when the black offset is 0. The additive tail is named only when it runs;
    /// the decode path passes `offset: 0` because it shows the decoder's buffer plus the matrix.
    ///
    /// Unlike `blackOffsetKeyToken`, this token is **never empty** — that is the structural change
    /// §26 asks for. `--nr 0 --cnr 0` no longer reproduces the pre-§26 bytes because the matrix
    /// moved (and with it the float16 rounding), which is expected and reported, not pinned.
    static func sourcePassKeyToken(offset: Double) -> String {
        "|src=p\(primariesVersion)"
            + (offset == 0 ? "" : "|boff=" + String(format: "%.5f", offset))
    }

    private func sourcePassMaterialSuffix(_ edit: EditModel) -> String {
        RenderGraph.sourcePassKeyToken(offset: edit.light.clampedBlackOffset)
    }

    // MARK: render

    /// Render the document, or — with `options.source == .decoded` — the **decode** it was developed
    /// from (080: 「显示原图」, see `RenderSource`).
    ///
    /// The two sources are one function on purpose: everything downstream (the pool, the stage cache,
    /// the readback, the histogram plumbing) is the same machinery, and the only difference is which
    /// document reaches the plan and which stages the plan visits. `.decoded` resolves the document to
    /// `disregardingGeometry` — so S0 crops nothing, turns nothing and flips nothing — and visits
    /// `[.geometry, .display]`, i.e. the decode, display-encoded. With
    /// `originalRendersAsParametersCleared` it resolves to `disregardingParameters` instead and runs
    /// the whole pipeline: geometry kept, every tone/colour parameter zeroed (546's compare side).
    ///
    /// Nothing here can write to `edit`: the resolution is a copy.
    public func render(_ edit: EditModel, options: RenderOptions = RenderOptions()) throws -> RenderResult {
        let document: EditModel
        switch (options.source, options.originalRendersAsParametersCleared) {
        case (.decoded, false):
            // 「显示原图」(`\`): the decode, i.e. the document with no geometry at all.
            document = edit.disregardingGeometry
        case (.decoded, true):
            // 546's compare side, and the refutation's spelling: 「参数清零后的渲染」 —
            // geometry kept, every parameter zeroed.
            document = edit.disregardingParameters
        case (.edited, _):
            document = edit
        }
        return try renderResolved(document, options: options)
    }

    private func renderResolved(_ edit: EditModel, options: RenderOptions) throws -> RenderResult {
        // P1b: a graph that retains nothing (`textureRetention: .none`) keeps its idle list only for
        // the duration of one frame — that list is the frame reusing itself (see `oneShotChurn`), not
        // a cache for the next one. Released here, on every exit, including a throw.
        defer { if pool.retainsNothing {
            // 566-A: a one-shot (export) frame must not leave the GMW working set behind. The
            // command buffer holds its own references to anything it still reads, so dropping the
            // graph's dictionary here releases the bytes without invalidating the frame.
            //
            // 584 — a one-shot graph has no next frame, so its source-sized memos are pure
            // footprint too: the §26 source pass and the GMW base/result are never read again.
            sourcePassCache = nil
            gmwCache = nil
            filmTables = FilmTables()
            pool.releaseIdle()
            scratchTextures.removeAll()
        } }
        // 584 — S1.5's ≈20 source-sized work planes are **not** a memo: `gmwCache` already stores the
        // operator's output, so the next frame's amount mix needs none of them, and the next base
        // rebuild allocates them again. Dropped after the frame's command buffer has completed (this
        // defer runs after `waitUntilCompleted`), which is what turns a 60 MP graph from ≈5.5 GB of
        // scratch into 0 between frames. A `stopBefore` probe whose *result is* one of these textures
        // (`wantsPixels == false`) keeps it until the caller is done; `releaseIdleTextures()` is the
        // explicit release for that caller.
        defer {
            if !RenderGraph.retainsDenoiseScratchForTesting {
                if options.stopBefore != nil && !options.wantsPixels {
                    // A probe whose result *is* one of the transient textures hands it to the caller;
                    // everything else S1.5 allocated is dropped now.
                    releaseDenoiseScratch(keepingProbeOutput: true)
                } else {
                    releaseDenoiseScratch()
                }
            }
        }
        // P1b — whether a stage's input may go back to the pool as soon as the next stage has been
        // encoded. Two cases want it, for the same reason: nothing else is holding the texture, so
        // leaving it in the frame's `transient` list until the commit is what makes a frame hold
        // eleven intermediates instead of two.
        //
        //   · `.none` retention — the export's pool, which keeps nothing past the frame;
        //   · a cacheless frame **whose textures are big enough for it to pay** — see
        //     `TexturePool.eagerRecycleFloorBytes`. At 60 Mpx it is worth 41 % of the frame
        //     (p05 151 → 89 ms: without it every stage pays a 483 MB `makeTexture`); at 4.10 Mpx it
        //     is not, because a 32.8 MB allocation is cheaper than the barrier that reusing the
        //     texture forces between two passes (p50 8–13 ms vs 6.2 ms cold, p05 equal).
        // 080 / 546: the decode path (`\`). `true` for `.decoded` unless the compare side asks for
        // the parameters-cleared document, which runs the whole pipeline and keeps its geometry.
        let decodeOnly = options.source == .decoded && !options.originalRendersAsParametersCleared
        let plan = plan(edit, options)
        // 256 — a stopped probe may need a mask atlas of its own 1×1 canvas, but it must not evict
        // the full-frame atlas the presented frame's next edit will reuse. The local stage reads
        // `atlasCache` (the shipped path's one slot), so the probe points it at its own texture for
        // the duration of this render and puts the real entry back on every exit.
        let isProbe = options.stopBefore != nil
        let savedAtlasCache = atlasCache
        defer { if isProbe { atlasCache = savedAtlasCache } }
        // 143b — the gain is computed **once** for the frame, and both the S1 params and the result
        // carry it. The preview renders a document whose pair is the drag's target, so the two paths
        // cannot disagree about the numbers they applied.
        let appliedWhiteBalance: SIMD3<Double>
        if edit.light.whiteBalance.isAsShot {
            appliedWhiteBalance = SIMD3(1, 1, 1)
        } else {
            // 194: the same `from:to:` decision S1 makes one layer down, so the number the frame
            // reports is the number the kernel multiplied by — including the identity a settled frame
            // gets because its buffer already carries the pair.
            let g = whiteBalanceGain(from: bufferWhiteBalance, to: edit.light.whiteBalance)
            appliedWhiteBalance = SIMD3(g.r, g.g, g.b)
        }
        // 117: the airlight probe is per frame. A stale value from an earlier probed render must not
        // look like this frame's estimate, and a frame without the flag reports `nil`.
        dehazeAirlightProbe = nil
        lastDehazeAirlight = nil
        let recyclesEachStage = pool.retainsNothing
            || (!options.useCache && plan.canvas.pixelCount * 8 >= TexturePool.eagerRecycleFloorBytes)
        var trace = RenderTrace()
        trace.s0PureCA = plan.s0PureCA
        // 005e: the semantic mattes are resolved before the table is built, because a semantic
        // component's descriptor carries the slice index of its raster. The resolution is cached
        // (contentHash + kind + modelVersion), so this is free on every frame but the first.
        let semantics = resolveSemantics(edit)
        // The radii normalize to the frame, not to the visible window: a feather is 10 % of the
        // *picture's* short edge, so 1:1 must not soften differently from fit (§4.6).
        //
        // 080: the decode path has no mask stage at all, so it neither builds a table nor releases
        // the cached atlas — a `\` frame must leave every cache exactly as it found it, or leaving
        // 原图 would pay for an atlas rebuild it did not cause (`BeforeAfterUITests`).
        let table = decodeOnly ? nil : try maskTable(for: edit, plan: plan, semantics: semantics)
        if !decodeOnly, table == nil { atlasCache = nil }

        // 005d: the tiling material joins the two mask keys. A local-stage texture computed under a
        // different tile lattice (or with a different declared halo) must never be reused as this
        // frame's output — `TileDependency` is a promise about *pixels*, and a promise belongs in the
        // key, not only in a comment. Off (the 005c path) leaves both keys byte-identical.
        let tilingSuffix = maskTilingSuffix(options: options, table: table)
        // 005e: what the OS answered is environment, not document — so it cannot enter the document's
        // key material. It enters the *stage* key instead, exactly like the tiling suffix: two frames
        // whose mattes differ must never share a cached atlas.
        //
        // 175 deleted 120b's `|depth=…` suffix that used to sit here: it existed only so a depth mask
        // could not reuse an atlas built under a different depth map, and there is no depth mask any
        // more, so every key is the pre-120b key again.
        let semanticSuffix = semantics.keyMaterial.isEmpty
            ? "" : "|" + KeyBuilder.digest(of: semantics.keyMaterial)
        var report: MaskStageReport? = table == nil ? nil : MaskStageReport()
        report?.semanticEvents = semantics.events

        guard let cb = queue.makeCommandBuffer() else { throw RenderError.commandBufferFailed }

        var current = sourceTexture
        var transient: [MTLTexture] = []
        /// P1b — the one-shot recycle chute. When the pool retains nothing (an export), a stage's
        /// input goes back to the pool **the moment the next stage has been encoded**, instead of at
        /// the end of the frame: a 60 Mpx export then holds two 483 MB frame textures rather than
        /// eleven (5.3 GB). Reuse inside one command buffer is already what the cache-eviction path
        /// does on this canvas — Metal's tracked hazards order the write after the read — so this
        /// changes which texture object holds a stage's result, never the arithmetic that produced it.
        var currentIsTransient = false
        var finish: MTLTexture?
        /// Set when `collectHistogram` asks: the texture S4 read, i.e. the scene-linear picture.
        var histogramSource: MTLTexture?

        // 080: the decode path visits S0 and S4 and nothing between them. `plan.stages` is the
        // document's pipeline (seven, or nine-plus with masks); the decode is the two passes that
        // stand either side of every tone, colour and effect stage.
        let stages: [RenderStage] = decodeOnly ? [.geometry, .display] : plan.stages

        // 081 — the frame that changed nothing asks the cache **one** question instead of eleven.
        //
        // The composite is the last stage with a generic entry (`s3-vignette` on a full document,
        // `s3-color` without a vignette, `s0` on the decode path). If its `resumeKey` still matches, then
        // every stage above it would have been a hit anyway — the chain is a hash chain and the resume
        // key spells out the link, the environment suffixes and S1's own slot key (see `compositeKey`) —
        // so the walk starts at S4 and the frame costs one pass instead of the 8 this canvas used to pay.
        //
        // Both halves are gated on `useCache`, so a cache-off frame runs exactly the code it ran before
        // 081: not a comparison, not a concatenation. That is what keeps the cold number a number this
        // change cannot move.
        //
        // 256 — a `stopBefore` render is a 1×1 probe: it may **read** the document-level statistic
        // caches (contrast maps, dehaze statistics) but must never read or write the frame's stage
        // cache, whose entries belong to the canvas on screen.
        let usesStageCache = options.useCache && options.stopBefore == nil
        // 566-A §12 — **S1.5 runs once on the decoded buffer, and its key suffix reaches every stage.**
        //
        // σ and the flatness quantiles are estimated from the source picture, so a fit frame, a 1:1
        // window and an export are three projections of one denoised buffer; two windows cannot
        // disagree because neither computes its own statistics. The result is independent of canvas
        // and scale, which is why the token has no `win=` or canvas term. It is still part of every
        // stage key: a frame with different denoise bytes must never be served a cached S0/S1/S3.
        let gmwActive = !decodeOnly && (edit.effects.nonBayerLuminanceNR != 0
                                        || edit.effects.nonBayerColorNR != 0)
        let gmwLuma = edit.effects.nonBayerLuminanceNR
        let gmwChroma = edit.effects.nonBayerColorNR
        /// 566-A §12 — the S1.5 memo is now source-sized and independent of the frame canvas, so its
        /// token is the same for a fit frame, a 1:1 window and an export. It still carries the two
        /// amounts and the operator generation: two frames with different denoise bytes must never
        /// share a downstream stage-cache entry. Empty at 0/0 (and on the decode path), so the goldens
        /// and the `--nr 0 --cnr 0` identity keep their keys.
        let gmwKeySuffix: String = gmwActive ? gmwMaterialSuffix(edit) : ""
        // 566-A §26 — the source pass (decoded → working primaries, then the black offset) runs on
        // the decoded buffer, before S1.5 and S0. Its key names the primaries generation and the
        // offset, and it reaches every stage exactly like the denoise token: a frame whose source
        // bytes moved must never be served a cached S0/S1/S3. The decode path (「显示原图」) applies
        // the matrix but not the document's offset — that view is the decoder's own buffer — so its
        // suffix carries `src=p…` and no `boff`.
        let blackOffset = edit.light.clampedBlackOffset
        let sourcePassOffset = decodeOnly ? 0 : blackOffset
        let sourcePassKeySuffix = RenderGraph.sourcePassKeyToken(offset: sourcePassOffset)
        // 756 — one spelling of the walk's stage key, shared by the pre-scan and the walk itself.
        let stageKey: (RenderStage) -> String = { stage in
            plan.keys.key(for: stage)
                + (stage.isMaskStage ? tilingSuffix : "")
                + (stage.index >= RenderStage.maskAtlas.index ? semanticSuffix : "")
                // 566-A §12: every stage reads S1.5's source-sized output, so the two amounts and
                // the operator generation are part of **every** key, not only the curve's.
                + gmwKeySuffix
                // 566-A §26: the source pass (primaries matrix + black offset) moved the source
                // before S0, so its token is part of every stage's key for the same reason.
                + sourcePassKeySuffix
        }
        let compositeStage = usesStageCache
            ? stages.last { RenderGraph.ownsGenericCacheEntry($0) } : nil
        let compositeKey = compositeStage.map {
            compositeKey(edit, plan, stage: $0, tilingSuffix: tilingSuffix, semanticSuffix: semanticSuffix)
                + gmwKeySuffix + sourcePassKeySuffix
        }
        var firstStage = 0
        if usesStageCache, let compositeStage, let compositeKey,
           let entry = cache[compositeStage], entry.resumeKey == compositeKey,
           entry.texture.width == plan.canvas.width, entry.texture.height == plan.canvas.height,
           // `showMask` draws from the atlas S1.5 built; a resume would start after it.
           edit.showMaskID == nil || atlasCache != nil {
            let compositeIndex = stages.firstIndex(of: compositeStage) ?? (stages.count - 1)
            for stage in stages[...compositeIndex] { trace.record(stage, executed: false) }
            touchCache(compositeStage)
            current = entry.texture
            firstStage = compositeIndex + 1
            compositeResumes += 1
            // The all-hit walk leaves exactly this behind for the mask report: the local stage did not
            // run, so there are no tiles — the same `TilePlan` the S1.6 hit branch records.
            if report != nil {
                report?.localPlan = TilePlan(tiles: [], pixelCount: 0,
                                             canvasPixelCount: plan.canvas.pixelCount,
                                             dependency: .pointwise, tiled: false)
            }
        }
        // 756 — the composite missed (a late-stage edit), but the key chain is a hash chain: the
        // deepest stage whose own cache entry still matches has an output that already embodies
        // every upstream stage. Scan from the end for that boundary and resume after it instead of
        // walking the hit prefix — the squeezed 60 Mpx cache keeps only the last few generic entries,
        // so the stages above the surviving one used to be re-run (or re-consulted) one by one.
        // Only stages whose output texture can become `current` are boundaries; `.maskAtlas` is a
        // side output and is crossed, not resumed. A cache-off or probe frame never enters here.
        if usesStageCache, firstStage == 0 {
            var boundaryIndex: Int?
            var boundaryStage: RenderStage?
            var boundaryTexture: MTLTexture?
            for index in stages.indices.reversed() {
                let stage = stages[index]
                if stage == .display || stage == .maskAtlas { continue }
                if stage == .sceneLinear {
                    let s1Key = self.s1Key(edit, plan)
                    if let e = s1Entry, e.key == s1Key,
                       e.texture.width == plan.canvas.width,
                       e.texture.height == plan.canvas.height {
                        boundaryIndex = index
                        boundaryStage = stage
                        boundaryTexture = e.texture
                        break
                    }
                } else if stage == .localApply {
                    if table != nil, let e = localEntry, e.key == stageKey(.localApply),
                       e.texture.width == plan.canvas.width,
                       e.texture.height == plan.canvas.height {
                        boundaryIndex = index
                        boundaryStage = stage
                        boundaryTexture = e.texture
                        break
                    }
                } else if stage == .heal {
                    if let hit = cache[.heal], hit.key == stageKey(.heal),
                       hit.texture.width == sourceSize.width,
                       hit.texture.height == sourceSize.height {
                        boundaryIndex = index
                        boundaryStage = stage
                        boundaryTexture = hit.texture
                        break
                    }
                } else if let hit = cache[stage], hit.key == stageKey(stage),
                          hit.texture.width == plan.canvas.width,
                          hit.texture.height == plan.canvas.height {
                    boundaryIndex = index
                    boundaryStage = stage
                    boundaryTexture = hit.texture
                    break
                }
            }
            if let index = boundaryIndex, let stage = boundaryStage,
               let texture = boundaryTexture {
                // A later mask stage still reads the atlas, and `showMask` draws from it after the
                // walk; a boundary that skips them can only resume while the atlas slot is valid.
                let atlasNeeded = stages[index...].dropFirst().contains {
                    $0 == .maskAtlas || $0 == .localApply
                } || edit.showMaskID != nil
                if !atlasNeeded || atlasCache != nil {
                    for prior in stages[...index] { trace.record(prior, executed: false) }
                    if stage != .sceneLinear, stage != .localApply {
                        touchCache(stage)
                    }
                    current = texture
                    currentIsTransient = false
                    firstStage = index + 1
                    // The local stage did not run when it sits at or above the boundary: leave the
                    // same empty `TilePlan` its hit branch records (the composite resume does too).
                    if report != nil, stages[...index].contains(.localApply) {
                        report?.localPlan = TilePlan(tiles: [], pixelCount: 0,
                                                     canvasPixelCount: plan.canvas.pixelCount,
                                                     dependency: .pointwise, tiled: false)
                    }
                }
            }
        }
        // 566-A §26 — the source pass is **not optional**: it carries 075's exit matrix (decoded
        // linear sRGB → working Rec.2020) and then the black offset. It runs before S1.5 and before
        // 修复, so the denoiser, S0 and S1 all see working-primaries, lifted values. At offset 0
        // only the additive tail is skipped; the pass still runs, so the 0/0 byte identity of the
        // pre-§26 pipeline is intentionally gone (the matrix changed buffer and rounding).
        //
        // 584 — when S1.5's memo already holds **this exact amount pair**, the source pass is not on
        // the path at all: `result` is what S0 consumes. That is what lets the 965 MB source pass be
        // dropped after the base is built without paying it again on every pan frame; only a new
        // `(nr, cnr)` (whose mix needs the source) or a new base recomputes it.
        if firstStage == 0 {
            if gmwActive {
                current = try denoisedSourceResolved(
                    cb: cb, from: current, identity: input.identity,
                    sourceOffset: sourcePassOffset, blackOffset: blackOffset,
                    luma: gmwLuma, chroma: gmwChroma,
                    transientOnly: options.stopBefore != nil)
            } else {
                current = try sourcePass(cb: cb, from: current,
                                         identity: input.identity, offset: sourcePassOffset,
                                         transientOnly: options.stopBefore != nil)
            }
        }
        for stageIndex in stages.indices.dropFirst(firstStage) {
            let stage = stages[stageIndex]
            // 256 — the point-colour dropper asks for the bytes S3.6b reads. The cutoff is a
            // *position*: a document without a `.pointColour` stage still stops where it would have
            // been, so the probe never accidentally runs S4.
            if let cutoff = options.stopBefore, stage.index >= cutoff.index {
                finish = current
                break
            }
            // 753 — S1's dedicated slot hitting means S0's output is dead: the S1 hit branch below
            // reads `s1Entry`, not `current`, and no other stage consumes S0's texture. When the
            // generic cache is squeezed (a 60 Mpx export keeps only the last few canvas-sized
            // entries) S0 used to run its full pass just to be discarded. Skip it only when the
            // very next rendered stage is `.sceneLinear` — the decode-only `[.geometry, .display]`
            // path has no S1 hit branch to pick the slot up. The condition is the same one S1's
            // own hit branch uses, and the skipped stage is recorded with `executed: false`.
            if stage == .geometry {
                let nextIsSceneLinear = stageIndex + 1 < stages.count
                    && stages[stageIndex + 1] == .sceneLinear
                if RenderGraph.geometryIsImmediatelyFollowedBySceneLinear, nextIsSceneLinear {
                    let s1Key = self.s1Key(edit, plan)
                    if usesStageCache, let e = s1Entry, e.key == s1Key,
                       e.texture.width == plan.canvas.width, e.texture.height == plan.canvas.height {
                        trace.record(stage, executed: false)
                        continue
                    }
                }
            }
            // The environment suffix has to reach **every** stage the atlas feeds, not just the two
            // mask stages: the document's key chain cannot know that a matte appeared (it is not in
            // the document), so a downstream cache hit would otherwise hand back a frame computed
            // from a different selection.
            let key = stageKey(stage)

            // 249 — 修复 runs **first**, on the decoded source grid, and S0 below consumes its
            // output. The stage's texture is `sourceSize`, not `plan.canvas`; the generic stage cache
            // can hold it (its budget uses the texture's own dimensions), but the hit must check the
            // size because every other stage in that dictionary is canvas-sized.
            if stage == .heal {
                if usesStageCache, let hit = cache[.heal], hit.key == key,
                   hit.texture.width == sourceSize.width,
                   hit.texture.height == sourceSize.height {
                    trace.record(stage, executed: false)
                    touchCache(.heal)
                    current = hit.texture
                    currentIsTransient = false
                    continue
                }
                // 588 — heal's output keeps the input's pixel format. The bbox path seeds it with a
                // blit, which is only legal between matching formats; and preserving the format also
                // keeps every pixel outside a spot bit-identical to the no-heal frame instead of
                // rounding it through half precision.
                let out = try pool.obtain(sourceSize, format: current.pixelFormat)
                let consumed = current
                let consumedIsTransient = currentIsTransient
                try encodeHeal(cb: cb, into: out, from: current, edit: edit, options: options)
                trace.record(stage, executed: true)
                if recyclesEachStage, consumedIsTransient { pool.recycle(consumed) }
                if usesStageCache {
                    insertCache(.heal, key: key, texture: out)
                    currentIsTransient = false
                } else {
                    if !recyclesEachStage { transient.append(out) }
                    currentIsTransient = true
                }
                current = out
                continue
            }

            // 073 — S1 has a slot of its own (see `S1Entry`), so the linear pass is decided here
            // rather than by the generic stage cache below. The key is `s1Key`, i.e. decode identity ×
            // geometry × **everything S1 reads** — a blue slider moves nothing in it, so those frames
            // reach S1's texture and skip the pass; a red one moves `boff`/`blL`/`whL` and misses.
            if stage == .sceneLinear {
                let s1Key = self.s1Key(edit, plan)
                if usesStageCache, let e = s1Entry, e.key == s1Key,
                   e.texture.width == plan.canvas.width, e.texture.height == plan.canvas.height {
                    trace.record(stage, executed: false)
                    current = e.texture
                    currentIsTransient = false
                    continue
                }
                let out = try pool.obtain(plan.canvas)
                let consumed = current
                let consumedIsTransient = currentIsTransient
                try encode(stage, cb: cb, into: out, from: current, edit: edit, plan: plan,
                           options: options, table: table, report: &report)
                trace.record(stage, executed: true)
                // P1b: S1's input is consumed — a one-shot graph gives it back before the next
                // `obtain`, so the export's frame textures do not accumulate.
                if recyclesEachStage, consumedIsTransient { pool.recycle(consumed) }
                if usesStageCache {
                    // The old texture goes back **after** the new one is in hand, so a failed
                    // allocation cannot leave the slot pointing at a recycled texture.
                    if let old = s1Entry, old.texture !== out { pool.recycle(old.texture) }
                    s1Entry = S1Entry(key: s1Key, texture: out)
                    currentIsTransient = false
                } else {
                    if !recyclesEachStage { transient.append(out) }
                    currentIsTransient = true
                }
                current = out
                continue
            }

            // S1.6 keeps its own slot (like the atlas) because it can be updated **in place**: the
            // same texture, a smaller dispatch. A plain stage-cache entry cannot express that.
            if stage == .localApply {
                guard let table, let atlas = atlasCache else {
                    throw RenderError.executeFailed("local stage without an atlas")
                }
                // 566-A §26 — the atlas and S1.6 read the stage above them (`current`), and the source
                // pass (primaries matrix + black offset) / denoise now move that buffer without moving
                // the **chain's own links** (S1's material no longer carries `boff`). Their private
                // slots must name both source tokens too, or a red step would serve the previous
                // frame's local output. The generic `key` above already does; these two strings are
                // built separately for the in-place update.
                let atlasKey = stageKey(.maskAtlas)
                let localKey = stageKey(.localApply)
                let applyKeys = Dictionary(uniqueKeysWithValues: edit.activeMasks.map { ($0.id, $0.applyKey) })

                // (a) nothing moved: the whole stage is a hit.
                if usesStageCache, let e = localEntry, e.key == localKey,
                   e.texture.width == plan.canvas.width, e.texture.height == plan.canvas.height {
                    trace.record(stage, executed: false)
                    if report != nil {
                        report?.localPlan = TilePlan(tiles: [], pixelCount: 0,
                                                     canvasPixelCount: plan.canvas.pixelCount,
                                                     dependency: .pointwise, tiled: false)
                    }
                    current = e.texture
                    currentIsTransient = false
                    continue
                }

                // (b) only some `applyKey`s moved and the selection did not: rewrite just those
                // masks' bounds inside the cached texture. This is the case a slider drag produces
                // hundreds of times per second, and the only one where tiling is a win.
                if usesStageCache, options.maskTiling != .off, let e = localEntry,
                   e.atlasKey == atlasKey,
                   e.texture.width == plan.canvas.width, e.texture.height == plan.canvas.height,
                   let incremental = incrementalTilePlan(previous: e, applyKeys: applyKeys,
                                                         edit: edit, plan: plan, options: options) {
                    try encodeLocal(cb: cb, into: e.texture, from: current, atlas: atlas.texture,
                                    table: table, tilePlan: incremental.plan, blitSource: false)
                    trace.record(stage, executed: true)
                    if report != nil { report?.localPlan = incremental.plan }
                    localEntry = LocalEntry(atlasKey: atlasKey, applyKeys: applyKeys, key: localKey,
                                            texture: e.texture, bounds: incremental.bounds)
                    current = e.texture
                    currentIsTransient = false
                    continue
                }

                // (c) cold: a full pass, or a tiled pass over a fresh texture with the source copied
                // in first (the `.load` that makes the untouched pixels right).
                let out = try pool.obtain(plan.canvas)
                let consumed = current
                let consumedIsTransient = currentIsTransient
                let tilePlan = localTilePlan(edit: edit, plan: plan, options: options)
                try encodeLocal(cb: cb, into: out, from: current, atlas: atlas.texture,
                                table: table, tilePlan: tilePlan, blitSource: tilePlan.tiled)
                trace.record(stage, executed: true)
                if report != nil { report?.localPlan = tilePlan }
                if recyclesEachStage, consumedIsTransient { pool.recycle(consumed) }
                if usesStageCache {
                    if let old = localEntry, old.texture !== out { pool.recycle(old.texture) }
                    localEntry = LocalEntry(atlasKey: atlasKey, applyKeys: applyKeys, key: localKey,
                                            texture: out, bounds: localBounds(edit: edit, plan: plan))
                    currentIsTransient = false
                } else {
                    if !recyclesEachStage { transient.append(out) }
                    currentIsTransient = true
                }
                current = out
                continue
            }
            // S1.5 writes a side texture (`texture2d_array`, one slice per mask) rather than the
            // pipeline image: it is the predicate every later consumer reads, so it is cached on its
            // own and `current` keeps pointing at S1's output.
            if stage == .maskAtlas {
                if usesStageCache, let hit = atlasCache, hit.key == key {
                    trace.record(stage, executed: false)
                    continue
                }
                guard let table else {
                    throw RenderError.executeFailed("mask stage present without a mask table")
                }
                let atlas = try atlasTexture(for: table, size: plan.canvas,
                                             cache: options.stopBefore == nil)
                let stageReport = try encodeAtlas(cb: cb, into: atlas, from: current, table: table,
                                                  plan: plan, edit: edit, semantics: semantics)
                if report != nil {
                    report?.atlasPasses = stageReport.atlasPasses
                    report?.featherMaskCount = stageReport.featherMaskCount
                    report?.refineMaskCount = stageReport.refineMaskCount
                    report?.atlasDependency = stageReport.atlasDependency
                    report?.bounds = stageReport.bounds
                    report?.atlasRasterPixels = stageReport.atlasRasterPixels
                    report?.atlasCanvasPixels = stageReport.atlasCanvasPixels
                }
                trace.record(stage, executed: true)
                // The probe assigns its own 1×1 atlas so S1.6 can read it; `renderResolved`'s
                // deferred restore puts the frame's entry back on the way out.
                atlasCache = AtlasEntry(key: key, texture: atlas, ids: table.ids)
                continue
            }

            // S4 is never cached: its output is handed to the caller (or read back), so it must not
            // be a texture the pool or the cache could later reuse.
            if stage != .display, usesStageCache, let hit = cache[stage], hit.key == key {
                trace.record(stage, executed: false)
                touchCache(stage)
                current = hit.texture
                currentIsTransient = false
                continue
            }

            // 566-A — S1.5 itself now runs on the decoded source buffer before the walk (see
            // `denoisedSource`), not in this linear slot. The stage walk is unchanged from here on.

            // 365 — the hidden **linear-domain denoise prototype**, at its specified place: after
            // S1.6 and before S1.7 (the curve). It is intentionally not a `RenderStage`: the
            // ticket's file whitelist does not include `Stage.swift`, and at amount 0 it does not
            // exist at all — no enum case, no link, no pass, no key. Its material rides on the curve
            // link (`EditModel.material(.curve)` adds `;lindn=` only when active), so a cached curve
            // frame is only served for the same denoise amount, and the pass runs exactly when the
            // curve will miss. `decodeOnly` never visits the curve, so the 原图 path is untouched.
            if stage == .curve, edit.hasLinearDenoise {
                let out = try pool.obtain(plan.canvas)
                let consumed = current
                let consumedIsTransient = currentIsTransient
                try encodeLinearDenoise(cb: cb, into: out, from: current, edit: edit, plan: plan)
                if recyclesEachStage, consumedIsTransient { pool.recycle(consumed) }
                if !recyclesEachStage { transient.append(out) }
                current = out
                currentIsTransient = true
            }

            // The histogram reads what S4 is about to read: scene-linear RGB after S2/S3, before the
            // primaries matrix, the transfer function and the headroom clamp. Captured here rather
            // than looked up afterwards because S4's output is the only texture a caller ever sees.
            if stage == .display, options.stopBefore == nil,
               options.collectHistogram || options.histogramSampleLongEdge > 0 {
                histogramSource = current
            }

            let out = try pool.obtain(plan.canvas)
            let consumed = current
            let consumedIsTransient = currentIsTransient
            try encode(stage, cb: cb, into: out, from: current, edit: edit, plan: plan,
                       options: options, table: table, report: &report)
            trace.record(stage, executed: true)
            // `histogramSource` is read **after** the commit, so the texture S4 read cannot go back to
            // the pool yet: the mask overlay below is the same canvas and an `obtain` would hand this
            // very texture back to be overwritten (which would measure the overlay, not the picture).
            let readAfterCommit = histogramSource.map { $0 === consumed } ?? false
            if recyclesEachStage, consumedIsTransient, !readAfterCommit { pool.recycle(consumed) }

            if usesStageCache && stage != .display {
                insertCache(stage, key: key, texture: out,
                            resumeKey: stage == compositeStage ? compositeKey : nil)
                currentIsTransient = false
            } else if stage != .display {
                if !recyclesEachStage { transient.append(out) }
                currentIsTransient = true
            } else {
                currentIsTransient = false
            }
            current = out
            if stage == .display { finish = out }
        }

        // 005e — `showMask`, the atlas's second exit (§3.1). One pointwise pass on the display-encoded
        // frame, reading the slice S1.6 consumed. When no id is set — or the id names no enabled mask
        // — nothing is encoded and `finish` is the frame the document produced, byte for byte.
        var showsMask = false
        var pendingOverlay: ShowMaskEntry?
        /// Textures this frame has finished reading but that must not come back to the pool until the
        /// command buffer that reads them has run.
        ///
        /// `shown` is the overlay pass's input, and it is still an input when its encoder ends — encoding
        /// is not executing. Pooling it at that line was safe only while nothing else asked for a canvas
        /// between there and the commit, and the histogram grid is exactly that ask whenever the picture
        /// is small enough for the grid to be the canvas (`frameSampleSize` returns the picture's own
        /// size below 256 on the long edge). The grid is then handed `shown` back and a later encoder in
        /// the same command buffer writes the sampled pre-S4 picture into it: the overlay pass reads it
        /// first (encoders run in order, so the wash survives), but on a reuse hit `shown` *is* the frame
        /// being presented, and the readback then reads the grid instead of the frame. Deferring the
        /// recycle is what makes the frame's own recycles independent of the encoders' order.
        var finishedReading: [MTLTexture] = []
        if options.stopBefore == nil, !decodeOnly,
           let wanted = edit.showMaskID, let atlas = atlasCache, let shown = finish,
           let slice = atlas.ids.firstIndex(of: wanted) {
            // P1e — the key this pass's output is a function of. `compositeKey` is the resume key of the
            // last stage above S4 (081): when it matches, every stage upstream of S4 would have been a
            // hit, so the frame S4 read is the same bytes the slot was painted over. The display key
            // adds the panel options S4 encodes with, the atlas key adds the selection and the tiling
            // the slice came from, and the id/slice name which slice was painted.
            let atlasKey = plan.keys.key(for: .maskAtlas) + tilingSuffix + semanticSuffix
            // The window and the drawn rect are in the key as well even though the display key should
            // already name them: a false miss costs one pass, a false hit shows yesterday's frame, so
            // the gate errs on the side of painting.
            let window = plan.windowRect
            let drawn = plan.drawnRect
            let overlayKey = [compositeKey ?? "", plan.keys.key(for: .display), atlasKey,
                              wanted, "\(slice)", "\(plan.canvas.width)x\(plan.canvas.height)",
                              "\(window.x),\(window.y),\(window.width),\(window.height)",
                              "\(drawn.x),\(drawn.y),\(drawn.width),\(drawn.height)"]
                .joined(separator: "|")
            if let entry = showMaskEntry, entry.key == overlayKey {
                // Nothing the pass reads moved: the pixels it would write are the ones already in hand.
                // The display frame this frame just produced is not needed — give it straight back so
                // the pool is left exactly as a cached frame leaves it.
                finishedReading.append(shown)
                finish = entry.texture
                if report != nil {
                    report?.showMaskID = wanted
                    report?.showMaskSlice = slice
                    report?.showMaskReused = true
                }
            } else {
                let overlay = try pool.obtain(plan.canvas)
                let p = try kernels.pipeline(file: "s4_show_mask", function: "s4_show_mask")
                guard let enc = cb.makeComputeCommandEncoder() else {
                    pool.recycle(overlay)
                    throw RenderError.commandBufferFailed
                }
                enc.setComputePipelineState(p)
                enc.setTexture(shown, index: 0)
                enc.setTexture(atlas.texture, index: 1)
                enc.setTexture(overlay, index: 2)
                var params = ShowMaskParams(a: SIMD4(Int32(slice), 0, 0, 0),
                                            b: SIMD4(MaskOverlay.strength,
                                                     MaskOverlay.red.x,
                                                     MaskOverlay.red.y,
                                                     MaskOverlay.red.z))
                enc.setBytes(&params, length: MemoryLayout<ShowMaskParams>.stride, index: 0)
                dispatch(enc, p, plan.canvas)
                enc.endEncoding()
                // The display texture is never a cache entry (`render` skips the cache for `.display`),
                // so recycling it here is what keeps the pool honest — but only once the pass above has
                // actually run it (see `finishedReading`).
                finishedReading.append(shown)
                finish = overlay
                // Not committed to the slot yet: the pass is only a pass once the command buffer
                // succeeded, and a slot pointing at a texture from a frame that threw would hand the
                // next frame an uninitialised canvas.
                pendingOverlay = ShowMaskEntry(key: overlayKey, texture: overlay)
                if report != nil {
                    report?.showMaskID = wanted
                    report?.showMaskSlice = slice
                    report?.showMaskReused = false
                }
            }
            showsMask = true
        } else if !decodeOnly, edit.showMaskID == nil {
            // Hiding the overlay releases the slot: a canvas-sized texture (32.8 MB at 4.10 Mpx) held
            // for a pass that is not being shown is memory the next frame's stages want.
            if let old = showMaskEntry {
                pool.disown(old.texture)
                pool.recycle(old.texture)
            }
            showMaskEntry = nil
        }

        // MARK: the histogram's sample (005, 2026-10-26: the picture, before the display transform)
        //
        // The measurement reads the texture S3 wrote -- `current` on the way into S4 -- and never the
        // frame S4 produced. That one choice is what makes the plot screen-independent: S4 applies the
        // primaries matrix, the transfer function and the headroom clamp in a single pass, and all
        // three are properties of a *panel*. Measuring its input means an SDR screen can still see that
        // a picture has three stops of highlight above white, and that two panels with different
        // headroom get the same bins.
        //
        // Nothing here runs when `collectHistogram` is false: no readback, no texture, so the frame is
        // byte-for-byte and cycle-for-cycle the pre-005f frame. When it does run it costs one readback
        // of the frame's own pre-S4 texture; the *size* of that texture is the caller's business, and
        // `measureHistogram` makes it a thumbnail.
        //
        // The region is the picture inside the canvas, never the canvas: a canvas whose aspect differs
        // from the picture's has matte bars, and a histogram of the matte is a histogram of the output
        // *surface* -- bin 0 collects every black bar, so 削底 reads 30 % on a photo with no blacks at
        // all. `plan.origin + plan.content` is the whole canvas exactly when there is no letterboxing.

        // 070 — the measured grid, encoded **here** rather than read back afterwards.
        //
        // The pre-S4 texture is a transient: the commit below is the last moment anything can be
        // sampled from it, and a frame is far too big to read back whole (33 MB of half float at
        // 4.10 Mpx, per frame, inside a slider drag). So the stride read happens on the GPU in this
        // frame's own command buffer, into a ≤ 256-long-edge grid, and the CPU counts that: one extra
        // dispatch of 36 k threads and 0.29 MB of readback, which is what the card can afford on every
        // frame that changes the picture.
        var sampleGrid: (texture: MTLTexture, size: ImageSize)?
        var histogramCost = HistogramCost.zero
        // 372 — the photograph's coverage, computed once for this frame: the same quad both the
        // sampling dispatch below and the CPU's sentinel subtraction use.
        let histogramCoverage = HistogramCoverage(quad: plan.photoQuad, canvas: plan.canvas)
        let gridEncodeStart = DispatchTime.now().uptimeNanoseconds
        if options.histogramSampleLongEdge > 0,
           let source = histogramSource, !plan.drawnRect.isEmpty {
            let picture = plan.drawnRect
            let grid = Histogram.frameSampleSize(for: picture,
                                                 longEdge: options.histogramSampleLongEdge)
            let texture = try pool.obtain(grid)
            let pipeline = try kernels.pipeline(file: "histogram_sample",
                                                function: "histogram_sample_linear")
            guard let enc = cb.makeComputeCommandEncoder() else {
                pool.recycle(texture)
                throw RenderError.commandBufferFailed
            }
            enc.setComputePipelineState(pipeline)
            enc.setTexture(source, index: 0)
            enc.setTexture(texture, index: 1)
            // The same arithmetic `measureFrameHistogram` uses for its grid, so the two sample the
            // same texel of the same rect: `(i + 0.5) · step`, origin added once.
            let origin = SIMD4<Float>(Float(picture.x), Float(picture.y),
                                      Float(picture.width), Float(picture.height))
            let step = SIMD4<Float>(Float(Double(picture.width) / Double(grid.width)),
                                    Float(Double(picture.height) / Double(grid.height)),
                                    Float(grid.width), Float(grid.height))
            var params = histogramCoverage?.params(origin: origin, step: step)
                ?? uncoveredSampleParams(origin: origin, step: step)
            enc.setBytes(&params, length: MemoryLayout<HistSampleParams>.stride, index: 0)
            dispatch(enc, pipeline, grid)
            enc.endEncoding()
            sampleGrid = (texture, grid)
            histogramCost.encodeNanoseconds = Int(DispatchTime.now().uptimeNanoseconds - gridEncodeStart)
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        cb.commit()
        cb.waitUntilCompleted()
        let wall = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        if let err = cb.error {
            throw RenderError.executeFailed(err.localizedDescription)
        }
        if let probe = dehazeAirlightProbe {
            let bits = probe.contents().load(as: UInt16.self)
            lastDehazeAirlight = Double(Float16(bitPattern: bits))
            dehazeAirlightProbe = nil
        }
        // The frame's inputs go back to the pool only now — after the command buffer that reads them
        // has run, and before the next frame asks for a canvas.
        for t in finishedReading { pool.recycle(t) }
        let gpu = (cb.gpuEndTime > 0 && cb.gpuEndTime > cb.gpuStartTime)
            ? (cb.gpuEndTime - cb.gpuStartTime) * 1000
            : wall
        trace.gpuMilliseconds = gpu
        // P1e — the overlay pass's output becomes the slot only now that it really ran. What the slot
        // replaces is the graph's own texture, so it goes back to the pool here rather than being
        // dropped on the floor (`recycle(output:)` refuses to pool the slot's texture, so nothing else
        // could have taken it).
        if let pending = pendingOverlay {
            if let old = showMaskEntry, old.texture !== pending.texture {
                pool.disown(old.texture)
                pool.recycle(old.texture)
            }
            // The slot's texture leaves circulation here: `render` hands it out as this frame's pixels,
            // and the next frame may present it untouched. Any caller that returns the frame — through
            // `recycle(output:)` or straight into `pool.recycle` — now hits a pool that refuses it.
            pool.own(pending.texture)
            showMaskEntry = pending
            showMaskPasses += 1
        }
        // 073 — the per-stage counters, merged from the frame's own trace so the two can never
        // disagree about what this frame ran (`s1Passes` and `s1_6Passes` are read by S1CacheTests).
        for stage in trace.executed { stageRuns[stage, default: 0] += 1 }
        for stage in trace.skipped { stageHits[stage, default: 0] += 1 }

        // The measurement's one readback, of the pre-S4 texture — read *before* the transients go back
        // to the pool, so what is counted is the texture this frame wrote and not whatever the pool
        // hands out next. The CPU then counts its pixels: at the thumbnail scale `measureHistogram`
        // asks for, that is ~0.58 Mpx, not 4.10 M — let alone the 60 M of a full export.
        var histogramPayload: Histogram?
        var histogramMilliseconds = 0.0
        /// The grid itself, kept when one was built: the pointer's readout asks it for the texel under
        /// the cursor (2026-10-27). 0.29 MB for a 256-long-edge grid — the frame texture beside it is
        /// 33 MB, so this is the cheap half of a frame.
        var histogramSample: LinearSample?
        if let source = histogramSource {
            let bins = min(max(options.histogramBins, 2), 1 << 16)
            // The picture, from the layout S0 actually drew with — not the content rect, which holds
            // background around a window that reaches past the frame (048).
            let picture = plan.drawnRect
            if let grid = sampleGrid {
                // The readback happens even for a frame nothing measures: a pan changes the camera and
                // not the picture, so no key moves and no plot is updated — but the pixels under the
                // pointer did move, and the readout has to follow them.
                let rbStart = DispatchTime.now().uptimeNanoseconds
                let sample = readSample(grid.texture)
                let rbEnd = DispatchTime.now().uptimeNanoseconds
                histogramSample = sample
                histogramCost.readbackNanoseconds = Int(rbEnd - rbStart)
                if options.collectHistogram {
                    // 070: the picture's own pixels, sampled off the scene-linear texture (not S4's
                    // clamped output, which cannot hold anything above the panel's headroom).
                    // Labelled with the **picture's** own grid, exactly as `measureFrameHistogram`
                    // labels its numbers, so the card's canvas/ROI and 「采样 N px」 mean the same thing
                    // whichever path measured: the render's canvas is a viewport (or a backdrop's
                    // 4096), and neither is the picture.
                    let pixels = edit.geometry.outputPixels(in: sourceSize)
                    let own = ImageRect(x: 0, y: 0, width: pixels.width, height: pixels.height)
                    let binStart = DispatchTime.now().uptimeNanoseconds
                    var measured = Histogram.compute(sample, bins: bins, rect: nil,
                                                     headroom: options.display.headroom)
                    if let coverage = histogramCoverage {
                        measured = coverage.removingExcludedSamples(
                            from: measured, rgba: sample.rgba, width: sample.width,
                            rect: ImageRect(x: 0, y: 0, width: sample.width, height: sample.height),
                            encoded: false)
                    }
                    histogramPayload = measured.relabelled(canvas: pixels, roi: own)
                    histogramCost.binningNanoseconds =
                        Int(DispatchTime.now().uptimeNanoseconds - binStart)
                    histogramMilliseconds = histogramCost.totalMilliseconds
                }
                pool.recycle(grid.texture)
            } else if options.collectHistogram {
                let sample = readSample(source)
                let sampleRect = picture.clamped(
                    in: ImageSize(width: sample.width, height: sample.height))
                if let coverage = histogramCoverage {
                    // 812 — the whole-canvas readback has no GPU coverage pass, so mask the texels
                    // outside the photograph's quad with the same sentinel and subtract them through
                    // the one removal rule (linear path: from `belowZero`, never from bin 0).
                    var rgba = sample.rgba
                    for y in sampleRect.y..<sampleRect.maxY {
                        let row = y * sample.width
                        for x in sampleRect.x..<sampleRect.maxX
                        where !coverage.contains(texelX: x, texelY: y) {
                            let o = (row + x) * 4
                            rgba[o] = LinearSample.excludedSample
                            rgba[o + 1] = LinearSample.excludedSample
                            rgba[o + 2] = LinearSample.excludedSample
                            rgba[o + 3] = LinearSample.excludedSample
                        }
                    }
                    let masked = LinearSample(width: sample.width, height: sample.height, rgba: rgba)
                    let measured = coverage.removingExcludedSamples(
                        from: Histogram.compute(masked, bins: bins, rect: sampleRect,
                                                headroom: options.display.headroom),
                        rgba: rgba, width: sample.width, rect: sampleRect, encoded: false)
                    histogramPayload = measured.relabelled(canvas: plan.canvas, roi: picture)
                } else {
                    histogramPayload = Histogram.compute(sample, bins: bins, rect: picture,
                                                         headroom: options.display.headroom)
                        .relabelled(canvas: plan.canvas, roi: picture)
                }
            }
        }

        // A stopped probe's output is the stage before the cutoff — a transient in the usual walk,
        // but it is what this render **returns**, so it must not go back to the pool with the rest of
        // the intermediates. (The display path never has this problem: S4's output is not transient.)
        if let finish, let i = transient.firstIndex(where: { $0 === finish }) {
            transient.remove(at: i)
        }
        for t in transient { pool.recycle(t) }


        guard let finalTexture = finish else { throw RenderError.executeFailed("no display output") }

        if options.wantsPixels {
            let pixels = try readback(finalTexture, primaries: options.display.primaries, bitDepth: options.display.bitDepth)
            // The overlay's slot texture is the graph's (see `recycle(output:)`); recycling it here
            // would hand the next frame's stages a texture the slot still points at.
            if showMaskEntry?.texture !== finalTexture { pool.recycle(finalTexture) }
            return RenderResult(canvas: plan.canvas, content: plan.content,
                                drawnRect: plan.drawnRect, canvasRect: plan.canvasRect,
                                window: plan.windowRect, outputWindow: plan.window,
                                keys: plan.keys,
                                trace: trace, display: pixels, output: nil, maskReport: report,
                                showsMask: showsMask, histogram: histogramPayload,
                                histogramMilliseconds: histogramMilliseconds,
                                histogramSample: histogramSample,
                                histogramCost: histogramCost,
                                whiteBalanceGain: appliedWhiteBalance,
                                frameInCanvas: plan.frameInCanvas, frameOrigin: plan.frameOrigin,
                                expandedCanvas: plan.expandedCanvas, photoQuad: plan.photoQuad,
                                neverUpscalesContent: options.neverUpscalesContent)
        }
        return RenderResult(canvas: plan.canvas, content: plan.content,
                            drawnRect: plan.drawnRect, canvasRect: plan.canvasRect,
                            window: plan.windowRect, outputWindow: plan.window,
                            keys: plan.keys,
                            trace: trace, display: nil, output: finalTexture, maskReport: report,
                            showsMask: showsMask, histogram: histogramPayload,
                            histogramMilliseconds: histogramMilliseconds,
                            histogramSample: histogramSample,
                            histogramCost: histogramCost,
                            whiteBalanceGain: appliedWhiteBalance,
                            frameInCanvas: plan.frameInCanvas, frameOrigin: plan.frameOrigin,
                            expandedCanvas: plan.expandedCanvas, photoQuad: plan.photoQuad,
                            neverUpscalesContent: options.neverUpscalesContent)
    }

    /// 256 — the **S3.6b input** at one content pixel, as working-primaries linear light.
    ///
    /// The point-colour dropper needs the pixel the kernel is about to read, not the decoded buffer
    /// and not S4's clamped output. There is no retained S3.6b texture (a frame gives its
    /// intermediates back to the pool), so this runs a **1 × 1 window** through the pipeline and
    /// stops before `.pointColour`: S0 → … → S3.6, one texel, no whole-frame render and no decode.
    ///
    /// `contentPixel` is in the render's own content grid at `scale` (the unit
    /// `RenderOptions.outputWindow` uses); the caller derives it from the presented frame's
    /// `outputWindow`/`drawnRect`, never from a second view↔frame conversion. `scale` is the
    /// displayed frame's `zoom / decodeScale`, so the probe samples the same source pixel the frame
    /// did.
    ///
    /// Returns `nil` when the probe canvas is not `rgba16Float` or the render failed. The texture is
    /// handed back to the pool before this returns.
    public func samplePointColorInput(_ edit: EditModel,
                                      contentPixel: (x: Int, y: Int),
                                      scale: Double) throws -> RGBSample? {
        let window = ImageRect(x: contentPixel.x, y: contentPixel.y, width: 1, height: 1)
        let options = RenderOptions(scale: scale, outputWindow: window,
                                    useCache: true, wantsPixels: false,
                                    stopBefore: .pointColour)
        let result = try render(edit, options: options)
        guard let texture = result.output else { return nil }
        defer { recycle(output: texture) }
        guard texture.pixelFormat == .rgba16Float,
              texture.width >= 1, texture.height >= 1 else { return nil }
        var raw = [UInt16](repeating: 0, count: 4)
        raw.withUnsafeMutableBytes { buffer in
            texture.getBytes(buffer.baseAddress!,
                             bytesPerRow: 4 * MemoryLayout<UInt16>.size,
                             from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
        }
        func channel(_ i: Int) -> Double { Double(Float16(bitPattern: raw[i])) }
        return RGBSample(r: channel(0), g: channel(1), b: channel(2))
    }

    /// Return a texture handed out by `render(..., wantsPixels: false)`.
    ///
    /// One texture is the exception: the `showMask` overlay's slot (P1e). Its output is handed out as a
    /// frame so the canvas can present it, but the graph keeps it as the next static frame's pixels —
    /// pooling it would let the next stage allocation overwrite the very bytes the slot promises to
    /// reuse, and the frame after that would present a corrupted overlay. It is the graph's texture, so
    /// "returning" it is a no-op; it goes back to the pool when the slot is replaced (`invalidateCache`,
    /// a new overlay key, or the overlay being hidden).
    public func recycle(output: MTLTexture) {
        // Belt and braces: `TexturePool.recycle` refuses an owned texture too, which is what protects
        // the callers that never come through here (`maskAtlasWithReport` did not).
        if let e = showMaskEntry, e.texture === output { return }
        pool.recycle(output)
    }

    // MARK: - 080: the 前后对比 composite

    /// Two display-encoded frames, one canvas, split at a draggable line.
    ///
    /// - Parameters:
    ///   - original: the original side — the document with its parameters cleared and its geometry
    ///     kept (546; `\`'s whole decode is a different frame and never reaches here) — left / top of
    ///     the line.
    ///   - edited: the document (`RenderSource.edited`) — right / bottom.
    ///   - split: where the line is and which way it runs. Its `dividerPixel(canvas:)` is what the
    ///     kernel receives, so a pixel's owner is the same answer here and in
    ///     `CompareSplit.side(x:y:canvas:)`.
    ///
    /// The result is a texture of the **same canvas**, from the same pool every frame comes from, so
    /// the loupe presents it through the one present path it already has. Nothing is cached, nothing
    /// is keyed, and no document is read: this pass runs *after* both renders exist, which is the
    /// whole reason entering, dragging and leaving 对比 cannot move a stage key or a history row.
    ///
    /// Hand the result back with `recycle(output:)` like any other frame.
    public func composite(original: MTLTexture, edited: MTLTexture,
                          split: CompareSplit) throws -> MTLTexture {
        guard original.width == edited.width, original.height == edited.height else {
            throw RenderError.executeFailed(
                "compare needs two frames of one canvas, got "
                + "\(original.width)×\(original.height) and \(edited.width)×\(edited.height)")
        }
        let canvas = ImageSize(width: edited.width, height: edited.height)
        let out = try pool.obtain(canvas)
        do {
            guard let cb = queue.makeCommandBuffer() else { throw RenderError.commandBufferFailed }
            let pipeline = try kernels.pipeline(file: "s5_before_after", function: "s5_before_after")
            guard let enc = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
            enc.setComputePipelineState(pipeline)
            enc.setTexture(original, index: 0)
            enc.setTexture(edited, index: 1)
            enc.setTexture(out, index: 2)
            let numbers = split.compareParams(canvas: canvas)
            var params = CompareParams(a: SIMD4<Float>(numbers.divider, numbers.axis,
                                                       numbers.lineWidth, 0))
            enc.setBytes(&params, length: MemoryLayout<CompareParams>.stride, index: 0)
            dispatch(enc, pipeline, canvas)
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            if let error = cb.error { throw RenderError.executeFailed(error.localizedDescription) }
            return out
        } catch {
            pool.recycle(out)
            throw error
        }
    }

    /// The histogram of the **whole picture**, independent of the camera and of the panel.
    ///
    /// One thumbnail render (long edge ≤ `Histogram.maxLongEdge`) plus one readback of the texture S3
    /// produced, then the CPU counts ~0.58 Mpx. Nothing about it depends on a viewport, a window, a
    /// zoom or a display: the same photo and the same edit give the same bins at fit, at 1:1 and at
    /// 400 %, and a `headroom` change moves `clippedScreen` alone.
    ///
    /// Deliberately its own render rather than a dispatch inside a frame's command buffer: a frame is
    /// the *window* the camera is showing, and one measurement per picture has to be of the picture.
    /// The cost is the whole pipeline at 1/7 of the pixels of a 4.10 Mpx frame (0.58 M), once per edit;
    /// `HistogramTests` prints the milliseconds.
    ///
    /// `useCache: false` on purpose — the stage cache is keyed by canvas, so a thumbnail render's
    /// entries could only evict the frame's own; the pool still recycles every texture.
    /// - ceiling: 320 — the **picture's** ceiling in linear light (`DisplayOptions.highlightCeiling`,
    ///   `2^EV`). It is the one thing about this measurement that is a user setting: the bins are the
    ///   picture's, and the picture stops where the user put its top. The default is the shipped
    ///   +2.3 EV, so a caller that has no preference to hand keeps the card's number.
    public func measureHistogram(_ edit: EditModel, bins: Int = 256,
                                 headroom: Double = 1,
                                 ceiling: Double = HighlightCeiling.defaultLinear) throws -> Histogram {
        let cropPixels = edit.geometry.outputPixels(in: sourceSize)
        let picture = ImageRect(x: 0, y: 0, width: cropPixels.width, height: cropPixels.height)
        let options = RenderOptions(
            scale: Histogram.sampleScale(for: cropPixels),
            // `headroom` reaches the counters, not the pixels: S4's ceiling cannot move a bin any
            // more, it only decides what `clippedScreen` reports for this screen. 320's `ceiling`
            // is the opposite case — it *is* the pixels, so it arrives as the display option the
            // render clamps and measures with.
            display: DisplayOptions(primaries: .sRGB, bitDepth: 16, headroom: headroom,
                                    highlightCeiling: ceiling),
            useCache: false, wantsPixels: false,
            collectHistogram: true, histogramBins: bins,
            // 812 — route the picture measurement through the sample-grid path so the photograph's
            // coverage quad excludes the `000000` corners a straighten/keystone opens. The grid is
            // the render's own (≤ 1024 long edge, the picture's whole rect), never coarser than the
            // canvas this render already produced at thumbnail scale.
            histogramSampleLongEdge: Histogram.maxLongEdge)
        let result = try render(edit, options: options)
        if let texture = result.output { recycle(output: texture) }
        guard let measured = result.histogram else {
            return Histogram.empty(bins: bins, canvas: cropPixels, roi: picture, headroom: headroom)
        }
        // The sample *is* the picture, so the reported region is the picture's own pixel grid: that is
        // the denominator 「采样 N px」 stands against, and it is the same number at every zoom.
        return measured.relabelled(canvas: cropPixels, roi: picture)
    }

    // MARK: - 027: the histogram of the frame that was just drawn
    //
    // The measurement above renders the picture a second time, at thumbnail scale, because a
    // histogram of *the picture* has to be independent of the camera. That costs ~11 ms, so the card
    // could only afford it once an edit had settled (a 120 ms debounce), and a slider drag therefore
    // moved the picture while the plot stood still.
    //
    // This one reads the frame S4 has **already written** — the texture the caller is about to put on
    // screen — so the only work it adds to a frame is a stride read of a few thousand texels, one
    // small readback and the CPU binning. That is affordable *every* frame, which is what makes the
    // plot track a drag.
    //
    // ## What it measures, and how it differs from the shipped path
    //
    // The frame is **display-referred**: S4 applied the primaries matrix, the sRGB OETF and the
    // `min(v, headroom)` clamp, and the only thing a caller can hand back is that result. The shipped
    // path samples the texture *before* S4 instead (scene-linear, see `Histogram`), so the two are
    // not the same domain, and that difference is worth stating exactly:
    //
    //   · **Below white they agree.** S4's code is `srgbEncode(v)`, which is the axis `Histogram`
    //     derives per sample (`combinedIndex`): the SDR bins are the same statistic of the same
    //     pixels, not an approximation of it. `computeEncoded` is used on purpose — decoding the code
    //     and re-encoding it would move a value that sits exactly on a bin edge (0.5 of code comes
    //     back 0.4999997 and lands a bin low), which is a bug this file has already had once.
    //   · **Above white they agree only if the frame had headroom.** With `headroom = 1` S4 clamps
    //     everything above white to code 1.0, so the tail is *gone*: those samples are counted in the
    //     last SDR bin (as the shipped path also counts a clipped sample there) but they cannot be
    //     placed on the 1/64-stop axis, and `hdrBins` is empty. With `headroom > 1` the codes above
    //     1.0 survive, and `computeEncoded` decodes them back to the same tail bins the shipped path
    //     reports. So a picture with highlights above white measures the same in an EDR frame and
    //     reads "clipped" in an SDR one — which is the honest answer to "what does this screen have".
    //   · **Half float rounds the code.** The frame stores codes as `Float16`; the shipped path bins
    //     the `Float` the OETF produced. A value within half an ULP of a bin edge (≈0.00012 of code
    //     near 0.5, i.e. ~3 % of a bin's width) can land one bin over. `HistogramSampleTests` prints
    //     the actual per-bin difference rather than claiming zero.
    //
    // Luma is the one series a display-referred sample cannot derive from its three codes and still
    // match: the shipped path weights **linear** light and encodes the sum, while `Σw·code` is a
    // different number (the OETF is concave, so the code-space mean sits below it — up to ~0.02 of code
    // near white, which is five bins). So the sample kernel computes the shipped definition itself and
    // carries it in the texture's unused alpha channel; `Histogram.computeFrameSample` reads it. Four
    // `pow`s per sample texel on the GPU (36 k threads) instead of on the CPU inside a frame budget.
    // With that, all four series are the *same statistic* as the shipped measurement on the same
    // pixels, and the tail is the only thing the frame cannot carry.
    //
    // ## The sample
    //
    // `histogram_sample` reads one texel per output texel on a deterministic stride
    // (`(i + 0.5) · step`), from the **picture's rect inside the frame** — never from a centred patch,
    // which would be a systematic bias rather than a cheaper measurement. `ImageSize`-fitted to a
    // 256-texel long edge, so a 4.10 Mpx frame becomes 141×256 = 36 k samples and the readback is
    // 0.29 MB instead of the frame's 33 MB. Stride sampling is not a box filter, and that is the
    // point: the sample is an unbiased estimate of the distribution instead of 36 k local means
    // (which would pull every sample toward its neighbourhood and flatten the ends of the plot).
    //
    // The matte is excluded without being told where it is: the plan letterboxes a picture into a
    // canvas of a different aspect, and `framePictureRect` accepts the `fit` hypothesis only when the
    // band outside it is measurably matte (exactly 0 in all three channels). Bin 0 collecting every
    // matte pixel would report 30 % blacks on a photo with none.
    //
    // ## Determinism
    //
    // Same frame + same edit + same bins → the same texels, the same bytes, the same bins, in this
    // process and the next: the step is an integer ratio computed in `double` and narrowed once, and
    // the index is a `floor`. Nothing here depends on a seed, a clock or the order of dispatch.
    //
    // Call it from the thread that renders — the graph owns one command queue and one texture pool,
    // so it is not safe to measure from two threads at once (no renderer in this app does).

    /// What one `measureFrameHistogram` cost, in the units the acceptance numbers are quoted in.
    public struct FrameHistogramCost: Sendable {
        /// The grid the frame was reduced to (`≤ 256` on the long edge by default).
        public var sampleSize = ImageSize(width: 0, height: 0)
        /// Bytes read back: `sampleSize.pixelCount × 8` (rgba16Float).
        public var readbackBytes = 0
        /// The downsample pass alone, from the command buffer's own GPU timestamps.
        public var gpuMilliseconds: Double = 0
        /// The CPU binning of the readback.
        public var cpuMilliseconds: Double = 0
        /// Dispatch → wait → binning, as the caller experiences it.
        public var wallMilliseconds: Double = 0
    }

    /// One frame measurement: the plot, the samples it came from, and what it cost.
    ///
    /// `sample` is the downsampled, display-encoded grid itself — the exact bytes the CPU counted, so
    /// "two calls are byte-identical" is checkable with `sample.sha256()`, and so a test can re-count
    /// them to separate a binning bug from a sampling one. **Its alpha is not alpha**: the kernel
    /// spends that channel on the luma (`Histogram.computeFrameSample`), so a recount must use
    /// `Histogram.computeFrameSample(sample, rect: rect)`, not `computeEncoded`.
    public struct FrameMeasurement: Sendable {
        public let histogram: Histogram
        public let sample: DisplayImage
        /// The region of `sample` the bins were counted over — the picture, i.e. `sample` minus any
        /// letterbox band.
        public let rect: ImageRect
        public let cost: FrameHistogramCost
    }

    /// Measure the histogram of a frame that has **already been rendered** (see the note above).
    ///
    /// - Parameters:
    ///   - texture: the frame S4 wrote — `RenderResult.output`, or the texture the loupe is showing.
    ///   - edit: the document the frame was rendered with; it is what says how big the picture is
    ///     (for the `canvas`/`roi` the numbers are labelled with) and where a letterbox band would be.
    ///   - content: the picture's rect **inside `texture`**, in texture pixels — origin **top-left,
    ///     row 0 = the texture's first row**, the same space S0 writes (`gid`) and the sample kernel
    ///     reads (`src.read`). `RenderResult.drawnRect` is this rect exactly, and is what a caller
    ///     that drew the frame should pass. `nil` → the whole texture, with a matte band detected and
    ///     excluded if one is there. Passing it skips the probe and samples the picture's own pixels,
    ///     which is the right call for any letterboxed frame. A rect that hangs off the texture is
    ///     clipped to it (`PixelRect.intersected(in:)`), and one that misses the texture entirely
    ///     measures nothing rather than crashing.
    ///   - sampleLongEdge: long edge of the sampled grid; the default is the 0.29 MB one.
    ///   - photoQuad: 372 — the photograph's four corners **in this texture's pixels**
    ///     (`RenderResult.photoQuad`), top-left first. A sample outside that quad is excluded from
    ///     every bin (the `000000` matte a straighten/keystone opens, 307's leftover). `nil` keeps
    ///     the pre-372 measurement — every texel of `content` is a sample.
    ///   - headroom / primaries: what the frame was rendered with (`RenderOptions.display`), so the
    ///     ceiling ratio and the colour space the codes are in are labelled truthfully.
    ///
    /// **A frame is a window, so this measures what the window shows.** At fit the canvas holds the
    /// whole picture and the plot is the picture's; at 1:1 or 400 % the frame holds a crop and so does
    /// the plot — the pixels outside it are not in the texture and nothing can recover them
    /// (`Histogram.sampleFraction` then reads far below the grid's own share of the picture, which is
    /// the tell). A caller that must plot the picture should measure only frames that contain it, and
    /// use the shipped `measureHistogram(_:bins:headroom:)` for the settled reading.
    public func measureHistogram(fromFrame texture: MTLTexture, edit: EditModel,
                                 bins: Int = 256,
                                 content: ImageRect? = nil,
                                 sampleLongEdge: Int = Histogram.frameSampleLongEdge,
                                 primaries: OutputPrimaries = .sRGB,
                                 headroom: Double = 1,
                                 photoQuad: [CGPoint]? = nil) throws -> Histogram {
        try measureFrameHistogram(fromFrame: texture, edit: edit, bins: bins, content: content,
                                 sampleLongEdge: sampleLongEdge, primaries: primaries,
                                 headroom: headroom, photoQuad: photoQuad).histogram
    }

    /// The same measurement, with the receipts (`cost`, and the bytes that were counted).
    public func measureFrameHistogram(fromFrame texture: MTLTexture, edit: EditModel,
                                      bins: Int = 256,
                                      content: ImageRect? = nil,
                                      sampleLongEdge: Int = Histogram.frameSampleLongEdge,
                                      primaries: OutputPrimaries = .sRGB,
                                      headroom: Double = 1,
                                      photoQuad: [CGPoint]? = nil) throws -> FrameMeasurement {
        let tStart = CFAbsoluteTimeGetCurrent()
        let canvas = ImageSize(width: texture.width, height: texture.height)
        guard texture.pixelFormat == .rgba16Float else {
            throw RenderError.executeFailed(
                "the frame histogram reads a display-encoded rgba16Float frame, got pixelFormat "
                + "\(texture.pixelFormat.rawValue)")
        }
        // The picture's own pixel grid: the denominator 「采样 N px」 stands against, and the same
        // number the shipped path reports, so the two plots are labelled in one coordinate system.
        let cropPixels = edit.geometry.outputPixels(in: sourceSize)
        let binCount = min(max(bins, 2), 1 << 16)
        // The rect as a *description of where the picture was drawn*, so clipping is an intersection
        // and not a move (048): `clamped(in:)` would slide a picture that hangs off the edge back to
        // 0 and then measure whatever is there instead. An empty result means nothing of the picture
        // is in this texture — early out before the grid arithmetic, which divides by these numbers.
        let rect = (content ?? ImageRect(x: 0, y: 0, width: canvas.width, height: canvas.height))
            .intersected(in: canvas)
        guard !rect.isEmpty else {
            return FrameMeasurement(
                histogram: Histogram.empty(bins: binCount, canvas: cropPixels,
                                           roi: ImageRect(x: 0, y: 0, width: 0, height: 0),
                                           primaries: primaries, headroom: headroom),
                sample: DisplayImage(width: 1, height: 1, rgba: [0, 0, 0, 0],
                                     primaries: primaries, bitDepth: 16),
                rect: ImageRect(x: 0, y: 0, width: 0, height: 0),
                cost: FrameHistogramCost())
        }
        let grid = Histogram.frameSampleSize(for: rect, longEdge: sampleLongEdge)

        let sample = try pool.obtain(grid)
        defer { pool.recycle(sample) }
        // 372 — the photograph's coverage in the texture, from the caller's quad (the render's own
        // `RenderResult.photoQuad`). `nil` keeps the pre-372 measurement exactly.
        let coverage = HistogramCoverage(quad: photoQuad, canvas: canvas)

        let pipeline = try kernels.pipeline(file: "histogram_sample", function: "histogram_sample")
        guard let cb = queue.makeCommandBuffer() else { throw RenderError.commandBufferFailed }
        guard let enc = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
        enc.setComputePipelineState(pipeline)
        enc.setTexture(texture, index: 0)
        enc.setTexture(sample, index: 1)
        // The step is a ratio of integers taken through `double` and narrowed once: the same frame
        // and grid choose the same source texels in every process (see the note above).
        let origin = SIMD4<Float>(Float(rect.x), Float(rect.y),
                                  Float(rect.width), Float(rect.height))
        let step = SIMD4<Float>(Float(Double(rect.width) / Double(grid.width)),
                                Float(Double(rect.height) / Double(grid.height)),
                                Float(grid.width), Float(grid.height))
        var params = coverage?.params(origin: origin, step: step)
            ?? uncoveredSampleParams(origin: origin, step: step)
        enc.setBytes(&params, length: MemoryLayout<HistSampleParams>.stride, index: 0)
        dispatch(enc, pipeline, grid)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        if let err = cb.error {
            throw RenderError.executeFailed(err.localizedDescription)
        }
        let gpu = (cb.gpuEndTime > 0 && cb.gpuEndTime > cb.gpuStartTime)
            ? (cb.gpuEndTime - cb.gpuStartTime) * 1000
            : 0

        // Half float out of a half-float texture is a copy, not a conversion — the same one `getBytes`
        // the shipped path does, over ~36 k pixels instead of 0.58 M.
        var rgba = [Float16](repeating: 0, count: grid.pixelCount * 4)
        rgba.withUnsafeMutableBytes { buf in
            sample.getBytes(buf.baseAddress!,
                            bytesPerRow: grid.width * 4 * MemoryLayout<Float16>.size,
                            from: MTLRegionMake2D(0, 0, grid.width, grid.height),
                            mipmapLevel: 0)
        }
        let display = DisplayImage(width: grid.width, height: grid.height, rgba: rgba,
                                   primaries: primaries, bitDepth: 16)
        // The matte probe reads the bytes that are already here, so it costs nothing on the GPU.
        let counted = content == nil
            ? framePictureRect(in: rgba, sample: grid, canvas: canvas, picture: cropPixels)
            : ImageRect(x: 0, y: 0, width: grid.width, height: grid.height)

        let tCpu = CFAbsoluteTimeGetCurrent()
        // `computeFrameSample`, not `computeEncoded`: the sample's fourth channel is the shipped
        // path's luma (`srgbEncode(Σw·linear)`), which is what keeps the luma series on the same axis
        // as the plot it will be swapped with.
        let histogram = coverage.map { coverage in
            coverage.removingExcludedSamples(
                from: Histogram.computeFrameSample(display, bins: binCount, rect: counted,
                                                   headroom: headroom),
                rgba: rgba, width: grid.width, rect: counted, encoded: true)
        } ?? Histogram.computeFrameSample(display, bins: binCount, rect: counted,
                                          headroom: headroom)
        let corrected = histogram.relabelled(
            canvas: cropPixels,
            roi: ImageRect(x: 0, y: 0, width: cropPixels.width, height: cropPixels.height))
        let cpu = (CFAbsoluteTimeGetCurrent() - tCpu) * 1000

        var cost = FrameHistogramCost()
        cost.sampleSize = grid
        cost.readbackBytes = grid.pixelCount * 8
        cost.gpuMilliseconds = gpu
        cost.cpuMilliseconds = cpu
        cost.wallMilliseconds = (CFAbsoluteTimeGetCurrent() - tStart) * 1000
        return FrameMeasurement(histogram: corrected, sample: display, rect: counted, cost: cost)
    }

    /// The picture's rect inside a frame, when the caller did not say where it is.
    ///
    /// A frame is a *canvas* — the viewport's device-pixel size, of which the picture occupies the
    /// centred `ImageSize.fit` rect (S0 letterboxes the rest, S2/S3 guard it, S4 encodes 0 as 0). So
    /// the hypothesis is checkable rather than assumed: `fit(crop, canvas)` is accepted only when the
    /// band outside it really is matte, i.e. every sample in it is exactly 0 in all three channels. A
    /// 1:1 window fills its canvas with picture, fails the probe (there is no band to check) and gets
    /// the whole sample — which is correct, because that window *is* all picture.
    ///
    /// The failure this cannot see: a picture whose own top or left edge is a hard black band is
    /// indistinguishable from a matte there. The cost of that mistake is the bin-0 counts of one
    /// band, not a wrong rect, and a caller that knows the rect should pass `content:`.
    ///
    /// A second failure, measured (048): a frame whose window reached **past** the picture has
    /// background on all sides at an offset, not a letterbox computed by `fit`, so the hypothesis is
    /// not even the right shape and the whole sample is returned — 37.0 % of it in bin 0 on a
    /// 1600×1002 window over a 2400×800 picture. This function cannot know the window (it is not in
    /// the texture), so the fix is not here: the renderer knows where it drew (`plan.drawnRect`)
    /// and hands that over. `content:` is the only honest answer for a windowed frame.
    private func framePictureRect(in rgba: [Float16], sample: ImageSize, canvas: ImageSize,
                                  picture: ImageSize) -> ImageRect {
        let whole = ImageRect(x: 0, y: 0, width: sample.width, height: sample.height)
        let fitted = ImageSize.fit(picture, in: canvas)
        guard fitted != canvas else { return whole }
        let sx = Double(sample.width) / Double(canvas.width)
        let sy = Double(sample.height) / Double(canvas.height)
        let x = Int((Double((canvas.width - fitted.width) / 2) * sx).rounded())
        let y = Int((Double((canvas.height - fitted.height) / 2) * sy).rounded())
        let w = Int((Double(fitted.width) * sx).rounded())
        let h = Int((Double(fitted.height) * sy).rounded())
        // A band has to exist *in the sample* for the probe to mean anything.
        guard x >= 0, y >= 0, w > 0, h > 0, x + w <= sample.width, y + h <= sample.height,
              w < sample.width || h < sample.height else { return whole }

        @inline(__always) func isMatte(_ px: Int, _ py: Int) -> Bool {
            let o = (py * sample.width + px) * 4
            return rgba[o] == 0 && rgba[o + 1] == 0 && rgba[o + 2] == 0
        }
        var bandIsMatte = true
        for py in 0..<sample.height {
            let rowOutside = py < y || py >= y + h
            for px in 0..<sample.width where rowOutside || px < x || px >= x + w {
                if !isMatte(px, py) { bandIsMatte = false; break }
            }
            if !bandIsMatte { break }
        }
        return bandIsMatte ? ImageRect(x: x, y: y, width: w, height: h) : whole
    }

    /// 584 — include every depth slice of a 3D texture and every layer of an array.
    ///
    /// The old `heldTextureBytes` used a flat ×8 for every slot, which is right for `rgba16Float`
    /// but overstates an `r16Float` plane by 4× and understates the §26 source pass by 2×. The
    /// diagnostics have to be comparable with `vmmap`, so this reads the real format.
    private func textureBytes(_ t: MTLTexture) -> Int {
        t.width * t.height * max(1, t.depth) * bytesPerPixel(t.pixelFormat) * max(1, t.arrayLength)
    }

    private func bytesPerPixel(_ format: MTLPixelFormat) -> Int {
        switch format {
        case .r8Unorm, .r8Snorm, .r8Uint, .r8Sint: return 1
        case .r16Float, .r16Unorm, .r16Snorm, .r16Uint, .r16Sint,
             .rg8Unorm, .rg8Snorm, .rg8Uint, .rg8Sint, .b5g6r5Unorm: return 2
        case .r32Float, .r32Uint, .r32Sint,
             .rg16Float, .rg16Unorm, .rg16Snorm, .rg16Uint, .rg16Sint,
             .rgba8Unorm, .rgba8Unorm_srgb, .rgba8Snorm, .rgba8Uint, .rgba8Sint,
             .bgra8Unorm, .bgra8Unorm_srgb, .rgb10a2Unorm, .rgb10a2Uint,
             .rg11b10Float, .rgb9e5Float: return 4
        case .rgba16Float, .rgba16Unorm, .rgba16Snorm, .rgba16Uint, .rgba16Sint,
             .rg32Float, .rg32Uint, .rg32Sint: return 8
        case .rgba32Float, .rgba32Uint, .rgba32Sint: return 16
        default: return 8
        }
    }

    /// 584 — **what this graph is holding, per slot**, in bytes.
    ///
    /// The ticket's first requirement: turn the footprint into named facts. Every source-sized memo
    /// (`sourcePass` 965 MB, `gmwBase`/`gmwResult` 483 MB each at 60 MP) and every canvas-sized
    /// slot (stage cache, atlas, overlay, pool) is named here, so a bench line or a test can say
    /// *which* slot the memory is in instead of inferring it from RSS. Zero slots are omitted.
    public var heldBytesBySlot: [String: Int] {
        var out: [String: Int] = [:]
        func put(_ name: String, _ bytes: Int) { if bytes > 0 { out[name] = bytes } }
        put("sourceTexture", textureBytes(sourceTexture))
        if let lut = filmTables.cachedTexture { put("filmLUT", textureBytes(lut)) }
        if let e = sourcePassCache { put("sourcePass", textureBytes(e.texture)) }
        if let g = gmwCache {
            if let b = g.base { put("gmwBase", textureBytes(b)) }
            put("gmwResult", textureBytes(g.result))
        }
        put("stageCache", cacheBytes)
        if let e = s1Entry { put("s1", textureBytes(e.texture)) }
        if let e = localEntry { put("local", textureBytes(e.texture)) }
        if let e = atlasCache { put("atlasCache", textureBytes(e.texture)) }
        if let a = atlasPool { put("atlas", textureBytes(a.texture)) }
        if let e = showMaskEntry { put("showMask", textureBytes(e.texture)) }
        var scratchBytes = 0
        for t in scratchTextures.values { scratchBytes += textureBytes(t) }
        put("scratch", scratchBytes)
        put("poolIdle", pool.idleBytes)
        return out
    }

    /// The scratch working set by label (e.g. `sharpen-luma`, `gmw-planes`), so a 640 MB scratch
    /// number can be attributed to the pass that asked for it instead of staying an aggregate.
    public var scratchBytesByLabel: [String: Int] {
        var out: [String: Int] = [:]
        for (key, t) in scratchTextures {
            let label = key.split(separator: ":").first.map(String.init) ?? key
            out[label, default: 0] += textureBytes(t)
        }
        return out
    }

    /// The memo half of `heldBytesBySlot` — the number the budget is stated in.
    public var heldMemoBytes: Int {
        var bytes = 0
        if let e = sourcePassCache { bytes += textureBytes(e.texture) }
        if let g = gmwCache {
            if let b = g.base { bytes += textureBytes(b) }
            bytes += textureBytes(g.result)
        }
        return bytes
    }
    public var memoBudget: Int { memoBudgetBytes }

    /// 584 — the hard cap: `scratch → sourcePass → gmwBase`, in that order.
    ///
    /// Scratch is work space, not a cache, so it always goes first (the render's own `defer` also
    /// drops it once the GPU has finished). The source pass is a pointwise recompute; the base is
    /// the operator. Dropping either changes **what a future frame pays**, never what it shows.
    private func enforceMemoBudget() {
        guard memoBudgetBytes < Int.max else { return }
        guard heldMemoBytes > memoBudgetBytes else { return }
        // The scratch planes are work space and are released by the frame's own `defer` once the
        // command buffer has completed; they are never part of this budget.
        sourcePassCache = nil
        guard heldMemoBytes > memoBudgetBytes else { return }
        if let g = gmwCache, g.base != nil { gmwCache = g.discardingBase() }
    }

    /// 584 — S1.5's work space is not a memo. Every one of these planes is recomputed by
    /// `PostDenoise.encodeBase` when the next base is built, so keeping them between frames buys
    /// nothing and at 60 MP costs ≈5.5 GB (≈20 source-sized planes).
    private func releaseDenoiseScratch(keepingProbeOutput: Bool = false) {
        // The three textures a `stopBefore` probe can hand back (one of them is its result).
        let probeOutput: Set<String> = ["gmw-transient-base", "gmw-transient-result",
                                        "source-pass-transient"]
        scratchTextures = scratchTextures.filter { key, _ in
            let label = key.split(separator: ":").first.map(String.init) ?? key
            if keepingProbeOutput, probeOutput.contains(label) { return true }
            return !key.hasPrefix("gmw-") && !key.hasPrefix("source-pass-transient")
        }
    }

    public func invalidateCache() {
        filmTables = FilmTables()
        cache.removeAll()
        cacheOrder.removeAll()
        cacheBytes = 0
        s1Entry = nil
        atlasCache = nil
        localEntry = nil
        gmwCache = nil
        sourcePassCache = nil
        // 160 — the statistics proxy is cheap to remeasure and must not outlive an explicit cache
        // invalidation (the held bytes are small, but the "give it all back" contract is literal).
        dehazeStats = nil
        dehazeStatsTextures = nil
        if let e = showMaskEntry {
            pool.disown(e.texture)
            pool.recycle(e.texture)
        }
        showMaskEntry = nil
    }

    // MARK: - 2026-10-28 (P1b): what this graph is holding, and how to give it back

    /// Bytes of frame texture this graph keeps **for a later frame**: the stage cache, S1's and S1.6's
    /// slots, the mask atlas and the current film LUT. A document that is open but idle costs this.
    public var heldTextureBytes: Int {
        var bytes = cacheBytes + s1CacheBytes
        if let lut = filmTables.cachedTexture { bytes += textureBytes(lut) }
        if let e = localEntry { bytes += textureBytes(e.texture) }
        if let e = showMaskEntry { bytes += textureBytes(e.texture) }
        if let g = gmwCache {
            if let b = g.base { bytes += textureBytes(b) }
            bytes += textureBytes(g.result)
        }
        if let o = sourcePassCache { bytes += textureBytes(o.texture) }
        if let a = atlasPool { bytes += textureBytes(a.texture) }
        return bytes
    }

    /// Bytes the texture pool is holding **idle** — recycled, waiting for the next frame. Bounded by
    /// `TextureRetention` (`oneFrame` = one canvas, `none` = zero).
    public var idleTextureBytes: Int { pool.idleBytes }
    /// How many idle textures that is, and the budget they are held against.
    public var idleTextureCount: Int { pool.idleCount }
    public var idleTextureBudgetBytes: Int { pool.budgetBytes }
    /// Every `makeTexture` this graph has paid for, and how many `obtain`s the idle list served. The
    /// ratio is what a retention allowance buys, and it is what `TexturePoolTests` asserts on.
    public var textureAllocations: Int { pool.allocations }
    /// 584 — bytes the pool has allocated over this graph's life. The pan acceptance reads the delta:
    /// a frame served from the idle list adds zero, so "no >100 MB allocation during a pan" is a
    /// count, not a feeling.
    public var textureAllocatedBytes: Int { pool.allocatedBytes }
    public var textureReuses: Int { pool.reuses }
    /// Bytes the pool has released instead of keeping (budget overflow, or `none` retention).
    public var textureBytesDropped: Int { pool.droppedBytes }
    /// **438 — how many `recycle` calls the pool refused because the texture was not its own.**
    ///
    /// Zero is the invariant: the pool circulates what it issued (`obtain`) or adopted (`own`), and
    /// nothing else. A non-zero value names a caller handing in somebody else's texture — before 438
    /// such a call succeeded, and the pool then handed those bytes out as a stage destination while
    /// the real owner was still drawing from them (the black canvas of 2026-11-20).
    public var foreignTextureRecycles: Int { pool.foreignRecycles }

    /// Give the idle textures back to the device **now**, and report the bytes that released.
    ///
    /// The three moments this is right (`local/perf/perf-baseline-2026-10-28.md` §5): an export has
    /// finished, the loupe switches rung/photo, and the document is closed. They all mean "no frame
    /// is coming for this canvas", which is the only thing the idle list exists for. A frame's cache
    /// is untouched — that is `invalidateCache`'s business, and dropping it would cost the next frame
    /// its hits.
    @discardableResult
    public func releaseIdleTextures() -> Int {
        // 566-A: S1.5's working set is source-sized and lives outside the pool, so "no frame is
        // coming" has to drop it as well. Nothing here is a *cache* the next frame would hit —
        // every scratch entry is recomputed by the chain that asks for it.
        let before = heldBytesBySlot.values.reduce(0, +)
        scratchTextures.removeAll()
        // 584 — an idle graph keeps the one picture S0 consumes (`gmwResult`) but not the two
        // accelerators: the source pass (recomputed pointwise) and the base (the operator's own
        // fixed-strength output, recomputed from the source pass the next time an amount moves).
        sourcePassCache = nil
        if let g = gmwCache, g.base != nil { gmwCache = g.discardingBase() }
        pool.releaseIdle()
        let after = heldBytesBySlot.values.reduce(0, +)
        return max(0, before - after)
    }

    /// Give **everything** back: the stage cache, the S1/S1.6 slots, the atlas and the idle list. The
    /// graph stays usable — the next frame recomputes what it needs — but it holds no frame textures.
    ///
    /// This is the export path's end (`RenderGraph` built with `textureRetention: .none`), where a
    /// 60 Mpx export's eleven intermediates are 5.3 GB and nothing will ever ask for them again.
    @discardableResult
    public func releaseAllTextures() -> Int {
        let before = heldBytesBySlot.values.reduce(0, +)
        invalidateCache()
        atlasPool = nil
        // 566-A: S1.5's scratch and its source-sized memo are not pool textures, so "give everything
        // back" has to drop them here or an export leaves the whole GMW working set (and its result)
        // alive behind a released graph.
        scratchTextures.removeAll()
        pool.releaseIdle()
        let after = heldBytesBySlot.values.reduce(0, +)
        return max(0, before - after)
    }

    /// Least-recently-**used**, not least-recently-inserted.
    ///
    /// The old policy was FIFO (`cacheOrder.removeFirst()`), and on a cache that cannot hold the whole
    /// pipeline FIFO evicts exactly the wrong entry: a frame always walks S0 → S4, so insertion order
    /// *is* pipeline order, and the oldest insertion is the most upstream — the one every downstream
    /// stage is built from. A hit now moves the entry to the back, so what a budget squeeze throws
    /// away is the stage nobody has asked for in the longest time.
    private func touchCache(_ stage: RenderStage) {
        guard let i = cacheOrder.lastIndex(of: stage), i != cacheOrder.count - 1 else { return }
        cacheOrder.remove(at: i)
        cacheOrder.append(stage)
    }

    private func insertCache(_ stage: RenderStage, key: String, texture: MTLTexture,
                             resumeKey: String? = nil) {
        if let old = cache[stage] {
            // 081: a stage that used to be the composite is no longer addressable that way.
            cacheBytes -= Int(old.texture.width * old.texture.height * 8)
            cacheOrder.removeAll { $0 == stage }
            pool.recycle(old.texture)
        }
        cache[stage] = CacheEntry(key: key, resumeKey: resumeKey, texture: texture)
        cacheOrder.append(stage)
        cacheBytes += Int(texture.width * texture.height * 8)
        while cacheBytes > cacheBudgetBytes, cacheOrder.count > 1 {
            let victim = cacheOrder.removeFirst()
            if let entry = cache.removeValue(forKey: victim) {
                cacheBytes -= Int(entry.texture.width * entry.texture.height * 8)
                pool.recycle(entry.texture)
            }
        }
    }

    /// Bytes one pixel occupies, for the formats a `stopBefore` probe can hand back. The row stride
    /// below is derived from this rather than assumed: `rgba16Float` is 8 B and `rgba32Float` is 16 B,
    /// so a hard-coded `width * 4` underruns the latter by half and `getBytes` reads past the buffer.
    private static func readbackBytesPerPixel(_ format: MTLPixelFormat) -> Int? {
        switch format {
        case .rgba32Float: return 16
        case .rgba16Float: return 8
        default: return nil
        }
    }

    /// 590 — read a texture the CPU can see.
    ///
    /// `getBytes` is only valid on a texture the device keeps CPU-visible. The probe path can end on
    /// the source pass or S1.5's result, and both are `.private` (`rgba32Float` / `rgba16Float`), so
    /// calling `getBytes` there is the SIGSEGV inside `AGXMetal`'s twiddle copy. Those go through a
    /// blit into a shared staging buffer first; `.shared` textures keep the direct read.
    ///
    /// The staging row stride is aligned the way `MTLBlitCommandEncoder` requires on macOS (256 B),
    /// then rows are packed tightly into the returned buffer.
    private func readTextureBytes(_ texture: MTLTexture) throws -> [UInt8] {
        guard let bytesPerPixel = Self.readbackBytesPerPixel(texture.pixelFormat) else {
            throw RenderError.executeFailed(
                "readback: unsupported pixel format \(texture.pixelFormat.rawValue)")
        }
        let w = texture.width, h = texture.height
        let tightRow = w * bytesPerPixel
        if texture.storageMode != .private {
            return Array<UInt8>(unsafeUninitializedCapacity: tightRow * h) { buffer, initializedCount in
                texture.getBytes(buffer.baseAddress!,
                                 bytesPerRow: tightRow,
                                 from: MTLRegionMake2D(0, 0, w, h),
                                 mipmapLevel: 0)
                initializedCount = tightRow * h
            }
        }
        let alignedRow = (tightRow + 255) & ~255
        guard let staging = device.makeBuffer(length: alignedRow * h, options: .storageModeShared),
              let cb = queue.makeCommandBuffer(),
              let blit = cb.makeBlitCommandEncoder() else {
            throw RenderError.commandBufferFailed
        }
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: w, height: h, depth: 1),
                  to: staging, destinationOffset: 0,
                  destinationBytesPerRow: alignedRow,
                  destinationBytesPerImage: alignedRow * h)
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        if let err = cb.error { throw RenderError.executeFailed(err.localizedDescription) }
        let source = staging.contents().assumingMemoryBound(to: UInt8.self)
        return Array<UInt8>(unsafeUninitializedCapacity: tightRow * h) { buffer, initializedCount in
            let destination = buffer.baseAddress!
            for row in 0..<h {
                memcpy(destination + row * tightRow, source + row * alignedRow, tightRow)
            }
            initializedCount = tightRow * h
        }
    }

    /// 626 — `rgba16Float` readback straight into `[Float16]`: no intermediate `[UInt8]`, no
    /// per-element `Float16(bitPattern:)` pass. The texture's bytes *are* the half-float bits.
    static func readHalfFloats(_ texture: MTLTexture) throws -> [Float16] {
        try HalfFloatReadback.read(texture)
    }

    private func readback(_ texture: MTLTexture, primaries: OutputPrimaries, bitDepth: Int) throws
        -> DisplayImage {
        let w = texture.width, h = texture.height
        switch texture.pixelFormat {
        case .rgba16Float:
            let rgba = try Self.readHalfFloats(texture)
            return DisplayImage(width: w, height: h, rgba: rgba,
                                primaries: primaries, bitDepth: bitDepth)
        case .rgba32Float:
            let bytes = try readTextureBytes(texture)
            let pixelCount = w * h * 4
            var rgba = [Float16](repeating: 0, count: pixelCount)
            bytes.withUnsafeBytes { raw in
                for i in 0..<pixelCount {
                    rgba[i] = Float16(raw.loadUnaligned(fromByteOffset: i * 4, as: Float.self))
                }
            }
            return DisplayImage(width: w, height: h, rgba: rgba,
                                primaries: primaries, bitDepth: bitDepth)
        default:
            throw RenderError.executeFailed(
                "readback: unsupported decode for pixel format \(texture.pixelFormat.rawValue)")
        }
    }

    /// The histogram's readback: half float out of a half-float texture is a **copy**, not a
    /// conversion, so it is one `getBytes` straight into `[Float16]`.
    ///
    /// `readback(_:primaries:bitDepth:)` is the general path and maps 4·w·h `UInt16`s through
    /// `Float16(bitPattern:)`; the bits are identical either way, but that map is O(n) of closure
    /// work on a buffer that is already in the right format.
    private func readSample(_ texture: MTLTexture) -> LinearSample {
        let w = texture.width, h = texture.height
        let count = w * h * 4
        // P1d — `unsafeUninitializedCapacity` instead of `repeating: 0`: `getBytes` writes every byte of
        // the buffer below, so zeroing 0.35 MB first is a memset (and a page fault) this path pays for
        // nothing, once per measured frame. `initializedCount` is only raised after the copy, so a
        // buffer that was not fully written can never be handed out as a sample.
        let rgba: [Float16] = Array(unsafeUninitializedCapacity: count) { buffer, initializedCount in
            texture.getBytes(buffer.baseAddress!,
                             bytesPerRow: w * 4 * MemoryLayout<Float16>.size,
                             from: MTLRegionMake2D(0, 0, w, h),
                             mipmapLevel: 0)
            initializedCount = count
        }
        return LinearSample(width: w, height: h, rgba: rgba)
    }

    // MARK: - S1.9 — 修复 / 克隆 (078 P0-1, 249 source space)

    /// 257 — the compile-time heal algorithm. `true` runs the heal path (`Kernels/s1_9_heal.metal`):
    /// the source's detail (scale-matched to its surroundings by 607c's detail gain) plus the
    /// destination ring's smooth boundary membrane. `false` keeps the pre-257 plane-only correction.
    /// One place, so a test can A/B the two paths through `RenderOptions.healFrequencySeparation`
    /// without a second copy of the decision.
    ///
    /// 607c — this ships **on**, and 616 keeps the frequency split while replacing its `n ≤ 2`
    /// truncated fit with the **exact harmonic membrane**: the boundary ring `d_k = bilinear(dst) −
    /// bilinear(src)` is expanded in 127 DFT harmonics (`a0`, `a_n`, `b_n`) in the `coef` buffer and
    /// evaluated as the Poisson integral's truncated Taylor series inside the disk; the heal blend is
    /// a hard edge (no 3 px feather ramp). The preserved 607c arithmetic (outside-only blurred ring,
    /// `n ≤ 2`, 3 px cap) is the `HealParamsU.d.z` / `RenderOptions.healLegacy607c` legacy arm.
    public static let healFrequencySeparation = true

    /// The spot list as the kernel reads it, in **S1 source pixels** (249).
    ///
    /// `center` is relative to the raw decoded frame (the quarter turn is *not* in it — a spot is
    /// anchored to the photograph, not to the frame the user happens to be looking at), `radius` and
    /// `sourceOffset` are short-edge units of that same frame. There is no canvas origin / frame
    /// origin term any more: the pass runs before S0, on the full decoded buffer, so a window or a
    /// zoom cannot move the disk.
    ///
    /// A canvasV1 document that has not been migrated by a session is converted here with the exact
    /// `sourceSize`; the renderer is the last place that must not guess.
    private func healSpotU(_ edit: EditModel) -> [HealSpotU] {
        let sourceShort = Double(min(max(sourceSize.width, 1), max(sourceSize.height, 1)))
        return edit.migratedHealSpots(sourceSize: sourceSize).map { spot in
            let c = SIMD2<Float>(Float(spot.center.x * Double(sourceSize.width)),
                                 Float(spot.center.y * Double(sourceSize.height)))
            let r = Float(spot.clampedRadius) * Float(sourceShort)
            // 229: red-eye is a third mode, not a second code path — it is `heal` plus the red gate
            // in `s1_9_heal_apply`. `.heal`/`.clone` keep their pre-229 mode numbers byte for byte.
            let mode: Float = spot.kind == .redeye ? 2 : (spot.mode == .clone ? 1 : 0)
            return HealSpotU(a: SIMD4(c.x, c.y, max(r, 0.5), Float(spot.feather)),
                             b: SIMD4(Float(spot.sourceOffset.x) * Float(sourceShort),
                                      Float(spot.sourceOffset.y) * Float(sourceShort),
                                      Float(spot.opacity),
                                      mode),
                             c: SIMD4(Float(spot.redThreshold), Float(spot.redSoftness), 0, 0))
        }
    }

    /// A spot's coverage in canvas pixels: `r·(1 + feather) + 1` around the centre, clamped to the
    /// canvas. `nil` when it holds no pixel (a spot entirely outside the picture).
    private struct HealBBox {
        var x: Int
        var y: Int
        var width: Int
        var height: Int
        var size: ImageSize { ImageSize(width: width, height: height) }
    }

    private func healBBox(_ spot: HealSpotU, canvas: ImageSize) -> HealBBox? {
        guard spot.a.x.isFinite, spot.a.y.isFinite, spot.a.z.isFinite, spot.a.w.isFinite else {
            return nil
        }
        let r = Double(spot.a.z)
        let half = min(r * (1 + Double(max(spot.a.w, 0))) + 1,
                        Double(canvas.width + canvas.height))
        // Clamp in Double **before** the Int conversion: a programmatic spot far outside the canvas
        // must become an empty bbox, not an overflow trap.
        let x0 = Int(min(max((Double(spot.a.x) - half).rounded(.down), 0), Double(canvas.width)))
        let y0 = Int(min(max((Double(spot.a.y) - half).rounded(.down), 0), Double(canvas.height)))
        let x1 = Int(min(max((Double(spot.a.x) + half).rounded(.up), 0), Double(canvas.width)))
        let y1 = Int(min(max((Double(spot.a.y) + half).rounded(.up), 0), Double(canvas.height)))
        guard x1 > x0, y1 > y0 else { return nil }
        return HealBBox(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// A blit of one canvas rectangle. The C2 apply path writes the input into the output once, then
    /// only each spot's bbox; the C0 path uses it to fold a scratch bbox back after each spot.
    private func blit(_ cb: MTLCommandBuffer, from: MTLTexture, to: MTLTexture,
                      x: Int, y: Int, width: Int, height: Int) throws {
        guard let b = cb.makeBlitCommandEncoder() else { throw RenderError.commandBufferFailed }
        b.copy(from: from, sourceSlice: 0, sourceLevel: 0,
               sourceOrigin: MTLOrigin(x: x, y: y, z: 0),
               sourceSize: MTLSize(width: width, height: height, depth: 1),
               to: to, destinationSlice: 0, destinationLevel: 0,
               destinationOrigin: MTLOrigin(x: x, y: y, z: 0))
        b.endEncoding()
    }

    /// `dispatchThreads`, not `dispatchThreadgroups`: a bbox is rarely a whole number of
    /// threadgroups, and a partial group's spare threads would write their prefix into a *neighbour*
    /// spot's bbox. This form has no spare threads.
    private func dispatchThreads(_ enc: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState,
                                 _ size: ImageSize) {
        let tw = pipeline.threadExecutionWidth
        let th = max(1, pipeline.maxTotalThreadsPerThreadgroup / tw)
        enc.dispatchThreads(MTLSize(width: size.width, height: size.height, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
    }

    /// S1.9 — the boundary ring, then the pixels, **on S1 source pixels** (249).
    ///
    /// The pass runs before S0: `canvas` here is the decoded buffer (`sourceSize`), not the frame
    /// canvas. Everything else (bbox dispatch, per-spot prefix, frequency separation) is the pre-249
    /// arithmetic with the canvas replaced by the source grid — a straighten or crop cannot clip the
    /// source disk any more because neither has happened yet.
    private func encodeHeal(cb: MTLCommandBuffer, into out: MTLTexture,
                            from src: MTLTexture, edit: EditModel,
                            options: RenderOptions) throws {
        let canvas = sourceSize
        let spots = healSpotU(edit)
        let boundary: Float = options.healWithoutBoundaryMatch ? 0 : 1
        let frequencyFlag = options.healFrequencySeparation ?? RenderGraph.healFrequencySeparation
        // 607c — with the frequency split off the kernel runs the **true 1792ae6a** arithmetic
        // (n ≤ 1 plane, the document feather, no detail gain), so the reverse gate measures the old
        // implementation rather than a later build wearing its name. The explicit test flag forces
        // the same path even if the compile-time default is on.
        let legacy = options.healLegacy1792 || !frequencyFlag
        let frequency = frequencyFlag && !legacy
        // 616 — the reverse gate (`HealHarmonic615.disabled`) and the explicit test flag both force
        // the preserved 607c arithmetic. A 1792 request wins: the 607c flag is off under it.
        let legacy607c = !legacy && (options.healLegacy607c || HealHarmonic615.disabled)
        var params = HealParamsU(a: SIMD4(0, 0, Float(canvas.width), Float(canvas.height)),
                                 b: SIMD4(Float(spots.count), boundary, 0, 0),
                                 c: SIMD4(0, 0, 0, 0),
                                 d: SIMD4(frequency ? 1 : 0, legacy ? 1 : 0, legacy607c ? 1 : 0, 0))
        let apply = try kernels.pipeline(file: "s1_9_heal", function: "s1_9_heal_apply")
        guard !spots.isEmpty else {
            // Not reachable through `pipeline(hasHeal:)` — a stage with no spot does not exist — but a
            // caller that asked anyway gets a **copy** rather than an uninitialised texture.
            let enc = try encoder(cb, apply, in: src, out: out)
            enc.setTexture(src, index: 2)
            enc.setTexture(src, index: 3)   // the lowpass slot is unread without frequency separation
            enc.setBytes(&params, length: MemoryLayout<HealParamsU>.stride, index: 1)
            dispatch(enc, apply, canvas)
            enc.endEncoding()
            return
        }

        let stride = MemoryLayout<HealStatU>.stride
        guard let statBuffer = device.makeBuffer(length: stride * spots.count,
                                                options: .storageModeShared) else {
            throw RenderError.commandBufferFailed
        }
        // 616 — the exact membrane's 127-harmonic coefficients: 765 floats per spot (3 channels ×
        // [a0 + 127 × (a_n, b_n)]), written by `s1_9_heal_stats` and read by the 616
        // branch of `s1_9_heal_apply`. The legacy paths never read it.
        let coefStride = 765
        let coefBytes = MemoryLayout<Float>.stride
        guard let coefBuffer = device.makeBuffer(length: coefStride * coefBytes * spots.count,
                                                options: .storageModeShared) else {
            throw RenderError.commandBufferFailed
        }
        // 1 — the boundary ring. 758: one 256-thread threadgroup per spot; 256 threads compute the
        // ring samples in parallel and thread 0 accumulates them in the original k order.
        let stats = try kernels.pipeline(file: "s1_9_heal", function: "s1_9_heal_stats")
        var spotArray = spots
        guard let e0 = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
        e0.setComputePipelineState(stats)
        e0.setTexture(src, index: 0)
        e0.setTexture(src, index: 1)
        e0.setBytes(&spotArray, length: MemoryLayout<HealSpotU>.stride * spots.count, index: 0)
        e0.setBytes(&params, length: MemoryLayout<HealParamsU>.stride, index: 1)
        e0.setBuffer(statBuffer, offset: 0, index: 2)
        e0.setBuffer(coefBuffer, offset: 0, index: 3)
        e0.dispatchThreadgroups(MTLSize(width: spots.count, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        e0.endEncoding()

        // 2 — the pixels.

        // The pre-257 dispatch, kept as the A/B reference. It is the *same* kernel and the same
        // uniform; only the origin is (0, 0) and the grid is the whole source, so the kernel's own
        // copy loop still copies every pixel no spot reaches.
        if options.healFullCanvasDispatch && !frequency {
            guard let e1 = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
            e1.setComputePipelineState(apply)
            e1.setTexture(src, index: 0)
            e1.setTexture(out, index: 1)
            e1.setTexture(src, index: 2)
            e1.setTexture(src, index: 3)
            e1.setBytes(&spotArray, length: MemoryLayout<HealSpotU>.stride * spots.count, index: 0)
            e1.setBytes(&params, length: MemoryLayout<HealParamsU>.stride, index: 1)
            e1.setBuffer(statBuffer, offset: 0, index: 2)
            e1.setBuffer(coefBuffer, offset: 0, index: 3)
            dispatch(e1, apply, canvas)
            e1.endEncoding()
            return
        }

        // Everything outside the spots is the input verbatim. 588 — `out` must have `src`'s pixel
        // format for this blit: a texture blit does not convert formats, and S1's source pass hands
        // heal an `rgba32Float` texture. When the pool handed back `rgba16Float` the copy was
        // invalid and left the whole frame outside the bboxes as uninitialised memory — the
        // user-visible 「只有修复所在的正方形是对的」 corruption.
        try blit(cb, from: src, to: out, x: 0, y: 0,
                 width: canvas.width, height: canvas.height)

        if !frequency {
            // C2 — the same prefix of spots over each bbox; `out` is the destination, `src` both the
            // target and the source (so no spot reads another's output). One encoder per spot: the
            // dispatches overwrite each other's bboxes where spots overlap, and separate encoders
            // make Metal order them (a later spot must see the earlier one's pixels).
            for (i, spot) in spots.enumerated() {
                guard let box = healBBox(spot, canvas: canvas) else { continue }
                var p = params
                p.b = SIMD4(Float(i + 1), boundary, Float(box.x), Float(box.y))
                guard let e = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
                e.setComputePipelineState(apply)
                e.setTexture(src, index: 0)
                e.setTexture(out, index: 1)
                e.setTexture(src, index: 2)
                e.setTexture(src, index: 3)
                e.setBytes(&spotArray, length: MemoryLayout<HealSpotU>.stride * spots.count, index: 0)
                e.setBytes(&p, length: MemoryLayout<HealParamsU>.stride, index: 1)
                e.setBuffer(statBuffer, offset: 0, index: 2)
                e.setBuffer(coefBuffer, offset: 0, index: 3)
                dispatchThreads(e, apply, box.size)
                e.endEncoding()
            }
            return
        }

        // C0 — spots applied in document order to the output. The apply pass reads and writes the
        // same texture (`out`) at the same pixel, so every thread only touches its own `gid` and no
        // scratch texture or per-spot bbox blit is needed.
        //
        // 607c — the low frequency is the blurred n ≤ 2 boundary harmonic computed in
        // `s1_9_heal_stats` (no second Gaussian pass); the high frequency is the source's, scaled by
        // the per-spot detail gain. Both live in the apply pass now.
        //
        // 751 — the test-only `healLegacyScratchApply` keeps the pre-751 scratch + blit path for
        // `Opt751HealInplaceTests`; the shipped default is the in-place kernel.
        if options.healLegacyScratchApply {
            let scratchTexture = try pool.obtain(canvas, format: out.pixelFormat)
            for (i, spot) in spots.enumerated() {
                guard let box = healBBox(spot, canvas: canvas) else { continue }
                var p = params
                p.b = SIMD4(1, boundary, Float(box.x), Float(box.y))

                var one = spot
                guard let e = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
                e.setComputePipelineState(apply)
                e.setTexture(out, index: 0)          // target
                e.setTexture(scratchTexture, index: 1)
                e.setTexture(src, index: 2)          // source
                e.setTexture(src, index: 3)          // the unused lowpass slot
                e.setBytes(&one, length: MemoryLayout<HealSpotU>.stride, index: 0)
                e.setBytes(&p, length: MemoryLayout<HealParamsU>.stride, index: 1)
                e.setBuffer(statBuffer, offset: i * stride, index: 2)
                e.setBuffer(coefBuffer, offset: i * coefStride * coefBytes, index: 3)
                dispatchThreads(e, apply, box.size)
                e.endEncoding()
                try blit(cb, from: scratchTexture, to: out,
                         x: box.x, y: box.y, width: box.width, height: box.height)
            }
            pool.recycle(scratchTexture)
            return
        }

        let inplace = try kernels.pipeline(file: "s1_9_heal", function: "s1_9_heal_apply_inplace")
        for (i, spot) in spots.enumerated() {
            guard let box = healBBox(spot, canvas: canvas) else { continue }
            var p = params
            p.b = SIMD4(1, boundary, Float(box.x), Float(box.y))

            var one = spot
            guard let e = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
            e.setComputePipelineState(inplace)
            e.setTexture(out, index: 0)          // read/write target
            e.setTexture(src, index: 2)          // source
            e.setTexture(src, index: 3)          // the unused lowpass slot
            e.setBytes(&one, length: MemoryLayout<HealSpotU>.stride, index: 0)
            e.setBytes(&p, length: MemoryLayout<HealParamsU>.stride, index: 1)
            e.setBuffer(statBuffer, offset: i * stride, index: 2)
            e.setBuffer(coefBuffer, offset: i * coefStride * coefBytes, index: 3)
            dispatchThreads(e, inplace, box.size)
            e.endEncoding()
        }
    }

    // MARK: encoding

    /// 346 — where S1's blacks travel switches from 073B's pure-EV instantiation to 073C's hybrid
    /// (EV + black-point level), **in kernel units**: 50.
    ///
    /// The slider reaches it at ±30 (`LightGroup.blacksKernelValue`), so 「0–30 是调整 EV」 is a fact
    /// about the dispatch: every kernel value below 50 renders through the knee, which is the pure
    /// multiplier. 50 itself is **inclusive** (`>=`), because that is the curve old ±50 rendered: 342's
    /// level blend `m = smoothstep(0.2, 1, |k|/100)` is 0.316 at |k| = 50, not 0 — only |k| ≤ 20 has
    /// the level exactly off — so "new −30 ≡ old −50" requires the hybrid instantiation at 50. The
    /// price is a small step at slider ±30 (the level joins at m(0.5) ≈ 0.32, ~1.4 codes at the
    /// bottom of the ramp), which is what the owner asked for: the first 30 units are EV, the rest
    /// carry the level, and −30 is exactly the old −50.
    ///
    /// What 129 fixed — and must stay fixed — is that the *dispatch* may not sit at a value where the
    /// kernel's own blend disagrees with it inside the range it serves; with the mapping in place the
    /// switch and the two instantiations' meeting point are both at |k| = 50 (50.01 is the first value
    /// past it).
    static let blacksLevelEntry: Double = 50

    /// The one decision `encode(.sceneLinear)` uses to pick `kHybrid`, exposed so
    /// `BlacksBoundaryTests` pins the boundary instead of copying the number.
    ///
    /// `blacks` is the **slider** number: the comparison is made in kernel units, through the one
    /// mapping, so slider ±30 is the switch (29.99 → 49.98 → knee, 30.01 → 50.02 → hybrid).
    static func sceneLinearUsesLevelEntry(blacks: Double) -> Bool {
        abs(LightGroup.blacksKernelValue(blacks)) >= blacksLevelEntry
    }

    /// 179 — the S1 entry point's **name**, as one function of the three flags that choose it.
    ///
    /// Exposed for the same reason `sceneLinearUsesLevelEntry` is: `CalibrationTests` has to be able
    /// to say "a document with all seven numbers at 0 dispatches `s1_scene_linear`, not
    /// `s1_scene_linear_cal`" without re-spelling the string table, and a table copied into a test
    /// proves nothing about the one the encoder uses.
    ///
    /// The three names below 179 are unchanged, letter for letter — a calibration-free document's
    /// wave of the pipeline is the same `MTLComputePipelineState` it has always been. 566-A §24
    /// removed the `_trim` half: the black offset is a separate source pass now, so S1 has no
    /// trim-selected instantiation left.
    static func s1EntryPoint(knee: Bool, hybrid: Bool, calibrated: Bool) -> String {
        var name: String
        switch (knee, hybrid) {
        case (false, _): name = "s1_scene_linear"
        case (true, true): name = "s1_scene_linear_hybrid"
        case (true, false): name = "s1_scene_linear_knee"
        }
        if calibrated { name += "_cal" }
        return name
    }

    private func encoder(_ cb: MTLCommandBuffer, _ pipeline: MTLComputePipelineState,
                         in src: MTLTexture, out dst: MTLTexture) throws -> MTLComputeCommandEncoder {
        guard let enc = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
        enc.setComputePipelineState(pipeline)
        enc.setTexture(src, index: 0)
        enc.setTexture(dst, index: 1)
        return enc
    }

    private func dispatch(_ enc: MTLComputeCommandEncoder, _ pipeline: MTLComputePipelineState, _ size: ImageSize) {
        let tw = pipeline.threadExecutionWidth
        let th = max(1, pipeline.maxTotalThreadsPerThreadgroup / tw)
        let threads = MTLSize(width: tw, height: th, depth: 1)
        let groups = MTLSize(width: (size.width + tw - 1) / tw,
                             height: (size.height + th - 1) / th,
                             depth: 1)
        enc.dispatchThreadgroups(groups, threadsPerThreadgroup: threads)
    }

    private func encode(_ stage: RenderStage, cb: MTLCommandBuffer, into out: MTLTexture,
                        from src: MTLTexture, edit: EditModel, plan: Plan,
                        options: RenderOptions, table: MaskTable?,
                        report: inout MaskStageReport?) throws {
        switch stage {
        case .geometry:
            // Two entry points in one shader file (see the shader header): `s0_geometry` has no
            // `× frameSize` / `÷ frameSize` round trip in it at all, so a cropped-but-not-rotated
            // document maps `uv − ½` back to `+ ½` and its pixels are byte-identical to the
            // pre-cropfix ones. The turn itself (pixel-space, the cropfix similarity) lives only in
            // `s0_geometry_rot`.
            // The choice is a *dispatch* choice, not a branch inside the kernel: `(uv−½)·f/f+½` is
            // 1 ulp away from `uv`, and having the expression in the code is enough to move the
            // pixels — exactly the lesson `s1_scene_linear` learned about its black offset.
            // 2026-10-28 (P0-10): four entry points now — the 90° turn is a second template
            // parameter, so `s0_geometry_turn` (turn, no straighten) carries no `× f / ÷ f` either.
            // A rotate press therefore never resamples: at 1:1 it is the pure-turn branch below, and
            // everywhere else the un-turn is exact coordinate arithmetic.
            let turns = edit.geometry.quarterTurns
            // 246: the straighten is folded into the keystone's composed matrix (`M = R · P`), so a
            // perspective document always takes the non-rotating instantiation — one 3×3, one
            // sample. Without a keystone the dispatch is the pre-246 table, bit for bit.
            let s0TurnsPixels = s0Rotates(edit) && edit.geometry.perspective == nil
            // 097: the four `_lens` entries are the same bodies with `HAS_LENS_WARP == true`; the
            // default entries never contain that block, so a file without three distinct planes
            // keeps the pre-097 machine code (and bytes).
            var function: String
            switch (turns != 0, s0TurnsPixels, plan.s0LensWarp) {
            case (false, false, false): function = "s0_geometry"
            case (false, true, false): function = "s0_geometry_rot"
            case (true, false, false): function = "s0_geometry_turn"
            case (true, true, false): function = "s0_geometry_turn_rot"
            case (false, false, true): function = "s0_geometry_lens"
            case (false, true, true): function = "s0_geometry_lens_rot"
            case (true, false, true): function = "s0_geometry_lens_turn"
            case (true, true, true): function = "s0_geometry_lens_turn_rot"
            }
            // 248 D — a flip is a photograph-space mirror at every angle. It is a separate
            // instantiation (`HAS_FLIP`), not a branch in the shared body, so the no-flip entries keep
            // the pre-248 machine code byte for byte.
            if edit.geometry.flipHorizontal || edit.geometry.flipVertical {
                function += "_flip"
            }
            let p = try kernels.pipeline(file: "s0_geometry", function: function)
            // The identity/pure-CA decision lives in `plan(_:_:)` (`s0Identity`/`s0PureCA`): one
            // place, so the kernel's branch and the trace cannot disagree (029).
            // 566-A §12 — when S1.5 is on, a window and the whole frame must be the *same* sampling
            // of the denoised source. The identity copy (integer texel permutation) and the general
            // map (sub-texel projection) differ by one float16 ULP, which the window contract does
            // not allow; both sides therefore take the general map whenever denoise is active.
            let denoiseOn = options.source == .edited
                && (edit.effects.nonBayerLuminanceNR != 0 || edit.effects.nonBayerColorNR != 0)
            let identity = plan.s0Identity && !denoiseOn
            // 132: a crop that extends past the photograph has to write the outside as background at
            // θ = 0 too. `g.w` was padding (0 for every document that predates this task), so the
            // kernel can carry the flag without moving any recorded byte.
            let outsideCrop = plan.crop.left < 0 || plan.crop.top < 0
                || plan.crop.right > 1 || plan.crop.bottom > 1
            // ── 246: the keystone's sampling map ────────────────────────────────────────────────
            // One composed 3×3, `canvas-normalized → turned-photo-normalized`: the perspective, the
            // straighten (about the crop's centre), the crop's own placement and the canvas' AABB
            // origin are all baked into it on the CPU (`CropMath.perspectiveCanvas`). The kernel
            // only evaluates it — no second pass, no second texture.
            let perspective = edit.geometry.perspective
            // 330 — the same one reader `plan` uses (and the same `sampling`): a canvas-spaced crop
            // is a window on the document canvas, not a warp of its own rect.
            let perspectivePixels: PerspectiveCanvas? = CropGeometry(geometry: edit.geometry,
                                                                     source: sourceSize)
                .exportPerspectiveCanvas
            let keystone = perspectivePixels.map {
                RenderGraph.matrixRows($0.sampling, flag: 1)
            } ?? RenderGraph.keystoneMatrix(nil)
            // The shader's `uv` must be the continuous canvas coordinate: `f.xy` is the extent the
            // composed matrix was normalized by, not the integer texture size (the one-pixel `ceil`
            // is padding, not a scale). With no keystone this is the old `plan.frameSize` verbatim.
            let s0Frame = perspectivePixels.map { pc in
                SIMD4<Float>(Float(pc.extent.width * plan.imageScale),
                             Float(pc.extent.height * plan.imageScale),
                             plan.frameOrigin.x, plan.frameOrigin.y)
            } ?? SIMD4<Float>(plan.frameSize.x, plan.frameSize.y,
                              plan.frameOrigin.x, plan.frameOrigin.y)
            var params = S0Params(
                a: SIMD4(Float(plan.canvas.width), Float(plan.canvas.height), plan.origin.x, plan.origin.y),
                b: SIMD4(Float(plan.content.width), Float(plan.content.height),
                         Float(sourceSize.width), Float(sourceSize.height)),
                // A perspective document's crop is already inside the composed matrix, so S0's own
                // crop affine is the identity; every pre-246 document keeps its rect.
                c: perspectivePixels != nil
                    ? SIMD4(0, 0, 1, 1)
                    : SIMD4(Float(plan.crop.left), Float(plan.crop.top),
                            Float(plan.crop.width), Float(plan.crop.height)),
                // The straighten is in `h`, so the shader's own rotation is the identity there.
                d: SIMD4(perspectivePixels != nil ? 1 : costheta(edit),
                         perspectivePixels != nil ? 0 : sintheta(edit),
                         edit.geometry.flipHorizontal ? 1 : 0, edit.geometry.flipVertical ? 1 : 0),
                // e.y: the window reaches past the frame, so the miss renders as background. Zero on
                // every in-frame render, which is why this changes no existing pixel.
                // e.z: pure-CA fast path (029) — the frame is the source pixel grid, so `px` is taken
                // directly and green stays a texel copy.
                e: SIMD4(identity ? 1 : 0, plan.backgroundOutside ? 1 : 0,
                         plan.s0PureCA ? 1 : 0, plan.s0PureTurn ? 1 : 0),
                f: s0Frame,
                // g: the two dimensionless radial ratios, then the document's quarter turn, then
                // 132's "this crop extends past the photograph" flag (0 for every document that
                // predates it). 0/0/0/0 for the CA-off, un-turned path, byte-identical.
                // 246: a keystoned canvas contains black by construction, and its out-of-photo
                // samples must be the deterministic background — the flag is on.
                g: SIMD4(Float(edit.optics.caRed), Float(edit.optics.caBlue),
                         Float(edit.geometry.quarterTurns),
                         (outsideCrop || perspectivePixels != nil) ? 1 : 0),
                lens: Self.lensMatrix(plan.s0LensWarp ? input.lensProfile : nil),
                h0: keystone.0, h1: keystone.1, h2: keystone.2)
            let enc = try encoder(cb, p, in: src, out: out)
            enc.setBytes(&params, length: MemoryLayout<S0Params>.stride, index: 0)
            // 566-A §26 — the 075 exit matrix is not here any more. It runs on the decoded source
            // (`s1_4_black_offset.metal`), before S1.5 and S0, so S0 is geometry only and samples a
            // working-primaries buffer.
            dispatch(enc, p, plan.canvas)
            enc.endEncoding()

        case .sceneLinear:
            // 073B/073C: eight entry points in one shader file, chosen on the CPU by the same
            // conditions as the key material — see the shader header for the table and for why this
            // is a *dispatch* choice rather than `if (blacks != 0)` inside one kernel (071 measured
            // that spelling moving 2980/12309 samples of the push document by an ULP).
            //
            //   · no dropper level, `blacks == whites == 0` → 019's arithmetic without any new code;
            //   · `blacks`/`whites` ≠ 0, `|k| ≤ 50`          → the end-point (knee) model, 073B;
            //   · `|k| > 50`                                 → 073C: the same toe plus the black-point
            //     level move. `k` is the **kernel** value (`LightGroup.blacksKernelValue`), and 50 is
            //     where `m` is exactly 0, so the two instantiations' level terms meet there. At 50 the
            //     level term is absent from both; the knee keeps 073B's bytes for the whole first 30
            //     slider units (**346**: the mapping puts |k| = 50 at slider ±30). The hybrid
            //     instantiation still routes the lift through `s1_toe` even at `off == 0`, which is
            //     the sole (pre-existing, kernel-side) difference at true black; see
            //     `BlacksBoundaryTests`.
            //   · 566-A §24: 071's black offset is no longer one of the choices. It is a pointwise
            //     pass on the decoded source (`s1_4_black_offset.metal`), so a document whose only
            //     red slider is 黑电平 dispatches the plain entry above.
            //
            // schema 11: there is no dropper level any more, so `kLevels` (030's affine remap) is not
            // one of the choices — `blackOffset` and the two end-point sliders are the whole travel.
            let knee = edit.light.blacks != 0 || edit.light.whites != 0
            let hybrid = knee && Self.sceneLinearUsesLevelEntry(blacks: edit.light.blacks)
            let calibration = edit.calibration
            let calUniform = calibration.uniform
            let function = Self.s1EntryPoint(knee: knee, hybrid: hybrid,
                                             calibrated: calUniform != nil)
            let p = try kernels.pipeline(file: "s1_scene_linear", function: function)
            // ── S1 is end points + exposure + highlight recovery ────────────────────────────────
            // 073B/073C: the sliders are **not** a level any more. `blacks` is a multiplicative EV at
            // the dark end (±3 EV over a 7 EV toe) for the first half of its travel, and blends a
            // black-point level move into the second half (073C, `B_LEV = 0.005` over its own 2.5 EV
            // window) so that full travel can really move the black end — down to 0 on the crush side,
            // up off the floor on the lift side. `whites` is EV (91 %) + a small level (9 %), both
            // weighted by an EV window so the mid-tones are outside the knee. The affine span
            // `(v − blk)/max(wht − blk, 1e−3)` that 019 put here is gone from the slider path — it
            // changed the slope of the whole picture, which is not what the owner asked for — and
            // survives only as 030's dropper level, where "this sample is black" *is* a level.
            //
            // 194 — the white balance is the decoder's again for the **settled** frame and S1's only
            // while the hand is moving. `whiteBalanceGain(from:to:)` is the one place that decides:
            // identity when the buffer already carries this pair (the decoder baked it), the relative
            // move when the drag is running on a buffer one settled step behind.
            let documentWhiteBalance = edit.light.whiteBalance
            let whiteBalance = self.whiteBalanceGain(from: input.whiteBalance,
                                                     to: documentWhiteBalance)
            // 195 — the matrix the drag multiplies by. The identity for a settled frame, which is why
            // `applyMatrix` below is false there and the kernel runs 194's line unchanged.
            let whiteBalanceMatrix = self.whiteBalanceMatrix(from: input.whiteBalance,
                                                             to: documentWhiteBalance)
            let applyMatrix = whiteBalanceMatrix != .identity
            let whiteBalanceIsIdentity = whiteBalance.r == 1 && whiteBalance.g == 1
                && whiteBalance.b == 1
            let identity = edit.light.exposure == 0 && edit.light.highlightRecovery <= 0
                && edit.light.blacks == 0 && edit.light.whites == 0
                // 566-A §24 — `blackOffset` is **not** here any more: the offset pass has already
                // lifted the source this stage reads, so S1's arithmetic is the identity for a
                // document whose only red move was 黑电平. Keeping it here would run the WB
                // normalisation copy for nothing and change bytes against the pre-§24 frame.
                // 143: a white balance is not the identity either (and `nil` is, by definition).
                // 195: nor is a matrix whose diagonal happens to be 1 — a tint-only move can have one,
                // and the kernel's `p.b.y` short-circuits the *whole* body, matrix included.
                && whiteBalanceIsIdentity && !applyMatrix
                // 179: a calibration is not the identity: the kernel's `p.b.y` short-circuits the whole
                // body (it is the "copy the source" flag), so a calibrated document must clear it or
                // the matrix would be skipped for exactly the documents that need it.
                && calUniform == nil
            var params = S1Params(
                a: SIMD4(edit.light.exposureGain,
                         Float(whiteBalance.r), Float(whiteBalance.g), Float(whiteBalance.b)),
                b: SIMD4(Float(min(max(edit.light.highlightRecovery, 0), 1)), identity ? 1 : 0,
                         Float(LightGroup.blacksKernelValue(edit.light.blacks)),
                         Float(edit.light.whites)),
                // The content rect travels with the levels, because a lifted black point maps the
                // matte's 0 to a positive value in *this* pass (派单 019 §3 item ①). Dispatch stays
                // the whole canvas — one guard per pixel is cheaper than a second encoder.
                c: SIMD4(plan.origin.x, plan.origin.y,
                         Float(plan.content.width), Float(plan.content.height)),
                // 566-A §24 — 071's additive trim is a source pass now; the slot is written as 0 and
                // stays in the struct so its width (and the material strings that name it) hold.
                e: SIMD4(0, Float(edit.light.exposureGain), applyMatrix ? 1 : 0, 0),
                // 195 — the calibrated rows. Identity for every frame that is not a drag, so the
                // numbers are always valid and `e.z` alone chooses the spelling.
                w0: SIMD4(Float(whiteBalanceMatrix[0, 0]), Float(whiteBalanceMatrix[0, 1]),
                          Float(whiteBalanceMatrix[0, 2]), 0),
                w1: SIMD4(Float(whiteBalanceMatrix[1, 0]), Float(whiteBalanceMatrix[1, 1]),
                          Float(whiteBalanceMatrix[1, 2]), 0),
                w2: SIMD4(Float(whiteBalanceMatrix[2, 0]), Float(whiteBalanceMatrix[2, 1]),
                          Float(whiteBalanceMatrix[2, 2]), 0))
            let enc = try encoder(cb, p, in: src, out: out)
            enc.setBytes(&params, length: MemoryLayout<S1Params>.stride, index: 0)
            // 179 — 原色校准 travels in its **own** buffer, bound only when the document actually
            // carries one. `nil` here is the whole "does not enter the uniform" requirement: a
            // document with all seven numbers at 0 has no second buffer, its kernel has no second
            // argument, and the pass it runs is 178's body verbatim.
            if let cal = calUniform {
                var calParams = CalParamsU(r0: SIMD4(Float(cal.rows.0.x), Float(cal.rows.0.y),
                                                    Float(cal.rows.0.z), 0),
                                           r1: SIMD4(Float(cal.rows.1.x), Float(cal.rows.1.y),
                                                    Float(cal.rows.1.z), 0),
                                           r2: SIMD4(Float(cal.rows.2.x), Float(cal.rows.2.y),
                                                    Float(cal.rows.2.z), 0),
                                           t: SIMD4(Float(cal.tint), 0, 0, 0))
                enc.setBytes(&calParams, length: MemoryLayout<CalParamsU>.stride, index: 1)
            }
            dispatch(enc, p, plan.canvas)
            enc.endEncoding()

        case .localApply:
            // Handled before the stage loop: it owns a cache slot that can be updated in place.
            throw RenderError.executeFailed("local stage must be encoded by encodeLocal")

        case .maskAtlas:
            // Handled before the stage loop: it writes a side texture, not the pipeline image.
            throw RenderError.executeFailed("mask atlas must be encoded by encodeAtlas")

        case .heal:
            // 249 — the repair is source-sized, so it cannot go through the generic canvas-sized
            // stage allocation. The render loop encodes it before S0 (`encodeHeal`); reaching this
            // switch means a caller asked the generic path for a stage that does not belong to it.
            throw RenderError.executeFailed("heal must be encoded by encodeHeal (S1 source grid)")

        case .film:
            guard let stock = edit.film.stock else {
                throw RenderError.executeFailed("Film stage without a stock")
            }
            let lut = try filmTables.texture(for: stock, device: device)
            let p = try kernels.pipeline(file: "film", function: "film_color")
            var toRGB = Self.primariesMatrix(from: .working, to: .sRGB)
            // The user exposure has already been applied at S1. Expose the stock
            // like FilmLab, then fold the inverse exposure into the return to
            // linear working RGB, after the optional MTF and grain operations.
            let filmGain = LightGroup.exposureGain(for: edit.film.exposure)
            let compensation = LightGroup.exposureGain(for: -edit.film.exposure)
            var fromRGB = Self.primariesMatrix(from: .sRGB, to: .working) * compensation
            let spatial = FilmSpatialScale(frameSize: plan.frameSize, format: edit.film.format,
                                           exposure: edit.film.exposure)
            let edge = spatial.equivalentEdge
            let useMTF = edit.film.mtf && edge > 384
            // FilmLab does not supply granularity measurements. Use a seeded
            // texture whose correlation length follows ISO and effective frame size.
            // The last two components are spacing (px) and amplitude (sRGB).
            let speed = Float(stock.iso) / 100
            let pitch = spatial.grainPitch(iso: stock.iso)
            let amplitude = 0.043 * pow(speed, 0.26) * Float(exp2(-0.13 * edit.film.exposure))
            let origin = plan.frameOrigin - plan.origin
            var grain = SIMD4<Float>(origin.x, origin.y, max(1, pitch),
                                     edit.film.grain ? amplitude * min(1, pitch) : 0)
            let color = useMTF ? try pool.obtain(plan.canvas) : out
            defer { if useMTF { pool.recycle(color) } }
            var controls = SIMD2<Float>(filmGain, useMTF ? 1 : 0)
            let enc = try encoder(cb, p, in: src, out: color)
            enc.setTexture(lut, index: 2)
            enc.setBytes(&toRGB, length: MemoryLayout<simd_float4x4>.stride, index: 0)
            enc.setBytes(&fromRGB, length: MemoryLayout<simd_float4x4>.stride, index: 1)
            enc.setBytes(&controls, length: MemoryLayout<SIMD2<Float>>.stride, index: 2)
            enc.setBytes(&grain, length: MemoryLayout<SIMD4<Float>>.stride, index: 3)
            dispatch(enc, p, plan.canvas)
            enc.endEncoding()
            if useMTF {
                try encodeFilmMTF(cb, stock: stock, edge: edge, grain: &grain, fromRGB: &fromRGB,
                                  plan: plan, from: color, into: out)
            }

        case .toneMap:
            // 098: contrast moved to S1.8, so this stage is one entry point again: the three region
            // lifts and the final clamp. It reads whatever the curve (or S1.8) produced.
            let p = try kernels.pipeline(file: "s2_tone_map", function: "s2_tone_map")
            let identity = edit.light.highlights == 0
                && edit.light.midtones == 0 && edit.light.shadows == 0
            // 306b: the slider → EV map and its monotonicity gate live on the CPU (`S2Regions`); the
            // kernel only weights (normalized Gaussians) and exponentiates. All three bands are EV
            // displacements now; 高光 additionally supplies the slope `k` for the difference shoulder.
            let d = S2Regions.travelEV(shadows: edit.light.shadows,
                                       midtones: edit.light.midtones,
                                       highlights: edit.light.highlights)
            var params = S2Params(
                b: SIMD4(Float(d.shadow), Float(d.mid), Float(d.high), identity ? 1 : 0),
                // The content rect, so the matte outside it is never tone-mapped (派单 008 B). The
                // dispatch stays the whole canvas: one guard per pixel is cheaper than a second
                // encoder, and the guard is what makes "shadows" leave the letterbox alone.
                c: SIMD4(plan.origin.x, plan.origin.y,
                         Float(plan.content.width), Float(plan.content.height)),
                // 306b: 高光's slope `k`. It is computed on the CPU (c solved from the tail promise);
                // the kernel only evaluates the shoulder. 320: `.y` is the picture's ceiling, in
                // linear light — the same `DisplayOptions.highlightCeiling` the tail guards read.
                d: SIMD4(Float(S2Regions.highSlope(highlights: edit.light.highlights)),
                         Float(options.display.highlightCeiling), 0, 0))
            let enc = try encoder(cb, p, in: src, out: out)
            enc.setBytes(&params, length: MemoryLayout<S2Params>.stride, index: 0)
            dispatch(enc, p, plan.canvas)
            enc.endEncoding()

        case .contrast:
            // S2.5 — 228: global contrast in the gain domain, after S2 and before S3. Encoded
            // **only** for documents whose contrast is non-zero (`hasContrastStage`), so a neutral
            // document has no pass to be neutral in.
            try encodeContrast(cb: cb, into: out, from: src, edit: edit, plan: plan,
                               options: options, table: table, atlas: atlasCache?.texture)

        case .curve:
            // S1.7 — the one curve, in the log-light domain (派单 030). It reads the scene-linear
            // buffer S1.6 (or S1) produced, unbounded and still signed, and hands S2 a value that is
            // still scene-referred: that is what lets a −12 EV shadow and a +4 EV highlight be bent
            // on one axis, which no curve after the tone map can do.
            let p = try kernels.pipeline(file: "s1_7_hdr_curve", function: "s1_7_hdr_curve")
            let tables = try hdrCurveTables(for: edit.curve)
            let axis = HDRCurve.axis
            // 061: where each curve's black point sits. `0` on every table — the shipped default and
            // every document 051 could produce — leaves the kernel's arithmetic untouched, so the
            // identity branch, the golden hashes and 018's sub-black all come out as they did.
            let blackPoints = CurveLUT.blackPoints(edit.curve)
            var params = HDRCurveParams(
                a: SIMD4(tables.isIdentity && !options.forceCurveArithmetic ? 1 : 0,
                         Float(CurveLUT.size), Float(axis.whiteU), Float(axis.hdrPerStop)),
                // The content rect, so the curve never runs on the matte (派单 008 C). Whole-canvas
                // dispatch, one guard per pixel — the same shape as S2's, so the two passes cannot
                // drift apart.
                b: SIMD4(plan.origin.x, plan.origin.y,
                         Float(plan.content.width), Float(plan.content.height)),
                c: SIMD4(tables.slopes[0], tables.slopes[1], tables.slopes[2], tables.slopes[3]),
                // The luma weights are a parameter, not a constant: changing the working space is one
                // number in `HDRCurve.lumaWeights` (which reads `ColorPrimaries`) and nothing here —
                // 075 did exactly that move and this line did not change. `.w` is
                // the identity mask (062): which of the four tables need the shaper at all. Forcing
                // the arithmetic path (the tests' `forceCurveArithmetic`) clears it, so the identity
                // really does go through the shaper.
                d: SIMD4(Float(HDRCurve.lumaWeights.r), Float(HDRCurve.lumaWeights.g),
                         Float(HDRCurve.lumaWeights.b),
                         Float(options.forceCurveArithmetic ? 0 : tables.identityMask)),
                e: SIMD4(blackPoints[0], blackPoints[1], blackPoints[2], blackPoints[3]))
            let enc = try encoder(cb, p, in: src, out: out)
            enc.setBytes(&params, length: MemoryLayout<HDRCurveParams>.stride, index: 0)
            enc.setBuffer(tables.buffer, offset: 0, index: 1)
            dispatch(enc, p, plan.canvas)
            enc.endEncoding()

        case .color:
            // 076: vibrance and saturation only — the eight bands live in S3.6 now (OKLCh). The
            // `isIdentity` flag still means "nothing to do", which is why it reads the two fields this
            // pass actually consumes rather than the whole group.
            let p = try kernels.pipeline(file: "s3_color", function: "s3_color")
            var params = ColorParams(
                a: SIMD4(Float(edit.color.vibrance), Float(edit.color.saturation),
                         edit.color.vibrance == 0 && edit.color.saturation == 0 ? 1 : 0, 0),
                b: SIMD4(plan.origin.x, plan.origin.y,
                         Float(plan.content.width), Float(plan.content.height)))
            let enc = try encoder(cb, p, in: src, out: out)
            enc.setBytes(&params, length: MemoryLayout<ColorParams>.stride, index: 0)
            dispatch(enc, p, plan.canvas)
            enc.endEncoding()

        case .bw:
            // S3.4 — 黑白 (2026-10-28, P0-4). Encoded **only** for documents whose 黑白 switch is on
            // (`RenderStage.pipeline(hasBW:)`), so a colour document's frame is the pre-S3.4 frame by
            // construction rather than by arithmetic: there is no pass to be neutral in. The mix table
            // is the HSL stage's own eight bands, with `band.mix` in `.v.x`.
            let p = try kernels.pipeline(file: "s3_4_bw", function: "s3_4_bw")
            let bands = try bwBandBuffer(for: edit.color)
            var params = BWParamsU(
                a: SIMD4(plan.origin.x, plan.origin.y,
                         Float(plan.content.width), Float(plan.content.height)),
                b: SIMD4(options.bwIndependentChannels ? 1 : 0, Float(HSLBands.mixStopsPerFull),
                         0, 0))
            let enc = try encoder(cb, p, in: src, out: out)
            enc.setBytes(&params, length: MemoryLayout<BWParamsU>.stride, index: 0)
            enc.setBuffer(bands, offset: 0, index: 1)
            dispatch(enc, p, plan.canvas)
            enc.endEncoding()

        case .hsl:
            // 076 — the eight bands, in OKLCh, on display-referred data. One buffer: eight
            // `HSLBandU`s (values + the reach towards each neighbour). The centres come from
            // `HSLBands.centresDegrees`, i.e. the same eight physical colours the wheel names,
            // measured in the space this pass computes in.
            //
            // 101 — the ninth selector (「全局」) rides the same pass but a **different instantiation**:
            // only a document with a non-zero global triplet compiles/executes the global arithmetic,
            // so every pre-101 document keeps 076's kernel byte for byte.
            let function = edit.color.hasGlobal ? "s3_6_hsl_global" : "s3_6_hsl"
            let p = try kernels.pipeline(file: "s3_6_hsl", function: function)
            let bands = try hslBandBuffer(for: edit.color)
            var params = HSLParamsU(
                a: SIMD4(plan.origin.x, plan.origin.y,
                         Float(plan.content.width), Float(plan.content.height)),
                g: SIMD4(Float(edit.color.global.hue), Float(edit.color.global.saturation),
                         Float(edit.color.global.luminance), 0))
            let enc = try encoder(cb, p, in: src, out: out)
            enc.setBytes(&params, length: MemoryLayout<HSLParamsU>.stride, index: 0)
            enc.setBuffer(bands, offset: 0, index: 1)
            dispatch(enc, p, plan.canvas)
            enc.endEncoding()

        case .pointColour:
            // 285 — 点颜色: an OKLCh platform+shoulder per swatch on display-referred data, measured
            // on the stage input. Encoded **only** when at least one swatch has a sample and a
            // non-zero adjustment (`RenderStage.pipeline`). Every swatch is uploaded, in document
            // order; the kernel evaluates all weights first, normalises by `max(1, Σw)`, then applies
            // the adjustments in order.
            let p = try kernels.pipeline(file: "s3_6b_point_colour",
                                         function: "s3_6b_point_colour")
            let allPointColours = edit.color.point?.swatches ?? []
            let pointColours = Array(allPointColours.prefix(PointColorSet.maxSwatches))
            // The shoulder cap is computed over **all** swatches (a sample-only neighbour still
            // reserves its hue), exactly like `PointColorSet.apply`.
            let shoulders = PointColorSet.effectiveHueShoulders(for: allPointColours)
            var params = PointColorParamsU(
                a: SIMD4(plan.origin.x, plan.origin.y,
                         Float(plan.content.width), Float(plan.content.height)),
                b: SIMD4(Float(pointColours.count),
                         Float(0.5 * PointColor.chromaFloor), 0, 0))
            var swatches = pointColours.enumerated().map { (index, swatch) in
                PointColorSwatchU(
                    sample: SIMD4(Float(swatch.sampleLightness), Float(swatch.sampleChroma),
                                  Float(swatch.sampleHue), swatch.isActive ? 1 : 0),
                    window: SIMD4(Float(swatch.huePlateau), Float(shoulders[index]),
                                  Float(swatch.chromaTolerance), Float(swatch.lumaPlateau)),
                    adjust: SIMD4(Float(swatch.hue), Float(swatch.saturation),
                                  Float(swatch.luminance), Float(swatch.featherScale)))
            }
            let enc = try encoder(cb, p, in: src, out: out)
            enc.setBytes(&params, length: MemoryLayout<PointColorParamsU>.stride, index: 0)
            enc.setBytes(&swatches, length: MemoryLayout<PointColorSwatchU>.stride * swatches.count,
                         index: 1)
            dispatch(enc, p, plan.canvas)
            enc.endEncoding()

        case .localColor:
            // 056 — a mask's hue/saturation, on display-referred data. Reads the pipeline image S3
            // produced and the **same atlas slice** S1.6 read (canvas coordinates, coverage from
            // S1.5), so a full-canvas mask at saturation +40 is the global slider's own arithmetic.
            guard let table, let atlas = atlasCache?.texture else {
                throw RenderError.executeFailed("local colour stage without an atlas")
            }
            let p = try kernels.pipeline(file: "s3_5_local_color", function: "s3_5_local_color")
            var params = LocalColorParamsU(
                a: SIMD4(table.colorAdjust.contains { $0.a.w > 0.5 } ? 1 : 0,
                         Int32(table.colorAdjust.count), 0, 0),
                // The content rect, so the letterbox stays exactly 0 (派单 008 C's rule, the one S2,
                // S1.7 and S3 already carry).
                b: SIMD4(plan.origin.x, plan.origin.y,
                         Float(plan.content.width), Float(plan.content.height)))
            guard let enc = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
            enc.setComputePipelineState(p)
            enc.setTexture(src, index: 0)
            enc.setTexture(atlas, index: 1)
            enc.setTexture(out, index: 2)
            enc.setBytes(&params, length: MemoryLayout<LocalColorParamsU>.stride, index: 0)
            enc.setBuffer(table.colorAdjustBuffer, offset: 0, index: 1)
            dispatch(enc, p, plan.canvas)
            enc.endEncoding()

        case .grade:
            // S3.8 — 色彩分级 (2026-10-28, P0). Encoded **only** for documents whose grade group is not
            // neutral (`RenderStage.pipeline(hasGrade:)`), so a document that never touched the card
            // renders the pre-S3.8 frame by construction rather than by arithmetic: there is no pass to
            // be neutral in. The nine numbers go up in slider units — the kernel blends them by the
            // luminance weight and converts once, exactly as `ColorGrade.effective` does on the host.
            let p = try kernels.pipeline(file: "s3_8_grade", function: "s3_8_grade")
            let wheels = edit.colorGrading.wheels
            var params = GradeParams(
                a: SIMD4(plan.origin.x, plan.origin.y,
                         Float(plan.content.width), Float(plan.content.height)),
                b: SIMD4(options.gradeGlobalWeights ? 1 : 0, 0, 0, 0),
                sh: SIMD4(Float(wheels[0].hue), Float(wheels[0].saturation),
                          Float(wheels[0].lightness), 0),
                mid: SIMD4(Float(wheels[1].hue), Float(wheels[1].saturation),
                           Float(wheels[1].lightness), 0),
                hi: SIMD4(Float(wheels[2].hue), Float(wheels[2].saturation),
                          Float(wheels[2].lightness), 0))
            let enc = try encoder(cb, p, in: src, out: out)
            enc.setBytes(&params, length: MemoryLayout<GradeParams>.stride, index: 0)
            dispatch(enc, p, plan.canvas)
            enc.endEncoding()
        case .detailFX:
            // S3.9 — 纹理 / 清晰度 (2026-10-28, P0-6). Encoded **only** for documents whose two numbers
            // are not both 0 (`RenderStage.pipeline(hasDetailFX:)`), so a neutral document's frame is
            // the pre-S3.9 frame by construction: there is no pass to be neutral in.
            //
            // The two detail operators are chained in the order the panel names them (texture →
            // clarity), each writing the next texture: texture before clarity because the fine band is
            // a subset of the mid one. 去雾 is S1.9 now (117).
            try encodeDetailFX(cb: cb, into: out, from: src, edit: edit, plan: plan, table: table,
                               ceiling: options.display.highlightCeiling)

        case .sharpen:
            // S2.9 — 自研锐化 (185). Encoded **only** when `sharpAmount > 0`
            // (`RenderStage.pipeline(hasSharpen:)`), so a document at 0 has no pass to be neutral in
            // and its frame, trace and key chain are the pre-185 ones byte for byte.
            //
            // 483 moved the pass out of the display-referred chain (S3.10) and into the **linear** one
            // (S2.9, right after S1). 513 — the tail clamp kept reading `DisplayOptions.highlightCeiling`
            // when it moved, and that is a *display-referred* top: S2's own clamp (both branches) and
            // the three display-referred tail guards (S3.7 grain / S3.8 detail / this pass before 483)
            // are where the picture's ceiling belongs. At S2.9 the bound truncated scene-linear light
            // *before* the tone map and the curve — and because the sharpen link is seeded by S1 and
            // carries no ceiling (483's key chain), a cached linear chain kept the previous ceiling's
            // clamp, so a warmed graph could never show more than the old top no matter what S2 was
            // told (`CeilingRerenderTests`: +4.0 after 2.3 came out 4.9219 = 2^2.3 while S2 ran with
            // ceil=16 and `s2` was counted as a run, not a hit). The kernel's only upper bound is now
            // the canvas' own float16 range, which no scene-linear value here can reach.
            try encodeSharpen(cb: cb, into: out, from: src, edit: edit, plan: plan,
                              ceiling: Double(Float16.greatestFiniteMagnitude))

        case .dehaze:
            // S1.9 — 117: 去雾 in the scene-linear domain. Encoded **only** when `effects.dehaze != 0`
            // (`RenderStage.pipeline(hasDehaze:)`), so a neutral document has no pass to be neutral in.
            try encodeDehaze(cb: cb, into: out, from: src, edit: edit, plan: plan, options: options)

        case .vignette:
            let p = try kernels.pipeline(file: "s3_vignette", function: "s3_vignette")
            let identity = edit.effects.vignetteAmount == 0
            var params = VignetteParams(
                a: SIMD4(Float(edit.effects.vignetteAmount), Float(edit.effects.vignetteMidpoint),
                         Float(edit.effects.vignetteFeather), 0),
                // Frame-relative, not content-relative: a vignette is a property of the photograph, so
                // a 1:1 window sees the same falloff in the same physical place as the whole frame.
                b: SIMD4(plan.frameSize.x, plan.frameSize.y, plan.frameOrigin.x, plan.frameOrigin.y),
                c: SIMD4(identity ? 1 : 0, plan.origin.x, plan.origin.y, 0))
            let enc = try encoder(cb, p, in: src, out: out)
            enc.setBytes(&params, length: MemoryLayout<VignetteParams>.stride, index: 0)
            dispatch(enc, p, plan.canvas)
            enc.endEncoding()

        case .grain:
            // S3.7 — 颗粒 (2026-10-28). Encoded **only** for documents that have grain
            // (`RenderStage.pipeline(hasGrain:)`), so a neutral document's frame is the pre-S3.7 frame
            // by construction rather than by arithmetic: there is no pass to be neutral in.
            let p = try kernels.pipeline(file: "s3_7_grain", function: "s3_7_grain")
            let identity = edit.effects.grain <= 0
            var params = GrainParams(
                a: SIMD4(Float(edit.effects.grain), Float(edit.effects.grainSize),
                         Float(edit.effects.grainRoughness),
                         Float(edit.effects.grainSeedValue)),
                // Frame-relative, exactly like S3c: a 1:1 window must show the same grain in the same
                // physical place as the whole frame, and the letterbox is never grained.
                b: SIMD4(plan.frameSize.x, plan.frameSize.y, plan.frameOrigin.x, plan.frameOrigin.y),
                // 320 — `.w` is the picture's ceiling (linear): grain may not push a pixel past the
                // top the user set, and `0` keeps the historical 4.0 for a caller that predates it.
                c: SIMD4(identity ? 1 : 0, plan.origin.x, plan.origin.y,
                         Float(options.display.highlightCeiling)))
            let enc = try encoder(cb, p, in: src, out: out)
            enc.setBytes(&params, length: MemoryLayout<GrainParams>.stride, index: 0)
            dispatch(enc, p, plan.canvas)
            enc.endEncoding()

        case .display:
            // 100: HDR export asks for the linear exit (`s4_display_linear`) — same matrix, same
            // 503 ceiling, no OETF and no headroom clamp. The default branch names `s4_display`
            // exactly as before, so the shipped path is untouched down to the pipeline function's name.
            let linear = options.display.linearOutput
            let p = try kernels.pipeline(file: "s4_display",
                                         function: linear ? "s4_display_linear" : "s4_display")
            // 075/566-A §26: the source is the **working** space, not sRGB — the source pass on the
            // decoded buffer put every number into it (the matrix used to sit at S0's exit).
            // `primariesMatrix` is exhaustive over (source, target) and returns the exact identity
            // only when the two are equal; the kernel's `p.a.x` flag mirrors that same comparison so
            // the fast path and the matrix can never disagree.
            let target = RenderGraph.outputPrimaries(options.display.primaries)
            let matrix = RenderGraph.primariesMatrix(from: ColorPrimaries.working, to: target)
            // 503 — `.z` is the picture's ceiling (linear), applied by **both** exits after the
            // matrix: 320's clamp at the end of S2 is a mid-chain clip, and every stage between S2
            // and here (对比度 / 饱和度 / 分级 / 清晰度 / 颗粒) can put a pixel back over it. `0` means
            // "caller predates 503" and leaves the historical behaviour; a real ceiling is `2^0 = 1`
            // at the lowest (`HighlightCeiling.evRange`), so the sentinel is unambiguous.
            //
            // 544 — `.w` is the presentation-exit flag: a **canvas** frame that is going to a
            // drawable (`wantsPixels == false`) leaves the panel's headroom to `present.metal`, so
            // its texture is independent of the live display reading. A file export, a thumbnail and
            // a measurement still clamp here (`headroom = 1` is the historical hard clip).
            let presentationExit = options.canvas != nil && !options.wantsPixels
            var params = DisplayParams(m: matrix,
                                       a: SIMD4(ColorPrimaries.working == target ? 1 : 0,
                                                Float(options.display.headroom),
                                                Float(options.display.highlightCeiling),
                                                presentationExit ? 1 : 0))
            let enc = try encoder(cb, p, in: src, out: out)
            enc.setBytes(&params, length: MemoryLayout<DisplayParams>.stride, index: 0)
            dispatch(enc, p, plan.canvas)
            enc.endEncoding()
        }
    }

    private func encodeFilmMTF(_ cb: MTLCommandBuffer, stock: FilmStock, edge: Float,
                               grain: inout SIMD4<Float>, fromRGB: inout simd_float4x4,
                               plan: Plan, from color: MTLTexture, into out: MTLTexture) throws {
        let filter = try FilmMTF.load(stock: stock, edge: edge)
        // The fitted low-frequency term and centre tap become ill-conditioned
        // on thumbnails. Crossfade the combined operator from identity.
        let t = min(1, max(0, (edge - 384) / 128))
        let strength = t * t * (3 - 2 * t)
        var kernel = filter.kernel
        if strength < 1 {
            for i in kernel.indices { kernel[i] *= strength }
            kernel[kernel.count / 2] += SIMD4<Float>(repeating: 1 - strength)
        }
        let rect = plan.drawnRect
        var bounds = SIMD4<Int32>(Int32(rect.x), Int32(rect.y),
                                  Int32(max(1, rect.width)), Int32(max(1, rect.height)))
        let size = ImageSize(width: max(1, (rect.width + 3) / 4), height: max(1, (rect.height + 3) / 4))
        let low = try scratch("film-low", width: size.width, height: size.height, format: .rgba16Float)
        let tmp = try scratch("film-blur", width: size.width, height: size.height, format: .rgba16Float)
        let down = try kernels.pipeline(file: "film", function: "film_downsample")
        let reduce = try encoder(cb, down, in: color, out: low)
        reduce.setBytes(&bounds, length: MemoryLayout<SIMD4<Int32>>.stride, index: 0)
        dispatch(reduce, down, size)
        reduce.endEncoding()

        // Quarter-scale low frequency compensation from mtf.py. Normalize in
        // Float before either pass so the high and low terms sum to unity.
        let sigma = max(0.1, 2.85 * min(edge, FilmMTF.maximumEdge) / 2160)
        let radius = Int(ceil(4 * sigma))
        let weights = (0...radius).map { x -> Float in
            let t = Float(x) / sigma
            return exp(-0.5 * t * t)
        }
        let sum = 2 * weights.reduce(0, +) - weights[0]
        let gaussian = weights.map { $0 / sum }
        let blur = try kernels.pipeline(file: "film", function: "film_blur")
        for horizontal in [true, false] {
            let enc = try encoder(cb, blur, in: horizontal ? low : tmp, out: horizontal ? tmp : low)
            var axis = SIMD2<Int32>(horizontal ? 1 : 0, Int32(radius))
            enc.setBytes(&axis, length: MemoryLayout<SIMD2<Int32>>.stride, index: 0)
            gaussian.withUnsafeBytes { enc.setBytes($0.baseAddress!, length: $0.count, index: 1) }
            dispatch(enc, blur, size)
            enc.endEncoding()
        }

        let taps = kernel.withUnsafeBytes { ptr in
            device.makeBuffer(bytes: ptr.baseAddress!, length: ptr.count, options: .storageModeShared)
        }
        guard let taps else { throw RenderError.allocationFailed("film MTF taps") }
        let apply = try kernels.pipeline(file: "film", function: "film_mtf")
        let enc = try encoder(cb, apply, in: color, out: out)
        var wide = filter.wide * strength
        wide.w = Float(filter.radius)
        enc.setTexture(low, index: 2)
        enc.setBuffer(taps, offset: 0, index: 0)
        enc.setBytes(&bounds, length: MemoryLayout<SIMD4<Int32>>.stride, index: 1)
        enc.setBytes(&wide, length: MemoryLayout<SIMD4<Float>>.stride, index: 2)
        enc.setBytes(&fromRGB, length: MemoryLayout<simd_float4x4>.stride, index: 3)
        enc.setBytes(&grain, length: MemoryLayout<SIMD4<Float>>.stride, index: 4)
        // 16×16 output tile with up to 9 neighbouring texels on all sides.
        let groups = MTLSize(width: (plan.canvas.width + 15) / 16,
                             height: (plan.canvas.height + 15) / 16, depth: 1)
        enc.dispatchThreadgroups(groups, threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        enc.endEncoding()
    }

    // MARK: - S2.5 contrast (228; 098's file, display-referred)
    //
    // 228 — global contrast is **one power curve in the gain domain**, after the tone map and before
    // S3. The stage exists only when the global slider or a mask's contrast is non-zero
    // (`hasContrastStage`), so a neutral document has no pass to be neutral in.
    //
    // 159 ran a multiscale, edge-aware decomposition here. That is the **local** operator the owner
    // asked to leave: it competes with 清晰度/细节, and a smooth EV ramp has no residual to act on. The
    // replacement is the old global bend (`ContrastCurve.swift`'s linear-light power lineage), with
    // the arithmetic moved into the gain domain:
    //
    //     Y    = dot(max(rgb, 0), Rec2020 weights)          // display linear, unbounded above
    //     G    = log2(Y / exposureGain)                      // unexposed display EV
    //     G′   = P + γ·(G − P)                               // P = log2(0.18), γ = 2^(c/100·travel)
    //     gain = 2^(G′ − G)                                  // one scalar for R/G/B
    //
    // The constants live in `GlobalContrast` and travel in `ContrastParams.a`; this file has no copy
    // of them. There is no upper clamp, so the HDR segment is expanded by the same curve as the SDR
    // segment (228 §2.2), and the exposure division is what keeps E × C commutative.
    //
    // 187's whole-picture coefficient maps (pack → box → coeff, the proxy prefix, and their cache)
    // are **deleted with the decomposition**: the global curve is a per-pixel function of that pixel's
    // own luma, so there is no statistic to build and no 4.10 Mpx cold path to amortise. The two
    // counters `contrastMapBuilds`/`contrastMapHits` and `ContrastGlobalStatsTests` went with them.

    /// The stage: one full-resolution pass. Global contrast is `maskCount == 0`; a document whose
    /// masks carry contrast binds the atlas and runs the same gain body once per mask, mixed by
    /// coverage. A full-canvas mask therefore equals the global slider by construction (079 B1).
    private func encodeContrast(cb: MTLCommandBuffer, into out: MTLTexture,
                                from src: MTLTexture, edit: EditModel, plan: Plan,
                                options: RenderOptions,
                                table: MaskTable?, atlas: MTLTexture?) throws {
        let w = plan.canvas.width, h = plan.canvas.height
        let lw = ColorPrimaries.working.luminanceWeights

        var params = ContrastParamsU(
            a: SIMD4(Float(edit.light.contrast), Float(GlobalContrast.pivot),
                     Float(edit.light.exposureGain), Float(GlobalContrast.travelEV)),
            luma: SIMD4(Float(lw.x), Float(lw.y), Float(lw.z), 0),
            rect: SIMD4(plan.origin.x, plan.origin.y,
                        Float(plan.content.width), Float(plan.content.height)),
            d: SIMD4(Int32(w), Int32(h), 0, 0))

        let apply = try kernels.pipeline(file: "s1_8_contrast",
                                         function: "s1_8_g_contrast_apply_masked")
        guard let e = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
        e.setComputePipelineState(apply)
        e.setTexture(src, index: 0)
        e.setTexture(out, index: 1)
        if let table, let atlas {
            params.d.z = Int32(table.adjust.count)
            e.setTexture(atlas, index: 2)
            e.setBuffer(table.adjustBuffer, offset: 0, index: 1)
        } else {
            params.d.z = 0
            e.setTexture(try contrastDummyAtlas(), index: 2)
            e.setBuffer(try contrastDummyAdjust(), offset: 0, index: 1)
        }
        e.setBytes(&params, length: MemoryLayout<ContrastParamsU>.stride, index: 0)
        dispatch(e, apply, plan.canvas)
        e.endEncoding()
    }

    /// The cropped picture's own pixel size, in picture pixels: the exact expression `plan(_:_:)`
    /// uses for its crop (`CropMath.frameSize` of the oriented source, after the keystone). Kept as a
    /// private helper because the dehaze statistics proxy is derived from the **document**, not from
    /// the caller's frame. (Until 228 the contrast stage's proxy used it too; that proxy is gone.)
    private func contrastPicture(_ edit: EditModel) -> ImageSize {
        let crop = edit.geometry.renderCrop(source: sourceSize)
        let oriented = edit.geometry.orientedSource(sourceSize)
        return CropMath.frameSize(crop, in: oriented, allowsOutsideSource: true,
                                  perspective: edit.geometry.perspective)
    }

    // MARK: - 160 — the dehaze statistics cache

    /// One `DehazeStatsCache` entry: the canonical 512-long-edge proxy's four measured fields,
    /// keyed by the upstream stage key through the curve. The dehaze amount is deliberately not part
    /// of it — the constants are facts about the picture, and a slider drag must hit this entry.
    private struct DehazeStatsEntry {
        var key: String
        var proxyW: Int
        var proxyH: Int
        var qW: Int
        var qH: Int
    }
    private var dehazeStats: DehazeStatsEntry?
    /// The measured textures, kept by reference (not by `scratch` label) so a label-cache eviction
    /// cannot turn a hit into an uninitialised texture.
    private var dehazeStatsTextures: (veil: MTLTexture, dark: MTLTexture,
                                      airlight: MTLTexture, limited: MTLTexture)?
    /// Proxy statistics builds. A counter, not a log line: S5/S6 are claims about *not recomputing*
    /// on a hot frame / a different scale / the export, and this is what makes that checkable.
    public private(set) var dehazeStatsBuilds = 0
    /// Frames that reused an already-measured proxy (the hot-frame, cross-scale and export path).
    public private(set) var dehazeStatsHits = 0

    /// A 1×1 array texture and a zeroed descriptor buffer for the global-only contrast dispatch.
    /// The kernel's masked entry point declares both arguments; an empty mask list never reads
    /// them, but Metal validation still wants a binding. Cached: this is per-graph, not per-frame.
    private var contrastDummy: (atlas: MTLTexture, adjust: MTLBuffer)?

    private func contrastDummyAtlas() throws -> MTLTexture {
        if let d = contrastDummy { return d.atlas }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float,
                                                           width: 1, height: 1, mipmapped: false)
        desc.textureType = .type2DArray
        desc.arrayLength = 1
        desc.usage = [.shaderRead]
        desc.storageMode = .private
        guard let tex = device.makeTexture(descriptor: desc),
              let buf = device.makeBuffer(length: 64, options: .storageModePrivate) else {
            throw RenderError.commandBufferFailed
        }
        contrastDummy = (tex, buf)
        return tex
    }

    private func contrastDummyAdjust() throws -> MTLBuffer {
        if let d = contrastDummy { return d.adjust }
        _ = try contrastDummyAtlas()
        guard let d = contrastDummy else { throw RenderError.commandBufferFailed }
        return d.adjust
    }

    // MARK: - S3.9 纹理 / 清晰度 (2026-10-28, P0-6; 117 split 去雾 out)
    //
    // The statistics block. `4` is not a knob: at 4×4 averaging a 2…8 px pattern is gone from the
    // regression while a step edge is not, which is the whole reason the guided filter's gate follows
    // *structure* and not merely variance. It also makes the two chains a sixteenth of the frame
    // instead of two full ones.
    private static let detailFXBlock = 4

    /// 171 — the bilateral grid's cell edge (pixels per grid texel) and z-axis resolution (luma bins).
    private static let denoiseCell = 8
    private static let denoiseZBins = 40

    /// 365 — the **linear-domain** prototype's grid. Same 8 px cell / 40 z bins the ticket names;
    /// `eps = 2^-16` is the log2 floor and the slice's noise model clamps a correction to 3σ.
    private static let linearDenoiseCell = 8
    private static let linearDenoiseZBins = 40
    private static let linearDenoiseEps: Float = 1.0 / 65536.0
    private static let linearDenoiseLogLo: Float = -16
    private static let linearDenoiseLogHi: Float = 4

    /// 365 — the hidden linear-domain prototype: noise model → splat → blur → slice.
    ///
    /// Four passes on the working-space, scene-linear buffer S1.6 produced. The model's 1×1 texture
    /// is the only hand-off between the estimate and the slice; the two 40-layer grids are
    /// `rgba16f` because a 60 Mpx frame at 8 px cells is already 301 MB each at that size.
    private func encodeLinearDenoise(cb: MTLCommandBuffer, into out: MTLTexture,
                                     from src: MTLTexture, edit: EditModel,
                                     plan: Plan) throws {
        let w = plan.canvas.width, h = plan.canvas.height
        let cell = RenderGraph.linearDenoiseCell
        let zBins = RenderGraph.linearDenoiseZBins
        let gW = max(1, (w + cell - 1) / cell)
        let gH = max(1, (h + cell - 1) / cell)

        var p = S1_65ParamsU(
            canvas: SIMD4(Int32(w), Int32(h), Int32(cell), Int32(zBins)),
            grid: SIMD4(Int32(gW), Int32(gH), 0, 0),
            n: SIMD4(Float(min(max(edit.linearDenoiseLuma, 0), 1)),
                     RenderGraph.linearDenoiseEps,
                     RenderGraph.linearDenoiseLogLo,
                     RenderGraph.linearDenoiseLogHi),
            fit: .zero)

        let model = try scratch("s1.65-nr-model", width: 1, height: 1, format: .rgba32Float)
        let gridA = try scratch3D("s1.65-nr-grid-a", width: gW, height: gH, depth: zBins,
                                  format: .rgba16Float)
        let gridB = try scratch3D("s1.65-nr-grid-b", width: gW, height: gH, depth: zBins,
                                  format: .rgba16Float)

        // P0 — the full-frame σ² = a·I + b fit, and the entry-clamp census.
        let fit = try kernels.pipeline(file: "s1_65_denoise", function: "s1_65_noise_model")
        guard let e0 = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
        e0.setComputePipelineState(fit)
        e0.setTexture(src, index: 0)
        e0.setTexture(model, index: 1)
        e0.setBytes(&p, length: MemoryLayout<S1_65ParamsU>.stride, index: 0)
        e0.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        e0.endEncoding()

        // P1 — splat into the log2-z grid (the z five-tap is in the same threadgroup).
        let splat = try kernels.pipeline(file: "s1_65_denoise", function: "s1_65_splat")
        guard let e1 = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
        e1.setComputePipelineState(splat)
        e1.setTexture(src, index: 0)
        e1.setTexture(model, index: 1)
        e1.setTexture(gridA, index: 2)
        e1.setBytes(&p, length: MemoryLayout<S1_65ParamsU>.stride, index: 0)
        e1.dispatchThreadgroups(MTLSize(width: gW, height: gH, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: cell, height: cell, depth: 1))
        e1.endEncoding()

        // P2 — x and y five-taps in one tiled pass.
        let blur = try kernels.pipeline(file: "s1_65_denoise", function: "s1_65_blur_xy")
        guard let e2 = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
        e2.setComputePipelineState(blur)
        e2.setTexture(gridA, index: 0)
        e2.setTexture(gridB, index: 1)
        e2.setBytes(&p, length: MemoryLayout<S1_65ParamsU>.stride, index: 0)
        e2.dispatchThreadgroups(MTLSize(width: (gW + 15) / 16, height: (gH + 15) / 16,
                                        depth: zBins),
                                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        e2.endEncoding()

        // P3 — slice back to full resolution and apply one log-domain gain per pixel.
        let apply = try kernels.pipeline(file: "s1_65_denoise", function: "s1_65_apply")
        guard let e3 = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
        e3.setComputePipelineState(apply)
        e3.setTexture(src, index: 0)
        e3.setTexture(model, index: 1)
        e3.setTexture(gridB, index: 2)
        e3.setTexture(out, index: 3)
        e3.setBytes(&p, length: MemoryLayout<S1_65ParamsU>.stride, index: 0)
        dispatch(e3, apply, plan.canvas)
        e3.endEncoding()
    }

    /// The stage: up to two chains, in the panel's order (纹理 → 清晰度).
    ///
    /// Each chain reads the previous chain's texture, so only the first sees `src` and only the last
    /// writes `out`. A document with one number set pays one chain, not two. 去雾 is S1.9 now.
    private func encodeDetailFX(cb: MTLCommandBuffer, into out: MTLTexture,
                                from src: MTLTexture, edit: EditModel, plan: Plan,
                                table: MaskTable?, ceiling: Double) throws {
        let w = plan.canvas.width, h = plan.canvas.height
        let q = RenderGraph.detailFXBlock
        let qW = max(1, (w + q - 1) / q), qH = max(1, (h + q - 1) / q)

        // Radii are **frame fractions**, not canvas pixels: a 1:1 window, a fit preview and an export
        // must show the same band in the same physical place (S3c's and S3.7's rule). Expressed in the
        // 1/q domain, where the filter actually runs, with a floor of one texel so the chain always has
        // a window and a cap so a 60 Mpx export cannot ask for a radius the band has no use for.
        let frameShort = Double(min(plan.frameSize.x, plan.frameSize.y))
        func radiusQ(_ fraction: Double, cap capQ: Int32) -> Int32 {
            let texels = (fraction * frameShort / Double(q)).rounded()
            return min(max(Int32(texels), 1), capQ)
        }
        let textureRadius = radiusQ(0.0015, cap: 4)      // ≈ 4 px at a 2731 px frame
        let clarityRadius = radiusQ(0.02, cap: 24)       // ≈ 55 px at a 2731 px frame

        let textureAmount = Float(edit.effects.texture) / 100
        let clarityAmount = Float(edit.effects.clarity) / 100

        // 181 — the masks that carry a local 纹理/锐化, compacted, with their atlas slices. An empty
        // list is the identity: no loop, no atlas read, the pre-181 uniform **and** frame.
        let localDetail = table?.detailAdjust.filter { $0.a.w > 0.5 } ?? []
        let hasLocalDetail = !localDetail.isEmpty

        var params = DetailFXParamsU(
            a: SIMD4(textureAmount, clarityAmount, 0, 0),
            luma: SIMD4(0.2126, 0.7152, 0.0722, 0),
            // 320 — `.z` is the picture's ceiling (linear); the stage's apply pass clamps its
            // output to it instead of the old literal 4.0.
            d: SIMD4(0.0, 0, Float(ceiling), 0),
            // The gate's knee, in **luma per 1/q texel**: a 0.44 step is 0.11 per 4 px texel, a 0.1
            // step is 0.025, a sky gradient over 100 px is 0.001. 0.015…0.06 therefore passes every
            // gradual transition and stops every step — which is where an unsharp mask draws its halo.
            e: SIMD4(0.015, 0.06, 0, 0),
            b: SIMD4(Int32(w), Int32(h), Int32(q), 0),
            c: SIMD4(Int32(qW), Int32(qH), 32, 0),
            // 553 — `.z` is the headroom the grid's luma axis is normalised by. It is the picture's
            // 320 ceiling, not `options.display.headroom`: the ceiling is already key material (it
            // reaches this stage through the tone-map link, 323), while the panel's headroom is a
            // display property that would let a cached grid cross headrooms.
            // 566-A — the two denoise slots are retired: the scene-linear S1.5 GMW pass owns them
            // now. `.z` is still the picture's ceiling, read by the apply pass.
            f: SIMD4(0, 0, Float(ceiling), 0),
            // The content rect, not the canvas: a mask's detail stops at the picture's edge exactly
            // where S2/S3/S3.5 stop (派单 008 C's rule).
            g: SIMD4(hasLocalDetail ? Int32(localDetail.count) : 0,
                     Int32(plan.origin.x), Int32(plan.origin.y), 0),
            h: SIMD4(Int32(plan.content.width), Int32(plan.content.height), 0, 0))

        // 181 — a **local** 纹理 needs the same band the global control reads (it *is* the same
        // operator), even when the global amount is 0: the coefficient map must exist. A local
        // **锐化** does not — it runs on its own 1 px 3×3 window from the source (`LocalSharpWindow`) —
        // so a sharpen-only drag does not pay for the band chain.
        let needsTextureBand = localDetail.contains { $0.a.x != 0 }
        // …and a local **锐化** needs `pack` for its clip window (the block range), even though its
        // base is its own 1 px 3×3.
        let needsDetailWindow = localDetail.contains { $0.a.y > 0 }
        let bandsActive = textureAmount != 0 || clarityAmount != 0 || needsTextureBand
            || needsDetailWindow
        // 566-A — the joint-bilateral NR branch used to live here (its three `s3_9_denoise`
        // entries: σ, splat, blur). It is retired; the scene-linear S1.5 GMW pass replaces it, and
        // `Kernels/s3_9_denoise.metal` is kept only because the file is untouched by this ticket.
        // The texture/clarity bands below are unchanged.
        var current = src

        // 2 + 3. 纹理 / 清晰度 — the same guided-filter chain, two bands, **one** full-resolution
        // apply. One statistics pack (the 4×4 block means), one separable box per band (the two
        // radii differ), one coefficient map per band, then a single apply that adds both residuals.
        // Splitting the apply in two would read the frame a second time for nothing — measured at
        // 4.10 Mpx, that second read was ~1.2 ms of the frame.
        // 181 — a **local** 锐化 has no band chain of its own (it runs on a 1 px 3×3 window inside the
        // apply), so the apply pass must be encoded for it even when every global amount is 0.
        if bandsActive || hasLocalDetail {
            params.a.x = textureAmount
            // Full deflection is 0.8 × the residual, not 1.0: at 1.0 the additive boost shifts the
            // frame's mean by ~1.1 % (measured on the fixture's dark/bright step), which is a
            // brightness change on a control that promises none. 0.8 keeps the +100 high-pass gain at
            // ~+67 % (the acceptance asks for +30 %) and the mean inside 1 %.
            params.a.y = clarityAmount * 0.8
            try detailFXBands(cb: cb, from: current, into: out, params: &params, qW: qW, qH: qH,
                              textureRadius: textureRadius, clarityRadius: clarityRadius,
                              needsTextureBand: needsTextureBand,
                              needsDetailWindow: needsDetailWindow,
                              atlas: hasLocalDetail ? atlasCache?.texture : nil,
                              detail: localDetail,
                              detailBuffer: hasLocalDetail ? table?.detailAdjustBuffer : nil)
            current = out
        }

        // No amount was non-zero: the pipeline would not have encoded this stage at all, but a caller
        // that asked for it anyway gets a copy rather than an uninitialised texture.
        if current === src {
            guard let blit = cb.makeBlitCommandEncoder() else { throw RenderError.commandBufferFailed }
            blit.copy(from: src, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: w, height: h, depth: 1),
                      to: out, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
        }
    }

    /// The two guided bands: one pack, one box pair + one coefficient map per **active** band, one
    /// apply.
    ///
    /// Statistics are `rgba32Float` (a half-float `mean II` cannot resolve the 1e-4 variance a texture
    /// has — the gate would be quantisation noise); the coefficient maps are `rgba16Float` because they
    /// are the textures the apply pass **samples linearly**, and Metal does not filter 32-bit formats.
    ///
    /// ε is per band (`p.d.x`), and so is the radius (`p.b.w`); the gradient gate (`p.e`) is shared,
    /// because "a step edge" is the same test at both scales.
    private func detailFXBands(cb: MTLCommandBuffer, from source: MTLTexture, into destination: MTLTexture,
                               params: inout DetailFXParamsU, qW: Int, qH: Int,
                               textureRadius: Int32, clarityRadius: Int32,
                               needsTextureBand: Bool, needsDetailWindow: Bool,
                               atlas: MTLTexture?, detail: [MaskDetailU],
                               detailBuffer: MTLBuffer?) throws {
        let base = try scratch("detailfx-stats", width: qW, height: qH, format: .rgba32Float)
        // 181 — the clip window of a local 锐化 (`S3_9_LOCAL_ALLOWANCE_CODES`): the picture's own
        // block range, rgba16Float because it is *sampled* linearly and Metal does not filter 32-bit
        // formats.
        let bounds = try scratch("detailfx-bounds", width: qW, height: qH, format: .rgba16Float)
        let tmp = try scratch("detailfx-stats-tmp", width: qW, height: qH, format: .rgba32Float)

        // `pack` also produces the block range a local 锐化 is clipped to, so it runs for a
        // sharpen-only drag as well (`needsDetailWindow`) — without it the clip window would be an
        // uninitialised texture and the "2 codes" bound would be a bound on garbage.
        let hasBands = params.a.x != 0 || params.a.y != 0 || needsTextureBand || needsDetailWindow
        let pack = try kernels.pipeline(file: "s3_8_detail_fx", function: "s3_8_guide_pack")
        var coeffTex: MTLTexture?
        var coeffCla: MTLTexture?
        // 171 — a denoise-only drag has no guided band at all: no pack, no box pair, no coefficient
        // map. It used to pay the whole band chain for nothing (the pack is at 1/q resolution but it
        // is still a full-frame read).
        if hasBands {
            let e0 = try encoder(cb, pack, in: source, out: base)
            e0.setTexture(bounds, index: 2)
            e0.setBytes(&params, length: MemoryLayout<DetailFXParamsU>.stride, index: 0)
            dispatch(e0, pack, ImageSize(width: qW, height: qH))
            e0.endEncoding()
        }

        // band 0 = 纹理 (small radius, ε = 4e-3), band 1 = 清晰度 (mid radius, ε = 1e-2).
        for band in [0, 1] {
            let active: Bool
            switch band {
            case 0: active = params.a.x != 0 || needsTextureBand
            default: active = params.a.y != 0
            }
            if !active { continue }
            let stats = try scratch("detailfx-stats-\(band)", width: qW, height: qH,
                                    format: .rgba32Float)
            params.b.w = band == 0 ? textureRadius : clarityRadius
            params.d.x = band == 0 ? 0.004 : 0.01
            try detailFXBox(cb: cb, from: base, tmp: tmp, to: stats, params: &params, qW: qW, qH: qH,
                            horizontal: "s3_8_guide_box_h", vertical: "s3_8_guide_box_v")

            let coeff = try scratch("detailfx-coeff-\(band)", width: qW, height: qH,
                                    format: .rgba16Float)
            let cp = try kernels.pipeline(file: "s3_8_detail_fx", function: "s3_8_guide_coeff")
            let e1 = try encoder(cb, cp, in: stats, out: coeff)
            e1.setBytes(&params, length: MemoryLayout<DetailFXParamsU>.stride, index: 0)
            dispatch(e1, cp, ImageSize(width: qW, height: qH))
            e1.endEncoding()
            switch band {
            case 0: coeffTex = coeff
            default: coeffCla = coeff
            }
        }

        let apply = try kernels.pipeline(file: "s3_8_detail_fx", function: "s3_8_guide_apply")
        // A chroma-only drag has no coefficient map at all; the source is a valid sampleable texture
        // and every amount that would read it is 0, so it is the honest inert binding.
        let fallback = coeffTex ?? coeffCla ?? source
        guard let enc = cb.makeComputeCommandEncoder() else {
            throw RenderError.commandBufferFailed
        }
        enc.setComputePipelineState(apply)
        enc.setTexture(source, index: 0)
        enc.setTexture(coeffTex ?? fallback, index: 1)
        enc.setTexture(coeffCla ?? fallback, index: 2)
        enc.setTexture(destination, index: 3)
        // 566-A — the NR grid/σ bindings (indices 5/6) are gone; the kernel's `p.f.xy` weights are
        // always 0 now, so the dead arguments are never dereferenced.
        enc.setTexture(try denoiseDummy3D(), index: 5)
        enc.setTexture(try denoiseDummy2D(), index: 6)
        // 181 — the atlas. When no mask carries a local value the kernel's loop does not exist, but
        // Metal still wants a legal binding: a 1×1 array stands in for the atlas the way
        // `denoiseDummy2D` stands in for σ.
        if let atlas {
            enc.setTexture(atlas, index: 4)
        } else {
            enc.setTexture(try detailFXAtlasDummy(), index: 4)
        }
        enc.setTexture(bounds, index: 7)
        var detailDummy = MaskDetailU(a: .zero, b: .zero)
        if let detailBuffer {
            enc.setBuffer(detailBuffer, offset: 0, index: 1)
        } else {
            enc.setBytes(&detailDummy, length: MemoryLayout<MaskDetailU>.stride, index: 1)
        }
        enc.setBytes(&params, length: MemoryLayout<DetailFXParamsU>.stride, index: 0)
        dispatch(enc, apply, ImageSize(width: Int(params.b.x), height: Int(params.b.y)))
        enc.endEncoding()
    }

    /// The separable box mean of the statistics: `from → tmp → to`.
    private func detailFXBox(cb: MTLCommandBuffer, from: MTLTexture, tmp: MTLTexture, to: MTLTexture,
                             params: inout DetailFXParamsU, qW: Int, qH: Int,
                             horizontal: String, vertical: String) throws {
        let h = try kernels.pipeline(file: "s3_8_detail_fx", function: horizontal)
        guard let e0 = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
        e0.setComputePipelineState(h)
        e0.setTexture(from, index: 0)
        e0.setTexture(tmp, index: 1)
        e0.setBytes(&params, length: MemoryLayout<DetailFXParamsU>.stride, index: 0)
        dispatchSegments(e0, qW: qW, qH: qH)
        e0.endEncoding()

        let v = try kernels.pipeline(file: "s3_8_detail_fx", function: vertical)
        guard let e1 = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
        e1.setComputePipelineState(v)
        e1.setTexture(tmp, index: 0)
        e1.setTexture(to, index: 1)
        e1.setBytes(&params, length: MemoryLayout<DetailFXParamsU>.stride, index: 0)
        dispatchSegments(e1, qW: qW, qH: qH)
        e1.endEncoding()
    }

    // MARK: - S3.10 自研锐化 (185)
    //
    // Five encodes, of which two are conditional on 细节:
    //
    //   · `s3_10_sharpen_pack`   — one texel per 4×4 block: (lo, hi) of the luma. The limiter's window.
    //   · `s3_10_sharpen_luma`   — the luma plane, once. Every blur tap after this is one 32-bit read.
    //   · `s3_10_sharpen_blur_h` — both scales in one dispatch (the taps are shared).
    //   · `s3_10_sharpen_blur_v` — both scales, vertically.
    //   · `s3_10_sharpen_apply`  — the USM, the mask (from the wide plane's gradient) and the limiter.
    //
    // A 细节 of 0 skips the fine plane's accumulation entirely (the kernel's `p.b.w` guard): the band's
    // weight is exactly zero, so the numbers would be thrown away.
    //
    // 191 — everything spatial below is a **document** number (the picture's own pixel grid) and is
    // converted here, once, into the canvas the kernel runs on. `plan.imageScale` is the conversion
    // (`1` at 1:1, `0.293` for the fit preview of a 4 MP portrait), so the same document sharpens the
    // same physical detail at every zoom instead of 3.45× harder when fitted.
    /// The block window, in **image** pixels: 4×4 of the picture's own grid, i.e. the "local level
    /// window" the limiter may not leave. Converted to canvas pixels by `q = round(4·S)` below.
    private static let sharpenBlock = 4

    /// 191 — **the one conversion** S3.10's spatial parameters go through: the document's numbers are
    /// image pixels, the kernel runs on the canvas, and this is the pair of factors between them.
    ///
    /// Kept as a named value rather than four in-line expressions so that "S = 1 is the pre-191
    /// arithmetic" is a thing a test can *call*, and so the ⌥ preview cannot drift from the apply pass
    /// (`SharpenScaleTests.testTheConversionIsTheIdentityAtOneToOne`).
    ///
    /// - `radius`: σ in **canvas** pixels, `clamp(radius_img, 0.5, 3) · S` — **linear, no floor**.
    ///   The floor that used to sit here (0.5 canvas px) was the bug this generation removes: it is a
    ///   σ the document never asked for, it is 2.5 image pixels at a 0.2 fit, and it collapsed every
    ///   `radius ≤ 0.5/S` onto one kernel. A σ below the base plane's own texel is not a reason to
    ///   inflate it — `s3_10_tap` runs a moment-matched (energy- and variance-normalised) kernel
    ///   there instead, so a small zoom narrows the response instead of strengthening it.
    /// - `planeStride`: the base plane's stride in canvas pixels, `max(1, round(2·S))` — one plane
    ///   texel per **two image pixels**, so the box the base layer averages over is the same picture
    ///   width in every rung. 2 at 1:1 (185's plane, byte for byte).
    /// - `block`: the limiter's effective window in canvas pixels, aligned down to a multiple of
    ///   `planeStride`: `qEff = p · max(1, q / p)` with `q = max(2, round(4·S))`, 4 at 1:1. 802 — the
    ///   pack kernel reads `b = qEff / p` plane texels per axis (`b × b`), so one bounds texel covers
    ///   `b·p = qEff` canvas px and apply's `q` uniform sees the same width.
    /// - `kneeLow`/`kneeHigh`: the mask's gradient thresholds on a **canvas**-pixel slope, which is
    ///   `1/S` times the image-pixel slope for the same physical edge: `0.01/S … 0.04/S`.
    public struct SharpenScale: Sendable, Equatable {
        public var radius: Double
        public var planeStride: Int
        public var block: Int
        public var kneeLow: Double
        public var kneeHigh: Double
    }

    /// The conversion itself. `imageScale` is `Plan.imageScale` (canvas px per image px).
    public static func sharpenScale(radius documentRadius: Double, imageScale S: Double)
        -> SharpenScale {
        let s = Swift.max(0.01, S)
        let clamped = min(max(documentRadius, 0.5), 3.0)
        return SharpenScale(radius: clamped * s,
                            planeStride: sharpenPlaneStride(imageScale: s),
                            block: sharpenBlockWidth(imageScale: s),
                            kneeLow: 0.01 / s,
                            kneeHigh: 0.04 / s)
    }

    /// The base plane's stride in **canvas** pixels: `max(1, round(2·S))`, i.e. one plane texel per
    /// two **image** pixels. 2 at 1:1 — the half-resolution plane 185 shipped — and 4 at 2×, so the
    /// `p × p` box the base layer averages over is the same physical width in both. At a fit scale
    /// below `S = 0.75` two image pixels are less than `2·S` canvas pixels and the canvas cannot hold
    /// them, so the stride is 1: the plane *is* the canvas, the finest base the display has.
    public static func sharpenPlaneStride(imageScale S: Double) -> Int {
        Swift.max(1, Int((2.0 * Swift.max(0.01, S)).rounded()))
    }

    /// The limiter's effective window in **canvas** pixels: the target `q = max(2, round(4·S))`
    /// quantised down to a multiple of the base plane's stride `p`, i.e. `qEff = p · max(1, q / p)`.
    /// 4 at 1:1 — the constant this stage shipped with — 2 at 0.5× and 8 at 2×, so the integer rungs
    /// are unchanged; at non-integer rungs the floor keeps the window within one `p`-texel of the
    /// 4-image-pixel target and makes `qEff / p = b` exact for both the pack kernel and apply.
    public static func sharpenBlockWidth(imageScale S: Double) -> Int {
        let s = Swift.max(0.01, S)
        let q = Swift.max(2, Int((Double(sharpenBlock) * s).rounded()))
        let p = sharpenPlaneStride(imageScale: s)
        return p * Swift.max(1, q / p)
    }

    /// 191 — the `imageScale` of the last S3.10 plan this graph encoded. The ⌥ preview draws the mask
    /// for the frame that is on screen, and that frame was rendered with this conversion; keeping it
    /// is what lets the preview use **the same arithmetic** as the apply pass without threading a
    /// scale through the whole present path (the loupe's render scale is not the zoom it presents at).
    private var lastSharpenImageScale: Double = 1

    /// The stage. Reads the display-referred image S3.9 produced and writes the sharpened one.
    private func encodeSharpen(cb: MTLCommandBuffer, into out: MTLTexture,
                               from src: MTLTexture, edit: EditModel, plan: Plan,
                               ceiling: Double) throws {
        let w = plan.canvas.width, h = plan.canvas.height
        let imageScale = plan.imageScale
        lastSharpenImageScale = imageScale
        let conversion = RenderGraph.sharpenScale(radius: edit.sharpen.radius, imageScale: imageScale)
        // The base plane's stride: one texel per `p` canvas pixels, i.e. per two **image** pixels.
        // `p` is 2 at 1:1 (the half-resolution plane of 185, byte for byte) and 1 at a fit scale,
        // where the canvas cannot hold two image pixels in one texel.
        let stride = conversion.planeStride
        let hw = max(1, (w + stride - 1) / stride), hh = max(1, (h + stride - 1) / stride)
        // The limiter's window is `sharpenBlock` **image** pixels; on this canvas that is
        // `max(2, round(4·S))` — exactly 4 at 1:1 (the pre-191 constant), 2 for a half-scale fit and 8
        // at 2×. 802 — `conversion.block` is already quantised to `qEff = p · max(1, q / p)`, so the
        // pack kernel's `b = qEff / p` plane-texel step covers exactly `b·p = qEff` canvas px, and
        // bounds size / dispatch / apply's `q` uniform all use this same qEff.
        let qEff = conversion.block
        let qW = max(1, (w + qEff - 1) / qEff), qH = max(1, (h + qEff - 1) / qEff)

        // Clamped on the document's own ranges, so a hand-edited file cannot ask the kernel for a
        // negative σ or a 20-code allowance.
        let amount = Float(min(max(edit.sharpen.amount, 0), 150)) / 100
        // 191 — σ is a **canvas** quantity. The document's radius is in image pixels, so
        // `σ_canvas = radius_img · S`, linearly and with no floor: a σ smaller than the base plane's
        // texel is carried by the kernel's moment-matched sub-texel taps, which narrow the response
        // instead of inflating it (see `s3_10_tap`). At S = 1 the conversion is the pre-191 value
        // exactly, because the document's range starts at 0.5 and `clamp` is what bounds it.
        let radius = Float(conversion.radius)
        let detail = Float(min(max(edit.sharpen.detail, 0), 100)) / 100
        let masking = Float(min(max(edit.sharpen.masking, 0), 100)) / 100
        // The fine plane is **always** built: the ≥ σ/2 px band is `G_fine − G_wide`, so 细节 = 0
        // needs it exactly as much as 细节 = 100 does (it is the band that survives).
        let usesFine = true

        var params = SharpenParams(
            a: SIMD4(amount, radius, detail, masking),
            b: SIMD4(Int32(w), Int32(h), Int32(qEff), usesFine ? 1 : 0),
            // The content rect, not the canvas: a sharpen is picture detail, and the letterbox must
            // stay exactly 0 (派单 008 C's rule, the one S2/S3/S3.5/S3.9 carry).
            c: SIMD4(Int32(qW), Int32(qH), Int32(plan.origin.x), Int32(plan.origin.y)),
            d: SIMD4(Int32(plan.content.width), Int32(plan.content.height), Int32(stride), 0),
            // `e.w`/`f.x` are the mask's knee: 0.02…0.08 luma per px. A 0.44 step reads 0.44 and opens
            // the mask fully; the fixture's 2-code noise reads ~0.008 and does not open it at all,
            // which is what makes `masking = 100` leave a flat area's noise alone to within ±2 %.
            // The mask's knee, measured on a **half-res** plane where a step's per-texel gradient is
            // ~0.3 and 2 code noise's is ~0.004 — so 0.01…0.04 opens on every real edge and on no
            // noise at all.
            //
            // 191 — the gradient is a **per-canvas-pixel** slope (`du`/`dv` are two canvas px in the
            // kernel) and it scales as `1/S`, while the knee is a property of the picture: a 6-code
            // edge is the same edge at every zoom. So the two thresholds go on the same curve,
            // `0.01/S … 0.04/S`. At S = 1 this is 0.01/0.04 — the pre-191 numbers, bit for bit.
            e: SIMD4(0.2126, 0.7152, 0.0722, Float(conversion.kneeLow)),
            // 8 codes: §3's 「amount = 100 时 4 px 边过冲 ≤ 8 码」 is this number, at full strength.
            // Codes are scale-free (they are a fraction of the displayed value), so `f.y` does not move.
            // 320 — `.z` is the picture's ceiling (linear): this pass's output clamp used to be a
            // literal 4.0, which is the +2 EV limit the user measured on every document (锐化 rests at
            // amount 50, so the pass — and its clamp — has always been on).
            f: SIMD4(Float(conversion.kneeHigh), 8, Float(ceiling), 0))

        let bounds = try scratch("sharpen-bounds", width: qW, height: qH, format: .rgba16Float)
        let lum = try scratch("sharpen-luma", width: hw, height: hh, format: .rgba16Float)
        let hWide = try scratch("sharpen-hw", width: hw, height: hh, format: .rgba16Float)
        let hFine = try scratch("sharpen-hf", width: hw, height: hh, format: .rgba16Float)
        let wide = try scratch("sharpen-w", width: hw, height: hh, format: .rgba16Float)
        let fine = try scratch("sharpen-f", width: hw, height: hh, format: .rgba16Float)

        let lumaPass = try kernels.pipeline(file: "s3_10_sharpen", function: "s3_10_sharpen_luma")
        let el = try encoder(cb, lumaPass, in: src, out: lum)
        el.setBytes(&params, length: MemoryLayout<SharpenParams>.stride, index: 0)
        dispatch(el, lumaPass, ImageSize(width: hw, height: hh))
        el.endEncoding()

        // The block range, read out of the plane the pass above just wrote (see the kernel).
        let pack = try kernels.pipeline(file: "s3_10_sharpen", function: "s3_10_sharpen_pack")
        guard let e0 = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
        e0.setComputePipelineState(pack)
        e0.setTexture(lum, index: 0)
        e0.setTexture(bounds, index: 1)
        e0.setBytes(&params, length: MemoryLayout<SharpenParams>.stride, index: 0)
        dispatch(e0, pack, ImageSize(width: qW, height: qH))
        e0.endEncoding()

        let blurH = try kernels.pipeline(file: "s3_10_sharpen", function: "s3_10_sharpen_blur_h")
        guard let eh = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
        eh.setComputePipelineState(blurH)
        eh.setTexture(lum, index: 0)
        eh.setTexture(hWide, index: 1)
        eh.setTexture(hFine, index: 2)
        eh.setBytes(&params, length: MemoryLayout<SharpenParams>.stride, index: 0)
        dispatch(eh, blurH, ImageSize(width: hw, height: hh))
        eh.endEncoding()

        let blurV = try kernels.pipeline(file: "s3_10_sharpen", function: "s3_10_sharpen_blur_v")
        guard let ev = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
        ev.setComputePipelineState(blurV)
        ev.setTexture(hWide, index: 0)
        ev.setTexture(hFine, index: 1)
        ev.setTexture(wide, index: 2)
        ev.setTexture(fine, index: 3)
        ev.setBytes(&params, length: MemoryLayout<SharpenParams>.stride, index: 0)
        dispatchSharpenTile(ev, ImageSize(width: hw, height: hh))
        ev.endEncoding()

        let apply = try kernels.pipeline(file: "s3_10_sharpen", function: "s3_10_sharpen_apply")
        guard let ea = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
        ea.setComputePipelineState(apply)
        ea.setTexture(src, index: 0)
        ea.setTexture(wide, index: 1)
        // Without a fine plane the wide one is bound in its slot: `detail == 0` multiplies the fine
        // band by exactly 0, so the value is never used — and never reads an uninitialised texture.
        ea.setTexture(usesFine ? fine : wide, index: 2)
        ea.setTexture(bounds, index: 3)
        ea.setTexture(out, index: 4)
        ea.setBytes(&params, length: MemoryLayout<SharpenParams>.stride, index: 0)
        dispatch(ea, apply, plan.canvas)
        ea.endEncoding()
    }

/// The contact sheet's `32 × 8` tile for the S3.10 vertical blur — the same shape the kernel declares
/// (`S3_10_TILE_W`/`S3_10_TILE_H`), and the reason that pass touches the frame once and not once per
/// tap.
private func dispatchSharpenTile(_ enc: MTLComputeCommandEncoder, _ size: ImageSize) {
    let w = size.width, h = size.height
    enc.dispatchThreadgroups(MTLSize(width: (w + 31) / 32, height: (h + 7) / 8, depth: 1),
                             threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
}

    /// One thread per 32-texel segment, 32 threads per group — the `s1_7_mask_neighbourhood` dispatch,
    /// which is what lets a running sum/min walk a segment instead of a pixel.
    private func dispatchSegments(_ enc: MTLComputeCommandEncoder, qW: Int, qH: Int) {
        enc.dispatchThreadgroups(MTLSize(width: max(1, (qW + 31) / 32), height: max(1, qH), depth: 1),
                                 threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
    }

    // MARK: - S1.9 去雾 (117 / 160)
    //
    // **160 — the statistics are facts about the whole picture, not about the render texture.**
    // Through 8 every estimating pass ran on the render texture's own pixel grid: `q = 4` was four
    // *texture* pixels, so the dark-channel window covered 4 scene px at `scale = 1` and 16 at
    // `scale = 0.25`; the airlight, 135's `p99(L)` and the guided veil's window all moved with the
    // zoom. This stage now renders the upstream prefix (`geo → lin → curve`, minus the canvas-sized
    // mask/heal rasters) at a **canonical 512-long-edge proxy of the whole cropped picture**, cached
    // by the upstream stage key, and runs every estimating pass there:
    //
    //   · `s1_9_dehaze_dark`        — proxy block minimum in `.r`, block mean luma in `.g`;
    //   · `s1_9_dehaze_airlight`    — one threadgroup over the proxy blocks → 1 × 1 `A`;
    //   · `s1_9_dehaze_limit`       — 135: `A ≤ κ·p99(L)` on the proxy's own content rect;
    //   · `s1_9_dehaze_veil_stats`  — `(l, l², p, l·p)` on the proxy blocks;
    //   · `s1_9_dehaze_box` ×2      — the window, radius = 2 % of the picture's long edge in
    //                                 **proxy blocks**, so it is one physical length at every scale;
    //   · `s1_9_dehaze_veil_ab`     — `a`, `b` (ε = 4e-4·A², A from the proxy);
    //   · `s1_9_dehaze_box` ×2      — the coefficients' own window;
    //   · `s1_9_dehaze_veil`        — `veil = a·l + b`, still on the proxy;
    //   · `s1_9_dehaze_veil_upsample` — one block pass: the proxy veil resampled into **this frame's**
    //                                 veil grid, whose texel is `qTex = max(1, round(4·imageScale))`
    //                                 canvas px;
    //   · `s1_9_dehaze_apply`       — full resolution, samples that frame veil bilinearly (`qTex`
    //                                 canvas px per texel — the §2.5 counterexample is a frame that
    //                                 keeps the proxy's texel here), then the knee-blended `t` and the
    //                                 hue-preserving recovery.
    //
    // `qCanvas = 4` is the block size in **picture** pixels; on the proxy it is
    // `qProxy = max(1, round(qCanvas·512 / pictureLongEdge))`, and in the render texture it is
    // `qTex = max(1, round(qCanvas·imageScale))`. The three are the same physical window at every
    // scale, which is what makes the fit preview, a 1:1 window and the export agree.
    //
    // The proxy prefix deliberately omits `.maskAtlas`, `.localApply` and `.heal`: those are
    // canvas-sized rasters / source-pixel repairs, and 228's contrast stage no longer keeps a proxy
    // at all. A mask or heal spot therefore does not participate in `A`/`p99`/`veil`; it
    // still participates in the frame (the apply pass runs on the real, masked/healed input).
    //
    // **Cache (160).** `DehazeStatsCache` key = the proxy plan's upstream stage key through the
    // curve + the proxy rung; the dehaze amount is not in it (the constants do not depend on how
    // much of them is used), and neither is `contrast` (it runs after the tone map, downstream of
    // this stage). `useCache == true` serves the same `veil`/`dark`/`airlight`/`limited` textures to
    // every scale and to the export; `useCache == false` rebuilds every frame, as before.
    //
    // The airlight never comes back to the CPU on the shipped path; `probesDehazeAirlight` adds a
    // 4-byte blit for the acceptance's measurement.
    //
    // 141 — every pass receives S1's exposure gain in `params.e.w`: the estimating passes divide it
    // out (so `A`, `t` and 135's percentile are facts about the scene, not the EV slider) and the
    // apply pass multiplies the recovered light back by it. `g == 1` for a neutral document, so the
    // `E = 0` pixels are bit-identical to the pre-141 stage.
    private func encodeDehaze(cb: MTLCommandBuffer, into out: MTLTexture,
                              from src: MTLTexture, edit: EditModel, plan: Plan,
                              options: RenderOptions) throws {
        let w = plan.canvas.width, h = plan.canvas.height
        let qCanvas = 4
        // 160 — the block in this frame's **canvas** pixels. `imageScale` is canvas px per picture
        // px (191's number), so this is `qCanvas·scale` including a letterbox squeeze and a decode
        // ladder, and it is what the apply pass's bilinear radius must be.
        let qTex = max(1, Int((Double(qCanvas) * plan.imageScale).rounded()))

        // The canonical proxy rung: a function of the **document** only — the cropped picture's own
        // pixel size, capped at 512 on the long edge. Re-derived here (not read off `plan`) because
        // `plan` is the caller's frame/window/scale and the whole point is that the constants must
        // not move with it.
        let picture = contrastPicture(edit)
        let proxyLongEdge = 512
        let proxyScale = min(1.0, Double(proxyLongEdge)
            / Double(max(picture.width, picture.height)))

        // The proxy plan: whole cropped picture, canonical rung, no window, no canvas letterbox, no
        // readback, no probes. `useCache = false` because this is an internal prefix; the statistics
        // cache below is the reuse that matters.
        var proxyOptions = options
        proxyOptions.scale = proxyScale
        proxyOptions.canvas = nil
        proxyOptions.outputWindow = nil
        proxyOptions.wantsPixels = false
        proxyOptions.useCache = false
        proxyOptions.collectHistogram = false
        proxyOptions.stopBefore = nil
        proxyOptions.probesDehazeAirlight = false   // never touch this frame's probe
        let proxyPlan = self.plan(edit, proxyOptions)
        // The proxy canvas is the stage input's own grid at the canonical rung. At θ = 0 it is the
        // picture (long edge 512); a straightened document's canvas is its AABB, and the statistics
        // run over that canvas exactly as the frame's did before 160 (black corners included).
        let proxyW = proxyPlan.canvas.width
        let proxyH = proxyPlan.canvas.height
        // `qCanvas` **picture** px in proxy pixels is `qCanvas·proxyScale`, independent of the AABB.
        let qProxy = max(1, Int((Double(qCanvas) * proxyScale).rounded()))
        let qW = max(1, (proxyW + qProxy - 1) / qProxy)
        let qH = max(1, (proxyH + qProxy - 1) / qProxy)
        // 2 % of the picture's long edge, in proxy blocks: `0.02·pictureLong·proxyScale / qProxy`
        // (the AABB of a straightened picture is bigger, but the window it smooths is the picture's).
        let boxRadius = max(1, Int((0.02 * Double(max(picture.width, picture.height))
            * proxyScale / Double(qProxy)).rounded()))
        let boxSegment = 32
        // The frame veil's block grid: `apply` samples it in canvas space, so its texel is `qTex`
        // canvas px and its bilinear radius is the same 4 picture px at every scale.
        let veilW = max(1, (w + qTex - 1) / qTex)
        let veilH = max(1, (h + qTex - 1) / qTex)

        var params = DehazeParamsU(
            // 417 — `t0 = RenderGraph.dehazeTransmissionFloor` (0.05; was a literal 0.1). See the 417
            // note in `s1_9_dehaze.metal`: on scene light `t = t0` is where *every* foggy pixel lands,
            // and at 0.1 the gain's whole swing happened inside a 0.05-wide luminance window.
            a: SIMD4(Float(edit.effects.dehaze) / 100, 0.95, Float(Self.dehazeTransmissionFloor), 0.02),
            b: SIMD4(plan.origin.x, plan.origin.y,
                     Float(plan.content.width), Float(plan.content.height)),
            c: SIMD4(Int32(proxyW), Int32(proxyH), Int32(qProxy), Int32(qW)),
            d: SIMD4(Int32(qH), 0, Int32(boxSegment), Int32(boxRadius)),
            // 141: S1's exposure gain. The estimating passes divide it out of every measurement and
            // the apply pass multiplies it back, so the dehaze result commutes with the exposure.
            e: SIMD4(2.0, options.legacyDehazePerChannel ? 1 : 0, 0.95,
                     Float(edit.light.exposureGain)),
            j: SIMD4(Int32(sourceSize.width), Int32(sourceSize.height),
                     Int32(edit.geometry.quarterTurns), 0),
            // The knee of the `tSmooth`/`tPixel` blend, and the tests-only pre-change `t`.
            l: SIMD4(0.15, options.legacyDehazeBlockVeil ? 1 : 0, 0,
                     options.legacyDehazeUnboundedRecovery ? 1 : 0),
            m: SIMD4(plan.frameOrigin.x, plan.frameOrigin.y, plan.origin.x, plan.origin.y),
            n: SIMD4(plan.frameSize.x, plan.frameSize.y, 0, 0),
            o: SIMD4(Int32(veilW), Int32(veilH), Int32(qTex), 0))

        let key = KeyBuilder(proxyPlan.keys.key(for: .curve))
            .add("dehaze-stats")
            .add("proxy=\(proxyLongEdge)")
            .add("px=\(proxyW)x\(proxyH)")
            .canonical

        let veil: MTLTexture
        let dark: MTLTexture
        let airlight: MTLTexture
        let limited: MTLTexture
        if (options.useCache || options.reuseDehazeStatistics), let entry = dehazeStats,
           entry.key == key, entry.proxyW == proxyW, entry.proxyH == proxyH,
           entry.qW == qW, entry.qH == qH, let stored = dehazeStatsTextures {
            // Hot frame / another scale / export: sample the constants that were already measured.
            dehazeStatsHits += 1
            veil = stored.veil
            dark = stored.dark
            airlight = stored.airlight
            limited = stored.limited
        } else {
            // The proxy's input. When the caller already rendered this exact canonical proxy, reuse
            // its texture instead of re-encoding the same stages (228 removed the contrast stage's
            // own 187 prefix, so this is now the only prefix at another rung).
            let canonical = plan.window == nil
                && plan.canvas == proxyPlan.canvas
                && plan.content == proxyPlan.content
                && plan.origin == proxyPlan.origin
                && plan.frameSize == proxyPlan.frameSize
                && plan.frameOrigin == proxyPlan.frameOrigin
            let proxySrc: MTLTexture
            if canonical {
                proxySrc = src
            } else {
                let proxyA = try scratch("dehaze-proxy-a", width: proxyPlan.canvas.width,
                                         height: proxyPlan.canvas.height, format: .rgba16Float)
                let proxyB = try scratch("dehaze-proxy-b", width: proxyPlan.canvas.width,
                                         height: proxyPlan.canvas.height, format: .rgba16Float)
                var current = sourceTexture
                var useA = true
                var proxyReport: MaskStageReport? = nil
                for stage in proxyPlan.stages where stage.index <= RenderStage.curve.index {
                    // Canvas-sized mask rasters and source-pixel repairs are deliberately absent: they
                    // are not statistics (see the header).
                    if stage == .maskAtlas || stage == .localApply || stage == .heal { continue }
                    let dst = useA ? proxyA : proxyB
                    try encode(stage, cb: cb, into: dst, from: current, edit: edit,
                               plan: proxyPlan, options: proxyOptions, table: nil,
                               report: &proxyReport)
                    current = dst
                    useA.toggle()
                }
                proxySrc = current
            }

            let statsDark = try scratch("dehaze-proxy-dark", width: qW, height: qH,
                                        format: .rgba16Float)
            let statsAirlight = try scratch("dehaze-proxy-airlight", width: 1, height: 1,
                                            format: .rgba16Float)
            let statsLimited = try scratch("dehaze-proxy-limited", width: 1, height: 1,
                                           format: .rgba16Float)
            // 32-bit for the window means (`l² − l̄²` is a difference of nearly equal numbers; see
            // the pre-160 note that is still why these are not half floats).
            let blockA = try scratch("dehaze-proxy-block-a", width: qW, height: qH,
                                     format: .rgba32Float)
            let blockB = try scratch("dehaze-proxy-block-b", width: qW, height: qH,
                                     format: .rgba32Float)
            let proxyVeil = try scratch("dehaze-proxy-veil", width: qW, height: qH,
                                        format: .rgba32Float)

            /// One separable box pass on the proxy. `axis` = 0 walks rows, 1 walks columns.
            func box(_ from: MTLTexture, _ to: MTLTexture, axis: Int32) throws {
                params.d.y = axis
                let pipe = try kernels.pipeline(file: "s1_9_dehaze",
                                                function: "s1_9_dehaze_box")
                guard let e = cb.makeComputeCommandEncoder() else {
                    throw RenderError.commandBufferFailed
                }
                e.setComputePipelineState(pipe)
                e.setTexture(from, index: 0)
                e.setTexture(to, index: 1)
                e.setBytes(&params, length: MemoryLayout<DehazeParamsU>.stride, index: 0)
                let groups = axis == 0
                    ? MTLSize(width: max(1, qW / boxSegment + 1), height: qH, depth: 1)
                    : MTLSize(width: qW, height: max(1, qH / boxSegment + 1), depth: 1)
                let threads = axis == 0 ? MTLSize(width: 32, height: 1, depth: 1)
                                        : MTLSize(width: 1, height: 32, depth: 1)
                e.dispatchThreadgroups(groups, threadsPerThreadgroup: threads)
                e.endEncoding()
            }

            let pack = try kernels.pipeline(file: "s1_9_dehaze",
                                            function: "s1_9_dehaze_dark")
            let e0 = try encoder(cb, pack, in: proxySrc, out: statsDark)
            e0.setBytes(&params, length: MemoryLayout<DehazeParamsU>.stride, index: 0)
            dispatch(e0, pack, ImageSize(width: qW, height: qH))
            e0.endEncoding()

            let aPipe = try kernels.pipeline(file: "s1_9_dehaze",
                                             function: "s1_9_dehaze_airlight")
            guard let e1 = cb.makeComputeCommandEncoder() else {
                throw RenderError.commandBufferFailed
            }
            e1.setComputePipelineState(aPipe)
            e1.setTexture(statsDark, index: 0)
            e1.setTexture(statsAirlight, index: 1)
            e1.setBytes(&params, length: MemoryLayout<DehazeParamsU>.stride, index: 0)
            e1.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            e1.endEncoding()

            // 135 — cap A at κ·p99(L) on the GPU. The percentile is measured on the **proxy** (the
            // canonical whole picture), so it is the same number at every scale; the raw estimate
            // stays in `statsAirlight` for the test probe.
            var limitParams = params
            limitParams.b = SIMD4(0, 0, Float(proxyW), Float(proxyH))
            let limit = try kernels.pipeline(file: "s1_9_dehaze",
                                             function: "s1_9_dehaze_limit")
            guard let e1b = cb.makeComputeCommandEncoder() else {
                throw RenderError.commandBufferFailed
            }
            e1b.setComputePipelineState(limit)
            e1b.setTexture(proxySrc, index: 0)
            e1b.setTexture(statsAirlight, index: 1)
            e1b.setTexture(statsLimited, index: 2)
            e1b.setBytes(&limitParams, length: MemoryLayout<DehazeParamsU>.stride, index: 0)
            e1b.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: 256, height: 1,
                                                                    depth: 1))
            e1b.endEncoding()

            // The veil: `(l, l², p, l·p)` → box ×2 → `a`, `b` → box ×2 → `veil = a·l + b`.
            let statsPipe = try kernels.pipeline(file: "s1_9_dehaze",
                                                 function: "s1_9_dehaze_veil_stats")
            guard let e3 = cb.makeComputeCommandEncoder() else {
                throw RenderError.commandBufferFailed
            }
            e3.setComputePipelineState(statsPipe)
            e3.setTexture(statsDark, index: 0)
            e3.setTexture(blockA, index: 1)
            e3.setBytes(&params, length: MemoryLayout<DehazeParamsU>.stride, index: 0)
            dispatch(e3, statsPipe, ImageSize(width: qW, height: qH))
            e3.endEncoding()

            try box(blockA, blockB, axis: 0)
            try box(blockB, blockA, axis: 1)

            let abPipe = try kernels.pipeline(file: "s1_9_dehaze",
                                              function: "s1_9_dehaze_veil_ab")
            guard let e4 = cb.makeComputeCommandEncoder() else {
                throw RenderError.commandBufferFailed
            }
            e4.setComputePipelineState(abPipe)
            e4.setTexture(blockA, index: 0)       // the window means
            e4.setTexture(statsLimited, index: 1) // 135's capped A, for ε = 4e-4·A²
            e4.setTexture(blockB, index: 2)       // (a, b)
            e4.setBytes(&params, length: MemoryLayout<DehazeParamsU>.stride, index: 0)
            dispatch(e4, abPipe, ImageSize(width: qW, height: qH))
            e4.endEncoding()

            try box(blockB, blockA, axis: 0)
            try box(blockA, blockB, axis: 1)

            let veilPipe = try kernels.pipeline(file: "s1_9_dehaze",
                                                function: "s1_9_dehaze_veil")
            guard let e5 = cb.makeComputeCommandEncoder() else {
                throw RenderError.commandBufferFailed
            }
            e5.setComputePipelineState(veilPipe)
            e5.setTexture(blockB, index: 0)   // the boxed coefficients
            e5.setTexture(statsDark, index: 1) // the guide at proxy-block resolution
            e5.setTexture(proxyVeil, index: 2) // the veil
            e5.setBytes(&params, length: MemoryLayout<DehazeParamsU>.stride, index: 0)
            dispatch(e5, veilPipe, ImageSize(width: qW, height: qH))
            e5.endEncoding()

            veil = proxyVeil
            dark = statsDark
            airlight = statsAirlight
            limited = statsLimited
            dehazeStats = DehazeStatsEntry(key: key, proxyW: proxyW, proxyH: proxyH,
                                           qW: qW, qH: qH)
            dehazeStatsTextures = (veil: proxyVeil, dark: statsDark,
                                   airlight: statsAirlight, limited: statsLimited)
            dehazeStatsBuilds += 1
        }

        // One block pass: the canonical proxy veil into this frame's canvas-space veil grid. Its
        // texel is `qTex` canvas px, so the apply pass's bilinear interpolation is `qTex` wide — the
        // §2.5 counterexample (statistics on the proxy, sampling still on the texture's old step)
        // cannot happen here.
        let frameVeil = try scratch("dehaze-frame-veil", width: veilW, height: veilH,
                                    format: .rgba32Float)
        let upsample = try kernels.pipeline(file: "s1_9_dehaze",
                                            function: "s1_9_dehaze_veil_upsample")
        guard let eu = cb.makeComputeCommandEncoder() else {
            throw RenderError.commandBufferFailed
        }
        eu.setComputePipelineState(upsample)
        eu.setTexture(veil, index: 0)
        eu.setTexture(frameVeil, index: 1)
        eu.setBytes(&params, length: MemoryLayout<DehazeParamsU>.stride, index: 0)
        dispatch(eu, upsample, ImageSize(width: veilW, height: veilH))
        eu.endEncoding()

        let apply = try kernels.pipeline(file: "s1_9_dehaze", function: "s1_9_dehaze_apply")
        guard let e2 = cb.makeComputeCommandEncoder() else {
            throw RenderError.commandBufferFailed
        }
        e2.setComputePipelineState(apply)
        e2.setTexture(src, index: 0)
        e2.setTexture(frameVeil, index: 1)   // sampled bilinearly, `qTex` canvas px per texel
        e2.setTexture(limited, index: 2)
        e2.setTexture(out, index: 3)
        e2.setTexture(dark, index: 5)        // the proxy block minimum, tests-only legacy `t`
        e2.setBytes(&params, length: MemoryLayout<DehazeParamsU>.stride, index: 0)
        dispatch(e2, apply, plan.canvas)
        e2.endEncoding()

        if options.probesDehazeAirlight {
            // rgba16Float: four 16-bit channels. Read the red channel back as a half float, not the
            // whole texel as a Float (that was the bug the first version of this probe had).
            let texelBytes = MemoryLayout<UInt16>.stride * 4
            guard let probe = device.makeBuffer(length: texelBytes, options: .storageModeShared),
                  let blit = cb.makeBlitCommandEncoder() else {
                throw RenderError.commandBufferFailed
            }
            blit.copy(from: airlight, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: 1, height: 1, depth: 1),
                      to: probe, destinationOffset: 0,
                      destinationBytesPerRow: texelBytes,
                      destinationBytesPerImage: texelBytes)
            blit.endEncoding()
            dehazeAirlightProbe = probe
        }
    }

    // S0 and the mask atlas must rotate by the same angle, so both read `straightenDegrees`
    // (the stored value clamped to the ±45 straighten range) instead of the raw field.
    //
    // `s0Rotates` is the *dispatch* condition for S0's two entry points and is deliberately derived
    // from the same field as `costheta`/`sintheta`: at `straightenDegrees == 0` those are exactly
    // (1, 0), so the turn is a no-op and `s0_geometry` (the one with no `× f / ÷ f` in it) is
    // bit-exact. Any other value — including a 90° rotation or a clamped ±45 — takes `_rot`.
    private func s0Rotates(_ edit: EditModel) -> Bool {
        edit.geometry.straightenDegrees != 0
    }

    private func costheta(_ edit: EditModel) -> Float {
        Float(CropGeometry(geometry: edit.geometry, source: sourceSize).cosine)
    }

    /// 126 — the **inverse** sine, because S0 walks *canvas → source*.
    ///
    /// `CropGeometry.RotationMatrix` states the one convention: `+θ` turns the **picture clockwise**
    /// on screen (y-down), which is what `CropMath.rotatedFrameCorners` draws and what the overlay
    /// shows. S0 asks the opposite question — "which source pixel belongs to this canvas pixel?" — so
    /// it must rotate by `−θ`. Handing it `+sine` made the picture appear at `R(−θ)` while the crop
    /// frame was drawn at `R(+θ)`: the 2θ mismatch the user saw (框的四角 ≠ 框内的照片).
    ///
    /// `costheta` stays the cosine: cos is even, so `cos(−θ) == cos(θ)` and changing its spelling
    /// would only add floating-point noise at θ = 0, where the recorded pixels live.
    ///
    /// The same two numbers feed `s1_5_mask_atlas` (`frame_turn_pixels` is shared), so the selection
    /// turns with the picture by construction rather than by a second sign decision.
    private func sintheta(_ edit: EditModel) -> Float {
        Float(CropGeometry(geometry: edit.geometry, source: sourceSize).inverseSine)
    }

    // MARK: - masks (S1.5 / S1.6)
    //
    // Cost, measured on this machine (M1 Pro, macOS 27.2, 1500×2731 = 4.10 Mpx canvas, cache off, so
    // every frame is a complete S0→S4 chain — the number `MaskTests.testFrameBudgetWithThreeMasks`
    // prints with `PHOTONS_BENCH=1`):
    //
    //   3 masks, feather 0.15, refine 0            p50 6.42 ms   p95 7.86 ms
    //   3 masks, feather 0.15, refine 0.5          p50 14.02 ms  p95 15.49 ms
    //   slider drag on one of two masks            full pass 2.46 ms → tiled increment 2.34 ms
    //
    // The budget is p95 ≤ 16.7 ms at 4.1 Mpx — three masks with feather and refine have to fit in
    // one 60 fps frame. The refine case is the
    // expensive one by a wide margin: its reconstruction is a full-resolution pass per mask, and it is
    // only worth having while the atlas is being rebuilt (a selection or S1 change), which is exactly
    // what the numbers above measure.
    //
    // The feather is a running sum, not an O(r) convolution: at radius 273 (feather 1.0) it costs what
    // radius 4 costs, which is why the maximum feather is not a frame-time cliff.

    // MARK: - 005e: semantic mattes

    /// What the OS answered for this document's semantic components, in atlas order.
    ///
    /// `slices[mask][component]` is the raster's index in the matte array texture, or `nil` when no
    /// route could produce one. `keyMaterial` is the canonical text of the events: it enters the two
    /// mask stage keys and the descriptor-table key, so a frame rendered before and after the model
    /// changed can never share a cached atlas.
    struct SemanticResolution {
        var rasters: [SemanticRaster] = []
        var slices: [[Int?]] = []
        var events: [MaskSemanticEvent] = []
        var keyMaterial: String = ""

        func slice(mask: Int, component: Int) -> Int? {
            guard slices.indices.contains(mask), slices[mask].indices.contains(component) else {
                return nil
            }
            return slices[mask][component]
        }
    }

    /// Resolve every semantic component of the enabled masks, one cached provider call per
    /// `(contentHash, kind, modelVersion, route)`.
    ///
    /// A `nil` result is a value: the component keeps its place in the combination order with zero
    /// coverage, so `add` leaves the other components' union alone and `intersect` empties the
    /// selection — the same arithmetic any other empty shape gets (§3.3).
    private func resolveSemantics(_ edit: EditModel) -> SemanticResolution {
        var out = SemanticResolution()
        let active = edit.activeMasks
        let wantsMatte = active.contains { mask in
            mask.components.contains { component in
                if case .semantic = component.shape { return true }
                return false
            }
        }
        guard wantsMatte else { return out }

        let source = SemanticMatteSource(image: uprightImage, contentHash: input.identity,
                                        url: input.sourceURL)
        // Two components asking for the same kind share one slice: the raster is identical, and a
        // 4 MB copy per duplicate is not.
        var sliceForDigest: [String: Int] = [:]

        for mask in active {
            var row: [Int?] = []
            for component in mask.components {
                guard case .semantic(let semantic) = component.shape else {
                    row.append(nil)
                    continue
                }
                let result = semanticStore.resolve(kind: semantic.kind, route: semantic.provider,
                                                   source: source, provider: semanticProvider)
                switch result {
                case .raster(let raster):
                    let slice: Int
                    if let existing = sliceForDigest[raster.digest] {
                        slice = existing
                    } else {
                        out.rasters.append(raster)
                        slice = out.rasters.count - 1
                        sliceForDigest[raster.digest] = slice
                    }
                    row.append(slice)
                    out.events.append(.semanticAvailable(maskID: mask.id,
                                                         componentID: component.id,
                                                         kind: semantic.kind,
                                                         provider: raster.provider,
                                                         digest: raster.digest))
                    if let stored = semantic.rasterDigest, stored != raster.digest {
                        out.events.append(.semanticDigestChanged(maskID: mask.id,
                                                                kind: semantic.kind,
                                                                stored: stored,
                                                                produced: raster.digest))
                    }
                case .unavailable(let reason):
                    row.append(nil)
                    out.events.append(.semanticUnavailable(maskID: mask.id,
                                                          componentID: component.id,
                                                          kind: semantic.kind,
                                                          reason: reason))
                }
            }
            out.slices.append(row)
        }
        // Sorted so two processes produce the same key text (D6): the events are already in atlas
        // order, but the sort also makes a duplicated kind's ordering irrelevant.
        out.keyMaterial = out.events.map(\.keyString).sorted().joined(separator: ";")
        return out
    }

    /// One array texture for the resolved mattes, R32F (a mask is not a display value; 32-bit keeps
    /// the digest and the sampled number the same quantity). Recreated only when a digest moves.
    private func semanticTexture(for rasters: [SemanticRaster]) throws -> MTLTexture {
        guard !rasters.isEmpty else { return try semanticDummy() }
        let key = rasters.map(\.digest).joined(separator: "|")
        if let hit = semanticTextureCache, hit.key == key { return hit.texture }

        // One size for every slice — `resized` is bilinear on the same texel-centre grid the kernel
        // samples, so the resize adds no shift.
        let w = rasters.map(\.width).max() ?? 1
        let h = rasters.map(\.height).max() ?? 1
        let desc = MTLTextureDescriptor()
        desc.textureType = .type2DArray
        desc.pixelFormat = .r32Float
        desc.width = w
        desc.height = h
        desc.arrayLength = rasters.count
        desc.mipmapLevelCount = 1
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else {
            throw RenderError.allocationFailed("semantic mattes \(w)x\(h)x\(rasters.count)")
        }
        for (slice, raster) in rasters.enumerated() {
            let values = raster.resized(width: w, height: h)
            values.withUnsafeBytes { raw in
                texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, slice: slice,
                                withBytes: raw.baseAddress!, bytesPerRow: w * 4,
                                bytesPerImage: w * h * 4)
            }
        }
        semanticTextureCache = (key, texture)
        return texture
    }

    /// 1×1 zero, bound where the kernel declares `texture(2)` but no semantic component exists.
    private func semanticDummy() throws -> MTLTexture {
        if let hit = semanticDummyTexture { return hit }
        let desc = MTLTextureDescriptor()
        desc.textureType = .type2DArray
        desc.pixelFormat = .r32Float
        desc.width = 1
        desc.height = 1
        desc.arrayLength = 1
        desc.mipmapLevelCount = 1
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else {
            throw RenderError.allocationFailed("semantic dummy")
        }
        var zero: Float = 0
        withUnsafeBytes(of: &zero) { raw in
            texture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, slice: 0,
                            withBytes: raw.baseAddress!, bytesPerRow: 4, bytesPerImage: 4)
        }
        semanticDummyTexture = texture
        return texture
    }

    /// 171 — the 1×1 stand-ins for the denoise's two bindings. Same rule: a valid
    /// texture must be bound even when the amount is 0 and the kernel never reads it.
    private func denoiseDummy2D() throws -> MTLTexture {
        if let hit = denoiseDummy2DTexture { return hit }
        let desc = MTLTextureDescriptor()
        desc.textureType = .type2D
        desc.pixelFormat = .rgba32Float
        desc.width = 1
        desc.height = 1
        desc.mipmapLevelCount = 1
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else {
            throw RenderError.allocationFailed("denoise dummy 2d")
        }
        let zero = SIMD4<Float>(0, 0, 0, 0)
        withUnsafeBytes(of: zero) { raw in
            texture.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0,
                            withBytes: raw.baseAddress!, bytesPerRow: 16)
        }
        denoiseDummy2DTexture = texture
        return texture
    }

    /// 181 — a 1×1, one-slice atlas for the apply pass's index-4 binding when no mask carries a local
    /// detail value. A `type2D` texture bound where the kernel declares `texture2d_array` is not an
    /// error Metal reports — it renders as zeros — so the stand-in is an array (see `scratch`).
    private func detailFXAtlasDummy() throws -> MTLTexture {
        try scratch("detailfx-atlas-dummy", width: 1, height: 1, format: .r16Float, asArray: true)
    }

    private func denoiseDummy3D() throws -> MTLTexture {
        if let hit = denoiseDummy3DTexture { return hit }
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba16Float
        desc.width = 1
        desc.height = 1
        desc.depth = 1
        desc.mipmapLevelCount = 1
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else {
            throw RenderError.allocationFailed("denoise dummy 3d")
        }
        var zero = [Float16](repeating: 0, count: 4)
        zero.withUnsafeBytes { raw in
            texture.replace(region: MTLRegion(origin: MTLOrigin(x: 0, y: 0, z: 0),
                                              size: MTLSize(width: 1, height: 1, depth: 1)),
                            mipmapLevel: 0, slice: 0, withBytes: raw.baseAddress!,
                            bytesPerRow: 8, bytesPerImage: 8)
        }
        denoiseDummy3DTexture = texture
        return texture
    }

    /// Descriptor tables for the enabled masks, in atlas order. Cached on the two key materials so a
    /// frame that only moves a slider reuses the buffers.
    private func maskTable(for edit: EditModel, plan: Plan,
                           semantics: SemanticResolution) throws -> MaskTable? {
        let active = edit.activeMasks
        guard !active.isEmpty else { return nil }
        let content = plan.frameInCanvas
        let mapping = canvasMapping(edit, plan)

        let selection = edit.maskSelectionMaterial
        let apply = edit.maskApplyMaterial
        // The content size is part of the key because the two radii (feather, guided) are pixel
        // lengths derived from it: the same document at thumbnail and at export must produce
        // different descriptors from the same selection key. 005e adds the semantic material for the
        // same reason: which slice a semantic component points at is not in the document.
        // 081 adds the canvas and its two origins: each mask's raster box is a *canvas* rectangle, so
        // a 1:1 window that pans keeps the selection fixed while moving the box that holds it.
        let cacheKey = selection + "##" + apply + "##" + content.keyString
            + "##" + semantics.keyMaterial
            + "##" + edit.localDetailMaterial
            + "##" + plan.canvas.keyString
            + "##" + "\(plan.origin.x),\(plan.origin.y),\(plan.frameOrigin.x),\(plan.frameOrigin.y)"
        if let hit = maskTables[cacheKey] { return hit }

        var masks: [MaskDescU] = []
        var shapes: [MaskShapeDescU] = []
        var adjust: [LocalAdjustU] = []
        var colorAdjust: [LocalColorU] = []
        var detailAdjust: [MaskDetailU] = []
        var strokes: [MaskStrokeDescU] = []
        var points: [SIMD4<Float>] = []
        var colours: [SIMD4<Float>] = []
        var dependency: TileDependency = .pointwise
        for (maskIndex, m) in active.enumerated() {
            let first = Int32(shapes.count)
            for (componentIndex, c) in m.components.enumerated() {
                let slice = semantics.slice(mask: maskIndex, component: componentIndex)
                shapes.append(shapeDesc(c, slice: slice, strokes: &strokes,
                                        points: &points, colours: &colours))
            }
            // 005d: the atlas's two neighbourhood operators, in canvas pixels (§4.6, `MaskRadius`).
            let featherPx = Float(MaskRadius.featherPixels(m.feather, content: content))
            let guidedPx = Float(MaskRadius.guidedRadiusPixels(m.refine, content: content))
            dependency = dependency.widest(MaskRadius.atlasDependency(of: m, content: content))
            // 081: the slice's raster box. `rasterRect` answers the whole canvas whenever the
            // coverage is *not* provably 0 outside the shape (inverted masks, content predicates).
            let raster = MaskBounds.rasterRect(for: m, mapping: mapping)
            let needsPicture = m.components.contains { c in
                switch c.shape {
                case .colorRange, .luminanceRange: return true
                default: return false
                }
            }
            masks.append(MaskDescU(meta: SIMD4(first, Int32(m.components.count), m.invert ? 1 : 0,
                                               needsPicture ? 1 : 0),
                                   misc: SIMD4(Float(min(max(m.opacity, 0), 1)), featherPx,
                                               Float(min(max(m.refine, 0), 1)), guidedPx),
                                   rect: SIMD4(Int32(raster.x0), Int32(raster.y0),
                                               Int32(raster.x1), Int32(raster.y1))))
            adjust.append(adjustDesc(m.adjustments, enabled: m.isEnabled,
                                     globalGain: Float(edit.light.exposureGain)))
            colorAdjust.append(colorAdjustDesc(m.adjustments, enabled: m.isEnabled))
            if m.isEnabled, m.adjustments.contributesLocalDetail {
                detailAdjust.append(MaskDetailU(
                    a: SIMD4(Float(m.adjustments.texture) / 100,
                             Float(m.adjustments.sharpen) / 100,
                             Float(min(max(m.adjustments.amount, 0), 100)) / 100,
                             1),
                    b: SIMD4(Int32(maskIndex), 0, 0, 0)))
            }
        }
        // Metal requires a bound buffer even when the count is zero; one neutral entry keeps the
        // binding valid without inventing a mask.
        if masks.isEmpty { masks.append(MaskDescU(meta: .zero, misc: .zero, rect: .zero)) }
        if shapes.isEmpty { shapes.append(MaskShapeDescU(meta: .zero, p0: .zero, p1: .zero)) }
        if adjust.isEmpty {
            adjust.append(LocalAdjustU(a: SIMD4(1, 1, 1, 0), b: .zero, c: SIMD4(0, 0, 0, 0), d: .zero))
        }
        if colorAdjust.isEmpty { colorAdjust.append(LocalColorU(a: .zero)) }
        if detailAdjust.isEmpty { detailAdjust.append(MaskDetailU(a: .zero, b: .zero)) }
        if strokes.isEmpty {
            strokes.append(MaskStrokeDescU(meta: .zero, misc: .zero, bmin: .zero, bmax: .zero))
        }
        if points.isEmpty { points.append(.zero) }
        if colours.isEmpty { colours.append(.zero) }

        let table = MaskTable(ids: active.map(\.id),
                              masks: masks, shapes: shapes, adjust: adjust,
                              colorAdjust: colorAdjust,
                              detailAdjust: detailAdjust,
                              strokes: strokes, points: points, colours: colours,
                              dependency: dependency,
                              maskBuffer: try buffer(masks, "mask descs"),
                              shapeBuffer: try buffer(shapes, "mask shapes"),
                              adjustBuffer: try buffer(adjust, "mask adjustments"),
                              colorAdjustBuffer: try buffer(colorAdjust, "mask local colour"),
                              detailAdjustBuffer: try buffer(detailAdjust, "mask local detail"),
                              strokeBuffer: try buffer(strokes, "mask strokes"),
                              pointBuffer: try buffer(points, "mask brush points"),
                              colourBuffer: try buffer(colours, "mask colour samples"))
        if maskTables.count > 8 { maskTables.removeAll() }
        maskTables[cacheKey] = table
        return table
    }

    /// One component → the GPU's fixed-layout descriptor, appending any variable-length payload
    /// (brush points, colour samples) to the shared side arrays. `slice` is the semantic raster's
    /// index in the matte array texture, or `nil` when the OS could not produce one (then the
    /// component covers 0 and the report says why).
    private func shapeDesc(_ c: MaskComponent, slice: Int?,
                           strokes: inout [MaskStrokeDescU],
                           points: inout [SIMD4<Float>],
                           colours: inout [SIMD4<Float>]) -> MaskShapeDescU {
        let op: Int32 = c.op == .subtract ? 1 : (c.op == .intersect ? 2 : 0)
        let invert: Int32 = c.invert ? 1 : 0
        let feather = Float(min(max(c.feather, 0), 1))
        switch c.shape {
        case .linearGradient(let g):
            return MaskShapeDescU(meta: SIMD4(0, invert, op, 0),
                                  p0: SIMD4(Float(g.start.x), Float(g.start.y),
                                            Float(g.end.x), Float(g.end.y)),
                                  p1: SIMD4(Float(g.midpoint), feather, 0, 0))
        case .radialGradient(let g):
            // cos/sin are computed in double and handed over as floats so the reference
            // implementation in the tests and the kernel rotate identically.
            let radians = g.angle * .pi / 180
            return MaskShapeDescU(meta: SIMD4(1, invert, op, 0),
                                  p0: SIMD4(Float(g.center.x), Float(g.center.y),
                                            Float(max(g.radius.x, 0)), Float(max(g.radius.y, 0))),
                                  p1: SIMD4(Float(cos(radians)), Float(sin(radians)), feather, 0))
        case .brush(let b):
            let first = Int32(strokes.count)
            let minSide = Double(min(sourceSize.width, sourceSize.height))
            for stroke in b.strokes {
                let r = min(max(stroke.resolvedRadius(fallbackSize: b.size), 0), 1)
                let pointFirst = Int32(points.count)
                // Pressure only scales the radius (§4.1). Absent pressure is a constant 1 so the
                // kernel has no second layout to handle.
                let n = stroke.points.count / 2
                var lo = SIMD4<Float>(Float.infinity, Float.infinity, 0, 0)
                var hi = SIMD4<Float>(-Float.infinity, -Float.infinity, 0, 0)
                for i in 0..<n {
                    let x = Float(stroke.points[i * 2])
                    let y = Float(stroke.points[i * 2 + 1])
                    let p = i < stroke.pressure.count ? max(stroke.pressure[i], 0.02) : 1
                    points.append(SIMD4(x, y, p, 0))
                    lo.x = min(lo.x, x); lo.y = min(lo.y, y)
                    hi.x = max(hi.x, x); hi.y = max(hi.y, y)
                }
                // The bounding box is grown by the radius in *its own* axis units: the radius is a
                // short-edge length, so it covers `r·minSide/W` in x and `r·minSide/H` in y.
                if n > 0 {
                    let rx = Float(r * minSide / Double(max(sourceSize.width, 1)))
                    let ry = Float(r * minSide / Double(max(sourceSize.height, 1)))
                    lo.x -= rx; lo.y -= ry
                    hi.x += rx; hi.y += ry
                } else {
                    lo = .zero
                    hi = .zero
                }
                strokes.append(MaskStrokeDescU(
                    meta: SIMD4(pointFirst, Int32(n), stroke.closed ? 1 : 0, 0),
                    misc: SIMD4(Float(r), Float(min(max(stroke.feather, 0), 0.999)),
                                Float(min(max(stroke.flow, 0), 1)), stroke.erase ? 1 : 0),
                    bmin: lo, bmax: hi))
            }
            return MaskShapeDescU(meta: SIMD4(2, invert, op, 0),
                                  p0: SIMD4(Float(first), Float(b.strokes.count), 0, 0),
                                  p1: SIMD4(feather, 0, 0, 0))
        case .colorRange(let g):
            let first = Int32(colours.count)
            for s in g.metricSamples {
                colours.append(SIMD4(Float(s[0]), Float(s[1]), Float(s[2]), 0))
            }
            return MaskShapeDescU(meta: SIMD4(3, invert, op, 0),
                                  p0: SIMD4(Float(first), Float(g.metricSamples.count),
                                            Float(max(g.tolerance, 0)),
                                            Float(min(max(g.smoothness, 0), 1))),
                                  p1: SIMD4(feather, 0, 0, 0))
        case .luminanceRange(let g):
            // An inverted pair is repaired here, once, so the kernel and every reference agree on
            // the same ordered window (§4.5).
            let o = g.ordered
            return MaskShapeDescU(meta: SIMD4(4, invert, op, 0),
                                  p0: SIMD4(Float(o.low), Float(o.high),
                                            Float(o.lowFeather), Float(o.highFeather)),
                                  p1: SIMD4(feather, 0, 0, 0))
        case .semantic(let s):
            // 005e: kind 5 samples the OS raster at this component's slice, then applies `softEdge`.
            // No raster ⇒ kind −1, i.e. exactly the pre-005e "zero coverage, never a guess".
            guard let slice else {
                return MaskShapeDescU(meta: SIMD4(-1, invert, op, 0), p0: .zero, p1: .zero)
            }
            return MaskShapeDescU(meta: SIMD4(5, invert, op, 0),
                                  p0: SIMD4(Float(slice), 0, 0, 0),
                                  p1: SIMD4(Float(min(max(s.softEdge, 0), 1)), feather, 0, 0))
        case .unsupported:
            // Not evaluated by this pass: zero coverage, never a guess.
            return MaskShapeDescU(meta: SIMD4(-1, invert, op, 0), p0: .zero, p1: .zero)
        }
    }

    private func adjustDesc(_ a: LocalAdjustments, enabled: Bool, globalGain: Float) -> LocalAdjustU {
        let gain = a.gain
        // 056: `hasSceneLinearWork`, not `!isIdentity` — a mask whose only sliders are hue/saturation
        // has nothing for S1.6 to do, and sending it through `local_adjust` would round pixels at the
        // neutral settings instead of copying them. 159 adds contrast to that list: it is S2.5's
        // slider now, so a contrast-only mask must leave S1.6's identity branch alone.
        let sceneLinearWork = a.amount > 0 && (a.exposure != 0 || a.temperature != 0 || a.tint != 0
            || a.highlights != 0 || a.midtones != 0 || a.shadows != 0
            || a.whites != 0 || a.blacks != 0)
        let active = enabled && sceneLinearWork
        // 581 — the local lifts now run **the global chain**: 306's normalized Gaussians, 299/306b's
        // difference shoulder and the same `travelEV` gate. `s1_6_local` evaluates the identical
        // `band_weights` + `high_shoulder_ev` expression S2 does, so one slider number is one
        // operation whether a mask or the 调整 card names it. (Before this, `maskTravelEV` carried
        // 074's 0.90 / 0.70 / 0.60 and pinned 中间调 to 0.)
        let d = S2Regions.travelEV(shadows: a.shadows, midtones: a.midtones, highlights: a.highlights)
        let k = S2Regions.highSlope(highlights: a.highlights)
        return LocalAdjustU(
            a: SIMD4(gain.r, gain.g, gain.b, Float(min(max(a.amount, 0), 100) / 100)),
            b: SIMD4(Float(a.contrast), Float(d.high), Float(d.shadow), Float(a.whites)),
            // `.y` is the contrast travel: the EV of bend at `|contrast| = 100`, derived from the
            // axis' own end points exactly as 0107's `S2Contrast.travel` does (8 EV of tone map over
            // display white 0 EV and the black end −8 EV ⇒ 1.0 EV). Passed, not baked into the kernel,
            // for the same reason S2 takes it from the CPU: an axis that moves must move both stages.
            //
            // 147 — `.z` is the gain product the mask's whites/contrast windows divide out: S1's global
            // exposure × this mask's own local exposure. Without it a masked `+0.5 EV` and a global
            // `+0.5 EV` read the windows on different luminances (measured: 4 codes apart, the pin at
            // `LocalColorStageTests:577`).
            c: SIMD4(Float(LightGroup.blacksKernelValue(a.blacks)), Float(Self.localContrastTravelEV),
                     globalGain * Float(pow(2.0, a.exposure)), active ? 1 : 0),
            d: SIMD4(Float(d.mid), Float(k), 0, 0))
    }

    /// 079 §2.1.2 — `S2Contrast.travel`'s derivation (`8/(whiteEV − blackEV)`, feat/contrast-0107
    /// commit `06c5a6b`), repeated here only because that type does not exist on this branch yet. The
    /// masked contrast and S2's contrast have to be the *same* bend; when 0107 merges this becomes a
    /// reference to `S2Contrast.travel` and nothing else changes.
    static let localContrastTravelEV: Double = 8.0 / (0.0 - (-8.0))

    /// 056 — S3.5's descriptor. `enabled` is false for a mask with no hue/saturation, so the kernel
    /// skips it before reading the atlas: a mask with only exposure costs nothing in that pass.
    private func colorAdjustDesc(_ a: LocalAdjustments, enabled: Bool) -> LocalColorU {
        let active = enabled && a.amount > 0 && a.contributesLocalColor
        return LocalColorU(a: SIMD4(Float(a.hue), Float(a.saturation),
                                    Float(min(max(a.amount, 0), 100) / 100), active ? 1 : 0))
    }

    private func buffer<T>(_ values: [T], _ label: String) throws -> MTLBuffer {
        let length = MemoryLayout<T>.stride * values.count
        guard let b = device.makeBuffer(bytes: values, length: length, options: .storageModeShared) else {
            throw RenderError.allocationFailed(label)
        }
        return b
    }

    private func atlasTexture(for table: MaskTable, size: ImageSize,
                              cache: Bool = true) throws -> MTLTexture {
        let key = "\(size.keyString)x\(table.ids.count)"
        if cache, let hit = atlasPool, hit.key == key { return hit.texture }

        let desc = MTLTextureDescriptor()
        desc.textureType = .type2DArray
        desc.pixelFormat = .r16Float
        desc.width = size.width
        desc.height = size.height
        desc.arrayLength = max(1, table.ids.count)
        desc.mipmapLevelCount = 1
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .shared
        guard let t = device.makeTexture(descriptor: desc) else {
            throw RenderError.allocationFailed("mask atlas \(key)")
        }
        if cache { atlasPool = (key, t) }
        return t
    }

    private func encodeAtlas(cb: MTLCommandBuffer, into atlas: MTLTexture, from src: MTLTexture,
                             table: MaskTable, plan: Plan, edit: EditModel,
                             semantics: SemanticResolution) throws -> MaskStageReport {
        var report = MaskStageReport()
        let count = table.ids.count
        let canvas = plan.canvas

        // 1 — the pointwise coverage of 005b/005c, unchanged: `opacity · combine · invert`.
        //
        // Two entry points, chosen by the same condition S0 uses (`s0Rotates`): the rotating
        // instantiation turns the pixel offsets, the other has no `× frameSize` / `÷ frameSize` in it
        // and therefore reproduces the recorded atlases bit for bit at `straighten == 0`. 派单 080:
        // the atlas kept turning `uv − ½` after 073 moved S0 to pixels, so a 7° straighten on a
        // 9504×6336 frame evaluated the mask 273 px away from the pixels it selected.
        let atlasRotates = s0Rotates(edit)
        let atlasFunction = atlasRotates ? "s1_5_mask_atlas_rot" : "s1_5_mask_atlas"
        let p = try kernels.pipeline(file: "s1_5_mask_atlas", function: atlasFunction)
        var params = MaskAtlasParams(
            a: SIMD4(Float(canvas.width), Float(canvas.height), plan.origin.x, plan.origin.y),
            b: SIMD4(Float(plan.content.width), Float(plan.content.height),
                     Float(sourceSize.width), Float(sourceSize.height)),
            c: SIMD4(Float(plan.crop.left), Float(plan.crop.top),
                         Float(plan.crop.width), Float(plan.crop.height)),
            d: SIMD4(costheta(edit), sintheta(edit),
                     edit.geometry.flipHorizontal ? 1 : 0, edit.geometry.flipVertical ? 1 : 0),
            // e.y: the document's quarter turn, so the atlas un-turns its position exactly where S0
            // does (P0-10 / 080: one turn, two stages).
            e: SIMD4(Int32(count), Int32(edit.geometry.quarterTurns), 0, 0),
            // Masks live in the *frame* (§4). A 1:1 window must therefore evaluate them through the
            // same frame-relative mapping S0 used, or the selection would slide with the window.
            f: SIMD4(plan.frameSize.x, plan.frameSize.y, plan.frameOrigin.x, plan.frameOrigin.y),
            // 147: the picture predicates read the sample on the decoder's light (`sample / g`), so a
            // luma/colour selection is the same selection at every EV. `g == 1` divides by one.
            g: SIMD4(Float(edit.light.exposureGain), 0, 0, 0))
        guard let enc = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
        enc.setComputePipelineState(p)
        enc.setTexture(src, index: 0)
        enc.setTexture(atlas, index: 1)
        // 005e: the resolved mattes (or the 1×1 stand-in). The kernel only samples this for kind 5.
        enc.setTexture(try semanticTexture(for: semantics.rasters), index: 2)
        enc.setBytes(&params, length: MemoryLayout<MaskAtlasParams>.stride, index: 0)
        enc.setBuffer(table.maskBuffer, offset: 0, index: 1)
        enc.setBuffer(table.shapeBuffer, offset: 0, index: 2)
        enc.setBuffer(table.strokeBuffer, offset: 0, index: 3)
        enc.setBuffer(table.pointBuffer, offset: 0, index: 4)
        enc.setBuffer(table.colourBuffer, offset: 0, index: 5)
        dispatch(enc, p, canvas)
        enc.endEncoding()
        report.atlasPasses.append(atlasFunction)

        // 2 — mask-level feather: a separable box blur, edge-clamped, radius per slice (§3.4/§4.6).
        // Skipped entirely when no mask asks for it, which is what keeps `feather = 0` bit-identical
        // to the 005c output: no pass runs, so nothing can round differently.
        let radii = table.masks.prefix(count).map { max(0, Int($0.misc.y.rounded())) }
        report.featherMaskCount = radii.filter { $0 > 0 }.count
        if report.featherMaskCount > 0 {
            let tmp = try scratch("mask-blur", width: canvas.width, height: canvas.height,
                                  format: .r16Float, arrayLength: count, asArray: true)
            // A segment is at least as long as the window, so the warm-up cost never dominates the
            // sliding sum; 64 px granularity keeps the thread count a multiple of the SIMD width.
            let segment = max(256, ((2 * (radii.max() ?? 0) + 63) / 64) * 64)
            // 081 — the window the two halves have to visit: the union of the slices' boxes, grown by
            // the widest radius, snapped outward to the *existing* segment lattice (the kernels derive
            // their segment from `gid`, so a lattice that moved would be a different running sum).
            var boxX0 = canvas.width, boxY0 = canvas.height, boxX1 = 0, boxY1 = 0
            var rMax = 0
            for (i, m) in table.masks.prefix(count).enumerated() {
                let r = radii[i]
                guard r > 0 else { continue }
                boxX0 = min(boxX0, Int(m.rect.x)); boxY0 = min(boxY0, Int(m.rect.y))
                boxX1 = max(boxX1, Int(m.rect.z)); boxY1 = max(boxY1, Int(m.rect.w))
                rMax = max(rMax, r)
            }
            // Nothing to blur (every mask has radius 0): the passes are already skipped above.
            if boxX1 <= boxX0 { boxX1 = boxX0 + 1; boxY1 = boxY0 + 1 }
            let hGroupX0 = max(0, (boxX0 - rMax) / segment)
            let hGroupX1 = min((canvas.width + segment - 1) / segment,
                               (boxX1 + rMax + segment - 1) / segment)
            let vSegY0 = max(0, boxY0 / segment)
            let vSegY1 = min((canvas.height + segment - 1) / segment,
                             (boxY1 + segment - 1) / segment)
            // Rows the horizontal half must produce: every row the vertical half will *walk*, which
            // starts one segment below the box (the vertical pass keeps its whole-segment loop and
            // only confines its stores).
            var hRow0 = max(0, vSegY0 * segment - rMax)
            let hRow1 = min(canvas.height, min(canvas.height, vSegY1 * segment) + rMax)
            if hRow0 >= hRow1 { hRow0 = max(0, hRow1 - 1) }
            let hGroups = MTLSize(width: max(1, hGroupX1 - hGroupX0),
                                  height: max(1, (hRow1 - hRow0 + 31) / 32), depth: count)
            let vGroups = MTLSize(width: max(1, (boxX1 - boxX0 + 31) / 32),
                                  height: max(1, vSegY1 - vSegY0), depth: count)
            var bp = MaskBlurParams(a: SIMD4(Int32(canvas.width), Int32(canvas.height),
                                             Int32(segment), Int32(count)),
                                    b: SIMD4(0, 0, 0, 0))
            let passes: [(String, MTLTexture, MTLTexture, MTLSize, MTLSize, SIMD4<Int32>)] = [
                ("s1_7_mask_blur_h", atlas, tmp, hGroups,
                 MTLSize(width: 1, height: 32, depth: 1),
                 SIMD4(Int32(hGroupX0), Int32(hRow0), 0, 0)),
                ("s1_7_mask_blur_v", tmp, atlas, vGroups,
                 MTLSize(width: 32, height: 1, depth: 1),
                 SIMD4(Int32(boxX0), Int32(vSegY0), 0, 0)),
            ]
            for (fn, source, destination, groups, threads, origin) in passes {
                let pipe = try kernels.pipeline(file: "s1_7_mask_neighbourhood", function: fn)
                guard let e = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
                e.setComputePipelineState(pipe)
                e.setTexture(source, index: 0)
                e.setTexture(destination, index: 1)
                // The window's origin, in the pass's own lattice units (segment index for the axis
                // that walks segments, pixel index for the other). The window is always a *subset*
                // of the lattice — when the box is the whole canvas it degenerates to the old
                // dispatch, with a zero origin.
                bp.b = origin
                e.setBytes(&bp, length: MemoryLayout<MaskBlurParams>.stride, index: 0)
                e.setBuffer(table.maskBuffer, offset: 0, index: 1)
                e.dispatchThreadgroups(groups, threadsPerThreadgroup: threads)
                e.endEncoding()
                report.atlasPasses.append(fn)
            }
        }

        // 3 — guided refine, one mask at a time (§4.6): regression at 1/q, bilinear coefficient
        // upsample, full-resolution reconstruction. The atlas stays a full-frame pass on purpose: a
        // neighbourhood operator needs a complete input, and only S1.6 (pointwise) is worth tiling.
        let refineMasks = table.masks.prefix(count).filter { $0.misc.z > 0 && $0.misc.w >= 0.5 }
        report.refineMaskCount = refineMasks.count
        if report.refineMaskCount > 0 {
            try encodeRefine(cb: cb, atlas: atlas, guide: src, table: table,
                             canvas: canvas, report: &report)
        }

        // 4 — the receipts: per-mask bounds (halo included) and the dependency they justify.
        let mapping = canvasMapping(edit, plan)
        for m in edit.activeMasks {
            if let r = MaskBounds.canvasRect(for: m, mapping: mapping) { report.bounds[m.id] = r }
        }
        // 081 — how much of a full-canvas dispatch this atlas actually evaluated. Summed over the
        // boxes the *kernel* was given (`table.masks`, not `report.bounds`): the number has to
        // describe the dispatch, or it is not a receipt for the saving it claims.
        report.atlasRasterPixels = table.masks.prefix(count).reduce(0) { acc, m in
            let w = max(0, Int(m.rect.z) - Int(m.rect.x))
            let h = max(0, Int(m.rect.w) - Int(m.rect.y))
            return acc + w * h
        }
        report.atlasCanvasPixels = canvas.pixelCount * max(count, 1)
        report.atlasDependency = table.dependency
        return report
    }

    /// §4.6's guided filter, per mask, with every buffer named for what it holds.
    private func encodeRefine(cb: MTLCommandBuffer, atlas: MTLTexture, guide: MTLTexture,
                              table: MaskTable, canvas: ImageSize,
                              report: inout MaskStageReport) throws {
        let q = 4
        let qW = (canvas.width + q - 1) / q
        let qH = (canvas.height + q - 1) / q
        let packed = try scratch("refine-packed", width: qW, height: qH, format: .rgba16Float)
        let statsA = try scratch("refine-statsA", width: qW, height: qH, format: .rgba16Float)
        let statsB = try scratch("refine-statsB", width: qW, height: qH, format: .rgba16Float)
        let coeffA = try scratch("refine-coeffA", width: qW, height: qH, format: .rgba16Float)
        let coeffB = try scratch("refine-coeffB", width: qW, height: qH, format: .rgba16Float)

        for (slice, m) in table.masks.prefix(table.ids.count).enumerated() where m.misc.z > 0 {
            let strength = min(max(m.misc.z, 0), 1)
            var rp = RefineParams(
                a: SIMD4(Int32(canvas.width), Int32(canvas.height), Int32(q),
                         Int32(max(1, (m.misc.w / Float(q)).rounded()))),
                // The guided filter's luma, in the **working** primaries (075 batch B): this is the
                // only luma weight outside a kernel file, which is why it was the easiest one to miss.
                b: SIMD4(Float(MaskRadius.guidedEpsilon(Double(strength))),
                         Float(HDRCurve.lumaWeights.r), Float(HDRCurve.lumaWeights.g),
                         Float(HDRCurve.lumaWeights.b)),
                c: SIMD4(strength, Float(slice), 0, 0),
                // One thread per column/row in the 1/q domain: the q-domain rows are at most a few
                // hundred texels, so a single running sum per thread beats a segmented dispatch.
                d: SIMD4(Int32(qW), Int32(qH), 1, 0))

            // (a) pack (I, p, I², I·p) at 1/q directly from the atlas slice, then the two separable
            //     box means of the window.
            let pack = try kernels.pipeline(file: "s1_7_mask_neighbourhood", function: "s1_7_refine_pack")
            guard let e0 = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
            e0.setComputePipelineState(pack)
            e0.setTexture(guide, index: 0)
            e0.setTexture(atlas, index: 1)
            e0.setTexture(packed, index: 2)
            e0.setBytes(&rp, length: MemoryLayout<RefineParams>.stride, index: 0)
            dispatch(e0, pack, ImageSize(width: qW, height: qH))
            e0.endEncoding()
            report.atlasPasses.append("s1_7_refine_pack")

            try boxPass(cb: cb, from: packed, to: statsA, params: &rp, qW: qW, qH: qH,
                        name: "s1_7_box4_h", report: &report)
            try boxPass(cb: cb, from: statsA, to: statsB, params: &rp, qW: qW, qH: qH,
                        name: "s1_7_box4_v", report: &report)

            // (c) a, b from the window stats (single-channel guide ⇒ scalar coefficients).
            let coeff = try kernels.pipeline(file: "s1_7_mask_neighbourhood", function: "s1_7_refine_coeff")
            guard let e1 = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
            e1.setComputePipelineState(coeff)
            e1.setTexture(statsB, index: 0)
            e1.setTexture(coeffA, index: 1)
            e1.setBytes(&rp, length: MemoryLayout<RefineParams>.stride, index: 0)
            dispatch(e1, coeff, ImageSize(width: qW, height: qH))
            e1.endEncoding()
            report.atlasPasses.append("s1_7_refine_coeff")

            // (d) smooth the coefficients over the same window, then reconstruct at full resolution.
            try boxPass(cb: cb, from: coeffA, to: coeffB, params: &rp, qW: qW, qH: qH,
                        name: "s1_7_box4_h", report: &report)
            try boxPass(cb: cb, from: coeffB, to: coeffA, params: &rp, qW: qW, qH: qH,
                        name: "s1_7_box4_v", report: &report)

            let apply = try kernels.pipeline(file: "s1_7_mask_neighbourhood", function: "s1_7_refine_apply")
            guard let e2 = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
            e2.setComputePipelineState(apply)
            e2.setTexture(guide, index: 0)
            e2.setTexture(coeffA, index: 1)
            e2.setTexture(atlas, index: 2)
            e2.setBytes(&rp, length: MemoryLayout<RefineParams>.stride, index: 0)
            dispatch(e2, apply, canvas)
            e2.endEncoding()
            report.atlasPasses.append("s1_7_refine_apply")
        }
    }

    private func boxPass(cb: MTLCommandBuffer, from source: MTLTexture, to destination: MTLTexture,
                         params: inout RefineParams, qW: Int, qH: Int, name: String,
                         report: inout MaskStageReport) throws {
        let pipe = try kernels.pipeline(file: "s1_7_mask_neighbourhood", function: name)
        let horizontal = name.hasSuffix("_h")
        let groups = horizontal
            ? MTLSize(width: max(1, qW / 32 + 1), height: qH, depth: 1)
            : MTLSize(width: qW, height: max(1, qH / 32 + 1), depth: 1)
        let threads = horizontal ? MTLSize(width: 32, height: 1, depth: 1)
                                 : MTLSize(width: 1, height: 32, depth: 1)
        guard let e = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
        e.setComputePipelineState(pipe)
        e.setTexture(source, index: 0)
        e.setTexture(destination, index: 1)
        e.setBytes(&params, length: MemoryLayout<RefineParams>.stride, index: 0)
        e.dispatchThreadgroups(groups, threadsPerThreadgroup: threads)
        e.endEncoding()
        report.atlasPasses.append(name)
    }

    /// Whole-texture copy between a 2-D texture and one slice of the atlas array.
    private func copy(cb: MTLCommandBuffer, from: MTLTexture, slice: Int, to: MTLTexture,
                      size: ImageSize) throws {
        guard let blit = cb.makeBlitCommandEncoder() else { throw RenderError.commandBufferFailed }
        blit.copy(from: from, sourceSlice: slice, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: size.width, height: size.height, depth: 1),
                  to: to, destinationSlice: 0, destinationLevel: 0,
                  destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding()
    }

    private func copy(cb: MTLCommandBuffer, from: MTLTexture, to: MTLTexture, slice: Int,
                      size: ImageSize) throws {
        guard let blit = cb.makeBlitCommandEncoder() else { throw RenderError.commandBufferFailed }
        blit.copy(from: from, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: size.width, height: size.height, depth: 1),
                  to: to, destinationSlice: slice, destinationLevel: 0,
                  destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding()
    }

    /// Cached scratch textures for the neighbourhood passes, keyed by label + description. They only
    /// exist when a mask actually asks for feather/refine, and they are dropped when the canvas
    /// changes, so a preview-sized graph never holds export-sized buffers.
    private var scratchTextures: [String: MTLTexture] = [:]

    /// 566-A §24/§26 — the **source pass**: decoded linear sRGB → working primaries, then the black
    /// offset, memoised by `(identity, blackOffset, primariesVersion)`. `transientOnly` is the
    /// `stopBefore` probe: it may compute the exact buffer but must not replace the on-screen memo.
    ///
    /// The matrix is 075's exit matrix, moved off S0. Everything above this pass — the denoiser, 修复,
    /// S0, S1 — now reads working-primaries values, and `blackOffset` is still added *before* S1's
    /// exposure gain. Because the matrix is not optional the pass always runs on a render; only the
    /// additive tail disappears at `offset == 0`.
    private func sourcePass(cb: MTLCommandBuffer, from source: MTLTexture, identity: String,
                            offset: Double, transientOnly: Bool) throws -> MTLTexture {
        let w = source.width, h = source.height
        let generation = RenderGraph.primariesVersion
        if !transientOnly, let cache = sourcePassCache,
           cache.identity == identity, cache.offset == offset,
           cache.primariesVersion == generation,
           cache.width == w, cache.height == h {
            return cache.texture
        }
        let out: MTLTexture
        if transientOnly {
            out = try scratch("source-pass-transient", width: w, height: h,
                              format: .rgba32Float)
        } else {
            out = try makeSourcePassTexture(width: w, height: h)
        }
        let pso = try kernels.pipeline(file: "s1_4_black_offset", function: "s1_4_black_offset")
        guard let enc = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
        enc.setComputePipelineState(pso)
        enc.setTexture(source, index: 0)
        enc.setTexture(out, index: 1)
        var value = Float(offset)
        enc.setBytes(&value, length: MemoryLayout<Float>.stride, index: 0)
        // The one matrix, from `ColorPrimaries` — no literals here or in the kernel. It is
        // white-point preserving (row sums 1), and the kernel writes an exactly neutral texel
        // through unchanged so the float32 evaluation cannot cost it a half-float code (§28).
        var primaries = RenderGraph.primariesMatrix(from: ColorPrimaries.decoded,
                                                    to: ColorPrimaries.working)
        enc.setBytes(&primaries, length: MemoryLayout<simd_float4x4>.stride, index: 1)
        dispatch(enc, pso, ImageSize(width: w, height: h))
        enc.endEncoding()
        if !transientOnly {
            sourcePassCache = SourcePassCache(identity: identity, offset: offset,
                                              primariesVersion: generation,
                                              width: w, height: h, texture: out)
        }
        return out
    }

    /// 566-A §26 — the generation of the source pass's colour conversion. Bumping it invalidates the
    /// source-pass and S1.5 memos (a matrix change must never serve a texture computed with the old
    /// one); it is in both keys, so "the key includes it" is checkable, not a comment.
    static let primariesVersion = 1

    /// 566-A §24/§26 — the S1.5 memo's identity: the decoder's digest, the black offset the source
    /// was lifted by, the source pass's primaries generation and the operator generation. All four
    /// move the picture the operator computes. Exposed so a test can assert the strings really
    /// differ — "the key includes it" must be checkable, not a comment.
    static func denoiseBaseKey(identity: String, blackOffset: Double) -> String {
        "\(identity)|src=p\(primariesVersion)"
            + "|boff=\(String(format: "%.5f", blackOffset))"
            + "|gmw=v\(PostDenoise.tuningVersion)"
    }

    /// The full `(decodeIdentity, blackOffset, nr, cnr, tuningVersion)` tuple §24 names. The two
    /// amounts are included for the assertion and for a caller reasoning about the memo; the graph
    /// keeps `base` under `denoiseBaseKey` and compares the amounts as fields, because §13 makes
    /// them one pointwise mix and a slider tick must not re-run the operator.
    static func denoiseSourceKey(identity: String, blackOffset: Double,
                                 luma: Double, chroma: Double) -> String {
        denoiseBaseKey(identity: identity, blackOffset: blackOffset) + ":\(luma):\(chroma)"
    }

    /// 584 — S1.5's fast path: answer a frame from `gmwCache.result` **before** paying the source
    /// pass. The source pass is the 965 MB float32 memo; it is only needed when the operator's base
    /// has to be (re)built or when a new amount pair has to be mixed from it. Both are "the document
    /// moved", not "the canvas moved", so a pan/zoom frame costs neither.
    private func denoisedSourceResolved(cb: MTLCommandBuffer, from source: MTLTexture,
                                        identity: String, sourceOffset: Double, blackOffset: Double,
                                        luma: Double, chroma: Double,
                                        transientOnly: Bool) throws -> MTLTexture {
        let w = source.width, h = source.height
        let key = RenderGraph.denoiseBaseKey(identity: identity, blackOffset: blackOffset)
        if !transientOnly, let cache = gmwCache, cache.key == key,
           cache.width == w, cache.height == h,
           cache.luma == luma, cache.chroma == chroma {
            return cache.result
        }
        let passed = try sourcePass(cb: cb, from: source, identity: identity,
                                    offset: sourceOffset, transientOnly: transientOnly)
        return try denoisedSource(cb: cb, from: passed, identity: identity,
                                  blackOffset: blackOffset, luma: luma, chroma: chroma,
                                  transientOnly: transientOnly)
    }

    /// 566-A — the graph-owned, **source-sized** S1.5 result. It is not a pool texture: the memo, not
    /// the frame, owns it, so every zoom/window/exporter can sample the same denoised buffer.
    /// `rgba16Float` matches the decode format and `.private` is enough — nothing reads it on the CPU
    /// (S0 samples it on the GPU).
    /// 566-A §12 — S1.5's whole input is one picture: the decoded buffer (with the §24 black offset
    /// already added). The memo is keyed by `(identity, blackOffset, luma, chroma, tuningVersion,
    /// source size)`, and the operator's full-strength output is reused for every amount (§13 makes
    /// the amount a pointwise mix, so a slider tick is one cheap pass and never re-estimates σ).
    /// `transientOnly` is the `stopBefore` probe: it gets the exact denoised source but must not
    /// replace the on-screen memo.
    private func denoisedSource(cb: MTLCommandBuffer, from source: MTLTexture,
                                identity: String, blackOffset: Double,
                                luma: Double, chroma: Double,
                                transientOnly: Bool) throws -> MTLTexture {
        let w = source.width, h = source.height
        let key = RenderGraph.denoiseBaseKey(identity: identity, blackOffset: blackOffset)
        if !transientOnly, let cache = gmwCache, cache.key == key,
           cache.width == w, cache.height == h {
            if cache.luma == luma && cache.chroma == chroma { return cache.result }
            // 584 — the base is optional. With it, a slider tick is one pointwise mix; without it the
            // operator runs once more (same key, same picture) instead of serving a stale result.
            if let base = cache.base {
                try PostDenoise.mix(cb: cb, source: source, base: base,
                                    destination: cache.result, lumaNR: luma, chromaNR: chroma)
                gmwCache = GMWCache(key: key, luma: luma, chroma: chroma,
                                    width: w, height: h,
                                    base: base, result: cache.result)
                enforceMemoBudget()
                return cache.result
            }
        }

        let base: MTLTexture
        let result: MTLTexture
        if transientOnly {
            base = try scratch("gmw-transient-base", width: w, height: h, format: .rgba16Float)
            result = try scratch("gmw-transient-result", width: w, height: h, format: .rgba16Float)
        } else {
            base = try makeGMWResultTexture(width: w, height: h)
            result = try makeGMWResultTexture(width: w, height: h)
        }
        try PostDenoise.encodeBase(cb: cb, source: source, destination: base,
                                   scratch: { label, width, height, format in
                                       try scratch(label, width: width, height: height,
                                                   format: format)
                                   })
        try PostDenoise.mix(cb: cb, source: source, base: base,
                            destination: result, lumaNR: luma, chromaNR: chroma)
        if !transientOnly {
            gmwCache = GMWCache(key: key, luma: luma, chroma: chroma,
                                width: w, height: h, base: base, result: result)
            enforceMemoBudget()
        }
        return result
    }

    /// 566-A §26 — the source pass's result is **float32**, not float16. It carries the 075 matrix,
    /// and S0 resamples it. Storing the converted value in half precision and then resampling is
    /// *not* the same arithmetic as resampling the decoder's half-precision source and converting
    /// afterwards: the quantization lands on the other side of the interpolation. On a 480×360
    /// synthetic frame that difference is ~5 half-float steps at the vignette probe (0.28 luma),
    /// which is enough to move a window-vs-whole ratio past its 0.2 % tolerance. Float32 here keeps
    /// the conversion linear through the resample, at the cost of this one source-sized memo.
    private func makeSourcePassTexture(width: Int, height: Int) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float,
                                                            width: max(1, width),
                                                            height: max(1, height),
                                                            mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        guard let t = device.makeTexture(descriptor: desc) else {
            throw RenderError.allocationFailed("source-pass:\(width)x\(height)")
        }
        return t
    }

    private func makeGMWResultTexture(width: Int, height: Int) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float,
                                                            width: max(1, width),
                                                            height: max(1, height),
                                                            mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        guard let t = device.makeTexture(descriptor: desc) else {
            throw RenderError.allocationFailed("gmw-result:\(width)x\(height)")
        }
        return t
    }

    private func scratch(_ label: String, width: Int, height: Int, format: MTLPixelFormat,
                         arrayLength: Int = 1, asArray: Bool = false) throws -> MTLTexture {
        let key = "\(label):\(width)x\(height):\(format.rawValue):\(arrayLength):\(asArray)"
        if let hit = scratchTextures[key] { return hit }
        if scratchTextures.count > 64 { scratchTextures.removeAll() }
        let desc = MTLTextureDescriptor()
        // A one-slice array is still an array: binding a `type2D` texture where the kernel declares
        // `texture2d_array` is not an error Metal reports, it is an error it renders as zeros.
        desc.textureType = (asArray || arrayLength > 1) ? .type2DArray : .type2D
        desc.pixelFormat = format
        desc.width = max(1, width)
        desc.height = max(1, height)
        desc.arrayLength = max(1, arrayLength)
        desc.mipmapLevelCount = 1
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        guard let t = device.makeTexture(descriptor: desc) else {
            throw RenderError.allocationFailed(key)
        }
        scratchTextures[key] = t
        return t
    }

    /// 171 — the 3-D sibling of `scratch` for the bilateral grid. The key carries the depth, so two
    /// grids of the same width and height but a different z resolution cannot alias.
    private func scratch3D(_ label: String, width: Int, height: Int, depth: Int,
                           format: MTLPixelFormat) throws -> MTLTexture {
        let key = "\(label):\(width)x\(height)x\(depth):\(format.rawValue):3d"
        if let hit = scratchTextures[key] { return hit }
        if scratchTextures.count > 64 { scratchTextures.removeAll() }
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = format
        desc.width = max(1, width)
        desc.height = max(1, height)
        desc.depth = max(1, depth)
        desc.mipmapLevelCount = 1
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        guard let t = device.makeTexture(descriptor: desc) else {
            throw RenderError.allocationFailed(key)
        }
        scratchTextures[key] = t
        return t
    }

    /// The tiling material of the two mask keys: empty for `.off`, so the 005c keys (and the recorded
    /// goldens) do not move.
    private func maskTilingSuffix(options: RenderOptions, table: MaskTable?) -> String {
        guard options.maskTiling != .off, let table else { return "" }
        let grid = TileGrid.forScale(options.scale)
        return "|" + grid.keyString + ";" + table.dependency.keyString
    }

    /// §3.4 step 3: which tiles S1.6 has to write.
    private func localTilePlan(edit: EditModel, plan: Plan, options: RenderOptions) -> TilePlan {
        let canvas = plan.canvas
        let full = TilePlan.fullFrame(canvas)
        // Only `.tiles` tiles a cold frame: see `MaskTiling` and the cost note for the measurement
        // that made `.auto` incremental-only.
        guard options.maskTiling == .tiles else { return full }

        let active = edit.activeMasks
        let adjusted = active.filter { !$0.adjustments.isIdentity }
        guard !adjusted.isEmpty else { return full }

        // The dependency closure: a mask that consumes another mask's selection is only correct if
        // its producer is in the union of bounds as well (§3.4 step 4). With M4's edgeless graph the
        // closure is the identity, which is exactly why it is tested on a synthetic chain.
        let graph = MaskGraph.from(active)
        let order = graph.executionOrder(for: Set(adjusted.map(\.id)))
        guard !order.isEmpty else { return full }
        let needed = active.filter { order.contains($0.id) }

        let mapping = canvasMapping(edit, plan)
        let dirty = MaskBounds.dirtySet(needed, mapping: mapping)
        guard !dirty.isEmpty else { return full }

        let grid = TileGrid.forScale(options.scale)
        let tiles = grid.tiles(covering: dirty, canvas: canvas)
        guard !tiles.isEmpty else { return full }
        let pixelCount = RectSet(tiles).unionPixelCount
        guard pixelCount > 0, pixelCount < canvas.pixelCount else { return full }
        return TilePlan(tiles: tiles, pixelCount: pixelCount, canvasPixelCount: canvas.pixelCount,
                        dependency: .pointwise, tiled: true)
    }

    /// Per-mask canvas bounds for the enabled masks (halo included) — the same numbers the atlas report
    /// carries, kept on the entry so a later frame can answer "which region holds this mask".
    private func localBounds(edit: EditModel, plan: Plan) -> [String: MaskRect] {
        let mapping = canvasMapping(edit, plan)
        var out: [String: MaskRect] = [:]
        for m in edit.activeMasks {
            if let r = MaskBounds.canvasRect(for: m, mapping: mapping) { out[m.id] = r }
        }
        return out
    }

    /// S0's mapping, in the form the bounds code needs — for the **frame**, never for the window.
    ///
    /// `MaskCanvasMapping` walks normalized source coordinates to canvas pixels; giving it the frame's
    /// size and the frame's origin inside the canvas is what makes its bounds comparable with the atlas
    /// pixels of a windowed render (the atlas also measures against the frame). Without a window both
    /// numbers are the content rect and its centring, i.e. exactly what 005c/005d used.
    private func canvasMapping(_ edit: EditModel, _ plan: Plan) -> MaskCanvasMapping {
        MaskCanvasMapping(geometry: edit.geometry, source: sourceSize,
                          content: plan.frameInCanvas, canvas: plan.canvas,
                          origin: (Double(plan.origin.x - plan.frameOrigin.x),
                                   Double(plan.origin.y - plan.frameOrigin.y)))
    }

    /// §3.4 step 3, the incremental case: which tiles hold the masks whose `applyKey` moved.
    /// `nil` means "not provably confined, do the full pass" — the conservative answer, which is why a
    /// wrong region can only cost time, never a pixel.
    private func incrementalTilePlan(previous: LocalEntry, applyKeys: [String: String],
                                     edit: EditModel, plan: Plan,
                                     options: RenderOptions) -> (plan: TilePlan, bounds: [String: MaskRect])? {
        guard previous.bounds.keys.sorted() == applyKeys.keys.sorted() else { return nil }
        let moved = applyKeys.filter { previous.applyKeys[$0.key] != $0.value }.map(\.key)
        guard !moved.isEmpty else { return nil }

        // The bounds of the masks that did not move must be *identical*, or their pixels would be left
        // stale inside a region no tile covers.
        let bounds = localBounds(edit: edit, plan: plan)
        for (id, old) in previous.bounds where !moved.contains(id) {
            guard bounds[id] == old else { return nil }
        }

        // A mask that moved has to be rewritten over its whole bounds — including the part where its
        // coverage is 0 and its old effect has to be undone.
        var dirty = RectSet()
        for id in moved where bounds[id] != nil { dirty.insert(bounds[id]!) }
        guard !dirty.isEmpty else { return nil }

        let grid = TileGrid.forScale(options.scale)
        let tiles = grid.tiles(covering: dirty, canvas: plan.canvas)
        guard !tiles.isEmpty else { return nil }
        let pixelCount = RectSet(tiles).unionPixelCount
        guard pixelCount > 0, pixelCount < plan.canvas.pixelCount else { return nil }
        let tilePlan = TilePlan(tiles: tiles, pixelCount: pixelCount,
                                canvasPixelCount: plan.canvas.pixelCount,
                                dependency: .pointwise, tiled: true)
        return (tilePlan, bounds)
    }

    /// One encoder, one dispatch per tile. `blitSource` is the `.load`: a **fresh** destination must
    /// first hold the source everywhere the tiles do not reach. An in-place update passes `false`,
    /// because the texture it writes already holds exactly those pixels — and that is the difference
    /// between tiling paying for itself and tiling merely moving the work around.
    private func encodeLocal(cb: MTLCommandBuffer, into out: MTLTexture, from src: MTLTexture,
                             atlas: MTLTexture, table: MaskTable, tilePlan: TilePlan,
                             blitSource: Bool) throws {
        if blitSource {
            guard let blit = cb.makeBlitCommandEncoder() else { throw RenderError.commandBufferFailed }
            blit.copy(from: src, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: out.width, height: out.height, depth: 1),
                      to: out, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
        }
        let p = try kernels.pipeline(file: "s1_6_local", function: "s1_6_local")
        let anyActive = table.adjust.contains { $0.c.w > 0.5 }
        guard let enc = cb.makeComputeCommandEncoder() else { throw RenderError.commandBufferFailed }
        enc.setComputePipelineState(p)
        enc.setTexture(src, index: 0)
        enc.setTexture(atlas, index: 1)
        enc.setTexture(out, index: 2)
        enc.setBuffer(table.adjustBuffer, offset: 0, index: 1)
        for tile in tilePlan.tiles {
            var params = LocalParamsU(a: SIMD4(anyActive ? 1 : 0, Int32(table.adjust.count),
                                               Int32(tile.x0), Int32(tile.y0)))
            enc.setBytes(&params, length: MemoryLayout<LocalParamsU>.stride, index: 0)
            dispatch(enc, p, ImageSize(width: tile.width, height: tile.height))
        }
        enc.endEncoding()
    }

    /// Render `edit` and hand back the atlas it produced: the same numbers S1.6 consumed, so a test
    /// (or `photonsctl maskdump`) can compare against the analytic reference instead of eyeballing a
    /// picture. `nil` when the document has no enabled mask — the stage does not exist then.
    public func maskAtlas(_ edit: EditModel,
                          options: RenderOptions = RenderOptions()) throws -> MaskAtlasDump? {
        try maskAtlasWithReport(edit, options: options)?.dump
    }

    /// The atlas **and** 005d's receipts (tile plan, bounds, the kernels that ran), from one render —
    /// so a test can prove "the tile path covered 18 % of the canvas" and "the pixels are identical to
    /// the full-frame path" about the same frame instead of two runs that might disagree.
    public func maskAtlasWithReport(_ edit: EditModel, options: RenderOptions = RenderOptions())
        throws -> (dump: MaskAtlasDump, report: MaskStageReport)? {
        guard edit.hasActiveMasks else { return nil }
        var opts = options
        opts.wantsPixels = false
        let result = try render(edit, options: opts)
        // Through the graph, not the pool: a frame the graph handed out may be the `showMask` slot, and
        // returning it straight to the pool is what handed the next frame the slot's texture (see
        // `TexturePool.own`).
        if let t = result.output { recycle(output: t) }
        guard let entry = atlasCache else { return nil }

        let tex = entry.texture
        let w = tex.width, h = tex.height
        var slices: [[Float]] = []
        slices.reserveCapacity(tex.arrayLength)
        for s in 0..<tex.arrayLength {
            var raw = [UInt16](repeating: 0, count: w * h)
            raw.withUnsafeMutableBytes { buf in
                tex.getBytes(buf.baseAddress!,
                             bytesPerRow: w * 2,
                             bytesPerImage: w * h * 2,
                             from: MTLRegionMake2D(0, 0, w, h),
                             mipmapLevel: 0,
                             slice: s)
            }
            slices.append(raw.map { Float(Float16(bitPattern: $0)) })
        }
        let dump = MaskAtlasDump(width: w, height: h, maskIDs: entry.ids, slices: slices)
        return (dump, result.maskReport ?? MaskStageReport())
    }

    // MARK: resource caches

    private struct LUTResource {
        let buffer: MTLBuffer
        let isIdentity: Bool
    }

    /// The four S1.7 tables, in one buffer, plus what says whether they still match the document.
    private struct HDRCurveTableCache {
        let buffer: MTLBuffer
        /// One key per table (W, R, G, B): the canonical text of that point list. Comparing four
        /// short strings is what keeps a drag to one rebuild instead of four.
        var keys: [String]
        var slopes: [Float]
        var identity: [Bool]
        var allIdentity: Bool { identity.allSatisfy { $0 } }
        var identityMask: Int { identity.enumerated().reduce(0) { $0 | ($1.element ? 1 << $1.offset : 0) } }
    }

    /// The S1.7 tables for `curve`, rebuilding only what moved.
    ///
    /// Measured on this machine (`swiftc -O`, the same code path, `HDRCurveTests` prints it in
    /// Debug): **one table 0.023 ms** (p95 0.024), **all four 0.099 ms** (p95 0.35) — a drag is one
    /// table, a document switch is four, and both are two orders below a frame. §6.4's budgets
    /// (0.5 ms / 2 ms) hold with ~20× margin. Under `-Onone` (how `swift test` runs) the same work
    /// is 2.4 ms / 8.9 ms, which is why the test's assertions are structural.
    ///
    /// The render path itself stays quiet: a per-frame `print` on a drag is one log line per frame.
    /// The identity mask (062): bit 0 = W, 1 = R, 2 = G, 3 = B, set for every table that is the
    /// identity. The kernel skips those tables outright — an identity step through the shaper would
    /// come back within 5e-7 and flip one fp16 bit at a rounding boundary, which is exactly what
    /// `HDRCurveTests` ⑩ measures. `forceCurveArithmetic` clears the mask, because the whole point of
    /// forcing the arithmetic path is to run the identity *through* the shaper.
    private func hdrCurveTables(for curve: CurveGroup) throws -> (buffer: MTLBuffer, slopes: [Float],
                                                                  isIdentity: Bool,
                                                                  identityMask: Int) {
        let n = CurveLUT.size
        let sliceBytes = n * MemoryLayout<Float>.size
        let points = curve.tables
        let keys = points.map { $0.map(\.keyString).joined(separator: ";") }

        if var cache = curveTablesCache, cache.buffer.length == CurveLUT.tableCount * sliceBytes {
            for t in 0..<CurveLUT.tableCount where cache.keys[t] != keys[t] {
                let table = CurveLUT.buildOne(points[t])
                cache.buffer.contents().advanced(by: t * sliceBytes).copyMemory(
                    from: table, byteCount: sliceBytes)
                cache.keys[t] = keys[t]
                cache.identity[t] = CurveLUT.isIdentityTable(table)
                cache.slopes[t] = CurveLUT.slope(of: table)
            }
            curveTablesCache = cache
            return (cache.buffer, cache.slopes, cache.allIdentity, cache.identityMask)
        }

        let tables = CurveLUT.build(curve)
        guard let b = device.makeBuffer(bytes: tables,
                                        length: tables.count * MemoryLayout<Float>.size,
                                        options: .storageModeShared) else {
            throw RenderError.allocationFailed("S1.7 curve tables")
        }
        let identity = (0..<CurveLUT.tableCount).map {
            CurveLUT.isIdentityTable(tables[$0 * n..<($0 + 1) * n])
        }
        let cache = HDRCurveTableCache(buffer: b, keys: keys, slopes: CurveLUT.slopes(tables),
                                       identity: identity)
        curveTablesCache = cache
        return (b, cache.slopes, cache.allIdentity, cache.identityMask)
    }

    /// The eight bands as S3.6 reads them (派单 076): three slider values in units and the reach towards
    /// each neighbour, in **OKLCh degrees**, from `HSLBands`.
    ///
    /// **Not cached.** The geometry (the eight centres and their reaches) is a constant — `HSLBands`'
    /// `static let` — so the only thing that changes per frame is 24 floats, and a 264-byte buffer per
    /// render is cheaper than a dictionary that would grow by one entry per slider tick during a drag
    /// (which is what the pre-076 `bandBuffers` cache did).
    private func hslBandBuffer(for color: ColorGroup) throws -> MTLBuffer {
        var words: [HSLBandU] = []
        words.reserveCapacity(ColorGroup.bandCount)
        for (i, band) in color.bands.prefix(ColorGroup.bandCount).enumerated() {
            let centre = HSLBands.centresDegrees[min(i, HSLBands.centresDegrees.count - 1)]
            let extent = HSLBands.extents[min(i, HSLBands.extents.count - 1)]
            words.append(HSLBandU(v: SIMD4(Float(band.hue), Float(band.saturation),
                                           Float(band.luminance), centre),
                                  e: SIMD4(extent.left, extent.right, 0, 0)))
        }
        guard let b = device.makeBuffer(bytes: words,
                                        length: MemoryLayout<HSLBandU>.stride * words.count,
                                        options: .storageModeShared) else {
            throw RenderError.allocationFailed("HSL bands")
        }
        return b
    }

    /// The eight bands as S3.4 reads them (2026-10-28, P0-4): **the same table**, with the 黑白混合
    /// value in `.v.x` where S3.6 puts the hue. The centres and reaches are `HSLBands`' constants, so
    /// the two stages cannot act on two different wheels; nothing is cached, for the reason
    /// `hslBandBuffer` gives (eight floats per frame is cheaper than a cache keyed by a dragging slider).
    private func bwBandBuffer(for color: ColorGroup) throws -> MTLBuffer {
        var words: [HSLBandU] = []
        words.reserveCapacity(ColorGroup.bandCount)
        for (i, band) in color.bands.prefix(ColorGroup.bandCount).enumerated() {
            let centre = HSLBands.centresDegrees[min(i, HSLBands.centresDegrees.count - 1)]
            let extent = HSLBands.extents[min(i, HSLBands.extents.count - 1)]
            words.append(HSLBandU(v: SIMD4(Float(band.mix), 0, 0, centre),
                                  e: SIMD4(extent.left, extent.right, 0, 0)))
        }
        guard let b = device.makeBuffer(bytes: words,
                                        length: MemoryLayout<HSLBandU>.stride * words.count,
                                        options: .storageModeShared) else {
            throw RenderError.allocationFailed("B&W mix bands")
        }
        return b
    }

    // MARK: primaries

    /// `ColorPrimaries` → `OutputPrimaries`. Exhaustive on purpose: adding an output target without
    /// teaching this switch about it is a **compile error**, which is the cheap half of 075 §3.2.
    static func outputPrimaries(_ target: OutputPrimaries) -> ColorPrimaries {
        switch target {
        case .sRGB: return .sRGB
        case .displayP3: return .displayP3
        case .rec2020: return .rec2020
        }
    }

    /// `source` primaries → `target` primaries, column-major, straight out of `ColorPrimaries`.
    ///
    /// **075 §3.2 — the silent identity is gone.** This used to be
    /// `guard from == .sRGB, to == .displayP3 else { return identity }`: one hard-written pair, and
    /// *everything else* — including the pair the migration was about to produce on every frame —
    /// fell through to the identity matrix, i.e. sRGB screens would have been handed Rec.2020 numbers
    /// with no error, no crash, and a test suite that only covered `sRGB → P3`.
    ///
    /// Now the table is `ColorPrimaries.conversion`, which is defined for **all nine** (source,
    /// target) pairs by construction (it is `toXYZ(target)⁻¹ · toXYZ(source)`), and there is no
    /// fallback branch left to be wrong:
    ///
    ///   · `source == target` returns the *exact* identity — `conversion` leaves a ~1e-16 residue on
    ///     the diagonal, and the identity case is the one where "no matrix at all" must be true, not
    ///     approximately true;
    ///   · every other pair is asserted to be a real conversion before it is returned: white-point
    ///     preserving (row sums 1) and **not** the identity. A failure here is a bug in the derivation
    ///     or in the enum, and there is no valid pixel output for either.
    static func primariesMatrix(from source: ColorPrimaries, to target: ColorPrimaries) -> simd_float4x4 {
        if source == target { return identityMatrix }
        let m = ColorPrimaries.conversion(from: source, to: target)
        precondition(m.preservesWhitePoint(within: 1e-9),
                     "\(source.rawValue) → \(target.rawValue) does not preserve the D65 white point — "
                     + "a converted neutral would change colour, which no output stage can fix")
        precondition(m.maxAbsoluteDifference(from: .identity) > 1e-6,
                     "\(source.rawValue) → \(target.rawValue) came out as the identity matrix — "
                     + "the exact failure 075 §3.2 was written about (a silent no-op conversion)")
        return simd_float4x4(columns: (SIMD4(Float(m[0, 0]), Float(m[1, 0]), Float(m[2, 0]), 0),
                                       SIMD4(Float(m[0, 1]), Float(m[1, 1]), Float(m[2, 1]), 0),
                                       SIMD4(Float(m[0, 2]), Float(m[1, 2]), Float(m[2, 2]), 0),
                                       SIMD4(0, 0, 0, 1)))
    }

    /// 097 — the per-plane DNG warp as a column-major uniform: columns 0/1/2 are the R/G/B
    /// `(kr0, kr1, kr2, kr3)`, column 3 is the normalized centre `(x, y, 0, 0)`. `nil` (or a profile
    /// that does not need our own warp) returns the identity, which the default entries never read.
    /// An RW2 profile fills all three columns with the same fitted inverse (Panasonic has no
    /// per-channel distortion data), so the same `s0_geometry_lens` entry point consumes it.
    static func lensMatrix(_ profile: LensProfile?) -> simd_float4x4 {
        guard let profile, profile.requiresOwnWarp, profile.planes.count >= 3 else {
            return identityMatrix
        }
        func column(_ plane: LensWarpPlane) -> SIMD4<Float> {
            SIMD4(Float(plane.kr0), Float(plane.kr1), Float(plane.kr2), Float(plane.kr3))
        }
        return simd_float4x4(columns: (column(profile.planes[0]),
                                       column(profile.planes[1]),
                                       column(profile.planes[2]),
                                       SIMD4(Float(profile.centerX), Float(profile.centerY), 0, 0)))
    }

    /// The 4×4 identity, in the same (column-major) shape `primariesMatrix` returns.
    static var identityMatrix: simd_float4x4 {
        simd_float4x4(columns: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0, 0, 0, 1)))
    }

    /// 183 — the keystone's three uniform rows: `(m00, m01, m02, flag)`, `(m10, m11, m12, 0)`,
    /// `(m20, m21, m22, 0)`, mapping **canvas-normalized → frame-normalized**.
    ///
    /// The two column scales are what makes the kernel a plain 3×3: S0's `uv` runs 0…1 over the
    /// *canvas*, which is only `inscribedRect()`'s fraction of the warped picture, so the matrix is
    /// `M⁻¹ · diag(width, height, 1)`. `nil` (both knobs at 0) is the identity with the flag clear —
    /// and the kernel skips the block on the flag, so no arithmetic runs and no recorded byte moves.
    static func keystoneMatrix(_ perspective: PerspectiveMap?)
        -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
        guard let perspective, perspective.hasWarp else {
            return (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0))
        }
        let rect = perspective.inscribedRect()
        let m = perspective.inverseMatrix
        // `M⁻¹ · A` with `A` the canvas box's own placement in the warped picture:
        // `(u, v) ↦ (rect.x + u·w, rect.y + v·h)`. One multiply per row, so the kernel stays 3×3.
        func row(_ i: Int, _ flag: Float) -> SIMD4<Float> {
            SIMD4(Float(m[i][0] * rect.width),
                  Float(m[i][1] * rect.height),
                  Float(m[i][0] * rect.x + m[i][1] * rect.y + m[i][2]),
                  flag)
        }
        return (row(0, 1), row(1, 0), row(2, 0))
    }

    /// 246 — a row-major 3×3 into the three `float4` rows `S0Params` carries. `flag` is set on the
    /// first row only (`h0.w` is the enable bit); the other two are 0, byte for byte what 183 did.
    static func matrixRows(_ m: [[Double]], flag: Float)
        -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
        func row(_ i: Int, _ w: Float) -> SIMD4<Float> {
            SIMD4(Float(m[i][0]), Float(m[i][1]), Float(m[i][2]), w)
        }
        return (row(0, flag), row(1, 0), row(2, 0))
    }
}

// MARK: - texture pool

/// How much texture memory a `RenderGraph` holds **between** frames.
///
/// 2026-10-28 (P1b) — the pool is bounded now, and this is the knob. It used to be append-only:
/// `recycle` grew a dictionary and nothing ever took a texture back, so a graph's footprint was the
/// high-water mark of every canvas it had ever rendered. On a 60 Mpx export one frame leaves eleven
/// 483 MB intermediates behind and the pool kept them for the life of the document (measured 10.6 GB
/// of Metal for a six-frame export — `local/perf/perf-baseline-2026-10-28.md` §5,
/// 「纹理池只增不减」).
///
/// Retention is capped in **bytes**, not in textures, because what a texture costs is its canvas and
/// a count-based cap is a different number at every zoom level: four 4.10 Mpx frames are 131 MB, four
/// 60 Mpx frames are 1.9 GB. The unit is therefore the pool's own `frameBytes` — the largest canvas
/// it has handed out — so one allowance means the same thing on every picture.
public enum TextureRetention: Sendable, Equatable {
    /// Keep at most `TexturePool.frameAllowance` canvases' worth of idle textures: enough for the
    /// next frame of the same canvas to be allocation-free, which is the only reuse a hot path can
    /// spend. The interactive default.
    case oneFrame
    /// Keep nothing **between** frames: every recycled texture is released when the frame ends, so an
    /// export's bytes are back before the next picture decodes. Inside one frame the pool still hands
    /// textures back (see `TexturePool.oneShotChurn`) — that is the frame reusing itself, not
    /// retention, and without it a 60 Mpx export pays ten `makeTexture` calls of 483 MB.
    case none
    /// Keep at most `bytes` — the explicit knob, used by `TexturePoolTests` to show what an
    /// unbounded pool does.
    case bytes(Int)
}

/// Frame-time work must not pay for `makeTexture`. Textures are recycled per (size) instead, which
/// is what makes a second identical render measurably cheaper than the first.
///
/// The allowance is **1**: at 60 Mpx keeping two extra 483 MB intermediates changed the hot frame by
/// nothing (p05 56.1 ms with three cache entries and an empty idle list vs 56.7 ms with one and one),
/// so the constant holds the *cheapest* configuration that does not pay `makeTexture` again, not the
/// largest one that fits.
final class TexturePool {

    /// Canvases' worth of idle texture the pool keeps for the next frame: **two**, because a frame
    /// that recycles as it goes (see `recyclesEachStage`) has one texture being read and one being
    /// written when it commits, and both are what the next frame asks for first. Measured at 60 Mpx
    /// with one allowance: p05 89 ms and two `makeTexture` calls per frame; with two, the same two
    /// allocations and no retained texture is ever wasted.
    static let frameAllowance = 2
    /// A one-shot frame's **in-flight** churn: with `render` recycling each stage's input as soon as
    /// the next stage has been encoded, two textures are alive at once (the one being read, the one
    /// being written). That is not retention — it is the frame reusing itself — so `Retention.none`
    /// allows exactly this much and releases the rest when the frame ends.
    static let oneShotChurn = 2
    /// A cacheless frame reuses its own textures in place only when one is at least this big
    /// (**128 MB** = 16.8 Mpx rgba16f). Both sides of it are measured:
    ///
    ///   · 60.3 Mpx (483 MB): p05 **151 → 89 ms**, 109 → 24 `makeTexture` calls. The allocation is the
    ///     cost, and 483 MB of fresh pages per stage is far more than the barrier reusing one forces;
    ///   · 4.10 Mpx (32.8 MB): p05 unchanged, but p50 6.2 → 8–13 ms. Here the allocation is cheap and
    ///     the per-pass barrier is not, so the reuse is a pessimisation.
    ///
    /// 128 MB sits between the two measured sizes; nothing was measured in between, and the number is
    /// a floor on "the allocation dominates", not a tuned optimum.
    static let eagerRecycleFloorBytes = 128_000_000

    private let device: MTLDevice
    private let retention: TextureRetention
    /// Idle textures, keyed by size, newest last within a key.
    private var free: [String: [MTLTexture]] = [:]
    /// The order textures were recycled in, oldest first — the eviction order when over budget.
    private var freeOrder: [String] = []
    /// The identities in `free`, so a texture cannot be in the idle list twice.
    ///
    /// A frame that hands its own canvas back can reach a second `recycle` of a texture that is
    /// already idle — `showMask`'s reuse hit recycles the display frame it just produced, and that
    /// frame may be the very texture the slot already gave back. Two entries for one texture means the
    /// next two `obtain`s hand the same bytes to two live stages, so the second one's output is the
    /// first one's input. Membership is the cheapest way to make that impossible.
    private var idle: Set<ObjectIdentifier> = []
    /// Textures the **graph** owns, which the pool must never hand out (P1e's `showMask` slot).
    ///
    /// `render` hands the overlay's canvas out as a frame while keeping it as the next static frame's
    /// pixels. Anything that puts those bytes back into circulation turns the next frame's "nothing
    /// moved, reuse it" hit into a picture with no overlay on it: the stage that took the texture from
    /// the pool writes the plain display frame into it, and the slot still points there. `render`'s
    /// comment says "`recycle(output:)` refuses to pool it", and that guard is real — but it only
    /// covers callers that go through `recycle(output:)`; `maskAtlasWithReport` recycled the frame
    /// straight into the pool and the golden frame came back without its overlay.
    ///
    /// The ownership lives here, beside `free`, because this is where the question is decided: `recycle`
    /// is the one door a texture can enter the pool through, so a texture the graph owns cannot be
    /// handed out no matter which call site returns it.
    private var owned: [ObjectIdentifier: MTLTexture] = [:]

    /// Every identity this pool itself created (`obtain`'s `makeTexture`) or adopted (`own`).
    ///
    /// **438 — the second half of the ownership rule, and the one 434 broke.** `owned` says "these
    /// bytes belong to the graph, do not hand them out". This set says the converse: *the pool only
    /// circulates what it issued*. A texture made anywhere else — the window canvas cache's copy
    /// (`CanvasFrameCache.copyTexture`), a low-res backdrop, a decode rung — is not the pool's to
    /// recycle, and before this guard `recycle` accepted it, because the only check was "not owned".
    ///
    /// What that cost: `present` records the texture it drew as `canvasTexture` together with the
    /// graph it came from, and recycles that pair when the next frame lands. A *cache hit* draws the
    /// cache's own copy, so the cache's texture went into the render pool — and the pool hands its
    /// idle textures out as **stage destinations**. From then on the cache entry's pixels were
    /// whatever the last render wrote there, and the loupe presented them as "this photo's canvas":
    /// a black rectangle with a 1 px ring of the previous occupant's pixels (2026-11-20). The pool a
    /// new decode builds is empty, which is why re-decoding repaired the picture until the next edit
    /// rendering from the same pool broke it again.
    private var issued: Set<ObjectIdentifier> = []
    /// How many `recycle` calls this pool refused because the texture was not its to take. Zero is
    /// the invariant; anything above it says some caller is circulating a foreign texture.
    private(set) var foreignRecycles = 0

    /// Bytes currently held idle. This is the number the budget is expressed against.
    private(set) var idleBytes = 0
    /// The largest canvas this pool has handed out — the unit `Retention.oneFrame` counts in.
    private(set) var frameBytes = 0
    /// `makeTexture` calls, `obtain`s served from the idle list, and bytes released instead of kept.
    private(set) var allocations = 0
    /// 584 — every byte this pool has ever allocated. A pan must not grow this: a frame that fits in
    /// the idle list allocates nothing, and a >100 MB delta is a fresh canvas-sized allocation.
    private(set) var allocatedBytes = 0
    private(set) var reuses = 0
    private(set) var droppedBytes = 0

    init(device: MTLDevice, retention: TextureRetention = .oneFrame) {
        self.device = device
        self.retention = retention
    }

    /// Whether the pool keeps nothing — the one-shot export policy. `render` reads this to decide
    /// whether a stage's input may go back to the pool the moment it has been consumed.
    var retainsNothing: Bool { retention == .none }

    /// The byte budget idle textures are held against, for the current `frameBytes`.
    var budgetBytes: Int {
        switch retention {
        case .none: return frameBytes * TexturePool.oneShotChurn
        case .bytes(let b): return b
        case .oneFrame: return frameBytes * TexturePool.frameAllowance
        }
    }

    var idleCount: Int { free.values.reduce(0) { $0 + $1.count } }

    /// 588 — the idle list is keyed by size **and** pixel format. Before this the key was only the
    /// size, so a stage that needs a float32 source-sized buffer could not use the pool at all: the
    /// next `obtain` of the same size would hand that float32 texture to an `rgba16Float` stage and
    /// vice versa. `rgba16Float` keeps the historical key so its behaviour and counters are unchanged.
    private func idleKey(_ size: ImageSize, _ format: MTLPixelFormat) -> String {
        format == .rgba16Float ? size.keyString : "\(size.keyString):\(format.rawValue)"
    }

    private func idleKey(_ texture: MTLTexture) -> String {
        idleKey(ImageSize(width: texture.width, height: texture.height), texture.pixelFormat)
    }

    private static func bytesPerPixel(_ format: MTLPixelFormat) -> Int {
        switch format {
        case .rgba32Float, .rgba32Uint, .rgba32Sint: return 16
        default: return 8
        }
    }

    private func bytes(_ size: ImageSize, _ format: MTLPixelFormat) -> Int {
        size.width * size.height * Self.bytesPerPixel(format)
    }

    func obtain(_ size: ImageSize) throws -> MTLTexture {
        try obtain(size, format: .rgba16Float)
    }

    func obtain(_ size: ImageSize, format: MTLPixelFormat) throws -> MTLTexture {
        let key = idleKey(size, format)
        let bytes = bytes(size, format)
        if bytes > frameBytes { frameBytes = bytes }
        if var list = free[key], let t = list.popLast() {
            if list.isEmpty { free[key] = nil } else { free[key] = list }
            idleBytes -= bytes
            idle.remove(ObjectIdentifier(t))
            assert(owned[ObjectIdentifier(t)] == nil, "the pool handed out a texture the graph owns")
            assert(issued.contains(ObjectIdentifier(t)), "the pool handed out a texture it never issued")
            if let i = freeOrder.lastIndex(of: key) { freeOrder.remove(at: i) }
            reuses += 1
            return t
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format,
                                                           width: size.width,
                                                           height: size.height,
                                                           mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .shared
        guard let t = device.makeTexture(descriptor: desc) else {
            throw RenderError.allocationFailed(key)
        }
        issued.insert(ObjectIdentifier(t))
        allocations += 1
        allocatedBytes += bytes
        return t
    }

    /// Take a texture out of circulation: the graph keeps it, no `obtain` may hand it out, and no
    /// `recycle` puts it back — until `disown` says the graph is done with it.
    ///
    /// Idempotent, and it takes the texture out of the idle list first, so it cannot matter whether
    /// the caller owns the texture before or after the frame that produced it was returned.
    func own(_ texture: MTLTexture) {
        let id = ObjectIdentifier(texture)
        if idle.contains(id) {
            let key = idleKey(texture)
            if let list = free[key], let i = list.firstIndex(where: { $0 === texture }) {
                var rest = list
                rest.remove(at: i)
                if rest.isEmpty { free[key] = nil } else { free[key] = rest }
                idleBytes -= bytes(ImageSize(width: texture.width, height: texture.height),
                                   texture.pixelFormat)
                if let f = freeOrder.lastIndex(of: key) { freeOrder.remove(at: f) }
            }
            idle.remove(id)
        }
        owned[id] = texture
        // A texture the graph adopts is still one the pool may circulate again after `disown` — it is
        // not a foreign texture, it is one of ours that happens to belong to the graph for now.
        issued.insert(id)
    }

    /// Give an owned texture back to the pool's jurisdiction. Pooling it is then an ordinary
    /// `recycle`, which the graph does right after — the two are separate so that a graph-invalidating
    /// path can release the texture without asserting anything about when it is reusable.
    func disown(_ texture: MTLTexture) {
        owned.removeValue(forKey: ObjectIdentifier(texture))
    }

    func recycle(_ texture: MTLTexture) {
        let key = idleKey(texture)
        let id = ObjectIdentifier(texture)
        // 438 — a texture this pool never issued is **not** the pool's to circulate. The window canvas
        // cache owns its copies, the backdrop cache owns its low-resolution picture, the decoder owns
        // its rungs; handing one of them in here used to succeed (the old guard only refused textures
        // the *graph* owned) and put bytes up for grabs that something else was still drawing from.
        // Refusing is not a fallback: a caller that reaches this line with a foreign texture is
        // circulating the wrong object, so it is counted instead of absorbed.
        guard issued.contains(id) else {
            foreignRecycles += 1
            return
        }
        // A texture the graph owns is not the pool's to hand out (P1e), and one that is already idle
        // must not enter the list twice — both would end with two live stages sharing one texture.
        guard owned[id] == nil, !idle.contains(id) else { return }
        let bytes = bytes(ImageSize(width: texture.width, height: texture.height),
                          texture.pixelFormat)
        idleBytes += bytes
        idle.insert(id)
        free[key, default: []].append(texture)
        freeOrder.append(key)
        trim()
    }

    /// Release the oldest idle textures until the budget holds. Oldest first (FIFO) rather than
    /// biggest first: the texture a frame is about to ask for is the one that was recycled last.
    private func trim() {
        while idleBytes > budgetBytes, let key = freeOrder.first {
            freeOrder.removeFirst()
            guard var list = free[key], !list.isEmpty else { continue }
            let dropped = list.removeFirst()
            if list.isEmpty { free[key] = nil } else { free[key] = list }
            let bytes = bytes(ImageSize(width: dropped.width, height: dropped.height),
                              dropped.pixelFormat)
            idle.remove(ObjectIdentifier(dropped))
            // 438: the identity leaves the pool with the texture. A released `MTLTexture` can be
            // deallocated and its address reused by the next `makeTexture`, so a stale entry here
            // would let a *foreign* texture that landed on the same address through the guard.
            issued.remove(ObjectIdentifier(dropped))
            idleBytes -= bytes
            droppedBytes += bytes
        }
    }

    /// Hand every idle texture back to the device now, and report the bytes that released.
    @discardableResult
    func releaseIdle() -> Int {
        let bytes = idleBytes
        for list in free.values {
            for dropped in list { issued.remove(ObjectIdentifier(dropped)) }
        }
        free.removeAll()
        freeOrder.removeAll()
        idle.removeAll()
        idleBytes = 0
        return bytes
    }
}
