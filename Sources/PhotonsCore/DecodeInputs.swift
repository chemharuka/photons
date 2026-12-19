import Foundation

// MARK: - the two parameter streams (派单 011 A)
//
// A develop document holds two kinds of setting, and they part ways at the decoder:
//
//   · **DecodeInputs** — everything that changes the pixels ImageIO hands back: the decode recipe,
//     the requested decoder version, the scale, and (since 194) the **settled** white balance. A
//     change here means "the buffer itself is a different picture", so it must **develop again**: a
//     new ladder rung, a new `DecodeCacheKey`, a new on-disk buffer. The white balance's other half —
//     the drag — is view state in the loupe and never reaches this struct.
//   · **RenderInputs** — everything the GPU stages do *after* the decode: exposure, contrast,
//     highlights/shadows/whites/blacks, curves, colour, masks, geometry. A change here means "draw
//     the buffer I already have differently", and must **never** develop.
//
// Before this split the app decided between the two by ad-hoc comparisons scattered through the
// loupe and the session (派单 009 was reverted over exactly that: white balance edits reached the
// document but not the decode, and a Kelvin change could be answered with the as-shot buffer). The
// rule is one function now — `EditModel.splitFrom(_:)` — and everything that keys a buffer reads
// `DecodeInputs`, everything that keys a render reads `RenderInputs`.
//
// The one property that must hold byte for byte: **as shot adds nothing.** A document that follows
// the file's own balance produces exactly the identity/cache key that the pre-006 code produced, so
// every linear buffer and rung already on disk keeps hitting.

/// Everything that can change the **decoded pixels** — and nothing that cannot.
///
/// `scale` and `recipe` are here rather than in the ladder because they are properties of the
/// development, not of the camera: two rungs of one photo differ in `scale`, and a recipe bump
/// orphans every buffer written by the old recipe.
public struct DecodeInputs: Sendable, Hashable {

    /// The balance this development is baked at, or `.asShot` for the file's own balance.
    ///
    /// 194's settled half: a non-as-shot pair is written into `CIRAWFilter` before the pixels exist, so
    /// two documents that differ only in Kelvin are two different buffers and this field is what names
    /// the second one (`wb=5500K/+0`). `.asShot` appends nothing to any key, which keeps every as-shot
    /// buffer and rung identity on disk hitting exactly as before.
    ///
    /// The drag does **not** come through here: while the hand is moving, the loupe renders the resident
    /// buffer through S1 with an `WhiteBalanceEstimate` gain and no development at all.
    public var whiteBalance: WhiteBalance
    /// 555 — the **resolved spelling** this development names, or `nil` before the first resolution.
    /// Part of the key because a v9 request that silently became v8 is a different buffer.
    ///
    /// This is not the document's policy: `decoderVersionPolicy` below says whether the document is
    /// 自动 or pinned, while this field is the **fact** the key names. §2 of the ticket: document =
    /// 自动, key = 解析结果. A legacy document has no policy key and no resolved result, so this is
    /// still its stored spelling and its key is byte-identical to pre-555.
    public var decoderVersion: String?
    /// 555 — the document's own choice (自动 / 手选 v8 / 手选 v9). Not part of the key: two documents
    /// that differ only here but resolve to the same spelling are the same buffer.
    public var decoderVersionPolicy: DecoderVersionPolicy
    /// 555 — the document's stored hand pick (`EditModel.decoderVersion`), for the resolver. `nil`
    /// for a new automatic document; non-`nil` with no resolved spelling is the pre-555 hand pick.
    public var decoderStoredVersion: String?
    /// 555 — the document's last resolved spelling (`EditModel.resolvedDecoderVersion`). It is what
    /// tells the resolver "this is a new automatic document that has already answered once", as
    /// opposed to the legacy hand pick above.
    public var decoderResolvedVersion: String?
    /// Decode scale (1.0 = full). A rung is a scale, so this belongs to the development.
    public var scale: Double
    /// The fixed decode recipe (`DecodeRecipe.current`). Bumped when the settings change.
    public var recipe: String
    /// 派单 031: the four noise-reduction / detail amounts, assigned to `CIRAWFilter`
    /// (`luminanceNoiseReductionAmount`, `colorNoiseReductionAmount`, `sharpnessAmount`,
    /// `detailAmount`) **before** it produces pixels. Like the white balance they are a property of
    /// the development, not of the render — a detail change is a new buffer, not a new S1 pass.
    /// `.identity` (all four untouched) appends nothing to the key, which is what keeps every document
    /// that has never touched the panel byte-identical to the pre-031 decode.
    public var detail: DetailSettings
    /// 097 / 103: the file's lens-warp recipe (`lens=ours:…`, `lens=apple`, or
    /// `lens=panasonic:…`), or `nil` for a file without a profile. It is derived from the file, not
    /// from the document, but it belongs to the same stream because it changes which pipeline
    /// corrected the decoded pixels.
    public var lens: String?

