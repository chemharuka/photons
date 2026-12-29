import Foundation
import CryptoKit
import CoreGraphics
import ImageIO
import Darwin
import PhotonsCore

// MARK: - tiers

/// The only sizes that may exist on disk. A tier is part of the cache key, so adding an
/// interpolated one (1.5×, 2.5×) buys one more file per recipe that can go stale.
public enum ThumbTier: String, Sendable, CaseIterable, Codable {
    case t256, t512, t1024, t2048, t4096

    public var longEdge: Int {
        switch self {
        case .t256: return 256
        case .t512: return 512
        case .t1024: return 1024
        case .t2048: return 2048
        case .t4096: return 4096
        }
    }

    /// Position on the ladder; `tier < other` means "smaller".
    public var rank: Int {
        switch self {
        case .t256: return 0
        case .t512: return 1
        case .t1024: return 2
        case .t2048: return 3
        case .t4096: return 4
        }
    }

    /// Smallest tier whose long edge is at least `px`; clamped to the top of the ladder.
    public static func forPixelEdge(_ px: Int) -> ThumbTier {
        for tier in allCases where tier.longEdge >= px { return tier }
        return .t4096
    }

    /// `px = ceil(longEdgePt × backingScaleFactor)`, then the smallest covering tier (§1).
    public static func forPoints(_ points: Double, backingScale: Double) -> ThumbTier {
        let px = Int((points * backingScale).rounded(.up))
        return forPixelEdge(max(1, px))
    }
}

// MARK: - pipeline + recipe

/// Which producer made the file. `preview` = the camera's embedded JPEG (placeholder, §0);
/// `graph` = `RenderGraph` at this scale (the edit baseline).
public enum ThumbPipeline: String, Sendable, CaseIterable, Codable {
    case preview
    case graph
}

/// 223 — what an on-disk file *is*. The legacy spec is the pre-218 8-bit sRGB JPEG ladder; `hd` is
/// the one thumbnail three views now share: a **10-bit Display P3 PQ** primary image, 1920 long
/// edge, q75, HEIC container. There is **no auxiliary gain map** any more (218 wrote an 8-bit SDR
/// base plus a half-size ISO map).
///
/// The spec is part of the key string, so the two families can never alias even when they land on
/// the same `ThumbTier` sentinel (`.t2048`). The spelling changed from `hd1920q75gm23` to
/// `hd1920q75p3hlg10`/`hd1920q75p3pq10`, which is what makes every 218/HLG file an unreachable key (the LRU reclaims it;
/// nothing deletes it by hand). The file extension is a property of the spec, not of the key,
/// because the cache directory has to keep both kinds while the old files age out.
public enum ThumbSpec: String, Sendable, CaseIterable, Codable {
    case legacy = "v1"
    case hd = "hd1920q75p3pq10"
    /// 308 — the grid/list/filmstrip thumbnail: **1920 px, 8-bit Display P3 PQ, JPEG q0.75**.
    ///
    /// One file per photo at the render's own 1920, decoded by ImageIO straight to the cell's pixel
    /// size (`kCGImageSourceThumbnailMaxPixelSize`). Storing 512 was tried and rejected: the encoder
    /// is not the cost — JPEG at 1920 is 370 KB against the HEIC's 372 KB, so nothing is saved by
    /// going smaller — and the *decode* is 12.4× faster (14.7 ms vs 183 ms to a 512 cell). The
    /// downsample inside the decode also averages PQ codes before they are re-quantised, which is
    /// why the 1920 file bands **less** on screen (0.032 EV residual) than a native 512 file
    /// (0.047 EV). 1024 was measured and is worse than both — do not add a middle rung.
    case hdJPEG = "hd1920q75p3pq8"

    /// The longest edge the spec promises. 0 means "the tier decides" (legacy).
    public var longEdge: Int {
        switch self {
        case .legacy: return 0
        case .hd, .hdJPEG: return 1920
        }
    }
    public var fileExtension: String { self == .hd ? "heic" : "jpg" }
    public var quality: Double { self == .legacy ? ThumbnailJPEG.quality : 0.75 }
    /// 223 — the HD primary item's bit depth (HEIF's one legal HDR depth) and transfer curve.
    /// 308 — the 512 tier is deliberately 8-bit (§5: no 10-bit, no gain map).
    public var bitDepth: Int { self == .hd ? 10 : 8 }
    public var isHDR: Bool { self != .legacy }
    /// The colour space the file is tagged with: **Display P3 PQ**, not Rec.2020 PQ.
    public var colorSpaceName: String? { self == .legacy ? nil : "displayP3_PQ" }
    /// `true` for both files of the `hd` namespace (1920 HEIC and 512 JPEG).
    public var isHDFamily: Bool { self != .legacy }
    /// Bumped when the meaning of a spec changes without changing its spelling.
    ///
    /// 241 — v2: the row order the cell decodes was corrected (Core Image's texture read-back is
    /// bottom-row-first). Files written before this build by the **same** spec spelling can be
    /// upside down (238 removed the encoder flip that used to cancel it), so the version moves to
    /// make every one of them unreachable; the LRU reclaims them.
    ///
    /// 308 — v3: the on-disk **layout** of the `hd` family changed from a digest-sharded tree to a
    /// content-hash-sharded one (`thumbs/hd/<ch[0..2]>/<ch[2..4]>/<digest>.heic`). The path is not
    /// part of `keyString`, but the version is bumped anyway because the meaning of "the file this
    /// key names" moved: a v2 file cannot be found by a v3 key, and the migration deletes the old
    /// tree wholesale instead of leaving it to the LRU (`ThumbnailCache.migrateHDLayoutIfNeeded`).
    public var schemaVersion: Int { self == .hd ? 3 : 1 }
}

/// 405 — the thumbnail fingerprint's version baseline: a **captured literal**, not derived from
/// `StageAlgorithmVersion`.
///
/// Why it has to be a literal: `editFingerprint` must satisfy both of
///   (a) every thumbnail key of today is byte-identical (no one-time full-library rebuild), and
///   (b) a bump of one stage evicts only the caches that **actually run** that stage.
/// If an unused stage's version followed `StageAlgorithmVersion.version(of:)`, (b) fails — a dehaze
/// bump would move every key. If the unused stages were dropped from the string, (a) fails — the
/// version segment and `stageKeys` would lose twelve entries. The only solution is to freeze today's
/// values as data.
///
/// Maintenance: **adding a `RenderStage` requires adding an entry here**
/// (`ThumbFingerprintScope405Tests.testTheBaselineTableCoversEveryStage` goes red otherwise).
/// A stage that has been bumped must **not** change this table — the entry is the neutral
/// placeholder for stages a document does not run, and its value never affects rendered pixels.
public enum ThumbFingerprintBaseline {
    static let version: [RenderStage: Int] = [
        .heal: 2, .geometry: 5, .sceneLinear: 10, .maskAtlas: 6, .localApply: 6,
        .curve: 3, .dehaze: 11, .vignette: 3, .film: 1, .toneMap: 7, .contrast: 3,
        .color: 1, .bw: 1, .localColor: 1, .hsl: 1, .pointColour: 3, .grade: 1,
        .detailFX: 4, .sharpen: 3, .grain: 1, .display: 1,
    ]
}

/// 506-C — the thumbnail pipeline's **own** decoder-version policy, and the token it puts in every
/// HD key.
///
/// The grid never decodes through Apple's ML (v9) RAW stage. That decision is the owner's, taken
/// after three crashes in `Espresso`'s ANE program registry (`ANEServicesThread`, 11-18 / 11-21 /
/// 11-22 — see `docs/tasks/506-raw-decode-ane-concurrency.md`): the v9 stage is what puts requests
/// on the ANE, and the E5RT program table it fills is process-wide, so eight or nine concurrent HD
/// decodes were the amplifier. `RAWDecoder` implements this by pinning the version to the widest
/// non-ML spelling the **file** offers (`DecodeOptions.avoidNeuralStage`).
///
/// Why the key spells a *policy* and not a number: the resolved spelling is per file (`8` on every
/// body measured here, `7` on an old one, `8.dng` on a DNG that only whitelists the suffixed form),
/// so a literal `ver=8` in the key would be a lie for the next body. `tdec=classic` says what the
/// pipeline did — "the file's widest classic decoder" — which is exactly what the pixels are.
///
/// Consequence, stated where it will be read: **a document's decoder-version choice no longer moves
/// the grid.** The loupe and the exporter still honour `9.dng`; the thumbnail shows the classic
/// decode. That is the accepted trade of 506-C (the alternative was 8–9 concurrent ANE users). The
/// media never touch a key: `scale` is the tier, `detail` still applies at v8 and stays in the
/// material.
public enum ThumbDecoderProfile {
    /// What `ThumbRecipe.fingerprintMaterial` appends, always.
    public static let token = "tdec=classic"
}

