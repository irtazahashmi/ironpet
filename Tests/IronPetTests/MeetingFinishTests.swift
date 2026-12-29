import AppKit
import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetKit
import IronPetMacServer

// URLSession creates the instances; the shared state is set before a request and read after.
private final class AnswerStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = #"{"text":"Ship on Friday.","segments":[{"start":0,"end":1,"text":"Ship on Friday."}]}"#
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// A transcription server that never answers.
// Never answers; holds no shared state.
private final class SilentStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

/// #1359: a stopped meeting always reaches `done`, with its transcript and summary in the database. The summary agent is a small ACP
/// program, as in `MeetingNotesPromptTests`.
@MainActor
final class MeetingFinishTests: XCTestCase {
    private var dir: URL!
    private var previousDatabase: Database?

    private static let script = #"""
    #!/usr/bin/env python3
    import json, sys
    def send(o): sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
    for line in sys.stdin:
        m = json.loads(line)
        method, mid = m.get("method"), m.get("id")
        if method == "initialize":
            send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
        elif method == "session/new":
            send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "s"}})
        elif method == "session/prompt":
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s", "update":
                  {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "## Summary\nShip on Friday."}}}})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        elif mid is not None:
            send({"jsonrpc": "2.0", "id": mid, "result": {}})
    """#

    override func setUp() async throws {
        TestMemory.isolate()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-finish-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let agent = dir.appendingPathComponent("fake-agent")
        try Self.script.write(to: agent, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agent.path)
        previousDatabase = MeetingStore.database
        MeetingStore.database = try Database(path: nil, migrations: AppMigrations.all)
    }

    override func tearDown() async throws {
        MeetingStore.database = previousDatabase
        try? FileManager.default.removeItem(at: dir)
    }

    private var root: URL { dir.appendingPathComponent("meetings") }

    private func waitFor(seconds: TimeInterval = 20, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > end { return XCTFail("timed out") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func controller(stub: URLProtocol.Type) -> MeetingController {
        let controller = MeetingController()
        controller.isEnabled = { true }
        controller.meetingConfig = { Config.Meetings() }
        controller.meetingsRoot = root
        controller.recogniseSpeakers = { false }
        controller.spawner = POSIXProcessSpawner()
        let agent = ACPAgent(id: "fake", name: "Fake", command: dir.appendingPathComponent("fake-agent").path, args: [], helper: nil)
        controller.findSummaryAgent = { _ in agent }
        controller.makeTranscriber = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [stub]
            return Transcriber(baseURL: "http://stub.test/v1", model: "m", apiKey: nil, session: URLSession(configuration: configuration))
        }
        return controller
    }

    private func start(_ controller: MeetingController) async throws -> URL {
        let samples = (0..<(4 * WAV.sampleRate)).map { Int16($0 / 20 % 2 == 0 ? 8000 : -8000) }
        let tone = dir.appendingPathComponent("room.wav")
        try WAV.encode(samples).write(to: tone)
        try controller.startTest(mic: tone, them: nil, room: true, appName: "ignored", lengths: .test(2))
        try await waitFor { controller.phase == .recording }
        return try XCTUnwrap(controller.folder)
    }

    /// S0: with the texts in the database, a stopped recording still gets its summary and reaches done. The `.unfinished` marker is there
    /// while it records and gone at done.
    func testStoppedRecordingReachesDoneWithItsSummaryInTheDatabase() async throws {
        let controller = controller(stub: AnswerStub.self)
        let folder = try await start(controller)
        let marker = folder.appendingPathComponent(".unfinished")
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "marked from the start of the recording")
        try await Task.sleep(for: .seconds(2.5))
        controller.stop()
        try await waitFor(seconds: 15) { controller.phase == .done }
        XCTAssertEqual(controller.phase, .done)
        XCTAssertTrue(try XCTUnwrap(MeetingStore.readSummary(folder)).contains("Ship on Friday."))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "cleared at done")
    }

    /// S1: a chunk that never answers does not keep the meeting in `finishing`. It is marked not transcribed, with the limit as the
    /// reason, and its audio stays in the folder.
    func testChunkThatNeverAnswersLeavesFinishingAfterTheLimit() async throws {
        let controller = controller(stub: SilentStub.self)
        controller.chunkTimeout = 1
        let folder = try await start(controller)
        try await Task.sleep(for: .seconds(2.5))
        controller.stop()
        try await waitFor(seconds: 20) { controller.phase == .done }
        XCTAssertEqual(controller.phase, .done)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertTrue(names.contains { $0.hasPrefix("room-") && $0.hasSuffix(".wav") }, "the chunk's audio stays: \(names)")
        let transcript = try XCTUnwrap(MeetingStore.readTranscript(folder))
        let missed = transcript.components(separatedBy: "\n").filter { $0.contains("(not transcribed:") }
        XCTAssertFalse(missed.isEmpty, transcript)
        XCTAssertTrue(missed.allSatisfy { $0.contains("transcription did not finish within 1 second") }, "\(missed)")
    }

    func testTimeoutReasonNamesTheLimit() {
        XCTAssertEqual(MeetingController.timeoutReason(600), "transcription did not finish within 10 minutes")
        XCTAssertEqual(MeetingController.timeoutReason(60), "transcription did not finish within 1 minute")
        XCTAssertEqual(MeetingController.timeoutReason(1), "transcription did not finish within 1 second")
    }
}
