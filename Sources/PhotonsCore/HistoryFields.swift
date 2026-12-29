import PhotonsLocalization
import Foundation

// MARK: - 077: field-level history diff
//
// `HistoryDirty.swift` answers **"which panel needs recomputing"** with seven group bools (D10). That
// is the cache's question, and it is deliberately coarse: one bool per panel, never one per
// parameter.
//
// The history *panel* asks a different question — "which number did this step move, from what to
// what" — and a group bool cannot answer it ("Light changed" is not a history row a user can read).
// So this file adds a second, finer diff. The two never replace each other:
//
//   · group level → `changedStages` / cache keys (untouched by this file)
//   · field level → a history row's text, its delete rule, and its merge class
//
// The resolution is a **string identity**, not an enum case, because the interesting parameters are
// of dynamic length: `curve.white[3].y` and `masks.m-1.feather` cannot be spelled as enum cases.
// The same string is three things at once — display key, merge class (minus the trailing axis) and
// the identity `deletable(at:)` intersects — which is why there is exactly one spelling per field.

/// One parameter, identified by the path a document uses for it.
///
/// ```
///   light.exposure          curve.white[3].y        masks.m-1.feather
///   geometry.crop.width     color.bands[2].hue      document.processVersion
/// ```
public struct EditField: Hashable, Codable, Sendable {
    /// The path. Stable across processes and across a save/load round-trip: it is written into the
    /// history envelope and is what `deletable(at:)` compares.
    public let key: String
    /// The panel this field belongs to — the same `RenderGroup` the cache uses, so a row can be
    /// coloured/named by the group without a second table.
    public let group: RenderGroup

    public init(key: String, group: RenderGroup) {
        self.key = key
        self.group = group
    }

    /// A structural field: a count or an order, not a slider. Printed without a `+` sign
    /// (「点数 2 → 3」, not 「+2 → +3」).
    public var isStructural: Bool {
        key.hasSuffix(".count") || key == "masks.order" || key.hasSuffix(".components")
    }

    /// The human name, in the panel's own wording (「曝光」「对比」「白[3].y」).
    ///
    /// Derived from `key`, never stored: one spelling, one table (`EditHistory.parameterName`). A key
    /// this table does not know still reads as itself — a row must never print an empty name because
    /// somebody added a parameter and forgot the table.
    public var displayName: String { EditHistory.parameterName(for: key) }

    /// The **gesture class**: the field with its trailing axis dropped.
    ///
    /// `curve.white[3].x` and `curve.white[3].y` are one class, because dragging a curve point moves
    /// both at once and the user means "one drag" — two classes would put two rows in the timeline
    /// for one gesture. `light.exposure` is its own class, so exposure and contrast never merge.
    public var gestureClass: String {
        // 2026-10-28 (P0 色彩分级): **a wheel is one gesture.** `colorGrading.shadows.hue` and
        // `colorGrading.shadows.saturation` are one class, because the acceptance is 「每轮一行，拖动
        // 合并」: dragging a wheel's 色相 and then its 饱和 is still one look being dialled in, and two
        // rows would make ⌘Z take back half a gesture. The wheel's *name* is the class — a different
        // wheel (阴影 → 高光) is a different gesture and breaks the run, exactly as `exposure,
        // contrast, exposure` does.
        if key.hasPrefix("colorGrading.") {
            let parts = key.dropFirst("colorGrading.".count).split(separator: ".")
            return "colorGrading." + (parts.first.map(String.init) ?? "")
        }
        guard let close = key.lastIndex(of: "]"), key[key.startIndex..<close].contains("[") else {
            return key
        }
        return String(key[key.startIndex...close])
    }
}

/// A field's value, in the shape a history row prints.
public enum FieldValue: Equatable, Codable, Sendable {
    case number(Double)
    /// A value that can be absent, where absent is a *state* rather than a number — the white
    /// balance's `nil` = "follow the file" (派单 006). Never printed as `0`.
    case optionalNumber(Double?)
    case flag(Bool)
    case text(String)

    /// `0 → +1.2`, `开`, `原照`, `未定`. Two decimals at most, trailing zeros trimmed, `+` for
    /// positives (the panel's own sign convention), and **POSIX** formatting so a locale with `,`
    /// as the decimal separator cannot make a history row disagree with the slider.
    public var display: String { display(structural: false) }

    /// `structural` drops the sign: a count of points is not a deflection (see `EditField.isStructural`).
    public func display(structural: Bool) -> String {
        switch self {
        case .number(let v): return FieldValue.decimal(v, signed: !structural)
        case .optionalNumber(let v):
            return v.map { FieldValue.decimal($0, signed: !structural) } ?? Loc.t("原照")
        case .flag(let v): return v ? Loc.t("开") : Loc.t("关")
        case .text(let v): return v.isEmpty ? "—" : v
        }
    }

    /// A number as the panel prints it: up to two decimals, trailing zeros trimmed, `+` on values of
    /// magnitude 1 and up (a slider at +1.2 reads `+1.2`; a mask feather of 0.1 does not need a sign
    /// in front of it).
    static func decimal(_ value: Double, signed: Bool = true) -> String {
        guard value.isFinite else { return String(format: "%.2f", locale: FieldValue.posix, value) }
        let rounded = (value * 100).rounded() / 100
        var text = String(format: "%.2f", locale: FieldValue.posix, rounded)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        if text == "-0" { text = "0" }
        if signed, rounded >= 1, !text.hasPrefix("+") { text = "+" + text }
        return text
    }

    private static let posix = Locale(identifier: "en_US_POSIX")
}

/// One parameter's move, as one history row shows it.
public struct FieldChange: Equatable, Codable, Sendable {
    public let field: EditField
    public let from: FieldValue
    public let to: FieldValue

    public init(field: EditField, from: FieldValue, to: FieldValue) {
        self.field = field
        self.from = from
        self.to = to
    }

    /// `曝光 0 → +1.2` — the row's text. One wording, shared by the panel, the CLI and the tests.
    public var summary: String {
        if field.key == "film.stock", case .text(let a) = from, case .text(let b) = to {
            func label(_ raw: String) -> String {
                FilmStock(rawValue: raw)?.displayName ?? Loc.t("无")
            }
            return "\(field.displayName) \(label(a)) → \(label(b))"
        }
        if field.key == "film.format", case .text(let a) = from, case .text(let b) = to {
            func label(_ raw: String) -> String {
                (FilmFormat(rawValue: raw) ?? .film135).displayName
            }
            return "\(field.displayName) \(label(a)) → \(label(b))"
        }
        let structural = field.isStructural
        return "\(field.displayName) \(from.display(structural: structural)) → "
            + "\(to.display(structural: structural))"
    }
}

