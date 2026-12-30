import Foundation
import CoreImage
import CoreGraphics
import ImageIO
import Metal
import QuartzCore

/// The decoder-side white balance of one development: absolute Kelvin + tint, in exactly the two
/// coordinates `CIRAWFilter` exposes for the job (`neutralTemperature` / `neutralTint`, header range
/// 2000…50000 K and −150…150).
///
/// **`nil` is the as-shot state, and it means "do not touch the filter".** That is not a
/// convenience: assigning the *reported* as-shot value back to the filter is **not** a no-op —
/// measured on this machine, `L1030433.dng` (5871.643 K / +20.35) and `_1274394.dng`
/// (4803.594 K / +19.97) each move 0.15 % / 0.40 % of the samples when their own reported value is
/// written back, because the reported `Float` is a rounded view of the filter's internal state.
/// Leaving the filter alone is therefore the only way the default document keeps the pixels it has
/// always had (派单 006 invariant 1).
public struct WhiteBalance: Sendable, Hashable, Codable {
    /// Kelvin, or `nil` for "as shot" on this axis.
    public var temperature: Double?
    /// Tint (−150…150, positive = magenta), or `nil` for "as shot" on this axis.
    public var tint: Double?

    public static let asShot = WhiteBalance()

    /// 242 — the UI, the validator and the decoder write share one range: **2000…50000 K**. This is
    /// our product choice, not a `CIRAWFilter` limit (the filter accepted 2000…1 000 000 K in the
    /// measured tests); the top end was raised from 12000 K because the decoder really does change
    /// the picture out there (ΔE76 vs 12000 K: 7.21 at 20000 K, 12.41 at 50000 K). Tint stays the
    /// same −150…150.
    public static let temperatureRange: ClosedRange<Double> = TemperatureScale.kelvinRange
    public static let tintRange: ClosedRange<Double> = -150...150
    /// Slider quanta. A full-size development is ~762 ms, so the value the document stores only
    /// changes when the *decoded pixels* would change in a way a person can see. 242 moved the
    /// temperature grid **into the mired domain** (`TemperatureScale.miredStep`): one mired is
    /// ~25 K at 5000 K and ~400 K at 20000 K, so the step stays invisible across the whole new
    /// range. Tint keeps its one-unit step.
    ///
    /// Quantization changes the *grid*, never the unit: the document still stores Kelvin, and this
    /// type never exposes mired outside the slider mapping.
    public static let tintStep: Double = 1

    public init(temperature: Double? = nil, tint: Double? = nil) {
        self.temperature = temperature
        self.tint = tint
    }

    /// Nothing to assign: the filter keeps Apple's as-shot white balance.
    public var isAsShot: Bool { temperature == nil && tint == nil }

    /// Clamped into the range we offer, axis by axis (a partial setting is legal: "explicit Kelvin,
    /// as-shot tint" is what a document holds while only one slider has been touched).
    public func clamped() -> WhiteBalance {
        WhiteBalance(temperature: temperature.map {
                         min(max($0, Self.temperatureRange.lowerBound), Self.temperatureRange.upperBound)
                     },
                     tint: tint.map { min(max($0, Self.tintRange.lowerBound), Self.tintRange.upperBound) })
    }

    /// Rounded to the slider quanta, then clamped — the only form that is ever committed.
    ///
    /// 242: temperature is quantized **in mired** (`TemperatureScale.quantizedKelvin`), not in
    /// Kelvin. The returned value is still Kelvin, which is why the document format does not change.
    /// Reading a document does not call this — an old `5200` loads and decodes as `5200`; only a
    /// gesture (drag release / typed value / preset) puts it on the new grid.
    public func quantized() -> WhiteBalance {
        func step(_ v: Double, _ q: Double) -> Double { (v / q).rounded() * q }
        return WhiteBalance(temperature: temperature.map { TemperatureScale.quantizedKelvin($0) },
                            tint: tint.map { step($0, Self.tintStep) }).clamped()
    }

    /// 819 — the typed form: whole-Kelvin temperature kept exact (no mired grid), tint still on its
    /// one-unit step, then clamped. Used only for keyboard entry; slider travel and presets keep
    /// `quantized()`.
    public func typed() -> WhiteBalance {
        func step(_ v: Double, _ q: Double) -> Double { (v / q).rounded() * q }
        return WhiteBalance(temperature: temperature.map { TemperatureScale.typedKelvin($0) },
                            tint: tint.map { step($0, Self.tintStep) }).clamped()
    }

    /// The component this value contributes to a decode cache key, a rung identity or a log line.
    /// `nil` for as shot — deliberately, so the as-shot digest stays exactly the pre-006 one and
    /// every linear buffer already on disk keeps hitting.
    public var keyString: String? {
        guard !isAsShot else { return nil }
        let t = temperature.map { String(format: "%.0fK", $0) } ?? "shot"
        let i = tint.map { String(format: "%+.0f", $0) } ?? "shot"
        return "\(t)/\(i)"
    }

    /// This value's contribution to a **decode key**: `wb=5500K/+0`, or `nil` for as shot.
    ///
    /// The one spelling every decode-side key uses (`DecodeInputs`, `DecodeCacheKey`), so the rung
    /// identity and the on-disk buffer name cannot disagree about what "5500 K" looks like.
    public var decodeComponent: String? {
        keyString.map { "wb=\($0)" }
    }

    /// `5320 K / +7` for the inspector, the probe line and the report.
    public var summary: String {
        if isAsShot { return "as shot" }
        let t = temperature.map { String(format: "%.0f K", $0) } ?? "as shot"
        let i = tint.map { String(format: "%+.0f", $0) } ?? "as shot"
        return "\(t) / \(i)"
    }
}

public struct DecodeOptions: Sendable {
    /// Decoder version requested from the system RAW pipeline, e.g. `"8"`, `"9"`, `"9.dng"`.
    /// `nil` means "whatever Apple defaults to for this file" (measured to be v8 today).
    ///
    /// A request the body does not whitelist is **not** an error: the filter silently keeps its old
    /// value, so `RAWDecoder` reads the version back and reports the effective one
    /// (`DecoderCapabilities`, docs/architecture-decisions.md §11.1 / D2′).
    public var decoderVersion: String?
    /// 555 — the document's 解码模型 policy. `.auto` follows the 解码偏好 table; `.v8` / `.v9` pin a
    /// family. Only used when `decoderVersion` is not a deliberate CLI pin (callers that pass a bare
    /// spelling leave this `.auto`, and the resolver then treats that spelling as the hand pick).
    public var decoderVersionPolicy: DecoderVersionPolicy
    /// 555 — the document's stored hand pick, for `DecoderVersionPreference.resolve`. `nil` with
    /// `decoderResolvedVersion == nil` is the automatic case.
    public var decoderStoredVersion: String?
    /// 555 — the document's last resolved spelling. Non-`nil` marks a new automatic document (as
    /// opposed to a pre-555 hand pick, which has a stored spelling but no resolved one).
    public var decoderResolvedVersion: String?
    /// 555 — 设置 → 解码偏好. Phase 2 ships the default; the settings row arrives in Phase 3.
    public var decoderVersionPreference: DecoderVersionPreference.Preference
    public var exposureEV: Float
    public var scale: Float
    public var draft: Bool
    public var colorSpace: LinearColorSpace
    /// The balance this development is **baked at** (194, two-stage white balance).
    ///
    /// 143 made the balance an S1 gain so a drag could be live, and paid for it with an approximation:
    /// `WhiteBalanceEstimate` is *our* gain, not the colour engine's. 194 keeps that gain for the drag
    /// only and puts the settled value back where the truth lives — here. A non-as-shot pair is written
    /// into `CIRAWFilter.neutralTemperature`/`neutralTint` before the pixels are produced, read back,
    /// and a rejection is an error rather than a silent as-shot decode.
    ///
    /// `.asShot` **assigns nothing**: assigning the reported as-shot pair back is not a no-op (0.15–0.40 %
    /// of the samples move, 派单 006), so the default decode stays byte-identical to the pre-006 one.
    public var whiteBalance: WhiteBalance
    /// 派单 031: noise reduction / detail applied **inside** the decoder
    /// (`luminanceNoiseReductionAmount`, `colorNoiseReductionAmount`, `sharpnessAmount`,
    /// `detailAmount`). `.identity` assigns none of them, which is the pre-031 decode byte for byte.
    public var detail: DetailSettings

    /// 506-C — **this decode must not enter Apple's ML (v9) RAW stage**; the decoder picks the
    /// widest non-ML spelling the file offers (`DecoderCapabilities.widestClassicVersion`).
    ///
    /// Why it exists: the v9 stage is `CIImageProcessorKernel` → `CIEspressoWrapper` → E5RT/ANE, and
    /// the E5RT program table is **process-wide**. Nine `CIContext`s driving it at once (the HD
    /// thumbnail pool) crashed three times in `Espresso::__hash_table<…>::__copy_construct` on
    /// `ANEServicesThread` — a UAF on Apple's side, triggered by our concurrency
    /// (`docs/tasks/506-raw-decode-ane-concurrency.md`). The thumbnail pool is the only caller that
    /// keeps that many decodes in flight, so it — and only it — asks for the classic decoder.
    ///
    /// This option **is** the version policy for that decode: do not also pass a
    /// `decoderVersion` you want honoured. A file that offers no classic version keeps
    /// `decoderVersion` / the automatic rule (a body with only `9` cannot be pulled off the ANE
    /// without changing what the picture is).
    public var avoidNeuralStage: Bool

    public init(decoderVersion: String? = nil,
                decoderVersionPolicy: DecoderVersionPolicy = .auto,
                decoderStoredVersion: String? = nil,
                decoderResolvedVersion: String? = nil,
                decoderVersionPreference: DecoderVersionPreference.Preference = .auto,
                exposureEV: Float = 0,
                scale: Float = 1,
                draft: Bool = false,
                colorSpace: LinearColorSpace = .extendedLinearSRGB,
                whiteBalance: WhiteBalance = .asShot,
                detail: DetailSettings = .identity,
                avoidNeuralStage: Bool = false) {
        self.decoderVersion = decoderVersion
        self.decoderVersionPolicy = decoderVersionPolicy
        self.decoderStoredVersion = decoderStoredVersion
        self.decoderResolvedVersion = decoderResolvedVersion
        self.decoderVersionPreference = decoderVersionPreference
        self.exposureEV = exposureEV
        self.scale = scale
        self.draft = draft
        self.colorSpace = colorSpace
        self.whiteBalance = whiteBalance
        self.detail = detail
        self.avoidNeuralStage = avoidNeuralStage
    }
}

/// The only working spaces the pipeline is allowed to use: unbounded linear light.
///
/// `CGColorSpace(name:)` takes the *CFString constant* value, not a friendly name —
/// passing "extendedLinearSRGB" silently returns nil. Hence this enum.
public enum LinearColorSpace: String, Sendable, CaseIterable {
    case extendedLinearSRGB
    case extendedLinearDisplayP3

