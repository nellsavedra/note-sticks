import Foundation

public struct Note: Equatable, Identifiable, Sendable {
    public let id: String
    public var content: String
    public let createdAt: Date
    public var updatedAt: Date
    public var deletedAt: Date?
    /// Order of the note in the stack. Assigned once, never reused.
    public let position: Int64

    public init(id: String, content: String, createdAt: Date, updatedAt: Date, deletedAt: Date? = nil, position: Int64) {
        self.id = id
        self.content = content
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.position = position
    }

    public var isBlank: Bool { content.allSatisfy(\.isWhitespace) }

    /// First line with something written on it.
    public var title: String {
        for line in content.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { return trimmed }
        }
        return ""
    }
}

/// An earlier state of a note, kept so an overwrite can be undone later.
public struct Revision: Equatable, Identifiable, Sendable {
    public let id: Int64
    public let noteID: String
    public let content: String
    public let savedAt: Date
}

public enum NoteStoreError: Error, CustomStringConvertible, LocalizedError {
    case newerSchema(found: Int64, supported: Int64)
    case backupUnreadable(URL)
    case revisionNotFound(Int64)
    case noteNotFound(String)

    public var description: String {
        switch self {
        case .newerSchema(let found, let supported):
            return "The notes database was written by a newer NoteSticks (schema \(found), this build reads up to \(supported))."
        case .backupUnreadable(let url):
            return "The backup written to \(url.path) could not be read back."
        case .revisionNotFound(let id):
            return "Revision \(id) no longer exists."
        case .noteNotFound(let id):
            return "There is no note with the id \(id)."
        }
    }

    public var errorDescription: String? { description }
}

/// Owns the notes database.
///
/// What it guarantees:
/// - Every save is one fsynced transaction (WAL + `F_FULLFSYNC`).
/// - Nothing is deleted on its own. Deleting moves a note to the trash; only
///   `emptyTrash()` erases, and it writes a backup first.
/// - Overwritten text is kept as revisions.
/// - A damaged file is set aside, never deleted, and the newest healthy backup
///   takes its place.
///
/// Safe to call from any thread: every call runs on one serial queue.
public final class NoteStore {
    public enum Recovery: Equatable {
        case restoredFromBackup(backup: URL, damagedCopy: URL)
        case startedEmpty(damagedCopy: URL)
    }

    public static let schemaVersion: Int64 = 1

    /// `~/Library/Application Support/NoteSticks`: outside the app bundle, so
    /// replacing or deleting the app never touches the notes.
    public static var defaultDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["NOTESTICKS_DATA_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("NoteSticks", isDirectory: true)
    }

    public let directory: URL
    public var databaseURL: URL { directory.appendingPathComponent("notes.db") }
    public var backupsURL: URL { directory.appendingPathComponent("Backups", isDirectory: true) }

    /// Set when opening found a damaged database and had to replace it.
    public private(set) var recovery: Recovery?

    /// While typing, at most one revision is kept per interval.
    public var revisionInterval: TimeInterval = 120
    public var maxRevisionsPerNote = 100
    public var backupInterval: TimeInterval = 24 * 3600
    public var maxBackups = 60

    private var db: SQLiteDB
    private let queue = DispatchQueue(label: "notesticks.store")
    private let now: () -> Date

    public init(directory: URL, now: @escaping () -> Date = Date.init) throws {
        self.directory = directory
        self.now = now
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let databaseURL = directory.appendingPathComponent("notes.db")
        do {
            db = try Self.open(databaseURL)
        } catch let error as SQLiteError where error.isCorruption {
            let recovered = try Self.recover(databaseURL: databaseURL, directory: directory, at: now())
            db = recovered.db
            recovery = recovered.outcome
        }
        try migrate()
    }

    // MARK: - Opening

    private static func open(_ url: URL) throws -> SQLiteDB {
        let db = try SQLiteDB(url: url)
        do {
            _ = try db.query("PRAGMA journal_mode=WAL") { $0.text(0) }
            // fullfsync: on macOS a plain fsync can leave data in the drive's
            // cache; F_FULLFSYNC is what survives a power cut.
            try db.exec("""
                PRAGMA synchronous=FULL;
                PRAGMA fullfsync=ON;
                PRAGMA checkpoint_fullfsync=ON;
                PRAGMA foreign_keys=ON;
                """)
            let check = try db.query("PRAGMA quick_check") { $0.text(0) }
            guard check == ["ok"] else {
                throw SQLiteError.corrupt(check.prefix(3).joined(separator: "; "))
            }
            return db
        } catch {
            db.close()
            throw error
        }
    }