    /// The neutral development: the file's own balance, no version request, full scale.
    public static let asShot = DecodeInputs()

    public init(whiteBalance: WhiteBalance = .asShot,
                decoderVersion: String? = nil,
                decoderVersionPolicy: DecoderVersionPolicy = .auto,
                decoderStoredVersion: String? = nil,
                decoderResolvedVersion: String? = nil,
                scale: Double = 1,
                recipe: String = DecodeRecipe.current,
                detail: DetailSettings = .identity,
                lens: String? = nil) {
        self.whiteBalance = whiteBalance
        self.decoderVersion = decoderVersion
        self.decoderVersionPolicy = decoderVersionPolicy
        self.decoderStoredVersion = decoderStoredVersion
        self.decoderResolvedVersion = decoderResolvedVersion
        self.scale = scale
        self.recipe = recipe
        self.detail = detail
        self.lens = lens
    }

    /// The white-balance component of a decode key — `wb=5500K/+0` — or `nil` for as shot.
    ///
    /// `nil`, not an empty string: as shot must append **nothing at all**, which is what keeps the
    /// pre-006 digest and every pre-009 rung identity byte-identical.
    public var whiteBalanceComponent: String? { whiteBalance.decodeComponent }

    /// The detail component — `dt=nr·,c30,s·,d·` — or `nil` for an untouched panel.
    public var detailComponent: String? { detail.decodeComponent }

    /// The decoder-model component — `ver=9.dng` — or `nil` when the document asks for nothing.
    ///
    /// The same discipline as the white balance and the four detail amounts, for the same reason and
    /// with the same consequence: **the default appends nothing**, so every rung identity, every
    /// histogram key and every cache key written before this row existed is byte-identical and keeps
    /// hitting. What is new is that a *non*-default version has to appear here at all.
    ///
    /// It did not, and that was the whole of 「选了 v9 画面不动，拖一下滑杆才重算」: the ladder key,
    /// the queue key and `isCurrentPhoto` are all built by `appending(to:)`, so a v9 request landed
    /// in the **same slot** as the resident v8 buffer — the edit frame found "its" rung already
    /// resident, painted the old pixels, and the read-back in the 细节 card kept saying v8. The only
    /// thing that ever moved the picture was an unrelated decode input (a detail slider, which adds
    /// `dt=…`), which is exactly the workaround the user reported. `key` had `ver=` all along; the
    /// identity did not.
    ///
    /// 555: this names the **resolved spelling**, never the policy. A document that has not resolved
    /// yet (a brand-new 自动 document) still spells `auto` — that is the pre-555 literal and keeps its
    /// first key byte-identical — but the moment a resolution exists the key names the fact, so a
    /// macOS upgrade that changes the answer cannot serve the old buffer. The rule's **generation** is
    /// still carried by `DecodeRecipe.current`; the spelling is now carried here as well.
    public var versionComponent: String? { decoderVersion.map { "ver=\($0)" } }

    /// What `key` spells for the version: `9.dng`, or `auto` when the document asks for nothing.
    public var versionSpelling: String {
        decoderVersion ?? "auto"
    }

    /// A stable, order-independent string for this development. Only decode inputs may enter it.
    public var key: String {
        var parts = ["recipe=\(recipe)",
                     "ver=\(versionSpelling)",
                     String(format: "scale=%.4f", scale)]
        if let wb = whiteBalanceComponent { parts.append(wb) }
        if let dt = detailComponent { parts.append(dt) }
        if let lens { parts.append(lens) }
        return parts.joined(separator: ";")
    }

