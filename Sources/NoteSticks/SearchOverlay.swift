import AppKit
import NoteSticksCore

/// The list of every note, laid over the note itself. Type to filter,
/// ↑ ↓ to move, ↩ to open.
final class SearchOverlay: NSView, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    var onOpen: ((String) -> Void)?
    var onClose: (() -> Void)?

    private let field = NSTextField()
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let emptyLabel = NSTextField(labelWithString: "No note contains that")
    private var all: [Note] = []
    private var shown: [Note] = []
    private var query = ""

    private static let matching: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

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
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        icon.contentTintColor = Theme.ink(0.45)

        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = Theme.textFont
        field.textColor = Theme.ink
        field.placeholderAttributedString = NSAttributedString(
            string: "Search notes…",
            attributes: [.font: Theme.textFont, .foregroundColor: Theme.ink(0.38)]
        )
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = self
        field.setAccessibilityLabel("Search notes")

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("note"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.headerView = nil
        table.backgroundColor = .clear
        table.rowHeight = 46
        table.intercellSpacing = .zero
        table.style = .plain
        table.selectionHighlightStyle = .regular
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = false
        table.refusesFirstResponder = true  // typing stays in the field
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(rowClicked)

        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder

        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.textColor = Theme.ink(0.45)
        emptyLabel.isHidden = true

        for view in [icon, field, scroll, emptyLabel] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            icon.centerYAnchor.constraint(equalTo: field.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),

            field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            field.topAnchor.constraint(equalTo: topAnchor, constant: 10),

            scroll.topAnchor.constraint(equalTo: topAnchor, constant: 45),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),

            emptyLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyLabel.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 28),
        ])
    }

    /// Shows every note, most recently edited first, with the open one selected.
    func present(notes: [Note], currentID: String?) {
        all = notes.sorted { $0.updatedAt > $1.updatedAt }
        field.stringValue = ""
        query = ""
        refilter(selecting: currentID)
        window?.makeFirstResponder(field)
        (field.currentEditor() as? NSTextView)?.insertionPointColor = Theme.ink
    }

    private func refilter(selecting id: String? = nil) {
        shown = query.isEmpty ? all : all.filter { $0.content.range(of: query, options: Self.matching) != nil }
        table.reloadData()
        emptyLabel.isHidden = !shown.isEmpty
        guard !shown.isEmpty else { return }
        let row = shown.firstIndex { $0.id == id } ?? 0
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    private func move(_ delta: Int) {
        guard !shown.isEmpty else { return }
        let current = table.selectedRow < 0 ? -delta.signum() : table.selectedRow
        let row = max(0, min(shown.count - 1, current + delta))
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    private func openSelected() {
        guard shown.indices.contains(table.selectedRow) else { return }
        onOpen?(shown[table.selectedRow].id)
    }

    @objc private func rowClicked() {
        guard shown.indices.contains(table.clickedRow) else { return }
        onOpen?(shown[table.clickedRow].id)
    }

    /// The line to show under the title: the one that matches the search, or
    /// else the next lines of the note.
    private func detail(of note: Note) -> String {
        let lines = note.content
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let rest = lines.dropFirst()
        if !query.isEmpty,
           lines.first?.range(of: query, options: Self.matching) == nil,
           let hit = rest.first(where: { $0.range(of: query, options: Self.matching) != nil }) {
            return hit
        }
        return rest.prefix(3).joined(separator: " · ")
    }

    // MARK: Field

    func controlTextDidChange(_ notification: Notification) {
        query = field.stringValue.trimmingCharacters(in: .whitespaces)
        refilter()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)):
            move(1)
        case #selector(NSResponder.moveUp(_:)):
            move(-1)
        case #selector(NSResponder.insertNewline(_:)):
            openSelected()
        case #selector(NSResponder.cancelOperation(_:)):
            onClose?()
        default:
            return false
        }
        return true
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int {
        shown.count
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        NoteRowView()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("cell")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? NoteCellView ?? NoteCellView()
        cell.identifier = identifier
        let note = shown[row]
        cell.title.stringValue = note.isBlank ? "Empty note" : note.title
        cell.title.textColor = note.isBlank ? Theme.ink(0.45) : Theme.ink
        cell.detail.stringValue = detail(of: note)
        cell.date.stringValue = Format.day(note.updatedAt)
        return cell
    }
}

private final class NoteRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        Theme.ink(0.1).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 8, dy: 1), xRadius: 7, yRadius: 7).fill()
    }

    // Keep the row looking selected while the keyboard is in the search field.
    override var isEmphasized: Bool {
        get { false }
        set {}
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

private final class NoteCellView: NSTableCellView {
    let title = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")
    let date = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = Theme.ink(0.55)
        date.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        date.textColor = Theme.ink(0.45)
        for label in [title, detail, date] {
            label.lineBreakMode = .byTruncatingTail
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
        }
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        date.setContentCompressionResistancePriority(.required, for: .horizontal)
        date.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            date.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 8),
            date.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            date.firstBaselineAnchor.constraint(equalTo: title.firstBaselineAnchor),
            detail.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            detail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            detail.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 2),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }
}
