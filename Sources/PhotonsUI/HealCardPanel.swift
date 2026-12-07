import PhotonsLocalization
import SwiftUI
import PhotonsCore

// MARK: - 221: 修复 is its own card, next to the mask card

/// The 蒙版 workspace's two cards, declared once.
///
/// `reset` is a **declaration**, not a missing branch (214's rule): `.none` says the card has no
/// "default" to go back to, so a future reader cannot mistake "no reset" for "forgot the reset".
/// The 蒙版 card resets the selected mask (`PanelResets.maskCard(_:)`); the 修复 card deliberately
/// has no double-click verb — its spots are a list, and "the default list" is not a thing.
public struct MaskWorkspaceCardSpec: Equatable, Sendable {

    public enum Reset: String, Equatable, Sendable {
        /// Double-click puts the **selected mask** back in one snapshot.
        case selectedMask
        /// Explicitly none: the 修复 card has no defaults to restore.
        case none
    }

    public let title: String
    public let reset: Reset

    public init(title: String, reset: Reset) {
        self.title = title
        self.reset = reset
    }

    /// 蒙版 — title and reset scope unchanged (`Section.masks.title`).
    public static let mask = MaskWorkspaceCardSpec(title: InspectorView.Section.masks.title,
                                                   reset: .selectedMask)

    /// 修复 — the card this task split out of 蒙版. No reset by design.
    public static let heal = MaskWorkspaceCardSpec(title: Loc.t("修复"), reset: .none)

    /// Top-to-bottom, the order `InspectorView` mounts them.
    public static let all: [MaskWorkspaceCardSpec] = [.mask, .heal]

    /// The title's double-click action, derived from `reset` — the same value the view uses, so the
    /// declaration and the gesture cannot disagree.
    @MainActor
    public func resetAction(session: CatalogSession) -> (() -> Void)? {
        switch reset {
        case .none:
            return nil
        case .selectedMask:
            return {
                guard let id = session.selectedMaskID else { return }
                _ = PanelResets(session: session).maskCard(id)
            }
        }
    }
}

/// The 修复 card: the tool button, the count, the mode picker, 自动取源, the last source status, and
/// one row per spot — everything 078 put inside the mask card, now in its own card.
///
/// It keeps the same chrome as every other card (`InspectorCardShell`: glass, hairline, the
/// `WorkspaceLayout.cardInset*` paddings and corner radius), and it renders **always** — an empty
/// document is an empty card with its controls still usable, not a missing card.
public struct HealCardPanel: View {

    @Bindable public var session: CatalogSession
    /// Kept for symmetry with `MaskListPanel` and for a future eyedropper-style source picker; the
    /// card's current controls are all session/view state and do not need the canvas.
    public let loupe: LoupeController?

    public init(session: CatalogSession, loupe: LoupeController? = nil) {
        self.session = session
        self.loupe = loupe
    }

