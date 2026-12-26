@testable import IronPetKit
import XCTest
@testable import IronPet
@testable import IronPetCore

/// Sync step 4b, decision 4: both Macs in a pair hold a token for each other, so each sends into the other's chat sessions. Mac A serves
/// the pairing link and Mac B pastes it, over the real routes, with a scripted agent on each Mac. Two databases in one process; the
/// thread files are one folder, so each Mac's sessions have their own ids.
@MainActor
final class MacToMacChatTests: XCTestCase {
    /// Where Mac B listens for A, as the Devices page would give it. Nil while B gives no token, as a Mac whose server is off.
    private final class Endpoint: @unchecked Sendable {
        var value: ServerEndpoint?
    }

    private var macA: RemoteServerHarness!
    private var macB: RemoteServerHarness!
    private var chatA: ChatSession!
    private var chatB: ChatSession!
    private var secretsA: InMemorySecretStore!
    private var secretsB: InMemorySecretStore!
    private var endpointB = Endpoint()
    private var turnsA: [ACPTurn] = []
    private var turnsB: [ACPTurn] = []
    private var previousThreads: URL!
    private var threads: URL!

    override func setUp() async throws {
        TestMemory.isolate()
        previousThreads = ThreadStore.directory
        threads = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-mac-chat-\(UUID().uuidString)")
        ThreadStore.directory = threads
        turnsA = []
        turnsB = []
        chatA = ChatSession(restore: false, speech: SpeechPlayer())
        chatA.workspace = FileManager.default.temporaryDirectory
        chatA.turnRunner = { [unowned self] turn, _ in turnsA.append(turn) }
        chatB = ChatSession(restore: false, speech: SpeechPlayer())
        chatB.workspace = FileManager.default.temporaryDirectory
        chatB.turnRunner = { [unowned self] turn, _ in turnsB.append(turn) }
        macA = RemoteServerHarness(chat: chatA)
        macB = RemoteServerHarness(chat: chatB)
        try await macA.start()
        try await macB.start()
        secretsA = InMemorySecretStore()
        secretsB = InMemorySecretStore()
        // As at launch, where `RemoteController` finds the sync clients: A keeps the tokens it gets, B gives one while it listens.
        macA.api.attach(syncClients: secretsA, database: macA.database)
        macA.service.peerTokens = PeerTokens(secrets: secretsA)
        macB.api.attach(syncClients: secretsB, database: macB.database)
        endpointB = Endpoint()
        endpointB.value = ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:\(macB.port)")!)
        let endpoint = endpointB
        macB.api.syncClients?.issuer = PeerTokenIssuer(service: macB.service) { endpoint.value }
    }

    override func tearDown() async throws {
        ChatDevices.shared = nil
        macA.api.syncClients?.stop()
        macB.api.syncClients?.stop()
        await macA.stop()
        await macB.stop()
        ThreadStore.directory = previousThreads
        try? FileManager.default.removeItem(at: threads)
    }

    private func node(_ database: Database) throws -> String { try XCTUnwrap(NodeIdentity.nodeID(in: database)) }

    /// Lets the loops and their token offers run for `seconds`, for a check that nothing more happens.
    private func wait(_ seconds: Double) async throws { try await Task.sleep(for: .seconds(seconds)) }

    private func poll(_ timeout: TimeInterval = 10, _ condition: @MainActor () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while try !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    }

    /// Pairs B to A over the real routes and waits for the first sync. With `settled`, it also waits until A confirmed B's token: B
    /// replaces the token from the pairing request after that sync, so a call made before then may race the swap. Returns the two
    /// node ids.
    private func pairBToA(settled: Bool = true) async throws -> (a: String, b: String) {
        let link = try XCTUnwrap(RemoteController.pairingLink(baseURL: "http://127.0.0.1:\(macA.port)", code: macA.service.newPairingCode(), pin: false))
        let pairing = Task { try await self.macB.controller.pairWithMac(link: link) }
        try await poll { self.macA.api.bubbles.list().contains { $0.id.hasPrefix(Announcer.remotePairingID("")) } }
        let bubble = try XCTUnwrap(macA.api.bubbles.list().first { $0.id.hasPrefix(Announcer.remotePairingID("")) })
        try macA.pressBubble(String(bubble.id.dropFirst(Announcer.remotePairingID("").count)), "Allow")
        _ = try await pairing.value
        let nodeA = try node(macA.database), nodeB = try node(macB.database)
        let loop = try XCTUnwrap(macB.api.syncClients?.loop(for: nodeA))
        try await poll { loop.lastSynced != nil }
        if settled, let issuer = macB.api.syncClients?.issuer {
            try await poll { issuer.isCurrent(for: nodeA) }
            XCTAssertTrue(issuer.isCurrent(for: nodeA), "A confirmed the token B gave it")
        }
        return (nodeA, nodeB)
    }