// MARK: - the diff

extension EditHistory {

    /// Every parameter that differs between two documents, in a **fixed** order.
    ///
    /// Fixed order matters twice: two rows can be compared literally (`Equatable`, "其余行逐字不变")
    /// and a merged row's re-computed diff cannot shuffle. The traversal mirrors `EditModel`'s own
    /// declaration order (geometry → light → curve → color → detail → detailSettings → decoder →
    /// effects → optics → masks), so reading the struct and reading the list agree.
    ///
    /// Tolerance is `dirtyTolerance` (1e-6), the *same* window the cache uses: the history must not
    /// claim a step the renderer would call a no-op, nor call a real change "nothing".
    public static func changedFields(between before: EditModel, and after: EditModel) -> [FieldChange] {
        var out: [FieldChange] = []
        func add(_ key: String, _ group: RenderGroup, _ from: FieldValue, _ to: FieldValue) {
            guard from != to else { return }
            out.append(FieldChange(field: EditField(key: key, group: group), from: from, to: to))
        }
        func num(_ key: String, _ group: RenderGroup, _ a: Double, _ b: Double) {
            guard !EditParameters.areEqual(a, b) else { return }
            add(key, group, .number(a), .number(b))
        }
        func opt(_ key: String, _ group: RenderGroup, _ a: Double?, _ b: Double?) {
            guard !EditParameters.areEqual(a, b) else { return }
            add(key, group, .optionalNumber(a), .optionalNumber(b))
        }
        func flag(_ key: String, _ group: RenderGroup, _ a: Bool, _ b: Bool) {
            guard a != b else { return }
            add(key, group, .flag(a), .flag(b))
        }

        // A version bump changes what every number *means*: one row, not fifty (D9).
        if before.schemaVersion != after.schemaVersion {
            add("document.schemaVersion", .light,
                .number(Double(before.schemaVersion)), .number(Double(after.schemaVersion)))
        }
        if before.processVersion != after.processVersion {
            add("document.processVersion", .light,
                .number(Double(before.processVersion)), .number(Double(after.processVersion)))
        }

        // S0 — geometry.
        num("geometry.crop.x", .geometry, before.geometry.crop.x, after.geometry.crop.x)
        num("geometry.crop.y", .geometry, before.geometry.crop.y, after.geometry.crop.y)
        num("geometry.crop.width", .geometry, before.geometry.crop.width, after.geometry.crop.width)
        num("geometry.crop.height", .geometry, before.geometry.crop.height, after.geometry.crop.height)
        num("geometry.rotationDegrees", .geometry,
            before.geometry.rotationDegrees, after.geometry.rotationDegrees)
        flag("geometry.flipHorizontal", .geometry,
             before.geometry.flipHorizontal, after.geometry.flipHorizontal)
        flag("geometry.flipVertical", .geometry,
             before.geometry.flipVertical, after.geometry.flipVertical)
        // 183: 透视 — 0 is identity, so an untouched pair adds no row (`num` skips equal values).
        num("geometry.perspectiveVertical", .geometry,
            before.geometry.perspectiveVertical, after.geometry.perspectiveVertical)
        num("geometry.perspectiveHorizontal", .geometry,
            before.geometry.perspectiveHorizontal, after.geometry.perspectiveHorizontal)
        // 407: 切变 — same rule, and the same group, so its row is 「透视」's neighbour in the timeline.
        num("geometry.perspectiveShear", .geometry,
            before.geometry.perspectiveShear, after.geometry.perspectiveShear)
        // 408: 宽高比 — same rule and the same group; 1.0 is identity, so `num` writes no row for an
        // untouched document.
        num("geometry.perspectiveAspect", .geometry,
            before.geometry.perspectiveAspect, after.geometry.perspectiveAspect)
        // 2026-10-28 (P0-10): the 90° turn is a number, not a flag — "旋转 90° ×2" is a step a user
        // wants to see named, and the history row reads its label from here.
        if before.geometry.quarterTurns != after.geometry.quarterTurns {
            add("geometry.quarterTurns", .geometry,
                .number(Double(before.geometry.quarterTurns)),
                .number(Double(after.geometry.quarterTurns)))
        }
        if before.geometry.aspectLock != after.geometry.aspectLock {
            add("geometry.aspectLock", .geometry,
                .text(before.geometry.aspectLock.code), .text(after.geometry.aspectLock.code))
        }

        // S1 / S2 — the Light panel.
        num("light.exposure", .light, before.light.exposure, after.light.exposure)
        num("light.contrast", .light, before.light.contrast, after.light.contrast)
        num("light.highlights", .light, before.light.highlights, after.light.highlights)
        // 267 — 中间调 is S2's third window (085), between 高光 and 阴影 in the card. It used to be
        // stored, rendered and **not** reported: a 中间调 drag produced no history row at all.
        num("light.midtones", .light, before.light.midtones, after.light.midtones)
        num("light.shadows", .light, before.light.shadows, after.light.shadows)
        num("light.whites", .light, before.light.whites, after.light.whites)
        num("light.blacks", .light, before.light.blacks, after.light.blacks)
        opt("light.temperature", .light, before.light.temperature, after.light.temperature)
        opt("light.tint", .light, before.light.tint, after.light.tint)
        num("light.highlightRecovery", .light,
            before.light.highlightRecovery, after.light.highlightRecovery)
        num("light.blackOffset", .light, before.light.blackOffset, after.light.blackOffset)

        // Keep stable identifiers in persisted history so switching languages cannot affect undo.
        add("film.stock", .color, .text(before.film.stock?.rawValue ?? ""),
            .text(after.film.stock?.rawValue ?? ""))
        num("film.exposure", .color, before.film.exposure, after.film.exposure)
        flag("film.mtf", .color, before.film.mtf, after.film.mtf)
        flag("film.grain", .color, before.film.grain, after.film.grain)
        add("film.format", .color, .text(before.film.format.rawValue), .text(after.film.format.rawValue))

        // S1.7 — the curve. Structure first: a point added or removed is one row ("点数 2 → 3"),
        // not a coordinate that happens to land where the new point is.
        let curveLists: [(String, [CurvePoint], [CurvePoint])] = [
            ("white", before.curve.white, after.curve.white),
            ("red", before.curve.red, after.curve.red),
            ("green", before.curve.green, after.curve.green),
            ("blue", before.curve.blue, after.curve.blue),
        ]
        for (list, old, new) in curveLists {
            if old.count != new.count {
                add("curve.\(list).count", .curve,
                    .number(Double(old.count)), .number(Double(new.count)))
                continue
            }
            for i in old.indices {
                num("curve.\(list)[\(i)].x", .curve, old[i].x, new[i].x)
                num("curve.\(list)[\(i)].y", .curve, old[i].y, new[i].y)
            }
        }

        // S3 — Color.
        num("color.vibrance", .color, before.color.vibrance, after.color.vibrance)
        num("color.saturation", .color, before.color.saturation, after.color.saturation)
        let bandsBefore = ColorGroup.normalize(before.color.bands)
        let bandsAfter = ColorGroup.normalize(after.color.bands)
        for i in 0..<ColorGroup.bandCount {
            num("color.bands[\(i)].hue", .color, bandsBefore[i].hue, bandsAfter[i].hue)
            num("color.bands[\(i)].saturation", .color,
                bandsBefore[i].saturation, bandsAfter[i].saturation)
            num("color.bands[\(i)].luminance", .color,
                bandsBefore[i].luminance, bandsAfter[i].luminance)
            // 2026-10-28 (P0-4): 黑白混合 — the same eight bands, a fourth number per band. It sits
            // directly under the three it shares a row group with, so a history line reads the band's
            // four values in panel order.
            num("color.bands[\(i)].mix", .color, bandsBefore[i].mix, bandsAfter[i].mix)
        }
        // 267 — the ninth HSL selector (「全局」, band 8 in the card): one triplet applied on top of
        // every band. It sits immediately after the eight-band loop because that is where the card
        // draws it; a drag here used to commit nothing (no row, no ⌘Z).
        num("color.global.hue", .color, before.color.global.hue, after.color.global.hue)
        num("color.global.saturation", .color,
            before.color.global.saturation, after.color.global.saturation)
        num("color.global.luminance", .color,
            before.color.global.luminance, after.color.global.luminance)
        // The 黑白 switch itself: a structural flag, so the row says 「黑白 关 → 开」 rather than a
        // number (`FieldValue.flag`, the same shape `light.lensCorrections` uses).
        flag("color.blackAndWhite", .color, before.color.blackAndWhite, after.color.blackAndWhite)

        // 140/158 — 点颜色: every swatch's sample, window and three adjustments, in array order.
        // `active` is deliberately absent: switching the card's selected swatch moves no pixel and is
        // not an edit row. An absent list reads as no swatches.
        let pointsBefore = before.color.point?.swatches ?? []
        let pointsAfter = after.color.point?.swatches ?? []
        if !pointsBefore.isEmpty || !pointsAfter.isEmpty {
            let count = max(pointsBefore.count, pointsAfter.count)
            let missing = PointColor()
            for i in 0..<count {
                let p0 = pointsBefore.indices.contains(i) ? pointsBefore[i] : missing
                let p1 = pointsAfter.indices.contains(i) ? pointsAfter[i] : missing
                let prefix = "color.point[\(i)]"
                num("\(prefix).sampleY", .color, p0.sampleY, p1.sampleY)
                num("\(prefix).sampleU", .color, p0.sampleU, p1.sampleU)
                num("\(prefix).sampleV", .color, p0.sampleV, p1.sampleV)
                num("\(prefix).range", .color, p0.range, p1.range)
                num("\(prefix).feather", .color, p0.feather, p1.feather)
                num("\(prefix).hue", .color, p0.hue, p1.hue)
                num("\(prefix).saturation", .color, p0.saturation, p1.saturation)
                num("\(prefix).luminance", .color, p0.luminance, p1.luminance)
            }
        }

        // 2026-10-28 (P0 色彩分级) — S3.8's nine numbers, in panel order: 阴影 → 中间调 → 高光, and
        // 色相 → 饱和 → 亮度 inside each wheel. The order is the card's order, so a row that moved two
        // of them (a reset, a paste) reads the way the card reads.
        let gradeWheels: [(String, GradeWheel, GradeWheel)] = [
            ("shadows", before.colorGrading.shadows, after.colorGrading.shadows),
            ("midtones", before.colorGrading.midtones, after.colorGrading.midtones),
            ("highlights", before.colorGrading.highlights, after.colorGrading.highlights),
        ]
        for (name, old, new) in gradeWheels {
            num("colorGrading.\(name).hue", .colorGrading, old.hue, new.hue)
            num("colorGrading.\(name).saturation", .colorGrading, old.saturation, new.saturation)
            num("colorGrading.\(name).lightness", .colorGrading, old.lightness, new.lightness)
        }

        // Detail — stored (XMP) and decode-side amounts share the group, so they share the rows.
        num("detail.sharpening", .detail, before.detail.sharpening, after.detail.sharpening)
        num("detail.sharpeningRadius", .detail,
            before.detail.sharpeningRadius, after.detail.sharpeningRadius)
        num("detail.noiseLuminance", .detail,
            before.detail.noiseLuminance, after.detail.noiseLuminance)
        num("detail.noiseColor", .detail, before.detail.noiseColor, after.detail.noiseColor)
        flag("detail.lensCorrections", .detail,
             before.detail.lensCorrections, after.detail.lensCorrections)
        opt("detailSettings.luminanceNR", .detail,
            before.detailSettings.luminanceNR, after.detailSettings.luminanceNR)
        opt("detailSettings.colorNR", .detail,
            before.detailSettings.colorNR, after.detailSettings.colorNR)
        opt("detailSettings.sharpness", .detail,
            before.detailSettings.sharpness, after.detailSettings.sharpness)
        opt("detailSettings.detail", .detail,
            before.detailSettings.detail, after.detailSettings.detail)
        // 164 — 去摩尔纹, a fifth decoder amount on the same (开发) card.
        opt("detailSettings.moire", .detail,
            before.detailSettings.moire, after.detailSettings.moire)
        if before.decoderVersion != after.decoderVersion {
            add("decoderVersion", .detail,
                .text(before.decoderVersion ?? Loc.t("默认")), .text(after.decoderVersion ?? Loc.t("默认")))
        }
        // 555 — 自动 vs 手选 is a document state of its own: switching the picker to 自动 writes no
        // spelling, so without this row the change would be invisible in the timeline.
        if before.decoderVersionPolicy != after.decoderVersionPolicy {
            add("decoderVersionPolicy", .detail,
                .text(before.decoderVersionPolicy.rawValue),
                .text(after.decoderVersionPolicy.rawValue))
        }

        // S3 — Effects.
        num("effects.vignetteAmount", .effects,
            before.effects.vignetteAmount, after.effects.vignetteAmount)
        num("effects.vignetteMidpoint", .effects,
            before.effects.vignetteMidpoint, after.effects.vignetteMidpoint)
        num("effects.vignetteFeather", .effects,
            before.effects.vignetteFeather, after.effects.vignetteFeather)
        num("effects.grain", .effects, before.effects.grain, after.effects.grain)
        // 2026-10-28 (P0-6) — S3.8's three numbers, so a 清晰度 drag reads as 「清晰度 +40」 in the
        // history panel rather than as a nameless 效果 row.
        num("effects.texture", .effects, before.effects.texture, after.effects.texture)
        num("effects.clarity", .effects, before.effects.clarity, after.effects.clarity)
        // 164 — S3.9's two denoises, so the history reads 「去噪 +40」.
        num("effects.nonBayerLuminanceNR", .effects,
            before.effects.nonBayerLuminanceNR, after.effects.nonBayerLuminanceNR)
        num("effects.nonBayerColorNR", .effects,
            before.effects.nonBayerColorNR, after.effects.nonBayerColorNR)
        num("effects.dehaze", .effects, before.effects.dehaze, after.effects.dehaze)
        // 185 — S3.10's four numbers, so the history panel reads 「锐化数量 +80」 rather than a
        // nameless 细节 row, and a 半径/细节/蒙版 drag is visible as its own leaf.
        num("sharpen.amount", .effects, before.sharpen.amount, after.sharpen.amount)
        num("sharpen.radius", .effects, before.sharpen.radius, after.sharpen.radius)
        num("sharpen.detail", .effects, before.sharpen.detail, after.sharpen.detail)
        num("sharpen.masking", .effects, before.sharpen.masking, after.sharpen.masking)
        // 2026-10-28 — S3.7's shape and seed. The seed is reported as the integer the kernel
        // hashes, so a row can never claim a change the pixels cannot see.
        num("effects.grainSize", .effects, before.effects.grainSize, after.effects.grainSize)
        num("effects.grainRoughness", .effects, before.effects.grainRoughness, after.effects.grainRoughness)
        if before.effects.grainSeedValue != after.effects.grainSeedValue {
            add("effects.grainSeed", .effects,
                .text("\(before.effects.grainSeedValue)"), .text("\(after.effects.grainSeedValue)"))
        }

        // S0 (029) — lateral CA.
        num("optics.caRed", .geometry, before.optics.caRed, after.optics.caRed)
        num("optics.caBlue", .geometry, before.optics.caBlue, after.optics.caBlue)

        // 267 — 原色校准's seven numbers. Grouped `.light` because there is no `.calibration`
        // `RenderGroup` and the matrix is S1's arithmetic (`changedStages` dirties `.sceneLinear`),
        // which is exactly the stage `.light` feeds. The card's units are the document's (−100…100).
        num("calibration.shadowTint", .light,
            before.calibration.shadowTint, after.calibration.shadowTint)
        num("calibration.redHue", .light, before.calibration.redHue, after.calibration.redHue)
        num("calibration.redSat", .light, before.calibration.redSat, after.calibration.redSat)
        num("calibration.greenHue", .light, before.calibration.greenHue, after.calibration.greenHue)
        num("calibration.greenSat", .light, before.calibration.greenSat, after.calibration.greenSat)
        num("calibration.blueHue", .light, before.calibration.blueHue, after.calibration.blueHue)
        num("calibration.blueSat", .light, before.calibration.blueSat, after.calibration.blueSat)

        // Masks — aligned by id. Array order is *combination* order (§3.3), so a reorder is an edit.
        out.append(contentsOf: maskChanges(before.masks, after.masks))

        // 2026-10-28 (078 P0-1) — 修复画笔. Aligned by id like the masks, and for the same reason: a
        // spot's numbers are per-spot, so the row must read 「修复 1 半径 0.020 → 0.035」 rather than a
        // nameless 修复 change.
        out.append(contentsOf: healChanges(before.healSpots, after.healSpots))

        // `showMaskID` is deliberately absent: it is view state (005e), never a document edit.
        //
        // 267 — the same holds for the two forward-compat carriers: `forwardExtras` and
        // `forwardCompatVersion` are a newer build's unknown fields passed through unchanged (205).
        // Nothing in the graph reads them, so a change to them moves no pixel and must not mint a
        // row; `DiffCoverageTests.whitelist` asserts that silence on purpose (with the reason), so
        // the day one of them becomes a render input that test goes red instead of hiding it.
        return out
    }