    public var body: some View {
        let card = MaskWorkspaceCardSpec.heal
        InspectorCardShell(title: card.title,
                           reset: card.resetAction(session: session),
                           titleAccessibilityID: "inspector.card.heal.title",
                           accessory: { EmptyView() }) {
            content
        }
        .accessibilityIdentifier("inspector.card.heal")
        // 221 readback seam: the AX tree is empty in `swift test`, so the card publishes its own
        // title/count and the tool button's frame for a hosted test.
        .background(alignment: .topLeading) {
            HealCardProbeHost(title: card.title, spotCount: session.edit.healSpots.count)
                .frame(width: 1, height: 1)
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            // 586 — the first row is **status only**: the count and the preset's name. It is not a
            // button and does not take clicks; both entries are the labelled buttons below.
            HStack(spacing: 6) {
                Text(Loc.t("修复"))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                Text("\(session.edit.healSpots.count)/\(HealSpot.maxCount)")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 4)
            }
            .allowsHitTesting(false)
            .accessibilityIdentifier("inspector.heal.status")

            // 586 — 修复 / 红眼 are two **entries**, not a mode strip: either one arms the spot tool,
            // and clicking the already-active one disarms it. The bandage and eye glyphs stay.
            HStack(spacing: 2) {
                ForEach(HealToolMode.allCases, id: \.rawValue) { mode in
                    healArmButton(mode)
                }
            }
            .accessibilityIdentifier("inspector.redeye.mode")

            // 229 — 修复 / 克隆 is a property of the spot, not of the card's chosen tool; it stays a
            // picker, just on its own row so the first row remains pure status.
            if session.healToolMode == .heal {
                Picker("", selection: healModeBinding) {
                    ForEach(HealMode.allCases, id: \.rawValue) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .controlSize(.mini)
                .labelsHidden()
                .frame(width: 86)
                .accessibilityIdentifier("inspector.heal.mode")
            }
            if session.healToolMode == .redeye {
                redEyeControls
            } else {
                // 607 — the preset is in **points**, and it is the size the next click draws. Changing
                // it with a spot selected refinds that spot's source at the new radius; with nothing
                // selected it is view state only.
                HStack(spacing: 6) {
                    Text(Loc.t("大小"))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Slider(value: presetRadiusBinding,
                           in: CatalogSession.healRadiusPointsRange)
                        .controlSize(.mini)
                        .accessibilityIdentifier("inspector.heal.radius")
                    Text(String(format: "%.0f pt", session.healRadiusPoints))
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .trailing)
                }
            }
            Toggle(Loc.t("自动取源"), isOn: Binding(get: { session.autoHealSource },
                                            set: { session.autoHealSource = $0 }))
                .toggleStyle(.checkbox)
                .font(.system(size: 10))
                .controlSize(.mini)
                .accessibilityIdentifier("inspector.heal.autoSource")
                .help(Loc.t("搜索缺陷周围 2–4 个半径的环形带，取边界最像的一块做源；关掉 = 老行为（右移一个半径）"))
            if let source = session.lastHealSource {
                Text(healSourceStatus(source))
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                    .accessibilityIdentifier("inspector.heal.sourceStatus")
            }
            if session.edit.healSpots.isEmpty {
                Text(Loc.t("还没有修复点"))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("inspector.heal.empty")
            } else {
                ForEach(session.edit.healSpots) { spot in
                    healRow(spot)
                }
            }
        }
    }

    /// One of the card's two tool entries. Both are icon + label and use the same active fill, so
    /// only the armed preset is blue; the other stays secondary.
    private func healArmButton(_ mode: HealToolMode) -> some View {
        let active = session.healTool && session.healToolMode == mode
        return Button {
            if active {
                session.healTool = false
            } else {
                session.healTool = true
                session.healToolMode = mode
                // One canvas gesture at a time: arming the spot tool disarms the brush.
                session.maskTool = .off
            }
        } label: {
            Label(mode.label, systemImage: Self.armIcon(mode))
                .font(.system(size: 10, weight: .medium))
                .frame(maxWidth: .infinity)
                // 276/586 — under `.plain` the hit area is the label's **content**, not its bounds:
                // a click in the gap between the glyph and the text fell through. The entry is the
                // whole label, so make the full-width frame clickable.
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .controlSize(.mini)
        .toolActive(active)
        .accessibilityAddTraits(active ? [.isSelected] : [])
        .accessibilityIdentifier(Self.armIdentifier(mode))
        .help(Self.armHelp(mode))
        // Its frame is the button's, so a hosted test can click the real SwiftUI button
        // (AX is empty under `swift test`). `hitTest` is nil: the probe never eats a click.
        .background(HealToolProbeHost(mode: mode, isArmed: active,
                                      identifier: Self.armIdentifier(mode)))
    }

    private static func armIcon(_ mode: HealToolMode) -> String {
        switch mode {
        case .heal: return "bandage"
        case .redeye: return "eye"
        }
    }

    private static func armIdentifier(_ mode: HealToolMode) -> String {
        switch mode {
        case .heal: return "inspector.heal.arm.heal"
        case .redeye: return "inspector.heal.arm.redeye"
        }
    }

    private static func armHelp(_ mode: HealToolMode) -> String {
        switch mode {
        case .heal:
            return Loc.t("点画布 = 在点击处加一个修复点；源点自动搜索，关掉自动取源则取右边一个半径。⌥+滚轮 或 [ / ] 调大小")
        case .redeye:
            return Loc.t("红眼是 修复 的一个预设：点一次找红瞳并修正，拖动连续修补")
        }
    }

    /// 229 — the two controls that only mean something for 红眼. Shown when that segment is on.
    private var redEyeControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(Loc.t("半径"))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Slider(value: redEyeRadiusBinding, in: RedEye.radiusPointsRange)
                    .controlSize(.mini)
                    .accessibilityIdentifier("inspector.redeye.radius")
                Text(String(format: "%.1f pt", session.redEyeRadiusPoints))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, alignment: .trailing)
            }
            HStack(spacing: 6) {
                Text(Loc.t("强度"))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Slider(value: redEyeStrengthBinding, in: 0 ... 100)
                    .controlSize(.mini)
                    .accessibilityIdentifier("inspector.redeye.strength")
                Text("\(Int((session.redEyeStrength * 100).rounded()))")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, alignment: .trailing)
            }
            Text(Loc.t("点一下修一只红眼；拖动连续修补"))
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
                .accessibilityIdentifier("inspector.redeye.hint")
        }
    }

    private func healRow(_ spot: HealSpot) -> some View {
        HStack(spacing: 6) {
            Text(spot.kind == .redeye ? Loc.t("红眼") : spot.mode.label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .frame(width: 26, alignment: .leading)
            Slider(value: spotRadiusBinding(spot),
                   in: CatalogSession.healRadiusPointsRange,
                   onEditingChanged: { editing in
                       // 607 §5.2 — the drag only changes the radius (and the preview); the
                       // mouse-up re-runs the source search once and writes one history row.
                       if !editing { session.refindHealSource(for: spot.id) }
                   })
            .controlSize(.mini)
            Text(String(format: "%.0f pt", pointRadius(of: spot)))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 40, alignment: .trailing)
            Button {
                session.deleteHealSpot(spot.id)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .controlSize(.mini)
            .accessibilityIdentifier("inspector.heal.delete.\(spot.id)")
            .help(Loc.t("删除这个修复点"))
        }
        .accessibilityIdentifier("inspector.heal.row.\(spot.id)")
    }

    /// One spot's radius in view points, for the rows. The document keeps short-edge units, so this
    /// is the same projection conversion the ring uses (never a second constant).
    private func pointRadius(of spot: HealSpot) -> Double {
        let points = session.healPhotoShortEdgePoints?()
            ?? (CatalogSession.defaultHealRadiusPoints / HealSpot.defaultRadius)
        return spot.radius * points
    }

    private func spotRadiusBinding(_ spot: HealSpot) -> Binding<Double> {
        Binding(get: { pointRadius(of: spot) },
                set: { points in
                    guard let shortEdge = session.healPhotoShortEdgePoints?(),
                          shortEdge.isFinite, shortEdge > 0 else { return }
                    // 607 §5.2 — a drag tick writes the radius only; `refindHealSource` on release
                    // does the one search + one history row.
                    session.setHealRadius(points / shortEdge, for: spot.id,
                                          commitSearch: false, commit: false)
                })
    }

    private var presetRadiusBinding: Binding<Double> {
        Binding(get: { session.healRadiusPoints },
                set: { session.setHealRadiusPoints($0) })
    }

    /// One line of truth about where the last new spot's source came from — the search never
    /// silently falls back, so the panel says which answer the user actually got.
    private func healSourceStatus(_ source: HealSourceResult) -> String {
        switch source.status {
        case .found:
            return String(format: Loc.t("源：自动（%.1f 个半径）"), source.distanceInRadii)
        case .noCandidateAccepted:
            return Loc.t("源：带内无可用源，用默认")
        case .searchSkipped:
            return Loc.t("源：默认")
        }
    }

    private var redEyeRadiusBinding: Binding<Double> {
        Binding(get: { session.redEyeRadiusPoints },
                set: { session.redEyeRadiusPoints = min(max($0,
                                                             RedEye.radiusPointsRange.lowerBound),
                                                          RedEye.radiusPointsRange.upperBound) })
    }

    private var redEyeStrengthBinding: Binding<Double> {
        Binding(get: { session.redEyeStrength * 100 },
                set: { session.redEyeStrength = min(max($0, 0), 100) / 100 })
    }

    private var healModeBinding: Binding<HealMode> {
        Binding(get: { session.healMode },
                set: { mode in
                    session.healMode = mode
                    // A mode picked in the panel applies to the spot the panel is pointed at too —
                    // otherwise the segmented control would look like it did nothing on an existing
                    // spot.
                    if let id = session.selectedHealSpotID ?? session.edit.healSpots.last?.id {
                        session.setHealMode(mode, for: id)
                    }
                })
    }
}

