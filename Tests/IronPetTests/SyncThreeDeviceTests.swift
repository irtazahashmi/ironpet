import XCTest
@testable import IronPetKit
@testable import IronPet
@testable import IronPetCore

/// Sync step 3 end to end (#668) with three devices in one process: Mac A and Mac B each serve the real remote API on loopback, and a
/// standalone phone (`StandaloneDatabase`) pairs through `/v1/pair` with `PairingFlow` and runs one `SyncLoop` per Mac in `SyncLoops`,
/// over `IronPetClient`, as `StandaloneSync` does in the app. A Mac pairs to the other with the pasted link (`pairWithMac`), as the
/// Devices page does. Each test names the acceptance scenario of the step it covers.
///
/// Automations and dashboards live in files that `SyncFiles.shared` writes for one process, so their Mac to Mac case is in
/// `SyncMacToMacTests`, which switches that log per Mac. The phone's Devices rows are iOS code, tested in `StandaloneModeTests`; here
/// the phone's side is the `sync_peers` state those rows read.
@MainActor
final class SyncThreeDeviceTests: XCTestCase {
    private var macA: RemoteServerHarness!
    private var macB: RemoteServerHarness!
    private var directory: URL!
    private var phone: StandaloneDatabase!
    /// The phone's Keychain list, in pairing order.
    private var pairings: [PairedDevice] = []
    private var loops: SyncLoops!
    /// The phone's requests to forget it, as `AppModel.forgets` keeps them in the Keychain.
    private var forgets: PendingForgets!

    override func setUp() async throws {
        macA = RemoteServerHarness()
        macB = RemoteServerHarness()
        try await macA.start()
        try await macB.start()
        macA.api.attach(syncClients: InMemorySecretStore(), database: macA.database)
        macB.api.attach(syncClients: InMemorySecretStore(), database: macB.database)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sync-three-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        phone = StandaloneDatabase(directory: directory.appendingPathComponent("phone", isDirectory: true))
        pairings = []
        forgets = PendingForgets(storage: InMemoryPendingForgets(), interval: .milliseconds(100))
        let phone = phone!
        loops = SyncLoops { [weak self] device in
            let loop = SyncLoop(local: phone, peer: IronPetClient(endpoint: device.endpoint, token: device.token, node: phone.nodeID),
                                interval: .seconds(60), debounce: .milliseconds(50),
                                registration: SyncLoop.Registration(store: phone.peers, device: device))
            loop.onUnauthorized = { Task { await self?.revokedOnPhone(device.deviceID) } }
            return loop
        }
    }

