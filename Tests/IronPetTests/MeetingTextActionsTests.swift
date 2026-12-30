import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetKit
import IronPetMacServer

private final class QuietStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = #"{"text":"Hello.","segments":[{"start":0,"end":1,"text":"Hello."}]}"#
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// #1365: Open transcript, Open summary and Open in chat work when the meeting text is only in the database.
@MainActor
final class MeetingTextActionsTests: XCTestCase {
    private var dir: URL!
    private var previousDatabase: Database?

    override func setUp() async throws {
        TestMemory.isolate()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-textactions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        previousDatabase = MeetingStore.database
        MeetingStore.database = try Database(path: nil, migrations: AppMigrations.all)
    }

    override func tearDown() async throws {
        MeetingStore.database = previousDatabase
        try? FileManager.default.removeItem(at: dir)
    }

    private let transcriptText = "# Meeting\n\n[10:00:05] Speaker 1: Made up words.\n"
    private let summaryText = "## Summary\nSpeaker 1 said made up words.\n"

    /// Records a short made-up meeting, then replaces its texts with known ones. Returns the controller and the meeting folder.
    private func finishedMeeting(summary: Bool) async throws -> (MeetingController, URL) {
        let controller = MeetingController()
        controller.isEnabled = { true }
        controller.meetingConfig = { var m = Config.Meetings(); m.autoSummary = false; return m }
        controller.meetingsRoot = dir.appendingPathComponent("meetings")
        controller.meetingTextDirectory = dir.appendingPathComponent("attachments")
        controller.recogniseSpeakers = { false }
        controller.makeTranscriber = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [QuietStub.self]
            return Transcriber(baseURL: "http://stub.test/v1", model: "m", apiKey: nil, session: URLSession(configuration: configuration))
        }
        let samples = (0..<(4 * WAV.sampleRate)).map { Int16($0 / 20 % 2 == 0 ? 8000 : -8000) }
        let tone = dir.appendingPathComponent("room.wav")
        try WAV.encode(samples).write(to: tone)
        try controller.startTest(mic: tone, them: nil, room: true, appName: "ignored", lengths: .test(2))
        try await waitFor { controller.phase == .recording }
        try await Task.sleep(for: .seconds(2.5))
        controller.stop()
        try await waitFor(seconds: 20) { controller.phase == .done }
        let folder = try XCTUnwrap(controller.folder)
        try MeetingStore.writeTranscript(transcriptText, in: folder)
        if summary { try MeetingStore.writeSummary(summaryText, in: folder) }
        for name in ["transcript.md", "summary.md"] {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
        return (controller, folder)
    }

    private func waitFor(seconds: TimeInterval = 10, _ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > end { return XCTFail("timed out") }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func testOpenTranscriptAndSummaryOpenTheDatabaseTextAndLeaveTheFolderAlone() async throws {
        let (controller, folder) = try await finishedMeeting(summary: true)
        var opened: [URL] = []
        controller.openFile = { opened.append($0) }

        controller.openTranscript()
        try await waitFor { opened.count == 1 }
        controller.openSummary()
        try await waitFor { opened.count == 2 }

        XCTAssertEqual(try String(contentsOf: opened[0], encoding: .utf8), transcriptText)
        XCTAssertEqual(try String(contentsOf: opened[1], encoding: .utf8), summaryText)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("transcript.md").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("summary.md").path))
    }

    func testOpenInChatAttachesBothTexts() async throws {
        let (controller, _) = try await finishedMeeting(summary: true)
        var attached: [[URL]] = []
        controller.onOpenInChat = { attached.append($0) }
        controller.openInChat()
        try await waitFor { attached.count == 1 }
        let files = try XCTUnwrap(attached.first)
        XCTAssertEqual(files.map(\.lastPathComponent), ["transcript.md", "summary.md"])
        guard files.count == 2 else { return }
        XCTAssertEqual(try String(contentsOf: files[0], encoding: .utf8), transcriptText)
        XCTAssertEqual(try String(contentsOf: files[1], encoding: .utf8), summaryText)
    }

    func testOpenInChatAttachesOnlyTheTranscriptWithoutASummary() async throws {
        let (controller, _) = try await finishedMeeting(summary: false)
        var attached: [[URL]] = []
        controller.onOpenInChat = { attached.append($0) }
        controller.openInChat()
        try await waitFor { attached.count == 1 }
        XCTAssertEqual(attached.first?.map(\.lastPathComponent), ["transcript.md"])
    }
}
