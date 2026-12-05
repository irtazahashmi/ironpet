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

    override func setUp() async throws {
        macA = RemoteServerHarness()
        try await macA.start()
        macB = RemoteServerHarness()
        macB.api.attach(syncClients: InMemorySecretStore(), database: macB.database)
    }

    override func tearDown() async throws {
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
        XCTAssertTrue(bubble.title.hasPrefix("Allow \(macB.controller.machineName) to connect"))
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

    func testTextThatIsNotAPairingLinkIsRefusedWithAHint() async throws {
        do {
            _ = try await macB.controller.pairWithMac(link: "https://example.com")
            XCTFail("a web address was taken for a link")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Copy pairing link"))
        }
    }
}
