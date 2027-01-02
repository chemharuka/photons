import AppKit
import PhotonsLocalization
import SwiftUI

/// 820 — 导出面板「命名」行右侧的问号：AppKit 按钮 + AppKit `toolTip`（悬浮）+
/// `NSPopover`（点击）。SwiftUI `.help` 在 sheet 里不设 `NSView.toolTip`，实测悬浮不出提示。
@MainActor
final class ExportNamingHelpButton: NSButton {

    static let text: String = Loc.t("支持的命名占位符：\n{name}：原名\n{date}：拍摄日期（UTC，yyyyMMdd）\n{localdate}：拍摄日期（本地时间，yyyyMMdd）\n{time}：拍摄时间（本地时间，HHmmss）\n{seq}：序号（从 1 起，4 位）\n{rating}：星级（0–5）\n{camera}：相机型号")

    let helpPopover = NSPopover()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        title = ""
        imageScaling = .scaleNone
        contentTintColor = .secondaryLabelColor
        image = NSImage(systemSymbolName: "questionmark.circle", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 12, weight: .regular))
        toolTip = Self.text
        setAccessibilityIdentifier("export.naming.help")
        setAccessibilityLabel(Loc.t("命名占位符说明"))
        helpPopover.behavior = .transient
        helpPopover.animates = false
        helpPopover.contentViewController = ExportNamingHelpContentController(text: Self.text)
        target = self
        action = #selector(toggleHelp(_:))
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)
    }

    required init?(coder: NSCoder) { fatalError("no nibs in this app") }

    override var intrinsicContentSize: NSSize { NSSize(width: 16, height: 16) }

    // NSButton 默认的 alignmentRectInsets 会把 16 pt alignment rect 撑成 21.5 pt frame；归零锁 16×16。
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0) }

    @objc func toggleHelp(_ sender: Any?) {
        if helpPopover.isShown {
            helpPopover.performClose(sender)
        } else {
            helpPopover.show(relativeTo: bounds, of: self, preferredEdge: .minY)
        }
    }
}

final class ExportNamingHelpContentController: NSViewController {

    let text: String

    init(text: String) {
        self.text = text
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("no nibs in this app") }

    override func loadView() {
        let root = NSView()
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 12)
        label.textColor = .labelColor
        label.maximumNumberOfLines = 0
        label.isSelectable = false
        label.preferredMaxLayoutWidth = 300
        label.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            label.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            label.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            label.widthAnchor.constraint(equalToConstant: 300),
        ])
        let fitting = root.fittingSize
        root.frame = NSRect(origin: .zero, size: fitting)
        preferredContentSize = fitting
        self.view = root
    }
}

struct ExportNamingHelp: NSViewRepresentable {

    func makeNSView(context: Context) -> ExportNamingHelpButton {
        ExportNamingHelpButton()
    }

    func updateNSView(_ nsView: ExportNamingHelpButton, context: Context) {
        nsView.toolTip = ExportNamingHelpButton.text
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ExportNamingHelpButton,
                      context: Context) -> CGSize? {
        CGSize(width: 16, height: 16)
    }
}
