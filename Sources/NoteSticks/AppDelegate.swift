import AppKit
import NoteSticksCore
import UniformTypeIdentifiers

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let store: NoteStore
    private let initialCommand: String?
    private var controller: PanelController!
    private var statusItem: NSStatusItem!
    private var settings: SettingsWindowController?
    private var backupTimer: Timer?
    private let mirrorQueue = DispatchQueue(label: "notesticks.mirror", qos: .utility)
    private var mirroring = false
    private var signalSources: [DispatchSourceSignal] = []
    private let debugging = ProcessInfo.processInfo.environment["NOTESTICKS_DEBUG"] == "1"
    private static let debugPasteboard = NSPasteboard(name: NSPasteboard.Name("app.notesticks.debug"))

    init(store: NoteStore, initialCommand: String?) {
        self.store = store
        self.initialCommand = initialCommand
    }

    // MARK: - Life cycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMainMenu()

        // Test runs get a clipboard of their own, so they never touch the real one.
        controller = PanelController(store: store, pasteboard: debugging ? Self.debugPasteboard : .general)
        if debugging { controller.debugCaptureLinks() }
        // The menu bar shows it too: the note may be hidden while it records or collects.
        controller.onActivityChange = { [weak self] in self?.refreshStatusIcon() }
        controller.onOpenSettings = { [weak self] section in
            self?.makeSettings()
            self?.settings?.present(section)
        }
        controller.makeMenu = { [weak self] in
            let menu = NSMenu()
            self?.populate(menu)
            return menu
        }

        let firstRun = (try? store.meta("welcomed")) == nil
        if firstRun { writeWelcomeNote() }
        controller.start()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "note.text", accessibilityDescription: "NoteSticks")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        HotKeyCenter.shared.onPress = { [weak self] action in
            switch action {
            case .toggle: self?.controller.toggle()
            case .record: self?.controller.recordFromAnywhere()
            }
        }
        HotKeyCenter.shared.registerSaved()

        IPC.observe(directory: store.directory) { [weak self] command, argument in
            self?.handle(command, argument)
        }
        installSignalHandlers()
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willPowerOffNotification, NSWorkspace.sessionDidResignActiveNotification] {
            workspace.addObserver(self, selector: #selector(flushNow), name: name, object: nil)
        }
        workspace.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        workspace.addObserver(self, selector: #selector(syncMirror), name: NSWorkspace.didMountNotification, object: nil)
        scheduleBackups()

        if let recovery = store.recovery { explain(recovery) }
        controller.takeUpPendingRecordings()

        switch initialCommand {
        case "new":
            controller.show()
            controller.newNote()
        case nil where launchedAtLogin:
            break  // started with the Mac: stay out of the way until called
        default:
            // A quiet test run stays off screen and never takes the keyboard.
            if !(debugging && ProcessInfo.processInfo.environment["NOTESTICKS_DEBUG_QUIET"] == "1") { controller.callUp() }
        }
        // No shortcut yet: the app is not usable the way it is meant to be until one is set.
        if Prefs.hotKey(.toggle) == nil && !launchedAtLogin && !debugging { openSettings() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Opening the app again from Finder or Spotlight while it runs.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        controller.callUp()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.finishRecording()
        controller.flush()
        store.close()
    }

    private var launchedAtLogin: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == kAEOpenApplication else { return false }
        return event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    /// `kill`, logout and Ctrl-C end the process without `applicationWillTerminate`
    /// unless they are routed through a normal quit.
    private func installSignalHandlers() {
        for number in [SIGTERM, SIGINT, SIGHUP] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signalSources.append(source)
        }
    }

    private func refreshStatusIcon() {
        guard let button = statusItem?.button else { return }
        let (symbol, label) = controller.isRecording ? ("record.circle.fill", "NoteSticks, recording")
            : controller.isAutoPasting ? ("doc.on.clipboard.fill", "NoteSticks, AutoPaste on")
            : ("note.text", "NoteSticks")
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        button.contentTintColor = controller.isRecording ? .systemRed : nil
    }

    @objc private func flushNow() {
        controller.flush()
    }

    @objc private func willSleep() { controller.finishBeforeSleep() }
    @objc private func didWake() { controller.wokeUp() }

    private func scheduleBackups() {
        let run = { [store, weak self] in
            DispatchQueue.global(qos: .utility).async {
                do {
                    try store.backupIfNeeded()
                } catch {
                    NSLog("NoteSticks: backup failed: \(error)")
                }
                DispatchQueue.main.async { self?.syncMirror() }
            }
        }
        run()
        let timer = Timer(timeInterval: 3 * 3600, repeats: true) { _ in run() }
        RunLoop.main.add(timer, forMode: .common)
        backupTimer = timer
    }

    /// Brings the second backup folder up to date. Runs on its own queue: a
    /// share on a server that stopped answering can block for minutes, and
    /// nothing else may wait on it.
    @objc private func syncMirror() {
        guard let folder = Prefs.mirrorFolder, !mirroring else { return }
        mirroring = true
        let volume = Prefs.mirrorVolume
        let backups = store.backups()
        let keep = store.maxBackups
        mirrorQueue.async { [weak self] in
            let outcome = Result {
                try BackupMirror.sync(backups: backups, to: URL(fileURLWithPath: folder, isDirectory: true), expectedVolume: volume, keep: keep)
            }
            DispatchQueue.main.async {
                self?.mirroring = false
                switch outcome {
                case .success:
                    Prefs.mirrorLastSuccess = Date()
                    Prefs.mirrorLastError = nil
                case .failure(let error):
                    Prefs.mirrorLastError = error.localizedDescription
                }
                self?.settings?.refreshMirror()
            }
        }
    }

    private func writeWelcomeNote() {
        let text = """
            NoteSticks

            ⌘N   new note
            ⌘← ⌘→   previous / next note
            ⌘F   search all notes
            ⌘D   move to trash
            Esc   hide

            Saved as you type.
            Nothing is ever really deleted: the trash and the history are in the ··· menu
            """
        do {
            let note = try store.createNote(content: text)
            try store.setMeta("current_note", note.id)
            try store.setMeta("welcomed", "1")
        } catch {
            NSLog("NoteSticks: could not write the welcome note: \(error)")
        }
    }

    private func explain(_ recovery: NoteStore.Recovery) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "The notes file was damaged"
        switch recovery {
        case .restoredFromBackup(let backup, let damaged):
            let when = NoteStore.date(ofBackup: backup).map { Format.moment($0) } ?? backup.lastPathComponent
            alert.informativeText = """
                The backup from \(when) was restored. Anything written after that backup may be missing.

                The damaged file was not deleted. It is at:
                \(damaged.path)
                """
        case .startedEmpty(let damaged):
            alert.informativeText = """
                There was no backup to restore, so NoteSticks starts empty.

                The damaged file was not deleted. It is at:
                \(damaged.path)
                """
        }
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    // MARK: - Commands from the command line

    private func handle(_ command: String, _ argument: String) {
        switch command {
        case "toggle": controller.toggle()
        case "show": controller.callUp()
        case "hide": controller.hide()
        case "new":
            controller.show()
            controller.newNote()
        case "reload": controller.reload()
        case "flush": controller.flush()
        case "quit": NSApp.terminate(nil)
        default:
            if debugging { handleDebug(command, argument) }
        }
    }

    // MARK: - Menus

    /// Not shown (the app has no menu bar of its own), but it is what makes
    /// ⌘C, ⌘V, ⌘Z, ⌘A and ⌘Q work in the note.
    private func buildMainMenu() {
        let main = NSMenu()

        let app = NSMenu()
        app.addItem(item("Settings…", #selector(openSettings), key: ","))
        app.addItem(.separator())
        app.addItem(NSMenuItem(title: "Quit NoteSticks", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        main.addItem(submenu(app, title: "NoteSticks"))

        let file = NSMenu(title: "File")
        file.addItem(NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        main.addItem(submenu(file, title: "File"))

        let edit = NSMenu(title: "Edit")
        edit.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        edit.addItem(NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z"))
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        main.addItem(submenu(edit, title: "Edit"))

        NSApp.mainMenu = main
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        populate(menu)
    }

    /// The menu behind the menu bar icon and behind the ··· button of the note.
    private func populate(_ menu: NSMenu) {
        let toggle = item("Show / Hide Note", #selector(togglePanel))
        if let combo = Prefs.hotKey(.toggle), let key = combo.menuKeyEquivalent {
            toggle.keyEquivalent = key
            toggle.keyEquivalentModifierMask = combo.modifiers
        }
        menu.addItem(toggle)
        menu.addItem(item("New Note", #selector(newNote), key: "n"))
        menu.addItem(item("Previous Note", #selector(previousNote), key: Self.leftArrow))
        menu.addItem(item("Next Note", #selector(nextNote), key: Self.rightArrow))
        menu.addItem(item("Search Notes…", #selector(searchNotes), key: "f"))
        menu.addItem(item("Find and Replace…", #selector(findInNote), key: "f", [.command, .shift]))
        menu.addItem(item(controller.isRecording ? "Stop Recording and Transcribe" : "Record a Voice Note", #selector(toggleRecording), key: "r"))
        menu.addItem(item("Transcribe Audio File…", #selector(transcribeFile)))
        let autoPaste = item("AutoPaste: Add What You Copy", #selector(toggleAutoPaste))
        autoPaste.state = controller.isAutoPasting ? .on : .off
        menu.addItem(autoPaste)
        menu.addItem(item("Move to Trash", #selector(trashNote), key: "d"))
        menu.addItem(.separator())
        let hides = item("Hide When It Loses Focus", #selector(togglePin), key: "p")
        hides.state = Prefs.hidesOnFocusLoss ? .on : .off
        menu.addItem(hides)
        let fullLinks = item("Show Full Links", #selector(toggleFullLinks), key: "l", [.command, .shift])
        fullLinks.state = Prefs.showsFullLinks ? .on : .off
        menu.addItem(fullLinks)
        menu.addItem(.separator())
        menu.addItem(submenu(historyMenu(), title: "History of This Note"))
        menu.addItem(submenu(trashMenu(), title: "Trash"))
        menu.addItem(.separator())
        menu.addItem(item("Show Shortcuts", #selector(showShortcuts)))
        menu.addItem(item("Settings…", #selector(openSettings), key: ","))
        menu.addItem(item("Show Data Folder", #selector(revealData)))
        menu.addItem(item("Show Recordings", #selector(revealRecordings)))
        if let backup = store.backups().first, let date = NoteStore.date(ofBackup: backup) {
            menu.addItem(info("Last backup: \(Format.moment(date))"))
        }
        if let mirror = Prefs.mirrorStatus(newestBackup: newestBackupDate) {
            menu.addItem(info((mirror.isProblem ? "⚠ " : "") + mirror.text))
        }
        menu.addItem(.separator())
        menu.addItem(item("Quit NoteSticks", #selector(quit), key: "q"))
    }

    private func historyMenu() -> NSMenu {
        let menu = NSMenu()
        controller.flush()
        let revisions = controller.currentID.flatMap { try? store.revisions(noteID: $0) } ?? []
        if revisions.isEmpty {
            menu.addItem(info("No earlier versions yet"))
            return menu
        }
        menu.addItem(info("Go back to…"))
        add(revisions.map { revision in
            let entry = item("\(Format.moment(revision.savedAt))  ·  \(Format.title(of: revision.content, limit: 30))", #selector(restoreRevision(_:)))
            entry.representedObject = revision.id
            return entry
        }, to: menu)
        return menu
    }

    /// Adds all the entries, newest first. Past the first 25 they go in a
    /// submenu at the end, so the menu stays short and none is out of reach.
    private func add(_ entries: [NSMenuItem], to menu: NSMenu) {
        let shown = 25
        entries.prefix(shown).forEach(menu.addItem)
        let older = entries.dropFirst(shown)
        guard !older.isEmpty else { return }
        let rest = NSMenu()
        older.forEach(rest.addItem)
        menu.addItem(submenu(rest, title: "Older (\(older.count))"))
    }

    private func trashMenu() -> NSMenu {
        let menu = NSMenu()
        let trashed = (try? store.trashedNotes()) ?? []
        if trashed.isEmpty {
            menu.addItem(info("The trash is empty"))
            return menu
        }
        menu.addItem(info("Restore…"))
        add(trashed.map { note in
            let entry = item(Format.title(note), #selector(restoreTrashed(_:)))
            entry.representedObject = note.id
            return entry
        }, to: menu)
        menu.addItem(.separator())
        menu.addItem(item("Empty Trash…", #selector(emptyTrash)))
        return menu
    }

    private static let leftArrow = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
    private static let rightArrow = String(UnicodeScalar(NSRightArrowFunctionKey)!)

    private func item(_ title: String, _ action: Selector, key: String = "", _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = self
        return item
    }

    private func info(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func submenu(_ menu: NSMenu, title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    // MARK: - Menu actions

    @objc private func togglePanel() { controller.toggle() }

    @objc private func newNote() {
        controller.show()
        controller.newNote()
    }

    @objc private func previousNote() { controller.goPrevious() }
    @objc private func nextNote() { controller.goNext() }

    @objc private func searchNotes() {
        controller.show()
        if !controller.isSearching { controller.toggleSearch() }
    }

    @objc private func trashNote() { controller.trashCurrent() }
    @objc private func togglePin() { controller.togglePin() }
    @objc private func toggleAutoPaste() { controller.toggleAutoPaste() }
    @objc private func toggleRecording() { controller.toggleRecording() }

    @objc private func transcribeFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio, .movie]
        panel.directoryURL = Transcriber.recordingsFolder(in: store.directory)
        panel.prompt = "Transcribe"
        panel.message = "The file is sent to AssemblyAI and its text becomes a new note."
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let file = panel.url else { return }
        controller.transcribe(file: file)
    }

    @objc private func revealRecordings() {
        let folder = Transcriber.recordingsFolder(in: store.directory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }
    @objc private func toggleFullLinks() { controller.toggleFullLinks() }

    @objc private func findInNote() {
        controller.show()
        controller.toggleFind()
    }

    @objc private func showShortcuts() {
        controller.show()
        controller.showShortcuts()
    }

    @objc private func restoreRevision(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? Int64 else { return }
        controller.flush()
        do {
            try store.restoreRevision(id)
            controller.reload()
            controller.show()
        } catch {
            show(error, title: "Could not restore that version")
        }
    }

    @objc private func restoreTrashed(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        do {
            try store.restore(id: id)
            controller.reload(selecting: id)
            controller.show()
        } catch {
            show(error, title: "Could not restore the note")
        }
    }

    @objc private func emptyTrash() {
        let count = ((try? store.trashedNotes()) ?? []).count
        guard count > 0 else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = count == 1 ? "Delete 1 note from the trash?" : "Delete \(count) notes from the trash?"
        alert.informativeText = "They are removed from NoteSticks. A backup is written first, in case you change your mind."
        alert.addButton(withTitle: "Empty Trash").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try store.emptyTrash()
        } catch {
            show(error, title: "Could not empty the trash")
        }
    }

    @objc private func openSettings() {
        makeSettings()
        settings?.present()
    }

    private func makeSettings() {
        if settings == nil {
            let window = SettingsWindowController(dataDirectory: store.directory)
            window.onHotKeyChange = { action, combo in
                if HotKeyCenter.shared.register(combo, for: action) { return true }
                HotKeyCenter.shared.register(Prefs.hotKey(action), for: action)  // keep the previous one working
                return false
            }
            window.onRecordingChange = { recording in
                if recording {
                    HotKeyCenter.shared.unregisterAll()
                } else {
                    HotKeyCenter.shared.registerSaved()
                }
            }
            window.onRevealData = { [weak self] in self?.revealData() }
            window.onMirrorChange = { [weak self] in self?.syncMirror() }
            window.newestBackup = { [weak self] in self?.newestBackupDate }
            settings = window
        }
    }

    private var newestBackupDate: Date? {
        store.backups().first.flatMap(NoteStore.date(ofBackup:))
    }

    @objc private func revealData() {
        NSWorkspace.shared.activateFileViewerSelecting([store.databaseURL])
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func show(_ error: Error, title: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    // MARK: - Test hooks (only with NOTESTICKS_DEBUG=1)

    private var debugPresses: [String] = []
    private var debugPressMonitor: Any?

    /// Types a character in an event of its own, as a key press arrives, but
    /// without the keyboard: undo closes its steps when an event ends.
    private func debugPress(_ character: String) {
        if debugPressMonitor == nil {
            debugPressMonitor = NSEvent.addLocalMonitorForEvents(matching: .applicationDefined) { [weak self] event in
                guard let self, !self.debugPresses.isEmpty else { return event }
                self.controller.debugPress(self.debugPresses.removeFirst())
                return nil
            }
        }
        debugPresses.append(character)
        let event = NSEvent.otherEvent(
            with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0
        )
        if let event { NSApp.postEvent(event, atStart: false) }
    }

    private func handleDebug(_ command: String, _ argument: String) {
        switch command {
        case "debug-type":
            controller.debugType(argument)
        case "debug-press":
            for character in argument { debugPress(String(character)) }
        case "debug-key":
            // Someone using the Mac during a test run takes the keyboard away; take it back.
            if controller.panel.isVisible, !controller.panel.isKeyWindow {
                NSLog("NoteSticks: debug-key \(argument): the note did not have the keyboard")
                controller.panel.makeKey()
            }
            // Posted, not sent: it then travels the same road as a real key press,
            // including the end-of-event bookkeeping that undo depends on.
            if let event = DebugKeys.event(argument, window: controller.panel) { NSApp.postEvent(event, atStart: false) }
        case "debug-shortcut":
            // A shortcut as the note reads it, without taking the keyboard from whoever is using the Mac.
            if let event = DebugKeys.event(argument, window: controller.panel) {
                _ = controller.panel.performKeyEquivalent(with: event)
            }
        case "debug-keydown":
            // A key without a shortcut, to whatever has the keyboard in the note.
            if let event = DebugKeys.event(argument, window: controller.panel) { controller.panel.firstResponder?.keyDown(with: event) }
        case "debug-state":
            var state = controller.debugState()
            state["hotKey"] = Prefs.hotKey(.toggle)?.displayString ?? ""
            state["recordHotKey"] = Prefs.hotKey(.record)?.displayString ?? ""
            state["settings"] = settings?.debugState() ?? [:]
            state["editTargets"] = ["cut:", "copy:", "paste:", "selectAll:", "undo:"]
                .filter { NSApp.target(forAction: Selector($0)) != nil }
            if let data = try? JSONSerialization.data(withJSONObject: state, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: argument), options: .atomic)
            }
        case "debug-snapshot":
            snapshot(controller.panel.contentView, to: argument)
        case "debug-settings":
            // A quiet run has the window unseen, and leaves the keyboard alone.
            if ProcessInfo.processInfo.environment["NOTESTICKS_DEBUG_QUIET"] == "1" {
                makeSettings()
                settings?.debugShowUnseen()
            } else {
                openSettings()
            }
            // With its title and toolbar, when there is somewhere to write it.
            if !argument.isEmpty { snapshot(settings?.window?.contentView?.superview, to: argument) }
        case "debug-section":
            settings?.debugSelect(argument)
        case "debug-settingsesc":
            settings?.debugEscape(through: argument)
        case "debug-recordshortcut":
            // "record" for the one that records; otherwise the one that shows the note.
            settings?.debugRecordShortcut(for: argument == "record" ? .record : .toggle)
        case "debug-settingskey":
            settings?.debugKey(argument)
        case "debug-swipe":
            // "left" or "right": where the two fingers go on a Mac without
            // "natural scrolling", shaped like what a trackpad sends: fingers down, a slow start, the swipe, the lift,
            // and what keeps coming after it. "left passed": the events reach
            // the text only, so the note gets nothing but what the text hands on.
            let words = argument.split(separator: " ")
            let towards: Int32 = words.first == "left" ? 1 : -1
            // Scroll phases: 128 fingers down, 1 began, 2 changed, 4 ended.
            // Momentum phases: 1 begins, 2 goes on, 3 ends.
            let gesture: [(phase: Int64, momentum: Int64, distance: Int32)] = [
                (128, 0, 0), (1, 0, 2), (2, 0, 3), (2, 0, 5), (2, 0, 9), (2, 0, 14), (2, 0, 16), (2, 0, 12),
                (4, 0, 0), (0, 1, 10), (0, 2, 6), (0, 3, 0),
            ]
            for step in gesture {
                guard let scroll = CGEvent(
                    scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                    wheel1: 0, wheel2: step.distance * towards, wheel3: 0
                ) else { continue }
                scroll.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                scroll.setIntegerValueField(.scrollWheelEventScrollPhase, value: step.phase)
                scroll.setIntegerValueField(.scrollWheelEventMomentumPhase, value: step.momentum)
                scroll.timestamp = CGEventTimestamp(ProcessInfo.processInfo.systemUptime * 1_000_000_000)
                if let event = NSEvent(cgEvent: scroll) {
                    controller.debugScroll(event, textOnly: words.last == "passed")
                }
            }
        case "debug-do":
            controller.debugDo(argument)
        case "debug-transcribe":
            controller.transcribe(file: URL(fileURLWithPath: argument))
        case "debug-record":
            controller.toggleRecording()
        case "debug-clip":
            // Something "copied in another app", on the test clipboard.
            // "secret:<text>" is marked the way a password manager marks a password.
            Self.debugPasteboard.clearContents()
            if argument.hasPrefix("secret:") {
                Self.debugPasteboard.setString("1", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
            }
            Self.debugPasteboard.setString(argument, forType: .string)
        case "debug-clicklink":
            // "<character index> [cmd] [shift] [upper|lower] [double]": a click on
            // that character, in the middle of its line or in one of its halves.
            let parts = argument.split(separator: " ")
            let lift: CGFloat = parts.contains("upper") ? 0.3 : parts.contains("lower") ? -0.3 : 0
            guard let index = parts.first.flatMap({ Int($0) }),
                  let point = controller.debugPoint(ofCharacter: index, lift: lift) else { return }
            var modifiers: NSEvent.ModifierFlags = []
            if parts.contains("cmd") { modifiers.insert(.command) }
            if parts.contains("shift") { modifiers.insert(.shift) }
            for count in 1...(parts.contains("double") ? 2 : 1) {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    if let event = NSEvent.mouseEvent(
                        with: type, location: point, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: controller.panel.windowNumber, context: nil, eventNumber: 0, clickCount: count,
                        pressure: type == .leftMouseDown ? 1 : 0
                    ) { NSApp.postEvent(event, atStart: false) }
                }
            }
        case "debug-select":
            let parts = argument.split(separator: " ").compactMap { Int($0) }
            if parts.count == 2 { controller.debugSelect(NSRange(location: parts[0], length: parts[1])) }
        case "debug-findcase":
            controller.debugToggleFindCase()
        case "debug-blur":
            // What AppKit does when another app takes the keyboard.
            controller.panel.resignKey()
        case "debug-menu":
            // Opens the note's ··· menu and dismisses it, to see what the note does meanwhile.
            guard let menu = controller.makeMenu?() else { return }
            let timer = Timer(timeInterval: 0.4, repeats: false) { _ in menu.cancelTracking() }
            RunLoop.main.add(timer, forMode: .common)
            menu.popUp(positioning: nil, at: .zero, in: controller.panel.contentView)
        case "debug-choose":
            // "Trash/Older (5)/Shopping": chooses that item of the menu without opening it.
            // A path that ends at a submenu writes what is in it to the log.
            var menu = NSMenu()
            populate(menu)
            for title in argument.components(separatedBy: "/") {
                let index = menu.indexOfItem(withTitle: title)
                guard index >= 0 else { return NSLog("NoteSticks: debug-choose: there is no \(title)") }
                guard let submenu = menu.item(at: index)?.submenu else { return menu.performActionForItem(at: index) }
                menu = submenu
            }
            NSLog("NoteSticks: debug-choose: \(menu.items.map(\.title).joined(separator: " | "))")
        case "debug-resize":
            let size = argument.split(separator: " ").compactMap { Double($0) }
            if size.count == 2 { controller.panel.setContentSize(NSSize(width: size[0], height: size[1])) }
        case "debug-hotkey":
            // "<keyCode> <modifier raw value>": registers it for real, without saving it, to show the note.
            let parts = argument.split(separator: " ").compactMap { UInt($0) }
            if parts.count == 2 {
                let combo = HotKeyCombo(keyCode: UInt32(parts[0]), modifiers: NSEvent.ModifierFlags(rawValue: parts[1]))
                NSLog("NoteSticks: debug hot key \(combo.displayString) registered=\(HotKeyCenter.shared.register(combo, for: .toggle))")
            }
        case "debug-pressed":
            // "toggle" or "record": what the system sends when that global shortcut is pressed.
            HotKeyCenter.shared.debugPress(argument == "record" ? .record : .toggle)
        case "debug-sleep", "debug-wake":
            // What macOS tells the apps, without putting the Mac to sleep.
            // Outside this command, which holds up the main queue while it runs.
            RunLoop.main.perform {
                NSWorkspace.shared.notificationCenter.post(
                    name: command == "debug-sleep" ? NSWorkspace.willSleepNotification : NSWorkspace.didWakeNotification, object: nil
                )
            }
        case "debug-microphone":
            // From now on the microphone "hears" this audio file.
            controller.debugMicrophone(URL(fileURLWithPath: argument))
        default:
            break
        }
    }

    private func snapshot(_ view: NSView?, to path: String) {
        guard let view else { return }
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        // Paint what the window itself would put behind the view.
        if let context = NSGraphicsContext(bitmapImageRep: bitmap) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                (view.window?.backgroundColor ?? .clear).setFill()
                view.bounds.fill()
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
