import AppKit
import Carbon.HIToolbox
import NoteSticksCore

/// Runs the note window: which note is on screen, moving between notes, and
/// getting every keystroke to disk.
final class PanelController: NSObject, NSTextViewDelegate, NSWindowDelegate {
    enum Slide {
        case none, forward, backward, fade
    }

    let panel: StickyPanel
    /// - Parameter: the section to open on; nil for the one last looked at.
    var onOpenSettings: ((SettingsWindowController.Section?) -> Void)?
    var makeMenu: (() -> NSMenu)?

    private let store: NoteStore
    private let root = NSView()
    private let strip = StripView()
    private let scrollView = NSScrollView()
    /// TextKit 1 on purpose: its layout manager can leave characters undrawn,
    /// which is how a long link is shortened on screen while the text keeps it whole.
    private let textView: NoteTextView = {
        let view = NoteTextView(usingTextLayoutManager: false)
        view.frame = NSRect(x: 0, y: 0, width: 340, height: 300)
        // The same text and the same layout, with a layout manager that also draws the small formats.
        if let usual = view.layoutManager {
            let manager = NoteLayoutManager()
            manager.allowsNonContiguousLayout = usual.allowsNonContiguousLayout
            manager.backgroundLayoutEnabled = usual.backgroundLayoutEnabled
            manager.usesFontLeading = usual.usesFontLeading
            manager.typesetterBehavior = usual.typesetterBehavior
            view.textContainer?.replaceLayoutManager(manager)
        }
        return view
    }()
    private var layout: NoteLayoutManager? { textView.layoutManager as? NoteLayoutManager }
    private let placeholder = NSTextField(labelWithString: "Write something…")
    private let counter = NSTextField(labelWithString: "")
    private let unsavedBadge = NSTextField(labelWithString: "Not saved")
    private let search = SearchOverlay()
    private let shortcuts = ShortcutsOverlay()
    private let findBar = FindBar()
    private let swipe = SwipeTracker()
    private let links = LinkStyler()
    private let banner = NoteBand(symbol: "doc.on.clipboard.fill", tint: Theme.autoPaste)
    private let levelMeter = LevelMeter()
    private lazy var recordingBand = NoteBand(symbol: "mic.fill", tint: Theme.recording, middle: levelMeter)
    private let voice: VoiceNotes
    private var recordButton: HoverButton!
    private var recordingClock: Timer?
    private var levelClock: Timer?
    /// The text each note had when it was last read from or written to disk.
    private var stored: [String: String] = [:]
    /// Test runs read problems from the state instead of getting an alert.
    private var debugCapturing = false
    private var debugProblems: [String] = []
    private let clipboard: ClipboardWatcher
    /// The note AutoPaste is adding to, what goes between two pieces, and how many so far.
    private var autoPaste: (noteID: String, separator: String, added: Int)?
    /// AutoPaste or a recording started or stopped: the menu bar icon shows it.
    var onActivityChange: (() -> Void)?
    var isAutoPasting: Bool { autoPaste != nil }
    var isRecording: Bool { voice.isRecording }
    private var menuButton: HoverButton!
    private var pinButton: HoverButton!
    /// Where the microphone goes: after the pin, or in its place while there is none.
    private var recordAfterPin: NSLayoutConstraint!
    private var recordAfterMenu: NSLayoutConstraint!
    /// Nil until the note is built.
    private var pinShown: Bool?
    private var previousButton: HoverButton!
    private var nextButton: HoverButton!

    private(set) var notes: [Note] = []
    private(set) var index = 0
    /// Notes whose text on screen is newer than what is on disk.
    private var unsaved: Set<String> = []
    private var saveTimer: Timer?
    private var loading = false
    /// The arrow keys are moving the cursor over a rule, one step at a time.
    private var stepping = false
    private var failureReported = false

    private static let frameName = "NoteSticksPanel"
    private static let defaultSize = NSSize(width: 340, height: 380)
    /// Longest a keystroke waits in memory before it is written.
    private static let saveDelay: TimeInterval = 0.4

    var currentID: String? {
        notes.indices.contains(index) ? notes[index].id : nil
    }

    var isSearching: Bool { !search.isHidden }

