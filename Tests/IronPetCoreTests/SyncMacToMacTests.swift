import XCTest
import IronPetKit
@testable import IronPetCore

/// The Mac as a sync client (#665), with two Macs in one process: Mac A serves through `SyncAPI` (what the remote routes call) behind
/// a JSON round trip, and Mac B runs `SyncClients`, one `SyncLoop` per Mac it paired to, over `MacSyncLocal`. The routes themselves are
/// covered by `MacToMacPairingTests` in the app's tests.
@MainActor
final class SyncMacToMacTests: XCTestCase {
    private var dir: URL!
    private var a: Database!
    private var b: Database!
    private var api: SyncAPI!
    private var peer: ServingMac!
    private var secrets: InMemorySecretStore!
    private var tasksA: TaskStore!
    private var tasksB: TaskStore!
    /// What B's stores do after a pull brought new changes, as `IronPetAPI.syncedChanges` does.
    private var reloadB: () -> Void = {}
    private var clients: SyncClients!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sync-mac-to-mac-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        a = try Database(path: nil, migrations: AppMigrations.all)
        b = try Database(path: nil, migrations: AppMigrations.all)
        tasksA = TaskStore(database: a)
        tasksB = TaskStore(database: b)
        api = SyncAPI(database: a)
        api.applied = { [weak self] in self?.tasksA.reload() }
        peer = ServingMac(api)
        secrets = InMemorySecretStore()
        reloadB = { [weak self] in self?.tasksB.reload() }
        clients = makeClients()
    }

    override func tearDown() async throws {
        clients?.stop()
        SyncFiles.shared = nil
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Helpers

    private func makeClients() -> SyncClients {
        let peer = peer!
        return SyncClients(database: b, secrets: secrets, debounce: .milliseconds(50), reload: { [weak self] in self?.reloadB() },
                           connect: { endpoint, token, node in
                               peer.connected(endpoint: endpoint, token: token, node: node)
                               return peer
                           })
    }

    /// Clients whose requests to forget this Mac go to `forget`, as `DELETE /v1/devices/me` on the other Mac would.
    private func makeClients(interval: Duration = .seconds(60), secrets store: (any SecretStore)? = nil, forget: @escaping SyncClients.Forget) -> SyncClients {
        let peer = peer!
        return SyncClients(database: b, secrets: store ?? secrets, interval: interval, debounce: .milliseconds(50), reload: { [weak self] in self?.reloadB() },
                           connect: { _, _, _ in peer }, forget: forget)
    }

    private func node(_ database: Database) throws -> String { try XCTUnwrap(NodeIdentity.nodeID(in: database)) }
    private func vector(_ database: Database) throws -> SyncVector { try database.read { try SyncExchange.vector($0) } }
    private func changes(_ database: Database) throws -> [Change] {
        BackgroundIO.waitForAll()
        return try database.read { try SyncLog.changes($0) }
    }
    private func own(_ database: Database) throws -> [Change] {
        let node = try node(database)
        return try changes(database).filter { $0.nodeID == node }
    }

    /// What A hands B when the user allows the pairing on A.
    private func pairing(token: String = "ipt_secret", deviceID: String = "dev-b") throws -> PairedDevice {
        PairedDevice(endpoint: ServerEndpoint(baseURL: URL(string: "https://mac-a.local:8443")!, pin: String(repeating: "a", count: 64)),
                     token: token, deviceID: deviceID, nodeID: try node(a), name: "Mac A")
    }

    private func poll(_ timeout: TimeInterval = 5, _ condition: @MainActor () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while try !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    }

    private func file(_ tasks: TaskStore, _ title: String) throws -> TaskSuggestion {
        try XCTUnwrap(tasks.file([TaskSuggestion.Draft(key: title, title: title)], automation: "gmail-watch", name: "Gmail").first?.item)
    }

    // MARK: Pairing and the loop

    /// Scenario 1: after Allow on A, B keeps the peer, starts its loop, and each Mac then holds the other's inbox, memory and agents,
    /// with no wait for the 60 s timer. The token is in the Keychain only.
    func testAPairedMacSyncsBothWaysAtOnce() async throws {
        _ = try file(tasksA, "Reply to Maya")
        _ = try EntityMemoryStore(database: a).remember("Leads payments", scope: .people, person: "Maya", source: "chat:a").get()
        try AgentRegistry(database: a).create(name: "Helper A", agentCli: "claude")
        _ = try file(tasksB, "Book the venue")
        try AgentRegistry(database: b).create(name: "Helper B", agentCli: "claude")

        let record = try clients.add(try pairing())
        XCTAssertEqual(record.direction, .outbound)
        XCTAssertEqual(record.kind, .mac)
        XCTAssertEqual(clients.running, [try node(a)])
        let loop = try XCTUnwrap(clients.loop(for: try node(a)))
        try await poll { loop.lastSynced != nil }

        XCTAssertTrue(tasksB.suggestions.contains { $0.title == "Reply to Maya" }, "B's inbox shows A's item without a relaunch")
        XCTAssertTrue(tasksA.suggestions.contains { $0.title == "Book the venue" }, "A's inbox shows B's item")
        let pagesB = try b.read { try $0.rows("SELECT name FROM memory_entities") }.compactMap { $0[0] as? String }
        XCTAssertTrue(pagesB.contains("Maya"))
        let agentsA = try a.read { try $0.rows("SELECT name FROM agents") }.compactMap { $0[0] as? String }
        let agentsB = try b.read { try $0.rows("SELECT name FROM agents") }.compactMap { $0[0] as? String }
        XCTAssertTrue(agentsA.contains("Helper B"))
        XCTAssertTrue(agentsB.contains("Helper A"))
        XCTAssertEqual(try vector(a), try vector(b))

        XCTAssertEqual(peer.connections.first?.token, "ipt_secret")
        XCTAssertEqual(peer.connections.first?.node, try node(b), "B names its node on the sync routes")
        XCTAssertEqual(peer.connections.first?.endpoint.pin, String(repeating: "a", count: 64))
        XCTAssertEqual(try secrets.get(service: SyncClients.tokenService, account: "dev-b").map { String(decoding: $0, as: UTF8.self) }, "ipt_secret")
        let stored = try XCTUnwrap(clients.peers.peer(nodeID: try node(a)))
        XCTAssertNotNil(stored.lastSuccess, "the loop records its success in the registry")
        XCTAssertEqual(stored.state(), .reachable)
        let dump = try b.read { try $0.rows("SELECT * FROM sync_peers") }.flatMap { $0.map { "\($0 ?? "")" } }
        XCTAssertFalse(dump.contains { $0.contains("ipt_secret") }, "the token is never in the database")
    }

    // MARK: Remove (sync step 3d)

    /// Remove stops the loop and drops the row and the token at once, sends the forget request with the token to A's endpoint, and
    /// keeps what was synced. A run that ends after the removal does not add A back.
    func testRemoveStopsTheLoopDropsTheTokenAndTellsTheOtherMac() async throws {
        let calls = ForgetCalls()
        clients.stop()
        clients = makeClients { endpoint, token in calls.add(endpoint, token) }
        _ = try file(tasksA, "Reply to Maya")
        try clients.add(try pairing())
        let nodeA = try node(a)
        let loop = try XCTUnwrap(clients.loop(for: nodeA))
        try await poll { loop.lastSynced != nil }

        XCTAssertTrue(clients.remove(nodeID: nodeA))
        XCTAssertEqual(clients.running, [])
        XCTAssertNil(clients.peers.peer(nodeID: nodeA))
        await clients.forgetsSettled()
        XCTAssertNil(try secrets.get(service: SyncClients.tokenService, account: "dev-b"))
        let sent = calls.all
        XCTAssertEqual(sent.map(\.token), ["ipt_secret"])
        XCTAssertEqual(sent.first?.endpoint.baseURL.absoluteString, "https://mac-a.local:8443")
        XCTAssertEqual(sent.first?.endpoint.pin, String(repeating: "a", count: 64))
        XCTAssertTrue(clients.pendingForgets().isEmpty)
        XCTAssertNil(try secrets.get(service: SyncClients.forgetService, account: SyncClients.forgetAccount))
        XCTAssertTrue(tasksB.suggestions.contains { $0.title == "Reply to Maya" }, "data already synced stays")

        // A loop's registration records nothing for a peer that is gone.
        try clients.peers.recordSuccess(SyncPeerRecord(nodeID: nodeA, name: "Mac A", kind: .mac, direction: .outbound), at: Date()) { db in
            !(try db.rows("SELECT 1 FROM sync_peers WHERE node_id = ?", [nodeA])).isEmpty
        }
        XCTAssertNil(clients.peers.peer(nodeID: nodeA))
        XCTAssertFalse(clients.remove(nodeID: nodeA), "removing twice does nothing")
    }

    /// Decision 6: while A cannot be reached the request waits in the Keychain, survives a relaunch, and goes out when A answers. A
    /// that answers 401 already forgot B, so that request is done too.
    func testTheForgetRequestWaitsUntilTheOtherMacAnswers() async throws {
        let calls = ForgetCalls()
        calls.fail(URLError(.cannotConnectToHost))
        clients.stop()
        clients = makeClients(interval: .milliseconds(100)) { endpoint, token in
            calls.add(endpoint, token)
            if let error = calls.failure { throw error }
        }
        try clients.add(try pairing())
        let nodeA = try node(a)
        clients.remove(nodeID: nodeA)
        await clients.forgetsSettled()
        XCTAssertNil(clients.peers.peer(nodeID: nodeA), "B forgets A at once")
        XCTAssertEqual(clients.pendingForgets().map(\.deviceID), ["dev-b"])
        XCTAssertEqual(clients.pendingForgets().first?.token, "ipt_secret", "the token waits in the Keychain, not the database")
        let dump = try b.read { try $0.rows("SELECT * FROM sync_peers") }
        XCTAssertTrue(dump.isEmpty)

        // The timer tries again while A is away.
        try await poll { calls.all.count >= 2 }
        XCTAssertEqual(clients.pendingForgets().count, 1)

        // A relaunch: new clients find the request and send it when A answers.
        clients.stop()
        calls.fail(nil)
        let before = calls.all.count
        clients = makeClients(interval: .milliseconds(100)) { endpoint, token in calls.add(endpoint, token) }
        clients.start()
        try await poll { self.clients.pendingForgets().isEmpty }
        XCTAssertTrue(clients.pendingForgets().isEmpty)
        let after = calls.all.count
        XCTAssertGreaterThan(after, before)

        // A second Mac that already revoked B answers 401: done as well.
        try clients.add(try pairing(token: "ipt_two", deviceID: "dev-b2"))
        clients.stop()
        clients = makeClients { _, _ in throw ClientError.unauthorized }
        clients.start()
        try await poll { self.clients.peers.peer(nodeID: nodeA) != nil }
        clients.remove(nodeID: nodeA)
        await clients.forgetsSettled()
        XCTAssertTrue(clients.pendingForgets().isEmpty)
    }

    /// #668, decision 6 from the other side: A removed B, so A answers 401. B forgets A at that run as Remove does (loop, row and
    /// token gone, the Devices page told), sends no forget request, and keeps the data.
    func testAMacThatAnswers401IsForgottenWithoutAForgetRequest() async throws {
        let calls = ForgetCalls()
        clients.stop()
        clients = makeClients(interval: .milliseconds(100)) { endpoint, token in calls.add(endpoint, token) }
        _ = try file(tasksA, "Reply to Maya")
        try clients.add(try pairing())
        let nodeA = try node(a)
        let loop = try XCTUnwrap(clients.loop(for: nodeA))
        try await poll { loop.lastSynced != nil }
        var changes = 0
        clients.onChange = { changes += 1 }

        peer.revoked = true
        loop.syncNow()
        try await poll { self.clients.peers.peer(nodeID: nodeA) == nil }
        try await poll { (try? self.secrets.get(service: SyncClients.tokenService, account: "dev-b")) == nil }

        XCTAssertEqual(clients.running, [])
        XCTAssertNil(clients.peers.peer(nodeID: nodeA))
        XCTAssertNil(try secrets.get(service: SyncClients.tokenService, account: "dev-b"))
        XCTAssertEqual(changes, 1, "the Devices page hears of it")
        await clients.forgetsSettled()
        XCTAssertTrue(calls.all.isEmpty, "A already forgot B")
        XCTAssertTrue(clients.pendingForgets().isEmpty)
        XCTAssertTrue(tasksB.suggestions.contains { $0.title == "Reply to Maya" }, "data already synced stays")
    }

    /// A forget list in the Keychain that no longer decodes is replaced, so Remove still drops the token and keeps the request.
    func testAForgetListThatDoesNotDecodeDoesNotBlockRemove() async throws {
        clients.stop()
        clients = makeClients { _, _ in throw URLError(.cannotConnectToHost) }
        try secrets.set(Data("not a list".utf8), service: SyncClients.forgetService, account: SyncClients.forgetAccount)
        try clients.add(try pairing())
        clients.remove(nodeID: try node(a))
        await clients.forgetsSettled()
        XCTAssertNil(try secrets.get(service: SyncClients.tokenService, account: "dev-b"))
        XCTAssertEqual(clients.pendingForgets().map(\.deviceID), ["dev-b"])
    }

    /// A send to a Mac that does not answer runs outside the queue, so a Remove meanwhile drops its token and keeps its request at once.
    func testRemoveDoesNotWaitForASendThatHangs() async throws {
        let calls = ForgetCalls()
        let release = ForgetCalls()
        clients.stop()
        clients = makeClients { endpoint, token in
            calls.add(endpoint, token)
            while release.all.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            throw URLError(.timedOut)
        }
        let nodeA = try node(a)
        try clients.add(try pairing(token: "ipt_one", deviceID: "dev-one"))
        clients.remove(nodeID: nodeA)
        try await poll { !calls.all.isEmpty }

        try clients.add(try pairing(token: "ipt_two", deviceID: "dev-two"))
        clients.remove(nodeID: nodeA)
        try await poll(1) { self.clients.pendingForgets().count == 2 }
        XCTAssertEqual(Set(clients.pendingForgets().map(\.deviceID)), ["dev-one", "dev-two"])
        XCTAssertNil(try secrets.get(service: SyncClients.tokenService, account: "dev-two"))
        XCTAssertEqual(calls.all.count, 1, "the first send still hangs")

        release.add(calls.all[0].endpoint, "")
        await clients.forgetsSettled()
    }

    /// Decision of #667: at launch B reads the tokens without a Keychain dialog. When the Keychain needs the user (after an update
    /// changed the app's signature), the loop and a waiting forget request wait, `keychainAccessNeeded` is set, and Allow Keychain
    /// access reads them with the dialog and starts them.
    func testALockedKeychainWaitsForAllowKeychainAccess() async throws {
        let calls = ForgetCalls()
        let locked = LockedSecretStore(secrets)
        clients.stop()
        clients = makeClients(secrets: locked) { endpoint, token in
            calls.add(endpoint, token)
            throw URLError(.cannotConnectToHost)
        }
        // One Mac paired out, and one removed whose forget request waits.
        try clients.add(try pairing(token: "ipt_gone", deviceID: "dev-gone"))
        clients.remove(nodeID: try node(a))
        await clients.forgetsSettled()
        try clients.add(try pairing())
        clients.stop()
        let nodeA = try node(a)

        locked.locked = true
        let before = calls.all.count
        clients = makeClients(secrets: locked) { endpoint, token in calls.add(endpoint, token) }
        var changes = 0
        clients.onChange = { changes += 1 }
        clients.start()
        try await poll { self.clients.keychainAccessNeeded }
        await clients.forgetsSettled()
        XCTAssertTrue(clients.keychainAccessNeeded)
        XCTAssertEqual(changes, 1, "the Devices page hears of it")
        XCTAssertEqual(clients.running, [], "no loop before the user allows it")
        XCTAssertEqual(calls.all.count, before, "the forget request waits too")
        XCTAssertEqual(locked.promptedReads, 0, "nothing at launch asked the user")

        await clients.grantKeychainAccess()
        XCTAssertFalse(clients.keychainAccessNeeded)
        XCTAssertEqual(clients.running, [nodeA])
        XCTAssertGreaterThan(locked.promptedReads, 0)
        XCTAssertEqual(calls.all.last?.token, "ipt_gone", "the forget request went out after Allow")
        XCTAssertNil(try secrets.get(service: SyncClients.forgetService, account: SyncClients.forgetAccount),
                     "the answered request left the Keychain, although each read still needs the user")
        XCTAssertFalse(clients.keychainAccessNeeded)
    }

    /// S16 (sync half): with every secret in the one Keychain item, a refused item holds the loop and the Devices page offers the one
    /// button. After the one unlock, `grantKeychainAccess` (what the unlock handler calls) starts the loop with no second prompt.
    func testTheLoopStartsAfterTheOneUnlockOfTheCombinedItem() async throws {
        let locked = LockedSecretStore(InMemorySecretStore())
        let before = CombinedSecretStore(backing: locked, onMainThread: { false })
        clients.stop()
        clients = makeClients(secrets: before) { _, _ in }
        try clients.add(try pairing())
        clients.stop()
        let nodeA = try node(a)

        // A new run after an update: the item needs the user, and the launch read may not ask.
        locked.locked = true
        let combined = CombinedSecretStore(backing: locked, onMainThread: { false })
        clients = makeClients(secrets: combined) { _, _ in }
        clients.start()
        try await poll { self.clients.keychainAccessNeeded }
        XCTAssertTrue(clients.keychainAccessNeeded)
        XCTAssertEqual(clients.running, [], "no loop before the unlock")
        XCTAssertEqual(locked.promptedReads, 0, "launch asked nothing")

        XCTAssertEqual(combined.unlock(), .ready)
        XCTAssertEqual(locked.promptedReads, 1, "the one button asked once")
        await clients.grantKeychainAccess()
        XCTAssertEqual(clients.running, [nodeA])
        XCTAssertFalse(clients.keychainAccessNeeded)
        XCTAssertEqual(locked.promptedReads, 1, "starting the loop asked nothing more")
    }

    /// A change B makes after the first sync reaches A shortly after, through the debounce, not the timer.
    func testALocalChangeOnBReachesAWithoutTheTimer() async throws {
        try clients.add(try pairing())
        let loop = try XCTUnwrap(clients.loop(for: try node(a)))
        try await poll { loop.lastSynced != nil }
        _ = try file(tasksB, "Water the plants")
        try await poll { self.tasksA.suggestions.contains { $0.title == "Water the plants" } }
        XCTAssertTrue(tasksA.suggestions.contains { $0.title == "Water the plants" })
    }

    /// Scenario 2: a long history comes over in pages and the vectors match.
    func testANewlyPairedMacGetsTheWholeHistoryAndTheSameVector() async throws {
        try a.write { db in
            for index in 0..<2_500 {
                try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.inboxItem, id: "item-\(index)", fields: [("title", "Item \(index)")]), agent: nil)
            }
        }
        let report = try await PeerSync.run(local: MacSyncLocal(database: b), peer: peer)
        XCTAssertGreaterThanOrEqual(report.pulled, 2_500)
        XCTAssertGreaterThan(peer.pages, 3)
        XCTAssertEqual(try vector(b), try vector(a))
        let items = try b.read { try $0.rows("SELECT COUNT(*) FROM task_suggestions WHERE id LIKE 'item-%'") }.first?.first as? Int64
        XCTAssertEqual(items, 2_500)
    }

    /// Scenario 3 and 4: a sync cut off part way keeps what it applied, the next run resumes from the vectors, and nothing is applied
    /// twice, lost, or logged on B as B's own.
    func testASyncCutOffHalfwayResumesWithoutRepeatsOrGaps() async throws {
        try a.write { db in
            for index in 0..<600 {
                try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.inboxItem, id: "item-\(index)", fields: [("title", "Item \(index)")]), agent: nil)
            }
        }
        _ = try file(tasksB, "Mine")
        let ownBefore = try own(b)
        let local = MacSyncLocal(database: b)
        peer.failAt = 3
        do {
            _ = try await PeerSync.run(local: local, peer: peer, limit: 100)
            XCTFail("the cut-off run did not fail")
        } catch {}
        let half = try changes(b).count
        XCTAssertGreaterThan(half, ownBefore.count, "the pages before the cut are kept")
        XCTAssertLessThan(try vector(b)[try node(a)] ?? 0, try vector(a)[try node(a)] ?? 0)

        let servedBefore = peer.served
        let report = try await PeerSync.run(local: local, peer: peer, limit: 100)
        let fromA = try changes(a).filter { $0.nodeID == (try? self.node(a)) && !SyncExchange.unsentTypes.contains($0.recordType) }
        XCTAssertEqual(peer.served - servedBefore + (half - ownBefore.count), fromA.count, "the second run asks only for what the first did not get")
        XCTAssertEqual(report.pulled, peer.served - servedBefore)
        XCTAssertEqual(try changes(b).filter { $0.nodeID == (try? self.node(a)) }.map(\.id), fromA.map(\.id), "every change of A once, in order")
        XCTAssertEqual(try own(b).map(\.id), ownBefore.map(\.id), "what came from A is not logged as B's")
        XCTAssertEqual(try vector(b), try vector(a))
    }

    /// Scenario 5: an automation hosted on A shows on B, hosted on A, and B does not run it.
    func testAnAutomationHostedOnAShowsOnBAndDoesNotRunThere() async throws {
        let paths = { (name: String) in
            AutomationPaths(file: self.dir.appendingPathComponent("\(name)/automations.json"), directory: self.dir.appendingPathComponent("\(name)/automations"))
        }
        SyncFiles.shared = SyncFiles(database: a)
        let storeA = AutomationStore(paths: paths("a"), watch: false)
        try storeA.replace([Automation(id: "stretch", name: "Stretch", enabled: true, trigger: .init(type: "interval", minutes: 45, clock: "wall"),
                                       action: .init(type: "bubble", title: "Stretch", body: "Stand up."), createdBy: "user", agentId: "agent_default")],
                           agent: .default)
        // From here the shared log is B's, as in B's process.
        SyncFiles.shared = SyncFiles(database: b)
        let storeB = AutomationStore(paths: paths("b"), watch: false)
        let engine = AutomationEngine(env: AutomationEngine.Environment(now: Date.init, calendar: Calendar(identifier: .gregorian)))
        let service = AutomationService(store: storeB, engine: engine, database: b)
        reloadB = { [weak self] in
            self?.tasksB.reload()
            storeB.applySynced()
        }

        try clients.add(try pairing())
        try await poll { storeB.automations.contains { $0.id == "stretch" } }

        let synced = try XCTUnwrap(storeB.automations.first { $0.id == "stretch" })
        XCTAssertEqual(synced.host, try node(a))
        XCTAssertFalse(service.engine.automations.contains { $0.id == "stretch" }, "B's runner leaves it to A")
    }

    /// Scenario 1, the file-backed types: a dashboard made on A shows on B, and a memory page and an automation made on B reach A, the
    /// automation hosted on B. Both Macs share one process, so `SyncFiles.shared` is set to whichever Mac writes its files.
    func testDashboardsGoFromAToBAndMemoryAndAutomationsFromBToA() async throws {
        let dashboards = { (name: String) in DashboardPaths(root: self.dir.appendingPathComponent("\(name)/dashboards")) }
        let automations = { (name: String) in
            AutomationPaths(file: self.dir.appendingPathComponent("\(name)/automations.json"), directory: self.dir.appendingPathComponent("\(name)/automations"))
        }
        SyncFiles.shared = SyncFiles(database: a)
        let dashboardsA = DashboardStore(paths: dashboards("a"), watch: false)
        try dashboardsA.create(id: "work", manifest: DashboardManifest(title: "Work", icon: "chart.bar", color: "blue", capabilities: DashboardCapabilities()),
                               script: "function render() { return 'a' }")
        let automationsA = AutomationStore(paths: automations("a"), watch: false)

        SyncFiles.shared = SyncFiles(database: b)
        let dashboardsB = DashboardStore(paths: dashboards("b"), watch: false)
        let automationsB = AutomationStore(paths: automations("b"), watch: false)
        try automationsB.replace([Automation(id: "tea", name: "Tea", enabled: true, trigger: .init(type: "interval", minutes: 60, clock: "wall"),
                                             action: .init(type: "bubble", title: "Tea", body: "Make tea."), createdBy: "user", agentId: "agent_default")],
                                 agent: .default)
        _ = try EntityMemoryStore(database: b).remember("Runs the Berlin office", scope: .people, person: "Jonas", source: "chat:b").get()
        reloadB = { [weak self] in
            self?.tasksB.reload()
            dashboardsB.scheduleSynced()
        }

        try clients.add(try pairing())
        try await poll { dashboardsB.dashboard("work") != nil }
        XCTAssertEqual(dashboardsB.dashboard("work")?.manifest.title, "Work")
        XCTAssertEqual(dashboardsB.dashboard("work")?.script, "function render() { return 'a' }")

        try await poll { (try? self.vector(self.a)) == (try? self.vector(self.b)) }
        let pagesA = try a.read { try $0.rows("SELECT name FROM memory_entities") }.compactMap { $0[0] as? String }
        XCTAssertTrue(pagesA.contains("Jonas"), "B's memory page reached A")
        // A's own process writes its automations file after the push; here A's log becomes the shared one for that.
        SyncFiles.shared = SyncFiles(database: a)
        automationsA.applySynced()
        let tea = try XCTUnwrap(automationsA.automations.first { $0.id == "tea" })
        XCTAssertEqual(tea.host, try node(b), "an automation made on B is hosted on B, on A too")
    }

    // MARK: One connection per pair, and launch

    func testAMacThatPairedToThisOneOrThisMacItselfIsRefused() async throws {
        try clients.peers.upsert(SyncPeerRecord(nodeID: try node(a), name: "Mac A", kind: .mac, direction: .inbound, deviceID: "theirs"))
        XCTAssertThrowsError(try clients.add(try pairing())) { error in
            XCTAssertEqual((error as? SyncClients.Refused)?.message, "Mac A already syncs with this Mac, because it paired to this Mac.")
        }
        XCTAssertEqual(clients.running, [], "the Mac that serves does not connect back")
        XCTAssertNil(try secrets.get(service: SyncClients.tokenService, account: "dev-b"))

        var own = try pairing()
        own.nodeID = try node(b)
        XCTAssertThrowsError(try clients.add(own))
        var unnamed = try pairing()
        unnamed.nodeID = nil
        XCTAssertThrowsError(try clients.add(unnamed))
        XCTAssertEqual(clients.running, [])
    }

    /// At launch a loop starts for each outbound peer whose token is in the Keychain, and none for inbound peers.
    func testLaunchStartsALoopForEachMacThisOnePairedTo() async throws {
        try clients.add(try pairing())
        clients.stop()
        try clients.peers.upsert(SyncPeerRecord(nodeID: "node_phone", name: "Phone", kind: .phone, direction: .inbound, deviceID: "phone-1"))
        try clients.peers.upsert(SyncPeerRecord(nodeID: "node_lost", name: "Lost", kind: .mac, direction: .outbound, deviceID: "lost",
                                                endpoint: URL(string: "https://lost.local:8443")))

        let relaunched = makeClients()
        relaunched.start()
        try await poll { !relaunched.running.isEmpty }
        XCTAssertEqual(relaunched.running, [try node(a)], "no loop for an inbound peer, nor for an outbound one without a token")
        relaunched.stop()
    }

    /// Pairing the same Mac again swaps the token: the old one leaves the Keychain.
    func testPairingTheSameMacAgainReplacesItsToken() async throws {
        try clients.add(try pairing(token: "ipt_one", deviceID: "dev-1"))
        try clients.add(try pairing(token: "ipt_two", deviceID: "dev-2"))
        XCTAssertNil(try secrets.get(service: SyncClients.tokenService, account: "dev-1"))
        XCTAssertNotNil(try secrets.get(service: SyncClients.tokenService, account: "dev-2"))
        XCTAssertEqual(clients.peers.all().filter { $0.direction == .outbound }.map(\.deviceID), ["dev-2"])
        XCTAssertEqual(clients.running.count, 1)
    }

    /// A page that carries a change of B's own node is refused before anything of it is applied.
    func testAPageWithAChangeOfThisMacsOwnNodeIsRefused() async throws {
        _ = try file(tasksB, "Mine")
        let mine = try own(b)
        let before = try changes(b)
        XCTAssertThrowsError(try MacSyncLocal(database: b).apply(mine, now: Date()))
        XCTAssertEqual(try changes(b), before)
    }
}

