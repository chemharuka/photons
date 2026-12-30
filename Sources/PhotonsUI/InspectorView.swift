import PhotonsLocalization
import AppKit
import SwiftUI
import PhotonsCatalog
import PhotonsCore

/// The inspector: SwiftUI inside `NSHostingView`, bound to the one `CatalogSession`.
///
/// §2b item 5 keeps the big surfaces matte and uses glass only for small widget containers. The
/// panel is a *leaf*: it holds no document state of its own, and every slider writes through
/// `CatalogSession.applyEdit` — the only mutation point, which is what bumps `editRevision` and
/// wakes the loupe's debounced renderer (50 ms, single-flight).
///
/// The drag/release split matters: `onEditingChanged` fires once when the drag ends, and that is
/// exactly one `EditHistory` snapshot. Committing per tick would make ⌘Z undo 1/100 EV at a time.
///
/// 派单 047 adds three interactions to **every** row of the panel, and all three live in the two
/// builders below (`sliderRow` / `card`), never in a card: a card that drew its own row would get a
/// different behaviour set, which is exactly the bug the single builder exists to prevent.
///
///   1. **The number is a field** (`SliderNumberField`): click it (or Tab to it), type, `↵` commits,
///      `Esc` cancels, losing focus commits. `SliderValueInput` is the parser; a rejected string
///      beeps, puts the old number back and writes **nothing**. An accepted one takes the drag's own
///      path (`applyEdit` through the binding, then the gesture-end commit) — one input, one snapshot.
///   2. **Double-click a parameter's name** → that field back to its own default (`PanelResets.field`,
///      read from `EditModel.neutral`, never a literal `0`).
///   3. **Double-click a card's title** → the whole card back in **one** snapshot (`PanelResets.group`),
///      so ⌘Z takes the group back in one press rather than N.
///
/// 派单 052 adds two facts about that number, and both are per-row data in `ToneRow` so no card can
/// answer differently:
///
///   · **the first keystroke after focus starts the buffer over** (`NumberFieldState.judgeFirstEdit`,
///     asked from the field editor's pre-change callback in `NumberField.swift`) — clicking in and
///     typing `1.5` must not land inside the `1.5` that was already there (`1.1.5`). A first keystroke
///     that *replaces* a text selection is left alone: that is "改一位".
///   · **the readout is not the document.** 曝光 reads `%.2f EV` and stores on a 0.01 grid; the other
///     continuous rows read as integers rounded **away** from zero (`ceil` up, `floor` down — never
///     smaller than the truth) and store what was typed. `ToneRow.rounding` / `.decimals` / `.quantum`
///     are those three answers.

/// 568 — the preset menu's state, as a value the view observes and a test can drive.
///
/// Before 568 the selection was *only* derived: a pair that happened to sit on a preset's mired
/// quantum showed that preset even after the user typed/dragged the number themselves, and picking
/// 「自定义」 was a no-op because it had no state to select. `lastPresetID` is now that state:
/// `customID` means "the user's own number", any other id is the preset they picked, and `nil` is
/// "nothing picked yet" (derive as before). A tiny `@Observable` reference type rather than `@State`
/// inside the struct for the same reason `InspectorWorkspaceState` is one: tests drive the very
/// object the panel uses.
@MainActor
@Observable
public final class WhiteBalancePresetMenuState {

    /// The item the user picked last, or `nil` before any choice. View state, never a document fact:
    /// it only says which entry wins when two carry the same numbers (`闪光灯 == 日光`), plus 568's
    /// explicit 「自定义」.
    var lastPresetID: String?

    public init(lastPresetID: String? = nil) {
        self.lastPresetID = lastPresetID
    }

    /// The picker's tag for the live document.
    ///
    /// 568: as shot stays a fact of the file (it beats everything, including an explicit custom), then
    /// an explicit 「自定义」 wins over any numeric match, and only otherwise is the name derived from
    /// the pair as before.
    func selection(for wb: WhiteBalance) -> String {
        if wb.isAsShot { return WhiteBalancePresets.asShot.id }
        if lastPresetID == WhiteBalanceCommands.customID { return WhiteBalanceCommands.customID }
        return WhiteBalancePresets.match(wb, preferred: lastPresetID)?.id
            ?? WhiteBalanceCommands.customID
    }

    /// A menu item was picked (`customID` included).
    func choose(_ id: String) {
        lastPresetID = id
    }

    /// A slider, a typed number or the eyedropper wrote a value: the number is the user's, not a
    /// preset's — even when it lands on a preset's mired quantum.
    func markManualEdit() {
        lastPresetID = WhiteBalanceCommands.customID
    }
}

public struct InspectorView: View {