    public var cgColorSpace: CGColorSpace? {
        switch self {
        case .extendedLinearSRGB: return CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        case .extendedLinearDisplayP3: return CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        }
    }
}

/// 「哪些细节轴还能到达像素」 — **the seam** (owner, 2026-10-27).
///
/// The 细节 card must not guess which of its four amounts survive a given decode: the answer is
/// per **body, per file and per decoder version**, and Apple answers it per *filter instance*.
///
/// ## Where the answer comes from (this is the primary source)
///
/// `CIRAWFilter` publishes one readonly BOOL per axis — macOS 27.0 SDK, `CIRAWFilter.h:121`
/// (`isLuminanceNoiseReductionSupported`), `:129` (`isColorNoiseReductionSupported`), `:137`
/// (`isSharpnessSupported`), `:153` (`isDetailSupported`), `:161` (`isMoireReductionSupported`):
///
/// > *"The 'isXSupported' property is false if the current image doesn't support this adjustment."*
///
/// So `DetailAxes.supported(by:)` reads the four flags off the **live filter**, after the decoder
/// version has been assigned and read back, and before any amount is written. That value is what
/// `DecoderCapabilities.detailAxes` carries from the decode to the inspector
/// (`DecodeRung.capabilities`), so the veto in `applyDetail` and the greyed rows in `InspectorView`
/// are literally the same five booleans — no second derivation, no drift.
///
/// Measured on this machine (`L1030433.dng`, SL3, re-read after every `decoderVersion` assignment):
///
/// ```
/// requested   read back   nr     cnr    detail  sharpness  moire
/// 6.dng       6.dng       true   true   true    true       true
/// 7           7           true   true   true    true       true
/// 7.dng       7.dng       true   true   true    true       true
/// 8           8           true   true   true    true       true
/// 8.dng       8.dng       true   true   true    true       true
/// 9           8  ← bare 9 is not offered; the assignment is a silent no-op
/// 9.dng       9.dng       true   false  false   true       false
/// ```
///
/// (`9` reads back as `8` and therefore reports v8's all-true set — the read-back in
/// `decodeDetailed` is what keeps that from being reported as v9.)
///
/// The same table, measured on **pixels** (full size 9520×6336, one axis at a time, slider 100,
/// maxΔ against the untouched decode) agrees item for item, which is why the flags may drive the UI:
///
/// ```
/// version   luminance NR (降噪)   colour NR (色彩降噪)   detail (细节)   sharpness (锐化)
/// v8        ≈0    (0.002) dead   0.026  ✓ live          0.004  dead     0.083  ✓ live
/// v8.dng    0.33  ✓ live         0      dead            0.006  dead     0      dead (scale 0.25)
/// v9.dng    0.021 ✓ live         0      dead            0      dead     0.510  ✓ live
/// ```
///
/// ## Why the UI does not run the pixel probe instead
///
/// The probe above is the *arbiter* (it is what proves the flags are not lying), but it cannot drive
/// a panel: one full-size probe costs **159–214 s per axis per file per version** (four axes × seven
/// offered versions ≈ two hours for one photo), it needs a full 60 MP development per sample, and it
/// would have to run **before** the card can draw. Apple's flags come back in microseconds from the
/// instance that is already decoding. Hence: flags drive the UI, the pixel table is the evidence
/// that they are right, and `forDecoderVersion(_:)` below is the coarse fallback for when there is
/// no live filter yet.
///
/// ## The fallback, and why it stays
///
/// `forDecoderVersion(_:)` is **only** for the window before the first frame of this photo exists
/// (the card has to draw something while the development runs) and for a `DecoderCapabilities`
/// built without a filter (tests, logs). It is a version *prefix* table — deliberately coarse: it
/// knows v9's two dead axes and nothing else, so v8's own dead luminance NR / detail and v8.dng's
/// reshuffled set are reported as "all live". It must never be read as a capability claim;
/// `DecoderCapabilities.detailAxesProvenance` says which of the two answered.
public struct DetailAxes: Sendable, Equatable {

    public var nr: Bool
    public var cnr: Bool
    public var detail: Bool
    public var sharpness: Bool
    /// The fifth flag of the same family (`isMoireReductionSupported`). Not a panel row — the
    /// inspector has no moiré slider — but it is read from the same instance at the same moment, so
    /// `DecoderCapabilities.supportsMoireReduction` is an instance fact too instead of a prefix guess.
    public var moire: Bool

    public init(nr: Bool, cnr: Bool, detail: Bool, sharpness: Bool, moire: Bool = true) {
        self.nr = nr; self.cnr = cnr; self.detail = detail; self.sharpness = sharpness; self.moire = moire
    }

    /// Where an answer came from. A log line (and the tests) can say "Apple said so on this file"
    /// versus "nobody has decoded this photo yet, so the version table guessed".
    public enum Provenance: String, Sendable {
        case filterFlags
        case versionTable
    }

    /// Every axis on — the placeholder for "no known reason to grey anything".
    public static let all = DetailAxes(nr: true, cnr: true, detail: true, sharpness: true, moire: true)

    /// **v9** — Apple's `9.dng` decoder deadens colour NR and detail only; luminance NR and
    /// sharpness still move pixels (both tables above). Never `.all` (that would leave two dead
    /// sliders live) and never "everything off" (that would take two working sliders away).
    ///
    /// There is deliberately **no** all-off constant: no measured version deadens all four, and the
    /// previous `.none` was returned for every `9*` spelling, which the measurements above refute.
    public static let v9 = DetailAxes(nr: true, cnr: false, detail: false, sharpness: true, moire: false)

    /// **The primary source: Apple's own per-instance answer.**
    ///
    /// Call this on the filter that is about to develop the pixels, *after* `decoderVersion` has been
    /// assigned **and read back** (a version the file does not offer leaves the old one in place, so
    /// reading the flags before the read-back would report the previous decoder), and *before* any
    /// amount is written — the flags do not depend on the amounts (measured: identical before and
    /// after assigning all four), but "the questions you ask of a live object" are only auditable in
    /// one order.
    public static func supported(by filter: CIRAWFilter) -> DetailAxes {
        DetailAxes(nr: filter.isLuminanceNoiseReductionSupported,
                   cnr: filter.isColorNoiseReductionSupported,
                   detail: filter.isDetailSupported,
                   sharpness: filter.isSharpnessSupported,
                   moire: filter.isMoireReductionSupported)
    }

    /// **The fallback.** `version` is a decoder version string (`"8"`, `"8.dng"`, `"9.dng"`, …) —
    /// the *effective* one where a read-back produced it, the document's request before the first
    /// frame. Coarse on purpose: see the type doc.
    public static func forDecoderVersion(_ version: String) -> DetailAxes {
        version.hasPrefix("9") ? .v9 : .all
    }

    /// The single entry point both decode paths share: a live filter wins, otherwise the table.
    public static func resolve(live filter: CIRAWFilter?, fallback version: String) -> DetailAxes {
        if let filter { return supported(by: filter) }
        return forDecoderVersion(version)
    }

    public func isEnabled(_ axis: DetailAxis) -> Bool {
        switch axis {
        case .luminanceNR: return nr
        case .colorNR: return cnr
        case .detail: return detail
        case .sharpness: return sharpness
        }
    }

    /// True when at least one amount can still reach the pixels.
    public var anyEnabled: Bool { nr || cnr || detail || sharpness }

    /// One line for the evidence log: `nr=1 cnr=0 detail=0 sharp=1 moire=0`.
    public var flagSummary: String {
        "nr=\(nr ? 1 : 0) cnr=\(cnr ? 1 : 0) detail=\(detail ? 1 : 0) sharp=\(sharpness ? 1 : 0) moire=\(moire ? 1 : 0)"
    }
}

/// 539 — the **one** slot through which a neural-stage (v9) development may run.
///
/// The crash class 506-C documented lives in a process-wide Apple table (`Espresso` / `ANEServicesThread`),
/// and its amplifier was several ML decodes feeding it at once. The loupe's own decode queue is serial,
/// so the shipped path already runs one ML development at a time; this gate makes that a property of the
/// decoder rather than of one caller, and gives the prewarm acceptance a number to read:
/// `mlInFlightPeak` must stay **1** even when a prewarm and the user's next photo overlap.
///
/// It counts and serialises only the neural stage; classic (v6–v8) decodes never enter it, which keeps
/// the grid's `avoidNeuralStage` policy untouched. The lock is held across the actual filter/render
/// work, so a second ML decode waits instead of racing the program table — this is a ceiling, never a
/// raised concurrency.
public enum NeuralStageSlot {
    private static let lock = NSLock()
    private static var inFlight = 0
    private static var peak = 0

    /// ML developments running right now (0 or 1 in the shipped path).
    public static var inFlightCount: Int {
        lock.lock(); defer { lock.unlock() }
        return inFlight
    }

    /// The high-water mark since the last reset — the `mlInFlightPeak` reading of 539.
    public static var peakInFlight: Int {
        lock.lock(); defer { lock.unlock() }
        return peak
    }

    /// The acceptance's spelling of `peakInFlight`.
    public static var mlInFlightPeak: Int { peakInFlight }

    /// Tests only: start a fresh high-water mark. Never called by the app.
    public static func resetPeak() {
        lock.lock(); defer { lock.unlock() }
        peak = inFlight
    }

    static func enter() {
        lock.lock(); defer { lock.unlock() }
        inFlight += 1
        peak = max(peak, inFlight)
    }

    static func exit() {
        lock.lock(); inFlight = max(0, inFlight - 1); lock.unlock()
    }
}

public enum DecodeError: LocalizedError {
    case unsupportedFile(URL)
    case noMetalDevice
    case unavailableColorSpace(String)
    case unsupportedVersion(requested: String, available: [String])
    case renderFailed
    case badDimensions(CGSize)
    /// One of the four detail amounts did not read back as assigned (派单 031). Measured on this
    /// machine all four read back exactly, so this fires only if Apple changes the properties — but
    /// a slider that cannot change pixels must never be silently accepted.
    case detailRejected(name: String, assigned: Double, readBack: Double)
    /// A white balance did not read back as assigned (194). `CIRAWFilter` keeps what it is given
    /// verbatim, so this fires only if a future OS starts clamping — but a settled frame that silently
    /// fell back to as-shot is exactly the lie the read-back exists to prevent.
    case whiteBalanceRejected(assigned: String, readBack: String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedFile(let u): return "not a decodable RAW/JPEG: \(u.lastPathComponent)"
        case .noMetalDevice: return "no Metal device"
        case .unavailableColorSpace(let n): return "color space not available: \(n)"
        case .unsupportedVersion(let r, let a): return "decoder version '\(r)' not offered by this file; available: \(a.joined(separator: ", "))"
        case .renderFailed: return "CIRAWFilter produced no image (or the version was rejected)"
        case .badDimensions(let s): return "unusable dimensions \(s)"
        case .detailRejected(let n, let a, let b): return "\(n) = \(a) was not accepted by the decoder (it reads back \(b))"
        case .whiteBalanceRejected(let a, let b): return "white balance \(a) was not accepted by the decoder (it reads back \(b))"
        }
    }
}