/// Mac A as Mac B's loop sees it: `SyncAPI` behind a JSON round trip of each page and push, as on the wire. It records each connection
/// B made, counts what it served, and can fail one request.
private final class ServingMac: SyncPeer, @unchecked Sendable { // `state` is touched only under `lock`.
    struct Connection { var endpoint: ServerEndpoint; var token: String; var node: String? }

    private let api: SyncAPI
    private let lock = NSLock()
    private var state = (calls: 0, pages: 0, served: 0, failAt: Int?.none, revoked: false, connections: [Connection]())

    init(_ api: SyncAPI) { self.api = api }

    var pages: Int { lock.withLock { state.pages } }
    var served: Int { lock.withLock { state.served } }
    var connections: [Connection] { lock.withLock { state.connections } }
    var failAt: Int? {
        get { lock.withLock { state.failAt } }
        set { lock.withLock { state.failAt = newValue } }
    }
    /// A revoked B's token: every request answers 401.
    var revoked: Bool {
        get { lock.withLock { state.revoked } }
        set { lock.withLock { state.revoked = newValue } }
    }

    func connected(endpoint: ServerEndpoint, token: String, node: String?) {
        lock.withLock { state.connections.append(Connection(endpoint: endpoint, token: token, node: node)) }
    }

    private func call() throws {
        if revoked { throw ClientError.unauthorized }
        let fails: Bool = lock.withLock {
            state.calls += 1
            return state.calls == state.failAt
        }
        if fails { throw URLError(.networkConnectionLost) }
    }

