import IronPetKit
import Security
import XCTest
@testable import IronPetRemote

/// Answers each request of the agent loop with the next scripted stream.
final class ScriptedAgentTransport: AgentTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String]
    private(set) var requests: [AgentHTTPRequest] = []
    init(_ answers: [String]) { self.answers = answers }

    func lines(for request: AgentHTTPRequest) -> AsyncThrowingStream<String, Error> {
        lock.lock(); requests.append(request); let text = answers.isEmpty ? "" : answers.removeFirst(); lock.unlock()
        return AsyncThrowingStream { continuation in
            for line in text.components(separatedBy: "\n") { continuation.yield(line) }
            continuation.finish()
        }
    }
}

private struct NoCalendar: DeviceCalendarHost {
    func events(from start: Date, to end: Date) async throws -> [CalendarEntry] { [] }
    func addReminder(title: String, due: Date?) async throws {}
}

private struct NoFetcher: WebFetching { func fetch(_ url: URL) async throws -> String { "" } }

/// What is left of the old Phone agent screen: its queue of inbox items, delivered to the Mac, and its provider and model settings.
@MainActor
final class PhoneAgentTests: XCTestCase {
    var server: MockIronPetServer!
    var directory: URL!
    var defaults: UserDefaults!
    var suite: String!

    override func setUpWithError() throws {
        server = MockIronPetServer()
        try server.start()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("phone-agent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        suite = "phone-agent-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() async throws {
        server.stop()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    private var queueFile: URL { directory.appendingPathComponent("queue.json") }

    private func inbox(reachable: Bool = true) -> PhoneInbox {
        let base = reachable ? server.baseURL : URL(string: "http://127.0.0.1:1")!
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: base), token: server.token)
        return PhoneInbox(store: FileInboxQueueStore(url: queueFile), remote: ClientInboxRemote(client))
    }

    func testTheChatPickerNeverOffersAnAgentThatRunsOnAPhone() async throws {
        server.agentRecords = [RemoteAgentRecord(id: "agent_default", name: "Ghost"), RemoteAgentRecord(id: "agent_phone", number: 2, name: "Ghost on iPhone", agentCli: "anthropic", deviceID: "dev")]
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        let events = SharedEventSource(EventConnection(client: client))
        let main = ChatModel(client: client, events: events, onUnauthorized: {})
        let chats = AgentChatsModel(client: client, events: events, main: main, makeChat: { _ in ChatModel(client: client, events: events, onUnauthorized: {}) }, onUnauthorized: {})
        await chats.reload()
        XCTAssertEqual(chats.records.map(\.id), ["agent_default"])
        XCTAssertFalse(chats.showsAgents)
    }

    /// #703 S4: an item queued while the Mac was away waits in a file, and the phone sends it when the Mac answers, once.
    func testAnItemQueuedWhileTheMacWasAwayIsDeliveredWhenItAnswers() async throws {
        let away = inbox(reachable: false)
        let outcome = await away.add(title: "Call Tom", due: "2026-11-27")
        guard case .queued = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(server.addedByPhone.isEmpty)
        let stored = try String(contentsOf: queueFile, encoding: .utf8)
        XCTAssertTrue(stored.contains("Call Tom"), "the queue is on disk, so an app restart keeps it")

        // The Mac comes back: a new launch reads the same file and sends the item.
        let taken = await inbox().flush()
        XCTAssertEqual(taken, 1)
        XCTAssertEqual(server.addedByPhone.compactMap { $0["title"] as? String }, ["Call Tom"])
        XCTAssertEqual(server.addedByPhone.first?["due"] as? String, "2026-11-27")
        XCTAssertTrue((server.addedByPhone.first?["id"] as? String)?.hasPrefix("phone-") == true)
        XCTAssertTrue(server.suggestions.contains { $0.title == "Call Tom" }, "the item is in the Mac's inbox")
        let waiting = await inbox().pending
        XCTAssertTrue(waiting.isEmpty)

        // Sending again, as a lost answer would, adds nothing.
        try await IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
            .deliver(QueuedInboxItem(id: try XCTUnwrap(server.addedByPhone.first?["id"] as? String), title: "Call Tom"))
        XCTAssertEqual(server.addedByPhone.count, 1)
    }

    func testAnItemTheMacRefusesStopsWaitingWithItsReason() async throws {
        server.addRefusal = (400, "title is too long")
        let outcome = await inbox().add(title: "x")
        guard case .rejected(_, let reason) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(reason, "title is too long")
    }

    func testAMacThatHasNoRouteKeepsTheItemWaiting() async throws {
        server.addRefusal = (404, "not found")
        let model = inbox()
        let outcome = await model.add(title: "Call Tom")
        guard case .queued = outcome else { return XCTFail("\(outcome)") }
        let waiting = await model.pending
        XCTAssertEqual(waiting.map(\.title), ["Call Tom"])
    }

    func testTheSettingsDefaultToAnthropicWithTheCurrentSonnet() {
        let settings = PhoneAgentSettings(defaults: defaults)
        XCTAssertEqual(settings.config.provider, .anthropic)
        XCTAssertEqual(settings.config.model, "claude-sonnet-5-5")
        settings.config = AgentConfig(provider: .openai, model: "gpt-x")
        XCTAssertEqual(PhoneAgentSettings(defaults: defaults).config, AgentConfig(provider: .openai, model: "gpt-x"))
    }

    func testWebPagesAreReducedToText() {
        XCTAssertEqual(URLSessionWebFetcher.plainText("<html><style>a{}</style><script>x()</script><body><h1>Hi</h1>\n<p>there</p></body></html>"), "Hi there")
    }
}
