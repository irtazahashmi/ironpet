import XCTest
@testable import IronPetKit
@testable import IronPet
@testable import IronPetCore

/// The change log exchange over the remote API (#660): the phone's `IronPetClient` against a running server, with the phone's log in a
/// second database.
@MainActor
final class RemoteSyncTests: XCTestCase {
    private var h: RemoteServerHarness!
    private var token = ""
    private var client: IronPetClient!
    private var phone: Database!

    override func setUp() async throws {
        h = RemoteServerHarness()
        try await h.start()
        token = try await h.pairDevice().token
        client = IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:\(h.port)")!), token: token)
        phone = try Database(path: nil, migrations: NodeIdentity.migrations + [.init(561, "sync", sql: SyncLog.schema)])
    }

    override func tearDown() async throws { await h.stop() }

    private func log(_ database: Database, _ count: Int, type: String) throws {
        try database.write { db in
            for index in 0..<count {
                try SyncLog.log(db, SyncLog.Snapshot(type: type, id: "\(type)-\(index)", fields: [("title", "Item \(index)")]), agent: nil)
            }
        }
    }

    private func vector(_ database: Database, _ stream: SyncStream = .records) throws -> SyncVector {
        try database.read { try SyncExchange.vector($0, stream: stream) }
    }

    private func macChanges(_ stream: SyncStream = .records) throws -> [Change] {
        try h.database.read { try SyncLog.changes($0) }.filter { SyncExchange.stream(of: $0.recordType) == stream }
    }

    func testThePhonePullsFiveHundredChangesInPagesAndMatchesTheMac() async throws {
        try log(h.database, 500, type: SyncLog.dashboard)
        try log(h.database, 3, type: SyncLog.chatThread)
        var pages: [SyncPage] = []
        repeat {
            let page = try await client.syncChanges(since: try vector(phone), limit: 128)
            try phone.write { _ = try SyncLog.merge($0, page.changes) }
            pages.append(page)
        } while pages.last?.more == true && pages.count < 50

        XCTAssertGreaterThanOrEqual(pages.count, 4)
        let received = pages.flatMap(\.changes)
        XCTAssertEqual(received, try macChanges(), "every change once, in order, field for field")
        XCTAssertFalse(received.contains { $0.recordType == SyncLog.chatThread })
        XCTAssertEqual(try vector(phone), try vector(h.database))
        XCTAssertEqual(pages.last?.have, try vector(h.database))
        XCTAssertEqual(pages.last?.stream, .records)
    }

