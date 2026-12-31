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
        agent.macDevices = { paired ? [self.device] : [] }
        return agent
    }

    /// #793 S1: with a paired computer, the phone shows the computer's pet.
    func testAPairedPhoneShowsTheComputersPet() {
        let agent = phoneAgent(paired: true)
        agent.database.setPet(SyncedPet(id: "bunny", name: "Bunny"))
        agent.mergeLegacyPet()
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
        agent.mergeLegacyPet()
        XCTAssertEqual(agent.pet, SyncedPet(id: "bunny", name: "Bunny"))
        XCTAssertNil(StandaloneSettings(defaults: defaults).legacyPet)
        XCTAssertNil(defaults.string(forKey: StandaloneSettings.petKey))
        XCTAssertNil(defaults.string(forKey: StandaloneSettings.petNameKey))
    }

    /// #704: a phone without a computer reads its inbox and memory from its own data, in the shapes the screens already show.
    func testThePhonesOwnInboxAndMemoryFillTheSameScreens() async throws {
        let agent = StandaloneAgentModel(settings: StandaloneSettings(defaults: defaults), directory: directory)
        _ = agent.memory.write(title: "Anna", body: "Leads the Oslo team.\nLikes tea.")
        try await agent.inbox.deliver(QueuedInboxItem(id: "i1", title: "Call Anna"))
        let items = await LocalInboxSource(database: agent.database).items()
        XCTAssertEqual(items.map(\.title), ["Call Anna"])
        let source = LocalMemorySource(memory: agent.memory)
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
        model.local = LocalMemorySource(memory: agent.memory)
        model.localOnly = true
        await model.reload()
        XCTAssertEqual(model.list?.pages.count, 0)
        XCTAssertTrue(model.canEdit, "the screen shows the phone's own copy")

        let added = await model.addNote("Likes tea.", page: nil, title: "Anna")
        XCTAssertNil(added)
        XCTAssertEqual(model.list?.pages.map(\.name), ["Anna"], "the page shows at once")
        let page = try XCTUnwrap(model.list?.pages.first?.id)

        let second = await model.addNote("Leads the Oslo team.", page: page, title: "")
        XCTAssertNil(second)
        XCTAssertEqual(model.pages[page]?.facts.map(\.text), ["Likes tea.", "Leads the Oslo team."])
        let again = await model.addNote(" likes TEA. ", page: page, title: "")
        XCTAssertEqual(again, "That note is already on this page.")
        let empty = await model.addNote("  ", page: nil, title: "Anna")
        XCTAssertNotNil(empty)

        let fact = try XCTUnwrap(model.pages[page]?.facts.first)
        let edit = await model.editFact(fact, to: "Likes green tea.", on: page)
        XCTAssertNil(edit)
        XCTAssertEqual(model.pages[page]?.facts.map(\.text), ["Leads the Oslo team.", "Likes green tea."])
        XCTAssertEqual(model.list?.pages.first?.factCount, 2)
    }

    /// #1356 S13: with no computer paired, the phone's Inbox still adds, edits, marks done and removes, and now reopens an item it marked done.
    func testAPhoneWithNoComputerReopensAnItemItMarkedDone() async throws {
        let agent = StandaloneAgentModel(settings: StandaloneSettings(defaults: defaults), directory: directory)
        let source = LocalInboxSource(database: agent.database)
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
        inbox.local = LocalInboxSource(database: agent.database)
        await inbox.reload()
        XCTAssertEqual(inbox.items.map(\.title), ["Call Anna"], "the Inbox shows the phone's copy")

        let memory = MemoryModel(client: client, events: NoEvents(), onUnauthorized: {})
        memory.local = LocalMemorySource(memory: agent.memory)
        await memory.reload()
        XCTAssertEqual(memory.list?.pages.map(\.name), ["Anna"], "Memory shows the phone's copy")

        let automations = AutomationsModel(client: client, events: NoEvents(), onUnauthorized: {})
        automations.local = LocalAutomations(database: agent.database)
        await automations.reload()
        XCTAssertTrue(automations.showsLocal, "Automations switch to the read-only copy")
        XCTAssertTrue(automations.automations.isEmpty, "the Mac's list is not invented")

        // A change made on the phone while the Mac is away stays in the phone's own data, which sync sends when the Mac is back.
        try await agent.inbox.deliver(QueuedInboxItem(id: UUID().uuidString, title: "Written while the Mac was off"))
        await inbox.reload()
        XCTAssertEqual(Set(inbox.items.map(\.title)), ["Call Anna", "Written while the Mac was off"])
        XCTAssertFalse(try agent.database.changes().isEmpty, "the new item is in the change log that sync sends")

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

    /// #1315: pairing Mac A and then Mac B from standalone Settings makes B the server. A stays in the list as leaving, so it gets its
    /// last changes, and the tabs switch to B.
    func testPairingASecondMacMakesItTheServerAndTheFirstLeaves() throws {
        let store = MemoryCredentialStore()
        let model = AppModel(store: store, resumeDefaults: defaults)
        try model.addPairing(mac("a"))
        try model.addPairing(mac("b"))
        XCTAssertEqual(model.syncDevices, [mac("a"), mac("b")])
        XCTAssertEqual(store.loadAll().devices, [mac("a"), mac("b")], "both are in the Keychain")
        XCTAssertEqual(store.load(), mac("b"), "the new Mac is the server")
        XCTAssertEqual(model.server, mac("b"))
        XCTAssertEqual(model.leaving, [mac("a")])
        XCTAssertEqual(model.phase, .paired(mac("b")), "the tabs switch to the new Mac")
    }

    /// #796: after the first sync with a Mac the phone has a summary of what came from it and what was merged. It shows once: a
    /// second look, and a new sync object over the same database (the next launch), find nothing.
    func testTheSummaryOfTheFirstSyncShowsOnceAndNotOnTheNextOpen() throws {
        let model = AppModel(store: MemoryCredentialStore(), resumeDefaults: defaults)
        let agent = StandaloneAgentModel(settings: StandaloneSettings(defaults: defaults), directory: directory)
        let sync = StandaloneSync(model: model, database: agent.database)
        try sync.add(mac("a"))
        XCTAssertNil(sync.pendingSummary, "nothing came yet")

        let node = "node_00000000000000aa"
        agent.database.peers.openSummary(nodeID: node)
        agent.database.peers.addToSummary(SyncSummary(added: ["inbox": 12, "pages": 1], merged: .init(pet: true, pages: 2)), nodeID: node)
        let item = try XCTUnwrap(sync.pendingSummary)
        XCTAssertEqual(item.name, "Mac a")
        XCTAssertEqual(item.summary.sentences(peer: item.name), ["From Mac a: 12 inbox items, 1 memory page", "Merged: the pet, 2 memory pages"])

        sync.summarySeen(nodeID: item.nodeID)
        XCTAssertNil(sync.pendingSummary)
        let next = StandaloneSync(model: model, database: agent.database)
        XCTAssertNil(next.pendingSummary, "the next open does not show it again")
    }

    /// #796: the sheet draws the counts and the merged items, each in its own section.
    func testThePairingSummarySheetRendersTheCountsAndTheMergedItems() throws {
        let item = PairingSummaryItem(nodeID: "node_a", name: "MacBook Pro", summary: SyncSummary(added: ["inbox": 18, "chats": 6], merged: .init(pet: true, pages: 2)))
        let renderer = ImageRenderer(content: PairingSummarySheet(item: item).frame(width: 390, height: 600))
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.uiImage)
        XCTAssertGreaterThan(image.size.width, 0)
        let attachment = XCTAttachment(image: image)
        attachment.name = "pairing-summary-sheet"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// #666: the sync runs a loop per paired Mac, follows the list, and removing a Mac stops its loop, drops it from the
    /// Keychain and from `sync_peers`, and keeps the data.
    func testTheStandaloneSyncFollowsTheListAndRemoveForgetsOneMac() async throws {
        let store = MemoryCredentialStore()
        let model = AppModel(store: store, resumeDefaults: defaults)
        let agent = StandaloneAgentModel(settings: StandaloneSettings(defaults: defaults), directory: directory)
        try await agent.inbox.deliver(QueuedInboxItem(id: "i1", title: "Call Anna"))
        let sync = StandaloneSync(model: model, database: agent.database)
        try sync.add(mac("a"))
        try sync.add(mac("b"))
        XCTAssertEqual(sync.loops.deviceIDs, ["a", "b"])
        XCTAssertEqual(Set(agent.database.peers.all().map(\.nodeID)), ["node_00000000000000aa", "node_00000000000000bb"],
                       "a Mac paired with its node id lists before its first sync")
        let rows = sync.rows(thisDevice: "iPhone")
        XCTAssertEqual(rows.map(\.name), ["iPhone", "Mac a", "Mac b"])
        XCTAssertEqual(rows.map(\.status), ["Reachable", DeviceRow.leavingStatus, "Not synced yet"])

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
        let model = AppModel(store: MemoryCredentialStore(), resumeDefaults: defaults)
        let agent = StandaloneAgentModel(settings: StandaloneSettings(defaults: defaults), directory: directory)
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
        let model = AppModel(store: store, resumeDefaults: defaults) { _, token in
            guard reachable.value else { throw URLError(.cannotConnectToHost) }
            reachable.sent.append(token)
        }
        let agent = StandaloneAgentModel(settings: StandaloneSettings(defaults: defaults), directory: directory)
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
        let model = AppModel(store: store, resumeDefaults: defaults)
        let agent = StandaloneAgentModel(settings: StandaloneSettings(defaults: defaults), directory: directory)
        try await agent.inbox.deliver(QueuedInboxItem(id: "i1", title: "Call Anna"))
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

    /// #666: the server is reachable while its last success is under 2 minutes old, then unreachable since that success. #1315: a Mac
    /// that is not the server is leaving and shows that instead.
    func testDeviceRowsShowReachableOrUnreachableSince() {
        let now = Date()
        let success = now.addingTimeInterval(-121)
        let records = [SyncPeerRecord(nodeID: "node_00000000000000aa", name: "Studio", kind: .mac, direction: .outbound, deviceID: "a", lastSuccess: now.addingTimeInterval(-30)),
                       SyncPeerRecord(nodeID: "node_00000000000000bb", name: "Mac b", kind: .mac, direction: .outbound, deviceID: "b", lastSuccess: success)]
        let rows = DeviceRow.rows(thisDevice: "iPhone", pairings: PairedDevices([mac("a"), mac("b")], currentID: "a"), records: records, now: now)
        XCTAssertEqual(rows.map(\.name), ["iPhone", "Studio", "Mac b"])
        XCTAssertEqual(rows.map(\.trailing), ["This device", nil, nil])
        XCTAssertEqual(rows.map(\.symbol), ["iphone", "laptopcomputer", "laptopcomputer"])
        XCTAssertEqual(rows[1].status, "Reachable")
        XCTAssertEqual(rows[2].status, "Sends its last changes, then it is removed", "B is leaving, so no reachability and no \"In use\"")

        let other = DeviceRow.rows(thisDevice: "iPhone", pairings: PairedDevices([mac("a"), mac("b")], currentID: "b"), records: records, now: now)
        XCTAssertEqual(other[1].status, DeviceRow.leavingStatus)
        XCTAssertEqual(other[2].status, SyncPeerState.unreachable(since: success).label(now: now))
        XCTAssertTrue(other[2].status?.hasPrefix("Unreachable since") == true)
    }

    /// #666, decision 7, #1315: the phone talks to its server, the current Mac. A Mac that is not current shows as leaving and cannot be
    /// picked. Removing the server moves on to the next.
    func testRemoteModeUsesTheServerAndMovesOnWhenItIsRemoved() throws {
        let store = MemoryCredentialStore(mac("a"))
        try store.save(mac("b"))
        try store.save(mac("a"))
        let model = AppModel(store: store, resumeDefaults: defaults)
        XCTAssertEqual(model.phase, .paired(mac("a")))
        let rows = DeviceRow.remoteRows(thisDevice: "iPhone", pairings: model.pairings, currentReachable: true)
        XCTAssertEqual(rows.map(\.trailing), ["This device", "In use", nil])
        XCTAssertEqual(rows[1].status, "Reachable")
        XCTAssertEqual(rows[2].status, DeviceRow.leavingStatus)

        model.forget(deviceID: "a")
        XCTAssertEqual(model.phase, .paired(mac("b")))
        model.forget(deviceID: "b")
        XCTAssertEqual(model.phase, .unpaired)
        XCTAssertTrue(store.loadAll().isEmpty)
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

private final class Flag: @unchecked Sendable { // touched from the forget closure and the test, one at a time
    var value = false
    var sent: [String] = []
}