    /// The masks half of the diff. Split out because it is the one dynamic, id-keyed part.
    ///
    /// Per-mask fields come first and the structural entries (`masks.order`, added/removed) last, so a
    /// row's two-line summary leads with what the user actually moved (「蒙版 羽化 0 → +0.35」) rather
    /// than with bookkeeping — the order is still fixed, which is what `Equatable` needs.
    static func maskChanges(_ before: [Mask], _ after: [Mask]) -> [FieldChange] {
        var out: [FieldChange] = []
        let beforeIDs = before.map(\.id)
        let afterIDs = after.map(\.id)
        var beforeByID: [String: Mask] = [:]
        for m in before { beforeByID[m.id] = m }
        for m in after {
            let id = m.id
            let key = { (field: String) in "masks.\(id).\(field)" }
            let isNew = beforeByID[id] == nil
            if isNew {
                out.append(FieldChange(field: EditField(key: key("added"), group: .masks),
                                       from: .text(Loc.t("无")), to: .text(Loc.t("有"))))
            }
            // A brand-new mask is compared against `Mask.fallback` — the row then says what the mask
            // *is* (「羽化 0 → +0.35」) instead of only "a mask appeared", which is what the timeline
            // is for. A removed mask is reported below.
            let o = beforeByID[id] ?? Mask.fallback
            func num(_ field: String, _ a: Double, _ b: Double) {
                guard !EditParameters.areEqual(a, b) else { return }
                out.append(FieldChange(field: EditField(key: key(field), group: .masks),
                                       from: .number(a), to: .number(b)))
            }
            func flag(_ field: String, _ a: Bool, _ b: Bool) {
                guard a != b else { return }
                out.append(FieldChange(field: EditField(key: key(field), group: .masks),
                                       from: .flag(a), to: .flag(b)))
            }
            flag("isEnabled", o.isEnabled, m.isEnabled)
            num("opacity", o.opacity, m.opacity)
            flag("invert", o.invert, m.invert)
            num("feather", o.feather, m.feather)
            num("refine", o.refine, m.refine)
            if o.name != m.name {
                out.append(FieldChange(field: EditField(key: key("name"), group: .masks),
                                       from: .text(o.name), to: .text(m.name)))
            }
            if o.components.count != m.components.count {
                out.append(FieldChange(field: EditField(key: key("components"), group: .masks),
                                       from: .number(Double(o.components.count)),
                                       to: .number(Double(m.components.count))))
            } else {
                // 267 — the fields **inside** a component. The count row above says a component
                // appeared or went; these say the one that stayed was edited: its geometry (a brush
                // stroke, a radial's centre/radius, a linear's two lines, a colour/luminance window),
                // its blend arithmetic (`op`: max / a·(1−a) / a·a), its per-component inversion and
                // its edge softness. Without them a canvas drag or a 组合方式 picker wrote a value
                // that produced no history row and could not be undone.
                //
                // `op` and `invert`/`feather` have no slider of their own today (only the mask
                // card's 组合方式 picker writes `op`; presets and scripts can write all three), but
                // they are **render inputs** — `Mask.selectionKey` reads every one of them — so they
                // are diffed like any other parameter, never whitelisted as view state.
                //
                // A shape's value is the kind plus a short hash of `shape.keyString` — the row is
                // for a human ("radialGradient#a1b2c3"). `revert` never parses any of these values:
                // it copies the whole component back from `previous`, so a future component field
                // needs no new branch here.
                for i in o.components.indices {
                    let beforeComponent = o.components[i]
                    let afterComponent = m.components[i]
                    let prefix = "components[\(i)]"
                    if beforeComponent.op != afterComponent.op {
                        out.append(FieldChange(
                            field: EditField(key: key("\(prefix).op"), group: .masks),
                            from: .text(beforeComponent.op.rawValue),
                            to: .text(afterComponent.op.rawValue)))
                    }
                    if beforeComponent.invert != afterComponent.invert {
                        out.append(FieldChange(
                            field: EditField(key: key("\(prefix).invert"), group: .masks),
                            from: .flag(beforeComponent.invert),
                            to: .flag(afterComponent.invert)))
                    }
                    if !EditParameters.areEqual(beforeComponent.feather, afterComponent.feather) {
                        out.append(FieldChange(
                            field: EditField(key: key("\(prefix).feather"), group: .masks),
                            from: .number(beforeComponent.feather),
                            to: .number(afterComponent.feather)))
                    }
                    if beforeComponent.shape != afterComponent.shape {
                        out.append(FieldChange(
                            field: EditField(key: key("\(prefix).shape"), group: .masks),
                            from: .text(shapeToken(beforeComponent.shape)),
                            to: .text(shapeToken(afterComponent.shape))))
                    }
                }
            }
            let adjBefore = o.adjustments
            let adjAfter = m.adjustments
            func adj(_ field: String, _ a: Double, _ b: Double) {
                guard !EditParameters.areEqual(a, b) else { return }
                out.append(FieldChange(field: EditField(key: key("adj.\(field)"), group: .masks),
                                       from: .number(a), to: .number(b)))
            }
            adj("amount", adjBefore.amount, adjAfter.amount)
            adj("exposure", adjBefore.exposure, adjAfter.exposure)
            adj("temperature", adjBefore.temperature, adjAfter.temperature)
            adj("tint", adjBefore.tint, adjAfter.tint)
            adj("contrast", adjBefore.contrast, adjAfter.contrast)
            adj("highlights", adjBefore.highlights, adjAfter.highlights)
            adj("midtones", adjBefore.midtones, adjAfter.midtones)
            adj("shadows", adjBefore.shadows, adjAfter.shadows)
            adj("whites", adjBefore.whites, adjAfter.whites)
            adj("blacks", adjBefore.blacks, adjAfter.blacks)
            adj("hue", adjBefore.hue, adjAfter.hue)
            adj("saturation", adjBefore.saturation, adjAfter.saturation)
            // 181 — 局部纹理 / 锐化. The names were already in `maskFieldNames`, but `maskChanges`
            // never emitted them, so a mask's S3.9 sliders were undo-proof and invisible.
            adj("texture", adjBefore.texture, adjAfter.texture)
            adj("sharpen", adjBefore.sharpen, adjAfter.sharpen)
        }
        let afterIDsSet = Set(afterIDs)
        for o in before where !afterIDsSet.contains(o.id) {
            out.append(FieldChange(field: EditField(key: "masks.\(o.id).removed", group: .masks),
                                   from: .text(Loc.t("有")), to: .text(Loc.t("无"))))
        }
        if beforeIDs != afterIDs {
            // A different set **or** a different order: the stack's own combination order (§3.3) moved.
            out.append(FieldChange(field: EditField(key: "masks.order", group: .masks),
                                   from: .number(Double(beforeIDs.count)),
                                   to: .number(Double(afterIDs.count))))
        }
        return out
    }

