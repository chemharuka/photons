import PhotonsLocalization
import AppKit
import PhotonsCatalog
import PhotonsCore

/// One editor window: titlebar contract, the workspace, and the commands the menu dispatches.
///
/// No `NSToolbar` (§2b item 1) and no storyboard/XIB anywhere: the window, its content and its
/// menus are built in code, which is what every surviving editor in the survey does.
public final class EditorWindowController: NSWindowController, NSMenuItemValidation {

    public let session = CatalogSession()
    public private(set) var rootView: WorkspaceRootView!

    public init(size: NSSize = NSSize(width: 1440, height: 900)) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: size.width, height: size.height),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered,
                              defer: false)
        window.title = "Photons"
        window.titleVisibility = .hidden
        // 标题栏本身必须是**透明**的：它盖在 contentView 之上，只要 AppKit 在那里画自己的底板，
        // 底下那块 `HeaderGlassView`（.headerView / .behindWindow）就会被压低一层——那正是
        // 「系统红绿灯看着像自画的」这半个问题的来源（另一半是顶栏曾经填的不透明底色）。
        // 三颗按钮仍然由 AppKit 提供：尺寸/位置/点击/失焦变灰都不是我们画的。
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false      // only the title strip drags (Phos contract)
        window.minSize = WorkspaceLayout.minimumWindowSize
        window.backgroundColor = .windowBackgroundColor
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenPrimary]
        super.init(window: window)

        rootView = WorkspaceRootView(session: session)
        window.contentView = rootView
        window.setFrameAutosaveName("PhotonsEditorWindow")
        if window.frame.width < WorkspaceLayout.minimumWindowSize.width {
            window.setContentSize(size)
        }
        window.center()
        // 474 — the row lives on the app's 编辑 menu, but its visibility is per-window state
        // (`session.selection`), so it is installed here rather than baked into `MainMenu.build()`.
        installBatchDenoiseMenuItem()
        installBrowserShortcutMonitor()
    }

    public required init?(coder: NSCoder) { fatalError("no nibs in this app") }

    deinit {
        // A local monitor is retained by the event loop; without this the window controller (and its
        // window) would outlive the closed editor.
        if let monitor = browserShortcutMonitor { NSEvent.removeMonitor(monitor) }
    }

    // MARK: opening

    @discardableResult
    public func openLibrary(at url: URL) throws {
        try session.open(url)
        window?.title = "Photons — \(url.deletingPathExtension().lastPathComponent)"
        window?.representedURL = url
        rootView.needsLayout = true
        // 539 — `Catalog.open` succeeded and the anchor is known: warm its first v9 development
        // while the grid is up. Background, one photo, no frame is rendered or presented.
        rootView.loupeController.prewarmV9ForAnchor()
    }

    public func openLibraryPanel() {
        rootView.openLibraryPanel()
    }

    // MARK: commands (used by the menu and by `--ui-smoke`)

    public func showGrid() {
        session.mode = .grid
        rootView.showModule(for: .grid)
        window?.makeFirstResponder(rootView.gridController.collectionView)
    }

    public func showLoupe() {
        guard let id = session.anchorID else { return }
        session.activate(id)
        rootView.showModule(for: .loupe)
        window?.makeFirstResponder(rootView.loupeController.canvasView)
    }

    public func toggleFilmstrip() {
        rootView.toggleFilmstrip()
    }

    public func showBrowserAsList() {
        rootView.setBrowserMode(.list)
    }

    public func showBrowserAsFilmstrip() {
        rootView.setBrowserMode(.filmstrip)
    }

    public func selectAllAssets() {
        session.setSelection(Set(session.assets.map(\.id)), anchor: session.anchorID ?? session.assets.first?.id)
    }

    // MARK: export (M5)

    /// The live export sheet, when one is up. Held so the window owns its sheet's lifetime (and so
    /// `--ui-smoke` can assert on the same object the 导出… menu item created).
    public private(set) var exportSheet: ExportSheetController?

    /// File ▸ 导出… — disabled when there is no export target, because an export of nothing writes
    /// nothing. 602: an empty selection in the loupe still exports the photo on screen.
    public func showExportSheet() {
        guard let window, !session.exportTargetIDs.isEmpty else { return }
        if let existing = exportSheet, existing.isPresented { return }
        let controller = ExportSheetController(session: session)
        exportSheet = controller
        controller.present(in: window)
    }

    @objc public func exportAction(_ sender: Any?) { showExportSheet() }

    // MARK: import (M6)

    /// 文件 ▸ 导入照片… (⇧⌘I). The work lives in `WorkspaceRootView`'s `ImportCoordinator`, which
    /// owns the progress line it drives; the window only forwards the command, so the menu and
    /// `--ui-smoke` take the same path.
    public func beginImport() { rootView.beginImport() }

    public var isImporting: Bool { rootView.isImporting }

    @objc public func importAction(_ sender: Any?) { beginImport() }

    // MARK: develop presets (M5)

    /// Develop ▸ 预设 ▸ <name>. The name travels in `representedObject` (a menu is rebuilt from the
    /// library, so a tag index would go stale the moment a preset is renamed).
    @objc public func applyPresetAction(_ sender: Any?) {
        guard let name = presetName(sender) else { return }
        session.applyPreset(named: name)
    }

    /// 从当前照片新建预设… — one name, then the capture. No group picker: "the whole look" is what
    /// the menu command means, and the sheet's 保存为预设… is where a narrower save belongs (081 §4).
    @objc public func newPresetFromCurrentAction(_ sender: Any?) {
        guard session.anchorAsset != nil else { return }
        guard let name = askPresetName(Loc.t("预设 {0}", String(describing: (session.presetRecords.count + 1)))) else { return }
        session.createPresetFromCurrent(named: name)
    }

    /// The app's one preset-naming dialog — the menu's 新建 and the copy sheet's 保存为预设… both go
    /// through it, so a preset is named the same way whichever door the user came in by.
    ///
    /// A closure property so a test can answer it without a modal (the same seam as
    /// `presentCopySheet`); the shipped value is the alert.
    public var askPresetName: (String) -> String? = { defaultName in
        let alert = NSAlert()
        alert.messageText = Loc.t("新建预设")
        alert.informativeText = Loc.t("当前照片的外观会保存为预设（不含蒙版）。")
        alert.addButton(withTitle: Loc.t("保存"))
        alert.addButton(withTitle: Loc.t("取消"))
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = Loc.t("预设名称")
        field.stringValue = defaultName
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let trimmed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    @objc public func deletePresetAction(_ sender: Any?) {
        guard let name = presetName(sender) else { return }
        session.deletePreset(named: name)
    }

    @objc public func setDefaultPresetAction(_ sender: Any?) {
        guard let name = presetName(sender) else { return }
        session.setDefaultPreset(named: name)
    }

    private func presetName(_ sender: Any?) -> String? {
        if let item = sender as? NSMenuItem, let name = item.representedObject as? String {
            return name
        }
        return session.presetRecords.first?.name
    }

    // MARK: history commands

    /// ⌘Z. The loupe re-renders because `undo()` bumps `editRevision`, the same signal a slider
    /// produces — an undo is not special-cased anywhere in the render path.
    @discardableResult
    public func undoEdit() -> Bool {
        session.undo()
    }

    /// ⇧⌘Z.
    @discardableResult
    public func redoEdit() -> Bool {
        session.redo()
    }

    // MARK: rating / flag / colour label commands
    //
    // These write `assets.rating` / `assets.flag` / `assets.color_label` and nothing else — no
    // snapshot, no `develop_json`, no `editRevision`. That is why the menu can offer them while ⌘Z
    // stays grey with an empty history: a rating is not something to undo.

    /// Tagged 0…5.
    @discardableResult
    public func applyRating(_ stars: Int) -> Bool {
        session.setRatingForSelection(stars)
    }

    /// Tagged like `AssetFlag`: 1 = pick, 2 = reject; 0 or anything else clears (U).
    @discardableResult
    public func applyFlag(tag: Int) -> Bool {
        session.setFlagForSelection(AssetFlag(rawValue: tag == 1 ? "pick" : "reject")?.rawValue)
    }

    @discardableResult
    public func clearFlag() -> Bool {
        session.setFlagForSelection(nil)
    }

    /// Tagged 0…5 into `ColorLabel.allCases`.
    @discardableResult
    public func applyColorLabel(tag: Int) -> Bool {
        guard ColorLabel.allCases.indices.contains(tag) else { return false }
        return session.setColorLabelForSelection(ColorLabel.allCases[tag].rawValue)
    }

    /// ⌥0 — remove the label from the whole selection. `nil` is the same write the six values use.
    @discardableResult
    public func clearColorLabel() -> Bool {
        session.setColorLabelForSelection(nil)
    }

    // MARK: menu actions (nil-target items: AppKit walks the responder chain and lands here,
    // because a window controller sits between its window and the application)

    @objc public func openLibraryAction(_ sender: Any?) { openLibraryPanel() }

    @objc public func showGridAction(_ sender: Any?) { showGrid() }

    @objc public func showLoupeAction(_ sender: Any?) { showLoupe() }

    @objc public func toggleFilmstripAction(_ sender: Any?) { toggleFilmstrip() }

    @objc public func showBrowserListAction(_ sender: Any?) { showBrowserAsList() }

    @objc public func showBrowserFilmstripAction(_ sender: Any?) { showBrowserAsFilmstrip() }

    // MARK: browser chords (551 — ⌃⌘B / ⌃⌘A)

    /// The two menubar chords are **not** left to the menu alone: `NSTextView` treats a Control+letter
    /// as its own Emacs movement key (⌃B = one character back, ⌃A = start of line), so with a search
    /// field or an inspector value focused the chord never reaches 显示 ▸ 胶片条 / 侧栏. A local
    /// monitor is called before that dispatch, which is the same device `handleCropReturn` uses.
    private var browserShortcutMonitor: Any?

    private func installBrowserShortcutMonitor() {
        guard browserShortcutMonitor == nil else { return }
        browserShortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.handleBrowserMenuShortcut(event) else { return event }
            return nil
        }
    }

    /// True when `event` is ⌃⌘B/⌃⌘A aimed at this editor window. The current mode's own chord is
    /// consumed as a no-op — its menu row is grey (551), and the text field must not act on ⌃B/⌃A
    /// either when the user pressed the browser command.
    @discardableResult
    func handleBrowserMenuShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, let window else { return false }
        guard event.window === window || event.windowNumber == window.windowNumber else { return false }
        guard event.modifierFlags.intersection([.command, .control, .option, .shift])
            == [.control, .command] else { return false }
        switch chordLetter(event) {
        case "b":
            if rootView.browserMode != .filmstrip { toggleFilmstrip() }
            return true
        case "a":
            if rootView.browserMode != .list { showBrowserAsList() }
            return true
        default:
            return false
        }
    }

    /// `charactersIgnoringModifiers` is the letter on a menu key equivalent, but a field editor can
    /// see Control translated to the C0 character (⌃B = U+0002). Both spellings mean the same chord.
    private func chordLetter(_ event: NSEvent) -> String? {
        guard let characters = event.charactersIgnoringModifiers?.lowercased(),
              characters.count == 1, let scalar = characters.unicodeScalars.first else { return nil }
        if (1...26).contains(scalar.value) {
            return String(UnicodeScalar(scalar.value + 0x60)!)
        }
        return characters
    }

    @objc public func selectAllAction(_ sender: Any?) { selectAllAssets() }

    // MARK: zoom (显示 ▸ 适应窗口 / 1:1 … 8:1 / 放大 / 缩小)

    /// 适应窗口 (⌘0). The same destination as Z from 1:1 and as Escape — one `LoupeViewState.change`.
    @objc public func zoomFitAction(_ sender: Any?) { rootView.loupeController.zoomToFit() }

    /// 25% / 33.3% / 50% / 66.7% / 100% / 200% / 300% / 400% — the stop travels in the item's `tag`
    /// **as an index** into `LoupeController.menuZoomStops`.
    ///
    /// An index, not a percentage: `1.0/3.0` has no hundredths representation, so a `33` tag would
    /// land the action on 0.33 — a stop the menu never offered — and a `Double` tag on an `NSMenuItem`
    /// is a boxed `NSNumber` nobody wants to parse back. The array is the table of record.
    @objc public func zoomStopAction(_ sender: Any?) {
        guard let item = sender as? NSMenuItem,
              LoupeController.menuZoomStops.indices.contains(item.tag) else { return }
        rootView.loupeController.zoom(to: LoupeController.menuZoomStops[item.tag])
    }

    /// 放大 (⌘=, and ⌘+ on a US keyboard lands here too). Disabled outside the loupe.
    @objc public func zoomInAction(_ sender: Any?) { rootView.loupeController.zoomIn() }

    /// 缩小 (⌘−): below 1:1 there is only fit, so this is the inverse of `zoomIn`'s first half.
    @objc public func zoomOutAction(_ sender: Any?) { rootView.loupeController.zoomOut() }

    @objc public func undoAction(_ sender: Any?) { undoEdit() }

    @objc public func redoAction(_ sender: Any?) { redoEdit() }

    // MARK: 复制/粘贴设置 (078 P0-7)
    //
    // Four verbs, one payload (`CatalogSession.copiedSettings`):
    //
    //   复制设置 (⌘C)                  capture the anchor's non-default leaves, narrowed by the
    //                                 sticky checklist
    //   选择要复制的设置… (⌥⌘C)         the checklist — 全选 / 全不选 / 预设组合 — then copy
    //   粘贴设置 (⌘V)                   paste those groups onto the selection (or the anchor)
    //   粘贴设置（选择组…） (⇧⌘V)        narrow the payload at paste time, then paste
    //
    // **The focus rule** is the interesting one. These items own ⌘C/⌘V, and the app also has text
    // fields (the number fields, the preset name field, an export path). If a text field is being
    // edited, ⌘C must copy *text*: `validateMenuItem` greys the four items (so AppKit's menu
    // validation is right) **and** each action re-sends the event down the responder chain
    // (`NSText.copy:` / `NSText.paste:`), so a key equivalent that AppKit routes to us anyway cannot
    // eat the shortcut. That is the belt-and-braces version of 「焦点在文本域时 ⌘C 不被劫持」.

    /// True while a text editor owns the keyboard (a field editor or any `NSTextView`).
    var isTextEditing: Bool {
        guard let responder = window?.firstResponder else { return false }
        if let text = responder as? NSTextView { return text.isEditable || text.isFieldEditor }
        return responder is NSTextField
    }

    /// Hand a ⌘C/⌘V the text editor asked for to that editor, and report whether it took it.
    ///
    /// Sent **to the first responder** rather than `to: nil`: a `nil` target resolves from the key
    /// window, and a window that is not key (a sheet is up, the app is in the background, a test
    /// process never activated) has no key window — the shortcut would then vanish silently instead
    /// of reaching the field the user is typing in.
    private func forwardTextCommand(_ selector: Selector, sender: Any?) -> Bool {
        guard let responder = window?.firstResponder, responder.responds(to: selector) else {
            return false
        }
        NSApp.sendAction(selector, to: responder, from: sender)
        return true
    }

    /// 编辑 ▸ 复制设置 (⌘C) — **opens the card sheet first** (081 §1). ⌘C is a question about *what*
    /// to copy, so the sheet is where the answer lives; the menu item's title carries the last
    /// payload's size so the previous answer is still visible at a glance.
    ///
    /// The modal is behind `presentCopySheet` so a test can answer it without one — the same seam
    /// `askPresetName` gives the naming dialog.
    ///
    /// 156: `lazy` so the shipped closure can pass **this controller's window** into the sheet
    /// (`beginSheet`), making the dialog attached to the editor rather than centred on the screen.
    lazy var presentCopySheet: (CopySettingsAccessoryView.Purpose, CopySettingsSelection)
        -> CopySettingsAccessoryView.Outcome? = { [weak self] purpose, selection in
            guard let window = self?.window else { return nil }
            return CopySettingsAccessoryView.run(selection: selection, purpose: purpose, on: window)
        }

    @objc public func copySettingsAction(_ sender: Any?) {
        if isTextEditing {
            _ = forwardTextCommand(#selector(NSText.copy(_:)), sender: sender)
            return
        }
        guard session.canCopySettings else { return }
        guard let outcome = presentCopySheet(.copy, session.copySelection) else { return }
        switch outcome {
        case .confirm(let selection):
            session.copySettingsFromAnchor(selection: selection)
        case .savePreset(let selection):
            // 081 §4: the sheet's 保存为预设… — the checked cards on the anchor, stored as a preset.
            guard let name = askPresetName(Loc.t("预设 {0}", String(describing: (session.presetRecords.count + 1)))) else { return }
            session.createPresetFromCurrent(named: name, sections: selection.sections)
        }
    }

    /// 选择要复制的设置… (⌥⌘C) — the same sheet as ⌘C now that ⌘C asks first. Kept as a separate
    /// action because it is the responder-chain verb the old menu row and `--ui-smoke` call by name.
    @objc public func chooseCopySettingsAction(_ sender: Any?) {
        guard !isTextEditing, session.canCopySettings else { return }
        copySettingsAction(sender)
    }

    @objc public func pasteSettingsAction(_ sender: Any?) {
        if isTextEditing {
            _ = forwardTextCommand(#selector(NSText.paste(_:)), sender: sender)
            return
        }
        session.pasteSettings()
    }

    /// 粘贴设置（选择…） (⇧⌘V) — the same sheet, and the same answer type, as 复制: narrowing at paste
    /// time uses the selection's cards **and** parameter rows.
    @objc public func pasteSettingsWithChoicesAction(_ sender: Any?) {
        guard !isTextEditing, session.canPasteSettings else { return }
        guard case .confirm(let selection)? = presentCopySheet(.paste, session.copySelection) else { return }
        session.pasteSettings(selection: selection)
    }

    // MARK: 旋转/裁切 (task 035)
    //
    // The menu never touches the document: it asks the loupe's tool to enter, apply or cancel, and
    // the tool owns the draft, the one commit and the camera.
    //
    // 2026-10-27 — the 变换 submenu keeps **one** row now (⌘R): 应用 / 取消 / 两个翻转 live in the
    // inspector's 裁切 card. `applyCropAction` and `cancelCropAction` stay because they are the
    // responder-chain verbs the panel and `--ui-smoke` call by name (and `CropToolTests` pins that they
    // exist on the window); they are no longer menu rows.

    /// 变换 ▸ 裁切 (⌘R) **and** the 裁切 card's 直角尺 button: enter the tool, or apply and leave if it
    /// is already on.
    @objc public func toggleCropAction(_ sender: Any?) {
        rootView.loupeController.toggleCropTool()
    }

    /// 应用裁切 — one snapshot, one ⌘Z. The card's 应用 button and ↵ on the canvas.
    @objc public func applyCropAction(_ sender: Any?) {
        rootView.loupeController.applyCropTool()
    }

    /// 取消裁切: nothing is written. The card's 取消 button and Esc on the canvas.
    @objc public func cancelCropAction(_ sender: Any?) {
        rootView.loupeController.cancelCropTool()
    }

    // MARK: 变换 ▸ 顺时针/逆时针旋转 90° (P0-10)
    //
    // 072 §F cut the 变换 submenu down to the verbs that have no panel, and these two are the
    // exception that proves the rule: the card has the two buttons, and the **keyboard** has ⌘[ / ⌘]
    // because that is where a rotate lives in every photo app. Both doors call the same
    // `LoupeController.rotateQuarter`, which is the same document write either way.

    /// 变换 ▸ 顺时针旋转 90° (⌘]).
    @objc public func rotateClockwiseAction(_ sender: Any?) {
        rootView.loupeController.rotateQuarterClockwise()
    }

    /// 变换 ▸ 逆时针旋转 90° (⌘[).
    @objc public func rotateCounterClockwiseAction(_ sender: Any?) {
        rootView.loupeController.rotateQuarterCounterClockwise()
    }

    // MARK: 453 · 编辑 ▸ 自动调整 (⌘U)

    /// 编辑 ▸ 自动调整 — 黑电平 + 明暗 + 自动颜色, one write and one history row.
    ///
    /// From the grid/filmstrip's right-click the photo is opened first (the verb needs the loupe's
    /// frame graph to measure); the menu item itself is grey outside the loupe (`validateMenuItem`).
    @objc public func autoDevelopAction(_ sender: Any?) {
        if session.mode != .loupe {
            guard session.selection.count == 1, let id = session.anchorID else { return }
            session.activate(id)
        }
        _ = rootView.loupeController.autoDevelop()
    }

    // MARK: 474/478 · 编辑 ▸ 降噪 N 张（引擎）…

    /// 474/478 — the edit menu's batch rows. They are installed on the real `编辑` menu (the items
    /// must exist before AppKit validates them) and appear only while the selection has ≥ 2 photos.
    /// One row per engine, so the title says which path the click takes; both are per-window because
    /// the selection is, and a second editor window installs its own pair on the same application
    /// menu, which AppKit validates against the key window's controller.
    private var batchDenoiseMenuItems: [DenoiseEngine: NSMenuItem] = [:]

    /// Test seam for the 「已跳过 N 张」 sentence (the menu hides the alert behind a modal).
    public var presentDenoiseBatchNotice: ((String) -> Void)?

    public override func showWindow(_ sender: Any?) {
        installBatchDenoiseMenuItem()
        super.showWindow(sender)
    }

    /// Install (or reuse) the two batch rows, Ansel first then Nonlocal. `editMenu` is injectable so
    /// tests can drive the rows without an application menu; production finds 编辑 on `NSApp.mainMenu`.
    @discardableResult
    public func installBatchDenoiseMenuItem(in editMenu: NSMenu? = nil) -> NSMenuItem? {
        let menu = editMenu ?? NSApp?.mainMenu?.items
            .first(where: { $0.submenu?.title == Loc.t("编辑") })?.submenu
        guard let menu else { return nil }
        let action = #selector(batchDenoiseAction(_:))
        var stored: [DenoiseEngine: NSMenuItem] = [:]
        var anchor = menu.items.firstIndex(where: { $0.action == #selector(autoDevelopAction(_:)) })
            ?? (menu.items.count - 1)
        let count = session.selection.count
        for engine in DenoiseEngine.allCases {
            let tag = DenoiseMenuBuilder.tag(for: engine)
            let item: NSMenuItem
            if let existing = menu.items.first(where: { $0.action == action && $0.tag == tag }) {
                item = existing
            } else {
                item = NSMenuItem(title: DenoiseMenuBuilder.batchTitle(count: count, engine: engine),
                                  action: action, keyEquivalent: "")
                item.target = self
                item.tag = tag
                anchor += 1
                menu.insertItem(item, at: min(anchor, menu.items.count))
            }
            // Reused rows must follow the same engine/count as a fresh install.
            item.target = self
            item.tag = tag
            item.title = DenoiseMenuBuilder.batchTitle(count: count, engine: engine)
            item.isHidden = count < 2
            stored[engine] = item
            if let index = menu.items.firstIndex(where: { $0 === item }) { anchor = index }
        }
        batchDenoiseMenuItems = stored
        // The previous signature returned one row; keep returning Ansel so existing callers/tests can
        // still read its action without knowing about the pair.
        return stored[.ansel]
    }

    /// 编辑 ▸ 降噪 N 张（引擎）… — one background task, serial. The clicked row's `tag` picks the
    /// engine, exactly like the right-click batch rows; no sender keeps the old in-process default.
    @objc public func batchDenoiseAction(_ sender: Any?) {
        guard session.selection.count >= 2 else { return }
        let engine = (sender as? NSMenuItem)
            .flatMap { DenoiseMenuBuilder.engine(forTag: $0.tag) } ?? .nonlocal
        session.denoiseBatchSelection(engine: engine) { [weak self] message in
            guard let self else { return }
            if let present = self.presentDenoiseBatchNotice {
                present(message)
            } else {
                DenoiseMenuBuilder.presentBatchSkipAlert(message)
            }
        }
    }

    /// Refresh one batch row from the live selection, with the same per-engine availability rule the
    /// right-click rows use. Returns whether that row is clickable.
    @discardableResult
    private func refreshBatchDenoiseRow(_ row: NSMenuItem, engine: DenoiseEngine,
                                        count: Int, selectedIDs: [String]) -> Bool {
        row.title = DenoiseMenuBuilder.batchTitle(count: count, engine: engine)
        row.tag = DenoiseMenuBuilder.tag(for: engine)
        row.isHidden = count < 2
        if let reason = DenoiseMenuBuilder.batchUnavailableReason(session: session,
                                                                  selectedIDs: selectedIDs,
                                                                  engine: engine) {
            row.isEnabled = false
            row.toolTip = count >= 2 ? reason : nil
            return false
        }
        row.isEnabled = true
        row.toolTip = nil
        return true
    }

    // MARK: 080 · 原图 / 前后对比
    //
    // Three verbs, no document. Each one asks the loupe to change what its next frame is *of*; the
    // loupe re-renders (or composites) and nothing is written to the edit, the history or the decode
    // ladder. The menu is the keyboard's home for them (`\`, Y, ⇧Y), and the ticks below are the
    // state the user cannot otherwise see.

    /// 显示 ▸ 显示原图 (`\`): the decode, or the document again.
    @objc public func toggleShowOriginalAction(_ sender: Any?) {
        rootView.loupeController.toggleShowOriginal()
    }

    /// 显示 ▸ 前后对比 (Y): split the canvas between the decode and the document.
    @objc public func toggleCompareAction(_ sender: Any?) {
        rootView.loupeController.toggleCompare()
    }

    /// 显示 ▸ 对比方向 (⇧Y): 左右 ↔ 上下.
    @objc public func toggleCompareAxisAction(_ sender: Any?) {
        rootView.loupeController.toggleCompareAxis()
    }

    /// All six rating items share this action; the stars come from the item's tag.
    @objc public func ratingAction(_ sender: Any?) {
        guard let item = sender as? NSMenuItem else { return }
        applyRating(item.tag)
    }

    @objc public func pickAction(_ sender: Any?) { applyFlag(tag: 1) }

    @objc public func rejectAction(_ sender: Any?) { applyFlag(tag: 2) }

    @objc public func clearFlagAction(_ sender: Any?) { clearFlag() }

    /// Six colour items share this action; the label index comes from the tag.
    @objc public func colorLabelAction(_ sender: Any?) {
        guard let item = sender as? NSMenuItem else { return }
        applyColorLabel(tag: item.tag)
    }

    @objc public func clearColorLabelAction(_ sender: Any?) { clearColorLabel() }

    // MARK: photo stacks (§378) — 目录元数据，不是编辑
    //
    // ⌘G / ⇧⌘G. Both go through the session's one stack path (one transaction, one
    // `metadataRevision`), and neither touches `edit`, `history`, `develop_json` or `editRevision`:
    // a stack is a library fact, so ⌘Z must not walk it back.

    /// ⌘G — 堆叠所选照片.
    @discardableResult
    public func stackSelection() -> Bool {
        session.stackSelection() != nil
    }

    /// ⇧⌘G — 取消堆叠. Returns whether anything came back.
    @discardableResult
    public func ungroupSelection() -> Bool {
        session.ungroupSelection() > 0
    }

    @objc public func stackSelectionAction(_ sender: Any?) { stackSelection() }

    @objc public func ungroupSelectionAction(_ sender: Any?) { ungroupSelection() }

    // MARK: 477 · 保存 / 更新缩略图

    /// 文件 ▸ 保存 (⌘S) and 右键 ▸ 保存 — **only XMP**; DNG gets tag 700, other sources a sidecar.
    @objc public func saveAction(_ sender: Any?) {
        session.saveEditsToFiles()
    }

    /// 右键 ▸ 更新缩略图 — the slow, separate verb: decode + render + JPEG + IFD.
    @objc public func updateThumbnailAction(_ sender: Any?) {
        session.updateThumbnailsForSelection()
    }

    // MARK: 593 · 移出照片库 / 移出并删除…

    /// 文件 ▸ 移出照片库 (⌘⌫) — **no confirmation**: the entry goes, the original stays on disk.
    @objc public func removeFromLibraryAction(_ sender: Any?) {
        guard !isTextEditing, !session.metadataTargetIDs.isEmpty else { return }
        MissingFilesActions.remove(session.metadataTargetIDs, session: session, window: window)
    }

    /// 文件 ▸ 移出并删除… (⌫) — the existing verb owns the one confirmation and the recycle; the
    /// action only forwards, with `confirm: nil` so the real panel asks.
    @objc public func removeAndDeleteAction(_ sender: Any?) {
        guard !isTextEditing, !session.metadataTargetIDs.isEmpty else { return }
        MissingFilesActions.removeAndDelete(session.metadataTargetIDs, session: session,
                                            window: window, confirm: nil)
    }

    /// 撤销 DNG 里的上次写入 — kept as a responder-chain verb (not a main-menu row; it is not a
    /// daily action).
    @objc public func undoDNGWriteAction(_ sender: Any?) {
        _ = session.undoLastDNGWriteForSelection()
    }

    /// 从 DNG 读取编辑 — asks first: it overwrites the row and clears that photo's stack. Not on the
    /// main menu, for the same reason.
    public var confirmReadEditsFromDNG: ((String) -> Bool)?

    @objc public func readEditsFromDNGAction(_ sender: Any?) {
        guard let asset = session.anchorAsset, asset.ext.lowercased() == "dng" else { return }
        let confirmed = confirmReadEditsFromDNG?(asset.filename)
            ?? defaultConfirmReadEdits(filename: asset.filename)
        guard confirmed else { return }
        _ = session.readEditFromDNG(for: asset.id)
    }

    private func defaultConfirmReadEdits(filename: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = Loc.t("从 DNG 读取编辑？")
        alert.informativeText = Loc.t("会用「{0}」里的 photons:document 覆盖这张照片在库中的编辑，并清空它的撤销历史。", String(describing: (filename)))
        alert.addButton(withTitle: Loc.t("读取"))
        alert.addButton(withTitle: Loc.t("取消"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: menu validation

    public func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(undoAction(_:)):
            // Title carries the action being taken back ("撤销 Exposure"), and the item is grey
            // when there is nothing behind the cursor — a menu that lies about undo is a bug.
            item.title = session.undoLabel.map { Loc.t("撤销 {0}", String(describing: ($0))) } ?? Loc.t("撤销")
            return session.canUndo
        case #selector(toggleCropAction(_:)):
            // Ticked while the frame is up, and enabled only where there is a photo to crop.
            item.state = rootView.loupeController.isCropToolActive ? .on : .off
            return session.mode == .loupe && session.anchorID != nil
        case #selector(rotateClockwiseAction(_:)), #selector(rotateCounterClockwiseAction(_:)):
            // Enabled only where there is a photo to turn — the same rule as 裁切. Not ticked: a
            // rotation is a command, not a mode, and the card's badge is where the angle is read.
            return session.mode == .loupe && session.anchorID != nil
        case #selector(autoDevelopAction(_:)):
            // 453 — the measurement needs the loupe's frame graph and an anchor; outside the loupe the
            // row is grey (a grid click reaches the verb through the context menu, which opens it).
            return session.mode == .loupe && session.anchorID != nil
        case #selector(batchDenoiseAction(_:)):
            // 474/478 — appears only for a multi-selection. Validating either row refreshes **both**
            // titles/counts, so the pair never disagree while the menu is open. The 478 rows also
            // carry their own engine's availability reason (Ansel tool/model vs Nonlocal model).
            let count = session.selection.count
            let selectedIDs = session.selectedAssets.map(\.id)
            for engine in DenoiseEngine.allCases {
                guard let row = batchDenoiseMenuItems[engine] else { continue }
                refreshBatchDenoiseRow(row, engine: engine, count: count,
                                       selectedIDs: selectedIDs)
            }
            let engine = DenoiseMenuBuilder.engine(forTag: item.tag) ?? .ansel
            return refreshBatchDenoiseRow(item, engine: engine, count: count,
                                          selectedIDs: selectedIDs)
        case #selector(applyCropAction(_:)), #selector(cancelCropAction(_:)):
            // 072 §D4 — grey unless the tool is on: with no frame up there is nothing to apply or
            // cancel. (2026-10-27: the two rows moved into the 裁切 card, whose buttons follow the same
            // rule; these two verbs stay on the responder chain for the panel and `--ui-smoke`.)
            return rootView.loupeController.isCropToolActive
        case #selector(redoAction(_:)):
            item.title = session.redoLabel.map { Loc.t("重做 {0}", String(describing: ($0))) } ?? Loc.t("重做")
            return session.canRedo
        case #selector(toggleShowOriginalAction(_:)):
            // Ticked while the canvas is showing the decode; the title says which picture the click
            // would bring back, so an item that is on does not read like a command to turn it on.
            item.state = rootView.loupeController.showOriginal ? .on : .off
            item.title = rootView.loupeController.showOriginal ? Loc.t("显示原图（已开启）") : Loc.t("显示原图")
            // 547 — 变换模式 removes the row: the frame owns the canvas, and `\` is gated by the same
            // condition in `LoupeController.toggleShowOriginal`.
            return session.mode == .loupe && session.anchorID != nil
                && !rootView.loupeController.isTransformModeActive
        case #selector(toggleCompareAction(_:)):
            item.state = rootView.loupeController.compareSplit == nil ? .off : .on
            if let split = rootView.loupeController.compareSplit {
                // The title carries the state the tick cannot: which way the line runs and where it is.
                item.title = Loc.t("前后对比（{0} ", String(describing: (split.axis.displayName)))
                    + "\(Int((split.fraction * 100).rounded())) %）"
            } else {
                item.title = Loc.t("前后对比")
            }
            return session.mode == .loupe && session.anchorID != nil
        case #selector(toggleCompareAxisAction(_:)):
            // Grey until 对比 is on (there is no line to turn), then it names the axis a click would
            // switch *to*, which is what the title promises.
            let axis = rootView.loupeController.compareSplit?.axis ?? .vertical
            item.title = Loc.t("对比方向：") + axis.displayName
            return rootView.loupeController.compareSplit != nil
        case #selector(showGridAction(_:)):
            item.state = session.mode == .grid ? .on : .off
            return true
        case #selector(showLoupeAction(_:)):
            item.state = session.mode == .loupe ? .on : .off
            return session.anchorID != nil
        case #selector(toggleFilmstripAction(_:)):
            // 551 — the pair is a radio group: the current mode is ticked and cannot be chosen again.
            item.state = rootView.browserMode == .filmstrip ? .on : .off
            return rootView.browserMode != .filmstrip
        case #selector(showBrowserListAction(_:)):
            item.state = rootView.browserMode == .list ? .on : .off
            return rootView.browserMode != .list
        case #selector(selectAllAction(_:)):
            return !session.assets.isEmpty
        case #selector(copySettingsAction(_:)), #selector(chooseCopySettingsAction(_:)):
            // Grey while a text field owns the keyboard (⌘C is the text field's) and with no photo.
            guard !isTextEditing, session.canCopySettings else { return false }
            if item.action == #selector(copySettingsAction(_:)) {
                item.title = session.copiedSettings.map { Loc.t("复制设置（{0} 项）", String(describing: ($0.fieldCount))) } ?? Loc.t("复制设置")
            }
            return true
        case #selector(pasteSettingsAction(_:)), #selector(pasteSettingsWithChoicesAction(_:)):
            guard !isTextEditing, session.canPasteSettings else { return false }
            if item.action == #selector(pasteSettingsAction(_:)) {
                // The count is the number of photos the paste will write, not the number selected:
                // a photo that already holds these values still gets a report but no row.
                let count = session.metadataTargetIDs.count
                item.title = count > 1 ? Loc.t("粘贴设置到 {0} 张", String(describing: (count))) : Loc.t("粘贴设置")
            }
            return true
        case #selector(zoomFitAction(_:)):
            // Ticked when the camera shows the whole frame — the state Z returns to.
            item.state = rootView.loupeController.viewState.isActualSize ? .off : .on
            return session.mode == .loupe && session.anchorID != nil
        case #selector(zoomStopAction(_:)):
            // Exactly on this stop, not "at least": 2:1 and 4:1 cannot both be ticked, and `fit`
            // (which is not a rung) ticks none of them.
            let current = rootView.loupeController.currentZoomStop
            // The tag is an **index** into the stop table, so this is the same double the camera was
            // set from — `1/3` compares as `1/3`, not as 0.33 or 0.333.
            let tagZoom = LoupeController.menuZoomStops.indices.contains(item.tag)
                ? LoupeController.menuZoomStops[item.tag] : .nan
            item.state = (current.map { abs($0 - tagZoom) < 1e-9 } ?? false) ? .on : .off
            return session.mode == .loupe && session.anchorID != nil
        case #selector(zoomInAction(_:)):
            return session.mode == .loupe && session.anchorID != nil
        case #selector(zoomOutAction(_:)):
            return session.mode == .loupe && session.anchorID != nil
                && rootView.loupeController.viewState.isActualSize
        case #selector(openLibraryAction(_:)):
            return true
        case #selector(importAction(_:)):
            // Nowhere to write without a library, and a second import while one runs would put two
            // walks on the same root at once. Grey in both cases instead of starting a panel whose
            // OK does nothing. 435: the top-bar button reads the **same** property.
            return rootView.canImport
        case #selector(ratingAction(_:)):
            // Ticked when the whole selection already holds that rating — a menu that shows 3 stars
            // while the selection is mixed would be lying about what the next click does.
            let ratings = Set(session.selectedAssets.map(\.rating))
            item.state = (ratings.count == 1 && ratings.first == item.tag) ? .on : .off
            return !session.metadataTargetIDs.isEmpty
        case #selector(pickAction(_:)), #selector(rejectAction(_:)):
            let want = item.action == #selector(pickAction(_:)) ? "pick" : "reject"
            let flags = Set(session.selectedAssets.map { $0.flag ?? "" })
            item.state = (flags.count == 1 && flags.first == want) ? .on : .off
            return !session.metadataTargetIDs.isEmpty
        case #selector(clearFlagAction(_:)):
            item.state = session.selectedAssets.allSatisfy { $0.flag == nil } ? .on : .off
            return !session.metadataTargetIDs.isEmpty
        case #selector(colorLabelAction(_:)):
            let want = ColorLabel.allCases.indices.contains(item.tag)
                ? ColorLabel.allCases[item.tag].rawValue : ""
            let labels = Set(session.selectedAssets.map { $0.colorLabel ?? "" })
            item.state = (labels.count == 1 && labels.first == want) ? .on : .off
            return !session.metadataTargetIDs.isEmpty
        case #selector(clearColorLabelAction(_:)):
            // Grey when there is nothing to remove — the 清除旗标 rule. No tick: this is a command,
            // and the six label rows already show which colour the selection holds.
            return !session.metadataTargetIDs.isEmpty
                && session.selectedAssets.contains { $0.colorLabel != nil }
        case #selector(stackSelectionAction(_:)):
            // ≥ 2 selected photos: a "stack" of one would hide its own badge rule (the capsule needs
            // two) and is exactly the state the catalog refuses to create.
            item.title = session.metadataTargetIDs.count > 2
                ? Loc.t("堆叠所选 {0} 张", String(describing: (session.metadataTargetIDs.count)))
                : Loc.t("堆叠所选照片")
            return session.metadataTargetIDs.count >= 2
        case #selector(ungroupSelectionAction(_:)):
            // Grey unless the selection (or the anchor) touches a stack — a 取消堆叠 with nothing to
            // ungroup would be a command that visibly does nothing.
            return session.metadataTargetIDs.contains { session.stacksByTopID[$0] != nil
                || (session.stackMembers(ofAssetID: $0)?.count ?? 0) >= 2 }
        case #selector(exportAction(_:)):
            // Nothing selected = nothing to export: grey, not a sheet that says "将导出 0 张".
            item.title = session.selection.count > 1
                ? Loc.t("导出 {0} 张…", String(describing: (session.selection.count)))
                : Loc.t("导出…")
            // 435: the top-bar button reads the same `canExport` (the title stays fixed there).
            return rootView.canExport
        case #selector(applyPresetAction(_:)):
            // Tick the default, so the menu shows which look a new photo would get.
            if let name = item.representedObject as? String {
                item.state = session.defaultPresetName == name ? .on : .off
            }
            return session.anchorID != nil && session.presetRecords.contains {
                $0.name == (item.representedObject as? String)
            }
        case #selector(newPresetFromCurrentAction(_:)):
            return session.anchorID != nil
        case #selector(deletePresetAction(_:)), #selector(setDefaultPresetAction(_:)):
            return session.presetRecords.contains { $0.name == (item.representedObject as? String) }
        case #selector(saveAction(_:)):
            // 477 — 保存 works for every source (DNG tag 700, others a sidecar). Title stays exactly
            // 「保存」 (the user's contract); grey only with nothing selected.
            return !session.dngTargetAssets.isEmpty
        case #selector(updateThumbnailAction(_:)):
            // 477 — only DNG can carry an embedded preview. A JPEG/CR3 original is grey with the
            // reason on the row/tooltip.
            if let reason = session.thumbnailUnavailableReason {
                item.toolTip = reason
                return false
            }
            return true
        case #selector(removeFromLibraryAction(_:)), #selector(removeAndDeleteAction(_:)):
            // 593 — both rows need a library, the same selection rule the verbs use, and the same
            // text-field rule as ⌘C/⌘V: a bare ⌫ while renaming an album or typing a number must not
            // turn into a removal. A sheet already asking a question also blocks a second one.
            guard !isTextEditing, session.isOpen, !session.metadataTargetIDs.isEmpty,
                  window?.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
            return true
        case #selector(undoDNGWriteAction(_:)):
            return session.hasDNGTarget
        case #selector(readEditsFromDNGAction(_:)):
            return session.anchorAsset?.ext.lowercased() == "dng"
        default:
            return true
        }
    }
}
