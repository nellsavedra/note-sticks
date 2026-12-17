import AppKit
import NoteSticksCore

// The commands that read and write notes without the window: for scripts and
// for AI agents. Plain text by default, JSON with --json. They go through
// NoteStore, the same code the app saves with, so backups, the trash and each
// note's history keep working.

let usage = """
    NoteSticks: sticky notes that do not get lost.

    Usage: NoteSticks [command]

    The app
      (no command)    opens the app, or shows the note if it is already open
      toggle          shows or hides the note
      show | hide     shows / hides the note
      new             new note
      quit            quits the app, saving first

    Notes (add --json to any of these for JSON)
      list [--trash]  lists the notes, or the ones in the trash
      get NOTE        prints a note
      search TEXT     notes that contain TEXT (case and accents are ignored)
      add [--created DATE] [--updated DATE] [FILE]
                      creates a note; prints its id.
                      DATE is ISO 8601: 2026-04-27 or 2026-04-27T10:00:00Z
      append NOTE [FILE]
                      adds text at the end of a note
      set NOTE [FILE] replaces the text of a note; the old text stays in its history
      trash NOTE      moves a note to the trash
      restore NOTE    takes a note back out of the trash

      NOTE is an id from `list --json`, the start of one (4 characters or more),
      or the note's number in `list`. Ids never change; numbers do.
      Text comes from FILE, from --text "TEXT", or from standard input.

    Voice notes
      transcribe FILE sends an audio file to AssemblyAI; its text becomes a new note
      assemblyai-key  stores the API key read from standard input in the keychain
                      (--status says whether one is stored, --remove deletes it)

    Storage
      backup          writes a backup now
      mirror FOLDER   copies the backups to another folder
      path            prints where the notes are stored
    """

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func parseDate(_ text: String) -> Date? {
    let full = ISO8601DateFormatter()
    if let date = full.date(from: text) { return date }
    let dayOnly = DateFormatter()
    dayOnly.locale = Locale(identifier: "en_US_POSIX")
    dayOnly.dateFormat = "yyyy-MM-dd"
    // Noon, so the day does not shift with the time zone.
    return dayOnly.date(from: text).map { $0.addingTimeInterval(12 * 3600) }
}

func openStore(_ directory: URL) -> NoteStore {
    do {
        return try NoteStore(directory: directory)
    } catch {
        fail("Could not open the notes in \(directory.path): \(error.localizedDescription)")
    }
}

/// What a command was given: its options and what is left.
struct CommandInput {
    private(set) var options: [String: String] = [:]
    private(set) var rest: [String] = []

    /// - Parameters:
    ///   - switches: options without a value, like `--json`.
    ///   - valued: options followed by their value, like `--text`.
    init(_ arguments: [String], switches: Set<String> = [], valued: Set<String> = []) {
        var remaining = arguments[...]
        while let argument = remaining.popFirst() {
            if argument == "--" {
                rest += remaining
                break
            } else if switches.contains(argument) || argument == "--json" {
                options[argument] = ""
            } else if valued.contains(argument) {
                guard let value = remaining.popFirst() else { fail("\(argument) needs a value") }
                options[argument] = value
            } else if argument.hasPrefix("--") {
                fail("Unknown option: \(argument)")
            } else {
                rest.append(argument)
            }
        }
    }

    var json: Bool { options["--json"] != nil }
    func has(_ option: String) -> Bool { options[option] != nil }

    func date(_ option: String) -> Date? {
        guard let value = options[option] else { return nil }
        guard let date = parseDate(value) else { fail("\(option) needs an ISO 8601 date") }
        return date
    }

    /// The text to write: `--text`, or the file, or standard input.
    func text(file: String?) -> String {
        let text: String
        if let given = options["--text"] {
            text = given
        } else if let file, file != "-" {
            guard let contents = try? String(contentsOfFile: (file as NSString).expandingTildeInPath, encoding: .utf8) else {
                fail("Could not read \(file)")
            }
            text = contents
        } else {
            guard isatty(STDIN_FILENO) == 0 else { fail("There is no text: give a file, --text \"…\", or pipe it in") }
            text = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        }
        return text.trimmingCharacters(in: .newlines)
    }
}

private let timestamps: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter
}()

/// A note as JSON. `number` is its place in the stack today; `id` is for good.
private func describe(_ note: Note, number: Int?, withContent: Bool) -> [String: Any] {
    var entry: [String: Any] = [
        "id": note.id,
        "title": note.title,
        "created": timestamps.string(from: note.createdAt),
        "updated": timestamps.string(from: note.updatedAt),
        "characters": note.content.count,
        "trashed": note.deletedAt != nil,
    ]
    if let number { entry["number"] = number }
    if withContent { entry["content"] = note.content }
    return entry
}

private func printJSON(_ value: Any) {
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
        fail("Could not write the answer as JSON")
    }
    print(String(decoding: data, as: UTF8.self))
}