    private func save(_ id: String, owner: String? = nil, agent: String) {
        ThreadStore.save(ChatThread(id: id, title: id, workspace: "/tmp/web-app", updatedAt: Date(), items: [ChatItem(kind: .user("earlier"))],
                                    agent: agent, owner: owner))
    }

    private func lastUser(_ chat: ChatSession) -> ChatItem? { chat.items.last { if case .user = $0.kind { true } else { false } } }

    /// Scenario 3: after B pairs to A, A holds a token for B and B one for A. A sends into B's session and B's agent runs it, stamped
    /// with A. B sends into A's session and A's agent runs it, stamped with B.
    func testEachMacSendsIntoTheOtherMacsSessionStampedWithItself() async throws {
        let (nodeA, nodeB) = try await pairBToA()
        let given = try XCTUnwrap(PeerTokens(secrets: secretsA).token(nodeID: nodeB), "A keeps the token B gave it with the pairing request")
        XCTAssertEqual(given.endpoint.absoluteString, "http://127.0.0.1:\(macB.port)")
        XCTAssertTrue(try XCTUnwrap(macB.api.syncClients?.issuer).hasToken(for: nodeA))
        let reverse = try XCTUnwrap(macB.service.devices.first { $0.nodeID == nodeA })
        XCTAssertEqual(reverse.kind, .mac)
        macB.controller.refreshDevices()
        XCTAssertEqual(macB.controller.rows.count, 1, "the token B gave A is part of the pairing's row, not a row of its own")

        save("b-session", agent: chatB.agent.id)
        save("a-session", agent: chatA.agent.id)

        // A into B's session.
        let toB = try XCTUnwrap(macA.api.syncClients?.client(for: nodeB))
        let sentToB = try await toB.sendMessage(threadID: "b-session", text: "from A", clientID: UUID().uuidString)
        XCTAssertEqual(sentToB.outcome, "sent")
        XCTAssertEqual(chatB.threadID, "b-session")
        try await poll { self.turnsB.count == 1 }
        XCTAssertEqual(turnsB.count, 1, "B's agent runs it")
        XCTAssertTrue(turnsA.isEmpty)
        let fromA = try XCTUnwrap(lastUser(chatB))
        XCTAssertEqual(fromA.origin, ChatOrigin.macClient)
        XCTAssertEqual(fromA.sender?.kind, "mac")
        XCTAssertEqual(fromA.sender?.device, reverse.id)
        XCTAssertEqual(fromA.sender?.name, reverse.name, "stamped with A's name as B knows it")

        // B into A's session.
        let toA = try XCTUnwrap(macB.api.syncClients?.client(for: nodeA))
        let sentToA = try await toA.sendMessage(threadID: "a-session", text: "from B", clientID: UUID().uuidString)
        XCTAssertEqual(sentToA.outcome, "sent")
        XCTAssertEqual(chatA.threadID, "a-session")
        try await poll { self.turnsA.count == 1 }
        XCTAssertEqual(turnsA.count, 1, "A's agent runs it")
        let fromB = try XCTUnwrap(lastUser(chatA))
        let deviceB = try XCTUnwrap(macA.service.devices.first { $0.nodeID == nodeB })
        XCTAssertEqual(fromB.origin, ChatOrigin.macClient)
        XCTAssertEqual(fromB.sender, ChatSender(device: deviceB.id, kind: "mac", name: deviceB.name))
    }

