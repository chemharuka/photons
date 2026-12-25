import PhotonsLocalization
import AppKit
import Observation
import SwiftUI
import ImageIO
import PhotonsCore
import PhotonsCatalog
import PhotonsExport

// MARK: - export sheet (M5)
//
// The engine (`BatchExporter`, `ExportPreset`, `Exporter`) already existed and had no way in from
// the window; this file is the way in. Three pieces, in the order the data flows:
//
//   1. `UIExportRenderer` — one picture → `DisplayImage`, at the preset's long edge. Deliberately the
//      same shape as `photonsctl export batch`'s renderer (probe → crop → scale → decode → graph →
//      display): the D12 rule is "the export and the screen are one graph, the export just has no
//      viewport", and it stays true only while there is one implementation of it per surface.
//   2. `ExportSheetModel` — the draft `ExportPreset`, the per-item rows, the progress counter. The
//      view reads it; nothing else writes the settings.
//   3. `ExportSheetView` + `ExportSheetController` — SwiftUI in an `NSHostingController`, presented
//      as a real window sheet (no `NSAlert`, no hand-built AppKit form).
//
// Progress is measured, not animated: the render closure is called once per item by `BatchExporter`,
// so "已渲染 k/N" is a count of finished renders. Encoding per item follows the render, so the bar is
// honest about what it knows and says so (a row reads 已渲染 until the report replaces it with the
// file's real size and time).

// MARK: - renderer

public enum UIExportError: LocalizedError {
    case noSourceFile(String)
    case noPixels(String)

    public var errorDescription: String? {
        switch self {
        case .noSourceFile(let name): return Loc.t("{0}: 没有源文件（资产指向的文件不存在）", String(describing: (name)))
        case .noPixels(let name): return Loc.t("{0}: 渲染器没有产出像素", String(describing: (name)))
        }
    }
}

/// The window's export renderer: one decode + one render per picture, at the preset's scale.
///
/// `native` is the asset's own size when the catalog has it; otherwise the file is probed. The long
/// edge applies to the **cropped** picture (that is what the file will contain), exactly as
/// `photonsctl` does it, and `ExportSizing.scale` never upscales.
public enum UIExportRenderer {

    public static func render(item: ExportItem, preset: ExportPreset,
                              native: ImageSize?) throws -> DisplayImage {
        guard let url = item.sourceURL else { throw UIExportError.noSourceFile(item.name) }
        let edit = item.edit ?? .neutral
        let decoder = try RAWDecoder()

        let source: ImageSize
        if let native, native.width > 0, native.height > 0 {
            source = native
        } else {
            let probe = try decoder.probe(url)
            source = ImageSize(width: probe.nativeWidth, height: probe.nativeHeight)
        }

        let content = edit.geometry.outputPixels(in: source)
        let scale = preset.renderScale(content: content)
        let decodeScale = decodeScaleLadder(scale)
        // 194: the export is the **settled** picture, so it develops at the document's own balance —
        // the same development the loupe settles on — and the graph is told the buffer already carries
        // it (S1 identity below). Exporting the as-shot buffer with an S1 gain instead would ship the
        // drag's approximation as the file.
        //
        // The rest of `decodeInputs` follows the same rule: leaving out `decoderVersion` made 导出
        // always develop at Apple's default even when the user had picked v9 in 「解码模型」, and
        // leaving out `detail` shipped the untouched noise-reduction/detail amounts while the screen
        // showed the adjusted ones. The export must ask for the document's development, not a subset.
        let inputs = edit.decodeInputs
        let exportWhiteBalance = inputs.whiteBalance
        let outcome = try decoder.decodeDetailed(url, options: DecodeOptions(
            decoderVersion: inputs.decoderVersion,
            decoderVersionPolicy: inputs.decoderVersionPolicy,
            decoderStoredVersion: inputs.decoderStoredVersion,
            decoderResolvedVersion: inputs.decoderResolvedVersion,
            decoderVersionPreference: DecoderVersionPreference.setting,
            scale: decodeScale,
            whiteBalance: exportWhiteBalance,
            detail: inputs.detail))
        let decoded = outcome.image

        let identity = "export|\(item.id)|v\(decoded.decoderVersion)"
            + String(format: "|s%.4f", decodeScale)
        // 2026-10-28 (P1b) — the export's own graph, with the pool policy a one-shot frame wants:
        //
        //   · `textureRetention: .none` — nothing is kept between frames, because there is no next
        //     frame. A 60 Mpx intermediate is 483 MB and the session is over when this returns.
        //   · `useCache: false` below — one frame cannot hit a cache it fills, so caching here only
        //     pins textures; the render loop gives each stage's input straight back to the pool
        //     instead, which is what holds the peak at two frame textures rather than eleven.
        //   · `releaseAllTextures()` on the way out — the atlas and any slot the frame did keep go
        //     back before the next picture in a batch decodes, so a 20-image batch no longer peaks at
        //     20 × the export's own working set.
        let graph = try RenderGraph(input: RenderInput(image: decoded, identity: identity,
                                                      sourceURL: url,
                                                      lensProfile: outcome.lensProfile,
                                                      whiteBalance: exportWhiteBalance),
                                    textureRetention: .none)
        defer { graph.releaseAllTextures() }
        // 113 — HDR export is **one** render of the HDR frame; the SDR base is a projection of it.
        //
        // The order used to be the other way round (SDR render first, then a second `linearOutput`
        // pass), which meant the gain map's ratio was measured against a picture that had already
        // been hard-cut at display white, and would have split into two unrelated histories the
        // moment the SDR side grew a real tone map (112). Now both halves come from one frame.
        if preset.isHDR {
            let hdr = RenderOptions(canvas: nil,
                                    scale: scale / Double(decodeScale),
                                    display: ExportDisplayOptions.make(
                                        primaries: preset.colorSpace,
                                        bitDepth: preset.effectiveBitDepth,
                                        linearOutput: true),
                                    useCache: false,
                                    wantsPixels: true)
            guard let frame = try graph.render(edit, options: hdr).display else {
                throw UIExportError.noPixels(item.name)
            }
            // 752 — PQ/HLG `Exporter.write` only reads the linear companion (`HDREncoding`), so the
            // SDR projection below (peak scan + Core Image tone map + OETF) would be thrown away.
            // Return the linear frame as both halves; `.gainMap` still needs the real SDR base.
            if preset.hdrKind == .hlg || preset.hdrKind == .pq {
                return DisplayImage(width: frame.width, height: frame.height,
                                    rgba: frame.rgba,
                                    primaries: frame.primaries,
                                    bitDepth: preset.effectiveBitDepth,
                                    linear: LinearPixels(frame))
            }
            // `s4_display_linear` already applied the primaries matrix, so this is tone map + OETF
            // only. 112 — the SDR base gets the same `-r`/`-R` global roll-off toGainMapHDR uses.
            return LinearPixels(frame).displaySDR(bitDepth: preset.effectiveBitDepth,
                                                  toneMap: .global)
        }
        // 109 §3 — SDR with the global tone map takes the same linear exit the HDR base uses, then
        // rolls the highlights into 1 before the OETF. `.none` stays on the historical S4 path below,
        // which is the byte-identical hard clamp.
        if preset.appliesSDRToneMap {
            let linearOptions = RenderOptions(canvas: nil,
                                              scale: scale / Double(decodeScale),
                                              display: ExportDisplayOptions.make(
                                                  primaries: preset.colorSpace,
                                                  bitDepth: preset.effectiveBitDepth,
                                                  linearOutput: true),
                                              useCache: false,
                                              wantsPixels: true)
            guard let frame = try graph.render(edit, options: linearOptions).display else {
                throw UIExportError.noPixels(item.name)
            }
            return LinearPixels(frame).displaySDR(bitDepth: preset.effectiveBitDepth,
                                                  toneMap: .global)
        }
        let options = RenderOptions(canvas: nil,
                                    scale: scale / Double(decodeScale),
                                    display: ExportDisplayOptions.make(
                                        primaries: preset.colorSpace,
                                        bitDepth: preset.effectiveBitDepth),
                                    useCache: false,
                                    wantsPixels: true)
        let result = try graph.render(edit, options: options)
        guard let pixels = result.display else { throw UIExportError.noPixels(item.name) }
        return pixels
    }

    /// Smallest decode scale that still covers `target` — the same ladder the CLI uses, so a
    /// 512 px export of a 60 MP frame decodes at 0.125 on both paths instead of at 1.0 here.
    static func decodeScaleLadder(_ target: Double) -> Float {
        DecodeScaleLadder.rung(atLeast: target)
    }
}

// MARK: - rows

public struct ExportRow: Identifiable, Sendable {
    public enum State: String, Sendable {
        case pending
        case rendering
        case done
        case failed
        case skipped
        case cancelled

        public var symbol: String {
            switch self {
            case .pending: return "circle.dotted"
            case .rendering: return "arrow.triangle.2.circlepath"
            case .done: return "checkmark.circle.fill"
            case .failed: return "xmark.octagon.fill"
            case .skipped: return "arrow.uturn.forward.circle"
            case .cancelled: return "minus.circle"
            }
        }
    }

    public var id: String
    public var name: String
    public var state: State = .pending
    public var detail: String = Loc.t("等待")
    public var fileURL: URL?
    public var pixelSize: ImageSize?
    public var warnings: [String] = []

    public init(id: String, name: String, state: State = .pending, detail: String = Loc.t("等待"),
                fileURL: URL? = nil, pixelSize: ImageSize? = nil,
                warnings: [String] = []) {
        self.id = id
        self.name = name
        self.state = state
        self.detail = detail
        self.fileURL = fileURL
        self.pixelSize = pixelSize
        self.warnings = warnings
    }

    public var isFailure: Bool { state == .failed }
}

// MARK: - model

/// 109 §1 — the two halves of the gain-map row. `HDRExport.GainMap` is the storage spelling; these
/// are what the user picks. Apple's gain map is monochrome by construction, so RGB + Apple is not a
/// state the sheet can enter (picking one side locks the other).
public enum GainMapColorModel: String, Sendable, CaseIterable {
    case rgb
    case mono

    public var displayName: String {
        switch self {
        case .rgb: return "RGB"
        // 438 —— 用户口径：英文要「B&W」，和旁边 RGB 同样宽才协调（`Black & White` 会把分段控件
        // 拉到「ISO / Apple」那一栏，两个控件一起占满整行）。
        // 键必须是中文原文（`LocalizationTableTests.testEveryChineseEntryIsItsOwnKey` 的硬约束），
        // 所以用一个新键「单色」而不是复用「黑白」（那是黑白面板的名字，改它会连带 6 处文案）。
        case .mono: return Loc.t("单色")
        }
    }
}

public enum GainMapVersion: String, Sendable, CaseIterable {
    case iso
    case apple

    public var displayName: String {
        switch self {
        case .iso: return "ISO"
        case .apple: return "Apple"
        }
    }
}

/// The sheet's state: the draft preset, the items, the per-image rows and the report.
///
/// `@Observable` so the SwiftUI leaf re-renders on a row change, `@MainActor` because every write
/// here lands in a view. The export itself runs on a worker (a 20-image batch must not freeze the
/// window) and hops back to this actor for each finished render and once at the end.
@MainActor
@Observable
public final class ExportSheetModel {

    public enum Phase: String, Sendable {
        case idle
        case running
        case finished
    }

    /// 099: the sections, in Lightroom's order, as data — the view and its test read the same list.
    public static let sectionTitles = [Loc.t("位置"), Loc.t("文件命名"), Loc.t("文件设置"), Loc.t("图像尺寸"),
                                       Loc.t("元数据"), Loc.t("导出")]

    /// What the user is editing. Passed to `BatchExporter` verbatim at run time.
    ///
    /// 161 §4 — this is the one `touch()` entry the whole sheet goes through: a write here (or to
    /// `outputDirectory` / `selectionCount` below) while the previous run's 完成 report is still on
    /// screen returns the sheet to 「将导出 N 张 → …」. The controls do not each implement that.
    public var preset: ExportPreset {
        didSet {
            resetFinishedReportAfterConfigurationChange()
            // 787 — format/bitDepth/quality/HDR/sizing/compression all live in `preset`.
            refreshSizeEstimate()
        }
    }
    /// Where the files go. Chosen with a folder picker in the sheet; a sane default otherwise.
    public var outputDirectory: URL {
        didSet { resetFinishedReportAfterConfigurationChange() }
    }

    /// Named presets, one file each (see `ExportPresetStore`).
    public let presetStore: ExportPresetStore
    public private(set) var presetNames: [String] = []
    public private(set) var presetError: String?
    public private(set) var cancellation: CancellationToken?

    /// 109 §2 — the UTIs this machine's ImageIO can write. Injected by the tests so "AVIF is not
    /// offered without an encoder" can be asserted on a machine that happens to have one.
    public let writableUTIs: Set<String>

    /// The format row: only formats with a real encoder, in the enum's stable order.
    public var availableFormats: [ExportFormat] {
        ExportFormat.available(writableUTIs: writableUTIs)
    }

    /// 161 §5 — the last draft the user actually exported, and the close-time writer. `draftStore` is
    /// injected (`AppPreferences.store` in the app) so the tests can run against an in-memory store.
    public let draftStore: ExportDraftPersistence.Store
    /// Set when the remembered blob could not be decoded. The bad blob is removed; the defaults are
    /// used, and the notice is how that is *recorded* rather than silently forgotten.
    public private(set) var draftNotice: String?
    private var lastSuccessfulDraft: ExportDraftPersistence.Draft?
    private var pendingRunDraft: ExportDraftPersistence.Draft?

    /// How many photos the sheet will export — set when it is presented, shown as "将导出 N 张".
    public var selectionCount: Int = 0 {
        didSet { resetFinishedReportAfterConfigurationChange() }
    }

    /// 163 §1.6 — the selected pictures' **crop content** sizes (before the preset's scale). The
    /// controller fills this alongside `natives`; the sheet uses it to update the even-pixel warning
    /// live as the user changes size/percentage. It is not persisted.
    public var selectionContents: [ImageSize] = [] {
        didSet { refreshSizeEstimate() }
    }

    /// 168 §2 — the selected pictures' **own** pixel sizes, straight from the catalog's
    /// `width`/`height` (never a thumbnail). The 长边 default comes from the first entry, because a
    /// batch export describes one size for all of them and the first picture is the one the user is
    /// looking at. Filled by `ExportSheetController.refreshItems`, beside `selectionContents`.
    public var selectionNatives: [ImageSize] = [] {
        didSet { refreshSizeEstimate() }
    }

    /// 787 — pre-export size text, measured by encoding ≤ 3 small patches through the real encoder.
    /// `nil` until an estimate lands (or whenever the source/encoder cannot produce one); the size
    /// row stays exactly as it was when nil.
    public private(set) var sizeEstimateText: String?

    /// 787 — production source for the current picture's camera-linear frame. Wired by
    /// `ExportSheetController` to the session's live anchor frame (`healFrameProvider`); tests inject
    /// the synthetic buffer below instead.
    var sizeEstimateFrameProvider: (() -> LinearImage?)?