    /// 267 — the short, stable token a shape row prints: `radialGradient#3f9a1c`.
    ///
    /// A shape's own `keyString` can be hundreds of characters (a brush stroke's point list), so it
    /// must not go into a row's text. The hash is FNV-1a over that canonical string — process-stable
    /// (unlike `Hashable.hashValue`, which is seeded per run) and dependency-free. The row only needs
    /// to answer "did it move"; `revert` copies the component from the previous snapshot.
    private static func shapeToken(_ shape: MaskShape) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in shape.keyString.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01B3
        }
        return "\(shape.kind)#" + String(format: "%06llx", hash & 0xFFFFFF)
    }

    /// The heal-spot half of the diff — the mask rule, read on a list that has no components.
    ///
    /// A spot is a disk plus a mode: centre (x, y), radius, source offset (x, y), mode, feather,
    /// opacity. The structural entries (`heal.order`, added/removed) come last, so a row's summary
    /// leads with the number the user moved.
    static func healChanges(_ before: [HealSpot], _ after: [HealSpot]) -> [FieldChange] {
        var out: [FieldChange] = []
        let beforeIDs = before.map(\.id)
        let afterIDs = after.map(\.id)
        var beforeByID: [String: HealSpot] = [:]
        for s in before { beforeByID[s.id] = s }
        for s in after {
            let id = s.id
            let key = { (field: String) in "heal.\(id).\(field)" }
            if beforeByID[id] == nil {
                out.append(FieldChange(field: EditField(key: key("added"), group: .heal),
                                       from: .text(Loc.t("无")), to: .text(Loc.t("有"))))
            }
            let o = beforeByID[id]
            func num(_ field: String, _ a: Double, _ b: Double) {
                guard !EditParameters.areEqual(a, b) else { return }
                out.append(FieldChange(field: EditField(key: key(field), group: .heal),
                                       from: .number(a), to: .number(b)))
            }
            // A new spot is measured against the defaults, so the row says what it *is* — the same
            // courtesy `Mask.fallback` pays a new mask.
            let base = o ?? HealSpot(id: id)
            num("center.x", base.center.x, s.center.x)
            num("center.y", base.center.y, s.center.y)
            num("radius", base.radius, s.radius)
            num("source.x", base.sourceOffset.x, s.sourceOffset.x)
            num("source.y", base.sourceOffset.y, s.sourceOffset.y)
            num("feather", base.feather, s.feather)
            num("opacity", base.opacity, s.opacity)
            if base.mode != s.mode {
                out.append(FieldChange(field: EditField(key: key("mode"), group: .heal),
                                       from: .text(base.mode.rawValue), to: .text(s.mode.rawValue)))
            }
            // 267 — 229's 红眼 preset. `kind` is a text row (修复 ↔ 红眼); the two red-gate numbers
            // only exist for a `.redeye` spot. **A `.heal` spot ignores them in equality/hashing**
            // (`HealSpot.==`), so changing them there is not a document change and must not mint a
            // row — the same rule `keyString` follows.
            if base.kind != s.kind {
                out.append(FieldChange(field: EditField(key: key("kind"), group: .heal),
                                       from: .text(base.kind.rawValue),
                                       to: .text(s.kind.rawValue)))
            }
            if s.kind == .redeye {
                num("redThreshold", base.redThreshold, s.redThreshold)
                num("redSoftness", base.redSoftness, s.redSoftness)
            }
        }
        let afterIDsSet = Set(afterIDs)
        for o in before where !afterIDsSet.contains(o.id) {
            out.append(FieldChange(field: EditField(key: "heal.\(o.id).removed", group: .heal),
                                   from: .text(Loc.t("有")), to: .text(Loc.t("无"))))
        }
        if beforeIDs != afterIDs {
            out.append(FieldChange(field: EditField(key: "heal.order", group: .heal),
                                   from: .number(Double(beforeIDs.count)),
                                   to: .number(Double(afterIDs.count))))
        }
        return out
    }

    // MARK: names

    /// Field key → the panel's wording. One table for the whole app; a key that is not in it reads as
    /// itself (never empty), and the structured keys (curve point, HSL band, mask field) are composed
    /// from their parts so a new index needs no table entry.
    public static func parameterName(for key: String) -> String {
        if let exact = parameterNames[key] { return exact }
        if let point = curvePointName(key) { return point }
        if let band = bandName(key) { return band }
        if let point = pointFieldName(key) { return point }
        if let mask = maskFieldName(key) { return mask }
        if let heal = healFieldName(key) { return heal }
        return key
    }

    private static let parameterNames: [String: String] = [
        "document.schemaVersion": Loc.t("文档版本"),
        "document.processVersion": Loc.t("处理版本"),
        "geometry.crop.x": Loc.t("裁切 x"),
        "geometry.crop.y": Loc.t("裁切 y"),
        "geometry.crop.width": Loc.t("裁切 宽"),
        "geometry.crop.height": Loc.t("裁切 高"),
        "geometry.rotationDegrees": Loc.t("角度"),
        "geometry.flipHorizontal": Loc.t("水平翻转"),
        "geometry.flipVertical": Loc.t("垂直翻转"),
        "geometry.perspectiveVertical": Loc.t("透视垂直"),
        "geometry.perspectiveHorizontal": Loc.t("透视水平"),
        "geometry.perspectiveShear": Loc.t("切变"),
        "geometry.perspectiveAspect": Loc.t("宽高比校正"),
        "geometry.quarterTurns": Loc.t("旋转 90°"),
        "geometry.aspectLock": Loc.t("比例"),
        "light.exposure": Loc.t("曝光"),
        "light.contrast": Loc.t("对比"),
        "light.highlights": Loc.t("高光"),
        "light.midtones": Loc.t("中间调"),
        "light.shadows": Loc.t("阴影"),
        "light.whites": Loc.t("白色"),
        "light.blacks": Loc.t("黑色"),
        "light.temperature": Loc.t("色温"),
        "light.tint": Loc.t("色调"),
        "light.highlightRecovery": Loc.t("高光恢复"),
        "light.blackOffset": Loc.t("黑电平微调"),
        "film.stock": Loc.t("胶片预设"),
        "film.exposure": Loc.t("胶片曝光基准"),
        "film.mtf": Loc.t("空间频率模拟"),
        "film.grain": Loc.t("颗粒模拟"),
        "film.format": Loc.t("画幅"),
        "color.vibrance": Loc.t("自然饱和"),
        "color.saturation": Loc.t("饱和"),
        "color.global.hue": Loc.t("HSL[全局] 色相"),
        "color.global.saturation": Loc.t("HSL[全局] 饱和"),
        "color.global.luminance": Loc.t("HSL[全局] 亮度"),
        "color.blackAndWhite": Loc.t("黑白"),
        "color.point.sampleHue": Loc.t("点颜色[采样] 色相"),
        "color.point.sampleChroma": Loc.t("点颜色[采样] 彩度"),
        "color.point.range": Loc.t("点颜色 范围"),
        "color.point.feather": Loc.t("点颜色 过渡"),
        "color.point.hue": Loc.t("点颜色 色相"),
        "color.point.saturation": Loc.t("点颜色 饱和"),
        "color.point.luminance": Loc.t("点颜色 亮度"),
        "colorGrading.shadows.hue": Loc.t("色彩分级[阴影] 色相"),
        "colorGrading.shadows.saturation": Loc.t("色彩分级[阴影] 饱和"),
        "colorGrading.shadows.lightness": Loc.t("色彩分级[阴影] 亮度"),
        "colorGrading.midtones.hue": Loc.t("色彩分级[中间调] 色相"),
        "colorGrading.midtones.saturation": Loc.t("色彩分级[中间调] 饱和"),
        "colorGrading.midtones.lightness": Loc.t("色彩分级[中间调] 亮度"),
        "colorGrading.highlights.hue": Loc.t("色彩分级[高光] 色相"),
        "colorGrading.highlights.saturation": Loc.t("色彩分级[高光] 饱和"),
        "colorGrading.highlights.lightness": Loc.t("色彩分级[高光] 亮度"),
        "detail.sharpening": Loc.t("锐化"),
        "detail.sharpeningRadius": Loc.t("锐化半径"),
        "detail.noiseLuminance": Loc.t("亮度降噪"),
        "detail.noiseColor": Loc.t("色彩降噪"),
        "detail.lensCorrections": Loc.t("镜头校正"),
        "detailSettings.luminanceNR": Loc.t("亮度降噪"),
        "detailSettings.colorNR": Loc.t("色彩降噪"),
        "detailSettings.sharpness": Loc.t("锐度"),
        "detailSettings.detail": Loc.t("细节"),
        "detailSettings.moire": Loc.t("去摩尔纹"),
        "decoderVersion": Loc.t("解码版本"),
        "decoderVersionPolicy": Loc.t("解码版本策略"),
        "effects.vignetteAmount": Loc.t("暗角"),
        "effects.vignetteMidpoint": Loc.t("暗角中点"),
        "effects.vignetteFeather": Loc.t("暗角羽化"),
        "effects.grain": Loc.t("颗粒数量"),
        "effects.grainSize": Loc.t("颗粒大小"),
        "effects.grainRoughness": Loc.t("颗粒粗糙度"),
        "effects.grainSeed": Loc.t("颗粒种子"),
        "effects.texture": Loc.t("纹理"),
        "effects.clarity": Loc.t("清晰度"),
        "effects.nonBayerLuminanceNR": Loc.t("去噪"),
        "effects.nonBayerColorNR": Loc.t("去彩噪"),
        "effects.dehaze": Loc.t("去雾"),
        // 185 — S3.10. Deliberately distinct from the decoder's 锐化 pair below: this is the
        // 显示域 pass, and a history row that said 「锐化」 for both would hide which of the two moved.
        "sharpen.amount": Loc.t("锐化数量"),
        "sharpen.radius": Loc.t("锐化半径"),
        "sharpen.detail": Loc.t("锐化细节"),
        "sharpen.masking": Loc.t("锐化蒙版"),
        "optics.caRed": Loc.t("横向色差 R"),
        "optics.caBlue": Loc.t("横向色差 B"),
        "calibration.shadowTint": Loc.t("校准 阴影色调"),
        "calibration.redHue": Loc.t("校准 红 色相"),
        "calibration.redSat": Loc.t("校准 红 饱和"),
        "calibration.greenHue": Loc.t("校准 绿 色相"),
        "calibration.greenSat": Loc.t("校准 绿 饱和"),
        "calibration.blueHue": Loc.t("校准 蓝 色相"),
        "calibration.blueSat": Loc.t("校准 蓝 饱和"),
        "masks.order": Loc.t("蒙版顺序"),
        "heal.order": Loc.t("修复顺序"),
    ]

    private static let maskFieldNames: [String: String] = [
        "isEnabled": Loc.t("启用"), "opacity": Loc.t("不透明度"), "invert": Loc.t("反相"), "feather": Loc.t("羽化"),
        "refine": Loc.t("细化"), "name": Loc.t("名称"), "components": Loc.t("形状"), "added": Loc.t("新增"), "removed": Loc.t("删除"),
        "adj.amount": Loc.t("强度"), "adj.exposure": Loc.t("曝光"), "adj.temperature": Loc.t("色温"), "adj.tint": Loc.t("色调"),
        "adj.contrast": Loc.t("对比"), "adj.highlights": Loc.t("高光"), "adj.midtones": Loc.t("中间调"),
        "adj.shadows": Loc.t("阴影"),
        "adj.whites": Loc.t("白色"), "adj.blacks": Loc.t("黑色"), "adj.hue": Loc.t("色相"), "adj.saturation": Loc.t("饱和"),
        "adj.texture": Loc.t("纹理"), "adj.sharpen": Loc.t("锐化"),
    ]

    /// `curve.white[3].y` → 「白[3].y」.
    private static func curvePointName(_ key: String) -> String? {
        guard key.hasPrefix("curve.") else { return nil }
        let parts = key.dropFirst("curve.".count).split(separator: ".")
        guard parts.count >= 2 else { return nil }
        let head = String(parts[0])                       // "white[3]" or "white.count"
        guard let bracket = head.firstIndex(of: "[") else {
            return head == "white" || head == "red" || head == "green" || head == "blue"
                ? Loc.t("曲线 {0} 点数", String(describing: (curveListName(head)))) : nil
        }
        let list = String(head[head.startIndex..<bracket])
        let index = String(head[head.index(after: bracket)...].dropLast())   // "3"
        let axis = parts[1]                              // "x" / "y"
        return Loc.t("曲线 {0}[{1}].{2}", String(describing: (curveListName(list))), String(describing: (index)), String(describing: (axis)))
    }

    private static func curveListName(_ list: String) -> String {
        switch list {
        case "white": return Loc.t("白")
        case "red": return Loc.t("红")
        case "green": return Loc.t("绿")
        case "blue": return Loc.t("蓝")
        default: return list
        }
    }

    /// `color.bands[2].hue` → 「HSL[2] 色相」; `color.bands[0].mix` → 「黑白混合[红]」.
    ///
    /// 黑白混合 (2026-10-28, S3.4) is named **the other way round** on purpose: the HSL axes are one
    /// of three numbers on a band the user picked in a selector, so an index is the honest handle
    /// (「HSL[2] 色相」); a 黑白混合 row is its own row on its own card, one per hue, so the hue's
    /// *name* is — 「黑白混合[红] 0 → +50」 names the control the user double-clicked.
    private static func bandName(_ key: String) -> String? {
        let prefix = "color.bands["
        guard key.hasPrefix(prefix), let close = key.lastIndex(of: "]") else { return nil }
        let index = key[key.index(key.startIndex, offsetBy: prefix.count)..<close]
        let axis = key[key.index(after: close)...].dropFirst()   // after "]."
        let name: String
        switch axis {
        case "hue": name = Loc.t("色相")
        case "saturation": name = Loc.t("饱和")
        case "luminance": name = Loc.t("明度")
        case "mix":
            let i = Int(index).map { min(max($0, 0), HSLBands.bandNames.count - 1) } ?? 0
            return Loc.t("黑白混合[{0}]", String(describing: (HSLBands.bandNames[i])))
        default: name = String(axis)
        }
        return "HSL[\(index)] \(name)"
    }

    /// `color.point[1].hue` → 「点颜色[2] 色相」 (158: swatches are numbered as the card numbers them).
    private static func pointFieldName(_ key: String) -> String? {
        let prefix = "color.point["
        guard key.hasPrefix(prefix), let close = key.lastIndex(of: "]") else { return nil }
        let index = key[key.index(key.startIndex, offsetBy: prefix.count)..<close]
        let axis = key[key.index(after: close)...].dropFirst()   // after "]."
        let name: String
        switch axis {
        case "sampleY": name = Loc.t("采样 Y")
        case "sampleU": name = Loc.t("采样 U")
        case "sampleV": name = Loc.t("采样 V")
        case "range": name = Loc.t("范围")
        case "feather": name = Loc.t("过渡")
        case "hue": name = Loc.t("色相")
        case "saturation": name = Loc.t("饱和")
        case "luminance": name = Loc.t("亮度")
        default: name = String(axis)
        }
        let number = (Int(index) ?? 0) + 1
        return Loc.t("点颜色[{0}] {1}", String(describing: (number)), String(describing: (name)))
    }

    /// `masks.m-1.feather` → 「蒙版 羽化」; `masks.m-1.components[0].shape` → 「蒙版 形状[0]」.
    private static func maskFieldName(_ key: String) -> String? {
        guard key.hasPrefix("masks.") else { return nil }
        let rest = key.dropFirst("masks.".count)
        guard let dot = rest.firstIndex(of: ".") else { return nil }
        let field = String(rest[rest.index(after: dot)...])
        // 267 — the per-component rows have a dynamic index, so they are composed like a curve
        // point / HSL band rather than added to the flat table. `op` is the card's 组合方式 picker;
        // `invert` / `feather` are the component's own render inputs.
        if field.hasPrefix("components["),
           let open = field.firstIndex(of: "["),
           let close = field.firstIndex(of: "]"), open < close,
           let index = Int(field[field.index(after: open)..<close]) {
            let axis = String(field[field.index(after: close)...].dropFirst())   // after "]."
            let name: String
            switch axis {
            case "shape": name = Loc.t("形状")
            case "op": name = Loc.t("组合")
            case "invert": name = Loc.t("反相")
            case "feather": name = Loc.t("羽化")
            default: name = axis
            }
            return Loc.t("蒙版 {0}[{1}]", String(describing: (name)), String(describing: (index)))
        }
        let name = maskFieldNames[field] ?? field
        return Loc.t("蒙版 {0}", String(describing: (name)))
    }

    /// `heal.h-1F2A.radius` → 「修复 半径」; `heal.h-1F2A.added` → 「修复 新增」.
    private static func healFieldName(_ key: String) -> String? {
        guard key.hasPrefix("heal.") else { return nil }
        if key == "heal.order" { return Loc.t("修复 顺序") }
        let rest = key.dropFirst("heal.".count)
        guard let dot = rest.firstIndex(of: ".") else { return nil }
        let field = String(rest[rest.index(after: dot)...])
        return Loc.t("修复 {0}", String(describing: (healFieldNames[field] ?? field)))
    }

    private static let healFieldNames: [String: String] = [
        "added": Loc.t("新增"), "removed": Loc.t("删除"), "mode": Loc.t("模式"), "kind": Loc.t("类型"),
        "redThreshold": Loc.t("红眼阈值"), "redSoftness": Loc.t("红眼过渡"),
        "center.x": Loc.t("位置 x"), "center.y": Loc.t("位置 y"), "radius": Loc.t("半径"),
        "source.x": Loc.t("源点 x"), "source.y": Loc.t("源点 y"), "feather": Loc.t("羽化"), "opacity": Loc.t("不透明度"),
    ]
}