/// What the system RAW pipeline reports about one file.
public struct RAWProbe: Sendable {
    public let supportedVersions: [String]
    public let defaultVersion: String
    public let nativeWidth: Int
    public let nativeHeight: Int
    public let make: String?
    public let model: String?
    public let iso: Int?
    /// 409 — the two focal lengths the crop factor is computed from, straight off the same filter
    /// (`FocalLenIn35mmFilm / FocalLength`). `nil` when the file does not carry one.
    public let focalLength: Double?
    public let focalLength35mm: Double?
    /// 409/555 — the crop factor this file is decoded at, or `nil` when the EXIF cannot answer (the
    /// caller then treats it as full frame, per the user's rule).
    /// `DecoderVersionPreference.cropFactor`.
    public let cropFactor: Double?
    /// 409 — what the automatic rule would ask this file for, i.e. what a document with
    /// `decoderVersion == nil` gets **today**. `nil` = Apple's default (the pre-409 decode).
    ///
    /// It is a fact of the file, not of any document: `supportedVersions` (above) decides whether v9 is
    /// offered and the EXIF decides whether it is wanted. `photonsctl info` prints it, and it is what
    /// makes 「这台机器上没有高 ISO 文件」 checkable instead of merely believed.
    public let autoVersion: String?
    /// 559 — the file name carries the denoise marker, so the automatic answer never uses v9.
    /// `photonsctl info` prints it beside `autoVersion`.
    public let denoisedProduct: Bool
    /// §11.3: lens correction is a **per-file** fact, never a per-camera one — the EOS R5 + Sigma
    /// 50/1.4 CR3 body reports the switch as unavailable while RW2/RAF from the same era honour it.
    /// So this is `isLensCorrectionSupported` *and* a successful toggle-and-read-back on this very
    /// file; a body that claims support but keeps the old value must read `false` here, because a
    /// UI toggle that cannot change pixels is a lie.
    public let lensCorrectionSupported: Bool
    /// The value `isLensCorrectionEnabled` came back with, after the probe restored it.
    public let lensCorrectionEnabled: Bool
    /// The as-shot white balance Apple's decoder would use for this file: `neutralTemperature` /
    /// `neutralTint` with nothing assigned. This is what the inspector shows as the default — it is
    /// a fact about the file, not a 6500 K placeholder (派单 006 A).
    ///
    /// `nil` when the gesture reports nothing usable (a JPEG through this path, a body that does not
    /// write a neutral), in which case the UI says "as shot" instead of inventing a number.
    public let asShotTemperature: Double?
    public let asShotTint: Double?
}

public final class RAWDecoder {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let ciContext: CIContext
    private let colorSpace: CGColorSpace
    private let colorSpaceID: LinearColorSpace

    /// 359 — **the reverse gate**: `PHOTONS_RAW_SINGLE_QUEUE=1` puts every `RAWDecoder` in the process
    /// back on one `MTLCommandQueue` and one `CIContext`, i.e. the shape 351 measured at 1.42× for four
    /// concurrent decodes and the shape this ticket exists to rule out. It is a *measurement* switch,
    /// never a shipped mode: `RAWDecodeBenchTests.testFourWaySpeedup` asserts the 4-way ratio against
    /// this environment, so turning the gate on has to turn that assertion red — otherwise the ratio
    /// was never measuring the queue at all.
    static let singleQueueGate = ProcessInfo.processInfo.environment["PHOTONS_RAW_SINGLE_QUEUE"] != nil

    /// 359 — the same kind of switch for the **row flip**: `PHOTONS_RAW_CPU_FLIP=1` restores the
    /// pre-359 behaviour (render bottom-up, then reverse the rows on the CPU), so one build can report
    /// what the flip costs instead of comparing two checkouts on a machine that is busy with other
    /// things. Pixels are identical either way — that is the point of the flip living in the graph.
    static let cpuFlipGate = ProcessInfo.processInfo.environment["PHOTONS_RAW_CPU_FLIP"] != nil

    private static let sharedLock = NSLock()
    private static var shared: (device: MTLDevice, queue: MTLCommandQueue, context: CIContext)?