/// The constants that decide pixels, plus the digest that enters the cache key.
///
/// D1/D2′ froze the **legacy preview** recipe: its placeholder/preview keys carry no document at all,
/// so a decoder switch cannot invalidate the camera's embedded JPEG. The HD family is different — it
/// is our render graph at 1920, and its `editFingerprint` follows the document's decode inputs
/// (`decoderVersion` / `detailSettings`) so the grid shows what the loupe and the exporter show.
public enum ThumbRecipe {
    public static let decoderRecipe = "v8/boost0/gamutOff"
    /// Kernel semantics version. Part of every `graph` key.
    ///
    /// P1f (079 §2.7.1): **derived, never typed by hand.** It used to be the literal `"graph-v1"` with
    /// a comment asking the next person to bump it when a stage's arithmetic changed. S2's contrast
    /// (linear-light power → bounded log2-EV bend) and S1's blacks (affine level → hybrid EV/level
    /// travel) changed, the literal did not, and every thumbnail that carried a contrast value was
    /// therefore **stale but servable** — the grid drew the old curve and nothing said so. The value is
    /// now `StageAlgorithmVersion.graphVersion` (`graph-v2@<16 hex>` over the per-stage versions), so a
    /// bump in the stage it belongs to cannot miss this key, and there is no second literal to keep in
    /// step with the kernels.
    public static var graphVersion: String { StageAlgorithmVersion.graphVersion }
    /// A placeholder must survive an edit, so it has no recipe at all (§3).
    public static let placeholderDigest = "-"

    /// `sha256(canonical(develop_json) | decoderRecipe | graphVersion)`.
    ///
    /// Canonical = key-sorted JSON, so two byte-different spellings of the same document (pretty
    /// printed, reordered, `-0.0` vs `0.0` handled by `EditModel`'s own encoding) yield one key.
    /// A non-JSON `develop_json` falls back to the raw string: never crash on a damaged row, just
    /// make the key maximally specific.
    public static func recipeDigest(developJSON: String) -> String {
        let canonical = canonicalJSON(developJSON) ?? developJSON
        return sha256Hex("\(canonical)|\(decoderRecipe)|\(graphVersion)")
    }

    /// 218 — the edit half of an HD thumbnail key, derived from the **document's own stage keys**.
    ///
    /// `EditModel.keyMaterial(stage)` already spells the parameters a stage reads and appends the
    /// stage's `;alg=N` generation token, so two documents that differ in any rendered pixel differ
    /// here too. That is what makes "commit an edit ⇒ new key ⇒ cache miss ⇒ background rebuild" a
    /// consequence of the render graph's own key chain rather than a second diffing mechanism.
    /// `thumbSpec` and the stage-version material are appended again on purpose: the key must name
    /// the file parameters (1920/q75/10-bit/Display P3 PQ/HEIC) and the arithmetic generation
    /// even if a future stage list forgets them.
    ///
    /// The decode inputs that are **not** render stages: the four NR/detail amounts are appended
    /// last, and only when non-default; the decoder version is not the document's at all
    /// (`ThumbDecoderProfile.token`, 506-C). A neutral document keeps every pre-change HD key byte
    /// for byte; an adjusted-detail document gets a new key, which is what makes the grid rebuild
    /// instead of serving a different development's picture.
    ///
    /// 405 — **the version of a stage the document does not run comes from `ThumbFingerprintBaseline`,
    /// not from `StageAlgorithmVersion`.** A dehaze bump must evict only the thumbnails that carry
    /// dehaze; every other document's key has to stay byte-identical (no one-time full-library
    /// rebuild). Because the version appears **twice** in the material — inside `keyMaterial`'s
    /// `;alg=N` and in the version segment — both halves read the same resolved `v(stage)`.
    /// `versions:` defaults to the live table, so no existing caller changes.
    public static func editFingerprint(_ document: EditModel, spec: ThumbSpec = .hd,
                                       versions: (RenderStage) -> Int
                                           = StageAlgorithmVersion.version(of:)) -> String {
        sha256Hex(fingerprintMaterial(document, spec: spec, versions: versions))
    }

    /// The pre-hash text of `editFingerprint`, exposed to `@testable` callers so
    /// `ThumbFingerprintScope405Tests` can assert on the **version segment** itself (`s1.9-dehaze=11`)
    /// rather than only on a 64-hex digest that cannot say which stage moved.
    static func fingerprintMaterial(_ document: EditModel, spec: ThumbSpec = .hd,
                                    versions: (RenderStage) -> Int
                                        = StageAlgorithmVersion.version(of:)) -> String {
        let used = Set(document.renderStages)
        // A local function, not a closure stored in a variable: `versions` is non-escaping.
        func v(_ s: RenderStage) -> Int {
            used.contains(s) ? versions(s) : ThumbFingerprintBaseline.version[s]!
        }
        // `algorithmVersion: false` drops `keyMaterial`'s own live token; `v(s)` re-adds it here so
        // the two halves cannot disagree about which version this key names.
        // Keep existing photo fingerprints stable when FilmLab is off.
        let stages = RenderStage.order.filter { $0 != .film || document.hasFilm }
        let stageKeys = stages
            .map { document.keyMaterial($0, algorithmVersion: false) + ";alg=\(v($0))" }
            .joined(separator: "|")
        let versionSegment = stages.map { "\($0.rawValue)=\(v($0))" }.joined(separator: ";")
        var material = "\(stageKeys)|\(versionSegment)|\(spec.rawValue)"
            + "|sv\(spec.schemaVersion)"
        // 506-C: the decode version the grid actually ran is a **policy**, not the document's
        // request — `ThumbDecoderProfile` says why. Spelling the document's `ver=9.dng` here would
        // name pixels that no HD thumbnail ever had (the pipeline pins to the file's classic
        // decoder), and would let a v9 document re-render a thumbnail that cannot differ.
        material += "|\(ThumbDecoderProfile.token)"
        let inputs = document.decodeInputs
        if let detail = inputs.detailComponent { material += "|\(detail)" }
        return material
    }

    /// The neutral document's fingerprint, for callers that have no document (a missing row, a probe).
    public static let neutralEditFingerprint: String = editFingerprint(.neutral)
    /// 754 — the neutral document's fingerprint for the JPEG family. Its spec token differs from
    /// `hd`, so it is a second cached value rather than re-running the 20-stage material on every
    /// `removeAll`.
    static let neutralHDJPEGFingerprint: String = editFingerprint(.neutral, spec: .hdJPEG)

    static func canonicalJSON(_ s: String) -> String? {
        guard let data = s.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              JSONSerialization.isValidJSONObject(object),
              let canon = try? JSONSerialization.data(withJSONObject: object,
                                                      options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return String(data: canon, encoding: .utf8)
    }
}

/// Which pipeline is allowed to serve a given tier for a given file (§1 "禁止放大", §6.1 DNG).
public enum ThumbPolicy {
    /// §0 risk table: the P path is only trusted at or below this tier.
    public static let previewMaxTier: ThumbTier = .t1024
    /// §6.1: a DNG's embedded preview is Adobe's rendering, not ours — never the first-screen
    /// *large* image.
    public static let dngPreviewMaxTier: ThumbTier = .t512

    public static func previewTierLimit(ext: String) -> ThumbTier {
        ext.lowercased() == "dng" ? dngPreviewMaxTier : previewMaxTier
    }

    /// `true` when the embedded preview may stand in for this tier.
    ///
    /// Two independent vetoes: the file's own preview must be large enough (upscaling 1616 → 2048
    /// is the "looks detailed" lie of §1), and the tier must be inside the pipeline's ceiling.
    public static func previewAllowed(tier: ThumbTier, sourceLongEdge: Int, ext: String) -> Bool {
        guard tier.rank <= previewTierLimit(ext: ext).rank else { return false }
        return sourceLongEdge >= tier.longEdge
    }
}

// MARK: - key

/// P1f — which *producer's arithmetic* a file belongs to, as an on-disk namespace.
///
/// A file name is `sha256(keyString)`, so nothing in the tree can answer "which of these files did an
/// old algorithm write?" — the digest is opaque and the pipeline/recipe are not recoverable from it.
/// The namespace makes the answer a directory:
///
///   · `p/` — placeholders. They are the camera's embedded JPEG (or a plain decode), independent of
///     the render algorithm by construction, and §0 promises a placeholder survives an edit; an
///     algorithm upgrade must not empty the grid's first frame.
///   · `g-<fingerprint>/` — `graph` files, i.e. everything the kernel chain produced.
///
/// An upgrade therefore **deletes the superseded `g-…` directories** rather than leaving the files to
/// the 30-day `staleAfter` grace: "invalidated and rebuilt" has to be a fact about the tree, not a
/// promise about a key nobody can read off a file name (079 §2.7.1).
public enum ThumbNamespace {
    public static let preview = "p"
    public static var graph: String { "g-" + StageAlgorithmVersion.fingerprint }
    /// 218 → 223 — the HD/HDR family. Its key already carries the edit fingerprint, so a superseded
    /// edit is an unreachable key (reclaimed by the LRU, and by undo's old key becoming live again)
    /// rather than a directory generation.
    ///
    /// 308 — the *layout inside* this namespace is now content-hash-sharded (§2), and the directory
    /// carries a `.layout-v3` stamp so a tree written by the previous layout can be recognised and
    /// deleted in one `removeItem` at startup instead of surviving as a 353 MB pile of edits.
    public static let hd = "hd"
    /// The namespaces a file written by *this* build may live in. Everything else under the cache root
    /// is a superseded generation (including the pre-P1f layout, whose shard directories sat directly
    /// under the root).
    public static var current: Set<String> { [preview, graph, hd] }
}

/// Identity of one thumbnail file: content-addressed, never asset-addressed, so a moved or renamed
/// file (M2 `moved`) and a duplicate copy share one cached image (§3).
public struct ThumbKey: Hashable, Sendable {
    public let contentHash: String
    public let tier: ThumbTier
    public let pipeline: ThumbPipeline
    public let recipeDigest: String
    /// 218 → 223 — which file family this key belongs to (`legacy` JPEG or the shared HD HDR HEIC).
    public let spec: ThumbSpec
    /// 218 — `sha256` over the document's stage keys. For `legacy` keys it is the placeholder `-`
    /// and the legacy key string is byte-identical to the pre-218 one (the tier ladder's cache is
    /// not invalidated by this feature); for `hd` keys it is the edit identity.
    public let editFingerprint: String
    /// 745 — cached at construction: `sha256Hex(keyString)` is a pure function of the six fields
    /// above, so `digest`/`shard0`/`shard1`/`relativePath` no longer rehash on every access.
    public let digest: String

