import AppKit

/// The note window. A non-activating panel: it takes the keyboard without
/// taking the front app's place, so hiding it hands focus straight back to
/// whatever you were doing. It floats over every app, on every Space, including
/// full-screen ones.
final class StickyPanel: NSPanel {
    /// Gets every key press first. Return true to consume it.
    var keyHandler: ((NSEvent) -> Bool)?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .utilityWindow
        appearance = NSAppearance(named: .aqua)
        minSize = NSSize(width: 280, height: 170)
    }

    /// A test run that must leave the keyboard alone: a click on the note
    /// would otherwise take it, even with the note unseen.
    var debugRefusesKey = false

    // A borderless window refuses the keyboard unless told otherwise.
    override var canBecomeKey: Bool { !debugRefusesKey }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, keyHandler?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    /// Gets every scroll first, wherever on the note the pointer is. Return true to consume it.
    var scrollHandler: ((NSEvent) -> Bool)?
    /// The scroll `scrollHandler` saw last, so that none is counted twice.
    private var handledScroll: NSEvent?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .scrollWheel {
            handledScroll = event
            if scrollHandler?(event) == true { return }
        }
        super.sendEvent(event)
    }

    // The text cannot scroll sideways, and it keeps a sideways gesture to itself
    // unless something above it asks for one. Asking is what lets a swipe through:
    // the text then hands the gesture on, to `scrollWheel` below.
    override func wantsScrollEventsForSwipeTracking(on axis: NSEvent.GestureAxis) -> Bool {
        axis == .horizontal
    }

    override func wantsForwardedScrollEvents(for axis: NSEvent.GestureAxis) -> Bool {
        axis == .horizontal
    }

    /// What the views of the note did not use. `sendEvent` has normally seen it already.
    override func scrollWheel(with event: NSEvent) {
        if event !== handledScroll { _ = scrollHandler?(event) }
    }
}

/// Turns a two-finger sideways swipe on the trackpad into one step between notes.
final class SwipeTracker {
    /// -1: the note before this one. 1: the one after it.
    var onSwipe: ((Int) -> Void)?

    private enum Axis { case undecided, sideways, vertical }
    private var axis = Axis.undecided
    private var moved = CGSize.zero
    private var fired = false
    private var last: TimeInterval = 0

    /// Movement before the direction of the gesture is read, and before it counts as a swipe.
    private static let decideAfter: CGFloat = 6
    // Measured on a real trackpad: a swipe travels 75 to 190 in a tenth of a
    // second. It is past 24 some 30 ms after the fingers touch; 45 took up to 100.
    private static let swipeAfter: CGFloat = 24
    /// Fingers that stop for this long start a new gesture.
    private static let pause: TimeInterval = 0.2

    /// - Returns: true when the event is part of a sideways swipe and must not scroll the text.
    func handle(_ event: NSEvent) -> Bool {
        // A mouse wheel has no phases: it only scrolls.
        if event.phase.isEmpty && event.momentumPhase.isEmpty { return false }
        // What keeps arriving after the fingers lift belongs to the same gesture.
        if !event.momentumPhase.isEmpty { return axis == .sideways }
        // A gesture says when it begins, but the text does not hand that event on:
        // a pause tells as well.
        let begins = event.phase.contains(.began) || event.phase.contains(.mayBegin)
        if begins || event.timestamp - last > Self.pause {
            axis = .undecided
            moved = .zero
            fired = false
        }
        last = event.timestamp
        // The notes lie side by side, and a swipe scrolls along them the way this
        // Mac scrolls: without "natural scrolling", fingers to the left go to the
        // note on the left; with it, they pull the next one in from the right.
        moved.width += event.scrollingDeltaX
        moved.height += event.scrollingDeltaY
        if axis == .undecided, abs(moved.width) + abs(moved.height) >= Self.decideAfter {
            axis = abs(moved.width) > abs(moved.height) * 1.5 ? .sideways : .vertical
        }
        guard axis == .sideways else { return false }
        if !fired, abs(moved.width) >= Self.swipeAfter {
            fired = true
            onSwipe?(moved.width > 0 ? -1 : 1)
        }
        // The text saw this gesture begin, so it must see it end as well.
        return !(event.phase.contains(.ended) || event.phase.contains(.cancelled))
    }
}

/// The band at the top of the note. Dragging it moves the note.
final class StripView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        Theme.strip.setFill()
        bounds.fill()
        Theme.ink(0.08).setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }
}

/// An icon button that darkens under the pointer.
final class HoverButton: NSButton {
    private var hovering = false {
        didSet { needsDisplay = true }
    }

    convenience init(symbol: String, tip: String, target: AnyObject, action: Selector) {
        self.init(frame: .zero)
        let configuration = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?.withSymbolConfiguration(configuration)
        self.target = target
        self.action = action
        toolTip = tip
        setAccessibilityLabel(tip)
        isBordered = false
        imagePosition = .imageOnly
        contentTintColor = Theme.ink(0.62)
        refusesFirstResponder = true
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 26),
            heightAnchor.constraint(equalToConstant: 24),
        ])
    }

    /// The same quiet button, with a word on it.
    convenience init(title: String, tip: String, target: AnyObject, action: Selector) {
        self.init(frame: .zero)
        let text = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: Theme.ink(0.62),
        ])
        attributedTitle = text
        self.target = target
        self.action = action
        toolTip = tip
        isBordered = false
        refusesFirstResponder = true
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: ceil(text.size().width) + 16),
            heightAnchor.constraint(equalToConstant: 24),
        ])
    }

    override var isEnabled: Bool {
        didSet { alphaValue = isEnabled ? 1 : 0.35 }
    }

    func setSymbol(_ symbol: String, tip: String) {
        let configuration = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?.withSymbolConfiguration(configuration)
        toolTip = tip
        setAccessibilityLabel(tip)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        // .activeAlways: the note is used while another app is the active one.
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        if hovering && isEnabled {
            Theme.ink(0.1).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        super.draw(dirtyRect)
    }
}

final class NoteTextView: NSTextView {
    var onCancel: (() -> Void)?
    /// What a key press has just put in the note. Not what is pasted, or
    /// brought back by undo.
    var onTyped: ((String) -> Void)?

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        onTyped?((string as? String) ?? (string as? NSAttributedString)?.string ?? "")
    }

    /// Esc would otherwise open the word-completion list.
    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}
