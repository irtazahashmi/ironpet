import Foundation

/// A meeting as the phone keeps it: the copy of a meeting the server holds, or one the phone recorded and the server has not processed.
public struct LocalMeeting: Codable, Equatable, Identifiable, Sendable {
    public struct Line: Codable, Equatable, Sendable {
        /// Seconds from the start of the meeting.
        public var start: TimeInterval
        public var speakerID: Int?
        /// The name shown for the line: a stored or given name, "Speaker 2", or "Room" when no voices were told apart.
        public var speaker: String
        public var text: String

        public init(start: TimeInterval, speakerID: Int?, speaker: String, text: String) {
            self.start = start; self.speakerID = speakerID; self.speaker = speaker; self.text = text
        }
    }

    public struct Speaker: Codable, Equatable, Identifiable, Sendable {
        public var id: Int
        public var name: String?
        public var seconds: TimeInterval
        /// The voice, kept so naming a speaker later can teach it.
        public var centroid: [Float]
        public var label: String { name ?? "Speaker \(id)" }

        public init(id: Int, name: String? = nil, seconds: TimeInterval, centroid: [Float]) {
            self.id = id; self.name = name; self.seconds = seconds; self.centroid = centroid
        }
    }

    public var id: String
    public var startedAt: Date
    public var duration: TimeInterval
    public var lines: [Line]
    public var speakers: [Speaker]
    public var summary: String?
    /// Why there is no summary, in words for the screen.
    public var summaryError: String?
    /// The node id of the device that recorded it. Nil until the store saves the meeting, which sets this phone's node.
    public var recorder: String?
    /// The id the change log knows it by, `meeting_` and 12 hex digits, the same on every device. The store assigns it on the first save.
    /// `id` stays the recording's id.
    public var ref: String?
    /// The name the user gave it, on any device. Nil until then, and the screen shows the date.
    public var title: String?
    /// `transcript.md` of a meeting another device recorded, as that device logged it. Such a meeting has no `lines` or `speakers` here.
    public var syncedTranscript: String?
    /// What the user typed about the meeting, on any device.
    public var notes: String?

    /// A meeting this phone recorded and has not processed: no text, no summary and no reason for none. It waits for the device that
    /// processes it, which sends the text back through sync.
    public var isWaiting: Bool { lines.isEmpty && summary == nil && summaryError == nil && syncedTranscript == nil }

    public init(id: String, startedAt: Date, duration: TimeInterval, lines: [Line], speakers: [Speaker], summary: String? = nil, summaryError: String? = nil,
                recorder: String? = nil, ref: String? = nil, title: String? = nil, syncedTranscript: String? = nil,
                notes: String? = nil) {
        self.id = id; self.startedAt = startedAt; self.duration = duration; self.lines = lines; self.speakers = speakers
        self.summary = summary; self.summaryError = summaryError
        self.recorder = recorder; self.ref = ref; self.title = title; self.syncedTranscript = syncedTranscript
        self.notes = notes
    }

    /// `transcript.md` as the Mac writes it.
    public var transcript: String {
        if let syncedTranscript { return syncedTranscript }
        return MeetingTranscript.render(startedAt: startedAt, appName: "iPhone", lines: lines.map {
            MeetingLine(track: .room, start: $0.start, text: $0.text, speakerId: $0.speakerID, speaker: $0.speaker)
        })
    }
}

/// The meetings of a standalone phone, newest first, in `StandaloneDatabase`.
///
/// Each meeting is a `meeting` record in the change log, as on the Mac: the recording device's node id, the start and the length, the
/// title, and the transcript (`transcript.md` as the Mac writes it) and the summary as text. The speakers' voices and the recording are
/// kept on the phone and never logged. A meeting another device recorded is stored from the log and never logged back, except a title
/// this phone gives it.
// @unchecked Sendable: the only state is the `Database`, which runs every write on its own serial queue.
public final class LocalMeetingStore: @unchecked Sendable {
    package let database: Database

    public init(database: StandaloneDatabase) { self.database = database.database }

    /// The columns of migration 641, which logs every meeting before later columns exist.
    static let columnsBeforeNotes = "id, started_at, duration, lines, speakers, summary, summary_error, recorder, title, transcript, ref"
    static let columns = columnsBeforeNotes + ", notes"

