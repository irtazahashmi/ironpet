import IronPetKit
import XCTest
@testable import IronPetRemote

/// #927: on the standalone path, the syncs with the paired Macs drive the strip and the last-sync time, and the Chats list can
/// start a chat on a Mac and open the Mac's own chat. Run against the mock Mac, which serves the sync and chat routes.
@MainActor
final class StandaloneMacChatTests: XCTestCase {
    private var server: MockIronPetServer!
    private var defaults: UserDefaults!
    private var directory: URL!

    override func setUpWithError() throws {
        server = MockIronPetServer()
        try server.start()
        let name = "standalone-mac-chat-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: name)
        defaults.removePersistentDomain(forName: name)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    }

    override func tearDownWithError() throws {
        server.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    private var pairing: PairedDevice {
        PairedDevice(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token, deviceID: server.deviceID,
                     nodeID: server.macNodeID, name: server.macName)
    }

    private func phone() -> (agent: StandaloneAgentModel, model: AppModel) {
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
        return (agent, AppModel(store: MemoryCredentialStore(pairing), resumeDefaults: defaults))
    }

    private func waitUntil(_ timeout: Double = 20, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: Strip and last sync

    /// A Mac that answers its sync gives the tabs the time of the sync and no strip.
    func testASyncThatWorksShowsTheTimeAndNoStrip() async throws {
        let (agent, model) = phone()
        let sync = StandaloneSync(model: model, database: agent.database)
        sync.start()
        defer { sync.stop() }
        try await waitUntil { sync.health.lastSync != nil }
        XCTAssertNil(sync.health.failingSince)
        XCTAssertFalse(sync.health.stripVisible)
        XCTAssertEqual(sync.health.updatedText(), "Updated just now")
        XCTAssertTrue(sync.isReachable(deviceID: server.deviceID))
    }

    /// S1 of #927: the app opens with the Mac away. The strip shows after its delay, with the time of the last sync that an earlier
    /// launch kept in `sync_peers`.
    func testAnUnreachableMacShowsTheStripWithTheLastSyncOfBefore() async throws {
        let (agent, model) = phone()
        let hourAgo = Date().addingTimeInterval(-3600)
        try agent.database.peers.recordSuccess(try XCTUnwrap(pairing.peerRecord), at: hourAgo)
        server.stop()

        let sync = StandaloneSync(model: model, database: agent.database)
        XCTAssertEqual(sync.health.lastSync.map { Int($0.timeIntervalSince1970) }, Int(hourAgo.timeIntervalSince1970), "a launch starts from the saved time")
        XCTAssertEqual(sync.health.updatedText(), "Updated 1 h ago")
        XCTAssertFalse(sync.health.stripVisible, "nothing failed yet")

        sync.health.stripDelay = .milliseconds(20)
        sync.start()
        defer { sync.stop() }
        try await waitUntil { sync.health.stripVisible }
        XCTAssertFalse(sync.isReachable(deviceID: server.deviceID))
        XCTAssertEqual(sync.health.updatedText(), "Updated 1 h ago", "a failed run does not move the time")
    }

    /// S3 of #927: the Mac comes back, the next run works, and the strip goes.
    func testTheStripGoesWhenTheMacAnswersAgain() {
        let health = NetworkHealth(stripDelay: .milliseconds(1))
        health.reportSync(lastSuccess: nil, reachable: false)
        XCTAssertNotNil(health.failingSince)
        health.reportSync(lastSuccess: Date(), reachable: true)
        XCTAssertNil(health.failingSince)
        XCTAssertFalse(health.stripVisible)
        XCTAssertNotNil(health.lastSync)
        health.reportSync(lastSuccess: nil, reachable: nil)
        XCTAssertNil(health.failingSince, "no run yet changes nothing")
    }

    /// A leaving Mac that cannot be reached does not show the strip: the strip is for the server, the one computer the phone is paired with.
    func testALeavingMacThatIsAwayKeepsTheStripAway() async throws {
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
        let away = PairedDevice(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:9")!), token: "ipt_away", deviceID: "away",
                                nodeID: "node_00000000000000aa", name: "Away Mac")
        let store = MemoryCredentialStore(away)
        try store.save(pairing)
        let model = AppModel(store: store, resumeDefaults: defaults)
        XCTAssertEqual(model.leaving.map(\.deviceID), ["away"])
        let sync = StandaloneSync(model: model, database: agent.database)
        sync.health.stripDelay = .milliseconds(10)
        sync.start()
        defer { sync.stop() }
        try await waitUntil { !sync.isReachable(deviceID: "away") && sync.isReachable(deviceID: server.deviceID) && sync.health.lastSync != nil }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(sync.health.failingSince)
        XCTAssertFalse(sync.health.stripVisible)
    }

    /// Removing the last Mac that failed takes the strip with it, and closes the Mac chat that was open on it.
    func testRemovingTheMacClearsTheStripAndItsOpenChat() async throws {
        let (agent, model) = phone()
        server.stop()
        let sync = StandaloneSync(model: model, database: agent.database)
        sync.health.stripDelay = .milliseconds(10)
        sync.start()
        try await waitUntil { sync.health.stripVisible }
        sync.macChats.show(MacChatTarget(pairing: pairing, agentID: nil))
        await sync.remove(deviceID: server.deviceID)
        XCTAssertFalse(sync.health.stripVisible)
        XCTAssertNil(sync.health.failingSince)
        XCTAssertNil(sync.macChats.open)
        sync.stop()
    }

    // MARK: Chats on a Mac

    private func mac(reachable: Bool = true, agents: [NewChatPlan.Agent] = []) -> MacChats.Mac {
        MacChats.Mac(pairing: pairing, reachable: reachable, agents: agents)
    }

    /// A Mac that answers offers its own chat, a Mac that runs several agents offers each, and the phone's agent follows when it is on.
    func testTheChoicesAreTheMacsChatTheMacsAgentsAndThePhone() {
        let own = MacChats.choices(macs: [mac()], phoneAgentOn: true, phoneName: "iPhone", macChatName: "Ghost")
        XCTAssertEqual(own.map(\.option.target), [.macDefault, .phone])
        XCTAssertEqual(own.map(\.mac?.deviceID), [server.deviceID, nil])
        XCTAssertEqual(own.map(\.option.deviceName), [server.macName, "iPhone"])

        let several = MacChats.choices(macs: [mac(agents: [.init(id: "a1", name: "Scout"), .init(id: "a2", name: "Ghost")])],
                                       phoneAgentOn: false, phoneName: "iPhone", macChatName: "Ghost")
        XCTAssertEqual(several.map(\.option.target), [.macAgent("a1"), .macAgent("a2")])
        XCTAssertEqual(Set(several.map(\.id)).count, 2, "each choice has its own id")

        XCTAssertEqual(MacChats.choices(macs: [mac(reachable: false)], phoneAgentOn: true, phoneName: "iPhone", macChatName: "Ghost")
            .map(\.option.target), [.phone], "a Mac that does not answer offers nothing")
        XCTAssertEqual(MacChats.choices(macs: [mac(reachable: false)], phoneAgentOn: false, phoneName: "iPhone", macChatName: "Ghost").count, 0)
    }

    /// A Mac with one agent, or with no agent list, offers its own chat only. One with several offers them.
    func testTheAgentsOfAMacCountOnlyWhenThereAreSeveral() async {
        let chats = MacChats()
        chats.makeClient = { [server] pairing in IronPetClient(endpoint: pairing.endpoint, token: server!.token) }

        server.agentRecords = nil
        let none = await chats.agents(of: pairing)
        XCTAssertEqual(none, [], "a Mac from before several agents answers 404")

        server.agentRecords = [RemoteAgentRecord(id: "agent_default", name: "Ghost")]
        let one = await chats.agents(of: pairing)
        XCTAssertEqual(one, [])

        server.agentRecords = [RemoteAgentRecord(id: "agent_default", name: "Ghost"), RemoteAgentRecord(id: "a2", number: 2, name: "Scout"),
                               RemoteAgentRecord(id: "a3", number: 3, name: "Off", enabled: false), RemoteAgentRecord(id: "p", name: "Phone", deviceID: "iphone")]
        let several = await chats.agents(of: pairing)
        XCTAssertEqual(several.map(\.id), ["agent_default", "a2"], "a disabled agent and one that runs on a phone are not offered")
    }

    /// S4 of #927: a new chat on the Mac asks the Mac for it and then shows the Mac's chat. A Mac that refuses leaves the screen as it was.
    func testANewChatOnTheMacStartsItThereAndOpensIt() async {
        let chats = MacChats()
        let target = MacChatTarget(pairing: pairing, agentID: nil)
        XCTAssertNil(chats.open)

        let started = await chats.startNew(target)
        XCTAssertTrue(started)
        XCTAssertEqual(chats.open, target)
        XCTAssertTrue(server.requests.contains { $0.method == "POST" && $0.path == APIPath.chatNew }, "the Mac was told to start a new chat")

        chats.close()
        XCTAssertNil(chats.open)

        server.openConflict = "a turn is running"
        let refused = await chats.startNew(target)
        XCTAssertFalse(refused)
        XCTAssertNil(chats.open)
    }

    /// The Mac's own chat opens without asking the Mac for a new one, and is the same chat model while it stays open.
    func testTheMacsOwnChatOpensAsItIsAndKeepsItsModel() {
        let chats = MacChats()
        let target = MacChatTarget(pairing: pairing, agentID: nil)
        chats.show(target)
        XCTAssertEqual(chats.open, target)
        XCTAssertFalse(server.requests.contains { $0.path == APIPath.chatNew })

        let sessions = SessionChats()
        let label = RemoteDeviceLabel(name: "Mock Mac", symbol: "desktopcomputer")
        sessions.makeDefaultModel = { [server] pairing, agentID in
            let client = IronPetClient(endpoint: pairing.endpoint, token: server!.token)
            return ChatModel(client: client, events: NoEvents(), agentId: agentID, onUnauthorized: {})
        }
        let first = sessions.model(pairing: pairing, agentID: nil, device: label)
        XCTAssertTrue(first === sessions.model(pairing: pairing, agentID: nil, device: label))
        XCTAssertFalse(first === sessions.model(pairing: pairing, agentID: "a2", device: label), "an agent has its own chat")
        XCTAssertTrue(sessions.isKept(target.key))
        sessions.release(session: target.key)
        XCTAssertFalse(sessions.isKept(target.key), "nothing waits to be sent, so leaving the chat ends it")
    }
}
