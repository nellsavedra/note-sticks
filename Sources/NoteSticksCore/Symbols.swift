import Foundation

/// Symbols written with the keys at hand: `->` becomes `→` as its last
/// character is typed. Unlike a rule, this changes the text of the note.
public enum Symbols {
    /// What is typed and the symbol it becomes.
    public static let table: [(typed: String, symbol: String)] = [
        ("->", "→"), ("<-", "←"), ("<->", "↔"), ("=>", "⇒"), ("<=>", "⇔"),
        ("!=", "≠"), ("<=", "≤"), (">=", "≥"), ("+-", "±"), ("~=", "≈"),
    ]

    /// `<-` and `<=` are symbols by the time the `>` of `<->` and `<=>` arrives.
    private static let grown: [(typed: String, symbol: String)] = [("←>", "↔"), ("≤>", "⇔")]

    /// Longest first: `<->` is not `<` and `->`.
    private static let ordered = (table + grown).sorted { $0.typed.utf16.count > $1.typed.utf16.count }

    /// Whether `text` is, whole, what is typed for one of the symbols.
    public static func isTyped(_ text: String) -> Bool {
        ordered.contains { $0.typed == text }
    }

    /// The symbol that the character just typed completed, and the text it replaces.
    ///
    /// - Parameters:
    ///   - typed: what the key press put in.
    ///   - cursor: where the cursor is now, right after it, in UTF-16 units.
    /// - Returns: nil when the text before the cursor spells no symbol, and
    ///   when it only looks like one: `-->` and `>>=` mean something else, so
    ///   a run of the same character in front is left as typed.
    public static func completed(by typed: String, in text: String, at cursor: Int) -> (range: NSRange, symbol: String)? {
        let text = text as NSString
        guard typed.utf16.count == 1, cursor >= 1, cursor <= text.length,
              text.substring(with: NSRange(location: cursor - 1, length: 1)) == typed else { return nil }
        for entry in ordered {
            let length = entry.typed.utf16.count
            guard cursor >= length else { continue }
            let range = NSRange(location: cursor - length, length: length)
            guard text.substring(with: range) == entry.typed else { continue }
            if range.location > 0, text.character(at: range.location - 1) == text.character(at: range.location) { return nil }
            return (range, entry.symbol)
        }
        return nil
    }
}