    public func meetings() -> [LocalMeeting] {
        do {
            return try database.read { db in
                try db.rows("SELECT \(Self.columns) FROM standalone_meetings ORDER BY started_at DESC")
                    .compactMap(Self.meeting)
            }
        } catch {
            NSLog("ironpet: cannot read the standalone meetings: \(error.localizedDescription)")
            return []
        }
    }

    /// The id the change log knows a meeting by, which names its audio file.
    public func ref(id: String) -> String? {
        (try? database.read { try $0.rows("SELECT ref FROM standalone_meetings WHERE id = ?", [id]).first?.first as? String }) ?? nil
    }

    /// False when the database runs on memory only, because its file could not be opened.
    var isAvailable: Bool { database.unavailableReason == nil }

    /// Returns false when the meeting is not on disk: the write failed, or the database runs on memory only because its file could not
    /// be opened.
    @discardableResult
    public func save(_ meeting: LocalMeeting) -> Bool {
        guard perform("save a meeting", { try Self.write(meeting, $0) }) else { return false }
        return isAvailable
    }

    public func delete(id: String) {
        perform("delete a meeting") { db in
            guard let row = try db.rows("SELECT ref FROM standalone_meetings WHERE id = ?", [id]).first else { return }
            try db.execute("DELETE FROM standalone_meetings WHERE id = ?", [id])
            try SyncLog.logDelete(db, SyncLog.meeting, (row[0] as? String) ?? id, agent: .default)
        }
    }