    public init(colorSpace: LinearColorSpace = .extendedLinearSRGB) throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw DecodeError.noMetalDevice }
        guard let cs = colorSpace.cgColorSpace else { throw DecodeError.unavailableColorSpace(colorSpace.rawValue) }
        self.device = device
        self.colorSpace = cs
        self.colorSpaceID = colorSpace

        let options: [CIContextOption: Any] = [
            .workingColorSpace: cs,
            .outputColorSpace: cs,
            .cacheIntermediates: false,
        ]
        if Self.singleQueueGate {
            Self.sharedLock.lock()
            defer { Self.sharedLock.unlock() }
            if let existing = Self.shared {
                self.queue = existing.queue
                self.ciContext = existing.context
                return
            }
            guard let queue = device.makeCommandQueue() else { throw DecodeError.noMetalDevice }
            let context = CIContext(mtlDevice: device, options: options)
            Self.shared = (device, queue, context)
            self.queue = queue
            self.ciContext = context
            return
        }

        guard let queue = device.makeCommandQueue() else { throw DecodeError.noMetalDevice }
        self.queue = queue
        self.ciContext = CIContext(mtlDevice: device, options: options)
    }

    public var deviceName: String { device.name }

    // MARK: - 359 phase instrumentation

    /// Where one `decode` spent its wall clock, in ms. **Measurement only** — every field is a
    /// `CACurrentMediaTime()` pair around a step that already existed, so recording one costs five
    /// clock reads and changes nothing the decoder does.
    ///
    /// The split exists because 351's tail is a *single* 391 ms cell decode and the three candidate
    /// causes (one `MTLCommandQueue`, a shared `CIContext`, a rebuilt `CIRAWFilter`) differ in
    /// exactly one field: a queue serialisation shows up as `gpuWait` growing while `gpu` does not,
    /// a filter rebuild as `filterCreate` + `prepare`, and a CPU-side lock as `prepare`/`outputImage`.
    public struct DecodePhases: Sendable {
        /// `CIRAWFilter(imageURL:)` — Apple parsing the container and standing up the pipeline.
        public var filterCreate: Double = 0
        /// Lens profile read (the file's own opcodes), decoder version, boost/gamut, white balance,
        /// detail amounts — every property assignment up to (not including) `outputImage`.
        public var prepare: Double = 0
        /// `filter.outputImage` — where the demosaic actually runs, if it is not deferred to render.
        public var outputImage: Double = 0
        /// Texture allocation for the destination.
        public var textureMake: Double = 0
        /// `ciContext.render(_:to:commandBuffer:)` + `commit()` — CPU submission only.
        public var submit: Double = 0
        /// `waitUntilCompleted`.
        public var gpuWait: Double = 0
        /// `commandBuffer.gpuEndTime − gpuStartTime`, the GPU's own view of the same work.
        public var gpu: Double = 0
        /// `getBytes` from the destination texture.
        public var readbackBytes: Double = 0
        /// The row flip into `LinearImage` order.
        public var rowFlip: Double = 0
        /// `getBytes` + row flip, the two above together.
        public var readback: Double = 0
        /// Process CPU time (all threads, user+sys) burned inside `submit`. Compared against
        /// `submit`'s wall clock it answers "is CI's render CPU-bound, and on one thread or many".
        public var cpuSubmit: Double = 0
        public var total: Double = 0
        public var scale: Float = 0
        /// The queue this decode rendered through, as `ObjectIdentifier`'s hash — a report can show
        /// two decodes used two queues (or, before the fix, the same one).
        public var queueID: Int = 0

        public var summary: String {
            String(format: "scale %.3f · filter %.1f · prepare %.1f · outputImage %.1f"
                   + " · texture %.1f · submit %.1f (cpu %.1f) · gpuWait %.1f · gpu %.1f"
                   + " · bytes %.1f · flip %.1f · total %.1f · queue %d",
                   scale, filterCreate, prepare, outputImage, textureMake, submit, cpuSubmit,
                   gpuWait, gpu, readbackBytes, rowFlip, total, queueID)
        }
    }

    private let phaseLock = NSLock()
    private var phaseStore = DecodePhases()

    /// The phases of the most recent `decode` on this instance.
    public var lastDecodePhases: DecodePhases {
        phaseLock.lock(); defer { phaseLock.unlock() }
        return phaseStore
    }

    private func record(_ phases: DecodePhases) {
        phaseLock.lock(); phaseStore = phases; phaseLock.unlock()
    }

    /// An identity for this decoder's command queue, for the concurrency report.
    public var queueIdentity: Int { ObjectIdentifier(queue).hashValue }

    /// Process CPU time (user+sys, every thread) in ms. The difference between this and a wall
    /// clock is the only honest way to say "this step is CPU-bound, and it is not one thread".
    static func processCPUMilliseconds() -> Double {
        var ts = timespec()
        guard clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts) == 0 else { return 0 }
        return (Double(ts.tv_sec) * 1e9 + Double(ts.tv_nsec)) / 1e6
    }

    // MARK: - decode accounting

    /// Real decodes this process has performed, by decode scale.
    ///
    /// The ladder's whole promise is a **count** — "one photo, one development per rung, no matter
    /// how often the camera moves between fit and 1:1" — and a timing cannot prove a count: a second
    /// decode of the same rung is cheap to hide inside a frame that was going to be slow anyway.
    /// `DecodeLadderTests` asserts on this and nothing else.
    private static let countLock = NSLock()
    private static var counts: [Float: Int] = [:]

    public static func decodeCounts() -> [Float: Int] {
        countLock.lock(); defer { countLock.unlock() }
        return counts
    }

    public static func resetDecodeCounts() {
        countLock.lock(); defer { countLock.unlock() }
        counts.removeAll()
    }

    static func recordDecode(scale: Float) {
        countLock.lock(); defer { countLock.unlock() }
        counts[scale, default: 0] += 1
    }

    // MARK: - version helpers

    public static func versionString(_ v: CIRAWDecoderVersion) -> String { v.rawValue }

    /// 409/555 — the three EXIF facts the automatic version rule reads, taken from a **live filter's own**
    /// `properties` (measured on this machine: `L1030433.dng` reports `FocalLength = 50`,
    /// `FocalLenIn35mmFilm = 50`, `ISOSpeedRatings = [100]` right here, so the rule needs neither a
    /// second `CIRAWFilter` nor an ImageIO scan on the decode path).
    public struct ExifFacts: Sendable, Equatable {
        public var iso: Int?
        public var focalLength: Double?
        public var focalLength35mm: Double?
        public init(iso: Int? = nil, focalLength: Double? = nil, focalLength35mm: Double? = nil) {
            self.iso = iso
            self.focalLength = focalLength
            self.focalLength35mm = focalLength35mm
        }
    }

    /// Both spellings ImageIO uses for the EXIF dictionary, and both shapes of `ISOSpeedRatings`
    /// (`[NSNumber]` on a DNG, a bare number on some JPEGs) — the same tolerance `probe` already has.
    /// `CIRAWFilter.properties` is `[AnyHashable: Any]`, so the subscript takes both key types.
    static func exifFacts(from properties: [AnyHashable: Any]) -> ExifFacts {
        let exif = (properties[kCGImagePropertyExifDictionary as String] as? [String: Any])
            ?? (properties["{Exif}"] as? [String: Any]) ?? [:]
        return exifFacts(fromExif: exif)
    }

    static func exifFacts(from filter: CIRAWFilter) -> ExifFacts {
        exifFacts(from: filter.properties)
    }

    static func exifFacts(fromExif exif: [String: Any]) -> ExifFacts {
        let isoKeys = [kCGImagePropertyExifISOSpeedRatings as String]
        var iso: Int?
        for key in isoKeys {
            if let arr = exif[key] as? [NSNumber] { iso = arr.first?.intValue }
            else if let arr = exif[key] as? [Int] { iso = arr.first }
            else if let n = exif[key] as? NSNumber { iso = n.intValue }
            if iso != nil { break }
        }
        return ExifFacts(
            iso: iso,
            focalLength: (exif[kCGImagePropertyExifFocalLength as String] as? NSNumber)?.doubleValue,
            focalLength35mm: (exif[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? NSNumber)?.doubleValue)
    }

    public static func availableVersions(for url: URL) throws -> [String] {
        guard let filter = CIRAWFilter(imageURL: url) else { throw DecodeError.unsupportedFile(url) }
        return filter.supportedDecoderVersions.map { versionString($0) }
    }

    public func probe(_ url: URL) throws -> RAWProbe {
        guard let filter = CIRAWFilter(imageURL: url) else { throw DecodeError.unsupportedFile(url) }
        let versions = filter.supportedDecoderVersions.map { Self.versionString($0) }
        let props = filter.properties
        let tiff = (props[kCGImagePropertyTIFFDictionary as String] as? [String: Any])
            ?? (props["{TIFF}"] as? [String: Any])
        let facts = Self.exifFacts(from: props)
        let crop = DecoderVersionPreference.cropFactor(focalLength: facts.focalLength,
                                                       focalLength35mm: facts.focalLength35mm)
        let denoised = DecoderVersionPreference.isDenoisedProduct(name: url.lastPathComponent)

        return RAWProbe(supportedVersions: versions,
                        defaultVersion: Self.versionString(filter.decoderVersion),
                        nativeWidth: Int(filter.nativeSize.width),
                        nativeHeight: Int(filter.nativeSize.height),
                        make: tiff?[kCGImagePropertyTIFFMake as String] as? String,
                        model: tiff?[kCGImagePropertyTIFFModel as String] as? String,
                        iso: facts.iso,
                        focalLength: facts.focalLength,
                        focalLength35mm: facts.focalLength35mm,
                        cropFactor: crop,
                        // §555 — the probe reports the file's **automatic** answer under the default
                        // 解码偏好 (自动). It is computed by the one resolver, not by a second rule.
                        // 559 — a denoised product skips v9 even here.
                        autoVersion: DecoderVersionPreference.candidates(
                            policy: .auto, preference: .auto, iso: facts.iso,
                            cropFactor: crop ?? 1, stored: nil, resolved: nil,
                            denoised: denoised, in: versions).first,
                        denoisedProduct: denoised,
                        lensCorrectionSupported: Self.probeLensCorrection(filter),
                        lensCorrectionEnabled: filter.isLensCorrectionEnabled,
                        asShotTemperature: Self.saneTemperature(filter.neutralTemperature),
                        asShotTint: Self.saneTint(filter.neutralTint))
    }

    /// A neutral outside the filter's own documented range is a "no answer", not a value to show.
    ///
    /// Measured on this machine with nothing assigned: `L1030433.dng` reports 5871.6 K / +20.35 and
    /// `_1274394.dng` 4803.6 K / +19.97 — both inside 2000…50000. A body that reports 0 (or NaN)
    /// must not become a slider position.
    static func saneTemperature(_ v: Float) -> Double? {
        let d = Double(v)
        guard d.isFinite, d >= 1500, d <= 50000 else { return nil }
        return d
    }

    static func saneTint(_ v: Float) -> Double? {
        let d = Double(v)
        guard d.isFinite, d >= -150, d <= 150 else { return nil }
        return d
    }

    /// Read the filter's white balance with nothing assigned — the as-shot pair both `probe` and
    /// `decodeDetailed` report.
    static func asShotWhiteBalance(_ filter: CIRAWFilter) -> WhiteBalance {
        WhiteBalance(temperature: saneTemperature(filter.neutralTemperature),
                     tint: saneTint(filter.neutralTint))
    }

    // 194: the settled half of the two-stage white balance writes the pair into the colour engine.
    // 143 deleted this; a live drag needed no decode, so nothing called it. It is back, and it is the
    // **only** thing that makes a settled frame the decoder's answer rather than our approximation.
    //
    // `CIRAWFilter` accepts out-of-range neutrals without complaint (measured: 99999 K and 100 K are
    // kept verbatim), so the clamp is ours and the read-back is the only thing that proves the value
    // that shaped these pixels is the value the document asked for. A mismatch is an error, never a
    // silent fallback: a white balance the filter ignored would render as "as shot" while the slider
    // claims 3500 K.
    static func applyWhiteBalance(_ wb: WhiteBalance, to filter: CIRAWFilter) throws {
        let wanted = wb.clamped()
        if let t = wanted.temperature {
            filter.neutralTemperature = Float(t)
            let back = Double(filter.neutralTemperature)
            guard abs(back - t) <= 0.51 else {
                throw DecodeError.whiteBalanceRejected(assigned: String(format: "%.1f K", t),
                                                       readBack: String(format: "%.1f K", back))
            }
        }
        if let i = wanted.tint {
            filter.neutralTint = Float(i)
            let back = Double(filter.neutralTint)
            guard abs(back - i) <= 0.51 else {
                throw DecodeError.whiteBalanceRejected(assigned: String(format: "%+.1f", i),
                                                       readBack: String(format: "%+.1f", back))
            }
        }
    }

    /// The four detail amounts, assigned and read back (派单 031).
    ///
    /// Two facts make this different from `applyWhiteBalance`, both measured on this machine:
    ///
    ///  1. **The filter never clamps.** Assigning 2.0 reads back 2.0; assigning −0.5 reads back −0.5.
    ///     So the ranges are *ours*, and they are **per axis** (Apple's header, `CIRAWFilter.h`):
    ///     `detailAmount` is **0…3** (`h:148-154`, "A value of 3 indicates maximum detail
    ///     enhancement"), while `luminanceNoiseReductionAmount`, `colorNoiseReductionAmount` and
    ///     `sharpnessAmount` are **0…1** (`h:115-122`, `h:123-130`, `h:131-138`). The slider mapping
    ///     (`DetailSettings.decodeAmount(slider:axis:baseline:)`) is what keeps us inside them — the
    ///     read-back below only proves the assignment landed, not that the range was respected.
    ///  2. **The filter's own default is not 0 on every axis.** With nothing assigned,
    ///     `luminanceNoiseReductionAmount` reads 0.000 and `detailAmount` 0.000, but
    ///     `colorNoiseReductionAmount` and `sharpnessAmount` read **0.500**, and on a Canon body
    ///     `sharpnessAmount` reads 1.000. That is why the baseline is read here, from the live filter,
    ///     and why a slider parked at its default position must assign *nothing*: assigning 0 to the
    ///     colour NR would switch off half of Apple's default (measured: 1656830 samples move on
    ///     `L1030433.dng`).
    ///
    /// Read-back tolerance is 1e-4 because the properties are `Float`: `Float(0.3)` reads back as
    /// 0.30000001192, which is the assignment landing, not a rejection.
    ///
    /// `axes` is `DecoderCapabilities.detailAxes` — Apple's per-instance `isSupported` flags, read
    /// from this very filter (`DetailAxes.supported(by:)`). Under v9 that is 色彩降噪 + 细节 off; the
    /// default `.all` is only for a caller that has no capabilities at all (probes, tests).
    static func applyDetail(_ detail: DetailSettings, to filter: CIRAWFilter,
                            baseline: DetailBaseline? = nil,
                            axes: DetailAxes = .all,
                            forceAll: Bool = false) throws -> DetailDecodeValues {
        // The baseline of all four axes, **before** anything is assigned.
        let base = baseline ?? detailBaseline(of: filter)
        var values = detail.clamped().decodeValues(baseline: base)
        if forceAll {
            // 派单 105: a measurement decode asks for **zero on every axis**, including the axes whose
            // body baseline is already 0 (where the slider→amount mapping would say "nothing to
            // assign"). Zero is the value that removes Apple's default sharpening / colour NR, so it
            // must be written unconditionally — not merely "left at a baseline that happens to be 0".
            // 164: 去摩尔纹 joins them — a measurement wants no moiré smoothing either.
            values = DetailDecodeValues(luminanceNR: 0, colorNR: 0, sharpness: 0, detail: 0, moire: 0)
        } else {
            // The seam's veto, **axis by axis**: an amount whose axis the effective decoder does not
            // honour is never written, and reads back as `nil` in `detailApplied` — "we did not ask",
            // not "we asked and nothing happened". Under v9 that is 色彩降噪 + 细节 + 去摩尔纹 only;
            // 降噪 and 锐化 are still assigned (Apple's flags say supported and the pixels move — see
            // `DetailAxes`).
            if !axes.nr { values.luminanceNR = nil }
            if !axes.cnr { values.colorNR = nil }
            if !axes.detail { values.detail = nil }
            if !axes.sharpness { values.sharpness = nil }
            if !axes.moire { values.moire = nil }
        }

        func assign(_ name: String, _ wanted: Double?,
                    _ get: () -> Float, _ set: (Float) -> Void) throws {
            guard let wanted else { return }          // default position: leave Apple's value alone
            set(Float(wanted))
            let back = Double(get())
            guard abs(back - wanted) <= 1e-4 else {
                throw DecodeError.detailRejected(name: name, assigned: wanted, readBack: back)
            }
        }

        try assign("luminanceNoiseReductionAmount", values.luminanceNR,
                   { filter.luminanceNoiseReductionAmount },
                   { filter.luminanceNoiseReductionAmount = $0 })
        try assign("colorNoiseReductionAmount", values.colorNR,
                   { filter.colorNoiseReductionAmount },
                   { filter.colorNoiseReductionAmount = $0 })
        try assign("sharpnessAmount", values.sharpness,
                   { filter.sharpnessAmount },
                   { filter.sharpnessAmount = $0 })
        try assign("detailAmount", values.detail,
                   { filter.detailAmount },
                   { filter.detailAmount = $0 })
        try assign("moireReductionAmount", values.moire,
                   { filter.moireReductionAmount },
                   { filter.moireReductionAmount = $0 })
        return values
    }

    /// What the filter reports for the four axes with nothing assigned — the baseline the sliders are
    /// relative to. Exposed for the tests and for a probe that wants to print it.
    static func detailBaseline(of filter: CIRAWFilter) -> DetailBaseline {
        DetailBaseline(luminanceNR: Double(filter.luminanceNoiseReductionAmount),
                       colorNR: Double(filter.colorNoiseReductionAmount),
                       sharpness: Double(filter.sharpnessAmount),
                       detail: Double(filter.detailAmount),
                       moire: Double(filter.moireReductionAmount))
    }

    /// 派单 105: the effective measurement recipe as one line — what the **filter reports after the
    /// assignments**, not what we meant to assign. A test can therefore prove that 0 / 0 / 0 / 0 and
    /// `lens=off` really reached the decoder instead of trusting the call site.
    static func measurementRecipe(_ filter: CIRAWFilter) -> String {
        String(format: "sharpness=%.3f cnr=%.3f lnr=%.3f detail=%.3f moire=%.3f lens=%@ scale=%.3f ev=%.3f",
               Double(filter.sharpnessAmount),
               Double(filter.colorNoiseReductionAmount),
               Double(filter.luminanceNoiseReductionAmount),
               Double(filter.detailAmount),
               Double(filter.moireReductionAmount),
               filter.isLensCorrectionEnabled ? "on" : "off",
               Double(filter.scaleFactor),
               Double(filter.exposure))
    }

    /// Toggle-and-read-back, on this file only (§11.3).
    ///
    /// `isLensCorrectionSupported` alone is not enough: the flag is a claim, and a claim that does
    /// not survive assignment would put a dead switch in the inspector. We flip the value, read it
    /// back, and restore — the restore matters because the same `CIRAWFilter` is about to be used
    /// for the capabilities of the file, and a left-on correction silently changes pixels.
    static func probeLensCorrection(_ filter: CIRAWFilter) -> Bool {
        guard filter.isLensCorrectionSupported else { return false }
        let original = filter.isLensCorrectionEnabled
        filter.isLensCorrectionEnabled = !original
        let toggled = filter.isLensCorrectionEnabled
        filter.isLensCorrectionEnabled = original
        return toggled == !original && filter.isLensCorrectionEnabled == original
    }

    // MARK: - decode

    /// A decoded buffer plus the decoder facts that shaped it.
    ///
    /// The pixel hash alone cannot tell you that a v9 request silently became v8; `capabilities`
    /// can, and the UI has to say so (§11.1: 69 bodies offer v9, 941 do not).
    public struct DecodeOutcome: Sendable {
        public let image: LinearImage
        public let capabilities: DecoderCapabilities
        /// The file's own white balance, read before anything was assigned. `nil` fields mean the
        /// filter reported nothing usable; a document's `nil` temperature means exactly this.
        public let asShotWhiteBalance: WhiteBalance
        /// 派单 031: what `CIRAWFilter` reported for the four noise-reduction/detail axes **before** the
        /// document assigned anything (per body: colour NR and sharpness are not always 0).
        public let detailBaseline: DetailBaseline
        /// The four filter values this development actually assigned; all `nil` for a default document.
        public let detailApplied: DetailDecodeValues
        /// 097 / 103: the file's own lens profile, when it has one (DNG `WarpRectilinear` or
        /// Panasonic RW2 `0x0119`). `RAWDecoder` reads it once, uses `requiresOwnWarp` to decide
        /// whether Apple's own lens correction stays on, and hands it to the frame so S0 can apply
        /// the warp when Apple's was turned off.
        public let lensProfile: LensProfile?

        public init(image: LinearImage, capabilities: DecoderCapabilities,
                    asShotWhiteBalance: WhiteBalance = .asShot,
                    detailBaseline: DetailBaseline = .measured,
                    detailApplied: DetailDecodeValues = DetailDecodeValues(),
                    lensProfile: LensProfile? = nil) {
            self.image = image
            self.capabilities = capabilities
            self.asShotWhiteBalance = asShotWhiteBalance
            self.detailBaseline = detailBaseline
            self.detailApplied = detailApplied
            self.lensProfile = lensProfile
        }
    }

    /// Test hook: `resolve` is what a read-back proves. Kept here so the decode path and the test
    /// cannot drift apart.
    public static func resolveVersion(_ requested: String?, offered: [String],
                                      filterDefault: String) -> (effective: String, downgraded: Bool) {
        DecoderCapabilities.resolve(requested: requested, offered: offered, filterDefault: filterDefault)
    }

    public func decode(_ url: URL, options: DecodeOptions = DecodeOptions()) throws -> LinearImage {
        try decodeDetailed(url, options: options).image
    }

    public func decodeDetailed(_ url: URL, options: DecodeOptions = DecodeOptions()) throws -> DecodeOutcome {
        try decodeDetailed(url, options: options, measurement: false)
    }

    /// 派单 105: the last measurement decode's effective recipe, for the acceptance probe.
    ///
    /// Written only by `decodeForMeasurement`. `nil` before the first measurement, and reset at the
    /// start of every one, so a failed measurement cannot leave the previous file's recipe behind.
    public private(set) var lastMeasurementRecipe: String?

    /// 派单 105 — **measurement-only decode**: no sharpening, no noise reduction, no detail, no
    /// Apple lens correction, exposure 0, and no on-disk cache.
    ///
    /// The display decode must keep Apple's defaults (`sharpnessAmount` / `colorNoiseReductionAmount`
    /// are 0.5 when untouched — `DetailSettings.swift:15-21`), because those defaults are what every
    /// recorded golden was made with. The automatic black level, however, was measuring those
    /// display pixels: sharpening overshoot at a strong edge can push a single pixel far below zero,
    /// and `−min` then lets a dozen edge pixels decide the whole black point. So this entry point
    /// asks the same system decoder for a picture with the four detail axes pinned to 0 and Apple's
    /// lens warp switched off.
    ///
    /// - Apple's lens correction: forced **off** whether or not the file carries an opcode. Our own
    ///   warp lives in S0 (render time), so the decoded buffer is un-warped either way.
    /// - Detail: `DetailSettings` all zero, assigned unconditionally (see `forceAll` in
    ///   `applyDetail`) — a body whose baseline is already 0 still gets an explicit 0.
    /// - Exposure: 0; `scale` defaults to 0.5 (one whole-frame decode is ~0.4 s on a 60 MP file).
    /// - Cache: this method never calls `LinearImageStore`; measurements neither read nor pollute
    ///   the display keys.
    public func decodeForMeasurement(_ url: URL, scale: Double = 0.5) throws -> LinearImage {
        lastMeasurementRecipe = nil
        let options = DecodeOptions(exposureEV: 0,
                                    scale: Float(scale),
                                    draft: false,
                                    detail: DetailSettings(luminanceNR: 0, colorNR: 0,
                                                           sharpness: 0, detail: 0))
        return try decodeDetailed(url, options: options, measurement: true).image
    }

    private func decodeDetailed(_ url: URL, options: DecodeOptions,
                                measurement: Bool) throws -> DecodeOutcome {
        let tStart = CACurrentMediaTime()
        guard let filter = CIRAWFilter(imageURL: url) else { throw DecodeError.unsupportedFile(url) }
        var ph = DecodePhases()
        ph.scale = options.scale
        ph.queueID = queueIdentity
        ph.filterCreate = (CACurrentMediaTime() - tStart) * 1000
        var cursor = CACurrentMediaTime()

        // ── 097 / 103: whose lens correction runs ─────────────────────────────────────────────
        // `CIRAWFilter.isLensCorrectionEnabled` applies **plane 1 (green)** of a DNG's
        // `OpcodeList3 / WarpRectilinear` to all three channels, and on an RW2 it applies whatever
        // Apple's own Panasonic handling does. When the file carries a correction we can apply
        // ourselves — three *different* DNG planes, or a usable Panasonic `0x0119` block — keeping
        // Apple's switch on would double-correct green and leave red/blue behind. So: keep Apple's
        // switch for a single-plane DNG and every file with no profile, and turn it off only when
        // `requiresOwnWarp`; `S0` then samples the source with the file's own profile (097/103).
        //
        // 派单 105: a measurement decode turns it off **unconditionally** — measurement wants raw,
        // un-resampled samples, and S0's warp is not part of a decode buffer anyway.
        let lensProfile = LensProfile.read(from: url) ?? LensProfile.readPanasonic(from: url)
        if measurement || lensProfile?.requiresOwnWarp == true {
            filter.isLensCorrectionEnabled = false
        }

        let offered = filter.supportedDecoderVersions.map { Self.versionString($0) }
        let filterDefault = Self.versionString(filter.decoderVersion)

        // ── 555: the one automatic version resolver, from THIS filter's own facts ─────────────
        // The rule needs three things: ISO, the crop factor and the file's version list. All three
        // are already in hand here — `offered` above, and `filter.properties` (the same EXIF
        // dictionary `probe` reads) — so the choice costs **no second filter** and no ImageIO scan.
        // That is the timing constraint the brief names: v9 冷启 4.86 s.
        //
        // 409's `requestedVersion` / `availableV9` are gone: this is the repository's only
        // automatic-version entry point, and `probe` calls the same table.
        //
        // 425: the rule's answer for a document that asks for nothing is computed once and
        // unconditionally — `measurement` and an explicit document request decide what this decode
        // *requests*, never what the picker must show on an untouched document.
        let exif = Self.exifFacts(from: filter)
        let sensorCrop = DecoderVersionPreference.cropFactor(
            orFullFrame: exif.focalLength, exif.focalLength35mm)
        // 559 — the denoise marker lives in the file name, and this is the only decode entry point
        // that sees the URL. Passing it here is what pulls a denoised product's automatic decode
        // back to the classic family; an explicit `decoderVersion` still bypasses the resolver below.
        let denoised = DecoderVersionPreference.isDenoisedProduct(name: url.lastPathComponent)
        let autoVersion = DecoderVersionPreference.candidates(
            policy: .auto, preference: options.decoderVersionPreference,
            iso: exif.iso, cropFactor: sensorCrop, stored: nil, resolved: nil,
            denoised: denoised, in: offered).first

        // A bare `DecodeOptions(decoderVersion:)` is a caller's **exact** request (photonsctl
        // `--version`, the detail probe, a test): it must be assigned verbatim and report the D2′
        // fallback, exactly as before 555. A document's request travels with its policy/stored/
        // resolved fields and goes through the resolver.
        let isExactRequest = options.decoderStoredVersion == nil
            && options.decoderResolvedVersion == nil
            && options.decoderVersion != nil
        var resolution = DecoderVersionPreference.Resolution(
            available: offered, selected: options.decoderVersion, readBacks: [], notes: [])
        var resolvedRequest = options.decoderVersion
        if !measurement, !isExactRequest {
            resolution = DecoderVersionPreference.resolve(
                policy: options.decoderVersionPolicy,
                preference: options.decoderVersionPreference,
                iso: exif.iso, cropFactor: sensorCrop,
                stored: options.decoderStoredVersion,
                resolved: options.decoderResolvedVersion,
                denoised: denoised,
                in: offered) { candidate in
                    guard DecoderCapabilities.knownVersions.contains(candidate) else { return nil }
                    filter.decoderVersion = CIRAWDecoderVersion(rawValue: candidate)
                    return Self.versionString(filter.decoderVersion)
                }
            resolvedRequest = resolution.selected
        }

        // ── 506-C: 缩略图这条路从不进 ML 阶段 ────────────────────────────────────────────────
        // `options.avoidNeuralStage` 是一个**策略**，不是一次请求：它把版本钉到「这个文件自己
        // offer 的最宽非 ML 拼写」（实测每台机身都是 v8），因为自动规则（409/555）会把高 ISO 的
        // 文件升到 v9，而 v9 是 ANE。缩略图池是唯一把这条路径开到 8–9 路并发的地方，三份崩溃
        // 报告（11-18 / 11-21 / 11-22）都死在那张进程级 E5RT 程序表上（见
        // docs/tasks/506-raw-decode-ane-concurrency.md）。文件只 offer v9 时保持原请求 —— 换
        // 版本会换画，那不是这个选项能替用户决定的事。
        if options.avoidNeuralStage, !measurement {
            resolvedRequest = DecoderCapabilities.widestClassicVersion(offered: offered) ?? resolvedRequest
        }

        // ── 前置 ① D2′: v8 default + read-back assert ────────────────────────────────────────
        // Assign, then read back. A body that does not whitelist the request keeps the old value
        // (measurably: v9 on an SL3 stays v8), so the read-back — not the assignment — is the
        // truth. The resolver has already assigned its candidates; this branch covers the exact
        // caller request and the measurement decode, and verifies the resolver's answer too.
        var effective = filterDefault
        if let wanted = resolvedRequest {
            guard DecoderCapabilities.knownVersions.contains(wanted) else {
                throw DecodeError.unsupportedVersion(requested: wanted, available: offered)
            }
            if isExactRequest || measurement || options.avoidNeuralStage
                || filter.decoderVersion.rawValue != wanted {
                // The exact-request / measurement / thumbnail pin path keeps the pre-555 rule: assign
                // verbatim, read back, and pin the D2′ default on a refusal. A resolver answer was
                // already read back while it was chosen; re-assigning it is a no-op.
                filter.decoderVersion = CIRAWDecoderVersion(rawValue: wanted)
            }
            effective = Self.versionString(filter.decoderVersion)
            if effective != wanted {
                // Downgrade explicitly, then re-read: reporting the *requested* version here is
                // exactly the bug the read-back exists to catch.
                filter.decoderVersion = CIRAWDecoderVersion(
                    rawValue: DecoderCapabilities.preferredDefault(offered: offered, filterDefault: filterDefault))
                effective = Self.versionString(filter.decoderVersion)
            }
        } else if !measurement, !resolution.readBacks.isEmpty {
            // Every candidate was silently rewritten: the old contract is the D2′ default, not
            // whatever the last rejected assignment left behind.
            filter.decoderVersion = CIRAWDecoderVersion(
                rawValue: DecoderCapabilities.preferredDefault(offered: offered, filterDefault: filterDefault))
            effective = Self.versionString(filter.decoderVersion)
        }

        // ── 前置 ② explicit linear ──────────────────────────────────────────────────────────
        // §11.4: with the default boost/gamut-mapping, +1 EV is *not* a factor of two (measured
        // 2.03–2.66); with both off it is 2.0063. §11.8: the same two switches decide whether the
        // EDR headroom survives at all (1.018 → 1.695 on the same file), so this is also the
        // data-side precondition for EDR.
        filter.boostAmount = 0
        filter.isGamutMappingEnabled = false

        filter.isDraftModeEnabled = options.draft
        filter.scaleFactor = options.scale
        filter.exposure = options.exposureEV

        // ── 前置 ③ white balance: read the file's pair; write it only when asked (194) ────────────
        // The as-shot pair is read before anything is assigned — it is what the inspector shows and
        // what the document's `nil` means. `.asShot` then assigns **nothing** (assigning the reported
        // pair back moves 0.15–0.40 % of the samples), which is what keeps every as-shot buffer and
        // every key byte-identical to the pre-006 decode.
        //
        // A non-as-shot pair is the *settled* half of 194's two-stage white balance: the drag runs on
        // an S1 gain on the buffer already on screen (no decode), and the release writes the value
        // here and pays one development for the colour engine's own answer. Both halves must never
        // apply at once — the graph reads this balance off the rung (`RenderInput.whiteBalance`) and
        // makes S1's gain identity for the buffer that already carries it.
        let asShot = Self.asShotWhiteBalance(filter)
        if !options.whiteBalance.isAsShot {
            try Self.applyWhiteBalance(options.whiteBalance, to: filter)
        }

        // ── 前置 ④ which axes are alive, from the instance itself ────────────────────────────
        // 解码模型 (owner, 2026-10-27): Apple answers "does THIS file, at THIS decoder version,
        // honour this amount" per filter instance — `isLuminanceNoiseReductionSupported` /
        // `isColorNoiseReductionSupported` / `isSharpnessSupported` / `isDetailSupported`
        // (`CIRAWFilter.h:121/129/137/153`). Read them now: the version has been assigned **and read
        // back** above (so bare `9`, which the file refuses and which stays at v8, reports v8's
        // flags and not v9's), and nothing has been assigned to the amounts yet.
        //
        // This one value is the whole answer, and it is built into `capabilities` **here**, before
        // the veto, so the veto below literally consumes `capabilities.detailAxes` — the same field
        // the inspector greys its rows from. No second derivation can drift from it.
        let detailAxes = DetailAxes.supported(by: filter)
        let capabilities = DecoderCapabilities(requestedVersion: resolvedRequest,
                                               effectiveVersion: effective,
                                               defaultVersion: filterDefault,
                                               supportedVersions: offered,
                                               autoVersion: autoVersion,
                                               detailAxes: detailAxes,
                                               asShotTemperature: asShot.temperature,
                                               asShotTint: asShot.tint)

        // ── 前置 ⑤ noise reduction / detail, or nothing at all (派单 031) ──────────────────────
        // The same rule as the white balance: a document that has not touched the panel assigns
        // **nothing**, because the filter's own defaults are not zero on every axis (colour NR and
        // sharpness read 0.5, and 1.0 on a Canon body) and writing 0 over them would change pixels
        // for a control parked at "no change". The baseline is read before any assignment.
        let detailBaseline = Self.detailBaseline(of: filter)
        var detailApplied = DetailDecodeValues()
        // The veto, **axis by axis**, from the capabilities that travelled with these pixels. Under
        // v9 Apple's ML stage takes 色彩降噪 and 细节 (both move zero samples and report those two
        // flags false), while 降噪 and 锐化 stay live (flags true, 0.021 / 0.510 maxΔ) — so a v9
        // develop assigns exactly two of the four. The document keeps its numbers either way;
        // switching back to v8 assigns them again untouched.
        let axes = capabilities.detailAxes
        if measurement {
            // 派单 105: the measurement recipe. Every amount is 0 and every amount is written,
            // regardless of the seam's support flags — the point is that no sharpening / noise
            // reduction reaches the candidate set, and a read-back failure must surface rather than
            // silently leave Apple's 0.5 baseline in place.
            detailApplied = try Self.applyDetail(options.detail, to: filter,
                                                 baseline: detailBaseline, axes: axes,
                                                 forceAll: true)
            lastMeasurementRecipe = Self.measurementRecipe(filter)
        } else if !options.detail.isIdentity && axes.anyEnabled {
            detailApplied = try Self.applyDetail(options.detail, to: filter, baseline: detailBaseline,
                                                 axes: axes)
        }

        // 539 — a neural-stage (v9) development takes the process-wide ML slot before the filter
        // produces pixels and holds it through the GPU wait. Classic decodes skip both calls, so
        // the grid's `avoidNeuralStage` path is byte-for-byte what it was. The `defer` is outside
        // every branch below, including the throwing ones: a failed v9 decode must release the slot.
        let usesNeuralStage = DecoderCapabilities.usesNeuralStage(capabilities.effectiveVersion)
        if usesNeuralStage { NeuralStageSlot.enter() }
        defer { if usesNeuralStage { NeuralStageSlot.exit() } }

        guard let output = filter.outputImage else { throw DecodeError.renderFailed }
        ph.prepare = (CACurrentMediaTime() - cursor) * 1000
        cursor = CACurrentMediaTime()
        let extent = output.extent.integral
        let w = Int(extent.width), h = Int(extent.height)
        guard w > 0, h > 0 else { throw DecodeError.badDimensions(extent.size) }
        ph.outputImage = (CACurrentMediaTime() - cursor) * 1000
        cursor = CACurrentMediaTime()

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float,
                                                           width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        // .shared so we can read back without a blit; revisited in M1 with a private
        // texture + MTLBuffer copy once the cache format is settled.
        desc.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: desc) else { throw DecodeError.renderFailed }
        ph.textureMake = (CACurrentMediaTime() - cursor) * 1000
        cursor = CACurrentMediaTime()

        guard let cb = queue.makeCommandBuffer() else { throw DecodeError.renderFailed }
        Self.recordDecode(scale: options.scale)
        let cpuBefore = Self.processCPUMilliseconds()
        let renderImage = Self.cpuFlipGate ? output
            : Self.topDownPlacement(of: output, width: w, height: h)
        ciContext.render(renderImage, to: texture, commandBuffer: cb,
                         bounds: CGRect(x: 0, y: 0, width: w, height: h),
                         colorSpace: colorSpace)
        cb.commit()
        ph.cpuSubmit = Self.processCPUMilliseconds() - cpuBefore
        ph.submit = (CACurrentMediaTime() - cursor) * 1000
        cursor = CACurrentMediaTime()
        cb.waitUntilCompleted()
        ph.gpuWait = (CACurrentMediaTime() - cursor) * 1000
        ph.gpu = (cb.gpuEndTime - cb.gpuStartTime) * 1000
        cursor = CACurrentMediaTime()

        // ── readback ────────────────────────────────────────────────────────────────────────
        // Straight into the `Float16` storage: an `rgba16Float` texture and `Float16` share a bit
        // pattern, so the `[UInt16]` staging array and the 460 MB `raw.map { Float16(bitPattern:) }`
        // pass it fed are both unnecessary. Measured on a 60 MP frame, the whole tail (readback +
        // conversion + row flip) went from 344–451 ms to 83 ms, byte for byte (every sample equal;
        // digests below `DecodeTests` unchanged).
        var rgba: [Float16]
        do {
            rgba = try HalfFloatReadback.read(texture)
        } catch {
            throw DecodeError.renderFailed
        }
        ph.readbackBytes = (CACurrentMediaTime() - cursor) * 1000
        cursor = CACurrentMediaTime()
        // ── row order ───────────────────────────────────────────────────────────────────────
        // 359 — **the renderer writes the rows the right way up; we no longer permute them here.**
        //
        // `CIContext.render(to: MTLTexture)` writes the picture bottom-up in Metal's memory order
        // (measured — local/probes/orient/readbackconvention.swift), so the texture used to be
        // flipped by `flipRows` below: a 30 MB read+write pass on the CPU, 202–210 ms in the
        // acceptance build for a 3.8 Mpx buffer and 33–65 ms even in release for a 60 MP one, on the
        // critical path of every cell. `topDownPlacement` hands the renderer the same picture already
        // turned over, so the flip is one transform in the (GPU) render graph and the bytes that come
        // back are the ones `flipRows` produced — `RAWDecodeBenchTests` pins the digest, and
        // `DecodeLadderTests.testRowFlipIsTheReferencePermutation` still pins `flipRows` itself.
        //
        // `LinearImage`'s contract is row 0 = top, and it is unchanged: the buffer below is already
        // top-down when it is handed to the initialiser.
        //
        // **`CIRAWFilter` already honours the container's EXIF orientation.** Measured on
        // `L1030409.dng` (tag 8, stored 9536×6344): the filter reports `orientation == 8` *and*
        // hands back an upright 6336×9520 image, so the buffer we just copied has row 0 at the top
        // of the *upright* picture. Recording the tag here and letting `oriented()` rotate again
        // double-rotates exactly the photos that are not `.up` (L1030405/409 in the demo library):
        // they render 90° wrong and landscape-shaped. So the buffer is `.up` by construction;
        // `sourceOrientation(of:)` stays for metadata and for the preview path, which *does* need
        // the transform (ImageIO's thumbnail is created with `WithTransform: false`).
        if Self.cpuFlipGate { Self.flipRows(&rgba, width: w, height: h) }
        let image = LinearImage(width: w, height: h, rgba: rgba,
                                colorSpace: colorSpaceID.rawValue, decoderVersion: effective,
                                orientation: .up)
        ph.rowFlip = (CACurrentMediaTime() - cursor) * 1000
        ph.readback = ph.readbackBytes + ph.rowFlip
        ph.total = (CACurrentMediaTime() - tStart) * 1000
        record(ph)
        return DecodeOutcome(image: image, capabilities: capabilities, asShotWhiteBalance: asShot,
                             detailBaseline: detailBaseline, detailApplied: detailApplied,
                             lensProfile: lensProfile)
    }

    /// 359 — the picture placed so that a bottom-up texture render comes out **top-down**.
    ///
    /// `CIContext.render(to: MTLTexture)` writes row 0 of the image into the *last* texture row
    /// (Core Image's origin is bottom-left, a texture's row 0 is its first), which is why this file
    /// used to reverse the rows on the CPU afterwards. Turning the picture over before the render
    /// puts the two conventions on top of each other, so the read-back is already in `LinearImage`
    /// order.
    ///
    /// This is one transform node in the render graph, evaluated on the GPU with the rest of the
    /// render — measured 0.1–0.3 ms added to `submit`, against the 202–210 ms CPU pass it replaces
    /// (acceptance build, 2380×1584 half-float).
    ///
    /// Exactness: the transform maps pixel edges onto pixel edges (extent stays `(0, 0, w, h)`), so
    /// every destination sample sits dead centre on a source sample and the resample degenerates to a
    /// permutation — the digest of the decoded buffer is unchanged (`RAWDecodeBenchTests` compares it
    /// against a 1-way decode of the same files).
    static func topDownPlacement(of image: CIImage, width: Int, height: Int) -> CIImage {
        let flipped = image.transformed(by: CGAffineTransform(a: 1, b: 0, c: 0, d: -1,
                                                             tx: 0, ty: CGFloat(height)))
        return flipped
    }

    /// Reverse the row order of a row-major RGBA buffer in place (vertical mirror of the *rows*).
    ///
    /// Eight bytes at a time, in place: `rowBytes` is `8 × width` for `Float16` RGBA, so a row is
    /// always a whole number of words and no tail case exists. Measured on a 60 MP frame, three
    /// formulations of the same permutation:
    ///
    ///   · elementwise `swapAt` (the original)          152–185 ms — 120 M bounds-checked swaps
    ///   · row → scratch buffer → row, `copyMemory`      261–284 ms — moves 3× the bytes, slower
    ///   · word-wise in place (this)                      33–65 ms  — 1× read + 1× write
    ///
    /// All three produce the same permutation, which is why this stays inside the `v2` decode recipe
    /// and does not mint a `v3` (§3.2): `DecodeLadderTests.testRowFlipIsTheReferencePermutation`
    /// pins it against the elementwise formulation, every sample.
    static func flipRows(_ rgba: inout [Float16], width: Int, height: Int) {
        guard width > 0, height > 1 else { return }
        let rowBytes = width * 4 * MemoryLayout<Float16>.size
        rgba.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            var y = 0
            while y < height / 2 {
                let top = base + y * rowBytes
                let bottom = base + (height - 1 - y) * rowBytes
                let a = top.assumingMemoryBound(to: UInt64.self)
                let b = bottom.assumingMemoryBound(to: UInt64.self)
                for i in 0..<(rowBytes / 8) {
                    let t = a[i]
                    a[i] = b[i]
                    b[i] = t
                }
                y += 1
            }
        }
    }

    // MARK: - orientation of a source file

    /// The one reader both paths use: preview (`PreviewImage.swift`) and decode (here).
    ///
    /// Order of authority, and why:
    /// 1. **HEIF `irot`** — an HEIC carries its display rotation in the container box, and ImageIO
    ///    reports `kCGImagePropertyOrientation` as 1 (or absent) for those files, so the box is the
    ///    only honest source (§11.5). A *real* EXIF tag still wins when it says something other
    ///    than "normal", because that is what every other viewer reads.
    /// 2. **EXIF/TIFF tag** via `kCGImagePropertyOrientation` — JPEG, TIFF, and RAW bodies that
    ///    write one (`CIRAWFilter` reads it too: on this machine `filter.orientation` agrees).
    /// 3. **`CIRAWFilter.orientation`** — for RAW containers ImageIO's property dictionary may omit
    ///    the tag while the RAW pipeline parsed it.
    /// Anything unreadable is `.up`: a guess would be worse than the common case.
    public static func sourceOrientation(of url: URL) -> ImageOrientation {
        let exif = imageIOOrientation(of: url)
        if let irot = heifContainerOrientation(of: url), exif == nil || exif == ImageOrientation.up.rawValue {
            return irot
        }
        if let exif { return ImageOrientation(exifOrDefault: exif) }
        if let filter = CIRAWFilter(imageURL: url) {
            let o = Int(filter.orientation.rawValue)
            if o != ImageOrientation.up.rawValue { return ImageOrientation(exif: o) ?? .up }
        }
        return .up
    }

    static func imageIOOrientation(of url: URL) -> Int? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        else { return nil }
        return (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue
    }

    /// `irot` from an ISO-BMFF container, as an EXIF orientation. `nil` for non-HEIF files and for
    /// containers without the box.
    static func heifContainerOrientation(of url: URL) -> ImageOrientation? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        guard let angle = heifRotationAngle(in: data) else { return nil }
        return ImageOrientation(heifRotationQuarterTurnsCCW: angle)
    }

    /// Walks `ftyp`-rooted boxes looking for `irot`; returns its angle in 90° **counter-clockwise**
    /// quarter turns (0…3), which is what the box stores.
    ///
    /// Extracted from the file reader so it can be tested against synthesized boxes — no HEIC with
    /// a non-zero `irot` exists on this machine to test against, and a parser nobody tested is a
    /// parser that does not work.
    public static func heifRotationAngle(in data: Data) -> Int? {
        guard data.count >= 16 else { return nil }
        let bytes = [UInt8](data)
        guard bytes[4] == 0x66, bytes[5] == 0x74, bytes[6] == 0x79, bytes[7] == 0x70 else { return nil } // "ftyp"
        // Only still-image brands; a QuickTime .mov also starts with ftyp and has no irot.
        let brandWindow = bytes[8..<min(bytes.count, 32)]
        let brands = String(decoding: brandWindow, as: UTF8.self)
        let still: [String] = ["heic", "heix", "heim", "heis", "hevc", "hevx", "mif1", "msf1", "avif", "avis"]
        guard still.contains(where: { brands.contains($0) }) else { return nil }
        return findIrot(bytes, start: 0, end: bytes.count, depth: 0)
    }

    private static func be32(_ b: [UInt8], _ o: Int) -> Int {
        (Int(b[o]) << 24) | (Int(b[o + 1]) << 16) | (Int(b[o + 2]) << 8) | Int(b[o + 3])
    }

    private static func findIrot(_ b: [UInt8], start: Int, end: Int, depth: Int) -> Int? {
        guard depth < 8 else { return nil }
        var o = start
        while o + 8 <= end {
            let size = be32(b, o)
            let type = String(decoding: b[(o + 4)..<(o + 8)], as: UTF8.self)
            let boxEnd = size == 0 ? end : min(o + size, end)
            guard boxEnd > o + 8 || (size == 0) else { return nil }   // corrupt size: stop, do not loop
            switch type {
            case "irot":
                // FullBox in ISO/IEC 23008-12 (`version/flags` then one byte holding the angle);
                // Apple writes a 9-byte box with the single byte alone. The angle lives in the
                // last payload byte either way (`unsigned int(6) reserved; unsigned int(2) angle`).
                if let last = b[o + 8..<boxEnd].last { return Int(last) & 0x03 }
                return nil
            case "meta":   // FullBox: 4 bytes of version/flags before the children
                if let r = findIrot(b, start: o + 12, end: boxEnd, depth: depth + 1) { return r }
            case "iprp", "ipco", "moov", "trak", "mdia", "minf", "stbl":
                if let r = findIrot(b, start: o + 8, end: boxEnd, depth: depth + 1) { return r }
            default:
                break
            }
            if size == 0 { return nil }
            o = boxEnd
        }
        return nil
    }
}

