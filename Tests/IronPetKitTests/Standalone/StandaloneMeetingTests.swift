import XCTest
#if canImport(CryptoKit)
import CryptoKit
#endif
@testable import IronPetKit

/// Splits every chunk between two voices: the first half is voice A, the second voice B. The embeddings are fixed vectors, so a test
/// decides who "sounds" like whom.
private struct TwoVoiceDiarizer: SpeakerDiarizing {
    var first: [Float]
    var second: [Float]
    func diarize(wav: URL) async throws -> ChunkDiarization {
        ChunkDiarization(speakers: [
            ChunkSpeaker(localId: "0", embedding: first, turns: [0...14]),
            ChunkSpeaker(localId: "1", embedding: second, turns: [15...29]),
        ])
    }
}

/// Hears one sentence per voice in every chunk.
private struct TwoSentenceTranscriber: SpeechTranscribing {
    func transcribe(samples: [Float], language: DictationLanguage) async throws -> [TimedSegment] {
        [TimedSegment(start: 1, end: 10, text: "We should ship on Friday."), TimedSegment(start: 16, end: 25, text: "I will write the notes.")]
    }
}

private let summaryReply = """
    data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"Ship Friday. Notes by the second speaker."},"finish_reason":"stop"}]}

    data: [DONE]

    """

private struct Keys: AgentKeyProviding {
    func apiKey(for provider: AgentProvider) -> String? { "key" }
}

/// S7 and S8: a meeting recorded on the phone gets speaker labels and a summary, and a voice the phone knows keeps its name.
final class StandaloneMeetingTests: XCTestCase {
    private var directory: URL!
    private let voiceA: [Float] = [1, 0, 0, 0]
    private let voiceB: [Float] = [0, 1, 0, 0]

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("meetings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func recording(chunks: Int) throws -> (queue: MeetingRecordingQueue, id: String) {
        let queue = MeetingRecordingQueue(folder: directory.appendingPathComponent("queue"))
        let recording = try queue.begin()
        for _ in 0..<chunks { _ = try queue.append(recording.id, wav: AudioFixture.wav(seconds: 30)) }
        queue.stop(recording.id)
        return (queue, recording.id)
    }

    private func processor(transport: ScriptedTransport? = nil, routing: ModelRouting = ModelRouting(chat: AgentConfig(provider: .anthropic, model: "chat-model")),
                           diarizer: (any SpeakerDiarizing)? = nil, voices: Bool = false) -> (LocalMeetingProcessor, LocalMeetingStore) {
        let store = LocalMeetingStore(database: StandaloneDatabase(directory: directory))
        let key = Data(repeating: 7, count: 32)
        let voicesURL: URL? = voices ? directory.appendingPathComponent("voices.enc") : nil
        var voiceKey: (@Sendable () -> Data?)?
        if voices { voiceKey = { key } }
        let work = directory.appendingPathComponent("work")
        let useDiarizer: any SpeakerDiarizing = diarizer ?? TwoVoiceDiarizer(first: voiceA, second: voiceB)
        let processor = LocalMeetingProcessor(
            directory: work, meetings: store, transcriber: TwoSentenceTranscriber(),
            diarizer: useDiarizer,
            makeSummarizer: { () -> MeetingSummarizer? in
                guard let transport else { return nil }
                return MeetingSummarizer(transport: transport, keys: Keys(), routing: routing)
            },
            voicesURL: voicesURL, voiceKey: voiceKey)
        return (processor, store)
    }

    func testAStoppedRecordingBecomesATranscriptWithSpeakerLabelsAndASummary() async throws {
        let transport = ScriptedTransport([summaryReply])
        let routing = ModelRouting(chat: AgentConfig(provider: .anthropic, model: "chat-model"),
                                   summary: AgentConfig(provider: .compatible, model: "summary-model", baseURL: URL(string: "https://llm.example.com/v1")))
        let (processor, store) = processor(transport: transport, routing: routing)
        let (queue, _) = try recording(chunks: 2)
        let completed = await queue.drain(using: processor)
        XCTAssertEqual(completed, 1)

        let meeting = try XCTUnwrap(store.meetings().first)
        XCTAssertEqual(meeting.lines.map(\.speaker), ["Speaker 1", "Speaker 2", "Speaker 1", "Speaker 2"], "the two voices are told apart across both chunks")
        XCTAssertEqual(meeting.lines.map(\.start), [1, 16, 31, 46], "the second chunk starts 30 seconds in")
        XCTAssertEqual(meeting.speakers.count, 2)
        XCTAssertEqual(meeting.summary, "Ship Friday. Notes by the second speaker.")
        XCTAssertTrue(meeting.transcript.contains("Speaker 1: We should ship on Friday."))
        XCTAssertTrue(queue.pending.isEmpty, "a finished recording leaves the queue")

        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(try transport.body(0)["model"] as? String, "summary-model", "the summary goes to the configured summary model")
        let sent = String(decoding: transport.requests[0].body, as: UTF8.self)
        XCTAssertTrue(sent.contains("Speaker 2: I will write the notes."), "the model reads the labelled transcript")
    }

