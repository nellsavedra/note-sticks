import Testing

@testable import NoteSticksCore

@Test func loudnessGoesFromSilenceToLoud() {
    #expect(Loudness.fraction(decibels: -50) == 0)
    #expect(Loudness.fraction(decibels: -30) == 0.5)
    #expect(Loudness.fraction(decibels: -10) == 1)
}

@Test func loudnessStaysInRangeWhateverTheMicrophoneReports() {
    #expect(Loudness.fraction(decibels: -.infinity) == 0)
    #expect(Loudness.fraction(decibels: -120) == 0)
    #expect(Loudness.fraction(decibels: 6) == 1)
    #expect(Loudness.fraction(decibels: .infinity) == 1)
    #expect(Loudness.fraction(decibels: .nan) == 0)
}
