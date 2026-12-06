@testable import IronPetKit
import XCTest
@testable import IronPet
@testable import IronPetCore

/// Sync step 4, decision 4, when the token a Mac got from the Mac that paired to it cannot be read: after an update changed the app's
/// signature (the Keychain needs the user), or when it is gone. Mac A serves the pairing link and Mac B pastes it, over the real
/// routes. A's Keychain can be locked as macOS locks it after an update.
@MainActor
final class PeerTokenKeychainTests: XCTestCase {
    private final class Endpoint: @unchecked Sendable {
        var value: ServerEndpoint?
    }

    private var macA: RemoteServerHarness!
    private var macB: RemoteServerHarness!
    private var baseA: InMemorySecretStore!
    private var secretsA: LockableSecretStore!
    private var secretsB: InMemorySecretStore!
    private var endpointB = Endpoint()

    override func setUp() async throws {
        TestMemory.isolate()
        macA = RemoteServerHarness()
        macB = RemoteServerHarness()
        try await macA.start()
        try await macB.start()
        baseA = InMemorySecretStore()
        secretsA = LockableSecretStore(baseA)
        secretsB = InMemorySecretStore()
        attachA()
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
    }

    /// As at launch on A: new sync clients over A's Keychain, and the server keeps the tokens other Macs give it there.
    private func attachA() {
        macA.api.attach(syncClients: secretsA, database: macA.database)
        macA.service.peerTokens = PeerTokens(secrets: secretsA)
        macA.service.onPeerTokenLocked = { [weak self] in Task { @MainActor in self?.macA.api.syncClients?.peerTokenLocked() } }
    }

    private func node(_ database: Database) throws -> String { try XCTUnwrap(NodeIdentity.nodeID(in: database)) }

    private func poll(_ timeout: TimeInterval = 10, _ condition: @MainActor () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while try !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    }

    /// Pairs B to A and waits until A confirmed the token B gave it. Returns the two node ids.
    private func pairBToA() async throws -> (a: String, b: String) {
        let link = try XCTUnwrap(RemoteController.pairingLink(baseURL: "http://127.0.0.1:\(macA.port)", code: macA.service.newPairingCode(), pin: false))
        let pairing = Task { try await self.macB.controller.pairWithMac(link: link) }
        try await poll { self.macA.api.bubbles.list().contains { $0.id.hasPrefix(Announcer.remotePairingID("")) } }
        let bubble = try XCTUnwrap(macA.api.bubbles.list().first { $0.id.hasPrefix(Announcer.remotePairingID("")) })
        try macA.pressBubble(String(bubble.id.dropFirst(Announcer.remotePairingID("").count)), "Allow")
        _ = try await pairing.value
        let nodeA = try node(macA.database), nodeB = try node(macB.database)
        let issuer = try XCTUnwrap(macB.api.syncClients?.issuer)
        try await poll { issuer.isCurrent(for: nodeA) }
        XCTAssertTrue(issuer.isCurrent(for: nodeA), "A confirmed the token B gave it")
        return (nodeA, nodeB)
    }

    /// B's client for A, with the token A gave B by pairing, as B's loop calls A.
    private func pageForB(_ stream: SyncStream, nodeA: String) async throws -> SyncPage {
        let client = try XCTUnwrap(macB.api.syncClients?.client(for: nodeA))
        return try await client.syncChanges(since: [:], limit: 1, stream: stream)
    }

    /// A holds a token for B that it can read: B's sync hears nothing missing, and B gives no new token.
    func testAReadableTokenIsNotGivenAgain() async throws {
        let (nodeA, nodeB) = try await pairBToA()
        let first = try XCTUnwrap(PeerTokens(secrets: secretsA).token(nodeID: nodeB))
        let loop = try XCTUnwrap(macB.api.syncClients?.loop(for: nodeA))
        var reports: [PeerSync.Report] = []
        let previous = loop.onSynced
        loop.onSynced = { report in
            previous?(report)
            reports.append(report)
        }
        loop.syncNow()
        try await poll { !reports.isEmpty }
        XCTAssertEqual(reports.first?.peerTokenMissing, false)
        // An offer would start on the main actor after the sync and reach A over localhost well within this.
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(PeerTokens(secrets: secretsA).token(nodeID: nodeB)?.token, first.token, "B gave A no new token")
        XCTAssertTrue(try XCTUnwrap(macB.api.syncClients?.issuer).isCurrent(for: nodeA))
    }

    /// A lost the token B gave it. A's next `chats` page to B says so, B gives a new one after that sync, and A can call B with it.
    func testALostTokenIsGivenAgainAfterTheNextSync() async throws {
        let (nodeA, nodeB) = try await pairBToA()
        let first = try XCTUnwrap(PeerTokens(secrets: secretsA).token(nodeID: nodeB))
        let chats = try await pageForB(.chats, nodeA: nodeA)
        XCTAssertNil(chats.peerTokenMissing, "A holds the token, so its page says nothing")

        PeerTokens(secrets: secretsA).delete(nodeID: nodeB)
        XCTAssertNil(macA.api.syncClients?.client(for: nodeB))
        let records = try await pageForB(.records, nodeA: nodeA)
        XCTAssertNil(records.peerTokenMissing, "only a chats page says it")
        let missing = try await pageForB(.chats, nodeA: nodeA)
        XCTAssertEqual(missing.peerTokenMissing, true)

        try XCTUnwrap(macB.api.syncClients?.loop(for: nodeA)).syncNow()
        try await poll { PeerTokens(secrets: self.secretsA).token(nodeID: nodeB) != nil }
        let second = try XCTUnwrap(PeerTokens(secrets: secretsA).token(nodeID: nodeB), "B gave A a new token after the sync")
        XCTAssertNotEqual(second.token, first.token)
        let issuer = try XCTUnwrap(macB.api.syncClients?.issuer)
        try await poll { issuer.isCurrent(for: nodeA) }
        XCTAssertTrue(issuer.isCurrent(for: nodeA), "the new token counts as confirmed")

        let client = try XCTUnwrap(macA.api.syncClients?.client(for: nodeB))
        _ = try await client.openChat(etag: nil, agentId: nil)
        let again = try await pageForB(.chats, nodeA: nodeA)
        XCTAssertNil(again.peerTokenMissing)
    }