// MARK: - the decode ladder

/// One developed buffer, with the decoder facts that shaped it.
///
/// `capabilities` travels with the pixels because a v9 request can silently become v8
/// (`DecoderCapabilities`); a rung that lost its capabilities in the cache would make the second
/// frame of a photo claim a different decoder than the first.
public struct DecodeRung: Sendable {
    /// The `DecodeOptions.scale` this buffer was developed at (0.5 = the preview rung, 1 = full).
    public let scale: Float
    public let image: LinearImage
    public let capabilities: DecoderCapabilities
    /// Wall-clock cost of the decode that produced it. Only meaningful for a fresh decode; a rung
    /// that came out of the ladder reports the cost it was born with, which is what makes "the
    /// preview was 250 ms, the full was 950 ms" measurable after the fact.
    public let milliseconds: Double
    /// 派单 031: what the decoder reported for the four noise-reduction/detail axes with nothing
    /// assigned. The inspector prints it as the baseline the 0 position means, so the number under a
    /// slider is relative to *this body's* default rather than to a nominal zero.
    public let detailBaseline: DetailBaseline
    /// 097 / 103: the file's own lens profile (nil when it has none). Carried so a frame can hand
    /// it to `RenderInput` without re-reading the file.
    public let lensProfile: LensProfile?