    /// `base` for as shot and an untouched detail panel, `base|ver=…|wb=…|dt=…` otherwise — the one
    /// spelling of a rung identity.
    ///
    /// Used by the loupe's `ladderIdentity` and by the histogram's cache key, so a buffer cannot be
    /// named one way on the way in and another on the way out. The version goes **first** because it
    /// is the coarsest input there is: which decoder produced the buffer, before which balance or
    /// which amount it was asked for.
    public func appending(to base: String) -> String {
        var out = base
        if let ver = versionComponent { out += "|\(ver)" }
        if let wb = whiteBalanceComponent { out += "|\(wb)" }
        if let dt = detailComponent { out += "|\(dt)" }
        if let lens { out += "|\(lens)" }
        return out
    }
}

/// Everything the render graph reads — the document **without** its decode inputs.
///
/// A thin, explicit wrapper rather than "the rest of the struct": equality on this type is the
/// question "would the pixels differ for the same buffer?", and it **does** see temperature/tint —
/// since 143 those are S1 gains on the buffer, so a balance change is a render change.
public struct RenderInputs: Sendable, Equatable {

    /// The document with its decode-only inputs neutralised (detail and decoder version). The white
    /// balance is deliberately kept: it is no longer a decode input.
    public let edit: EditModel

    public init(_ edit: EditModel) {
        var e = edit
        // 194: the white balance is a decode input again for the **settled** frame (the decoder bakes
        // it), but the pair still belongs here: the drag preview is this same document drawn from a
        // buffer that does not carry the pair yet, with an `WhiteBalanceEstimate` gain in S1. Keeping
        // it is what lets "did this change the render?" see a preview tick.
        // 派单 031: the noise-reduction/detail amounts are assigned inside `CIRAWFilter`, so the
        // buffer already carries them. Leaving them here would make "did this change the render?"
        // answer yes for a change the render cannot see.
        e.detailSettings = .identity
        // The decoder model (v8/v9) is the same kind of fact: it picks *which* decoder produced the
        // buffer, and the buffer already carries the answer. A render-side question must not move.
        e.decoderVersion = nil
        // 555 — the policy and its resolved spelling are decode facts too. Clearing them here keeps
        // "did the render change?" blind to them, exactly like `decoderVersion`; the decode key is
        // where they will enter in Phase 2.
        e.decoderVersionPolicy = .auto
        e.resolvedDecoderVersion = nil
        self.edit = e
    }

    /// A stable text over every stage material, in execution order (mask stages included: a mask is
    /// a render input). `n/a` for the display primaries, because those are a property of the surface,
    /// not of the document.
    ///
    /// 056: S3.5 joins the list only when the document actually has local colour, so a document
    /// without it keeps this key byte for byte — the same discipline the mask stages would need if
    /// they were ever conditional.
    public var key: String {
        let stages = RenderStage.order
            .filter { $0 != .localColor || edit.hasLocalColor }
            .filter { $0 != .hsl || edit.hasHSL }
            // 140: and S3.6b is the seventh. A document without a sampled-and-adjusted point keeps
            // this key byte for byte — `s3.6b-point-colour=point=none` is not a segment any cached
            // render was written against.
            .filter { $0 != .pointColour || edit.hasPointColor }
            // 2026-10-28: S3.7 is the third conditional stage, so a document with no grain keeps this
            // key **byte for byte** — without the filter every existing document's `renderInputs.key`
            // would grow a `s3.7-grain=gamt=0…` segment and miss every cached thumbnail once.
            .filter { $0 != .grain || edit.hasGrain }
            // 2026-10-28 (P0-4): and S3.4 is the fourth. A colour document — including one that still
            // carries mix values from a day it was black-and-white — keeps this key byte for byte:
            // `bw=0;gray=…` is not a key segment any cached render was written against.
            .filter { $0 != .bw || edit.hasBlackAndWhite }
            // 2026-10-28 (P0-6): and S3.8 is the fifth. A document with 纹理/清晰度/去雾 all at 0 keeps
            // this key **byte for byte** — `s3.8-detail-fx=tx=0…` is not a key segment any cached
            // render was written against.
            .filter { $0 != .detailFX || edit.hasDetailFX }
            // 185: and S2.9 (483 moved it out of S3.10) is the seventh. A document at
            // `sharpAmount == 0` keeps this key **byte for byte** — `s2.9-sharpen=sha=0…` is not a
            // key segment any cached render was written against (the 纹理/清晰度 rule, read once more).
            .filter { $0 != .sharpen || edit.hasSharpen }
            // 117: and S1.9 (去雾) is the sixth. Its link lives in the linear chain and must not add a
            // segment to a document that has never touched the slider.
            .filter { $0 != .dehaze || edit.hasDehaze }
        return stages.filter { $0 != .film || edit.hasFilm }
            .map { "\($0.rawValue)=\(edit.keyMaterial($0))" }
            .joined(separator: "|")
    }
}