    /// `p` or `g-<fingerprint>`: the directory this key's file lives in (P1f).
    public var namespace: String {
        if spec.isHDFamily { return ThumbNamespace.hd }
        return pipeline == .preview ? ThumbNamespace.preview : ThumbNamespace.graph
    }

    /// `preview` keys always carry `-`: a placeholder must not be invalidated by an edit, or the
    /// first frame after a commit would have nothing to draw.
    public init(contentHash: String, tier: ThumbTier, pipeline: ThumbPipeline, recipeDigest: String,
                spec: ThumbSpec = .legacy,
                editFingerprint: String = ThumbRecipe.placeholderDigest) {
        self.contentHash = contentHash
        self.tier = tier
        self.pipeline = pipeline
        self.recipeDigest = pipeline == .preview ? ThumbRecipe.placeholderDigest : recipeDigest
        self.spec = spec
        self.editFingerprint = spec.isHDFamily ? editFingerprint : ThumbRecipe.placeholderDigest
        self.digest = sha256Hex(Self.keyString(
            contentHash: self.contentHash, tier: self.tier, pipeline: self.pipeline,
            recipeDigest: self.recipeDigest, spec: self.spec,
            editFingerprint: self.editFingerprint))
    }

    public static func preview(contentHash: String, tier: ThumbTier) -> ThumbKey {
        ThumbKey(contentHash: contentHash, tier: tier, pipeline: .preview,
                 recipeDigest: ThumbRecipe.placeholderDigest)
    }

    public static func graph(contentHash: String, tier: ThumbTier, developJSON: String) -> ThumbKey {
        ThumbKey(contentHash: contentHash, tier: tier, pipeline: .graph,
                 recipeDigest: ThumbRecipe.recipeDigest(developJSON: developJSON))
    }

    /// 218 — the one key the grid, the browser list and the filmstrip share.
    ///
    /// `.t2048` is a sentinel, not a size: the HD spec's own long edge is 1920 (see
    /// `ThumbSpec.longEdge`) and using the existing top-but-one tier keeps the LRU's "large tier"
    /// rule and `removeAll(contentHash:)` knowing about HD files without teaching `ThumbTier` a
    /// non-power-of-two rung that the viewport tier ladder would then pick by accident.
    public static func hd(contentHash: String, document: EditModel) -> ThumbKey {
        ThumbKey(contentHash: contentHash, tier: .t2048, pipeline: .graph,
                 recipeDigest: ThumbRecipe.placeholderDigest, spec: .hd,
                 editFingerprint: ThumbRecipe.editFingerprint(document))
    }

    /// 308 — the 1920 px PQ JPEG the grid, the browser list and the filmstrip read.
    ///
    /// Same inputs as `hd` (content hash + document, edit fingerprint included, so a commit makes
    /// a new key), a different file family, and the same `.t2048` sentinel: the file *is* a 1920
    /// image, so the LRU's large-tier staleness rule applies to it exactly as it does to the HEIC.
    /// The cell's own pixel size does not enter the key — the decode shrinks, the file does not.
    public static func hdJPEG(contentHash: String, document: EditModel) -> ThumbKey {
        ThumbKey(contentHash: contentHash, tier: .t2048, pipeline: .graph,
                 recipeDigest: ThumbRecipe.placeholderDigest, spec: .hdJPEG,
                 editFingerprint: ThumbRecipe.editFingerprint(document, spec: .hdJPEG))
    }

    /// The exact string that gets hashed. Kept public and stable so `grep` on a cache directory
    /// explains itself and so the format can be asserted in a unit test.
    public var keyString: String {
        Self.keyString(contentHash: contentHash, tier: tier, pipeline: pipeline,
                       recipeDigest: recipeDigest, spec: spec, editFingerprint: editFingerprint)
    }

    private static func keyString(contentHash: String, tier: ThumbTier, pipeline: ThumbPipeline,
                                  recipeDigest: String, spec: ThumbSpec,
                                  editFingerprint: String) -> String {
        if spec == .legacy {
            return "thumb|v1|\(contentHash)|\(tier.rawValue)|\(pipeline.rawValue)|\(recipeDigest)"
        }
        return "thumb|v2|\(contentHash)|\(spec.rawValue)|sv\(spec.schemaVersion)"
            + "|\(tier.rawValue)|\(pipeline.rawValue)|\(recipeDigest)|\(editFingerprint)"
    }

    /// 745 — equality and hashing deliberately combine only the six source fields, not the cached
    /// `digest`, preserving the pre-745 collision semantics.
    public static func == (lhs: ThumbKey, rhs: ThumbKey) -> Bool {
        lhs.contentHash == rhs.contentHash
            && lhs.tier == rhs.tier
            && lhs.pipeline == rhs.pipeline
            && lhs.recipeDigest == rhs.recipeDigest
            && lhs.spec == rhs.spec
            && lhs.editFingerprint == rhs.editFingerprint
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(contentHash)
        hasher.combine(tier)
        hasher.combine(pipeline)
        hasher.combine(recipeDigest)
        hasher.combine(spec)
        hasher.combine(editFingerprint)
    }

    /// 64 hex chars; also the file name (minus the spec's extension).
    public var shard0: String { String(digest.prefix(2)) }
    public var shard1: String {
        let s = digest
        let start = s.index(s.startIndex, offsetBy: 2)
        let end = s.index(s.startIndex, offsetBy: 4)
        return String(s[start..<end])
    }

    /// 308 — the shard of the **content**, not of the key. `digest` is the sha256 of the whole key
    /// string, so every edit of one photo lands in an unrelated directory and nothing on disk can
    /// answer "which files belong to this photo?". Sharding on `contentHash` makes the tree group an
    /// asset's edits (and a duplicate copy) together, which is what the retention rule in
    /// `ThumbnailCache.store` prunes. Short hashes (tests, probes) yield short shards rather than a
    /// crash: the layout is a directory name, not a checksum.
    public var contentShard0: String { String(contentHash.prefix(2)) }
    public var contentShard1: String { String(contentHash.dropFirst(2).prefix(2)) }

    /// Path inside a cache root: `thumbs/<namespace>/xx/yy/<digest>.<ext>` (§3; the namespace is P1f).
    ///
    /// 308 — the `hd` family shards on **contentHash** (`<ch[0..2]>/<ch[2..4]>`) so prior edits of one
    /// photo sit in one place; `preview`/`graph` keep the digest shard, where grouping by edit is
    /// meaningless (their keys already carry the recipe, and the tier ladder is what they shard by).
    public func relativePath(in root: URL) -> URL {
        let s0 = spec.isHDFamily ? contentShard0 : shard0
        let s1 = spec.isHDFamily ? contentShard1 : shard1
        return root.appendingPathComponent(namespace, isDirectory: true)
            .appendingPathComponent(s0, isDirectory: true)
            .appendingPathComponent(s1, isDirectory: true)
            .appendingPathComponent("\(digest).\(spec.fileExtension)", isDirectory: false)
    }
}

// MARK: - digest helpers

private let sha256HexDigits: [UInt8] = Array("0123456789abcdef".utf8)

func sha256Hex(_ s: String) -> String {
    let digest = SHA256.hash(data: Data(s.utf8))
    var hex = [UInt8]()
    hex.reserveCapacity(64)
    for byte in digest {
        hex.append(sha256HexDigits[Int(byte >> 4)])
        hex.append(sha256HexDigits[Int(byte & 0x0f)])
    }
    return String(decoding: hex, as: UTF8.self)
}

// MARK: - cache

public enum ThumbCacheError: LocalizedError {
    case notJPEG(URL)
    case notPayload(URL, String)
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notJPEG(let u): return "refusing to cache a non-JPEG payload at \(u.lastPathComponent)"
        case .notPayload(let u, let why):
            return "refusing to cache \(why) at \(u.lastPathComponent)"
        case .writeFailed(let m): return "thumbnail cache write failed: \(m)"
        }
    }
}

