import AppKit

/// Find and replace inside the note on screen. Opens under the strip with
/// ⇧⌘F, as two rows: what to find, and what to put in its place.
///
/// In the find field, Return goes to the next match and ⇧Return to the previous
/// one. Tab goes to the replace field, where Return replaces the current match
/// and ⇧Return replaces all of them. Esc closes.
final class FindBar: NSView, NSTextFieldDelegate {
    weak var textView: NSTextView?
    /// Called after the bar closes, with the match it was on.
    var onClose: ((NSRange?) -> Void)?

    private let findField = NSTextField()
    private let replaceField = NSTextField()
    private let count = NSTextField(labelWithString: "")
    private let caseButton = NSButton(title: "Aa", target: nil, action: nil)
    private var previousButton: HoverButton!
    private var nextButton: HoverButton!
    private var replaceButton: HoverButton!
    private var replaceAllButton: HoverButton!
    private let replaceRow = NSStackView()
    private var height: NSLayoutConstraint!

    private var matches: [NSRange] = []
    private var current = 0
    private var caseSensitive = false
    /// Where the current match should be looked for once the text has changed.
    private var anchor: Int?

    /// As tall as the field of the list of notes.
    private static let rowHeight: CGFloat = 41

    var isOpen: Bool { !isHidden }

    /// Whether typing goes to one of the bar's fields.
    var hasKeyboard: Bool {
        guard let field = (window?.firstResponder as? NSTextView)?.delegate as? NSTextField else { return false }
        return field === findField || field === replaceField
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    private func build() {
        isHidden = true
        configure(findField, placeholder: "Find in this note…", label: "Find")
        configure(replaceField, placeholder: "Replace with…", label: "Replace with")

        // Like the dates in the list of notes.
        count.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        count.textColor = Theme.ink(0.45)
        count.setContentHuggingPriority(.required, for: .horizontal)
        count.setContentCompressionResistancePriority(.required, for: .horizontal)

        caseButton.target = self
        caseButton.action = #selector(toggleCase)
        caseButton.isBordered = false
        caseButton.wantsLayer = true
        caseButton.layer?.cornerRadius = 6
        caseButton.refusesFirstResponder = true
        caseButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            caseButton.widthAnchor.constraint(equalToConstant: 26),
            caseButton.heightAnchor.constraint(equalToConstant: 24),
        ])
        refreshCaseButton()

