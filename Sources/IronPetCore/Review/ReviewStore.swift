import Foundation

/// The weekly reviews and what came of their suggestions, in the shared database. One row per week, and one row per routine the
/// review proposed, which is how a dismissed routine stays dismissed until the time on it grows.
package final class ReviewStore: @unchecked Sendable {
    package static let migrations: [Database.Migration] = [
        .init(607, "review: weekly reports, the routines they proposed and small flags", sql: """
            CREATE TABLE review_report(week TEXT PRIMARY KEY, week_start REAL NOT NULL, posted REAL NOT NULL, active_minutes INTEGER NOT NULL,
                                       previous_minutes INTEGER, report TEXT NOT NULL, routines TEXT NOT NULL) WITHOUT ROWID;
            CREATE TABLE review_routine(key TEXT PRIMARY KEY, title TEXT NOT NULL, minutes INTEGER NOT NULL, item TEXT, week TEXT NOT NULL,
                                        dismissed INTEGER NOT NULL DEFAULT 0) WITHOUT ROWID;
            CREATE TABLE review_flag(key TEXT PRIMARY KEY, at REAL NOT NULL) WITHOUT ROWID;
            """),
    ]

    package let database: Database

    package init(database: Database) { self.database = database }

    // MARK: Reports

    /// Keeps the report of a week. A second report for the same week replaces the first.
    package func save(_ record: WeeklyReviewRecord) {
        let routines = (try? JSONEncoder().encode(record.routines)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        try? database.write { db in
            try db.execute("INSERT OR REPLACE INTO review_report(week, week_start, posted, active_minutes, previous_minutes, report, routines) VALUES(?, ?, ?, ?, ?, ?, ?)",
                           [record.id, record.weekStart.timeIntervalSince1970, record.postedAt.timeIntervalSince1970, record.activeMinutes,
                            record.previousMinutes, record.report, routines])
        }
    }

    /// Every kept review, newest week first.
    package func reviews() -> [WeeklyReviewRecord] {
        let rows = (try? database.read {
            try $0.rows("SELECT week, week_start, posted, active_minutes, previous_minutes, report, routines FROM review_report ORDER BY week_start DESC")
        }) ?? []
        return rows.compactMap { row in
            guard let week = row[0] as? String, let start = row[1] as? Double, let posted = row[2] as? Double, let active = row[3] as? Int64,
                  let report = row[5] as? String, let json = row[6] as? String else { return nil }
            let routines = (try? JSONDecoder().decode([ReviewRoutine].self, from: Data(json.utf8))) ?? []
            return WeeklyReviewRecord(id: week, weekStart: Date(timeIntervalSince1970: start), postedAt: Date(timeIntervalSince1970: posted),
                                      activeMinutes: Int(active), previousMinutes: (row[4] as? Int64).map(Int.init), report: report, routines: routines)
        }
    }

    // MARK: Routines

    package struct Filed: Equatable {
        package var key: String
        package var minutes: Int
        package var item: String?
        package var week: String
        package var dismissed: Bool
    }

    package func filed(_ key: String) -> Filed? {
        let rows = (try? database.read { try $0.rows("SELECT key, minutes, item, week, dismissed FROM review_routine WHERE key = ?", [key]) }) ?? []
        guard let row = rows.first, let key = row[0] as? String, let minutes = row[1] as? Int64, let week = row[3] as? String else { return nil }
        return Filed(key: key, minutes: Int(minutes), item: row[2] as? String, week: week, dismissed: (row[4] as? Int64) == 1)
    }

    /// Notes that a routine was proposed as the inbox item `item`, with the minutes the review measured on it.
    package func markFiled(key: String, title: String, minutes: Int, item: String?, week: String) {
        try? database.write { db in
            try db.execute("INSERT OR REPLACE INTO review_routine(key, title, minutes, item, week, dismissed) VALUES(?, ?, ?, ?, ?, 0)",
                           [key, title, minutes, item, week])
        }
    }

    package func markDismissed(_ key: String) {
        try? database.write { try $0.execute("UPDATE review_routine SET dismissed = 1 WHERE key = ?", [key]) }
    }

    /// Every routine that was proposed and has not been marked dismissed.
    package func openRoutines() -> [Filed] {
        let rows = (try? database.read { try $0.rows("SELECT key, minutes, item, week, dismissed FROM review_routine WHERE dismissed = 0") }) ?? []
        return rows.compactMap { row in
            guard let key = row[0] as? String, let minutes = row[1] as? Int64, let week = row[3] as? String else { return nil }
            return Filed(key: key, minutes: Int(minutes), item: row[2] as? String, week: week, dismissed: false)
        }
    }

    // MARK: Flags

    package func flag(_ key: String) -> Bool {
        ((try? database.read { try $0.rows("SELECT 1 FROM review_flag WHERE key = ?", [key]) }) ?? []).isEmpty == false
    }

    package func setFlag(_ key: String, at: Date = Date()) {
        try? database.write { try $0.execute("INSERT OR REPLACE INTO review_flag(key, at) VALUES(?, ?)", [key, at.timeIntervalSince1970]) }
    }

    package func clearFlag(_ key: String) {
        try? database.write { try $0.execute("DELETE FROM review_flag WHERE key = ?", [key]) }
    }

    // MARK: Inbox review stamps

    /// The flag rows of the inbox review start with this, then the item id. A stamp is when the review last checked an item, which a
    /// note cannot say because a run whose finding is unchanged adds no note.
    private static let inboxPrefix = "inbox-review:"

    /// When the inbox review last checked `item`, or nil when it never did.
    package func inboxReviewed(_ item: String) -> Date? {
        let rows = (try? database.read { try $0.rows("SELECT at FROM review_flag WHERE key = ?", [Self.inboxPrefix + item]) }) ?? []
        return (rows.first?.first as? Double).map(Date.init(timeIntervalSince1970:))
    }

    package func markInboxReviewed(_ items: [String], at: Date) {
        try? database.write { db in
            for item in items {
                try db.execute("INSERT OR REPLACE INTO review_flag(key, at) VALUES(?, ?)", [Self.inboxPrefix + item, at.timeIntervalSince1970])
            }
        }
    }

    /// Forgets the stamps of items that are no longer open, so the table holds only what the inbox holds.
    package func forgetInboxReviews(except open: Set<String>) {
        try? database.write { db in
            let rows = try db.rows("SELECT key FROM review_flag WHERE key LIKE ?", [Self.inboxPrefix + "%"])
            for key in rows.compactMap({ $0.first as? String }) where !open.contains(String(key.dropFirst(Self.inboxPrefix.count))) {
                try db.execute("DELETE FROM review_flag WHERE key = ?", [key])
            }
        }
    }

    // MARK: Retention

    /// Deletes reviews and routines of weeks that started before the retention window, as capture does.
    @discardableResult
    package func prune(olderThanDays days: Int, now: Date = Date()) -> Int {
        let cutoff = now.timeIntervalSince1970 - Double(days) * 86_400
        return (try? database.write { db in
            let removed = try db.rows("SELECT COUNT(*) FROM review_report WHERE week_start < ?", [cutoff]).first?.first as? Int64 ?? 0
            try db.execute("DELETE FROM review_report WHERE week_start < ?", [cutoff])
            return Int(removed)
        }) ?? 0
    }
}
