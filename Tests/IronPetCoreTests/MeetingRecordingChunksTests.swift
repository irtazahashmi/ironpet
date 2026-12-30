#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import IronPetCore
import IronPetKit

private final class ChunkStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = #"{"text":"hello there","segments":[{"start":0,"end":2,"text":"hello there"}]}"#
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private struct OneSpeaker: SpeakerDiarizing {
    func diarize(wav: URL) async throws -> ChunkDiarization {
        var embedding = [Float](repeating: 0, count: 256)
        embedding[1] = 1
        return ChunkDiarization(speakers: [ChunkSpeaker(localId: "a", embedding: embedding, turns: [0...2])])
    }
}

@MainActor
final class MeetingRecordingChunksTests: XCTestCase {
    private var dir: URL!
    private var root: URL!
    private var library: MeetingLibrary!
    private var api: MeetingsAPI!
    private let id = UUID().uuidString

    /// A one second tone as the phone's recorder writes it.
    private func chunk(_ seed: Int16 = 8000) -> Data { WAV.encode((0..<WAV.sampleRate).map { $0 / 20 % 2 == 0 ? seed : -seed }) }

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-chunks-\(UUID().uuidString)")
        root = dir.appendingPathComponent("meetings")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        library = MeetingLibrary(root: root)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ChunkStub.self]
        library.regenerator.makeTranscriber = { Transcriber(baseURL: "http://stub.test/v1", model: "m", apiKey: nil, session: URLSession(configuration: configuration)) }
        library.regenerator.recogniseSpeakers = { true }
        library.regenerator.speakerModelsReady = { true }
        library.regenerator.diarizer = OneSpeaker()
        library.regenerator.meetingConfig = { Config.Meetings() }
        library.regenerator.summarize = { _, _, _, _ in "## Summary\nThey said hello.\n" }
        library.importer.makeChunker = { Chunker(minSamples: WAV.sampleRate, maxSamples: 2 * WAV.sampleRate) }
        api = MeetingsAPI(recorder: UnsupportedMeetingRecorder(), library: library)
        api.recordings = MeetingRecordingChunks(folder: dir.appendingPathComponent("recordings"))
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    // S3
    func testAChunkSentTwiceIsKeptOnceAndTheRecordingNeedsEveryIndex() async throws {
        let store = api.recordings
        XCTAssertTrue(try store.store(id: id, index: 0, wav: chunk(8000)))
        XCTAssertFalse(try store.store(id: id, index: 0, wav: chunk(1000)), "a retry changes nothing")
        XCTAssertEqual(try Data(contentsOf: store.files(id: id, count: 1)[0]), chunk(8000), "the first copy stays")
        XCTAssertThrowsError(try store.files(id: id, count: 3)) { XCTAssertEqual($0 as? MeetingRecordingChunks.Failure, .missing([1, 2])) }
        try store.store(id: id, index: 2, wav: chunk())
        try store.store(id: id, index: 1, wav: chunk())
        XCTAssertEqual(try store.files(id: id, count: 3).map(\.lastPathComponent), ["000000.wav", "000001.wav", "000002.wav"], "in index order")
    }

    func testAChunkThatIsNotOurWAVIsRefused() async {
        XCTAssertThrowsError(try api.recordings.store(id: id, index: 0, wav: Data(repeating: 1, count: 100)))
        XCTAssertThrowsError(try api.recordings.store(id: "../x", index: 0, wav: chunk()))
        XCTAssertThrowsError(try api.recordings.store(id: id, index: MeetingRecordingChunks.maxChunks, wav: chunk()))
    }

    // S1, S5
    func testACompletedRecordingBecomesARoomMeetingAndTheMacKeepsTheAudio() async throws {
        for index in [1, 0, 2] { try api.storeChunk(id: id, index: index, data: chunk()) }
        do {
            try api.completeRecording(id: id, count: 4, startedAt: Date())
            XCTFail("chunk 3 is missing")
        } catch let error as APIError {
            XCTAssertEqual(error.code, .conflict)
            XCTAssertTrue(error.message.contains("3"), error.message)
        }
        XCTAssertEqual(library.meetings.count, 0, "an incomplete recording makes no meeting")
        let started = Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 28, hour: 9, minute: 30))!
        let task = try api.completeRecording(id: id, count: 3, startedAt: started)
        let again = try api.completeRecording(id: id, count: 3, startedAt: started)
        await task.value
        await again.value
        await library.reloaded()
        XCTAssertEqual(library.meetings.map(\.id), ["2026-11-28-0930"], "asking again after a lost answer makes no second meeting")
        let record = try XCTUnwrap(library.meetings.first)
        let audio = try FileManager.default.contentsOfDirectory(atPath: record.folder.path).filter { $0.hasPrefix("room-") && $0.hasSuffix(".wav") }.sorted()
        XCTAssertEqual(audio, ["room-001.wav", "room-002.wav"], "3 s of audio in chunks of 1 to 2 s, kept in the meeting")
        XCTAssertTrue(try String(contentsOf: record.transcriptURL, encoding: .utf8).contains("hello there"))
        XCTAssertEqual(try String(contentsOf: record.summaryURL, encoding: .utf8), "## Summary\nThey said hello.\n")
        XCTAssertThrowsError(try api.recordings.files(id: id, count: 1), "the upload chunks are cleaned up")
    }

    // S5
    func testAChunkSentAfterTheRecordingWasCompletedIsAcceptedAndIgnored() async throws {
        try api.storeChunk(id: id, index: 0, data: chunk())
        let task = try api.completeRecording(id: id, count: 1, startedAt: Date())
        await task.value
        XCTAssertNoThrow(try api.storeChunk(id: id, index: 0, data: chunk()))
        XCTAssertThrowsError(try api.recordings.files(id: id, count: 1))
    }

    // Desktop S1: two tracks become a two-track meeting
    func testTwoTrackChunksImportAsATwoTrackMeetingWithTheAppName() async throws {
        for index in 0..<2 {
            try api.storeChunk(id: id, index: index, data: chunk(8000), track: .me)
            try api.storeChunk(id: id, index: index, data: chunk(6000), track: .them)
        }
        XCTAssertEqual(try api.recordings.files(id: id, count: 2, track: .me).map(\.lastPathComponent), ["mic-000000.wav", "mic-000001.wav"])
        XCTAssertThrowsError(try api.completeRecording(id: id, counts: [.me: 2, .them: 3], startedAt: Date(), app: "Zoom"), "a missing them chunk") {
            XCTAssertEqual(($0 as? APIError)?.code, .conflict)
        }
        let started = Calendar.current.date(from: DateComponents(year: 2026, month: 11, day: 28, hour: 9, minute: 30))!
        let task = try api.completeRecording(id: id, counts: [.me: 2, .them: 2], startedAt: started, app: "Zoom (work)\nx")
        await task.value
        await library.reloaded()
        let record = try XCTUnwrap(library.meetings.first)
        XCTAssertFalse(record.isRoom, "a call, not a room meeting")
        let files = try FileManager.default.contentsOfDirectory(atPath: record.folder.path)
        XCTAssertTrue(files.contains { $0.hasPrefix("mic-") }, "\(files)")
        XCTAssertTrue(files.contains { $0.hasPrefix("them-") }, "\(files)")
        XCTAssertFalse(files.contains { $0.hasPrefix("room-") })
        let transcript = try String(contentsOf: record.transcriptURL, encoding: .utf8)
        XCTAssertTrue(transcript.hasPrefix("# Meeting 2026-11-28 09:30 (Zoom workx)"), transcript)
        XCTAssertTrue(transcript.contains("**Me**") || transcript.contains("Me"), transcript)
    }

    func testARecordingMixingRoomAndTwoTracksIsRefused() async throws {
        XCTAssertThrowsError(try api.completeRecording(id: id, counts: [.room: 1, .me: 1], startedAt: Date(), app: nil))
        XCTAssertThrowsError(try api.completeRecording(id: id, counts: [.me: 1], startedAt: Date(), app: nil))
    }

    // Desktop S9: complete again after a restart of the server
    func testCompleteAfterARestartAnswersAcceptedAndImportsNothingTwice() async throws {
        try api.storeChunk(id: id, index: 0, data: chunk(), track: .me)
        try api.storeChunk(id: id, index: 0, data: chunk(), track: .them)
        let task = try api.completeRecording(id: id, counts: [.me: 1, .them: 1], startedAt: Date(), app: "Meet")
        await task.value
        await library.reloaded()
        XCTAssertEqual(library.meetings.count, 1)
        // A new server process: a new API over the same folders.
        let restarted = MeetingsAPI(recorder: UnsupportedMeetingRecorder(), library: library)
        restarted.recordings = MeetingRecordingChunks(folder: dir.appendingPathComponent("recordings"))
        XCTAssertNoThrow(try restarted.completeRecording(id: id, counts: [.me: 1, .them: 1], startedAt: Date(), app: "Meet"), "no 409 for missing chunks")
        XCTAssertNoThrow(try restarted.storeChunk(id: id, index: 0, data: chunk(), track: .me), "a late chunk is confirmed and ignored")
        await library.reloaded()
        XCTAssertEqual(library.meetings.count, 1, "no second meeting")
        XCTAssertThrowsError(try restarted.recordings.files(id: id, count: 1, track: .me), "the chunk was not written again")
    }

    // Desktop B2: the names the call window showed go to the server with `complete` and name the voice of the Them track
    func testASpeakerTimelineNamesTheVoiceOfTheOtherSide() async throws {
        try api.storeChunk(id: id, index: 0, data: chunk(), track: .me)
        try api.storeChunk(id: id, index: 0, data: chunk(), track: .them)
        let timeline = SpeakerTimeline(wire: [["t": 1.0, "name": "Mira"], ["t": 0.0, "name": "Mira"], ["t": 0.5, "name": "  "], ["t": -3.0, "name": "Nobody"]])
        XCTAssertEqual(timeline.samples.map(\.time), [0.0, 1.0], "sorted, and a blank name or a negative time is dropped")
        let task = try api.completeRecording(id: id, counts: [.me: 1, .them: 1], startedAt: Date(), app: "Teams", speakerTimeline: timeline)
        await task.value
        await library.reloaded()
        let meeting = try XCTUnwrap(library.meetings.first)
        let transcript = try XCTUnwrap(MeetingStore.readTranscript(meeting.folder))
        XCTAssertTrue(transcript.contains("Mira"), transcript)
        XCTAssertEqual(SpeakerTimeline.read(in: meeting.folder)?.samples.count, 2, "the folder keeps names and times, nothing else")
        let file = try String(contentsOf: meeting.folder.appendingPathComponent(SpeakerTimeline.fileName), encoding: .utf8)
        XCTAssertFalse(file.contains("Nobody"))
    }

    func testARecordingWithoutATimelineLeavesTheVoiceUnnamed() async throws {
        try api.storeChunk(id: id, index: 0, data: chunk(), track: .me)
        try api.storeChunk(id: id, index: 0, data: chunk(), track: .them)
        let task = try api.completeRecording(id: id, counts: [.me: 1, .them: 1], startedAt: Date(), app: "Teams")
        await task.value
        await library.reloaded()
        let meeting = try XCTUnwrap(library.meetings.first)
        XCTAssertNil(SpeakerTimeline.read(in: meeting.folder))
        XCTAssertFalse(try XCTUnwrap(MeetingStore.readTranscript(meeting.folder)).contains("Mira"))
    }

    func testTheAcceptedMarkerOutlivesTheChunksUntilItIsOld() throws {
        let store = api.recordings
        store.markAccepted(id: id, .init(startedAt: Date(), counts: ["mic": 1], app: nil))
        store.removeStale(olderThan: 2 * 86400)
        XCTAssertNotNil(store.accepted(id: id))
        store.removeStale(olderThan: 2 * 86400, now: Date().addingTimeInterval(MeetingRecordingChunks.markerAge + 10))
        XCTAssertNil(store.accepted(id: id))
    }
}
