import Foundation
import Testing
@testable import NoteSticksCore

/// A clock the tests move by hand.
final class Clock: @unchecked Sendable {
    var date = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(_ seconds: TimeInterval) { date += seconds }
}

func makeDirectory() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("notesticks-tests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func makeStore(_ directory: URL = makeDirectory(), clock: Clock = Clock()) throws -> NoteStore {
    try NoteStore(directory: directory, now: { clock.date })
}

@Test func textSurvivesReopening() throws {
    let directory = makeDirectory()
    var store = try makeStore(directory)
    let note = try store.createNote()
    let text = "línea 1\n\nñandú 🟨 \u{0}fin"
    try store.save(id: note.id, content: text)
    store.close()

    store = try makeStore(directory)
    #expect(try store.activeNotes().map(\.content) == [text])
    #expect(store.recovery == nil)
}

@Test func emptyTextIsStoredAsEmptyNotNull() throws {
    let store = try makeStore()
    let note = try store.createNote(content: "algo")
    try store.save(id: note.id, content: "")
    #expect(try store.note(id: note.id)?.content == "")
}

@Test func notesKeepTheirOrder() throws {
    let store = try makeStore()
    let ids = try (1...4).map { try store.createNote(content: "nota \($0)").id }
    try store.trash(id: ids[1])
    try store.createNote(content: "nota 5")
    #expect(try store.activeNotes().map(\.content) == ["nota 1", "nota 3", "nota 4", "nota 5"])
}

