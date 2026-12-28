import AVFoundation
import AppKit
import Carbon.HIToolbox
import NoteSticksCore
import ServiceManagement

/// Buttons that Tab reaches. macOS leaves buttons out of the Tab order unless
/// "Keyboard navigation" is on in System Settings; Settings is small enough to
/// be used from the keyboard without asking for that.
class KeyButton: NSButton {
    override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
}

final class KeyPopUpButton: NSPopUpButton {
    override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
}

/// A button that records a shortcut: click it, or press Space on it, and press the combination.
final class HotKeyRecorder: KeyButton {
    var combo: HotKeyCombo? {
        didSet { refreshTitle() }
    }

    /// Called with the new combination, or nil when it was cleared.
    var onChange: ((HotKeyCombo?) -> Void)?
    /// The global shortcut has to be off while recording, or pressing the
    /// current one would fire it instead of being recorded.
    var onRecordingChange: ((Bool) -> Void)?

    private(set) var isRecording = false
    private var monitor: Any?

    convenience init() {
        self.init(frame: .zero)
        bezelStyle = .rounded
        target = self
        action = #selector(clicked)
        refreshTitle()
    }

    private func refreshTitle() {
        title = isRecording ? "Press the shortcut…" : (combo?.displayString ?? "Record Shortcut")
    }

    @objc private func clicked() {
        if isRecording { stopRecording() } else { startRecording() }
    }

    func startRecording() {
        guard !isRecording else { return }
        isRecording = true
        onRecordingChange?(true)
        refreshTitle()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self, self.isRecording else { return event }
            return self.record(event)
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        isRecording = false
        onRecordingChange?(false)
        refreshTitle()
    }

    private func record(_ event: NSEvent) -> NSEvent? {
        let modifiers = event.modifierFlags.intersection(HotKeyCombo.allModifiers)
        if event.type == .flagsChanged {
            title = modifiers.isEmpty ? "Press the shortcut…" : HotKeyCombo.symbols(modifiers) + "…"
            return event
        }
        let code = Int(event.keyCode)
        if modifiers.isEmpty, code == kVK_Escape {
            stopRecording()
            return nil
        }
        if modifiers.isEmpty, code == kVK_Delete || code == kVK_ForwardDelete {
            stopRecording()
            combo = nil
            onChange?(nil)
            return nil
        }
        let candidate = HotKeyCombo(keyCode: UInt32(code), modifiers: modifiers)
        guard candidate.isUsable else {
            NSSound.beep()
            return nil
        }
        stopRecording()
        combo = candidate
        onChange?(candidate)
        return nil
    }
}

/// Esc closes Settings, wherever the keyboard is in it, and ⌘1, ⌘2… open its
/// sections. (While a shortcut is being recorded keys do not get this far:
/// they are the shortcut, and Esc cancels the recording.)
final class SettingsWindow: NSWindow {
    /// ⌘ with a digit was pressed.
    var onNumber: ((Int) -> Void)?

    override func sendEvent(_ event: NSEvent) {
        let modifiers = event.modifierFlags.intersection(HotKeyCombo.allModifiers)
        if event.type == .keyDown, Int(event.keyCode) == kVK_Escape, modifiers.isEmpty {
            performClose(nil)
            return
        }
        if event.type == .keyDown, modifiers == .command, let number = Int(event.charactersIgnoringModifiers ?? "") {
            onNumber?(number)
            return
        }
        super.sendEvent(event)
    }
}

/// The sections of Settings, one behind each button of its toolbar.
private final class SettingsSections: NSTabViewController {
    var onSelect: (() -> Void)?

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        onSelect?()
    }
}

