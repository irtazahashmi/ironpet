import IronPetKit
import XCTest
@testable import IronPetRemote

/// The mock Mac serves the sync routes (#927, part 1a), so a phone paired with it syncs and lists the Mac's session, and what the phone
/// edits it queues reach the mock as API calls. The chat and tab tests that move onto the standalone path rely on this.
final class MockMacSyncTests: XCTestCase {
    private var server: MockIronPetServer!
    private var directory: URL!

    override func setUpWithError() throws {
        server = MockIronPetServer()
        try server.start()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("mock-sync-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        server.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    private var queue: PhoneEditQueue!
    private var edits: PhoneEdits!

    /// The phone's cache and client for the mock. The client sends no node id, and the phone pushes nothing.
    private func phone() -> (StandaloneDatabase, IronPetClient) {
        let database = StandaloneDatabase(directory: directory)
        queue = PhoneEditQueue(url: PhoneEditQueue.fileURL(in: directory), pairing: "mock")
        edits = PhoneEdits(database: database, queue: queue)
        return (database, IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token))
    }

    /// One run of the phone: queued edits first, then the pull.
    @discardableResult
    private func run(_ database: StandaloneDatabase, _ client: IronPetClient) async throws -> PhoneSync.Report {
        try await PhoneSync.run(database: database, client: client, queue: queue, edits: edits)
    }

    func testAPhoneSyncsTheMacsSessionAndItsName() async throws {
        server.syncLog.logDevice(name: server.macName)
        server.syncLog.addSession(id: "mac-thread-1", title: "Plan the week", lines: [
            .init(role: .user, text: "What is on today?"), .init(role: .assistant, text: "Two meetings and a review."),
        ])
        let (database, client) = phone()

        let report = try await run(database, client)
        XCTAssertGreaterThan(report.pulled, 0)

        let chats = LocalChatStore(database: database)
        let session = try XCTUnwrap(chats.sessions().first { $0.id == "mac-thread-1" })
        XCTAssertEqual(session.title, "Plan the week")
        XCTAssertEqual(session.owner, server.macNodeID)
        XCTAssertFalse(session.isLocal, "it is the Mac's session")
        XCTAssertEqual(chats.conversation(id: "mac-thread-1")?.messages.map(\.text), ["What is on today?", "Two meetings and a review."])
        XCTAssertEqual(chats.devices().first { $0.node == server.macNodeID }?.name, server.macName)
        XCTAssertEqual(chats.currentSessions().first { $0.node == server.macNodeID }?.session, "mac-thread-1")
    }

    func testAnInboxItemTheMacHasReachesThePhonesInbox() async throws {
        server.syncLog.addInboxItem(id: "s-1", title: "Send the notes to Bo")
        let (database, client) = phone()
        try await run(database, client)
        let items = try await LocalInboxRemote(database: database).items()
        XCTAssertTrue(items.map(\.title).contains("Send the notes to Bo"))
    }

    func testALineTheMacAddsLaterComesWithTheNextRun() async throws {
        server.syncLog.addSession(id: "mac-thread-1", title: "Plan the week", lines: [.init(role: .user, text: "Hello")])
        let (database, client) = phone()
        try await run(database, client)
        server.syncLog.addLine(.init(role: .assistant, text: "Hi there"), to: "mac-thread-1")
        try await run(database, client)
        XCTAssertEqual(LocalChatStore(database: database).conversation(id: "mac-thread-1")?.messages.map(\.text), ["Hello", "Hi there"])
    }

    /// What the phone adds while the Mac is away waits in the queue and reaches the mock as an API call, once, with no push.
    func testWhatThePhoneAddsReachesTheMockAsAnApiCall() async throws {
        let (database, client) = phone()
        let added = try edits.addTask(InboxForm(title: "Call Anna"))
        XCTAssertEqual(queue.count, 1)
        let report = try await run(database, client)
        XCTAssertEqual(report.sent, 1)
        XCTAssertEqual(queue.count, 0)
        XCTAssertEqual(server.suggestions.filter { $0.title == "Call Anna" }.count, 1)
        XCTAssertEqual(server.count("POST /v1/suggestions/manual"), 1, "one manual add")
        XCTAssertEqual(server.requests.last { $0.line == "POST /v1/suggestions/manual" }?.json["id"] as? String, added.id,
                       "the add carries the id the phone chose")
        XCTAssertEqual(server.count("POST /v1/sync/push"), 0, "the phone pushes nothing")
        let again = try await run(database, client)
        XCTAssertEqual(again.sent, 0, "a second run finds nothing to send")
    }

    /// #1315 S6: a fact the Mac has is on the phone after a sync, and a search for a word of it lists the page from the phone's copy, with
    /// the server gone.
    @MainActor
    func testAFactTheMacHasIsFoundBySearchOnThePhonesCopy() async throws {
        server.syncLog.addMemoryPage(id: "e-oslo", type: "project", name: "Oslo trip", ref: "page_0510a0")
        server.syncLog.addMemoryFact(page: "e-oslo", ref: "claim-1", text: "Book the ferry on Friday")
        let (database, client) = phone()
        try await run(database, client)
        server.stop()

        let source = LocalMemorySource(memory: LocalMemory(database: database), edits: .test(database, in: FileManager.default.temporaryDirectory))
        let hit = source.list(filter: .all, query: "ferry")
        XCTAssertEqual(hit.pages.map(\.name), ["Oslo trip"])
        XCTAssertEqual(hit.pages.first?.matchedInFact, true)
        XCTAssertEqual(source.list(filter: .all, query: "submarine").pages.count, 0)
        XCTAssertEqual(source.page(try XCTUnwrap(hit.pages.first?.id))?.facts.map(\.text), ["Book the ferry on Friday"])

        let model = MemoryModel(client: IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:9")!), token: "ipt_x"), events: NoEvents(), onUnauthorized: {})
        model.local = source
        model.localOnly = true
        model.query = "ferry"
        await model.reload()
        XCTAssertEqual(model.list?.pages.map(\.name), ["Oslo trip"], "the Memory screen searches the phone's copy")
    }

    /// #1315 S1: a meeting the Mac processed lists on the phone with its title after the server is gone.
    func testAMeetingTheMacHasListsOnThePhoneWithTheServerGone() async throws {
        server.syncLog.addMeeting(ref: "meeting_aa11bb22cc33", title: "Planning sync", transcript: "We agreed to ship on Friday.", summary: "Ship on Friday.")
        let (database, client) = phone()
        try await run(database, client)
        server.stop()
        let meetings = LocalMeetingStore(database: database).meetings()
        XCTAssertEqual(meetings.map(\.title), ["Planning sync"])
        XCTAssertEqual(meetings.first?.summary, "Ship on Friday.")
    }

    /// #1356 S3: a task added from the Inbox form, with a due date and a label, reaches the Mac as one add with the client id.
    func testATaskAddedFromTheInboxFormReachesTheMock() async throws {
        let (database, client) = phone()
        let added = try edits.addTask(InboxForm(title: "Book a room", notes: "for the team day", due: "2026-12-30", labels: ["work"]))
        try await run(database, client)
        let item = try XCTUnwrap(server.suggestions.first { $0.title == "Book a room" })
        XCTAssertEqual([item.title, item.notes, item.due ?? ""], ["Book a room", "for the team day", "2026-12-30"])
        XCTAssertEqual(item.labels, ["work"])
    }
}