@Test func asyncSavesLandInOrder() throws {
    let store = try makeStore()
    let note = try store.createNote()
    for i in 1...50 {
        store.saveAsync(id: note.id, content: String(repeating: "x", count: i)) { #expect($0 == nil) }
    }
    store.flush()
    #expect(try store.note(id: note.id)?.content.count == 50)
}

@Test func trashHidesAndRestoreBringsBack() throws {
    let store = try makeStore()
    let note = try store.createNote(content: "vuelos")
    try store.trash(id: note.id)
    #expect(try store.activeNotes().isEmpty)
    #expect(try store.trashedNotes().map(\.content) == ["vuelos"])

    try store.restore(id: note.id)
    #expect(try store.activeNotes().map(\.content) == ["vuelos"])
    #expect(try store.trashedNotes().isEmpty)
}

@Test func savingAMissingNoteKeepsTheText() throws {
    let store = try makeStore()
    try store.save(id: "GONE", content: "todavía en pantalla")
    #expect(try store.note(id: "GONE")?.content == "todavía en pantalla")
}

@Test func wipingANoteKeepsWhatItSaid() throws {
    let clock = Clock()
    let store = try makeStore(clock: clock)
    let note = try store.createNote(content: "Ryanair 10:00 Viernes -> 67,29")
    clock.advance(1)
    try store.save(id: note.id, content: "")
    #expect(try store.revisions(noteID: note.id).map(\.content) == ["Ryanair 10:00 Viernes -> 67,29"])
}

@Test func typingKeepsOneRevisionPerInterval() throws {
    let clock = Clock()
    let store = try makeStore(clock: clock)
    let note = try store.createNote(content: "a")
    var text = "a"
    // Five minutes of steady typing, one save every 10 seconds.
    for _ in 0..<30 {
        clock.advance(10)
        text += "b"
        try store.save(id: note.id, content: text)
    }
    let revisions = try store.revisions(noteID: note.id)
    #expect(revisions.count == 2)
    #expect(revisions.allSatisfy { text.hasPrefix($0.content) })
}

@Test func revisionsAreCappedPerNote() throws {
    let clock = Clock()
    let store = try makeStore(clock: clock)
    store.maxRevisionsPerNote = 3
    let note = try store.createNote(content: "v0")
    for i in 1...10 {
        clock.advance(store.revisionInterval)
        try store.save(id: note.id, content: "v\(i)")
    }
    #expect(try store.revisions(noteID: note.id).map(\.content) == ["v9", "v8", "v7"])
}

@Test func restoringARevisionCanBeUndone() throws {
    let clock = Clock()
    let store = try makeStore(clock: clock)
    let note = try store.createNote(content: "primera versión larga")
    clock.advance(1)
    try store.save(id: note.id, content: "x")
    let first = try #require(try store.revisions(noteID: note.id).first)

    let restored = try store.restoreRevision(first.id)
    #expect(restored.content == "primera versión larga")
    #expect(try store.revisions(noteID: note.id).map(\.content) == ["x", "primera versión larga"])
}

@Test func blankNoteThatNeverHadTextDisappears() throws {
    let store = try makeStore()
    let note = try store.createNote()
    #expect(try store.discardIfBlank(id: note.id))
    #expect(try store.note(id: note.id) == nil)
}

@Test func emptiedNoteGoesToTrashWithItsLastText() throws {
    let clock = Clock()
    let store = try makeStore(clock: clock)
    let note = try store.createNote(content: "lista de la compra")
    clock.advance(1)
    try store.save(id: note.id, content: "  \n")

    #expect(try store.discardIfBlank(id: note.id))
    #expect(try store.activeNotes().isEmpty)
    #expect(try store.trashedNotes().map(\.content) == ["lista de la compra"])
}

@Test func noteWithTextIsNeverDiscarded() throws {
    let store = try makeStore()
    let note = try store.createNote(content: "algo")
    #expect(try store.discardIfBlank(id: note.id) == false)
    #expect(try store.activeNotes().count == 1)
}

@Test func emptyTrashErasesOnlyTrashAndBacksUpFirst() throws {
    let store = try makeStore()
    let keep = try store.createNote(content: "me quedo")
    let drop = try store.createNote(content: "me voy")
    try store.trash(id: drop.id)

    #expect(try store.emptyTrash() == 1)
    #expect(try store.activeNotes().map(\.id) == [keep.id])
    #expect(try store.trashedNotes().isEmpty)

    // The erased note is still in the backup written just before.
    let backup = try #require(store.backups().first)
    let copy = makeDirectory()
    try FileManager.default.copyItem(at: backup, to: copy.appendingPathComponent("notes.db"))
    let fromBackup = try NoteStore(directory: copy)
    #expect(try fromBackup.trashedNotes().map(\.content) == ["me voy"])
}

@Test func backupOnlyWhenNotesChangedAndADayPassed() throws {
    let clock = Clock()
    let store = try makeStore(clock: clock)
    #expect(try store.backupIfNeeded() == nil)  // nothing written yet

    let note = try store.createNote(content: "uno")
    #expect(try store.backupIfNeeded() != nil)
    #expect(try store.backupIfNeeded() == nil)  // unchanged

    try store.save(id: note.id, content: "uno dos")
    clock.advance(3600)
    #expect(try store.backupIfNeeded() == nil)  // changed, but the last backup is an hour old

    clock.advance(24 * 3600)
    #expect(try store.backupIfNeeded() != nil)
    #expect(store.backups().count == 2)

    clock.advance(48 * 3600)
    #expect(try store.backupIfNeeded() == nil)  // days pass, nothing changed
}

@Test func oldBackupsAreTrimmed() throws {
    let clock = Clock()
    let store = try makeStore(clock: clock)
    store.maxBackups = 3
    let note = try store.createNote(content: "día 0")
    for day in 1...6 {
        try store.save(id: note.id, content: "día \(day)")
        try store.backupIfNeeded()
        clock.advance(25 * 3600)
    }
    let backups = store.backups()
    #expect(backups.count == 3)
    #expect(backups == backups.sorted { $0.lastPathComponent > $1.lastPathComponent })
}

@Test func damagedDatabaseIsSetAsideAndBackupRestored() throws {
    let directory = makeDirectory()
    var store = try makeStore(directory)
    try store.createNote(content: "importante")
    try store.backupNow()
    store.close()

    let database = directory.appendingPathComponent("notes.db")
    try Data(repeating: 0x41, count: 8192).write(to: database)

    store = try makeStore(directory)
    guard case .restoredFromBackup(_, let damagedCopy) = store.recovery else {
        Issue.record("expected a restore, got \(String(describing: store.recovery))")
        return
    }
    #expect(try store.activeNotes().map(\.content) == ["importante"])
    #expect(try Data(contentsOf: damagedCopy) == Data(repeating: 0x41, count: 8192))
}

@Test func damagedDatabaseWithoutBackupStartsEmptyButKeepsTheFile() throws {
    let directory = makeDirectory()
    try Data("esto no es sqlite, pero quizá se pueda rescatar".utf8)
        .write(to: directory.appendingPathComponent("notes.db"))

    let store = try makeStore(directory)
    guard case .startedEmpty(let damagedCopy) = store.recovery else {
        Issue.record("expected an empty start, got \(String(describing: store.recovery))")
        return
    }
    #expect(try store.activeNotes().isEmpty)
    #expect(try String(contentsOf: damagedCopy, encoding: .utf8).contains("rescatar"))
}

@Test func databaseFromANewerVersionIsRefusedUntouched() throws {
    let directory = makeDirectory()
    var store = try makeStore(directory)
    try store.createNote(content: "del futuro")
    try store.setMeta("x", "y")
    store.close()

    let raw = try SQLiteDB(url: directory.appendingPathComponent("notes.db"))
    try raw.exec("PRAGMA user_version = 99")
    raw.close()

    #expect(throws: NoteStoreError.self) { try makeStore(directory) }
    #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("Damaged").path))

    let again = try SQLiteDB(url: directory.appendingPathComponent("notes.db"))
    try again.exec("PRAGMA user_version = 1")
    again.close()
    store = try makeStore(directory)
    #expect(try store.activeNotes().map(\.content) == ["del futuro"])
}

@Test func titleIsFirstWrittenLine() {
    let note = Note(id: "1", content: "\n   \n  Ryanair  \nIda", createdAt: .now, updatedAt: .now, deletedAt: nil, position: 1)
    #expect(note.title == "Ryanair")
    #expect(!note.isBlank)
    #expect(Note(id: "2", content: " \n\t", createdAt: .now, updatedAt: .now, deletedAt: nil, position: 2).isBlank)
}

// MARK: - Second copy of the backups

/// A store with one backup per day for `days` days.
func makeStoreWithBackups(days: Int) throws -> NoteStore {
    let clock = Clock()
    let store = try makeStore(clock: clock)
    let note = try store.createNote(content: "día 0")
    for day in 1...days {
        try store.save(id: note.id, content: "día \(day)")
        try store.backupIfNeeded()
        clock.advance(25 * 3600)
    }
    return store
}

@Test func mirrorCopiesOnlyWhatIsMissing() throws {
    let store = try makeStoreWithBackups(days: 3)
    let folder = makeDirectory()

    #expect(try BackupMirror.sync(backups: store.backups(), to: folder, expectedVolume: nil, keep: 60) == .init(copied: 3))
    #expect(try BackupMirror.sync(backups: store.backups(), to: folder, expectedVolume: nil, keep: 60) == .init())

    // Each copy is a database that opens and holds the notes.
    let copy = makeDirectory()
    let newest = try #require(store.backups().first)
    try FileManager.default.copyItem(at: folder.appendingPathComponent(newest.lastPathComponent), to: copy.appendingPathComponent("notes.db"))
    #expect(try NoteStore(directory: copy).activeNotes().map(\.content) == ["día 3"])
}

@Test func mirrorNeverCreatesAMissingFolder() throws {
    let store = try makeStoreWithBackups(days: 1)
    let gone = makeDirectory().appendingPathComponent("volumen-desmontado/NoteSticks")

    #expect(throws: BackupMirror.Failure.folderUnavailable(gone.path)) {
        try BackupMirror.sync(backups: store.backups(), to: gone, expectedVolume: nil, keep: 60)
    }
    #expect(!FileManager.default.fileExists(atPath: gone.deletingLastPathComponent().path))
}