private func attempt<T>(_ what: String, _ work: () throws -> T) -> T {
    do {
        return try work()
    } catch {
        fail("Could not \(what): \(error.localizedDescription)")
    }
}

/// Finds the note a command names: by number in the list, by id, or by the start of an id.
private func find(_ selector: String, in store: NoteStore) -> (note: Note, number: Int?) {
    let active = attempt("read the notes") { try store.activeNotes() }
    if let number = Int(selector), active.indices.contains(number - 1) {
        return (active[number - 1], number)
    }
    let all = active + attempt("read the trash") { try store.trashedNotes() }
    let wanted = selector.uppercased()
    var matches = all.filter { $0.id.uppercased() == wanted }
    if matches.isEmpty, wanted.count >= 4 {
        matches = all.filter { $0.id.uppercased().hasPrefix(wanted) }
    }
    switch matches.count {
    case 1:
        return (matches[0], active.firstIndex(of: matches[0]).map { $0 + 1 })
    case 0:
        fail("No note matches \"\(selector)\". `NoteSticks list --json` shows the ids.")
    default:
        fail("\"\(selector)\" matches \(matches.count) notes. Give more of the id.")
    }
}

/// The app may hold text that is typed but not saved yet. It is asked to save
/// it first, so what is written here lands on the newest text.
private func beforeWriting(_ directory: URL) {
    IPC.post("flush", directory: directory)
    Thread.sleep(forTimeInterval: 0.25)
}

private func answer(_ note: Note, in store: NoteStore, json: Bool, plain: String) -> Never {
    if json {
        let active = (try? store.activeNotes()) ?? []
        printJSON(describe(note, number: active.firstIndex { $0.id == note.id }.map { $0 + 1 }, withContent: false))
    } else {
        print(plain)
    }
    exit(0)
}

func runList(_ arguments: [String], directory: URL) -> Never {
    let input = CommandInput(arguments, switches: ["--trash"])
    let store = openStore(directory)
    let active = attempt("read the notes") { try store.activeNotes() }
    let trashed = attempt("read the trash") { try store.trashedNotes() }
    let shown = input.has("--trash") ? trashed : active
    if input.json {
        printJSON(shown.enumerated().map { describe($1, number: input.has("--trash") ? nil : $0 + 1, withContent: false) })
        exit(0)
    }
    for (offset, note) in shown.enumerated() {
        let number = input.has("--trash") ? "-" : String(offset + 1)
        print("\(number)\t\(note.id.prefix(8))\t\(Format.moment(note.updatedAt))\t\(Format.title(note, limit: 60))")
    }
    print("\(active.count) notes, \(trashed.count) in the trash")
    exit(0)
}

func runGet(_ arguments: [String], directory: URL) -> Never {
    let input = CommandInput(arguments)
    guard input.rest.count == 1 else { fail("get needs one note: its id or its number") }
    let found = find(input.rest[0], in: openStore(directory))
    if input.json {
        printJSON(describe(found.note, number: found.number, withContent: true))
    } else {
        print(found.note.content)
    }
    exit(0)
}

func runSearch(_ arguments: [String], directory: URL) -> Never {
    let input = CommandInput(arguments)
    let wanted = input.rest.joined(separator: " ")
    guard !wanted.isEmpty else { fail("search needs the text to look for") }
    let notes = attempt("read the notes") { try openStore(directory).activeNotes() }
    var results: [[String: Any]] = []
    for (offset, note) in notes.enumerated() {
        var lines: [[String: Any]] = []
        for (index, line) in note.content.components(separatedBy: .newlines).enumerated()
        where line.range(of: wanted, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
            lines.append(["line": index + 1, "text": line])
        }
        guard !lines.isEmpty else { continue }
        if input.json {
            var entry = describe(note, number: offset + 1, withContent: false)
            entry["matches"] = lines
            results.append(entry)
        } else {
            print("\(offset + 1)\t\(note.id.prefix(8))\t\(Format.title(note, limit: 60))")
            for line in lines.prefix(5) {
                print("\t\(line["line"] ?? ""): \(String(describing: line["text"] ?? "").trimmingCharacters(in: .whitespaces).prefix(100))")
            }
            if lines.count > 5 { print("\t… \(lines.count - 5) more lines") }
            results.append([:])
        }
    }
    if input.json {
        printJSON(results)
    } else {
        print(results.isEmpty ? "No note contains \"\(wanted)\"" : "\(results.count) notes")
    }
    exit(0)
}

func runAdd(_ arguments: [String], directory: URL) -> Never {
    let input = CommandInput(arguments, valued: ["--created", "--updated", "--text"])
    guard input.rest.count <= 1 else { fail("add takes one file at most") }
    let text = input.text(file: input.rest.first)
    guard !text.allSatisfy(\.isWhitespace) else { fail("There is no text to save") }
    let created = input.date("--created")
    let store = openStore(directory)
    let note = attempt("save the note") {
        try store.createNote(content: text, createdAt: created, updatedAt: input.date("--updated") ?? created)
    }
    IPC.post("reload", directory: directory)
    answer(note, in: store, json: input.json, plain: note.id)
}

