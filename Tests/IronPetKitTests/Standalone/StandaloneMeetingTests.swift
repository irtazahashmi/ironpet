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
    func transcribe(samples: [Float]) async throws -> [TimedSegment] {
        [TimedSegment(start: 1, end: 10, text: "We should ship on Friday."), TimedSegment(start: 16, end: 25, text: "I will write the notes.")]
    }
}

/// A speech model that cannot run, for example because it failed to load.
private struct BrokenMeetingTranscriber: SpeechTranscribing {
    func transcribe(samples: [Float]) async throws -> [TimedSegment] { throw AgentError("The speech model failed.") }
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
                           diarizer: (any SpeakerDiarizing)? = nil, voices: Bool = false,
                           transcriber: any SpeechTranscribing = TwoSentenceTranscriber(),
                           keepingAudio: Bool = false,
                           place: MeetingProcessingSetting.Choice = .thisPhone,
                           live: (@Sendable () async -> MeetingProcessingSetting.Choice)? = nil) -> (LocalMeetingProcessor, LocalMeetingStore) {
        let database = StandaloneDatabase(directory: directory)
        let store = LocalMeetingStore(database: database)
        let key = Data(repeating: 7, count: 32)
        let voicesURL: URL? = voices ? directory.appendingPathComponent("voices.enc") : nil
        var voiceKey: (@Sendable () -> Data?)?
        if voices { voiceKey = { key } }
        let work = directory.appendingPathComponent("work")
        let useDiarizer: any SpeakerDiarizing = diarizer ?? TwoVoiceDiarizer(first: voiceA, second: voiceB)
        let processor = LocalMeetingProcessor(
            directory: work, meetings: store, transcriber: transcriber,
            diarizer: useDiarizer,
            makeSummarizer: { () -> MeetingSummarizer? in
                guard let transport else { return nil }
                return MeetingSummarizer(transport: transport, keys: Keys(), routing: routing)
            },
            voicesURL: voicesURL, voiceKey: voiceKey,
            audio: keepingAudio ? PhoneMeetingAudio(directory: directory.appendingPathComponent("audio"), database: database) : nil,
            audioEncoder: keepingAudio ? AACMeetingAudio() : nil, place: live ?? { place })
        return (processor, store)
    }

    /// #929 S9: a speech model that throws never loses the audio. The recording stays queued with every chunk, and no meeting is saved.
    func testATranscriberThatFailsLeavesTheRecordingAudioQueuedForLater() async throws {
        let (queue, id) = try recording(chunks: 2)
        let (processor, store) = processor(transcriber: BrokenMeetingTranscriber())
        let completed = await queue.drain(using: processor)
        XCTAssertEqual(completed, 0)
        XCTAssertEqual(queue.pending.map(\.id), [id], "the recording waits for a later try")
        XCTAssertEqual(queue.unconfirmed(id), [0, 1], "no chunk was deleted")
        XCTAssertNil(queue.pending.first?.failure, "the recording is not marked failed")
        XCTAssertTrue(store.meetings().isEmpty)
    }

    /// #886: the text of a meeting chunk loses fillers, and a segment that was only a filler is dropped.
    func testMeetingTextLosesFillersUnlessTheSettingIsOff() async throws {
        struct Filler: SpeechTranscribing {
            func transcribe(samples: [Float]) async throws -> [TimedSegment] {
                [TimedSegment(start: 1, end: 2, text: "Hmm."), TimedSegment(start: 2, end: 9, text: "Um, we ship on Friday.")]
            }
        }
        for (removing, expected) in [(true, ["We ship on Friday."]), (false, ["Hmm.", "Um, we ship on Friday."])] {
            let folder = directory.appendingPathComponent("filler-\(removing)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let store = LocalMeetingStore(database: StandaloneDatabase(directory: folder))
            let processor = LocalMeetingProcessor(directory: folder.appendingPathComponent("work"), meetings: store, transcriber: Filler(), diarizer: nil,
                                                  makeSummarizer: { nil }, removeFillerWords: { removing })
            let queue = MeetingRecordingQueue(folder: folder.appendingPathComponent("queue"))
            let recording = try queue.begin()
            _ = try queue.append(recording.id, wav: AudioFixture.wav(seconds: 30))
            queue.stop(recording.id)
            _ = await queue.drain(using: processor)
            XCTAssertEqual(try XCTUnwrap(store.meetings().first).lines.map(\.text), expected)
        }
    }

    /// #1143 S6: a segment the engine invents over silence never reaches the transcript, and the same segment over sound stays.
    func testMeetingChunkDropsASegmentTheEngineInventedOverSilence() async throws {
        struct Invented: SpeechTranscribing {
            func transcribe(samples: [Float]) async throws -> [TimedSegment] {
                [TimedSegment(start: 5, end: 25, text: "Gracias por ver el video.")]
            }
        }
        for (name, wav, expected) in [("silent", WAV.encode([Int16](repeating: 0, count: 30 * 16_000)), [String]()),
                                      ("loud", AudioFixture.wav(seconds: 30), ["Gracias por ver el video."])] {
            let folder = directory.appendingPathComponent("invented-\(name)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let store = LocalMeetingStore(database: StandaloneDatabase(directory: folder))
            let processor = LocalMeetingProcessor(directory: folder.appendingPathComponent("work"), meetings: store, transcriber: Invented(), diarizer: nil,
                                                  makeSummarizer: { nil })
            let queue = MeetingRecordingQueue(folder: folder.appendingPathComponent("queue"))
            let recording = try queue.begin()
            _ = try queue.append(recording.id, wav: wav)
            queue.stop(recording.id)
            _ = await queue.drain(using: processor)
            XCTAssertEqual(store.meetings().first?.lines.map(\.text) ?? [], expected, name)
        }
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

    /// S2 on the phone (#764): the chunks go once the meeting is transcribed, so the phone keeps one compressed file of the recording.
    func testARecordingKeepsACompressedCopyAndNoWAVChunks() async throws {
        let (processor, store) = processor(transport: nil, keepingAudio: true)
        let (queue, _) = try recording(chunks: 2)
        _ = await queue.drain(using: processor)
        let meeting = try XCTUnwrap(store.meetings().first)
        let ref = try XCTUnwrap(meeting.ref)
        let audio = PhoneMeetingAudio(directory: directory.appendingPathComponent("audio"), database: StandaloneDatabase(directory: directory))
        XCTAssertTrue(audio.hasAudio(ref: ref))
        XCTAssertEqual(audio.offered().map(\.ref), [ref], "a meeting this phone recorded is offered to the Macs")
        XCTAssertEqual(Double(try AACMeetingAudio.decode(audio.url(ref: ref)).count), 60 * 16_000, accuracy: 0.02 * 60 * 16_000)
        let left = (try? FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("work").path)) ?? []
        XCTAssertTrue(left.isEmpty, "the work folder and its WAV chunks are gone: \(left)")
        audio.remove(ref: ref)
        XCTAssertFalse(audio.hasAudio(ref: ref))
    }

    /// #765: the phone deletes the compressed audio of a meeting older than the Keep recordings limit and keeps the meeting.
    func testThePhoneDeletesAudioOlderThanTheLimitAndKeepsTheMeeting() throws {
        let database = StandaloneDatabase(directory: directory)
        let store = LocalMeetingStore(database: database)
        let audio = PhoneMeetingAudio(directory: directory.appendingPathComponent("audio"), database: database)
        let now = Date()
        func save(_ id: String, daysAgo: Double) throws -> String {
            store.save(LocalMeeting(id: id, startedAt: now.addingTimeInterval(-daysAgo * 86400), duration: 60,
                                    lines: [.init(start: 1, speakerID: 0, speaker: "Me", text: "Hello.")], speakers: []))
            let ref = try XCTUnwrap(store.ref(id: id))
            try FileManager.default.createDirectory(at: audio.url(ref: ref).deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("m4a".utf8).write(to: audio.url(ref: ref))
            return ref
        }
        let old = try save("old", daysAgo: 31), fresh = try save("fresh", daysAgo: 2)

        XCTAssertEqual(MeetingAudioCleanup.run(audio, keep: .forever, now: now), [], "Forever deletes nothing")
        XCTAssertEqual(MeetingAudioCleanup.run(audio, keep: .month, now: now), [old])
        XCTAssertFalse(audio.hasAudio(ref: old))
        XCTAssertTrue(audio.wasRemoved(ref: old), "the meeting can say its recording was removed")
        XCTAssertTrue(audio.hasAudio(ref: fresh))
        XCTAssertFalse(audio.wasRemoved(ref: fresh))
        XCTAssertEqual(store.meetings().count, 2, "both meetings stay")
        XCTAssertTrue(audio.offered().map(\.ref) == [] || !audio.offered().map(\.ref).contains(old), "removed audio is not offered")

        audio.remove(ref: old)
        XCTAssertFalse(audio.wasRemoved(ref: old), "deleting the meeting clears the note")
    }

    func testThePhoneKeepsThirtyDaysUntilAChoiceIsMadeAndTheChoiceSurvivesAReopen() throws {
        let database = StandaloneDatabase(directory: directory)
        XCTAssertEqual(database.keepRecordings, .month)
        database.keepRecordings = .week
        XCTAssertEqual(StandaloneDatabase(directory: directory).keepRecordings, .week)
    }

    /// Step 7e: a phone set to the job host runs no model. The meeting is saved waiting, with its audio kept for the host to fetch.
    func testARecordingLeftToTheJobHostIsSavedWaitingWithItsAudioAndRunsNoModel() async throws {
        let transport = ScriptedTransport([summaryReply])
        let (processor, store) = processor(transport: transport, keepingAudio: true, place: .jobHost)
        let (queue, _) = try recording(chunks: 2)
        _ = await queue.drain(using: processor)
        let meeting = try XCTUnwrap(store.meetings().first)
        XCTAssertTrue(meeting.isWaiting)
        XCTAssertTrue(meeting.lines.isEmpty)
        XCTAssertEqual(transport.requests.count, 0, "no summary request")
        let ref = try XCTUnwrap(meeting.ref)
        XCTAssertTrue(PhoneMeetingAudio(directory: directory.appendingPathComponent("audio"), database: StandaloneDatabase(directory: directory)).hasAudio(ref: ref))
        XCTAssertTrue(queue.pending.isEmpty)
    }

    /// The setting at the end of the recording decides: chunks stored for the host are transcribed on the phone when the user switched to it.
    func testSwitchingToThePhoneDuringARecordingTranscribesTheStoredChunks() async throws {
        final class Calls: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func next() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
        }
        let calls = Calls()
        // Two chunks arrive with the Mac chosen, and the recording ends with the phone chosen.
        let (processor, store) = processor(transport: nil, keepingAudio: true, live: { calls.next() <= 2 ? .jobHost : .thisPhone })
        let (queue, _) = try recording(chunks: 2)
        _ = await queue.drain(using: processor)
        let meeting = try XCTUnwrap(store.meetings().first)
        XCTAssertFalse(meeting.isWaiting)
        XCTAssertEqual(meeting.lines.map(\.start), [1, 16, 31, 46], "both stored chunks are in the transcript")
    }

    /// The other way: chunks transcribed on the phone, then the Mac is chosen. The meeting waits for the host and keeps its audio.
    func testSwitchingToTheMacDuringARecordingLeavesAWaitingMeeting() async throws {
        final class Calls: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func next() -> Int { lock.lock(); defer { lock.unlock() }; count += 1; return count }
        }
        let calls = Calls()
        let (processor, store) = processor(transport: nil, keepingAudio: true, live: { calls.next() <= 2 ? .thisPhone : .jobHost })
        let (queue, _) = try recording(chunks: 2)
        _ = await queue.drain(using: processor)
        XCTAssertTrue(try XCTUnwrap(store.meetings().first).isWaiting)
    }

    /// Without a copy of the audio nothing can be handed over, so the phone processes the meeting itself.
    func testARecordingIsProcessedOnThePhoneWhenItCannotKeepTheAudio() async throws {
        let (processor, store) = processor(transport: nil, keepingAudio: false, place: .jobHost)
        let (queue, _) = try recording(chunks: 1)
        _ = await queue.drain(using: processor)
        XCTAssertFalse(try XCTUnwrap(store.meetings().first).lines.isEmpty)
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

    // MARK: Meetings from other devices (#762)

    private final class CountingTranscriber: SpeechTranscribing, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var calls: Int { lock.lock(); defer { lock.unlock() }; return count }
        func transcribe(samples: [Float]) async throws -> [TimedSegment] {
            lock.lock(); count += 1; lock.unlock()
            return []
        }
    }

    private func otherDevice() throws -> (database: StandaloneDatabase, store: LocalMeetingStore) {
        let folder = directory.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let database = StandaloneDatabase(directory: folder)
        return (database, LocalMeetingStore(database: database))
    }

    /// S4: a meeting that arrives by sync is stored, and the phone makes no transcript and no summary for it.
    func testAMeetingFromAnotherDeviceIsStoredAndNeverTranscribedOrSummarised() async throws {
        let (sender, senderStore) = try otherDevice()
        senderStore.save(LocalMeeting(id: "rec-9", startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 90,
                                      lines: [.init(start: 0, speakerID: nil, speaker: "Room", text: "Ship on Friday.")], speakers: [], summary: "Ship Friday."))
        let transport = ScriptedTransport([summaryReply])
        let transcriber = CountingTranscriber()
        let database = StandaloneDatabase(directory: directory)
        let store = LocalMeetingStore(database: database)
        let processor = LocalMeetingProcessor(directory: directory.appendingPathComponent("work"), meetings: store, transcriber: transcriber, diarizer: nil,
                                              makeSummarizer: { MeetingSummarizer(transport: transport, keys: Keys(), routing: ModelRouting(chat: AgentConfig(provider: .anthropic, model: "m"))) })
        let queue = MeetingRecordingQueue(folder: directory.appendingPathComponent("queue"))

        XCTAssertGreaterThan(try database.apply(try sender.changes()), 0)
        _ = await queue.drain(using: processor)

        let meeting = try XCTUnwrap(store.meetings().first)
        XCTAssertEqual(meeting.recorder, sender.nodeID)
        XCTAssertEqual(meeting.summary, "Ship Friday.")
        XCTAssertEqual(meeting.transcript, senderStore.meetings().first?.transcript)
        XCTAssertTrue(meeting.lines.isEmpty && meeting.speakers.isEmpty, "stored as text, with no lines to label")
        XCTAssertEqual(queue.pending.count, 0, "nothing waits to be processed")
        XCTAssertEqual(transcriber.calls, 0, "no transcription ran")
        XCTAssertEqual(transport.requests.count, 0, "no summary was requested")
    }

    /// Meetings sync both ways without echo: the phone's own meeting keeps its lines when another device renames it, and a delete on
    /// another device removes it.
    func testAnotherDeviceRenamesAndDeletesAMeetingThePhoneRecorded() throws {
        let (other, otherStore) = try otherDevice()
        let database = StandaloneDatabase(directory: directory)
        let store = LocalMeetingStore(database: database)
        store.save(LocalMeeting(id: "rec-1", startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 60,
                                lines: [.init(start: 0, speakerID: nil, speaker: "Room", text: "Hello.")], speakers: []))
        let own = try XCTUnwrap(store.meetings().first)
        try other.apply(try database.changes())
        XCTAssertEqual(otherStore.meetings().first?.id, own.ref, "another device keys it by the shared ref")

        otherStore.rename(id: try XCTUnwrap(own.ref), title: "Friday release")
        try database.apply(try other.changes())
        let renamed = try XCTUnwrap(store.meetings().first)
        XCTAssertEqual(renamed.title, "Friday release")
        XCTAssertEqual(renamed.lines.map(\.text), ["Hello."], "its own lines stay")
        XCTAssertEqual(renamed.recorder, database.nodeID)
        XCTAssertEqual(try database.changes().filter { $0.nodeID == database.nodeID && $0.field == "title" }.count, 1, "the title is not logged back")

        otherStore.delete(id: try XCTUnwrap(own.ref))
        try database.apply(try other.changes())
        XCTAssertEqual(store.meetings(), [])
    }

    func testRenamingAMeetingOnThePhoneLogsOnlyTheTitle() throws {
        let database = StandaloneDatabase(directory: directory)
        let store = LocalMeetingStore(database: database)
        store.save(LocalMeeting(id: "rec-1", startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 60,
                                lines: [.init(start: 0, speakerID: nil, speaker: "Room", text: "Hello.")], speakers: []))
        let before = try database.changes().count
        store.rename(id: "rec-1", title: "  Planning  ")
        XCTAssertEqual(store.meetings().first?.title, "Planning")
        XCTAssertEqual(try database.changes().dropFirst(before).map(\.field), ["title"])
        store.rename(id: "rec-1", title: "  ")
        XCTAssertNil(store.meetings().first?.title, "a blank title clears it")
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
