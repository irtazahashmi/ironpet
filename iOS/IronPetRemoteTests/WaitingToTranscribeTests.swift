import IronPetKit
import XCTest
@testable import IronPetRemote

/// S10b and S10d of #1392: a meeting recorded without the server waits on the phone, goes out once, and its row gives way to the server's
/// meeting. The first launch after the update removes what the phone's own speech left behind.
@MainActor
final class WaitingToTranscribeTests: XCTestCase {
    private var directory: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("waiting-to-transcribe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suiteName = "waiting-to-transcribe-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suiteName)
    }

    private final class Server: MeetingRecordingTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var reachable = false
        private var _chunks: [String] = []
        private var _completed: [String] = []
        var chunks: [String] { lock.withLock { _chunks } }
        var completed: [String] { lock.withLock { _completed } }
        func setReachable(_ value: Bool) { lock.withLock { reachable = value } }
        func sendRecordingChunk(id: String, index: Int, data: Data) async throws {
            try lock.withLock { guard reachable else { throw URLError(.notConnectedToInternet) }; _chunks.append("\(id)/\(index)") }
        }
        func completeRecording(id: String, count: Int, startedAt: Date) async throws {
            try lock.withLock { guard reachable else { throw URLError(.notConnectedToInternet) }; _completed.append("\(id):\(count)") }
        }
    }

    private func wav() -> Data { Data(repeating: 1, count: 3_200) }

    // S10b
    func testAMeetingRecordedOfflineWaitsGoesOutOnceAndGivesWayToTheServersMeeting() async throws {
        let queue = MeetingRecordingQueue(folder: directory.appendingPathComponent("queue"))
        let agent = StandaloneAgentModel(settings: StandaloneSettings(defaults: defaults), directory: directory.appendingPathComponent("db"), recordings: queue)
        let model = agent.meetingsModel
        let server = Server()

        let recording = try queue.begin()
        try queue.append(recording.id, wav: wav())
        try queue.append(recording.id, wav: wav())
        queue.stop(recording.id)
        model.reload()
        XCTAssertEqual(model.waitingRecordings.map(\.id), [recording.id], "the Meetings list shows the recording")
        XCTAssertEqual(WaitingToTranscribe.text, "Waiting to transcribe")

        let away = await queue.drain(using: server)
        XCTAssertEqual(away, 0, "the server is away")
        model.reload()
        XCTAssertEqual(model.waitingRecordings.map(\.id), [recording.id])
        XCTAssertEqual(queue.unconfirmed(recording.id), [0, 1], "the audio is still on the phone")

        server.setReachable(true)
        let first = await queue.drain(using: server)
        let second = await queue.drain(using: server)
        XCTAssertEqual(first, 1)
        XCTAssertEqual(second, 0, "a second drain sends nothing")
        XCTAssertEqual(server.chunks, ["\(recording.id)/0", "\(recording.id)/1"])
        XCTAssertEqual(server.completed, ["\(recording.id):2"])
        model.reload()
        XCTAssertEqual(model.waitingRecordings.map(\.id), [recording.id], "the row stays until the server's meeting arrives")

        // The server's meeting has its own id and the start of the recording. It arrives by sync into the local copy.
        agent.meetings.save(CachedMeeting(id: "server-meeting", startedAt: recording.startedAt, duration: 60,
                                         lines: [.init(start: 0, speakerID: nil, speaker: "Room", text: "Ship on Friday.")], speakers: [], summary: "Ship Friday."))
        model.reload()
        XCTAssertTrue(model.waitingRecordings.isEmpty)
        XCTAssertEqual(model.meetings.map(\.id), ["server-meeting"])
        XCTAssertEqual(model.meetings.first?.summary, "Ship Friday.")
    }

    // S10d
    func testTheFirstLaunchRemovesTheModelsTheVoicesAndTheKeychainItemOnce() throws {
        let files = FileManager.default
        for path in LegacySpeechCleanup.folders {
            let folder = directory.appendingPathComponent(path, isDirectory: true)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data([1]).write(to: folder.appendingPathComponent("model.bin"))
        }
        try Data([1]).write(to: directory.appendingPathComponent("standalone-voices.enc"))
        try Data([1]).write(to: directory.appendingPathComponent("standalone-database.sqlite"))
        defaults.set("small", forKey: "standalone.voice")
        defaults.set("ghost", forKey: StandaloneSettings.petKey)
        var removed: [String] = []

        LegacySpeechCleanup.run(support: directory, defaults: defaults) { removed.append($0) }
        XCTAssertEqual(removed, ["dev.ironpet.remote.voiceprints"])
        for path in LegacySpeechCleanup.folders { XCTAssertFalse(files.fileExists(atPath: directory.appendingPathComponent(path).path), path) }
        XCTAssertTrue(LegacySpeechCleanup.folders.contains("FluidAudio/Models"))
        XCTAssertFalse(files.fileExists(atPath: directory.appendingPathComponent("standalone-voices.enc").path))
        XCTAssertTrue(files.fileExists(atPath: directory.appendingPathComponent("standalone-database.sqlite").path), "the phone's database stays")
        XCTAssertNil(defaults.object(forKey: "standalone.voice"))
        XCTAssertEqual(defaults.string(forKey: StandaloneSettings.petKey), "ghost")

        let again = directory.appendingPathComponent("FluidAudio/Models", isDirectory: true)
        try files.createDirectory(at: again, withIntermediateDirectories: true)
        LegacySpeechCleanup.run(support: directory, defaults: defaults) { removed.append($0) }
        XCTAssertEqual(removed.count, 1, "the second launch does nothing")
        XCTAssertTrue(files.fileExists(atPath: again.path))
    }
}
