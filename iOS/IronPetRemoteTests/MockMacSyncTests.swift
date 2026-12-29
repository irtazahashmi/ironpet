import IronPetKit
import XCTest
@testable import IronPetRemote

/// The mock Mac serves the sync routes (#927, part 1a), so a phone paired with it syncs and lists the Mac's session, and what the phone
/// pushes reaches the mock. The chat and tab tests that move onto the standalone path rely on this.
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

    private func phone() -> (StandaloneDatabase, IronPetClient) {
        let database = StandaloneDatabase(directory: directory)
        return (database, IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token, node: database.nodeID))
    }

    func testAPhoneSyncsTheMacsSessionAndItsName() async throws {
        server.syncLog.logDevice(name: server.macName)
        server.syncLog.addSession(id: "mac-thread-1", title: "Plan the week", lines: [
            .init(role: .user, text: "What is on today?"), .init(role: .assistant, text: "Two meetings and a review."),
        ])
        let (database, client) = phone()

        let report = try await PeerSync.run(local: database, peer: client)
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
        _ = try await PeerSync.run(local: database, peer: client)
        let items = try await LocalInboxRemote(database: database).items()
        XCTAssertEqual(items.map(\.title), ["Send the notes to Bo"])
    }

    func testALineTheMacAddsLaterComesWithTheNextRun() async throws {
        server.syncLog.addSession(id: "mac-thread-1", title: "Plan the week", lines: [.init(role: .user, text: "Hello")])
        let (database, client) = phone()
        _ = try await PeerSync.run(local: database, peer: client)
        server.syncLog.addLine(.init(role: .assistant, text: "Hi there"), to: "mac-thread-1")
        _ = try await PeerSync.run(local: database, peer: client)
        XCTAssertEqual(LocalChatStore(database: database).conversation(id: "mac-thread-1")?.messages.map(\.text), ["Hello", "Hi there"])
    }

    func testWhatThePhoneWritesReachesTheMock() async throws {
        let (database, client) = phone()
        let inbox = LocalInboxRemote(database: database)
        try await inbox.deliver(QueuedInboxItem(id: "phone-1", title: "Call Anna"))
        let report = try await PeerSync.run(local: database, peer: client)
        XCTAssertGreaterThan(report.pushed, 0)
        XCTAssertTrue(server.syncLog.all.contains { $0.recordType == "inbox_item" && $0.recordID == "phone-1" && $0.nodeID == database.nodeID })

        let again = try await PeerSync.run(local: database, peer: client)
        XCTAssertEqual([again.pulled, again.pushed], [0, 0], "a second run finds nothing to send")
    }

    /// #1315 S3: the same batch pushed twice, as when the first answer was lost with the server going away, changes nothing the second time.
    func testPushingTheSameBatchTwiceChangesNothing() async throws {
        let (database, _) = phone()
        let inbox = LocalInboxRemote(database: database)
        try await inbox.deliver(QueuedInboxItem(id: "phone-1", title: "Call Anna"))
        let batch = SyncPush(since: [:], changes: try database.changes().filter { !["chat_thread", "chat_current", "device"].contains($0.recordType) }, stream: .records)
        let first = try XCTUnwrap(server.syncLog.push(batch))
        XCTAssertGreaterThan(first.accepted, 0)
        let held = server.syncLog.all.count
        let second = try XCTUnwrap(server.syncLog.push(batch))
        XCTAssertEqual(second.accepted, 0, "the server already has every change of the batch")
        XCTAssertEqual(server.syncLog.all.count, held)
        XCTAssertEqual(server.syncLog.all.filter { $0.recordType == "inbox_item" && $0.recordID == "phone-1" && $0.field == "title" }.count, 1)
    }

    /// #1315 S6: a fact the Mac has is on the phone after a sync, and a search for a word of it lists the page from the phone's copy, with
    /// the server gone.
    @MainActor
    func testAFactTheMacHasIsFoundBySearchOnThePhonesCopy() async throws {
        server.syncLog.addMemoryPage(id: "e-oslo", type: "project", name: "Oslo trip", ref: "page_0510a0")
        server.syncLog.addMemoryFact(page: "e-oslo", ref: "claim-1", text: "Book the ferry on Friday")
        let (database, client) = phone()
        _ = try await PeerSync.run(local: database, peer: client)
        server.stop()

        let source = LocalMemorySource(memory: LocalMemory(database: database))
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
        _ = try await PeerSync.run(local: database, peer: client)
        server.stop()
        let meetings = LocalMeetingStore(database: database).meetings()
        XCTAssertEqual(meetings.map(\.title), ["Planning sync"])
        XCTAssertEqual(meetings.first?.summary, "Ship on Friday.")
    }

    /// #1356 S3: a task added from the Inbox form, with a due date and a label, reaches the Mac at the next sync.
    func testATaskAddedFromTheInboxFormReachesTheMock() async throws {
        let (database, client) = phone()
        let inbox = LocalInboxRemote(database: database)
        let added = try await inbox.addItem(InboxForm(title: "Book a room", notes: "for the team day", due: "2026-12-30", labels: ["work"]))
        _ = try await PeerSync.run(local: database, peer: client)
        let changes = server.syncLog.all.filter { $0.recordType == "inbox_item" && $0.recordID == added.id }
        XCTAssertFalse(changes.isEmpty, "the added item is on the server")
        let text = changes.map { String(describing: $0) }.joined()
        for expected in ["Book a room", "2026-12-30", "work"] { XCTAssertTrue(text.contains(expected), "the server has \(expected)") }
    }
}
