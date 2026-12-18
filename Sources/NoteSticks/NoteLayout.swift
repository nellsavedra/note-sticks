import AppKit
import NoteSticksCore

/// Draws the small formats of a note. A line of three or more hyphens is drawn
/// as a rule across the note.
///
/// Only what is drawn changes: the note keeps its hyphens, and they are what is
/// saved, searched and copied. They are drawn as typed while they are being
/// typed, which is the only way the cursor gets on their line, and whenever
/// `showsMarks` is on.
/// To the cursor a rule is one thing: the keys and a click pass over it, a
/// selection inside it takes it whole, and ⌫ from the line under it deletes it
/// (see `PanelController`). At the first or the last line of a note the cursor
/// can still stop in it, to have somewhere to write from.
final class NoteLayoutManager: NSLayoutManager {
    /// Draw every line as typed.
    var showsMarks = false {
        didSet {
            if oldValue != showsMarks { invalidateDisplay(forCharacterRange: NSRange(location: 0, length: text.length)) }
        }
    }

    /// The line the cursor is on is drawn as typed.
    private var selection = NSRange(location: 0, length: 0)

    /// The characters that have just changed, until the cursor has settled after
    /// them: typing may leave it in a line of hyphens, getting there may not.
    private(set) var edited: NSRange?

    private var text: NSString { (textStorage?.string ?? "") as NSString }

    override func processEditing(
        for textStorage: NSTextStorage, edited editMask: NSTextStorageEditActions, range newCharRange: NSRange,
        changeInLength delta: Int, invalidatedRange invalidatedCharRange: NSRange
    ) {
        // Before the text view hears of it: it moves the cursor from in there.
        if editMask.contains(.editedCharacters) {
            edited = newCharRange
            // An edit that leaves the cursor where it was: what moves it later is not this edit.
            DispatchQueue.main.async { [weak self] in self?.edited = nil }
        }
        super.processEditing(
            for: textStorage, edited: editMask, range: newCharRange, changeInLength: delta, invalidatedRange: invalidatedCharRange
        )
    }

    func selectionChanged(to range: NSRange) {
        edited = nil
        let before = selection
        selection = range
        let text = text
        for touched in [before, range] where NSMaxRange(touched) <= text.length {
            invalidateDisplay(forCharacterRange: text.paragraphRange(for: touched))
        }
    }

    /// The line of hyphens that holds this place in the text, when it is one that
    /// is drawn as a rule while the cursor is elsewhere.
    /// - Returns: the whole line, and where its hyphens end (before the line break).
    func rule(at location: Int) -> (line: NSRange, contentsEnd: Int)? {
        let text = text
        guard !showsMarks, location <= text.length else { return nil }
        let line = text.paragraphRange(for: NSRange(location: location, length: 0))
        guard Markup.isRule(text.substring(with: line)) else { return nil }
        var end = 0
        text.getParagraphStart(nil, end: nil, contentsEnd: &end, for: line)
        return (line, end)
    }

    /// Where the cursor goes instead of into a rule: the end of the nearest line
    /// above it that is text.
    /// - Returns: nil when there are only rules up to the start of the note.
    func textEnd(above rule: NSRange) -> Int? {
        let text = text
        var start = rule.location
        while start > 0 {
            let line = text.paragraphRange(for: NSRange(location: start - 1, length: 0))
            guard Markup.isRule(text.substring(with: line)) else {
                var end = 0
                text.getParagraphStart(nil, end: nil, contentsEnd: &end, for: line)
                return end
            }
            start = line.location
        }
        return nil
    }

    /// The start of the nearest line under a rule that is text.
    /// - Returns: nil when there are only rules down to the end of the note.
    func textStart(below rule: NSRange) -> Int? {
        let text = text
        var line = rule
        while true {
            var contentsEnd = 0
            text.getParagraphStart(nil, end: nil, contentsEnd: &contentsEnd, for: line)
            // No line break: the last line of the note.
            let next = NSMaxRange(line)
            guard next > contentsEnd else { return nil }
            line = text.paragraphRange(for: NSRange(location: next, length: 0))
            if !Markup.isRule(text.substring(with: line)) { return next }
        }
    }

    /// - Parameter paragraph: a whole line of the text, with the line break that ends it.
    private func drawsRule(_ paragraph: NSRange, in text: NSString) -> Bool {
        guard !showsMarks, Markup.isRule(text.substring(with: paragraph)) else { return false }
        var end = 0
        text.getParagraphStart(nil, end: nil, contentsEnd: &end, for: paragraph)
        // As typed only with the cursor in the line (right after the hyphens
        // counts, the start of the next line does not). Selected, it stays a rule.
        let inside = selection.length == 0 && selection.location >= paragraph.location && selection.location <= end
        return !inside
    }

    override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        let text = text
        let characters = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        guard text.range(of: "---", options: [], range: characters).location != NSNotFound else {
            super.drawGlyphs(forGlyphRange: glyphsToShow, at: origin)
            return
        }
        // The lines drawn as rules, and where each rule goes. Hyphens that wrap
        // have their rule on the first line only.
        var rules: [(glyphs: NSRange, rule: NSRect?)] = []
        enumerateLineFragments(forGlyphRange: glyphsToShow) { rect, _, container, glyphs, _ in
            let line = self.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            let paragraph = text.paragraphRange(for: NSRange(location: line.location, length: 0))
            guard self.drawsRule(paragraph, in: text) else { return }
            let inset = container.lineFragmentPadding
            let rule = NSRect(
                x: origin.x + rect.minX + inset, y: (origin.y + rect.midY).rounded(.down),
                width: rect.width - 2 * inset, height: 1
            )
            rules.append((NSIntersectionRange(glyphs, glyphsToShow), line.location == paragraph.location ? rule : nil))
        }
        var next = glyphsToShow.location
        for (glyphs, rule) in rules {
            if glyphs.location > next {
                super.drawGlyphs(forGlyphRange: NSRange(location: next, length: glyphs.location - next), at: origin)
            }
            next = NSMaxRange(glyphs)
            if let rule {
                Theme.rule.setFill()
                rule.fill()
            }
        }
        if NSMaxRange(glyphsToShow) > next {
            super.drawGlyphs(forGlyphRange: NSRange(location: next, length: NSMaxRange(glyphsToShow) - next), at: origin)
        }
    }

    /// The lines drawn as rules right now, counted from 1.
    func debugRules() -> [Int] {
        let text = text
        var found: [Int] = []
        var number = 0
        var location = 0
        while location < text.length {
            number += 1
            let paragraph = text.paragraphRange(for: NSRange(location: location, length: 0))
            if drawsRule(paragraph, in: text) { found.append(number) }
            location = NSMaxRange(paragraph)
        }
        return found
    }
}