    /// 787 — synthetic frame for model tests (same seam pattern as 785's
    /// `opticsEstimateImageForTesting`). Production leaves this `nil`.
    public var sizeEstimateImageForTesting: LinearImage?

    private var sizeEstimateTask: Task<Void, Never>?
    private var sizeEstimateGeneration = 0

    /// `internal(set)` so the footer/layout tests can put the model in a phase without starting a
    /// real render; the app only writes it in `run`/`cancel`/`finish`.
    public internal(set) var phase: Phase = .idle
    public private(set) var total = 0
    public private(set) var rendered = 0
    public private(set) var rows: [ExportRow] = []
    public private(set) var report: BatchExportReport?
    public private(set) var errorText: String?
    /// 557 — the sheet no longer measures time: the summary and the rows dropped the `x.x s` readout.
    /// These two stay as inert zeros only because `ExportSheetSizingTests` still asserts the reset path
    /// clears them; nothing reads a clock into them any more.
    public private(set) var startedAt: CFAbsoluteTime = 0
    public private(set) var finishedAt: CFAbsoluteTime = 0

    /// 454 P3 — the one store the top bar's 后台 panel reads. `nil` in pure-logic tests that do not
    /// care about the panel; the controller passes the session's store, so the sheet and the panel
    /// write the same object.
    public let backgroundTasks: BackgroundTaskStore?
    /// The row this run owns. Non-nil only while that run is in flight.
    private var backgroundTaskID: UUID?
    /// Cancel is one-way for the row's count: after the panel's 取消, in-flight render callbacks may
    /// still arrive, and they must not make a cancelled task look like it progressed further.
    private var taskCancelled = false
    /// Item id → the square-thumbnail key the panel can resolve in P4.
    private var taskThumbKeys: [String: String] = [:]

    /// 454 P3 — the batch seam. Production is `BatchExporter.run`; the tests hand in a fake so a
    /// 40-file batch never has to decode a RAW. Captured on the main actor before the worker hop.
    typealias BatchRun = ([ExportItem], ExportPreset, URL, CancellationToken,
                          @escaping (ExportItem, ExportPreset) throws -> DisplayImage) -> BatchExportReport
    var batchRun: BatchRun = { items, preset, directory, token, render in
        BatchExporter.run(items: items, preset: preset, outputDirectory: directory,
                          concurrency: BatchExporter.defaultConcurrency, cancel: token,
                          rendererAppliesPercent: true, render: render)
    }

    /// 454 P3 — the per-item pixel seam, same reason as `batchRun`: a fake exporter can drive the
    /// progress callbacks without a catalog file or a GPU.
    var imageRenderer: (ExportItem, ExportPreset, ImageSize?) throws -> DisplayImage = { item, preset, native in
        try UIExportRenderer.render(item: item, preset: preset, native: native)
    }

    /// Closed by the view; wired by `ExportSheetController`.
    public var onClose: (() -> Void)?
    public var onReveal: (([URL]) -> Void)?
    public var onChooseDirectory: (() -> Void)?
    /// The 导出 button. The controller owns item assembly (it is the one with the session), so the
    /// view asks rather than reaching into the catalog itself.
    public var onExportRequest: (() -> Void)?

    /// - Parameters:
    ///   - preset: an explicit draft. `nil` means "use the remembered draft, or the factory default".
    ///   - outputDirectory: an explicit destination. `nil` means "the remembered one, or the default".
    ///   - draftStore: the `UserDefaults`-shaped store; injected by tests.
    ///
    /// 161 §5: the sheet is created once per window and opened repeatedly, so its first values are
    /// the **last draft that was exported** (or saved on close), not a hard-coded 2048 long edge.
    public init(preset: ExportPreset? = nil,
                outputDirectory: URL? = nil,
                presetStore: ExportPresetStore? = nil,
                writableUTIs: Set<String>? = nil,
                draftStore: ExportDraftPersistence.Store? = nil,
                backgroundTasks: BackgroundTaskStore? = nil) {
        // 466 —— 默认库由 `ExportDefaults` 决定（app = standard、`--ui-smoke` = 自己的域、测试进程 =
        // 内存库）；显式传进来的 store 优先，P3 的 `backgroundTasks` 保持可选。
        let draftStore = draftStore ?? ExportDefaults.draftStore
        self.draftStore = draftStore
        self.backgroundTasks = backgroundTasks

        let recalled = ExportDraftPersistence.recall(from: draftStore)
        var notice: String?
        var remembered: ExportDraftPersistence.Draft?
        switch recalled {
        case .missing:
            break
        case .draft(let draft):
            remembered = draft
        case .unreadable:
            // 161 §5 M2 — never crash and never silently keep a blob we cannot read. Remove it and
            // say so; the next successful export writes a clean one.
            ExportDraftPersistence.clear(in: draftStore)
            notice = Loc.t("导出设置记忆已损坏，已恢复默认设置")
        }

        let startingPreset = preset ?? remembered?.preset ?? Self.defaultPreset
        self.preset = startingPreset
        self.hdrPreferredEnabled = startingPreset.hdr?.enabled
            ?? startingPreset.format.hdrIsOnByDefault
        // 216 — every container starts from its own table row. A starting preset that names a kind
        // is that container's remembered choice; the others keep their defaults.
        var kinds = Dictionary(uniqueKeysWithValues: ExportFormat.allCases.map {
            ($0, $0.defaultHDRKind)
        })
        if startingPreset.hdrKind != .none { kinds[startingPreset.format] = startingPreset.hdrKind }
        self.hdrPreferredKinds = kinds
        self.outputDirectory = outputDirectory ?? remembered?.directoryURL
            ?? Self.defaultOutputDirectory
        self.writableUTIs = writableUTIs ?? ExportFormat.writableUTIs
        let store = presetStore ?? ExportPresetStore()
        self.presetStore = store
        self.presetNames = store.names
        self.draftNotice = notice
    }

    /// The factory draft (161 §1/§9): the picture's **own** size, quality 0.85, HEIC + HDR gain map +
    /// P3. The sheet is the one surface that owns this draft, so the values live here rather than in
    /// `ExportPreset()` (whose JPEG default is the CLI/API default).
    ///
    /// `nonisolated`: a default argument is evaluated at the call site, which is not the main actor,
    /// and both of these are pure values.
    public nonisolated static var defaultPreset: ExportPreset {
        ExportPreset(name: Loc.t("默认"), format: .heic, quality: 0.85,
                     bitDepth: 8, colorSpace: .displayP3, sdrToneMapping: .global,
                     hdr: HDRExport(gainMap: .iso), writeXMP: false, nameTemplate: "{name}",
                     sizingMode: ExportSizingMode.none, ppi: 240)
    }

    /// 161 §1 — the old factory draft, still selectable in the preset popup. It has its own name and
    /// purpose (a HEIC safe to hand to anyone), so it keeps its 2048 long edge and 0.95 quality; only
    /// the **default** moved.
    public nonisolated static var network2048Preset: ExportPreset {
        ExportPreset(name: Loc.t("网络 2048"), format: .heic, longEdge: 2048, quality: 0.95,
                     bitDepth: 8, colorSpace: .displayP3, sdrToneMapping: .global,
                     hdr: HDRExport(gainMap: .iso), writeXMP: false, nameTemplate: "{name}")
    }

    /// Built-in presets shown beside the user's saved files. They are read-only: saving/deleting only
    /// ever touches `presetStore`'s directory.
    public nonisolated static var builtInPresets: [ExportPreset] { [network2048Preset] }

    public nonisolated static var builtInPresetNames: [String] { builtInPresets.compactMap(\.name) }

    /// The popup's rows: built-ins first, then the saved files that are not already named there.
    public var presetPickerNames: [String] {
        var names = Self.builtInPresetNames
        for name in presetNames where !names.contains(name) { names.append(name) }
        return names
    }

    /// A built-in is read-only only while there is no saved file of the same name; a user who saved
    /// their own 网络 2048 owns that file and may delete it.
    public func isBuiltInPreset(_ name: String) -> Bool {
        Self.builtInPresetNames.contains(name) && !presetNames.contains(name)
    }

