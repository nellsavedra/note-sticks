import Foundation
import SQLite3

public struct SQLiteError: Error, Equatable, CustomStringConvertible, LocalizedError {
    public let code: Int32
    public let message: String

    public var description: String { "SQLite (\(code)): \(message)" }
    public var errorDescription: String? { description }

    /// True when the file is damaged or is not a database at all. Only these
    /// errors justify setting the file aside; anything else (busy, disk full,
    /// permissions) must leave it where it is.
    public var isCorruption: Bool {
        let primary = code & 0xff
        return primary == SQLITE_CORRUPT || primary == SQLITE_NOTADB
    }

    static func corrupt(_ message: String) -> SQLiteError {
        SQLiteError(code: SQLITE_CORRUPT, message: message)
    }
}

enum SQLiteValue {
    case text(String)
    case int(Int64)
    case null
}

struct SQLiteRow {
    fileprivate let statement: OpaquePointer

    func text(_ column: Int32) -> String {
        guard let pointer = sqlite3_column_text(statement, column) else { return "" }
        // Use the byte count, not the C terminator, so a NUL inside a note survives.
        let count = Int(sqlite3_column_bytes(statement, column))
        return String(decoding: UnsafeBufferPointer(start: pointer, count: count), as: UTF8.self)
    }

    func int(_ column: Int32) -> Int64 {
        sqlite3_column_int64(statement, column)
    }

    func optionalInt(_ column: Int32) -> Int64? {
        sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : sqlite3_column_int64(statement, column)
    }
}

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// A thin wrapper over one SQLite connection. Not thread-safe by itself:
/// `NoteStore` serialises every call on its own queue.
final class SQLiteDB {
    private var handle: OpaquePointer?

    /// - Parameter immutable: open a file nobody is writing (a backup) without
    ///   creating `-wal`/`-shm` files next to it.
    init(url: URL, immutable: Bool = false) throws {
        var opened: OpaquePointer?
        let path: String
        var flags: Int32
        if immutable {
            path = url.absoluteString + "?immutable=1"
            flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI
        } else {
            path = url.path
            flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        }
        flags |= SQLITE_OPEN_FULLMUTEX
        let status = sqlite3_open_v2(path, &opened, flags, nil)
        guard status == SQLITE_OK, let opened else {
            let message = opened.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open \(url.path)"
            sqlite3_close_v2(opened)
            throw SQLiteError(code: status, message: message)
        }
        handle = opened
        sqlite3_extended_result_codes(opened, 1)
        sqlite3_busy_timeout(opened, 5000)
    }

    deinit { close() }

    func close() {
        guard let handle else { return }
        sqlite3_close_v2(handle)
        self.handle = nil
    }

    private func failure(_ status: Int32) -> SQLiteError {
        SQLiteError(code: status, message: handle.map { String(cString: sqlite3_errmsg($0)) } ?? "connection closed")
    }

    func exec(_ sql: String) throws {
        let status = sqlite3_exec(handle, sql, nil, nil, nil)
        guard status == SQLITE_OK else { throw failure(status) }
    }

    private func prepare(_ sql: String, _ parameters: [SQLiteValue]) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let status = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard status == SQLITE_OK, let statement else { throw failure(status) }
        for (offset, parameter) in parameters.enumerated() {
            let index = Int32(offset + 1)
            let bound: Int32
            switch parameter {
            case .null:
                bound = sqlite3_bind_null(statement, index)
            case .int(let value):
                bound = sqlite3_bind_int64(statement, index, value)
            case .text(let value):
                var copy = value
                bound = copy.withUTF8 { buffer -> Int32 in
                    // An empty Swift string can hand over a nil pointer, which
                    // SQLite would store as NULL instead of ''.
                    guard let base = buffer.baseAddress, buffer.count > 0 else {
                        return sqlite3_bind_text(statement, index, "", 0, transient)
                    }
                    return base.withMemoryRebound(to: CChar.self, capacity: buffer.count) {
                        sqlite3_bind_text(statement, index, $0, Int32(buffer.count), transient)
                    }
                }
            }
            guard bound == SQLITE_OK else {
                sqlite3_finalize(statement)
                throw failure(bound)
            }
        }
        return statement
    }

    func run(_ sql: String, _ parameters: [SQLiteValue] = []) throws {
        let statement = try prepare(sql, parameters)
        defer { sqlite3_finalize(statement) }
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW { status = sqlite3_step(statement) }
        guard status == SQLITE_DONE else { throw failure(status) }
    }

    func query<T>(_ sql: String, _ parameters: [SQLiteValue] = [], _ map: (SQLiteRow) -> T) throws -> [T] {
        let statement = try prepare(sql, parameters)
        defer { sqlite3_finalize(statement) }
        var rows: [T] = []
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_ROW {
                rows.append(map(SQLiteRow(statement: statement)))
            } else if status == SQLITE_DONE {
                return rows
            } else {
                throw failure(status)
            }
        }
    }

    /// All-or-nothing: a throw inside `body` leaves the database untouched.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try exec("COMMIT")
            return result
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }
}
