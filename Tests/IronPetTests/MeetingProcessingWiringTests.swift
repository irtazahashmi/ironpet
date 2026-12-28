import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetKit
import IronPetMacServer

private final class Stub: URLProtocol, @unchecked Sendable {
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

/// Step 7e (#766): the app's wiring of meeting processing. The rule and the exchange are in `MeetingProcessingTests`.
@MainActor
final class MeetingProcessingWiringTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-processing-wiring-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private func tone() throws -> URL {
        let samples = (0..<(4 * WAV.sampleRate)).map { Int16($0 / 20 % 2 == 0 ? 8000 : -8000) }
        let url = dir.appendingPathComponent("room.wav")
        try WAV.encode(samples).write(to: url)
        return url
    }

    private func waitFor(seconds: Double = 30, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > end { return XCTFail("timed out") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func record(processesHere: Bool) async throws -> MeetingController {
        let controller = MeetingController()
        controller.isEnabled = { true }
        controller.meetingConfig = { var m = Config.Meetings(); m.autoSummary = false; return m }
        controller.meetingsRoot = dir.appendingPathComponent("meetings")
        controller.recogniseSpeakers = { false }
        controller.processesHere = { processesHere }
        controller.makeTranscriber = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [Stub.self]
            return Transcriber(baseURL: "http://stub.test/v1", model: "m", apiKey: nil, session: URLSession(configuration: configuration))
        }
        try controller.startTest(mic: try tone(), them: nil, room: true, appName: "ignored", lengths: .test(2))
        try await waitFor { controller.phase == .recording }
        try await Task.sleep(for: .seconds(4.5))
        controller.stop()
        try await waitFor { controller.phase == .done }
        return controller
    }

    /// A Mac that is not the job host keeps the recording and makes no text.
    func testAMacThatIsNotTheHostKeepsTheRecordingAndMakesNoText() async throws {
        let controller = try await record(processesHere: false)
        let folder = try XCTUnwrap(controller.folder)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertTrue(names.contains { $0.hasSuffix(".wav") }, "the audio is kept: \(names)")
        XCTAssertFalse(names.contains("transcript.md"), "nothing is transcribed here: \(names)")
        XCTAssertFalse(names.contains("summary.md"))
        XCTAssertTrue(controller.lines.isEmpty)
    }

    /// The control: the host transcribes its own recording, as before step 7e.
    func testTheHostTranscribesItsOwnRecording() async throws {
        let controller = try await record(processesHere: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: try XCTUnwrap(controller.folder).path)
        XCTAssertTrue(names.contains("transcript.md"), "\(names)")
        XCTAssertFalse(controller.lines.isEmpty)
    }

    /// `attach(meetingProcessing:)` makes a pass at once: a meeting this Mac recorded unprocessed, with its audio here, is transcribed.
    func testAttachingMeetingProcessingRunsAPassForAMeetingDesignatedToThisMac() async throws {
        let database = APITestSupport.memoryDatabase()
        let log = SyncFiles(database: database)
        SyncFiles.shared = log
        let root = dir.appendingPathComponent("library")
        let folder = root.appendingPathComponent("2026-12-01-1030", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try WAV.encode([Int16](repeating: 1000, count: WAV.sampleRate * 10)).write(to: folder.appendingPathComponent("mic-001.wav"))
        log.meeting(folder)

        let library = MeetingLibrary(root: root)
        library.regenerator.makeTranscriber = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [Stub.self]
            return Transcriber(baseURL: "http://stub.test/v1", model: "m", apiKey: nil, session: URLSession(configuration: configuration))
        }
        library.regenerator.recogniseSpeakers = { false }
        library.regenerator.speakerModelsReady = { false }
        library.regenerator.meetingConfig = { Config.Meetings() }
        library.regenerator.summarize = { _, _, _, _ in "## Summary\nShip on Friday.\n" }
        let api = APITestSupport.makeAPI(database: database, meetingLibrary: library)
        api.attach(sync: database)
        api.attach(meetingProcessing: database, decode: { _ in [] })

        try await waitFor { FileManager.default.fileExists(atPath: folder.appendingPathComponent("transcript.md").path) }
        XCTAssertTrue(try String(contentsOf: folder.appendingPathComponent("transcript.md"), encoding: .utf8).contains("Ship on Friday."))
        let ref = try XCTUnwrap(MeetingIdentity.storedRef(folder: folder))
        let node = NodeIdentity.nodeID(in: database)
        let claim = try database.read { try MeetingProcessing.fields($0, ref: ref)?.processedBy }
        XCTAssertEqual(claim, node, "this Mac holds the claim")
    }
}
