import XCTest
@testable import IronPetKit

/// The phone's side of chat sync (#670): the owner of each conversation, the current session it logs, and what it keeps of other
/// devices' sessions. The exchange itself is covered end to end in `SyncChatsTests`.
final class StandaloneChatSyncTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("standalone-chat-sync-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testAnImageReferenceKeepsItsPartsWhole() {
        let image = SyncedImage(node: "node_ab12", session: "ses/sion 1", item: "6F1C")
        XCTAssertEqual(SyncedImage(reference: image.reference), image)
        XCTAssertTrue(image.reference.hasPrefix("ironpet-image://node_ab12/"))
        XCTAssertNil(SyncedImage(reference: "/Users/ana/shot.png"))
        XCTAssertNil(SyncedImage(reference: "ironpet-image://node_ab12/only-two"))
    }

    /// Migration 633 gives the chats the phone had before it this phone's node, and logs which one is open.
    func testConversationsFromBeforeTheUpdateAreThePhones() throws {
        let path = dir.appendingPathComponent(StandaloneDatabase.fileName)
        let old = try Database(path: path, migrations: StandaloneDatabase.migrations.filter { $0.version < 633 })
        try old.write { db in
            try db.execute("INSERT INTO standalone_conversations(id, updated, saved) VALUES('first', 1, 1), ('second', 2, 2)")
            try db.execute("INSERT INTO standalone_messages(conversation, position, id, role, text) VALUES('second', 0, 'm1', 'user', 'Hi')")
        }
        let node = try XCTUnwrap(NodeIdentity.nodeID(in: old))

        let database = StandaloneDatabase(directory: dir)
        let chats = LocalChatStore(database: database)
        XCTAssertEqual(chats.conversations().map(\.id), ["first", "second"])
        XCTAssertEqual(chats.conversations().map(\.owner), [node, node])
        XCTAssertEqual(chats.sessions().map(\.isLocal), [true, true])
        XCTAssertEqual(chats.currentSessions(), [CurrentChatSession(node: node, agent: "agent_default", session: "second")])
    }

    /// Saving logs the conversation with its owner and makes it the current session. A session of another device is never changed or
    /// logged by the phone, and does not count against the cap.
    func testThePhoneLogsItsOwnSessionsAndLeavesSyncedOnesAlone() throws {
        let database = StandaloneDatabase(directory: dir)
        let node = try XCTUnwrap(database.nodeID)
        let chats = LocalChatStore(database: database)
        chats.save(StoredConversation(id: "mine", messages: [.init(role: .user, text: "Hi")]))
        let owner = try database.changes().first { $0.recordID == "mine" && $0.field == "owner" }
        XCTAssertEqual(owner?.value, "\"\(node)\"")
        XCTAssertEqual(chats.currentSessions().map(\.session), ["mine"])

        try database.database.write { db in
            try db.execute("INSERT INTO standalone_conversations(id, updated, saved, owner, title) VALUES('theirs', 1, 99, 'node_mac', 'From the Mac')")
        }
        let logged = try database.changes().count
        chats.save(StoredConversation(id: "theirs", messages: [.init(role: .user, text: "Typed on the phone")]))
        XCTAssertEqual(try database.changes().count, logged, "nothing of another device's session is logged here")
        XCTAssertEqual(chats.conversation(id: "theirs")?.messages, [])
        XCTAssertEqual(chats.conversation(id: "theirs")?.title, "From the Mac")
        XCTAssertEqual(chats.current()?.id, "mine", "a synced session is never the phone's open one")

        for index in 0..<(LocalChatStore.limit + 2) {
            chats.save(StoredConversation(id: "own-\(index)", messages: [.init(role: .user, text: "\(index)")]))
        }
        XCTAssertEqual(chats.conversations().count, LocalChatStore.limit)
        XCTAssertNotNil(chats.conversation(id: "theirs"), "the cap counts only the phone's own")
    }
}
