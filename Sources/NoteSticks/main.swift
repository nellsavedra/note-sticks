import AppKit
import NoteSticksCore

let arguments = Array(CommandLine.arguments.dropFirst()).filter { !$0.hasPrefix("-psn_") }
let directory = NoteStore.defaultDirectory

switch arguments.first {
case "help", "--help", "-h":
    print(usage)
    exit(0)
case "path":
    print(directory.path)
    exit(0)
case "list":
    runList(Array(arguments.dropFirst()), directory: directory)
case "get":
    runGet(Array(arguments.dropFirst()), directory: directory)
case "search":
    runSearch(Array(arguments.dropFirst()), directory: directory)
case "add":
    runAdd(Array(arguments.dropFirst()), directory: directory)
case "append", "set":
    runWrite(Array(arguments.dropFirst()), appending: arguments[0] == "append", directory: directory)
case "trash", "restore":
    runTrash(Array(arguments.dropFirst()), restoring: arguments[0] == "restore", directory: directory)
case "transcribe":
    runTranscribe(Array(arguments.dropFirst()), directory: directory)
case "assemblyai-key":
    runKey(Array(arguments.dropFirst()))
case "backup":
    do {
        print(try openStore(directory).backupNow().path)
        exit(0)
    } catch {
        fail("Could not write the backup: \(error.localizedDescription)")
    }
case "mirror":
    guard arguments.count == 2 else { fail("mirror needs the destination folder") }
    let folder = URL(fileURLWithPath: (arguments[1] as NSString).expandingTildeInPath, isDirectory: true)
    let store = openStore(directory)
    do {
        let report = try BackupMirror.sync(backups: store.backups(), to: folder, expectedVolume: nil, keep: store.maxBackups)
        print("\(report.copied) copied, \(report.removed) old ones removed in \(folder.path)")
        exit(0)
    } catch {
        fail("Could not copy: \(error.localizedDescription)")
    }
case "debug":
    guard arguments.count >= 2 else { fail("debug needs a subcommand") }
    IPC.post("debug-\(arguments[1])", arguments.dropFirst(2).joined(separator: " "), directory: directory)
    exit(0)
default:
    break
}

let forwardable: Set<String> = ["toggle", "show", "hide", "new", "quit"]
let command = arguments.first.flatMap { forwardable.contains($0) ? $0 : nil }
if let first = arguments.first, command == nil, !first.hasPrefix("-") {
    fail("Unknown command: \(first)\n\n\(usage)")
}

let instanceLock = InstanceLock()
guard instanceLock.acquire(in: directory) else {
    // Already running: hand the command over and leave.
    IPC.post(command ?? "show", directory: directory)
    exit(0)
}
if command == "quit" || command == "hide" { exit(0) }

let application = NSApplication.shared
application.setActivationPolicy(.accessory)

let store: NoteStore
do {
    store = try NoteStore(directory: directory)
} catch {
    let alert = NSAlert()
    alert.alertStyle = .critical
    alert.messageText = "NoteSticks could not open your notes"
    alert.informativeText = """
        \(error.localizedDescription)

        Nothing was changed. The notes and their backups are still in:
        \(directory.path)
        """
    application.activate(ignoringOtherApps: true)
    alert.runModal()
    exit(1)
}

let delegate = AppDelegate(store: store, initialCommand: command)
application.delegate = delegate
application.run()