// MARK: - 077: one row of the history panel

/// One line of the timeline, as the panel draws it: `序号 · 标签（具体参数 + 旧→新）· 时间`, plus the
/// two questions the panel asks of every row.
///
/// A value, built from the stack — the panel holds no copy of anything and cannot invent a row. The
/// three flags are computed from `EditHistory`'s own predicates (`isCurrent` from `cursor`,
/// `isNewestOfClass` / `canDelete` from the one delete rule), so a row cannot claim to be deletable
/// when the model would refuse.
public struct HistoryRow: Identifiable, Hashable, Sendable {
    /// Index in `EditHistory.snapshots` — what `delete(at:)` and `jump(to:)` are addressed by.
    public var index: Int
    /// Stable identity across a save/load round-trip.
    public var seq: Int
    /// The action's name (「裁切」/「曝光」/「Light」), as committed.
    public var label: String
    /// The field-level text: `曝光 0 → +1.2`, up to two changes then `+N`.
    public var summary: String
    /// The changed field keys, for tests and for the CLI.
    public var fields: [String]
    /// How many parameters this row moved (the summary may abbreviate them).
    public var changedCount: Int
    public var createdAt: Date
    /// The row the document is currently showing.
    public var isCurrent: Bool
    /// 「最新的该类操作」 — every field it moved is still the newest statement about that field.
    public var isNewestOfClass: Bool
    /// Whether the panel may offer 删除. Identical to `isNewestOfClass` by construction.
    public var canDelete: Bool
    /// 263: whether the row may be reverted — 「最新」 and not the floor. The panel's 「撤销」 uses
    /// this, the **same** `isNewestOfClass` predicate (index 0 is the floor and has nothing before
    /// it to go back to).
    public var canUndo: Bool { isNewestOfClass && index >= 1 }

