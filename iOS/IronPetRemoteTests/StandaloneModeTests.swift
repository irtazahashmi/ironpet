import IronPetKit
import SwiftUI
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
        AppModel(store: MemoryCredentialStore(device), resumeDefaults: defaults)
    }

    private var device: PairedDevice { PairedDevice(endpoint: ServerEndpoint(baseURL: URL(string: "https://mac.local:47380")!), token: "ipt_x", deviceID: "d") }

    /// #704 S1: a fresh install shows the tabs on the phone's own data, with no choice to make first.
    func testAFreshInstallShowsTheTabsWithNoChoice() {
        XCTAssertEqual(app().phase, .unpaired)
    }

    /// #704 S6: a phone that was a remote before the update (usage mode remote, the pairing in the Keychain, no data of its own) is
    /// still paired with the same Mac and shows its tabs, without pairing again.
    func testARemoteModePhoneStaysPairedAfterTheUpdate() {
        defaults.set("remote", forKey: "usage-mode")
        let model = app(device: device)
        XCTAssertEqual(model.phase, .paired(device))
        XCTAssertEqual(model.pairings.devices, [device])
    }

    /// A phone that ran on its own keeps its sessions, memory and inbox after the update, whatever mode it stored.
    func testAStandaloneModePhoneKeepsItsDataAfterTheUpdate() async throws {
        defaults.set("standalone", forKey: "usage-mode")
        let before = StandaloneAgentModel(settings: StandaloneSettings(defaults: defaults), directory: directory)
        before.chats.save(StoredConversation(id: "c1", messages: [.init(role: .user, text: "Plan my week")]))
        _ = before.memory.write(title: "Anna", body: "Leads the Oslo team.")
        try await before.inbox.deliver(QueuedInboxItem(id: "i1", title: "Call Anna"))

        XCTAssertEqual(app().phase, .unpaired)
        XCTAssertEqual(app(device: device).phase, .paired(device))
        let after = StandaloneAgentModel(settings: StandaloneSettings(defaults: defaults), directory: directory)
        XCTAssertEqual(after.chats.sessions().map(\.id), ["c1"])
        let kept = try await after.inbox.items()
        XCTAssertEqual(kept.map(\.title), ["Call Anna"])
        let found = try await after.memory.search("anna")
        XCTAssertTrue(found.contains("Anna"))
    }

    private func phoneAgent(paired: Bool, defaults custom: UserDefaults? = nil) -> StandaloneAgentModel {
        let agent = StandaloneAgentModel(settings: StandaloneSettings(defaults: custom ?? defaults), directory: directory)
        return agent
    }

    /// The edits the Inbox and Memory screens make, over the agent's cache and a queue file in the test directory.
    private func edits(_ agent: StandaloneAgentModel) -> PhoneEdits {
        PhoneEdits(database: agent.database, queue: PhoneEditQueue(url: PhoneEditQueue.fileURL(in: directory), pairing: "test"))
    }

    /// #793 S1: with a paired computer, the phone shows the computer's pet.
    func testAPairedPhoneShowsTheComputersPet() {
        let agent = phoneAgent(paired: true)
        agent.database.setPet(SyncedPet(id: "bunny", name: "Bunny"))
        agent.refreshPet()
        XCTAssertEqual(agent.pet, SyncedPet(id: "bunny", name: "Bunny"))
    }

    /// #793 S2: the pet this phone picked before pairing shows until a computer's pet arrives, then it is replaced and the setting is gone.
    func testTheComputersPetReplacesThePetStoredBeforePairing() {
        defaults.set("ghost", forKey: StandaloneSettings.petKey)
        defaults.set("Ghost", forKey: StandaloneSettings.petNameKey)
        let agent = phoneAgent(paired: true)
        XCTAssertEqual(agent.pet, .ghost, "the stored pet shows while no computer has synced")
        XCTAssertNotNil(StandaloneSettings(defaults: defaults).legacyPet)
        agent.database.setPet(SyncedPet(id: "bunny", name: "Bunny"))
        agent.refreshPet()
        XCTAssertEqual(agent.pet, SyncedPet(id: "bunny", name: "Bunny"))
    }

    /// #704: a phone without a computer reads its inbox and memory from its own data, in the shapes the screens already show.
    func testThePhonesOwnInboxAndMemoryFillTheSameScreens() async throws {
        let agent = StandaloneAgentModel(settings: StandaloneSettings(defaults: defaults), directory: directory)
        _ = agent.memory.write(title: "Anna", body: "Leads the Oslo team.\nLikes tea.")
        try await agent.inbox.deliver(QueuedInboxItem(id: "i1", title: "Call Anna"))
        let items = await LocalInboxSource(database: agent.database, edits: edits(agent)).items()
        XCTAssertEqual(items.map(\.title), ["Call Anna"])
        let source = LocalMemorySource(memory: agent.memory, edits: edits(agent))
        let list = source.list(filter: .all, query: "")
        XCTAssertEqual(list.pages.map(\.name), ["Anna"])
        XCTAssertEqual(list.pages.first?.factCount, 2)
        XCTAssertEqual(source.list(filter: .people, query: "").pages.count, 0)
        XCTAssertEqual(source.list(filter: .all, query: "tea").pages.first?.matchedInFact, true)
        XCTAssertEqual(source.page(list.pages[0].id)?.facts.map(\.text), ["Leads the Oslo team.", "Likes tea."])
    }

    /// #1315 S1, S3 and S6: with no computer paired, Add and Edit work on the phone's own copy and the list shows them at once.
    func testNotesAreAddedAndEditedOnThePhonesOwnCopyWithNoComputer() async throws {
        let agent = StandaloneAgentModel(settings: StandaloneSettings(defaults: defaults), directory: directory)
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:9")!), token: "ipt_x")
        let model = MemoryModel(client: client, events: NoEvents(), onUnauthorized: {})
        let queue = PhoneEditQueue(url: PhoneEditQueue.fileURL(in: directory), pairing: "test")
        model.local = LocalMemorySource(memory: agent.memory, edits: PhoneEdits(database: agent.database, queue: queue))
        model.localOnly = true
        // The page came from the server's last pull. The phone cannot create a page, only add notes to one.
        _ = agent.memory.write(title: "Anna", body: "Leads the Oslo team.")
        await model.reload()
        XCTAssertEqual(model.list?.pages.map(\.name), ["Anna"])
        XCTAssertTrue(model.canEdit, "the screen shows the cached copy")
        let page = try XCTUnwrap(model.list?.pages.first?.id)

        let added = await model.addNote("Likes tea.", page: nil, title: "Anna")
        XCTAssertNil(added)
        XCTAssertEqual(queue.count, 1, "the note waits for the server")

        let second = await model.addNote("Plays chess.", page: page, title: "")
        XCTAssertNil(second)
        XCTAssertEqual(Set(model.pages[page]?.facts.map(\.text) ?? []), ["Leads the Oslo team.", "Likes tea.", "Plays chess."])
        let again = await model.addNote(" likes TEA. ", page: page, title: "")
        XCTAssertEqual(again, "That note is already on this page.")
        let empty = await model.addNote("  ", page: nil, title: "Anna")
        XCTAssertNotNil(empty)

        let fact = try XCTUnwrap(model.pages[page]?.facts.first { $0.text == "Likes tea." })
        let edit = await model.editFact(fact, to: "Likes green tea.", on: page)
        XCTAssertNil(edit)
        XCTAssertEqual(Set(model.pages[page]?.facts.map(\.text) ?? []), ["Leads the Oslo team.", "Likes green tea.", "Plays chess."])
        XCTAssertEqual(model.list?.pages.first?.factCount, 3)
        XCTAssertEqual(queue.count, 2, "two adds wait; the edit of an unsent note rewrites its add")
    }

    /// #1356 S13: with no computer paired, the phone's Inbox still adds, edits, marks done and removes, and now reopens an item it marked done.
    func testAPhoneWithNoComputerReopensAnItemItMarkedDone() async throws {
        let agent = StandaloneAgentModel(settings: StandaloneSettings(defaults: defaults), directory: directory)
        let source = LocalInboxSource(database: agent.database, edits: edits(agent))
        let added = try await source.editor.addItem(InboxForm(title: "Call Anna", notes: "about Oslo", due: "2026-12-30", labels: ["work"]))
        try await source.done(added.id)
        let open = await source.items()
        XCTAssertTrue(open.isEmpty)
        let resolved = await source.resolvedToday()
        XCTAssertEqual(resolved.map(\.id), [added.id])

        let back = try await source.reopen(added.id)
        XCTAssertEqual(back.id, InboxReopen.id(after: added.id))
        let after = await source.items()
        XCTAssertEqual(after.map(\.id), [back.id])
        XCTAssertEqual([after[0].title, after[0].notes, after[0].due ?? ""], ["Call Anna", "about Oslo", "2026-12-30"])
        XCTAssertEqual(after[0].labels, ["work"])
        let resolvedAfter = await source.resolvedToday()
        XCTAssertTrue(resolvedAfter.isEmpty)
        try await source.remove(back.id)
        let gone = await source.items()
        XCTAssertTrue(gone.isEmpty)
    }

    /// #704 S4 and S10: with a paired Mac that does not answer, Inbox, Memory and Automations show what the phone synced, in the same
    /// screens, and the Automations are read-only. Dashboards fall back the same way (#706, `DashboardsOfflineTests`). Meetings are not part of this fallback.
    func testTheTabsFallBackToThePhonesCopyWhenThePairedMacDoesNotAnswer() async throws {
        let agent = StandaloneAgentModel(settings: StandaloneSettings(defaults: defaults), directory: directory)
        _ = agent.memory.write(title: "Anna", body: "Leads the Oslo team.")
        try await agent.inbox.deliver(QueuedInboxItem(id: "i1", title: "Call Anna"))
        // Nothing listens on port 9, so every request to this Mac fails to connect, as when the Mac is off.
        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:9")!), token: "ipt_x")

        let inbox = InboxModel(client: client, events: NoEvents(), onUnauthorized: {})
        inbox.local = LocalInboxSource(database: agent.database, edits: edits(agent))
        await inbox.reload()
        XCTAssertEqual(inbox.items.map(\.title), ["Call Anna"], "the Inbox shows the phone's copy")

        let memory = MemoryModel(client: client, events: NoEvents(), onUnauthorized: {})
        memory.local = LocalMemorySource(memory: agent.memory, edits: edits(agent))
        await memory.reload()
        XCTAssertEqual(memory.list?.pages.map(\.name), ["Anna"], "Memory shows the phone's copy")

        let automations = AutomationsModel(client: client, events: NoEvents(), onUnauthorized: {})
        automations.local = LocalAutomations(database: agent.database)
        await automations.reload()
        XCTAssertTrue(automations.showsLocal, "Automations switch to the read-only copy")
        XCTAssertTrue(automations.automations.isEmpty, "the Mac's list is not invented")

        // A change made on the phone while the Mac is away shows at once and waits in the queue, which a run sends when the Mac is back.
        let queue = PhoneEditQueue(url: PhoneEditQueue.fileURL(in: directory), pairing: "test")
        inbox.local = LocalInboxSource(database: agent.database, edits: PhoneEdits(database: agent.database, queue: queue))
        _ = await inbox.save(InboxForm(title: "Written while the Mac was off"), editing: nil)
        XCTAssertEqual(Set(inbox.items.map(\.title)), ["Call Anna", "Written while the Mac was off"])
        XCTAssertEqual(queue.count, 1)

        // The Add form saves to the phone while the Mac is away, with its labels (#701 over local data).
        let saved = await inbox.save(InboxForm(title: "Form item while offline", labels: ["home"]), editing: nil)
        XCTAssertNil(saved, "the form saves to the phone's own inbox")
        XCTAssertTrue(inbox.items.contains { $0.title == "Form item while offline" && $0.labels == ["home"] })
    }

    /// #704 S12 on the phone: an address that is not one is refused with a reason, and a good one gives the phone a code and a link for
    /// the Mac's "Pair with a code". The Mac's side of the code flow is in `PhoneStartedPairingTests`.
    func testTheFallbackShowsACodeAndALinkForAnAddress() async {
        let bad = AskPairingModel(deviceName: "iPhone", onPaired: { _ in })
        bad.ask(address: "two words")
        guard case .failed = bad.state else { return XCTFail("an address with a space is refused") }
        XCTAssertNil(bad.shortCode)

        let model = AskPairingModel(deviceName: "iPhone", onPaired: { _ in })
        model.ask(address: "127.0.0.1:9")
        let code = try? XCTUnwrap(model.shortCode)
        XCTAssertEqual(code?.count, ShortPairingCode.length + 1, "four letters, a dash and four letters")
        let link = model.link ?? ""
        XCTAssertTrue(link.hasPrefix("ironpet://pair-request?"))
        XCTAssertTrue(link.contains("h=127.0.0.1:9"))
        XCTAssertEqual(ShortPairingCode.normalize(link), ShortPairingCode.normalize(code ?? ""), "the Mac reads the same code from the link")
        model.cancel()
        XCTAssertNil(model.shortCode)
    }

    private func mac(_ id: String) -> PairedDevice {
        PairedDevice(endpoint: ServerEndpoint(baseURL: URL(string: "https://\(id).local:47380")!), token: "ipt_\(id)", deviceID: id,
                     nodeID: "node_00000000000000\(id)\(id)", name: "Mac \(id)")
    }

    /// The phone has one server. Pairing another from Settings replaces the first, which leaves the Keychain, and the tabs switch.
    func testPairingASecondMacReplacesTheFirst() throws {
        let store = MemoryCredentialStore()
        let model = AppModel(store: store, resumeDefaults: defaults)
        try model.addPairing(mac("a"))
        try model.addPairing(mac("b"))
        XCTAssertEqual(store.loadAll().devices, [mac("b")])
        XCTAssertEqual(model.server, mac("b"))
        XCTAssertEqual(model.phase, .paired(mac("b")), "the tabs switch to the new Mac")
    }

    /// S7: a phone paired with several computers by the old build keeps the current pairing, with its address, token and pinned
    /// certificate, and drops the others from the Keychain. It does not pair again.
    func testAnOldListOfPairingsKeepsOnlyTheCurrentOne() {
        let store = MemoryCredentialStore(mac("a"))
        try? store.save(mac("b"))
        try? store.save(mac("a"))
        XCTAssertEqual(store.loadAll().devices.count, 2)
        let model = AppModel(store: store, resumeDefaults: defaults)
        XCTAssertEqual(model.phase, .paired(mac("a")))
        XCTAssertEqual(model.pairings.devices, [mac("a")])
        XCTAssertEqual(store.loadAll().devices, [mac("a")], "the others are gone from the Keychain")
    }

    /// The Devices rows show the phone and its server, with the server's last answer.
    func testTheDeviceRowsShowThePhoneAndItsServer() {
        let rows = DeviceRow.remoteRows(thisDevice: "iPhone", pairings: PairedDevices([mac("a")]), currentReachable: true)
        XCTAssertEqual(rows.map(\.name), ["iPhone", "Mac a"])
        XCTAssertEqual(rows.map(\.trailing), ["This device", "In use"])
        XCTAssertEqual(rows[1].status, "Reachable")
        XCTAssertEqual(DeviceRow.remoteRows(thisDevice: "iPhone", pairings: PairedDevices([mac("a")]), currentReachable: false)[1].status, "Unreachable")
    }

    /// Removing the server drops the pairing, keeps what was pulled, and shows the pairing screen.
    func testRemovingTheServerKeepsTheCacheAndShowsThePairingScreen() async throws {
        let store = MemoryCredentialStore()
        let model = AppModel(store: store, resumeDefaults: defaults)
        let agent = StandaloneAgentModel(settings: StandaloneSettings(defaults: defaults), directory: directory)
        try await agent.inbox.deliver(QueuedInboxItem(id: "i1", title: "Call Anna"))
        let sync = StandaloneSync(model: model, database: agent.database, directory: directory)
        try sync.add(mac("a"))
        XCTAssertEqual(sync.rows(thisDevice: "iPhone").map(\.name), ["iPhone", "Mac a"])
        await sync.remove(deviceID: "a")
        XCTAssertEqual(store.loadAll().devices, [])
        XCTAssertEqual(model.phase, .unpaired)
        let items = try await agent.inbox.items()
        XCTAssertEqual(items.map(\.title), ["Call Anna"], "data stays")
    }

    /// A server that revoked this phone (the user removed it there) is forgotten, and the data stays.
    func testAServerThatRevokedThePhoneIsForgotten() async throws {
        let store = MemoryCredentialStore()
        let model = AppModel(store: store, resumeDefaults: defaults)
        let agent = StandaloneAgentModel(settings: StandaloneSettings(defaults: defaults), directory: directory)
        try await agent.inbox.deliver(QueuedInboxItem(id: "i1", title: "Call Anna"))
        let sync = StandaloneSync(model: model, database: agent.database, directory: directory)
        try sync.add(mac("a"))
        sync.revoked(deviceID: "a")
        XCTAssertEqual(store.loadAll().devices, [])
        XCTAssertEqual(model.phase, .unpaired)
        let items = try await agent.inbox.items()
        XCTAssertEqual(items.map(\.title), ["Call Anna"], "data stays")
    }

    /// #664: a Mac paired before node ids were exchanged gets its node id when a sync names it, and keeps it with the pairing.
    func testANodeIDLearnedFromASyncIsKeptWithThePairing() {
        let store = MemoryCredentialStore(device)
        let model = AppModel(store: store, resumeDefaults: defaults)
        model.learnedNode("node_00000000000000aa", deviceID: "d")
        XCTAssertEqual(store.load()?.nodeID, "node_00000000000000aa")
        XCTAssertEqual(store.load()?.token, device.token, "the token stays")
        model.learnedNode("node_00000000000000bb", deviceID: "unknown")
        XCTAssertEqual(store.loadAll().devices.count, 1)
    }

    private func plan(reachable: Bool, agents: [NewChatPlan.Agent] = []) -> [NewChatPlan.Option] {
        NewChatPlan.options(macReachable: reachable, macName: "MacBook", macChatName: "Ghost", macAgents: agents)
    }

    /// S5b: a new chat starts on the Mac without asking, and the phone is never offered.
    func testANewChatStartsOnTheMacAndTheListOffersNoPhoneAgent() {
        let options = plan(reachable: true)
        XCTAssertEqual(NewChatPlan.onlyChoice(options)?.target, .macDefault)
        XCTAssertEqual(options.map(\.deviceName), ["MacBook"])
        let several = plan(reachable: true, agents: [.init(id: "a1", name: "Ghost"), .init(id: "a2", name: "Reviewer")])
        XCTAssertNil(NewChatPlan.onlyChoice(several))
        XCTAssertEqual(several.map(\.target), [.macAgent("a1"), .macAgent("a2")])
        XCTAssertTrue(plan(reachable: false).isEmpty, "nothing answers, so nothing is offered")
    }
}

