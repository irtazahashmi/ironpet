import XCTest
@testable import IronPetKit
@testable import IronPet
@testable import IronPetCore

/// Mac to Mac pairing over the real routes (#665): Mac A serves its remote API, Mac B pastes A's pairing link, A shows the Allow bubble,
/// and on Allow B keeps A as an outbound peer and its loop syncs both ways through `/v1/sync/*`. Two databases in one process.
@MainActor
final class MacToMacPairingTests: XCTestCase {
    private var macA: RemoteServerHarness!
    private var macB: RemoteServerHarness!
    private var secretsB: InMemorySecretStore!

    override func setUp() async throws {
        macA = RemoteServerHarness()
        try await macA.start()
        macB = RemoteServerHarness()
        secretsB = InMemorySecretStore()
        macB.api.attach(syncClients: secretsB, database: macB.database)
    }

    override func tearDown() async throws {
        ChatDevices.shared = nil
        macB.api.syncClients?.stop()
        await macA.stop()
    }

    private func node(_ database: Database) throws -> String { try XCTUnwrap(NodeIdentity.nodeID(in: database)) }
    private func vector(_ database: Database) throws -> SyncVector { try database.read { try SyncExchange.vector($0) } }

    private func poll(_ timeout: TimeInterval = 10, _ condition: @MainActor () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while try !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    }

    /// A's pairing link, as Copy pairing link puts it on the clipboard, over loopback.
    private func linkA() throws -> String {
        try XCTUnwrap(RemoteController.pairingLink(baseURL: "http://127.0.0.1:\(macA.port)", code: macA.service.newPairingCode(), pin: false))
    }

    private func pairingBubble(on mac: RemoteServerHarness) -> BubbleInfo? {
        mac.api.bubbles.list().first { $0.id.hasPrefix(Announcer.remotePairingID("")) }
    }

    /// Scenario 1 and 6 over the wire: B pastes A's link, A shows the Allow bubble for a Mac, and after Allow each Mac has the other's
    /// inbox, with the vectors equal. A lists B as an inbound Mac and B lists A as an outbound one. A phone paired to A before keeps
    /// syncing.
    func testPastingALinkAndAllowingItOnTheOtherMacSyncsBothWays() async throws {
        let phone = try await macA.pairDevice(name: "Ana's phone")
        _ = macA.api.tasks.suggest(SuggestTaskRequest(draft: .init(key: "a", title: "Reply to Maya", due: nil), kind: .pr, sourceRef: "pr:1"))
        _ = macB.api.tasks.suggest(SuggestTaskRequest(draft: .init(key: "b", title: "Book the venue", due: nil), kind: .pr, sourceRef: "pr:2"))

        let link = try linkA()
        let pairing = Task { try await self.macB.controller.pairWithMac(link: link) }
        try await poll { self.pairingBubble(on: self.macA) != nil }
        let bubble = try XCTUnwrap(pairingBubble(on: macA))
        XCTAssertEqual(bubble.symbol, "laptopcomputer")
        // The bubble shows the name as pairing cleans it: at most 60 characters, which a CI runner's host name can exceed.
        XCTAssertTrue(bubble.title.hasPrefix("Allow \(RemoteService.cleanName(macB.controller.machineName)) to connect"), bubble.title)
        try macA.pressBubble(String(bubble.id.dropFirst(Announcer.remotePairingID("").count)), "Allow")
        let name = try await pairing.value
        XCTAssertFalse(name.isEmpty)

        let clients = try XCTUnwrap(macB.api.syncClients)
        let loop = try XCTUnwrap(clients.loop(for: try node(macA.database)))
        try await poll { loop.lastSynced != nil }
        XCTAssertNil(loop.lastError)
        try await poll { self.macA.api.tasks.suggestions.contains { $0.title == "Book the venue" } }

        XCTAssertTrue(macB.api.tasks.suggestions.contains { $0.title == "Reply to Maya" })
        XCTAssertTrue(macA.api.tasks.suggestions.contains { $0.title == "Book the venue" })
        XCTAssertEqual(try vector(macA.database), try vector(macB.database))

        let outbound = try XCTUnwrap(clients.peers.peer(nodeID: try node(macA.database)))
        XCTAssertEqual(outbound.direction, .outbound)
        XCTAssertEqual(outbound.endpoint?.absoluteString, "http://127.0.0.1:\(macA.port)")
        XCTAssertNotNil(outbound.lastSuccess)
        let inbound = try XCTUnwrap(macA.service.store.peers.peer(nodeID: try node(macB.database)))
        XCTAssertEqual(inbound.direction, .inbound)
        XCTAssertEqual(inbound.kind, .mac)
        XCTAssertNotNil(inbound.lastSuccess, "A records B's syncs too")
        XCTAssertEqual(macA.service.devices.first { $0.nodeID == (try? self.node(self.macB.database)) }?.kind, .mac)

        // The phone paired to A before goes on as it did.
        let phoneClient = IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:\(macA.port)")!), token: phone.token)
        let page = try await phoneClient.syncChanges(since: [:])
        XCTAssertTrue(page.changes.contains { $0.recordType == SyncLog.inboxItem && $0.value.contains("Book the venue") },
                      "a phone of A gets what came from B through A")
    }