final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    enum Section: String, CaseIterable {
        case general, voice, storage

        var title: String {
            switch self {
            case .general: return "General"
            case .voice: return "Voice Notes"
            case .storage: return "Storage"
            }
        }

        var symbol: String {
            switch self {
            case .general: return "gearshape"
            case .voice: return "mic"
            case .storage: return "externaldrive"
            }
        }
    }

    /// Applies a new shortcut. Returns false when the system refused it.
    var onHotKeyChange: ((HotKeyAction, HotKeyCombo?) -> Bool)?
    var onRecordingChange: ((Bool) -> Void)?
    var onRevealData: (() -> Void)?
    /// The second backup folder was chosen or removed.
    var onMirrorChange: (() -> Void)?
    /// When the newest local backup was taken.
    var newestBackup: (() -> Date?)?

    /// The button for the shortcut that shows the note, in General, and for
    /// the one that records, in Voice Notes.
    private let recorder = HotKeyRecorder()
    private let voiceRecorder = HotKeyRecorder()
    private var recorders: [(action: HotKeyAction, button: HotKeyRecorder)] {
        [(.toggle, recorder), (.record, voiceRecorder)]
    }
    private let status = NSTextField(wrappingLabelWithString: "")
    private let voiceStatus = NSTextField(wrappingLabelWithString: "")
    private let login = KeyButton(checkboxWithTitle: "Open NoteSticks at login", target: nil, action: nil)
    private let hideOnBlur = KeyButton(checkboxWithTitle: "Hide the note when it loses focus", target: nil, action: nil)
    private let emptyNote = KeyButton(checkboxWithTitle: "Always open on an empty note", target: nil, action: nil)
    private let symbols = KeyButton(checkboxWithTitle: "Turn -> into → as you type", target: nil, action: nil)
    private let mirrorPath = NSTextField(wrappingLabelWithString: "")
    private let mirrorState = NSTextField(wrappingLabelWithString: "")
    private let removeMirror = KeyButton(title: "Remove", target: nil, action: nil)
    private let keyField = NSSecureTextField()
    private let saveKey = KeyButton(title: "Save", target: nil, action: nil)
    private let removeKey = KeyButton(title: "Remove", target: nil, action: nil)
    private let keyState = NSTextField(wrappingLabelWithString: "")
    private let microphones = KeyPopUpButton()
    private let sections = SettingsSections()

    private static let width: CGFloat = 460

    private var runsFromBundle: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    init(dataDirectory: URL) {
        let window = SettingsWindow(
            contentRect: NSRect(x: 0, y: 0, width: Self.width, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "NoteSticks Settings"
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        window.level = .modalPanel  // above the note, which floats
        // Each section has its own controls for Tab to go through.
        window.autorecalculatesKeyViewLoop = true
        super.init(window: window)
        window.delegate = self
        window.onNumber = { [weak self] number in
            if let section = Section.allCases[safe: number - 1] { self?.select(section) }
        }
        build(dataDirectory: dataDirectory)
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    private func build(dataDirectory: URL) {
        recorder.setAccessibilityLabel("Shortcut to show or hide the note")
        voiceRecorder.setAccessibilityLabel("Shortcut to record a voice note")
        for (action, button) in recorders {
            button.combo = Prefs.hotKey(action)
            button.onChange = { [weak self] combo in self?.apply(combo, to: action) }
            button.onRecordingChange = { [weak self] recording in self?.onRecordingChange?(recording) }
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
        }

        let shortcutRow = row("Show / hide the note:", recorder)
        let voiceShortcutRow = row("Record from any app:", voiceRecorder)
        let how = "Click the button, or press Space on it, and press the combination. Esc cancels; ⌫ removes the shortcut."
        let hint = secondary(how)
        let voiceShortcutHint = secondary(
            how + "\nIt shows the note and starts recording. Pressed again, with the note on screen, it stops and transcribes."
        )
        for label in [status, voiceStatus] {
            label.font = .systemFont(ofSize: 12)
            label.isSelectable = false
        }

        login.target = self
        login.action = #selector(toggleLogin)
        login.isEnabled = runsFromBundle
        login.state = runsFromBundle && SMAppService.mainApp.status == .enabled ? .on : .off

        hideOnBlur.target = self
        hideOnBlur.action = #selector(toggleHideOnBlur)
        hideOnBlur.state = Prefs.hidesOnFocusLoss ? .on : .off
        let hideHint = secondary("Off: the note stays on top of every app until you hide it, and shows a pin. ⌘P on the note switches this.")
        NotificationCenter.default.addObserver(self, selector: #selector(focusOptionChanged), name: .focusOptionChanged, object: nil)

        emptyNote.target = self
        emptyNote.action = #selector(toggleEmptyNote)
        emptyNote.state = Prefs.opensOnEmptyNote ? .on : .off
        let emptyHint = secondary("Off: the note comes back as you left it. On: it comes back empty, and ⌘← goes to your other notes.")

        symbols.target = self
        symbols.action = #selector(toggleSymbols)
        symbols.state = Prefs.convertsSymbols ? .on : .off
        let others = Symbols.table.dropFirst().map { "\($0.typed) \($0.symbol)" }.joined(separator: "   ")
        let symbolsHint = secondary("Also:   \(others)\n⌘Z right after one gives back what you typed. Pasted text is left as it is.")

        let dataTitle = NSTextField(labelWithString: "Your notes are stored in:")
        let path = secondary((dataDirectory.path as NSString).abbreviatingWithTildeInPath)
        path.isSelectable = true
        path.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        let dataHint = secondary(
            "Outside the app: updating or deleting it leaves them alone. A backup is kept for every day with changes."
        )
        let reveal = KeyButton(title: "Show in Finder", target: self, action: #selector(revealData))

        let mirrorTitle = NSTextField(labelWithString: "Second copy, off this disk:")
        mirrorPath.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        mirrorPath.textColor = .secondaryLabelColor
        mirrorPath.isSelectable = true
        mirrorState.font = .systemFont(ofSize: 12)
        mirrorState.isSelectable = false
        let mirrorHint = secondary(
            "A folder on another disk or on a server. Every backup is also copied there whenever the folder is available."
        )
        let choose = KeyButton(title: "Choose Folder…", target: self, action: #selector(chooseMirror))
        removeMirror.target = self
        removeMirror.action = #selector(clearMirror)
        let mirrorButtons = NSStackView(views: [choose, removeMirror])
        mirrorButtons.spacing = 8

        let voiceTitle = NSTextField(labelWithString: "AssemblyAI API key, to turn recordings into text:")
        keyField.placeholderString = "Paste your AssemblyAI API key"
        keyField.target = self
        keyField.action = #selector(storeKey)
        keyField.setAccessibilityLabel("AssemblyAI API key")
        keyField.widthAnchor.constraint(equalToConstant: 240).isActive = true
        saveKey.target = self
        saveKey.action = #selector(storeKey)
        removeKey.target = self
        removeKey.action = #selector(clearKey)
        let keyRow = NSStackView(views: [keyField, saveKey, removeKey])
        keyRow.spacing = 8
        keyState.font = .systemFont(ofSize: 12)
        keyState.isSelectable = false
        microphones.target = self
        microphones.action = #selector(chooseMicrophone)
        microphones.setAccessibilityLabel("Microphone")
        let microphoneRow = row("Microphone:", microphones)
        let voiceHint = secondary(
            "On the note, ⌘R starts and stops a recording. Its text becomes a new note. "
                + "The audio stays on this Mac. "
                + "It is sent to AssemblyAI only to be transcribed, and their copy is deleted once the text arrives."
        )

        let views: [Section: NSView] = [
            .general: section(
                [shortcutRow, hint, status, separator(), login, hideOnBlur, hideHint, emptyNote, emptyHint, symbols, symbolsHint],
                gaps: [(shortcutRow, 4), (hideOnBlur, 2), (emptyNote, 2), (symbols, 2)]
            ),
            .voice: section(
                [
                    voiceShortcutRow, voiceShortcutHint, voiceStatus, separator(),
                    voiceTitle, keyRow, keyState, separator(), microphoneRow, separator(), voiceHint,
                ],
                gaps: [(voiceShortcutRow, 4), (voiceTitle, 4), (keyRow, 4)]
            ),
            .storage: section(
                [dataTitle, path, dataHint, reveal, separator(), mirrorTitle, mirrorPath, mirrorState, mirrorHint, mirrorButtons],
                gaps: [(dataTitle, 2), (path, 4), (mirrorTitle, 2), (mirrorPath, 4)]
            ),
        ]
        sections.tabStyle = .toolbar
        sections.transitionOptions = []
        for section in Section.allCases {
            let controller = NSViewController()
            controller.view = views[section] ?? NSView()
            controller.title = section.title  // also the window's title while it is on show
            let item = NSTabViewItem(viewController: controller)
            item.label = section.title
            item.toolTip = "\(section.title) (⌘\(sections.tabViewItems.count + 1))"
            item.image = NSImage(systemSymbolName: section.symbol, accessibilityDescription: nil)
            sections.addTabViewItem(item)
        }
        window?.contentViewController = sections
        sections.onSelect = { [weak self] in self?.sectionChanged() }
        refreshMirror()
        refreshKey()
        refreshMicrophones()
        refreshStatus()
        fit(animated: false)
    }

    /// A control with its name in front.
    private func row(_ name: String, _ control: NSView) -> NSView {
        let row = NSStackView(views: [NSTextField(labelWithString: name), control])
        row.spacing = 10
        return row
    }

    /// One section: its rows from top to bottom.
    /// - Parameter gaps: the space after a row, where it is not the usual one.
    private func section(_ rows: [NSView], gaps: [(after: NSView, space: CGFloat)]) -> NSView {
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        for gap in gaps { stack.setCustomSpacing(gap.space, after: gap.after) }
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 22, bottom: 20, right: 22)
        stack.setHuggingPriority(.defaultHigh, for: .vertical)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(stack)
        // Weak: it says how tall the section is, without fighting the window
        // while that is still as tall as the section shown before.
        let bottom = stack.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        bottom.priority = NSLayoutConstraint.Priority(100)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bottom,
            content.widthAnchor.constraint(equalToConstant: Self.width),
        ])
        for view in rows where view is NSBox || view is NSTextField {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -44).isActive = true
        }
        return content
    }

    private var shown: Section {
        Section.allCases[safe: sections.selectedTabViewItemIndex] ?? .general
    }

    private func select(_ section: Section) {
        sections.selectedTabViewItemIndex = Section.allCases.firstIndex(of: section) ?? 0
    }

    private func sectionChanged() {
        stopRecordingShortcuts()  // the button is in the section that was left
        fit(animated: true)
    }

    /// Makes the window as tall as the section on show, keeping its top where it is.
    private func fit(animated: Bool) {
        guard let window, let section = sections.tabView.selectedTabViewItem?.view else { return }
        let content = NSRect(x: 0, y: 0, width: Self.width, height: section.fittingSize.height)
        var frame = window.frameRect(forContentRect: content)
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        guard frame != window.frame else { return }
        window.setFrame(frame, display: true, animate: animated && window.isVisible)
    }

    private func secondary(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        label.isSelectable = false
        return label
    }

    private func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }

    /// - Parameter section: the one to open on; nil for the one last looked at.
    func present(_ section: Section? = nil) {
        refreshMirror()
        refreshKey()
        refreshMicrophones()
        // Without a shortcut the note cannot be called up: that comes first.
        if let section = section ?? (recorder.combo == nil ? .general : nil) { select(section) }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        if section == .voice, Prefs.assemblyAIKeyEnding == nil {
            window?.makeFirstResponder(keyField)
        } else if shown == .general, recorder.combo == nil {
            // Nothing recorded yet: go straight to recording, it is why you are here.
            recorder.startRecording()
        }
    }

    // MARK: - Test hooks

    func debugSelect(_ name: String) {
        if let section = Section(rawValue: name) { select(section) }
    }

    /// On screen as far as macOS is concerned, but unseen and out of the way
    /// of whoever is using the Mac.
    func debugShowUnseen() {
        window?.alphaValue = 0
        window?.ignoresMouseEvents = true
        window?.orderFrontRegardless()
    }

    func debugRecordShortcut(for action: HotKeyAction) {
        select(action == .record ? .voice : .general)
        recorders.first { $0.action == action }?.button.startRecording()
    }

    /// Esc the way the keyboard sends it ("app": through the application,
    /// where a shortcut being recorded sees it first) or straight to the window.
    func debugEscape(through route: String) {
        guard let window, let event = DebugKeys.event("esc", window: window) else { return }
        if route == "app" { NSApp.sendEvent(event) } else { window.sendEvent(event) }
    }

    /// A key press, straight to the window: "tab", "shift+tab", "space", "cmd+2"…
    func debugKey(_ spec: String) {
        guard let window, let event = DebugKeys.event(spec, window: window) else { return }
        // A shortcut being recorded takes its keys from the application, before the window.
        if recorders.contains(where: \.button.isRecording) { NSApp.sendEvent(event) } else { window.sendEvent(event) }
    }

    /// What has the keyboard in Settings, by the name on it.
    private var debugFocus: String {
        switch window?.firstResponder {
        case let button as NSPopUpButton: return "popup: \(button.accessibilityLabel() ?? "")"
        case let button as NSButton: return button.title
        case let text as NSTextView: return "field: \((text.delegate as? NSView)?.accessibilityLabel() ?? "")"
        case let field as NSTextField: return "text: \(field.stringValue.prefix(24))"
        case is NSWindow: return "window"
        case let other: return other.map { String(describing: type(of: $0)) } ?? "nothing"
        }
    }

    func debugState() -> [String: Any] {
        [
            "focus": debugFocus,
            "login": login.state == .on,
            "hideOnBlur": hideOnBlur.state == .on,
            "emptyNote": emptyNote.state == .on,
            "symbols": symbols.state == .on,
            "open": window?.isVisible ?? false,
            "section": shown.rawValue,
            "title": window?.title ?? "",
            "toolbarItems": window?.toolbar?.items.map(\.label) ?? [],
            "windowHeight": window?.frame.height ?? 0,
            "contentHeight": window?.contentLayoutRect.height ?? 0,
            "sectionHeight": sections.tabView.selectedTabViewItem?.view?.fittingSize.height ?? 0,
            "recordingShortcut": recorder.isRecording,
            "recordingVoiceShortcut": voiceRecorder.isRecording,
            "shortcutButtons": recorders.map(\.button.title),
            "shortcutStatus": status.stringValue,
            "voiceShortcutStatus": voiceStatus.stringValue,
        ]
    }

    private func stopRecordingShortcuts() {
        for (_, button) in recorders { button.stopRecording() }
    }

    private func apply(_ combo: HotKeyCombo?, to action: HotKeyAction) {
        var problem: String?
        if let combo, HotKeyAction.allCases.contains(where: { $0 != action && Prefs.hotKey($0) == combo }) {
            let taken = action == .record ? "shows and hides the note" : "records a voice note"
            problem = "\(combo.displayString) already \(taken). Try another combination."
        } else if onHotKeyChange?(action, combo) ?? true {
            Prefs.setHotKey(combo, for: action)
        } else if let combo {
            problem = "macOS did not accept \(combo.displayString). Try another combination."
        }
        // When it was refused, the one from before is still the one that works.
        for (action, button) in recorders { button.combo = Prefs.hotKey(action) }
        refreshStatus()
        if let problem {
            let label = action == .record ? voiceStatus : status
            label.stringValue = problem
            label.textColor = .systemRed
            fit(animated: false)
        }
    }

    private func refreshStatus() {
        if let combo = recorder.combo {
            status.stringValue = "Ready: \(combo.displayString) shows and hides the note from any app."
            status.textColor = .secondaryLabelColor
        } else {
            status.stringValue = "No shortcut to show the note: it opens from the menu bar icon."
            status.textColor = .systemOrange
        }
        // Not a warning when there is none: recording works without it.
        voiceStatus.stringValue = voiceRecorder.combo.map { "Ready: \($0.displayString) records from any app." }
            ?? "No shortcut yet: recordings start from the note or the menu bar icon."
        voiceStatus.textColor = .secondaryLabelColor
        fit(animated: false)
    }

    @objc private func toggleLogin() {
        do {
            if login.state == .on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            login.state = SMAppService.mainApp.status == .enabled ? .on : .off
            let alert = NSAlert()
            alert.messageText = "Could not change the login setting"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    @objc private func focusOptionChanged() {
        hideOnBlur.state = Prefs.hidesOnFocusLoss ? .on : .off
    }

    @objc private func toggleHideOnBlur() {
        Prefs.hidesOnFocusLoss = hideOnBlur.state == .on
    }

    @objc private func toggleEmptyNote() {
        Prefs.opensOnEmptyNote = emptyNote.state == .on
    }

    @objc private func toggleSymbols() {
        Prefs.convertsSymbols = symbols.state == .on
    }

    @objc private func revealData() {
        onRevealData?()
    }

    // MARK: - Voice notes

    /// - Parameters:
    ///   - note: something to say instead of the usual line.
    private func refreshKey(_ note: String? = nil, problem: Bool = false) {
        let ending = Prefs.assemblyAIKeyEnding
        removeKey.isEnabled = ending != nil
        if let note {
            keyState.stringValue = note
            keyState.textColor = problem ? .systemRed : .secondaryLabelColor
        } else if let ending {
            keyState.stringValue = "A key is stored in your keychain, ending in \(ending)."
            keyState.textColor = .secondaryLabelColor
        } else {
            keyState.stringValue = "No key yet. You get one at assemblyai.com, under API Keys."
            keyState.textColor = .systemOrange
        }
        fit(animated: false)
    }

    @objc private func storeKey() {
        let key = keyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        saveKey.isEnabled = false
        refreshKey("Checking the key with AssemblyAI…")
        Task { [weak self] in
            var rejected = false
            var unchecked: String?
            do {
                try await Transcriber.client(key: key).checkKey()
            } catch AssemblyAI.Failure.keyRejected {
                rejected = true
            } catch {
                unchecked = error.localizedDescription
            }
            await MainActor.run { [weak self] in
                self?.finishStoringKey(key, rejected: rejected, unchecked: unchecked)
            }
        }
    }

    private func finishStoringKey(_ key: String, rejected: Bool, unchecked: String?) {
        saveKey.isEnabled = true
        guard !rejected else {
            refreshKey("AssemblyAI does not accept this key. Nothing was stored.", problem: true)
            return
        }
        do {
            try Transcriber.saveKey(key)
        } catch {
            refreshKey("The key could not be stored in the keychain: \(error.localizedDescription)", problem: true)
            return
        }
        keyField.stringValue = ""
        let ending = String(key.suffix(4))
        if let unchecked {
            refreshKey("Stored, ending in \(ending). It could not be checked: \(unchecked)")
        } else {
            refreshKey("Stored in your keychain, ending in \(ending). AssemblyAI accepts it.")
        }
    }

    @objc private func clearKey() {
        do {
            try Transcriber.saveKey(nil)
            refreshKey()
        } catch {
            refreshKey("The key could not be removed: \(error.localizedDescription)", problem: true)
        }
    }

    /// The list is read again each time: microphones come and go.
    private func refreshMicrophones() {
        let menu = NSMenu()
        let usual = AVCaptureDevice.default(for: .audio)?.localizedName
        menu.addItem(NSMenuItem(title: usual.map { "The Mac's current one (\($0))" } ?? "The Mac's current one", action: nil, keyEquivalent: ""))
        menu.addItem(.separator())
        var chosen: NSMenuItem?
        for device in Recorder.microphones() {
            let entry = NSMenuItem(title: device.localizedName, action: nil, keyEquivalent: "")
            entry.representedObject = device.uniqueID
            menu.addItem(entry)
            if device.uniqueID == Prefs.microphoneID { chosen = entry }
        }
        if chosen == nil, let id = Prefs.microphoneID {
            // Unplugged: it stays chosen, and the Mac's own is used meanwhile.
            let entry = NSMenuItem(title: "The one you chose (not connected)", action: nil, keyEquivalent: "")
            entry.representedObject = id
            menu.addItem(entry)
            chosen = entry
        }
        microphones.menu = menu
        microphones.select(chosen ?? menu.items.first)
    }

    @objc private func chooseMicrophone() {
        Prefs.microphoneID = microphones.selectedItem?.representedObject as? String
    }

    func refreshMirror() {
        mirrorPath.stringValue = Prefs.mirrorFolder ?? "Not set"
        removeMirror.isEnabled = Prefs.mirrorFolder != nil
        if let state = Prefs.mirrorStatus(newestBackup: newestBackup?()) {
            mirrorState.stringValue = state.text
            mirrorState.textColor = state.isProblem ? .systemOrange : .secondaryLabelColor
        } else {
            mirrorState.stringValue = "Without it, the notes and their backups depend on a single disk."
            mirrorState.textColor = .systemOrange
        }
        fit(animated: false)
    }

    @objc private func chooseMirror() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose a folder used only for NoteSticks backups."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        Prefs.mirrorFolder = folder.path
        Prefs.mirrorVolume = BackupMirror.volume(of: folder)
        Prefs.mirrorLastSuccess = nil
        Prefs.mirrorLastError = nil
        refreshMirror()
        onMirrorChange?()
    }

    @objc private func clearMirror() {
        Prefs.mirrorFolder = nil
        Prefs.mirrorVolume = nil
        Prefs.mirrorLastSuccess = nil
        Prefs.mirrorLastError = nil
        refreshMirror()
    }

    func windowDidResignKey(_ notification: Notification) {
        stopRecordingShortcuts()
    }

    func windowWillClose(_ notification: Notification) {
        stopRecordingShortcuts()
    }
}