    /// After an update A cannot read the token without the Keychain dialog. A shows Allow Keychain access (at launch, and when a chat
    /// asks for B), tells B on its next sync, and B gives a new one, which A can read without the dialog.
    func testATokenALockedKeychainHidesShowsKeychainAccessAndIsGivenAgain() async throws {
        let (nodeA, nodeB) = try await pairBToA()
        let first = try XCTUnwrap(PeerTokens(secrets: secretsA).token(nodeID: nodeB))
        secretsA.locked = true

        // At launch the tokens other Macs gave A are read without the dialog.
        macA.api.syncClients?.stop()
        attachA()
        let clientsA = try XCTUnwrap(macA.api.syncClients)
        try await poll { clientsA.keychainAccessNeeded }
        XCTAssertTrue(clientsA.keychainAccessNeeded, "the Devices page offers Allow Keychain access")
        XCTAssertNil(clientsA.client(for: nodeB))

        // B's next sync: A says it cannot read the token, and B gives a new one, which replaces the locked item.
        let missing = try await pageForB(.chats, nodeA: nodeA)
        XCTAssertEqual(missing.peerTokenMissing, true)
        secretsA.lockedAccounts = [PeerTokens.account(nodeB)]
        try XCTUnwrap(macB.api.syncClients?.loop(for: nodeA)).syncNow()
        try await poll { (try? self.baseA.get(service: SyncClients.tokenService, account: PeerTokens.account(nodeB))).flatMap { $0 }
            .flatMap { try? JSONDecoder().decode(PeerTokenOffer.self, from: $0) }?.token != first.token }
        XCTAssertNotNil(clientsA.client(for: nodeB), "the new item reads without the dialog")
    }

    /// Allow Keychain access reads the tokens other Macs gave this one too, with the dialog allowed, so later reads need no dialog.
    func testAllowKeychainAccessReadsTheTokensOtherMacsGave() async throws {
        let (_, nodeB) = try await pairBToA()
        secretsA.locked = true
        let clientsA = try XCTUnwrap(macA.api.syncClients)
        XCTAssertNil(clientsA.client(for: nodeB))
        XCTAssertTrue(clientsA.keychainAccessNeeded, "a chat that asks for B shows Allow Keychain access")

        await clientsA.grantKeychainAccess()
        XCTAssertTrue(secretsA.promptedAccounts.contains(PeerTokens.account(nodeB)), "the press read B's token with the dialog")
        XCTAssertFalse(clientsA.keychainAccessNeeded)
        // The user's Allow lets later reads pass without the dialog.
        secretsA.locked = false
        XCTAssertNotNil(clientsA.client(for: nodeB))
    }
}

/// A Keychain that, while `locked`, needs the user for every read of a stored value: a read that forbids the dialog throws
/// `interactionNeeded`, and one that allows it is counted. `lockedAccounts`, when set, locks only those accounts and unlocks the
/// others, as a new item an updated app writes is readable without the dialog.
private final class LockableSecretStore: SecretStore, @unchecked Sendable { // `state` is touched only under `lock`.
    private let base: InMemorySecretStore
    private let lock = NSLock()
    private var state = (locked: false, accounts: Set<String>?.none, prompted: [String](), written: Set<String>())

    init(_ base: InMemorySecretStore) { self.base = base }

    var locked: Bool {
        get { lock.withLock { state.locked } }
        set { lock.withLock { state.locked = newValue } }
    }
    var lockedAccounts: Set<String>? {
        get { lock.withLock { state.accounts } }
        set { lock.withLock { state.accounts = newValue; state.written = [] } }
    }
    var promptedAccounts: [String] { lock.withLock { state.prompted } }

    func get(service: String, account: String) throws -> Data? { try get(service: service, account: account, allowingPrompt: true) }
    func get(service: String, account: String, allowingPrompt: Bool) throws -> Data? {
        guard let value = try base.get(service: service, account: account) else { return nil }
        let isLocked = lock.withLock { state.locked && !state.written.contains(account) && (state.accounts?.contains(account) ?? true) }
        guard isLocked else { return value }
        if !allowingPrompt { throw SecretStoreError.interactionNeeded }
        lock.withLock { state.prompted.append(account) }
        return value
    }
    func set(_ value: Data, service: String, account: String) throws {
        try base.set(value, service: service, account: account)
        // A value written after `lockedAccounts` was set is a new item of this build.
        lock.withLock { if state.accounts != nil { state.written.insert(account) } }
    }
    func delete(service: String, account: String) throws { try base.delete(service: service, account: account) }
}
