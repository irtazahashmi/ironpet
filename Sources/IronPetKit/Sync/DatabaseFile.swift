import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// Whole-file operations on an SQLite database that is not open in a `Database`: telling whether a file is one, reading its schema
/// version, copying it with the online backup API, and checking a copy. The take-over backup of the data folder uses them.
package enum DatabaseFile {
    package struct Failure: Error, LocalizedError, Equatable {
        package let message: String
        package var errorDescription: String? { message }
    }

    /// True when the file starts with the SQLite header.
    package static func isSQLite(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 16)) == Data("SQLite format 3\0".utf8)
    }

    /// `PRAGMA user_version`, read through a connection that cannot write.
    package static func schemaVersion(at url: URL) throws -> Int {
        try withConnection(url, readOnly: true) { db in
            Int(try rows(db, "PRAGMA user_version").first?.first.flatMap { Int64($0) } ?? 0)
        }
    }

    /// Copies `source` to a new file `destination` with the online backup API, so the copy holds the pages still in the WAL and is
    /// consistent whatever else has the file open. The source is opened read-only.
    package static func backup(from source: URL, to destination: URL) throws {
        try withConnection(source, readOnly: true) { from in
            try withConnection(destination, readOnly: false) { to in
                guard let job = sqlite3_backup_init(to, "main", from, "main") else { throw failure(to, "cannot start the backup of \(source.lastPathComponent)") }
                let step = sqlite3_backup_step(job, -1)
                let finish = sqlite3_backup_finish(job)
                guard step == SQLITE_DONE, finish == SQLITE_OK else { throw failure(to, "cannot copy \(source.lastPathComponent)") }
                // The copy carries the source's WAL mode. Back to a single file, so it opens read-only and has no -wal or -shm beside it.
                _ = try rows(to, "PRAGMA journal_mode = DELETE")
            }
        }
    }

    /// True when `PRAGMA integrity_check` answers "ok".
    package static func passesIntegrityCheck(at url: URL) throws -> Bool {
        try withConnection(url, readOnly: true) { try rows($0, "PRAGMA integrity_check") == [["ok"]] }
    }

    /// The row count of every table, by table name.
    package static func rowCounts(at url: URL) throws -> [String: Int] {
        try withConnection(url, readOnly: true) { db in
            var counts: [String: Int] = [:]
            for row in try rows(db, "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'") {
                let name = row[0].replacingOccurrences(of: "\"", with: "\"\"")
                counts[row[0]] = Int(try rows(db, "SELECT COUNT(*) FROM \"\(name)\"").first?.first ?? "") ?? -1
            }
            return counts
        }
    }

    private static func withConnection<T>(_ url: URL, readOnly: Bool, _ body: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        guard sqlite3_open_v2(url.path, &handle, flags | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let db = handle else {
            let reason = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory"
            sqlite3_close(handle)
            throw Failure(message: "cannot open \(url.lastPathComponent): \(reason)")
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 3000)
        return try body(db)
    }

    private static func failure(_ db: OpaquePointer, _ what: String) -> Failure {
        Failure(message: "\(what): \(String(cString: sqlite3_errmsg(db)))")
    }

    /// Every row as text columns, which is all the checks above need.
    private static func rows(_ db: OpaquePointer, _ sql: String) throws -> [[String]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw failure(db, "cannot run \(sql)") }
        defer { sqlite3_finalize(statement) }
        var result: [[String]] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { return result }
            guard code == SQLITE_ROW else { throw failure(db, "cannot run \(sql)") }
            result.append((0..<sqlite3_column_count(statement)).map { column in
                sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
            })
        }
    }
}