/// Content-addressed thumbnail files under `~/Library/Caches/Photons/<libHash>/thumbs/`.
///
/// Files, not SQLite BLOBs (§3): a package must stay copyable, deleted BLOBs do not return space
/// without a `VACUUM`, and the filesystem already gives atomic `rename`, `mtime` LRU and
/// one-syscall `lstat` existence checks. Nothing here is a source of truth: losing the directory
/// costs one regeneration, so there is no `fsync` and no journal.
public final class ThumbnailCache {

    /// Eviction budget and the two grace windows. Exposed so tests can drive the policy without
    /// waiting ten minutes for reality.
    public struct TrimPolicy: Sendable {
        /// Default 2 GB, configurable 512 MB – 20 GB in `settings` (§3).
        public var budgetBytes: Int64
        /// Files written this recently are never evicted: do not pull the rug out from under the
        /// window the user is looking at.
        public var protectWindow: TimeInterval
        /// `t2048`/`t4096` untouched this long are evicted before the global LRU pass.
        public var staleAfter: TimeInterval
        /// 218 — the second ceiling: 50 000 files, whichever the directory reaches first.
        public var maxFiles: Int

        public init(budgetBytes: Int64 = 2_000_000_000,
                    protectWindow: TimeInterval = 600,
                    staleAfter: TimeInterval = 30 * 86_400,
                    maxFiles: Int = 50_000) {
            self.budgetBytes = budgetBytes
            self.protectWindow = protectWindow
            self.staleAfter = staleAfter
            self.maxFiles = max(0, maxFiles)
        }
    }

    public struct Stats: Sendable, Codable {
        public var hits = 0
        public var misses = 0
        public var writes = 0
        public var evicted = 0
        public var bytesWritten: Int64 = 0
        /// Misses by reason. `absent` is normal; anything else (`corrupt`) means a bug or a
        /// damaged disk and is a hard failure in acceptance run #1.
        public var missReasons: [String: Int] = [:]

        public var lookups: Int { hits + misses }
        public var hitRatio: Double { lookups == 0 ? 0 : Double(hits) / Double(lookups) }
    }

    public struct TrimReport: Sendable {
        public var totalBefore: Int64 = 0
        public var totalAfter: Int64 = 0
        public var evicted = 0
        public var freedBytes: Int64 = 0
        public var shadowedPreviews = 0
        public var staleLarge = 0
        public var lru = 0
        public var tempFiles = 0
    }

    /// 363 — **who deleted which photo's pixels**, by door.
    ///
    /// The two bulk doors (`removeAll(contentHash:)` and `trim()`) are library-wide by nature: a bug
    /// in either one deletes a photo that nobody asked about, and the visible symptom is the one the
    /// user reported — *another* photo's preview going back to an older rendering. Counting the
    /// deletions **per content hash** is what makes "editing B never touched A" an assertion instead
    /// of an argument: one edit transaction must add nothing to either tally.
    ///
    /// `prunedSuperseded` is the legitimate, same-photo count (`store` keeping one file per photo),
    /// kept separate so a test can tell "this photo replaced its own preview" from "another photo's
    /// preview was removed".
    public struct RetentionAudit: Sendable, Equatable {
        public var removeAllCalls = 0
        public var trimCalls = 0
        /// Files deleted by `removeAll(contentHash:)`, per owner.
        public var deletedByRemoveAll: [String: Int] = [:]
        /// Files deleted by `trim()`, per owner (attributable HD files only).
        public var deletedByTrim: [String: Int] = [:]
        /// Files deleted by `store`'s one-file-per-photo prune, per owner.
        public var prunedSuperseded: [String: Int] = [:]
        /// Files `store` refused to evict because they were published *after* the write that was
        /// pruning (an older document's render landing late must not delete a newer edit's file).
        public var keptNewerThanWrite = 0
    }

    public let root: URL
    public var policy: TrimPolicy
    /// 363 — deletion tally by door, for the acceptance (see `RetentionAudit`).
    public var retentionAudit: RetentionAudit {
        lock.lock(); defer { lock.unlock() }
        return audit
    }
    public func resetRetentionAudit() {
        lock.lock(); audit = RetentionAudit(); lock.unlock()
    }
    /// P1f: what the migration in `init` found and did. Read by `ThumbnailService.Stats.rebuilt`.
    public private(set) var versionSweep = VersionSweep(previous: nil, current: "", isUpgrade: false)
    /// Shorthand for the one bit a caller outside the cache needs: this process upgraded the
    /// directory, so every `graph` thumbnail it writes is a rebuild.
    public var wasUpgradedByAlgorithmVersion: Bool { versionSweep.isUpgrade }
    private let fm = FileManager.default
    private let lock = NSLock()
    private var counters = Stats()
    /// 363 — deletions by door, under the same lock as `counters`.
    private var audit = RetentionAudit()
    /// At most one mtime touch per (key, process) — otherwise every grid read rewrites an inode
    /// (§3).
    private var touched: Set<String> = []

    public convenience init(layout: LibraryLayout, policy: TrimPolicy = TrimPolicy()) throws {
        try self.init(root: layout.cacheDirectory.appendingPathComponent("thumbs", isDirectory: true),
                      policy: policy)
    }

    public init(root: URL, policy: TrimPolicy = TrimPolicy()) throws {
        self.root = root.standardizedFileURL
        self.policy = policy
        try fm.createDirectory(at: self.root, withIntermediateDirectories: true)
        // P1f: one migration on the way in, before a single key is looked up, so no read can ever be
        // served from a directory written by another generation of the arithmetic (§2.7.1).
        self.versionSweep = VersionSweep(previous: nil, current: StageAlgorithmVersion.fingerprint,
                                         isUpgrade: false)
        self.versionSweep = sweepSupersededNamespaces()
        // 308: the `hd` family's own layout migration. Runs after the namespace sweep so it sees the
        // tree this build will actually read, and before any lookup for the same reason.
        self.hdLayoutSweep = migrateHDLayoutIfNeeded()
        // 311: the HEIC half of that family is retired — the loupe reads the JPEG now. One sweep
        // deletes what an older build left behind; the JPEGs beside them are kept.
        self.retiredFamilySweep = retireHEICFamilyIfNeeded()
    }

    // MARK: - 308 · the `hd` layout stamp

    /// What the `hd` tree looked like when this cache opened it.
    ///
    /// `removedFiles` is the number of `.heic`/`.jpg` files the migration deleted: the **whole**
    /// previous `hd` tree, and only when the *layout* changed (a pre-308 digest-sharded tree cannot
    /// be attributed file by file, so it is deleted in one `removeItem`). HD is derived data —
    /// deleting it costs one re-render — so this is a reclaim, not a data loss.
    ///
    /// 424 — `stampRefreshed` is the other half: the **arithmetic generation** moved while the layout
    /// stayed `hd3`, so the stamp is rewritten and **not one file is deleted**. Invalidation belongs
    /// to the key, not to the directory: `ThumbRecipe.editFingerprint` versions only the stages a
    /// document actually runs (405), so a bump makes exactly the affected documents miss. Keeping the
    /// files is what stops "recompile ⇒ reload the whole library" (a dehaze bump must not cost 1.8
    /// hours on a 3 000-photo library).
    public struct HDLayoutSweep: Sendable, Equatable {
        public var removedFiles = 0
        public var didReset = false
        public var stampRefreshed = false
        public var summary: String {
            if didReset { return "hd layout → v3: removed \(removedFiles) file(s), tree rebuilt" }
            if stampRefreshed { return "hd layout v3: generation stamp refreshed, 0 file(s) removed" }
            return "hd layout v3: up to date"
        }
    }

    public private(set) var hdLayoutSweep = HDLayoutSweep()

    /// The stamp file *inside* the `hd` directory (`thumbs/hd/.layout-v3`). It names both the layout
    /// and the arithmetic generation: an unreadable/missing stamp is the pre-308 digest-sharded tree
    /// (deleted), while a *different fingerprint* with the same layout is only a generation the keys
    /// already answer for (424 — refreshed in place, no file removed).
    public var hdLayoutMarkerURL: URL {
        root.appendingPathComponent(ThumbNamespace.hd, isDirectory: true)
            .appendingPathComponent(Self.hdLayoutMarkerName)
    }
    private static let hdLayoutMarkerName = ".layout-v3"
    /// The half of the stamp that decides whether the **tree** is reachable at all. `hd3` is the
    /// content-hash-sharded layout (308); a future layout change moves this and gets the wholesale
    /// delete, because a v2 file has no `contentHash` in its path and cannot be attributed.
    private static let hdLayoutVersion = "hd3"
    private var hdLayoutStamp: String { "\(Self.hdLayoutVersion)|\(StageAlgorithmVersion.fingerprint)" }

