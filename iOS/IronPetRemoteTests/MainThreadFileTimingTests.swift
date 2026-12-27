import CryptoKit
import XCTest
import IronPetKit
@testable import IronPetRemote

/// How long each file path of the iPhone keeps the main thread (#1245). Each test runs the path on the main thread, the way the app
/// calls it, and logs one `TIMING` line: path, size, milliseconds. Read the lines as a table. A path that is on
/// another thread by now logs the time of its main-thread part only, which is what the app waits for.
@MainActor
final class MainThreadFileTimingTests: XCTestCase {
    private var dir: URL!
    private let deadEndpoint = ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:1")!)

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-timing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func milliseconds(_ body: () throws -> Void) rethrows -> Double {
        let clock = ContinuousClock()
        let elapsed = try clock.measure(body)
        return Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
    }

    /// The median of the runs, with the load average at the time, because the machine is shared.
    private func report(_ path: String, _ size: String, _ ms: Double) {
        var load = [Double](repeating: 0, count: 3)
        getloadavg(&load, 3)
        NSLog("TIMING|%@|%@|%.2f|load %.1f", path, size, ms, load[0])
    }

    /// Runs `setup` then `body` five times and returns the median time of `body`.
    private func median(setup: () -> Void = {}, _ body: () throws -> Void) rethrows -> Double {
        var times: [Double] = []
        for _ in 0..<5 { setup(); times.append(try milliseconds(body)) }
        return times.sorted()[2]
    }

    func testEnqueueOfA200MBFile() throws {
        let source = dir.appendingPathComponent("talk.m4a")
        FileManager.default.createFile(atPath: source.path, contents: nil)
        let handle = try FileHandle(forWritingTo: source)
        let megabyte = Data(repeating: 3, count: 1_048_576)
        for _ in 0..<200 { try handle.write(contentsOf: megabyte) }
        try handle.close()
        let queue = MeetingUploadQueue(folder: dir.appendingPathComponent("uploads"))
        let ms = try milliseconds { _ = try queue.enqueue(copying: source) }
        report("MeetingUploadQueue.enqueue(copying:)", "200 MB file", ms)
    }

    private func page() -> SavedChat {
        let items = (0..<500).map { index -> RemoteChatItem in
            if index % 25 == 0 {
                return RemoteChatItem(id: "tool-\(index)", kind: "tool", date: Date(), text: "Bash: swift test --filter Something", ok: true,
                                      run: ToolRun(name: "Bash", askedNode: "node-1", askedAgent: "1", ranNode: "node-1"))
            }
            return RemoteChatItem(id: "m-\(index)", kind: index % 2 == 0 ? "user" : "assistant", date: Date(), origin: "ios",
                                  text: String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 12))
        }
        return SavedChat(etag: "\"abc\"", snapshot: RemoteChatSnapshot(title: "Timing", items: items), hasOlderHistory: true)
    }

    func testChatCacheSaveOf500Messages() {
        let cache = FileChatCache(url: dir.appendingPathComponent("chat-timing.json"))
        let saved = page()
        let ms = median { cache.save(saved) }
        report("ChatCache.save", "500 messages, 20 tool runs", ms)
    }

    func testPersistOutboxWith20Messages() async throws {
        let store = FileOutboxStore(url: dir.appendingPathComponent("outbox.json"))
        let model = ChatModel(client: IronPetClient(endpoint: deadEndpoint, token: "t"), events: SharedEventSource(EventConnection(client: IronPetClient(endpoint: deadEndpoint, token: "t"))), onUnauthorized: {})
        model.socket = FakeChatSocket(open: false)
        model.useOutbox(store)
        for index in 0..<19 {
            model.draft = "typed message \(index) " + String(repeating: "x", count: 200)
            await model.send()
        }
        let id = UUID().uuidString.lowercased()
        model.voiceEvent(.started(id: id, carry: false))
        // 30 s of 16 kHz 16-bit mono audio.
        model.voiceEvent(.offline(id: id, audio: Data(repeating: 5, count: MeetingRecordingFormat.chunkBytes)))
        XCTAssertEqual(model.outbox.count, 20)
        let first = milliseconds { model.persistOutbox() }
        let again = median { model.persistOutbox() }
        report("ChatModel.persistOutbox (first call, writes the recording)", "20 messages, one 30 s voice message", first)
        report("ChatModel.persistOutbox (later calls)", "20 messages, one 30 s voice message", again)
    }

    func testOneRecorderChunk() throws {
        let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings"))
        let recording = try queue.begin()
        var buffer = Data()
        let ms = try median(setup: { buffer = Data(repeating: 1, count: MeetingRecordingFormat.chunkBytes + 4_000) }) {
            try queue.append(recording.id, wav: MeetingRecordingFormat.wav(pcm: Data(buffer.prefix(MeetingRecordingFormat.chunkBytes))))
            buffer.removeFirst(MeetingRecordingFormat.chunkBytes)
        }
        report("MeetingRecorder chunk write", "one 30 s chunk (960 KB)", ms)
    }

    func testNotesSaveOf20000Characters() throws {
        let queue = MeetingRecordingQueue(folder: dir.appendingPathComponent("recordings"))
        let recording = try queue.begin()
        var text = ""
        var round = 0
        let ms = median(setup: { round += 1; text = String(repeating: Character(UnicodeScalar(96 + UInt8(round))), count: 20_000) }) { queue.setNotes(recording.id, text) }
        report("notes save (MeetingRecordingQueue.setNotes)", "20,000 characters", ms)
        XCTAssertEqual(queue.notes(recording.id), text)
    }

    func testTheListingAndCleanupWith200Files() throws {
        for index in 0..<200 {
            let name = index % 2 == 0 ? "outbox-\(String(format: "%012x", index)).json" : "chat-\(String(format: "%012x", index)).json"
            try Data("{}".utf8).write(to: dir.appendingPathComponent(name))
        }
        let ms = milliseconds { _ = FileOutboxStore.forToken("token", in: dir) }
        report("FileOutboxStore.forToken (list and delete)", "200 files", ms)
        let again = milliseconds { _ = FileOutboxStore.forToken("token", in: dir) }
        report("FileOutboxStore.forToken (list, nothing to delete)", "200 files", again)
        // The chat cache lists the Application Support folder of the app.
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        var made: [URL] = []
        for index in 0..<200 {
            let url = support.appendingPathComponent("chat-timing\(index).json")
            try Data("{}".utf8).write(to: url)
            made.append(url)
        }
        defer { for url in made { try? FileManager.default.removeItem(at: url) } }
        let chat = milliseconds { _ = FileChatCache.forToken("token") }
        report("FileChatCache.forToken (list and delete)", "200 files", chat)
        let chatAgain = milliseconds { _ = FileChatCache.forToken("token") }
        report("FileChatCache.forToken (list, nothing to delete)", "200 files", chatAgain)
    }
}