    public init(scale: Float, image: LinearImage, capabilities: DecoderCapabilities,
                milliseconds: Double, detailBaseline: DetailBaseline = .measured,
                lensProfile: LensProfile? = nil) {
        self.scale = scale
        self.image = image
        self.capabilities = capabilities
        self.milliseconds = milliseconds
        self.detailBaseline = detailBaseline
        self.lensProfile = lensProfile
    }
}

/// What a camera request has to ask the ladder for, in presentation order.
///
/// `preview` is the rung that can go on screen *now*. 571-A removed it from the canvas: `plan` is one
/// entry (the target) and `preview` is always `nil`, but the field is kept because the plan type is
/// the controller/queue call surface and the single-rung plan still spells "no preview leg".
/// `target` is the rung the request actually needs.
public struct DecodeLadderPlan: Equatable, Sendable {
    public let preview: Float?
    public let target: Float

    public init(preview: Float?, target: Float) {
        self.preview = preview
        self.target = target
    }

    /// Rungs to fetch and present, in order. The last one is always the target.
    public var rungs: [Float] { preview.map { [$0, target] } ?? [target] }
}

/// The decoded buffers of **the photo the loupe is showing**, keyed by rung.
///
/// Why this type exists at all (§11.10, D12): the loupe used to keep a single `(key, buffer)` slot,
/// so entering 1:1 tiled on a full 60 MP development (941 ms on the reference file) and — worse —
/// the two rungs evicted each other, so `fit → 1:1 → fit → 1:1` developed the same file *three*
/// times. Keying by `(identity, scale)` and keeping one identity resident makes the second visit to
/// either rung a render-only frame, and the counter test proves it.
///
/// Memory: a full 60 MP rung is ~482 MB and the preview rung ~120 MB, so the *higher* rung releases
/// every lower rung of the same photo the moment it lands. A `RenderGraph` can render any zoom from
/// the biggest buffer (that is what `outputWindow` is), which means the preview rung is only ever
/// needed while the full one is still being developed — and the steady-state footprint stays what
/// it was before this type existed (one buffer, not two).
///
/// **Two queues, one lock.** Since Q29 the rungs are *written* from the decode queue (a development
/// that just finished) while they are *read* from the render queue (the next frame), so every member
/// below is guarded by `lock`. The one rule that keeps the lock harmless: it is never held across a
/// development — `rung(identity:scale:decode:)` asks its question, drops the lock, develops, and
/// re-enters to store. A decode under a lock would serialise the two queues again, which is exactly
/// the defect this file's `DecodeQueue` exists to remove.
public final class DecodeLadder {
    /// 571-A — the half-linear rung, kept **for histogram measurement only**. The canvas no longer
    /// asks the ladder for it: a fit frame is either the 1920 px stand-in (533) or the whole picture
    /// at `fullScale`. Nothing in `LoupeController`'s frame path references this constant any more
    /// except the histogram's cache lookup (`preview` key of an older measurement).
    public static let previewScale: Float = 0.5
    /// The rung 1:1 (and everything above it) is rendered from. One source pixel, one buffer pixel.
    public static let fullScale: Float = 1