    /// Sync step 4: chats have their own stream, with a vector of its own, so the chat history logged before the step goes out even
    /// to a phone whose `records` vector is past it. A push names its stream, and a change of the other stream is refused.
    func testChatsGoInTheirOwnStream() async throws {
        try log(h.database, 3, type: SyncLog.chatThread)
        try log(h.database, 2, type: SyncLog.dashboard)
        try log(h.database, 1, type: SyncLog.meeting)
        let records = try await client.syncChanges(since: [:], limit: 1000)
        try phone.write { _ = try SyncLog.merge($0, records.changes) }
        XCTAssertEqual(records.changes, try macChanges(.records))

        let chats = try await client.syncChanges(since: [:], limit: 1000, stream: .chats)
        XCTAssertEqual(chats.stream, .chats)
        XCTAssertEqual(chats.changes, try macChanges(.chats))
        XCTAssertEqual(chats.changes.map(\.recordType), Array(repeating: SyncLog.chatThread, count: 3))
        try phone.write { _ = try SyncLog.merge($0, chats.changes) }
        XCTAssertEqual(try vector(phone, .chats), try vector(h.database, .chats))
        XCTAssertEqual(chats.have, try vector(h.database, .chats))
        XCTAssertNotEqual(chats.have, records.have, "each stream counts only its own rows")

        try phone.write { db in
            try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.chatThread, id: "phone-chat", fields: [("title", "On the phone")]), agent: nil)
        }
        let phoneNode = try XCTUnwrap(NodeIdentity.nodeID(in: phone))
        let mine = try phone.read { try SyncExchange.page($0, since: chats.have, stream: .chats, limit: 1000) }.changes
        XCTAssertEqual(mine.map(\.nodeID), [phoneNode])
        do {
            _ = try await client.pushChanges(SyncPush(since: chats.have, changes: mine))
            XCTFail("a chat change was taken in the records stream")
        } catch ClientError.api(let status, _, _) {
            XCTAssertEqual(status, 400)
        }
        let result = try await client.pushChanges(SyncPush(since: chats.have, changes: mine, stream: .chats))
        XCTAssertEqual(result.accepted, 1)
        XCTAssertEqual(result.have, try vector(h.database, .chats))

        let bad = try await h.request("POST", "/v1/sync/changes", token: token, body: ["stream": "meetings"])
        XCTAssertEqual(bad.status, 400)
    }

    func testThePhonePushesWhatTheMacLacks() async throws {
        try log(phone, 4, type: SyncLog.inboxItem)
        let have = try await client.syncChanges(since: try vector(phone), limit: 1).have
        let batch = try phone.read { try SyncExchange.page($0, since: have, limit: 1000) }
        let result = try await client.pushChanges(SyncPush(since: have, changes: batch.changes))
        XCTAssertEqual(result.accepted, 4)
        XCTAssertEqual(result.have, try vector(h.database))
        let phoneNode = try XCTUnwrap(NodeIdentity.nodeID(in: phone))
        XCTAssertEqual(try macChanges().filter { $0.nodeID == phoneNode }, batch.changes)

        // A batch that starts past what the Mac has is a conflict, and the phone asks again.
        try log(phone, 2, type: SyncLog.notification)
        let tail = try phone.read { try SyncExchange.page($0, since: [phoneNode: 5], limit: 1000) }.changes
        do {
            _ = try await client.pushChanges(SyncPush(since: [phoneNode: 5], changes: tail))
            XCTFail("a gap was accepted")
        } catch ClientError.api(let status, let code, _) {
            XCTAssertEqual(status, 409)
            XCTAssertEqual(code, "conflict")
        }
    }

    func testBadBodiesAndMissingTokensAreRefused() async throws {
        let open = try await h.request("POST", "/v1/sync/changes", body: [:])
        XCTAssertEqual(open.status, 401)
        for body: [String: Any] in [["vector": ["node_ab": "3"]], ["vector": "all"], ["limit": 0], ["limit": true], ["vector": ["phone": 1]]] {
            let reply = try await h.request("POST", "/v1/sync/changes", token: token, body: body)
            XCTAssertEqual(reply.status, 400, "\(body)")
        }
        for body: [String: Any] in [[:], ["changes": [["id": "x"]]], ["changes": [], "since": [1]], ["changes": []]] {
            let reply = try await h.request("POST", "/v1/sync/push", token: token, body: body)
            XCTAssertEqual(reply.status, 400, "\(body)")
        }
        let empty = try await h.request("POST", "/v1/sync/push", token: token, body: ["changes": [], "since": [String: Any]()])
        XCTAssertEqual(empty.status, 200)
        XCTAssertEqual(empty.json["accepted"] as? Int, 0)
    }

    /// The standalone phone's sync (#661) over the real routes: a change just under the size limit goes, one over it stays on the phone
    /// with the rest still sent, and the next run finds nothing to send.
    func testThePhonesSyncRunPushesUnderTheBodyLimitAndSkipsALargerChange() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("remote-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let standalone = PhoneCacheDatabase(directory: directory)
        try log(h.database, 3, type: SyncLog.dashboard)
        let inbox = CachedInboxRemote(database: standalone)
        // The notes change's JSON is the notes plus its id, names and version, so these notes put it just under the limit.
        try await inbox.deliver(QueuedInboxItem(id: "near", title: "Near", notes: String(repeating: "n", count: PeerSync.maxChangeBytes - 400)))
        try await inbox.deliver(QueuedInboxItem(id: "over", title: "Over", notes: String(repeating: "o", count: PeerSync.maxBodyBytes)))
        try await inbox.deliver(QueuedInboxItem(id: "after", title: "After"))

        let report = try await PeerSync.run(local: standalone, peer: client)
        let over = try XCTUnwrap(standalone.changes().first { $0.recordID == "over" && $0.field == "notes" })
        XCTAssertEqual(report.skipped, [over.id])
        let mac = try h.database.read { try $0.rows("SELECT id, length(notes) FROM task_suggestions ORDER BY id") }
        XCTAssertEqual(mac.map { $0[0] as? String }, ["after", "near", "over"])
        XCTAssertEqual(mac[1][1] as? Int64, Int64(PeerSync.maxChangeBytes - 400))
        XCTAssertEqual(mac[2][1] as? Int64, 0, "the notes too large to push stay on the phone")
        XCTAssertGreaterThanOrEqual(report.pulled, 3)

        let again = try await PeerSync.run(local: standalone, peer: client)
        XCTAssertEqual([again.pulled, again.pushed], [0, 0])
    }

    // MARK: The peer registry (#664)

    /// A phone pairing with its node id: the Mac's device row and `sync_peers` carry the phone's node and kind, and the poll hands out the
    /// Mac's node id and name.
    func testPairingExchangesNodeIDs() async throws {
        let phoneNode = try XCTUnwrap(NodeIdentity.nodeID(in: phone))
        let paired = try await h.pairDevice(name: "Ana's phone", extra: ["node_id": phoneNode, "device_kind": "phone"])
        let device = try XCTUnwrap(h.service.devices.first { $0.id == paired.deviceID })
        XCTAssertEqual(device.nodeID, phoneNode)
        XCTAssertEqual(device.kind, .phone)
        let peer = try XCTUnwrap(h.service.store.peers.peer(nodeID: phoneNode))
        XCTAssertEqual(peer.direction, .inbound)
        XCTAssertEqual(peer.deviceID, paired.deviceID)
        XCTAssertEqual(peer.kind, .phone)
        XCTAssertEqual(paired.poll.json["node_id"] as? String, NodeIdentity.nodeID(in: h.database))
        XCTAssertFalse((paired.poll.json["name"] as? String ?? "").isEmpty)

        let refused = try await h.request("POST", "/v1/pair", body: ["code": h.service.newPairingCode().code, "device_name": "x", "node_id": 7])
        XCTAssertEqual(refused.status, 400, "a node id that is not a string is refused, not dropped")
    }

    /// A phone paired before node ids were exchanged (the `setUp` pairing sends none): its next sync names its node in a header, the
    /// Mac fills it in and records the success, and the page names the Mac's node so the phone learns it too.
    func testASyncFromAPhonePairedBeforeNodeIDsFillsInItsNode() async throws {
        let phoneNode = try XCTUnwrap(NodeIdentity.nodeID(in: phone))
        XCTAssertNil(h.service.devices.first?.nodeID)
        let page = try await client.syncChanges(since: [:])
        XCTAssertEqual(page.node, NodeIdentity.nodeID(in: h.database))
        XCTAssertTrue(h.service.store.peers.all().isEmpty, "an old build sends no header, so there is no node to record")

        let named = IronPetClient(endpoint: client.endpoint, token: token, node: phoneNode)
        _ = try await named.syncChanges(since: [:])
        XCTAssertEqual(h.service.devices.first?.nodeID, phoneNode)
        let peer = try XCTUnwrap(h.service.store.peers.peer(nodeID: phoneNode))
        XCTAssertEqual(peer.lastSuccess, h.clock.now)
        XCTAssertEqual(peer.state(now: h.clock.now), .reachable)

        h.clock.advance(60)
        _ = try await named.pushChanges(SyncPush(since: page.have, changes: []))
        XCTAssertEqual(h.service.store.peers.peer(nodeID: phoneNode)?.lastSuccess, h.clock.now, "a push records a success too")
        h.clock.advance(121)
        XCTAssertEqual(h.service.store.peers.peer(nodeID: phoneNode)?.state(now: h.clock.now), .unreachable(since: h.clock.now.addingTimeInterval(-121)))
    }

    func testABadNodeHeaderIsRefusedAndAFailedSyncRecordsNothing() async throws {
        let bad = try await h.request("POST", "/v1/sync/changes", token: token, body: [:], headers: [IronPetClient.nodeHeader: "phone 1"])
        XCTAssertEqual(bad.status, 400)
        let phoneNode = try XCTUnwrap(NodeIdentity.nodeID(in: phone))
        let refused = try await h.request("POST", "/v1/sync/push", token: token, body: [:], headers: [IronPetClient.nodeHeader: phoneNode])
        XCTAssertEqual(refused.status, 400)
        XCTAssertNil(h.service.devices.first?.nodeID, "a sync that failed teaches nothing")
        XCTAssertTrue(h.service.store.peers.all().isEmpty)
    }
}
