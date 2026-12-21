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
    private let removeFillerWords: @Sendable () -> Bool
    private let vocabulary: SpokenVocabulary
    private let notes: @Sendable (String) -> String
    public var acceptsNotesWithoutAudio: Bool { true }
    private let audio: PhoneMeetingAudio?
    private let audioEncoder: (any MeetingAudioEncoding)?
    private let place: @Sendable () async -> MeetingProcessingSetting.Choice

    /// `place` says where a recording is processed (step 7e). It is read for every chunk and again when the recording ends, and the
    /// answer at the end decides: a chunk that was only stored is transcribed then when the phone processes the meeting itself, and a
    /// chunk that was transcribed is ignored when the job host does. `.jobHost` leaves the text to the job host, which fetches the compressed
    /// audio through sync, and so applies only when `audio` and `audioEncoder` are given: without a copy of the audio nothing could be
    /// handed over, and the phone processes the meeting itself.
    /// `audio` and `audioEncoder`, when both are given, make the processor keep a compressed copy of each recording for sync (step 7c): the
    /// chunks stay until the meeting is saved, then become one file. Without them the chunks go as soon as they are transcribed.
    /// `voiceKey` returns the 32 bytes that encrypt the stored voices, or nil when the Keychain refuses. Without a key no voice is
    /// stored or matched, and the meeting still gets its labels.
    public init(directory: URL, meetings: LocalMeetingStore, transcriber: any SpeechTranscribing, diarizer: (any SpeakerDiarizing)?,
                makeSummarizer: @escaping @Sendable () -> MeetingSummarizer?, voicesURL: URL? = nil,
                voiceKey: (@Sendable () -> Data?)? = nil, voices sharedVoices: StandaloneVoices? = nil,
                removeFillerWords: @escaping @Sendable () -> Bool = { true }, vocabulary: SpokenVocabulary = .none,
                notes: @escaping @Sendable (String) -> String = { _ in "" },
                audio: PhoneMeetingAudio? = nil, audioEncoder: (any MeetingAudioEncoding)? = nil,
                place: @escaping @Sendable () async -> MeetingProcessingSetting.Choice = { .thisPhone }) {
        work = directory
        self.place = place
        self.audio = audio
        self.audioEncoder = audioEncoder
        self.meetings = meetings
        self.transcriber = transcriber
        self.diarizer = diarizer
        self.makeSummarizer = makeSummarizer
        self.removeFillerWords = removeFillerWords
        self.vocabulary = vocabulary
        self.notes = notes
        if let sharedVoices {
            voices = sharedVoices.store
            voiceSync = sharedVoices.sync
        } else {
            let own = voicesURL.flatMap { url in voiceKey.map { key in StandaloneVoices(database: meetings.database, url: url, key: key) } }
            voices = own?.store
            voiceSync = own?.sync
        }
    }

    /// The recording goes to the job host: the phone chose it, and the audio can be kept for the host to fetch.
    private func handsOver() async -> Bool { await place() == .jobHost && audio != nil && audioEncoder != nil }

    public func sendRecordingChunk(id: String, index: Int, data: Data) async throws {
        let folder = work.appendingPathComponent(id, isDirectory: true)
        let result = folder.appendingPathComponent(String(format: "chunk-%06d.json", index))
        guard !FileManager.default.fileExists(atPath: result.path) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let wav = folder.appendingPathComponent(String(format: "chunk-%06d.wav", index))
        try data.write(to: wav, options: .atomic)
        let keeping = audio != nil && audioEncoder != nil
        defer { if !keeping { try? FileManager.default.removeItem(at: wav) } }
        // Left for the job host: the chunk is only kept, and becomes the compressed file when the meeting is saved.
        if await handsOver() { return }
        try await transcribeChunk(wav: wav, data: data, result: result)
    }

    private func transcribeChunk(wav: URL, data: Data, result: URL) async throws {
        let spoken = try await transcriber.transcribe(samples: PCMSamples.floats(fromWAV: data), prompt: vocabulary.prompt())
        // Each segment is corrected after the filler words are gone, as the Mac does for a meeting chunk.
        let segments = await vocabulary.correct(SpeechCleanup.clean(spoken, samples: WAV.samples(of: data), removeFillers: removeFillerWords()))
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
        let typed = MeetingNotes.meaningful(notes(id))
        if count == 0 {
            // Notes and no audio: nothing to transcribe here or on the host, and the notes are kept.
            let empty = LocalMeeting(id: id, startedAt: startedAt, duration: 0, lines: [], speakers: [], summaryError: "No audio was recorded.", notes: typed)
            guard meetings.save(empty) else { throw AgentError("The meeting could not be saved on the phone.") }
            return
        }
        if await handsOver() {
            // No text yet: the meeting is saved as waiting, and the job host (`MeetingProcessingHost`) fills it in after the audio syncs.
            // The notes are saved in the same write, so the host has them by the time it can claim the meeting.
            let waiting = LocalMeeting(id: id, startedAt: startedAt, duration: Double(count * MeetingRecordingFormat.chunkSeconds), lines: [], speakers: [],
                                       notes: typed)
            guard meetings.save(waiting) else { throw AgentError("The meeting could not be saved on the phone.") }
            keepAudio(of: id, chunks: count, in: folder)
            try? FileManager.default.removeItem(at: folder)
            return
        }
        var table = MeetingSpeakerTable()
        var lines: [MeetingLine] = []
        let candidates = voices?.candidates ?? []
        // The setting changed while the recording went on: chunks that were only stored are transcribed now.
        for index in 0..<count {
            let result = folder.appendingPathComponent(String(format: "chunk-%06d.json", index))
            let wav = folder.appendingPathComponent(String(format: "chunk-%06d.wav", index))
            if !FileManager.default.fileExists(atPath: result.path), let data = try? Data(contentsOf: wav) {
                try await transcribeChunk(wav: wav, data: data, result: result)
            }
        }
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
            speakers: table.speakers.map { .init(id: $0.id, name: $0.name, seconds: $0.seconds, centroid: $0.centroid) }, notes: typed)
        if finished.isEmpty {
            meeting.summaryError = "Nobody was heard in this recording."
        } else if let summarizer = makeSummarizer() {
            do { meeting.summary = try await summarizer.summarize(transcript: meeting.transcript, notes: typed) } catch { meeting.summaryError = Self.reason(error) }
        } else {
            meeting.summaryError = "Connect a model in Settings to get a summary."
        }
        // The chunks' text goes only once the meeting is on disk. A database that could not be opened (or a failed write) throws, so the
        // queue keeps the recording and completes it again later, as it does when the Mac is unreachable.
        guard meetings.save(meeting) else { throw AgentError("The meeting could not be saved on the phone.") }
        keepAudio(of: id, chunks: count, in: folder)
        try? FileManager.default.removeItem(at: folder)
    }

    /// Makes the meeting's compressed audio from the chunks of its recording. A failure leaves the meeting without audio, which the
    /// devices that fetch it see as audio that never arrives; the meeting itself is already saved.
    private func keepAudio(of id: String, chunks count: Int, in folder: URL) {
        guard let audio, let audioEncoder, let ref = meetings.ref(id: id), !audio.hasAudio(ref: ref) else { return }
        let files = (0..<count).map { folder.appendingPathComponent(String(format: "chunk-%06d.wav", $0)) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !files.isEmpty else { return }
        do { try audio.keep(ref: ref, chunks: files, using: audioEncoder) } catch {
            NSLog("ironpet: could not compress the audio of a meeting: \(error.localizedDescription)")
        }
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