    /// Sync step 4c, acceptance: on A, the user opens a session of B, which is reachable, and sends a message from A's chat window.
    /// B's agent answers on B, the reply streams back into A's window, and the message is stamped with A. Stop stops B's turn.
    func testAsChatWindowChatsInASessionOfBStampedWithA() async throws {
        let (_, nodeB) = try await pairBToA()
        defer { ChatDevices.shared = nil }
        ChatDevices.shared = ChatDevices(database: macA.database, clients: macA.api.syncClients, thisName: { "Mac A" })
        var replies: [(AgentEvent) -> Void] = []
        chatB.turnRunner = { [unowned self] turn, onEvent in
            turnsB.append(turn)
            replies.append(onEvent)
        }
        // B runs the session; A holds the synced copy, marked with B. The folder is shared, so A opens its copy directly.
        save("b-session", agent: chatB.agent.id)
        let copy = ChatThread(id: "b-session", title: "b-session", workspace: "/tmp/web-app", updatedAt: Date(),
                              items: [ChatItem(kind: .user("earlier"))], agent: chatB.agent.id, owner: nodeB)
        chatA.open(copy)
        let api = macA.api.chat
        let device = try XCTUnwrap(api.sessionDevice())
        XCTAssertEqual(device.access, .online)
        XCTAssertEqual(device.label.name, macA.service.devices.first { $0.nodeID == nodeB }?.name)

        let result = try await api.send(SendChatRequest(text: "from A's window"))
        XCTAssertEqual(result.outcome, .sent)
        try await poll { self.turnsB.count == 1 }
        XCTAssertEqual(turnsB.count, 1, "B's agent runs it")
        XCTAssertTrue(turnsA.isEmpty, "A runs nothing")
        let stamped = try XCTUnwrap(lastUser(chatB))
        XCTAssertEqual(stamped.sender?.kind, "mac")
        let nodeA = try node(macA.database)
        XCTAssertEqual(stamped.sender?.name, macB.service.devices.first { $0.nodeID == nodeA }?.name)

        replies.first?(.assistant("Answer from B"))
        try await poll { self.chatA.items.contains { $0.kind == .assistant("Answer from B") } }
        XCTAssertEqual(chatA.items.map(\.kind).suffix(2), [.user("from A's window"), .assistant("Answer from B")])
        XCTAssertEqual(lastUser(chatA)?.sender, stamped.sender, "A shows B's copy, stamped with A")
        XCTAssertTrue(chatA.remoteRunning)
        let running = await api.status()
        XCTAssertTrue(running.running, "A's window shows the turn running on B")

        _ = await api.stop()
        try await poll { !self.chatB.isRunning }
        XCTAssertFalse(chatB.isRunning, "Stop on A stopped the turn on B")
        await api.newChat()
        XCTAssertNil(api.sessionDevice())
    }

    /// A token given with the pairing request counts only once A confirmed it holds it: after the first sync B gives a new one with
    /// `PUT /v1/sync/peer-token`, revokes the first, and offers nothing more while its address stays the same.
    func testTheTokenIsConfirmedAfterTheFirstSyncAndGivenOnce() async throws {
        let (nodeA, nodeB) = try await pairBToA()
        let issuer = try XCTUnwrap(macB.api.syncClients?.issuer)
        try await poll { issuer.isCurrent(for: nodeA) }
        XCTAssertTrue(issuer.isCurrent(for: nodeA))
        let given = macB.service.devices.filter { $0.nodeID == nodeA }
        XCTAssertEqual(given.count, 1, "the token from the pairing request is revoked once the confirmed one works")
        XCTAssertEqual(PeerTokens(secrets: secretsA).token(nodeID: nodeB)?.deviceID, given.first?.id)

        macB.api.syncClients?.loop(for: nodeA)?.syncNow()
        try await wait(1)
        XCTAssertEqual(macB.service.devices.filter { $0.nodeID == nodeA }.map(\.id), given.map(\.id), "nothing new while nothing changed")
    }