/// What a document change touched. The answer decides the whole pipeline:
///
///   · `.decode` → new `DecodeInputs` → new rung → `DecodeQueue` development → new pixels;
///   · `.render` → same buffer, new `RenderInputs` → one render, **zero** developments;
///   · `.none`   → nothing moved.
public enum EditSplit: String, Sendable, Equatable {
    case none
    case render
    case decode
}

public extension EditModel {

    /// This document's decode inputs. The **only** place a document says what to develop.
    ///
    /// The document keeps its white balance in `light` (one `Codable` blob, 派单 011 A's last
    /// bullet); this property is the derivation, so there is no second stored copy to drift.
    var decodeInputs: DecodeInputs {
        // 194 — two-stage white balance. The document's pair is a **decoder** input again: the drag
        // runs on an S1 gain (`WhiteBalanceEstimate`, no development), and the moment the hand lets go
        // the value is written here so the frame that settles is the colour engine's own answer. A
        // `nil` pair still spells `.asShot`, and `.asShot` appends **nothing** to any key — the as-shot
        // identity gate is the same string it was before 194.
        DecodeInputs(whiteBalance: WhiteBalance(temperature: light.temperature, tint: light.tint),
                     // §555 — **the key names the resolved spelling, not `auto`.** A new automatic
                     // document stores its last answer in `resolvedDecoderVersion`; a hand pick lives
                     // in `decoderVersion`; a pre-555 document has only the latter and keeps its key
                     // byte for byte. The policy and the two stored fields ride along for the decode
                     // resolver but are deliberately absent from `key`.
                     // A stored spelling is always the user's hand pick — a pre-555 document (no
                     // resolved result) or a document that picked after a result was recorded. A new
                     // 自动 document stores **no** spelling, so its key names the resolved result.
                     // This order is what keeps 「手选拼写在任何设置下都不变」.
                     decoderVersion: decoderVersion ?? resolvedDecoderVersion,
                     decoderVersionPolicy: decoderVersionPolicy,
                     decoderStoredVersion: decoderVersion,
                     decoderResolvedVersion: resolvedDecoderVersion,
                     scale: 1,
                     recipe: DecodeRecipe.current,
                     detail: detailSettings)
    }

    /// The stable decode key: changes **iff** the decoded pixels would change.
    ///
    /// As shot documents all produce the same key (`recipe=…;ver=auto;scale=1.0000`), which is what
    /// makes "the as-shot key never moved" checkable in one string.
    var decodeKey: String { decodeInputs.key }

    /// The render half of the same document.
    var renderInputs: RenderInputs { RenderInputs(self) }

    /// Would these two documents have to develop different buffers?
    func decodesDifferently(from old: EditModel) -> Bool {
        decodeInputs != old.decodeInputs
    }

    /// The one decision function: decode, render, or nothing.
    ///
    /// A white-balance change is `.decode` since 194: the settled value is baked by `CIRAWFilter`, so a
    /// different pair is a different buffer (`wb=…` in the key). The **drag** never comes through here —
    /// it is view state (`LoupeController`'s preview), rendered with an S1 gain on the buffer already
    /// resident, so a live gesture still costs one render and no development.
    func splitFrom(_ old: EditModel) -> EditSplit {
        if decodesDifferently(from: old) { return .decode }
        if renderInputs != old.renderInputs { return .render }
        return .none
    }
}