        previousButton = HoverButton(symbol: "chevron.up", tip: "Previous match (⇧↩)", target: self, action: #selector(previousAction))
        nextButton = HoverButton(symbol: "chevron.down", tip: "Next match (↩)", target: self, action: #selector(nextAction))
        let closeButton = HoverButton(symbol: "xmark", tip: "Close (Esc)", target: self, action: #selector(closeAction))
        replaceButton = HoverButton(title: "Replace", tip: "Replace this match (↩)", target: self, action: #selector(replaceAction))
        replaceAllButton = HoverButton(title: "All", tip: "Replace every match (⇧↩)", target: self, action: #selector(replaceAllAction))
        replaceAllButton.setAccessibilityLabel("Replace all")

        let findRow = NSStackView(views: [Self.icon("magnifyingglass"), findField, count, caseButton, previousButton, nextButton, closeButton])
        findRow.setCustomSpacing(8, after: findField)
        findRow.setCustomSpacing(6, after: count)

        replaceRow.setViews([Self.icon("arrow.turn.down.right"), replaceField, replaceButton, replaceAllButton], in: .leading)
        replaceRow.setCustomSpacing(8, after: replaceField)

        for row in [findRow, replaceRow] {
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 1
            if let icon = row.views.first { row.setCustomSpacing(7, after: icon) }
            row.translatesAutoresizingMaskIntoConstraints = false
            addSubview(row)
            NSLayoutConstraint.activate([
                // The same margins as the field of the list of notes.
                row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
                row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
                row.heightAnchor.constraint(equalToConstant: Self.rowHeight),
            ])
        }
        height = heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            height,
            findRow.topAnchor.constraint(equalTo: topAnchor),
            replaceRow.topAnchor.constraint(equalTo: findRow.bottomAnchor),
        ])
    }

    private static func icon(_ symbol: String) -> NSImageView {
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        icon.contentTintColor = Theme.ink(0.45)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        return icon
    }

    /// Fields like the one that searches all notes: no box, the note's own type.
    private func configure(_ field: NSTextField, placeholder: String, label: String) {
        field.delegate = self
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = Theme.textFont
        field.textColor = Theme.ink
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [.font: Theme.textFont, .foregroundColor: Theme.ink(0.38)]
        )
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.setAccessibilityLabel(label)
        // The field gives way first when the note is narrow.
        field.setContentHuggingPriority(.init(1), for: .horizontal)
        field.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        field.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
    }

    /// The note's paper, with a hairline under each row.
    override func draw(_ dirtyRect: NSRect) {
        Theme.paper.setFill()
        bounds.fill()
        Theme.ink(0.08).setFill()
        var y: CGFloat = 0
        while y < bounds.height {
            NSRect(x: 0, y: y, width: bounds.width, height: 1).fill()
            y += Self.rowHeight
        }
    }

    // MARK: - Opening and closing

    /// - Parameter prefill: text to search for straight away, such as the selection.
    func open(prefill: String?) {
        if let prefill, !prefill.isEmpty, !prefill.contains(where: \.isNewline) {
            findField.stringValue = prefill
        }
        isHidden = false
        layoutHeight()
        focus(findField)
        search(near: textView?.selectedRange().location)
    }

    func close() {
        guard isOpen else { return }
        let landing = matches.indices.contains(current) ? matches[current] : nil
        matches = []
        paint()
        isHidden = true
        layoutHeight()
        onClose?(landing)
    }

    private func focus(_ field: NSTextField) {
        window?.makeFirstResponder(field)
        (field.currentEditor() as? NSTextView)?.insertionPointColor = Theme.ink
    }

    private func layoutHeight() {
        height.constant = isHidden ? 0 : 2 * Self.rowHeight
        needsDisplay = true
    }

    // MARK: - Searching

    /// The note's text changed under the bar: typing, a replacement, another note.
    func noteTextChanged() {
        guard isOpen else { return }
        let near = anchor ?? (matches.indices.contains(current) ? matches[current].location : nil)
        anchor = nil
        search(near: near)
    }

    /// Finds every match and stands on the first one at or after `near`.
    private func search(near: Int?) {
        matches = []
        current = 0
        let needle = findField.stringValue
        if let text = textView?.string as NSString?, !needle.isEmpty {
            // "Aa" off: capitals and accents are ignored, so "avion" finds "Avión".
            let options: NSString.CompareOptions = caseSensitive ? [] : [.caseInsensitive, .diacriticInsensitive]
            var rest = NSRange(location: 0, length: text.length)
            while rest.length > 0 {
                let found = text.range(of: needle, options: options, range: rest)
                guard found.location != NSNotFound, found.length > 0 else { break }
                matches.append(found)
                rest = NSRange(location: NSMaxRange(found), length: text.length - NSMaxRange(found))
            }
            current = matches.firstIndex { $0.location >= (near ?? 0) } ?? 0
        }
        paint()
    }

    /// Moves to the next (1) or previous (-1) match, going round at the ends.
    func step(_ direction: Int) {
        guard !matches.isEmpty else {
            NSSound.beep()
            return
        }
        current = (current + direction + matches.count) % matches.count
        paint()
    }

    /// Marks the matches in the note and updates the bar. The marks are drawn
    /// over the text, not stored in it: nothing here changes the note.
    private func paint() {
        if let textView {
            var marks: [(NSRange, NSColor)] = []
            for (position, range) in matches.enumerated() {
                marks.append((range, position == current ? Theme.currentMatch : Theme.match))
            }
            Self.mark(marks, in: textView)
            if matches.indices.contains(current) { textView.scrollRangeToVisible(matches[current]) }
        }
        let searching = !findField.stringValue.isEmpty
        count.stringValue = !searching ? "" : matches.isEmpty ? "No matches" : "\(current + 1) of \(matches.count)"
        count.textColor = searching && matches.isEmpty ? Theme.warning : Theme.ink(0.45)
        for control in [previousButton!, nextButton!, replaceButton!, replaceAllButton!] as [NSControl] {
            control.isEnabled = !matches.isEmpty
        }
    }

    private static func mark(_ marks: [(NSRange, NSColor)], in textView: NSTextView) {
        if let layout = textView.textLayoutManager, let content = layout.textContentManager {
            layout.removeRenderingAttribute(.backgroundColor, for: layout.documentRange)
            for (range, color) in marks {
                guard let start = content.location(content.documentRange.location, offsetBy: range.location),
                      let end = content.location(start, offsetBy: range.length),
                      let textRange = NSTextRange(location: start, end: end) else { continue }
                layout.addRenderingAttribute(.backgroundColor, value: color, for: textRange)
            }
        } else if let layout = textView.layoutManager {
            let all = NSRange(location: 0, length: (textView.string as NSString).length)
            layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: all)
            for (range, color) in marks {
                layout.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: range)
            }
        }
        textView.needsDisplay = true
    }

    // MARK: - Replacing

    /// Replacements go through the text view, so they can be undone and are
    /// saved like anything typed.
    private func replaceCurrent() {
        guard let textView, matches.indices.contains(current) else {
            NSSound.beep()
            return
        }
        let range = matches[current]
        let replacement = replaceField.stringValue
        textView.breakUndoCoalescing()  // one undo step per replacement
        guard textView.shouldChangeText(in: range, replacementString: replacement) else { return }
        anchor = range.location + (replacement as NSString).length
        textView.textStorage?.replaceCharacters(in: range, with: replacement)
        textView.didChangeText()
        textView.breakUndoCoalescing()
    }

    private func replaceAll() {
        guard let textView, let storage = textView.textStorage, !matches.isEmpty else {
            NSSound.beep()
            return
        }
        let replacement = replaceField.stringValue
        let ranges = matches.map { NSValue(range: $0) }
        let replacements = Array(repeating: replacement, count: ranges.count)
        textView.breakUndoCoalescing()
        guard textView.shouldChangeText(inRanges: ranges, replacementStrings: replacements) else { return }
        storage.beginEditing()
        // Last first, so the earlier ranges still point at the right text.
        for range in matches.reversed() {
            storage.replaceCharacters(in: range, with: replacement)
        }
        storage.endEditing()
        textView.didChangeText()
        textView.breakUndoCoalescing()
    }

    // MARK: - Fields and buttons

    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSTextField === findField else { return }
        let here = matches.indices.contains(current) ? matches[current].location : textView?.selectedRange().location
        search(near: here)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        let shift = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
        let inFind = control === findField
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if inFind {
                step(shift ? -1 : 1)
            } else if shift {
                replaceAll()
            } else {
                replaceCurrent()
            }
        case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
            focus(inFind ? replaceField : findField)
        case #selector(NSResponder.cancelOperation(_:)):
            close()
        default:
            return false
        }
        return true
    }

    private func refreshCaseButton() {
        caseButton.attributedTitle = NSAttributedString(string: "Aa", attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: Theme.ink(caseSensitive ? 0.9 : 0.62),
        ])
        // On: the fill of the selected row in the list of notes.
        caseButton.layer?.backgroundColor = caseSensitive ? Theme.ink(0.1).cgColor : NSColor.clear.cgColor
        let tip = (caseSensitive ? "Matching capitals and accents exactly" : "Ignoring capitals and accents") + " (⌥⌘C)"
        caseButton.toolTip = tip
        caseButton.setAccessibilityLabel(tip)
    }

    @objc func toggleCase() {
        caseSensitive.toggle()
        refreshCaseButton()
        search(near: matches.indices.contains(current) ? matches[current].location : nil)
    }

    @objc private func previousAction() { step(-1) }
    @objc private func nextAction() { step(1) }
    @objc private func closeAction() { close() }
    @objc private func replaceAction() { replaceCurrent() }
    @objc private func replaceAllAction() { replaceAll() }

    // MARK: - Test hooks

    func debugState() -> [String: Any] {
        let focus = (window?.firstResponder as? NSTextView)?.delegate as? NSTextField
        return [
            "open": isOpen,
            "replaceOpen": isOpen,
            "find": findField.stringValue,
            "replace": replaceField.stringValue,
            "count": count.stringValue,
            "focus": focus === findField ? "find" : focus === replaceField ? "replace" : "",
            "caseSensitive": caseSensitive,
            "height": height.constant,
        ]
    }

    func debugToggleCase() { toggleCase() }
}
