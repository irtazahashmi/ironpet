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
}