    /// Delete the `hd` tree only when its **layout** is not this build's; refresh the stamp otherwise.
    ///
    /// Why wholesale when the layout moved: the old tree is keyed by `sha256(keyString)`, so nothing in
    /// it is reachable from a v3 key and nothing in it says which photo (or which edit) it belongs to.
    /// Enumerating it per asset would be a full walk to delete data that is regenerable by definition
    /// (§3: losing the directory costs one regeneration).
    ///
    /// 424 — why **not** wholesale when only the arithmetic generation moved: 308 put
    /// `StageAlgorithmVersion.fingerprint` (all 20 stages, unconditionally) in this stamp, so any bump
    /// anywhere deleted every HD file. 405 already made `ThumbRecipe.editFingerprint` version exactly
    /// the stages a document runs, so a bumped file is unreachable **by key** and a miss is enough —
    /// deleting the tree only re-renders the photos that did not need it. The stamp stays a diagnostic
    /// (which generation wrote what is in here) and is rewritten in place.
    @discardableResult
    public func migrateHDLayoutIfNeeded() -> HDLayoutSweep {
        var sweep = HDLayoutSweep()
        let expected = hdLayoutStamp
        let found = (try? String(contentsOf: hdLayoutMarkerURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if found == expected { return sweep }

        // A missing/unreadable stamp has no layout segment, so it falls through to the delete branch —
        // the 308 semantics for a tree written before the layout existed stay intact.
        let expectedLayout = Self.layoutSegment(of: expected)
        if let found, Self.layoutSegment(of: found) == expectedLayout {
            try? Data(expected.utf8).write(to: hdLayoutMarkerURL, options: .atomic)
            sweep.stampRefreshed = true
            return sweep
        }

        let hdRoot = root.appendingPathComponent(ThumbNamespace.hd, isDirectory: true)
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: hdRoot.path, isDirectory: &isDir), isDir.boolValue {
            sweep.removedFiles = Self.tally(in: hdRoot).files
            try? fm.removeItem(at: hdRoot)
        }
        try? fm.createDirectory(at: hdRoot, withIntermediateDirectories: true)
        try? Data(expected.utf8).write(to: hdLayoutMarkerURL, options: .atomic)
        sweep.didReset = true
        return sweep
    }

    /// The `hd3` half of a `hd3|<fingerprint>` stamp. `nil` for text that has no `|` — a stamp of
    /// another scheme cannot promise the content-hash layout, so it must not match.
    private static func layoutSegment(of stamp: String) -> String? {
        guard let bar = stamp.firstIndex(of: "|") else { return nil }
        return String(stamp[stamp.startIndex..<bar])
    }

    // MARK: - 311 · the retired HEIC family

    /// What the one-shot `.heic` sweep found when this cache opened.
    ///
    /// 311 — the loupe's stand-in reads the 1920 PQ **JPEG** now, and the producer writes no HEIC at
    /// all: one render, one encode, one file per photo. Files left by an earlier build are dead
    /// weight (a photo's old HEIC is never read again), so they are deleted once per directory,
    /// stamped by a marker of their own. The JPEGs next to them stay: they are still the file every
    /// surface reads.
    public struct RetiredFamilySweep: Sendable, Equatable {
        public var removedHEICFiles = 0
        public var didSweep = false
        public var summary: String {
            didSweep ? "hd heic retired: removed \(removedHEICFiles) file(s)"
                     : "hd heic retired: already swept"
        }
    }

    public private(set) var retiredFamilySweep = RetiredFamilySweep()

    /// `thumbs/hd/.heic-retired-v1`
    public var heicRetiredMarkerURL: URL {
        root.appendingPathComponent(ThumbNamespace.hd, isDirectory: true)
            .appendingPathComponent(Self.heicRetiredMarkerName)
    }
    private static let heicRetiredMarkerName = ".heic-retired-v1"

    /// Delete every `.heic` under `hd/` once. Idempotent by marker; cheap (`contentsOfDirectory` per
    /// shard) and runs before a single lookup, like the layout migration above it.
    @discardableResult
    public func retireHEICFamilyIfNeeded() -> RetiredFamilySweep {
        var sweep = RetiredFamilySweep()
        if fm.fileExists(atPath: heicRetiredMarkerURL.path) { return sweep }
        let hdRoot = root.appendingPathComponent(ThumbNamespace.hd, isDirectory: true)
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: hdRoot.path, isDirectory: &isDir), isDir.boolValue {
            sweep.removedHEICFiles = Self.removeFiles(under: hdRoot) { $0.hasSuffix(".heic") }
        }
        try? fm.createDirectory(at: hdRoot, withIntermediateDirectories: true)
        try? Data("heic-retired-v1".utf8).write(to: heicRetiredMarkerURL, options: .atomic)
        sweep.didSweep = true
        return sweep
    }