    override func tearDown() async throws {
        ChatDevices.shared = nil
        loops?.stop()
        forgets?.stop()
        macA?.api.syncClients?.stop()
        macB?.api.syncClients?.stop()
        await macA?.stop()
        await macB?.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Helpers

    private func node(_ database: Database) throws -> String { try XCTUnwrap(NodeIdentity.nodeID(in: database)) }
    private func node(_ mac: RemoteServerHarness) throws -> String { try node(mac.database) }
    private func phoneNode() throws -> String { try XCTUnwrap(phone.nodeID) }
    private func vector(_ database: Database) throws -> SyncVector { try database.read { try SyncExchange.vector($0) } }

    private func poll(_ timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line,
                      _ condition: @MainActor () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while try await !condition() {
            guard Date() < deadline else { return XCTFail("the condition did not hold within \(timeout) s", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The pairing link of `mac`, as Copy pairing link puts it on the clipboard, over loopback.
    private func link(_ mac: RemoteServerHarness) throws -> String {
        try XCTUnwrap(RemoteController.pairingLink(baseURL: "http://127.0.0.1:\(mac.port)", code: mac.service.newPairingCode(), pin: false))
    }

    /// Waits for the Allow bubble on `mac` and presses Allow.
    private func allow(on mac: RemoteServerHarness) async throws {
        let prefix = Announcer.remotePairingID("")
        try await poll { mac.api.bubbles.list().contains { $0.id.hasPrefix(prefix) } }
        let bubble = try XCTUnwrap(mac.api.bubbles.list().first { $0.id.hasPrefix(prefix) }, "no pairing bubble")
        try mac.pressBubble(String(bubble.id.dropFirst(prefix.count)), "Allow")
    }

    /// `client` pastes the link of `server` on its Devices page and the user allows it on `server`. Returns once the first sync of
    /// `client`'s loop finished.
    private func pairMac(_ client: RemoteServerHarness, to server: RemoteServerHarness) async throws {
        let text = try link(server)
        let pairing = Task { try await client.controller.pairWithMac(link: text) }
        try await allow(on: server)
        _ = try await pairing.value
        let loop = try XCTUnwrap(client.api.syncClients?.loop(for: try node(server)))
        try await poll { loop.lastSynced != nil }
        XCTAssertNil(loop.lastError)
    }

    /// The phone scans `mac`'s code from standalone Settings, the user allows it on the Mac, and the phone keeps the pairing and starts
    /// its loop, as `StandaloneSync.add` does. Returns once that loop's first sync finished.
    @discardableResult
    private func pairPhone(with mac: RemoteServerHarness) async throws -> PairedDevice {
        let flow = PairingFlow(link: try PairingLink(parsing: try link(mac)), deviceName: "Ana's phone", nodeID: phone.nodeID, kind: .phone,
                               pollInterval: .milliseconds(20))
        let pairing = Task { try await flow.run() }
        try await allow(on: mac)
        let device = try await pairing.value
        pairings.append(device)
        follow()
        let loop = try XCTUnwrap(loops.loop(deviceID: device.deviceID))
        try await poll { loop.lastSynced != nil }
        XCTAssertNil(loop.lastError)
        return device
    }

    /// As `StandaloneSync.follow`: the known Macs go into `sync_peers` and the loops match the list.
    private func follow() {
        for record in pairings.compactMap(\.peerRecord) { try? phone.peers.upsert(record) }
        loops.update(pairings)
        loops.start()
    }

    /// As `StandaloneSync.remove` and `AppModel.forget`: the pairing goes, the Mac is asked to forget this phone (and asked again
    /// while it cannot be reached), its loop stops and its row goes.
    private func removeOnPhone(_ device: PairedDevice) async {
        pairings.removeAll { $0.deviceID == device.deviceID }
        forgets.add(device)
        await loops.removeAndWait(deviceID: device.deviceID)
        for record in phone.peers.all() where record.deviceID == device.deviceID || record.nodeID == device.nodeID {
            phone.peers.remove(nodeID: record.nodeID)
        }
        await forgets.settled()
    }

    /// As `StandaloneSync.revoked`: the Mac answered 401, so the phone drops the pairing, its loop and its row, and sends nothing.
    private func revokedOnPhone(_ deviceID: String) async {
        guard let device = pairings.first(where: { $0.deviceID == deviceID }) else { return }
        pairings.removeAll { $0.deviceID == deviceID }
        await loops.removeAndWait(deviceID: deviceID)
        for record in phone.peers.all() where record.deviceID == deviceID || record.nodeID == device.nodeID {
            phone.peers.remove(nodeID: record.nodeID)
        }
    }

    private func phoneLoop(_ device: PairedDevice) throws -> SyncLoop { try XCTUnwrap(loops.loop(deviceID: device.deviceID)) }

    private func addOnPhone(_ id: String, _ title: String) async throws {
        try await LocalInboxRemote(database: phone).deliver(QueuedInboxItem(id: id, title: title))
    }

    private func phoneTitles() async throws -> [String] { try await LocalInboxRemote(database: phone).items().map(\.title) }

    @discardableResult
    private func suggest(_ mac: RemoteServerHarness, _ title: String) -> TaskSuggestion? {
        mac.api.tasks.suggest(SuggestTaskRequest(draft: .init(key: title, title: title, due: nil), kind: .pr, sourceRef: "pr:\(title)")).first
    }

    private func titles(_ mac: RemoteServerHarness) -> [String] { mac.api.tasks.suggestions.map(\.title) }

    private func names(_ mac: RemoteServerHarness, _ sql: String) throws -> [String] {
        try mac.database.read { try $0.rows(sql) }.compactMap { $0[0] as? String }
    }

    /// Node and agent of an inbox row on `mac`.
    private func stamp(_ mac: RemoteServerHarness, item id: String) throws -> (node: String?, agent: String?) {
        let row = try XCTUnwrap(try mac.database.read { try $0.rows("SELECT node_id, agent_id FROM task_suggestions WHERE id = ?", [id]) }.first)
        return (row[0] as? String, row[1] as? String)
    }

    // MARK: Scenario 1: two Macs pair with a pasted link

    /// B pastes A's link and the user allows it on A: each Mac shows the other's inbox, tasks, notifications, memory and agents well
    /// within 60 s, as B's loop runs at once, not on its timer. A phone of A keeps syncing and gets B's data through A.
    func testTwoMacsPairedWithAPastedLinkShowEachOthersDataAtOnce() async throws {
        let device = try await pairPhone(with: macA)
        suggest(macA, "Reply to Maya")
        let finished = try XCTUnwrap(suggest(macA, "Send the invoice"))
        _ = NotificationStore(database: macA.database).add(NotificationDraft(title: "Build failed on A"))
        macA.database.waitForPendingWrites()
        _ = try EntityMemoryStore(database: macA.database).remember("Leads payments", scope: .people, person: "Maya", source: "chat:a").get()
        try AgentRegistry(database: macA.database).create(name: "Helper A", agentCli: "claude")
        suggest(macB, "Book the venue")
        _ = NotificationStore(database: macB.database).add(NotificationDraft(title: "Deploy done on B"))
        macB.database.waitForPendingWrites()
        _ = try EntityMemoryStore(database: macB.database).remember("Runs the Berlin office", scope: .people, person: "Jonas", source: "chat:b").get()
        try AgentRegistry(database: macB.database).create(name: "Helper B", agentCli: "claude")

        let started = Date()
        try await pairMac(macB, to: macA)
        try await poll { try self.vector(self.macA.database) == (try self.vector(self.macB.database)) }
        try await poll { self.titles(self.macA).contains("Book the venue") }
        XCTAssertLessThan(Date().timeIntervalSince(started), 60)

        XCTAssertTrue(titles(macB).contains("Reply to Maya"), "B's inbox shows A's item")
        XCTAssertTrue(titles(macA).contains("Book the venue"), "A's inbox shows B's item")
        XCTAssertTrue(titles(macB).contains("Send the invoice"))
        let onB = await NotificationStore(database: macB.database).list()
        let onA = await NotificationStore(database: macA.database).list()
        XCTAssertTrue(onB.contains { $0.title == "Build failed on A" })
        XCTAssertTrue(onA.contains { $0.title == "Deploy done on B" })
        XCTAssertTrue(try names(macB, "SELECT name FROM memory_entities").contains("Maya"))
        XCTAssertTrue(try names(macA, "SELECT name FROM memory_entities").contains("Jonas"))
        XCTAssertTrue(try names(macB, "SELECT name FROM agents").contains("Helper A"))
        XCTAssertTrue(try names(macA, "SELECT name FROM agents").contains("Helper B"))

        // A task done on A leaves B's list at B's next run. The test fires B's 60 s timer by hand.
        try macA.api.tasks.done(finished.id)
        macB.api.syncClients?.syncAll()
        try await poll { !self.titles(self.macB).contains("Send the invoice") }
        XCTAssertFalse(titles(macB).contains("Send the invoice"), "a task done on A is done on B")

        // The phone paired to A before goes on, and its next sync brings B's item through A.
        try phoneLoop(device).syncNow()
        try await poll { try await self.phoneTitles().contains("Book the venue") }
        let onPhone = try await phoneTitles()
        XCTAssertTrue(onPhone.contains("Book the venue"))
    }

    // MARK: Scenario 2: a change passed on through a Mac

    /// The phone is paired to A and A to B. An item added on the phone reaches A by the phone's push and goes on to B by A's loop,
    /// with the phone's node and agent on both Macs. B never talks to the phone.
    func testAnItemAddedOnThePhoneReachesTheMacItsMacPairedToStampedWithThePhone() async throws {
        try await pairPhone(with: macA)
        try await pairMac(macA, to: macB)

        try await addOnPhone("phone-1", "Call Maya")
        try await poll { self.titles(self.macB).contains("Call Maya") }

        XCTAssertTrue(titles(macA).contains("Call Maya"))
        XCTAssertTrue(titles(macB).contains("Call Maya"), "B shows it after the phone's sync with A and A's with B")
        let phoneNode = try phoneNode()
        for mac in [macA!, macB!] {
            let stamp = try stamp(mac, item: "phone-1")
            XCTAssertEqual(stamp.node, phoneNode)
            XCTAssertEqual(stamp.agent, "\(phoneNode)/agent_default")
        }
        XCTAssertNil(macB.service.store.peers.peer(nodeID: phoneNode), "B lists only its direct peers")
        XCTAssertEqual(macB.service.devices.count, 1, "only A holds a token of B")

        // And back: an item filed on B reaches the phone through A. B only serves A, so A's loop picks it up on its next run, at the
        // latest on its 60 s timer, which the test fires by hand.
        suggest(macB, "Book the venue")
        macA.api.syncClients?.syncAll()
        try await poll { self.titles(self.macA).contains("Book the venue") }
        try phoneLoop(try XCTUnwrap(pairings.first)).syncNow()
        try await poll { try await self.phoneTitles().contains("Book the venue") }
        let onPhone = try await phoneTitles()
        XCTAssertTrue(onPhone.contains("Book the venue"))
    }

    // MARK: Scenario 3: a new Mac gets the whole history

    /// A has a long history of its own and the phone's. B pairs to A, and when its first sync ends B has every change, the phone's
    /// included, and the same vector as A.
    func testANewlyPairedMacGetsTheWholeHistoryOfItsPeerAndTheSameVector() async throws {
        try await pairPhone(with: macA)
        for index in 0..<20 { try await addOnPhone("phone-\(index)", "Phone item \(index)") }
        try await poll { self.titles(self.macA).filter { $0.hasPrefix("Phone item") }.count == 20 }
        try macA.database.write { db in
            for index in 0..<2_500 {
                try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.inboxItem, id: "old-\(index)", fields: [("title", "Old item \(index)")]), agent: nil)
            }
        }

        try await pairMac(macB, to: macA)
        try await poll { try self.vector(self.macB.database) == (try self.vector(self.macA.database)) }

        XCTAssertEqual(try vector(macB.database), try vector(macA.database))
        XCTAssertEqual(try vector(macB.database)[try phoneNode()], try vector(macA.database)[try phoneNode()], "the phone's changes came too")
        let old = try macB.database.read { try $0.rows("SELECT COUNT(*) FROM task_suggestions WHERE id LIKE 'old-%'") }.first?.first as? Int64
        XCTAssertEqual(old, 2_500)
        let fromPhone = try macB.database.read { try $0.rows("SELECT COUNT(*) FROM task_suggestions WHERE node_id = ?", [try self.phoneNode()]) }
        XCTAssertEqual(fromPhone.first?.first as? Int64, 20)
    }

    // MARK: Scenario 4: a standalone phone pairs with two Macs

    /// The phone pairs with A and then with B from Settings and syncs with both. As the two Macs are not paired, the phone carries each
    /// Mac's items to the other.
    func testAPhonePairedWithTwoMacsSyncsWithBoth() async throws {
        suggest(macA, "From A")
        suggest(macB, "From B")
        try await pairPhone(with: macA)
        try await pairPhone(with: macB)
        XCTAssertEqual(loops.deviceIDs, pairings.map(\.deviceID))

        try await addOnPhone("phone-1", "From the phone")
        try await poll { self.titles(self.macA).contains("From B") && self.titles(self.macB).contains("From A") }
        try await poll { self.titles(self.macA).contains("From the phone") && self.titles(self.macB).contains("From the phone") }

        XCTAssertTrue(titles(macA).contains("From B"), "B's item reaches A through the phone")
        XCTAssertTrue(titles(macB).contains("From A"))
        XCTAssertTrue(titles(macA).contains("From the phone"))
        XCTAssertTrue(titles(macB).contains("From the phone"))
        let onPhone = try await phoneTitles()
        XCTAssertTrue(Set(["From A", "From B", "From the phone"]).isSubset(of: Set(onPhone)))
        XCTAssertEqual(Set(phone.peers.all().map(\.nodeID)), [try node(macA), try node(macB)])
        for mac in [macA!, macB!] {
            let record = try XCTUnwrap(mac.service.store.peers.peer(nodeID: try phoneNode()))
            XCTAssertEqual(record.kind, .phone)
            XCTAssertEqual(record.direction, .inbound)
            XCTAssertNotNil(record.lastSuccess)
        }
    }

    // MARK: Scenario 5: status in each device's list

    /// The phone pairs with A, and B pairs to A. Each device lists its direct peers as reachable. When B stops answering, the phone and A
    /// still list each other as reachable; once the last success is over 2 minutes old, a peer is "Unreachable since" that success.
    func testEachDeviceListsItsDirectPeersWithTheirStatus() async throws {
        try await pairPhone(with: macA)
        try await pairMac(macB, to: macA)
        let nodeA = try node(macA), nodeB = try node(macB), phoneNode = try phoneNode()

        // The phone: this phone, then A. B is not its peer.
        XCTAssertEqual(phone.peers.all().map(\.nodeID), [nodeA])
        XCTAssertEqual(phone.peers.all().map { $0.state() }, [.reachable])
        XCTAssertEqual(SyncPeerState.reachable.label(), "Reachable")

        // A: the phone and B paired to it.
        macA.controller.refreshDevices()
        XCTAssertEqual(macA.controller.rows.count, 2)
        XCTAssertEqual(Set(macA.service.store.peers.all().map(\.nodeID)), [phoneNode, nodeB])
        XCTAssertEqual(macA.controller.rows.map(\.state), [.reachable, .reachable])
        XCTAssertEqual(macA.controller.rows.map { PairedDevices.statusText($0.state, now: self.macA.service.currentTime) }, ["Reachable", "Reachable"])

        // B: A, which it paired to.
        macB.controller.refreshDevices()
        XCTAssertEqual(macB.controller.rows.count, 1)
        let peerA = try XCTUnwrap(macB.api.syncClients?.peers.peer(nodeID: nodeA))
        XCTAssertEqual(macB.controller.rows.first?.link, .outbound(peerA))
        XCTAssertEqual(peerA.state(), .reachable)

        // A stops answering. B's next run fails and marks A unreachable since the last success, which is still recent.
        await macA.stop()
        let loopB = try XCTUnwrap(macB.api.syncClients?.loop(for: nodeA))
        loopB.syncNow()
        try await poll { loopB.lastError != nil }
        let failed = try XCTUnwrap(macB.api.syncClients?.peers.peer(nodeID: nodeA))
        XCTAssertEqual(failed.unreachableSince, peerA.lastSuccess)
        XCTAssertEqual(failed.state(), .reachable, "reachable until the last success is 2 minutes old")
        let later = Date().addingTimeInterval(SyncPeerRecord.reachableWindow + 1)
        let since = try XCTUnwrap(peerA.lastSuccess)
        XCTAssertEqual(failed.state(now: later), .unreachable(since: since))
        XCTAssertEqual(PairedDevices.statusText(failed.state(now: later), now: later),
                       "Unreachable since \(PairedDevices.moment(since, now: later))")

        // The phone's run fails the same way, and its line reads "Unreachable since" once 2 minutes pass.
        let loopPhone = try phoneLoop(try XCTUnwrap(pairings.first))
        loopPhone.syncNow()
        try await poll { loopPhone.lastError != nil }
        let onPhone = try XCTUnwrap(phone.peers.peer(nodeID: nodeA))
        let phoneSince = try XCTUnwrap(onPhone.lastSuccess)
        XCTAssertEqual(onPhone.unreachableSince, phoneSince)
        XCTAssertEqual(onPhone.state(now: phoneSince.addingTimeInterval(121)), .unreachable(since: phoneSince))
        XCTAssertTrue(onPhone.state(now: phoneSince.addingTimeInterval(121)).label(now: phoneSince).hasPrefix("Unreachable since today "))

        // On A, which runs on the harness clock, both devices turn unreachable 2 minutes after their last sync.
        macA.clock.advance(SyncPeerRecord.reachableWindow + 1)
        macA.controller.refreshDevices()
        XCTAssertTrue(macA.controller.rows.allSatisfy { if case .unreachable(since: _?) = $0.state { true } else { false } })
        XCTAssertTrue(macA.controller.rows.allSatisfy {
            PairedDevices.statusText($0.state, now: self.macA.service.currentTime).hasPrefix("Unreachable since ")
        })
    }

    // MARK: Scenario 6: remove

    /// The phone removes A: its loop stops, A forgets the phone (token revoked, row gone), the phone keeps what A synced, and it goes on
    /// syncing with B. A gets nothing more from the phone.
    func testThePhoneRemovesAMacAndTheMacForgetsIt() async throws {
        suggest(macA, "From A")
        let deviceA = try await pairPhone(with: macA)
        try await pairPhone(with: macB)
        let phoneNode = try phoneNode()
        XCTAssertNotNil(macA.service.store.peers.peer(nodeID: phoneNode))

        await removeOnPhone(deviceA)

        XCTAssertNil(loops.loop(deviceID: deviceA.deviceID))
        XCTAssertEqual(phone.peers.all().map(\.nodeID), [try node(macB)])
        XCTAssertEqual(macA.service.devices, [], "A revoked the phone's token")
        XCTAssertNil(macA.service.store.peers.peer(nodeID: phoneNode), "A forgot the phone")
        let kept = try await phoneTitles()
        XCTAssertTrue(kept.contains("From A"), "data already synced stays on the phone")

        try await addOnPhone("after", "After the removal")
        try await poll { self.titles(self.macB).contains("After the removal") }
        XCTAssertTrue(titles(macB).contains("After the removal"))
        XCTAssertFalse(titles(macA).contains("After the removal"), "the two no longer sync")

        // The old token no longer works on A.
        do {
            _ = try await IronPetClient(endpoint: deviceA.endpoint, token: deviceA.token, node: phoneNode).syncChanges(since: [:])
            XCTFail("A still served the removed phone")
        } catch ClientError.unauthorized {}
    }

    /// Decision 6 for the phone: it removes A while A is off. The request waits on the phone, goes out again on its timer, and when A is
    /// back on the same address, A forgets the phone. Until then A still lists it.
    func testThePhoneRemovesAMacThatIsAwayAndTheMacForgetsItWhenBack() async throws {
        let deviceA = try await pairPhone(with: macA)
        let phoneNode = try phoneNode()
        let port = macA.port
        await macA.stop()

        forgets.start()
        await removeOnPhone(deviceA)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(forgets.pending.map(\.deviceID), [deviceA.deviceID], "the request waits while A is away")
        XCTAssertNil(loops.loop(deviceID: deviceA.deviceID))
        XCTAssertNotNil(macA.service.store.peers.peer(nodeID: phoneNode), "A has not heard yet")

        try await macA.controller.server!.start(port: port)
        try await poll { self.forgets.pending.isEmpty }
        XCTAssertTrue(forgets.pending.isEmpty)
        XCTAssertEqual(macA.service.devices, [], "A revoked the phone's token")
        XCTAssertNil(macA.service.store.peers.peer(nodeID: phoneNode), "A forgot the phone")
    }

    /// B removes A while the phone is paired to A: B stops syncing with A, A forgets B, and the phone keeps syncing with A. What B got
    /// from the phone through A stays on B.
    func testAMacRemovesTheMacItPairedToAndThePhoneOfThatMacGoesOn() async throws {
        try await pairPhone(with: macA)
        try await pairMac(macB, to: macA)
        try await addOnPhone("phone-1", "Before")
        // A only serves B, so B's loop pulls the phone's item on its next run; the test fires its 60 s timer by hand.
        try await poll { self.titles(self.macA).contains("Before") }
        macB.api.syncClients?.syncAll()
        try await poll { self.titles(self.macB).contains("Before") }
        let nodeA = try node(macA), nodeB = try node(macB)
        let clients = try XCTUnwrap(macB.api.syncClients)

        macB.controller.remove(peer: nodeA)
        await clients.forgetsSettled()

        XCTAssertEqual(clients.running, [])
        XCTAssertNil(macA.service.store.peers.peer(nodeID: nodeB), "A forgot B")
        XCTAssertEqual(macA.service.devices.map(\.kind), [.phone], "the phone's token on A stays")
        XCTAssertTrue(titles(macB).contains("Before"), "data already synced stays on B")

        try await addOnPhone("phone-2", "After")
        try await poll { self.titles(self.macA).contains("After") }
        macB.api.syncClients?.syncAll()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(titles(macB).contains("After"), "B no longer gets the phone's changes through A")
    }

    /// The user removes the phone and B on A's Devices page (Revoke, as both paired to A). A cannot reach them, so each learns it at
    /// its next run, from the 401: the phone and B forget A, stop syncing with it, send nothing back, and keep what A synced.
    func testDevicesThatAMacRemovedForgetItAtTheirNextRun() async throws {
        suggest(macA, "From A")
        let deviceA = try await pairPhone(with: macA)
        try await pairMac(macB, to: macA)
        let nodeA = try node(macA)
        let clients = try XCTUnwrap(macB.api.syncClients)
        for device in macA.service.devices { XCTAssertTrue(macA.service.revoke(device.id)) }
        XCTAssertTrue(macA.service.store.peers.all().isEmpty, "A forgot both at once")

        try phoneLoop(deviceA).syncNow()
        clients.syncAll()
        try await poll { self.pairings.isEmpty && clients.peers.peer(nodeID: nodeA) == nil }

        XCTAssertTrue(pairings.isEmpty, "the phone dropped its pairing with A")
        XCTAssertNil(loops.loop(deviceID: deviceA.deviceID))
        XCTAssertTrue(phone.peers.all().isEmpty)
        XCTAssertEqual(clients.running, [], "B stopped its loop to A")
        XCTAssertNil(clients.peers.peer(nodeID: nodeA))
        await clients.forgetsSettled()
        XCTAssertTrue(clients.pendingForgets().isEmpty, "B sends A no request to forget it")
        let kept = try await phoneTitles()
        XCTAssertTrue(kept.contains("From A"))
        XCTAssertTrue(titles(macB).contains("From A"), "data already synced stays")
    }

    // MARK: Scenario 7: a phone paired before this step

    /// A phone paired before node ids were exchanged has a pairing with no node id and sent none when it paired. Its loop syncs at once,
    /// learns A's node from the first page, and A learns the phone's node from the sync request. No new pairing.
    func testAPhonePairedBeforeThisStepKeepsItsMacAndBothLearnTheNodes() async throws {
        suggest(macA, "From A")
        let old = try await macA.pairDevice(name: "Old phone")
        XCTAssertNil(macA.service.devices.first?.nodeID)
        var device = PairedDevice(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:\(macA.port)")!), token: old.token,
                                  deviceID: old.deviceID)
        pairings = [device]
        var learned: String?
        follow()
        let loop = try phoneLoop(device)
        loop.onPeerNode = { learned = $0 }
        loop.syncNow()
        try await poll { learned != nil }

        XCTAssertEqual(learned, try node(macA), "the phone keeps A's node with the pairing")
        device.nodeID = learned
        pairings = [device]
        follow()
        XCTAssertTrue(loops.loop(deviceID: device.deviceID) === loop, "learning the node does not restart the loop")
        XCTAssertEqual(macA.service.devices.first?.nodeID, try phoneNode(), "A learned the phone's node on its sync")
        XCTAssertEqual(phone.peers.peer(nodeID: try node(macA))?.direction, .outbound)
        let onPhone = try await phoneTitles()
        XCTAssertTrue(onPhone.contains("From A"))

        // The same token in remote mode, which sends no node, reads A as before.
        let remote = IronPetClient(endpoint: device.endpoint, token: old.token)
        let suggestions = try await remote.suggestions()
        XCTAssertTrue(suggestions.contains { $0.title == "From A" })
    }

    // MARK: Scenario 8: remote mode

    /// A phone in remote mode reads one Mac's data, which includes what that Mac synced from the other, and never syncs: A does not
    /// list it as a sync peer, and nothing is pushed.
    func testThePhoneInRemoteModeShowsOneMacsDataAndDoesNotSync() async throws {
        suggest(macA, "From A")
        suggest(macB, "From B")
        try await pairMac(macB, to: macA)
        try await poll { self.titles(self.macA).contains("From B") }
        let remotePhone = try await macA.pairDevice(name: "Remote phone")
        let vectorBefore = try vector(macA.database)

        let client = IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:\(macA.port)")!), token: remotePhone.token)
        let shown = try await client.suggestions().map(\.title)

        XCTAssertTrue(Set(["From A", "From B"]).isSubset(of: Set(shown)), "A's inbox, with what A got from B")
        XCTAssertEqual(macA.service.store.peers.all().filter { $0.kind == .phone }, [], "a remote phone is no sync peer")
        XCTAssertEqual(try vector(macA.database), vectorBefore, "the remote phone added no change")
        XCTAssertEqual(macA.service.devices.count, 2, "B and the remote phone each hold a token of A")
    }

    // MARK: Sync step 4a: chats over the routes

    /// The phone pairs with Mac A in standalone mode: A's thread reaches the phone, owned by A, over the `chats` stream of the real
    /// routes, and the phone's session reaches A as a thread file owned by the phone, written by the app's apply after the push.
    func testChatSessionsTravelBothWaysOverTheRoutes() async throws {
        let before = ThreadStore.directory
        ThreadStore.directory = directory.appendingPathComponent("threads-a", isDirectory: true)
        SyncFiles.shared = SyncFiles(database: macA.database)
        defer {
            SyncFiles.shared = nil
            ThreadStore.directory = before
        }
        ThreadStore.save(ChatThread(id: "a-chat", title: "On A", workspace: "", updatedAt: Date(), items: [.init(kind: .user("Hello from A"))],
                                    agent: "claude"))
        LocalChatStore(database: phone).save(StoredConversation(id: "phone-chat", messages: [.init(role: .user, text: "Hello from the phone")]))

        try await pairPhone(with: macA)
        try await poll { LocalChatStore(database: self.phone).conversation(id: "a-chat") != nil }
        let synced = try XCTUnwrap(LocalChatStore(database: phone).sessions().first { $0.id == "a-chat" })
        XCTAssertEqual(synced.owner, try node(macA))
        XCTAssertFalse(synced.isLocal)
        try await poll { ThreadStore.load("phone-chat") != nil }
        XCTAssertEqual(ThreadStore.load("phone-chat")?.owner, try phoneNode())
        XCTAssertTrue(macA.api.chatSessions.list().contains { $0.id == "phone-chat" && !$0.isLocal })
    }
}
