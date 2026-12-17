/// How loud a sound is, as something to draw.
public enum Loudness {
    /// A quiet room is around here, in decibels below the loudest a microphone can report.
    public static let silence: Float = -50
    /// Someone speaking close to the microphone.
    public static let loud: Float = -10

    /// From 0 (silence or quieter) to 1 (loud or louder), even in decibels:
    /// that is how loudness is heard.
    public static func fraction(decibels: Float) -> Double {
        // A microphone that hears nothing at all reports minus infinity.
        guard !decibels.isNaN else { return 0 }
        return Double(min(max((decibels - silence) / (loud - silence), 0), 1))
    }
}