    init(store: NoteStore, pasteboard: NSPasteboard = .general) {
        self.store = store
        clipboard = ClipboardWatcher(pasteboard: pasteboard)
        voice = VoiceNotes(store: store)
        panel = StickyPanel(contentRect: NSRect(origin: .zero, size: Self.defaultSize))
        super.init()
        buildViews()
        refreshLinkMode()
        clipboard.onText = { [weak self] text in self?.autoPasteReceived(text) }
        // What is copied inside the note itself is not pasted back into it.
        clipboard.shouldRead = { [weak self] in self?.panel.isKeyWindow == false }
        voice.onChange = { [weak self] in self?.refreshRecording() }
        voice.onStart = { [weak self] in self?.recordingStarted() }
        voice.onNote = { [weak self] note in self?.voiceNoteArrived(note) }
        voice.onProblem = { [weak self] title, detail in self?.explain(title, detail) }
        voice.onMicrophoneAnswer = { [weak self] in self?.microphoneAnswered() }
        voice.onMissingKey = { [weak self] in
            self?.explain("Voice notes need an AssemblyAI API key", "Add it in Settings, under Voice Notes.")
            self?.onOpenSettings?(.voice)
        }
        panel.delegate = self
        panel.keyHandler = { [weak self] event in self?.handleKey(event) ?? false }
        panel.scrollHandler = { [weak self] event in self?.handleScroll(event) ?? false }
        swipe.onSwipe = { [weak self] step in self?.swiped(step) }
        NotificationCenter.default.addObserver(self, selector: #selector(refreshPin), name: .focusOptionChanged, object: nil)
        if !panel.setFrameUsingName(Self.frameName) { placeAtDefault() }
        panel.setFrameAutosaveName(Self.frameName)
    }

    // MARK: - Views

    private func buildViews() {
        root.wantsLayer = true
        root.layer?.backgroundColor = Theme.paper.cgColor
        root.layer?.cornerRadius = Theme.cornerRadius
        root.layer?.masksToBounds = true
        root.layer?.borderWidth = 0.5
        root.layer?.borderColor = Theme.ink(0.22).cgColor
        panel.contentView = root

        menuButton = HoverButton(symbol: "ellipsis", tip: "Menu (⌘M)", target: self, action: #selector(showMenu))
        pinButton = HoverButton(
            symbol: "pin.fill", tip: "Stays on top. Click to hide it when it loses focus (⌘P)",
            target: self, action: #selector(pinAction)
        )
        recordButton = HoverButton(symbol: "mic", tip: "", target: self, action: #selector(recordAction))
        recordingBand.onAction = { [weak self] in self?.recordingBandAction() }
        refreshRecording()
        let searchButton = HoverButton(symbol: "magnifyingglass", tip: "Search notes (⌘F)", target: self, action: #selector(toggleSearchAction))
        previousButton = HoverButton(symbol: "chevron.left", tip: "Previous note (⌘←)", target: self, action: #selector(previousAction))
        nextButton = HoverButton(symbol: "chevron.right", tip: "Next note (⌘→)", target: self, action: #selector(nextAction))
        let newButton = HoverButton(symbol: "plus", tip: "New note (⌘N)", target: self, action: #selector(newAction))

        counter.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        counter.textColor = Theme.ink(0.6)
        counter.alignment = .center
        counter.widthAnchor.constraint(greaterThanOrEqualToConstant: 36).isActive = true

        unsavedBadge.font = .systemFont(ofSize: 11, weight: .semibold)
        unsavedBadge.textColor = Theme.warning
        unsavedBadge.isHidden = true

        let controls = NSStackView(views: [unsavedBadge, searchButton, previousButton, counter, nextButton, newButton])
        controls.orientation = .horizontal
        controls.spacing = 1
        controls.setCustomSpacing(8, after: unsavedBadge)
        controls.setCustomSpacing(6, after: searchButton)
        controls.setCustomSpacing(4, after: nextButton)

        placeholder.font = Theme.textFont
        placeholder.textColor = Theme.ink(0.35)

        configureTextView()
        scrollView.documentView = textView
        scrollView.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(fitTextToNote),
            name: NSView.frameDidChangeNotification, object: scrollView.contentView
        )
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.wantsLayer = true

        search.isHidden = true
        search.onOpen = { [weak self] id in
            self?.closeSearch()
            self?.open(noteID: id)
        }
        search.onClose = { [weak self] in self?.closeSearch() }
        shortcuts.isHidden = true
        shortcuts.onClose = { [weak self] in self?.closeShortcuts() }

        findBar.textView = textView
        findBar.onClose = { [weak self] match in
            guard let self else { return }
            self.refreshLinkMode()
            // Leave the cursor on what was found.
            if let match { self.textView.setSelectedRange(match) }
            self.focusEditor()
        }
        banner.onAction = { [weak self] in self?.stopAutoPaste() }

        // The placeholder sits under the (transparent) editor so it never
        // takes a click meant for the text.
        for view in [strip, recordingBand, banner, findBar, placeholder, scrollView, search, shortcuts] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        recordAfterPin = recordButton.leadingAnchor.constraint(equalTo: pinButton.trailingAnchor, constant: 1)
        recordAfterMenu = recordButton.leadingAnchor.constraint(equalTo: menuButton.trailingAnchor, constant: 1)
        for view in [menuButton!, pinButton!, recordButton!, controls] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            strip.addSubview(view)
        }
        NSLayoutConstraint.activate([
            strip.topAnchor.constraint(equalTo: root.topAnchor),
            strip.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            strip.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            strip.heightAnchor.constraint(equalToConstant: Theme.stripHeight),

            menuButton.leadingAnchor.constraint(equalTo: strip.leadingAnchor, constant: 7),
            menuButton.centerYAnchor.constraint(equalTo: strip.centerYAnchor),
            pinButton.leadingAnchor.constraint(equalTo: menuButton.trailingAnchor, constant: 1),
            pinButton.centerYAnchor.constraint(equalTo: strip.centerYAnchor),
            recordButton.centerYAnchor.constraint(equalTo: strip.centerYAnchor),
            controls.trailingAnchor.constraint(equalTo: strip.trailingAnchor, constant: -7),
            controls.centerYAnchor.constraint(equalTo: strip.centerYAnchor),

            recordingBand.topAnchor.constraint(equalTo: strip.bottomAnchor),
            recordingBand.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            recordingBand.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            banner.topAnchor.constraint(equalTo: recordingBand.bottomAnchor),
            banner.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            banner.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            findBar.topAnchor.constraint(equalTo: banner.bottomAnchor),
            findBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            findBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            scrollView.topAnchor.constraint(equalTo: findBar.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            placeholder.topAnchor.constraint(equalTo: findBar.bottomAnchor, constant: Theme.textInset.height),
            placeholder.leadingAnchor.constraint(
                equalTo: root.leadingAnchor,
                constant: Theme.textInset.width + (textView.textContainer?.lineFragmentPadding ?? 5)
            ),

            search.topAnchor.constraint(equalTo: banner.bottomAnchor),
            search.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            search.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            search.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            shortcuts.topAnchor.constraint(equalTo: banner.bottomAnchor),
            shortcuts.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            shortcuts.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            shortcuts.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        refreshPin()
    }

    private func configureTextView() {
        textView.delegate = self
        textView.onCancel = { [weak self] in self?.hide() }
        textView.onTyped = { [weak self] typed in self?.convertSymbol(completedBy: typed) }
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.font = Theme.textFont
        textView.textColor = Theme.ink
        textView.insertionPointColor = Theme.ink
        textView.selectedTextAttributes = [.backgroundColor: Theme.selection]
        textView.defaultParagraphStyle = Theme.paragraph
        textView.typingAttributes = Theme.textAttributes
        textView.textContainerInset = Theme.textInset
        // A note holds commands, prices and file names: leave what was typed alone.
        // The one exception is ours and can be switched off: `convertSymbol`.
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        // No autoresizing mask: `fitTextToNote` sets the width. Autoresizing
        // adds the note's growth to the text's own width, and the note grows
        // from zero when it is first laid out, so the text ended up twice as
        // wide as the note and long lines ran out of sight.
        textView.autoresizingMask = []
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.heightTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: 340, height: CGFloat.greatestFiniteMagnitude)
        links.attach(to: textView)
        textView.setAccessibilityLabel("Note")
    }

    /// Keeps the text exactly as wide as the note, so lines wrap at its edge.
    @objc private func fitTextToNote() {
        let width = scrollView.contentSize.width
        guard width > 0, abs(textView.frame.width - width) > 0.5 else { return }
        textView.setFrameSize(NSSize(width: width, height: textView.frame.height))
    }

    private func placeAtDefault() {
        guard let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame else { return }
        let size = Self.defaultSize
        let origin = NSPoint(x: visible.maxX - size.width - 28, y: visible.maxY - size.height - 28)
        panel.setFrame(NSRect(origin: origin, size: size), display: false)
    }

    // MARK: - Showing and hiding

    func start() {
        load(preferring: try? store.meta("current_note"))
        display(.none)
    }

    /// Someone asks for the note: the shortcut, the menu bar icon, opening the
    /// app or `show`. With the option on it comes up empty, unless it was on
    /// screen already. What needs a certain note on screen calls `show`.
    func callUp() {
        // Leaving its note would end AutoPaste, which collects while the note is hidden.
        if Prefs.opensOnEmptyNote, !panel.isVisible, !isAutoPasting {
            findBar.close()
            newNote()
        }
        show()
    }

    /// Shows the note it was hidden with.
    func show() {
        // The screen it was last on may be gone.
        if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(panel.frame) }) {
            placeAtDefault()
        }
        panel.orderFrontRegardless()
        panel.makeKey()
        closeShortcuts()
        if isSearching { closeSearch() } else { focusEditor() }
        noteSeen()
    }

    func hide() {
        closeShortcuts()
        // It was said on screen: it is not said again.
        if saysVoiceNotesReady {
            unseen.removeAll()
            refreshRecording()
        }
        if isSearching { search.isHidden = true }
        flush()
        panel.orderOut(nil)
    }

    /// Visible and holding the keyboard: hide. Otherwise: bring it to the keyboard.
    func toggle() {
        if panel.isVisible && panel.isKeyWindow { hide() } else { callUp() }
    }

    private func focusEditor() {
        panel.makeFirstResponder(textView)
    }

    // MARK: - Moving between notes

    func goPrevious() { go(to: index - 1) }
    /// Past the last note there is a new one.
    func goNext() {
        if index < notes.count - 1 { go(to: index + 1) } else { newNote() }
    }

    // MARK: - Swiping

    private func handleScroll(_ event: NSEvent) -> Bool {
        guard !isSearching, shortcuts.isHidden else { return false }
        return swipe.handle(event)
    }

    /// One note back or forward. Where there is nothing further, the note gives
    /// a little and comes back, so that the swipe is seen to be felt.
    private func swiped(_ step: Int) {
        let shown = notes[safe: index]?.id
        if step < 0 { goPrevious() } else { goNext() }
        if notes[safe: index]?.id == shown { bump(towards: step) }
    }

    private func bump(towards step: Int) {
        debugBumps += 1
        guard panel.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let give = CAKeyframeAnimation(keyPath: "transform.translation.x")
        give.values = [0, step > 0 ? -18 : 18, 0]
        give.keyTimes = [0, 0.3, 1]
        give.timingFunctions = [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeInEaseOut)]
        give.duration = 0.32
        scrollView.layer?.add(give, forKey: "bump")
    }

    func open(noteID: String) {
        guard let target = notes.firstIndex(where: { $0.id == noteID }) else { return }
        go(to: target)
    }

    private func go(to target: Int) {
        guard notes.indices.contains(target), target != index else { return }
        let targetID = notes[target].id
        let slide: Slide = target > index ? .forward : .backward
        leaveCurrent()
        index = notes.firstIndex { $0.id == targetID } ?? min(index, notes.count - 1)
        display(slide)
    }

    func newNote() {
        closeShortcuts()
        if isSearching { closeSearch() }
        // Already on an empty note: that is the new note.
        if let current = notes[safe: index], current.isBlank {
            focusEditor()
            return
        }
        flush()
        do {
            notes.append(try store.createNote())
            index = notes.count - 1
            display(.forward)
        } catch {
            report(error, title: "Could not create the note")
        }
    }

    func trashCurrent() {
        guard let note = notes[safe: index] else { return }
        if note.isBlank && notes.count == 1 { return }
        flush()
        do {
            if note.isBlank {
                try store.discardIfBlank(id: note.id)
            } else {
                try store.trash(id: note.id)
            }
            notes.remove(at: index)
            if notes.isEmpty { notes = [try store.createNote()] }
            index = min(index, notes.count - 1)
            display(.fade)
        } catch {
            report(error, title: "Could not move the note to the trash")
        }
    }

    /// Reads the notes again from disk, after something outside the editor
    /// changed them (a restore from the trash, a revision, the command line).
    func reload(selecting id: String? = nil) {
        flush()
        let shown = notes[safe: index]
        load(preferring: id ?? currentID)
        // Taken to another note: an empty one is not left behind.
        if let shown, shown.id != currentID { clearAwayIfBlank(shown) }
        if let shown, let now = notes[safe: index], now.id == shown.id, now.content == textView.string {
            // The note on screen is as it was: the cursor and undo stay where they are.
            refreshChrome()
        } else {
            display(.fade)
        }
    }

    /// Saves the note on screen and clears it away if nothing is written on it.
    private func leaveCurrent() {
        flush()
        if let note = notes[safe: index] { clearAwayIfBlank(note) }
    }

    private func clearAwayIfBlank(_ note: Note) {
        guard notes.count > 1, note.isBlank, (try? store.discardIfBlank(id: note.id)) == true else { return }
        let current = currentID
        notes.removeAll { $0.id == note.id }
        index = notes.firstIndex { $0.id == current } ?? min(index, notes.count - 1)
    }

    private func load(preferring id: String?) {
        do {
            notes = try store.activeNotes()
            if notes.isEmpty { notes = [try store.createNote()] }
        } catch {
            report(error, title: "Could not read the notes")
            if notes.isEmpty {
                // Still give somewhere to type; saving creates the row once the disk answers.
                notes = [Note(id: UUID().uuidString, content: "", createdAt: Date(), updatedAt: Date(), position: 0)]
            }
        }
        index = notes.firstIndex { $0.id == id } ?? notes.count - 1
        stored = Dictionary(notes.map { ($0.id, $0.content) }, uniquingKeysWith: { first, _ in first })
    }

    private func display(_ slide: Slide) {
        guard let note = notes[safe: index] else { return }
        closeShortcuts()
        // AutoPaste belongs to the note it was started in.
        if let autoPaste, autoPaste.noteID != note.id { stopAutoPaste() }
        loading = true
        textView.string = note.content
        loading = false
        applyTextStyle()
        // Undo belongs to the note that was on screen; applied here it would
        // write that note's edits into this one.
        textView.undoManager?.removeAllActions()
        let end = NSRange(location: (note.content as NSString).length, length: 0)
        textView.setSelectedRange(end)
        links.settle()
        textView.scrollRangeToVisible(end)
        refreshChrome()
        findBar.noteTextChanged()
        store.setMetaAsync("current_note", note.id)
        noteSeen()
        animate(slide)
    }

    /// Gives all the text the note's one font and colour.
    private func applyTextStyle() {
        loading = true
        textView.font = Theme.textFont
        textView.textStorage?.setAttributes(Theme.textAttributes, range: NSRange(location: 0, length: textView.textStorage?.length ?? 0))
        textView.typingAttributes = Theme.textAttributes
        links.markAll()
        loading = false
        placeholder.font = Theme.textFont
    }

    // MARK: - Staying on top

    /// Switches between staying on top and hiding when the keyboard goes elsewhere.
    func togglePin() {
        Prefs.hidesOnFocusLoss.toggle()
    }

    /// The pin is only there while the note stays on top. Without it, ⌘P,
    /// the menu or Settings pin the note again.
    ///
    /// It arrives the way a pin is pushed in: tilted and small, then upright
    /// with a little bounce, while the microphone moves over to make room.
    /// It leaves by shrinking away, and the microphone takes its place.
    @objc private func refreshPin() {
        let pinned = !Prefs.hidesOnFocusLoss
        guard pinned != pinShown else { return }
        // Not the first time (the note is being built), not where nobody
        // sees it, and not for someone who asked macOS for less motion.
        let animated = pinShown != nil && (panel.isVisible || debugCapturing)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        pinShown = pinned
        (pinned ? recordAfterMenu : recordAfterPin)?.isActive = false
        (pinned ? recordAfterPin : recordAfterMenu)?.isActive = true

        guard animated, let layer = pinButton.layer else {
            pinButton.layer?.removeAnimation(forKey: Self.pinMotion)
            pinButton.alphaValue = 1
            pinButton.isHidden = !pinned
            return
        }
        let small = Self.aboutCentre(of: layer, scale: 0.3, turn: pinned ? .pi / 5 : 0)
        let motion: CABasicAnimation
        if pinned {
            let spring = CASpringAnimation(keyPath: "transform")
            // Goes a tenth past upright, once, and settles.
            spring.damping = 20
            spring.stiffness = 300
            spring.duration = spring.settlingDuration
            spring.fromValue = small
            spring.toValue = CATransform3DIdentity
            motion = spring
            pinButton.alphaValue = 0
            pinButton.isHidden = false
        } else {
            motion = CABasicAnimation(keyPath: "transform")
            motion.duration = 0.16
            motion.timingFunction = CAMediaTimingFunction(name: .easeIn)
            motion.fromValue = CATransform3DIdentity
            motion.toValue = small
            // Stays small until the pin is taken away, a moment later.
            motion.fillMode = .forwards
            motion.isRemovedOnCompletion = false
        }
        layer.add(motion, forKey: Self.pinMotion)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = pinned ? 0.22 : 0.16
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            context.allowsImplicitAnimation = true
            pinButton.animator().alphaValue = pinned ? 1 : 0
            strip.layoutSubtreeIfNeeded()
        }, completionHandler: { [weak self] in
            // Pinned again meanwhile: the pin is on its way back in.
            guard let self, self.pinShown == false else { return }
            self.pinButton.isHidden = true
            self.pinButton.alphaValue = 1
            self.pinButton.layer?.removeAnimation(forKey: Self.pinMotion)
        })
    }

    private static let pinMotion = "pin"

    /// A view's layer made smaller and turned around its middle, wherever its anchor is.
    private static func aboutCentre(of layer: CALayer, scale: CGFloat, turn: CGFloat) -> CATransform3D {
        let across = layer.bounds.width * (0.5 - layer.anchorPoint.x)
        let up = layer.bounds.height * (0.5 - layer.anchorPoint.y)
        var result = CATransform3DMakeTranslation(across, up, 0)
        result = CATransform3DRotate(result, turn, 0, 0, 1)
        result = CATransform3DScale(result, scale, scale, 1)
        return CATransform3DTranslate(result, -across, -up, 0)
    }

    // MARK: - Find and replace in this note

    func toggleFind() {
        closeShortcuts()
        if findBar.isOpen && findBar.hasKeyboard {
            findBar.close()
            return
        }
        if isSearching { closeSearch() }
        let selection = textView.selectedRange()
        findBar.open(prefill: selection.length > 0 ? (textView.string as NSString).substring(with: selection) : nil)
        refreshLinkMode()
    }

    // MARK: - Links

    /// Links are also drawn whole while searching inside the note, so a match
    /// in the middle of an address can be seen.
    private func refreshLinkMode() {
        links.showsFullLinks = Prefs.showsFullLinks || findBar.isOpen
        layout?.showsMarks = findBar.isOpen
    }

    func toggleFullLinks() {
        Prefs.showsFullLinks.toggle()
        refreshLinkMode()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        links.cursorMoved()
        layout?.selectionChanged(to: textView.selectedRange())
    }

    /// A rule is one thing to the cursor: a click on it, a key that jumps to it
    /// or text deleted next to it do not leave the cursor in its hyphens, which
    /// would draw them again. The cursor goes to the text on that side, and a
    /// selection inside the rule takes its whole line.
    /// The cursor does stay in the hyphens while they are typed, and at the first
    /// or last line of the note, where there is no other line to write from.
    func textView(
        _ textView: NSTextView, willChangeSelectionFromCharacterRange old: NSRange, toCharacterRange new: NSRange
    ) -> NSRange {
        guard textView === self.textView, !loading else { return new }
        // Undo gives back the characters of a symbol selected, and the next key
        // would replace them. The cursor goes after them, to go on typing.
        if new.length > 0, textView.undoManager?.isUndoing == true, NSMaxRange(new) <= (textView.string as NSString).length,
           Symbols.isTyped((textView.string as NSString).substring(with: new)) {
            return NSRange(location: NSMaxRange(new), length: 0)
        }
        guard !stepping, !textView.hasMarkedText(), let layout, !layout.showsMarks else { return new }
        if new.length > 0 {
            // A selection takes the rules at its ends whole, not some of their hyphens.
            var start = new.location, end = NSMaxRange(new)
            if let first = layout.rule(at: start), start > first.line.location { start = first.line.location }
            if let last = layout.rule(at: end), end > last.line.location, end < last.contentsEnd { end = last.contentsEnd }
            // Nothing but a rule: with its line break, so that deleting it leaves no empty line.
            if let only = layout.rule(at: start), only.line.location == start, end == only.contentsEnd { end = NSMaxRange(only.line) }
            return NSRange(location: start, length: end - start)
        }
        guard let rule = layout.rule(at: new.location) else { return new }
        let text = textView.string as NSString
        let place: Int
        if let edited = layout.edited {
            let undoing = textView.undoManager.map { $0.isUndoing || $0.isRedoing } ?? false
            // Typed: the cursor is after a hyphen that has just changed.
            if !undoing, new.location > rule.line.location, edited.location <= new.location, new.location <= NSMaxRange(edited) {
                return new
            }
            place = layout.textEnd(above: rule.line) ?? layout.textStart(below: rule.line) ?? new.location
        } else {
            // Already in these hyphens: it moves through them as usual.
            if old.length == 0, old.location <= text.length, layout.rule(at: old.location)?.line == rule.line { return new }
            if clickedLowerHalf(of: rule.line) ?? (new.location > old.location) {
                place = layout.textStart(below: rule.line) ?? text.length
            } else {
                place = layout.textEnd(above: rule.line) ?? 0
            }
        }
        return NSRange(location: place, length: 0)
    }

    /// Which half of a rule's line the click was on: the upper one sends the
    /// cursor to the line above, the lower one to the line under.
    /// - Returns: nil when the cursor is not moving because of a click on that line.
    private func clickedLowerHalf(of rule: NSRange) -> Bool? {
        guard let event = NSApp.currentEvent, event.window === panel,
              [.leftMouseDown, .leftMouseUp, .leftMouseDragged].contains(event.type),
              let layout = textView.layoutManager else { return nil }
        let line = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: rule.location), effectiveRange: nil)
        let y = textView.convert(event.locationInWindow, from: nil).y - textView.textContainerOrigin.y
        guard y >= line.minY, y <= line.maxY else { return nil }
        return y >= line.midY
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let modifiers = NSApp.currentEvent?.modifierFlags.intersection(HotKeyCombo.allModifiers) ?? []
        links.clicked(link, at: charIndex, expanding: modifiers == [.command, .shift])
        return true
    }

