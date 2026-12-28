import Foundation
import IronPetCore
import IronPetServer
import SQLite3

/// Wispr Flow cannot find ironpet's text field through Accessibility, so it shows "Select a textbox first" instead of typing. It still
/// records every dictation in its local history with the target app's bundle id. This reads the entries addressed to ironpet, so the
/// app can insert them itself. The Swift app polls it from `WisprBridge`; the server answers `GET /v1/wispr` from it.
package final class WisprHistory: WisprFeed, @unchecked Sendable {
    package static let defaultDatabase = Paths.home.appendingPathComponent("Library/Application Support/Wispr Flow/flow.sqlite")

    private let database: URL

    package init(database: URL = WisprHistory.defaultDatabase) { self.database = database }

    package var isAvailable: Bool { FileManager.default.fileExists(atPath: database.path) }

    package func newestRow() -> Int64 {
        Self.query(database, "SELECT IFNULL(MAX(rowid), 0) FROM History", bind: nil).first.map { $0.0 } ?? 0
    }

    package func dictations(after row: Int64, app: String) -> (cursor: Int64, texts: [String]) {
        let rows = Self.query(database, """
            SELECT rowid, COALESCE(NULLIF(pastedText, ''), NULLIF(formattedText, ''), asrText)
            FROM History WHERE rowid > ? AND app = ? ORDER BY rowid
            """, bind: (row, app))
        var cursor = row
        var texts: [String] = []
        for (rowID, text) in rows {
            cursor = max(cursor, rowID)
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { texts.append(trimmed) }
        }
        return (cursor, texts)
    }

    private static func query(_ database: URL, _ sql: String, bind: (Int64, String)?) -> [(Int64, String)] {
        var db: OpaquePointer?
        guard sqlite3_open_v2("file:\(database.path)?mode=ro", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return []
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 200)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        if let (rowID, app) = bind {
            sqlite3_bind_int64(statement, 1, rowID)
            sqlite3_bind_text(statement, 2, app, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        var rows: [(Int64, String)] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let id = sqlite3_column_int64(statement, 0)
            let text = sqlite3_column_count(statement) > 1 ? sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? "" : ""
            rows.append((id, text))
        }
        return rows
    }
}
