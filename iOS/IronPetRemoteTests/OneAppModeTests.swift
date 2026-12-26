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
        let live = MacLiveScreens(pairing: pairing, model: model, network: phone.sync.health, sync: phone.sync, database: agent.database, node: { nil })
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

// MARK: Actions with the Mac away (#938)

extension OneAppModeTests {
    private func agentModel() -> StandaloneAgentModel {
        StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
    }

    /// S1 and S2: forgetting and pinning a fact on a phone that shows its own copy writes to the phone's database and sends nothing.
    func testForgettingAndPinningAFactWithTheMacAwayWritesLocally() async throws {
        server.stop()
        let agent = agentModel()
        let id = agent.memory.write(title: "Anna", body: "Leads the Oslo team.\nLikes tea.")
        let memory = MemoryModel(client: IronPetClient(endpoint: pairing.endpoint, token: pairing.token), events: NoEvents(), onUnauthorized: {})
        memory.local = LocalMemorySource(memory: agent.memory)
        memory.localOnly = true
        await memory.reload()
        await memory.loadPage(id)
        let facts = try XCTUnwrap(memory.pages[id]?.facts)
        XCTAssertEqual(facts.map(\.text), ["Leads the Oslo team.", "Likes tea."])

        await memory.pin(facts[0], on: id)
        XCTAssertEqual(memory.pages[id]?.facts.map(\.pinned), [true, false])
        await memory.forget(facts[1], on: id)
        XCTAssertEqual(memory.pages[id]?.facts.map(\.text), ["Leads the Oslo team."], "the fact is gone at once")
        XCTAssertNil(memory.lastError)
        XCTAssertEqual(try agent.memory.pages().first?.facts, ["Leads the Oslo team."])
        XCTAssertTrue(server.requests.isEmpty, "nothing reached the Mac")
    }

    /// S3: an automation action or a dashboard decision or tap on the phone's copy says it needs the Mac and changes nothing.
    func testAutomationAndDashboardActionsWithTheMacAwaySayTheyNeedTheMac() async throws {
        server.stop()
        let agent = agentModel()
        let client = IronPetClient(endpoint: pairing.endpoint, token: pairing.token)

        let automations = AutomationsModel(client: client, events: NoEvents(), onUnauthorized: {})
        automations.local = LocalAutomations(database: agent.database)
        automations.localOnly = true
        await automations.reload()
        automations.needsMac()
        XCTAssertEqual(automations.notice, NeedsMac.message)

        let dashboards = DashboardsModel(client: client, events: NoEvents(), onUnauthorized: {})
        dashboards.local = LocalDashboards(database: agent.database)
        dashboards.localOnly = true
        await dashboards.reload()
        let dashboard = RemoteDashboard(id: "d", title: "T", icon: "star", color: "blue")
        await dashboards.approve(dashboard)
        XCTAssertEqual(dashboards.decisionNotice, NeedsMac.message)
        await dashboards.deny(dashboard)
        XCTAssertEqual(dashboards.decisionNotice, NeedsMac.message)
        let sent = await dashboards.setAppearance(dashboard, title: "New", icon: "bolt")
        XCTAssertFalse(sent, "with the Mac away the rename is not sent")
        XCTAssertEqual(dashboards.decisionNotice, NeedsMac.message)

        let view = DashboardViewModel(id: "d", client: client, events: NoEvents(), onUnauthorized: {})
        view.local = LocalDashboards(database: agent.database)
        view.localOnly = true
        await view.reload()
        await view.tap("handler")
        XCTAssertEqual(view.notice, NeedsMac.message)
        XCTAssertNil(view.lastError)
        XCTAssertTrue(server.requests.isEmpty, "nothing reached the Mac")
    }

    /// The phone sends the rename and replaces the row with the Mac's answer.
    func testRenamingADashboardReplacesTheRow() async throws {
        server.dashboardList = [RemoteDashboard(id: "d", title: "T", icon: "star", color: "blue")]
        let client = IronPetClient(endpoint: pairing.endpoint, token: pairing.token)
        let dashboards = DashboardsModel(client: client, events: NoEvents(), onUnauthorized: {})
        await dashboards.reload()
        let row = try XCTUnwrap(dashboards.dashboards.first)
        let ok = await dashboards.setAppearance(row, title: "Projects", icon: "hammer")
        XCTAssertTrue(ok)
        XCTAssertEqual(dashboards.dashboards.first?.title, "Projects")
        XCTAssertEqual(dashboards.dashboards.first?.icon, "hammer")
        let sent = try XCTUnwrap(server.requests.last { $0.method == "PATCH" })
        XCTAssertEqual(sent.json["title"] as? String, "Projects")
    }

