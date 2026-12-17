#if canImport(CryptoKit)
import CryptoKit
#endif
import XCTest
@testable import IronPetKit

private struct OneSentence: SpeechTranscribing {
    func transcribe(samples: [Float]) async throws -> [TimedSegment] { [TimedSegment(start: 1, end: 5, text: "We ship on Friday.")] }
}

private struct Keys: AgentKeyProviding {
    func apiKey(for provider: AgentProvider) -> String? { "key" }
}

private let reply = """
    data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"Ship Friday."},"finish_reason":"stop"}]}

    data: [DONE]

    """

/// #919: the notes of a recording on the phone.
final class MeetingNotesPhoneTests: XCTestCase {
    private var directory: URL!
    private let notes = "- budget is 40k\n- Ana owns the launch"

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-notes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private var queue: MeetingRecordingQueue { MeetingRecordingQueue(folder: directory.appendingPathComponent("queue")) }
    private var store: LocalMeetingStore { LocalMeetingStore(database: StandaloneDatabase(directory: directory)) }

    private func processor(_ store: LocalMeetingStore, transport: ScriptedTransport?) -> LocalMeetingProcessor {
        let queue = queue
        let routing = ModelRouting(chat: AgentConfig(provider: .compatible, model: "m", baseURL: URL(string: "https://llm.example.com/v1")))
        return LocalMeetingProcessor(directory: directory.appendingPathComponent("work"), meetings: store, transcriber: OneSentence(),
                                     diarizer: nil,
                                     makeSummarizer: { transport.map { MeetingSummarizer(transport: $0, keys: Keys(), routing: routing) } },
                                     notes: { queue.notes($0) })
    }

    private func lastMessage(_ transport: ScriptedTransport) throws -> String {
        let messages = try XCTUnwrap(transport.body(0)["messages"] as? [[String: Any]])
        return try XCTUnwrap(messages.last?["content"] as? String)
    }

    /// S2 and S8: the app dies while it records. A new queue closes the recording, and the meeting and its summary request have the notes.
    func testNotesSurviveTheAppBeingKilledAndAreInTheSummaryRequest() async throws {
        let first = queue
        let id = try first.begin().id
        _ = try first.append(id, wav: AudioFixture.wav(seconds: 30))
        first.setNotes(id, notes)

        let relaunched = queue
        relaunched.closeInterrupted()
        XCTAssertEqual(relaunched.notes(id), notes)
        let store = store
        let transport = ScriptedTransport([reply])
        let completed = await relaunched.drain(using: processor(store, transport: transport))
        XCTAssertEqual(completed, 1)
        XCTAssertEqual(store.meetings().first?.notes, notes)
        let message = try lastMessage(transport)
        XCTAssertTrue(message.hasSuffix("Notes:\n\n" + notes))
        XCTAssertTrue(message.contains("cover the point of every note"))
    }

    /// S5: blank notes leave the request byte for byte as it was.
    func testBlankNotesLeaveTheRequestAsItWas() async throws {
        let before = ScriptedTransport([reply]), blank = ScriptedTransport([reply])
        let routing = ModelRouting(chat: AgentConfig(provider: .compatible, model: "m", baseURL: URL(string: "https://llm.example.com/v1")))
        _ = try await MeetingSummarizer(transport: before, keys: Keys(), routing: routing).summarize(transcript: "Anna: ship it.")
        _ = try await MeetingSummarizer(transport: blank, keys: Keys(), routing: routing).summarize(transcript: "Anna: ship it.", notes: " \n")
        XCTAssertEqual(try lastMessage(blank), "Transcript:\n\nAnna: ship it.")
        XCTAssertEqual(try lastMessage(before), try lastMessage(blank))
        let systems = try [before, blank].map { try XCTUnwrap(($0.body(0)["messages"] as? [[String: Any]])?.first?["content"] as? String) }
        XCTAssertEqual(systems[0], systems[1])
    }

    func testARecordingWithNotesAndNoAudioIsStillSaved() async throws {
        let queue = queue
        let id = try queue.begin().id
        queue.setNotes(id, notes)
        queue.stop(id)
        let store = store
        _ = await queue.drain(using: processor(store, transport: nil))
        XCTAssertEqual(store.meetings().first?.notes, notes)
        XCTAssertEqual(store.meetings().first?.summaryError, "No audio was recorded.")
        XCTAssertTrue(queue.pending.isEmpty)
    }

    /// The Mac's endpoint needs audio and carries no notes, so a notes-only recording sent there is dropped, not sent as 0 chunks.
    func testANotesOnlyRecordingIsNotSentToAMacTransport() async throws {
        struct Mac: MeetingRecordingTransport {
            func sendRecordingChunk(id: String, index: Int, data: Data) async throws {}
            func completeRecording(id: String, count: Int, startedAt: Date) async throws { XCTFail("sent \(count) chunks") }
        }
        let queue = queue
        let id = try queue.begin().id
        queue.setNotes(id, notes)
        queue.stop(id)
        let completed = await queue.drain(using: Mac())
        XCTAssertEqual(completed, 0)
        XCTAssertTrue(queue.pending.isEmpty)
    }

    /// S7: the notes of a saved meeting can be edited, and only they are logged.
    func testEditingTheNotesOfASavedMeetingLogsOnlyTheNotes() throws {
        let database = StandaloneDatabase(directory: directory)
        let store = LocalMeetingStore(database: database)
        store.save(LocalMeeting(id: "rec-1", startedAt: Date(timeIntervalSince1970: 1_800_000_000), duration: 30, lines: [], speakers: []))
        let before = try database.changes().count
        store.setNotes(id: "rec-1", notes)
        XCTAssertEqual(store.meetings().first?.notes, notes)
        XCTAssertEqual(try database.changes().dropFirst(before).map(\.field), ["notes"])
        store.rename(id: "rec-1", title: "Planning")
        XCTAssertEqual(store.meetings().first?.notes, notes)
    }
}
