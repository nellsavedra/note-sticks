import AppKit
import Carbon.HIToolbox

/// A global shortcut: one key plus modifiers. Caps Lock remapped to "Hyper"
/// arrives here as ⌃⌥⇧⌘ held together, which is just four modifiers.
struct HotKeyCombo: Equatable {
    var keyCode: UInt32
    var modifiers: NSEvent.ModifierFlags

    static let allModifiers: NSEvent.ModifierFlags = [.control, .option, .shift, .command]

    init(keyCode: UInt32, modifiers: NSEvent.ModifierFlags) {
        self.keyCode = keyCode
        self.modifiers = modifiers.intersection(Self.allModifiers)
    }

    var carbonModifiers: UInt32 {
        var carbon = 0
        if modifiers.contains(.command) { carbon |= cmdKey }
        if modifiers.contains(.option) { carbon |= optionKey }
        if modifiers.contains(.control) { carbon |= controlKey }
        if modifiers.contains(.shift) { carbon |= shiftKey }
        return UInt32(carbon)
    }

    var displayString: String {
        Self.symbols(modifiers) + Self.keyName(keyCode)
    }

    /// The key as an `NSMenuItem` key equivalent, when it is a plain character.
    var menuKeyEquivalent: String? {
        guard Self.specialKeys[Int(keyCode)] == nil else { return nil }
        let name = Self.keyName(keyCode)
        return name.count == 1 ? name.lowercased() : nil
    }

    /// A shortcut must not swallow ordinary typing: it needs a modifier other
    /// than Shift, unless it is a function key.
    var isUsable: Bool {
        Self.functionKeys.contains(Int(keyCode)) || !modifiers.subtracting(.shift).isEmpty
    }

    static func symbols(_ modifiers: NSEvent.ModifierFlags) -> String {
        var text = ""
        if modifiers.contains(.control) { text += "⌃" }
        if modifiers.contains(.option) { text += "⌥" }
        if modifiers.contains(.shift) { text += "⇧" }
        if modifiers.contains(.command) { text += "⌘" }
        return text
    }

    private static let functionKeys: Set<Int> = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
    ]

    private static let specialKeys: [Int: String] = [
        kVK_Return: "↩", kVK_ANSI_KeypadEnter: "⌤", kVK_Tab: "⇥", kVK_Space: "Space",
        kVK_Delete: "⌫", kVK_ForwardDelete: "⌦", kVK_Escape: "⎋",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
        kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17",
        kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    ]

    /// What is printed on the key in the keyboard layout in use, so a Spanish
    /// keyboard shows Ñ where a US one shows a semicolon.
    static func keyName(_ keyCode: UInt32) -> String {
        if let special = specialKeys[Int(keyCode)] { return special }
        let fallback = "key \(keyCode)"
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return fallback }
        let layoutData = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        var deadKeys: UInt32 = 0
        var length = 0
        var characters = [UniChar](repeating: 0, count: 4)
        let status = layoutData.withUnsafeBytes { bytes -> OSStatus in
            guard let layout = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return OSStatus(paramErr) }
            return UCKeyTranslate(
                layout, UInt16(keyCode), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeys, characters.count, &length, &characters
            )
        }
        guard status == noErr, length > 0 else { return fallback }
        let name = String(utf16CodeUnits: characters, count: length).uppercased()
        return name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallback : name
    }
}

/// What a global shortcut does. The number is its name for the system.
enum HotKeyAction: UInt32, CaseIterable {
    /// Shows or hides the note.
    case toggle = 1
    /// Shows the note and starts recording; again, stops and transcribes.
    case record = 2
}

enum Prefs {
    private static let defaults = UserDefaults.standard

    private static func hotKeyNames(_ action: HotKeyAction) -> (code: String, modifiers: String) {
        switch action {
        case .toggle: return ("hotKeyCode", "hotKeyModifiers")
        case .record: return ("recordHotKeyCode", "recordHotKeyModifiers")
        }
    }

    /// `nil` until the user records one in Settings.
    static func hotKey(_ action: HotKeyAction) -> HotKeyCombo? {
        let names = hotKeyNames(action)
        guard defaults.object(forKey: names.code) != nil else { return nil }
        return HotKeyCombo(
            keyCode: UInt32(defaults.integer(forKey: names.code)),
            modifiers: NSEvent.ModifierFlags(rawValue: UInt(defaults.integer(forKey: names.modifiers)))
        )
    }

    static func setHotKey(_ combo: HotKeyCombo?, for action: HotKeyAction) {
        let names = hotKeyNames(action)
        if let combo {
            defaults.set(Int(combo.keyCode), forKey: names.code)
            defaults.set(Int(combo.modifiers.rawValue), forKey: names.modifiers)
        } else {
            defaults.removeObject(forKey: names.code)
            defaults.removeObject(forKey: names.modifiers)
        }
    }
}

extension Prefs {
    private static let store = UserDefaults.standard

    /// Hide the note as soon as the keyboard goes to another app. Off by
    /// default: the note stays on top until it is dismissed.
    static var hidesOnFocusLoss: Bool {
        get { store.bool(forKey: "hidesOnFocusLoss") }
        set {
            store.set(newValue, forKey: "hidesOnFocusLoss")
            NotificationCenter.default.post(name: .focusOptionChanged, object: nil)
        }
    }

    /// Come up on an empty note every time the note is called, instead of on
    /// the one it was hidden with. Off by default.
    static var opensOnEmptyNote: Bool {
        get { store.bool(forKey: "opensOnEmptyNote") }
        set { store.set(newValue, forKey: "opensOnEmptyNote") }
    }