    /// S4: a message typed to a Mac session while the Mac is away waits in a file. A new `SessionChats` stands for the relaunch: it finds the
    /// message waiting, and a second chat for another session of the same Mac does not see it.
    func testAMessageToAMacSessionWaitsInAFileAndSurvivesARelaunch() async throws {
        let outboxes = OutboxFiles()
        let label = RemoteDeviceLabel(name: "Mac", symbol: SharedSymbols.sourceMac)
        let dead = ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:9")!)
        let away = PairedDevice(endpoint: dead, token: server.token, deviceID: server.deviceID, nodeID: server.macNodeID, name: server.macName)

        let first = SessionChats()
        first.makeOutbox = outboxes.make
        let chat = first.model(session: "s1", pairing: away, agentID: nil, device: label)
        chat.draft = "hello while away"
        await chat.send()
        XCTAssertTrue(chat.hasUnsentMessages)
        XCTAssertEqual(outboxes.store(for: "session:s1").load().map(\.text), ["hello while away"], "the message is saved on disk")
        chat.stop()

        let relaunched = SessionChats()
        relaunched.makeOutbox = outboxes.make
        let again = relaunched.model(session: "s1", pairing: away, agentID: nil, device: label)
        XCTAssertTrue(again.hasUnsentMessages, "the message came back as waiting")
        XCTAssertEqual(again.outbox.map(\.text), ["hello while away"])
        let other = relaunched.model(session: "s2", pairing: away, agentID: nil, device: label)
        XCTAssertFalse(other.hasUnsentMessages, "another session has its own outbox")

        // The Mac answers: the same chat, now with the live address, sends the saved message once.
        let live = SessionChats()
        live.makeOutbox = outboxes.make
        let sent = live.model(session: "s1", pairing: pairing, agentID: nil, device: label)
        sent.start()
        defer { sent.stop() }
        try await waitUntil { !sent.hasUnsentMessages }
        let posts = server.requests.filter { $0.method == "POST" && $0.path == "\(APIPath.chatThreads)/s1/messages" }
        XCTAssertEqual(posts.count, 1, "the message went once")
        XCTAssertTrue(String(decoding: posts[0].body, as: UTF8.self).contains("hello while away"))
        XCTAssertTrue(outboxes.store(for: "session:s1").load().isEmpty)
    }
}

extension OneAppModeTests {
    /// S4 of #938, after a relaunch: a message waiting in the file of a session is sent when the Mac answers, with no one opening the
    /// session. The files of a Mac that is no longer paired are deleted instead.
    func testAWaitingSessionMessageIsSentAtLaunchWithoutOpeningTheSession() async throws {
        let folder = directory.appendingPathComponent("outboxes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func record(_ text: String) -> OutboxRecord {
            OutboxRecord(id: UUID(), text: text, date: Date(), queuedAt: Date(), replyItemID: nil, replySelection: nil, failure: nil)
        }
        FileOutboxStore.forToken(server.token, scope: "session:x", pruning: false, in: folder).save([record("typed before the relaunch")])
        FileOutboxStore.forToken("gone-mac-token", scope: "session:y", pruning: false, in: folder).save([record("for a removed Mac")])
        FileOutboxStore.forToken("gone-mac-token", pruning: false, in: folder).save([record("main chat of a removed Mac")])
        XCTAssertEqual(FileOutboxStore.waitingScopes(token: server.token, in: folder), ["session:x"])

        // A new app: a new SessionChats over the same folder. The Mac answers, and nobody opens the session.
        let launched = SessionChats()
        launched.makeOutbox = { pairing, scope in FileOutboxStore.forToken(pairing.token, scope: scope, pruning: false, in: folder) }
        launched.waitingScopes = { FileOutboxStore.waitingScopes(token: $0.token, in: folder) }
        launched.pruneOutboxes = { FileOutboxStore.prune(keepingTokens: $0.map(\.token), in: folder) }
        launched.sendWaiting(pairings: [pairing], agentID: { _ in nil }, device: { _ in RemoteDeviceLabel(name: "Mac", symbol: SharedSymbols.sourceMac) })

        try await waitUntil { launched.isKept("x") == false }
        let posts = server.requests.filter { $0.method == "POST" && $0.path == "\(APIPath.chatThreads)/x/messages" }
        XCTAssertEqual(posts.count, 1, "exactly one send, to session x")
        XCTAssertTrue(String(decoding: posts[0].body, as: UTF8.self).contains("typed before the relaunch"))
        XCTAssertTrue(FileOutboxStore.waitingScopes(token: server.token, in: folder).isEmpty, "the file is empty once it went")
        XCTAssertTrue(FileOutboxStore.forToken("gone-mac-token", scope: "session:y", pruning: false, in: folder).load().isEmpty, "a gone pairing's file is pruned")
        XCTAssertTrue(FileOutboxStore.forToken("gone-mac-token", pruning: false, in: folder).load().isEmpty)

        // Calling it again while nothing waits starts nothing.
        launched.sendWaiting(pairings: [pairing], agentID: { _ in nil }, device: { _ in RemoteDeviceLabel(name: "Mac", symbol: SharedSymbols.sourceMac) })
        XCTAssertFalse(launched.isKept("x"))
        XCTAssertEqual(server.requests.filter { $0.method == "POST" && $0.path == "\(APIPath.chatThreads)/x/messages" }.count, 1)
    }
}

/// One memory outbox per scope, so two `SessionChats` can share them as the file would between launches.
@MainActor
private final class OutboxFiles {
    private var stores: [String: MemoryOutboxStore] = [:]
    func store(for scope: String?) -> MemoryOutboxStore {
        let key = scope ?? ""
        if let store = stores[key] { return store }
        let store = MemoryOutboxStore()
        stores[key] = store
        return store
    }
    var make: (PairedDevice, String?) -> any OutboxStoring { { [self] _, scope in store(for: scope) } }
}