/// - Parameter appending: add to the end of the note instead of replacing its text.
func runWrite(_ arguments: [String], appending: Bool, directory: URL) -> Never {
    let name = appending ? "append" : "set"
    let input = CommandInput(arguments, valued: ["--text"])
    guard (1...2).contains(input.rest.count) else { fail("\(name) needs a note, then a file, --text \"…\" or text piped in") }
    let text = input.text(file: input.rest.count == 2 ? input.rest[1] : nil)
    if appending, text.allSatisfy(\.isWhitespace) { fail("There is no text to add") }
    beforeWriting(directory)
    let store = openStore(directory)
    let old = find(input.rest[0], in: store).note
    guard old.deletedAt == nil else { fail("That note is in the trash. `NoteSticks restore \(old.id.prefix(8))` takes it back out.") }
    var content = text
    if appending {
        let gap = old.isBlank || old.content.hasSuffix("\n") ? "" : "\n"
        content = (old.isBlank ? "" : old.content) + gap + text
    }
    attempt("save the note") { try store.replace(id: old.id, content: content) }
    let note = attempt("read the note back") { try store.note(id: old.id) } ?? old
    IPC.post("reload", directory: directory)
    answer(note, in: store, json: input.json, plain: "\(appending ? "Added to" : "Replaced") \(note.id)")
}

/// - Parameter restoring: take the note out of the trash instead of putting it in.
func runTrash(_ arguments: [String], restoring: Bool, directory: URL) -> Never {
    let input = CommandInput(arguments)
    guard input.rest.count == 1 else { fail("\(restoring ? "restore" : "trash") needs one note: its id or its number") }
    beforeWriting(directory)
    let store = openStore(directory)
    let old = find(input.rest[0], in: store).note
    attempt(restoring ? "restore the note" : "move the note to the trash") {
        if restoring {
            try store.restore(id: old.id)
        } else {
            try store.trash(id: old.id)
        }
    }
    let note = attempt("read the note back") { try store.note(id: old.id) } ?? old
    IPC.post("reload", directory: directory)
    answer(note, in: store, json: input.json, plain: "\(restoring ? "Restored" : "In the trash:") \(note.id)")
}

func runTranscribe(_ arguments: [String], directory: URL) -> Never {
    let input = CommandInput(arguments)
    guard input.rest.count == 1 else { fail("transcribe needs one audio file") }
    let file = URL(fileURLWithPath: (input.rest[0] as NSString).expandingTildeInPath)
    guard FileManager.default.isReadableFile(atPath: file.path) else { fail("Could not read \(file.path)") }
    guard Transcriber.apiKey() != nil else {
        fail("There is no AssemblyAI API key. Add it in Settings, or: NoteSticks assemblyai-key < file-with-the-key")
    }
    let store = openStore(directory)
    Task {
        let made = (try? file.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? Date()
        let length = await Transcriber.duration(of: file)
        do {
            let result = try await Transcriber.transcribe(file: file, into: store, recordedAt: made, duration: length) { stage in
                FileHandle.standardError.write(Data((stage.label + "\n").utf8))
            }
            if !result.deletedFromServer {
                FileHandle.standardError.write(Data("The note is stored, but AssemblyAI's copy could not be deleted.\n".utf8))
            }
            IPC.post("reload", directory: directory)
            answer(result.note, in: store, json: input.json, plain: result.note.id)
        } catch {
            fail("Could not transcribe \(file.lastPathComponent): \(error.localizedDescription)")
        }
    }
    dispatchMain()
}

func runKey(_ arguments: [String]) -> Never {
    let input = CommandInput(arguments, switches: ["--status", "--remove"])
    if input.has("--status") {
        print(Prefs.assemblyAIKeyEnding.map { "A key is stored, ending in \($0)" } ?? "No key is stored")
        exit(0)
    }
    if input.has("--remove") {
        attempt("remove the key") { try Transcriber.saveKey(nil) }
        print("Removed")
        exit(0)
    }
    guard isatty(STDIN_FILENO) == 0 else {
        fail("Pipe the key in, so it is not left in the shell history: NoteSticks assemblyai-key < file-with-the-key")
    }
    let key = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !key.isEmpty else { fail("No key was given") }
    Task {
        var unchecked: String?
        do {
            try await Transcriber.client(key: key).checkKey()
        } catch AssemblyAI.Failure.keyRejected {
            fail("AssemblyAI does not accept this key. Nothing was stored.")
        } catch {
            unchecked = error.localizedDescription
        }
        attempt("store the key") { try Transcriber.saveKey(key) }
        print(unchecked.map { "Stored. It could not be checked: \($0)" } ?? "Stored. AssemblyAI accepts it.")
        exit(0)
    }
    dispatchMain()
}