    /// A Mac that B already connects to cannot also pair to B: one connection per pair, refused on the serving side before Allow.
    func testTheMacThatServesDoesNotPairBack() async throws {
        let pairing = Task { try await self.macB.controller.pairWithMac(link: try self.linkA()) }
        try await poll { self.pairingBubble(on: self.macA) != nil }
        let bubble = try XCTUnwrap(pairingBubble(on: macA))
        try macA.pressBubble(String(bubble.id.dropFirst(Announcer.remotePairingID("").count)), "Allow")
        _ = try await pairing.value

        // Now A tries to pair to B with B's link: B refuses, as A already serves B.
        try await macB.start()
        defer { Task { await self.macB.stop() } }
        macA.api.attach(syncClients: InMemorySecretStore(), database: macA.database)
        let linkB = try XCTUnwrap(RemoteController.pairingLink(baseURL: "http://127.0.0.1:\(macB.port)", code: macB.service.newPairingCode(), pin: false))
        do {
            _ = try await macA.controller.pairWithMac(link: linkB)
            XCTFail("A paired back to B")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("already syncs"), error.localizedDescription)
        }
        XCTAssertNil(pairingBubble(on: macB), "B never asked the user")
        XCTAssertEqual(macA.api.syncClients?.running, [])
        macA.api.syncClients?.stop()
    }

    /// Pairs B to A over the real routes and waits for the first sync. Returns A's node id.
    @discardableResult
    private func pairBToA() async throws -> String {
        let link = try linkA()
        let pairing = Task { try await self.macB.controller.pairWithMac(link: link) }
        try await poll { self.pairingBubble(on: self.macA) != nil }
        let bubble = try XCTUnwrap(pairingBubble(on: macA))
        try macA.pressBubble(String(bubble.id.dropFirst(Announcer.remotePairingID("").count)), "Allow")
        _ = try await pairing.value
        let nodeA = try node(macA.database)
        let loop = try XCTUnwrap(macB.api.syncClients?.loop(for: nodeA))
        try await poll { loop.lastSynced != nil }
        return nodeA
    }

    /// Sync step 3d: each Devices page lists a phone and a Mac that paired to this Mac and a Mac this Mac paired to, each with its
    /// status. B lists A as a Mac it paired to; A lists the phone and B as devices that paired to it.
    func testTheDevicesPagesListEveryPairWithItsStatus() async throws {
        let phone = try await macA.pairDevice(name: "Ana's phone")
        let phoneClient = IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:\(macA.port)")!), token: phone.token,
                                        node: "node_anaphone")
        _ = try await phoneClient.syncChanges(since: [:])
        let nodeA = try await pairBToA()
        try await poll { self.macA.service.store.peers.all().count == 2 }

        macA.controller.refreshDevices()
        macB.controller.refreshDevices()
        let rowsA = macA.controller.rows
        XCTAssertEqual(rowsA.count, 2)
        let kinds = rowsA.compactMap { row -> SyncPeerKind? in if case .inbound(let device) = row.link { return device.kind } else { return nil } }
        XCTAssertEqual(Set(kinds), [.phone, .mac], "A lists the phone and B as devices that paired to it")
        XCTAssertEqual(rowsA.map(\.state), [.reachable, .reachable])
        let rowB = try XCTUnwrap(macB.controller.rows.first)
        XCTAssertEqual(macB.controller.rows.count, 1)
        let peerA = try XCTUnwrap(macB.api.syncClients?.peers.peer(nodeID: nodeA))
        XCTAssertEqual(rowB.link, .outbound(peerA))
        // B's loop stamps the wall clock, while the harness runs the service on a test clock, so the state is read at the real time.
        XCTAssertEqual(PairedDevices.rows(devices: [], peers: [peerA], now: Date()).first?.state, .reachable)
    }

    /// Sync step 3d, scenario 3: B removes A. The loop stops, the token and the row are gone on B, A revokes B's token (it forgets B),
    /// and what the two synced stays on both.
    func testRemovingAMacThisMacPairedToStopsTheSyncAndTheOtherMacForgetsIt() async throws {
        _ = macA.api.tasks.suggest(SuggestTaskRequest(draft: .init(key: "a", title: "Reply to Maya", due: nil), kind: .pr, sourceRef: "pr:1"))
        let nodeA = try await pairBToA()
        let clients = try XCTUnwrap(macB.api.syncClients)
        let deviceID = try XCTUnwrap(clients.peers.peer(nodeID: nodeA)?.deviceID)
        XCTAssertEqual(macA.service.devices.count, 1)

        macB.controller.remove(peer: nodeA)
        await clients.forgetsSettled()

        XCTAssertEqual(clients.running, [])
        XCTAssertNil(clients.peers.peer(nodeID: nodeA))
        XCTAssertTrue(macB.controller.rows.isEmpty)
        XCTAssertEqual(macA.service.devices, [], "A revoked the token it gave B")
        XCTAssertTrue(macA.service.store.peers.all().isEmpty, "A forgot B")
        XCTAssertTrue(clients.pendingForgets().isEmpty, "nothing waits for A")
        XCTAssertNil(try secretsB.get(service: SyncClients.tokenService, account: deviceID), "the token is gone from B's Keychain")
        XCTAssertTrue(macB.api.tasks.suggestions.contains { $0.title == "Reply to Maya" }, "data already synced stays")
    }

    func testTextThatIsNotAPairingLinkIsRefusedWithAHint() async throws {
        do {
            _ = try await macB.controller.pairWithMac(link: "https://example.com")
            XCTFail("a web address was taken for a link")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Copy pairing link"))
        }
    }
}
