import XCTest
import IronPetKit
@testable import IronPetCore

/// The acceptance scenarios of sync step 2 (#374, #661), end to end with two databases in one process: a standalone phone
/// (`StandaloneDatabase`) runs `PeerSync` and `SyncLoop` against a Mac (`ironpet.db` behind `SyncAPI`, the code the remote routes call).
/// Pages and pushes cross a JSON round trip, as on the wire.
@MainActor
final class SyncTwoNodeTests: XCTestCase {
    private var directory: URL!
    private var mac: Database!
    private var phone: StandaloneDatabase!
    private var api: SyncAPI!
    private var peer: MacPeer!
    private var tasks: TaskStore!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sync-two-node-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        mac = try Database(path: nil, migrations: AppMigrations.all)
        phone = StandaloneDatabase(directory: directory.appendingPathComponent("phone", isDirectory: true))
        SyncFiles.shared = SyncFiles(database: mac)
        tasks = TaskStore(database: mac, now: { self.t0 })
        api = SyncAPI(database: mac)
        // As `IronPetAPI.attach(sync:)`: the stores read their tables again after a push.
        api.applied = { [weak self] in self?.tasks.reload() }
        peer = MacPeer(api)
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Helpers

    // After the real clock, which a fresh database's baseline already used, so the times a test gives order its edits.
    private let t0 = Date(timeIntervalSinceNow: 3_600)

    private func sync(limit: Int? = nil) async throws -> PeerSync.Report {
        try await PeerSync.run(local: phone, peer: peer, limit: limit, now: { [t0] in t0 })
    }

    private func macNode() throws -> String { try XCTUnwrap(NodeIdentity.nodeID(in: mac)) }
    private func phoneNode() throws -> String { try XCTUnwrap(phone.nodeID) }
    private func macVector() throws -> SyncVector { try mac.read { try SyncExchange.vector($0) } }
    private func macChanges() throws -> [Change] { try mac.read { try SyncLog.changes($0) } }

    private func macItem(_ id: String) throws -> [String: String]? {
        try mac.read { try $0.rows("SELECT title, due, notes, node_id, agent_id FROM task_suggestions WHERE id = ?", [id]) }.first.map { row in
            Dictionary(uniqueKeysWithValues: zip(["title", "due", "notes", "node", "agent"], row.map { $0 as? String ?? "" }))
        }
    }

    private func phoneItem(_ id: String) throws -> [String: String]? {
        try phone.database.read { try $0.rows("SELECT title, due, notes FROM standalone_inbox WHERE id = ? AND done = 0", [id]) }.first.map { row in
            Dictionary(uniqueKeysWithValues: zip(["title", "due", "notes"], row.map { $0 as? String ?? "" }))
        }
    }

    /// Changes one field of an inbox item on the Mac by hand and logs it, at `now`.
    private func macEdit(_ id: String, _ column: String, _ value: String, at now: Date) throws {
        try mac.write { db in
            try db.execute("UPDATE task_suggestions SET \(column) = ? WHERE id = ?", [value, id])
            try SyncLog.record(db, now: now)
        }
        tasks.reload()
    }

