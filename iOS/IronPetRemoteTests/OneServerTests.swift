import IronPetKit
import XCTest
@testable import IronPetRemote

/// #1392: a phone is paired with one computer, its server (`AppModel.server`). It pulls the server's changes into a cache, queues its
/// own edits and sends them once. Runs against two mock Macs, each with its own node id.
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

    private func agent() -> StandaloneAgentModel {
        StandaloneAgentModel(settings: StandaloneSettings(defaults: defaults), directory: directory)
    }

    private func waitUntil(_ timeout: Double = 20, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// One computer: the run pulls from it, nothing is removed, and the phone sends no node id and no push.
    func testOnePairingPullsFromThatComputer() async throws {
        a.suggestions = [RemoteSuggestion(id: "inbox_aaaaaaaaaaaa", title: "Call Anna")]
        let agent = agent()
        let store = MemoryCredentialStore(pairing("a", a))
        let model = AppModel(store: store, resumeDefaults: defaults)
        let sync = StandaloneSync(model: model, database: agent.database, directory: directory)
        XCTAssertEqual(model.server?.deviceID, "a")
        sync.start()
        defer { sync.stop() }
        try await waitUntil { sync.isReachable(deviceID: "a") && sync.revision > 0 && sync.lastPulled != nil }
        let items = try await agent.inbox.items()
        XCTAssertEqual(items.map(\.title), ["Call Anna"])
        XCTAssertEqual(store.loadAll().devices.map(\.deviceID), ["a"], "a run never removes the server")
        XCTAssertEqual(a.count("POST /v1/sync/push"), 0)
        XCTAssertTrue(a.requests.allSatisfy { $0.headers["x-ironpet-node"] == nil }, "the phone sends no node id")
        XCTAssertEqual(a.syncLog.all.filter { $0.nodeID != a.macNodeID }.count, 0, "the phone wrote nothing into the server's log")
    }

    /// S1: after one pull, every tab reads the cache with the server gone, also from a fresh open of the app (new models over the same directory).
    func testEveryTabShowsTheLastPullWithNoConnection() async throws {
        a.syncLog.setPetState(RemotePet(name: "Mochi", mood: "idle", badge: 0, tricks: ["Wave"], background: "dusk", accent: "#FF9500", accentDark: "#FF9F0A"),
                              bubbles: [], spriteHash: nil, backgroundHash: nil)
        a.syncLog.setToday([RemoteToday(kind: "brief", title: "Morning brief", lines: ["1 alert"], sections: [])])
        a.syncLog.addMemoryPage(id: "e-oslo", type: "project", name: "Oslo trip", ref: "page_0510a0")
        a.syncLog.addMemoryFact(page: "e-oslo", ref: "claim-1", text: "Book the ferry on Friday")
        a.syncLog.addMeeting(ref: "meeting_aa11bb22cc33", title: "Planning sync", transcript: "Ship on Friday.", summary: "Ship on Friday.")
        a.suggestions = [RemoteSuggestion(id: "inbox_aaaaaaaaaaaa", title: "Call Anna")]
        let pairing = pairing("a", a)
        do {
            let agent = agent()
            let model = AppModel(store: MemoryCredentialStore(pairing), resumeDefaults: defaults)
            let sync = StandaloneSync(model: model, database: agent.database, directory: directory)
            sync.start()
            try await waitUntil { sync.lastPulled != nil }
            sync.stop()
            withExtendedLifetime(model) {}
        }
        a.stop()

        let fresh = agent()
        XCTAssertNotNil(try CachedPet(database: fresh.database, node: { pairing.nodeID }).state())
        let inbox = await LocalInboxSource(database: fresh.database, edits: .test(fresh.database, in: directory)).items()
        XCTAssertTrue(inbox.map(\.title).contains("Call Anna"))
        let memory = LocalMemorySource(memory: fresh.memory, edits: .test(fresh.database, in: directory))
        XCTAssertEqual(memory.list(filter: .all, query: "ferry").pages.map(\.name), ["Oslo trip"])
        XCTAssertEqual(CachedMeetingStore(database: fresh.database).meetings().map(\.title), ["Planning sync"])
        let today = CachedToday(database: fresh.database, node: { pairing.nodeID })
        XCTAssertEqual(try today.today(kind: "brief")?.title, "Morning brief")
    }

    /// No computer paired, nothing syncs.
    func testAnUnpairedPhoneHasNoServerAndSyncsNothing() {
        let agent = agent()
        let model = AppModel(store: MemoryCredentialStore(), resumeDefaults: defaults)
        let sync = StandaloneSync(model: model, database: agent.database, directory: directory)
        XCTAssertNil(model.server)
        XCTAssertTrue(sync.pairings.isEmpty)
        sync.start()
        sync.stop()
        XCTAssertEqual(sync.revision, 0)
    }

    /// S2 and S3: edits made with the server away show at once, count as waiting, survive a relaunch, and go out once the server answers.
    func testEditsMadeWhileAwayWaitSurviveARelaunchAndGoOutOnce() async throws {
        a.stop()
        let agent = agent()
        let model = AppModel(store: MemoryCredentialStore(pairing("a", a)), resumeDefaults: defaults)
        let sync = StandaloneSync(model: model, database: agent.database, directory: directory)
        _ = try sync.edits.addTask(InboxForm(title: "Buy milk"))
        let items = await LocalInboxSource(database: agent.database, edits: sync.edits).items()
        XCTAssertEqual(items.map(\.title), ["Buy milk"], "the edit shows at once")
        XCTAssertEqual(sync.waiting, 1)

        let again = StandaloneSync(model: model, database: agent.database, directory: directory)
        XCTAssertEqual(again.waiting, 1, "the queue survives a relaunch")

        try a.start()
        let moved = PairedDevice(endpoint: ServerEndpoint(baseURL: a.baseURL), token: a.token, deviceID: "a", nodeID: a.macNodeID, name: "Mac a")
        let live = AppModel(store: MemoryCredentialStore(moved), resumeDefaults: defaults)
        let third = StandaloneSync(model: live, database: agent.database, directory: directory)
        third.start()
        defer { third.stop() }
        try await waitUntil { third.waiting == 0 && third.revision > 0 }
        XCTAssertEqual(a.suggestions.filter { $0.title == "Buy milk" }.count, 1)
        XCTAssertEqual(a.count("POST /v1/memory/facts"), 0)
    }

    /// S2: offline, add a task, complete another and add a note. All three show at once, survive a restart, and the count says 3.
    func testThreeOfflineEditsShowAtOnceAndSurviveARestartWithACountOfThree() async throws {
        a.stop()
        let agent = agent()
        try await agent.inbox.deliver(QueuedInboxItem(id: "inbox_bbbbbbbbbbbb", title: "Existing task"))
        let page = try XCTUnwrap(agent.memory.write(title: "Anna", body: "Leads the Oslo team."))
        let model = AppModel(store: MemoryCredentialStore(pairing("a", a)), resumeDefaults: defaults)
        let sync = StandaloneSync(model: model, database: agent.database, directory: directory)
        _ = try sync.edits.addTask(InboxForm(title: "Buy milk"))
        try sync.edits.markDone(id: "inbox_bbbbbbbbbbbb")
        try sync.edits.addNote("Likes tea.", toPage: page)
        try await waitUntil { sync.waiting == 3 }

        let again = StandaloneSync(model: model, database: agent.database, directory: directory)
        XCTAssertEqual(again.waiting, 3, "the count survives a restart")
        let source = LocalInboxSource(database: agent.database, edits: again.edits)
        let open = await source.items()
        XCTAssertEqual(open.map(\.title), ["Buy milk"], "the new task shows and the finished one is out of the open list")
        let memory = LocalMemorySource(memory: agent.memory, edits: again.edits)
        XCTAssertTrue(memory.page(page)?.facts.map(\.text).contains("Likes tea.") == true)
    }

    /// S7: a phone paired by the old build, with an old `standalone.db` and several pairings, keeps its current pairing with no re-pair,
    /// loses the old database, and pulls into a fresh cache from an empty vector. It sends no node id and no push.
    func testAnOldPairingAndDatabaseUpdateWithoutPairingAgain() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let old = directory.appendingPathComponent(PhoneCacheDatabase.legacyFileName)
        try Data("not a database any more".utf8).write(to: old)
        try Data("wal".utf8).write(to: URL(fileURLWithPath: old.path + "-wal"))
        let store = MemoryCredentialStore(pairing("b", b))
        try store.save(pairing("a", a))
        XCTAssertEqual(store.loadAll().devices.count, 2)
        a.suggestions = [RemoteSuggestion(id: "inbox_aaaaaaaaaaaa", title: "From the server")]

        let model = AppModel(store: store, resumeDefaults: defaults)
        XCTAssertEqual(model.phase, .paired(pairing("a", a)), "no re-pair")
        XCTAssertEqual(store.loadAll().devices, [pairing("a", a)], "the other pairing is dropped")
        let agent = agent()
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path), "the old database is deleted, not read")
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path + "-wal"))
        let sync = StandaloneSync(model: model, database: agent.database, directory: directory)
        sync.start()
        defer { sync.stop() }
        try await waitUntil { sync.lastPulled != nil }
        let items = try await agent.inbox.items()
        XCTAssertEqual(items.map(\.title), ["From the server"])
        XCTAssertEqual(a.count("POST /v1/sync/push"), 0)
        XCTAssertTrue(a.requests.allSatisfy { $0.headers["x-ironpet-node"] == nil })
        XCTAssertEqual(b.requests.count, 0, "the dropped pairing is not contacted")
    }

    /// Pairing C makes C the server and the tabs switch to it. Nothing stays of A in the Keychain.
    func testPairingANewComputerReplacesTheServer() throws {
        let c = pairing("c", b)
        let store = MemoryCredentialStore(pairing("a", a))
        let model = AppModel(store: store, resumeDefaults: defaults)
        try model.addPairing(c)
        XCTAssertEqual(model.server?.deviceID, "c")
        XCTAssertEqual(model.phase, .paired(c))
        XCTAssertEqual(model.pairings.devices.map(\.deviceID), ["c"])

        let other = AppModel(store: MemoryCredentialStore(pairing("a", a)), resumeDefaults: defaults)
        other.completePairing(c)
        XCTAssertEqual(other.server?.deviceID, "c")
        XCTAssertEqual(other.pairings.devices.map(\.deviceID), ["c"])
    }

    /// S6b: pairing B replaces A. A leaves the Keychain, the cache and the queue are emptied, nothing goes to A, and the next pull fills the
    /// cache from B.
    func testPairingAnotherServerClearsTheCacheAndTheQueueAndPullsFromTheNewOne() async throws {
        b.suggestions = [RemoteSuggestion(id: "inbox_bbbbbbbbbbbb", title: "From B")]
        let store = MemoryCredentialStore(pairing("a", a))
        let model = AppModel(store: store, resumeDefaults: defaults)
        let agent = agent()
        let sync = StandaloneSync(model: model, database: agent.database, directory: directory)
        _ = try sync.edits.addTask(InboxForm(title: "Waiting for A"))
        try await waitUntil { sync.waiting == 1 }
        let before = try await agent.inbox.items()
        XCTAssertEqual(before.map(\.title), ["Waiting for A"])

        try sync.add(pairing("b", b))
        XCTAssertEqual(store.loadAll().devices.map(\.deviceID), ["b"], "the Keychain holds only B")
        XCTAssertEqual(sync.waiting, 0)
        XCTAssertEqual(sync.queue.count, 0)
        let cleared = try await agent.inbox.items()
        XCTAssertEqual(cleared.map(\.title), [], "the cache of A is gone")
        defer { sync.stop() }
        sync.start()
        try await waitUntil { sync.lastPulled != nil }
        let items = try await agent.inbox.items()
        XCTAssertEqual(items.map(\.title), ["From B"])
        XCTAssertEqual(a.requests.count, 0, "nothing is sent to the old server")
    }

    /// S6a: the status line of the server row.
    func testTheServerStatusLine() {
        let locale = Locale(identifier: "de_DE")
        let zone = TimeZone(identifier: "UTC")!
        let morning = Date(timeIntervalSince1970: 7 * 3600 + 52 * 60)
        func line(_ pulled: Date?, offline: Bool, waiting: Int) -> String {
            ServerStatus.line(lastPulled: pulled, offline: offline, waiting: waiting, locale: locale, timeZone: zone)
        }
        // The leading zero follows the device's 12 or 24 hour setting, so the test takes either.
        XCTAssertTrue(["Synced 07:52", "Synced 7:52"].contains(line(morning, offline: false, waiting: 0)))
        XCTAssertEqual(line(morning, offline: true, waiting: 3), "Offline, 3 changes waiting")
        XCTAssertEqual(line(morning, offline: true, waiting: 1), "Offline, 1 change waiting")
        XCTAssertEqual(line(nil, offline: true, waiting: 0), "Offline")
        XCTAssertEqual(line(nil, offline: false, waiting: 0), "Not synced yet")
        XCTAssertEqual(ServerStatus.line(lastPulled: morning, offline: false, waiting: 0, locale: Locale(identifier: "en_US"), timeZone: zone), "Synced 7:52\u{202F}AM")
    }

    /// A pairing that is not saved leaves A the server.
    func testAPairingThatFailsLeavesTheServer() {
        let store = FailingStore(pairing("a", a))
        let model = AppModel(store: store, resumeDefaults: defaults)
        XCTAssertThrowsError(try model.addPairing(pairing("c", b)))
        XCTAssertEqual(model.server?.deviceID, "a")
        XCTAssertEqual(model.phase, .paired(pairing("a", a)))
    }

    /// The chat of a device other than the server is read-only, and the tool channel uses the server only.
    func testTheToolsAndTheSessionDevicesUseTheServerOnly() throws {
        let model = AppModel(store: MemoryCredentialStore(pairing("a", a)), resumeDefaults: defaults)
        let agent = agent()
        let sync = StandaloneSync(model: model, database: agent.database, directory: directory)
        let devices = sync.sessionDevices(thisDevice: "iPhone")
        XCTAssertEqual(devices.devices.keys.sorted(), ["node_00000000000000aa"], "built from the server only")

        let named = PhoneSessionDevices(thisNode: "node_phone", thisName: "iPhone", pairings: PairedDevices([pairing("a", a)]), records: [],
                                        named: [SyncedDevice(node: "node_00000000000000bb", name: "Mac b", kind: .mac)], now: Date())
        XCTAssertEqual(named.access(owner: "node_00000000000000bb"), .readOnly("Mac b is not paired with this iPhone. This chat is read-only."))

        let phone = PhoneCore(model: model, agent: agent)
        phone.toolLinks.start()
        defer { phone.toolLinks.stop() }
        XCTAssertEqual(phone.toolLinks.openDeviceIDs, ["a"])
    }
}

/// A store whose save fails, as a full Keychain does.
private final class FailingStore: CredentialStore {
    var devices: PairedDevices
    init(_ device: PairedDevice) { devices = PairedDevices([device]) }
    func loadAll() -> PairedDevices { devices }
    func saveAll(_ devices: PairedDevices) throws { throw URLError(.cannotWriteToFile) }
    func deleteAll() { devices = PairedDevices() }
}