    private let lock = NSLock()
    private var identity: String?
    /// 570 — extra names this one development answers to, registered by `alias(_:for:)`.
    ///
    /// The document's identity can gain a component **after** the development landed: `present`
    /// installs the decoder's read-back spelling (`resolvedDecoderVersion`), so the same buffer is
    /// suddenly named `photo|ver=8` while the rung was stored as `photo`. An alias is that one
    /// explicit equivalence — never a prefix or fuzzy match — so a lookup that was not registered
    /// still misses exactly as before.
    private var aliases: Set<String> = []
    private var rungs: [Float: DecodeRung] = [:]

    /// Rungs this ladder has developed, and how many requests it answered from the cache. Exposed
    /// for the tests and for the bench; not part of any key.
    private var decodeCount = 0
    private var hitCount = 0
    /// How many rungs the *last* `store` released because a bigger one replaced them.
    private var releaseCount = 0
    /// Developments this ladder has **taken delivery of**, by rung.
    ///
    /// The attributable form of `RAWDecoder.decodeCounts()`, which is process-global and keyed only
    /// by scale: two controllers in one process (a previous test class's loupe that is still
    /// developing, and the one being measured) both land in it. Measured 2026-10-31 in the gate:
    /// `RAWDecoder.decodeCounts()` read `[0.5: 1, 1.0: 2]` while this ladder had developed exactly
    /// two rungs — the third development belonged to a controller from the class that ran before.
    /// Every development funnels through `store` (the inline `rung(...)` path and the decode queue's
    /// completion alike), so counting here is the same fact with an owner attached.
    private var developedCounts: [Float: Int] = [:]

