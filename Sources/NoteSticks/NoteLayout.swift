import AppKit
import NoteSticksCore

/// Draws the small formats of a note. A line of three or more hyphens is drawn
/// as a rule across the note.
///
/// Only what is drawn changes: the note keeps its hyphens, and they are what is
/// saved, searched and copied. They are drawn as typed while the cursor is on
/// their line, so that they can be edited, and whenever `showsMarks` is on.
/// The arrow keys pass over a rule and ⌫ from the line under it deletes it whole
/// (see `PanelController`); a click on it puts the cursor in its hyphens.
final class NoteLayoutManager: NSLayoutManager {
    /// Draw every line as typed.
    var showsMarks = false {
        didSet {
            if oldValue != showsMarks { invalidateDisplay(forCharacterRange: NSRange(location: 0, length: text.length)) }
        }
    }

    /// The line the cursor is on is drawn as typed.
    private var selection = NSRange(location: 0, length: 0)

    private var text: NSString { (textStorage?.string ?? "") as NSString }

    func selectionChanged(to range: NSRange) {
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

    /// - Parameter paragraph: a whole line of the text, with the line break that ends it.
    private func drawsRule(_ paragraph: NSRange, in text: NSString) -> Bool {
        guard !showsMarks, Markup.isRule(text.substring(with: paragraph)) else { return false }
        var end = 0
        text.getParagraphStart(nil, end: nil, contentsEnd: &end, for: paragraph)
        // As typed only while the line is worked on: the cursor in it (right after
        // the hyphens counts, the start of the next line does not), or a selection
        // that stays inside it. Selecting across it, or everything, leaves the rule.
        let inside = selection.location >= paragraph.location && NSMaxRange(selection) <= end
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