    /// The microphone to record with; nil follows the system's.
    static var microphoneID: String? {
        get { store.string(forKey: "microphoneID") }
        set { store.set(newValue, forKey: "microphoneID") }
    }

    /// Last characters of the saved AssemblyAI key, to tell which one it is
    /// without reading the keychain. Nil: no key saved.
    static var assemblyAIKeyEnding: String? {
        get { store.string(forKey: "assemblyAIKeyEnding") }
        set { store.set(newValue, forKey: "assemblyAIKeyEnding") }
    }

    /// Draw long links whole instead of shortened.
    static var showsFullLinks: Bool {
        get { store.bool(forKey: "showsFullLinks") }
        set { store.set(newValue, forKey: "showsFullLinks") }
    }

    /// Turn `->` into `→`, and the like, as they are typed. On until switched off.
    static var convertsSymbols: Bool {
        get { store.object(forKey: "convertsSymbols") as? Bool ?? true }
        set { store.set(newValue, forKey: "convertsSymbols") }
    }

    /// Folder for the second copy of the backups, on another disk or a server.
    static var mirrorFolder: String? {
        get { store.string(forKey: "mirrorFolder") }
        set { store.set(newValue, forKey: "mirrorFolder") }
    }

    /// The volume that folder was on when it was chosen.
    static var mirrorVolume: String? {
        get { store.string(forKey: "mirrorVolume") }
        set { store.set(newValue, forKey: "mirrorVolume") }
    }

    /// Last time the folder was confirmed to hold every backup.
    static var mirrorLastSuccess: Date? {
        get { store.object(forKey: "mirrorLastSuccess") as? Date }
        set { store.set(newValue, forKey: "mirrorLastSuccess") }
    }

    /// Why the last attempt failed; nil after a success.
    static var mirrorLastError: String? {
        get { store.string(forKey: "mirrorLastError") }
        set { store.set(newValue, forKey: "mirrorLastError") }
    }

    /// One line for the menu and Settings; nil when no second copy is set up.
    /// - Parameter newestBackup: when the newest local backup was taken.
    static func mirrorStatus(newestBackup: Date?) -> (text: String, isProblem: Bool)? {
        guard mirrorFolder != nil else { return nil }
        let last = mirrorLastSuccess
        let lastText = last.map { Format.moment($0) } ?? "never"
        if let error = mirrorLastError {
            return ("Second copy pending. \(error) Last up to date: \(lastText).", true)
        }
        // Neither done nor failed: the copy is waiting on something, such as
        // macOS asking for permission to use the volume, or a server that
        // stopped answering. That must not read as "up to date".
        guard let last, newestBackup.map({ $0 <= last }) ?? true else {
            return ("Second copy pending: waiting for access to the folder. Last up to date: \(lastText).", true)
        }
        return ("Second copy up to date: \(lastText).", false)
    }
}

extension Notification.Name {
    /// "Hide the note when it loses focus" changed, in Settings or from the note.
    static let focusOptionChanged = Notification.Name("NoteSticks.focusOptionChanged")
}

/// Registers the global shortcuts with the system. Uses Carbon hot keys, the
/// one API for this that needs no Accessibility or Input Monitoring permission.
final class HotKeyCenter {
    static let shared = HotKeyCenter()

    var onPress: ((HotKeyAction) -> Void)?
    private var references: [HotKeyAction: EventHotKeyRef] = [:]
    private var handlerInstalled = false
    private static let signature = OSType(0x4E53_544B)  // 'NSTK'

    /// Registers the shortcuts that are saved.
    func registerSaved() {
        for action in HotKeyAction.allCases { register(Prefs.hotKey(action), for: action) }
    }

    /// - Returns: false when the system refused the combination.
    @discardableResult
    func register(_ combo: HotKeyCombo?, for action: HotKeyAction) -> Bool {
        unregister(action)
        guard let combo else { return true }
        installHandler()
        let identifier = EventHotKeyID(signature: Self.signature, id: action.rawValue)
        var registered: EventHotKeyRef?
        let status = RegisterEventHotKey(
            combo.keyCode, combo.carbonModifiers, identifier, GetApplicationEventTarget(), 0, &registered
        )
        guard status == noErr, let registered else { return false }
        references[action] = registered
        return true
    }

    func unregisterAll() {
        HotKeyAction.allCases.forEach(unregister)
    }

    private func unregister(_ action: HotKeyAction) {
        guard let reference = references.removeValue(forKey: action) else { return }
        UnregisterEventHotKey(reference)
    }

    private func installHandler() {
        guard !handlerInstalled else { return }
        handlerInstalled = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var pressed = EventHotKeyID()
            let status = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                MemoryLayout<EventHotKeyID>.size, nil, &pressed
            )
            guard status == noErr, let action = HotKeyAction(rawValue: pressed.id) else { return OSStatus(eventNotHandledErr) }
            DispatchQueue.main.async { HotKeyCenter.shared.onPress?(action) }
            return noErr
        }, 1, &spec, nil, nil)
    }

    /// Test hook: the event the system sends when a shortcut is pressed.
    func debugPress(_ action: HotKeyAction) {
        installHandler()
        var event: EventRef?
        CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, 0, &event)
        guard let event else { return }
        var pressed = EventHotKeyID(signature: Self.signature, id: action.rawValue)
        SetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
            MemoryLayout<EventHotKeyID>.size, &pressed
        )
        SendEventToEventTarget(event, GetApplicationEventTarget())
        ReleaseEvent(event)
    }
}
