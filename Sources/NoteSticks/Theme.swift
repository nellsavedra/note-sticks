import AppKit
import NoteSticksCore

/// The yellow of a paper sticky note. Fixed on purpose: it does not follow
/// dark mode, because a sticky note is yellow at night too.
enum Theme {
    static let paper = NSColor(srgbRed: 0.996, green: 0.953, blue: 0.612, alpha: 1)
    /// The darker band at the top, where a paper note has its glue.
    static let strip = NSColor(srgbRed: 0.984, green: 0.910, blue: 0.467, alpha: 1)
    static let ink = NSColor(srgbRed: 0.173, green: 0.153, blue: 0.071, alpha: 1)
    static let selection = NSColor(srgbRed: 0.937, green: 0.780, blue: 0.243, alpha: 0.6)
    static let warning = NSColor(srgbRed: 0.722, green: 0.153, blue: 0.086, alpha: 1)

    static func ink(_ alpha: CGFloat) -> NSColor { ink.withAlphaComponent(alpha) }

    /// Every match of a search inside the note, and the one the search is on.
    static let match = NSColor(srgbRed: 1.0, green: 0.62, blue: 0.20, alpha: 0.45)
    static let currentMatch = NSColor(srgbRed: 0.98, green: 0.42, blue: 0.12, alpha: 0.85)

    static let link = NSColor(srgbRed: 0.04, green: 0.32, blue: 0.72, alpha: 1)
    /// A line drawn across the note where the text has "---".
    static let rule = ink.withAlphaComponent(0.28)
    /// The band that says AutoPaste is on.
    static let autoPaste = NSColor(srgbRed: 1.0, green: 0.62, blue: 0.20, alpha: 0.38)

    /// The band shown while the microphone is recording.
    static let recording = NSColor(srgbRed: 0.93, green: 0.30, blue: 0.22, alpha: 0.30)
    static let recordingMark = NSColor(srgbRed: 0.78, green: 0.14, blue: 0.10, alpha: 1)

    static let textFont = NSFont.systemFont(ofSize: 15)
    static let cornerRadius: CGFloat = 10
    static let stripHeight: CGFloat = 34
    static let textInset = NSSize(width: 13, height: 12)

    static var paragraph: NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        return style
    }

    static var textAttributes: [NSAttributedString.Key: Any] {
        [.font: textFont, .foregroundColor: ink, .paragraphStyle: paragraph]
    }
}

enum Format {
    private static let english = Locale(identifier: "en_GB")

    private static func string(_ date: Date, _ format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = english
        formatter.dateFormat = format
        return formatter.string(from: date)
    }

    /// Short form for lists: "13:42", "yesterday", "12 Dec", "12 Dec 2025".
    static func day(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) { return string(date, "HH:mm") }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "yesterday"
        }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        return string(date, sameYear ? "d MMM" : "d MMM yyyy")
    }

    /// Form with the time always present: "today 13:42", "yesterday 09:10", "12 Dec 18:00".
    static func moment(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        let time = string(date, "HH:mm")
        if calendar.isDate(date, inSameDayAs: now) { return "today \(time)" }
        return "\(day(date, now: now)) \(time)"
    }

    /// Date and time in full: "17 Dec 2026 16:42".
    static func stamp(_ date: Date) -> String {
        string(date, "d MMM yyyy HH:mm")
    }

    /// A length of time: "0:42", "3:12", "1:02:07".
    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        let (hours, minutes, rest) = (total / 3600, total / 60 % 60, total % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }

    /// A note's first line, shortened to fit a menu.
    static func title(_ note: Note, limit: Int = 38) -> String {
        title(of: note.content, limit: limit)
    }

    static func title(of content: String, limit: Int = 38) -> String {
        for line in content.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            return trimmed.count > limit ? trimmed.prefix(limit) + "…" : trimmed
        }
        return "Empty note"
    }
}
