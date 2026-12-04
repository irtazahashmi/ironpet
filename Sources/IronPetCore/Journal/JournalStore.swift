import Foundation

/// The journal entries in `ironpet.db` (`journal_entry`), one row per local day. Nothing here leaves the Mac.
package final class JournalStore {
    package static let migrations: [Database.Migration] = [
        .init(606, "journal: one entry per day", sql: """
            CREATE TABLE journal_entry(day TEXT PRIMARY KEY, body TEXT NOT NULL, finalized INTEGER NOT NULL, updated REAL NOT NULL,
                                       screen INTEGER NOT NULL, apps TEXT NOT NULL, times TEXT NOT NULL, stamp TEXT NOT NULL) WITHOUT ROWID;
            """),
    ]

    private let database: Database

    package init(database: Database) { self.database = database }

    package var unavailable: String? { database.unavailableReason }

    package func save(_ entry: JournalEntry) {
        let encoder = JSONEncoder()
        let apps = (try? encoder.encode(entry.topApps)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        let times = (try? encoder.encode(entry.times)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        do {
            try database.write { db in
                try db.execute("""
                    INSERT INTO journal_entry(day, body, finalized, updated, screen, apps, times, stamp) VALUES(?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(day) DO UPDATE SET body = excluded.body, finalized = excluded.finalized, updated = excluded.updated,
                        screen = excluded.screen, apps = excluded.apps, times = excluded.times, stamp = excluded.stamp
                    """, [entry.day, entry.body, entry.finalized ? 1 : 0, entry.updated.timeIntervalSince1970, entry.screenRecorded ? 1 : 0,
                          apps, times, entry.stamp])
            }
        } catch { NSLog("ironpet: journal write failed: \(error.localizedDescription)") }
    }

    package func entry(_ day: String) -> JournalEntry? {
        read("SELECT \(Self.columns) FROM journal_entry WHERE day = ?", [day]).first
    }

    /// The entries from `first` to `last` (day keys, both included), oldest first.
    package func entries(from first: String, to last: String) -> [JournalEntry] {
        read("SELECT \(Self.columns) FROM journal_entry WHERE day >= ? AND day <= ? ORDER BY day", [first, last])
    }

    /// The newest entries first.
    package func recent(limit: Int = 400) -> [JournalEntry] {
        read("SELECT \(Self.columns) FROM journal_entry ORDER BY day DESC LIMIT ?", [limit])
    }

    /// Entries that are still live, newest first. The job finishes the ones from earlier days.
    package func live() -> [JournalEntry] {
        read("SELECT \(Self.columns) FROM journal_entry WHERE finalized = 0 ORDER BY day DESC", [])
    }

    /// Deletes entries older than `days` days. Returns how many went.
    @discardableResult
    package func prune(olderThanDays days: Int, now: Date = Date(), calendar: Calendar = .current) -> Int {
        guard let cutoff = calendar.date(byAdding: .day, value: -days, to: now) else { return 0 }
        let key = JournalDay.key(cutoff, calendar: calendar)
        let before = count
        do { try database.write { try $0.execute("DELETE FROM journal_entry WHERE day < ?", [key]) } } catch {
            NSLog("ironpet: journal prune failed: \(error.localizedDescription)")
        }
        return before - count
    }

    package func clear() {
        do { try database.write { try $0.execute("DELETE FROM journal_entry") } } catch { NSLog("ironpet: journal clear failed: \(error.localizedDescription)") }
    }

    package var count: Int {
        ((try? database.read { try $0.rows("SELECT COUNT(*) FROM journal_entry") })?.first?.first as? Int64).map(Int.init) ?? 0
    }

    private static let columns = "day, body, finalized, updated, screen, apps, times, stamp"

    private func read(_ sql: String, _ args: [Database.Value]) -> [JournalEntry] {
        let rows = (try? database.read { try $0.rows(sql, args) }) ?? []
        let decoder = JSONDecoder()
        return rows.compactMap { row in
            guard let day = row[0] as? String, let body = row[1] as? String, let updated = row[3] as? Double else { return nil }
            return JournalEntry(day: day, body: body, finalized: (row[2] as? Int64) == 1, updated: Date(timeIntervalSince1970: updated),
                                screenRecorded: (row[4] as? Int64) == 1,
                                topApps: (row[5] as? String).flatMap { try? decoder.decode([JournalApp].self, from: Data($0.utf8)) } ?? [],
                                times: (row[6] as? String).flatMap { try? decoder.decode([JournalTime].self, from: Data($0.utf8)) } ?? [],
                                stamp: row[7] as? String ?? "")
        }
    }
}
