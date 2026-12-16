import Foundation

/// The voice word list as database records, kept in step with the change log so every paired device gets the same list.
///
/// A device keeps its list in the `word_terms` table, one row per term under the lower-cased term. Each term is also a `word_term`
/// record in the change log with one field, `value`, that holds the whole term (term, misheard forms, source, time) as JSON text.
/// One field means two devices that change the same term compare one version, so the newer write wins for the whole term. The log holds
/// `value` only sealed (`SyncSeal`), so neither the term nor its misheard forms are in `ironpet.db`'s change log as plain text.
///
/// A change made here is written to the table and logged by `WordTerms.log`. A change that arrives by sync is written to the table
/// inside the merge's transaction (`apply`), from the merged field in `sync_versions`. A deleted term can come back: it is revivable
/// (`SyncLog.revivable`), so adding it again after a delete wins when its version is above the tombstone.
package enum WordTerms {
    package static let field = "value"

    /// Numbered above every other migration, on the Mac and on the phone.
    package static let migrations: [Database.Migration] = [
        .init(646, "word list: terms and misheard forms that sync between devices", sql: """
            CREATE TABLE word_terms(id TEXT PRIMARY KEY, term TEXT NOT NULL, misheard TEXT NOT NULL, source TEXT NOT NULL, updated REAL NOT NULL) WITHOUT ROWID;
            """),
    ]

    // MARK: Table

    package static func all(_ db: Database.Connection) throws -> [WordTerm] {
        try db.rows("SELECT term, misheard, source, updated FROM word_terms ORDER BY updated, id").compactMap(term)
    }

    private static func term(_ row: [Database.Value]) -> WordTerm? {
        guard let term = row[0] as? String, let forms = row[1] as? String, let source = row[2] as? String else { return nil }
        let list = (try? JSONDecoder().decode([String].self, from: Data(forms.utf8))) ?? []
        return WordTerm(term: term, misheard: list, source: WordTerm.Source(rawValue: source) ?? .hand,
                        updated: Date(timeIntervalSince1970: (row[3] as? Double) ?? 0))
    }

    package static func put(_ db: Database.Connection, _ term: WordTerm) throws {
        try db.execute("""
            INSERT INTO word_terms(id, term, misheard, source, updated) VALUES(?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET term = excluded.term, misheard = excluded.misheard, source = excluded.source, updated = excluded.updated
            """, [term.id, term.term, formsText(term.misheard), term.source.rawValue, term.updated.timeIntervalSince1970])
    }

    package static func remove(_ db: Database.Connection, _ id: String) throws {
        try db.execute("DELETE FROM word_terms WHERE id = ?", [id])
    }

    private static func formsText(_ forms: [String]) -> String {
        (try? JSONEncoder().encode(forms)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }

    // MARK: Log

    /// The text a term is logged under: JSON with sorted keys, so equal terms give equal text and the log skips a write that changed nothing.
    static func valueText(_ term: WordTerm) -> String {
        let object: [String: Any] = ["term": term.term, "misheard": term.misheard, "source": term.source.rawValue,
                                     "updated": Int64((term.updated.timeIntervalSince1970 * 1000).rounded())]
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    private static func parse(_ text: String) -> WordTerm? {
        let object = SyncLog.object(text)
        guard let term = object["term"] as? String, !term.isEmpty else { return nil }
        let forms = (object["misheard"] as? [String]) ?? []
        let source = (object["source"] as? String).flatMap(WordTerm.Source.init(rawValue:)) ?? .hand
        let ms = (object["updated"] as? NSNumber)?.doubleValue ?? 0
        return WordTerm(term: term, misheard: forms, source: source, updated: Date(timeIntervalSince1970: ms / 1000))
    }

    /// Logs `term` as this device's change. Throws `SyncSeal.Unavailable` while the sealing key is not loaded; `catchUp` logs it later.
    /// Call it inside a `Database.write`. Does nothing for a database without a change log.
    package static func log(_ db: Database.Connection, _ term: WordTerm, now: Date = Date()) throws {
        try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.wordTerm, id: term.id, fields: [(field, valueText(term))]), agent: nil, now: now)
    }

    package static func logDelete(_ db: Database.Connection, _ id: String, now: Date = Date()) throws {
        try SyncLog.logDelete(db, SyncLog.wordTerm, id, agent: nil, now: now)
    }

    /// Logs the terms in the table that the log lacks or holds in another form. Every row of the table is live: a delete removes the row,
    /// here and in `apply`. Logging a term that is already logged as it is writes nothing.
    package static func catchUp(_ db: Database.Connection) throws {
        for term in try all(db) { try log(db, term) }
    }

    /// Whether the log holds `id` as deleted, for instance by a peer. The import of an old word list file skips such a term.
    package static func isDeleted(_ db: Database.Connection, _ id: String) throws -> Bool {
        let tombstone = try SyncLog.version(db, SyncLog.wordTerm, id, "")
        return SyncLog.deleted(SyncLog.wordTerm, tombstone: tombstone, field: { try? SyncLog.version(db, SyncLog.wordTerm, id, $0) })
    }

    // MARK: Merged changes

    /// Writes the terms `ids` name into the table from their merged field in the log, or deletes the row of a deleted term. Call it
    /// in the `Database.write` of the merge. Throws `SyncSeal.Unavailable` when the field cannot be opened, so the batch is retried.
    package static func apply(_ db: Database.Connection, _ ids: [String]) throws {
        for id in Set(ids).sorted() {
            let rows = try db.rows("SELECT field, value FROM sync_versions WHERE record_type = ? AND record_id = ?", [SyncLog.wordTerm, id])
            var sealed: String?
            for row in rows {
                if let name = row[0] as? String, name == field, let value = row[1] as? String { sealed = value }
            }
            if try isDeleted(db, id) {
                try remove(db, id)
            } else if let sealed {
                let opened = try db.opened(SyncLog.wordTerm, field, sealed)
                if let text = SyncLog.value(opened) as? String, let term = parse(text) { try put(db, term) }
            }
        }
    }
}
