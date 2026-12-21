import Foundation
import Testing
@testable import NoteSticksCore

/// Types `text` one character at a time, as a keyboard does.
private func typing(_ text: String, after start: String = "") -> String {
    var note = start
    for character in text {
        note.append(character)
        if let found = Symbols.completed(by: String(character), in: note, at: (note as NSString).length) {
            note = (note as NSString).replacingCharacters(in: found.range, with: found.symbol)
        }
    }
    return note
}

@Test func everySymbolInTheTableIsReachedByTypingIt() {
    for entry in Symbols.table {
        #expect(typing(entry.typed) == entry.symbol, "\(entry.typed)")
        #expect(typing("a \(entry.typed) b") == "a \(entry.symbol) b", "\(entry.typed)")
    }
}

@Test func arrowsWithTwoHeadsGrowFromTheOneAlreadyThere() {
    #expect(typing("<->") == "↔")
    #expect(typing("<=>") == "⇔")
    // The first two characters were brought back with undo before the third.
    #expect(typing(">", after: "<-") == "↔")
    #expect(typing(">", after: "<=") == "⇔")
}

@Test func aRunOfTheSameCharacterIsLeftAsTyped() {
    #expect(typing("-->") == "-->")
    #expect(typing("--->") == "--->")
    #expect(typing("<!-- note -->") == "<!-- note -->")
    #expect(typing("==>") == "==>")
    #expect(typing("a >>= 1") == "a >>= 1")
    #expect(typing("a <<= 1") == "a <<= 1")
    #expect(typing("cat <<-EOF") == "cat <<-EOF")
}

@Test func textThatSpellsNoSymbolIsLeftAlone() {
    #expect(typing("a - > b") == "a - > b")
    #expect(typing("x = 1") == "x = 1")
    #expect(typing("---") == "---")
    #expect(typing("a > b") == "a > b")
    #expect(typing("") == "")
}

@Test func onlyTheCharacterJustTypedCompletesASymbol() {
    // The cursor sits after a `->` that was there already, and a space is typed.
    #expect(Symbols.completed(by: " ", in: "-> ", at: 3) == nil)
    // Something longer than one character went in at once: pasted, not typed.
    #expect(Symbols.completed(by: "->", in: "->", at: 2) == nil)
    // What was typed is not what is before the cursor.
    #expect(Symbols.completed(by: ">", in: "->x", at: 3) == nil)
    #expect(Symbols.completed(by: ">", in: "->", at: 0) == nil)
    #expect(Symbols.completed(by: ">", in: "->", at: 9) == nil)
}

@Test func theRangeCountsWhatTheTextViewCounts() {
    // An emoji is two UTF-16 units: the range has to be in those.
    let note = "😀 ->"
    let found = Symbols.completed(by: ">", in: note, at: (note as NSString).length)
    #expect(found?.range == NSRange(location: 3, length: 2))
    #expect(found?.symbol == "→")
}

@Test func knowsWhatIsTypedForASymbol() {
    for entry in Symbols.table { #expect(Symbols.isTyped(entry.typed)) }
    #expect(Symbols.isTyped("←>"))
    #expect(!Symbols.isTyped("→"))
    #expect(!Symbols.isTyped("a->"))
    #expect(!Symbols.isTyped(""))
}
