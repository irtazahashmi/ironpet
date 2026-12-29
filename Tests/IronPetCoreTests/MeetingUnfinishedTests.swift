#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import IronPetCore
@testable import IronPetKit

/// A transcription server that answers every request with one numbered segment and counts the requests.
// URLSession creates the instances on its own queues; the shared counter is guarded by a lock.
private final class CountingStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _requests = 0
    static var requests: Int { lock.lock(); defer { lock.unlock() }; return _requests }
    static func reset() { lock.lock(); _requests = 0; lock.unlock() }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); Self.next(); Self.lock.unlock()
        let body = #"{"text":"again","segments":[{"start":0,"end":1,"text":"again"}]}"#
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    private static func next() { _requests += 1 }
    override func stopLoading() {}
}

/// #1359: the launch sweep finishes the meetings a quit or crash left with a `.unfinished` marker.
@MainActor
final class MeetingUnfinishedTests: XCTestCase {
    private var root: URL!
    private var previousDatabase: Database?
    private var api: MeetingsAPI!
    private var summaryInputs: [String] = []
    private var failSummary = false

    private let partial = "# Meeting 2026-11-14 14:00 (Room)\n[14:00:00] Me: first words\n[14:00:05] (not transcribed: ironpet quit before it was transcribed)\n"
    private let finished = "# Meeting 2026-11-14 14:00 (Room)\n[14:00:00] Me: all the words\n"

    override func setUp() async throws {
        previousDatabase = MeetingStore.database
        MeetingStore.database = try Database(path: nil, migrations: AppMigrations.all)
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-unfinished-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        CountingStub.reset()
        summaryInputs = []
        failSummary = false
        api = MeetingsAPI(recorder: UnsupportedMeetingRecorder(), library: MeetingLibrary(root: root))
        let regenerator = api.regenerator
        regenerator.makeTranscriber = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [CountingStub.self]
            return Transcriber(baseURL: "http://stub.test/v1", model: "m", apiKey: nil, session: URLSession(configuration: configuration))
        }
        regenerator.recogniseSpeakers = { false }
        regenerator.speakerModelsReady = { true }
        regenerator.meetingConfig = { Config.Meetings() }
        regenerator.summarize = { [unowned self] transcript, _, _, _ in
            summaryInputs.append(transcript)
            if failSummary { throw RegenerationError(message: "the agent is not available") }
            return "## Summary\nNew."
        }
    }

    override func tearDown() async throws {
        MeetingStore.database = previousDatabase
        try? FileManager.default.removeItem(at: root)
    }

    /// A folder with two room chunks, marked unfinished unless `marked` is false.
    private func folder(_ name: String, transcript: String? = nil, summary: String? = nil, marked: Bool = true) throws -> URL {
        let folder = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for chunk in ["room-001", "room-002"] {
            let samples = (0..<(3 * WAV.sampleRate)).map { Int16($0 / 20 % 2 == 0 ? 8000 : -8000) }
            try WAV.encode(samples).write(to: folder.appendingPathComponent("\(chunk).wav"))
        }
        if let transcript { try MeetingStore.writeTranscript(transcript, in: folder) }
        if let summary { try MeetingStore.writeSummary(summary, in: folder) }
        if marked { MeetingUnfinished.mark(folder) }
        return folder
    }

    func testMarkedFolderWithAnUntranscribedLineIsTranscribedAgainAndSummarised() async throws {
        let folder = try folder("2026-11-14-1400", transcript: partial)
        await api.finishUnfinished()
        XCTAssertEqual(CountingStub.requests, 2)
        XCTAssertEqual(MeetingStore.readSummary(folder), "## Summary\nNew.\n")
        XCTAssertTrue(try XCTUnwrap(MeetingStore.readTranscript(folder)).contains("again"))
        XCTAssertFalse(MeetingUnfinished.isMarked(folder))
        await api.finishUnfinished()
        XCTAssertEqual(CountingStub.requests, 2, "a second sweep does nothing")
        XCTAssertEqual(summaryInputs.count, 1)
    }

    func testMarkedFolderWithAFinishedTranscriptGetsOnlyASummary() async throws {
        let folder = try folder("2026-11-14-1400", transcript: finished)
        await api.finishUnfinished()
        XCTAssertEqual(CountingStub.requests, 0, "the transcriber is not called")
        XCTAssertEqual(summaryInputs, [finished])
        XCTAssertEqual(MeetingStore.readTranscript(folder), finished)
        XCTAssertNotNil(MeetingStore.readSummary(folder))
        XCTAssertFalse(MeetingUnfinished.isMarked(folder))
    }

    func testMarkedFolderWithASavedSummaryIsLeftAndUnmarked() async throws {
        let folder = try folder("2026-11-14-1400", transcript: partial, summary: "## Summary\nKept.\n")
        await api.finishUnfinished()
        XCTAssertEqual(CountingStub.requests, 0)
        XCTAssertTrue(summaryInputs.isEmpty)
        XCTAssertEqual(MeetingStore.readSummary(folder), "## Summary\nKept.\n")
        XCTAssertEqual(MeetingStore.readTranscript(folder), partial)
        XCTAssertFalse(MeetingUnfinished.isMarked(folder))
    }

    func testUnmarkedFolderWithNoSummaryIsLeftAlone() async throws {
        let folder = try folder("2026-11-14-1400", transcript: partial, marked: false)
        await api.finishUnfinished()
        XCTAssertEqual(CountingStub.requests, 0)
        XCTAssertTrue(summaryInputs.isEmpty)
        XCTAssertNil(MeetingStore.readSummary(folder))
        XCTAssertEqual(MeetingStore.readTranscript(folder), partial)
    }

    func testFailedRebuildRemovesTheMarkerAndKeepsTheError() async throws {
        failSummary = true
        let folder = try folder("2026-11-14-1400", transcript: finished)
        await api.finishUnfinished()
        XCTAssertFalse(MeetingUnfinished.isMarked(folder))
        XCTAssertEqual(api.regenerationErrors["2026-11-14-1400"], "the agent is not available")
        XCTAssertNil(MeetingStore.readSummary(folder))
    }

    func testMarkerIsADotfileThatNoScanReadsAsAChunk() throws {
        let folder = try folder("2026-11-14-1400", transcript: finished)
        XCTAssertNil(MeetingFolderScan.chunkName(MeetingUnfinished.fileName))
        XCTAssertEqual(try MeetingFolderScan.scan(folder).chunks.count, 2)
    }
}