// MARK: - the readback seam

/// What the 修复 card reports when the AX tree is unavailable (`swift test` is not a trusted
/// accessibility client): the declared title and how many spots the card is drawing.
public final class HealCardProbe: NSView {
    public private(set) var title: String = ""
    public private(set) var spotCount: Int = 0
    public var isEmpty: Bool { spotCount == 0 }

    /// Never a hit target and never drawn: it exists to be read.
    public override func hitTest(_ point: NSPoint) -> NSView? { nil }
    public override var isOpaque: Bool { false }

    public func publish(title: String, spotCount: Int) {
        self.title = title
        self.spotCount = spotCount
    }
}

struct HealCardProbeHost: NSViewRepresentable {
    var title: String
    var spotCount: Int

    func makeNSView(context: Context) -> HealCardProbe {
        let probe = HealCardProbe()
        probe.publish(title: title, spotCount: spotCount)
        return probe
    }

    func updateNSView(_ probe: HealCardProbe, context: Context) {
        probe.publish(title: title, spotCount: spotCount)
    }
}

/// One 修复/红眼 entry's own frame. Full-size on purpose (a 1 × 1 probe would give a test no target
/// to click), never a hit target, never drawn. `mode` tells the two entries apart; the accessibility
/// identifier is published here too because the AX tree is unavailable under `swift test`.
public final class HealToolProbe: NSView {
    public private(set) var mode: HealToolMode = .heal
    public private(set) var isArmed: Bool = false

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }
    public override var isOpaque: Bool { false }

    public func publish(mode: HealToolMode, isArmed: Bool, identifier: String) {
        self.mode = mode
        self.isArmed = isArmed
        setAccessibilityIdentifier(identifier)
    }
}

struct HealToolProbeHost: NSViewRepresentable {
    var mode: HealToolMode
    var isArmed: Bool
    var identifier: String

    func makeNSView(context: Context) -> HealToolProbe {
        let probe = HealToolProbe()
        probe.publish(mode: mode, isArmed: isArmed, identifier: identifier)
        return probe
    }

    func updateNSView(_ probe: HealToolProbe, context: Context) {
        probe.publish(mode: mode, isArmed: isArmed, identifier: identifier)
    }
}