    // MARK: - AutoPaste

    /// `paste` on a line, then Return: the word is a command, not part of the
    /// note. It starts AutoPaste, or stops it when it is on.
    /// A space typed after three hyphens on a line of their own ends the line,
    /// as Return does: the rule is drawn at once and the cursor waits under it.
    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
        guard textView === self.textView, !loading, replacementString == " ", range.length == 0 else { return true }
        let text = textView.string as NSString
        var start = 0, contentsEnd = 0
        text.getLineStart(&start, end: nil, contentsEnd: &contentsEnd, for: range)
        let line = text.substring(with: NSRange(location: start, length: contentsEnd - start))
        guard range.location == contentsEnd, Markup.isRule(line) else { return true }
        textView.insertNewline(nil)
        return false
    }

    // MARK: - Symbols

    /// `->` becomes `→` as its last character is typed. The replacement is an
    /// undo step of its own: ⌘Z right after it gives back what was typed.
    private func convertSymbol(completedBy typed: String) {
        guard Prefs.convertsSymbols, pendingSymbol(typed) != nil, let undo = textView.undoManager else { return }
        // Level 0: the character joined the typing before it, in an undo step
        // that is closed, and the replacement gets a step to itself.
        if undo.groupingLevel == 0 {
            replaceSymbol(typed)
        } else {
            // The character opened this key press's undo step, which would take
            // the replacement in: ⌘Z would remove both. Once the step is closed.
            DispatchQueue.main.async { [weak self] in
                self?.asOneUndoStep { self?.replaceSymbol(typed) }
            }
        }
    }

    private func pendingSymbol(_ typed: String) -> (range: NSRange, symbol: String)? {
        guard !loading, !textView.hasMarkedText() else { return nil }
        let cursor = textView.selectedRange()
        guard cursor.length == 0 else { return nil }
        return Symbols.completed(by: typed, in: textView.string, at: cursor.location)
    }

    private func replaceSymbol(_ typed: String) {
        // Looked up again: by now another key may have been pressed.
        guard let found = pendingSymbol(typed) else { return }
        textView.breakUndoCoalescing()
        if textView.shouldChangeText(in: found.range, replacementString: found.symbol) {
            textView.textStorage?.replaceCharacters(in: found.range, with: found.symbol)
            textView.didChangeText()
        }
        textView.breakUndoCoalescing()
    }

    private enum Way { case up, down, back, forward }

    private static let cursorMoves: [Selector: Way] = [
        #selector(NSResponder.moveUp(_:)): .up, #selector(NSResponder.moveDown(_:)): .down,
        #selector(NSResponder.moveLeft(_:)): .back, #selector(NSResponder.moveRight(_:)): .forward,
        #selector(NSResponder.moveBackward(_:)): .back, #selector(NSResponder.moveForward(_:)): .forward,
        #selector(NSResponder.moveWordLeft(_:)): .back, #selector(NSResponder.moveWordRight(_:)): .forward,
        #selector(NSResponder.moveWordBackward(_:)): .back, #selector(NSResponder.moveWordForward(_:)): .forward,
    ]

    /// The arrow keys pass over a rule instead of stopping in its hyphens, which
    /// would turn it back into hyphens for as long as the cursor is there.
    /// A cursor that is already in the hyphens moves through them as usual.
    private func moveCursor(_ selector: Selector, _ way: Way) -> Bool {
        guard let layout, !textView.hasMarkedText() else { return false }
        let from = layout.rule(at: textView.selectedRange().location)?.line
        // Each step is checked here, which keeps the column the cursor travels in.
        stepping = true
        defer { stepping = false }
        textView.perform(selector, with: nil)
        let text = textView.string as NSString
        // More than one rule can lie in the way; none of them is the one it started in.
        for _ in 0..<64 {
            let cursor = textView.selectedRange()
            guard cursor.length == 0, let rule = layout.rule(at: cursor.location), rule.line != from else { break }
            switch way {
            case .up, .down:
                // The same key again keeps the column the cursor was travelling in.
                textView.perform(selector, with: nil)
            case .forward:
                // Nothing under the rule: the cursor has to stay in it.
                guard NSMaxRange(rule.line) > rule.contentsEnd else { return true }
                textView.setSelectedRange(NSRange(location: NSMaxRange(rule.line), length: 0))
            case .back:
                guard rule.line.location > 0 else { return true }
                var end = 0
                text.getLineStart(nil, end: nil, contentsEnd: &end, for: NSRange(location: rule.line.location - 1, length: 0))
                textView.setSelectedRange(NSRange(location: end, length: 0))
            }
            if textView.selectedRange() == cursor { break }
        }
        return true
    }

    private static let backwardDeletes: Set<Selector> = [
        #selector(NSResponder.deleteBackward(_:)), #selector(NSResponder.deleteWordBackward(_:)),
        #selector(NSResponder.deleteToBeginningOfLine(_:)), #selector(NSResponder.deleteToBeginningOfParagraph(_:)),
        #selector(NSResponder.deleteBackwardByDecomposingPreviousCharacter(_:)),
    ]
    private static let forwardDeletes: Set<Selector> = [
        #selector(NSResponder.deleteForward(_:)), #selector(NSResponder.deleteWordForward(_:)),
        #selector(NSResponder.deleteToEndOfLine(_:)), #selector(NSResponder.deleteToEndOfParagraph(_:)),
    ]

    /// A rule is deleted whole: ⌫ at the start of the line under it, or ⌦ at
    /// the end of the line above it, takes its line away instead of putting the
    /// cursor in its hyphens.
    private func deleteAroundRule(_ selector: Selector, backward: Bool) -> Bool {
        guard let layout, !textView.hasMarkedText() else { return false }
        let cursor = textView.selectedRange()
        guard cursor.length == 0 else { return false }
        let text = textView.string as NSString
        var start = 0, contentsEnd = 0
        text.getLineStart(&start, end: nil, contentsEnd: &contentsEnd, for: cursor)
        let doomed: NSRange
        if backward {
            guard cursor.location == start, start > 0, let rule = layout.rule(at: start - 1) else { return false }
            doomed = rule.line
        } else {
            guard cursor.location == contentsEnd else { return false }
            var next = 0
            text.getLineStart(nil, end: &next, contentsEnd: nil, for: cursor)
            guard next > contentsEnd, let rule = layout.rule(at: next) else { return false }
            doomed = NSRange(location: contentsEnd, length: rule.contentsEnd - contentsEnd)
        }
        // Its own undo step: ⌘Z brings back the rule and nothing else.
        textView.breakUndoCoalescing()
        if textView.shouldChangeText(in: doomed, replacementString: "") {
            textView.textStorage?.replaceCharacters(in: doomed, with: "")
            textView.didChangeText()
            textView.setSelectedRange(NSRange(location: doomed.location, length: 0))
        }
        textView.breakUndoCoalescing()
        return true
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard textView === self.textView else { return false }
        if let way = Self.cursorMoves[selector] { return moveCursor(selector, way) }
        if Self.backwardDeletes.contains(selector) { return deleteAroundRule(selector, backward: true) }
        if Self.forwardDeletes.contains(selector) { return deleteAroundRule(selector, backward: false) }
        guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
        let caret = textView.selectedRange()
        guard caret.length == 0 else { return false }
        let text = textView.string as NSString
        var start = 0, contentsEnd = 0
        text.getLineStart(&start, end: nil, contentsEnd: &contentsEnd, for: caret)
        guard caret.location == contentsEnd else { return false }
        let line = NSRange(location: start, length: contentsEnd - start)
        guard let separator = AutoPaste.separator(inKeyword: text.substring(with: line)) else { return false }
        // Its own undo step: ⌘Z must not take what was typed before with it.
        textView.breakUndoCoalescing()
        if textView.shouldChangeText(in: line, replacementString: "") {
            textView.textStorage?.replaceCharacters(in: line, with: "")
            textView.didChangeText()
        }
        textView.breakUndoCoalescing()
        if isAutoPasting { stopAutoPaste() } else { startAutoPaste(separator: separator) }
        return true
    }

    // MARK: - Voice notes

    /// Starts recording the microphone, or stops and sends the recording to be
    /// transcribed. The text arrives as a new note.
    func toggleRecording() {
        voice.toggleRecording()
    }

    /// The global shortcut to record: starts, and stops. With the note hidden,
    /// a recording is not seen, so it brings the note back and does not cut it.
    func recordFromAnywhere() {
        if isRecording, !panel.isVisible { show() } else { toggleRecording() }
    }

    /// Recording happens on an empty note, so that it does not look as if it
    /// were going over what is written on another. The text does not depend on
    /// that note: it can be written on, left or trashed meanwhile.
    private func recordingStarted() {
        findBar.close()
        newNote()
        show()
    }

    /// Voice notes that arrived and have not been on screen yet.
    private var unseen: [String] = []

    /// The text of a recording is in, as a note of its own. It takes the place
    /// of an empty note, and never that of something being written or looked
    /// at: then the band says that it is there.
    private func voiceNoteArrived(_ note: Note) {
        let isFree = notes[safe: index]?.isBlank == true && !isRecording && !isAutoPasting
            && !isSearching && !findBar.isOpen && shortcuts.isHidden
        unseen.append(note.id)
        reload(selecting: isFree ? note.id : nil)
        noteSeen()
        refreshRecording()
    }

    /// The note on screen, if it is a voice note that had just arrived, is no longer news.
    private func noteSeen() {
        guard panel.isVisible, let id = currentID, unseen.contains(id) else { return }
        unseen.removeAll { $0 == id }
        refreshRecording()
    }

    private var saysVoiceNotesReady: Bool {
        panel.isVisible && !isRecording && voice.transcribing == 0 && !voice.isSettling && !unseen.isEmpty
    }

    private func recordingBandAction() {
        if isRecording {
            toggleRecording()
        } else {
            // One may have been trashed from the command line meanwhile.
            unseen.removeAll { id in !notes.contains { $0.id == id } }
            if let id = unseen.first {
                if isSearching { closeSearch() }
                closeShortcuts()
                findBar.close()
                open(noteID: id)
                noteSeen()
            }
            refreshRecording()
        }
    }

    /// Before quitting: a recording in progress is closed, so its audio is not lost.
    func finishRecording() {
        voice.finishBeforeQuitting()
    }

    func finishBeforeSleep() {
        voice.finishBeforeSleep()
        flush()
    }

    func wokeUp() {
        voice.wokeUp()
    }

    /// Transcribes the recordings that quitting left without their text.
    func takeUpPendingRecordings() {
        voice.takeUpPending()
    }

    /// Transcribes an audio file that already exists into a new note.
    func transcribe(file: URL) {
        voice.transcribe(file: file)
    }

    private func refreshRecording() {
        if let since = voice.recordingSince {
            showRecording(since: since) { [weak self] in self?.voice.inputLevel }
        } else {
            stopRecordingClocks()
            levelMeter.clear()
            recordButton.setSymbol("mic", tip: "Record a voice note (⌘R)")
            recordButton.contentTintColor = Theme.ink(0.62)
            if voice.transcribing > 0 {
                recordingBand.show((voice.stage ?? .uploading).label)
            } else if !unseen.isEmpty, !voice.isSettling {
                recordingBand.show(unseen.count == 1 ? "Voice note ready" : "\(unseen.count) voice notes ready", action: "Open")
            } else {
                recordingBand.show(nil)
            }
        }
        onActivityChange?()
    }

    /// The band while the microphone records: how long for, and the sound coming in.
    /// - Parameter level: how loud it is right now, 0 to 1; nil when it cannot be told.
    private func showRecording(since: Date, level: @escaping () -> Double?) {
        stopRecordingClocks()
        recordButton.setSymbol("stop.circle.fill", tip: "Stop recording and transcribe it (⌘R)")
        recordButton.contentTintColor = Theme.recordingMark
        let tick = { [weak self] in
            self?.recordingBand.show("Recording  \(Format.duration(Date().timeIntervalSince(since)))", action: "Stop")
        }
        tick()
        let clock = Timer(timeInterval: 1, repeats: true) { _ in tick() }
        // One bar each time: 16 a second, so a breath of silence is seen as one.
        let meter = Timer(timeInterval: 1.0 / 16, repeats: true) { [weak self] _ in
            if let now = level() { self?.levelMeter.add(now) }
        }
        for timer in [clock, meter] { RunLoop.main.add(timer, forMode: .common) }
        recordingClock = clock
        levelClock = meter
    }

    private func stopRecordingClocks() {
        recordingClock?.invalidate()
        levelClock?.invalidate()
        recordingClock = nil
        levelClock = nil
    }

    /// Until when the note stays although it has lost the keyboard.
    private var keepsNoteUntil = Date.distantPast
    private var debugAsking = false
    private var debugBumps = 0
    private var debugMenus = 0

    /// macOS asking about the microphone takes the keyboard, and gives it
    /// back in its own time. That is not the note losing focus: it stays.
    private var keepsNoteWithoutKeyboard: Bool {
        voice.isAskingForMicrophone || debugAsking || Date() < keepsNoteUntil
    }

    private func microphoneAnswered() {
        keepsNoteUntil = Date().addingTimeInterval(1.5)
        guard !debugCapturing else { return }  // a test run leaves the keyboard alone
        // The keyboard goes back to the app that was in front; the note takes
        // it again, now and once more when that has settled.
        for delay in [0, 0.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.panel.isVisible, !self.panel.isKeyWindow else { return }
                self.panel.makeKey()
            }
        }
    }

    private func explain(_ title: String, _ detail: String) {
        if debugCapturing {
            debugProblems.append("\(title): \(detail)")
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = detail
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    /// Makes a change that no key press or click caused into one undo step of
    /// its own. Undo steps are closed when an event ends; with no event, every
    /// piece AutoPaste adds would pile up into a single step and one ⌘Z would
    /// remove them all.
    private func asOneUndoStep(_ change: () -> Void) {
        textView.breakUndoCoalescing()  // and not joined to the typing before it
        defer { textView.breakUndoCoalescing() }
        guard let undo = textView.undoManager, undo.groupsByEvent else {
            change()
            return
        }
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        change()
        undo.endUndoGrouping()
        undo.groupsByEvent = true
    }

    func toggleAutoPaste() {
        if isAutoPasting { stopAutoPaste() } else { startAutoPaste(separator: "\n") }
    }

    func startAutoPaste(separator: String) {
        guard let id = currentID else { return }
        autoPaste = (id, separator, 0)
        clipboard.start()
        banner.show("AutoPaste on: what you copy lands here", action: "Stop")
        onActivityChange?()
    }

    func stopAutoPaste() {
        guard isAutoPasting else { return }
        autoPaste = nil
        clipboard.stop()
        banner.show(nil)
        onActivityChange?()
    }

    /// Adds a copied piece of text at the end of the note. It goes in through
    /// the text view, so it is saved and can be undone like anything typed.
    private func autoPasteReceived(_ text: String) {
        guard var session = autoPaste, session.noteID == currentID, let storage = textView.textStorage else { return }
        let piece = text.trimmingCharacters(in: .newlines)
        let existing = textView.string as NSString
        var lead = ""
        if existing.length > 0 {
            if session.added == 0 || session.separator == "\n" {
                lead = existing.hasSuffix("\n") ? "" : "\n"
            } else {
                lead = session.separator
            }
        }
        let end = NSRange(location: existing.length, length: 0)
        var added = false
        asOneUndoStep {
            guard textView.shouldChangeText(in: end, replacementString: lead + piece) else { return }
            storage.replaceCharacters(in: end, with: NSAttributedString(string: lead + piece, attributes: Theme.textAttributes))
            textView.didChangeText()
            added = true
        }
        guard added else { return }
        session.added += 1
        autoPaste = session
        banner.show("AutoPaste on · \(session.added) added", action: "Stop")
        let newEnd = NSRange(location: storage.length, length: 0)
        textView.setSelectedRange(newEnd)
        links.settle()
        textView.scrollRangeToVisible(newEnd)
    }

    private func refreshChrome() {
        counter.stringValue = "\(index + 1) / \(notes.count)"
        counter.setAccessibilityLabel("Note \(index + 1) of \(notes.count)")
        previousButton.isEnabled = index > 0
        nextButton.isEnabled = index < notes.count - 1
        placeholder.isHidden = !textView.string.isEmpty
    }

    private func animate(_ slide: Slide) {
        guard slide != .none, panel.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let transition = CATransition()
        // Most of the way at once, then it settles: a swipe is answered while the fingers still move.
        transition.duration = 0.18
        transition.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
        switch slide {
        case .forward:
            transition.type = .push
            transition.subtype = .fromRight
        case .backward:
            transition.type = .push
            transition.subtype = .fromLeft
        case .fade, .none:
            transition.type = .fade
        }
        scrollView.layer?.add(transition, forKey: "note")
    }

    // MARK: - Search

    func toggleSearch() {
        closeShortcuts()
        if isSearching {
            closeSearch()
            return
        }
        flush()
        search.isHidden = false
        search.present(notes: notes, currentID: currentID)
    }

    private func closeSearch() {
        search.isHidden = true
        focusEditor()
    }

    // MARK: - List of shortcuts

    func showShortcuts() {
        if isSearching { closeSearch() }
        shortcuts.present()
    }

    private func closeShortcuts() {
        guard !shortcuts.isHidden else { return }
        shortcuts.isHidden = true
        focusEditor()
    }

    // MARK: - Saving

    func textDidChange(_ notification: Notification) {
        guard !loading, notes.indices.contains(index) else { return }
        notes[index].content = textView.string
        notes[index].updatedAt = Date()
        unsaved.insert(notes[index].id)
        placeholder.isHidden = !textView.string.isEmpty
        scheduleSave(after: Self.saveDelay)
        findBar.noteTextChanged()
    }

    /// Starts the countdown to the next write, unless one is already running.
    /// It is not pushed back by further typing, so typing without pause still
    /// saves every `saveDelay`.
    private func scheduleSave(after delay: TimeInterval) {
        guard saveTimer == nil else { return }
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            self?.persist(waiting: false)
        }
        // .common: keep saving while a menu is open or the window is being dragged.
        RunLoop.main.add(timer, forMode: .common)
        saveTimer = timer
    }

    /// Writes everything not yet on disk and returns when it is there.
    func flush() {
        persist(waiting: true)
    }

    private func persist(waiting: Bool) {
        saveTimer?.invalidate()
        saveTimer = nil
        let pending = notes.filter { unsaved.contains($0.id) }
        unsaved.removeAll()
        for note in pending {
            // If the stored text is not the one this edit started from, the
            // command line or an agent wrote to the note meanwhile: the store
            // keeps that text in the note's history.
            let base = stored[note.id]
            stored[note.id] = note.content
            if waiting {
                do {
                    try store.save(id: note.id, content: note.content, expecting: base)
                    saveSucceeded()
                } catch {
                    saveFailed(error, noteID: note.id)
                }
            } else {
                store.saveAsync(id: note.id, content: note.content, expecting: base) { [weak self] error in
                    DispatchQueue.main.async {
                        if let error {
                            self?.saveFailed(error, noteID: note.id)
                        } else {
                            self?.saveSucceeded()
                        }
                    }
                }
            }
        }
    }

    private func saveSucceeded() {
        guard unsaved.isEmpty else { return }
        unsavedBadge.isHidden = true
        failureReported = false
    }

    /// A failed save is never silent: the note is marked, retried, and the
    /// first failure is explained.
    private func saveFailed(_ error: Error, noteID: String) {
        unsaved.insert(noteID)
        unsavedBadge.isHidden = false
        scheduleSave(after: 3)
        guard !failureReported else { return }
        failureReported = true
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "The note could not be saved"
        alert.informativeText = """
            \(error.localizedDescription)

            The text is still on screen and saving is retried every few seconds. \
            Copy it somewhere else to be safe.
            """
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func report(_ error: Error, title: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    func windowDidResignKey(_ notification: Notification) {
        flush()
        guard Prefs.hidesOnFocusLoss, !keepsNoteWithoutKeyboard else { return }
        // Decide once the keyboard has landed somewhere. If it went to one of
        // this app's own windows (Settings, an alert), the note stays.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.panel.isVisible, !self.panel.isKeyWindow, NSApp.keyWindow == nil else { return }
            self.hide()
        }
    }

    // MARK: - Keyboard

    private func handleKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(HotKeyCombo.allModifiers)
        let code = Int(event.keyCode)

        if modifiers.isEmpty, code == kVK_Escape {
            // Esc first cancels an accent or input-method composition in progress.
            if (panel.firstResponder as? NSTextView)?.hasMarkedText() == true { return false }
            if !shortcuts.isHidden {
                closeShortcuts()
            } else if isSearching {
                closeSearch()
            } else if findBar.isOpen {
                findBar.close()
            } else {
                hide()
            }
            return true
        }

        // A shortcut read on the list can be tried from there.
        if !modifiers.isDisjoint(with: [.command, .control]) { closeShortcuts() }

        // Keys are read by what they print, wherever the keyboard layout puts them.
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if modifiers == .command {
            switch key {
            case "n": newNote(); return true
            case "f", "k": toggleSearch(); return true
            case "w": hide(); return true
            case "d" where !isSearching: trashCurrent(); return true
            case ",": onOpenSettings?(nil); return true
            case "p": togglePin(); return true
            case "r": toggleRecording(); return true
            case "m": showMenu(); return true
            case "g" where findBar.isOpen: findBar.step(1); return true
            default: break
            }
        }
        if modifiers == .command, code == kVK_Return, !isSearching, let url = links.linkAtCursor() {
            links.open(url)
            return true
        }
        if modifiers == [.command, .option], key == "c", findBar.isOpen {
            findBar.toggleCase()
            return true
        }
        if modifiers == [.command, .shift] {
            switch key {
            case "l": toggleFullLinks(); return true
            case "f" where !isSearching: toggleFind(); return true
            case "g" where findBar.isOpen: findBar.step(-1); return true
            default: break
            }
        }
        // In the search list and in the find fields these keys edit text.
        guard !isSearching, !findBar.hasKeyboard else { return false }

        // As in Antinote, ⌘← ⌘→ move between notes. They replace what those
        // keys do in a text field (start / end of line).
        switch (modifiers, code) {
        case (.command, kVK_LeftArrow), ([.control, .shift], kVK_Tab):
            goPrevious()
        case (.command, kVK_RightArrow), (.control, kVK_Tab):
            goNext()
        default:
            guard modifiers == .command, key == "[" || key == "]" else { return false }
            if key == "[" { goPrevious() } else { goNext() }
        }
        return true
    }

    // MARK: - Strip buttons

    @objc private func showMenu() {
        guard let menu = makeMenu?() else { return }
        if debugCapturing {
            // An open menu waits for a choice: a test only notes that it was asked for.
            debugMenus += 1
            return
        }
        // Opened with ⌘M it is used like any menu: arrows or first letters, Return, Esc.
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: menuButton.bounds.maxY + 5), in: menuButton)
    }

    @objc private func toggleSearchAction() { toggleSearch() }
    @objc private func previousAction() { goPrevious() }
    @objc private func nextAction() { goNext() }
    @objc private func newAction() { newNote() }
    @objc private func pinAction() { togglePin() }
    @objc private func recordAction() { toggleRecording() }

    // MARK: - Test hooks (only reachable with NOTESTICKS_DEBUG=1)

    /// Types into whatever has the keyboard: the note, or a field of the find bar.
    func debugType(_ text: String) {
        let target = panel.firstResponder as? NSTextView ?? textView
        target.insertText(text, replacementRange: target.selectedRange())
    }

    /// A key press as the note's text gets it from the keyboard.
    func debugPress(_ character: String) {
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber, context: nil, characters: character, charactersIgnoringModifiers: character,
            isARepeat: false, keyCode: 0
        )
        if let event { textView.keyDown(with: event) }
    }

    func debugSelect(_ range: NSRange) {
        textView.setSelectedRange(range)
    }

    /// Does what a key would without needing the keyboard, so a test run does
    /// not take it from whoever is using the Mac.
    /// A scroll as the window gets it, or one that only the text gets.
    func debugScroll(_ event: NSEvent, textOnly: Bool) {
        if textOnly { textView.scrollWheel(with: event) } else { panel.sendEvent(event) }
    }

    func debugDo(_ action: String) {
        let responder = panel.firstResponder as? NSTextView ?? textView
        switch action {
        case "newline": responder.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        case "tab": responder.doCommand(by: #selector(NSResponder.insertTab(_:)))
        case "up": responder.doCommand(by: #selector(NSResponder.moveUp(_:)))
        case "down": responder.doCommand(by: #selector(NSResponder.moveDown(_:)))
        case "left": responder.doCommand(by: #selector(NSResponder.moveLeft(_:)))
        case "right": responder.doCommand(by: #selector(NSResponder.moveRight(_:)))
        case "backspace": responder.doCommand(by: #selector(NSResponder.deleteBackward(_:)))
        case "wordbackspace": responder.doCommand(by: #selector(NSResponder.deleteWordBackward(_:)))
        case "linebackspace": responder.doCommand(by: #selector(NSResponder.deleteToBeginningOfLine(_:)))
        case "delete": responder.doCommand(by: #selector(NSResponder.deleteForward(_:)))
        case "top": responder.doCommand(by: #selector(NSResponder.moveToBeginningOfDocument(_:)))
        case "bottom": responder.doCommand(by: #selector(NSResponder.moveToEndOfDocument(_:)))
        case "selectdown": responder.doCommand(by: #selector(NSResponder.moveDownAndModifySelection(_:)))
        case "selectup": responder.doCommand(by: #selector(NSResponder.moveUpAndModifySelection(_:)))
        case "selectleft": responder.doCommand(by: #selector(NSResponder.moveLeftAndModifySelection(_:)))
        case "selectright": responder.doCommand(by: #selector(NSResponder.moveRightAndModifySelection(_:)))
        case "selectall": responder.selectAll(nil)
        case "deleteselection": responder.delete(nil)
        case "redo": textView.undoManager?.redo()
        case "undo": textView.undoManager?.undo()
        case "autopaste": toggleAutoPaste()
        case "find": toggleFind()
        case "search": toggleSearch()
        case "closefind": findBar.close()
        case "previous": goPrevious()
        case "next": goNext()
        case "new": newNote()
        case "meter": debugToggleMeter()
        case "band": recordingBandAction()
        case "pin": togglePin()
        case "unseen":
            // On screen as far as macOS is concerned, but not seen and without the keyboard.
            panel.alphaValue = 0
            panel.ignoresMouseEvents = true
            panel.debugRefusesKey = true
            panel.orderFrontRegardless()
        case "asking":
            // As if macOS were asking about the microphone; again for its answer.
            debugAsking.toggle()
            if !debugAsking { microphoneAnswered() }
        default: break
        }
    }

    /// The recording band without a microphone: the sound is made up, someone
    /// saying a few words with a pause between them. A second call puts it away.
    private func debugToggleMeter() {
        guard levelClock == nil else {
            refreshRecording()
            return
        }
        let began = Date()
        showRecording(since: began.addingTimeInterval(-7)) {
            let time = Date().timeIntervalSince(began)
            let speaking = sin(time * 2.4) > -0.35
            return speaking ? 0.25 + 0.75 * abs(sin(time * 9.1) * sin(time * 23.7)) : 0.02
        }
    }

    private(set) var debugOpened: [String] = []

    /// Records the links that would be opened instead of opening a browser.
    func debugCaptureLinks() {
        debugCapturing = true
        links.open = { [weak self] url in self?.debugOpened.append(url.absoluteString) }
    }

    /// Where on the window the character at `index` is drawn.
    /// - Parameter lift: how far above the middle of its line, in line heights.
    func debugPoint(ofCharacter index: Int, lift: CGFloat = 0) -> NSPoint? {
        guard let layout = textView.layoutManager, let container = textView.textContainer else { return nil }
        let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: index, length: 1), actualCharacterRange: nil)
        let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
        let origin = textView.textContainerOrigin
        return textView.convert(NSPoint(x: rect.midX + origin.x, y: rect.midY + origin.y - lift * rect.height), to: nil)
    }

    func debugMicrophone(_ sound: URL) {
        voice.debugSound = sound
    }

    func debugToggleFindCase() {
        findBar.debugToggleCase()
    }

    func debugState() -> [String: Any] {
        [
            "visible": panel.isVisible,
            "key": panel.isKeyWindow,
            "editorFocused": panel.firstResponder === textView,
            "searching": isSearching,
            "shortcuts": shortcuts.debugState(),
            "count": notes.count,
            "bumps": debugBumps,
            "menus": debugMenus,
            "index": index,
            "currentID": currentID ?? "",
            "text": textView.string,
            "counter": counter.stringValue,
            "unsaved": unsaved.count,
            "canUndo": textView.undoManager?.canUndo ?? false,
            "selection": NSStringFromRange(textView.selectedRange()),
            "frame": NSStringFromRect(panel.frame),
            "level": panel.level.rawValue,
            "textWidth": textView.frame.width,
            "noteWidth": scrollView.contentSize.width,
            "hidesOnFocusLoss": Prefs.hidesOnFocusLoss,
            "pinShown": !pinButton.isHidden,
            "pinAlpha": pinButton.alphaValue,
            "pinMoving": pinButton.layer?.animation(forKey: Self.pinMotion) != nil,
            "recordX": recordButton.frame.minX,
            "order": notes.map { Format.title($0, limit: 12) },
            "findBar": findBar.debugState(),
            "links": links.debugState(),
            "rules": layout?.debugRules() ?? [],
            "layout": layout == nil ? "usual" : "note",
            "opened": debugOpened,
            "autoPaste": isAutoPasting,
            "recording": isRecording,
            "recordingBand": recordingBand.debugText,
            "meterBars": levelMeter.debugBars,
            "problems": debugProblems,
            "undoLevel": textView.undoManager?.groupingLevel ?? -1,
            "added": autoPaste?.added ?? 0,
            "textKit1": textView.textLayoutManager == nil,
            "lines": textView.layoutManager.map { layout -> Int in
                var count = 0, glyph = 0
                let total = layout.numberOfGlyphs
                while glyph < total {
                    var range = NSRange()
                    layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &range)
                    glyph = NSMaxRange(range)
                    count += 1
                }
                return count
            } ?? 0,
        ]
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