    /// Delete the files under `dir` whose name satisfies `match`; returns how many went. Two levels
    /// deep is the whole `hd` layout (`hd/<a>/<b>/<digest>.ext`), so a bounded walk is enough.
    private static func removeFiles(under dir: URL, match: (String) -> Bool) -> Int {
        let fm = FileManager.default
        var removed = 0
        func walk(_ url: URL, depth: Int) {
            guard let names = try? fm.contentsOfDirectory(atPath: url.path) else { return }
            for name in names where !name.hasPrefix(".") {
                let child = url.appendingPathComponent(name)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: child.path, isDirectory: &isDir) else { continue }
                if isDir.boolValue {
                    if depth < 2 { walk(child, depth: depth + 1) }
                } else if match(name) {
                    if (try? fm.removeItem(atPath: child.path)) != nil { removed += 1 }
                }
            }
        }
        walk(dir, depth: 0)
        return removed
    }

    // MARK: - 308 · one file per content hash

    /// 308 — the ownership tag every `hd` file carries.
    ///
    /// The file name is the digest of the key, so "does this file belong to this photo?" is not
    /// answerable from the path: the shard is only `contentHash[0..4]` wide (65 536 buckets, i.e.
    /// guaranteed collisions in a 10 000-photo library), and `store` must never delete another
    /// photo's thumbnail when it prunes a superseded edit. The extended attribute answers it exactly.
    /// A file whose tag cannot be read is left alone — garbage, reclaimed by `trim()` as §2.3 says.
    static let hdOwnerAttribute = "com.photons.contentHash"

    static func hdOwner(ofFileAt path: String) -> String? {
        let name = hdOwnerAttribute
        let size = getxattr(path, name, nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size + 1)
        let read = getxattr(path, name, &buffer, size, 0, 0)
        guard read > 0 else { return nil }
        return String(decoding: buffer.prefix(read).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private func tagOwner(_ path: String, contentHash: String) {
        let value = Array(contentHash.utf8)
        value.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            _ = setxattr(path, Self.hdOwnerAttribute, base, value.count, 0, 0)
        }
    }

    /// 308 §2.3 — after a new HD file lands, the same content hash may keep exactly one: the newest.
    ///
    /// Runs synchronously after the `rename` that published the file, inside the same `store` call, so
    /// the steady state is "one 368 KB file per photo" instead of "one per edit until the 2 GB LRU
    /// happens to need the space". Two different edits of one photo can be in flight at once (the grid
    /// still shows the old document while the new commit rebuilds): the loser of that race may delete
    /// the winner's file, and the next lookup simply regenerates it — the cache has no correctness
    /// role, and being conservative here would mean keeping files forever.
    ///
    /// 363 — **"regenerates it" was the bug.** A late render of the *previous* document lands after
    /// the new edit's file and, ordered by mtime, is the "newest": the old copy survived and the
    /// user's new preview was deleted, i.e. the reported 「改 A 后预览回退」 in its most damaging
    /// form. The prune is therefore ordered by **publication, not authority**: a write may only
    /// remove files that were already on disk *before* it (strictly older `mtime`), plus it always
    /// keeps its own file. A file published after this write belongs to a later intent and is never
    /// this write's victim; two files can survive such a race, and the next store of the same photo
    /// (or the LRU) reclaims the loser.
    private func retainNewestHDOnly(for key: ThumbKey) {
        guard key.spec.isHDFamily else { return }
        let dir = url(for: key).deletingLastPathComponent()
        // One prune per **family**: a photo legitimately owns one `.heic` (1920, loupe stand-in)
        // and one `.jpg` (512, cells) at a time, so each extension keeps its own newest file.
        let ext = "." + key.spec.fileExtension
        let keep = url(for: key).path
        let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        let written = (try? fm.attributesOfItem(atPath: keep))?[.modificationDate] as? Date
            ?? .distantPast
        var victims: [String] = []
        var protectedNewer = 0
        for name in names where name.hasSuffix(ext) && !name.hasPrefix(".") {
            let path = dir.appendingPathComponent(name).path
            guard path != keep else { continue }
            guard Self.hdOwner(ofFileAt: path) == key.contentHash else { continue }
            let modified = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date
                ?? .distantPast
            // Published at or after this write: a later intent's file, not this write's to remove.
            if modified >= written { protectedNewer += 1; continue }
            victims.append(path)
        }
        for path in victims {
            if (try? fm.removeItem(atPath: path)) != nil {
                lock.lock(); audit.prunedSuperseded[key.contentHash, default: 0] += 1; lock.unlock()
            }
        }
        if protectedNewer > 0 {
            lock.lock(); audit.keptNewerThanWrite += protectedNewer; lock.unlock()
        }
    }

    // MARK: - algorithm version (P1f)

    /// What this process found when it compared the directory with the arithmetic it is running.
    ///
    /// Two facts live here, and they are the whole of 079 §2.7.1:
    ///   · `previous != current` means the files on disk were written by another generation of the
    ///     kernels — a different `StageAlgorithmVersion` set — and were **deleted**, not left to the
    ///     30-day `staleAfter` grace. "Invalidated and rebuilt", not "unlimited stale".
    ///   · `isUpgrade` is the flag `ThumbnailService.Stats.rebuilt` reads: in the process that
    ///     performed the upgrade, every `graph` thumbnail it generates is a rebuild *because of the
    ///     version change*; in every later process the flag is `false` and the count stays 0.
    public struct VersionSweep: Sendable, Equatable {
        /// The fingerprint the directory was stamped with. `nil` for a directory that has never been
        /// stamped: a fresh install, or a cache written before P1f (which the sweep tells apart by
        /// whether anything was on disk).
        public var previous: String?
        public var current: String
        public var isUpgrade: Bool
        /// `graph` files deleted under a superseded `g-…` namespace — the thumbnails the upgrade
        /// invalidated.
        public var removedGraphFiles = 0
        /// Files deleted from anywhere else. The pre-P1f layout kept both pipelines in
        /// `xx/yy/<digest>.jpg`, so its placeholders cannot be told from its `graph` files by path;
        /// they are removed with the rest, once, and re-decoded from the embedded preview.
        public var removedLegacyFiles = 0
        public var removedDirectories = 0
        public var removedTotal: Int { removedGraphFiles + removedLegacyFiles }

        public var summary: String {
            let from = previous ?? "unstamped"
            return "thumbs \(from) → \(current): " + (isUpgrade
                ? "removed \(removedGraphFiles) graph + \(removedLegacyFiles) legacy file(s) in "
                    + "\(removedDirectories) director(ies)"
                : "up to date")
        }
    }

    /// The stamp that records which generation wrote the files in `root`.
    public var versionMarkerURL: URL { root.appendingPathComponent(Self.versionMarkerName) }
    private static let versionMarkerName = ".recipe-version"

    /// Delete every directory under `root` that is not a namespace of *this* build, and stamp the root.
    ///
    /// The deletion is the point: a superseded `g-<fingerprint>` directory is pixels produced by
    /// arithmetic that no longer exists, and while its keys can never be looked up again (the key
    /// includes the version), leaving the files there would mean "stale until an LRU pass happens to
    /// need the space" — the failure mode 079 §2.7.1 calls out. `p/` is kept: a placeholder is decoder
    /// output, not render output, and the first frame after an update must still have something to
    /// draw.
    @discardableResult
    public func sweepSupersededNamespaces() -> VersionSweep {
        let current = StageAlgorithmVersion.fingerprint
        let previous = (try? String(contentsOf: versionMarkerURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var sweep = VersionSweep(previous: previous, current: current, isUpgrade: false)

        let keep = ThumbNamespace.current
        let children = (try? fm.contentsOfDirectory(at: root,
                                                    includingPropertiesForKeys: [.isDirectoryKey]))
            ?? []
        for child in children {
            let name = child.lastPathComponent
            if name == Self.versionMarkerName || keep.contains(name) { continue }
            let (files, dirs) = Self.tally(in: child)
            // `g-<other fingerprint>` is render output; anything else (the pre-P1f `xx/yy` shards, a
            // stray file) is legacy and holds both pipelines.
            if name.hasPrefix("g-") {
                sweep.removedGraphFiles += files
            } else {
                sweep.removedLegacyFiles += files
            }
            sweep.removedDirectories += dirs
            try? fm.removeItem(at: child)
        }

        // A stamped directory is an upgrade when the stamp moved. An unstamped one is an upgrade only
        // if it had something in it: an empty root is a fresh install, not a migration.
        sweep.isUpgrade = previous == current ? false
            : (previous != nil || sweep.removedTotal > 0)

        if previous != current {
            try? Data(current.utf8).write(to: versionMarkerURL, options: .atomic)
        }
        return sweep
    }

    /// `.jpg` files and directories under one node (a node that is a file counts as one file).
    private static func tally(in node: URL) -> (files: Int, dirs: Int) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: node.path, isDirectory: &isDir) else { return (0, 0) }
        guard isDir.boolValue else { return (ThumbnailCache.isThumbPayload(node.pathExtension) ? 1 : 0, 0) }
        var files = 0, dirs = 0
        guard let en = fm.enumerator(at: node, includingPropertiesForKeys: [.isDirectoryKey],
                                     options: [.skipsHiddenFiles]) else { return (0, 0) }
        for case let u as URL in en {
            let d = (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if d { dirs += 1 } else if ThumbnailCache.isThumbPayload(u.pathExtension) { files += 1 }
        }
        return (files, dirs + 1)
    }

    // MARK: paths

    public func url(for key: ThumbKey) -> URL { key.relativePath(in: root) }

    public func exists(_ key: ThumbKey) -> Bool {
        fm.fileExists(atPath: url(for: key).path)
    }

    // MARK: read

    /// The cached JPEG bytes, or `nil` on a miss (which is *counted*).
    ///
    /// A file that exists but is not a complete JPEG is treated as a miss and removed: a truncated
    /// file must never be handed to the decoder as if it were an image.
    public func data(for key: ThumbKey, now: Date = Date()) -> Data? {
        let path = url(for: key)
        guard let data = try? Data(contentsOf: path) else {
            record(miss: "absent")
            return nil
        }
        guard ThumbnailCache.payloadLooksComplete(data, for: key) else {
            record(miss: "corrupt")
            try? fm.removeItem(at: path)
            return nil
        }
        record(hit: true)
        touchOnce(path.path, now: now)
        return data
    }

    /// 223 — the HD HEIC is a single 10-bit Display P3 PQ primary item (no auxiliary gain map).
    /// Completeness is per spec so a truncated HEIC is a miss too.
    public static func payloadLooksComplete(_ data: Data, for key: ThumbKey) -> Bool {
        key.spec == .hd ? looksLikeHEIC(data) : ThumbnailJPEG.looksComplete(data)
    }

    /// `ftyp` at offset 4 with a HEIF/HEIC major brand. Deliberately structural: the primary item
    /// is written by ImageIO in one finalize, so a file that has the header either finalized or was
    /// never created under this name (atomic rename).
    public static func looksLikeHEIC(_ data: Data) -> Bool {
        guard data.count >= 16 else { return false }
        let bytes = [UInt8](data.prefix(16))
        guard bytes[4...7].elementsEqual("ftyp".utf8),
              let brand = String(bytes: bytes[8..<12], encoding: .ascii) else { return false }
        return ["heic", "heix", "heim", "heis", "mif1", "msf1"].contains(brand)
    }

    /// Hot path: file read + JPEG decode. Both happen off the main thread in the app (§1).
    public func image(for key: ThumbKey, now: Date = Date()) -> CGImage? {
        guard let data = data(for: key, now: now) else { return nil }
        return Self.decode(data)
    }

    public static func decode(_ data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    // MARK: write

    /// Write `.tmp` then `rename` — same volume, therefore atomic (§3).
    ///
    /// No `fsync`: derived data, regenerating is cheaper than an I/O barrier. A crash can lose the
    /// file, never a half file: the final name only ever appears after the bytes are all there.
    public func store(_ data: Data, for key: ThumbKey) throws {
        guard ThumbnailCache.payloadLooksComplete(data, for: key) else {
            throw ThumbCacheError.notPayload(url(for: key),
                                             key.spec == .hd ? "an incomplete HEIC" : "a non-JPEG payload")
        }
        let dest = url(for: key)
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)

        // Unique temp name: two workers may race on the same key (single-flight is a service-layer
        // promise, not a cache-layer one); last writer wins and neither sees a torn file.
        let tmp = dest.deletingLastPathComponent()
            .appendingPathComponent(".\(key.digest).tmp-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString.prefix(8))")
        do {
            try data.write(to: tmp, options: [.withoutOverwriting])
        } catch {
            try? fm.removeItem(at: tmp)
            throw ThumbCacheError.writeFailed("\(error)")
        }
        // POSIX rename(2): atomic replace, no window where the name points at nothing.
        if rename(tmp.path, dest.path) != 0 {
            let code = errno
            try? fm.removeItem(at: tmp)
            throw ThumbCacheError.writeFailed("rename \(tmp.lastPathComponent) → \(dest.lastPathComponent) errno \(code)")
        }
        lock.lock()
        counters.writes += 1
        counters.bytesWritten += Int64(data.count)
        lock.unlock()

        // §0: once the faithful rendering exists at this tier, the placeholder is dead weight at
        // *this* tier. Deleting it keeps "placeholder → refined" a one-way transition. HD files have
        // no placeholder sibling (they only exist after a graph render).
        if key.pipeline == .graph && key.spec == .legacy {
            pruneShadowedPreview(for: key)
        }
        // 308: an HD file is one per *photo*, not one per edit. Tag it with its owner and keep the
        // newest file in the content-hash shard (see `retainNewestHDOnly`). The tag comes first: the
        // prune only ever deletes files it can attribute.
        if key.spec.isHDFamily {
            tagOwner(dest.path, contentHash: key.contentHash)
            retainNewestHDOnly(for: key)
        }
    }

    public func store(image: CGImage, for key: ThumbKey, quality: Double = ThumbnailJPEG.quality) throws {
        guard let data = ThumbnailJPEG.encode(image, quality: quality) else {
            throw ThumbCacheError.writeFailed("JPEG encode returned nil")
        }
        try store(data, for: key)
    }

    private func pruneShadowedPreview(for key: ThumbKey) {
        let shadow = ThumbKey.preview(contentHash: key.contentHash, tier: key.tier)
        try? fm.removeItem(at: url(for: shadow))
    }

    // MARK: removal

    /// Drop every file this content hash owns, at every tier and pipeline. Returns how many files
    /// were actually removed.
    ///
    /// Deleting a library entry must not leave its pixels behind: the key is content-addressed, so
    /// nothing else will ever look at them again, and a re-import of the same bytes would then hit a
    /// thumbnail produced by an *edit* the user just deleted. `developJSONs` is the set of documents
    /// whose `graph` recipes may exist on disk (the row's own `develop_json`, plus `{}` for the
    /// neutral baseline); a recipe we are not told about can only be found by a full `trim()` pass.
    ///
    /// Not `fsync`ed and not journalled, like every other write here: the cache is derived data, so
    /// the worst case of a crash mid-removal is one stale file that `trim()` will evict.
    @discardableResult
    public func removeAll(contentHash: String, developJSONs: [String] = ["{}"]) -> Int {
        var removed = 0
        lock.lock(); audit.removeAllCalls += 1; lock.unlock()
        let recipes = developJSONs.isEmpty ? ["{}"] : Array(Set(developJSONs))
        let recipeDigests = recipes.map { ThumbRecipe.recipeDigest(developJSON: $0) }
        var candidatePaths: [String] = []
        for tier in ThumbTier.allCases {
            let previewPath = url(for: .preview(contentHash: contentHash, tier: tier)).path
            candidatePaths.append(previewPath)
            if (try? fm.removeItem(atPath: previewPath)) != nil { removed += 1 }
            for digest in recipeDigests {
                // Same fields as `ThumbKey.graph`, with `recipeDigest` computed once per JSON above.
                let key = ThumbKey(contentHash: contentHash, tier: tier, pipeline: .graph,
                                   recipeDigest: digest)
                let path = url(for: key).path
                candidatePaths.append(path)
                if (try? fm.removeItem(atPath: path)) != nil { removed += 1 }
            }
        }
        // 218 — the HD file is one per known document recipe, not per tier. Undo's older keys are
        // deliberately not enumerable here: they are LRU fodder, exactly like every superseded edit.
        var documents: [EditModel] = [.neutral]
        for json in recipes where json != "{}" {
            if let data = json.data(using: .utf8),
               let decoded = try? JSONDecoder().decode(EditModel.self, from: data) {
                documents.append(decoded)
            }
        }
        for (index, document) in documents.enumerated() {
            // 308 — both families: the 1920 HEIC and the 512 JPEG of every known document.
            let keys: [ThumbKey]
            if index == 0 {
                // Neutral document: reuse the cached per-spec fingerprints instead of re-running
                // the 20-stage material for the same document every time.
                keys = [
                    ThumbKey(contentHash: contentHash, tier: .t2048, pipeline: .graph,
                             recipeDigest: ThumbRecipe.placeholderDigest, spec: .hd,
                             editFingerprint: ThumbRecipe.neutralEditFingerprint),
                    ThumbKey(contentHash: contentHash, tier: .t2048, pipeline: .graph,
                             recipeDigest: ThumbRecipe.placeholderDigest, spec: .hdJPEG,
                             editFingerprint: ThumbRecipe.neutralHDJPEGFingerprint),
                ]
            } else {
                keys = [ThumbKey.hd(contentHash: contentHash, document: document),
                        ThumbKey.hdJPEG(contentHash: contentHash, document: document)]
            }
            for key in keys {
                let path = url(for: key).path
                candidatePaths.append(path)
                if (try? fm.removeItem(atPath: path)) != nil { removed += 1 }
            }
        }
        // 308 — and every *other* HD file this photo owns: one content-hash shard is one directory, so
        // "deleted the library entry, its pixels are gone" is now a scan of one directory instead of a
        // guess at the documents an undo stack may have left behind. Both extensions are scanned:
        // `.heic` and `.jpg` are two families of the same photo.
        let hdShard = root
            .appendingPathComponent(ThumbNamespace.hd, isDirectory: true)
            .appendingPathComponent(String(contentHash.prefix(2)), isDirectory: true)
            .appendingPathComponent(String(contentHash.dropFirst(2).prefix(2)), isDirectory: true)
        for name in (try? fm.contentsOfDirectory(atPath: hdShard.path)) ?? []
        where name.hasSuffix(".heic") || name.hasSuffix(".jpg") {
            let path = hdShard.appendingPathComponent(name).path
            guard Self.hdOwner(ofFileAt: path) == contentHash else { continue }
            candidatePaths.append(path)
            if (try? fm.removeItem(atPath: path)) != nil { removed += 1 }
        }
        lock.lock()
        for path in candidatePaths { touched.remove(path) }
        lock.unlock()
        if removed > 0 {
            lock.lock(); audit.deletedByRemoveAll[contentHash, default: 0] += removed; lock.unlock()
        }
        return removed
    }

    // MARK: LRU

    /// Mark a hit as recently used. Once per key per process: hits are read-only in the common
    /// case, and an mtime write per grid scroll would cost more than the read it decorates.
    private func touchOnce(_ path: String, now: Date) {
        lock.lock()
        let first = touched.insert(path).inserted
        lock.unlock()
        guard first else { return }
        try? fm.setAttributes([.modificationDate: now], ofItemAtPath: path)
    }

    /// Existence check that does **not** count as a hit (used by prefetch / policy probes).
    public func peek(_ key: ThumbKey) -> Bool { fm.fileExists(atPath: url(for: key).path) }

    /// Everything currently on disk: (url, bytes, mtime).
    public func inventory() -> [(url: URL, bytes: Int64, modified: Date)] {
        guard let en = fm.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                                     options: [.skipsHiddenFiles]) else { return [] }
        var out: [(url: URL, bytes: Int64, modified: Date)] = []
        for case let u as URL in en where Self.isThumbPayload(u.pathExtension) {
            let v = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            out.append((url: u, bytes: Int64(v?.fileSize ?? 0),
                        modified: v?.contentModificationDate ?? .distantPast))
        }
        return out.sorted { $0.modified < $1.modified }
    }

    private static func isThumbPayload(_ ext: String) -> Bool {
        let e = ext.lowercased()
        return e == "jpg" || e == "heic"
    }

    /// 754 — one walk over the cache tree for both of `trim`'s questions: the payload list
    /// (exactly what `inventory()` returns) and the stale `.tmp-…` leftovers `cleanTempFiles` would
    /// delete. Hidden entries cannot be skipped during the walk because the writer's temp names
    /// start with `.`; they are filtered out of the payload list by relative path segment instead.
    private func scan(now: Date) -> (items: [(url: URL, bytes: Int64, modified: Date)], temps: [URL]) {
        let keySet: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        let keyList = Array(keySet)
        var stack: [(url: URL, hidden: Bool)] = [(root, false)]
        var items: [(url: URL, bytes: Int64, modified: Date)] = []
        var temps: [URL] = []
        while let dir = stack.popLast() {
            let children = (try? fm.contentsOfDirectory(at: dir.url,
                                                        includingPropertiesForKeys: keyList,
                                                        options: [])) ?? []
            for u in children {
                let name = u.lastPathComponent
                let hidden = dir.hidden || name.hasPrefix(".")
                let v = try? u.resourceValues(forKeys: keySet)
                let isDir = v?.isDirectory ?? false
                if !hidden && Self.isThumbPayload(u.pathExtension) {
                    items.append((url: u, bytes: Int64(v?.fileSize ?? 0),
                                  modified: v?.contentModificationDate ?? .distantPast))
                }
                if isDir {
                    stack.append((u, hidden))
                } else if name.contains(".tmp-") {
                    let mtime = v?.contentModificationDate ?? .distantPast
                    if now.timeIntervalSince(mtime) > 3600 { temps.append(u) }
                }
            }
        }
        return (items.sorted { $0.modified < $1.modified }, temps)
    }

    private func removeTempFiles(_ temps: [URL], report: inout TrimReport) {
        for url in temps where (try? fm.removeItem(at: url)) != nil {
            report.tempFiles += 1
        }
    }

    public func totalBytes() -> Int64 { inventory().reduce(0) { $0 + $1.bytes } }

    /// 424 — reclaim the `hd` files whose key this build can no longer name.
    ///
    /// `knownKeys` is the set of keys this build can still produce (typically `ThumbKey.hdJPEG` for
    /// every document of every asset the catalog still holds). Every `hd` payload whose digest is not
    /// in that set is deleted: unreachable by construction, so no read can ever hit it again.
    ///
    /// Deliberately **not** `trim(knownKeys:)`: there the array is a *whitelist for the two cheaper
    /// LRU rules* ("these digests I can explain"), files outside it are skipped, and the whole pass
    /// returns early unless the directory is over budget. Here membership is the criterion itself and
    /// the budget does not apply — an orphan is dead weight at 146 MB exactly as it is at 2 GB.
    ///
    /// Since 680 the production caller is `photonsctl cache sweep <pkg> [--json]`, which builds
    /// `knownKeys` from every asset and document in the library (`ThumbKey.hdJPEG` + `ThumbKey.hd`).
    /// It is deliberately not invoked automatically on library open: computing the reachable set
    /// requires decoding every asset's develop, so its cost grows linearly with library size.
    @discardableResult
    public func sweepUnreachable(knownKeys: [ThumbKey]) -> Int {
        let reachable = Set(knownKeys.map(\.digest))
        let hdRoot = root.appendingPathComponent(ThumbNamespace.hd, isDirectory: true)
        guard let en = fm.enumerator(at: hdRoot, includingPropertiesForKeys: [.isDirectoryKey],
                                     options: [.skipsHiddenFiles]) else { return 0 }
        // Collect first, delete after: mutating the directory mid-enumeration is undefined behaviour
        // for `FileManager` on some volumes.
        var orphans: [URL] = []
        for case let url as URL in en where Self.isThumbPayload(url.pathExtension) {
            let digest = url.deletingPathExtension().lastPathComponent
            if !reachable.contains(digest) { orphans.append(url) }
        }
        var removed = 0
        for url in orphans where (try? fm.removeItem(at: url)) != nil { removed += 1 }
        return removed
    }

    /// Evict until the directory fits the budget.
    ///
    /// Order (§3): ① previews that already have a `graph` counterpart at the same tier;
    /// ② `t2048`/`t4096` untouched for `staleAfter`; ③ everything else, oldest `mtime` first.
    /// Files inside `protectWindow` are never touched by any pass.
    ///
    /// `knownKeys` is how ① and ② are possible at all: a file name is the digest of
    /// `<contentHash>|<tier>|<pipeline>|<recipe>`, so neither tier nor pipeline can be recovered
    /// from the path — the owner of the catalog has to say which keys it believes exist. Two
    /// consequences worth stating: matching is by **file name digest**, never by path string (the
    /// same file answers to `/var/…` and `/private/var/…`); and a `graph` key needs the asset's
    /// real `develop_json`, because `{}` is only one of the recipes that may exist (A→B→A leaves
    /// two). Without `knownKeys` the cache still does a correct global LRU — it just cannot apply
    /// the two cheaper rules first.
    @discardableResult
    public func trim(now: Date = Date(), knownKeys: [ThumbKey] = []) -> TrimReport {
        var report = TrimReport()
        lock.lock(); audit.trimCalls += 1; lock.unlock()
        var trimmedOwners: [String: Int] = [:]
        let scanned = scan(now: now)
        let items = scanned.items
        report.totalBefore = items.reduce(0) { $0 + $1.bytes }

        var keyOf: [String: ThumbKey] = [:]
        for key in knownKeys { keyOf[key.digest] = key }
        let present = Set(items.map { $0.url.deletingPathExtension().lastPathComponent })
        // `hash|tier` pairs that already have a graph rendering on disk. A set, not a scan: this
        // sweep runs over 50k files and a nested loop would make it O(n²).
        var graphPresent: Set<String> = []
        for key in knownKeys where key.pipeline == .graph && present.contains(key.digest) {
            graphPresent.insert("\(key.contentHash)|\(key.tier.rawValue)")
        }

        guard report.totalBefore > policy.budgetBytes
                || (policy.maxFiles > 0 && items.count > policy.maxFiles) else {
            report.totalAfter = report.totalBefore
            removeTempFiles(scanned.temps, report: &report)
            return report
        }

        var remaining = report.totalBefore
        var removed: Set<String> = []
        var remainingCount = items.count

        /// One eviction attempt. Returns the bytes freed (0 = refused), and mutates no `report`
        /// state: passing `&report.field` into a closure that also captures `report` is an
        /// overlapping exclusive access, which traps at runtime.
        func evict(_ item: (url: URL, bytes: Int64, modified: Date)) -> Int64 {
            guard remaining > policy.budgetBytes
                    || (policy.maxFiles > 0 && remainingCount > policy.maxFiles) else { return 0 }
            guard now.timeIntervalSince(item.modified) >= policy.protectWindow else { return 0 }
            guard !removed.contains(item.url.path) else { return 0 }
            // 363 — who owned it, read *before* the file goes: the audit's whole point is that a
            // bulk door cannot be blamed for (or hide) another photo's pixels.
            let owner = ThumbnailCache.hdOwner(ofFileAt: item.url.path)
            guard (try? fm.removeItem(at: item.url)) != nil else { return 0 }
            if let owner { trimmedOwners[owner, default: 0] += 1 }
            removed.insert(item.url.path)
            remaining -= item.bytes
            remainingCount -= 1
            return item.bytes
        }

        func overBudget() -> Bool {
            remaining > policy.budgetBytes || (policy.maxFiles > 0 && remainingCount > policy.maxFiles)
        }

        // ① a placeholder whose faithful rendering exists at the same tier. `store(graph:)` deletes
        // it immediately in the common case; this catches what older runs and cancelled writes left.
        for item in items {
            let digest = item.url.deletingPathExtension().lastPathComponent
            guard let key = keyOf[digest], key.pipeline == .preview else { continue }
            // Any recipe for that (content, tier) makes the placeholder redundant.
            if graphPresent.contains("\(key.contentHash)|\(key.tier.rawValue)") {
                let freed = evict(item)
                if freed > 0 { report.shadowedPreviews += 1; report.evicted += 1; report.freedBytes += freed }
            }
        }

        // ② big tiers gone stale.
        for item in items where overBudget() {
            let digest = item.url.deletingPathExtension().lastPathComponent
            guard let key = keyOf[digest], key.tier.rank >= ThumbTier.t2048.rank else { continue }
            guard now.timeIntervalSince(item.modified) > policy.staleAfter else { continue }
            let freed = evict(item)
            if freed > 0 { report.staleLarge += 1; report.evicted += 1; report.freedBytes += freed }
        }

        // ③ global LRU (items are already mtime-ascending). This is also the pass that enforces the
        // 218 file-count ceiling once the byte ceiling is already satisfied.
        for item in items where overBudget() {
            let freed = evict(item)
            if freed > 0 { report.lru += 1; report.evicted += 1; report.freedBytes += freed }
        }

        removeTempFiles(scanned.temps, report: &report)
        report.totalAfter = remaining
        lock.lock()
        counters.evicted += report.evicted
        for (owner, count) in trimmedOwners { audit.deletedByTrim[owner, default: 0] += count }
        lock.unlock()
        return report
    }

    // MARK: stats

    public func stats() -> Stats {
        lock.lock(); defer { lock.unlock() }
        return counters
    }

    public func resetStats() {
        lock.lock(); counters = Stats(); touched.removeAll(); lock.unlock()
    }

    private func record(hit: Bool) {
        lock.lock()
        if hit { counters.hits += 1 } else { counters.misses += 1 }
        lock.unlock()
    }

    private func record(miss reason: String) {
        lock.lock()
        counters.misses += 1
        counters.missReasons[reason, default: 0] += 1
        lock.unlock()
    }
}

/// 8-bit sRGB JPEG, quality 0.82 — the one encoding every thumbnail uses (006 §1).
///
/// Lives next to the cache because it *is* the on-disk format: if the encoder changes, every file
/// on disk becomes stale, so the two must be read together. No metadata is carried over — a
/// thumbnail must not smuggle EXIF/GPS (006 §9).
public enum ThumbnailJPEG {
    public static let quality: Double = 0.82

    public static func encode(_ image: CGImage, quality: Double = ThumbnailJPEG.quality) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        let props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
            // Explicit sRGB tag: ImageIO would otherwise copy the source profile across.
            kCGImagePropertyColorModel: kCGImagePropertyColorModelRGB,
        ]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// JPEG completeness: SOI at the head and EOI at the tail. A truncated write fails this, which
    /// is exactly "a half-written file must not be served" (006 §3).
    public static func looksComplete(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let head = [UInt8](data.prefix(2))
        let tail = [UInt8](data.suffix(2))
        return head == [0xFF, 0xD8] && tail == [0xFF, 0xD9]
    }
}

private func ThumbnailJPEGComplete(_ data: Data) -> Bool { ThumbnailJPEG.looksComplete(data) }
