import AppKit

/// Shows web addresses in the note as links: coloured, clickable and, when
/// long, shortened on screen to "site.com/…the-ending".
///
/// Only what is drawn changes. The note's text always holds the whole address,
/// and that is what gets saved, searched and copied.
///
/// A link is drawn in full while the cursor is in it, while it is being typed
/// or has just been pasted, after a ⇧⌘-click on it, and whenever
/// `showsFullLinks` is on.
final class LinkStyler: NSObject, NSTextStorageDelegate, NSLayoutManagerDelegate {
    struct Link {
        let range: NSRange
        let url: URL
        /// The address as written in the note.
        let text: String
        /// Length of the leading "https://www.", left out when shortened.
        let prefix: Int
        /// The stretch drawn as "…" when shortened. Nil: short enough to show whole.
        let middle: NSRange?
    }

    private weak var textView: NSTextView?
    /// What opening a link does.
    var open: (URL) -> Void = { NSWorkspace.shared.open($0) }

    /// Draw every link in full.
    var showsFullLinks = false {
        didSet {
            if oldValue != showsFullLinks { redraw(links.map(\.range)) }
        }
    }

    private var cached: [Link]?
    /// Addresses kept in full by ⇧⌘-click.
    private var keptFull: Set<String> = []
    /// Where the last edit ended. A link ending right there is still being written.
    private var fresh: Int?
    /// An edit has happened and the cursor has not caught up with it yet.
    private var awaitingCursor = false
    /// The link that held the cursor the last time it was looked at.
    private var holder: NSRange?

    /// Addresses longer than this are shortened, keeping this much of their ending.
    private static let shortenAbove = 40
    private static let ending = 14
    private static let pattern = try! NSRegularExpression(pattern: #"\b(?:https?://|www\.)[^\s<>"]+"#, options: [.caseInsensitive])

    func attach(to textView: NSTextView) {
        self.textView = textView
        textView.textStorage?.delegate = self
        textView.layoutManager?.delegate = self
        textView.linkTextAttributes = [
            .foregroundColor: Theme.link,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .underlineColor: Theme.link.withAlphaComponent(0.4),
            .cursor: NSCursor.pointingHand,
        ]
    }

    // MARK: - Finding the links

    func textStorage(
        _ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange, changeInLength delta: Int
    ) {
        guard editedMask.contains(.editedCharacters) else { return }
        fresh = NSMaxRange(editedRange)
        awaitingCursor = true
        // An address never spans lines, so the edited paragraphs are all that can have changed.
        mark(textStorage, in: (textStorage.string as NSString).paragraphRange(for: editedRange))
    }

    /// Marks the links again in all the text, after its attributes were reset.
    func markAll() {
        guard let storage = textView?.textStorage else { return }
        storage.beginEditing()
        mark(storage, in: NSRange(location: 0, length: storage.length))
        storage.endEditing()
    }

    private func mark(_ storage: NSTextStorage, in range: NSRange) {
        cached = nil
        storage.removeAttribute(.link, range: range)
        storage.removeAttribute(.toolTip, range: range)
        let text = storage.string as NSString
        for match in Self.pattern.matches(in: storage.string, range: range) {
            let found = Self.withoutTrailingPunctuation(match.range, in: text)
            let written = text.substring(with: found)
            guard let url = Self.url(from: written) else { continue }
            storage.addAttributes([.link: url, .toolTip: written], range: found)
        }
    }

    /// "See https://site.com/page." ends the address before the full stop.
    private static func withoutTrailingPunctuation(_ range: NSRange, in text: NSString) -> NSRange {
        var range = range
        while range.length > 1 {
            let last = text.substring(with: NSRange(location: NSMaxRange(range) - 1, length: 1))
            guard ".,;:!?)]}'\"»".contains(last) else { break }
            if last == ")" {
                // Keep a bracket that closes one opened inside the address.
                let written = text.substring(with: range)
                if written.filter({ $0 == "(" }).count >= written.filter({ $0 == ")" }).count { break }
            }
            range.length -= 1
        }
        return range
    }

    private static func url(from written: String) -> URL? {
        let address = written.lowercased().hasPrefix("www.") ? "https://" + written : written
        if let url = URL(string: address) { return url }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.insert(charactersIn: "#%")
        return address.addingPercentEncoding(withAllowedCharacters: allowed).flatMap(URL.init(string:))
    }

    private var links: [Link] {
        if let cached { return cached }
        var found: [Link] = []
        if let storage = textView?.textStorage {
            let text = storage.string as NSString
            storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                guard let url = value as? URL else { return }
                found.append(Self.link(to: url, at: range, in: text))
            }
        }
        cached = found
        return found
    }

