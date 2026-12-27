import Foundation

/// Stores meeting transcripts, summaries, notes, titles, speaker suggestions, and sync refs in `ironpet.db` (#1148 PR 4).
///
/// Audio files (`audio.m4a`, `mic-NNN.wav`, `them-NNN.wav`, `room-NNN.wav`) stay as files under `~/.ironpet/meetings/<id>/`.
/// When `database` is nil (in unit tests that exercise folder-only fixtures), methods fall back to reading/writing files in `folder`.
package enum MeetingStore {
    package nonisolated(unsafe) static var database: Database?

    /// Text/metadata files that move from `meetings/<id>/` into the `meetings` table.
    /// Audio files (`audio.m4a`, `*.wav`, `audio.removed`) are intentionally NOT in this list.
    package static let migratedFileNames = [
        "transcript.md",
        "summary.md",
        "transcript.prev.md",
        "summary.prev.md",
        MeetingSuggestions.titleFileName,
        MeetingNotes.fileName,
        MeetingSuggestions.fileName,
        "meeting.id",
    ]

    /// Schema migration 656: meeting transcripts, summaries, notes, titles, and speaker suggestions in `ironpet.db` (#1148 PR 4).
    package static let migrations: [Database.Migration] = [
        .init(656, "meetings", sql: """
            CREATE TABLE meetings (
                id TEXT PRIMARY KEY,
                date REAL NOT NULL,
                title TEXT,
                transcript TEXT,
                summary TEXT,
                transcript_prev TEXT,
                summary_prev TEXT,
                notes TEXT,
                suggestions_json TEXT,
                meeting_ref TEXT,
                is_room INTEGER NOT NULL DEFAULT 0,
                updated_at REAL NOT NULL
            );
            CREATE INDEX idx_meetings_date ON meetings(date DESC);
        """)
    ]

    package struct Row: Equatable, Sendable {
        package var id: String
        package var date: Date
        package var title: String?
        package var transcript: String?
        package var summary: String?
        package var transcriptPrev: String?
        package var summaryPrev: String?
        package var notes: String?
        package var suggestionsJSON: String?
        package var meetingRef: String?
        package var isRoom: Bool
        package var updatedAt: Date
    }

    // MARK: - Queries

    package static func row(id: String, in db: Database? = database) -> Row? {
        guard let db else { return nil }
        guard let raw = (try? db.read { conn in
            try conn.rows("""
                SELECT id, date, title, transcript, summary, transcript_prev, summary_prev,
                       notes, suggestions_json, meeting_ref, is_room, updated_at
                FROM meetings WHERE id = ?
            """, [id]).first
        }) ?? nil else { return nil }
        return decodeRow(raw)
    }

    package static func allRows(in db: Database? = database) -> [Row] {
        guard let db else { return [] }
        let rows = (try? db.read { conn in
            try conn.rows("""
                SELECT id, date, title, transcript, summary, transcript_prev, summary_prev,
                       notes, suggestions_json, meeting_ref, is_room, updated_at
                FROM meetings ORDER BY date DESC, id DESC
            """)
        }) ?? []
        return rows.compactMap(decodeRow)
    }

    /// What the meeting list needs of one row, without the texts: the start of the summary or, with no summary, of the transcript.
    package struct ListRow: Equatable, Sendable {
        package var id: String
        package var date: Date
        package var title: String?
        package var isRoom: Bool
        package var hasSummary: Bool
        package var hasTranscript: Bool
        /// The first `previewLength` characters of the summary, or of the transcript when there is no summary.
        package var head: String?
        package var meetingRef: String?
        package var suggestionsJSON: String?

        package init(id: String, date: Date, title: String?, isRoom: Bool, hasSummary: Bool, hasTranscript: Bool, head: String?,
                     meetingRef: String?, suggestionsJSON: String?) {
            self.id = id
            self.date = date
            self.title = title
            self.isRoom = isRoom
            self.hasSummary = hasSummary
            self.hasTranscript = hasTranscript
            self.head = head
            self.meetingRef = meetingRef
            self.suggestionsJSON = suggestionsJSON
        }
    }

    /// How many characters of a text the list reads to find the preview line.
    package static let previewLength = 4096

    /// Every meeting for the list, newest first. SQLite cuts the texts, so a long transcript is not copied out of the database.
    /// `allRows` stays for callers that need the whole text.
    package static func listRows(in db: Database? = database) -> [ListRow] {
        guard let db else { return [] }
        let rows = (try? db.read { conn in
            try conn.rows("""
                SELECT id, date, title, is_room, summary IS NOT NULL, transcript IS NOT NULL,
                       CASE WHEN summary IS NOT NULL THEN substr(summary, 1, \(previewLength))
                            ELSE substr(transcript, 1, \(previewLength)) END,
                       meeting_ref, suggestions_json
                FROM meetings ORDER BY date DESC, id DESC
            """)
        }) ?? []
        return rows.compactMap { raw in
            guard raw.count >= 9, let id = raw[0] as? String, let date = raw[1] as? Double else { return nil }
            return ListRow(id: id, date: Date(timeIntervalSince1970: date), title: raw[2] as? String, isRoom: ((raw[3] as? Int64) ?? 0) != 0,
                           hasSummary: ((raw[4] as? Int64) ?? 0) != 0, hasTranscript: ((raw[5] as? Int64) ?? 0) != 0, head: raw[6] as? String,
                           meetingRef: raw[7] as? String, suggestionsJSON: raw[8] as? String)
        }
    }

    package static func delete(id: String, in db: Database? = database) {
        guard let db else { return }
        _ = try? db.write { conn in
            try conn.execute("DELETE FROM meetings WHERE id = ?", [id])
        }
    }

    // MARK: - Transcript & Summary

    package static func hasTranscript(_ folder: URL) -> Bool {
        if let db = database {
            return row(id: folder.lastPathComponent, in: db)?.transcript != nil
        }
        return FileManager.default.fileExists(atPath: folder.appendingPathComponent("transcript.md").path)
    }

    package static func hasSummary(_ folder: URL) -> Bool {
        if let db = database {
            return row(id: folder.lastPathComponent, in: db)?.summary != nil
        }
        return FileManager.default.fileExists(atPath: folder.appendingPathComponent("summary.md").path)
    }

    package static func readTranscript(_ folder: URL) -> String? {
        if let db = database {
            if let text = row(id: folder.lastPathComponent, in: db)?.transcript { return text }
        }
        return try? String(contentsOf: folder.appendingPathComponent("transcript.md"), encoding: .utf8)
    }

    package static func writeTranscript(_ text: String, in folder: URL, date: Date? = nil, isRoom: Bool? = nil) throws {
        if let db = database {
            let id = folder.lastPathComponent
            let meetingDate = date ?? parseDate(folderName: id) ?? Date()
            let room = isRoom ?? Self.isRoomTranscript(text)
            try upsert(id: id, date: meetingDate, in: db) { existing in
                var next = existing
                next.transcript = text
                if isRoom != nil || room { next.isRoom = room }
                return next
            }
            return
        }
        try text.write(to: folder.appendingPathComponent("transcript.md"), atomically: true, encoding: .utf8)
    }

    package static func readSummary(_ folder: URL) -> String? {
        if let db = database {
            if let text = row(id: folder.lastPathComponent, in: db)?.summary { return text }
        }
        return try? String(contentsOf: folder.appendingPathComponent("summary.md"), encoding: .utf8)
    }

    package static func writeSummary(_ text: String, in folder: URL, date: Date? = nil) throws {
        if let db = database {
            let id = folder.lastPathComponent
            let meetingDate = date ?? parseDate(folderName: id) ?? Date()
            try upsert(id: id, date: meetingDate, in: db) { existing in
                var next = existing
                next.summary = text
                return next
            }
            return
        }
        try text.write(to: folder.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
    }

    package static func readTranscriptPrev(_ folder: URL) -> String? {
        if let db = database {
            return row(id: folder.lastPathComponent, in: db)?.transcriptPrev
        }
        return try? String(contentsOf: folder.appendingPathComponent("transcript.prev.md"), encoding: .utf8)
    }

    package static func writeTranscriptPrev(_ text: String, in folder: URL) throws {
        if let db = database {
            let id = folder.lastPathComponent
            try upsert(id: id, date: parseDate(folderName: id) ?? Date(), in: db) { existing in
                var next = existing
                next.transcriptPrev = text
                return next
            }
            return
        }
        try text.write(to: folder.appendingPathComponent("transcript.prev.md"), atomically: true, encoding: .utf8)
    }

    package static func readSummaryPrev(_ folder: URL) -> String? {
        if let db = database {
            return row(id: folder.lastPathComponent, in: db)?.summaryPrev
        }
        return try? String(contentsOf: folder.appendingPathComponent("summary.prev.md"), encoding: .utf8)
    }

    package static func writeSummaryPrev(_ text: String, in folder: URL) throws {
        if let db = database {
            let id = folder.lastPathComponent
            try upsert(id: id, date: parseDate(folderName: id) ?? Date(), in: db) { existing in
                var next = existing
                next.summaryPrev = text
                return next
            }
            return
        }
        try text.write(to: folder.appendingPathComponent("summary.prev.md"), atomically: true, encoding: .utf8)
    }

    // MARK: - Notes, Title, Suggestions, Ref

    package static func readNotes(_ folder: URL) -> String? {
        guard let db = database else { return nil }
        return row(id: folder.lastPathComponent, in: db)?.notes
    }

    package static func saveNotes(_ text: String, in folder: URL) throws -> Bool {
        guard let db = database else { return false }
        let id = folder.lastPathComponent
        let existing = row(id: id, in: db)
        let old = existing?.notes
        guard old != text, old != nil || !text.isEmpty else { return false }
        try upsert(id: id, date: parseDate(folderName: id) ?? Date(), in: db) { r in
            var next = r
            next.notes = text
            return next
        }
        return true
    }

    package static func readTitle(_ folder: URL) -> String? {
        guard let db = database else { return nil }
        guard let title = row(id: folder.lastPathComponent, in: db)?.title?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else { return nil }
        return title
    }

    package static func setTitle(_ title: String?, in folder: URL) throws {
        guard let db = database else { return }
        let id = folder.lastPathComponent
        try upsert(id: id, date: parseDate(folderName: id) ?? Date(), in: db) { r in
            var next = r
            next.title = title
            return next
        }
    }

    package static func readSuggestions(_ folder: URL) -> MeetingSuggestions? {
        guard let db = database else { return nil }
        guard let json = row(id: folder.lastPathComponent, in: db)?.suggestionsJSON,
              let value = try? JSONDecoder().decode(MeetingSuggestions.self, from: Data(json.utf8)) else {
            return MeetingSuggestions()
        }
        return value
    }

    package static func saveSuggestions(_ suggestions: MeetingSuggestions, in folder: URL) {
        guard let db = database else { return }
        let id = folder.lastPathComponent
        let json: String?
        if suggestions.isEmpty {
            json = nil
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            json = (try? encoder.encode(suggestions)).flatMap { String(data: $0, encoding: .utf8) }
        }
        _ = try? upsert(id: id, date: parseDate(folderName: id) ?? Date(), in: db) { r in
            var next = r
            next.suggestionsJSON = json
            return next
        }
    }

    package static func readRef(_ folder: URL) -> String? {
        guard let db = database else { return nil }
        return row(id: folder.lastPathComponent, in: db)?.meetingRef
    }

    package static func writeRef(_ ref: String, in folder: URL) {
        guard let db = database else { return }
        let id = folder.lastPathComponent
        _ = try? upsert(id: id, date: parseDate(folderName: id) ?? Date(), in: db) { r in
            var next = r
            next.meetingRef = ref
            return next
        }
    }

    // MARK: - Migration Import

    /// Reads all text/metadata files from a meeting folder and imports them into `database`.
    /// Returns the imported row, or nil if the folder has none of the migrated files.
    package static func importFolder(_ folder: URL, into database: Database, now: Date = Date()) throws -> Row? {
        let id = folder.lastPathComponent
        guard let meetingDate = parseDate(folderName: id) else { return nil }
        let transcript = try? String(contentsOf: folder.appendingPathComponent("transcript.md"), encoding: .utf8)
        let summary = try? String(contentsOf: folder.appendingPathComponent("summary.md"), encoding: .utf8)
        let transcriptPrev = try? String(contentsOf: folder.appendingPathComponent("transcript.prev.md"), encoding: .utf8)
        let summaryPrev = try? String(contentsOf: folder.appendingPathComponent("summary.prev.md"), encoding: .utf8)
        let rawTitle = (try? String(contentsOf: folder.appendingPathComponent(MeetingSuggestions.titleFileName), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (rawTitle?.isEmpty == false) ? rawTitle : nil
        let notes = try? String(contentsOf: folder.appendingPathComponent(MeetingNotes.fileName), encoding: .utf8)
        let suggestionsJSON = try? String(contentsOf: folder.appendingPathComponent(MeetingSuggestions.fileName), encoding: .utf8)
        let rawRef = (try? String(contentsOf: folder.appendingPathComponent("meeting.id"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let ref = (rawRef?.isEmpty == false) ? rawRef : nil

        let hasAny = transcript != nil || summary != nil || transcriptPrev != nil || summaryPrev != nil
            || title != nil || notes != nil || suggestionsJSON != nil || ref != nil
        guard hasAny else { return nil }

        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let isRoom = files.contains { $0.hasPrefix("room-") && $0.hasSuffix(".wav") }
            || (transcript.map(Self.isRoomTranscript) ?? false)

        let imported = Row(
            id: id,
            date: meetingDate,
            title: title,
            transcript: transcript,
            summary: summary,
            transcriptPrev: transcriptPrev,
            summaryPrev: summaryPrev,
            notes: notes,
            suggestionsJSON: suggestionsJSON,
            meetingRef: ref,
            isRoom: isRoom,
            updatedAt: now
        )
        try writeRow(imported, in: database)
        return imported
    }

    // MARK: - Helpers

    private static func isRoomTranscript(_ text: String) -> Bool {
        guard let first = text.prefix(4096).components(separatedBy: "\n").first,
              first.hasPrefix("# Meeting "), first.hasSuffix(")"),
              let open = first.firstIndex(of: "(") else { return false }
        let app = String(first[first.index(after: open)..<first.index(before: first.endIndex)])
        return app == AudioApps.roomMeetingName
    }

    package static func parseDate(folderName: String) -> Date? {
        let parts = folderName.split(separator: "-")
        guard parts.count == 4 || parts.count == 5, parts.dropFirst(4).allSatisfy({ Int($0) != nil }) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        return formatter.date(from: parts.prefix(4).joined(separator: "-"))
    }

    @discardableResult
    static func upsert(id: String, date: Date, in db: Database, now: Date = Date(), mutate: (Row) -> Row) throws -> Row {
        let existing = row(id: id, in: db) ?? Row(
            id: id, date: date, title: nil, transcript: nil, summary: nil,
            transcriptPrev: nil, summaryPrev: nil, notes: nil, suggestionsJSON: nil,
            meetingRef: nil, isRoom: false, updatedAt: now
        )
        var next = mutate(existing)
        next.updatedAt = now
        try writeRow(next, in: db)
        return next
    }

    private static func writeRow(_ r: Row, in db: Database) throws {
        try db.write { conn in
            try conn.execute("""
                INSERT INTO meetings (
                    id, date, title, transcript, summary, transcript_prev, summary_prev,
                    notes, suggestions_json, meeting_ref, is_room, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    date = excluded.date,
                    title = excluded.title,
                    transcript = excluded.transcript,
                    summary = excluded.summary,
                    transcript_prev = excluded.transcript_prev,
                    summary_prev = excluded.summary_prev,
                    notes = excluded.notes,
                    suggestions_json = excluded.suggestions_json,
                    meeting_ref = excluded.meeting_ref,
                    is_room = excluded.is_room,
                    updated_at = excluded.updated_at
            """, [
                r.id, r.date.timeIntervalSince1970, r.title, r.transcript, r.summary,
                r.transcriptPrev, r.summaryPrev, r.notes, r.suggestionsJSON, r.meetingRef,
                Int64(r.isRoom ? 1 : 0), r.updatedAt.timeIntervalSince1970
            ])
        }
    }

    private static func decodeRow(_ raw: [Database.Value]) -> Row? {
        guard raw.count >= 12,
              let id = raw[0] as? String,
              let date = raw[1] as? Double,
              let updatedAt = raw[11] as? Double else { return nil }
        return Row(
            id: id,
            date: Date(timeIntervalSince1970: date),
            title: raw[2] as? String,
            transcript: raw[3] as? String,
            summary: raw[4] as? String,
            transcriptPrev: raw[5] as? String,
            summaryPrev: raw[6] as? String,
            notes: raw[7] as? String,
            suggestionsJSON: raw[8] as? String,
            meetingRef: raw[9] as? String,
            isRoom: ((raw[10] as? Int64) ?? 0) != 0,
            updatedAt: Date(timeIntervalSince1970: updatedAt)
        )
    }
}