    public nonisolated static var defaultOutputDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(Loc.t("Pictures/Photons 导出"), isDirectory: true)
    }

    // MARK: HDR (106)

    /// The user's last HDR checkbox choice. Kept here (not in a fresh `@State`) so a format round
    /// trip — HEIC → JPEG → HEIC — restores what they picked instead of resetting to `true`.
    public private(set) var hdrPreferredEnabled: Bool
    /// 216 — the user's last HDR *kind* **per container**. Every entry starts at that container's
    /// `defaultHDRKind`, and only an explicit pick (`setHDRKind`) rewrites it, so a format switch
    /// falls back to the new container's own kind without overwriting (or inheriting) another one's.
    public private(set) var hdrPreferredKinds: [ExportFormat: HDRKind]

    /// 216 — the kind the current container will use: what the user last picked there, else its
    /// default. Reading it never mutates the memory, so TIFF's automatic PQ cannot stick to HEIC.
    public var hdrPreferredKind: HDRKind {
        hdrPreferredKinds[preset.format] ?? preset.format.defaultHDRKind
    }

    /// What the checkbox shows. Every writable container has at least one HDR kind (JPEG: gain map;
    /// PNG/TIFF: PQ/HLG; HEIC/AVIF: all), so the row is only off when the user turns it off.
    public var hdrEnabled: Bool {
        guard !availableHDRKinds.isEmpty else { return false }
        return preset.hdr?.enabled ?? hdrPreferredEnabled
    }

    public var hdrGainMap: HDRExport.GainMap {
        get { preset.hdr?.gainMap ?? .iso }
        set { updateHDR { $0.gainMap = newValue } }
    }

    /// 163 §1.3 — which HDR path the sheet is offering (增益图 / HLG / PQ). 216 — the default is the
    /// current container's `defaultHDRKind` (gain map for JPEG/HEIC/AVIF, PQ for TIFF/PNG); the row
    /// only shows while HDR is on.
    public var hdrKind: HDRKind {
        get { preset.hdrKind }
        set { setHDRKind(newValue) }
    }

    /// The kinds this container may carry, in display order. JPEG offers only the gain map (no 8-bit
    /// PQ/HLG); PNG/TIFF offer only the two transfer curves; HEIC/AVIF offer all three.
    public var availableHDRKinds: [HDRKind] {
        preset.format.hdrKinds.filter { $0 != .none }
    }

    /// 163 §1.3 — choosing PQ/HLG locks the bit depth to the container's one legal value (HEIF 10,
    /// PNG/TIFF 16) in the same write, so the UI can never leave a `validated()`-illegal pair behind.
    public func setHDRKind(_ kind: HDRKind) {
        if kind == .none {
            setHDR(false)
            return
        }
        guard preset.format.supports(kind) else { return }
        hdrPreferredKinds[preset.format] = kind
        updateHDR { $0.kind = kind }
        if let locked = preset.format.hdrTransferBitDepth(for: kind) {
            preset.bitDepth = locked
        }
        if kind != .none { hdrPreferredEnabled = true }
    }

    public var hdrHalfSize: Bool {
        get { preset.hdr?.halfSize ?? true }
        set { updateHDR { $0.halfSize = newValue } }
    }

    /// 109 §1 — which half of the gain-map row is highlighted. `.iso` is the only RGB spelling, so
    /// RGB and `.mono`/`.apple` are the two sides of the same three-value enum.
    public var gainMapColorModel: GainMapColorModel {
        preset.hdr?.gainMap == .iso ? .rgb : .mono
    }

    /// `.apple` is the only Apple spelling; both ISO values read as version ISO.
    public var gainMapVersion: GainMapVersion {
        preset.hdr?.gainMap == .apple ? .apple : .iso
    }

    /// Apple's gain map is single-channel, so choosing RGB locks the version to ISO; choosing Apple
    /// locks the model to 黑白. The sheet never shows an illegal pair, and the preset can never hold
    /// one either.
    public func setGainMapColorModel(_ model: GainMapColorModel) {
        switch model {
        case .rgb:
            updateHDR { $0.gainMap = .iso }
        case .mono:
            updateHDR { $0.gainMap = gainMapVersion == .apple ? .apple : .mono }
        }
    }

    public func setGainMapVersion(_ version: GainMapVersion) {
        updateHDR { hdr in
            switch version {
            case .apple:
                hdr.gainMap = .apple
            case .iso:
                hdr.gainMap = gainMapColorModel == .rgb ? .iso : .mono
            }
        }
    }

    /// 109 §1 — HDR on shows the gain-map row and hides tone mapping; HDR off is the reverse.
    /// 163 — PQ/HLG are single-picture paths, so the gain-map row only appears for `.gainMap`.
    public var showsGainMapRows: Bool { hdrEnabled && preset.hdrKind == .gainMap }
    public var showsToneMappingRow: Bool { !hdrEnabled }

    /// 109 §3 — only an SDR export consults this.
    public var sdrToneMapping: SDRToneMapping {
        get { preset.sdrToneMapping }
        set { preset.sdrToneMapping = newValue }
    }

    public func setSDRToneMapping(_ value: SDRToneMapping) {
        preset.sdrToneMapping = value
    }

    /// 109 §1 / 108 — the bit-depth row's legal values for the current format.
    /// 163 §1.3 — while PQ/HLG is selected this is the single locked value, not a menu.
    public var bitDepths: [Int] {
        hdrEnabled ? preset.format.bitDepths(for: preset.hdrKind) : preset.format.bitDepths
    }

    public func selectBitDepth(_ depth: Int) {
        guard bitDepths.contains(depth) else { return }
        preset.bitDepth = depth
        // 786 — JPEG-compressed TIFF is 8-bit only; switching to 16 falls back to ZIP.
        if preset.effectiveBitDepth == 16 && preset.tiffCompression == .jpeg {
            preset.tiffCompression = .zip
        }
    }

    // MARK: TIFF compression (786)

    /// The compression row only exists for TIFF exports; every other container keeps its old
    /// layout byte for byte.
    public var showsTIFFCompression: Bool { preset.format == .tiff }

    /// The compression choices for the current output depth. Long edge is not measured here (that
    /// would need a decode path in the model), so 0 = unrestricted and only the 8-bit rule applies.
    public var tiffCompressionChoices: [TIFFCompression] {
        TIFFCompression.choices(bitDepth: preset.effectiveBitDepth, longEdge: 0)
    }

    /// Only a choice this output can legally write is accepted; anything else is ignored.
    public func selectTIFFCompression(_ compression: TIFFCompression) {
        guard tiffCompressionChoices.contains(compression) else { return }
        preset.tiffCompression = compression
    }

    /// The 文件设置 picker's door. 216: HDR stays on across a format switch — the new container
    /// falls back to its own remembered kind (TIFF/PNG from a gain map land on PQ) instead of turning
    /// HDR off. A depth the new container cannot store is clamped, then locked by that kind.
    public func selectFormat(_ format: ExportFormat) {
        guard availableFormats.contains(format) else { return }
        preset.format = format
        preset.bitDepth = format.clampedBitDepth(preset.bitDepth)
        applyHDR(enabled: hdrPreferredEnabled)
    }

    /// The HDR checkbox. Writes through to the preset the batch will use.
    public func setHDR(_ enabled: Bool) {
        hdrPreferredEnabled = enabled
        applyHDR(enabled: enabled)
    }

    private func applyHDR(enabled: Bool) {
        guard enabled else {
            updateHDR { $0.enabled = false }
            return
        }
        // 216 — the container's remembered kind, else its table default. The fallback never writes
        // back into the memory: another container's choice must not leak into this one.
        let remembered = hdrPreferredKind
        let kind = preset.format.supports(remembered)
            ? remembered : preset.format.defaultHDRKind
        guard kind != .none else {
            updateHDR { $0.enabled = false }
            return
        }
        updateHDR { $0.kind = kind }
        if let locked = preset.format.hdrTransferBitDepth(for: kind) {
            preset.bitDepth = locked
        }
    }

    private func updateHDR(_ body: (inout HDRExport) -> Void) {
        // 216 — a preset without an HDR block (a legacy SDR draft) now starts HDR on, and its kind
        // comes from the same table the sheet and the tests read.
        var hdr = preset.hdr ?? HDRExport(enabled: preset.format.hdrIsOnByDefault,
                                          kind: preset.format.defaultHDRKind)
        body(&hdr)
        preset.hdr = hdr
    }

    // MARK: sizing (161 §1–§3)

    /// 161 §1–§3 — the 尺寸模式 popup's one write path. Setting the mode is not enough on its own: the old draft
    /// carries a `longEdge`, and `ExportPreset.renderScale` still honours it in `.none` mode. That was
    /// the "选原尺寸却出 2048" break — the popup wrote `.none`, but the renderer kept the 2048 ceiling.
    /// Clearing it here makes `原尺寸` mean scale 1 for the whole path (prediction, render, batch).
    ///
    /// 168 §2 — switching **to** 长边 starts from the current picture's own long edge (catalog pixels,
    /// not a thumbnail), not the old hard-coded 2048. An already-set value is kept: switching photos
    /// or re-entering the mode must not throw away what the user typed.
    public func selectSizingMode(_ mode: ExportSizingMode) {
        preset.sizingMode = mode
        switch mode {
        case .none:
            preset.longEdge = nil
        case .longEdge:
            if preset.longEdge == nil { preset.longEdge = currentLongEdge ?? 2048 }
        case .percent:
            if preset.percent == nil { preset.percent = 100 }
        }
    }

    /// 168 §2 — the first selected picture's long edge, in catalog pixels. `nil` when the catalog has
    /// no real dimensions for the selection (then `selectSizingMode` keeps a neutral fallback).
    ///
    /// `selectionNatives` is the primary source (the asset's own pixels). `selectionContents` is the
    /// same catalog measurement after the crop, and is the fallback for a caller that only filled
    /// that one — still real pixels, never a thumbnail.
    public var currentLongEdge: Int? {
        let sizes = selectionNatives.isEmpty ? selectionContents : selectionNatives
        guard let first = sizes.first else { return nil }
        let edge = max(first.width, first.height)
        return edge > 0 ? edge : nil
    }

    /// 206 — the PPI row's one write path: `nil` turns the tag off, a number is clamped to
    /// `ExportPreset.ppiRange` instead of being rejected (a typed 700 means "the maximum").
    public func setPPI(_ value: Int?) {
        preset.ppi = value.map {
            min(max($0, ExportPreset.ppiRange.lowerBound), ExportPreset.ppiRange.upperBound)
        }
    }

    /// 217 — the quality row's one write path, shared by its slider and its number field. A legal
    /// number is clamped into the slider's 0.10–1.00 travel and kept at the two decimals the row
    /// shows; a non-finite value never reaches `preset`.
    public func setQuality(_ value: Double) {
        guard value.isFinite else { return }
        let clamped = min(max(value, 0.10), 1.00)
        preset.quality = (clamped * 100).rounded() / 100
    }

    /// The exact struct handed to `BatchExporter`. A defensive normalisation as well as the panel
    /// write: a saved/legacy preset with `sizingMode == .none` *and* a stale `longEdge` must not
    /// render at 2048 just because it did not pass through `selectSizingMode`.
    public var effectivePreset: ExportPreset {
        var out = preset
        if out.sizingMode == .none { out.longEdge = nil }
        return out
    }

    /// 206 — the output pixel size for one crop, through the same `ExportSizing` + gain-map trim the
    /// batch uses. `predictedSizeText` and the MP readout both read this, so the sheet cannot show a
    /// number the file will not have.
    public func predictedOutputSize(native: ImageSize) -> ImageSize {
        let preset = effectivePreset
        var size = ExportSizing.outputSize(content: native,
                                           scale: preset.renderScale(content: native))
        if preset.hdrKind == .gainMap, preset.hdr?.halfSize == true {
            size = GainMapSizing.plan(size, halfSize: true).output
        }
        return size
    }

    /// What the output pixels will be for a crop of `native`. The sheet's prediction and the batch's
    /// render both go through `ExportSizing`, so this is a forecast, not a restatement.
    /// 163 §1.6 — a half-size gain map trims an odd edge, so the forecast shows the real output.
    public func predictedSizeText(native: ImageSize) -> String {
        let size = predictedOutputSize(native: native)
        return "\(size.width)×\(size.height)"
    }

    /// 206 — the 图像尺寸 section's MP line, from the same predicted output size as
    /// `predictedSizeText` (never `width × percent` by hand). One output size prints `"24.0 MP"`
    /// (one decimal, rounded half away from zero); several different output sizes print
    /// `"N 种尺寸"` instead of pretending one number describes the batch. `nil` when the selection
    /// has no measured pixels yet, so the row is absent rather than wrong.
    public var predictedMegapixelText: String? {
        let sizes = selectionNatives.isEmpty ? selectionContents : selectionNatives
        guard !sizes.isEmpty else { return nil }
        let outputs = sizes.map { predictedOutputSize(native: $0) }
        let distinct = Set(outputs.map { "\($0.width)x\($0.height)" })
        if distinct.count > 1 { return Loc.t("{0} 种尺寸", String(describing: (distinct.count))) }
        let size = outputs[0]
        let megapixels = Double(size.width) * Double(size.height) / 1_000_000
        return String(format: "%.1f MP", (megapixels * 10).rounded() / 10)
    }

    // MARK: pre-export size estimate (787)

    /// Recompute the size estimate for the current preset and selection. A no-op (clears the text)
    /// when there is no source frame. Production work runs on a utility task with a short debounce,
    /// and a generation check drops every stale result; the model-test seam runs inline so its test
    /// can read the text immediately.
    public func refreshSizeEstimate() {
        sizeEstimateTask?.cancel()
        sizeEstimateTask = nil
        sizeEstimateGeneration &+= 1
        let generation = sizeEstimateGeneration

        guard let image = sizeEstimateImageForTesting ?? sizeEstimateFrameProvider?(),
              image.width > 0, image.height > 0,
              image.rgba.count == image.width * image.height * 4 else {
            sizeEstimateText = nil
            return
        }
        let preset = self.preset
        let options = preset.exportOptions
        let outputPixels = sizeEstimateOutputPixels(
            fallback: ImageSize(width: image.width, height: image.height))
        guard outputPixels > 0 else {
            sizeEstimateText = nil
            return
        }

        if sizeEstimateImageForTesting != nil {
            let patch = Self.estimatePatch(from: image)
            let display = Self.estimateDisplayImage(from: patch, preset: preset)
            if let sample = try? ExportFileSizeEstimate.estimate(images: [display], options: options),
               let bytes = ExportFileSizeEstimate.bytes(from: sample, outputPixels: outputPixels) {
                sizeEstimateText = ExportFileSizeEstimate.text(forBytes: bytes)
            } else {
                sizeEstimateText = nil
            }
            return
        }

        sizeEstimateTask = Task { [weak self] in
            // Coalesce a slider/format burst: only the newest request after the quiet window runs.
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled else { return }
            let text = await Task.detached(priority: .utility) { () -> String? in
                let patch = Self.estimatePatch(from: image)
                let display = Self.estimateDisplayImage(from: patch, preset: preset)
                guard let sample = try? ExportFileSizeEstimate.estimate(images: [display],
                                                                        options: options),
                      let bytes = ExportFileSizeEstimate.bytes(from: sample,
                                                               outputPixels: outputPixels) else {
                    return nil
                }
                return ExportFileSizeEstimate.text(forBytes: bytes)
            }.value
            guard !Task.isCancelled, let self,
                  self.sizeEstimateGeneration == generation else { return }
            self.sizeEstimateText = text
        }
    }

    /// Output pixels for the first selected picture through the same forecast as `predictedMegapixelText`
    /// (`ExportSizing` + gain-map trim, including `noUpscale`). Falls back to the sampled frame's own
    /// size when the catalog has no measured dimensions yet (the model-test seam).
    private func sizeEstimateOutputPixels(fallback: ImageSize) -> Int {
        let sizes = selectionNatives.isEmpty ? selectionContents : selectionNatives
        let size = predictedOutputSize(native: sizes.first ?? fallback)
        let (pixels, overflow) = size.width.multipliedReportingOverflow(by: size.height)
        return overflow ? 0 : max(0, pixels)
    }

    /// 787 — centre-crop the frame to the patch before OETF so a 60 MP frame is never converted in
    /// full just to sample 512 px (`ExportFileSizeEstimate.estimate` crops the same region again,
    /// which is then a no-op). Matches the renderer's SDR/HDR branch in `UIExportRenderer.render`:
    /// PQ/HLG keeps the linear companion, gain map/global SDR takes the tone-mapped base, and the
    /// legacy hard-clamp SDR path has no tone map.
    nonisolated static func estimateDisplayImage(from image: LinearImage,
                                                 preset: ExportPreset) -> DisplayImage {
        let w = image.width, h = image.height
        let bitDepth = preset.effectiveBitDepth
        let primaries = preset.colorSpace
        let linear = LinearPixels(width: w, height: h, rgba: image.rgba, primaries: primaries)
        if preset.isHDR {
            if preset.hdrKind == .hlg || preset.hdrKind == .pq {
                return DisplayImage(width: w, height: h, rgba: image.rgba,
                                    primaries: primaries, bitDepth: bitDepth, linear: linear)
            }
            return linear.displaySDR(bitDepth: bitDepth, toneMap: .global)
        }
        if preset.appliesSDRToneMap {
            return linear.displaySDR(bitDepth: bitDepth, toneMap: .global)
        }
        return linear.displaySDR(bitDepth: bitDepth)
    }

    /// 787 — centre crop of a `LinearImage` to at most 512 px on each side (no resampling, so the
    /// patch keeps the photograph's real noise).
    nonisolated static func estimatePatch(from image: LinearImage,
                                          maxEdge: Int = ExportFileSizeEstimate.maxPatchEdge) -> LinearImage {
        let w = image.width, h = image.height
        let pw = min(w, maxEdge), ph = min(h, maxEdge)
        if pw == w && ph == h { return image }
        let x0 = (w - pw) / 2, y0 = (h - ph) / 2
        var out = [Float16](repeating: 0, count: pw * ph * 4)
        let rowValues = pw * 4
        for y in 0..<ph {
            let src = ((y0 + y) * w + x0) * 4
            let dst = y * rowValues
            out.replaceSubrange(dst..<(dst + rowValues),
                                with: image.rgba[src..<(src + rowValues)])
        }
        return LinearImage(width: pw, height: ph, rgba: out, colorSpace: image.colorSpace,
                           decoderVersion: image.decoderVersion, orientation: .up)
    }

    /// 163 §1.6 — the conditional grey line under the half-size control. `nil` when the control is
    /// off, the HDR kind is not a gain map, or every selected output is already even (no blank row).
    public var halfSizeCropHint: String? {
        guard hdrEnabled, preset.hdrKind == .gainMap,
              (preset.hdr?.halfSize ?? true), !selectionContents.isEmpty else { return nil }
        var odd: [(input: ImageSize, crop: HalfSizeCrop)] = []
        for content in selectionContents {
            let size = ExportSizing.outputSize(content: content,
                                               scale: preset.renderScale(content: content))
            let plan = GainMapSizing.plan(size, halfSize: true)
            if plan.crop.isNeeded { odd.append((size, plan.crop)) }
        }
        guard let first = odd.first else { return nil }
        if odd.count == 1 {
            return first.crop.hint(current: first.input)
        }
        return Loc.t("半尺寸需要偶数像素：{0} 张照片将裁到偶数边（右/下各 1 px）", String(describing: (odd.count)))
    }

    // MARK: status line (161 §4)

    /// Every configuration change lands here (through `preset`/`outputDirectory`/`selectionCount`'s
    /// `didSet`). It only acts on a finished report: during `.running` the report is live and must not
    /// be cleared, and an untouched sheet keeps its 完成 line.
    private func resetFinishedReportAfterConfigurationChange() {
        guard phase == .finished else { return }
        phase = .idle
        total = 0
        rendered = 0
        rows = []
        report = nil
        errorText = nil
        startedAt = 0
        finishedAt = 0
        cancellation = nil
    }

    // MARK: derived

    public var progress: Double {
        total == 0 ? 0 : min(1, Double(rendered) / Double(total))
    }

    public var writtenCount: Int { rows.filter { $0.state == .done }.count }
    public var failedCount: Int { rows.filter { $0.state == .failed }.count }
    public var skippedCount: Int { rows.filter { $0.state == .skipped }.count }
    public var cancelledCount: Int { rows.filter { $0.state == .cancelled }.count }
    public var writtenURLs: [URL] { rows.compactMap { $0.state == .done ? $0.fileURL : nil } }

    public var summaryLine: String {
        switch phase {
        case .idle:
            return Loc.t("将导出 {0} 张 → {1}", String(describing: (selectionCount)), String(describing: (preset.summary)))
        case .running:
            return String(format: Loc.t("导出中… 已渲染 %d/%d"), rendered, total)
        case .finished:
            var parts = [String(format: Loc.t("完成：%d 个文件"), writtenCount)]
            if skippedCount > 0 { parts.append(Loc.t("跳过 {0}", String(describing: (skippedCount)))) }
            if cancelledCount > 0 { parts.append(Loc.t("取消 {0}", String(describing: (cancelledCount)))) }
            if failedCount > 0 { parts.append(Loc.t("失败 {0}", String(describing: (failedCount)))) }
            return parts.joined(separator: "，")
        }
    }

    public var canRun: Bool {
        phase != .running && selectionCount > 0
            && !preset.nameTemplate.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// 161 §7 — the footer as data. The view builds its buttons from this list, so "取消 only while
    /// running, 关闭 every other phase" is one rule the test can assert without an AppKit leaf
    /// (SwiftUI's buttons are drawn by the framework and are not `NSButton`s under `swift test`).
    public struct FooterItem: Identifiable, Equatable {
        public enum Kind: String, Equatable { case reveal, close, cancel, export }
        public var kind: Kind
        public var title: String
        public var isEnabled: Bool
        public var id: Kind { kind }
    }

    public var footerItems: [FooterItem] {
        if phase == .running {
            // 关闭 is not built at all while files are being written: hiding the sheet would not
            // stop the batch ("关了但还在写文件").
            return [FooterItem(kind: .cancel, title: Loc.t("取消"), isEnabled: true),
                    FooterItem(kind: .export, title: Loc.t("导出"), isEnabled: false)]
        }
        var items: [FooterItem] = []
        if phase == .finished {
            if writtenCount > 0 {
                items.append(FooterItem(kind: .reveal, title: Loc.t("在 Finder 中显示"), isEnabled: true))
            }
            // §7's finished order: 在 Finder 中显示 → 再导出一次 → 关闭.
            items.append(FooterItem(kind: .export, title: Loc.t("再导出一次"), isEnabled: canRun))
            items.append(FooterItem(kind: .close, title: Loc.t("关闭"), isEnabled: true))
        } else {
            items.append(FooterItem(kind: .close, title: Loc.t("关闭"), isEnabled: true))
            items.append(FooterItem(kind: .export, title: Loc.t("导出"), isEnabled: canRun))
        }
        return items
    }

    /// The footer's one line: the empty prompt, live progress, or the finished report. Errors win —
    /// they are why a run stopped, and the footer is where the user is looking after pressing 导出.
    public var footerStatus: String {
        if let errorText { return errorText }
        if phase == .idle, rows.isEmpty { return Loc.t("还没有导出。选择照片，点“导出”。") }
        return summaryLine
    }

    // MARK: running

    /// Validate, then hand the batch to the engine on a worker. Returns immediately; `true` means
    /// this run actually started and the caller (the controller) may close the sheet.
    ///
    /// - Parameter natives: asset id → the asset's own pixel size, when the catalog knows it. Items
    ///   without an entry are probed. This is what keeps the UI out of the decoder for sizes.
    /// - Parameter thumbKeys: asset id → the square thumbnail key the 后台 row shows while it runs.
    @discardableResult
    public func run(items: [ExportItem], natives: [String: ImageSize] = [:],
                    thumbKeys: [String: String] = [:]) -> Bool {
        guard phase != .running else { return false }
        guard !items.isEmpty else {
            errorText = Loc.t("没有选中的照片")
            return false
        }
        do {
            _ = try preset.validated()
        } catch {
            errorText = error.localizedDescription
            return false
        }
        errorText = nil
        report = nil
        total = items.count
        rendered = 0
        selectionCount = items.count
        rows = items.map { ExportRow(id: $0.id, name: $0.name) }
        phase = .running
        let token = CancellationToken()
        cancellation = token
        taskCancelled = false
        taskThumbKeys = thumbKeys

        // 454 P3 — one row, created before the worker starts. The panel's 取消 is the registered
        // action; dismissing the sheet is not.
        if let store = backgroundTasks {
            let taskID = store.begin(BackgroundTask(kind: .export,
                                                    title: Loc.t("导出 {0} 张照片",
                                                                 String(describing: items.count)),
                                                    total: items.count,
                                                    currentAssetID: items.first?.id,
                                                    currentThumbKey: items.first.flatMap {
                                                        thumbKeys[$0.id]
                                                    }))
            backgroundTaskID = taskID
            store.registerCancel(id: taskID) { [weak self] in self?.cancel() }
        }

        // Snapshot at the click, not at completion: the sheet is disabled during the run, and the
        // rows' sizes must describe the preset the files were actually written with.
        let preset = effectivePreset
        let directory = outputDirectory
        // 161 §5 — what a successful run remembers. The draft is the *run's* snapshot, so a field
        // the user changes after the report appears cannot leak into "last used".
        pendingRunDraft = ExportDraftPersistence.Draft(preset: preset, outputDirectory: directory)
        let imageRenderer = self.imageRenderer
        let batchRun = self.batchRun
        let render: (ExportItem, ExportPreset) throws -> DisplayImage = { item, preset in
            // 488 — the panel's square is 「正在处理的那张」, so the row moves to this item when its
            // render starts, not when it finishes. The count still advances on completion.
            DispatchQueue.main.async { [weak self] in self?.markStarted(item) }
            let image = try imageRenderer(item, preset, natives[item.id])
            // Called on a `BatchExporter` worker: the counter belongs to the main actor.
            DispatchQueue.main.async { [weak self] in self?.markRendered(item) }
            return image
        }
        // 601 — the row's terminal write must not depend on a `[weak self]` main-queue hop: the
        // sheet dismisses as soon as the run starts, and the controller that owns this model may
        // already be gone (a second export, a closed window). `finish(with:)` then no-ops and the
        // row stays `.running` forever. The worker therefore owns a strong store + task id, and a
        // `defer` closes the row for *every* return path of `batchRun` — report or not.
        let backgroundStore = backgroundTasks
        let backgroundTask = backgroundTaskID
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var report: BatchExportReport?
            defer {
                let finishedReport = report
                let wasCancelled = token.isCancelled
                DispatchQueue.main.async {
                    if let backgroundStore, let backgroundTask {
                        let state: BackgroundTask.State
                        if wasCancelled {
                            state = .cancelled
                        } else if let finishedReport {
                            state = finishedReport.failures.isEmpty ? .finished : .failed
                        } else {
                            state = .failed
                        }
                        backgroundStore.finish(
                            id: backgroundTask,
                            state: state,
                            failureCount: finishedReport?.failures.count ?? (wasCancelled ? 0 : 1))
                        backgroundStore.forgetCancel(id: backgroundTask)
                    }
                    if let finishedReport {
                        self?.finish(with: finishedReport)
                    } else {
                        self?.finishWithoutReport()
                    }
                    // Drop the model's handle once the row is terminal. When the model is gone this
                    // is a no-op and the store above has already done the bookkeeping.
                    self?.backgroundTaskID = nil
                }
            }
            report = batchRun(items, preset, directory, token, render)
        }
        return true
    }

    /// The 取消 button. In-flight renders finish; queued items come back as cancelled.
    public func cancel() {
        guard phase == .running else { return }
        taskCancelled = true
        cancellation?.cancel()
    }

    /// `rendered` is the count of callbacks, not an index: `BatchExporter` runs two items at once,
    /// so completion order is not request order. The row must say 1, 2, 3 in callback order.
    private func markStarted(_ item: ExportItem) {
        guard phase == .running, !taskCancelled else { return }
        if let taskID = backgroundTaskID, let store = backgroundTasks {
            store.advance(id: taskID,
                          currentAssetID: item.id,
                          currentThumbKey: taskThumbKeys[item.id])
        }
    }

    private func markRendered(_ item: ExportItem) {
        guard phase == .running, !taskCancelled else { return }
        rendered = min(total, rendered + 1)
        if let taskID = backgroundTaskID, let store = backgroundTasks {
            store.advance(id: taskID,
                          completed: rendered,
                          currentAssetID: item.id,
                          currentThumbKey: taskThumbKeys[item.id])
        }
        if let index = rows.firstIndex(where: { $0.id == item.id }) {
            rows[index].state = .rendering
            rows[index].detail = Loc.t("已渲染，写入中…")
        }
    }

    /// Internal (not private) so the persistence/status tests can feed it a real `BatchExporter` report
    /// without a RAW fixture; the app reaches it from the worker's main-queue hop.
    ///
    /// 601 — this method no longer writes the background row. The worker's `defer` in `run` is the
    /// single terminal write, so a released sheet model cannot leave a `.running` row behind; keep
    /// the two places from closing the same row twice.
    func finish(with report: BatchExportReport) {
        backgroundTaskID = nil
        taskCancelled = false
        taskThumbKeys = [:]

        self.report = report
        cancellation = nil
        rendered = report.outcomes.filter { !$0.cancelled }.count
        rows = report.outcomes.map { outcome in
            var row = ExportRow(id: outcome.id, name: outcome.sourceName)
            row.fileURL = outcome.fileURL
            row.pixelSize = outcome.pixelSize
            row.warnings = outcome.warnings
            if outcome.isSuccess {
                row.state = .done
                row.detail = [
                    outcome.pixelSize.map { "\($0.width)×\($0.height)" } ?? "—",
                    byteText(outcome.fileBytes),
                ].joined(separator: " · ")
                if !outcome.warnings.isEmpty {
                    row.detail += Loc.t(" · {0} 条警告", String(describing: (outcome.warnings.count)))
                }
            } else if outcome.cancelled {
                row.state = .cancelled
                row.detail = Loc.t("已取消")
            } else if outcome.skipped {
                row.state = .skipped
                row.detail = Loc.t("跳过：目标文件已存在")
            } else {
                row.state = .failed
                row.detail = Loc.t("失败：{0}", String(describing: (outcome.error ?? Loc.t("未知原因"))))
            }
            return row
        }
        phase = .finished

        // 161 §5 — write the draft once, on a run that actually produced files. A failed or fully
        // cancelled run leaves the previous "last used" draft alone (M3).
        if writtenCount > 0 {
            // `pendingRunDraft` is the run's own snapshot in production. The fallback keeps the
            // persistence tests honest when they feed `finish` a report directly.
            let draft = pendingRunDraft ?? ExportDraftPersistence.Draft(
                preset: effectivePreset, outputDirectory: outputDirectory)
            lastSuccessfulDraft = draft
            ExportDraftPersistence.save(preset: draft.preset,
                                        outputDirectory: draft.directoryURL,
                                        to: draftStore)
        }
        pendingRunDraft = nil
    }

    /// 601 — the worker always produces a report today; this is the defensive exit for a future
    /// engine seam that returns without one. The store side is already closed by the worker's
    /// `defer`; the sheet must still leave `.running` so a retry is not refused forever.
    private func finishWithoutReport() {
        backgroundTaskID = nil
        taskCancelled = false
        taskThumbKeys = [:]
        cancellation = nil
        report = nil
        phase = .finished
    }

    /// 161 §5 — the second write point: when the sheet closes. It saves the **last exported** draft
    /// (M3), not whatever the user typed after the report appeared and did not export. A sheet that
    /// never exported anything saves its current draft, which is what makes a preference survive a
    /// close without a run.
    public func saveDraftOnClose() {
        let draft = lastSuccessfulDraft ?? ExportDraftPersistence.Draft(
            preset: effectivePreset, outputDirectory: outputDirectory)
        ExportDraftPersistence.save(preset: draft.preset,
                                    outputDirectory: draft.directoryURL,
                                    to: draftStore)
    }

    public func revealInFinder() {
        let urls = writtenURLs
        guard !urls.isEmpty else { return }
        onReveal?(urls)
    }

    // MARK: presets

    public func refreshPresets() {
        presetStore.refresh()
        presetNames = presetStore.names
    }

    public func loadPreset(named name: String) {
        do {
            preset = try presetStore.load(named: name)
            replayHDRPreference()
            presetError = nil
            return
        } catch {
            // A built-in has no file; fall back to it by name before surfacing the file error.
            if let builtIn = Self.builtInPresets.first(where: { $0.name == name }) {
                preset = builtIn
                replayHDRPreference()
                presetError = nil
                return
            }
            presetError = error.localizedDescription
        }
    }

    /// 216 — a loaded preset is a choice for **its** container: remember its kind there, take its
    /// on/off switch, and replay that switch for every format (it used to be HEIC only). An explicit
    /// `enabled: false` therefore survives the load; so does an explicit PQ on a TIFF preset.
    private func replayHDRPreference() {
        hdrPreferredEnabled = preset.hdr?.enabled ?? preset.format.hdrIsOnByDefault
        hdrPreferredKinds[preset.format] = preset.hdrKind == .none
            ? preset.format.defaultHDRKind : preset.hdrKind
        applyHDR(enabled: hdrPreferredEnabled)
    }

    @discardableResult
    public func savePreset(named name: String) -> Bool {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            presetError = Loc.t("预设名称不能为空")
            return false
        }
        do {
            preset = try presetStore.save(preset, named: name)
            presetNames = presetStore.names
            presetError = nil
            return true
        } catch {
            presetError = error.localizedDescription
            return false
        }
    }

    public func deletePreset(named name: String) {
        do {
            try presetStore.delete(named: name)
            presetNames = presetStore.names
            presetError = nil
        } catch {
            presetError = error.localizedDescription
        }
    }

    private func byteText(_ bytes: Int) -> String {
        if bytes >= 1_048_576 { return String(format: "%.1f MB", Double(bytes) / 1_048_576) }
        if bytes >= 1024 { return String(format: "%.0f KB", Double(bytes) / 1024) }
        return "\(bytes) B"
    }
}