    public var id: Int { seq }

    /// `14:32` — local time, no locale, no formatter object (a row list can be 1000 long).
    public var timeText: String { HistoryRow.timeText(createdAt) }

    public static func timeText(_ date: Date) -> String {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
    }

    /// The summary line, abbreviated when a row moved many parameters.
    static func summarize(_ changes: [FieldChange]) -> String {
        guard !changes.isEmpty else { return Loc.t("原始状态") }
        let shown = changes.prefix(2).map(\.summary)
        let rest = changes.count - shown.count
        return rest > 0 ? shown.joined(separator: "、") + " +\(rest)" : shown.joined(separator: "、")
    }
}

extension EditHistory {
    /// The timeline, oldest first, exactly what the panel draws.
    ///
    /// One reverse pass: a row is 「最新」 when none of its fields has been claimed by a later row —
    /// the same predicate `isNewestOfClass(at:)` answers, computed once for the whole list instead of
    /// once per row (a 1000-row stack is 1000 views, not 1 000 000 set operations on every refresh).
    public var rows: [HistoryRow] {
        var claimed = Set<String>()
        var newest = [Bool](repeating: false, count: snapshots.count)
        for i in snapshots.indices.reversed() {
            let fields = snapshots[i].changes.map(\.field.key)
            if i > 0, !fields.isEmpty, fields.allSatisfy({ !claimed.contains($0) }) {
                newest[i] = true
            }
            claimed.formUnion(fields)
        }
        return snapshots.indices.map { i in
            let snap = snapshots[i]
            return HistoryRow(index: i,
                              seq: snap.seq,
                              label: snap.label,
                              summary: HistoryRow.summarize(snap.changes),
                              fields: snap.changes.map(\.field.key),
                              changedCount: snap.changes.count,
                              createdAt: snap.createdAt,
                              isCurrent: i == cursor,
                              isNewestOfClass: newest[i],
                              canDelete: newest[i])
        }
    }
}