    private static func link(to url: URL, at range: NSRange, in text: NSString) -> Link {
        let written = text.substring(with: range) as NSString
        var prefix = 0
        let scheme = written.range(of: "://")
        if scheme.location != NSNotFound { prefix = NSMaxRange(scheme) }
        if written.length >= prefix + 4, written.substring(with: NSRange(location: prefix, length: 4)).lowercased() == "www." {
            prefix += 4
        }
        var middle: NSRange?
        if written.length > shortenAbove {
            // Keep the site and the first slash, then the ending.
            let slash = written.range(of: "/", range: NSRange(location: prefix, length: written.length - prefix))
            if slash.location != NSNotFound {
                let start = slash.location + 1
                let end = endingStart(in: written)
                if end - start >= 4 { middle = NSRange(location: range.location + start, length: end - start) }
            }
        }
        return Link(range: range, url: url, text: written as String, prefix: middle == nil ? 0 : prefix, middle: middle)
    }

    /// Where the ending that stays visible begins: about `ending` characters
    /// from the end, moved to the start of a word of the address when one is near.
    private static func endingStart(in written: NSString) -> Int {
        let ideal = written.length - ending
        var best = ideal
        var distance = Int.max
        for position in max(0, ideal - 6)..<min(written.length, ideal + 6) {
            guard "/&=?-_.#+".contains(written.substring(with: NSRange(location: position, length: 1))) else { continue }
            if abs(position + 1 - ideal) < distance {
                distance = abs(position + 1 - ideal)
                best = position + 1
            }
        }
        return best
    }

    // MARK: - Which links are drawn short

    private var cursor: NSRange {
        if awaitingCursor, let fresh { return NSRange(location: fresh, length: 0) }
        return textView?.selectedRange() ?? NSRange(location: NSNotFound, length: 0)
    }

    private func holdsCursor(_ link: Link, _ cursor: NSRange) -> Bool {
        guard cursor.location != NSNotFound else { return false }
        let start = link.range.location, end = NSMaxRange(link.range)
        if cursor.length > 0 { return cursor.location >= start && NSMaxRange(cursor) <= end }
        if cursor.location > start && cursor.location < end { return true }
        // At its end only while it is being written: a note opened with the
        // cursor after a link shows that link short like the others.
        return cursor.location == end && fresh == end
    }

    private func isShortened(_ link: Link, cursor: NSRange) -> Bool {
        link.middle != nil && !showsFullLinks && !keptFull.contains(link.text) && !holdsCursor(link, cursor)
    }

    /// The cursor moved: the link it left shortens, the one it entered opens up.
    func cursorMoved() {
        awaitingCursor = false
        let cursor = self.cursor
        if cursor.length > 0 || cursor.location != fresh { fresh = nil }
        let now = links.first { holdsCursor($0, cursor) }?.range
        guard now != holder else { return }
        redraw([holder, now].compactMap { $0 })
        holder = now
    }

    /// Nothing is "being written" any more: a note was put on screen, or text
    /// arrived by itself. Every link not holding the cursor shortens.
    func settle() {
        fresh = nil
        awaitingCursor = false
        holder = nil
        redraw(links.map(\.range))
    }