    /// A that failed to keep the token (or one from before step 4) is asked again, after a wait rather than after every sync.
    func testATokenTheOtherMacDidNotKeepIsOfferedAgainAfterAWait() async throws {
        macA.service.peerTokens = nil
        let (nodeA, nodeB) = try await pairBToA(settled: false)
        let clients = try XCTUnwrap(macB.api.syncClients)
        try await wait(2)
        XCTAssertNil(PeerTokens(secrets: secretsA).token(nodeID: nodeB), "A kept no token")
        XCTAssertFalse(try XCTUnwrap(clients.issuer).isCurrent(for: nodeA))

        macA.service.peerTokens = PeerTokens(secrets: secretsA)
        clients.loop(for: nodeA)?.syncNow()
        try await wait(2)
        XCTAssertNil(PeerTokens(secrets: secretsA).token(nodeID: nodeB), "not asked again before the wait is over")

        let later = Date().addingTimeInterval(SyncClients.offerRetryFirst + 1)
        clients.now = { later }
        clients.loop(for: nodeA)?.syncNow()
        try await poll { PeerTokens(secrets: self.secretsA).token(nodeID: nodeB) != nil }
        XCTAssertNotNil(PeerTokens(secrets: secretsA).token(nodeID: nodeB))
        // B marks the token current in a step after A answers, so wait for it.
        let issuer = try XCTUnwrap(clients.issuer)
        try await poll { issuer.isCurrent(for: nodeA) }
        XCTAssertTrue(issuer.isCurrent(for: nodeA))
    }

    /// A Mac before step 4 has no `PUT /v1/sync/peer-token` (404): it is asked again after the longest wait, not after every sync. Any
    /// other refusal doubles the wait, from the first up to the longest.
    func testAnOlderMacIsAskedAgainOnlyAfterTheLongestWait() {
        let old = ClientError.api(status: 404, code: "not_found", message: "not found")
        XCTAssertEqual(SyncClients.offerWait(after: old, previous: nil), SyncClients.offerRetryMost)
        XCTAssertEqual(SyncClients.offerWait(after: old, previous: SyncClients.offerRetryFirst), SyncClients.offerRetryMost)
        let busy = ClientError.api(status: 503, code: "unavailable", message: "this Mac keeps no tokens of other Macs")
        XCTAssertEqual(SyncClients.offerWait(after: busy, previous: nil), SyncClients.offerRetryFirst)
        XCTAssertEqual(SyncClients.offerWait(after: busy, previous: SyncClients.offerRetryFirst), SyncClients.offerRetryFirst * 2)
        XCTAssertEqual(SyncClients.offerWait(after: busy, previous: SyncClients.offerRetryMost), SyncClients.offerRetryMost)
    }

    /// A new address is offered at once, even while B waits to ask again after a refusal.
    func testANewAddressSkipsTheWaitAfterARefusal() async throws {
        macA.service.peerTokens = nil
        let (nodeA, nodeB) = try await pairBToA(settled: false)
        let clients = try XCTUnwrap(macB.api.syncClients)
        try await wait(2)
        XCTAssertNil(PeerTokens(secrets: secretsA).token(nodeID: nodeB), "A kept no token")

        macA.service.peerTokens = PeerTokens(secrets: secretsA)
        clients.loop(for: nodeA)?.syncNow()
        try await wait(2)
        XCTAssertNil(PeerTokens(secrets: secretsA).token(nodeID: nodeB), "the same address waits")

        endpointB.value = ServerEndpoint(baseURL: URL(string: "http://localhost:\(macB.port)")!)
        clients.loop(for: nodeA)?.syncNow()
        try await poll { PeerTokens(secrets: self.secretsA).token(nodeID: nodeB)?.endpoint.host == "localhost" }
        XCTAssertEqual(PeerTokens(secrets: secretsA).token(nodeID: nodeB)?.endpoint.host, "localhost")
        // A stores the token while answering. B marks it current in a later step, so wait for it.
        let issuer = try XCTUnwrap(clients.issuer)
        try await poll { issuer.isCurrent(for: nodeA) }
        XCTAssertTrue(issuer.isCurrent(for: nodeA))
    }

