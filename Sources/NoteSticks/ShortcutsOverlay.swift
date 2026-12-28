import AppKit
import Carbon.HIToolbox

/// The list of shortcuts, laid over the note. ↑ ↓ scroll it; Esc, or any
/// shortcut on it, puts it away.
final class ShortcutsOverlay: NSView {
    var onClose: (() -> Void)?

    private let scroll = NSScrollView()
    private let list = NSStackView()

    private static let margin: CGFloat = 18

    /// What to press, or to type on a line of its own, and what it does.
    private static func sections() -> [(title: String, rows: [(what: String, keys: String)])] {
        [
            ("Notes", [
                ("Show or hide the note", Prefs.hotKey(.toggle)?.displayString ?? "set it in Settings"),
                ("Hide", "Esc  ⌘W"),
                ("New note", "⌘N"),
                ("Previous, next note", "⌘←  ⌘→"),
                ("Search notes", "⌘F"),
                ("Move to trash", "⌘D"),
                ("Record a voice note, stop", "⌘R"),
                ("The same, from any app", Prefs.hotKey(.record)?.displayString ?? "set it in Settings"),
            ]),
            ("In the note", [
                ("Find and replace", "⇧⌘F"),
                ("Open the link at the cursor", "⌘↩"),
                ("Long links in full", "⇧⌘L"),
                ("Stay on top, or not", "⌘P"),
            ]),
            ("Typed on a line", [
                ("A line across the note", "---  ↩"),
                ("AutoPaste what you copy", "paste  ↩"),
            ]),
            ("More", [
                ("Menu of the note", "⌘M"),
                ("Settings", "⌘,"),
            ]),
        ]
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// Opaque, so clicks and scrolls do not reach the note underneath.
    override func draw(_ dirtyRect: NSRect) {
        Theme.paper.setFill()
        bounds.fill()
        Theme.ink(0.08).setFill()
        NSRect(x: 0, y: bounds.height - 41, width: bounds.width, height: 1).fill()
    }

    override func mouseDown(with event: NSEvent) {}

    private func build() {
        let title = NSTextField(labelWithString: "Shortcuts")
        title.font = Theme.textFont
        title.textColor = Theme.ink
        let close = HoverButton(symbol: "xmark", tip: "Close (Esc)", target: self, action: #selector(closeAction))

        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 7
        list.edgeInsets = NSEdgeInsets(top: 12, left: Self.margin, bottom: 14, right: Self.margin)

        // Upside down: the list starts at its top.
        let page = FlippedView()
        scroll.documentView = page
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder

        for view in [title, close, scroll] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        page.translatesAutoresizingMaskIntoConstraints = false
        list.translatesAutoresizingMaskIntoConstraints = false
        page.addSubview(list)
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.margin),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            close.centerYAnchor.constraint(equalTo: title.centerYAnchor),

            scroll.topAnchor.constraint(equalTo: topAnchor, constant: 41),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),

            page.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            page.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            page.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            list.topAnchor.constraint(equalTo: page.topAnchor),
            list.leadingAnchor.constraint(equalTo: page.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: page.trailingAnchor),
            list.bottomAnchor.constraint(equalTo: page.bottomAnchor),
        ])
    }

    /// Shows the list from its top, with the global shortcuts that are set now.
    func present() {
        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for section in Self.sections() {
            if let last = list.arrangedSubviews.last { list.setCustomSpacing(16, after: last) }
            let heading = NSTextField(labelWithString: section.title)
            heading.font = .systemFont(ofSize: 11, weight: .semibold)
            heading.textColor = Theme.ink(0.5)
            list.addArrangedSubview(heading)
            for entry in section.rows {
                let row = Self.row(entry.what, entry.keys)
                list.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: list.widthAnchor, constant: -2 * Self.margin).isActive = true
            }
        }
        isHidden = false
        layoutSubtreeIfNeeded()
        scrollTo(0)
        window?.makeFirstResponder(self)
    }

    private static func row(_ what: String, _ keys: String) -> NSView {
        let name = NSTextField(labelWithString: what)
        name.font = .systemFont(ofSize: 13)
        name.textColor = Theme.ink
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let shortcut = NSTextField(labelWithString: keys)
        shortcut.font = .systemFont(ofSize: 13, weight: .medium)
        // Solid, not see-through: macOS draws a line with ↩ in it without the transparency.
        shortcut.textColor = Theme.paper.blended(withFraction: 0.65, of: Theme.ink) ?? Theme.ink
        shortcut.setContentHuggingPriority(.required, for: .horizontal)
        let row = NSStackView(views: [name, NSView(), shortcut])
        row.alignment = .firstBaseline
        row.spacing = 8
        // One thing to VoiceOver, not two.
        row.setAccessibilityElement(true)
        row.setAccessibilityRole(.staticText)
        row.setAccessibilityLabel("\(what): \(keys)")
        return row
    }

    @objc private func closeAction() { onClose?() }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        let page = scroll.contentView.bounds.height - 30
        switch Int(event.keyCode) {
        case kVK_DownArrow: scrollTo(offset + 40)
        case kVK_UpArrow: scrollTo(offset - 40)
        case kVK_PageDown, kVK_Space: scrollTo(offset + page)
        case kVK_PageUp: scrollTo(offset - page)
        default: super.keyDown(with: event)
        }
    }

    private var offset: CGFloat { scroll.contentView.bounds.minY }

    private func scrollTo(_ y: CGFloat) {
        let longest = max(0, (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: min(max(0, y), longest)))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    // MARK: Test hooks

    func debugState() -> [String: Any] {
        [
            "open": !isHidden,
            "offset": offset,
            "listHeight": scroll.documentView?.frame.height ?? 0,
            "room": scroll.contentView.bounds.height,
            "focused": window?.firstResponder === self,
            // Names that did not fit and end in "…".
            "cut": list.arrangedSubviews.compactMap { ($0 as? NSStackView)?.arrangedSubviews.first as? NSTextField }
                .filter { $0.frame.width + 0.5 < $0.intrinsicContentSize.width }.map(\.stringValue),
        ]
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
