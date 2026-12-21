import AppKit
import Carbon.HIToolbox

/// How a second `NoteSticks` process (the command line, or the app opened
/// twice) talks to the one that is running.
final class IPC: NSObject {
    private static let name = Notification.Name("app.notesticks.command")
    private static let separator = "\u{1F}"
    private static var shared: IPC?

    private let directory: String
    private let handler: (String, String) -> Void

    private init(directory: String, handler: @escaping (String, String) -> Void) {
        self.directory = directory
        self.handler = handler
    }

    /// The data folder travels with the command, so an instance pointed at
    /// another folder (a test run) ignores it.
    static func post(_ command: String, _ argument: String = "", directory: URL) {
        let payload = [directory.standardizedFileURL.path, command, argument].joined(separator: separator)
        DistributedNotificationCenter.default().postNotificationName(name, object: payload, userInfo: nil, deliverImmediately: true)
    }

    static func observe(directory: URL, handler: @escaping (String, String) -> Void) {
        let observer = IPC(directory: directory.standardizedFileURL.path, handler: handler)
        shared = observer
        // .deliverImmediately: AppKit holds these back while the app is not
        // the active one, which for this app is almost always.
        DistributedNotificationCenter.default().addObserver(
            observer, selector: #selector(received(_:)), name: name, object: nil,
            suspensionBehavior: .deliverImmediately
        )
    }

    @objc private func received(_ notification: Notification) {
        guard let payload = notification.object as? String else { return }
        let parts = payload.components(separatedBy: Self.separator)
        guard parts.count == 3, parts[0] == directory else { return }
        handler(parts[1], parts[2])
    }
}

/// Makes sure only one NoteSticks runs per data folder. The lock belongs to the
/// process, so it goes away by itself if the app is killed.
final class InstanceLock {
    private var descriptor: Int32 = -1

    /// - Returns: false when another instance already holds the folder.
    func acquire(in directory: URL) -> Bool {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        descriptor = open(directory.appendingPathComponent(".lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        // Cannot create the lock file: start anyway rather than refuse to open the notes.
        guard descriptor >= 0 else { return true }
        return flock(descriptor, LOCK_EX | LOCK_NB) == 0
    }
}

/// Builds key events for the test hooks: "cmd+n", "cmd+opt+left", "esc".
enum DebugKeys {
    private static func arrow(_ key: Int) -> String {
        String(UnicodeScalar(UInt16(key)).map(Character.init) ?? " ")
    }

    private static let keys: [String: (code: Int, characters: String)] = [
        "a": (kVK_ANSI_A, "a"), "c": (kVK_ANSI_C, "c"), "d": (kVK_ANSI_D, "d"), "f": (kVK_ANSI_F, "f"), "k": (kVK_ANSI_K, "k"),
        "n": (kVK_ANSI_N, "n"), "v": (kVK_ANSI_V, "v"), "w": (kVK_ANSI_W, "w"), "x": (kVK_ANSI_X, "x"),
        "z": (kVK_ANSI_Z, "z"), "r": (kVK_ANSI_R, "r"), "y": (kVK_ANSI_Y, "y"),
        "[": (kVK_ANSI_LeftBracket, "["), "]": (kVK_ANSI_RightBracket, "]"),
        // Where a Spanish keyboard has them.
        "+": (kVK_ANSI_RightBracket, "+"), "-": (kVK_ANSI_Slash, "-"), ">": (kVK_ISO_Section, ">"),
        "0": (kVK_ANSI_0, "0"), "1": (kVK_ANSI_1, "1"), "p": (kVK_ANSI_P, "p"), "g": (kVK_ANSI_G, "g"),
        "l": (kVK_ANSI_L, "l"), "m": (kVK_ANSI_M, "m"), "2": (kVK_ANSI_2, "2"), "3": (kVK_ANSI_3, "3"),
        "space": (kVK_Space, " "),
        "esc": (kVK_Escape, "\u{1B}"), "tab": (kVK_Tab, "\t"), "return": (kVK_Return, "\r"),
        "delete": (kVK_Delete, "\u{7F}"),
        "left": (kVK_LeftArrow, arrow(NSLeftArrowFunctionKey)), "right": (kVK_RightArrow, arrow(NSRightArrowFunctionKey)),
        "up": (kVK_UpArrow, arrow(NSUpArrowFunctionKey)), "down": (kVK_DownArrow, arrow(NSDownArrowFunctionKey)),
    ]

    static func event(_ spec: String, window: NSWindow) -> NSEvent? {
        var modifiers: NSEvent.ModifierFlags = []
        var key: (code: Int, characters: String)?
        // "cmd++" is ⌘ with the + key.
        let named = spec.lowercased().replacingOccurrences(of: "++", with: "+plus")
        for part in named.split(separator: "+") {
            switch part {
            case "cmd": modifiers.insert(.command)
            case "opt": modifiers.insert(.option)
            case "ctrl": modifiers.insert(.control)
            case "shift": modifiers.insert(.shift)
            case "plus": key = keys["+"]
            default: key = keys[String(part)]
            }
        }
        guard var key else { return nil }
        // With Shift held, a real key event reports the capital.
        if modifiers.contains(.shift) { key.characters = key.characters.uppercased() }
        if key.code == kVK_LeftArrow || key.code == kVK_RightArrow || key.code == kVK_UpArrow || key.code == kVK_DownArrow {
            modifiers.insert([.numericPad, .function])
        }
        return NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: key.characters, charactersIgnoringModifiers: key.characters, isARepeat: false,
            keyCode: UInt16(key.code)
        )
    }
}