    /// When B's address changes, B gives A a token with the new address after the next sync.
    func testANewAddressIsSentAgain() async throws {
        let (nodeA, nodeB) = try await pairBToA()
        let issuer = try XCTUnwrap(macB.api.syncClients?.issuer)
        try await poll { issuer.isCurrent(for: nodeA) }
        endpointB.value = ServerEndpoint(baseURL: URL(string: "http://localhost:\(macB.port)")!)
        XCTAssertFalse(issuer.isCurrent(for: nodeA))
        macB.api.syncClients?.loop(for: nodeA)?.syncNow()
        try await poll { PeerTokens(secrets: self.secretsA).token(nodeID: nodeB)?.endpoint.host == "localhost" }
        XCTAssertEqual(PeerTokens(secrets: secretsA).token(nodeID: nodeB)?.endpoint.absoluteString, "http://localhost:\(macB.port)")
        XCTAssertEqual(macB.service.devices.filter { $0.nodeID == nodeA }.count, 1)
        let sent = try await XCTUnwrap(macA.api.syncClients?.client(for: nodeB)).chatThreads()
        XCTAssertNotNil(sent, "A reaches B with the new token")
    }

    /// "New automation" from B on A's chat is stamped with B, not "iPhone".
    func testANewAutomationFromTheOtherMacIsStampedWithIt() async throws {
        let (nodeA, nodeB) = try await pairBToA()
        try await XCTUnwrap(macB.api.syncClients?.client(for: nodeA)).requestAutomation("Remind me at 5")
        let item = try XCTUnwrap(lastUser(chatA))
        XCTAssertEqual(item.origin, ChatOrigin.macClient)
        XCTAssertEqual(item.sender?.kind, "mac")
        XCTAssertEqual(item.sender?.name, macA.service.devices.first { $0.nodeID == nodeB }?.name)
    }

    /// The token B gave A is for the chat only: the sync still runs from B, so A cannot call B's sync routes with it.
    func testTheTokenAMacGaveCannotRunTheSyncTheOtherWay() async throws {
        let (_, nodeB) = try await pairBToA()
        let toB = try XCTUnwrap(macA.api.syncClients?.client(for: nodeB))
        do {
            _ = try await toB.syncChanges(since: [:])
            XCTFail("A synced with B's token for it")
        } catch {
            guard case ClientError.api(let status, _, _) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(status, 403)
        }
        XCTAssertEqual(macB.service.store.peers.all().map(\.direction), [.outbound], "B never lists A as a device that syncs to it")
        let offer = PeerTokenOffer(token: "ipt_" + String(repeating: "a", count: 43), deviceID: "d1", endpoint: URL(string: "http://127.0.0.1:1")!, pin: nil)
        do {
            try await toB.offerPeerToken(offer)
            XCTFail("A gave B a token with the token B gave it")
        } catch {
            guard case ClientError.api(let status, _, _) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(status, 403)
        }
    }

    /// A Mac whose address is a plain `http` front still pairs; it gives no token, since the other Mac would refuse the whole request.
    func testAMacOnAPlainHTTPAddressPairsWithoutGivingAToken() async throws {
        endpointB.value = ServerEndpoint(baseURL: URL(string: "http://mac-b.example:8080")!)
        let (nodeA, nodeB) = try await pairBToA(settled: false)
        XCTAssertNil(PeerTokens(secrets: secretsA).token(nodeID: nodeB))
        XCTAssertNil(macB.service.peerDevice(nodeID: nodeA))
    }

    /// Scenario 4: a pair made in step 3, where B gave no token, exchanges it after its next sync.
    func testAPairWithoutATokenGetsOneAfterItsNextSync() async throws {
        endpointB.value = nil
        let (nodeA, nodeB) = try await pairBToA(settled: false)
        XCTAssertNil(PeerTokens(secrets: secretsA).token(nodeID: nodeB), "B listened nowhere, so it gave no token")
        XCTAssertNil(macA.api.syncClients?.client(for: nodeB))

        endpointB.value = ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:\(macB.port)")!)
        macB.api.syncClients?.loop(for: nodeA)?.syncNow()
        try await poll { PeerTokens(secrets: self.secretsA).token(nodeID: nodeB) != nil && self.macB.service.peerDevice(nodeID: nodeA) != nil }
        XCTAssertNotNil(PeerTokens(secrets: secretsA).token(nodeID: nodeB))
        XCTAssertNotNil(macB.service.peerDevice(nodeID: nodeA))

        save("b-later", agent: chatB.agent.id)
        let toB = try XCTUnwrap(macA.api.syncClients?.client(for: nodeB))
        let sent = try await toB.sendMessage(threadID: "b-later", text: "now I can")
        XCTAssertEqual(sent.outcome, "sent")
        let tokens = macB.service.devices.filter { $0.nodeID == nodeA }
        XCTAssertEqual(tokens.count, 1, "one token, not one per sync")
    }