// MARK: - view

/// 302 —— 折叠状态。键 `photons.export.section.<title>`，默认**收起**：
/// 一屏是 6 个常驻决定 + 3 个折叠标题 = 9 个 band（`ExportSheetLayout301Tests` 的
/// `testTheFirstScreenShowsAtMostTenRows` 量的就是这 9 个；322 之前是 7 + 3 = 10）。
///
/// 注入式（`read` / `write` 两个闭包）是为了让 hosted 测试能拿一份内存实现把三段都展开、
/// 读回完整的 20 行栅格，而不去动真实的 `UserDefaults`。
public struct ExportSectionCollapseStore {
    public var read: (String) -> Bool?
    public var write: (String, Bool) -> Void

    public init(read: @escaping (String) -> Bool?, write: @escaping (String, Bool) -> Void) {
        self.read = read
        self.write = write
    }

    public init(store: UserDefaults) {
        self.init(read: { store.object(forKey: ExportSectionCollapseStore.key($0)) as? Bool },
                  write: { title, expanded in
                      store.set(expanded, forKey: ExportSectionCollapseStore.key(title))
                  })
    }

    static func key(_ title: String) -> String { "photons.export.section.\(title)" }

    /// The app's real store, unless a harness installed its own suite (466). In a test process a
    /// fresh in-memory store is used, so constructing a sheet without an explicit store cannot write
    /// `photons.export.section.*` into the developer's domain.
    public static var userDefaults: ExportSectionCollapseStore {
        if let suite = ExportDefaults.overrideSuite {
            return ExportSectionCollapseStore(store: suite)
        }
        if ExportDefaults.isRunningTests {
            return .memory()
        }
        return ExportSectionCollapseStore(store: AppPreferences.store)
    }

    static func memory(_ seed: [String: Bool] = [:]) -> ExportSectionCollapseStore {
        final class Box { var values: [String: Bool] = [:] }
        let box = Box()
        box.values = seed
        return ExportSectionCollapseStore(read: { box.values[$0] },
                                          write: { title, expanded in
                                              box.values[title] = expanded
                                          })
    }
}

