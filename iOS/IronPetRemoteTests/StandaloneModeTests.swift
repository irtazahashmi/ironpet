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

    /// #661: a standalone phone that was paired syncs with that Mac; a remote runs no sync, and a standalone phone never paired has no
    /// Mac to sync with.
    func testOnlyAStandalonePhoneWithAPairedMacSyncs() {
        let remote = app(device: device)
        XCTAssertEqual(remote.phase, .paired(device))
        XCTAssertNil(remote.syncDevice, "remote mode keeps no data and runs no sync")
        remote.choose(.standalone)
        XCTAssertEqual(remote.syncDevice, device)

        let alone = app()
        alone.choose(.standalone)
        XCTAssertNil(alone.syncDevice)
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
