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

/// The meetings of a standalone phone, newest first.
public final class LocalMeetingStore: @unchecked Sendable {
    private let store: JSONFileStore<[LocalMeeting]>
    private let lock = NSLock()

    public init(url: URL) { store = JSONFileStore(url: url, empty: []) }

    public func meetings() -> [LocalMeeting] { lock.withLock { store.load() }.sorted { $0.startedAt > $1.startedAt } }

    public func save(_ meeting: LocalMeeting) {
        lock.withLock {
            var all = store.load()
            all.removeAll { $0.id == meeting.id }
            all.append(meeting)
            store.save(all)
        }
    }

    public func delete(id: String) { lock.withLock { store.save(store.load().filter { $0.id != id }) } }

    /// Updates one meeting under the lock.
    func update(id: String, _ change: (inout LocalMeeting) -> Void) -> LocalMeeting? {
        lock.withLock {
            var all = store.load()
            guard let index = all.firstIndex(where: { $0.id == id }) else { return nil }
            change(&all[index])
            store.save(all)
            return all[index]
        }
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
    private let language: @Sendable () -> DictationLanguage

    /// `voiceKey` returns the 32 bytes that encrypt the stored voices, or nil when the Keychain refuses. Without a key no voice is
    /// stored or matched, and the meeting still gets its labels.
    public init(directory: URL, meetings: LocalMeetingStore, transcriber: any SpeechTranscribing, diarizer: (any SpeakerDiarizing)?,
                makeSummarizer: @escaping @Sendable () -> MeetingSummarizer?, voicesURL: URL? = nil,
                voiceKey: (@Sendable () -> Data?)? = nil, language: @escaping @Sendable () -> DictationLanguage = { .automatic }) {
        work = directory
        self.meetings = meetings
        self.transcriber = transcriber
        self.diarizer = diarizer
        self.makeSummarizer = makeSummarizer
        self.language = language
        voices = voicesURL.flatMap { url in voiceKey.map { key in VoiceStore(url: url, key: { key().map { SymmetricKey(data: $0) } }) } }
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
        meetings.save(meeting)
        try? FileManager.default.removeItem(at: folder)
    }

    /// Names a voice of a meeting. The lines change at once, and the voice is stored so the next meeting labels it. A voice with less
    /// than `SpeakerThresholds.minEnrollSeconds` of speech is named in this meeting only.
    @discardableResult
    public func rename(meeting id: String, speaker: Int, to name: String) -> LocalMeeting? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let updated = meetings.update(id: id) { meeting in
            guard let index = meeting.speakers.firstIndex(where: { $0.id == speaker }) else { return }
            meeting.speakers[index].name = name
            for line in meeting.lines.indices where meeting.lines[line].speakerID == speaker { meeting.lines[line].speaker = name }
            let voice = meeting.speakers[index]
            voices?.enroll(name: name, embedding: voice.centroid, seconds: voice.seconds)
        }
        return updated
    }

    private static func reason(_ error: Error) -> String { (error as? LocalizedError)?.errorDescription ?? error.localizedDescription }
}