    private static func wire<T: Codable>(_ value: T) throws -> T {
        try WireJSON.makeDecoder().decode(T.self, from: try WireJSON.makeEncoder().encode(value))
    }

    func syncChanges(since vector: SyncVector, limit: Int?, stream: SyncStream) async throws -> SyncPage {
        try call()
        let api = api
        let page = try await MainActor.run { try api.changes(since: vector, limit: limit, stream: stream) }
        lock.withLock {
            state.pages += 1
            state.served += page.changes.count
        }
        return try Self.wire(page)
    }

    func pushChanges(_ push: SyncPush) async throws -> SyncPushResult {
        try call()
        let sent = try Self.wire(push)
        let api = api
        return try Self.wire(try await MainActor.run { try api.push(sent) })
    }
}

/// The forget requests a test's `SyncClients` sent, and the error the next ones throw.
private final class ForgetCalls: @unchecked Sendable { // `state` is touched only under `lock`.
    struct Call { var endpoint: ServerEndpoint; var token: String }
    private let lock = NSLock()
    private var state = (all: [Call](), failure: (any Error)?.none)

    var all: [Call] { lock.withLock { state.all } }
    var failure: (any Error)? { lock.withLock { state.failure } }
    func add(_ endpoint: ServerEndpoint, _ token: String) { lock.withLock { state.all.append(Call(endpoint: endpoint, token: token)) } }
    func fail(_ error: (any Error)?) { lock.withLock { state.failure = error } }
}

