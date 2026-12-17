import Testing
@testable import NoteSticksCore

@Test func threeHyphensOrMoreAreARule() {
    #expect(Markup.isRule("---"))
    #expect(Markup.isRule("----------"))
    #expect(Markup.isRule("  ---  "))
    #expect(Markup.isRule("---\n"))
}

@Test func anythingElseIsText() {
    #expect(!Markup.isRule("--"))
    #expect(!Markup.isRule(""))
    #expect(!Markup.isRule("--- done"))
    #expect(!Markup.isRule("- - -"))
    #expect(!Markup.isRule("—--"))
    #expect(!Markup.isRule("-- -"))
}