@Test func mirrorRefusesAFolderThatIsNoLongerOnItsVolume() throws {
    let store = try makeStoreWithBackups(days: 1)
    let folder = makeDirectory()

    #expect(throws: BackupMirror.Failure.folderUnavailable(folder.path)) {
        try BackupMirror.sync(backups: store.backups(), to: folder, expectedVolume: "/Volumes/ServerThatIsAway", keep: 60)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)

    let actual = try #require(BackupMirror.volume(of: folder))
    #expect(try BackupMirror.sync(backups: store.backups(), to: folder, expectedVolume: actual, keep: 60).copied == 1)
}

@Test func mirrorReplacesACopyCutShort() throws {
    let store = try makeStoreWithBackups(days: 1)
    let folder = makeDirectory()
    let backup = try #require(store.backups().first)
    let copy = folder.appendingPathComponent(backup.lastPathComponent)
    try Data("truncado".utf8).write(to: copy)

    #expect(try BackupMirror.sync(backups: store.backups(), to: folder, expectedVolume: nil, keep: 60).copied == 1)
    #expect(FileManager.default.contentsEqual(atPath: backup.path, andPath: copy.path))
}

@Test func mirrorTrimsOnlyItsOwnOldFiles() throws {
    let store = try makeStoreWithBackups(days: 5)
    let folder = makeDirectory()
    let strangers = ["notes-apuntes.db", "otra-cosa.db", "notes-20200101-000000-pre-v2.db", "leeme.txt"]
    for name in strangers {
        try Data("no es mío".utf8).write(to: folder.appendingPathComponent(name))
    }

    let report = try BackupMirror.sync(backups: store.backups(), to: folder, expectedVolume: nil, keep: 2)
    #expect(report == .init(copied: 5, removed: 3))

    let left = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
    #expect(left == Set(strangers + store.backups().prefix(2).map(\.lastPathComponent)))
}

@Test func savingOverTextSomeoneElseWroteKeepsThatText() throws {
    let directory = makeDirectory()
    let app = try makeStore(directory)
    let note = try app.createNote(content: "typed in the app")

    // Another process (the command line, an agent) writes to the same note.
    let agent = try makeStore(directory)
    try agent.replace(id: note.id, content: "written by an agent")
    agent.close()

    // The app saves what was being typed, believing its own text is still stored.
    try app.save(id: note.id, content: "typed in the app, and more", expecting: "typed in the app")
    #expect(try app.note(id: note.id)?.content == "typed in the app, and more")
    #expect(try app.revisions(noteID: note.id).map(\.content) == ["written by an agent", "typed in the app"])

    // The usual case, nothing changed underneath: no revision for every key press.
    try app.save(id: note.id, content: "typed in the app, and more!", expecting: "typed in the app, and more")
    #expect(try app.revisions(noteID: note.id).count == 2)
    app.close()
}
