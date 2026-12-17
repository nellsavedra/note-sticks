import AppKit

/// The sound coming in from the microphone, drawn as bars that travel to the
/// left: the newest on the right. Tall bars while someone speaks, a row of
/// dots in silence, so it shows at a glance that the recording hears you.
final class LevelMeter: NSView {
    /// Newest last, each from 0 to 1.
    private var levels: [CGFloat] = []

    private static let barWidth: CGFloat = 2
    private static let pitch: CGFloat = 3
    /// More than the widest note can show.
    private static let kept = 1200

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(false)  // the band's text already says "Recording"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func add(_ level: Double) {
        levels.append(CGFloat(min(max(level, 0), 1)))
        if levels.count > Self.kept { levels.removeFirst(levels.count - Self.kept) }
        needsDisplay = true
    }

    func clear() {
        guard !levels.isEmpty else { return }
        levels.removeAll()
        needsDisplay = true
    }

    var debugBars: Int { levels.count }

    override func draw(_ dirtyRect: NSRect) {
        Theme.recordingMark.setFill()
        let tallest = max(bounds.height - 8, Self.barWidth)
        var x = bounds.maxX - Self.barWidth
        for level in levels.reversed() {
            guard x >= bounds.minX else { break }
            let height = max(Self.barWidth, (level * tallest).rounded())
            let bar = NSRect(x: x, y: bounds.midY - height / 2, width: Self.barWidth, height: height)
            NSBezierPath(roundedRect: bar, xRadius: Self.barWidth / 2, yRadius: Self.barWidth / 2).fill()
            x -= Self.pitch
        }
    }
}
