import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// A meeting recorded and processed on the phone.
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

    public init(id: String, startedAt: Date, duration: TimeInterval, lines: [Line], speakers: [Speaker], summary: String? = nil, summaryError: String? = nil) {
        self.id = id; self.startedAt = startedAt; self.duration = duration; self.lines = lines; self.speakers = speakers
        self.summary = summary; self.summaryError = summaryError
    }

    /// `transcript.md` as the Mac writes it.
    public var transcript: String {
        MeetingTranscript.render(startedAt: startedAt, appName: "iPhone", lines: lines.map {
            MeetingLine(track: .room, start: $0.start, text: $0.text, speakerId: $0.speakerID, speaker: $0.speaker)
        })
    }
}

/// The meetings of a standalone phone, newest first, in `StandaloneDatabase`.
///
/// Each meeting is a `meeting` record in the change log, as on the Mac: the transcript (`transcript.md` as the Mac writes it) and the
/// summary are text fields, with the start and the length. The speakers' voices and the recording are kept on the phone and never logged.
// @unchecked Sendable: the only state is the `Database`, which runs every write on its own serial queue.
public final class LocalMeetingStore: @unchecked Sendable {
    package let database: Database

    public init(database: StandaloneDatabase) { self.database = database.database }

    public func meetings() -> [LocalMeeting] {
        do {
            return try database.read { db in
                try db.rows("SELECT id, started_at, duration, lines, speakers, summary, summary_error FROM standalone_meetings ORDER BY started_at DESC")
                    .compactMap(Self.meeting)
            }
        } catch {
            NSLog("ironpet: cannot read the standalone meetings: \(error.localizedDescription)")
            return []
        }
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
            guard try StandaloneDatabase.exists(db, "standalone_meetings", id) else { return }
            try db.execute("DELETE FROM standalone_meetings WHERE id = ?", [id])
            try SyncLog.logDelete(db, SyncLog.meeting, id, agent: .default)
        }
    }

    /// Updates one meeting in one transaction.
    func update(id: String, _ change: (inout LocalMeeting) -> Void) -> LocalMeeting? {
        var updated: LocalMeeting?
        perform("update a meeting") { db in
            guard let row = try db.rows("SELECT id, started_at, duration, lines, speakers, summary, summary_error FROM standalone_meetings WHERE id = ?", [id]).first,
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

    static func write(_ meeting: LocalMeeting, _ db: Database.Connection) throws {
        let encoder = JSONEncoder()
        guard let lines = String(data: try encoder.encode(meeting.lines), encoding: .utf8),
              let speakers = String(data: try encoder.encode(meeting.speakers), encoding: .utf8) else { return }
        try db.execute("""
            INSERT INTO standalone_meetings(id, started_at, duration, lines, speakers, summary, summary_error) VALUES(?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET started_at = excluded.started_at, duration = excluded.duration, lines = excluded.lines,
                speakers = excluded.speakers, summary = excluded.summary, summary_error = excluded.summary_error
            """, [meeting.id, meeting.startedAt.timeIntervalSince1970, meeting.duration, lines, speakers, meeting.summary, meeting.summaryError])
        try SyncLog.log(db, snapshot(meeting), agent: .default)
    }

    /// `summary_error` is a message for this phone's screen and is not logged.
    static func snapshot(_ meeting: LocalMeeting) -> SyncLog.Snapshot {
        SyncLog.Snapshot(type: SyncLog.meeting, id: meeting.id, fields: [
            ("started_at", meeting.startedAt.timeIntervalSince1970), ("duration", meeting.duration),
            ("transcript", meeting.transcript), ("summary", meeting.summary),
        ])
    }

    private static func meeting(_ row: [Database.Value]) -> LocalMeeting? {
        let decoder = JSONDecoder()
        guard let id = row[0] as? String, let started = row[1] as? Double, let duration = row[2] as? Double,
              let lines = (row[3] as? String).flatMap({ try? decoder.decode([LocalMeeting.Line].self, from: Data($0.utf8)) }),
              let speakers = (row[4] as? String).flatMap({ try? decoder.decode([LocalMeeting.Speaker].self, from: Data($0.utf8)) }) else { return nil }
        return LocalMeeting(id: id, startedAt: Date(timeIntervalSince1970: started), duration: duration, lines: lines, speakers: speakers,
                            summary: row[5] as? String, summaryError: row[6] as? String)
    }
}

/// The named voices of the standalone phone: its encrypted voice store, kept in step with the change log so the voices sync to the
/// phone's paired Macs and come from them. Make one when the app starts, before the first sync, and give it to the meeting processor.
public final class StandaloneVoices: @unchecked Sendable {
    package let store: VoiceStore
    package let sync: SyncVoices

    /// `key` returns the 32 bytes that encrypt the stored voices, or nil when the Keychain refuses.
    public convenience init(database: StandaloneDatabase, url: URL, key: @escaping @Sendable () -> Data?) {
        self.init(database: database.database, url: url, key: key)
    }

    init(database: Database, url: URL, key: @escaping @Sendable () -> Data?) {
        store = VoiceStore(url: url, key: { key().map { SymmetricKey(data: $0) } })
        sync = SyncVoices(database: database, store: store)
    }
}

/// Turns the chunks of a recording into a meeting with speaker labels and a summary, all on the phone. It is the transport of
/// `MeetingRecordingQueue`, so the queue's retry and its record of what is done work as they do for a Mac: a chunk is confirmed once its
/// text is on disk, and the recording completes when every chunk has one.
public final class LocalMeetingProcessor: MeetingRecordingTransport, @unchecked Sendable {
    private struct ChunkResult: Codable {
        struct Speaker: Codable { var localId: String; var embedding: [Float]; var turns: [[Double]] }
        var segments: [[String]]
        var speakers: [Speaker]
    }

    private let work: URL
    private let meetings: LocalMeetingStore
    private let transcriber: any SpeechTranscribing
    private let diarizer: (any SpeakerDiarizing)?
    private let makeSummarizer: @Sendable () -> MeetingSummarizer?
    private let voices: VoiceStore?
    private let voiceSync: SyncVoices?
    private let language: @Sendable () -> DictationLanguage

    /// `voiceKey` returns the 32 bytes that encrypt the stored voices, or nil when the Keychain refuses. Without a key no voice is
    /// stored or matched, and the meeting still gets its labels.
    public init(directory: URL, meetings: LocalMeetingStore, transcriber: any SpeechTranscribing, diarizer: (any SpeakerDiarizing)?,
                makeSummarizer: @escaping @Sendable () -> MeetingSummarizer?, voicesURL: URL? = nil,
                voiceKey: (@Sendable () -> Data?)? = nil, voices sharedVoices: StandaloneVoices? = nil,
                language: @escaping @Sendable () -> DictationLanguage = { .automatic }) {
        work = directory
        self.meetings = meetings
        self.transcriber = transcriber
        self.diarizer = diarizer
        self.makeSummarizer = makeSummarizer
        self.language = language
        if let sharedVoices {
            voices = sharedVoices.store
            voiceSync = sharedVoices.sync
        } else {
            let own = voicesURL.flatMap { url in voiceKey.map { key in StandaloneVoices(database: meetings.database, url: url, key: key) } }
            voices = own?.store
            voiceSync = own?.sync
        }
    }

    public func sendRecordingChunk(id: String, index: Int, data: Data) async throws {
        let folder = work.appendingPathComponent(id, isDirectory: true)
        let result = folder.appendingPathComponent(String(format: "chunk-%06d.json", index))
        guard !FileManager.default.fileExists(atPath: result.path) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let wav = folder.appendingPathComponent(String(format: "chunk-%06d.wav", index))
        try data.write(to: wav, options: .atomic)
        defer { try? FileManager.default.removeItem(at: wav) }
        let segments = try await transcriber.transcribe(samples: PCMSamples.floats(fromWAV: data), language: language())
        // A chunk the diarizer cannot read keeps its text and loses only the labels.
        let chunk = try? await diarizer?.diarize(wav: wav)
        let stored = ChunkResult(
            segments: segments.map { [String($0.start), String($0.end), $0.text] },
            speakers: (chunk?.speakers ?? []).map { .init(localId: $0.localId, embedding: $0.embedding, turns: $0.turns.map { [$0.lowerBound, $0.upperBound] }) })
        try JSONEncoder().encode(stored).write(to: result, options: .atomic)
    }

    public func completeRecording(id: String, count: Int, startedAt: Date) async throws {
        // Checked first, so a retry while the database is unavailable makes no summary request.
        guard meetings.isAvailable else { throw AgentError("The meeting could not be saved on the phone.") }
        let folder = work.appendingPathComponent(id, isDirectory: true)
        var table = MeetingSpeakerTable()
        var lines: [MeetingLine] = []
        let candidates = voices?.candidates ?? []
        for index in 0..<count {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(String(format: "chunk-%06d.json", index))),
                  let chunk = try? JSONDecoder().decode(ChunkResult.self, from: data) else { continue }
            let diarization = ChunkDiarization(speakers: chunk.speakers.map {
                ChunkSpeaker(localId: $0.localId, embedding: $0.embedding, turns: $0.turns.compactMap { $0.count == 2 ? $0[0]...$0[1] : nil })
            })
            let assigned = table.link(diarization, chunkURL: folder, store: candidates)
            let turns = diarization.speakers.flatMap { speaker in
                speaker.turns.compactMap { range in assigned[speaker.localId].map { SpeakerTurn(speakerId: $0, start: range.lowerBound, end: range.upperBound) } }
            }
            let segments = chunk.segments.compactMap { parts -> TimedSegment? in
                guard parts.count == 3, let start = Double(parts[0]), let end = Double(parts[1]) else { return nil }
                return TimedSegment(start: start, end: end, text: parts[2])
            }
            lines += MeetingTranscript.lines(from: segments, track: .room, offset: Double(index * MeetingRecordingFormat.chunkSeconds), turns: turns)
        }
        let remap = table.relink(store: candidates)
        let finished = lines.map { line -> LocalMeeting.Line in
            let speakerID = line.speakerId.map { remap[$0] ?? $0 }
            return LocalMeeting.Line(start: line.start, speakerID: speakerID,
                                     speaker: speakerID.flatMap { table.speaker($0)?.displayName } ?? MeetingTrack.room.rawValue, text: line.text)
        }
        var meeting = LocalMeeting(
            id: id, startedAt: startedAt, duration: Double(count * MeetingRecordingFormat.chunkSeconds), lines: finished,
            speakers: table.speakers.map { .init(id: $0.id, name: $0.name, seconds: $0.seconds, centroid: $0.centroid) })
        if finished.isEmpty {
            meeting.summaryError = "Nobody was heard in this recording."
        } else if let summarizer = makeSummarizer() {
            do { meeting.summary = try await summarizer.summarize(transcript: meeting.transcript) } catch { meeting.summaryError = Self.reason(error) }
        } else {
            meeting.summaryError = "Connect a model in Settings to get a summary."
        }
        // The chunks' text goes only once the meeting is on disk. A database that could not be opened (or a failed write) throws, so the
        // queue keeps the recording and completes it again later, as it does when the Mac is unreachable.
        guard meetings.save(meeting) else { throw AgentError("The meeting could not be saved on the phone.") }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Names a voice of a meeting. The lines change at once, and the voice is stored so the next meeting labels it. A voice with less
    /// than `SpeakerThresholds.minEnrollSeconds` of speech is named in this meeting only.
    @discardableResult
    public func rename(meeting id: String, speaker: Int, to name: String) -> LocalMeeting? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        var voice: LocalMeeting.Speaker?
        let updated = meetings.update(id: id) { meeting in
            guard let index = meeting.speakers.firstIndex(where: { $0.id == speaker }) else { return }
            meeting.speakers[index].name = name
            for line in meeting.lines.indices where meeting.lines[line].speakerID == speaker { meeting.lines[line].speaker = name }
            voice = meeting.speakers[index]
        }
        // After the update: the voice store logs its change for sync with a database write of its own, which cannot run inside the
        // meeting's write.
        if let voice { voices?.enroll(name: name, embedding: voice.centroid, seconds: voice.seconds) }
        return updated
    }

    private static func reason(_ error: Error) -> String { (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
}
