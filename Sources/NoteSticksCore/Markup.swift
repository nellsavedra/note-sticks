import Foundation

/// The small formats of a note: plain text that is drawn as something else.
/// The text itself never changes.
public enum Markup {
    /// A line of three or more hyphens and nothing else: a rule across the note.
    public static func isRule(_ line: String) -> Bool {
        let marks = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return marks.count >= 3 && marks.allSatisfy { $0 == "-" }
    }
}