    private static func isHealthy(_ url: URL) -> Bool {
        guard let db = try? SQLiteDB(url: url, immutable: true) else { return false }
        defer { db.close() }
        guard (try? db.query("PRAGMA quick_check") { $0.text(0) }) == ["ok"] else { return false }
        return (try? db.query("SELECT COUNT(*) FROM notes") { $0.int(0) }) != nil
    }

    private static func recover(databaseURL: URL, directory: URL, at date: Date) throws -> (db: SQLiteDB, outcome: Recovery) {
        let files = FileManager.default
        let damagedDirectory = directory.appendingPathComponent("Damaged", isDirectory: true)
        try files.createDirectory(at: damagedDirectory, withIntermediateDirectories: true)
        let damaged = unused(damagedDirectory, name: "notes-\(stamp(date))")
        try files.moveItem(at: databaseURL, to: damaged)
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: databaseURL.path + suffix)
            if files.fileExists(atPath: sidecar.path) {
                try? files.moveItem(at: sidecar, to: URL(fileURLWithPath: damaged.path + suffix))
            }
        }
        let backupsURL = directory.appendingPathComponent("Backups", isDirectory: true)
        for backup in listBackups(backupsURL) where isHealthy(backup) {
            try files.copyItem(at: backup, to: databaseURL)
            return (try open(databaseURL), .restoredFromBackup(backup: backup, damagedCopy: damaged))
        }
        return (try open(databaseURL), .startedEmpty(damagedCopy: damaged))
    }

    private func migrate() throws {
        let version = try db.query("PRAGMA user_version") { $0.int(0) }.first ?? 0
        guard version <= Self.schemaVersion else {
            throw NoteStoreError.newerSchema(found: version, supported: Self.schemaVersion)
        }
        guard version < Self.schemaVersion else { return }
        if version > 0 {
            _ = try writeBackup(label: "pre-v\(Self.schemaVersion)")
        }
        try db.transaction {
            if version < 1 {
                try db.exec("""
                    CREATE TABLE notes (
                        id TEXT PRIMARY KEY NOT NULL,
                        content TEXT NOT NULL DEFAULT '',
                        created_at INTEGER NOT NULL,
                        updated_at INTEGER NOT NULL,
                        deleted_at INTEGER,
                        position INTEGER NOT NULL
                    );
                    CREATE TABLE revisions (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        note_id TEXT NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
                        content TEXT NOT NULL,
                        saved_at INTEGER NOT NULL
                    );
                    CREATE INDEX revisions_by_note ON revisions(note_id, id);
                    CREATE TABLE meta (
                        key TEXT PRIMARY KEY NOT NULL,
                        value TEXT NOT NULL
                    ) WITHOUT ROWID;
                    """)
            }
            try db.exec("PRAGMA user_version = \(Self.schemaVersion)")
        }
    }

    // MARK: - Reading

    public func activeNotes() throws -> [Note] {
        try queue.sync {
            try db.query("SELECT \(Self.columns) FROM notes WHERE deleted_at IS NULL ORDER BY position", [], Self.note)
        }
    }

    public func trashedNotes() throws -> [Note] {
        try queue.sync {
            try db.query("SELECT \(Self.columns) FROM notes WHERE deleted_at IS NOT NULL ORDER BY deleted_at DESC, position DESC", [], Self.note)
        }
    }

    public func note(id: String) throws -> Note? {
        try queue.sync { try fetch(id) }
    }

    /// Newest first.
    public func revisions(noteID: String) throws -> [Revision] {
        try queue.sync {
            try db.query(
                "SELECT id, note_id, content, saved_at FROM revisions WHERE note_id = ? ORDER BY id DESC",
                [.text(noteID)]
            ) { Revision(id: $0.int(0), noteID: $0.text(1), content: $0.text(2), savedAt: Self.date($0.int(3))) }
        }
    }

    // MARK: - Writing

    @discardableResult
    public func createNote(content: String = "", createdAt: Date? = nil, updatedAt: Date? = nil) throws -> Note {
        try queue.sync {
            try db.transaction {
                let created = createdAt ?? now()
                let id = UUID().uuidString
                try insert(id: id, content: content, createdAt: created, updatedAt: updatedAt ?? created)
                return try fetch(id)!
            }
        }
    }

    /// Stores the new text of a note. Returns once it is on disk.
    ///
    /// - Parameter base: the text the caller believes is stored now. When
    ///   something else is (another process wrote to the note meanwhile), that
    ///   text is kept in the note's history instead of being lost.
    public func save(id: String, content: String, expecting base: String? = nil) throws {
        try queue.sync { try write(id: id, content: content, forceRevision: false, expecting: base) }
    }

    /// Stores the new text of a note and always keeps the text it replaces in
    /// the note's history. For changes the person at the keyboard did not type:
    /// an agent or a script writing to a note, or the app saving over text
    /// that something else wrote meanwhile.
    public func replace(id: String, content: String) throws {
        try queue.sync {
            guard try fetch(id) != nil else { throw NoteStoreError.noteNotFound(id) }
            try write(id: id, content: content, forceRevision: true)
        }
    }

    /// Same as `save`, without blocking the caller. Saves run in the order they
    /// were requested; `flush()` waits for all of them.
    public func saveAsync(id: String, content: String, expecting base: String? = nil, completion: @escaping (Error?) -> Void) {
        queue.async {
            do {
                try self.write(id: id, content: content, forceRevision: false, expecting: base)
                completion(nil)
            } catch {
                completion(error)
            }
        }
    }

    /// Waits until every `saveAsync` requested so far has finished.
    public func flush() {
        queue.sync {}
    }

    public func trash(id: String) throws {
        try queue.sync {
            try db.run("UPDATE notes SET deleted_at = ? WHERE id = ? AND deleted_at IS NULL", [.int(Self.ms(now())), .text(id)])
        }
    }

    public func restore(id: String) throws {
        try queue.sync {
            try db.run("UPDATE notes SET deleted_at = NULL WHERE id = ?", [.text(id)])
        }
    }

    /// Clears away a note that has nothing written on it. A note that never
    /// held text is removed; one that was emptied goes to the trash holding its
    /// last text, so emptying a note by mistake is recoverable.
    /// - Returns: whether the note left the active stack.
    @discardableResult
    public func discardIfBlank(id: String) throws -> Bool {
        try queue.sync {
            try db.transaction {
                guard let note = try fetch(id), note.deletedAt == nil, note.isBlank else { return false }
                if let last = try latestRevision(of: id) {
                    try db.run(
                        "UPDATE notes SET content = ?, deleted_at = ? WHERE id = ?",
                        [.text(last.content), .int(Self.ms(now())), .text(id)]
                    )
                } else {
                    try db.run("DELETE FROM notes WHERE id = ?", [.text(id)])
                }
                return true
            }
        }
    }

    /// Replaces a note's text with an earlier revision. The text being replaced
    /// is kept as a revision first, so this can itself be undone.
    @discardableResult
    public func restoreRevision(_ revisionID: Int64) throws -> Note {
        try queue.sync {
            let found = try db.query(
                "SELECT note_id, content FROM revisions WHERE id = ?", [.int(revisionID)]
            ) { ($0.text(0), $0.text(1)) }.first
            guard let (noteID, content) = found else { throw NoteStoreError.revisionNotFound(revisionID) }
            try write(id: noteID, content: content, forceRevision: true)
            return try fetch(noteID)!
        }
    }

    /// The only operation that erases notes. Writes a backup first, so what is
    /// erased stays recoverable from the Backups folder.
    /// - Returns: how many notes were erased.
    @discardableResult
    public func emptyTrash() throws -> Int {
        try queue.sync {
            let count = try db.query("SELECT COUNT(*) FROM notes WHERE deleted_at IS NOT NULL") { $0.int(0) }.first ?? 0
            guard count > 0 else { return 0 }
            _ = try writeBackup(label: nil)
            try db.run("DELETE FROM notes WHERE deleted_at IS NOT NULL")
            return Int(count)
        }
    }

    // MARK: - Small values (which note was open, flags)

    public func meta(_ key: String) throws -> String? {
        try queue.sync { try readMeta(key) }
    }

    public func setMeta(_ key: String, _ value: String?) throws {
        try queue.sync { try writeMeta(key, value) }
    }

    /// Remembers a small value without blocking. Losing one of these is harmless.
    public func setMetaAsync(_ key: String, _ value: String?) {
        queue.async { try? self.writeMeta(key, value) }
    }

    // MARK: - Backups

    /// Newest first.
    public func backups() -> [URL] {
        Self.listBackups(backupsURL)
    }

    /// Writes a backup if the notes changed since the last one and the last one
    /// is older than `backupInterval`. Then trims the folder to `maxBackups`.
    @discardableResult
    public func backupIfNeeded() throws -> URL? {
        try queue.sync {
            let fingerprint = try self.fingerprint()
            guard let fingerprint else { return nil }  // nothing written yet
            if try readMeta("backup_fingerprint") == fingerprint { return nil }
            if let newest = Self.listBackups(backupsURL).first,
               let date = Self.date(ofBackup: newest),
               now().timeIntervalSince(date) < backupInterval {
                return nil
            }
            let url = try writeBackup(label: nil)
            try writeMeta("backup_fingerprint", fingerprint)
            pruneBackups()
            return url
        }
    }

    @discardableResult
    public func backupNow() throws -> URL {
        try queue.sync { try writeBackup(label: nil) }
    }

    /// Checkpoints and closes. The store must not be used afterwards.
    public func close() {
        queue.sync {
            try? db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
            db.close()
        }
    }

    // MARK: - Internals (always called on `queue`)

    private static let columns = "id, content, created_at, updated_at, deleted_at, position"

    private static func note(_ row: SQLiteRow) -> Note {
        Note(
            id: row.text(0),
            content: row.text(1),
            createdAt: date(row.int(2)),
            updatedAt: date(row.int(3)),
            deletedAt: row.optionalInt(4).map(date),
            position: row.int(5)
        )
    }

    private func fetch(_ id: String) throws -> Note? {
        try db.query("SELECT \(Self.columns) FROM notes WHERE id = ?", [.text(id)], Self.note).first
    }

    private func insert(id: String, content: String, createdAt: Date, updatedAt: Date) throws {
        let position = (try db.query("SELECT COALESCE(MAX(position), 0) + 1 FROM notes") { $0.int(0) }.first) ?? 1
        try db.run(
            "INSERT INTO notes (id, content, created_at, updated_at, position) VALUES (?, ?, ?, ?, ?)",
            [.text(id), .text(content), .int(Self.ms(createdAt)), .int(Self.ms(updatedAt)), .int(position)]
        )
    }

    private func latestRevision(of noteID: String) throws -> (content: String, savedAt: Int64)? {
        try db.query(
            "SELECT content, saved_at FROM revisions WHERE note_id = ? ORDER BY id DESC LIMIT 1", [.text(noteID)]
        ) { (content: $0.text(0), savedAt: $0.int(1)) }.first
    }

    private func write(id: String, content: String, forceRevision: Bool, expecting base: String? = nil) throws {
        try db.transaction {
            let date = now()
            guard let old = try fetch(id) else {
                // The row is gone but its text is still on screen: keep the text.
                try insert(id: id, content: content, createdAt: date, updatedAt: date)
                return
            }
            guard old.content != content else { return }
            let writtenByOthers = base.map { $0 != old.content } ?? false
            try keepRevision(of: old, replacedBy: content, force: forceRevision || writtenByOthers, at: date)
            try db.run(
                "UPDATE notes SET content = ?, updated_at = ? WHERE id = ?",
                [.text(content), .int(Self.ms(date)), .text(id)]
            )
        }
    }

    /// Keeps the text that is about to be overwritten when enough time has
    /// passed since the last revision, or when the change throws away more than
    /// half of the note.
    private func keepRevision(of old: Note, replacedBy replacement: String, force: Bool, at date: Date) throws {
        guard !old.isBlank else { return }
        let last = try latestRevision(of: old.id)
        if let last, last.content == old.content { return }
        let stamp = Self.ms(date)
        let reference = last?.savedAt ?? Self.ms(old.createdAt)
        let stale = stamp - reference >= Int64(revisionInterval * 1000)
        let destructive = replacement.utf8.count * 2 < old.content.utf8.count
        guard force || stale || destructive else { return }
        try db.run(
            "INSERT INTO revisions (note_id, content, saved_at) VALUES (?, ?, ?)",
            [.text(old.id), .text(old.content), .int(stamp)]
        )
        try db.run(
            """
            DELETE FROM revisions WHERE note_id = ?1 AND id NOT IN (
                SELECT id FROM revisions WHERE note_id = ?1 ORDER BY id DESC LIMIT ?2
            )
            """,
            [.text(old.id), .int(Int64(maxRevisionsPerNote))]
        )
    }

    private func readMeta(_ key: String) throws -> String? {
        try db.query("SELECT value FROM meta WHERE key = ?", [.text(key)]) { $0.text(0) }.first
    }

    private func writeMeta(_ key: String, _ value: String?) throws {
        if let value {
            try db.run(
                "INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                [.text(key), .text(value)]
            )
        } else {
            try db.run("DELETE FROM meta WHERE key = ?", [.text(key)])
        }
    }

    /// Changes whenever a note, the trash or the history changes. `nil` while
    /// there is no text worth backing up.
    private func fingerprint() throws -> String? {
        let row = try db.query("""
            SELECT COUNT(*),
                   COALESCE(SUM(deleted_at IS NOT NULL), 0),
                   COALESCE(MAX(updated_at), 0),
                   COALESCE(MAX(deleted_at), 0),
                   COALESCE(SUM(LENGTH(content)), 0),
                   (SELECT COALESCE(MAX(id), 0) FROM revisions)
            FROM notes
            """) { row in (0..<6).map { row.int(Int32($0)) } }.first ?? []
        guard row.count == 6, row[4] > 0 else { return nil }
        return row.map(String.init).joined(separator: ":")
    }

    private func writeBackup(label: String?) throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: backupsURL, withIntermediateDirectories: true)
        let name = "notes-\(Self.stamp(now()))" + (label.map { "-\($0)" } ?? "")
        let destination = Self.unused(backupsURL, name: name)
        let partial = backupsURL.appendingPathComponent(".\(destination.lastPathComponent).partial")
        try? files.removeItem(at: partial)
        try db.run("VACUUM INTO ?", [.text(partial.path)])
        // A backup that cannot be read back is worse than none: it would be trusted.
        guard Self.isHealthy(partial) else {
            try? files.removeItem(at: partial)
            throw NoteStoreError.backupUnreadable(destination)
        }
        try files.moveItem(at: partial, to: destination)
        return destination
    }

    private func pruneBackups() {
        let rotating = Self.listBackups(backupsURL).filter(Self.isRotatingBackup)
        for old in rotating.dropFirst(maxBackups) {
            try? FileManager.default.removeItem(at: old)
        }
    }

    // MARK: - Names and dates

    private static func listBackups(_ directory: URL) -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return items
            .filter { $0.pathExtension == "db" && $0.lastPathComponent.hasPrefix("notes-") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    private static func unused(_ directory: URL, name: String) -> URL {
        var candidate = directory.appendingPathComponent("\(name).db")
        var suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(name)-\(suffix).db")
            suffix += 1
        }
        return candidate
    }

    private static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    private static func stamp(_ date: Date) -> String {
        stampFormatter.string(from: date)
    }

    /// A daily backup written by this app, as opposed to anything else that
    /// may sit in the same folder or the one kept from before a migration.
    /// Only these are ever deleted to make room.
    public static func isRotatingBackup(_ url: URL) -> Bool {
        url.pathExtension == "db" && !url.lastPathComponent.contains("-pre-v") && date(ofBackup: url) != nil
    }

    /// When a backup was taken, read from its file name.
    public static func date(ofBackup url: URL) -> Date? {
        let name = url.deletingPathExtension().lastPathComponent
        guard name.hasPrefix("notes-"), name.count >= 21 else { return nil }
        let start = name.index(name.startIndex, offsetBy: 6)
        let end = name.index(start, offsetBy: 15)
        return stampFormatter.date(from: String(name[start..<end]))
    }

    private static func ms(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    private static func date(_ ms: Int64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
    }
}