    /// Has the layout drawn those stretches of text again.
    private func redraw(_ ranges: [NSRange]) {
        guard let textView, let layout = textView.layoutManager, let storage = textView.textStorage else { return }
        let text = storage.string as NSString
        for range in ranges where NSMaxRange(range) <= storage.length {
            let paragraph = text.paragraphRange(for: range)
            layout.invalidateGlyphs(forCharacterRange: paragraph, changeInLength: 0, actualCharacterRange: nil)
            layout.invalidateLayout(forCharacterRange: paragraph, actualCharacterRange: nil)
        }
        textView.needsDisplay = true
    }

    func layoutManager(
        _ layoutManager: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
        properties: UnsafePointer<NSLayoutManager.GlyphProperty>, characterIndexes: UnsafePointer<Int>,
        font: NSFont, forGlyphRange glyphRange: NSRange
    ) -> Int {
        let count = glyphRange.length
        guard count > 0 else { return 0 }
        let first = characterIndexes[0], last = characterIndexes[count - 1]
        let cursor = self.cursor
        let short = links.filter { $0.range.location <= last && NSMaxRange($0.range) > first && isShortened($0, cursor: cursor) }
        guard !short.isEmpty else { return 0 }  // 0: nothing to change here

        var drawn = Array(UnsafeBufferPointer(start: glyphs, count: count))
        var kinds = Array(UnsafeBufferPointer(start: properties, count: count))
        for position in 0..<count {
            let character = characterIndexes[position]
            guard let link = short.first(where: { NSLocationInRange(character, $0.range) }), let middle = link.middle else { continue }
            if character < link.range.location + link.prefix {
                kinds[position] = .null  // not laid out, not drawn
            } else if character == middle.location, let dots = Self.ellipsis(in: font) {
                drawn[position] = dots
            } else if NSLocationInRange(character, middle) {
                kinds[position] = .null
            }
        }
        layoutManager.setGlyphs(drawn, properties: kinds, characterIndexes: characterIndexes, font: font, forGlyphRange: glyphRange)
        return count
    }

    private static func ellipsis(in font: NSFont) -> CGGlyph? {
        var character: [UniChar] = [0x2026]
        var glyph: [CGGlyph] = [0]
        return CTFontGetGlyphsForCharacters(font as CTFont, &character, &glyph, 1) ? glyph[0] : nil
    }

    // MARK: - Using a link

    /// - Parameter expanding: ⇧⌘-click: show this link in full, or short again.
    func clicked(_ link: Any, at index: Int, expanding: Bool) {
        guard let found = links.first(where: { NSLocationInRange(index, $0.range) }) else {
            if let url = link as? URL { open(url) }
            return
        }
        guard expanding else {
            open(found.url)
            return
        }
        if keptFull.remove(found.text) == nil { keptFull.insert(found.text) }
        redraw([found.range])
    }

    /// The link the cursor is in or next to, for ⌘↩.
    func linkAtCursor() -> URL? {
        guard let selection = textView?.selectedRange() else { return nil }
        return links.first {
            selection.location >= $0.range.location && NSMaxRange(selection) <= NSMaxRange($0.range)
        }?.url
    }

    // MARK: - Test hooks

    /// Each link as written, as drawn, and where it is.
    func debugState() -> [[String: Any]] {
        let cursor = self.cursor
        return links.map { link in
            var shown = link.text
            if isShortened(link, cursor: cursor), let middle = link.middle {
                let written = link.text as NSString
                let start = middle.location - link.range.location
                shown = written.substring(with: NSRange(location: link.prefix, length: start - link.prefix))
                    + "…" + written.substring(from: start + middle.length)
            }
            return ["text": link.text, "shown": shown, "at": link.range.location, "url": link.url.absoluteString]
        }
    }
}
