import IronPetKit
import XCTest
@testable import IronPetRemote

@MainActor
final class StandaloneModeTests: XCTestCase {
    private var defaults: UserDefaults!
    private var directory: URL!

    override func setUpWithError() throws {
        let name = "standalone-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: name)
        defaults.removePersistentDomain(forName: name)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func app(device: PairedDevice? = nil) -> AppModel {
        AppModel(store: MemoryCredentialStore(device), resumeDefaults: defaults, modeStore: UsageModeStore(defaults: defaults))
    }

    private var device: PairedDevice { PairedDevice(endpoint: ServerEndpoint(baseURL: URL(string: "https://mac.local:47380")!), token: "ipt_x", deviceID: "d") }

    /// S1.
    func testAFreshInstallOffersTheChoice() {
        XCTAssertEqual(app().phase, .choosing)
    }

    /// S2: a phone that paired before the choice existed lands in remote mode, and picking the remote shows pairing.
    func testAPairedPhoneStaysARemoteAndTheChoiceOfRemoteShowsPairing() {
        XCTAssertEqual(app(device: device).phase, .paired(device))
        let fresh = app()
        fresh.choose(.remote)
        XCTAssertEqual(fresh.phase, .unpaired)
    }

    /// #661, #666: a standalone phone that was paired syncs with that Mac; a remote runs no sync, and a standalone phone never paired has
    /// no Mac to sync with.
    func testOnlyAStandalonePhoneWithAPairedMacSyncs() {
        let remote = app(device: device)
        XCTAssertEqual(remote.phase, .paired(device))
        XCTAssertEqual(remote.syncDevices, [], "remote mode keeps no data and runs no sync")
        remote.choose(.standalone)
        XCTAssertEqual(remote.syncDevices, [device])

        let alone = app()
        alone.choose(.standalone)
        XCTAssertEqual(alone.syncDevices, [])
    }

    private func mac(_ id: String) -> PairedDevice {
        PairedDevice(endpoint: ServerEndpoint(baseURL: URL(string: "https://\(id).local:47380")!), token: "ipt_\(id)", deviceID: id,
                     nodeID: "node_00000000000000\(id)\(id)", name: "Mac \(id)")
    }

    /// #666: pairing Mac A and then Mac B from standalone Settings gives the phone two Macs to sync with. The remote keeps using A.
    func testPairingTwoMacsFromStandaloneSyncsWithBoth() throws {
        let store = MemoryCredentialStore()
        let model = AppModel(store: store, resumeDefaults: defaults, modeStore: UsageModeStore(defaults: defaults))
        model.choose(.standalone)
        try model.addPairing(mac("a"))
        try model.addPairing(mac("b"))
        XCTAssertEqual(model.syncDevices, [mac("a"), mac("b")])
        XCTAssertEqual(store.loadAll().devices, [mac("a"), mac("b")], "both are in the Keychain")
        XCTAssertEqual(store.load(), mac("a"), "the first Mac stays the one the remote uses")

        model.choose(.remote)
        XCTAssertEqual(model.phase, .paired(mac("a")))
        XCTAssertEqual(model.syncDevices, [])
    }

    /// #666: the standalone sync runs a loop per paired Mac, follows the list, and removing a Mac stops its loop, drops it from the
    /// Keychain and from `sync_peers`, and keeps the data.
    func testTheStandaloneSyncFollowsTheListAndRemoveForgetsOneMac() async throws {
        let store = MemoryCredentialStore()
        let model = AppModel(store: store, resumeDefaults: defaults, modeStore: UsageModeStore(defaults: defaults))
        model.choose(.standalone)
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
        guard case .delivered = await agent.inbox.add(title: "Call Anna") else { return XCTFail("the local inbox takes the item") }
        let sync = StandaloneSync(model: model, database: agent.database)
        try sync.add(mac("a"))
        try sync.add(mac("b"))
        XCTAssertEqual(sync.loops.deviceIDs, ["a", "b"])
        XCTAssertEqual(Set(agent.database.peers.all().map(\.nodeID)), ["node_00000000000000aa", "node_00000000000000bb"],
                       "a Mac paired with its node id lists before its first sync")
        let rows = sync.rows(thisDevice: "iPhone")
        XCTAssertEqual(rows.map(\.name), ["iPhone", "Mac a", "Mac b"])
        XCTAssertEqual(rows.map(\.status), ["Reachable", "Not synced yet", "Not synced yet"])

        await sync.remove(deviceID: "a")
        XCTAssertEqual(sync.loops.deviceIDs, ["b"])
        XCTAssertEqual(store.loadAll().devices, [mac("b")])
        XCTAssertEqual(agent.database.peers.all().map(\.nodeID), ["node_00000000000000bb"])
        XCTAssertEqual(sync.rows(thisDevice: "iPhone").map(\.id), [DeviceRow.thisDeviceID, "b"])
        let items = try await agent.inbox.items()
        XCTAssertEqual(items.map(\.title), ["Call Anna"], "data stays")
    }

    /// #696, S2 and S3: renaming the phone logs the name the other devices read, and clearing it logs the model name again.
    func testRenamingThePhoneLogsItsNameForTheOtherDevices() throws {
        let model = AppModel(store: MemoryCredentialStore(), resumeDefaults: defaults, modeStore: UsageModeStore(defaults: defaults))
        model.choose(.standalone)
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
        let sync = StandaloneSync(model: model, database: agent.database, deviceName: "iPhone 16 Pro")
        XCTAssertEqual(agent.chats.devices().map(\.name), ["iPhone 16 Pro"])
        sync.rename("Work phone")
        XCTAssertEqual(agent.chats.devices().map(\.name), ["Work phone"])
        sync.rename("iPhone 16 Pro")
        XCTAssertEqual(agent.chats.devices().map(\.name), ["iPhone 16 Pro"])
    }

    /// #668, decision 6: Remove of a Mac that cannot be reached keeps the request to forget the phone, in the credential store next to
    /// the pairings, and sends it when the Mac answers.
    func testRemovingAMacThatIsAwayKeepsTheRequestUntilItAnswers() async throws {
        let store = MemoryCredentialStore()
        let reachable = Flag()
        let model = AppModel(store: store, resumeDefaults: defaults, modeStore: UsageModeStore(defaults: defaults)) { _, token in
            guard reachable.value else { throw URLError(.cannotConnectToHost) }
            reachable.sent.append(token)
        }
        model.choose(.standalone)
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
        let sync = StandaloneSync(model: model, database: agent.database)
        try sync.add(mac("a"))

        await sync.remove(deviceID: "a")
        await model.forgets.settled()
        XCTAssertEqual(store.forgets.map(\.deviceID), ["a"], "the request waits while the Mac is away")
        XCTAssertEqual(store.loadAll().devices, [], "the pairing is gone at once")

        reachable.value = true
        sync.start()
        await model.forgets.settled()
        XCTAssertEqual(store.forgets, [])
        XCTAssertEqual(reachable.sent, [mac("a").token])
        sync.stop()
        model.forgets.stop()
    }

    /// #668: a Mac that revoked this phone (the user removed it there) is forgotten as by Remove, and the data stays.
    func testAMacThatRevokedThePhoneIsForgotten() async throws {
        let store = MemoryCredentialStore()
        let model = AppModel(store: store, resumeDefaults: defaults, modeStore: UsageModeStore(defaults: defaults))
        model.choose(.standalone)
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
        guard case .delivered = await agent.inbox.add(title: "Call Anna") else { return XCTFail("the local inbox takes the item") }
        let sync = StandaloneSync(model: model, database: agent.database)
        try sync.add(mac("a"))
        try sync.add(mac("b"))

        await sync.revoked(deviceID: "a")
        XCTAssertEqual(sync.loops.deviceIDs, ["b"])
        XCTAssertEqual(store.loadAll().devices, [mac("b")])
        XCTAssertEqual(agent.database.peers.all().map(\.nodeID), ["node_00000000000000bb"])
        let items = try await agent.inbox.items()
        XCTAssertEqual(items.map(\.title), ["Call Anna"], "data stays")
    }

    /// #666: a Mac is reachable while its last success is under 2 minutes old, then unreachable since that success.
    func testDeviceRowsShowReachableOrUnreachableSince() {
        let now = Date()
        let success = now.addingTimeInterval(-121)
        let records = [SyncPeerRecord(nodeID: "node_00000000000000aa", name: "Studio", kind: .mac, direction: .outbound, deviceID: "a", lastSuccess: now.addingTimeInterval(-30)),
                       SyncPeerRecord(nodeID: "node_00000000000000bb", name: "Mac b", kind: .mac, direction: .outbound, deviceID: "b", lastSuccess: success)]
        let rows = DeviceRow.rows(thisDevice: "iPhone", pairings: PairedDevices([mac("a"), mac("b")]), records: records, now: now)
        XCTAssertEqual(rows.map(\.name), ["iPhone", "Studio", "Mac b"])
        XCTAssertEqual(rows.map(\.trailing), ["This device", nil, nil])
        XCTAssertEqual(rows.map(\.symbol), ["iphone", "laptopcomputer", "laptopcomputer"])
        XCTAssertEqual(rows[1].status, "Reachable")
        XCTAssertEqual(rows[2].status, SyncPeerState.unreachable(since: success).label(now: now))
        XCTAssertTrue(rows[2].status?.hasPrefix("Unreachable since") == true)
    }

    /// #666, decision 7: the remote uses one Mac, the first or the one picked, and removing it moves on to the next.
    func testRemoteModeUsesThePickedMacAndMovesOnWhenItIsRemoved() throws {
        let store = MemoryCredentialStore(mac("a"))
        try store.save(mac("b"))
        try store.save(mac("a"))
        let model = AppModel(store: store, resumeDefaults: defaults, modeStore: UsageModeStore(defaults: defaults))
        XCTAssertEqual(model.phase, .paired(mac("a")))
        let rows = DeviceRow.remoteRows(thisDevice: "iPhone", pairings: model.pairings, currentReachable: true)
        XCTAssertEqual(rows.map(\.trailing), ["This device", "In use", nil])
        XCTAssertEqual(rows[1].status, "Reachable")

        model.use(deviceID: "b")
        XCTAssertEqual(model.phase, .paired(mac("b")))
        XCTAssertEqual(store.load(), mac("b"), "the pick is kept")

        model.forget(deviceID: "b")
        XCTAssertEqual(model.phase, .paired(mac("a")))
        model.forget(deviceID: "a")
        XCTAssertEqual(model.phase, .unpaired)
        XCTAssertTrue(store.loadAll().isEmpty)
    }

    /// #664: a Mac paired before node ids were exchanged gets its node id when a sync names it, and keeps it with the pairing.
    func testANodeIDLearnedFromASyncIsKeptWithThePairing() {
        let store = MemoryCredentialStore(device)
        let model = AppModel(store: store, resumeDefaults: defaults, modeStore: UsageModeStore(defaults: defaults))
        model.choose(.standalone)
        model.learnedNode("node_00000000000000aa", deviceID: "d")
        XCTAssertEqual(store.load()?.nodeID, "node_00000000000000aa")
        XCTAssertEqual(store.load()?.token, device.token, "the token stays")
        model.learnedNode("node_00000000000000bb", deviceID: "unknown")
        XCTAssertEqual(store.loadAll().devices.count, 1)
    }

    func testTheChoiceIsRememberedAcrossLaunches() {
        app().choose(.standalone)
        XCTAssertEqual(app().phase, .standalone)
    }

    /// S10: what the phone kept while it ran on its own is still there after it connects to a computer, and after it switches back.
    func testSwitchingModesKeepsTheLocalStores() async throws {
        let model = app()
        model.choose(.standalone)
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
        agent.setRouting(ModelRouting(chat: AgentConfig(provider: .anthropic, model: "claude-chat")))
        _ = agent.memory.write(title: "Anna", body: "Leads the Oslo team.")
        guard case .delivered = await agent.inbox.add(title: "Call Anna") else { return XCTFail("the local inbox takes the item") }

        model.choose(.remote)
        XCTAssertEqual(model.phase, .unpaired)
        model.choose(.standalone)
        XCTAssertEqual(model.phase, .standalone)

        let again = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
        XCTAssertEqual(again.routing.chat.model, "claude-chat")
        let found = try await again.memory.search("anna")
        XCTAssertTrue(found.contains("Anna"))
        let items = try await again.inbox.items()
        XCTAssertEqual(items.map(\.title), ["Call Anna"])
    }

    func testTheChatNeedsAKeyAndAModelBeforeItAnswers() throws {
        let keys = MemoryAgentKeyStore()
        let agent = StandaloneAgentModel(keys: keys, settings: StandaloneSettings(defaults: defaults), directory: directory)
        XCTAssertFalse(agent.canChat)
        try keys.setKey("sk-ant", for: .anthropic)
        agent.setRouting(ModelRouting(chat: AgentConfig(provider: .anthropic, model: "claude-chat")))
        XCTAssertTrue(agent.canChat)
        agent.setRouting(ModelRouting(chat: AgentConfig(provider: .compatible, model: "m")))
        try keys.setKey("sk-gw", for: .compatible)
        XCTAssertFalse(agent.canChat, "a compatible endpoint needs a base URL")
    }

    func testTheAnswersToAboutYouBecomeMemoryPages() async throws {
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
        let saved = agent.saveAboutYou([.days: AboutYouAnswer(picks: ["Meetings and email"]), .hours: AboutYouAnswer()])
        XCTAssertEqual(saved, 1)
        let found = try await agent.memory.search("meetings")
        XCTAssertFalse(found.hasPrefix("Nothing"))
    }
}

private final class Flag: @unchecked Sendable { // touched from the forget closure and the test, one at a time
    var value = false
    var sent: [String] = []
}