    /// Remove on B revokes both tokens: B drops the one it gave A, and A, told to forget B, drops the one B gave it.
    func testRemovingThePairOnTheMacThatPairedRevokesBothTokens() async throws {
        let (nodeA, nodeB) = try await pairBToA()
        let toB = try XCTUnwrap(macA.api.syncClients?.client(for: nodeB))
        let clients = try XCTUnwrap(macB.api.syncClients)

        macB.controller.remove(peer: nodeA)
        await clients.forgetsSettled()

        XCTAssertNil(macB.service.peerDevice(nodeID: nodeA))
        XCTAssertFalse(macB.service.devices.contains { $0.nodeID == nodeA })
        try await poll { PeerTokens(secrets: self.secretsA).token(nodeID: nodeB) == nil }
        XCTAssertNil(PeerTokens(secrets: secretsA).token(nodeID: nodeB), "A dropped the token B gave it")
        do {
            _ = try await toB.chatThreads()
            XCTFail("B still takes the token it gave A")
        } catch {
            XCTAssertEqual(error as? ClientError, .unauthorized)
        }
    }

    /// Revoke on A revokes both tokens too: A drops the token B gave it and asks B to revoke it.
    func testRevokingTheOtherMacOnTheServingMacRevokesBothTokens() async throws {
        let (nodeA, nodeB) = try await pairBToA()
        let deviceB = try XCTUnwrap(macA.service.devices.first { $0.nodeID == nodeB })

        macA.controller.revoke(deviceB.id)

        XCTAssertNil(PeerTokens(secrets: secretsA).token(nodeID: nodeB))
        try await poll { self.macB.service.peerDevice(nodeID: nodeA) == nil }
        XCTAssertNil(macB.service.peerDevice(nodeID: nodeA), "B revoked the token it gave A")
    }

    /// Revoking a leftover row of a Mac that paired here again keeps the token of its newer pairing.
    func testRevokingALeftoverRowOfTheOtherMacKeepsItsToken() async throws {
        let (_, nodeB) = try await pairBToA()
        let stale = RemoteDevice(id: UUID().uuidString.lowercased(), name: "Mac B (old)", created: Date(), nodeID: nodeB, kind: .mac)
        try macA.service.store.add(stale, tokenHash: RemoteHash.hex("ipt_old"))

        XCTAssertTrue(macA.service.revoke(stale.id))

        XCTAssertNotNil(PeerTokens(secrets: secretsA).token(nodeID: nodeB), "the newer pairing's token stays")
    }

    /// A pairing request may carry a token only from a Mac that names its node, and only one of the shape a Mac hands out.
    func testAPairingRequestCarriesATokenOnlyFromAMac() async throws {
        let offer: [String: Any] = ["token": "ipt_" + String(repeating: "a", count: 43), "device_id": "d1", "endpoint": "https://mac-b.local:8443", "pin": "ab"]
        let phone = try await macA.request("POST", "/v1/pair", body: ["code": macA.service.newPairingCode().code, "device_name": "Phone", "peer": offer])
        XCTAssertEqual(phone.status, 400, "a phone has no server, so it gives no token")
        var plain = offer
        plain["endpoint"] = "http://mac-b.local:8443"
        let unencrypted = try await macA.request("POST", "/v1/pair", body: ["code": macA.service.newPairingCode().code, "device_name": "Mac",
                                                                             "device_kind": "mac", "node_id": "node_b0000", "peer": plain])
        XCTAssertEqual(unencrypted.status, 400, "a token is never kept for plain HTTP off this Mac")
    }
}