    func testAMeetingWithoutAModelKeepsItsTranscriptAndSaysWhyThereIsNoSummary() async throws {
        let (processor, store) = processor(transport: nil)
        let (queue, _) = try recording(chunks: 1)
        _ = await queue.drain(using: processor)
        let meeting = try XCTUnwrap(store.meetings().first)
        XCTAssertFalse(meeting.lines.isEmpty)
        XCTAssertNil(meeting.summary)
        XCTAssertNotNil(meeting.summaryError)
    }

    /// A database that could not be opened runs on memory, so the meeting would be gone at the next launch: the recording stays queued.
    func testARecordingStaysQueuedWhenTheDatabaseCannotBeOpened() async throws {
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(StandaloneDatabase.fileName), withIntermediateDirectories: true)
        let (processor, store) = processor(transport: nil)
        let (queue, id) = try recording(chunks: 1)
        let completed = await queue.drain(using: processor)
        XCTAssertEqual(completed, 0)
        XCTAssertEqual(queue.pending.map(\.id), [id], "the recording is completed again at a later launch")
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("work/\(id)").path), "the chunks' text stays")
        XCTAssertFalse(store.save(LocalMeeting(id: "m", startedAt: Date(), duration: 1, lines: [], speakers: [])))
    }

    func testAChunkThatCannotBeDiarizedKeepsItsTextUnderTheRoomLabel() async throws {
        struct Failing: SpeakerDiarizing { func diarize(wav: URL) async throws -> ChunkDiarization { throw OnDeviceSpeechError.notSetUp } }
        let (processor, store) = processor(diarizer: Failing())
        let (queue, _) = try recording(chunks: 1)
        _ = await queue.drain(using: processor)
        XCTAssertEqual(try XCTUnwrap(store.meetings().first).lines.map(\.speaker), ["Room", "Room"])
    }

    /// S8: a stored voice for "Dana" labels her in a new meeting.
    func testAStoredVoiceNamesItsSpeakerInANewMeeting() async throws {
        let (first, store) = processor(voices: true)
        let (queue, _) = try recording(chunks: 1)
        _ = await queue.drain(using: first)
        let earlier = try XCTUnwrap(store.meetings().first)
        let dana = try XCTUnwrap(earlier.speakers.first { $0.centroid == SpeakerMatcher.normalized(voiceB) || $0.id == 2 })
        // The first meeting taught the phone Dana's voice, with enough speech to be stored.
        var taught = earlier
        taught.speakers = taught.speakers.map { var s = $0; s.seconds = 60; return s }
        store.save(taught)
        XCTAssertNotNil(first.rename(meeting: earlier.id, speaker: dana.id, to: "Dana"))
        XCTAssertEqual(store.meetings().first?.lines.filter { $0.speakerID == dana.id }.map(\.speaker), ["Dana"], "renaming changes the lines of that voice")

        // A new meeting with the same voices, on a new processor over the same voice file.
        let (second, secondStore) = processor(voices: true)
        let (nextQueue, _) = try recording(chunks: 1)
        _ = await nextQueue.drain(using: second)
        let meeting = try XCTUnwrap(secondStore.meetings().first { $0.id != earlier.id })
        XCTAssertEqual(meeting.lines.map(\.speaker), ["Speaker 1", "Dana"], "the voice that was named is labelled with the stored name")
    }
}

final class LocalChatStoreTests: XCTestCase {
    func testAConversationIsStillThereAfterTheStoreIsOpenedAgain() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("chats-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        let conversation = StoredConversation(messages: [.init(role: .user, text: "What is on today?"), .init(role: .tool, text: "Reading the calendar"),
                                                         .init(role: .assistant, text: "A dentist visit at nine.")])
        LocalChatStore(database: StandaloneDatabase(directory: url)).save(conversation)
        let reopened = try XCTUnwrap(LocalChatStore(database: StandaloneDatabase(directory: url)).current())
        XCTAssertEqual(reopened.messages, conversation.messages)
        XCTAssertEqual(reopened.title, "What is on today?")
        XCTAssertEqual(reopened.turns, [.user("What is on today?"), .assistant(text: "A dentist visit at nine.", calls: [])], "the model sees both sides, not the tool rows")
    }

    func testANewConversationKeepsTheOldOneAndAnEmptyOneIsNotSaved() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("chats-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = LocalChatStore(database: StandaloneDatabase(directory: url))
        let old = StoredConversation(messages: [.init(role: .user, text: "one")])
        store.save(old)
        store.save(StoredConversation(messages: []))
        store.save(StoredConversation(messages: [.init(role: .user, text: "two")]))
        XCTAssertEqual(store.conversations().count, 2)
        XCTAssertEqual(store.current()?.title, "two")
        store.delete(id: old.id)
        XCTAssertEqual(store.conversations().map(\.title), ["two"])
    }
}
