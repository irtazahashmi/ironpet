import IronPetKit
import XCTest
@testable import IronPetRemote

/// #927: the app has one mode. A paired phone and an unpaired one show the same tabs, which read the phone's data, and only the demo keeps
/// the live-read tabs of a sample Mac.
@MainActor
final class OneAppModeTests: XCTestCase {
    private var server: MockIronPetServer!
    private var defaults: UserDefaults!
    private var directory: URL!

    override func setUpWithError() throws {
        server = MockIronPetServer()
        try server.start()
        let name = "one-app-mode-\(UUID().uuidString)"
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

    private func waitUntil(_ timeout: Double = 20, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("timed out waiting") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The root view builds `AppTabs` for an unpaired and for a paired phone, and `DemoTabs` for the demo only. `RootView.body` switches on
    /// this function, so a phase that picked the live-read tabs would fail here first.
    func testOnlyTheDemoGetsTheLiveReadTabs() {
        XCTAssertEqual(RootView.tabs(for: .unpaired), .app)
        XCTAssertEqual(RootView.tabs(for: .paired(pairing)), .app)
        XCTAssertEqual(RootView.tabs(for: .demo), .demo)
    }

    /// S5 of #927: a last tab that no longer exists falls back to Pet. Agents goes when the Mac stops tracking agents.
    func testALastTabThatNoLongerExistsFallsBackToAValidTab() {
        XCTAssertEqual(AppTab.resolved(.agents, tracksAgents: false), .pet)
        XCTAssertEqual(AppTab.resolved(.agents, tracksAgents: true), .agents)
        for tab in [AppTab.pet, .chat, .tasks, .more] { XCTAssertEqual(AppTab.resolved(tab, tracksAgents: false), tab) }
    }

    /// S5 of #927: a phone upgraded from remote mode has a message waiting in the outbox file of its pairing. The Mac's chat of the new
    /// tabs reads that file and sends the message once the Mac answers, so nothing the person typed is lost.
    func testAMessageWaitingInTheOldOutboxIsSentToTheMacAfterTheUpgrade() async throws {
        let store = FileOutboxStore.forToken(server.token)
        store.save([OutboxRecord(id: UUID(), text: "typed before the update", date: Date(), queuedAt: Date(), replyItemID: nil, replySelection: nil, failure: nil)])
        defer { store.save([]) }

        let sessions = SessionChats()
        let target = MacChatTarget(pairing: pairing, agentID: nil)
        let chat = sessions.model(pairing: pairing, agentID: nil, device: RemoteDeviceLabel(name: server.macName, symbol: SharedSymbols.sourceMac))
        XCTAssertTrue(chat.hasUnsentMessages, "the record of the old outbox came back as a waiting message")

        chat.start()
        defer { chat.stop() }
        try await waitUntil { !chat.hasUnsentMessages }
        let sent = server.requests.filter { $0.method == "POST" && $0.path == APIPath.chatSend }
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(String(decoding: sent[0].body, as: UTF8.self).contains("typed before the update"))
        XCTAssertTrue(store.load().isEmpty, "a message that went is not kept in the file")

        sessions.release(session: target.key)
        XCTAssertFalse(sessions.isKept(target.key), "nothing waits, so the chat ends")
    }

    /// S1 and S2 of #927 for a paired phone that is relaunched with the Mac away: Inbox, Memory, Automations and Dashboards read the
    /// phone's copy and never ask a Mac, so no read fails and the tabs show no full-page error. The strip is the sync's.
    func testThePairedPhoneReadsItsCopyWithTheMacAway() async throws {
        server.stop()
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
        _ = agent.memory.write(title: "Anna", body: "Leads the Oslo team.")
        guard case .delivered = await agent.inbox.add(title: "Call Anna") else { return XCTFail("the local inbox takes the item") }
        let client = IronPetClient(endpoint: pairing.endpoint, token: pairing.token)

        let inbox = InboxModel(client: client, events: NoEvents(), onUnauthorized: {})
        inbox.local = LocalInboxSource(inbox: agent.inbox, database: agent.database)
        inbox.localOnly = true
        await inbox.reload()
        XCTAssertEqual(inbox.items.map(\.title), ["Call Anna"])
        XCTAssertNil(inbox.lastError, "the read did not ask the Mac")

        let memory = MemoryModel(client: client, events: NoEvents(), onUnauthorized: {})
        memory.local = LocalMemorySource(memory: agent.memory)
        memory.localOnly = true
        await memory.reload()
        XCTAssertEqual(memory.list?.pages.map(\.name), ["Anna"])
        XCTAssertNil(memory.lastError)

        let automations = AutomationsModel(client: client, events: NoEvents(), onUnauthorized: {})
        automations.local = LocalAutomations(database: agent.database)
        automations.localOnly = true
        await automations.reload()
        XCTAssertTrue(automations.showsLocal)
        XCTAssertNil(automations.lastError)

        let dashboards = DashboardsModel(client: client, events: NoEvents(), onUnauthorized: {})
        dashboards.local = LocalDashboards(database: agent.database)
        dashboards.localOnly = true
        await dashboards.reload()
        XCTAssertTrue(dashboards.showsLocal)
        XCTAssertTrue(dashboards.loaded)
        XCTAssertNil(dashboards.lastError)
        XCTAssertTrue(server.requests.isEmpty, "nothing reached the Mac")
    }

    /// A phone paired with a Mac has the Mac's own chat open when it launches, and a phone with no Mac does not.
    func testTheMacsOwnChatIsTheDefaultChatOfAPairedPhone() {
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
        let model = AppModel(store: MemoryCredentialStore(pairing), resumeDefaults: defaults)
        let phone = PhoneCore(model: model, agent: agent)
        AppTabs.openDefaultMacChat(phone: phone, pairing: pairing)
        XCTAssertEqual(phone.sync.macChats.open, MacChatTarget(pairing: pairing, agentID: nil))

        let bare = PhoneCore(model: AppModel(store: MemoryCredentialStore(), resumeDefaults: defaults),
                             agent: StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory.appendingPathComponent("bare")))
        AppTabs.openDefaultMacChat(phone: bare, pairing: nil)
        XCTAssertNil(bare.sync.macChats.open)
    }

    /// Voice from the Pet tab or the Action button before the Chat tab has appeared lands in the Mac's chat: `prepareMacChat` wires it at launch.
    func testTheVoiceModelIsWiredToTheMacChatBeforeTheChatTabAppears() {
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
        let model = AppModel(store: MemoryCredentialStore(pairing), resumeDefaults: defaults)
        let phone = PhoneCore(model: model, agent: agent)
        let live = MacLiveScreens(pairing: pairing, model: model, network: phone.sync.health, sync: phone.sync)
        // The voice model is shared with the Action button, so an earlier test may have wired it.
        var sent = 0
        var transcribed = 0
        live.voice.onSend = { _ in sent += 1 }
        live.voice.onTranscript = { _, _ in transcribed += 1 }
        let chat = AppTabs.prepareMacChat(phone: phone, live: live)
        live.voice.onSend(.text(id: "v1", text: "hi"))
        live.voice.onTranscript("hi", .draft)
        XCTAssertEqual(sent, 0, "a spoken message goes to the chat, not to the earlier handler")
        XCTAssertEqual(transcribed, 0)
        let key = MacChatTarget(pairing: pairing, agentID: nil).key
        XCTAssertTrue(phone.agent.sessionChats.isKept(key), "the chat is the one the Chat tab shows later")
        _ = chat
    }

    /// A phone paired with two Macs: opening the chat of one Mac must not delete the outbox file of the other.
    func testOpeningOneMacsChatKeepsTheOutboxOfAnotherMac() {
        let other = FileOutboxStore.forToken("other-mac-token", pruning: false)
        other.save([OutboxRecord(id: UUID(), text: "for the other Mac", date: Date(), queuedAt: Date(), replyItemID: nil, replySelection: nil, failure: nil)])
        defer { other.save([]) }
        let sessions = SessionChats()
        _ = sessions.model(pairing: pairing, agentID: nil, device: RemoteDeviceLabel(name: server.macName, symbol: SharedSymbols.sourceMac))
        XCTAssertEqual(FileOutboxStore.forToken("other-mac-token", pruning: false).load().map(\.text), ["for the other Mac"])
    }

    /// A Mac that answers 401 to its chat has removed this phone: the chat tells the sessions, which forget that pairing.
    func testA401OnTheMacChatForgetsThatPairing() {
        let sessions = SessionChats()
        var revoked: [String] = []
        sessions.onUnauthorized = { revoked.append($0.deviceID) }
        let chat = sessions.model(pairing: pairing, agentID: nil, device: RemoteDeviceLabel(name: "Mac", symbol: SharedSymbols.sourceMac))
        chat.onUnauthorized()
        XCTAssertEqual(revoked, [pairing.deviceID])
    }
}
