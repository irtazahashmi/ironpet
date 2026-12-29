import IronPetKit
import XCTest
@testable import IronPetRemote

/// #1315: a phone is paired with one computer, its server (`AppModel.server`). Any other pairing is leaving: it gets this phone's last
/// changes once, retried until it works, and is then removed. Runs against two mock Macs, each with its own node id.
@MainActor
final class OneServerTests: XCTestCase {
    private var a: MockIronPetServer!
    private var b: MockIronPetServer!
    private var defaults: UserDefaults!
    private var directory: URL!

    override func setUpWithError() throws {
        a = MockIronPetServer(node: "node_00000000000000aa")
        b = MockIronPetServer(node: "node_00000000000000bb")
        try a.start()
        try b.start()
        let name = "one-server-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: name)
        defaults.removePersistentDomain(forName: name)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    }

    override func tearDownWithError() throws {
        a.stop()
        b.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    private func pairing(_ id: String, _ server: MockIronPetServer) -> PairedDevice {
        PairedDevice(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token, deviceID: id, nodeID: server.macNodeID, name: "Mac \(id)")
    }

    /// A store with B paired first and A last, so A is the server.
    private func storeWithBoth() throws -> MemoryCredentialStore {
        let store = MemoryCredentialStore(pairing("b", b))
        try store.save(pairing("a", a))
        return store
    }

    private func agent() -> StandaloneAgentModel {
        StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
    }

    private func waitUntil(_ timeout: Double = 20, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func phoneChanges(on server: MockIronPetServer, node: String?) -> Int {
        server.syncLog.all.filter { $0.nodeID == node }.count
    }

    // MARK: S1, S8

    /// S1: one computer, one loop, no leaving row and nothing removed by a run.
    func testOnePairingRunsOneLoopForThatComputer() async throws {
        let agent = agent()
        let store = MemoryCredentialStore(pairing("a", a))
        let model = AppModel(store: store, resumeDefaults: defaults)
        let sync = StandaloneSync(model: model, database: agent.database)
        XCTAssertEqual(sync.loops.deviceIDs, ["a"])
        XCTAssertEqual(model.syncDevices.map(\.deviceID), ["a"])
        XCTAssertEqual(model.server?.deviceID, "a")
        XCTAssertTrue(model.leaving.isEmpty)
        sync.start()
        defer { sync.stop() }
        try await waitUntil { sync.isReachable(deviceID: "a") && !agent.database.peers.all().isEmpty && sync.health.lastSync != nil }
        XCTAssertEqual(store.loadAll().devices.map(\.deviceID), ["a"], "the server is never removed by a run")
        XCTAssertEqual(sync.rows(thisDevice: "iPhone").count, 2)
    }

    /// S8: no computer paired, nothing syncs.
    func testAnUnpairedPhoneHasNoServerAndNoLoop() {
        let agent = agent()
        let model = AppModel(store: MemoryCredentialStore(), resumeDefaults: defaults)
        let sync = StandaloneSync(model: model, database: agent.database)
        XCTAssertNil(model.server)
        XCTAssertTrue(model.leaving.isEmpty)
        XCTAssertTrue(model.syncDevices.isEmpty)
        XCTAssertTrue(sync.loops.deviceIDs.isEmpty)
    }

    // MARK: S2

    /// S2: a phone with A (current) and B gives B a loop. After B's first successful run B has every change the phone logged, and its
    /// pairing, row and loop are gone and B is asked to forget the phone. A is untouched.
    func testALeavingComputerGetsTheChangesThenIsRemoved() async throws {
        let agent = agent()
        guard case .delivered = await agent.inbox.add(title: "Call Anna") else { return XCTFail("the local inbox takes the item") }
        let node = agent.database.nodeID
        let store = try storeWithBoth()
        let forgotten = Forgotten()
        let model = AppModel(store: store, resumeDefaults: defaults) { endpoint, _ in forgotten.tokens.append("\(endpoint.baseURL.port ?? 0)") }
        let sync = StandaloneSync(model: model, database: agent.database, waitingScopes: { _ in [] })
        XCTAssertEqual(sync.loops.deviceIDs, ["b", "a"], "the server and the leaving computer each get a loop")
        XCTAssertEqual(model.leaving.map(\.deviceID), ["b"])

        sync.start()
        defer { sync.stop() }
        try await waitUntil { model.pairings.devices.map(\.deviceID) == ["a"] && sync.loops.deviceIDs == ["a"] && !agent.database.peers.all().contains { $0.deviceID == "b" } }
        XCTAssertGreaterThan(phoneChanges(on: b, node: node), 0, "B received what the phone logged before launch")
        XCTAssertTrue(b.syncLog.all.contains { $0.nodeID == node && $0.recordType == "inbox_item" }, "B has the inbox item the phone logged")
        XCTAssertFalse(agent.database.peers.all().contains { $0.deviceID == "b" }, "B's sync_peers row is gone")
        XCTAssertTrue(agent.database.peers.all().contains { $0.deviceID == "a" })
        await model.forgets.settled()
        XCTAssertEqual(forgotten.tokens, ["\(b.port)"], "B was asked to forget the phone")
        XCTAssertEqual(model.server?.deviceID, "a")
        let items = try await agent.inbox.items()
        XCTAssertEqual(items.map(\.title), ["Call Anna"], "nothing synced to the phone is deleted")
    }

    // MARK: S3

    /// S3: B cannot be reached. It keeps its pairing and loop, a relaunch (new model and sync on the same store) still has it leaving,
    /// changes made meanwhile reach A, and when B answers it is removed.
    func testALeavingComputerThatIsAwayStaysUntilItAnswers() async throws {
        let agent = agent()
        let node = agent.database.nodeID
        let store = try storeWithBoth()
        b.stop()
        let first = AppModel(store: store, resumeDefaults: defaults) { _, _ in }
        let sync = StandaloneSync(model: first, database: agent.database, waitingScopes: { _ in [] })
        sync.start()
        try await waitUntil { !sync.isReachable(deviceID: "b") && sync.isReachable(deviceID: "a") }
        XCTAssertEqual(store.loadAll().devices.map(\.deviceID), ["b", "a"], "B keeps its pairing while it is away")
        XCTAssertEqual(sync.loops.deviceIDs, ["b", "a"])
        sync.stop()

        guard case .delivered = await agent.inbox.add(title: "Written while B was away") else { return XCTFail("the local inbox takes the item") }
        let relaunched = AppModel(store: store, resumeDefaults: defaults) { _, _ in }
        let again = StandaloneSync(model: relaunched, database: agent.database, waitingScopes: { _ in [] })
        XCTAssertEqual(relaunched.leaving.map(\.deviceID), ["b"], "B is still leaving after a relaunch")
        XCTAssertEqual(again.loops.deviceIDs, ["b", "a"])
        again.start()
        defer { again.stop() }
        try await waitUntil { self.phoneChanges(on: self.a, node: node) > 0 && !again.isReachable(deviceID: "b") }
        XCTAssertEqual(store.loadAll().devices.count, 2)

        try b.start()
        again.syncNow(deviceID: "b")
        try await waitUntil { relaunched.pairings.devices.map(\.deviceID) == ["a"] }
        XCTAssertGreaterThan(phoneChanges(on: b, node: node), 0, "B got the changes once it answered")
    }

    // MARK: S4

    /// S4: a message waits in B's chat outbox. B's successful run does not remove it; the next one after the outbox is empty does.
    func testALeavingComputerIsRemovedOnlyAfterItsOutboxIsEmpty() async throws {
        let agent = agent()
        let node = agent.database.nodeID
        let store = try storeWithBoth()
        let waiting = Forgotten()
        waiting.tokens = ["scope-1"]
        let model = AppModel(store: store, resumeDefaults: defaults) { _, _ in }
        let sync = StandaloneSync(model: model, database: agent.database, waitingScopes: { $0.deviceID == "b" ? waiting.tokens : [] })
        sync.start()
        defer { sync.stop() }
        try await waitUntil { self.phoneChanges(on: self.b, node: node) > 0 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(model.pairings.devices.count, 2, "a message still waits for B")
        XCTAssertEqual(sync.loops.deviceIDs, ["b", "a"])

        waiting.tokens = []
        sync.syncNow(deviceID: "b")
        try await waitUntil { model.pairings.devices.map(\.deviceID) == ["a"] }
    }

    // MARK: S5

    /// S5: pairing C makes C the server and the tabs switch to it. A stays in the list as leaving until its run.
    func testPairingANewComputerMakesItTheServerAndTheFirstLeaves() throws {
        let c = pairing("c", b)
        let store = MemoryCredentialStore(pairing("a", a))
        let model = AppModel(store: store, resumeDefaults: defaults)
        try model.addPairing(c)
        XCTAssertEqual(model.server?.deviceID, "c")
        XCTAssertEqual(model.phase, .paired(c))
        XCTAssertEqual(model.pairings.devices.map(\.deviceID), ["a", "c"], "A stays until its last run")
        XCTAssertEqual(model.leaving.map(\.deviceID), ["a"])

        let other = AppModel(store: MemoryCredentialStore(pairing("a", a)), resumeDefaults: defaults)
        other.completePairing(c)
        XCTAssertEqual(other.server?.deviceID, "c")
        XCTAssertEqual(other.phase, .paired(c))
        XCTAssertEqual(other.leaving.map(\.deviceID), ["a"])
    }

    /// S5: a pairing that is not made leaves A the server.
    func testAPairingThatFailsLeavesTheServer() {
        let store = FailingStore(pairing("a", a))
        let model = AppModel(store: store, resumeDefaults: defaults)
        XCTAssertThrowsError(try model.addPairing(pairing("c", b)))
        XCTAssertEqual(model.server?.deviceID, "a")
        XCTAssertEqual(model.phase, .paired(pairing("a", a)))
        XCTAssertTrue(model.leaving.isEmpty)
    }

    // MARK: S6

    /// S6: a leaving row says so, has no "In use" and no trailing label. The server keeps its status.
    func testALeavingRowSaysItSendsItsLastChanges() throws {
        let pairings = PairedDevices([pairing("a", a), pairing("b", b)], currentID: "a")
        let rows = DeviceRow.rows(thisDevice: "iPhone", pairings: pairings, records: [], now: Date())
        XCTAssertEqual(rows[2].status, "Sends its last changes, then it is removed")
        XCTAssertNil(rows[2].trailing)
        XCTAssertEqual(rows[1].status, "Not synced yet")

        let remote = DeviceRow.remoteRows(thisDevice: "iPhone", pairings: pairings, currentReachable: true)
        XCTAssertEqual(remote.map(\.trailing), ["This device", "In use", nil])
        XCTAssertEqual(remote[1].status, "Reachable")
        XCTAssertEqual(remote[2].status, "Sends its last changes, then it is removed")
    }

    // MARK: S7

    /// S7: a chat of a leaving computer is read-only, and the phone agent's computer tools and the tool channel use the server only.
    func testALeavingComputerIsReadOnlyAndTheToolsUseTheServerOnly() throws {
        let store = try storeWithBoth()
        let model = AppModel(store: store, resumeDefaults: defaults)
        let sync = StandaloneSync(model: model, database: agent().database)
        let devices = sync.sessionDevices(thisDevice: "iPhone")
        XCTAssertEqual(devices.devices.keys.sorted(), ["node_00000000000000aa"], "built from the server only")

        let named = PhoneSessionDevices(thisNode: "node_phone", thisName: "iPhone", pairings: PairedDevices([pairing("a", a)]), records: [],
                                        named: [SyncedDevice(node: "node_00000000000000bb", name: "Mac b", kind: .mac)], now: Date())
        XCTAssertEqual(named.access(owner: "node_00000000000000bb"), .readOnly("Mac b is not paired with this iPhone. This chat is read-only."))

        let phone = PhoneCore(model: model, agent: agent())
        XCTAssertEqual(phone.agent.macDevices().map(\.deviceID), ["a"])
        phone.toolLinks.start()
        defer { phone.toolLinks.stop() }
        XCTAssertEqual(phone.toolLinks.openDeviceIDs, ["a"])
    }
}

private final class Forgotten: @unchecked Sendable {
    var tokens: [String] = []
}

/// A store whose save fails, as a full Keychain does.
private final class FailingStore: CredentialStore {
    var devices: PairedDevices
    var forgets: [PairedDevice] = []
    init(_ device: PairedDevice) { devices = PairedDevices([device]) }
    func loadAll() -> PairedDevices { devices }
    func saveAll(_ devices: PairedDevices) throws { throw URLError(.cannotWriteToFile) }
    func deleteAll() { devices = PairedDevices() }
    func loadForgets() -> [PairedDevice] { forgets }
    func saveForgets(_ list: [PairedDevice]) throws { forgets = list }
}