    /// Gives a meeting a title, or clears it with nil or blank text, whichever device recorded it. Only the title is logged.
    public func rename(id: String, title: String?) {
        let title = title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        perform("rename a meeting") { db in
            guard let row = try db.rows("SELECT ref FROM standalone_meetings WHERE id = ?", [id]).first, let ref = row[0] as? String else { return }
            try db.execute("UPDATE standalone_meetings SET title = ? WHERE id = ?", [title, id])
            try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.meeting, id: ref, fields: [("title", title)]), agent: .default)
        }
    }

    /// Saves the notes of a meeting, whichever device recorded it. Only the notes are logged.
    public func setNotes(id: String, _ notes: String) {
        perform("save the notes of a meeting") { db in
            guard let row = try db.rows("SELECT ref, notes FROM standalone_meetings WHERE id = ?", [id]).first, let ref = row[0] as? String,
                  notes != (row[1] as? String ?? "") else { return }
            try db.execute("UPDATE standalone_meetings SET notes = ? WHERE id = ?", [notes, id])
            try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.meeting, id: ref, fields: [(MeetingNotes.field, notes)]), agent: .default)
        }
    }

    /// Updates one meeting in one transaction.
    func update(id: String, _ change: (inout LocalMeeting) -> Void) -> LocalMeeting? {
        var updated: LocalMeeting?
        perform("update a meeting") { db in
            guard let row = try db.rows("SELECT \(Self.columns) FROM standalone_meetings WHERE id = ?", [id]).first,
                  var meeting = Self.meeting(row) else { return }
            change(&meeting)
            try Self.write(meeting, db)
            updated = meeting
        }
        return updated
    }

    @discardableResult
    private func perform(_ what: String, _ body: (Database.Connection) throws -> Void) -> Bool {
        do {
            try database.write(body)
            return true
        } catch {
            NSLog("ironpet: cannot \(what): \(error.localizedDescription)")
            return false
        }
    }

    /// Saves the meeting. One this phone recorded is logged with all its fields; one another device recorded is kept as the log has it and
    /// is not logged, because the log already holds it.
    static func write(_ meeting: LocalMeeting, _ db: Database.Connection) throws {
        let encoder = JSONEncoder()
        guard let lines = String(data: try encoder.encode(meeting.lines), encoding: .utf8),
              let speakers = String(data: try encoder.encode(meeting.speakers), encoding: .utf8) else { return }
        let node = NodeIdentity.nodeID(db)
        let recorder = meeting.recorder ?? node
        let ref = try meeting.ref ?? (db.rows("SELECT ref FROM standalone_meetings WHERE id = ?", [meeting.id]).first?.first as? String) ?? newRef()
        try db.execute("""
            INSERT INTO standalone_meetings(id, started_at, duration, lines, speakers, summary, summary_error, recorder, title, transcript, ref, notes)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET started_at = excluded.started_at, duration = excluded.duration, lines = excluded.lines,
                speakers = excluded.speakers, summary = excluded.summary, summary_error = excluded.summary_error, recorder = excluded.recorder,
                title = excluded.title, transcript = excluded.transcript, ref = excluded.ref,
                notes = excluded.notes
            """, [meeting.id, meeting.startedAt.timeIntervalSince1970, meeting.duration, lines, speakers, meeting.summary, meeting.summaryError,
                  recorder, meeting.title, meeting.syncedTranscript, ref, meeting.notes])
        guard let recorder, recorder == node else { return }
        try SyncLog.log(db, snapshot(meeting, ref: ref, recorder: recorder), agent: .default)
    }

    /// A new `meeting_` id, as the Mac makes them (`RecordID`): 12 random hex digits, so two devices never make the same one.
    static func newRef() -> String {
        "meeting_" + (0..<6).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
    }

    /// Logs every meeting again, under its `ref`, so the log has the fields of this version (migration 641). Before this version a
    /// meeting was logged under its recording id, which no other device could match with its own meeting: that record is deleted.
    static func logAll(_ db: Database.Connection, columns: String = LocalMeetingStore.columnsBeforeNotes) throws {
        for row in try db.rows("SELECT \(columns) FROM standalone_meetings") {
            if let id = row[0] as? String, try !db.rows("SELECT 1 FROM sync_changes WHERE record_type = ? AND record_id = ? LIMIT 1", [SyncLog.meeting, id]).isEmpty {
                try SyncLog.logDelete(db, SyncLog.meeting, id, agent: .default)
            }
            guard let meeting = meeting(row), let ref = meeting.ref, let recorder = meeting.recorder, recorder == NodeIdentity.nodeID(db) else { continue }
            try SyncLog.log(db, snapshot(meeting, ref: ref, recorder: recorder), agent: .default)
        }
    }

    /// `summary_error` is a message for this phone's screen and is not logged.
    static func snapshot(_ meeting: LocalMeeting, ref: String, recorder: String) -> SyncLog.Snapshot {
        var fields: [(String, Database.Value)] = [
            ("recorder", recorder), ("started_at", meeting.startedAt.timeIntervalSince1970), ("duration", meeting.duration),
            ("title", meeting.title), ("transcript", meeting.isWaiting ? nil : meeting.transcript), ("summary", meeting.summary),
        ]
        // The marker of a meeting this phone processed. A waiting meeting, and one another device processed (its text came by sync),
        // leave the field to the device that claimed it.
        if !meeting.isWaiting, meeting.syncedTranscript == nil { fields.append((MeetingProcessing.processedByField, recorder)) }
        // No notes logs nothing, so a meeting saved again never clears notes another device typed.
        if let notes = meeting.notes { fields.append((MeetingNotes.field, notes)) }
        return SyncLog.Snapshot(type: SyncLog.meeting, id: ref, fields: fields)
    }

    static func meeting(_ row: [Database.Value]) -> LocalMeeting? {
        let decoder = JSONDecoder()
        guard let id = row[0] as? String, let started = row[1] as? Double, let duration = row[2] as? Double,
              let lines = (row[3] as? String).flatMap({ try? decoder.decode([LocalMeeting.Line].self, from: Data($0.utf8)) }),
              let speakers = (row[4] as? String).flatMap({ try? decoder.decode([LocalMeeting.Speaker].self, from: Data($0.utf8)) }) else { return nil }
        return LocalMeeting(id: id, startedAt: Date(timeIntervalSince1970: started), duration: duration, lines: lines, speakers: speakers,
                            summary: row[5] as? String, summaryError: row[6] as? String, recorder: row[7] as? String, ref: row[10] as? String,
                            title: row[8] as? String, syncedTranscript: row[9] as? String, notes: row.count > 11 ? row[11] as? String : nil)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
