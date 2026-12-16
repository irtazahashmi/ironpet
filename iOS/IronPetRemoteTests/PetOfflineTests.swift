import CryptoKit
import IronPetKit
import XCTest
@testable import IronPetRemote

/// #942: the Pet screen shows the pet the phone synced from its Mac, with the Mac reachable or not. Only a trick, a bubble button and the
/// download of a sheet the phone does not hold go to the Mac.
@MainActor
final class PetOfflineTests: XCTestCase {
    private var directory: URL!
    private var assets: URL!
    private let mac = "node_00000000000000aa"
    private var sequence: Int64 = 0
    private var sheet: Data!
    private var sheetHash: String!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("pet-offline-\(UUID().uuidString)")
        assets = directory.appendingPathComponent("assets")
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        // The sheet an earlier session downloaded, kept under its hash.
        sheet = TestSheets.png(height: 2704)
        sheetHash = SHA256.hash(data: sheet).map { String(format: "%02x", $0) }.joined()
        try sheet.write(to: assets.appendingPathComponent(sheetHash))
        PetSnapshotStore.clear()
    }

    override func tearDownWithError() throws {
        PetSnapshotStore.clear()
        try? FileManager.default.removeItem(at: directory)
    }

    private let bubble = RemoteBubble(id: "b1", symbol: "xmark.octagon", title: "CI failed", subtitle: "main", body: "Tests failed", lines: ["line one"],
                                      actions: [RemoteBubbleAction(id: "open", title: "Open", style: "primary")])

    private func pet(mood: String = "needsInput", badge: Int = 2) -> RemotePet {
        RemotePet(name: "Mochi", mood: mood, badge: badge, tricks: ["Wave", "Spin"], background: "dusk", accent: "#FF9500", accentDark: "#FF9F0A")
    }

    /// The changes a Mac logs for one state.
    private func changes(_ pet: RemotePet, bubbles: [RemoteBubble]? = nil, sprite: String? = nil, node: String? = nil) -> [Change] {
        let node = node ?? mac
        let fields = MockSyncLog.petStateFields(pet, bubbles: bubbles ?? [bubble], spriteHash: sprite ?? sheetHash, backgroundHash: nil)
        return fields.sorted { $0.key < $1.key }.map { field, value in
            sequence += 1
            return Change(id: Change.id(node: node, sequence: sequence), recordType: "pet_state", recordID: node, field: field, op: .set,
                          value: value, version: FieldVersion(wallMs: 1_800_000_000_000 + sequence, counter: 0, node: node), nodeID: node, agentID: nil)
        }
    }

    private func phone(_ synced: [Change]? = nil) throws -> StandaloneAgentModel {
        let name = "pet-offline-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let agent = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: defaults), directory: directory)
        try agent.database.apply(synced ?? changes(pet()))
        return agent
    }

    /// Nothing listens on port 9, so every request fails to connect, as when the Mac is off.
    private var unreachable: IronPetClient { IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:9")!), token: "ipt_x") }

    private func model(_ agent: StandaloneAgentModel, node: String?, client: IronPetClient? = nil, health: NetworkHealth? = nil) -> PetModel {
        let model = PetModel(client: client ?? unreachable, events: NoEvents(), cache: AssetCache(directory: assets), network: health, onUnauthorized: {})
        model.local = LocalPet(database: agent.database, node: { node })
        model.localOnly = true
        return model
    }

    // MARK: S1

    /// S1: with the Mac unreachable, the model shows the synced mood, badge, bubbles, tricks, accent and background, asks the Mac for nothing,
    /// and has them after a relaunch.
    func testThePetShowsTheSyncedStateWhileTheMacIsUnreachableAndAfterARelaunch() async throws {
        let model = model(try phone(), node: mac)
        await model.reload()
        XCTAssertTrue(model.loaded)
        XCTAssertEqual(model.pet?.name, "Mochi")
        XCTAssertEqual(model.mood, "needsInput")
        XCTAssertEqual(model.badge, 2)
        XCTAssertEqual(model.pet?.tricks, ["Wave", "Spin"])
        XCTAssertEqual(model.bubbles, [bubble])
        XCTAssertEqual(model.backgroundID, "dusk")
        XCTAssertNotNil(model.accent)
        XCTAssertNotNil(model.atlas, "the sheet comes from the cache, not from the Mac")
        XCTAssertNil(model.lastError, "the screen never asked the Mac")

        let relaunched = StandaloneAgentModel(keys: MemoryAgentKeyStore(), settings: StandaloneSettings(defaults: UserDefaults(suiteName: "pet-offline-\(UUID().uuidString)")!), directory: directory)
        let again = self.model(relaunched, node: mac)
        await again.reload()
        XCTAssertEqual(again.mood, "needsInput")
        XCTAssertEqual(again.bubbles, [bubble])
    }

    /// S1: the strip and the time of the last sync come from the phone's `NetworkHealth`, which the sync loop fills, while the screen reads local data.
    func testTheStripAndTheLastSyncTimeShowWhileThePetReadsLocalData() async throws {
        let stored = Date().addingTimeInterval(-3600)
        let health = NetworkHealth(stripDelay: .milliseconds(20))
        health.reportSync(lastSuccess: stored, reachable: false)
        for _ in 0..<200 where !health.stripVisible { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(health.stripVisible)
        XCTAssertEqual(health.lastSync.map { Int($0.timeIntervalSince1970) }, Int(stored.timeIntervalSince1970))
        XCTAssertEqual(health.updatedText(), "Updated 1 h ago")

        let model = model(try phone(), node: mac, health: health)
        await model.reload()
        XCTAssertEqual(model.mood, "needsInput", "the screen does not wait for the strip")
        XCTAssertTrue(health.stripVisible, "reading the local copy neither clears nor raises the strip")
    }

    /// A phone that never synced this Mac has no pet, and never shows the pet of another Mac.
    func testAnotherMacsPetNeverShows() async throws {
        let agent = try phone()
        try agent.database.apply(changes(pet(mood: "working"), node: "node_00000000000000bb"))
        let neverSynced = model(agent, node: "node_00000000000000cc")
        await neverSynced.reload()
        XCTAssertNil(neverSynced.pet)
        XCTAssertTrue(neverSynced.bubbles.isEmpty)
        XCTAssertTrue(neverSynced.loaded, "the empty state, not an error")
        let noNode = model(agent, node: nil)
        await noNode.reload()
        XCTAssertNil(noNode.pet)
        let other = model(agent, node: "node_00000000000000bb")
        await other.reload()
        XCTAssertEqual(other.mood, "working")
    }

    /// A change the Mac logs shows after the next sync, when the screen reads the database again, and the sprite plays the new mood.
    func testAChangeTheMacLogsShowsAfterTheSync() async throws {
        let agent = try phone()
        let model = model(agent, node: mac)
        await model.reload()
        XCTAssertEqual(model.row.index, PetAnimation.row(forMood: "needsInput", in: model.atlas).index)
        let started = model.moodStarted
        try agent.database.apply(changes(pet(mood: "failed", badge: 0), bubbles: []))
        await model.reload()
        XCTAssertEqual(model.mood, "failed")
        XCTAssertEqual(model.row.index, 5)
        XCTAssertTrue(model.bubbles.isEmpty)
        XCTAssertGreaterThanOrEqual(model.moodStarted, started)
    }

    // MARK: S2

    /// S2: with the Mac unreachable, a trick says the Mac is needed and plays nothing.
    func testATrickSaysItNeedsTheMacWhileTheMacIsUnreachable() async throws {
        let model = model(try phone(), node: mac)
        await model.reload()
        await model.perform(trick: "Wave")
        XCTAssertEqual(model.notice, PetModel.needsMac)
        XCTAssertNil(model.lastTrick)
    }

    /// S2: a bubble button says the Mac is needed, and the bubble stays.
    func testABubbleButtonSaysItNeedsTheMacAndTheBubbleStays() async throws {
        let model = model(try phone(), node: mac)
        await model.reload()
        await model.press(bubble, bubble.actions[0])
        XCTAssertEqual(model.notice, PetModel.needsMac)
        XCTAssertEqual(model.bubbles, [bubble])
    }

    /// The live path stays while the Mac answers: a trick plays, a button closes the bubble on the card at once, and the notice clears.
    func testATrickAndAButtonStillGoToTheMacWhileItAnswers() async throws {
        let server = MockIronPetServer()
        try server.start()
        defer { server.stop() }
        server.bubbles = [bubble]
        let live = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        let model = model(try phone(), node: mac, client: live)
        await model.reload()
        model.notice = PetModel.needsMac
        await model.perform(trick: "Wave")
        XCTAssertEqual(model.lastTrick, "Wave")
        XCTAssertNil(model.notice)
        await model.press(bubble, bubble.actions[0])
        XCTAssertTrue(model.bubbles.isEmpty, "the pressed bubble goes at once, before the next sync")
        XCTAssertNil(model.notice)
    }

    /// A sheet the cache lacks is downloaded from the Mac while it answers, and drawn once it is there.
    func testASheetTheCacheLacksIsDownloadedWhileTheMacAnswers() async throws {
        let server = MockIronPetServer()
        try server.start()
        defer { server.stop() }
        server.setSprite(sheet)
        let empty = directory.appendingPathComponent("empty-assets")
        let live = IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token)
        let model = PetModel(client: live, events: NoEvents(), cache: AssetCache(directory: empty), onUnauthorized: {})
        model.local = LocalPet(database: try phone().database, node: { self.mac })
        model.localOnly = true
        await model.reload()
        XCTAssertNil(model.atlas, "nothing to draw until the download finishes")
        for _ in 0..<300 where model.atlas == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(model.atlas)
    }

    // MARK: S3

    /// S3: the Home Screen widget and the Live Activity get the synced pet, with the Mac unreachable.
    func testThePresenceIsPublishedFromTheSyncedStateWhileTheMacIsUnreachable() async throws {
        let model = model(try phone(), node: mac)
        await model.reload()
        let snapshot = try XCTUnwrap(PetSnapshotStore.load())
        XCTAssertEqual(snapshot.name, "Mochi")
        XCTAssertEqual(snapshot.mood, "needsInput")
        XCTAssertEqual(snapshot.badge, 2)
        XCTAssertTrue(snapshot.needsAttention)
    }

    /// S3: the demo's sample pet never reaches the widget, and a phone with nothing synced publishes nothing.
    func testNothingIsPublishedWithoutASyncedPetOrInTheDemo() async throws {
        let empty = model(try phone([]), node: mac)
        await empty.reload()
        XCTAssertNil(PetSnapshotStore.load())
        let demo = model(try phone(), node: mac)
        demo.publishesPresence = false
        await demo.reload()
        XCTAssertNil(PetSnapshotStore.load())
    }

    // MARK: S4

    /// S4: a Mac that sends no pet state (an older one) leaves the screen empty, without an error and without a snapshot.
    func testAMacThatSendsNoPetStateLeavesTheScreenEmpty() async throws {
        let model = model(try phone([]), node: mac)
        await model.reload()
        XCTAssertNil(model.pet)
        XCTAssertTrue(model.loaded)
        XCTAssertNil(model.lastError)
        XCTAssertEqual(model.mood, "idle")
        XCTAssertTrue(PetModel.notSynced.contains("syncs"))
    }

    /// S4: the events that change the pet each ask for a sync, so the phone has the change soon after the Mac logs it.
    func testEveryEventThatChangesThePetNudgesASync() {
        for kind in [RemoteEvent.petMood, RemoteEvent.bubbleShown, RemoteEvent.bubbleDismissed, RemoteEvent.settingsChanged, RemoteEvent.assetsChanged,
                     RemoteEvent.alertsChanged, RemoteEvent.agentsChanged] {
            XCTAssertTrue(SyncNudge.kinds.contains(kind), kind)
        }
    }

    // MARK: Wiring

    /// The Pet tab reads the phone's database: the paired Mac's screens build the pet model on it, with no event socket of its own.
    func testThePairedMacsPetModelReadsThePhonesDatabase() throws {
        let agent = try phone()
        let pairing = PairedDevice(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:9")!), token: "ipt_x", deviceID: "d1", nodeID: mac, name: "Mac")
        let model = AppModel(store: MemoryCredentialStore(pairing), resumeDefaults: UserDefaults(suiteName: "pet-offline-\(UUID().uuidString)")!)
        let phone = PhoneCore(model: model, agent: agent)
        let live = MacLiveScreens(pairing: pairing, model: model, network: phone.sync.health, sync: phone.sync, database: agent.database, node: { self.mac })
        XCTAssertTrue(live.pet.localOnly)
        XCTAssertNotNil(live.pet.local)
        XCTAssertTrue(live.pet.publishesPresence)
    }
}