    /// The cards, in display order (派单 009 A).
    ///
    /// `body` builds the stack from `allCases` filtered by the selected **workspace** (派单 073:
    /// `sections(in:)`), so this list **is** the view hierarchy — there is no second, hand-maintained
    /// ordering to drift out of step with what is on screen. A workspace decides *membership*, never
    /// order and never contents: a card that is not in this enum cannot be shown. The tests assert it
    /// (`InspectorView.sectionTitles`, `cardTitles(in:)`) and the rendered order of the card identifiers.
    public enum Section: String, CaseIterable, Identifiable, Hashable {
        /// Histogram first: it is the read-out of the picture the rest of the panel edits.
        case histogram
        /// 白平衡 is its own section, between the histogram and Light (派单 009 A): it is a *decode*
        /// setting (006), not a tone control, and burying it under six sliders misrepresented that.
        case whiteBalance
        /// 派单 071: 黑电平 — the additive linear black trim. Its own card, **directly under 白平衡**
        /// (owner's order, 2026-10-27: 「黑电平移动到白平衡下方」) and **not** a seventh row of Light:
        /// it is the panel's only linear-domain parameter, and 046's row-shape rule is per parameter
        /// class, so a card of its own is what lets it carry the red accent without pretending the six
        /// tone sliders changed colour.
        case blackLevel
        case light
        case color
        /// 派单 076: **HSL** — the eight colour bands, on OKLCh, in the 色彩 workspace.
        ///
        /// Its own card rather than six more rows under Color: the bands are a *selector plus three
        /// sliders*, not a list of independent parameters, and the 色彩 workspace (073) exists to give
        /// them a home of their own. It is the same 24 document numbers Lightroom's HSL panel writes.
        case hsl
        /// 140 — **点颜色**: one sampled colour, a hue window and three adjustments (S3.6b).
        ///
        /// Directly after HSL (`RenderStage.order` is `.hsl, .pointColour, .grade`): both select a
        /// colour region on the display-referred frame, one by eight named bands and one by a sample.
        /// Its own card for 076's reason — a dropper, a sample block and five window/adjustment rows
        /// are a panel of their own, and a double-click on HSL must not undo a point-colour sample.
        case pointColor
        /// 2026-10-28 (P0 色彩分级) — **色彩分级**: 阴影 / 中间调 / 高光, each 色相 + 饱和 + 亮度.
        ///
        /// Directly after HSL, which is the pipeline's own order (`RenderStage.order` is … `.hsl,
        /// .grade, .vignette`): the per-hue bands first, then the per-luminance wheels, then the
        /// effects. Its own card rather than three more rows under Color or nine under HSL for 076's
        /// reason: it is a different partition of the picture (luminance, not hue), its own stage, its
        /// own group and its own double-click — a reset here must not undo a band drag and vice versa.
        ///
        case colorGrading
        /// 179 — **校准**: 阴影色调 + 红/绿/蓝 各自的 色相/饱和 (七行, S1 出口的 3×3 基色矩阵).
        ///
        /// 它在**色彩工作区**，紧跟 色彩分级 之后：两张卡都是「按某种分类整体移动颜色」的卡
        /// （色彩分级按亮度分区、校准按基色），而校准的七个数字作用在 scene-linear 的 S1 出口，
        /// 是这张工作区里唯一一个**管线最上游**的调色卡。自己的卡、自己的双击复位 —— 双击它不能
        /// 撤销色彩分级的一轮拖拽（076 的规则，反着读）。
        case calibration
        /// 2026-10-28 — **黑白** (S3.4): the switch and the eight 黑白混合 rows.
        ///
        /// The user put it **below 色彩分级** in the 色彩 workspace («黑白卡片放在颜色分级下方»), so the
        /// workspace reads HSL → 色彩分级 → 黑白: the two colour-partition cards first, then the switch
        /// that throws the colour away. It is its own card rather than eight more rows under Color for
        /// 076's reason — one switch plus eight dedicated rows is a panel of its own, and a double-click
        /// on Color must not undo work done here. (`RenderStage.order` still runs S3.4 before S3.6/3.8;
        /// the panel's reading order and the pipeline's execution order are separate facts.)
        case blackAndWhite
        /// 派单 051: 曲线 — **above 细节** (2026-10-28, user: 「曲线移动到在细节上方」). The tone controls
        /// shape the picture, so they come before the decoder's amounts; the order inside the panel is
        /// the user's, and the pipeline's own order is a separate fact (`RenderStage.order`).
        case curve
        /// 派单 031 — **开发**: the RAW decode pipeline. 降噪 / 色彩降噪 / 细节 / 锐化 are
        /// **decoder** amounts assigned to `CIRAWFilter` before it produces pixels; 去摩尔纹 is the
        /// fifth (`moireReductionAmount`, 164). The card was called 「细节」 until 164, when the user
        /// renamed it to say what it is (「细节卡片名称改成『开发』，意思是 RAW 处理流程」) and moved
        /// the display-referred detail controls to the new `.detailFX` card.
        case detail
        /// 2026-10-28 (096): **校正** — 色差 R / 色差 B plus 暗角 / 暗角中点 / 暗角羽化, between
        /// 开发 and 细节 (the user's ask: 「色散从细节中移出，单独放置到校正卡片中」). The rows are
        /// S0 / S1.9 render parameters, not decoder amounts, so they read as their own card rather
        /// than as a tail of 开发.
        case correction
        /// 164 — **细节** (the new card): 纹理 / 清晰度 (moved from 效果) + 去噪 /
        /// 去彩噪 (new, S3.9). The user's split (2026-10-30): 开发 is the RAW decode flow,
        /// 细节 is the display-referred detail/noise work, 效果 is only 去雾 + 颗粒.
        ///
        /// It sits directly after 校正 and before 效果 — the panel's own order, and the one the
        /// ticket names: 开发 → 校正 → 细节 → 效果.
        case detailFX
        /// 2026-10-28: **效果** — 去雾 (S1.9) + 颗粒 (S3.7), Lightroom's Effects card.
        /// 暗角 (S3c) **不在**效果卡 —— 它在 **校正** 卡（与色差 R/B 同卡，
        /// `correctionRows = caRows + vignetteRows`）。2026-10-30 用户指出「多个文档口径不统一」，
        /// 这里按 `PanelCardSpec.correctionCard` 的实现写，别再改回「暗角在效果」。
        ///
        /// After 曲线, and the position is the pipeline's own order rather than a preference:
        /// Light → Color → 细节/解码 → 曲线 → 效果 are the render stages in execution order, and the last
        /// two act on the finished picture (S1.7 bends the scene-linear signal, S3c/S3.7 the
        /// display-referred frame).
        ///
        /// **081 (2026-10-28): the 预设 card is gone.** It was never a parameter card — it wrote the
        /// others — and the user replaced it with a top-level 预设 menu plus the copy sheet's
        /// 保存为预设… (「预设卡片删掉，系统顶部菜单栏出现预设」). Deleting the case rather than hiding it
        /// keeps `Section` the single card list: a card that cannot be shown does not exist.
        case effects
        /// 2026-10-27: 裁切 — the 变换 workspace's **first** card.
        ///
        /// It is a `Section` like every other card (「`Section` 仍然是唯一的卡片清单」), and it is the
        /// only one the 变换 workspace claims. Its position in `allCases` is before 蒙版 for one
        /// reason: 蒙版 has to stay the last card of the enum (`DecoderModelCardTests` holds that, and
        /// the panel's own order says the same), while 裁切 belongs to a workspace of its own and is
        /// therefore invisible in 调整 either way.
        case crop
        /// 334: 校正 — the 变换 workspace's **second** card (拉直 / 画线拉直 / 垂直透视 / 水平透视).
        ///
        /// Not `.correction`: that case is the 调整 workspace's lens card (色差 + 暗角), a different
        /// parameter group with its own `PanelCardSpec`. 334 split the geometry repairs out of 裁切
        /// and they needed a card of their own; both cards are titled 校正 because they answer the
        /// same question in different domains (lens vs geometry), and they never share a workspace.
        case transformCorrection
        /// 087: 变换 — the 变换 workspace's third card (转动 / 旋转 / 镜像), after 裁切.
        /// 093: `CropSection.angle` keeps its `angle` rawValue.
        /// 334: the card is titled 「变换」 (it is the rotation/mirror card); the 校正 card took the
        /// 「校正」 name it used to borrow.
        case angle
        case masks
        /// 派单 077: 历史记录 — the edit timeline (one row per committed state). The last card, and the
        /// only one that is a *reading* rather than a control: it can jump, and delete the newest row
        /// of a class, and it can never write the document.
        case history

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .histogram: return Loc.t("直方图")
            case .whiteBalance: return Loc.t("白平衡")
            case .light: return Loc.t("明暗")
            case .blackLevel: return Loc.t("黑电平")
            case .color: return Loc.t("色彩")
            case .blackAndWhite: return Loc.t("黑白")
            case .hsl: return "HSL"
            case .pointColor: return Loc.t("点颜色")
            case .colorGrading: return Loc.t("色彩分级")
            case .calibration: return Loc.t("校准")
            case .detail: return Loc.t("开发")
            case .correction: return Loc.t("校正")
            case .detailFX: return Loc.t("细节")
            case .curve: return Loc.t("曲线")
            case .effects: return Loc.t("效果")
            case .crop: return Loc.t("裁切")
            /// 334: the 变换 workspace's 校正 card (geometry), not the 调整 workspace's lens 校正.
            case .transformCorrection: return Loc.t("校正")
            case .angle: return Loc.t("变换")
            case .masks: return Loc.t("蒙版")
            // 077: the timeline. Own card, last in the panel order (it reads the *result* of the cards
            // above it, so it belongs under them).
            case .history: return Loc.t("历史记录")
            }
        }
    }

    /// `["直方图", "白平衡", "Light", …]` — the order the cards appear in, from the one list above.
    public static var sectionTitles: [String] { Section.allCases.map(\.title) }

    /// The cards that live **inside** the scroll view: everything except the pinned histogram.
    ///
    /// Still derived from `allCases` (one list, one order), so excluding a card here cannot silently
    /// disagree with the enum — and `.histogram` is rendered exactly once, from `pinnedColumn`.
    ///
    /// Since 派单 073 this is the **catalogue**, not the visible set: the scroll area shows
    /// `sections(in: workspace)`, a filter of this list. `scrollingSections` stays the full list on
    /// purpose — it answers 「哪些卡会滚动」 (all of them do, in the workspace that owns them), and the
    /// tests that pin a card to the scrolling half (`LightCardTests`, `CurvePanelTests`, …) keep meaning
    /// what they meant.
    public static var scrollingSections: [Section] { Section.allCases.filter { $0 != .histogram } }

    /// **The cards one workspace renders, in panel order** (派单 073).
    ///
    /// `InspectorWorkspace.cards` is the only membership table; the order here is `allCases`', so a
    /// workspace can include or drop a card but never move one. `.histogram` cannot enter this list at
    /// all (`scrollingSections` does not contain it), which is what keeps the histogram pinned above
    /// the switcher in every workspace, empty ones included.
    public static func sections(in workspace: InspectorWorkspace) -> [Section] {
        let included = Set(workspace.cards)
        return scrollingSections.filter { included.contains($0) }
    }

    /// The titles `sections(in:)` draws — what a test can compare against a rendered panel. `[]` for a
    /// workspace whose features do not exist yet (变换 / 色彩 / 历史记录), by design.
    public static func cardTitles(in workspace: InspectorWorkspace) -> [String] {
        sections(in: workspace).map(\.title)
    }

    /// The pinned block's title. 「信息」, not 「调整」 — the block reports the photo (file name,
    /// shooting parameters, equipment); it is not a control, and calling it 调整 made the panel promise
    /// edits where it only ever printed facts.
    public static let infoTitle = Loc.t("信息")

    @Bindable public var session: CatalogSession
    /// The canvas, for the eyedropper and for the Auto preset's grey-world input (派单 009 C).
    /// Optional: the inspector is also built without a loupe (tests, previews, the grid side).
    public let loupe: LoupeController?

    /// 125: the row tables the four tone cards draw and reset from. Production uses
    /// `PanelCardSpec.all`; a test hands in a variant to prove that moving a row between cards is one
    /// edit (the migration drill), without touching any view code or the reset switch.
    private let injectedCardSpecs: [PanelCardSpec]

    /// The value under the thumb while a white-balance drag is in progress (派单 006).
    ///
    /// Not a document write: a Kelvin change means a **re-decode** (~762 ms full size), so a tick
    /// must never reach the model. The draft dies on release, where the value is quantized and
    /// committed once — one decode, one history snapshot.
    @State private var draftTemperature: Double?
    @State private var draftTint: Double?
    /// 118: the canvas is showing a simulated white balance (dragging, or released and waiting for
    /// the real decode). Kept here rather than read from the loupe on every body pass: the loupe
    /// calls `onWhiteBalancePreviewSettled` when the real frame lands.
    @State private var whiteBalancePreviewing = false

    /// 320 — the picture's ceiling (「最高亮度」), in EV above white. View state because the preference
    /// itself is not observable: the row reads this mirror, writes `HighlightCeiling.setEV` (which
    /// posts the notification the loupe re-renders on), and the mirror is what redraws the readout.
    /// Seeded from the stored preference, so the card opens on the number the renders are using.
    @State private var highlightCeilingEV = HighlightCeiling.currentEV

    /// The exposure row of the anchor photo (派单 014). Read handle + last read, both view state:
    /// the catalog stays the source of truth and nothing here is ever written back.
    @State private var metadataReader = InspectorMetadataReader()
    @State private var photoMetadata: AssetMetadata?

    /// The preset the user picked last (568: including the explicit 「自定义」). View state on
    /// purpose: a tie between presets with identical numbers (`闪光灯 == 日光`) and "the user typed
    /// this number" are not facts about the document.
    @State private var presetMenu: WhiteBalancePresetMenuState
    /// One line under the sliders: what the dropper did, or why it did nothing.
    @State private var hint: String?
    @State private var eyedropperArmed = false
    /// 140 — the point-colour dropper's own armed flag and one-line hint. Separate from the white
    /// balance dropper because they write different fields; the loupe has one one-shot handler, so
    /// arming one cancels the other rather than silently replacing its callback.
    @State private var pointDropperArmed = false
    @State private var pointHint: String?
    /// The 自动黑电平 icon's hover state: the only thing about it that changes on pointer-over
    /// (no frame, no fill — see `autoBlackLevelButton`).
    @State private var autoBlackHovered = false
    /// 422 — the same for the Light card's 自动调节 icon.
    @State private var autoLightHovered = false
    /// 496 — and for the Color card's 自动颜色 icon (the same control family).
    @State private var autoColorHovered = false
    /// 785 — the 校正 card's 自动色差 and 自动暗角 icons (the same control family).
    @State private var autoCAHovered = false
    @State private var autoVignetteHovered = false

    /// **Which cards are on screen** (派单 073).
    ///
    /// View state, like `hint`: the workspace is not a document fact, so it is not in `EditModel`, not in
    /// `EditHistory`, and selecting one writes neither (`InspectorWorkspaceTests` asserts
    /// `editRevision` and `history.count` do not move). Held as a tiny `@Observable` object rather than
    /// a plain `@State` value so a hosted panel can be switched in a test — see `InspectorWorkspaceState`.
    @State private var workspaces: InspectorWorkspaceState

    public init(session: CatalogSession, loupe: LoupeController? = nil,
                workspaces: InspectorWorkspaceState? = nil,
                presetMenu: WhiteBalancePresetMenuState? = nil,
                cardSpecs: [PanelCardSpec] = PanelCardSpec.all) {
        self.session = session
        self.loupe = loupe
        self.injectedCardSpecs = cardSpecs
        // A caller may hand in the state (a test, or a host that wants to remember the workspace); the
        // default is a fresh one, i.e. 调整.
        _workspaces = State(initialValue: workspaces ?? InspectorWorkspaceState())
        _presetMenu = State(initialValue: presetMenu ?? WhiteBalancePresetMenuState())
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            pinnedColumn
            workspaceSwitcher
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(visibleSections) { section in
                        sectionView(section)
                            .accessibilityIdentifier("inspector.card.\(section.rawValue)")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 14)
                // 派单 073: the readback seam and the scroll anchor in one — the probe *is* the
                // document's bounds, so it also reports the card list the panel built.
                .background(alignment: .topLeading) {
                    InspectorCardsProbeHost(workspace: workspaces.selection, sections: visibleSections)
                }
            }
            .frame(maxHeight: .infinity)
            // 336 — 取消 / 应用: a **fixed footer**, a sibling of the `ScrollView` (not a row inside
            // it), pinned to the inspector's bottom-right corner. Only the transform workspace has
            // them, so leaving 变换 removes the footer with the crop draft.
            if workspaces.selection.showsCropCard {
                CropApplyFooter(onApply: { loupe?.completeCropTool() },
                                onCancel: { loupe?.cancelCropTool() })
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
            }
        }
        .padding(.top, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.clear)
        .task(id: metadataKey) { reloadMetadata() }
        // 082/086 — entering 变换 opens 裁切 mode (the frame is part of the workspace, not a button),
        // and leaving it cancels the draft (082). Idempotent, so the workspace root's own wiring and
        // this one cannot fight.
        .task { loupe?.setCropWorkspaceActive(workspaces.selection.showsCropCard) }
        .task {
            // 123 — a confirmed transform returns the panel to 调整, even when the panel is hosted
            // on its own (a test window without `WorkspaceRootView`).
            //
            // 202 ① — **all three doors**, and to the workspace the user came from: ↵/完成 used to
            // return to 调整 unconditionally (and Esc returned nowhere, leaving the panel on the
            // crop card with no frame). The exit signal is the mode's, so Esc lands the same place
            // 应用 does, and an entry from 色彩 comes back to 色彩.
            loupe?.onCropToolExit = { [workspaces] in
                workspaces.returnFromCrop()
            }
        }
        .onChange(of: workspaces.selection) { _, workspace in
            // 253 — a workspace switch is a **tool exit**, not a pause: no eyedropper / spot tool /
            // brush may stay armed behind a card the user can no longer see. The same call also
            // restores the default cursor and throws away a half-painted stroke (no snapshot).
            //
            // ④ — but the armed 新建 gradient is the **panel's** state, not a gesture's: switching to
            // 色彩 and back must find 线性渐变 still armed («切工作区后武装的创建还在»). Only the door
            // that takes the canvas away (网格, `WorkspaceRootView.showModule`) clears that one.
            loupe?.disarmAllTools(clearingArmedCreation: false)
            loupe?.setCropWorkspaceActive(workspace.showsCropCard)
        }
        .onChange(of: loupe?.isEyedropperArmed) { _, armed in
            // Esc (handled by the canvas) or `disarmAllTools` clears the loupe's flag without a
            // SwiftUI event. Follow it so neither dropper button stays blue after the tool exited.
            guard armed == false else { return }
            if eyedropperArmed { eyedropperArmed = false }
            if pointDropperArmed { pointDropperArmed = false }
        }
    }

    /// The cards of the selected workspace, in panel order (派单 073).
    ///
    /// One filter over the one list — **not** an `if` wrapped around each card. A card that belongs to
    /// no workspace would simply never appear, which is why `InspectorWorkspaceTests` asserts the union
    /// of the table covers `scrollingSections` exactly.
    private var visibleSections: [Section] { Self.sections(in: workspaces.selection) }

    /// The icon row: immediately under the histogram card, immediately above the scroll area, outside it
    /// (so it cannot be scrolled away, and so the histogram is never the last pinned thing on screen).
    ///
    /// 20 pt of buttons inside the panel's own 10 pt rhythm — the whole switcher costs 20 pt of panel,
    /// and `layoutPriority(1)` + `fixedSize` keep it from being the thing a short window eats.
    private var workspaceSwitcher: some View {
        InspectorWorkspaceTabs(selection: Binding(get: { workspaces.selection },
                                                 set: { workspaces.select($0) }))
            .padding(.horizontal, 12)
            .fixedSize(horizontal: false, vertical: true)
            .layoutPriority(1)
    }

    /// The top of the panel: 信息 + 直方图, outside the `ScrollView`, so neither can be dragged away.
    ///
    /// The two blocks are the panel's *reference*: what this photo is, and what its tones are. The
    /// controls below them are read against those numbers, so scrolling the reference off the top is
    /// how a slider ends up being dragged blind. They keep their own height in a short window too —
    /// `fixedSize(vertical:)` gives the column its ideal height and `layoutPriority` hands the
    /// remainder to the scroll view, so a shrinking window takes space from the sliders, never from
    /// the histogram (which would otherwise collapse to a strip).
    private var pinnedColumn: some View {
        VStack(spacing: 10) {
            infoCard
                .accessibilityIdentifier("inspector.card.info")
            sectionView(.histogram)
                .accessibilityIdentifier("inspector.card.histogram")
        }
        .padding(.horizontal, 12)
        .fixedSize(horizontal: false, vertical: true)
        .layoutPriority(1)
    }

    @ViewBuilder
    private func sectionView(_ section: Section) -> some View {
        switch section {
        case .histogram:
            // The loupe is handed in so the card can read the pointer's pixel: the canvas owns the one
            // mouse position, and the row under the plot is one of its two consumers.
            card(Section.histogram.title) { HistogramCard(session: session, loupe: loupe) }
        case .whiteBalance:
            whiteBalanceCard
        case .light:
            lightCard
        case .blackLevel:
            blackLevelCard
        case .color:
            colorCard
        case .blackAndWhite:
            blackAndWhiteCard
        case .hsl:
            hslCard
        case .pointColor:
            pointColorCard
        case .colorGrading:
            colorGradingCard
        case .calibration:
            calibrationCard
        case .detail:
            detailCard
        case .correction:
            correctionCard
        case .detailFX:
            detailFXCard
        case .curve:
            curveCard
        case .effects:
            effectsCard
        case .crop:
            // 334: 变换工作区的第一张卡 —— **只有宽高比**（四个比例按钮并排常显 + 原始/自由 +
            // 自定义比例字段），然后是「不出像素」、「九宫格」，最底一行 取消 / 应用。
            // 拉直 / 透视 / 画线拉直搬到了下一张卡（校正）。
            cropTransformCard
        case .transformCorrection:
            // 334: 第二张卡 —— 校正：拉直（滑杆）→ 画线拉直（水平仪图标）→ 垂直透视 → 水平透视。
            correctionTransformCard
        case .angle:
            // 087/334: 第三张卡 —— 变换：左转 / 右转 90° + 水平 / 垂直镜像。
            angleTransformCard
        case .masks:
            // 221: two cards, one under the other — 修复 (the spot tool and its rows) and 蒙版
            // (what exists / what is selected). Both are always mounted, empty or not.
            //
            // 580 — **the tool goes above the list.** A selected mask expands its shape controls
            // and thirteen local sliders (≈380 pt), so with the 修复 card underneath it, a
            // document with one or two masks pushed the tool below the fold: the card was still
            // mounted, just not reachable without scrolling, which reads as "the brush is gone".
            // The tool is the thing you reach for; the list is what you scroll.
            VStack(spacing: 8) {
                HealCardPanel(session: session, loupe: loupe)
                MaskListPanel(session: session, loupe: loupe)
            }
        case .history:
            // 077: the timeline draws its own header and card chrome (the mask list does the same):
            // it needs a count line, and it is not a parameter card with a reset.
            HistoryPanel(session: session)
        }
    }

    /// 「信息」, four rows (派单 022, second version):
    ///
    /// ```
    /// L100000.dng                60 MP                 9000×6000   ← one line, three columns
    /// Leica SL3                                                  ← camera
    /// Vario-Elmarit-SL 24-90                                     ← lens
    /// ISO 100     50 mm     f/2.8     1/250s                     ← the four exposure slots
    /// ```
    ///
    /// + `MissingFileNotice` when the original moved (below the four rows: it reports the file,
    /// not the photo). The first row carries **values only** and no labels — the user's words were
    /// 「不要写中文 就 L100000.dng   60 MP   9000×6000」. Rows 2 and 3 are the two halves the
    /// equipment line used to join, unchanged in wording; both stay marquees so a long lens name
    /// still truncates with `…` and scrolls on hover.
    ///
    /// The card is the point: the two pinned blocks are one visual unit, and the container's own
    /// horizontal inset is what puts the rows at exactly the card content width
    /// (`330 − 2·12 − 2·16 = 274` at the default panel).
    private var infoCard: some View {
        card(Self.infoTitle) {
            VStack(alignment: .leading, spacing: 2) {
                // 派单 049: 像素数量 / 尺寸 follow the canvas on screen — the crop tool's live draft
                // while it is open, else the document's geometry. Computed once per refresh (a crop
                // tick, ⌘Z, a photo switch), not per frame; `metrics` is pure arithmetic.
                let spec = specMetrics
                InspectorPhotoInfo.PhotoSpecRow(filename: session.anchorAsset?.filename ?? Loc.t("未选择照片"),
                                                pixelCount: spec.pixelCount,
                                                pixelDimensions: spec.pixelDimensions)
                // Two rows, not one: 相机 and 镜头 are different facts, and the joined line was the
                // longest in the card (`Leica SL3 · Vario-Elmarit-SL 1:2.8-4/24-90 ASPH.`).
                MarqueeText(text: camera)
                MarqueeText(text: lens)
                InspectorPhotoInfo.InspectorParameterRow(tokens: parameterTokens)
                if let notice = InspectorPhotoInfo.missingNotice(isMissing: session.anchorAsset?.isMissing ?? false) {
                    MissingFileNotice(text: notice)
                        .accessibilityIdentifier("inspector.info.missing")
                }
            }
        }
    }

    /// 「像素数量 / 尺寸」 — the **canvas** on screen (派单 049): the asset's stored size run through
    /// the crop, so the two numbers agree with the picture, the export and the histogram.
    private var specMetrics: InspectorPhotoInfo.PhotoInfoMetrics {
        InspectorPhotoInfo.metrics(storedWidth: session.anchorAsset?.width,
                                   storedHeight: session.anchorAsset?.height,
                                   geometry: canvasGeometry,
                                   source: ingestedSource)
    }

    /// The geometry the canvas is showing: the crop tool's live draft while it is open (a drag writes
    /// no document until 应用), otherwise the anchor photo's own document.
    private var canvasGeometry: GeometryGroup? {
        if let draft = session.cropToolDraft, draft.assetID == session.anchorAsset?.id {
            return draft.geometry
        }
        // `session.edit` is only this photo's document once the session says it loaded it; before
        // that it is the previous photo's, and its crop must not lend itself to this row.
        guard let id = session.anchorAsset?.id, session.loadedEditAssetID == id else { return nil }
        return session.edit.geometry
    }

    /// The **upright** frame the renderer ingested for this photo (`RenderGraph.sourceSize`), the
    /// frame the crop is measured in. `nil` until the first frame lands — the row then falls back to
    /// the catalog's stored dimensions, i.e. to what it printed before 049.
    private var ingestedSource: ImageSize? {
        guard let frame = session.ingestedSourceFrame,
              frame.assetID == session.anchorAsset?.id else { return nil }
        return frame.size
    }

    // MARK: shooting information (派单 014)

    private var parameterTokens: InspectorPhotoInfo.ParameterTokens {
        InspectorPhotoInfo.tokens(iso: photoMetadata?.iso,
                                  focalLength: photoMetadata?.focalLength,
                                  aperture: photoMetadata?.aperture,
                                  shutter: photoMetadata?.shutter)
    }

    /// Two rows, each one bare name — 派单 022:「信息栏目前不需要任何 · 符号」. No joining, no
    /// splitting of the old `equipment` string: the two halves come straight from the same pair of
    /// functions `equipment` is built on (`cameraName` / `nonEmpty`), so the wording cannot drift.
    private var camera: String {
        InspectorPhotoInfo.camera(make: session.anchorAsset?.cameraMake,
                                  model: session.anchorAsset?.cameraModel)
    }

    private var lens: String {
        InspectorPhotoInfo.lens(session.anchorAsset?.lens)
    }

    private var metadataKey: String {
        "\(session.libraryURL?.path ?? "-")|\(session.anchorAsset?.id ?? "-")"
    }

    /// One row read per anchor change. `CatalogSession` exposes no metadata accessor on purpose, so
    /// the reader keeps a single extra read-only handle for the library instead of reopening it.
    private func reloadMetadata() {
        let assetID = session.anchorAsset?.id
        guard assetID != nil else { photoMetadata = nil; return }
        photoMetadata = metadataReader.metadata(library: session.libraryURL, assetID: assetID)
    }

    // The undo/redo strip that used to sit under the title is gone: an editor's history belongs in
    // the dedicated 历史 area (still to come), not as two lines of grey text above the sliders.
    // ⌘Z / ⇧⌘Z themselves are untouched — the menu items still carry the labels.

    // MARK: cards

    /// Light: tone only. 色温/色调 moved out (派单 009 A) — they are a decode setting, and keeping a
    /// second entry here would be two controls for one fact.
    ///
    /// 047: the title resets the whole card (`PanelResets.group(.light)` — one snapshot, and the two
    /// absolute levels back to `nil`), each name resets its own field.
    /// 「光」 — the six tone rows, and 320's 「最高亮度」 as the **last row of the card**: the ceiling is a
    /// display-side preference, not a document field, but the card it belongs under is this one (the
    /// owner's placement: 「没有显示卡就放 Light 卡最底一行」). It is drawn by the panel's own row view so
    /// the label/readout/slider geometry cannot drift from the six above it; what it does *not* do is
    /// commit an edit — a ceiling is a preference, so the write goes to `HighlightCeiling` and the
    /// loupe re-renders on the notification, with no history entry and no document dirty flag.
    private var lightCard: some View {
        toneCard(cardSpec(.light), extraRow: AnyView(highlightCeilingRow))
    }

    /// 320 — 「最高亮度」: label, `+2.3 EV` readout, 0…+4 EV slider on a 0.1 grid, double-click on the
    /// name resets to `HighlightCeiling.defaultEV`. The travel stops at +4 EV because that is the
    /// histogram's own tail (`Histogram.maxStops`) — a ceiling past it would move a control no reading
    /// on the card could show.
    private var highlightCeilingRow: some View {
        SliderRow(title: Loc.t("最高亮度"),
                  value: Binding(get: { highlightCeilingEV },
                                 set: { next in
                                     highlightCeilingEV = HighlightCeiling.clampEV(next)
                                     HighlightCeiling.setEV(highlightCeilingEV)
                                 }),
                  range: HighlightCeiling.evRange,
                  format: "%+.1f EV",
                  decimals: 1,
                  // 320: **not** an `inspector.light.*` id — this row is not one of the document's
                  // `light.*` fields, and `PanelRowSpecTests` uses that namespace to prove every
                  // rendered row maps to a `PanelCardSpec`. A preference has no spec row and no
                  // keyPath, so it says so in its identifier.
                  accessibilityID: "inspector.display.highestLight",
                  rowIdentifierPrefix: "inspector.light.row",
                  onReset: {
                      highlightCeilingEV = HighlightCeiling.defaultEV
                      HighlightCeiling.setEV(HighlightCeiling.defaultEV)
                  },
                  onEditingChanged: { _ in })
    }

    /// 派单 071: 黑电平 — one row: the additive linear black trim (±0.01, 1/1000 steps).
    ///
    /// The panel's only `.linear` row (red `#FF375F`): the colour convention 071 set is
    /// **blue = default / yellow = raw/decode / red = linear domain**, and this is the first
    /// parameter that is arithmetic on the scene-linear buffer rather than a render control.
    ///
    /// Everything else is 047/048's row contract, unchanged — the name is the field's reset, the
    /// number is a `SliderNumberField` (type an integer −10…+10, `↵` commits, `Esc` cancels, junk
    /// writes nothing), and double-clicking the card title resets it in one snapshot.
    ///
    /// **The slider's unit is not the document's.** The document stores `slider / 1000` as a Double
    /// (−7 → −0.007), because a 1/1000 trim has to be able to say `0.002`; the row shows the integer.
    /// `blackLevelBinding` is the only translation in the panel, and `LightGroup`'s two mapping
    /// functions are what it translates with — so the number on screen, the number in the key
    /// material and the number the kernel adds are one value.
    private var blackLevelCard: some View {
        InspectorCardShell(title: Section.blackLevel.title,
                           reset: { resets.field(\.light.blackOffset, label: Section.blackLevel.title) },
                           accessory: { autoBlackLevelButton }) {
            ForEach(Self.blackLevelRows, id: \.title) { row in
                sliderRow(row.title, blackLevelBinding(row), row.range, row.format,
                          shape: row.shape,
                          decimals: row.decimals,
                          rounding: row.rounding,
                          editable: row.editable,
                          accessibilityID: "inspector.blackLevel.offset",
                          onReset: { resets.field(row.keyPath, label: row.title) }) { editing in
                    // Drag end = one edit action = one history snapshot (never per tick).
                    if !editing { session.commitEdit() }
                }
            }
        }
    }

    /// 「黑电平」标题行右侧的自动按钮（同一个无框族）：14 pt 的裸 `wand.and.stars`，没有底、没有边、
    /// 没有胶囊，hover 只把图标从 secondary 提到 primary。它落在数值框的正上方、与数值框右缘对齐 ——
    /// 卡头本身就在数值行上方，`Spacer` 把它推到这个卡的右缘。命中区 ≥ 18×18；`−2` 的尾距抵掉
    /// `NSTextField` 单元格向两侧各溢出的 2 pt，让图标的右缘与「数值框」的实际右缘落在同一条线上。
    private var autoBlackLevelButton: some View {
        Button {
            // The action writes through the session and asks for its own development; the row's
            // observed value follows the document, so there is no `@State` copy to update here.
            _ = loupe?.autoBlackOffset()
        } label: {
            Image(systemName: "wand.and.stars")
                .font(.system(size: 14))
                .foregroundStyle(autoBlackHovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .frame(width: 20, height: 18)
                .contentShape(Rectangle())
                .background(BlackLevelAutoProbeHost())
        }
        .buttonStyle(.plain)
        .padding(.trailing, -2)
        .onHover { autoBlackHovered = $0 }
        .disabled(autoAdjustWaitingForDecode)
        .help(autoAdjustWaitingForDecode ? Loc.t("等待解码…")
                                          : Loc.t("自动黑电平：把解码后的线性数据拉到非负"))
        .accessibilityLabel(Loc.t("自动黑电平"))
        .accessibilityIdentifier("inspector.blackLevel.auto")
    }

    /// 071: the 黑电平 card's one row, as data like every other row table.
    ///
    /// A `ToneRow` with one thing spelled out: `range` and the number the row shows are the
    /// **slider's** units (integers −10…+10), while `keyPath` is the document's field
    /// (`light.blackOffset`, −0.01…+0.01). `LightGroup.blackOffset(fromSlider:)` and
    /// `blackOffsetSliderPosition` are the conversion — see `blackLevelBinding`.
    ///
    /// The row is named 偏移 and the card 黑电平: the card is the control the user asked for
    /// (「加一个黑电平滑块」), the row is what the number is. Printing 黑电平 twice in a one-row card
    /// is the only alternative, and it reads like a bug.
    public static let blackLevelRows: [ToneRow] = [
        ToneRow(title: Loc.t("偏移"), range: LightGroup.blackOffsetSliderRange, format: "%.1f",
                shape: .linear, keyPath: \.light.blackOffset, decimals: 1, rounding: .asIs),
    ]

    /// 071: slider position ↔ document value. Position lives on a **0.1** grid (−10.0…+10.0, so the
    /// document's 1/1000 tick can be resolved to 1/10 000 of linear light — the owner's 「不是只能
    /// 取整数」); there is no `step:` (046), so the model does the snapping.
    private func blackLevelBinding(_ row: ToneRow) -> Binding<Double> {
        Binding(get: { LightGroup.blackOffsetSliderPosition(of: session.edit.light) },
                set: { position in
                    let offset = LightGroup.blackOffset(fromSlider: position)
                    session.applyEdit { $0[keyPath: row.keyPath] = offset }
                })
    }

    /// 白平衡 (派单 009): preset menu, the two absolute sliders, and the dropper.
    ///
    /// The whole section is one idea — *what is neutral?* — and its three controls are three answers:
    /// a known illuminant (menu), a number (sliders), or a sample (dropper). All three end in the same
    /// place: one `commitWhiteBalance` → one history snapshot → one development.
    private var whiteBalanceCard: some View {
        card(Section.whiteBalance.title, reset: { resetWhiteBalance() }) {
            presetRow
            divider
            ForEach(Self.whiteBalanceRows, id: \.title) { row in
                whiteBalanceRow(row)
            }
            dropperRow
            if let hint {
                Text(hint)
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .lineLimit(3)
            }
        }
    }

    private var colorCard: some View {
        toneCard(cardSpec(.color))
    }

    // MARK: 黑白 (S3.4, 2026-10-28)

    /// **黑白** — S3.4's two controls: the switch, and the eight 黑白混合 rows that decide how bright
    /// each hue lands in the grey.
    ///
    /// ```text
    /// ☑ 黑白                      S3.4's link exists only while this is on
    /// 红     −100…100             how much light 红 deposits in the print
    /// 橙 … 品红                   …one row per band, Lightroom's order
    /// ```
    ///
    /// Three rules, all inherited rather than re-implemented — that is the point of the card being
    /// built out of `sliderRow` and `bwRows`:
    ///
    ///   1. **关掉开关 = 八行置灰、不归零.** `enabled: on` is 细节's 解码模型 rule (`SliderRow`
    ///      `.disabled` + 0.42 opacity): the rows stop taking input and say so, and **no value is
    ///      written** — the mixes are inert while the switch is off (`HSLBand.mix` is rendered only
    ///      under `ColorGroup.blackAndWhite`), so switching back restores exactly what the user set.
    ///      Zeroing them here would make a toggle a destructive edit, and ⌘Z could not tell the two
    ///      apart.
    ///   2. **红 = 线性域.** The row's shape is `.linear` (`#FF375F`), because a mix is
    ///      `grey · 2^(m/100)` — **±1 stop of linear light** (`HSLBands.mixStopsPerFull`, and the
    ///      kernel's own note in `s3_4_bw.metal`), the number that says how much light a hue deposits
    ///      in the print. That is 071's third class: arithmetic on **linear** light, the same domain
    ///      黑电平's red names. It is *not* the HSL card's 亮度, which is ±1 stop of OKLab **perceptual**
    ///      lightness (`L · 2^(m/100)`, 8× the light) and is therefore blue; and it is not 黄, because
    ///      nothing here re-develops the RAW. One panel, two stops, two colours — the accent says which.
    ///   3. **一根滑杆 = 一条历史.** The drag writes every tick (`applyEdit`) and commits once on
    ///      release (`if !editing { session.commitEdit() }`); a typed number takes the same path; a
    ///      double-click on a name is `PanelResets.blackAndWhiteField(_:)` (one snapshot).
    ///
    /// The switch itself is **not** a `SliderRow`: a flag is not a number, and a two-position slider is
    /// a switch pretending to be a ruler. It is the panel's existing switch row (蒙版's 反转): a
    /// `.checkbox` `Toggle`, mini, 10 pt label. One click = one snapshot (`coalesce: false`), so 开/关
    /// cannot fold into the drag before it.
    private var blackAndWhiteCard: some View {
        let on = session.edit.color.blackAndWhite
        return card(Section.blackAndWhite.title, reset: { resetGroup(.blackAndWhite) }) {
            blackAndWhiteSwitchRow(isOn: on)
            ForEach(Self.bwRows, id: \.index) { row in
                sliderRow(row.title, bwMixBinding(row.index), row.range, row.format,
                          shape: row.shape,
                          decimals: row.decimals,
                          rounding: row.rounding,
                          editable: row.editable,
                          enabled: on,
                          accessibilityID: "inspector.blackAndWhite.\(row.title)",
                          onReset: { resets.blackAndWhiteField(row.index) }) { editing in
                    if !editing { session.commitEdit() }
                }
                .background(BlackAndWhiteProbeHost(rowID: row.title))
            }
        }
        // The card's own frame, for the layout test at the three widths (`BlackAndWhiteProbe.cardID`) —
        // a background, so it inherits the card's size and cannot change it.
        .background(BlackAndWhiteProbeHost(rowID: BlackAndWhiteProbe.cardID))
    }

    /// The card's first row: 「黑白」, drawn like every other switch in the panel (蒙版's 反转).
    ///
    /// The label lives *inside* the `Toggle`, so the checkbox and the word are one control (and one
    /// accessibility element) rather than a stray `Text` beside a box — 「点黑白」 means the switch,
    /// not the checkbox alone. The row takes the card's full width so it lines up with the eight heads
    /// below it; the layout test measures that frame at all three widths.
    private func blackAndWhiteSwitchRow(isOn: Bool) -> some View {
        Toggle(isOn: Binding(get: { session.edit.color.blackAndWhite },
                             set: { on in _ = resets.blackAndWhite(on) })) {
            Text(Section.blackAndWhite.title)
                .font(.system(size: SliderRowStyle.standard.labelSize,
                              weight: SliderRowStyle.standard.labelWeight))
                .foregroundStyle(.secondary)
        }
        .toggleStyle(.checkbox)
        .controlSize(.mini)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(Loc.t("黑白：S3.4 把彩色转成单色。关掉只是停用下面的混合——八个值都留着，重新打开就回来"))
        .accessibilityIdentifier("inspector.blackAndWhite.switch")
        .background(BlackAndWhiteProbeHost(rowID: BlackAndWhiteProbe.switchID, isOn: isOn))
    }

    /// One 黑白混合 row: which band it drives, and the numbers the row draws.
    ///
    /// A table for the same reason `ToneRow` is one: 「八根滑杆、每根 ±100、每根能输入、每根双击回 0」
    /// is then a value a test can hold, and the card cannot grow a ninth row (or lose a band) without
    /// the table saying so. The band `index` is here rather than a key path because the target is
    /// `color.bands[index].mix`, and the index is table state.
    public struct BWMixRow: Equatable {
        /// `0…7`, Lightroom's order: 红 橙 黄 绿 青 蓝 紫 品红.
        public var index: Int
        /// The row's label — the band's own name (`HSLBands.bandNames`), and the undo label.
        public var title: String
        public var range: ClosedRange<Double> = BWMixRow.travel
        /// The resting readout: whole units, like every other row that is not 曝光.
        public var format: String = "%.0f"
        /// 红 = 线性域 (see the card's note above): a mix is ±1 stop of **linear** light.
        public var shape: SliderShape = .linear
        /// 047: typeable, like every other row (no card opts out).
        public var editable: Bool = true
        /// 052: no decimals while editing — the number on screen is the number in the document.
        public var decimals: Int = 0
        /// 052: whole numbers, rounded away from zero, so a readout never reads smaller than the model.
        public var rounding: SliderRounding = .outward
        /// The document's grid: **1 unit**. The readout is an integer, so the stored mix is the number
        /// the user read — nothing downstream wants a 0.37 of a stop it cannot show.
        public var quantum: Double = 1

        /// ±100 — Lightroom's B&W mixer travel, and the unit `HSLBands.mix` defines (±100 = ±1 stop).
        public static let travel: ClosedRange<Double> = -100...100

        /// The field's default, from the model rather than a literal: `HSLBand()` is all zeros, i.e.
        /// "this hue deposits exactly its own lightness in the grey".
        public var defaultValue: Double { HSLBand().mix }
    }

    /// The eight rows, in draw order — one per band of `ColorGroup.bands`, named by the same table the
    /// HSL selector uses. `bwRows.count` is the card's slider count (the switch is the ninth row).
    public static let bwRows: [BWMixRow] = (0..<ColorGroup.bandCount).map { i in
        BWMixRow(index: i, title: HSLBands.bandNames[i])
    }

    /// The card's row count as one number: **1 switch + 8 mixes = 9**. Derived from the table, never a
    /// second literal, so `LayoutContractTests`' expectation moves with the card or not at all.
    public static var blackAndWhiteRowCount: Int { 1 + bwRows.count }

    /// `color.bands[band].mix` as a slider binding — the HSL card's closure pattern, for the same
    /// reason (`i` is table state, so there is no `WritableKeyPath`). The read side is the document's
    /// own value, so the number on screen is the number S3.4 is handed.
    private func bwMixBinding(_ band: Int) -> Binding<Double> {
        Binding(get: {
            guard session.edit.color.bands.indices.contains(band) else { return 0 }
            return session.edit.color.bands[band].mix
        }, set: { value in
            let stored = Self.quantized(value, quantum: 1)
            session.applyEdit { model in
                guard model.color.bands.indices.contains(band) else { return }
                model.color.bands[band].mix = stored
            }
        })
    }

    /// 派单 076 — **HSL**: eight band selectors, and the selected band's three sliders.
    ///
    /// The card is one idea in two rows: *which colour am I talking about* (the eight buttons, each
    /// drawn in the colour it names), and *what should happen to it* (色相 / 饱和 / 亮度, in the
    /// `HSLAxis` table). Everything about a row — typeable number, blue knob, double-click reset — is
    /// 047's contract, inherited from `sliderRow` rather than re-implemented here; the only thing this
    /// card adds is that a row's *target* is `color.bands[selected]`.
    ///
    /// **Blue** on purpose: `.knob` is the panel's "acts on the already-decoded render" class (060),
    /// which is exactly what S3.6 does — it runs in the display-referred domain, after the tone map.
    /// Yellow would claim a decode parameter and red a scene-linear one; neither is true.
    ///
    /// Selection is **view state** (`InspectorWorkspaceState.hslBand`): picking 绿 writes no document,
    /// takes no snapshot and moves no revision. The three sliders write through `applyEdit` on drag and
    /// commit once on release, like every other row.
    private var hslCard: some View {
        // 101: the ninth cell (全局) is index `ColorGroup.bandCount`; the eight bands keep 0…7.
        let band = min(max(workspaces.hslBand, 0), ColorGroup.bandCount)
        return card(Section.hsl.title, reset: { resets.hsl() }) {
            VStack(alignment: .leading, spacing: 6) {
                HSLBandStrip(selection: band) { workspaces.selectBand($0) }
                ForEach(HSLAxis.allCases, id: \.rawValue) { axis in
                    sliderRow(axis.title, hslBinding(axis, band: band), HSLAxis.range, "%.0f",
                              shape: .knob,
                              decimals: 0,
                              rounding: .outward,
                              editable: true,
                              accessibilityID: "inspector.hsl.\(axis.rawValue)",
                              onReset: { resets.hslField(band, axis) }) { editing in
                        if !editing { session.commitEdit() }
                    }
                }
            }
        }
    }

    /// `color.bands[band].hue/saturation/luminance` as a slider binding; band 8 is `color.global`
    /// (101, 「全局」), the same three axes across every hue.
    ///
    /// A closure, not a key path: the band index is view state, and `\EditModel.color.bands[i].hue`
    /// cannot be written as a `WritableKeyPath`. The read side is the document's own value (no draft
    /// copy), so the number on screen is the number the kernel is handed.
    private func hslBinding(_ axis: HSLAxis, band: Int) -> Binding<Double> {
        Binding(get: {
            let value: HSLBand?
            if band == ColorGroup.bandCount {
                value = session.edit.color.global
            } else if session.edit.color.bands.indices.contains(band) {
                value = session.edit.color.bands[band]
            } else {
                value = nil
            }
            switch axis {
            case .hue: return value?.hue ?? 0
            case .saturation: return value?.saturation ?? 0
            case .luminance: return value?.luminance ?? 0
            }
        }, set: { value in
            session.applyEdit { model in
                if band == ColorGroup.bandCount {
                    switch axis {
                    case .hue: model.color.global.hue = value
                    case .saturation: model.color.global.saturation = value
                    case .luminance: model.color.global.luminance = value
                    }
                    return
                }
                guard model.color.bands.indices.contains(band) else { return }
                switch axis {
                case .hue: model.color.bands[band].hue = value
                case .saturation: model.color.bands[band].saturation = value
                case .luminance: model.color.bands[band].luminance = value
                }
            }
        })
    }

    /// 140 — **点颜色**: a swatch strip (with the dropper at its end) and five rows.
    ///
    /// The rows are `PointColorAxis.allCases` (范围 / 过渡 / 色相 / 饱和 / 亮度), drawn through the
    /// panel's one `sliderRow`; the first two scale the YUV box (degrees of the old card's travel), the
    /// last three are the HSL card's own unitless ±100. `.knob` is the right accent: S3.6b runs on the
    /// display-referred frame, like S3.6/S3.8, not on the decode (yellow) or scene-light (red).
    ///
    /// **A sample alone does not make a pass.** The card's five rows write only the selected swatch;
    /// with no selection they write nothing. `PointColor.isActive` still decides the pipeline: a sample
    /// with all three adjustments at 0 has no S3.6b, by construction.
    private var pointColorCard: some View {
        let set = session.edit.color.point
        return card(Section.pointColor.title, reset: { resets.pointColor() }) {
            VStack(alignment: .leading, spacing: 6) {
                PointColorSwatchStrip(
                    set: set,
                    dropperArmed: pointDropperArmed,
                    onSelect: { index in
                        PointColorCommands(session: session).select(index)
                        pointHint = nil
                    },
                    onDelete: { index in
                        PointColorCommands(session: session).delete(at: index)
                        pointHint = nil
                    },
                    onDropper: { togglePointColorDropper() })
                    .accessibilityIdentifier("inspector.pointColor.strip")
                    .background(PointColorProbeHost(rowID: PointColorProbe.swatchID, set: set))

                if let pointHint {
                    Text(pointHint)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(PointColorAxis.allCases) { axis in
                    sliderRow(axis.title, pointColorBinding(axis), axis.range, axis.format,
                              shape: .knob,
                              decimals: 0,
                              rounding: .outward,
                              editable: true,
                              accessibilityID: "inspector.pointColor.\(axis.rawValue)",
                              onReset: { resets.pointColorField(axis) }) { editing in
                        if !editing { session.commitEdit(label: Loc.t("点颜色 {0}", String(describing: (axis.title)))) }
                    }
                    .background(PointColorProbeHost(rowID: axis.rawValue,
                                                    point: set?.activeSwatch))
                }
            }
        }
        .background(PointColorProbeHost(rowID: PointColorProbe.cardID, set: set))
        .onChange(of: session.anchorID) { _, _ in
            // 「切照片解除」: an armed one-shot belongs to the photo it was armed on.
            if pointDropperArmed {
                loupe?.cancelEyedropper()
                pointDropperArmed = false
                pointHint = nil
            }
        }
    }

    /// `color.point[active][axis]`, writing the selected swatch only. With no selection the sliders
    /// show the card's defaults and a drag is a no-op (there is no swatch to move yet).
    private func pointColorBinding(_ axis: PointColorAxis) -> Binding<Double> {
        Binding(get: {
            (session.edit.color.point?.activeSwatch ?? PointColor())[axis]
        }, set: { value in
            let stored = Self.quantized(value, quantum: 1)
            session.applyEdit { model in
                guard var set = model.color.point,
                      let index = set.active,
                      set.swatches.indices.contains(index) else { return }
                set.swatches[index][axis] = stored
                model.color.point = set
            }
        })
    }

    /// Arm the one-shot point dropper. One loupe handler exists, so arming this one disarms the
    /// white-balance dropper (and vice versa) instead of leaving two armed flags pointing at one slot.
    private func togglePointColorDropper() {
        guard let loupe else { return }
        if pointDropperArmed {
            loupe.cancelEyedropper()
            pointDropperArmed = false
            pointHint = nil
            return
        }
        if eyedropperArmed {
            loupe.cancelEyedropper()
            eyedropperArmed = false
            hint = nil
        }
        pointDropperArmed = true
        pointHint = Loc.t("点击画布上要调的颜色…")
        loupe.armPointColorEyedropper { outcome in applyPointColorDropper(outcome) }
    }

    /// The dropper's answer: one sample = one appended swatch = one history row. It writes only the
    /// YUV sample (`PointColorCommands`), never an adjustment, so an empty document's frame does not
    /// move. A too-pale pixel is refused by the model, with the user's own wording in the card.
    ///
    /// 256: the sample is **S3.6b's input**, one pixel of the frame on screen. The hint says so, so
    /// the new behaviour is distinguishable from the old decode-buffer reading.
    private func applyPointColorDropper(_ outcome: LoupeController.PointColorDropperOutcome) {
        switch outcome {
        case .sampled(let sample):
            pointDropperArmed = false
            switch PointColorCommands(session: session).sampleForPointColor(workingLinear: sample.rgb) {
            case .appended(let index):
                let stored = session.edit.color.point?.swatches.indices.contains(index) == true
                    ? session.edit.color.point?.swatches[index] : nil
                if let stored {
                    pointHint = String(format: Loc.t("已吸取 色框 %d · H %.0f° · C %.3f · %@"),
                                       index + 1, stored.sampleHue, stored.sampleChroma,
                                       outcome.hint)
                } else {
                    pointHint = Loc.t("已吸取 色框 {0} · ", String(describing: (index + 1))) + outcome.hint
                }
            case .rejectedLowChroma:
                pointHint = Loc.t("这里几乎没有颜色，换个位置点")
            case .full:
                pointHint = Loc.t("最多 8 个色框，先双击删除一个")
            }
        case .outsideImage, .notReady:
            pointDropperArmed = loupe?.isEyedropperArmed ?? false
            pointHint = outcome.hint
        }
    }

    /// 2026-10-28 (P0 色彩分级) — **色彩分级**: three wheels, 阴影 / 中间调 / 高光, each 色相 + 饱和 + 亮度.
    ///
    /// ```text
    /// 阴影      色相   −100…100      ±30° of OKLCh hue
    ///           饱和                  chroma × (1 + s/100)
    ///           亮度                  ±1 stop of linear light
    /// 中间调    色相 / 饱和 / 亮度    …the same three, for the band between the two windows
    /// 高光      色相 / 饱和 / 亮度    …and for everything above −1.2 EV
    /// ```
    ///
    /// The rows are the `gradeRows` table (3 regions × 3 axes). A caption row above each wheel is a
    /// plain `Text`: the card is *three wheels*, and a list of nine sliders with no seams would make the
    /// user read the region off the row title every time.
    ///
    /// ## Why three rows and not a circular picker
    ///
    /// Lightroom and darktable both draw a **disc** (hue as an angle, saturation as a radius: Lr's
    /// wheels, darktable's `colorbalance rgb` hue/chroma pad). This card draws two sliders and a gain
    /// instead, and the reasons are this panel's own furniture, not a shortcut:
    ///
    ///  1. **Every parameter in this panel is a `SliderRow`** (040/046/047/052): a typeable number, a
    ///     double-click reset, an accessibility identifier and a probe a test can measure. A disc has no
    ///     read-out, no keyboard input, no reset target and no accessibility tree — it would be the one
    ///     control in the panel that cannot be typed into or read by VoiceOver.
    ///  2. **Precision.** At the narrowest panel (244 pt of card content) a 40-pt disc is ≈ 19° per
    ///     point and ≈ 2.5 % of chroma per point — you cannot enter 「色相 +7」, and the two things a
    ///     grade is for (a small hue rotation, a small chroma change) are exactly the small ones. The
    ///     slider's travel is 0.3° and 1 % per unit, and `↵` types an exact number.
    ///  3. **The model stores a hue *offset*, not an angle** (`GradeWheel.hue` documents why): a disc
    ///     would have to draw a "centre = no shift" dot at its own middle, which is not what a colour
    ///     wheel looks like and would invite reading it as an absolute hue.
    ///  4. **Two axes, two numbers, two history rows.** A disc writes a pair, so a drag would be one
    ///     field that cannot say which of the two moved — and the timeline's 「色相 0 → +12」 row
    ///     (077) would become 「一对坐标」.
    ///  5. Nothing is lost: the disc *is* these two numbers, and a future picker can be added **above**
    ///     these rows as a shortcut that writes them (a swatch, like the HSL card's band strip), without
    ///     this card or the document changing at all.
    private var colorGradingCard: some View {
        card(Section.colorGrading.title, reset: { resetGroup(.colorGrading) }) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(GradeRegion.allCases) { region in
                    Text(region.title)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, region == .shadows ? 0 : 4)
                        .accessibilityIdentifier("inspector.colorGrading.section.\(region.rawValue)")
                    ForEach(Self.gradeRows.filter { $0.region == region }) { row in
                        sliderRow(row.title, gradeBinding(row), row.range, row.format,
                                  shape: row.shape,
                                  decimals: row.decimals,
                                  rounding: row.rounding,
                                  editable: row.editable,
                                  accessibilityID: "inspector.colorGrading.\(row.fieldKey)",
                                  onReset: { resets.colorGradingField(row) }) { editing in
                            if !editing { session.commitEdit(label: Self.gradeLabel(row)) }
                        }
                        .background(ColorGradingProbeHost(rowID: row.fieldKey))
                    }
                }
            }
        }
        .background(ColorGradingProbeHost(rowID: ColorGradingProbe.cardID))
    }

    /// The nine rows, in draw order: 阴影 → 中间调 → 高光, each 色相 → 饱和 → 亮度. Derived from the two
    /// enums, so the card and every test iterate the same list.
    public static let gradeRows: [GradeRow] = GradeRegion.allCases.flatMap { region in
        GradeAxis.allCases.map { axis in
            GradeRow(region: region, axis: axis, title: axis.title)
        }
    }

    /// The card's row count as one number — **9 = 3 wheels × 3 axes**, derived, never a second literal.
    public static var colorGradingRowCount: Int { gradeRows.count }

    /// The undo label for one drag: 「色彩分级 阴影」. **One wheel, one row** — a drag of 色相 and then
    /// 饱和 of the same wheel folds into it (`EditField.gestureClass` makes the wheel the class), and a
    /// different wheel is a different label, hence a different row.
    static func gradeLabel(_ row: GradeRow) -> String {
        "\(Section.colorGrading.title) \(row.region.title)"
    }

    /// One row's number, read and written through the document: `colorGrading.shadows.hue`.
    ///
    /// A closure rather than a key path because the pair (region, axis) is table state — the same reason
    /// the HSL card's binding takes a band index. The read side is the document's own value, so the
    /// number on screen is the number S3.8 is handed.
    private func gradeBinding(_ row: GradeRow) -> Binding<Double> {
        Binding(get: {
            session.edit[keyPath: row.region.wheel][row.axis]
        }, set: { value in
            let stored = Self.quantized(value, quantum: row.quantum)
            session.applyEdit { model in
                model[keyPath: row.region.wheel][row.axis] = stored
            }
        })
    }

    /// 派单 031 / 040 + 解码模型 (owner, 2026-10-27): 降噪 / 色彩降噪 / 细节 / 锐化, all four assigned to
    /// `CIRAWFilter`, under a row that says **which decoder** produces the pixels.
    ///
    /// Three rules make this card different from the tone sliders, and all three come from the same
    /// fact — **a tick here is a development, not a render**:
    ///
    ///  1. **The number is a slider position, and the travel is per axis (042).** 细节 is **0…30**
    ///     and `position / 10` is the `detailAmount` it assigns (Apple's 0…3, `CIRAWFilter.h:148-154`);
    ///     the other three are **0…100** and `position / 100` is their amount (0…1,
    ///     `h:115-138`). The *default* position is the body's own baseline on that axis, in that
    ///     axis' units (Leica 0/50/0/50, R5 sharpness 100, Sony ARW luminance NR 38), and a slider
    ///     sitting there assigns **nothing**. That is what keeps an untouched document
    ///     byte-identical, and why a resting colour-NR slider must not push a 0.0 into Apple's 0.5.
    ///  2. **Drag = preview rung, release = full size.** The thumb writes the document on every tick
    ///     (the canvas has to follow it), and the loupe rebuilds from the 0.5 rung while the slider is
    ///     held; 200 ms after the hand stops it develops full size and replaces the frame. One drag is
    ///     still **one** `EditHistory` snapshot, taken on release.
    ///  3. **The card opens with 解码模型** — the file's own version list (default `8`). Which rows are
    ///     greyed comes from `session.capabilities.detailAxes`: Apple's per-instance flags, read off
    ///     the filter that made the pixels on screen (`isColorNoiseReductionSupported` /
    ///     `isDetailSupported` / `isLuminanceNoiseReductionSupported` / `isSharpnessSupported`,
    ///     `CIRAWFilter.h:121/129/137/153`). On this machine's `9.dng` that is exactly **two** rows
    ///     inert — 色彩降噪 and 细节 (both move zero samples) — while 降噪 and 锐化 stay live (0.021 /
    ///     0.510 maxΔ). Before the first frame `DetailAxes.forDecoderVersion` stands in, so a v9
    ///     document opens correctly and a v8 one is live. Greyed is **not zeroed**: the *displayed*
    ///     position of an inert row is still the document's number or the body's baseline — what
    ///     changes under a version switch is the document itself, because
    ///     `PanelResets.decoderVersion` puts all four back on their defaults as part of the same edit
    ///     (a v9 document never carries a 色彩降噪 amount the new decoder cannot honour).
    ///
    /// **096 (2026-10-28): the card no longer ends with the two 色差 rows.** They moved to their own
    /// 校正 card, between this card and 效果 (the user's ask); the decoder rows above are unchanged.
    private var detailCard: some View {
        let baseline = detailBaselineValue
        let caps = session.capabilities
        let offered = caps?.supportedVersions ?? []
        let choice = chosenDecoderChoice(offered: offered, auto: caps?.autoVersion)
        let chosen = choice.spelling ?? chosenDecoderSpelling(offered: offered,
                                                             auto: caps?.autoVersion)
        let axes = Self.detailAxes(capabilities: caps,
                                   requested: chosen,
                                   document: session.edit.decoderVersion)
        return card(Section.detail.title, reset: { resetGroup(.detail) }) {
            decoderModelRow(choice: choice, offered: offered,
                            auto: caps?.autoVersion,
                            effective: caps?.effectiveVersion)
            divider
            ForEach(Self.detailContent.rows, id: \.axis) { row in
                sliderRow(row.title,
                          detailBinding(row.axis, baseline: baseline),
                          row.range,
                          row.format,
                          shape: row.shape,
                          editable: row.editable,
                          enabled: axes.isEnabled(row.axis),
                          accessibilityID: "inspector.detail.\(row.axis.rawValue)",
                          onReset: { resets.detail(row.axis) }) { editing in
                    if editing { beginDetailDrag() } else { commitDetail(title: row.title) }
                }
            }
            // 164 — 去摩尔纹: a fifth decoder amount (CIRAWFilter.moireReductionAmount). It is not a
            // `DetailAxis` case: the four-axis table is 031/040/042's contract and stays untouched.
            // v9 reports `isMoireReductionSupported == false`, so the row is greyed there exactly
            // like 色彩降噪 / 细节.
            sliderRow(Loc.t("去摩尔纹"),
                      moireBinding(baseline),
                      DetailSettings.moireRange,
                      "%.0f",
                      shape: .bar,
                      editable: true,
                      enabled: axes.moire,
                      accessibilityID: "inspector.detail.moire",
                      onReset: { resets.moire() }) { editing in
                if editing { beginDetailDrag() } else { commitDetail(title: Loc.t("去摩尔纹")) }
            }
        }
        // 096: the 色差 rows moved to `correctionCard`; this frame probe is the negative control for
        // the CA layout test (「两根行不在这张卡里」), not the rows' own card anchor.
        .background(ChromaticAberrationProbeHost(rowID: ChromaticAberrationProbe.detailCardID))
    }

    /// 2026-10-28 (096) — **校正**: the two 色差 rows on their own card, between 细节 and 效果.
    ///
    /// Nothing but the two rows: no divider, no sub-heading (the user's ask is 「校正卡片包括 色差 R、
    /// 色差 B」). The rows themselves are unchanged — `caRows` / `caSliderRow` are moved here verbatim,
    /// so the slider travel, the `.linear` accent, one history row on release and the S0 re-render all
    /// stay as they were on 细节.
    private var correctionCard: some View {
        toneCard(cardSpec(.correction))
    }

    /// 179 — **校准**: 阴影色调 + 红/绿/蓝 各自的 色相/饱和, drawn entirely from its spec card.
    ///
    /// Seven plain rows over `calibration.*` — the document stores the panel's own −100…+100, so
    /// there is no slider↔parameter mapping here (which is what 校正's rows need and this card does
    /// not). A double-click on a row name resets that number, on the card title resets all seven:
    /// both come from `PanelCardSpec` + `PanelResets.Group.calibration`, one table.
    private var calibrationCard: some View {
        toneCard(cardSpec(.calibration))
    }

    /// 164 — **细节**: 纹理 / 清晰度 (moved here from 效果) and the two new non-Bayer denoises.
    ///
    /// A spec card like 校正: every row is a `ToneRow` over `effects`, so a double-click on the
    /// title resets exactly these four numbers (`PanelResets.Group.detailFX`) and nothing on 开发,
    /// 校正 or 效果. The stage is S3.9, in the display-referred frame, between 色彩分级 and 暗角.
    private var detailFXCard: some View {
        toneCard(cardSpec(.detailFX))
    }

    /// 「已自动应用配置文件」 when the photo's own file carries lens corrections.
    ///
    /// One read of the anchor's headers (`LensProfile.read`), not per-body-pass: the profile is a
    /// property of the file, and the slider rows do not need it.
    private var autoProfileNote: String? {
        InspectorView.autoProfileNote(for: session.currentPhotoURL)
    }

    /// The note's text, as a pure function so the criterion is testable without a rendered card.
    public static func autoProfileNote(for url: URL?) -> String? {
        guard let url, let profile = LensProfile.read(from: url), !profile.planes.isEmpty else {
            return nil
        }
        // A file whose planes agree is corrected by Apple's own decode; one whose planes disagree is
        // corrected by our S0 warp. Both are "applied from the file", which is what the note claims.
        return Loc.t("已自动应用配置文件")
    }

    /// 2026-10-28 (078 B8 / 096) — **色差**: the two lateral-CA rows, now in the 校正 card.
    ///
    /// ```text
    /// 色差 R   −100…100   S0: red's radial ratio α_R (> 0 = the red image is larger, pull it in)
    /// 色差 B   −100…100   S0: blue's, the same convention
    /// ```
    ///
    /// **Why they have a card of their own (096).** 029 put CA in S0 and left it with no UI at all;
    /// 078 B8 drew the two rows at the end of 细节. The user then moved them out: 「色散从细节中移出，
    /// 单独放置到校正卡片中，校正卡片目前放在「细节」「效果」的中间」. The rows are S0 render work
    /// rather than decoder amounts, so 校正 is the card's only content.
    ///
    /// **The two rows are not decoder rows, and the card says so by behaviour, not by a note:** they
    /// commit on release like every render row (`if !editing { session.commitEdit(…) }`), they are
    /// never greyed by `axes`, and their travel is the slider's −100…+100 rather than α's ±0.005 —
    /// the number on screen is `OpticsGroup.sliderPosition(forAlpha:)` and the document holds
    /// `OpticsGroup.alpha(fromSlider:)`, one conversion in one place (the 071 黑电平 rule). A tick
    /// re-runs S0 and everything below it; that is why the card has no decoder rows above them — the
    /// 校正 card is a re-*render* only.
    ///
    /// The colour is `.linear` (red `#FF375F`) — 071's third class, "arithmetic on the scene-linear
    /// buffer". S0 samples the decoded linear image radially; it is the same class as the 黑电平 trim
    /// and not a display-domain render control (Light's six rows).
    /// 179 — **校准**'s seven rows: 阴影色调, then a 色相/饱和 pair per primary.
    ///
    /// `.linear` is 071's third class — "arithmetic on the scene-linear buffer" — the same accent the
    /// 色差 rows and 黑电平 carry: the matrix multiplies S1's output, and the shadow tint's window is
    /// read on scene-linear luminance. The panel's unit **is** the document's (a hue is a hue), so
    /// `+30` here is `+30` in the file and `+30°` on the wheel; nothing on this card is a ratio.
    public static let calibrationRows: [ToneRow] = [
        ToneRow(title: Loc.t("阴影色调"), range: CalibrationGroup.sliderRange, format: "%.0f",
                shape: .linear, keyPath: \.calibration.shadowTint),
        ToneRow(title: Loc.t("红 色相"), range: CalibrationGroup.sliderRange, format: "%.0f",
                shape: .linear, keyPath: \.calibration.redHue),
        ToneRow(title: Loc.t("红 饱和"), range: CalibrationGroup.sliderRange, format: "%.0f",
                shape: .linear, keyPath: \.calibration.redSat),
        ToneRow(title: Loc.t("绿 色相"), range: CalibrationGroup.sliderRange, format: "%.0f",
                shape: .linear, keyPath: \.calibration.greenHue),
        ToneRow(title: Loc.t("绿 饱和"), range: CalibrationGroup.sliderRange, format: "%.0f",
                shape: .linear, keyPath: \.calibration.greenSat),
        ToneRow(title: Loc.t("蓝 色相"), range: CalibrationGroup.sliderRange, format: "%.0f",
                shape: .linear, keyPath: \.calibration.blueHue),
        ToneRow(title: Loc.t("蓝 饱和"), range: CalibrationGroup.sliderRange, format: "%.0f",
                shape: .linear, keyPath: \.calibration.blueSat),
    ]

    public static let caRows: [ToneRow] = [
        ToneRow(title: Loc.t("色差 R"), range: OpticsGroup.sliderRange, format: "%.0f",
                shape: .linear, keyPath: \.optics.caRed),
        ToneRow(title: Loc.t("色差 B"), range: OpticsGroup.sliderRange, format: "%.0f",
                shape: .linear, keyPath: \.optics.caBlue),
    ]

    /// One 色差 row: the panel's row, the slider↔α translation, and the frame probe.
    ///
    /// `row.keyPath` is the document field the row *owns*; the binding writes it as
    /// `alpha(fromSlider:)` of the position the thumb (or a typed number) produced, so the readout,
    /// the key material and the kernel's uniform carry one value.
    private func caSliderRow(_ row: ToneRow,
                             accessibilityPrefix: String = "inspector.detail") -> some View {
        sliderRow(row.title, caBinding(row), row.range, row.format,
                  shape: row.shape,
                  decimals: row.decimals,
                  rounding: row.rounding,
                  editable: row.editable,
                  accessibilityID: "\(accessibilityPrefix).\(row.title)",
                  onReset: { resets.field(row.keyPath, label: row.title) }) { editing in
            // A render row: one drag = one history row, taken on release.
            if !editing { session.commitEdit(label: row.title) }
        }
        .background(ChromaticAberrationProbeHost(rowID: row.title))
    }

    /// 色差's slider position ↔ document α. The row's `range` and its readout are the **slider's**
    /// units (integers −100…+100); `row.keyPath` is `optics.caRed` / `optics.caBlue` (±0.005), and
    /// `OpticsGroup`'s two mapping functions are the only conversion — the same split 黑电平's
    /// `blackLevelBinding` makes, and the reason a typed `5` stores `0.00025` while the row says `5`.
    private func caBinding(_ row: ToneRow) -> Binding<Double> {
        Binding(get: { OpticsGroup.sliderPosition(forAlpha: session.edit[keyPath: row.keyPath]) },
                set: { position in
                    let alpha = OpticsGroup.alpha(fromSlider: position)
                    session.applyEdit { $0[keyPath: row.keyPath] = alpha }
                })
    }

    /// 「解码模型」 — **the file's own version list**, one item per `supportedDecoderVersions` entry.
    ///
    /// Why a list and not V8/V9: on this machine's SL3 DNG the list is
    /// `6.dng, 7, 7.dng, 8, 8.dng, 9.dng`, and `8` and `8.dng` are *different decodes*
    /// (`08193a35…` vs `a15055fa…`, and the four detail axes swap validity between them). A two-way
    /// V8/V9 switch would hide both facts, so the label keeps the spelling and only annotates the
    /// container: `8`, `8 (DNG)`, `9 (DNG)`.
    ///
    /// The line underneath is the **read-back**, never the request: `session.capabilities.effectiveVersion`
    /// is what the filter reported *after* the assignment, so a version this file cannot honour says
    /// `已退回 v8` instead of the panel claiming something that did not run.
    private func decoderModelRow(choice: DecoderModelChoice, offered: [String], auto: String?,
                                 effective: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: SliderRowStyle.standard.headSpacing) {
                Text(Loc.t("解码模型"))
                    .font(.system(size: SliderRowStyle.standard.labelSize,
                                  weight: SliderRowStyle.standard.labelWeight))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Picker(Loc.t("解码模型"), selection: Binding(get: { choice },
                                                     set: { picked in
                                                         switch picked {
                                                         case .auto:
                                                             _ = resets.decoderPolicy(
                                                                 .auto, offered: offered, auto: auto)
                                                         case .spelling(let spelling):
                                                             let policy = DecoderVersionPolicy
                                                                 .pinning(spelling) ?? .auto
                                                             _ = resets.decoderPolicy(
                                                                 policy, spelling: spelling,
                                                                 offered: offered, auto: auto)
                                                         }
                                                     })) {
                    ForEach(Self.decoderModelChoices(chosen: choice, offered: offered),
                            id: \.self) { item in
                        Text(item.label).tag(item)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.mini)
                .frame(width: 96, alignment: .trailing)
                .accessibilityIdentifier("inspector.detail.decoderModel")
            }
            if case .auto = choice {
                let note = Self.decoderModelAutoNote(
                    resolved: session.edit.resolvedDecoderVersion ?? auto,
                    effective: effective)
                Text(note)
                    .font(.system(size: 9))
                    .foregroundStyle(Self.decoderModelAutoWasDowngraded(
                        resolved: session.edit.resolvedDecoderVersion ?? auto,
                        effective: effective)
                                     ? AnyShapeStyle(.orange) : AnyShapeStyle(.tertiary))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("inspector.detail.decoderModel.effective")
            } else if let note = Self.decoderModelNote(requested: session.edit.decoderVersion,
                                                       effective: effective) {
                Text(note)
                    .font(.system(size: 9))
                    .foregroundStyle(Self.decoderModelWasDowngraded(requested: session.edit.decoderVersion,
                                                                   effective: effective)
                                     ? AnyShapeStyle(.orange) : AnyShapeStyle(.tertiary))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("inspector.detail.decoderModel.effective")
            }
        }
    }

    /// 派单 051: 曲线 — the S1.7 HDR curve, visible and draggable for the first time.
    ///
    /// The card is deliberately thin: `CurvePanel` owns every interaction and the arithmetic behind
    /// it, and the two things the card adds are 047's conventions — **double-click the title = 全部复位
    /// in one snapshot** (`PanelResets.curve()`), and the undo label is the card's own title.
    ///
    /// The two buttons in the panel's corner do the narrower of the same two verbs (`复位本通道` /
    /// `全部复位`), so the title and the button cannot mean different things.
    private var curveCard: some View {
        card(Section.curve.title, reset: { resets.curve() }) {
            CurvePanel(session: session)
        }
    }

    /// 2026-10-28 — **效果**: 纹理 / 清晰度 / 去雾 + 颗粒 — Lightroom's Effects card, and the
    /// Presence triple 078 P0-6 was missing.
    ///
    /// **暗角的三行不在这张卡里**（2026-10-30 更正）：它们在 **校正** 卡，
    /// `correctionRows = caRows + vignetteRows`，见 `PanelCardSpec.correctionCard`。
    /// 这里原先的注释把暗角算进了效果卡，与实现不符；用户指出「多个文档口径不统一」后按代码改正。
    ///
    /// ```text
    /// 纹理       −100…100       S3.8: the guided-filter residual in the 2…8 px band
    /// 清晰度     −100…100       S3.8: the same residual at a few percent of the frame
    /// 去雾       −100…100       S3.8: dark channel prior; negative adds the veil back
    /// ─────────────────────────
    /// 颗粒数量      0…100         S3.7: the grain's standard deviation, 0 = no grain
    /// 颗粒大小      0…100         the cell, in frame fractions
    /// 颗粒粗糙度    0…100         how much of the finer octave is mixed in
    /// 种子          0…999         the hash's only free variable
    /// ```
    ///
    /// **One card, not two.** The two blocks are the pipeline's S3.8 and S3.7 and could have been
    /// split, but the ask was Lightroom's Effects *card*, and the user resets the card as one thing —
    /// one double-click on 「效果」 puts all seven numbers back in **one** snapshot. The `divider`
    /// between the blocks is the only thing the split is worth: it says "two stages" without making
    /// the user find a second card for a look that is one decision (detail shaped *and* grained).
    ///
    /// **The card stores nothing.** Every number comes from and goes to `effects` through
    /// `effectsRows`' key paths — there is no second copy of a value here, no draft, no local mirror
    /// of a default: the row range *is* the kernel's range and the row default *is*
    /// `EditModel.neutral[keyPath:]`. A drag writes the document on every tick and commits one history
    /// entry on release, like every other render card (`if !editing { session.commitEdit() }`).
    private var effectsCard: some View {
        toneCard(cardSpec(.effects))
    }

    // MARK: - 125: one table per card

    /// The card spec that owns `section` — shipped `PanelCardSpec.all` unless a test injected a
    /// variant (the migration drill in `PanelRowSpecTests` moves rows by handing in a different list,
    /// not by editing any view code).
    private func cardSpec(_ section: Section) -> PanelCardSpec {
        if let injected = injectedCardSpecs.first(where: { $0.section == section }) { return injected }
        return PanelCardSpec.all.first { $0.section == section } ?? PanelCardSpec.lightCard
    }

    /// **A card drawn from its spec.** This is the only body these four cards have: their rows, the
    /// dividers between blocks and the whole-card reset all come from `PanelCardSpec`, so moving a row
    /// from one card to another is one edit in one table (125).
    /// - extraRow: 320 — one more row under the spec's blocks, after a divider. `nil` for every card
    ///   that has only document parameters; the Light card passes 「最高亮度」, which is a **preference**
    ///   and has no `ToneRow`/keyPath to sit in the table. A view, not a row spec, because there is
    ///   nothing for the reset switch (`resets.group`) to write — the row owns its own default.
    private func toneCard(_ spec: PanelCardSpec, extraRow: AnyView? = nil) -> some View {
        card(spec.section.title, reset: { resets.group(spec) },
             accessory: { toneCardAccessory(spec) }) {
            ForEach(Array(spec.blocks.enumerated()), id: \.offset) { index, block in
                if index > 0 { divider }
                ForEach(block.rows, id: \.title) { row in
                    toneCardRow(row, in: spec)
                }
            }
            if let extraRow {
                divider
                extraRow
            }
        }
        .background { toneCardProbe(spec.section) }
    }

    /// 121 — the file arrived with its own corrections. DNG carries them as opcodes
    /// (WarpRectilinear, and Panasonic's own in RW2), which Apple's decoder applies on its own — or,
    /// when the planes disagree, our S0 warp does. Either way the user dialled in none of it, so the
    /// card says so instead of leaving three sliders at 0 and implying nothing happened.
    @ViewBuilder
    private func toneCardAccessory(_ spec: PanelCardSpec) -> some View {
        if spec.section == .light {
            // 422 — the 明暗 card's 自动调节, drawn exactly like 黑电平's 自动 (one button family).
            autoLightButton
        } else if spec.section == .color {
            // 496 — the 色彩 card's 自动颜色, the third member of the same wand-button family.
            autoColorButton
        } else if spec.section == .correction {
            HStack(spacing: 4) {
                if let note = autoProfileNote {
                    Text(note)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .accessibilityIdentifier("inspector.correction.autoProfile")
                }
                autoCorrectionCAButton
                autoCorrectionVignetteButton
            }
        }
    }

    /// 448 — the 自动 actions queue behind the full-rung RAW decode. While they do, both wand buttons
    /// are disabled and say why; the state is the loupe's observable bit, not a copy in this view.
    private var autoAdjustWaitingForDecode: Bool {
        loupe?.autoAdjustWait.isWaitingForDecode == true
    }

    /// 422 — 「明暗」标题行右侧的 自动调节 (the same bare-icon family as 自动黑电平).
    ///
    /// 14 pt `wand.and.stars`, no bottom, no border, no capsule; hover only lifts the icon from
    /// secondary to primary. The hit area is ≥ 18×18, and the −2 tail padding cancels the 2 pt a
    /// `NSTextField` cell overhangs on each side, so the icon's right edge lands on the value column's
    /// own right edge — the geometry `BlackLevelCardTests` measures for the other one.
    ///
    /// The action is `LoupeController.autoLight()`: it measures through the frame's own graph, writes
    /// the seven fields and commits **one** snapshot. Nothing is mirrored into `@State` here — the rows
    /// observe the document, so they follow the plan by themselves.
    private var autoLightButton: some View {
        Button {
            _ = loupe?.autoLight()
        } label: {
            Image(systemName: "wand.and.stars")
                .font(.system(size: 14))
                .foregroundStyle(autoLightHovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .frame(width: 20, height: 18)
                .contentShape(Rectangle())
                .background(LightAutoProbeHost())
        }
        .buttonStyle(.plain)
        .padding(.trailing, -2)
        .onHover { autoLightHovered = $0 }
        .disabled(autoAdjustWaitingForDecode)
        .help(autoAdjustWaitingForDecode ? Loc.t("等待解码…")
                                          : Loc.t("自动调节：按纹理损失安排曝光、高光、白色、黑色与对比"))
        .accessibilityLabel(Loc.t("自动调节"))
        .accessibilityIdentifier("inspector.light.auto")
    }

    /// 496 — 「色彩」标题行右侧的 自动颜色, the same bare-icon family as 自动调节 / 自动黑电平.
    ///
    /// Geometry, hover, hit area and probe are copied item for item from `autoLightButton`; the only
    /// differences are the label and the verb. The action is `LoupeController.autoColor()` — the same
    /// path the right-click row and 「全部自动」 use, so there is no second plan to drift.
    ///
    /// A detached panel has no loupe; the button stays visible and is disabled rather than hiding a
    /// control the user went looking for (the Light card keeps its wand visible too).
    private var autoColorButton: some View {
        Button {
            _ = loupe?.autoColor()
        } label: {
            Image(systemName: "wand.and.stars")
                .font(.system(size: 14))
                .foregroundStyle(autoColorHovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .frame(width: 20, height: 18)
                .contentShape(Rectangle())
                .background(LightAutoProbeHost())
        }
        .buttonStyle(.plain)
        .padding(.trailing, -2)
        .onHover { autoColorHovered = $0 }
        .disabled(loupe == nil || autoAdjustWaitingForDecode)
        .help(autoColorHelp)
        .accessibilityLabel(Loc.t("自动颜色"))
        .accessibilityIdentifier("inspector.color.auto")
    }

    /// 785 — 「校正」标题行右侧的 自动色差: the same bare-icon family as 自动调节 / 自动颜色.
    ///
    /// Geometry, hover, hit area, disabled state and probe shape are copied item for item from
    /// `autoColorButton`; the action is `LoupeController.autoLateralCA()` — estimate lateral CA and
    /// write the measurable channels into the two sliders, one history row.
    private var autoCorrectionCAButton: some View {
        Button {
            _ = loupe?.autoLateralCA()
        } label: {
            Image(systemName: "wand.and.stars")
                .font(.system(size: 14))
                .foregroundStyle(autoCAHovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .frame(width: 20, height: 18)
                .contentShape(Rectangle())
                .background(CorrectionAutoProbeHost(kind: "ca"))
        }
        .buttonStyle(.plain)
        .padding(.trailing, -2)
        .onHover { autoCAHovered = $0 }
        .disabled(loupe == nil || autoAdjustWaitingForDecode)
        .help(autoAdjustWaitingForDecode ? Loc.t("等待解码…")
                                          : Loc.t("自动色差：估计横向色散并写入两根滑杆"))
        .accessibilityLabel(Loc.t("自动色差"))
        .accessibilityIdentifier("inspector.correction.autoCA")
    }

    /// 785 — 「校正」标题行右侧的 自动暗角: same bare-icon family and geometry as 自动色差.
    ///
    /// The action is `LoupeController.autoVignette()` — estimate lens vignetting and write all three
    /// vignette sliders absolutely, one history row.
    private var autoCorrectionVignetteButton: some View {
        Button {
            _ = loupe?.autoVignette()
        } label: {
            Image(systemName: "wand.and.stars")
                .font(.system(size: 14))
                .foregroundStyle(autoVignetteHovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .frame(width: 20, height: 18)
                .contentShape(Rectangle())
                .background(CorrectionAutoProbeHost(kind: "vignette"))
        }
        .buttonStyle(.plain)
        .padding(.trailing, -2)
        .onHover { autoVignetteHovered = $0 }
        .disabled(loupe == nil || autoAdjustWaitingForDecode)
        .help(autoAdjustWaitingForDecode ? Loc.t("等待解码…")
                                          : Loc.t("自动暗角：估计镜头暗角并写入三个滑杆"))
        .accessibilityLabel(Loc.t("自动暗角"))
        .accessibilityIdentifier("inspector.correction.autoVignette")
    }

    /// 496b — the help string, named once so the waiting and ready states cannot disagree.
    ///
    /// 501 deleted `LoupeController.autoColorHelpText` together with the right-click 「自动颜色」 row,
    /// so the "why was this 0" explanation now rides the same observable the menu reads:
    /// `lastAutoColorNoOpReasonForTesting`. A press that moved (or no press yet) leaves it `nil`,
    /// which is exactly the "here is what I do" text.
    var autoColorHelp: String {
        Self.autoColorHelpText(for: loupe?.lastAutoColorNoOpReasonForTesting,
                               waitingForDecode: autoAdjustWaitingForDecode)
    }

    /// The mapping itself, static so the test reads the same strings the button shows instead of a copy.
    static func autoColorHelpText(for reason: LoupeController.AutoColorNoOpReason?,
                                  waitingForDecode: Bool) -> String {
        if waitingForDecode { return Loc.t("等待解码…") }
        switch reason {
        case .tooGrey:
            return Loc.t("自动颜色：画面几乎没有颜色，未写入")
        case .alreadySaturated:
            return Loc.t("自动颜色：解出的数值与当前相同，未写入")
        case nil:
            return Loc.t("自动颜色：按彩度中位数与 95 分位同时调整自然饱和度与饱和度")
        }
    }

    /// The card's own frame probe — a background, so it inherits the card's size and cannot change it.
    @ViewBuilder
    private func toneCardProbe(_ section: Section) -> some View {
        switch section {
        case .correction:
            ChromaticAberrationProbeHost(rowID: ChromaticAberrationProbe.cardID)
        case .effects:
            EffectsRowProbeHost(rowID: EffectsRowProbe.cardID)
        default:
            EmptyView()
        }
    }

    /// One spec row. The row's *style* (CA's slider↔α mapping, the effects frame probe, or a plain
    /// direct binding) and its accessibility prefix both come from the spec's section/block, so a row
    /// that moves to another card is drawn the way that card draws its rows.
    @ViewBuilder
    private func toneCardRow(_ row: ToneRow, in spec: PanelCardSpec) -> some View {
        let prefix = spec.accessibilityPrefix(for: row)
        switch spec.rowStyle(for: row) {
        case .chromaticAberration:
            caSliderRow(row, accessibilityPrefix: prefix)
        case .effects:
            effectsSliderRow(row, accessibilityPrefix: prefix)
        case .plain:
            sliderRow(row.title, binding(row.keyPath, quantum: row.quantum), row.range, row.format,
                      shape: row.shape,
                      decimals: row.decimals,
                      rounding: row.rounding,
                      editable: row.editable,
                      accessibilityID: "\(prefix).\(row.title)",
                      onReset: { resets.field(row.keyPath, label: row.title) }) { editing in
                // Drag end = one edit action = one history snapshot (never per tick).
                if !editing { session.commitEdit() }
            }
        }
    }

    /// One 效果 row: the panel's own `sliderRow`, plus the frame probe the layout tests measure. The
    /// probe is a background so it cannot change the row's size (`CropRowProbe`'s pattern).
    private func effectsSliderRow(_ row: ToneRow,
                                  accessibilityPrefix: String = "inspector.effects") -> some View {
        sliderRow(row.title, binding(row.keyPath, quantum: row.quantum), row.range, row.format,
                  shape: row.shape,
                  decimals: row.decimals,
                  rounding: row.rounding,
                  editable: row.editable,
                  accessibilityID: "\(accessibilityPrefix).\(row.title)",
                  onReset: { resets.field(row.keyPath, label: row.title) }) { editing in
            if !editing { session.commitEdit() }
        }
        .background(EffectsRowProbeHost(rowID: row.title))
    }

    /// 派单 040: the card prints **nothing** under its sliders.
    ///
    /// The constant is the machine-readable form of that sentence (`nil` = no footer), and the panel
    /// test also walks the rendered card for any 基线 / 解码 / v9 label: a line that came back as view
    /// text would be caught there, not here.
    public static let detailFooterText: String? = nil

    /// The 细节 card's four rows, as data — what the view iterates, in order, with the travel and the
    /// number format each row draws.
    ///
    /// 040's「下面解码参数什么的不用展示」is the reason this is a list of rows and not a view that also
    /// knows how to print a note: the card's decoder half is these four titles plus a number per row,
    /// so a test can hold the whole surface (`DetailSectionTests.testTheCardPrintsNoDecoderProse`).
    /// Since 096 `caRows` (色差 R / 色差 B) no longer belong to this card; they have their own 校正
    /// card and are still not part of this table.
    public static let detailContent = DetailCardContent.standard

    /// **Which item is on screen.** The document's own spelling, else the file's default choice
    /// (`8` when the file offers it — the D2′ default, which is also what `nil` decodes to).
    ///
    /// `offered` is empty until the first development lands (the list arrives with
    /// `DecoderCapabilities.supportedVersions`), in which case `8` is shown and the note stays silent.
    /// 555 Phase 3 — the 「解码模型」 Picker's items: **自动** first, then the file's own spellings.
    ///
    /// `.auto` is a *policy*, not a spelling: choosing it stores 自动 + the resolved result, and the
    /// sub-line says what that resolved to. A spelling pins its family (`.v8` / `.v9`); a spelling
    /// the three-way policy cannot name (`7.dng`) is stored as the legacy pin, exactly as before.
    public enum DecoderModelChoice: Hashable, Sendable {
        case auto
        case spelling(String)

        public var label: String {
            switch self {
            case .auto: return Loc.t("自动")
            case .spelling(let spelling): return InspectorView.decoderVersionLabel(spelling)
            }
        }

        public var spelling: String? {
            if case .spelling(let spelling) = self { return spelling }
            return nil
        }
    }

    /// The document's item: 自动 exactly when the policy is 自动 **and** no spelling is pinned.
    /// A pre-555 document has a stored spelling and no resolved result — it was a hand pick, so the
    /// picker shows that spelling, not 自动.
    public static func decoderModelChoice(policy: DecoderVersionPolicy, stored: String?,
                                          offered: [String], auto: String?) -> DecoderModelChoice {
        if policy == .auto, stored == nil { return .auto }
        return .spelling(stored ?? auto ?? defaultDecoderSpelling(offered: offered))
    }

    /// 自动 first, then the file's list in the file's order (the chosen spelling is guaranteed
    /// present, so a document from another body still shows what it asks for).
    public static func decoderModelChoices(chosen: DecoderModelChoice,
                                           offered: [String]) -> [DecoderModelChoice] {
        var list: [DecoderModelChoice] = [.auto]
        let spelling = chosen.spelling ?? defaultDecoderSpelling(offered: offered)
        for item in decoderChoices(chosen: spelling, offered: offered)
        where !list.contains(.spelling(item)) {
            list.append(.spelling(item))
        }
        return list
    }

    private func chosenDecoderChoice(offered: [String], auto: String?) -> DecoderModelChoice {
        Self.decoderModelChoice(policy: session.edit.decoderVersionPolicy,
                                stored: session.edit.decoderVersion,
                                offered: offered, auto: auto)
    }

    private func chosenDecoderSpelling(offered: [String], auto: String?) -> String {
        Self.chosenDecoderSpelling(stored: session.edit.decoderVersion, offered: offered, auto: auto)
    }

    /// The sub-line for 自动: 「自动 · 9.dng」. The effective spelling wins once a frame has landed —
    /// the pixels are the truth — and `resolved` is the fallback before the first frame.
    public static func decoderModelAutoNote(resolved: String?, effective: String?) -> String {
        let spelling = effective ?? resolved
        guard let spelling, !spelling.isEmpty else { return Loc.t("自动") }
        return "\(Loc.t("自动")) · \(spelling)"
    }

    /// A silent rewrite of an automatic request is still a downgrade worth colouring orange.
    public static func decoderModelAutoWasDowngraded(resolved: String?, effective: String?) -> Bool {
        guard let resolved, let effective else { return false }
        return resolved != effective
    }

    /// **Which item is on screen**, as one pure function: the document's own spelling, else the 409
    /// automatic choice for this file, else the file's default choice.
    ///
    /// 425 — the middle step is the fix. The 409 rule runs at decode time and the document stays
    /// `nil`, so before this the picker fell straight through to `defaultDecoderSpelling` and displayed
    /// `8` on a file that was actually decoded at `9.dng` (the user saw 「选择框固定在了 8」 while the
    /// pixels were v9). `auto` is `DecoderCapabilities.autoVersion`, i.e. the rule's answer for a
    /// document that asks for nothing — **not** `requestedVersion`, which is this decode's own final
    /// request and differs whenever the document chose explicitly or the decode is a measurement.
    ///
    /// An explicit document choice always wins, so a user who picked `8` on a high-ISO file keeps
    /// seeing `8`. `auto == nil` (the rule does not upgrade) and "no capabilities yet" both land on
    /// `defaultDecoderSpelling` — the pre-first-frame answer is still `8`.
    public static func chosenDecoderSpelling(stored: String?, offered: [String], auto: String?) -> String {
        if let stored { return stored }
        if let auto, !auto.isEmpty { return auto }
        return defaultDecoderSpelling(offered: offered)
    }

    /// What the picker lists: the file's own versions in the file's own order, with the current
    /// spelling guaranteed present (a document from another body may name one this file lacks — it must
    /// still be visible, because *that* is what the read-back is about to report).
    public static func decoderChoices(chosen: String, offered: [String]) -> [String] {
        var list = offered
        if list.isEmpty { list = [chosen] }
        if !list.contains(chosen) { list.insert(chosen, at: 0) }
        return list
    }

    /// The menu label: the spelling, with the container called out — `8` and `8 (DNG)` are different
    /// decodes and the user has to be able to tell which one is selected.
    public static func decoderVersionLabel(_ spelling: String) -> String {
        spelling.hasSuffix(".dng") ? String(spelling.dropLast(4)) + " (DNG)" : spelling
    }

    /// The default choice for a file: **`8` when it is offered** (the version every document used
    /// before this row existed). Otherwise the nearest version on the older side, else the oldest —
    /// and with no list at all, `8`. On such a file the document stays `nil`, so Apple's own default
    /// runs and the read-back line is the only thing that claims a version.
    public static func defaultDecoderSpelling(offered: [String]) -> String {
        if offered.isEmpty || offered.contains("8") { return "8" }
        func number(_ s: String) -> Int { Int(s.prefix(while: { $0.isNumber })) ?? 0 }
        let sorted = offered.sorted { number($0) < number($1) }
        return sorted.last(where: { number($0) < 8 }) ?? sorted.first ?? "8"
    }

    /// The card's four rows: **capabilities first**, the version table only as a fallback.
    ///
    /// ① `capabilities.detailAxes` when there is one — that is Apple's own per-instance answer, read
    /// off the filter that produced the pixels on screen, and the *same field* the develop's veto
    /// consumes. Nothing else in the app may re-derive it.
    ///
    /// ② Otherwise the coarse `DetailAxes.forDecoderVersion` table, keyed by the spelling that is
    /// most likely to run: the document's request (there is no read-back before the first frame), else
    /// the picker's choice, else v8. This is only the placeholder for the window in which a v9
    /// document has not developed yet, and for a `DecoderCapabilities` built without a filter.
    public static func detailAxes(capabilities: DecoderCapabilities?,
                                  requested: String?,
                                  document: String?) -> DetailAxes {
        if let caps = capabilities { return caps.detailAxes }
        return detailAxes(effective: nil, requested: requested ?? document, document: document)
    }

    /// The table-only form, kept for the pre-first-frame path and for tests that want to ask what the
    /// fallback says without minting a `DecoderCapabilities`.
    ///
    /// `effective` wins when there is one (that is what the pixels were made with); before the first
    /// frame the document's request stands in, so a v9 document opens with 色彩降噪 / 细节 already
    /// inert (and 降噪 / 锐化 live); with neither, everything is live (the v8 default).
    public static func detailAxes(effective: String?, requested: String?, document: String?) -> DetailAxes {
        if let effective { return DetailAxes.forDecoderVersion(effective) }
        if let requested { return DetailAxes.forDecoderVersion(requested) }
        if let document { return DetailAxes.forDecoderVersion(document) }
        return .all
    }

    /// The line under 「解码模型」: the version that **actually** shaped the frame, never the request.
    public static func decoderModelNote(requested: String?, effective: String?) -> String? {
        guard let effective else {
            return requested == nil ? nil : Loc.t("正在切换解码器…")
        }
        if let requested, requested != effective {
            return Loc.t("已退回 v{0}", String(describing: (effective)))
        }
        return Loc.t("实际 v{0}", String(describing: (effective)))
    }

    /// True when the request did not survive the read-back — the note is then drawn in orange.
    public static func decoderModelWasDowngraded(requested: String?, effective: String?) -> Bool {
        guard let requested, let effective else { return false }
        return requested != effective
    }

    /// The decoder's own four values, read once per development. `.measured` until the first one
    /// lands, so the panel can put the sliders on their defaults before there is a buffer to ask.
    private var detailBaselineValue: DetailBaseline {
        loupe?.currentDetailBaseline ?? .measured
    }

    /// Live write-through: every tick moves the document (the canvas follows the thumb), but nothing
    /// is committed until the drag ends. A position equal to the default clears the field instead of
    /// storing the number — see `DetailSettings.setPosition`.
    private func detailBinding(_ axis: DetailAxis, baseline: DetailBaseline) -> Binding<Double> {
        Binding(get: { session.edit.detailSettings.position(axis, in: baseline) },
                set: { newValue in
                    session.applyEdit { $0.detailSettings.setPosition(newValue, axis, in: baseline) }
                })
    }

    /// 164 — the 去摩尔纹 row's binding. Same live-write / commit-on-release shape as the four
    /// decoder rows; the model writes `nil` when the thumb lands on the file's own default amount.
    private func moireBinding(_ baseline: DetailBaseline) -> Binding<Double> {
        Binding(get: { session.edit.detailSettings.moirePosition(in: baseline) },
                set: { newValue in
                    session.applyEdit { $0.detailSettings.setMoirePosition(newValue, in: baseline) }
                })
    }

    /// Drag start: the loupe rebuilds from the preview rung only (派单 031).
    private func beginDetailDrag() {
        loupe?.beginDetailAdjustment()
    }

    /// One drag (or one typed value) = one quantized write = one history snapshot = one full-size
    /// development. The loupe's settle timer does the last part 200 ms after the hand stops.
    private func commitDetail(title: String) {
        session.applyEdit { $0.detailSettings = $0.detailSettings.quantized() }
        session.commitEdit(label: title)
        loupe?.endDetailAdjustment()
    }

    /// Double-click: back to **this body's default position** — not to 0. On a Leica that is 50 for
    /// colour NR and sharpness, on an R5 it is 100 for sharpness; resetting to 0 would switch Apple's
    /// default off instead of restoring it. One snapshot, one development. The verb itself lives in
    /// `PanelResets.detail(_:)`, so the panel and the tests run the same code.
    // MARK: building blocks

    /// A card: its title, and its rows.
    ///
    /// `reset` is 派单 047's group verb: when it is given, **double-clicking the title** puts the whole
    /// card back to its defaults in one snapshot (`PanelResets.group(_:)`). `nil` leaves the title a
    /// plain title — the histogram, 信息 and 蒙版 cards have no "default" to go back to.
    ///
    /// The chrome itself lives in `InspectorCardShell`, because one card (裁切, `TransformPanel.swift`)
    /// carries an **accessory in its header** — the ruler button that enters 裁切 mode — and a second
    /// copy of the glass/hairline/inset chain is exactly how two cards start to look different.
    private func card<Content: View>(_ title: String,
                                     reset: (() -> Void)? = nil,
                                     @ViewBuilder _ content: @escaping () -> Content) -> some View {
        card(title, reset: reset, accessory: { EmptyView() }, content)
    }

    /// The same card with something on its title line, right-aligned (`accessory`), for the 校正 card's
    /// 「已自动应用配置文件」 note.
    private func card<Content: View, Accessory: View>(_ title: String,
                                                      reset: (() -> Void)? = nil,
                                                      @ViewBuilder accessory: @escaping () -> Accessory,
                                                      @ViewBuilder _ content: @escaping () -> Content)
        -> some View {
        InspectorCardShell(title: title, reset: reset, accessory: accessory) {
            content()
        }
    }

    /// A **render** row (曝光 / 对比 / 自然饱和 …): what 046 calls a `.knob` parameter, because a tone
    /// or color control does not re-develop the RAW.
    ///
    /// 047 kept the rule and deleted the helper's reason to exist: the Light and Color cards now both
    /// iterate a `ToneRow` table, so the shape comes from the row (`row.shape`), not from a literal
    /// here. Two cards, one table type — a row cannot be born without a shape, a default and a reset.

    // MARK: the Light card's rows (046: all seven are render parameters → .knob)

    /// One tone row: what the row draws, which shape it draws, and what its default is.
    ///
    /// A table rather than seven inline calls because the **shape rule is per parameter class**, and a
    /// test has to be able to hold the seven rows' shapes without an accessibility tree
    /// (`LightCardTests`). `keyPath` keeps the write path single-sourced — the card iterates this.
    ///
    /// 047 adds the two facts every row needs and no card may answer differently:
    ///
    ///   · `editable` — the number is a text field. It is in the table so 「每根滑杆都能输入」is a
    ///     failing test on a table, not a discovery on screen;
    ///   · `defaultValue` — derived from `EditModel.neutral`, i.e. from the group's own default
    ///     initializer. A reset must never be a literal `0`: 曝光 0 and 色彩降噪 50 are both "default",
    ///     and only the model knows which is which.
    public struct ToneRow: Equatable {
        public var title: String
        public var range: ClosedRange<Double>
        public var format: String
        public var shape: SliderShape
        public var keyPath: WritableKeyPath<EditModel, Double>
        /// 047: every row in this panel takes a typed number (no card opts out).
        public var editable: Bool = true
        /// 052: how many decimals the field shows **while editing** (`1.48` for 曝光, `1.5` for a
        /// tone row, `0` = the clean number 047 prints — never `2.0`).
        public var decimals: Int = 0
        /// 052: how the resting readout rounds. `.outward` is the panel's rule (`ceil` up, `floor`
        /// down: a readout never reads smaller than the document), `.asIs` is for 曝光, which keeps
        /// its two decimals — the one row whose number is fine enough to print.
        public var rounding: SliderRounding = .outward
        /// 052: the grid the **document** stores on (`0` = store exactly what was typed). 曝光 is
        /// 0.01 — `edit.light.exposure * 100` is an integer — the others keep their own quantization
        /// (整数行 stay integers because their step is 1; 细节 / 白平衡 quantize in the model).
        public var quantum: Double = 0

        /// The field's own default, read from the neutral document — never a hard-coded number.
        public var defaultValue: Double { EditModel.neutral[keyPath: keyPath] }
    }

    /// 曝光 / 对比 / 高光 / 中间调 / 阴影 / 白色 / 黑色 — the seven tone controls, in display order.
    ///
    /// All seven are **render** parameters: they act on the decoded pixels and never re-develop the
    /// RAW, so per 046 they keep the round knob. The day one of them moves into `DecodeInputs`, its
    /// `shape` here turns `.bar` and nothing else about the row changes.
    ///
    /// 085 added 中间调 between 高光 and 阴影: the three S2 windows are the user's order, not the old
    /// two-window layout's. `midtones` is already in `EditModel.changedStages` / `HistoryDirty`, so
    /// this row needs no new wiring — it is a `ToneRow` like the other six.
    ///
    /// 052: 曝光 is the one row that prints decimals (`%.2f EV`) and stores on a 0.01 grid; the other
    /// six read as whole numbers rounded away from zero and store what was typed (their 1 step is 1,
    /// so a drag is already whole).
    public static let lightRows: [ToneRow] = [
        ToneRow(title: Loc.t("曝光"), range: -4 ... 8, format: "%.2f EV", shape: .knob, keyPath: \.light.exposure,
                decimals: 2, rounding: .asIs, quantum: 0.01),
        ToneRow(title: Loc.t("对比"), range: -100 ... 100, format: "%.0f", shape: .knob, keyPath: \.light.contrast,
                decimals: 1),
        ToneRow(title: Loc.t("高光"), range: -100 ... 100, format: "%.0f", shape: .knob, keyPath: \.light.highlights,
                decimals: 1),
        ToneRow(title: Loc.t("中间调"), range: -100 ... 100, format: "%.0f", shape: .knob, keyPath: \.light.midtones,
                decimals: 1),
        ToneRow(title: Loc.t("阴影"), range: -100 ... 100, format: "%.0f", shape: .knob, keyPath: \.light.shadows,
                decimals: 1),
        ToneRow(title: Loc.t("白色"), range: -100 ... 100, format: "%.0f", shape: .knob, keyPath: \.light.whites,
                decimals: 1),
        ToneRow(title: Loc.t("黑色"), range: -100 ... 100, format: "%.0f", shape: .knob, keyPath: \.light.blacks,
                decimals: 1),
    ]

    /// 自然饱和 / 饱和 — the Color card's two rows, the same table shape as Light.
    ///
    /// 047 put them in a table for the same reason 046 did with Light's: the card's behaviour (shape,
    /// typeable number, per-parameter reset) is then a value a test can hold, and the two cards cannot
    /// drift apart. Both are render parameters, so both are `.knob`.
    public static let colorRows: [ToneRow] = [
        ToneRow(title: Loc.t("自然饱和"), range: -100 ... 100, format: "%.0f", shape: .knob,
                keyPath: \.color.vibrance, decimals: 1),
        ToneRow(title: Loc.t("饱和"), range: -100 ... 100, format: "%.0f", shape: .knob,
                keyPath: \.color.saturation, decimals: 1),
    ]

    /// 2026-10-28 — the 校正 card's 暗角 block: **S3c's three uniforms, in the kernel's own order**
    /// (`s3_vignette.metal`: amount, midpoint, feather), with the kernel's own travels.
    ///
    /// Nothing is added that the shader does not read: 高光对比 / 颜色优先 / 样式 are Lightroom's
    /// extra vignette keys and this kernel has no uniform for them, so no row exists for them — a
    /// slider that writes a number nothing consumes is the defect `optics`' own comment warns about
    /// (a parameter in a group `keyMaterial` does not branch on renders nothing, silently). The shape
    /// slider is gone for the same reason (134): the contour is circular by construction, so it would
    /// be a number no kernel reads.
    ///
    /// All three are `.linear`: S3c runs in the scene-linear chain (116), so 060's yellow would claim
    /// a decode parameter and 071's red a scene-linear one; the card paints them red.
    ///
    /// 794 — 放宽暗角三参数范围：amount 到 300（内核 gain 上限 4×）、midpoint 仍 0…100、
    /// feather 到 350 %（内核 clamp 到 2…350 %）。内核与自动估计同步扩范围。
    public static let vignetteRows: [ToneRow] = [
        ToneRow(title: Loc.t("暗角"), range: -100 ... 300, format: "%.0f", shape: .linear,
                keyPath: \.effects.vignetteAmount),
        ToneRow(title: Loc.t("暗角中点"), range: 0 ... 100, format: "%.0f", shape: .linear,
                keyPath: \.effects.vignetteMidpoint),
        ToneRow(title: Loc.t("暗角羽化"), range: 0 ... 350, format: "%.0f", shape: .linear,
                keyPath: \.effects.vignetteFeather),
    ]

    /// 2026-10-28 — the 效果 card's 颗粒 block: S3.7's four numbers (`s3_7_grain.metal`).
    ///
    /// 颗粒数量 is the pre-existing `effects.grain` field (Lightroom's `crs:GrainAmount`), which was
    /// stored and not rendered until S3.7; the three beside it are the schema-7 fields. The seed is a
    /// **whole-number grid** (`quantum: 1`) because the kernel hashes `grainSeedValue`, the rounded
    /// integer — a document holding 3.7 hashes 4, and letting the field store 3.7 would be a number the
    /// key and the pixels both silently disagree with.
    public static let grainRows: [ToneRow] = [
        ToneRow(title: Loc.t("颗粒数量"), range: 0 ... 100, format: "%.0f", shape: .knob,
                keyPath: \.effects.grain),
        ToneRow(title: Loc.t("颗粒大小"), range: 0 ... 100, format: "%.0f", shape: .knob,
                keyPath: \.effects.grainSize),
        ToneRow(title: Loc.t("颗粒粗糙度"), range: 0 ... 100, format: "%.0f", shape: .knob,
                keyPath: \.effects.grainRoughness),
        ToneRow(title: Loc.t("种子"), range: 0 ... 999, format: "%.0f", shape: .knob,
                keyPath: \.effects.grainSeed, quantum: 1),
    ]

    /// 2026-10-28 (P0-6), 164 — the **开发** card's four decoder rows are drawn from
    /// `DetailAxis.panelOrder` (031 / 040 / 042); 去摩尔纹 is the fifth decoder amount and has its
    /// own row (`moireRow`) because it is not one of the four `DetailAxis` cases (164 keeps that
    /// table's four-axis contract intact for every test and for the baseline arithmetic).
    ///
    /// 164 moved the old 纹理 / 清晰度 / 去雾 block out of this table: 纹理 / 清晰度 are the new
    /// **细节** card's first block, 去雾 is the **效果** card's first block.
    public static let textureClarityRows: [ToneRow] = [
        ToneRow(title: Loc.t("纹理"), range: -100 ... 100, format: "%.0f", shape: .knob,
                keyPath: \.effects.texture),
        ToneRow(title: Loc.t("清晰度"), range: -100 ... 100, format: "%.0f", shape: .knob,
                keyPath: \.effects.clarity),
    ]

    /// 164 — the new 细节 card's two **denoise** rows: S3.9's display-referred luminance and
    /// chroma noise reduction. 0 is the pre-164 frame byte for byte (the stage is not encoded when
    /// everything is 0), and the rows are `.knob` because they act on the decoded/render frame,
    /// not in the scene-linear or decoder domains.
    public static let nonBayerRows: [ToneRow] = [
        ToneRow(title: Loc.t("去噪"), range: 0 ... 100, format: "%.0f", shape: .knob,
                keyPath: \.effects.nonBayerLuminanceNR),
        ToneRow(title: Loc.t("去彩噪"), range: 0 ... 100, format: "%.0f", shape: .knob,
                keyPath: \.effects.nonBayerColorNR),
    ]

    /// 185 — the 细节 card's third block: S3.10's four numbers.
    ///
    /// The card's title resets all of them with the block above it (`PanelResets.group(.detailFX)`
    /// walks `rows.map(\.keyPath)`), so the four new rows need no reset of their own.
    public static let sharpenRows: [ToneRow] = [
        ToneRow(title: Loc.t("锐化数量"), range: 0 ... 150, format: "%.0f", shape: .knob,
                keyPath: \.sharpen.amount),
        ToneRow(title: Loc.t("锐化半径"), range: 0.5 ... 3.0, format: "%.1f", shape: .knob,
                keyPath: \.sharpen.radius),
        ToneRow(title: Loc.t("锐化细节"), range: 0 ... 100, format: "%.0f", shape: .knob,
                keyPath: \.sharpen.detail),
        ToneRow(title: Loc.t("锐化蒙版"), range: 0 ... 100, format: "%.0f", shape: .knob,
                keyPath: \.sharpen.masking),
    ]

    /// The new 细节 card's rows in draw order: 纹理 / 清晰度, then the two denoises.
    public static var detailFXRows: [ToneRow] { textureClarityRows + nonBayerRows }

    /// 2026-10-28 (P0-6) / 117 / 164 — the 效果 card's 去雾 block: S1.9 (117 moved it to the
    /// scene-linear chain), Lightroom's Presence triple's last row.
    ///
    /// The travel is the kernel's: −100…100. 0 means the veil is not touched — and then S1.9 is not
    /// encoded at all, so the frame is the pre-117 frame byte for byte.
    public static let dehazeRows: [ToneRow] = [
        // 117: 去雾 runs in the scene-linear chain (S1.9), so its row carries the linear-domain red
        // (071's class) like the vignette rows in 校正.
        ToneRow(title: Loc.t("去雾"), range: -100 ... 100, format: "%.0f", shape: .linear,
                keyPath: \.effects.dehaze),
    ]

    /// The 效果 card's rows in draw order — 164 leaves it two blocks and **no detail rows**:
    /// 去雾 (S1.9) then 颗粒 (S3.7).
    public static var effectsRows: [ToneRow] { dehazeRows + grainRows }

    /// The 校正 card's rows in draw order: the two CA ratios (S0) and the three vignette rows (116 —
    /// linear-domain lens-vignetting correction), all drawn red.
    public static var correctionRows: [ToneRow] { caRows + vignetteRows }

    // MARK: - 125: the card specification

    /// **One row table per card** — position, reset scope and block order in the same place.
    ///
    /// 125's rule: moving a slider from one card to another is moving one `ToneRow` between two specs.
    /// The card body (`toneCard`) draws `blocks` in order with a divider between them, and
    /// `PanelResets.group(_ card:)` resets exactly `rows.map(\.keyPath)` back to `EditModel.neutral` in
    /// one snapshot. Neither the view nor the reset switch names a field.
    ///
    /// Only the cards whose body is a `ToneRow` table are specs: Light, Color, 校正 and 效果. 黑电平,
    /// 白平衡, 细节, HSL, 色彩分级 and 黑白 have their own bindings (maps, switches, a body baseline)
    /// and keep their own bodies; their group verbs are unchanged.
    public struct PanelCardSpec: Equatable {

        /// The semantic block a row belongs to. The block order is the draw order, and every block
        /// after the first starts after a divider (校正: 色差 ─ 暗角; 细节: 纹理/清晰度 ─ 去噪;
        /// 效果: 去雾 ─ 颗粒).
        public enum BlockGroup: String, Equatable, Sendable {
            case tone
            case ca
            case vignette
            case presence
            case noise
            case dehaze
            case grain
            /// 185 — the 细节 card's 自研锐化 block (S3.10). Its own group, not `.presence`: the four
            /// numbers are a different stage with a different stage key, and a 纹理 drag must be able
            /// to say so.
            case sharpen

            /// 325 — the block's own name, for the **one** place a whole block is copied as a single
            /// item on the copy sheet. `nil` = no item covers this block as a whole, so nothing may
            /// draw a name for it: 纹理/清晰度, 去噪/去彩噪, 色差 R/B, 去雾 and the 锐化 four are copied
            /// row by row, each row carrying its own name off `ToneRow.title`.
            ///
            /// 暗角 and 颗粒 are the two blocks the clipboard has always copied whole (the three
            /// vignette numbers — 「a vignette with a copied amount and an uncopied feather is another
            /// look」 — and the four grain numbers). Their item needs one name, and joining the rows'
            /// names is wider than the sheet's 200 pt column (`颗粒数量/颗粒大小/颗粒粗糙度/种子`), so
            /// the name lives here, beside the rows it covers, in the panel's own vocabulary: 暗角 is
            /// also the block's first row, 颗粒 is the 效果 card's (S3.7) own word for it. Renaming a
            /// block renames the copy item — that is the point.
            public var title: String? {
                switch self {
                case .vignette: return Loc.t("暗角")
                case .grain: return Loc.t("颗粒")
                case .tone, .ca, .presence, .noise, .dehaze, .sharpen: return nil
                }
            }
        }

        public struct Block: Equatable {
            public var group: BlockGroup
            public var rows: [ToneRow]

            public init(group: BlockGroup, rows: [ToneRow]) {
                self.group = group
                self.rows = rows
            }
        }

        /// How one row is drawn — the only per-card difference left in the four spec cards.
        public enum RowStyle: Equatable {
            /// A direct document binding (Light, Color, 校正's vignette block).
            case plain
            /// 色差's slider↔α mapping and its frame probe.
            case chromaticAberration
            /// A plain binding plus `EffectsRowProbe` (the effects card's layout contract).
            case effects
        }

        public var section: Section
        /// The `PanelResets.Group` this card is. `PanelResets.group(_:)` dispatches spec cards through
        /// this field, so the enum case and the table cannot name different scopes.
        public var group: PanelResets.Group
        public var blocks: [Block]

        public init(section: Section, group: PanelResets.Group, blocks: [Block]) {
            self.section = section
            self.group = group
            self.blocks = blocks
        }

        /// Every row in draw order — the whole card, for rendering and for the title reset.
        public var rows: [ToneRow] { blocks.flatMap(\.rows) }

        /// The document fields this card owns. `PanelResets.group(_ card:)` writes exactly these.
        public var keyPaths: [WritableKeyPath<EditModel, Double>] { rows.map(\.keyPath) }

        /// Which block drew `row` (`nil` only if the row is not in this card).
        public func block(containing row: ToneRow) -> Block? {
            blocks.first { $0.rows.contains(row) }
        }

        /// 325 — the block with this group on this card, for the copy sheet's two group items
        /// (暗角 / 颗粒). `nil` when the card draws no such block.
        public func block(group: BlockGroup) -> Block? {
            blocks.first { $0.group == group }
        }

        public func rowStyle(for row: ToneRow) -> RowStyle {
            switch section {
            case .effects:
                return .effects
            case .correction:
                return block(containing: row)?.group == .ca ? .chromaticAberration : .plain
            default:
                return .plain
            }
        }

        /// The number field's identifier prefix. 色差 keeps `inspector.detail` (its UI id predates
        /// 096, and `ChromaticAberrationCardTests` drives the rendered field by it); everything else
        /// names the card it is on, so moving a row moves its identifier too.
        public func accessibilityPrefix(for row: ToneRow) -> String {
            switch section {
            case .effects:
                return "inspector.effects"
            case .correction:
                return block(containing: row)?.group == .ca ? "inspector.detail" : "inspector.correction"
            case .light:
                return "inspector.light"
            case .color:
                return "inspector.color"
            default:
                return "inspector.\(section.rawValue)"
            }
        }

        /// `accessibilityPrefix + title` — what a hosted panel's number field carries, and what the
        /// exhaustiveness test maps back to `row.keyPath`.
        public func accessibilityID(for row: ToneRow) -> String {
            "\(accessibilityPrefix(for: row)).\(row.title)"
        }

        // MARK: the shipped cards

        public static let lightCard = PanelCardSpec(
            section: .light, group: .light,
            blocks: [Block(group: .tone, rows: InspectorView.lightRows)])

        public static let colorCard = PanelCardSpec(
            section: .color, group: .color,
            blocks: [Block(group: .tone, rows: InspectorView.colorRows)])

        public static let correctionCard = PanelCardSpec(
            section: .correction, group: .correction,
            blocks: [Block(group: .ca, rows: InspectorView.caRows),
                     Block(group: .vignette, rows: InspectorView.vignetteRows)])

        /// 164 — the new 细节 card: 纹理 / 清晰度 (moved from 效果) then the two denoises.
        /// 185 — plus the 自研锐化 block (S3.10), third: the decoder's own 锐化 pair stays on 开发
        /// (it is a `CIRAWFilter` input), so putting these four here is what keeps the two apart.
        public static let detailFXCard = PanelCardSpec(
            section: .detailFX, group: .detailFX,
            blocks: [Block(group: .presence, rows: InspectorView.textureClarityRows),
                     Block(group: .noise, rows: InspectorView.nonBayerRows),
                     Block(group: .sharpen, rows: InspectorView.sharpenRows)])

        /// 179 — 校准: one block, seven rows (阴影色调 then R/G/B 的 色相+饱和). No divider: the
        /// card is one idea, and `BlockGroup.tone` is the draw order's neutral bucket.
        public static let calibrationCard = PanelCardSpec(
            section: .calibration, group: .calibration,
            blocks: [Block(group: .tone, rows: InspectorView.calibrationRows)])

        /// 164 — 效果 keeps only 去雾 and 颗粒. (179 landed the 校准 card above; this lane deleted
        /// the depth row, so both sides of the conflict survive.)
        public static let effectsCard = PanelCardSpec(
            section: .effects, group: .effects,
            blocks: [Block(group: .dehaze, rows: InspectorView.dehazeRows),
                     Block(group: .grain, rows: InspectorView.grainRows)])

        /// The five spec cards, in panel order.
        public static let all: [PanelCardSpec] = [.lightCard, .colorCard, .calibrationCard,
                                                  .correctionCard, .detailFXCard, .effectsCard]
    }

    /// 052: how a resting readout turns a document value into the digits beside the slider.
    ///
    /// The panel's rule is **outward**: a positive number reads up (`ceil`), a negative one reads
    /// down (`floor`), so the number on screen is never smaller than the number in the document —
    /// `1.4829` reads `2`, `-0.4` reads `-1`, and an exact `2` still reads `2`. 曝光 is the one
    /// exception (`.asIs`): its readout prints two decimals (`1.48 EV`) instead of rounding at all.
    public enum SliderRounding: String, Equatable, Sendable {
        /// Print the value the format asks for (`%.2f EV` → `1.48 EV`). 曝光's rule.
        case asIs
        /// Whole numbers, rounded away from zero (`ceil` up, `floor` down). Every other row.
        case outward

        /// The number the format is handed. `−0` comes back as `0`: the panel never prints `-0`.
        public func apply(_ value: Double) -> Double {
            switch self {
            case .asIs:
                return value
            case .outward:
                guard value.isFinite else { return 0 }
                if value > 0 { return value.rounded(.up) }
                if value < 0 { return value.rounded(.down) }
                return 0
            }
        }
    }

    // MARK: the one row shape (派单 040)

    /// Every row in this panel is `label + number + Slider` in this style — the tone cards, the white
    /// balance card and the 细节 card alike.
    ///
    /// 040's ask was 「拖动条的样式还是和其他保持一致」, and the reason the 细节 card did not look like
    /// the rest was that it drew its own row: a second label ("基线 0.50"), a `TextField` where the
    /// others print a readout, its own `Slider` with a step. So the fix was not "restyle the detail
    /// card", it was **one builder** — and this enum is its only knob. Adding a second case is how a
    /// variant would come back, which is why the test asserts `allCases == [.standard]`.
    enum SliderRowStyle: String, CaseIterable {
        case standard

        var labelSize: CGFloat { 10 }
        var labelWeight: Font.Weight { .medium }
        var readoutSize: CGFloat { 10 }
        var rowSpacing: CGFloat { 1 }
        var headSpacing: CGFloat { 6 }
        /// The tone rows have always been `.mini`; the detail rows now are too.
        var controlSize: ControlSize { .mini }
    }

    /// A row: title (double-click = that field's default), the number, and the slider.
    ///
    /// Three of 047's contracts live here, and nowhere else, so every card gets them:
    ///
    ///   · **`editable`** — the number is a `SliderNumberField`: click it, type, `↵`/blur commits, `Esc`
    ///     cancels, junk beeps and writes nothing. A typed value takes the *drag's* path — the binding
    ///     write, then `onEditingChanged(false)` — so one input is one history entry, exactly like one
    ///     drag. (The old 细节-only `TextField(value:format:)` wrote a value the row then had to commit
    ///     by a second route; it also rounded `0.5` to `1` on the way in.)
    ///   · **`onReset`** is **required**: a row cannot be built without the thing a double-click on its
    ///     name should do. It is the card's job to say *what* the default is (`ToneRow.defaultValue`,
    ///     `DetailAxis`'s body baseline, as-shot for 色温/色调), and `PanelResets`' job to write it.
    ///   · **the number's format** is the row's own (`%.2f EV`, `%.0f`, …) for display; while editing it
    ///     shows the clean number, so what the user types back is what the document holds.
    ///
    /// `shape` is 派单 046's parameter-class switch, and since **060 it is only the accent colour**:
    /// `.bar` for the decoder parameters (降噪 / 色彩降噪 / 细节 / 锐化, plus 色温/色调) draws
    /// **yellow**, `.linear` (the 黑电平 trim, 071) draws `#FF375F`, and `.knob` for everything that
    /// acts on the already-decoded render (Light, Color) takes no tint at all, i.e. the system accent —
    /// blue unless the user changed it. The three colours are `SliderShape.accent`, and only there. 060 deleted
    /// 055's bubble control: both shapes are **one** `Slider`, one row, one behaviour, so a shape can
    /// never grow a different feel, focus state or accessibility story again; the colour is the only
    /// thing that differs, and it is the thing the user asked to be able to see.
    ///
    /// There is deliberately **no `step:` parameter**. SwiftUI's `Slider` draws tick marks the moment
    /// it is handed one, and 046 forbids ticks on every slider; any quantization belongs to the model
    /// (`DetailSettings.setPosition` rounds to 1 unit).
    /// The row itself is `SliderRow` (`SliderRow.swift`), and this is only the cards' door to it:
    /// 蒙版 needed the same row, and a `private` method of this view cannot be the panel's row. There
    /// is still exactly one row view, one `Slider` (`shapeSlider`) and one set of numbers
    /// (`SliderRowStyle`) — a card that called `SliderRow` directly would get the same thing.
    ///
    /// `internal`, not `private`: the 裁切 card (`TransformPanel.swift`) is the panel's second caller
    /// and must draw the **same** row — a card that built its own label/number/slider chain is exactly
    /// the 040 bug (「细节卡的样式和其他不一致」) coming back under a new name.
    func sliderRow(_ title: String,
                           _ value: Binding<Double>,
                           _ range: ClosedRange<Double>,
                           _ format: String,
                           shape: SliderShape = .knob,
                           style: SliderRowStyle = .standard,
                           decimals: Int = 0,
                           rounding: SliderRounding = .asIs,
                           editable: Bool = true,
                           enabled: Bool = true,
                           accessibilityID: String? = nil,
                           onReset: @escaping () -> Void,
                           onEditingChanged: @escaping (Bool) -> Void) -> some View {
        SliderRow(title: title, value: value, range: range, format: format, shape: shape,
                  style: style, decimals: decimals, rounding: rounding, editable: editable,
                  enabled: enabled, accessibilityID: accessibilityID, onReset: onReset,
                  onEditingChanged: { editing in
                      // 119: the drag's own state lives on the session, so a mode switch on the
                      // first real write does not read as "the gesture ended". The card still gets
                      // the same true/false pair for its commit-on-release rule.
                      session.setAdjusting(editing)
                      onEditingChanged(editing)
                  })
    }

    /// 060: the panel's **only** slider view — `.mini`, 16 pt high, and the accent colour that says
    /// which domain a parameter lives in: `.bar` → yellow (raw/decode), `.linear` → `#FF375F`
    /// (linear-domain arithmetic, 071), `.knob` → no tint at all (the system accent, blue unless the
    /// user changed it). The colours themselves are `SliderShape.accent` — one definition, in one
    /// place, so a third category could not grow a second palette.
    ///
    /// It is a function, not a copy-pasted modifier chain, because the colour test has to render **this
    /// view** to sample a pixel: a test that re-declares `.tint(…)` on its own copy would keep passing
    /// after the panel's tint was deleted, which is exactly the counter-proof 060 asks for.
    ///
    /// No `step:` — SwiftUI draws tick marks the moment it is handed one (046), on all three shapes.
    static func shapeSlider(_ value: Binding<Double>,
                            in range: ClosedRange<Double>,
                            shape: SliderShape,
                            controlSize: ControlSize = .mini,
                            onEditingChanged: @escaping (Bool) -> Void) -> some View {
        Slider(value: value, in: range, onEditingChanged: onEditingChanged)
            .controlSize(controlSize)
            .frame(height: SliderValueMap.rowHeight)
            .tint(shape.accent)
    }

    /// One slider's readout, with the negative zero taken out.
    ///
    /// `String(format: "%.0f", -0.4)` is `"-0"`, so a control parked a hair below zero read `-0`
    /// while it was, for every practical purpose, at zero (the same for `"%.2f"` → `"-0.00"`).
    /// Anything whose formatted form is zero must come out unsigned: the panel says `0`, never `-0`.
    ///
    /// 052: `rounding` decides what the format is handed — `.outward` for the panel's whole-number
    /// rows (曝光 passes `.asIs` and keeps its two decimals).
    static func sliderText(_ format: String, _ value: Double,
                           rounding: SliderRounding = .asIs) -> String {
        let text = String(format: format, rounding.apply(value))
        let digits = text.drop { $0 == "-" }
        if !digits.isEmpty, digits.allSatisfy({ $0 == "0" || $0 == "." }) {
            return String(digits)
        }
        return text
    }

    /// 052: the value a row writes into the **document**, on the row's own grid.
    ///
    /// 曝光 is the row this exists for: the readout says `1.48 EV`, so `edit.light.exposure` has to
    /// be `1.48` and never `1.48293…` — dragging must not put a number nobody can read into a
    /// cache key. `quantum == 0` means the row has no grid of its own (it stores what was typed;
    /// 细节 and 白平衡 quantize inside the model, as they always have).
    static func quantized(_ value: Double, quantum: Double) -> Double {
        guard quantum > 0, value.isFinite else { return value }
        let scale = (1 / quantum).rounded()
        guard scale >= 1, abs(scale * quantum - 1) < 1e-9 else {
            return (value / quantum).rounded() * quantum
        }
        return (value * scale).rounded() / scale
    }

    /// A slider binding that writes through the session, so every tick is observed by the loupe.
    private func binding(_ keyPath: WritableKeyPath<EditModel, Double>,
                         quantum: Double = 0) -> Binding<Double> {
        Binding(get: { session.edit[keyPath: keyPath] },
                set: { newValue in
                    let stored = Self.quantized(newValue, quantum: quantum)
                    session.applyEdit { $0[keyPath: keyPath] = stored }
                })
    }

    // MARK: white balance (派单 006 / 009)

    /// One white-balance row: the axis it drives, its travel and its number format.
    ///
    /// 047: the card iterates this instead of calling `whiteBalanceRow` twice, so the two rows carry
    /// the same three interactions as every other row in the panel — and a test can hold the table
    /// (`PanelEditingTests`) rather than a rendered tree.
    public struct WhiteBalanceRow: Equatable {
        public var title: String
        public var isTemperature: Bool
        public var range: ClosedRange<Double>
        public var format: String
        /// 047: typeable, like every other row (no card opts out).
        public var editable: Bool = true
        /// 194: 色温/色调 现在是**两段式**——落定值写进 `CIRAWFilter`（真值，一次 develop），拖动值是
        /// S1 上的 `WhiteBalanceEstimate` 增益（近似，零次 develop）。仍归「解 RAW 参数」→ `.bar` →
        /// 黄色：黄色是卡片对**落定帧**的承诺（值真的经解码器作用在线性缓冲上）。
        /// 类别归 `SliderShape` 一处表达，行视图照着上色，不写死一个颜色。
        public var shape: SliderShape = .bar

        /// 242: the slider's travel. 色温 is **not** linear Kelvin — it is uniform in mired, with
        /// 2000 K at the left end and 50000 K at the right. Tint stays the row's own numeric range.
        public var sliderRange: ClosedRange<Double> {
            isTemperature ? TemperatureScale.fractionRange : range
        }

        /// 242: the document value → slider position. Temperature goes through `TemperatureScale`
        /// (the one implementation); tint is already the position. Both directions are clamped.
        public func sliderPosition(of value: Double) -> Double {
            isTemperature ? TemperatureScale.fraction(forKelvin: value) : value
        }

        /// 242: slider position → document value. Still Kelvin for temperature, never mired.
        public func value(atSliderPosition position: Double) -> Double {
            isTemperature ? TemperatureScale.kelvin(forFraction: position) : position
        }
    }

    /// 118: the line 「as shot」 / 「模拟预览」 lives on. One height for both states is what keeps the
    /// row from jumping when a drag starts: only the text and its type size change, never the box.
    public static let whiteBalanceStatusHeight: CGFloat = 10
    public static let asShotStatusFontSize: CGFloat = 8
    public static let previewStatusFontSize: CGFloat = 9

    /// 色温 / 色调, in display order — Kelvin first, as the decoder takes them.
    public static let whiteBalanceRows: [WhiteBalanceRow] = [
        WhiteBalanceRow(title: Loc.t("色温"), isTemperature: true,
                        range: WhiteBalance.temperatureRange, format: "%.0f K"),
        WhiteBalanceRow(title: Loc.t("色调"), isTemperature: false,
                        range: WhiteBalance.tintRange, format: "%+.0f"),
    ]

    /// The file's own white balance, as the decode reported it. 540: the session now reads the
    /// persisted pair with the document, so this is ready on a switch instead of only after the
    /// first development; `nil` still means "no value yet", never another photo's number.
    private var asShotWhiteBalance: WhiteBalance {
        session.asShotWhiteBalance ?? .asShot
    }

    /// The document's pair, which is what the menu and the dropper reason about.
    private var documentWhiteBalance: WhiteBalance { session.edit.light.whiteBalance }

    private var commands: WhiteBalanceCommands {
        WhiteBalanceCommands(session: session,
                             asShot: loupe?.asShotWhiteBalance
                                 ?? session.capabilities?.asShotWhiteBalance)
    }

    /// The Picker's current tag — one definition for the view and for 568's tests.
    var whiteBalancePresetSelection: String {
        presetMenu.selection(for: documentWhiteBalance)
    }

    /// The menu (派单 009 B).
    ///
    /// Selection is *derived* from the document, plus 568's explicit state: a dragged pair matches no
    /// preset and the picker lands on `自定义`, while a value that sits on a preset's mired quantum
    /// still reads `自定义` when the user typed it (or picked 自定义 outright). The `lastPresetID`
    /// tie-break only decides between two presets that carry the same numbers.
    private var presetRow: some View {
        HStack(spacing: 6) {
            Text(Loc.t("预设"))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Picker(Loc.t("预设"), selection: Binding(
                get: { whiteBalancePresetSelection },
                set: { id in applyPreset(id) })) {
                ForEach(WhiteBalancePresets.all) { preset in
                    Text(menuTitle(for: preset)).tag(preset.id)
                }
                Text(Loc.t("自定义")).tag(WhiteBalanceCommands.customID)
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(.mini)
            .frame(maxWidth: 150)
        }
    }

    /// `原照设置 · 5872 K` for as shot (the number is the file's, the state is the word), plain names
    /// for everything else.
    private func menuTitle(for preset: WhiteBalancePreset) -> String {
        guard preset.kind == .asShot else { return preset.name }
        guard let t = asShotWhiteBalance.temperature else { return preset.name }
        return String(format: "%@ · %.0f K", preset.name, t)
    }

    /// 色温 / 色调: absolute Kelvin and tint, in the decoder's coordinates (派单 006).
    ///
    /// Two rules the other rows do not have, both because this is a *decode* control:
    ///
    ///  · **The number shown is the file's** while the document is as shot (`nil`), read from the
    ///    decode, not the nominal 6500 the panel used to print for every photo. An explicit value
    ///    wins as soon as one exists; "as shot" next to the title is the state, not a hint.
    ///  · **Drag ≠ decode.** A tick only moves `@State`; release quantizes (mired / 1 tint) and
    ///    writes the document once. Committing per tick would queue a ~762 ms development per pixel
    ///    of slider travel, and the pixels could never keep up with the thumb anyway.
    ///
    /// 047 makes the two rows one table (`whiteBalanceRows`) and gives them the panel's three common
    /// interactions: the number is typeable (`commitTypedWhiteBalance` — keyboard entry keeps whole
    /// Kelvin exactly, with the same as-shot fold as a drag release; drag release / presets /
    /// eyedropper stay on the mired grid), double-clicking the name puts **that axis** back to as
    /// shot, and double-clicking the card's title puts both back (`PanelResets.group(.whiteBalance)`).
    private func whiteBalanceRow(_ row: WhiteBalanceRow) -> some View {
        let isTemperature = row.isTemperature
        let stored = isTemperature ? session.edit.light.temperature : session.edit.light.tint
        let draft = isTemperature ? draftTemperature : draftTint
        let shot = isTemperature ? asShotWhiteBalance.temperature : asShotWhiteBalance.tint
        // Only a fallback for "no decode yet": the file's value, never a claim about the photo.
        let shown = draft ?? stored ?? shot ?? (isTemperature ? 6500 : 0)

        return VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                Text(row.title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .modifier(ResetOnDoubleClick(
                        action: { resets.whiteBalanceField(isTemperature: isTemperature) },
                        help: Self.resetParameterHelp))
                // 118: the same slot as 「as shot」. Same height, same baseline, same place: the preview
                // label replaces the state word while the canvas is a simulation, then the real frame
                // arriving puts the state word back.
                WhiteBalanceStatusLabel(kind: whiteBalancePreviewing ? .simulated
                                                                     : (stored == nil ? .asShot : nil))
                    .accessibilityIdentifier("inspector.whiteBalance.status.\(row.title)")
                Spacer(minLength: 4)
                SliderNumberField(value: shown,
                                  range: row.range,
                                  format: row.format,
                                  fontSize: 10,
                                  width: 52,
                                  accessibilityID: "inspector.whiteBalance.\(row.title)",
                                  onCommit: { typed in
                                      let revisionBefore = session.editRevision
                                      commitTypedWhiteBalance(typed, isTemperature: isTemperature)
                                      if whiteBalancePreviewing {
                                          loupe?.releaseWhiteBalancePreview(
                                              awaiting: session.editRevision != revisionBefore
                                                  ? session.editRevision : nil)
                                      }
                                  })
            }
            // 194: 两段式。拖动时 色温/色调 是场景线性的 S1 增益（`WhiteBalanceEstimate`），画的是已经
            // 在屏幕上的那张缓冲 —— 一次渲染、零次解码；松手写进文档，下一次 develop 把它交给
            // `CIRAWFilter.neutralTemperature`，定格帧才是真值（S1 增益在该帧里是恒等）。黄色卡片仍是
            // 「解 RAW 参数」的承诺，只是它现在描述的是**落定**的那一帧。
            // label / 数值 / 抬起才提交的语义与 `sliderRow` 完全相同，滑杆也是同一个 `shapeSlider`
            // （`row.shape` 是 `.bar`，颜色因此也是同一处给的）。
            // 242: 色温's track is mired, tint's is its own units. The row owns the two conversions
            // (`sliderPosition(of:)` / `value(atSliderPosition:)`), and those call the one Core
            // implementation — the view never spells a mired formula itself.
            Self.shapeSlider(Binding(get: { row.sliderPosition(of: shown) },
                                     set: { position in
                                         let newValue = row.value(atSliderPosition: position)
                                         if isTemperature { draftTemperature = newValue }
                                         else { draftTint = newValue }
                                         previewWhiteBalance(isTemperature: isTemperature, value: newValue)
                                     }),
                             in: row.sliderRange,
                             shape: row.shape) { editing in
                if editing {
                    beginWhiteBalancePreview()
                } else {
                    // Release = quantize + one document write = one development (`commitWhiteBalance`),
                    // and the simulated preview survives until that frame lands.
                    commitWhiteBalance(isTemperature: isTemperature)
                }
            }
        }
    }

    /// The dropper (派单 009 C): arm, then the next canvas click samples the **decode buffer**.
    private var dropperRow: some View {
        HStack(spacing: 6) {
            Button {
                toggleEyedropper()
            } label: {
                Image(systemName: "eyedropper")
                    .font(.system(size: 11))
            }
            .buttonStyle(.borderless)
            .disabled(loupe == nil)
            .help(Loc.t("吸管：点击画布上的中性灰取样（Esc 取消）"))
            .accessibilityIdentifier("inspector.whiteBalance.eyedropper")
            // 253 — armed = accent fill + white glyph; off = secondary glyph + clear fill.
            .toolActive(eyedropperArmed)

            Text(eyedropperArmed ? Loc.t("点击画布取样 · Esc 取消") : Loc.t("吸管"))
                .font(.system(size: 10))
                .foregroundStyle(eyedropperArmed ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            Spacer(minLength: 4)
        }
    }

    // MARK: actions

    private func toggleEyedropper() {
        guard let loupe else { return }
        if eyedropperArmed {
            loupe.cancelEyedropper()
            eyedropperArmed = false
            hint = nil
            return
        }
        eyedropperArmed = true
        hint = Loc.t("点击画布上的中性灰取样…")
        loupe.armEyedropper { outcome in applyDropper(outcome) }
    }

    /// The dropper's answer: Apple's native neutral first (236), the iterative refiner as fallback.
    ///
    /// 236 replaced the click's *primary* path. `CIRAWFilter.neutralLocation` solves the point in the
    /// RAW domain and reports the pair directly, so there is nothing to iterate and nothing to
    /// approximate: the settled frame is the same decoder that answered. The old path remains for
    /// the files/points where the native property returns nothing usable, and its comment says why it
    /// still has to iterate.
    private func applyDropper(_ outcome: LoupeController.DropperOutcome) {
        switch outcome {
        case .sampled(let sample):
            eyedropperArmed = false
            presetMenu.markManualEdit()
            if let loupe, let native = loupe.dropperNativeProbe(for: sample) {
                hint = Loc.t("吸管：正在读取 RAW 中性点…")
                let started = Date()
                commands.beginNativeDropper(native) { pair in
                    guard let pair else {
                        // Apple could not answer for this file/point: keep the old measurement.
                        applyDropperRefinement(sample: sample, startHint: false)
                        return
                    }
                    let elapsed = Date().timeIntervalSince(started) * 1000
                    // 339 (user): 取样后的坐标/白平衡数值小字不要了 —— 只留日志。
                    hint = nil
                    let msg = String(format: "dropper(native): %.0f ms → %@", elapsed,
                                     pair.summary)
                    PhotonsLog.ui.info("\(msg, privacy: .public)")
                }
                return
            }
            applyDropperRefinement(sample: sample, startHint: true)
        case .outsideImage, .notReady:
            // No document write, and the tool stays armed on a miss (the loupe keeps it armed too).
            eyedropperArmed = loupe?.isEyedropperArmed ?? false
            hint = outcome.hint
        }
    }

    /// The pre-236 click: analytic solve + iteration against the decoder. One history entry, one
    /// document write; the only path that needs to explain a residual curve.
    private func applyDropperRefinement(sample: LoupeController.DropperSample, startHint: Bool) {
        guard let loupe else { return }
        guard let probe = loupe.dropperProbe(for: sample) else {
            // No resident buffer to iterate against: the analytic answer is all that is on offer,
            // and it is still one development of the same document.
            guard let solve = commands.applyDropper(sample.rgb) else {
                hint = Loc.t("吸管：取样点几乎无颜色信息，未写入")
                return
            }
            presetMenu.markManualEdit()
            hint = nil
            return
        }
        presetMenu.markManualEdit()
        if startHint {
            hint = Loc.t("吸管精修：正在对解码器迭代（最多 {0} 次解码）…", String(describing: (WhiteBalanceDropperRefiner.maxDecodes)))
        }
        let started = Date()
        let immediate = commands.beginDropper(sample.rgb, probe: probe) { solve, report in
            guard let solve else {
                hint = Loc.t("吸管：取样点几乎无颜色信息，未写入")
                return
            }
            let elapsed = Date().timeIntervalSince(started) * 1000
            if let report {
                hint = nil
                let msg = String(format: "dropper: %.2f%% after %d decode(s) in %.0f ms "
                                 + "(wall %.0f ms) → %@%@",
                                 report.residual * 100, report.decodes, report.milliseconds,
                                 elapsed, report.final.summary,
                                 report.converged ? "" : Loc.t(" · 未达 2%"))
                PhotonsLog.ui.info("\(msg, privacy: .public)")
            } else {
                hint = nil
            }
        }
        guard immediate != nil else {
            hint = Loc.t("吸管：取样点几乎无颜色信息，未写入")
            return
        }
    }

    /// The menu's action (568 made 「自定义」 one of them).
    ///
    /// Internal rather than private so `WhiteBalancePreset568Tests` drives the same entry point
    /// the Picker's binding calls, not a re-implementation of it.
    func applyPreset(_ id: String) {
        if id == WhiteBalanceCommands.customID {
            // A state, not a write: the document keeps the user's number and only the menu records
            // that it is the user's rather than a preset's.
            presetMenu.markManualEdit()
            hint = Loc.t("自定义 · {0}", documentWhiteBalance.summary)
            return
        }
        guard let preset = WhiteBalancePresets.preset(id: id) else { return }
        switch preset.kind {
        case .asShot:
            commands.resetToAsShot()
            presetMenu.choose(preset.id)
            hint = Loc.t("原照设置 · as shot（S1 白平衡增益为恒等，不写温度/色调）")
        case .fixed:
            guard let wb = preset.whiteBalance else { return }
            commands.commit(wb, label: Loc.t("预设 {0}", String(describing: (preset.name))))
            presetMenu.choose(preset.id)
            hint = "\(preset.name) · \(preset.valueText)"
        case .auto:
            // 448 — the same action, but queued behind the anchor's full RAW rung. `nil` while waiting
            // means "nothing was written yet", not "the picture has no colour".
            guard let loupe else {
                hint = Loc.t("自动白平衡：画面尚未就绪，未写入")
                return
            }
            let average = loupe.averageSceneRGB()
            guard let solve = loupe.autoWhiteBalance() else {
                if loupe.isWaitingForDecode {
                    hint = Loc.t("自动白平衡：等待解码…")
                } else {
                    hint = Loc.t("自动白平衡：画面没有可用的颜色信息，未写入")
                }
                return
            }
            presetMenu.choose(preset.id)
            hint = String(format: Loc.t("自动（灰世界）· %@ · 画面均值 RGB %@%@"),
                          solve.whiteBalance.summary,
                          average?.text ?? "—",
                          solve.clamped ? Loc.t(" · 已到量程边界（近似）") : "")
        }
    }

    /// The one place a white-balance drag becomes a document change.
    ///
    /// Quantization is the contract (`WhiteBalance.quantized()`: 1 mired, 1 tint), and so is the
    /// round-trip home: a value within half a step of the file's as-shot becomes `nil` again, because
    /// pinning `5875` for a 5871.6 K shot would re-decode to *slightly different* pixels — the
    /// decoder's as-shot state is not reproducible by assigning the number it reports.
    private func commitWhiteBalance(isTemperature: Bool) {
        defer {
            if isTemperature { draftTemperature = nil } else { draftTint = nil }
        }
        guard let draft = isTemperature ? draftTemperature : draftTint else {
            // A click that moved nothing has no write and therefore no real frame to wait for.
            loupe?.releaseWhiteBalancePreview(awaiting: nil)
            return
        }
        let revisionBefore = session.editRevision
        commitWhiteBalanceValue(draft, isTemperature: isTemperature)
        let changed = session.editRevision != revisionBefore
        // 118/143: the simulation stays on screen, old frame × gain, until the **render** carrying the
        // new pair lands. A release that wrote nothing ends it now.
        if whiteBalancePreviewing || loupe?.isWhiteBalancePreviewActive == true {
            loupe?.releaseWhiteBalancePreview(awaiting: changed ? session.editRevision : nil)
        }
    }

    /// 118 — the drag's two view-state calls, so the slider body reads as one gesture.
    private func beginWhiteBalancePreview() {
        guard let loupe else { return }
        whiteBalancePreviewing = true
        loupe.onWhiteBalancePreviewSettled = { whiteBalancePreviewing = false }
        loupe.beginWhiteBalancePreview()
    }

    private func previewWhiteBalance(isTemperature: Bool, value: Double) {
        guard let loupe else { return }
        if !whiteBalancePreviewing { beginWhiteBalancePreview() }
        // The axis not under the hand keeps the document's value (`nil` = as shot); only the dragged
        // axis reads the new `@State`, which is what the pixels before the decode are a prediction of.
        let stored = session.edit.light.whiteBalance
        let temperature = isTemperature ? value : (draftTemperature ?? stored.temperature)
        let tint = isTemperature ? (draftTint ?? stored.tint) : value
        loupe.updateWhiteBalancePreview(temperature: temperature, tint: tint)
    }

    /// The one place a white-balance *number* becomes a document change — shared by a drag's release
    /// and by a typed value (047). Keyboard input keeps whole Kelvin exactly (`snapToMired: false` →
    /// `typed()`); drag release / presets / eyedropper stay on the mired grid (`quantized()`). Both
    /// fold a value that lands on the file's own back to `nil` (assigning the reported Kelvin is not
    /// a no-op: 派单 006 measured 0.15–0.40 % of samples moving), and both write exactly one snapshot.
    /// Internal (not private) for 568's tests: this is the one place a drag release and a typed value
    /// both end, so driving it exercises the production path.
    func commitWhiteBalanceValue(_ value: Double, isTemperature: Bool, snapToMired: Bool = true) {
        let raw = WhiteBalance(temperature: isTemperature ? value : session.edit.light.temperature,
                               tint: isTemperature ? session.edit.light.tint : value)
        var wb = snapToMired ? raw.quantized() : raw.typed()
        let shot = asShotWhiteBalance
        if isTemperature, let v = wb.temperature, let s = shot.temperature,
           TemperatureScale.isWithinOneStep(v, s) {
            wb.temperature = nil
        }
        if !isTemperature, let v = wb.tint, let s = shot.tint, abs(v - s) <= WhiteBalance.tintStep / 2 {
            wb.tint = nil
        }
        commands.commit(wb, label: isTemperature ? Loc.t("色温") : Loc.t("色调"),
                        snapToMired: snapToMired)
        presetMenu.markManualEdit()
        hint = nil
    }

    /// 819 — keyboard entry: keep whole Kelvin exactly instead of snapping to the mired grid.
    func commitTypedWhiteBalance(_ value: Double, isTemperature: Bool) {
        commitWhiteBalanceValue(value, isTemperature: isTemperature, snapToMired: false)
    }

    // MARK: 派单 047: the panel's resets

    /// The panel's reset verbs, as one value (the `WhiteBalanceCommands` pattern): the view calls them
    /// on a double-click, the tests call them directly — the same code either way.
    /// The panel's reset verbs (047), reachable from the crop card's four sections as well as from
    /// this file's own cards: one implementation, so 「双击复位」 cannot mean two things.
    var resets: PanelResets { PanelResets(session: session, loupe: loupe) }


    /// The two tooltips: `SliderRow`、蒙版与 `InspectorCardShell` 都用它们，所以是面板的，不是某张卡的。
    /// `internal`（不是 `private`）：`InspectorCardShell` 在文件作用域，裁切卡的头部件要用同一套标题行。
    static let resetParameterHelp = Loc.t("双击复位此参数")
    static let resetGroupHelp = Loc.t("双击整组复位")

    /// Double-click on a card's title: the whole card back to its defaults, in one snapshot.
    private func resetGroup(_ group: PanelResets.Group) {
        resets.group(group)
    }

    /// Double-click on 「白平衡」.
    ///
    /// 白平衡 is the one group whose default is not a number in `EditModel.neutral`: its default is *the
    /// file's own balance*, i.e. `nil` on both axes (the user's call, 2026-10-27), which since 143 is
    /// an S1 gain of exactly 1 (the decoded buffer is already at as-shot). The slider draft and the
    /// menu's selection go with it.
    private func resetWhiteBalance() {
        draftTemperature = nil
        draftTint = nil
        guard resets.group(.whiteBalance) else { return }
        presetMenu.choose(WhiteBalancePresets.asShot.id)
        hint = Loc.t("原照设置 · as shot（S1 白平衡增益为恒等，不写温度/色调）")
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.08))
            .frame(height: 1)
    }
}

/// 118 — the word in the white-balance row's status slot.
///
/// The two states are one view with one fixed height, so 「模拟预览」 lands on the exact frame 「as shot」
/// occupied (and the row cannot grow while the hand moves). The type sizes differ by the task's own
/// spec: 9 pt secondary for the simulation, 8 pt tertiary for the state.
struct WhiteBalanceStatusLabel: View {

    enum Kind: Equatable {
        case asShot
        case simulated

        var text: String {
            switch self {
            case .asShot: return Loc.t("原照")
            case .simulated: return Loc.t("模拟预览")
            }
        }

        var fontSize: CGFloat {
            switch self {
            case .asShot: return InspectorView.asShotStatusFontSize
            case .simulated: return InspectorView.previewStatusFontSize
            }
        }

        var style: AnyShapeStyle {
            switch self {
            case .asShot: return AnyShapeStyle(.tertiary)
            case .simulated: return AnyShapeStyle(.secondary)
            }
        }
    }

    let kind: Kind?

    var body: some View {
        if let kind {
            Text(kind.text)
                .font(.system(size: kind.fontSize))
                .foregroundStyle(kind.style)
                .frame(height: InspectorView.whiteBalanceStatusHeight)
                .accessibilityIdentifier("inspector.whiteBalance.statusText.\(kind.text)")
        } else {
            EmptyView()
        }
    }
}

/// What the 细节 card's **decoder** rows draw, in order (派单 040).
///
/// Four rows and nothing else: the card used to end with a line of decoder prose (「解码参数 · v9 ·
/// 0 = 系统默认」) and a second label per row (「基线 0.50」). Both are gone, and making the rows data
/// is what lets a test hold the card's entire text surface instead of a screenshot.
///
/// 2026-10-28 (078 B8 / 096): 色差 R / 色差 B are **not** in this table and must not be: these four
/// are a re-*develop* (`DetailAxis`, `CIRAWFilter`, greyed per decoder version), while 色差 is a
/// re-*render* on S0. Since 096 they live on their own 校正 card (`InspectorView.caRows`).
public struct DetailCardContent: Equatable, Sendable {

    public struct Row: Equatable, Sendable {
        public var axis: DetailAxis
        /// The row's label — also the undo label for one drag.
        public var title: String
        /// The slider's travel, from the axis itself: 细节 **0…30** (amount 0…3), the other three
        /// 0…100 (amount 0…1). 042 — one travel per axis, per Apple's `CIRAWFilter.h`.
        public var range: ClosedRange<Double>
        /// The number's format: integers, no percent sign.
        public var format: String
        /// The quantization the **model** applies (1 position unit = **0.1** of `detailAmount`,
        /// 0.01 of the other three).
        ///
        /// 046: this is never handed to a `Slider` — a `step:` makes SwiftUI draw tick marks, and no
        /// slider in this panel has them. `DetailSettings.setPosition` is what rounds.
        public var step: Double
        /// 046: a decoder parameter, so the row draws the **bar** — not the round knob.
        public var shape: SliderShape
        /// 047: typeable, like every other row (no card opts out).
        public var editable: Bool = true
    }

    public var rows: [Row]

    public init(rows: [Row]) { self.rows = rows }

    /// The shipped card: the four axes of `DetailAxis.panelOrder`, each row's travel / number format /
    /// step taken from **its own axis** (042: 细节 0…30 → amount 0…3, the other three 0…100 → 0…1),
    /// one shape.
    public static let standard = DetailCardContent(
        rows: DetailAxis.panelOrder.map {
            Row(axis: $0, title: $0.title, range: $0.range,
                format: $0.format, step: $0.step, shape: .bar)
        })
}

/// The panel's **card chrome**: glass, hairline, insets, and a title row with an optional accessory.
///
/// One definition, used by both `InspectorView.card(_:reset:_:)` (accessory = `EmptyView`) and the
/// 裁切 card (`TransformPanel.swift`, also `EmptyView` since 086 removed its header button).
/// A second copy of this chain — the four paddings, the material, the 9 pt corner, the 8 % hairline —
/// is how two cards in the same column start to look like two different panels.
///
/// The title keeps 047's double-click verb (`ResetOnDoubleClick`) when a `reset` is given, so a card
/// with an accessory cannot accidentally lose the group reset.
struct InspectorCardShell<Accessory: View, Content: View>: View {

    let title: String
    var reset: (() -> Void)?
    /// 221: a card whose title is not a `Section` (the 修复 card) can name its AX node without
    /// inventing a second header row. Empty for every existing card.
    var titleAccessibilityID: String?

    private let accessory: () -> Accessory
    private let content: () -> Content

    init(title: String,
         reset: (() -> Void)? = nil,
         titleAccessibilityID: String? = nil,
         @ViewBuilder accessory: @escaping () -> Accessory,
         @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.reset = reset
        self.titleAccessibilityID = titleAccessibilityID
        self.accessory = accessory
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier(titleAccessibilityID ?? "")
                    .modifier(ResetOnDoubleClick(action: reset, help: InspectorView.resetGroupHelp))
                Spacer(minLength: 0)
                accessory()
            }
            content()
        }
        .padding(.horizontal, WorkspaceLayout.cardInsetH)
        .padding(.vertical, WorkspaceLayout.cardInsetV)
        .frame(maxWidth: .infinity, alignment: .leading)
        // Small widget container: glass here, matte everywhere else (§2b item 5).
        .background(.regularMaterial,
                    in: RoundedRectangle(cornerRadius: WorkspaceLayout.cardCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WorkspaceLayout.cardCornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}

/// Double-click on a row's label = back to that slider's default (派单 040 / 047).
///
/// A `nil` action leaves the label a plain label. Every row of a *parameter* card passes one (047 made
/// the parameter required in `sliderRow`, so a new card cannot forget it): for a tone or color row the
/// default is the field's own value in `EditModel.neutral`, for a 细节 row it is the *body's* baseline
/// position (50 on a Leica for colour NR — never a nominal 0), for 色温/色调 it is as shot.
///
/// The card titles use it too, with `help` pointing at the group verb instead of the parameter one.
///
/// Internal, not `private`: `SliderRow` (its own file) and 蒙版's card title install the same gesture,
/// so the modifier that means 「双击…复位」 lives in one place for the whole panel.
struct ResetOnDoubleClick: ViewModifier {
    let action: (() -> Void)?
    var help: String = InspectorView.resetParameterHelp

    func body(content: Content) -> some View {
        if let action {
            content
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { action() }
                .help(help)
        } else {
            content
        }
    }
}

// MARK: - 派单 047: typing a number into a row

/// What a row's number accepts, and what a typed value means.
///
/// Kept out of the view for the same reason `SliderRowStyle` and `DetailCardContent` are values: the
/// rules are the contract, and a rule a test can call is a rule that cannot rot silently.
///
/// 057 changed what "cannot rot" means here: `swift test` *can* have a window session (a test builds a
/// real `NSWindow`, focuses a real `NSTextField` and drives its field editor), so the keystroke
/// **wiring** is no longer read off the source — `NumberFieldTypingTests` drives real AppKit callbacks
/// through it. The rules below are still asserted directly, because they are still pure functions.
enum SliderValueInput {

    /// The two outcomes a submitted string can have.
    enum Outcome: Equatable {
        /// A number, already clamped into the row's travel — write it, then commit (one snapshot).
        case value(Double)
        /// Not a number: beep, put the old number back, write **nothing** (no edit, no history).
        case rejected
    }

    /// `12`, `-3`, `0.5`, `.5`, `-0.25`, `007` are numbers; `abc`, `""`, `  `, `--3`, `+3`, `1,5`,
    /// `1.2.3`, `nan`, `inf` are not.
    ///
    /// The rule is the task's, literally: digits, an optional leading sign, an optional decimal point —
    /// nothing else. It is deliberately **not** `Double(text)`: that accepts `+3`, `1e5` and `nan`, and
    /// a row that silently turned `nan` into a document value would poison a cache key.
    static func parse(_ text: String) -> Double? {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return nil }
        var seenDot = false
        var digits = 0
        for (offset, ch) in t.enumerated() {
            switch ch {
            case "-" where offset == 0 && t.count > 1:
                continue
            case "." where !seenDot:
                seenDot = true
            case "0"..."9":
                digits += 1
            default:
                return nil
            }
        }
        guard digits > 0, let v = Double(t), v.isFinite else { return nil }
        return v
    }

    /// The number as the field shows it **while editing**: no unit, no leading `+`, no padding, and no
    /// `format` — `%.0f` would turn a typed `0.5` into `0` on the way back in (047 forbids exactly that
    /// truncation: typed `0.5` must read back as `0.5`).
    static func editingText(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        if value == 0 { return "0" }                                  // also −0
        if value == value.rounded(), abs(value) < 1e9 { return String(format: "%.0f", value) }
        return String(format: "%.6g", value)
    }

    /// 052: the same clean number, but at most `decimals` places — 曝光's box shows `1.48`, never
    /// `1.4829`, while a whole number stays whole (`2`, not `2.00`: the panel's integer rows must not
    /// grow a `.0` just because the user clicked into them).
    ///
    /// `decimals == 0` means "no cap" and is the plain 047 form: a `%.0f` row may hold `0.5` (047's
    /// contract — the field must not truncate what the document legitimately holds), so nothing is
    /// rounded away that the user did not ask to round.
    static func editingText(_ value: Double, decimals: Int) -> String {
        guard decimals > 0 else { return editingText(value) }
        guard value.isFinite else { return "0" }
        if value == 0 { return "0" }
        if value == value.rounded(), abs(value) < 1e9 { return String(format: "%.0f", value) }
        let text = String(format: "%.\(decimals)f", value)
        let digits = text.drop { $0 == "-" }
        if !digits.isEmpty, digits.allSatisfy({ $0 == "0" || $0 == "." }) { return "0" }
        return text
    }

    /// A submitted string, in the row's own travel.
    ///
    /// Out-of-range numbers are **clamped**, not rejected: a slider's travel is a fact about the
    /// control, and refusing `12` in a −4…+8 EV row would leave the user with a beep and no explanation.
    static func resolve(_ text: String, in range: ClosedRange<Double>) -> Outcome {
        guard let v = parse(text) else { return .rejected }
        return .value(min(max(v, range.lowerBound), range.upperBound))
    }
}

/// 派单 052: what a keystroke means to a number field that has just been focused.
///
/// The question the field asks is not "which key was this" but "did the user select something
/// first". A first keystroke that **replaces** a selection is a local edit (「只想改一位」); one that
/// merely inserts has to start from an empty buffer (「我以为自己在从头输入」— the bug 052 names:
/// clicking into `1.5` and typing `1.5` used to give `1.1.5`).
///
/// SwiftUI gives a `TextField` no key events and no selection, but it does hand back both strings,
/// and a change that removes nothing can only be an insertion. That is all this rule needs — no
/// click counting, no `onTapGesture`, no key monitor.
enum FirstKeystroke: Equatable {
    /// Nothing was selected: show exactly what was just typed (empty after a Backspace).
    case clear(typed: String)
    /// Something was selected before the key: the field's own replacement is what the user asked for.
    case inPlace

    /// The whole verdict, as a pure function of the buffer before and after one keystroke.
    static func decide(from old: String, to new: String) -> FirstKeystroke {
        // No change is no keystroke: a digit typed over the very same digit must not empty anything.
        guard old != new else { return .inPlace }
        let o = Array(old), n = Array(new)
        var prefix = 0
        while prefix < o.count, prefix < n.count, o[prefix] == n[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < o.count - prefix, suffix < n.count - prefix,
              o[o.count - 1 - suffix] == n[n.count - 1 - suffix] { suffix += 1 }
        let removed = o.count - prefix - suffix
        let inserted = String(n[prefix ..< max(prefix, n.count - suffix)])
        // A removal means the keystroke landed on a selection; an insertion means it only extended
        // the buffer we are about to throw away.
        if removed > 0, !inserted.isEmpty { return .inPlace }
        return .clear(typed: inserted)
    }
}

/// 052: a row's number while it is being typed — the buffer, and the one rule above.
///
/// The view holds this, the tests hold this: `begin` is focus, `end` is any of 047's three exits, and
/// the buffer is whatever the field editor really holds (`record`). Keeping the decision here (and not
/// in the view) is what makes 「第一次按键先清空」 a test instead of a screenshot.
///
/// 057 moved *where the decision is taken*, not what it decides: `judgeFirstEdit` is asked by the field
/// editor, before the character lands. `typed(from:to:)` is 052's string-diff form of the same rule —
/// it can only run after the change, and it is no longer the field's live path (a `TextField` binding
/// cannot repaint the character it just accepted). It is kept, and still driven directly by
/// `PanelEditingTests`, as the record of what 052 decided; the wiring is pinned by
/// `NumberFieldTypingTests`, through AppKit.
struct NumberFieldState: Equatable {
    /// What the field shows.
    private(set) var text: String = ""
    /// The field is the first responder's target: `↵`/`Esc`/blur mean something.
    private(set) var editing = false
    /// Focus arrived and nothing has been typed yet — the buffer is still the readout it replaced.
    private(set) var pendingClear = false
    /// The buffer as focus left it. A change whose `old` is not this one is not a keystroke at all
    /// (it is the field's own `begin`), so the rule must not read it as one.
    private(set) var origin: String = ""

    /// Focus gained: the resting readout becomes the clean editing text, and the next keystroke
    /// starts the buffer over.
    mutating func begin(_ editingText: String) {
        text = editingText
        origin = editingText
        pendingClear = true
        editing = true
    }

    /// One keystroke (or a paste) landed. Returns what the rule decided, or `nil` for an ordinary
    /// keystroke (the rule is spent); `text` is left holding the buffer the field should show.
    @discardableResult
    mutating func typed(from old: String, to new: String) -> FirstKeystroke? {
        guard old != new else { return nil }        // nothing landed: the rule is not spent
        let isFirst = editing && pendingClear && old == origin
        pendingClear = false
        guard isFirst else {
            text = new
            return nil
        }
        switch FirstKeystroke.decide(from: old, to: new) {
        case .clear(let typed):
            text = typed
            return .clear(typed: typed)
        case .inPlace:
            text = new
            return .inPlace
        }
    }

    /// 057: what the string-diff rule above cannot see, because it runs *after* the character has
    /// landed — the range the field editor is about to change, and the text replacing it.
    ///
    /// `true` means the affected range must become **the whole buffer**: a first insertion into a
    /// readout the user means to retype (`1.48` + `5` → `5`). `false` means the user's own range
    /// stands: a chosen selection ("只想改一位"), or a Backspace. The rule is spent either way — it is
    /// 「第一次按键」, not 「每一次按键」.
    mutating func judgeFirstEdit(affectedRange: NSRange, replacement: String) -> Bool {
        let armed = pendingClear
        pendingClear = false
        return armed && !replacement.isEmpty && affectedRange.length == 0
    }

    /// 057: the buffer the field editor actually holds, recorded after a change landed. This is what
    /// `submission(in:)` judges, so a commit can never read a string the user is not looking at.
    mutating func record(_ buffer: String) {
        text = buffer
    }

    /// One of the three exits: the field stops editing and shows `text` (the row's readout, or the
    /// old value after a cancel).
    mutating func end(_ text: String) {
        self.text = text
        origin = text
        editing = false
        pendingClear = false
    }

    /// What `↵` (or a blur) does with the buffer — 052's one addition to 047's three exits.
    enum Submission: Equatable {
        /// A number: write it, then commit (one history entry, exactly like a drag).
        case value(Double)
        /// The buffer is **empty**: the user cleared it and left. Keep the old value, write nothing,
        /// do not beep — `Esc`'s outcome, not the junk string's.
        case cancelled
        /// Not a number: beep, restore, write nothing (047's "非法输入不写历史").
        case rejected
    }

    /// The exit decision, as a pure function of the buffer.
    func submission(in range: ClosedRange<Double>) -> Submission {
        if text.trimmingCharacters(in: .whitespaces).isEmpty { return .cancelled }
        switch SliderValueInput.resolve(text, in: range) {
        case .value(let typed): return .value(typed)
        case .rejected: return .rejected
        }
    }
}

/// One row's number: a readout that turns into a text field (派单 047, 精度 052, 接线 057).
///
/// Always a real field — a `Text` plus an `onTapGesture` would give the mouse an entry and the keyboard
/// none (`Tab` reaches a control, not a label). What changes on focus is the *text*: the row's own
/// format while resting (`1.48 EV`), the clean number while editing (`1.48`), so the user types what
/// the document will hold.
///
/// The three exits are the task's three: `↵` commits, `Esc` cancels (old value back, no write), losing
/// focus commits. A rejected string beeps **and** restores — and because `onCommit` is never called, no
/// `applyEdit` and no `commitEdit` happen, which is the "非法输入不写历史" contract.
///
/// 057: the field itself is an `NSTextField` (`NumberFieldView` → `NumberTextField`), because
/// 「第一次按键先清空」 has to rewrite the affected **range** before the character lands — see
/// `NumberField.swift`. This view is only the row's data: value, travel, format, and the row's own
/// write path.
struct SliderNumberField: View {
    let value: Double
    let range: ClosedRange<Double>
    let format: String
    /// 052: decimals while editing (`2` for 曝光, `1` for a tone row, `0` = 047's clean number).
    var decimals: Int = 0
    /// 052: how the resting readout rounds (`.asIs` keeps 曝光's `1.48`; `.outward` is whole numbers).
    var rounding: InspectorView.SliderRounding = .asIs
    var fontSize: CGFloat = 10
    var width: CGFloat = 40
    var accessibilityID: String?
    /// Write + commit: the row's own path, so a typed value is one history entry exactly like a drag.
    let onCommit: (Double) -> Void

    var body: some View {
        // 057: no `@State`, no `Binding`, no `@FocusState` — the text lives in the `NSTextField`, and
        // the field editor is the only thing that knows where the caret is when a key arrives.
        NumberFieldView(row: NumberFieldRow(value: value, range: range, format: format,
                                            decimals: decimals, rounding: rounding),
                        fontSize: fontSize,
                        accessibilityID: accessibilityID,
                        onCommit: onCommit)
            .frame(width: width, height: fontSize + 4)
            .accessibilityIdentifier(accessibilityID ?? "")
            .help(Loc.t("点击数值可键盘输入：↵ 提交 · Esc 取消 · 点别处取消并退回原值"))
    }
}

// MARK: - the section's verbs

/// Everything the white-balance section can *do*, without SwiftUI (派单 009).
///
/// Three properties, and each one is a contract the tests hold:
///
///   1. **One write = one history snapshot.** `commitEdit` is called exactly once per user act, so
///      ⌘Z takes a preset or a dropper away in one press (the same rule the sliders follow).
///   2. **One write = one development.** The pair lands in `light.temperature/tint`, which since 006
///      is the *decoder's* input and part of the rung identity — so the loupe develops again instead
///      of re-tinting a stale buffer in S1 (identity there).
///   3. **As shot is `nil`, not a number.** Nothing here invents 6500 K: 原照设置 clears both fields,
///      which is the state that leaves `CIRAWFilter` alone.
@MainActor
public struct WhiteBalanceCommands {

    /// The picker's tag for "no preset matches" — a state, not a menu action.
    public static let customID = "custom"

    public let session: CatalogSession
    /// The file's as-shot pair, when the caller has a decode to ask (the loupe's resident buffer).
    /// Preferred over `session.capabilities` because it is the pair *this* buffer was made with.
    public let asShot: WhiteBalance?

    public init(session: CatalogSession, asShot: WhiteBalance? = nil) {
        self.session = session
        self.asShot = asShot
    }

    /// Write a pair (quantized), one history snapshot, with a label for the undo strip.
    ///
    /// Unlike the slider release this does **not** fold a value that lands within half a step of the
    /// file's as shot back to `nil`: a preset or a dropper sample is a stated intent ("this is the
    /// illuminant"), and silently turning 日光 into "as shot" on a 5500 K file would make the menu
    /// contradict the click. The slider keeps the fold, because there the user's thumb — not a
    /// preset — produced the number.
    @discardableResult
    public func commit(_ whiteBalance: WhiteBalance, label: String,
                       snapToMired: Bool = true) -> WhiteBalance {
        let wb = snapToMired ? whiteBalance.quantized() : whiteBalance.typed()
        session.applyEdit { model in
            model.light.temperature = wb.temperature
            model.light.tint = wb.tint
        }
        session.commitEdit(label: label, coalesce: false)
        return wb
    }

    /// 原照设置: both fields `nil`, one snapshot. An already-as-shot document is left alone
    /// (`EditHistory.commit` refuses an unchanged snapshot), so no phantom history entry appears.
    @discardableResult
    public func resetToAsShot() -> Bool {
        guard !session.edit.light.whiteBalance.isAsShot else { return false }
        session.applyEdit { model in
            model.light.temperature = nil
            model.light.tint = nil
        }
        session.commitEdit(label: Loc.t("原照设置"), coalesce: false)
        return true
    }

    /// The eyedropper's analytic solve alone — instant, no development.
    ///
    /// `nil` when the sample carries no colour (near-black, or a channel at zero): the document must
    /// not be touched, which is the difference between "the dropper refused" and "the dropper wrote a
    /// guess".
    public func solveDropper(_ sample: RGBSample) -> WhiteBalanceSolve? {
        WhiteBalanceSolver.neutral(for: sample, reference: reference)
    }

    /// The eyedropper's whole document effect: solve the sample, write it once (派单 009 C).
    ///
    /// `nil` when the sample carries no colour (near-black, or a channel at zero) — in that case the
    /// document is **not** touched, which is the difference between "the dropper refused" and "the
    /// dropper wrote a guess". The caller prints the hint either way.
    ///
    /// **This is the analytic answer only.** Since 194 the settled frame is `CIRAWFilter`'s, so the
    /// analytic pair lands with a measurable residual (13.71 % on the user's grey patch). Since 236 the
    /// click's primary route is `nativeDropper` (`CIRAWFilter.neutralLocation`); this analytic solve and
    /// `beginDropper` are the fallback for a file/point the native property cannot answer, and they are
    /// the ones the A/B comparison test measures against it.
    @discardableResult
    public func applyDropper(_ sample: RGBSample, label: String = Loc.t("吸管白平衡")) -> WhiteBalanceSolve? {
        // 195 tried inverting the preview's 3×3 here (`WhiteBalanceEstimate.neutral`) on the theory
        // that the dropper should invert the function it draws with. Measured on L1030433's grey
        // patch it is **worse**, not better: the 3×3 model's tint axis is not `CIRAWFilter`'s (it
        // asked 5950 K/+66 and the settled frame carried 16.3 % where the solver's answer left
        // 13.7 %). So the one body stays 143's solver — the residual is the estimate's, and hiding it
        // behind a second model would only move the error somewhere the tests do not look.
        guard let solve = solveDropper(sample) else { return nil }
        commit(solve.whiteBalance, label: label)
        return solve
    }

    /// **236 — the native click, synchronously.** Apple's decoder solves the point in the RAW domain
    /// (`neutralLocation`) and reports the pair; one document write, no development, no iteration.
    ///
    /// `nil` means the filter refused the file or the point had no in-range answer; the caller keeps
    /// `applyDropperRefined` / `beginDropper` as the fallback. The document is untouched on `nil`.
    @discardableResult
    public func nativeDropper(_ probe: WhiteBalanceNativeDropper.Probe,
                              label: String = Loc.t("吸管白平衡")) -> WhiteBalance? {
        guard let pair = WhiteBalanceNativeDropper.whiteBalance(at: probe) else { return nil }
        commit(pair, label: label)
        return pair
    }

    /// **236 — the native click, off the main thread** — what the inspector's dropper runs.
    ///
    /// Opens the filter and reads back `neutralTemperature`/`neutralTint` in a detached task, then
    /// writes the pair once on the main actor. `finish` receives `nil` when the native path could not
    /// answer (a refused file, or a point outside the document's range), which is the signal to run
    /// the iterative fallback; it is called on the main thread either way.
    public func beginNativeDropper(_ probe: WhiteBalanceNativeDropper.Probe,
                                   label: String = Loc.t("吸管白平衡"),
                                   finish: @escaping (WhiteBalance?) -> Void) {
        let session = self.session
        let asShot = self.asShot
        Task.detached(priority: .userInitiated) {
            let pair = WhiteBalanceNativeDropper.whiteBalance(at: probe)
            await MainActor.run {
                if let pair {
                    WhiteBalanceCommands(session: session, asShot: asShot).commit(pair, label: label)
                }
                finish(pair)
            }
        }
    }

    /// **The refined click, synchronously** — solve, then iterate against the decoder
    /// (`WhiteBalanceDropperRefiner`), then write the final pair **once**.
    ///
    /// This is now the **fallback** (236): it runs when `neutralLocation` cannot answer for this file
    /// or point. It stays because a file/decoder combination that refuses the native neutral must
    /// still produce something, and because it is the only measurement that can report a residual
    /// curve when it does.
    @discardableResult
    public func applyDropperRefined(_ sample: RGBSample,
                                    probe: WhiteBalanceDropperRefiner.Probe,
                                    maxDecodes: Int = WhiteBalanceDropperRefiner.maxDecodes,
                                    label: String = Loc.t("吸管白平衡"))
        -> (solve: WhiteBalanceSolve?, refinement: WhiteBalanceDropperRefiner.Refinement?) {
        guard let solve = solveDropper(sample) else { return (nil, nil) }
        let report = WhiteBalanceDropperRefiner.refine(initial: solve.whiteBalance, probe: probe,
                                                       maxDecodes: maxDecodes)
        commit(report.final, label: label)
        return (solve, report)
    }

    /// **The refined click, off the main thread** — what the inspector's dropper runs.
    ///
    /// Returns the analytic solve *immediately* (so the click handler returns in microseconds, not in
    /// four developments) and calls `finish` on the main thread when the iteration lands, having
    /// written the final pair exactly once. The refined pair replaces the analytic one **before** the
    /// document is touched, so no intermediate value is ever committed — nothing flickers through the
    /// undo stack.
    @discardableResult
    public func beginDropper(_ sample: RGBSample,
                             probe: WhiteBalanceDropperRefiner.Probe,
                             maxDecodes: Int = WhiteBalanceDropperRefiner.maxDecodes,
                             label: String = Loc.t("吸管白平衡"),
                             finish: @escaping (WhiteBalanceSolve?, WhiteBalanceDropperRefiner.Refinement?) -> Void)
        -> WhiteBalanceSolve? {
        guard let solve = solveDropper(sample) else {
            finish(nil, nil)
            return nil
        }
        let initial = solve.whiteBalance
        let session = self.session
        let asShot = self.asShot
        Task.detached(priority: .userInitiated) {
            let report = WhiteBalanceDropperRefiner.refine(initial: initial, probe: probe,
                                                           maxDecodes: maxDecodes)
            await MainActor.run {
                WhiteBalanceCommands(session: session, asShot: asShot).commit(report.final,
                                                                              label: label)
                finish(solve, report)
            }
        }
        return solve
    }

    /// 自动: the same solve against the picture's mean colour (grey-world).
    @discardableResult
    public func applyAuto(_ average: RGBSample, label: String = Loc.t("自动白平衡")) -> WhiteBalanceSolve? {
        guard let solve = WhiteBalanceSolver.auto(forAverage: average, reference: reference) else {
            return nil
        }
        commit(solve.whiteBalance, label: label)
        return solve
    }

    /// The illuminant the buffer on screen is referred to — the baseline the solve is absolute to.
    ///
    /// **236 corrected this.** The comment here used to say the decoded buffer is at the nominal
    /// 6500 K / 0. That was true in 143, when the pipeline decoded at as shot and applied our own S1
    /// gain; since 194 the settled frame is decoded **at the document's pair**, so a buffer made with
    /// 4000 K / +30 is not at 6500 K. Solving against `localReference` then asks the inverse for a
    /// pair relative to the wrong illuminant, and the measured cost on the synthetic chart is 33–595 %
    /// of the ideal gain (the iterative refiner cannot recover either: its first step is already at
    /// the 50000 K / +150 boundary). The reference must be the pair the pixels were actually decoded
    /// with: the document's own pair when it has one, otherwise the file's as-shot pair (which is what
    /// `.asShot` leaves the filter at), and only a caller with neither gets the nominal fallback.
    public var reference: WhiteBalanceSolver.Reference {
        let current = session.edit.light.whiteBalance
        if !current.isAsShot {
            return WhiteBalanceSolver.Reference(current, fallback: asShot ?? .asShot)
        }
        if let asShot { return WhiteBalanceSolver.Reference(asShot) }
        return WhiteBalanceSolver.localReference
    }
}

// MARK: - 派单 047: the panel's resets

/// Everything a double-click on a name or a card title *does*, without SwiftUI.
///
/// Same shape and same reason as `WhiteBalanceCommands`: the panel and the tests call one
/// implementation, so "复位" cannot mean one thing on screen and another in a test.
///
/// Three properties, and each is a contract the tests hold:
///
///   1. **A default is a field's own default, never a literal.** Tone and color fields are read out of
///      `EditModel.neutral` (the group's default initializer), 细节 fields go back to `nil` — "stop at
///      this body's baseline position", which is `0/50/0/50` on a Leica and not 0 — and 色温/色调 go
///      back to `nil`, i.e. as shot. Hard-coding `0` anywhere here would switch Apple's colour noise
///      reduction off (031) or claim an illuminant the file never had (006).
///   2. **One act = one snapshot.** `group(_:)` writes every field inside **one** `applyEdit` and ends
///      with **one** `commitEdit`, so ⌘Z takes the whole card back in one press. Committing per field
///      would give a double-click six history entries — the failure `PanelResetTests` keeps a negative
///      control for.
///   3. **Nothing changed = nothing written.** Every verb returns `false` and writes no snapshot when
///      the document is already at the default, so a stray double-click cannot truncate the redo branch.
@MainActor
public struct PanelResets {

    /// The cards that have a "default" to go back to.
    ///
    /// 蒙版 is deliberately absent: a mask is a *list*, not a group of numbers, so there is no whole-card
    /// default (047's table says the same). Its individual parameters are resettable in its own panel.
    public enum Group: String, CaseIterable, Sendable {
        case whiteBalance
        case light
        case color
        /// 2026-10-28: 黑白 — S3.4's switch and its eight 黑白混合 numbers, one double-click.
        case blackAndWhite
        case detail
        /// 2026-10-28 (096): 校正 — 色差 R / 色差 B, one double-click.
        case correction
        /// 164: 细节 — 纹理 / 清晰度 / 去噪 / 去彩噪, one double-click.
        case detailFX
        /// 2026-10-28: 效果 — 去雾 + 颗粒, one double-click (164 removed the detail rows).
        case effects
        /// 2026-10-28 (P0 色彩分级): 色彩分级 — the nine wheel numbers, one double-click.
        case colorGrading
        /// 179: 校准 — the seven numbers, one double-click (`PanelCardSpec.calibrationCard`'s scope).
        case calibration
        /// 140: 点颜色 — the optional sample and its five numbers, one double-click. The reset is
        /// `nil` (the card's default), not a zeroed object: unsampled and “sample at 0° / C 0” are
        /// the same state to the pipeline, and `nil` is the one that keeps the JSON byte-identical.
        case pointColor

        /// The card title this group is — the name the user double-clicked, and the undo label.
        public var title: String {
            switch self {
            case .whiteBalance: return InspectorView.Section.whiteBalance.title
            case .light: return InspectorView.Section.light.title
            case .color: return InspectorView.Section.color.title
            case .blackAndWhite: return InspectorView.Section.blackAndWhite.title
            case .detail: return InspectorView.Section.detail.title
            case .correction: return InspectorView.Section.correction.title
            case .detailFX: return InspectorView.Section.detailFX.title
            case .effects: return InspectorView.Section.effects.title
            case .colorGrading: return InspectorView.Section.colorGrading.title
            case .calibration: return InspectorView.Section.calibration.title
            case .pointColor: return InspectorView.Section.pointColor.title
            }
        }
    }

    public let session: CatalogSession
    /// The loupe, when there is one: a 细节 reset also ends the preview-rung adjustment, so the frame
    /// develops full size at the settle (031's rule, which the single-parameter reset already followed).
    public let loupe: LoupeController?

    public init(session: CatalogSession, loupe: LoupeController? = nil) {
        self.session = session
        self.loupe = loupe
    }

    // MARK: the decoder model (细节 card, owner 2026-10-27)

    /// Pick one item of the file's own version list, as **one** document edit and **one** history entry.
    ///
    /// `"8"` (when the file offers it) is stored as **`nil`** — "ask for nothing", which is the D2′
    /// default and the byte-identical pre-change decode; anything else is stored verbatim. That keeps
    /// "the default is v8" true without inventing an assignment that Apple's own default does not make.
    ///
    /// 425 — 「ask for nothing」 now means **the automatic choice**, not the literal `"8"`. On a file
    /// the 409 rule upgrades (`auto == "9.dng"`, i.e. a high-ISO frame) storing `nil` for a picked
    /// `"8"` would make the decode path re-run the rule and put the user back on `9.dng` — the picker
    /// would refuse to move. So `nil` is written only for the spelling that *is* the automatic one
    /// (`auto`, else `defaultDecoderSpelling` → `"8"` before any capabilities); every other pick is an
    /// explicit assignment, including `"8"` on a v9 file.
    ///
    /// This is a **decode** input (`EditModel.decodeInputs` carries it, and — since the rung identity
    /// gained its `ver=` component — the ladder, the queue and `isCurrentPhoto` all see it as a
    /// different buffer), so the pick alone re-develops: no slider has to be touched afterwards.
    ///
    /// **The four amounts are forced back to this version's defaults** — `detailSettings = .identity`,
    /// i.e. all four sliders at the body's own baseline, which assigns nothing to `CIRAWFilter`:
    ///
    ///   · a version change is the coarsest decode input, and `v9` does not honour 色彩降噪 / 细节 at
    ///     all (`isColorNoiseReductionSupported` / `isDetailSupported` are false on that instance). The
    ///     old behaviour carried the numbers across the switch and then relied on `applyDetail`'s veto
    ///     to leave them unwritten — the panel showed 70 on a slider that could no longer do anything,
    ///     and the first thing the user did with it was "why did my colour NR stop working";
    ///   · the defaults are the *body's*, not zero (`nil` = 50 for colour NR on a Leica, 100 for
    ///     sharpness on an R5), so "back to default" must be `.identity`, never a literal;
    ///   · it is written in the **same** `applyEdit` as the version, so one ⌘Z takes back both halves.
    ///
    /// `false` when the version is already the document's, so a picker reporting its own state cannot
    /// mint empty snapshots (and cannot silently reset four sliders either).
    @discardableResult
    public func decoderVersion(_ spelling: String, offered: [String], auto: String? = nil) -> Bool {
        // 425: 「回到自动」= picking the automatic spelling itself. `nil` then means "let the rule
        // decide at decode time", which is exactly what the picker's own 自动 branch displays.
        let autoSpelling = auto ?? InspectorView.defaultDecoderSpelling(offered: offered)
        let stored: String? = (spelling == autoSpelling) ? nil : spelling
        guard stored != session.edit.decoderVersion else { return false }
        session.applyEdit {
            $0.decoderVersion = stored
            // An explicit spelling is a hand pick: clear the automatic result it no longer describes
            // (and `7.dng` pins as the legacy hand pick by having no resolved result). Picking the
            // **automatic** spelling keeps the resolved fact the open already installed, so the key
            // stays `ver=<spelling>` and the frame is not developed twice.
            if stored != nil { $0.resolvedDecoderVersion = nil }
            // The same edit, not a second one: 版本 + 四轴 = 一条历史 (see the type's own note above).
            $0.detailSettings = .identity
        }
        // 077: 换解码版本是**一个命令**，不参与"同参数连续拖动"的合并。
        let committed = session.commitEdit(label: Loc.t("解码模型"), coalesce: false)
        // A command, not a slider tick: the user is already looking at the result and will not move
        // the pointer to make the low-resolution whole picture follow. Arm its rebuild now; the next
        // landed frame (the new development) is what actually renders it.
        if committed { loupe?.refreshLowResFullFrameForDecodeInputs() }
        return committed
    }

    /// 555 Phase 3 — the Picker's **自动** item and the pinned families in one command.
    ///
    /// - `.auto` with `spelling == nil`: the document stores 自动 + the resolved spelling the
    ///   capabilities already know (`auto`). The next frame re-resolves with the current 解码偏好.
    /// - `.auto` with a spelling: a version the three-way policy cannot name (`7`, `7.dng`); it is
    ///   stored as the legacy pin — present, no resolved result — and keeps its pixels.
    /// - `.v8` / `.v9`: the spelling is pinned; the 设置 cannot move it and a rejected spelling falls
    ///   back only inside that family.
    ///
    /// One pick = one history entry, and the four decoder amounts go back to the body's baseline in
    /// the same entry (the 425 rule, unchanged).
    @discardableResult
    public func decoderPolicy(_ policy: DecoderVersionPolicy, spelling: String? = nil,
                              offered: [String], auto: String? = nil) -> Bool {
        var next = session.edit
        switch policy {
        case .auto:
            if let spelling {
                next.decoderVersionPolicy = .auto
                next.decoderVersion = spelling
                next.resolvedDecoderVersion = nil
            } else {
                next.decoderVersionPolicy = .auto
                next.decoderVersion = nil
                next.resolvedDecoderVersion = auto
            }
        case .v8, .v9:
            guard let spelling else { return false }
            next.decoderVersionPolicy = policy
            next.decoderVersion = spelling
            next.resolvedDecoderVersion = nil
        }
        next.detailSettings = .identity
        guard !EditHistory.isSemanticallyIdentical(session.edit, next) else { return false }
        session.applyEdit { $0 = next }
        let committed = session.commitEdit(label: Loc.t("解码模型"), coalesce: false)
        if committed { loupe?.refreshLowResFullFrameForDecodeInputs() }
        return committed
    }

    // MARK: one parameter

    /// Double-click on a row's name: that field back to its own default. One snapshot; `false` when it
    /// was already there.
    @discardableResult
    public func field(_ keyPath: WritableKeyPath<EditModel, Double>, label: String) -> Bool {
        let fallback = EditModel.neutral[keyPath: keyPath]
        guard session.edit[keyPath: keyPath] != fallback else { return false }
        session.applyEdit { $0[keyPath: keyPath] = fallback }
        // 077: 双击复位是一个命令（默认值那一下），不折进它前面那次拖动。
        return session.commitEdit(label: label, coalesce: false)
    }

    /// Double-click on 降噪 / 色彩降噪 / 细节 / 锐化: back to **this body's default position**.
    ///
    /// `nil` is the only honest spelling of that position: the number differs per body (Leica 50, R5
    /// sharpness 100, Sony luminance NR 38), so the document stores "untouched" and the decoder keeps
    /// Apple's own amount. One snapshot, and the loupe is told the adjustment is over.
    @discardableResult
    public func detail(_ axis: DetailAxis) -> Bool {
        guard session.edit.detailSettings[axis] != nil else { return false }
        session.applyEdit { $0.detailSettings[axis] = nil }
        let committed = session.commitEdit(label: axis.title, coalesce: false)
        loupe?.endDetailAdjustment()
        return committed
    }

    /// 164 — double-click on 去摩尔纹: back to **this file's own amount** (`nil`), one history entry.
    @discardableResult
    public func moire() -> Bool {
        guard session.edit.detailSettings.moire != nil else { return false }
        session.applyEdit { $0.detailSettings.moire = nil }
        let committed = session.commitEdit(label: Loc.t("去摩尔纹"), coalesce: false)
        loupe?.endDetailAdjustment()
        return committed
    }

    // MARK: 黑白 (S3.4, 2026-10-28)

    /// The 黑白 switch, as **one** document edit and **one** history entry.
    ///
    /// `coalesce: false` for 077's reason (`decoderVersion`, the double-click resets): a switch is a
    /// discrete command, so 开 → 关 → 开 must be three rows, not one folded into the drag before it.
    /// Like those verbs it writes nothing when the document is already there, so a `Toggle` that
    /// reports its own state cannot mint an empty snapshot.
    ///
    /// **It does not touch the eight mixes.** Switching back to colour leaves them in the document
    /// (they encode nothing while the switch is off, and `EditModel.keyMaterial(.bw)` is what keeps a
    /// cached colour frame unaware of them), which is exactly what makes 「关掉置灰、不归零，重新打开
    /// 值就回来」 true.
    @discardableResult
    public func blackAndWhite(_ on: Bool) -> Bool {
        guard session.edit.color.blackAndWhite != on else { return false }
        session.applyEdit { $0.color.blackAndWhite = on }
        return session.commitEdit(label: InspectorView.Section.blackAndWhite.title, coalesce: false)
    }

    /// Double-click on one 黑白混合 row's name: **that** band's mix back to 0, one snapshot.
    ///
    /// The band index is table state, so it is an argument here rather than something this type could
    /// look up (the same rule as `hslField`): the row the user double-clicked is the row the panel drew.
    /// 0 is the field's own default — `HSLBand()` is all zeros, i.e. "this hue deposits exactly its own
    /// lightness", so the grey is the plain OKLab lightness again at that hue.
    ///
    /// This verb does **not** consult the switch. The card already makes an off row inert
    /// (`SliderRow.enabled` → `.disabled`), so「能双击的标签」and「活着的滑杆」are the same set; a verb
    /// that also refused while the switch is off would put the same rule in two places and let them
    /// disagree after a change to either. What it does write is exactly one band's mix: the other seven
    /// bands, the switch, and the three HSL axes keep what they hold.
    @discardableResult
    public func blackAndWhiteField(_ band: Int) -> Bool {
        guard session.edit.color.bands.indices.contains(band),
              session.edit.color.bands[band].mix != 0 else { return false }
        session.applyEdit { model in
            guard model.color.bands.indices.contains(band) else { return }
            model.color.bands[band].mix = 0
        }
        // The undo label is the row's own title (the band's name), like every other card's row.
        return session.commitEdit(label: HSLBands.bandNames[band], coalesce: false)
    }

    /// Double-click on 色温 or 色调: **that axis** back to as shot (`nil`). The other axis keeps whatever
    /// it holds — a document is allowed to pin Kelvin and follow the file's tint.
    @discardableResult
    public func whiteBalanceField(isTemperature: Bool) -> Bool {
        let current = session.edit.light.whiteBalance
        let stored = isTemperature ? current.temperature : current.tint
        guard stored != nil else { return false }
        let next = isTemperature ? WhiteBalance(temperature: nil, tint: current.tint)
                                 : WhiteBalance(temperature: current.temperature, tint: nil)
        session.applyEdit { model in
            model.light.temperature = next.temperature
            model.light.tint = next.tint
        }
        return session.commitEdit(label: isTemperature ? Loc.t("色温") : Loc.t("色调"), coalesce: false)
    }

    // MARK: a whole card

    /// 派单 051: 双击曲线卡标题 = **四张表一起**回恒等 — one snapshot.
    ///
    /// Not a `Group` case: `Group` is the enum `PanelResetTests` holds to exactly four cards
    /// (白平衡/Light/Color/细节), and the curve is its own kind of default — "四张 4096 点表逐字节回到
    /// `i/(N−1)`", which is what lets the kernel take its copy branch again (`CurveLUT.isIdentity`).
    /// Adding a case there would change the meaning of an existing list to make room for a verb that
    /// is not a field group.
    ///
    /// The guard is `CurveLUT.isIdentity` and not "已经等于 identity": a curve that is not literally
    /// `CurvePoint.linear` but whose tables are the identity has nothing to write, and writing it would
    /// put a snapshot in the history that ⌘Z would undo into the same picture.
    @discardableResult
    public func curve() -> Bool {
        guard !CurveLUT.isIdentity(session.edit.curve) else { return false }
        session.applyEdit { $0.curve = .identity }
        return session.commitEdit(label: InspectorView.Section.curve.title, coalesce: false)
    }

    /// Double-click on a card's title: the whole card back to its defaults in **one** snapshot.
    @discardableResult
    public func hsl() -> Bool {
        guard session.edit.color.hasBands || session.edit.color.hasGlobal else { return false }
        session.applyEdit {
            $0.color.bands = ColorGroup.identityBands
            $0.color.global = HSLBand()
        }
        return session.commitEdit(label: InspectorView.Section.hsl.title)
    }

    /// Double-click on one of the HSL card's three rows: **that** band's field back to 0 (its own
    /// default — `HSLBand()` is all zeros, which is "this band does nothing"), one snapshot. Band 8 is
    /// 全局 (101), the same three fields on `color.global`.
    ///
    /// The band index is view state, so it is an argument here rather than something this type could
    /// look up: the row the user double-clicked is the row the panel drew.
    @discardableResult
    public func hslField(_ band: Int, _ axis: HSLAxis) -> Bool {
        let isGlobal = band == ColorGroup.bandCount
        guard isGlobal || session.edit.color.bands.indices.contains(band) else { return false }
        let current = isGlobal ? session.edit.color.global : session.edit.color.bands[band]
        let already: Bool
        switch axis {
        case .hue: already = current.hue == 0
        case .saturation: already = current.saturation == 0
        case .luminance: already = current.luminance == 0
        }
        guard !already else { return false }
        session.applyEdit { model in
            if isGlobal {
                switch axis {
                case .hue: model.color.global.hue = 0
                case .saturation: model.color.global.saturation = 0
                case .luminance: model.color.global.luminance = 0
                }
                return
            }
            guard model.color.bands.indices.contains(band) else { return }
            switch axis {
            case .hue: model.color.bands[band].hue = 0
            case .saturation: model.color.bands[band].saturation = 0
            case .luminance: model.color.bands[band].luminance = 0
            }
        }
        return session.commitEdit(label: axis.title)
    }

    /// 125: **the whole card, derived from its spec.** Every row's field back to
    /// `EditModel.neutral` in one `applyEdit` and one history entry; `false` when nothing moved.
    ///
    /// There are no field names here on purpose. A row that moves between two `PanelCardSpec`s moves
    /// its reset scope with it — the bug 116 left behind (暗角 moved cards but this verb still reset
    /// only `optics`) cannot be expressed: the scope *is* `card.rows`.
    @discardableResult
    public func group(_ card: InspectorView.PanelCardSpec) -> Bool {
        let neutral = EditModel.neutral
        guard card.rows.contains(where: {
            session.edit[keyPath: $0.keyPath] != neutral[keyPath: $0.keyPath]
        }) else { return false }
        session.applyEdit { model in
            for row in card.rows { model[keyPath: row.keyPath] = neutral[keyPath: row.keyPath] }
        }
        return session.commitEdit(label: card.section.title, coalesce: false)
    }

    /// Double-click on a card's title: the whole card back to its defaults in **one** snapshot.
    @discardableResult
    public func group(_ group: Group) -> Bool {
        switch group {
        case .whiteBalance:
            // 原照设置: both fields `nil` = "leave the decoder's own balance alone". This is the one
            // group whose default is the *file's*, not the document's, and it re-develops the RAW.
            return WhiteBalanceCommands(session: session, asShot: loupe?.asShotWhiteBalance)
                .resetToAsShot()

        case .light, .color, .calibration, .correction, .detailFX, .effects:
            // 125: the card's own table decides its scope — no field names here. Moving a row between
            // cards moves its reset with it, and one `applyEdit` + one `commitEdit` stays one snapshot.
            guard let card = InspectorView.PanelCardSpec.all.first(where: { $0.group == group }) else {
                return false
            }
            return self.group(card)

        case .blackAndWhite:
            // 2026-10-28: the card's **own** two things — the switch and the eight mixes — back to
            // `ColorGroup.identity` in one snapshot: 黑白 off, eight zeros. vibrance/saturation belong
            // to Color and the three HSL axes to the HSL card, so a double-click here must not undo
            // work done on either (076's rule for `.color`, read the other way round).
            guard session.edit.color.blackAndWhite || session.edit.color.hasMix else { return false }
            session.applyEdit { model in
                model.color.blackAndWhite = false
                for i in 0..<min(model.color.bands.count, ColorGroup.bandCount) {
                    model.color.bands[i].mix = 0
                }
            }
            return session.commitEdit(label: group.title, coalesce: false)

        case .detail:
            // All four `nil` = 停在机身的基线位置 (0/50/0/50 on a Leica) — *not* 0, which would turn
            // Apple's colour noise reduction off and move the pixels. The card's first row is the
            // 解码模型, so the same double-click also takes it back to **V8** (the default): a reset
            // that left the card on V9 would restore four sliders and then grey them out again.
            //
            // 2026-10-28 (096): 色差已搬到校正卡 — this card's title no longer touches `optics`.
            let changed = !session.edit.detailSettings.isIdentity || session.edit.decoderVersion != nil
            guard changed else { return false }
            session.applyEdit {
                $0.detailSettings = .identity
                $0.decoderVersion = nil
            }
            let committed = session.commitEdit(label: group.title, coalesce: false)
            loupe?.endDetailAdjustment()
            return committed

        case .colorGrading:
            // 2026-10-28 (P0 色彩分级): the card's own nine numbers, back to `ColorGradingGroup.identity`
            // (all zeros) in one snapshot. Nothing else is touched — not `color.vibrance` (Color's), not
            // the bands (HSL's) — which is 076's rule for `.color` read from the other side: a
            // double-click on this card must not undo work done on another one.
            //
            // The padded `guard` is what keeps a stray double-click from minting an empty snapshot (and
            // truncating a redo branch): nothing changed, nothing written.
            guard !session.edit.colorGrading.isIdentity else { return false }
            session.applyEdit { $0.colorGrading = .identity }
            return session.commitEdit(label: group.title, coalesce: false)

        case .pointColor:
            // 140: the card's own object back to `nil` — unsampled, window 30°/30°, three zeros. The
            // other colour cards keep their work: a double-click here must not clear HSL's bands or
            // Color's saturation (076's rule, read from the new card's side).
            guard session.edit.color.point != nil else { return false }
            session.applyEdit { $0.color.point = nil }
            return session.commitEdit(label: group.title, coalesce: false)
        }
    }

    // MARK: 214 — geometry resets, derived from the card/section declarations

    /// One **section** of the transform workspace back to its default: **one** document edit, **one**
    /// history row, and the crop tool's draft re-seeded so the frame on screen is the frame just
    /// written.
    ///
    /// The scope is `CropSection.fields`, not a `switch` here: a section that moves to another card,
    /// or a field added to a section, changes its reset in the same edit that changes the declaration.
    @discardableResult
    public func cropSection(_ section: CropSection) -> Bool {
        reset(fields: section.fields, label: section.title)
    }

    /// 214 — a **card title's** double-click: the union of the card's sections' fields back to
    /// `GeometryGroup.identity`, in **one** snapshot.
    ///
    /// The caller names a `TransformCardSpec`, never a `CropSection`: 「裁切」 covers
    /// `.crop + .angle + .perspective`, 「旋转」 covers `.rotation + .mirror`, and the two keep their
    /// hands off each other because the declarations are disjoint.
    @discardableResult
    public func cropCard(_ card: TransformCardSpec) -> Bool {
        reset(fields: card.fields, label: card.title)
    }

    /// The **one** geometry-reset implementation: every field in `fields` back to its value in
    /// `GeometryGroup.identity` (the document's own default initializer — never a literal), inside the
    /// one `cropGeometryVerb` edit. `false` when every named field was already there, so a stray
    /// double-click cannot mint an empty snapshot or truncate the redo branch.
    @discardableResult
    public func reset(fields: GeometryFieldSet, label: String) -> Bool {
        cropGeometryVerb(label: label) { geometry in
            PanelResets.writeDefaults(of: fields, into: &geometry)
        }
    }

    /// Fields → document writes, one `switch` over the field enum. The order is the enum's, so the
    /// same set always writes in the same order; each branch compares with `GeometryGroup.identity`
    /// before assigning, so a field already at its default is not a change.
    private static func writeDefaults(of fields: GeometryFieldSet, into geometry: inout GeometryGroup) -> Bool {
        let defaults = GeometryGroup.identity
        var changed = false
        for field in fields.ordered {
            switch field {
            case .cropRect:
                guard geometry.cropRect != defaults.cropRect else { continue }
                geometry.cropRect = defaults.cropRect
            case .aspectLock:
                guard geometry.aspectLock != defaults.aspectLock else { continue }
                geometry.aspectLock = defaults.aspectLock
            case .straightenDegrees:
                guard geometry.rotationDegrees != defaults.rotationDegrees else { continue }
                geometry.rotationDegrees = defaults.rotationDegrees
            case .quarterTurns:
                guard geometry.quarterTurns != defaults.quarterTurns else { continue }
                geometry.quarterTurns = defaults.quarterTurns
            case .flipHorizontal:
                guard geometry.flipHorizontal != defaults.flipHorizontal else { continue }
                geometry.flipHorizontal = defaults.flipHorizontal
            case .flipVertical:
                guard geometry.flipVertical != defaults.flipVertical else { continue }
                geometry.flipVertical = defaults.flipVertical
            case .perspectiveVertical:
                guard geometry.perspectiveVertical != defaults.perspectiveVertical else { continue }
                geometry.perspectiveVertical = defaults.perspectiveVertical
            case .perspectiveHorizontal:
                guard geometry.perspectiveHorizontal != defaults.perspectiveHorizontal else { continue }
                geometry.perspectiveHorizontal = defaults.perspectiveHorizontal
            case .perspectiveShear:
                guard geometry.perspectiveShear != defaults.perspectiveShear else { continue }
                geometry.perspectiveShear = defaults.perspectiveShear
            case .perspectiveAspect:
                guard geometry.perspectiveAspect != defaults.perspectiveAspect else { continue }
                geometry.perspectiveAspect = defaults.perspectiveAspect
            }
            changed = true
        }
        return changed
    }

    /// 双击整张变换卡 = 全部 geometry 回默认，**一条**历史（·⌘Z 一次）。
    ///
    /// 214: not a separate table any more — it is the union of the two cards' declarations, so a field
    /// that moves to a card is still covered here.
    @discardableResult
    public func cropGeometry() -> Bool {
        reset(fields: .all, label: InspectorView.Section.crop.title)
    }

    /// The one writer both crop resets go through: close the gesture's tool session, write, commit
    /// **one** row, and hand the new document back to the draft.
    ///
    /// 356 — a double-click is a command, not a gesture, so the close lives in
    /// `CatalogSession.commitGeometryCommand` where it is unconditional and a no-op without a session.
    /// The old shape ended a session, wrote, committed and **reopened** one; whether there had been a
    /// session to end decided how many rows this left, and therefore what the next ⌘Z restored.
    /// Nothing reopens one now: only a mouse-down does.
    private func cropGeometryVerb(label: String,
                                  _ mutate: (inout GeometryGroup) -> Bool) -> Bool {
        let committed = session.commitGeometryCommand(label: label, mutate)
        if committed {
            loupe?.afterCropGeometryReset()
        }
        return committed
    }

    // MARK: 色彩分级 (S3.8, 2026-10-28)

    /// Double-click on one of the card's nine rows: **that** number back to its own default (0, i.e. "this
    /// axis of this wheel does nothing"), one snapshot, `coalesce: false` — a reset is a discrete command,
    /// not the continuation of the drag before it (the same rule `blackAndWhiteField` follows).
    ///
    /// `row` is a table value, so the row a test resets is the row the card drew.
    @discardableResult
    public func colorGradingField(_ row: GradeRow) -> Bool {
        guard session.edit[keyPath: row.region.wheel][row.axis] != row.defaultValue else { return false }
        session.applyEdit { model in
            model[keyPath: row.region.wheel][row.axis] = row.defaultValue
        }
        return session.commitEdit(label: row.title, coalesce: false)
    }

    // MARK: 点颜色 (S3.6b, 140)

    /// Double-click on the card's title: the whole point-colour object back to `nil` in one snapshot
    /// (the `group(.pointColor)` case, exposed with the card's own verb like `hsl()`).
    @discardableResult
    public func pointColor() -> Bool {
        group(.pointColor)
    }

    /// Double-click on one of the point card's five rows: **that** field of the selected swatch back
    /// to `PointColor()`'s own default (30 / 30 / 0 / 0 / 0), one snapshot, `coalesce: false`.
    ///
    /// With no selection there is nothing to reset. The sampled YUV is **not** row-resettable — it is
    /// not a slider, and “reset the sample” is the card's own title double-click
    /// (`group(.pointColor)`).
    @discardableResult
    public func pointColorField(_ axis: PointColorAxis) -> Bool {
        guard var set = session.edit.color.point,
              let index = set.active,
              set.swatches.indices.contains(index) else { return false }
        let fallback = PointColor()
        guard set.swatches[index][axis] != fallback[axis] else { return false }
        set.swatches[index][axis] = fallback[axis]
        session.applyEdit { $0.color.point = set }
        return session.commitEdit(label: Loc.t("点颜色 {0}", String(describing: (axis.title))), coalesce: false)
    }
}

// MARK: - 072 §E — the inspector is inert while 裁切 mode owns the canvas

/// The inspector's hosting view, gated at the **event layer**.
///
/// The user's report was not 「侧栏要变灰」 but 「同时拖侧栏与裁切框时，侧栏被调节」: the panel kept taking
/// drags while the crop frame was being dragged, so one hand's gesture was split between two controls
/// and the document changed under a crop the user had not applied. Greying the rows would not fix that
/// (a greyed slider still swallows the press; a greyed row still says "right panel"), so the gate is
/// where the event enters the panel: while `isEditingGated`, `hitTest` answers `nil` for the whole
/// subtree, which means no AppKit control and no SwiftUI row inside it can be pressed, dragged, typed
/// into, scrolled or focused. Nothing about the panel's *content* changes, and the moment the tool
/// closes the same view is live again (one property, flipped by `LoupeController.onCropModeChange`).
///
/// 缩放控制条 is **not** in here: it lives on the canvas (`ZoomGlassSlider`), which is why §E4 can keep
/// it live without weakening §E1.
///
/// 2026-10-27 — the *decision* of when to gate moved to `WorkspaceRootView.updateInspectorGate()`,
/// because it now has two inputs: the crop mode and the workspace. 变换 is exempt (that card **is** the
/// crop tool's controls — 宽高比, 角度, 应用/取消), every other workspace is gated
/// exactly as §E1 measured. This class only implements one bool.
public final class InspectorHostingView: NSHostingView<InspectorView> {

    /// True while 裁切 mode is on. Set from the workspace, which owns both halves.
    public var isEditingGated: Bool = false {
        didSet {
            guard isEditingGated != oldValue else { return }
            // A press that was already in flight when the tool opened must not finish inside the
            // panel: drop first responder and let AppKit rebuild the cursor rects.
            if isEditingGated, let window, window.firstResponder === self {
                window.makeFirstResponder(nil)
            }
            window?.invalidateCursorRects(for: self)
        }
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isEditingGated else { return nil }
        return super.hitTest(point)
    }
}

// 「自动黑电平」图标的框探针搬到 `BlackLevelAutoProbe.swift`：
// 060 的 SliderStyleTests 禁止本文件出现 AppKit 包装视图（面板里只许 SwiftUI Slider），
// 而探针必须是真的 NSView —— 与 ChromaticAberrationProbe / EffectsRowProbe 同一处理。

// MARK: - the enabled read-back probe

/// Reports the `isEnabled` SwiftUI actually resolved for one slider row.
///
/// Why a probe and not a control: on macOS 27 a SwiftUI `Slider` is drawn by SwiftUI itself — there is
/// no AppKit slider in the subview tree (055/060 measured it, `SliderStyleTests` records the same) — and
/// the accessibility tree is empty in a test run, so "is this row live?" has no AppKit property to
/// read. A child of the row that reads `@Environment(\.isEnabled)` **is** the answer: `.disabled(!enabled)`
/// is what writes that environment value, so a bug that dropped the modifier reads back `true` here.
///
/// Inert in production (a zero-size clear rectangle); the log is only ever read by the tests.
struct DetailRowEnabledProbe: View {
    let title: String
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear { DetailRowEnabledLog.shared.record(title: title, isEnabled: isEnabled) }
            .onChange(of: isEnabled) { _, new in
                DetailRowEnabledLog.shared.record(title: title, isEnabled: new)
            }
    }
}

/// Where `DetailRowEnabledProbe` reports to. A tiny lock-guarded table, keyed by the row's title.
public final class DetailRowEnabledLog: @unchecked Sendable {
    public static let shared = DetailRowEnabledLog()
    private let lock = NSLock()
    private var values: [String: Bool] = [:]

    public func record(title: String, isEnabled: Bool) {
        lock.lock(); values[title] = isEnabled; lock.unlock()
    }
    public func reset() {
        lock.lock(); values.removeAll(); lock.unlock()
    }
    public func value(_ title: String) -> Bool? {
        lock.lock(); defer { lock.unlock() }; return values[title]
    }
    public var snapshot: [String: Bool] {
        lock.lock(); defer { lock.unlock() }; return values
    }
}