    /// Changes one field of an inbox item on the phone and logs it, at `now`, as the phone's own change.
    private func phoneEdit(_ id: String, _ column: String, _ value: String, at now: Date) throws {
        try phone.database.write { db in
            try db.execute("UPDATE standalone_inbox SET \(column) = ? WHERE id = ?", [value, id])
            try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.inboxItem, id: id, fields: [(column, value)]), agent: .default, now: now)
        }
    }

    // MARK: The shared pet (#793)

    private func macPicks(_ name: String, sprite: String?, at now: Date) throws {
        try AgentRegistry(database: mac, now: { now }).update(AgentID.default.rawValue, AgentRecordPatch(name: name, pet: .some(sprite)))
    }

    /// S2: the phone picked Ghost before pairing, the Mac's pet is Bunny. Both show Bunny and the phone's stored pet is spent.
    func testTheComputersPetReplacesThePetThePhonePickedBeforePairing() async throws {
        try macPicks("Bunny", sprite: "/Applications/IronPet.app/Contents/Resources/pets/bunny.png", at: t0)
        XCTAssertNil(phone.pet, "no pet is logged before the first sync")
        XCTAssertFalse(phone.mergeLegacyPet(SyncedPet(id: "ghost", name: "Ghost"), computerSynced: false), "the phone waits for the computer")
        _ = try await sync()
        XCTAssertEqual(phone.pet, SyncedPet(id: "bunny", name: "Bunny"))
        XCTAssertTrue(phone.mergeLegacyPet(SyncedPet(id: "ghost", name: "Ghost"), computerSynced: true), "the stored pet is spent")
        XCTAssertEqual(phone.pet, SyncedPet(id: "bunny", name: "Bunny"))
        XCTAssertEqual(try AgentRegistry(database: mac).get(AgentID.default.rawValue)?.name, "Bunny", "the Mac keeps its pet")
    }

    /// A Mac whose pet was never changed logs none, so the pet the phone picked becomes the shared one and reaches the Mac.
    func testThePhonesPetBecomesTheSharedOneWhenTheComputerHasNone() async throws {
        _ = try await sync()
        XCTAssertNil(phone.pet)
        XCTAssertTrue(phone.mergeLegacyPet(SyncedPet(id: "panda", name: "Pan"), computerSynced: true))
        _ = try await sync()
        let pet = try XCTUnwrap(AgentRegistry(database: mac).get(AgentID.default.rawValue))
        XCTAssertEqual(pet.name, "Pan")
        XCTAssertEqual(SyncedPet.id(forSprite: pet.pet), "panda")
    }

    // MARK: 1. An inbox item added on the phone

    /// #765: the Keep recordings choice is a logged setting, so the newest choice on either device is the one both use.
    func testTheKeepRecordingsChoiceMadeOnOneDeviceIsUsedOnTheOther() async throws {
        XCTAssertEqual(KeepRecordings.current(in: mac), .month)
        XCTAssertEqual(KeepRecordings.current(in: phone.database), .month)
        KeepRecordings.set(.week, in: phone.database, now: t0 + 1)
        _ = try await sync()
        XCTAssertEqual(KeepRecordings.current(in: mac), .week, "the phone's choice reached the Mac")
        KeepRecordings.set(.quarter, in: mac, now: t0 + 2)
        _ = try await sync()
        XCTAssertEqual(phone.keepRecordings, .quarter, "the Mac's later choice reached the phone")
        XCTAssertEqual(KeepRecordings.current(in: mac), .quarter)
    }

    func testAnItemAddedOnThePhoneShowsInTheMacsInboxStampedWithThePhone() async throws {
        let loop = SyncLoop(local: phone, peer: peer, interval: .seconds(60), debounce: .milliseconds(50))
        loop.start()
        try await poll { loop.lastSynced != nil }

        try await LocalInboxRemote(database: phone).deliver(QueuedInboxItem(id: "phone-1", title: "Call Maya", notes: "about Stripe"))
        try await poll { self.tasks.suggestions.contains { $0.id == "phone-1" } }
        loop.stop()

        XCTAssertEqual(tasks.suggestions.first { $0.id == "phone-1" }?.title, "Call Maya", "the Mac's inbox shows it, before the 60 s timer")
        let item = try XCTUnwrap(try macItem("phone-1"))
        XCTAssertEqual(item["node"], try phoneNode())
        XCTAssertEqual(item["agent"], "\(try phoneNode())/agent_default")
    }

    // MARK: 2 and 3. Edits made while apart

    func testDifferentFieldsEditedWhileApartAreBothKeptOnBoth() async throws {
        let created = try XCTUnwrap(tasks.file([TaskSuggestion.Draft(key: "venue", title: "Book the venue", due: "Friday")],
                                               automation: "gmail-watch", name: "Gmail").first?.item)
        _ = try await sync()
        XCTAssertEqual(try phoneItem(created.id)?["title"], "Book the venue")

        try macEdit(created.id, "due", "Monday", at: t0 + 60)
        try phoneEdit(created.id, "notes", "Ask for the garden room", at: t0 + 60)
        _ = try await sync()

        XCTAssertEqual(try macItem(created.id)?["due"], "Monday")
        XCTAssertEqual(try macItem(created.id)?["notes"], "Ask for the garden room")
        XCTAssertEqual(try phoneItem(created.id), ["title": "Book the venue", "due": "Monday", "notes": "Ask for the garden room"])
        XCTAssertEqual(tasks.suggestions.first { $0.id == created.id }?.notes, "Ask for the garden room", "the Mac's store read it again")
    }

    func testTheSameFieldEditedWhileApartEndsWithTheLaterEditOnBoth() async throws {
        let created = try XCTUnwrap(tasks.file([TaskSuggestion.Draft(key: "venue", title: "Book the venue", due: "Friday")],
                                               automation: "gmail-watch", name: "Gmail").first?.item)
        _ = try await sync()

        // The phone's edit is later, though the Mac makes its edit after it.
        try phoneEdit(created.id, "due", "Tuesday", at: t0 + 120)
        try macEdit(created.id, "due", "Monday", at: t0 + 60)
        _ = try await sync()
        XCTAssertEqual(try macItem(created.id)?["due"], "Tuesday")
        XCTAssertEqual(try phoneItem(created.id)?["due"], "Tuesday")

        try macEdit(created.id, "title", "Book the venue today", at: t0 + 300)
        try phoneEdit(created.id, "title", "Book the hall", at: t0 + 240)
        _ = try await sync()
        XCTAssertEqual(try macItem(created.id)?["title"], "Book the venue today")
        XCTAssertEqual(try phoneItem(created.id)?["title"], "Book the venue today")
    }

    // MARK: 4. A memory page deleted on the Mac

    func testAPageTheMacDeletedIsGoneOnBothAndAnEditAfterTheDeleteIsDropped() async throws {
        let memory = LocalMemory(database: phone, now: { [t0] in t0 })
        let id = memory.write(title: "Payments", body: "Moves to Stripe in March.")
        XCTAssertEqual(id, "topic:payments")
        _ = try await sync()
        XCTAssertNotNil(EntityMemoryStore(database: mac).entities().first { $0.id == id })

        // The phone edits the page before the Mac deletes it; the Mac has not seen the edit.
        _ = LocalMemory(database: phone, now: { [t0] in t0 + 60 }).write(title: "Payments", body: "Moves to Stripe in April.")
        try mac.write { db in
            try db.execute("UPDATE memory_claims SET invalid_at = ? WHERE entity = ?", [(t0 + 120).timeIntervalSince1970, id])
            try db.execute("DELETE FROM memory_entities WHERE id = ?", [id])
            try SyncLog.record(db, now: t0 + 120)
        }
        // Then, still apart, the phone edits it once more, after the delete.
        _ = LocalMemory(database: phone, now: { [t0] in t0 + 180 }).write(title: "Payments", body: "Moves to Stripe in May.")
        _ = try await sync()

        // The Mac keeps a deleted page's row for its facts' history, as its own delete does, with no fact left valid.
        XCTAssertEqual(EntityMemoryStore(database: mac).claims(of: id).map(\.text), [], "the page is gone on the Mac")
        let tombstone = try mac.read { try SyncLog.version($0, SyncLog.memoryEntity, id, "") }
        XCTAssertNotNil(tombstone)
        do {
            _ = try await memory.page(id)
            XCTFail("the page is gone on the phone")
        } catch {}
        let phoneFacts = try phone.database.read { try $0.rows("SELECT text FROM standalone_memory_claims WHERE entity = ? AND invalid_at IS NULL", [id]) }
        XCTAssertEqual(phoneFacts.count, 0, "the edit after the delete does not bring a fact back")
    }

    // MARK: 5 and 6. Catching up

    func testAPhoneOffForFiveHundredChangesGetsThemAllInPagesAndMatchesTheMac() async throws {
        try mac.write { db in
            for index in 0..<500 {
                try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.dashboard, id: "board-\(index)", fields: [("title", "Board \(index)")]), agent: nil)
            }
        }
        let report = try await sync(limit: 64)
        XCTAssertGreaterThanOrEqual(report.pulled, 500)
        XCTAssertGreaterThanOrEqual(peer.pages, 8, "they come in pages")
        XCTAssertEqual(try phone.syncVector(), try macVector())
        XCTAssertEqual(peer.served, try macChanges().count, "each change once")
    }

    func testASyncCutOffHalfWayResumesWithNoChangeAppliedTwiceOrLost() async throws {
        // The Mac files at most 50 items per automation.
        for index in 0..<40 {
            _ = tasks.file([TaskSuggestion.Draft(key: "mac-\(index)", title: "Mac \(index)")], automation: "gmail-watch", name: "Gmail")
        }
        for index in 0..<30 {
            try await LocalInboxRemote(database: phone).deliver(QueuedInboxItem(id: "phone-\(index)", title: "Phone \(index)"))
        }
        peer.failAt = 3
        do {
            _ = try await sync(limit: 50)
            XCTFail("the third request fails")
        } catch {}
        peer.failAt = nil

        let report = try await sync(limit: 50)
        XCTAssertEqual(peer.served, try macChanges().filter { $0.nodeID == (try? self.macNode()) }.count, "no change of the Mac is sent twice")
        XCTAssertGreaterThan(report.pushed, 0)
        XCTAssertEqual(try phone.syncVector(), try macVector())
        XCTAssertEqual(Set(try phone.changes().map(\.id)), Set(try macChanges().filter { !SyncExchange.unsentTypes.contains($0.recordType) }.map(\.id)),
                       "no change is lost")
        XCTAssertEqual(tasks.suggestions.count, 70)
        let phoneCount = try phone.database.read { try $0.rows("SELECT COUNT(*) FROM standalone_inbox WHERE done = 0") }.first?.first as? Int64
        XCTAssertEqual(phoneCount, 70)

        let again = try await sync()
        XCTAssertEqual([again.pulled, again.pushed], [0, 0])
    }

    // MARK: 7 and 8. Automations and dashboards

    func testAnAutomationCreatedOnTheMacShowsOnThePhoneAndRunsOnlyOnTheMac() async throws {
        let paths = AutomationPaths(file: directory.appendingPathComponent("mac/automations.json"),
                                    directory: directory.appendingPathComponent("mac/automations"))
        let store = AutomationStore(paths: paths, watch: false)
        let automation = Automation(id: "stretch", name: "Stretch", enabled: true, trigger: .init(type: "interval", minutes: 45, clock: "wall"),
                                    action: .init(type: "bubble", title: "Stretch", body: "Stand up."), createdBy: "user", agentId: "agent_default")
        try store.replace([automation], agent: .default)
        let engine = AutomationEngine(env: AutomationEngine.Environment(now: Date.init, calendar: Calendar(identifier: .gregorian)))
        let service = AutomationService(store: store, engine: engine, database: mac)
        _ = try await sync()

        let synced = try LocalAutomations(database: phone).list()
        XCTAssertEqual(synced.map(\.name), ["Stretch"], "the phone shows it")
        XCTAssertEqual(synced.first?.host, try macNode())
        XCTAssertEqual(synced.first?.runsHere, false, "and does not run it")
        XCTAssertEqual(service.engine.automations.map(\.id), ["stretch"], "the Mac runs it as before")
    }

    func testADashboardEditedOnThePhoneShowsOnTheMacAndIsNotLoggedAsTheMacs() async throws {
        let store = DashboardStore(paths: DashboardPaths(root: directory.appendingPathComponent("mac/dashboards")), watch: false)
        api.applied = { [weak self] in
            self?.tasks.reload()
        }
        try store.create(id: "work", manifest: DashboardManifest(title: "Work", icon: "chart.bar", color: "blue"),
                         script: "function render() { return 'one' }")
        store.flush()
        _ = try await sync()
        let macOwn = try macChanges().filter { $0.nodeID == (try? self.macNode()) }.map(\.id)

        // The phone keeps no dashboard files; an edit it holds is a change of its own in its log.
        try phone.database.write { db in
            try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.dashboard, id: "work", fields: [("title", "Work today")]), agent: .default, now: t0 + 60)
        }
        let report = try await sync()
        await store.applySynced()
        XCTAssertEqual(report.pushed, 1)
        XCTAssertEqual(store.dashboard("work")?.manifest.title, "Work today", "the Mac's dashboard shows the edit")
        store.reload(force: true)
        XCTAssertEqual(try macChanges().filter { $0.nodeID == (try? self.macNode()) }.map(\.id), macOwn,
                       "the Mac does not log the applied change as its own")
    }

    // MARK: Pushing

    func testAChangeTooLargeToPushStaysOnThePhoneAndTheRestReachesTheMac() async throws {
        let notes = String(repeating: "n", count: PeerSync.maxBodyBytes)
        try await LocalInboxRemote(database: phone).deliver(QueuedInboxItem(id: "big", title: "Long notes", notes: notes))
        try await LocalInboxRemote(database: phone).deliver(QueuedInboxItem(id: "small", title: "Short"))
        let report = try await sync()
        XCTAssertEqual(report.skipped.count, 1)
        XCTAssertEqual(try macItem("big")?["title"], "Long notes")
        XCTAssertEqual(try macItem("big")?["notes"], "")
        XCTAssertEqual(try macItem("small")?["title"], "Short")
        XCTAssertTrue(peer.pushSizes.allSatisfy { $0 <= PeerSync.maxBodyBytes })
    }

    private func poll(_ timeout: TimeInterval = 5, _ condition: @MainActor () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while try !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    }
}