/// A Keychain that, while `locked`, needs the user for every read: a read that forbids the dialog throws `interactionNeeded`, and
/// one that allows it counts as the user's Allow.
private final class LockedSecretStore: SecretStore, @unchecked Sendable { // `state` is touched only under `lock`.
    private let base: InMemorySecretStore
    private let lock = NSLock()
    private var state = (locked: false, promptedReads: 0)

    init(_ base: InMemorySecretStore) { self.base = base }

    var locked: Bool {
        get { lock.withLock { state.locked } }
        set { lock.withLock { state.locked = newValue } }
    }
    var promptedReads: Int { lock.withLock { state.promptedReads } }

    func get(service: String, account: String) throws -> Data? { try get(service: service, account: account, allowingPrompt: true) }
    func get(service: String, account: String, allowingPrompt: Bool) throws -> Data? {
        let value = try base.get(service: service, account: account)
        guard value != nil else { return nil }
        let isLocked = locked
        if isLocked, !allowingPrompt { throw SecretStoreError.interactionNeeded }
        if isLocked { lock.withLock { state.promptedReads += 1 } }
        return value
    }
    func set(_ value: Data, service: String, account: String) throws { try base.set(value, service: service, account: account) }
    func delete(service: String, account: String) throws { try base.delete(service: service, account: account) }
}