    public var developedRungs: [Float: Int] { locked { developedCounts } }

    public private(set) var decodes: Int {
        get { locked { decodeCount } }
        set { locked { decodeCount = newValue } }
    }
    public private(set) var hits: Int {
        get { locked { hitCount } }
        set { locked { hitCount = newValue } }
    }
    public private(set) var released: Int {
        get { locked { releaseCount } }
        set { locked { releaseCount = newValue } }
    }

    public init() {}

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    /// The rungs currently in memory, smallest first. Debugging/diagnostics only.
    public var residentScales: [Float] { locked { rungs.keys.sorted() } }

    /// The extra identities `alias(_:for:)` registered for the resident development, sorted.
    /// Diagnostics/assertions only.
    public var aliasedIdentities: [String] { locked { aliases.sorted() } }

    /// Register `extra` as another name for the development filed under `identity`.
    ///
    /// Returns `false` when `identity` is not the resident development (a caller that aliased a
    /// photo the ladder has since left) — the alias is never attached to the wrong buffer. The
    /// ladder owns the alias exactly as long as it owns the rungs: `store` of another photo and
    /// `reset()` both drop it.
    @discardableResult
    public func alias(_ extra: String, for identity: String) -> Bool {
        locked {
            guard identity == self.identity else { return false }
            guard extra != identity else { return true }
            aliases.insert(extra)
            return true
        }
    }

    public var best: DecodeRung? {
        locked { rungs.values.max { $0.scale < $1.scale } }
    }

    /// The resident rung at exactly `scale`, or `nil`. Never returns a different rung: a 0.5 buffer
    /// must never be mistaken for a 1.0 one (that is the bug class this type exists to close).
    public func resident(identity: String, scale: Float) -> DecodeRung? {
        locked { answers(to: identity) ? rungs[scale] : nil }
    }

    /// The largest resident rung that is not bigger than `scale` — the best thing that can be shown
    /// while the wanted rung is being developed.
    public func best(identity: String, atOrBelow scale: Float) -> DecodeRung? {
        locked {
            guard answers(to: identity) else { return nil }
            return rungs.values.filter { $0.scale <= scale }.max { $0.scale < $1.scale }
        }
    }

    /// Whether `identity` names the resident development — the stored one or a registered alias.
    private func answers(to identity: String) -> Bool {
        identity == self.identity || aliases.contains(identity)
    }

    /// What the loupe must do for a `target` rung.
    ///
    /// 571-A — the canvas is **two-valued**: it shows the 1920 px stand-in while it waits, then the
    /// whole picture at `target`. There is no intermediate preview rung, so the plan is always the
    /// single target (an empty `rungs` list would leave nothing to draw). `preview` stays in
    /// `DecodeLadderPlan` because the call sites and diagnostics still speak of it, and it is `nil`
    /// here exactly as it was for a resident target.
    public func plan(identity: String, target: Float) -> DecodeLadderPlan {
        _ = identity
        return DecodeLadderPlan(preview: nil, target: target)
    }

    /// Answer a request for one rung, developing it with `decode` on a miss.
    ///
    /// The decode closure is the caller's because only the caller knows the URL and the options;
    /// the *policy* (what a hit is, when a bigger rung releases a smaller one) lives here so the
    /// counter and the memory rule cannot drift from the code path that uses them.
    ///
    /// The lock is **not** held across `decode`: this call is only used by paths that develop inline
    /// (a test, `--ui-smoke`, an import preview). The loupe's own frames go through
    /// `resident`/`best` + `DecodeQueue`, precisely so that a development never sits inside a lock
    /// that a frame needs.
    public func rung(identity: String, scale: Float,
                     decode: () throws -> DecodeRung) rethrows -> (rung: DecodeRung, cached: Bool) {
        if let hit = resident(identity: identity, scale: scale) {
            locked { hitCount += 1 }
            return (hit, true)
        }
        let fresh = try decode()
        locked { decodeCount += 1 }
        store(fresh, identity: identity)
        return (fresh, false)
    }

    /// Put a developed rung in memory, dropping every smaller rung of the same photo.
    public func store(_ rung: DecodeRung, identity: String) {
        locked {
            if identity != self.identity {
                // A different photo: nothing here can be reused, and holding it would be the memory
                // leak the single-slot cache never had.
                rungs.removeAll()
                // 570 — the aliases name *that* development's read-back spelling; another photo
                // must not answer to them.
                aliases.removeAll()
                // The counts are of *this photo's* developments too, or a photo switch would leave
                // the previous file's rungs in the ledger.
                developedCounts.removeAll()
                self.identity = identity
            }
            rungs[rung.scale] = rung
            developedCounts[rung.scale, default: 0] += 1
            releaseCount = 0
            for scale in rungs.keys where scale < rung.scale {
                rungs.removeValue(forKey: scale)
                releaseCount += 1
            }
        }
    }

    /// Forget everything (a new photo, or a decode recipe change).
    public func reset() {
        locked {
            rungs.removeAll()
            aliases.removeAll()
            identity = nil
            releaseCount = 0
        }
    }
}