/// The Mac as the phone sees it: `SyncAPI` behind a JSON round trip of each page and push. It counts what it served and can fail one
/// request.
private final class MacPeer: SyncPeer, @unchecked Sendable { // `state` is touched only under `lock`.
    private let api: SyncAPI
    private let lock = NSLock()
    private var state = (calls: 0, pages: 0, served: 0, pushSizes: [Int](), failAt: Int?.none)

    init(_ api: SyncAPI) { self.api = api }

    var pages: Int { lock.withLock { state.pages } }
    var served: Int { lock.withLock { state.served } }
    var pushSizes: [Int] { lock.withLock { state.pushSizes } }
    var failAt: Int? {
        get { lock.withLock { state.failAt } }
        set { lock.withLock { state.failAt = newValue } }
    }

    private func call() throws {
        let fails: Bool = lock.withLock {
            state.calls += 1
            return state.calls == state.failAt
        }
        if fails { throw URLError(.networkConnectionLost) }
    }

    private static func wire<T: Codable>(_ value: T) throws -> (T, Int) {
        let data = try WireJSON.makeEncoder().encode(value)
        return (try WireJSON.makeDecoder().decode(T.self, from: data), data.count)
    }

    func syncChanges(since vector: SyncVector, limit: Int?, stream: SyncStream) async throws -> SyncPage {
        try call()
        let api = api
        let page = try await MainActor.run { try api.changes(since: vector, limit: limit, stream: stream) }
        lock.withLock {
            state.pages += 1
            state.served += page.changes.count
        }
        return try Self.wire(page).0
    }

    func pushChanges(_ push: SyncPush) async throws -> SyncPushResult {
        try call()
        let (sent, size) = try Self.wire(push)
        lock.withLock { state.pushSizes.append(size) }
        let api = api
        return try Self.wire(try await MainActor.run { try api.push(sent) }).0
    }
}
