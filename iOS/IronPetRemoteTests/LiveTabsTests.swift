import IronPetKit
import XCTest
@testable import IronPetRemote

/// #1401: the tabs of a paired phone read the server through the client of `MacLiveScreens`. The phone's database is read when the server
/// does not answer and while edits wait in the queue.
@MainActor
final class LiveTabsTests: XCTestCase {
    private var server: MockIronPetServer!
    private var directory: URL!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        server = MockIronPetServer()
        try server.start()
        let name = "live-tabs-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: name)
        defaults.removePersistentDomain(forName: name)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
    }

    override func tearDownWithError() throws {
        server.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    private func pairing(reachable: Bool) -> PairedDevice {
        let base = reachable ? server.baseURL : URL(string: "http://127.0.0.1:9")!
        return PairedDevice(endpoint: ServerEndpoint(baseURL: base), token: server.token, deviceID: server.deviceID, nodeID: server.macNodeID, name: server.macName)
    }

    /// The phone and the tab models, built the way `AppTabs` builds them.
    private func tabs(reachable: Bool = true) -> (PairedTabModels, PhoneCore, StandaloneAgentModel) {
        let pairing = pairing(reachable: reachable)
        let agent = StandaloneAgentModel(settings: StandaloneSettings(defaults: defaults), directory: directory)
        let model = AppModel(store: MemoryCredentialStore(pairing), resumeDefaults: defaults)
        let phone = PhoneCore(model: model, agent: agent)
        phone.sync.queue.use(pairing: StandaloneSync.key(pairing))
        return (PairedTabModels(model: model, phone: phone, pairing: pairing), phone, agent)
    }

    private func hit(_ path: String) -> Bool { server.requests.contains { $0.path.hasPrefix(path) } }

    // MARK: S1

    /// S1: each tab model reads its route on the server. The cache is empty, so what shows came from the server.
    func testEveryTabReadsTheServer() async throws {
        let (tabs, _, _) = tabs()
        await tabs.inbox.reload()
        XCTAssertEqual(Set(tabs.inbox.items.map(\.id)), ["s-1", "s-2"])
        await tabs.memory.reload()
        XCTAssertFalse(tabs.memory.list?.pages.isEmpty ?? true)
        await tabs.automations.reload()
        XCTAssertFalse(tabs.automations.showsLocal)
        XCTAssertFalse(tabs.automations.automations.isEmpty)
        await tabs.dashboards.reload()
        XCTAssertFalse(tabs.dashboards.showsLocal)
        await tabs.agents.reload()
        XCTAssertFalse(tabs.agents.agents.isEmpty)
        await tabs.alerts.reload()
        XCTAssertFalse(tabs.alerts.showsLocal)
        await tabs.today.reload()
        XCTAssertFalse(tabs.today.showsLocal)
        await tabs.live.pet.reload()
        XCTAssertNotNil(tabs.live.pet.pet)
        XCTAssertFalse(tabs.live.pet.showsLocal)
        for path in [APIPath.suggestions, APIPath.memory, APIPath.automations, "/v1/dashboards", "/v1/agents", "/v1/alerts", APIPath.today, APIPath.pet] {
            XCTAssertTrue(hit(path), "no request for \(path)")
        }
    }

    // MARK: S2

    /// S2: a phone that pulled once shows its cache for Inbox, Memory and Automations when the server does not answer.
    func testInboxMemoryAndAutomationsShowTheCacheWhenTheServerDoesNotAnswer() async throws {
        let (tabs, _, agent) = tabs(reachable: false)
        try await agent.inbox.deliver(QueuedInboxItem(id: "i1", title: "Call Anna"))
        _ = agent.memory.write(title: "Anna", body: "Leads the Oslo team.")
        await tabs.inbox.refresh()
        XCTAssertEqual(tabs.inbox.items.map(\.title), ["Call Anna"])
        XCTAssertTrue(tabs.inbox.couldNotReach)
        XCTAssertFalse(tabs.inbox.showsLoadError, "the cache is shown, not the full-page error")
        await tabs.memory.refresh()
        XCTAssertFalse(tabs.memory.showsLoadError)
        XCTAssertEqual(tabs.memory.list?.pages.map(\.name), ["Anna"])
        await tabs.automations.reload()
        XCTAssertTrue(tabs.automations.showsLocal)
        XCTAssertTrue(tabs.automations.loaded)
    }

    // MARK: S3

    /// S3: with no connection, a task added, a task completed and a note added all show at once, survive a relaunch, and each reaches the
    /// server once when it answers.
    func testEditsMadeOfflineShowAtOnceSurviveARelaunchAndReachTheServerOnce() async throws {
        let (tabs, phone, agent) = tabs(reachable: false)
        try await agent.inbox.deliver(QueuedInboxItem(id: "i1", title: "Call Anna"))
        let page = agent.memory.write(title: "Anna", body: "Leads the Oslo team.")
        await tabs.inbox.reload()
        await tabs.memory.reload()

        let added = await tabs.inbox.save(InboxForm(title: "Buy milk"), editing: nil)
        XCTAssertNil(added)
        let call = try XCTUnwrap(tabs.inbox.items.first { $0.title == "Call Anna" })
        await tabs.inbox.done(call)
        let noted = await tabs.memory.addNote("Likes tea.", page: page, title: "")
        XCTAssertNil(noted)

        XCTAssertEqual(tabs.inbox.items.map(\.title), ["Buy milk"], "the new task shows and the done one is gone")
        XCTAssertEqual(Set(tabs.memory.pages[page]?.facts.map(\.text) ?? []), ["Leads the Oslo team.", "Likes tea."])
        XCTAssertEqual(phone.sync.queue.count, 3)
        XCTAssertEqual(ServerStatus.line(lastPulled: nil, offline: true, waiting: phone.sync.queue.count), "Offline, 3 changes waiting")

        // A relaunch reads the same file.
        let relaunched = PhoneEditQueue(url: PhoneEditQueue.fileURL(in: directory), pairing: StandaloneSync.key(pairing(reachable: false)))
        XCTAssertEqual(relaunched.count, 3)

        // The server answers: each edit goes once and the queue is empty.
        server.suggestions = []
        let live = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        _ = try await PhoneSync.run(database: agent.database, client: live, queue: phone.sync.queue, edits: phone.sync.edits)
        XCTAssertEqual(phone.sync.queue.count, 0)
        XCTAssertEqual(server.suggestions.filter { $0.title == "Buy milk" }.count, 1)
    }

    // MARK: S4

    /// S4: with an edit waiting in the queue and a server that answers, the Inbox reads the cache, so the edit shows. Once the queue drains,
    /// the list comes from the server with the edit in it.
    func testTheInboxShowsWaitingEditsFromTheCacheUntilTheQueueDrains() async throws {
        let (tabs, phone, agent) = tabs()
        _ = try phone.sync.edits.addTask(InboxForm(title: "Buy milk"))
        XCTAssertEqual(phone.sync.queue.count, 1)
        let before = server.count("GET \(APIPath.suggestions)")
        await tabs.inbox.reload()
        XCTAssertEqual(tabs.inbox.items.map(\.title), ["Buy milk"], "the cache, with the waiting edit")
        XCTAssertEqual(server.count("GET \(APIPath.suggestions)"), before, "the server was not asked while an edit waits")

        let live = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        _ = try await PhoneSync.run(database: agent.database, client: live, queue: phone.sync.queue, edits: phone.sync.edits)
        XCTAssertEqual(phone.sync.queue.count, 0)
        await tabs.inbox.reload()
        XCTAssertTrue(tabs.inbox.items.contains { $0.title == "Buy milk" })
        XCTAssertGreaterThan(server.count("GET \(APIPath.suggestions)"), before, "the list came from the server again")
    }

    // MARK: S5

    /// S5: with a server that answers, completing a task goes straight to the server and nothing is queued.
    func testCompletingATaskGoesStraightToTheServer() async throws {
        let (tabs, phone, _) = tabs()
        await tabs.inbox.reload()
        let item = try XCTUnwrap(tabs.inbox.items.first { $0.id == "s-1" })
        await tabs.inbox.done(item)
        XCTAssertEqual(server.count("POST \(APIPath.suggestions)/s-1/accept"), 1)
        XCTAssertEqual(phone.sync.queue.count, 0)
        XCTAssertFalse(server.suggestions.contains { $0.id == "s-1" })
    }

    /// #1401: with the server answering, a note on a page goes to the server and nothing is queued.
    func testANoteOnAPageGoesToTheServerWhileItAnswers() async throws {
        let (tabs, phone, _) = tabs()
        await tabs.memory.reload()
        let page = try XCTUnwrap(tabs.memory.list?.pages.first?.id)
        XCTAssertTrue(tabs.memory.canEdit)
        let saved = await tabs.memory.addNote("Likes tea.", page: page, title: "")
        XCTAssertNil(saved)
        XCTAssertEqual(server.count("POST \(APIPath.memoryFacts)"), 1)
        XCTAssertEqual(phone.sync.queue.count, 0)
    }

    // MARK: S6

    /// S6: the tab models and the Pet model listen to the one event source of `MacLiveScreens`, which wraps the one event connection of
    /// `TabsBackend.paired`. No model has a source of its own.
    func testTheTabsShareTheOneEventSource() {
        let (tabs, _, _) = tabs()
        let shared = tabs.live.events
        let sources: [any EventSignalSource] = [tabs.inbox.events, tabs.memory.events, tabs.automations.events, tabs.dashboards.events, tabs.agents.events,
                                                tabs.alerts.events, tabs.today.events, tabs.live.pet.events, tabs.live.screen.events, tabs.live.settings.events]
        for source in sources { XCTAssertTrue((source as? SharedEventSource) === shared) }
        for model in [tabs.inbox, tabs.memory, tabs.automations, tabs.dashboards, tabs.agents, tabs.alerts, tabs.today, tabs.live.pet] as [SocketModel] {
            XCTAssertTrue(model.client === tabs.live.client)
        }
    }
}