/// The sheet's contents. A leaf: every control writes `model.preset` (the exact struct the batch
/// will use) and nothing else, so what the sheet shows is what the files get.
///
/// 302 —— 结构回到「表单」：单列 560，7 个常驻决定 + 3 个折叠段，底部一条摘要/按钮带。
public struct ExportSheetView: View {
    @Bindable public var model: ExportSheetModel

    @State private var selectedPreset = ""
    @State private var showingSavePreset = false
    @State private var newPresetName = ""
    @State private var expandedSections: Set<String>

    private let sectionStore: ExportSectionCollapseStore

    static let colourSection = Loc.t("颜色与元数据")
    static let hdrSection = Loc.t("HDR 与色调映射")
    static let afterSection = Loc.t("输出后")

    public init(model: ExportSheetModel,
                sectionStore: ExportSectionCollapseStore = .userDefaults) {
        self.model = model
        self.sectionStore = sectionStore
        let titles = [Self.colourSection, Self.hdrSection, Self.afterSection]
        // 438 —— 用户口径「折叠段默认是展开的，除非用户自己折叠了」：没存过就当作展开
        // （以前是 `read($0) == true`，没存过即折叠）。
        _expandedSections = State(initialValue: Set(titles.filter { sectionStore.read($0) ?? true }))
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            form
            if !model.rows.isEmpty {
                results
            }
            footer
        }
        // 388 —— 左右不等：左边 20，右边 20 + scrollerGutter(16)。面板加宽 16，内容右沿仍是 540。
        // overlay 式滚动指示条画在内容之上、不占布局宽度，所以这 16 pt 只能是**面板**多出来的宽度，
        // 不能靠缩窄内容腾出来（那样读数与百分数会左移，与 335 的 540 锚点冲突）。
        .padding(.leading, ExportRowGrid.horizontalPadding)
        .padding(.trailing, ExportRowGrid.trailingPadding)
        .padding(.vertical, ExportRowGrid.horizontalPadding)
        // 576 —— sheet 固定宽（`ExportSheetController.present` 也按这个宽度开窗），不再随窗口。
        .frame(width: ExportRowGrid.panelWidth)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(.regularMaterial)
        .alert(Loc.t("存储预设"), isPresented: $showingSavePreset) {
            TextField(Loc.t("预设名称"), text: $newPresetName)
                .font(.system(size: ExportRowGrid.Font.control))
            Button(Loc.t("存储")) {
                if model.savePreset(named: newPresetName) {
                    selectedPreset = newPresetName
                }
            }
            Button(Loc.t("取消"), role: .cancel) {}
        } message: {
            Text(Loc.t("存到 {0}", String(describing: (model.presetStore.directory.path))))
        }
    }

    // MARK: header

    /// 面板标题 13 semibold（唯一的大字号）+ 预设（顶栏，和标题同一条带）+ 一行摘要。
    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                Text(Loc.t("导出"))
                    .font(.system(size: ExportRowGrid.Font.title, weight: .semibold))
                Spacer(minLength: 8)
                presetControls
            }
            if let errorText = model.errorText {
                Text(errorText)
                    .font(.system(size: ExportRowGrid.Font.control))
                    .foregroundStyle(Color.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let presetError = model.presetError {
                Text(presetError)
                    .font(.system(size: ExportRowGrid.Font.hint))
                    .foregroundStyle(Color.red)
            }
            if let draftNotice = model.draftNotice {
                Text(draftNotice)
                    .font(.system(size: ExportRowGrid.Font.hint))
                    .foregroundStyle(.orange)
            }
        }
        .padding(.bottom, 12)
    }

    private var presetControls: some View {
        HStack(spacing: 6) {
            Picker("", selection: presetSelection) {
                Text(Loc.t("上次使用")).tag("")
                ForEach(model.presetPickerNames, id: \.self) { name in
                    Text(name).tag(name)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .exportControlFont("export.preset", kind: .picker)
            .frame(width: ExportRowGrid.presetWidth, alignment: .trailing)
            .disabled(model.phase == .running)
            Button(Loc.t("存储预设")) {
                newPresetName = model.preset.name ?? ""
                showingSavePreset = true
            }
            .controlSize(.small)
            .disabled(model.phase == .running)
            Button(Loc.t("删除")) {
                model.deletePreset(named: selectedPreset)
                selectedPreset = ""
            }
            .controlSize(.small)
            .disabled(model.phase == .running || selectedPreset.isEmpty
                      || model.isBuiltInPreset(selectedPreset))
        }
    }

    // MARK: form

    private var form: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 0) {
                // 6 个常驻行是同一个节奏：pitch 32（24 高 + 8 缝）。
                VStack(alignment: .leading, spacing: ExportRowGrid.rowSpacing) {
                    residentRows
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                colourSectionView
                hdrSectionView
                afterSectionView
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // 388 —— 与下面 ScrollView 的负 padding 成对：ScrollView 向右破出多少，内容就缩进多少。
            .padding(.trailing, ExportRowGrid.scrollerBleed)
        }
        // 161 §6 —— 滚动区吃掉剩余高度；没有结果行时底部不留空白条。
        .frame(maxHeight: .infinity)
        .scrollIndicators(.visible)
        // 388 —— 把 ScrollView 本身伸到面板右缘：overlay 式指示条贴的是 ScrollView 的右缘，
        // 不是面板的。只加内容 padding 是没用的（实测 523…540 压着百分数）。
        .padding(.trailing, -ExportRowGrid.scrollerBleed)
        .background(ExportLayoutProbeHost(kind: .form))
    }

    /// 6 个常驻决定，顺序固定。
    ///
    /// 322 —— 322 之前这里是 7 行：水印不透明度曾经常驻，现在它是水印段里的第三行。
    /// 438 —— 色调映射不再是常驻行：用户口径「不选 HDR 时第二行是色调映射，应该放在下面的
    /// HDR 与色调映射里」。它现在和 HDR 类型 / 增益图 / 半尺寸同段，由 HDR 开关决定段内显示哪一组
    /// （HDR 关 ⇒ 只有色调映射；HDR 开 ⇒ 类型 + 增益图 + 半尺寸）。
    @ViewBuilder
    private var residentRows: some View {
        formatRow
        // 302 —— 质量：容器没有质量档时这一行仍在（滑杆/数值禁用）。**为什么不对 PNG / TIFF 直接
        // 抽掉**：250 的真实点击测试靠行位置稳定（先点 PPI 再换格式），少一行会让探针 frame 过期。
        // 收窄发生在选项层：位深、HDR 类型都按容器给（不出现没有的选项）。
        exportSliderRow(label: Loc.t("质量"), value: model.preset.quality * 100,
                        range: 10 ... 100, format: "%.0f", decimals: 0,
                        unit: "%", enabled: model.phase != .running
                            && model.preset.format.supportsQuality,
                        axID: "export.quality") { typed in
            model.setQuality(typed / 100)
        }
        sizeRow
        ppiRow
        // 322 —— 水印不透明度不再是常驻行：它是水印的三件事之一（文字 → 位置 → 不透明度），
        // 现在整个在水印折叠段里。常驻行因此 7 → 6。
        directoryRow
        namingRow
    }

    /// 109 §2 —— 只列有编码器的格式（缺编码器 = 缺一项，不是灰一项）。HDR 开关是格式行的修饰，
    /// 贴在控件块右沿（`.hdrRow` 的探针也挂在这条 24 pt 的行上，格式切换不会让行高变）。
    private var formatRow: some View {
        ExportRowGridRow(
            rowID: "export.format",
            label: { rowLabel(Loc.t("格式")) },
            control: {
                Picker("", selection: formatBinding) {
                    ForEach(model.availableFormats, id: \.self) { format in
                        Text(format.rawValue.uppercased()).tag(format)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .exportControlFont("export.format", kind: .picker)
                .frame(maxWidth: ExportRowGrid.menuWidth, alignment: .leading)
                .disabled(model.phase == .running || model.availableFormats.isEmpty)
            },
            value: { EmptyView() },
            unit: { EmptyView() },
            accessory: {
                Toggle(isOn: hdrEnabledBinding) {
                    Text("HDR")
                        .font(.system(size: ExportRowGrid.Font.label, weight: .medium))
                        .foregroundStyle(model.availableHDRKinds.isEmpty
                                         ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.secondary))
                }
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .disabled(model.phase == .running || model.availableHDRKinds.isEmpty)
                .help(Loc.t("HDR 输出；曲线与增益图在「HDR 与色调映射」里选"))
            })
            .background(ExportLayoutProbeHost(kind: .hdrRow))
    }

    /// 109 §3 / 168 §1 —— 只有 SDR 才有这一行；HDR 关时它就是首屏的核心决定。
    private var toneMappingRow: some View {
        ExportRowGridRow(
            rowID: "export.hdr.toneMapping",
            label: { rowLabel(Loc.t("色调映射")) },
            control: {
                Picker("", selection: sdrToneMappingBinding) {
                    ForEach(SDRToneMapping.allCases, id: \.self) { mapping in
                        Text(mapping.displayName).tag(mapping)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .exportControlFont("export.hdr.toneMapping", kind: .picker)
                .frame(maxWidth: .infinity)
                .disabled(model.phase == .running)
                .help(Loc.t("全局：Core Image 的 global tone map；无：与旧版相同的硬截断"))
            },
            value: { EmptyView() },
            unit: { EmptyView() },
            accessory: { EmptyView() })
            .background(ExportToneMappingRowProbeHost())
    }

    /// 302 草图里的 `尺寸 [长边 ▾] [4096] px`：模式、数值、单位在**同一行**，
    /// 数值走唯一的 `SliderNumberField`，所以三种尺寸模式的数值框都落在同一根 x 上。
    ///
    /// 427 —— 改成**双行**。用户口径：「尺寸…三个选项 original size / long edge / percentage 已经很宽
    /// 了，后面 40 MP（不扩大）多少 px 等信息固定占了空间挤不下，设计上 Size 做成双行，三个选项
    /// …一行，剩下的全部放在第二行」。
    ///
    /// 为什么必须是布局而不是文案：三段是 `.segmented`，英文
    /// `Original size / Long edge / Percentage` 在 small + 12 pt 下要 **254 pt**（实测），
    /// 322 把它压在 `ExportRowGrid.presetWidth` 的 150 里 ⇒ 每段 ~50 pt，怎么都截。
    /// 双行之后第一行只有分段控件（主列 402 pt 装 254 pt 有余），第二行放数值、单位、像素量与
    /// 「不扩大」。**列线一条都没动**：双行只在主列内部（138…540）重排。
    @ViewBuilder
    private var sizeRow: some View {
        switch model.preset.sizingMode {
        case .longEdge:
            sizeGridRow(axID: "export.size.longEdge",
                        value: Double(model.preset.longEdge ?? 2400), range: 1 ... 20_000,
                        format: "%.0f", unit: "px",
                        trailingToggle: ExportRowToggle(
                            title: Loc.t("不扩大"), isOn: $model.preset.noUpscale,
                            axID: "export.size.noUpscale",
                            help: Loc.t("勾选时输出长边 = min(请求值, 源长边)，永远不会放大；取消才允许放大"))) { typed in
                model.preset.longEdge = max(1, Int(typed.rounded()))
            }
        case .percent:
            sizeGridRow(axID: "export.size.percent",
                        value: Double(model.preset.percent ?? 100), range: 10 ... 100,
                        format: "%.0f", unit: "%") { typed in
                model.preset.percent = min(100, max(10, Int(typed.rounded())))
            }
        case .none:
            sizeGridRow(axID: "export.size.original", value: 0, range: 0 ... 1, format: "%.0f",
                        unit: nil, placeholder: Loc.t("原始像素")) { _ in }
        }
    }

    /// 427 —— 尺寸行（双行）：第一行是三个尺寸模式，第二行是数值 / 单位 / 像素量 / 行修饰。
    ///
    /// 读数的落位与原来一致（`numberReadout` 仍是那唯一一处 `SliderNumberField`），
    /// `.number` / `.unit` / `.accessory` / `.toggle` 四条探针的 rowID 一个都没变 —— 250 的点击
    /// 测试、322 的截断表、388 的读数右沿都还量得到原来的东西。`.readout` 探针（原来是值 + 单位
    /// 那一块）现在包第二行整条：它仍从 138 起、仍到 540 止。
    private func sizeGridRow(axID: String, value: Double, range: ClosedRange<Double>,
                             format: String, unit: String?,
                             placeholder: String? = nil,
                             trailingToggle: ExportRowToggle? = nil,
                             write: @escaping (Double) -> Void) -> some View {
        ExportRowGridRow(
            rowID: axID,
            label: { rowLabel(Loc.t("尺寸")) },
            control: {
                VStack(alignment: .leading, spacing: 4) {
                    sizeModePicker
                    HStack(spacing: ExportRowGrid.readoutGap) {
                        numberReadout(axID: axID, value: value, range: range, format: format,
                                      decimals: 0, enabled: model.phase != .running,
                                      placeholder: placeholder, write: write)
                        if let unit {
                            Text(unit)
                                .font(.system(size: ExportRowGrid.Font.unit))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .background(ExportSliderRowProbeHost(kind: .unit, rowID: axID))
                                .background(ExportRowGridProbeHost(kind: .unit, rowID: axID))
                        }
                        if let megapixels = model.predictedMegapixelText {
                            predictedMegapixels(megapixels)
                        }
                        if let estimate = model.sizeEstimateText {
                            sizeEstimate(estimate)
                        }
                        Spacer(minLength: 0)
                        if let trailingToggle {
                            rowToggle(trailingToggle, enabled: model.phase != .running, isLabel: false)
                        }
                    }
                    // 427 —— 两条线**各占一个行高**：三种尺寸模式的第二行内容不同（数值框 / 一句
                    // placeholder），不钉高的话「原尺寸」会比「长边」矮 10 pt，整表 pitch 就跟着模式变。
                    .frame(maxWidth: .infinity, minHeight: ExportRowGrid.rowHeight,
                           alignment: .leading)
                    .background(ExportRowGridProbeHost(kind: .readout, rowID: axID))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            },
            value: { EmptyView() },
            unit: { EmptyView() },
            accessory: { EmptyView() })
    }

    /// 335 / 427 —— PPI 行：勾选框当标签，输入框在主列左端，单位紧跟其后。
    ///
    /// 427 —— 它不再是 `exportSliderRow(..., readoutPlacement: .inline)` 的调用点：那个行的读数块
    /// 把「值」框在 46 pt 里（`readoutBlock` 的 `frame(width: valueWidth)`），而 PPI 关闭时那里画的
    /// 是一句话而不是一个数值 —— `"不写入"` 33.0 pt 塞得下，`"Do not write"` 63.99 pt 塞不下，
    /// 于是界面上是 `Do not…`（用户报「只看到 Do not」）。这一行自己排：输入框仍是那个 46 宽的
    /// `SliderNumberField`，placeholder 至少占 46、更长的译文拿自己的理想宽，**单位一律排在它
    /// 后面 8 pt**。列线不变（138 起，`.readout` 探针仍在这一行上）。
    private var ppiRow: some View {
        ExportRowGridRow(
            rowID: "export.ppi",
            label: {
                rowToggle(ExportRowToggle(title: "PPI", isOn: ppiEnabledBinding,
                                          axID: "export.ppi.enabled"),
                          enabled: model.phase != .running)
            },
            control: {
                HStack(spacing: ExportRowGrid.readoutGap) {
                    numberReadout(axID: "export.ppi",
                                  value: Double(model.preset.effectivePPI ?? 240),
                                  range: 72 ... 600, format: "%.0f", decimals: 0,
                                  enabled: model.phase != .running,
                                  placeholder: model.preset.ppi == nil ? Loc.t("不写入") : nil) { typed in
                        model.setPPI(Int(typed.rounded()))
                    }
                    Text(Loc.t("像素/英寸"))
                        .font(.system(size: ExportRowGrid.Font.unit))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .background(ExportSliderRowProbeHost(kind: .unit, rowID: "export.ppi"))
                        .background(ExportRowGridProbeHost(kind: .unit, rowID: "export.ppi"))
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ExportRowGridProbeHost(kind: .readout, rowID: "export.ppi"))
            },
            value: { EmptyView() },
            unit: { EmptyView() },
            accessory: { EmptyView() })
    }

    /// 尺寸模式：三个选项独占一行。
    ///
    /// 427 —— 不再压到 `presetWidth`（150）：量出来英文三段要 254 pt，150 里每段只剩 50 pt。
    /// `.fixedSize(horizontal:)` 让它拿**自己的理想宽**（主列 402 pt，装得下；中文更窄），
    /// 于是既没有截断，也没有「拉满 402 的一长条」。
    private var sizeModePicker: some View {
        Picker("", selection: sizingModeBinding) {
            // 161 §2 —— UI 顺序是 原尺寸 / 长边 / 比例；`allCases` 是存储顺序，不能改。
            ForEach(ExportSizingMode.displayOrder, id: \.self) { mode in
                Text(mode.displayName).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .exportControlFont("export.size.mode", kind: .picker)
        .fixedSize(horizontal: true, vertical: false)
        // 427 —— 第一条线也钉在 24：双行的高度因此是个**常数**（24 + 4 + 24 = 52），不随
        // 分段控件自己的理想高变化。行高变了 pitch 就会跟着变，那是全表的事，不能是「量出来多少算多少」。
        .frame(height: ExportRowGrid.rowHeight)
        .disabled(model.phase == .running)
    }

    /// 322 —— 预测像素量：排在模式选择后面，`HStack` 先压它，所以它拿自己的理想宽、不参与压缩
    /// （「11.2 MP」量出来 47.6，压一下就成「11.2 M…」）。
    private func predictedMegapixels(_ megapixels: String) -> some View {
        Text(megapixels)
            .font(.system(size: ExportRowGrid.Font.hint, design: .monospaced))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityIdentifier("export.size.megapixels")
            .background(ExportRowGridProbeHost(kind: .accessory, rowID: "export.size.megapixels"))
    }

    /// 787 — the pre-export estimate as an accessory on the existing size row (never a new
    /// persistent row; absent while `sizeEstimateText == nil`, so the 301 hosted layout is unchanged).
    private func sizeEstimate(_ estimate: String) -> some View {
        Text(estimate)
            .font(.system(size: ExportRowGrid.Font.hint, design: .monospaced))
            .foregroundStyle(.tertiary)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityIdentifier("export.size.estimate")
            .background(ExportRowGridProbeHost(kind: .accessory, rowID: "export.size.estimate"))
    }

    private var directoryRow: some View {
        ExportRowGridRow(
            rowID: "export.location.directory",
            label: { rowLabel(Loc.t("存到")) },
            control: {
                // 335 —— 按钮回到主列**左端**（138 起），文案去掉省略号（「更改…」→「更改」：
                // 它开的是同一个目录面板，省略号在这里只占了 15 pt 的宽度）。路径拿剩下的宽度。
                HStack(spacing: ExportRowGrid.readoutGap) {
                    Button(Loc.t("更改")) { model.onChooseDirectory?() }
                        .controlSize(.small)
                        .background(ExportRowGridProbeHost(kind: .button,
                                                           rowID: "export.location.directory.change"))
                    Text(model.outputDirectory.path)
                        .font(.system(size: ExportRowGrid.Font.hint, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(model.outputDirectory.path)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(ExportRowGridProbeHost(kind: .accessory,
                                                           rowID: "export.location.directory.path"))
                }
            },
            value: { EmptyView() },
            unit: { EmptyView() },
            accessory: { EmptyView() })
    }

    private var namingRow: some View {
        ExportRowGridRow(
            rowID: "export.naming.template",
            label: { rowLabel(Loc.t("命名")) },
            control: {
                // 输入框右侧给问号留位（缩短一截），悬浮展示支持的占位符。
                HStack(spacing: 6) {
                    TextField(Loc.t("{name}_{seq}"), text: $model.preset.nameTemplate)
                        .textFieldStyle(.roundedBorder)
                        .exportControlFont("export.naming.template", kind: .textField,
                                           design: .monospaced)
                        .frame(maxWidth: .infinity)
                        .disabled(model.phase == .running)
                    Image(systemName: "questionmark.circle")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .help(Loc.t("支持的命名占位符：\n{name}：原名\n{date}：拍摄日期（UTC，yyyyMMdd）\n{localdate}：拍摄日期（本地时间，yyyyMMdd）\n{time}：拍摄时间（本地时间，HHmmss）\n{seq}：序号（从 1 起，4 位）\n{rating}：星级（0–5）\n{camera}：相机型号"))
                        .accessibilityIdentifier("export.naming.help")
                }
            },
            value: { EmptyView() },
            unit: { EmptyView() },
            accessory: { EmptyView() })
    }

    // MARK: 颜色与元数据

    private var colourSectionView: some View {
        ExportCollapsibleSection(Self.colourSection, summary: Loc.t("色彩空间 / 位深 / 元数据 / XMP / 位置"),
                                 isExpanded: isExpanded(Self.colourSection),
                                 toggle: { toggleSection(Self.colourSection) }) {
            ExportRowGridRow(
                rowID: "export.colorSpace",
                label: { rowLabel(Loc.t("色彩空间")) },
                control: {
                    Picker("", selection: $model.preset.colorSpace) {
                        Text("sRGB").tag(OutputPrimaries.sRGB)
                        Text("P3").tag(OutputPrimaries.displayP3)
                        Text("Rec2020").tag(OutputPrimaries.rec2020)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .exportControlFont("export.colorSpace", kind: .picker)
                    .frame(maxWidth: .infinity)
                    .disabled(model.phase == .running)
                },
                value: { EmptyView() },
                unit: { EmptyView() },
                accessory: { EmptyView() })
            ExportRowGridRow(
                rowID: "export.bitDepth",
                label: { rowLabel(Loc.t("位深")) },
                control: {
                    Picker("", selection: bitDepthBinding) {
                        ForEach(model.bitDepths, id: \.self) { depth in
                            Text(Loc.t("{0} 位", String(describing: (depth)))).tag(depth)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .exportControlFont("export.bitDepth", kind: .picker)
                    .frame(maxWidth: .infinity)
                    .disabled(model.phase == .running)
                },
                value: { EmptyView() },
                unit: { EmptyView() },
                accessory: { EmptyView() })
            if model.showsTIFFCompression {
                ExportRowGridRow(
                    rowID: "export.tiffCompression",
                    label: { rowLabel(Loc.t("压缩")) },
                    control: {
                        Picker("", selection: tiffCompressionBinding) {
                            ForEach(model.tiffCompressionChoices, id: \.self) { compression in
                                Text(compression.displayName).tag(compression)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .exportControlFont("export.tiffCompression", kind: .picker)
                        .frame(maxWidth: .infinity)
                        .disabled(model.phase == .running)
                    },
                    value: { EmptyView() },
                    unit: { EmptyView() },
                    accessory: { EmptyView() })
            }
            ExportRowGridRow(
                rowID: "export.metadata.level",
                label: { rowLabel(Loc.t("元数据")) },
                control: {
                    Picker("", selection: metadataLevelBinding) {
                        ForEach(ExportMetadataLevel.allCases, id: \.self) { level in
                            Text(level.displayName).tag(level)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .exportControlFont("export.metadata.level", kind: .picker)
                    .frame(maxWidth: ExportRowGrid.menuWidth, alignment: .leading)
                    .disabled(model.phase == .running)
                },
                value: { EmptyView() },
                unit: { EmptyView() },
                accessory: { EmptyView() })
            ExportRowGridRow(
                rowID: "export.metadata.xmp",
                label: {
                    // 335 —— 勾选标签也走墨迹对齐（`checkboxLabel` 内部把文字推到墨迹右沿 130）。
                    checkboxLabel(Loc.t("写入 XMP"), isOn: writeXMPBinding,
                                  enabled: model.phase != .running
                                      && model.preset.metadataLevel == .all,
                                  axID: "export.metadata.xmp")
                },
                control: {
                    // 322 —— 说明允许两行：放不下就换行，不许省成「…」。
                    Text(model.preset.metadataLevel == .all
                         ? Loc.t("完整 develop 设置")
                         : Loc.t("由上面的档位决定，不能再单独开关"))
                        .font(.system(size: ExportRowGrid.Font.hint))
                        .foregroundStyle(.tertiary)
                        // 322 —— 宽度先钉在控件列上，`Text` 才知道该换行（不钉它按 ideal 排成
                        // 一行，然后被 frame 硬切，连「…」都没有）。
                        .frame(maxWidth: ExportRowGrid.controlWidth, alignment: .leading)
                        .lineLimit(2)
                },
                value: { EmptyView() },
                unit: { EmptyView() },
                accessory: { EmptyView() })
            ExportRowGridRow(
                rowID: "export.metadata.location",
                label: {
                    checkboxLabel(Loc.t("移除位置"), isOn: $model.preset.removeLocation,
                                  enabled: model.phase != .running
                                      && model.preset.metadataPolicy != .none,
                                  axID: "export.metadata.location")
                },
                control: {
                    Text(Loc.t("GPS 不写入导出（EXIF 与 XMP 两处）"))
                        .font(.system(size: ExportRowGrid.Font.hint))
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: ExportRowGrid.controlWidth, alignment: .leading)
                        .lineLimit(2)
                },
                value: { EmptyView() },
                unit: { EmptyView() },
                accessory: { EmptyView() })
        }
    }

    // MARK: HDR 与色调映射

    /// 438 —— 段标题右侧的摘要跟着段内实际显示的那一组走：HDR 关时这一段只剩色调映射，
    /// 还写「类型 / 增益图 / 半尺寸」就是在说段里没有的东西。
    private var hdrSectionSummary: String {
        model.hdrEnabled ? Loc.t("类型 / 增益图 / 半尺寸") : Loc.t("色调映射")
    }

    /// 109 / 168 / 438 —— 「HDR 与色调映射」段。
    ///
    /// 段内**只有一组**：HDR 关时是 SDR 的决定（色调映射），HDR 开时是 HDR 的决定（类型 / 增益图 /
    /// 半尺寸）。用户口径（2026-11-19）：「不选择 HDR 时，第二行是 tone mapping，按道理应该放在下面的
    /// HDR&TONE MAPPING 中，而且不选择 HDR 就不应该有 HDR type 可选」⇒ 色调映射从常驻行搬进来，
    /// **HDR 类型在 HDR 关时整行不出现**（不是灰着占位）。
    private var hdrSectionView: some View {
        ExportCollapsibleSection(Self.hdrSection, summary: hdrSectionSummary,
                                 isExpanded: isExpanded(Self.hdrSection),
                                 toggle: { toggleSection(Self.hdrSection) }) {
            if model.showsToneMappingRow {
                toneMappingRow
            }
            if model.availableHDRKinds.isEmpty {
                ExportRowGridRow(
                    rowID: "export.hdr.unavailable",
                    label: { EmptyView() },
                    control: {
                        Text(Loc.t("此格式不支持 HDR"))
                            .font(.system(size: ExportRowGrid.Font.hint))
                            .foregroundStyle(.tertiary)
                    },
                    value: { EmptyView() },
                    unit: { EmptyView() },
                    accessory: { EmptyView() })
            } else if model.hdrEnabled {
                ExportRowGridRow(
                    rowID: "export.hdr.kind",
                    label: { rowLabel(Loc.t("HDR 类型")) },
                    control: {
                        Picker("", selection: hdrKindBinding) {
                            ForEach(model.availableHDRKinds, id: \.self) { kind in
                                Text(kind.displayName).tag(kind)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .exportControlFont("export.hdr", kind: .picker)
                        .frame(maxWidth: .infinity)
                        .disabled(model.phase == .running)
                    },
                    value: { EmptyView() },
                    unit: { EmptyView() },
                    accessory: { EmptyView() })
                if model.showsGainMapRows {
                    ExportRowGridRow(
                        rowID: "export.hdr.gainMap",
                        label: { rowLabel(Loc.t("增益图")) },
                        control: {
                            // 438 —— 一段 = 控制列 1/5 ⇒ 两个分段控件各 2/5（161 pt），中间空隙 1/5（80 pt），
                            // 322 + 80 = 402 正好铺满控制列，`ISO/Apple` 自然贴右缘。
                            // 用户口径「RGB 就是 1/5，所以 RGB/B&W 是 2/5，用控制列 402 算」。
                            HStack(spacing: 0) {
                                Picker("", selection: gainMapColorBinding) {
                                    ForEach(GainMapColorModel.allCases, id: \.self) { colorModel in
                                        Text(colorModel.displayName).tag(colorModel)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .exportControlFont("export.hdr.gainMap", kind: .picker)
                                .frame(width: ExportRowGrid.gainMapControlWidth)
                                .disabled(model.phase == .running)
                                Spacer(minLength: ExportRowGrid.gainMapControlGap)
                                Picker("", selection: gainMapVersionBinding) {
                                    ForEach(GainMapVersion.allCases, id: \.self) { version in
                                        Text(version.displayName).tag(version)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .labelsHidden()
                                .exportControlFont("export.hdr.gainMap.version", kind: .picker)
                                .frame(width: ExportRowGrid.gainMapControlWidth)
                                .disabled(model.phase == .running)
                            }
                        },
                        value: { EmptyView() },
                        unit: { EmptyView() },
                        accessory: { EmptyView() })
                    ExportRowGridRow(
                        rowID: "export.hdr.halfSize",
                        label: {
                            checkboxLabel(Loc.t("半尺寸"), isOn: hdrHalfSizeBinding,
                                          enabled: model.phase != .running,
                                          axID: "export.hdr.halfSize",
                                          help: Loc.t("增益图按 1/2 边长写入（-H），SDR 基底不缩放"))
                        },
                        control: {
                            // 438 —— 只有真要裁边时才写这一行；不需要裁（`halfSizeCropHint == nil`）时
                            // **不写任何说明文字**（用户口径）。文案本身也缩短到「将会裁剪至 W×H（…）」。
                            if let hint = model.halfSizeCropHint {
                                Text(hint)
                                    .font(.system(size: ExportRowGrid.Font.hint))
                                    .foregroundStyle(.tertiary)
                                    .frame(maxWidth: ExportRowGrid.controlWidth, alignment: .leading)
                                    .lineLimit(2)
                                    .help(hint)
                            }
                        },
                        value: { EmptyView() },
                        unit: { EmptyView() },
                        accessory: { EmptyView() })
                }
            }
        }
    }

    // MARK: 输出后

    private var afterSectionView: some View {
        ExportCollapsibleSection(Self.afterSection, summary: Loc.t("重名文件 / 水印文字 / 位置"),
                                 isExpanded: isExpanded(Self.afterSection),
                                 toggle: { toggleSection(Self.afterSection) }) {
            ExportRowGridRow(
                rowID: "export.location.subfolder",
                label: { rowLabel(Loc.t("子文件夹")) },
                control: {
                    TextField("{date}/{camera}", text: $model.preset.subfolder)
                        .textFieldStyle(.roundedBorder)
                        .exportControlFont("export.location.subfolder", kind: .textField,
                                           design: .monospaced)
                        .frame(maxWidth: .infinity)
                        .disabled(model.phase == .running)
                },
                value: { EmptyView() },
                unit: { EmptyView() },
                accessory: { EmptyView() })
            ExportRowGridRow(
                rowID: "export.location.conflict",
                label: { rowLabel(Loc.t("重名文件")) },
                control: {
                    Picker("", selection: $model.preset.conflict) {
                        ForEach(ExportConflict.allCases, id: \.self) { policy in
                            Text(policy.displayName).tag(policy)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .exportControlFont("export.location.conflict", kind: .picker)
                    .frame(maxWidth: ExportRowGrid.menuWidth, alignment: .leading)
                    .disabled(model.phase == .running)
                },
                value: { EmptyView() },
                unit: { EmptyView() },
                accessory: { EmptyView() })
            ExportRowGridRow(
                rowID: "export.watermark.text",
                label: { rowLabel(Loc.t("水印文字")) },
                control: {
                    TextField(Loc.t("关"), text: $model.preset.watermarkText)
                        .textFieldStyle(.roundedBorder)
                        .exportControlFont("export.watermark.text", kind: .textField)
                        .frame(maxWidth: .infinity)
                        .accessibilityIdentifier("export.watermark.text")
                        .disabled(model.phase == .running)
                },
                value: { EmptyView() },
                unit: { EmptyView() },
                accessory: { EmptyView() })
            ExportRowGridRow(
                rowID: "export.watermark.position",
                label: { rowLabel(Loc.t("水印位置")) },
                control: {
                    Picker("", selection: $model.preset.watermarkPosition) {
                        ForEach(WatermarkPosition.allCases, id: \.self) { position in
                            Text(position.displayName).tag(position)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .exportControlFont("export.watermark.position", kind: .picker)
                    .frame(maxWidth: ExportRowGrid.menuWidth, alignment: .leading)
                    .accessibilityIdentifier("export.watermark.position")
                    .disabled(model.phase == .running)
                },
                value: { EmptyView() },
                unit: { EmptyView() },
                accessory: { EmptyView() })
            // 322 —— 水印的三件事在一段里，顺序：文字 → 位置 → 不透明度。
            exportSliderRow(label: Loc.t("水印不透明度"), value: model.preset.watermarkOpacity,
                            range: 0 ... 100, format: "%.0f", decimals: 0,
                            unit: "%", enabled: model.phase != .running,
                            axID: "export.watermark.opacity") { typed in
                // 288 —— 滑杆连续，5 % 的量化在写入路径上。
                let quantized = (typed / 5).rounded() * 5
                model.preset.watermarkOpacity = min(100, max(0, quantized))
            }
            // 645 —— 644 的重采样算法：只进折叠段，首屏常驻行不动。
            ExportRowGridRow(
                rowID: "export.resampling",
                label: { rowLabel(Loc.t("重采样")) },
                control: {
                    Picker("", selection: $model.preset.resampling) {
                        ForEach(ExportResampling.allCases, id: \.self) { method in
                            Text(method.displayName).tag(method)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .exportControlFont("export.resampling", kind: .picker)
                    .frame(maxWidth: ExportRowGrid.menuWidth, alignment: .leading)
                    .accessibilityIdentifier("export.resampling")
                    .disabled(model.phase == .running)
                },
                value: { EmptyView() },
                unit: { EmptyView() },
                accessory: { EmptyView() })
            // 645 —— 641 的输出锐化：数额 / 半径 / 遮罩。amount=0 时半径与遮罩禁用。
            exportSliderRow(label: Loc.t("输出锐化"), value: model.preset.outputSharpening.amount,
                            range: 0 ... 150, format: "%.0f", decimals: 0,
                            unit: "%", enabled: model.phase != .running,
                            axID: "export.sharpening.amount") { typed in
                model.preset.outputSharpening.amount = min(150, max(0, typed.rounded()))
            }
            exportSliderRow(label: Loc.t("锐化半径"), value: model.preset.outputSharpening.radius,
                            range: 0.5 ... 3.0, format: "%.1f", decimals: 1,
                            unit: "px",
                            enabled: model.phase != .running
                                && model.preset.outputSharpening.amount > 0,
                            axID: "export.sharpening.radius") { typed in
                let quantized = (typed * 10).rounded() / 10
                model.preset.outputSharpening.radius = min(3.0, max(0.5, quantized))
            }
            exportSliderRow(label: Loc.t("锐化遮罩"), value: model.preset.outputSharpening.masking,
                            range: 0 ... 100, format: "%.0f", decimals: 0,
                            unit: "%",
                            enabled: model.phase != .running
                                && model.preset.outputSharpening.amount > 0,
                            axID: "export.sharpening.masking") { typed in
                model.preset.outputSharpening.masking = min(100, max(0, typed.rounded()))
            }
        }
    }

    // MARK: 折叠

    private func isExpanded(_ title: String) -> Bool { expandedSections.contains(title) }

    private func toggleSection(_ title: String) {
        if expandedSections.contains(title) {
            expandedSections.remove(title)
        } else {
            expandedSections.insert(title)
        }
        sectionStore.write(title, expandedSections.contains(title))
    }

    // MARK: results

    /// 106 §B / 161 §6 —— 有行才建；高度随行数长，超过 176 pt 自己滚，上面的 form 让出等高。
    private var results: some View {
        ScrollView {
            VStack(spacing: 2) {
                ForEach(model.rows) { row in
                    HStack(spacing: 6) {
                        Image(systemName: row.state.symbol)
                            .font(.system(size: 10))
                            .foregroundStyle(color(for: row.state))
                            .frame(width: 12)
                        Text(row.name)
                            .font(.system(size: ExportRowGrid.Font.control,
                                          weight: row.isFailure ? .semibold : .regular))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(row.detail)
                            .font(.system(size: ExportRowGrid.Font.hint, design: .monospaced))
                            .foregroundStyle(row.isFailure
                                             ? AnyShapeStyle(Color.red)
                                             : AnyShapeStyle(.secondary))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(row.warnings.isEmpty ? row.detail
                                                       : row.warnings.joined(separator: "\n"))
                    }
                    .padding(.vertical, 2)
                    .padding(.horizontal, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(row.isFailure ? Color.red.opacity(0.08) : Color.clear)
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // 388 —— 与 form 同一招：结果列表的 overlay 指示条也不许压住 `detail` 文字。
            .padding(.trailing, ExportRowGrid.scrollerBleed)
        }
        .frame(maxWidth: .infinity)
        .frame(height: max(28, min(176, 10 + CGFloat(model.rows.count) * 18)))
        .layoutPriority(0)
        .padding(.trailing, -ExportRowGrid.scrollerBleed)
        .background(ExportLayoutProbeHost(kind: .results, rowCount: model.rows.count))
    }

    // MARK: footer

    /// 302 §2A —— 摘要行 22 / 按钮 28，**同一条水平带**（中心差 ≤ 1 pt），左右都是 20 pt padding。
    private var footer: some View {
        HStack(spacing: 10) {
            Text(model.footerStatus)
                .font(.system(size: ExportRowGrid.Font.footer))
                .foregroundStyle(model.errorText == nil
                                 ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.red))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(model.footerStatus)
                .frame(height: ExportRowGrid.footerHeight)
                .background(ExportRowGridProbeHost(kind: .summary, rowID: "export.footer.summary"))
                .background(ExportLayoutProbeHost(kind: .status))
                .frame(height: ExportRowGrid.buttonHeight)
            Spacer(minLength: 8)
            HStack(alignment: .center, spacing: 8) {
                ForEach(model.footerItems) { item in
                    footerButton(item)
                }
            }
            .frame(height: ExportRowGrid.buttonHeight)
            .background(ExportRowGridProbeHost(kind: .buttons, rowID: "export.footer.buttons"))
        }
        // 323b — 页脚按钮（`controlSize(.large)` 的系统高度略高于 `buttonHeight`）曾贴到上面那条
        // 分隔线上：内容与分隔线只差 10 pt，圆角与阴影压住了 1 px 的线。按钮尺寸不动，改成
        // 内容上下各留出余量（`minHeight` 而非固定高度，避免被裁），页脚因此长高 12 pt。
        .frame(minHeight: ExportRowGrid.buttonHeight)
        .padding(.vertical, 6)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(.separator)
                .frame(height: 1)
        }
        .background(ExportLayoutProbeHost(kind: .footer))
        .padding(.top, 12)
    }

    @ViewBuilder
    private func footerButton(_ item: ExportSheetModel.FooterItem) -> some View {
        if item.kind == .export {
            Button(item.title) { perform(item.kind) }
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(!item.isEnabled)
        } else {
            Button(item.title) { perform(item.kind) }
                .controlSize(.large)
                .disabled(!item.isEnabled)
        }
    }

    // MARK: building blocks

    private func perform(_ kind: ExportSheetModel.FooterItem.Kind) {
        switch kind {
        case .reveal: model.revealInFinder()
        case .close: model.onClose?()
        case .cancel: model.cancel()
        // The controller owns item assembly (it is the one with the session); this is the UI door.
        case .export: model.onExportRequest?()
        }
    }

    /// 335 —— 标签对齐的是**墨迹**右沿（130），不是文本框右沿。
    ///
    /// 「PPI」里 `I` 的墨迹右边不贴 advance box 右边，把文本框对到 130 之后 `I` 右边还差一条缝，
    /// 用户看到的就是「PPI 没右对齐」。`labelInkShift` 量出这条 bearing（汉字几乎为 0），
    /// 再把文本框往右挪同样多 —— 负的 trailing padding 让超出列右沿的那几 pt 落到 8 pt 的列间距里。
    private func rowLabel(_ text: String) -> some View {
        labelText(text, inkProbeID: text)
            .padding(.trailing, -ExportRowGrid.labelInkShift(for: text))
    }

    /// 标签文字（标签列与勾选框共用）。`inkProbeID` 非空时挂一条 `.labelInk` 探针 ——
    /// 它记的是**文本框**的 frame，墨迹右沿 = frame 右沿 − `labelInkInset(text)`。
    /// 行修饰（「不扩大」）不挂探针：它不在标签列上。
    private func labelText(_ text: String, inkProbeID: String?) -> some View {
        Group {
            if let inkProbeID {
                baseLabelText(text)
                    .background(ExportRowGridProbeHost(kind: .labelInk, rowID: inkProbeID,
                                                       text: text))
            } else {
                baseLabelText(text)
            }
        }
    }

    private func baseLabelText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: ExportRowGrid.Font.label, weight: .medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    /// 335 —— 标签列里的勾选框（「写入 XMP」「移除位置」「半尺寸」）：文字墨迹右沿 130。
    ///
    /// 勾选框没有点击框包装，`Toggle` 自己的右沿就是文字的 advance box 右沿，所以只需要 bearing
    /// 那一项修正 —— 和纯文字标签同一条规则。
    private func checkboxLabel(_ title: String, isOn: Binding<Bool>, enabled: Bool,
                              axID: String, help: String? = nil) -> some View {
        Toggle(isOn: isOn) {
            labelText(title, inkProbeID: axID)
        }
        .toggleStyle(.checkbox)
        .controlSize(.small)
        .disabled(!enabled)
        .help(help ?? title)
        .padding(.trailing, -ExportRowGrid.labelInkShift(for: title, checkbox: true))
    }

    /// 勾选框：探测框就是**盒子那一端**（点击测试在 `minX + 7`），所以它从标签列右沿往左贴 ——
    /// 勾选框是行修饰，位置固定，不跟标签文字的长短跑。
    ///
    /// 322 —— 框宽按**自己的文字**量（`ExportRowGrid.toggleBoxWidth`）。302 把它写死成 34，
    /// 「不扩大」「写入 XMP」「移除位置」「半尺寸」「PPI」全部比 34 宽，于是界面上是「不扩…」。
    ///
    /// 335 —— 墨迹修正：勾选框的点击框右边有 `toggleTrailingSlack`（4）的余量，文字墨迹还要再让
    /// 开自己的 bearing。两段合起来 `labelInkShift(checkbox: true)` 往右推，墨迹才落在 130 上。
    /// 点击框因此伸到 134 左右 —— 仍在 8 pt 的列间距里，碰不到 138 的控件。
    ///
    /// `isLabel == false` 是行修饰（「不扩大」贴在控件块右沿），它不属于标签列，不做墨迹修正。
    private func rowToggle(_ toggle: ExportRowToggle, enabled: Bool,
                           isLabel: Bool = true) -> some View {
        Color.clear
            .frame(width: ExportRowGrid.toggleBoxWidth(for: toggle.title),
                   height: ExportRowGrid.rowHeight)
            .overlay(alignment: .leading) {
                // 335 —— 勾选框在它的点击框里**右对齐**：这样文字的右沿就是点击框的右沿（可控、
                // 可量），墨迹修正只剩 bearing 一项。322 的 4 pt 余量仍在框里（点击手感不变），
                // 只是把文字推到框的右边。
                Toggle(isOn: toggle.isOn) {
                    labelText(toggle.title, inkProbeID: isLabel ? toggle.axID : nil)
                }
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .disabled(!enabled)
                .accessibilityIdentifier(toggle.axID)
                .help(toggle.help ?? toggle.title)
                .frame(width: ExportRowGrid.toggleBoxWidth(for: toggle.title),
                       alignment: .trailing)
            }
            .background(ExportSliderRowProbeHost(kind: .toggle, rowID: toggle.axID))
            .padding(.trailing, isLabel
                     ? -ExportRowGrid.labelInkShift(for: toggle.title, checkbox: true) : 0)
    }

    private func color(for state: ExportRow.State) -> Color {
        switch state {
        case .done: return .green
        case .failed: return .red
        case .rendering: return .accentColor
        case .pending, .skipped, .cancelled: return .secondary
        }
    }

    // MARK: numeric rows

    /// 243 — 属于数值行的勾选框：`label` 形是行标签（PPI），`trailing` 形是行修饰（不扩大）。
    private struct ExportRowToggle {
        var title: String
        var isOn: Binding<Bool>
        var axID: String
        var help: String? = nil
    }

    /// 288 / 302 —— 数值行唯一的读数：46 宽的 `SliderNumberField`，右对齐在读数块里。
    /// 整个文件只有 `numberReadout` 这一处构造它（243 的结构守卫读的就是这个）。
    @ViewBuilder
    private func numberReadout(axID: String, value: Double, range: ClosedRange<Double>,
                               format: String, decimals: Int,
                               enabled: Bool, placeholder: String?,
                               write: @escaping (Double) -> Void) -> some View {
        if let placeholder {
            Text(placeholder)
                .font(.system(size: ExportRowGrid.Font.hint))
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                // 427 —— placeholder 是**一句话**（「不写入」= 33.0，"Do not write" = 63.99），
                // 不是 46 pt 的数值框。它至少占住 `valueWidth`（32 位的中文译文仍与数值框同宽），
                // 更长的译文拿自己的理想宽 —— 单位因此排在它**后面**，而不是压在它身上。
                .frame(minWidth: ExportRowGrid.valueWidth, alignment: .trailing)
                .background(ExportRowGridProbeHost(kind: .value, rowID: axID))
                .background(ExportSliderRowProbeHost(kind: .number, rowID: axID))
        } else {
            SliderNumberField(value: value, range: range, format: format,
                              decimals: decimals,
                              fontSize: ExportRowGrid.Font.value,
                              width: ExportRowGrid.valueWidth,
                              accessibilityID: axID, onCommit: write)
                .disabled(!enabled)
                .background(ExportSliderRowProbeHost(kind: .number, rowID: axID))
        }
    }

    /// 288 —— 每个数值行都走面板的同一套栅格。滑杆连续（不传 `step:`，SwiftUI 就不画刻度）；
    /// 质量 / 水印不透明度 / 长边百分比在写入路径上量化。
    ///
    /// 335 —— 滑杆不再贴「控件块右沿 424」：它从主列起点 138 起、吃掉读数留下的宽度，右沿落在
    /// 百分数左边 8 pt 处。读数（值 46 + 单位）贴主列右沿 540；PPI 行是唯一例外（`.inline`）：
    /// 输入框在 138、单位「像素/英寸」紧随其后，两者都在主列左端。
    private func exportSliderRow(
        label: String, value: Double, range: ClosedRange<Double>,
        format: String, decimals: Int, unit: String? = nil,
        enabled: Bool, axID: String,
        showsSlider: Bool = true,
        labelToggle: ExportRowToggle? = nil,
        trailingToggle: ExportRowToggle? = nil,
        placeholder: String? = nil,
        readoutPlacement: ExportReadoutPlacement = .trailing,
        write: @escaping (Double) -> Void
    ) -> some View {
        ExportRowGridRow(
            rowID: axID,
            readout: readoutPlacement,
            label: {
                if let labelToggle {
                    rowToggle(labelToggle, enabled: enabled)
                } else {
                    rowLabel(label)
                }
            },
            control: {
                if showsSlider {
                    Slider(value: Binding(get: { value }, set: write), in: range)
                        .controlSize(.small)
                        .frame(minWidth: ExportRowGrid.sliderWidth, maxWidth: .infinity)
                        .background(ExportSliderRowProbeHost(kind: .slider, rowID: axID))
                        .disabled(!enabled)
                } else {
                    // 335 —— 没有滑杆也没有下拉（PPI）：控件位是零宽，读数从主列起点 138 起排。
                    EmptyView()
                }
            },
            value: {
                numberReadout(axID: axID, value: value, range: range, format: format,
                              decimals: decimals, enabled: enabled,
                              placeholder: placeholder, write: write)
            },
            unit: {
                if let unit {
                    Text(unit)
                        .font(.system(size: ExportRowGrid.Font.unit))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .background(ExportSliderRowProbeHost(kind: .unit, rowID: axID))
                } else {
                    EmptyView()
                }
            },
            accessory: {
                if let trailingToggle {
                    rowToggle(trailingToggle, enabled: enabled, isLabel: false)
                } else {
                    EmptyView()
                }
            })
    }

    // MARK: bindings

    private var presetSelection: Binding<String> {
        Binding(get: { selectedPreset },
                set: { name in
                    selectedPreset = name
                    if !name.isEmpty { model.loadPreset(named: name) }
                })
    }

    private var bitDepthBinding: Binding<Int> {
        Binding(get: { model.preset.bitDepth },
                set: { model.selectBitDepth($0) })
    }

    private var tiffCompressionBinding: Binding<TIFFCompression> {
        Binding(get: { model.preset.tiffCompression },
                set: { model.selectTIFFCompression($0) })
    }

    private var ppiEnabledBinding: Binding<Bool> {
        Binding(get: { model.preset.ppi != nil },
                set: { on in model.setPPI(on ? (model.preset.ppi ?? 240) : nil) })
    }

    private var hdrEnabledBinding: Binding<Bool> {
        Binding(get: { model.hdrEnabled }, set: { model.setHDR($0) })
    }

    private var gainMapColorBinding: Binding<GainMapColorModel> {
        Binding(get: { model.gainMapColorModel }, set: { model.setGainMapColorModel($0) })
    }

    private var gainMapVersionBinding: Binding<GainMapVersion> {
        Binding(get: { model.gainMapVersion }, set: { model.setGainMapVersion($0) })
    }

    private var hdrKindBinding: Binding<HDRKind> {
        Binding(get: { model.hdrKind }, set: { model.setHDRKind($0) })
    }

    private var hdrHalfSizeBinding: Binding<Bool> {
        Binding(get: { model.hdrHalfSize }, set: { model.hdrHalfSize = $0 })
    }

    private var sdrToneMappingBinding: Binding<SDRToneMapping> {
        Binding(get: { model.sdrToneMapping }, set: { model.setSDRToneMapping($0) })
    }

    private var formatBinding: Binding<ExportFormat> {
        Binding(get: { model.preset.format },
                set: { model.selectFormat($0) })
    }

    private var sizingModeBinding: Binding<ExportSizingMode> {
        // 161 §3 —— 唯一入口，不是视图里手写 `preset.sizingMode = mode`：setter 还会清掉那条
        // 让「原尺寸」渲染在 2048 的旧 longEdge。
        Binding(get: { model.preset.sizingMode }, set: { model.selectSizingMode($0) })
    }

    private var metadataLevelBinding: Binding<ExportMetadataLevel> {
        Binding(get: { model.preset.metadataLevel },
                set: { level in
                    model.preset.metadataLevel = level
                    if level != .all { model.preset.writeXMP = false }
                })
    }

    private var writeXMPBinding: Binding<Bool> {
        Binding(get: { model.preset.metadataLevel == .all && model.preset.writeXMP },
                set: { model.preset.writeXMP = $0 })
    }
}

// MARK: - presentation

/// SwiftUI in an `NSHostingController`, shown as a window sheet.
///
/// The window (not the view) is the sheet: `beginSheet` gives it the titlebar-less, dimmed-parent
/// presentation macOS expects, and closing it is one `endSheet`. The controller is also what the
/// menu action and `--ui-smoke` talk to, so "present the sheet" and "run an export" are the same
/// code the 导出… item takes.
@MainActor
public final class ExportSheetController: NSObject {

    public let model: ExportSheetModel
    public let session: CatalogSession
    private let hosting: NSHostingController<ExportSheetView>
    public private(set) var sheetWindow: NSWindow?

    /// The batch this sheet will write, captured when the sheet opens.
    ///
    /// Captured — not re-read at click time — because "将导出 3 张" is a promise: if the selection
    /// moves under a sheet that already says 3, exporting something else would be a lie (and the
    /// grid does move it: presenting a sheet takes key focus, and a collection view that re-syncs
    /// its own selection writes the model). `refreshItems()` exists for a caller that wants to
    /// re-capture deliberately.
    public private(set) var items: [ExportItem] = []
    private var natives: [String: ImageSize] = [:]
    /// 454 P3 — item id → the square-thumbnail key the 后台 row shows while that item is rendering.
    private var thumbKeys: [String: String] = [:]
    /// 454 P3 — how many times this controller closed its sheet. The app never reads it; the
    /// background-export test asserts that pressing 导出 dismisses exactly once.
    public private(set) var dismissCount = 0

    public init(session: CatalogSession, outputDirectory: URL? = nil,
                draftStore: ExportDraftPersistence.Store = ExportDefaults.draftStore,
                sectionStore: ExportSectionCollapseStore = .userDefaults) {
        self.session = session
        // `nil` lets the model use 161 §5's remembered directory (or the factory default). An
        // explicit directory still wins — that is the caller asking for this run's destination.
        let model = ExportSheetModel(outputDirectory: outputDirectory,
                                     draftStore: draftStore,
                                     backgroundTasks: session.backgroundTasks)
        self.model = model
        self.hosting = NSHostingController(rootView: ExportSheetView(model: model,
                                                                     sectionStore: sectionStore))
        super.init()

        // 787 — the estimate samples the photo on screen: the loupe installs `healFrameProvider`
        // (`frameState.image?.oriented()`), so the sheet reads the same upright linear frame.
        model.sizeEstimateFrameProvider = { [weak session] in session?.healFrameProvider?() }
        model.onClose = { [weak self] in self?.dismiss() }
        model.onReveal = { urls in
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
        model.onChooseDirectory = { [weak self] in self?.chooseDirectory() }
        model.onExportRequest = { [weak self] in self?.runExport() }
    }

    public var isPresented: Bool { sheetWindow?.sheetParent != nil }

    // MARK: present / dismiss

    public func present(in parent: NSWindow) {
        refreshItems()
        model.selectionCount = items.count
        model.refreshSizeEstimate()
        if let existing = sheetWindow, existing.sheetParent != nil {
            return
        }
        // 302 —— 面板固定 560 宽（内容自适应上限 640），不再用 620×900 的列表画布。
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0,
                                                  width: ExportRowGrid.panelWidth,
                                                  height: ExportRowGrid.contentMaxHeight),
                              styleMask: [.titled],
                              backing: .buffered,
                              defer: false)
        window.title = Loc.t("导出 {0} 张照片", String(describing: (model.selectionCount)))
        // 321 —— 面板尺寸是**应用**的决定，不是 SwiftUI 的 ideal 尺寸。
        //
        // 这里以前只给了 contentRect，紧跟着的 `window.contentViewController = hosting` 让 AppKit
        // 把窗口收到 hosting 的 `preferredContentSize` 上。赋值那一刻 SwiftUI 还没布局，滚动区
        // （`form`）的 ideal 高度是 0，于是窗口只剩标题 + 页脚那么高（560×110），`form` 分到 0 pt，
        // 7 个常驻行全被裁在可视区外 —— 用户看到的就是「只有模板下拉，没有具体选项」。
        // 所以两步：hosting 不再驱动窗口尺寸，然后按 560×640 把窗口撑回来，滚动区才有高度可分。
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: ExportRowGrid.panelWidth,
                                     height: ExportRowGrid.contentMaxHeight))
        window.isReleasedWhenClosed = false
        parent.beginSheet(window)
        sheetWindow = window
    }

    public func dismiss() {
        dismissCount += 1
        // 161 §5 — the close-time write. It saves the last *exported* draft when there is one (M3),
        // so unexported edits cannot overwrite what the next sheet should start from.
        model.saveDraftOnClose()
        guard let window = sheetWindow else { return }
        if let parent = window.sheetParent {
            parent.endSheet(window)
        } else {
            window.close()
        }
    }

    // MARK: run

    /// Assemble the items from the live selection and hand them to the model.
    ///
    /// The document comes from the catalog (`session.exportItems`), not from a side file, and the
    /// pixel size from the asset row when it exists — one probe less per picture.
    @discardableResult
    public func runExport() -> Bool {
        guard !items.isEmpty else {
            model.selectionCount = 0
            model.run(items: [])
            return false
        }
        model.selectionCount = items.count
        let started = model.run(items: items, natives: natives, thumbKeys: thumbKeys)
        // 454 P3 — 开始导出后界面不再展示，工作继续在后台任务里跑。收起不是取消：only the row's
        // 取消 (the store's registered action) stops the batch.
        if started { dismiss() }
        return started
    }

    /// 454 P3 — the dismiss test needs the controller's click path without a catalog fixture. This
    /// only fills the same fields `refreshItems()` would; it is not a second item-assembly path.
    func setItemsForTesting(_ items: [ExportItem],
                           natives: [String: ImageSize] = [:],
                           thumbKeys: [String: String] = [:]) {
        self.items = items
        self.natives = natives
        self.thumbKeys = thumbKeys
        model.selectionCount = items.count
    }

    /// Re-capture what the sheet will write (a new selection, a new document).
    public func refreshItems() {
        // 602 — the sheet's items come from the same ids the top bar and menu validate: the
        // selection, or the anchor when the loupe has none. Keeping the mapping id → asset here
        // means one rule decides both "can export" and "what is exported".
        let assetsByID = Dictionary(uniqueKeysWithValues: session.assets.map { ($0.id, $0) })
        let assets = session.exportTargetIDs.compactMap { assetsByID[$0] }
        var captured = session.exportItems(for: assets)
        // The catalog already knows the camera key; the subfolder token needs it on the item.
        for index in captured.indices where index < assets.count {
            captured[index].cameraKey = assets[index].cameraKey
        }
        items = captured
        // 454 P3 — the panel's current-photo square. P4 resolves this key to pixels; until then it
        // is the same `ThumbKey` the sidebar uses, carried as its stable string.
        var keys: [String: String] = [:]
        for (item, asset) in zip(captured, assets) {
            let document = item.edit ?? ThumbnailProvider.document(from: asset)
            keys[item.id] = ThumbnailProvider.hdJPEGKey(for: asset, document: document).keyString
        }
        thumbKeys = keys
        var sizes: [String: ImageSize] = [:]
        for asset in assets {
            if let w = asset.width, let h = asset.height, w > 0, h > 0 {
                sizes[asset.id] = ImageSize(width: w, height: h)
            }
        }
        natives = sizes
        // 163 §1.6 — the half-size warning needs each selected picture's cropped content size, not
        // the sensor size (a rotated crop is a different rectangle). The preset's scale is applied
        // later by `halfSizeCropHint`, so this stays valid as the user changes size.
        model.selectionContents = items.compactMap { item in
            guard let native = sizes[item.id] else { return nil }
            return (item.edit ?? .neutral).geometry.outputPixels(in: native)
        }
        // 168 §2 — the 长边 default wants the catalog's real pixels (not the cropped content, and
        // never a thumbnail), in selection order so "第一张" is the same picture the sheet names.
        model.selectionNatives = items.compactMap { sizes[$0.id] }
        model.selectionCount = items.count
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = Loc.t("选择")
        panel.message = Loc.t("导出到哪里")
        panel.directoryURL = model.outputDirectory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.outputDirectory = url
    }
}
