import XCTest
import IronPetKit
@testable import IronPetCore

/// The pet's state reaches the phone through the change log (#942): the Mac logs the mood, the bubbles and the look of its pet, and the
/// phone reads them from its own database.
@MainActor
final class SyncPetStateTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        TestMemory.isolate()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sync-pet-state-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    @MainActor private struct Mac {
        let database: Database
        let api: IronPetAPI
        let events = APIEventBus()
        let bubbles = BubbleStore()
        let log: PetStateLog
        let node: String
        let mood = MoodBox()

        @MainActor final class MoodBox { var state = PetState(mood: "idle", badge: 0) }

        init(root: URL) throws {
            database = Database.open(path: nil, migrations: AppMigrations.all).database
            let chat = ChatSession(restore: false, speech: UnsupportedSpeechOutput())
            let config = ConfigStore(memory: Config())
            api = IronPetAPI(stores: .init(
                tasks: TaskStore(database: Database.open(path: nil, migrations: AppMigrations.all).database),
                automations: AutomationService(store: AutomationStore(paths: AutomationPaths(file: root.appendingPathComponent("automations.json"), directory: root.appendingPathComponent("automations")), defaults: { [] }, watch: false),
                                               engine: AutomationEngine(env: AutomationEngine.Environment(now: Date.init, calendar: .current))),
                signals: SignalStore(), bubbles: bubbles,
                notifications: NotificationStore(database: Database.open(path: nil, migrations: AppMigrations.all).database), sessions: SessionStore(), chat: chat,
                meeting: UnsupportedMeetingRecorder(), meetingLibrary: MeetingLibrary(root: root.appendingPathComponent("meetings")),
                config: config, speech: chat.speech, files: FolderFileIntake(directory: root.appendingPathComponent("attachments")),
                nodeID: NodeIdentity.nodeID(in: database)), events: events)
            bubbles.events = events
            let box = mood
            api.pet.stateProvider = { box.state }
            api.pet.trickNames = { ["Wave", "Spin"] }
            log = PetStateLog(database: database, api: api, events: events)
            node = try XCTUnwrap(NodeIdentity.nodeID(in: database))
        }

        func changes() throws -> [Change] { try database.read { try SyncLog.changes($0) } }
        var petRows: Int {
            (try? database.read { try $0.rows("SELECT COUNT(*) FROM sync_changes WHERE record_type = ?", [SyncLog.petState]).first?.first as? Int64 }).flatMap { $0 }.map(Int.init) ?? -1
        }
        func setMood(_ mood: String, badge: Int = 0) async {
            self.mood.state = PetState(mood: mood, badge: badge)
            await log.flush()
        }
    }

    private func bubble(_ id: String, title: String = "CI failed", macOnly: Bool = false, actions: Bool = true) -> Bubble {
        Bubble(id: id, symbol: "xmark.octagon", tint: .red, title: title, subtitle: "main", body: "Tests failed",
               lines: [Bubble.Line(id: "l1", symbol: "doc", tint: .secondary, text: "line one")],
               actions: actions ? [Bubble.Action(id: "open", title: "Open", style: .primary)] : [], expires: Date().addingTimeInterval(600),
               macOnly: macOnly, notificationID: "note-1")
    }

    private func show(_ bubble: Bubble, on mac: Mac) {
        mac.bubbles.show(bubble, handlers: BubbleActionTable.Handlers(actions: bubble.actions.reduce(into: [:]) { $0[$1.id] = {} }, lines: bubble.lines.reduce(into: [:]) { $0[$1.id] = {} }))
    }

    private func phoneState(_ phone: PhoneCacheDatabase, of mac: Mac) throws -> SyncedPetState? {
        try CachedPet(database: phone, node: { mac.node }).state()
    }

    // MARK: S1

    /// What the Mac shows is what the phone reads, and it is still there when the phone's database opens again.
    func testThePetTheMacShowsIsOnThePhoneAfterTheSync() async throws {
        let mac = try Mac(root: directory)
        mac.mood.state = PetState(mood: "needsInput", badge: 2)
        show(bubble("b1"), on: mac)
        await mac.log.flush()
        do { try PhoneCacheDatabase(directory: directory).apply(try mac.changes()) }
        let phone = PhoneCacheDatabase(directory: directory)
        let state = try XCTUnwrap(phoneState(phone, of: mac))
        XCTAssertEqual(state.pet.mood, "needsInput")
        XCTAssertEqual(state.pet.badge, 2)
        XCTAssertEqual(state.pet.tricks, ["Wave", "Spin"])
        XCTAssertEqual(state.pet.name, mac.api.settings.config.pet.name)
        XCTAssertEqual(state.bubbles.map(\.id), ["b1"])
        XCTAssertEqual(state.bubbles.first?.title, "CI failed")
        XCTAssertEqual(state.bubbles.first?.lines, ["line one"])
        XCTAssertEqual(state.bubbles.first?.actions, [RemoteBubbleAction(id: "open", title: "Open", style: "primary")])
        XCTAssertNil(state.bubbles.first?.notificationID, "the notification behind a bubble stays on the Mac")
        XCTAssertNil(state.bubbles.first?.expires)
    }

    /// A bubble whose buttons only the Mac may press keeps its title and subtitle and says so, with no buttons, body or lines.
    func testABubbleOnlyTheMacMayAnswerKeepsNoButtons() async throws {
        let mac = try Mac(root: directory)
        show(bubble("m1", macOnly: true), on: mac)
        await mac.log.flush()
        let phone = PhoneCacheDatabase(directory: directory)
        try phone.apply(try mac.changes())
        let state = try XCTUnwrap(phoneState(phone, of: mac))
        XCTAssertEqual(state.bubbles.first?.macOnly, true)
        XCTAssertEqual(state.bubbles.first?.actions, [])
        XCTAssertNil(state.bubbles.first?.body, "a permission request's detail can hold a command")
        XCTAssertEqual(state.bubbles.first?.lines, [])
    }

    func testAPhoneThatNeverSyncedHasNoStateAndNeverShowsAnotherMacs() async throws {
        let mac = try Mac(root: directory)
        await mac.log.flush()
        let phone = PhoneCacheDatabase(directory: directory)
        XCTAssertNil(try phoneState(phone, of: mac), "nothing synced yet")
        try phone.apply(try mac.changes())
        XCTAssertNotNil(try phoneState(phone, of: mac))
        XCTAssertNil(try CachedPet(database: phone, node: { "node_00000000000000cc" }).state())
        XCTAssertNil(try CachedPet(database: phone, node: { nil }).state())
    }

    // MARK: Growth

    /// The log holds one record however often the mood changes: each change replaces fields, and nothing is appended or deleted.
    func testTheLogDoesNotGrowWithEveryChange() async throws {
        let mac = try Mac(root: directory)
        await mac.setMood("idle")
        let baseline = mac.petRows
        for index in 0..<40 {
            await mac.setMood(index.isMultiple(of: 2) ? "working" : "needsInput", badge: index)
        }
        let records = try mac.database.read { try $0.rows("SELECT COUNT(DISTINCT record_id) FROM sync_versions WHERE record_type = ?", [SyncLog.petState]).first?.first as? Int64 }
        XCTAssertEqual(records, 1, "one record for this Mac")
        XCTAssertEqual(mac.petRows, baseline, "only the latest change of each field stays, not every mood")
        XCTAssertEqual(baseline, SyncLog.petStateFields(SyncedPetState(pet: RemotePet(name: "x"))).count)
        XCTAssertTrue(try mac.changes().filter { $0.recordType == SyncLog.petState && $0.op == .delete }.isEmpty)
    }

    /// A pass with nothing new logs nothing, and a burst of events makes one pass.
    func testAnIdlePassWritesNothingAndABurstMakesOnePass() async throws {
        let mac = try Mac(root: directory)
        await mac.setMood("working")
        let before = try mac.changes().count
        await mac.log.flush()
        XCTAssertEqual(try mac.changes().count, before, "nothing changed, so nothing is logged")

        mac.log.start()
        for mood in ["a", "b", "c", "d"] {
            mac.mood.state = PetState(mood: mood, badge: 0)
            mac.events.publish(.petMood, id: mood)
        }
        try await Task.sleep(for: .milliseconds(700))
        let moods = try mac.changes().filter { $0.recordType == SyncLog.petState && $0.field == "mood" }
        XCTAssertEqual(moods.count, 1, "the burst logged its last mood once")
        XCTAssertEqual(try phoneMood(mac), "d")
        mac.log.stop()
    }

    private func phoneMood(_ mac: Mac) throws -> String? {
        let phone = PhoneCacheDatabase(directory: directory.appendingPathComponent("burst"))
        try phone.apply(try mac.changes())
        return try phoneState(phone, of: mac)?.pet.mood
    }

    /// The phone keeps only the latest change of each field too, however many moods the Mac sent it.
    func testThePhoneKeepsOnlyTheLatestChangeOfEachField() async throws {
        let mac = try Mac(root: directory)
        let phone = PhoneCacheDatabase(directory: directory)
        for index in 0..<10 {
            mac.mood.state = PetState(mood: "mood\(index)", badge: index)
            await mac.log.flush()
            try phone.apply(try mac.changes())
        }
        XCTAssertEqual(try phoneState(phone, of: mac)?.pet.mood, "mood9")
        let rows = try phone.database.read { try $0.rows("SELECT COUNT(*) FROM sync_changes WHERE record_type = ?", [SyncLog.petState]).first?.first as? Int64 }
        XCTAssertEqual(rows, Int64(SyncLog.petStateFields(SyncedPetState(pet: RemotePet(name: "x"))).count))
    }

    // MARK: Bounds and privacy

    /// The state is cut to `maxPetBubbles` bubbles and each text to a length, and only what a card draws is part of it.
    func testTheRecordIsBoundedAndCarriesOnlyWhatTheScreenDraws() async {
        let long = String(repeating: "x", count: 5000)
        let bubbles = (0..<30).map {
            RemoteBubble(id: "b\($0)", title: long, subtitle: long, body: long, lines: Array(repeating: long, count: 20),
                         actions: (0..<9).map { RemoteBubbleAction(id: "a\($0)", title: long) }, notificationID: "secret-note")
        }
        let state = SyncedPetState(pet: RemotePet(name: long, tricks: Array(repeating: long, count: 100)), bubbles: bubbles)
        let fields = Dictionary(uniqueKeysWithValues: SyncLog.petStateFields(state).map { ($0.0, SyncLog.value(SyncLog.json($0.1))) })
        XCTAssertEqual((fields["name"] as? String)?.count, 200)
        let decoded = try? JSONDecoder().decode([RemoteBubble].self, from: Data(((fields["bubbles"] as? String) ?? "").utf8))
        XCTAssertEqual(decoded?.count, SyncLog.maxPetBubbles)
        XCTAssertEqual(decoded?.first?.title.count, 500)
        XCTAssertEqual(decoded?.first?.lines.count, 8)
        XCTAssertEqual(decoded?.first?.actions.count, 4)
        XCTAssertFalse(((fields["bubbles"] as? String) ?? "").contains("secret-note"))
        XCTAssertLessThan(SyncLog.petStateContent(state).utf8.count, 100_000)
    }

    // MARK: S4

    /// A Mac that sends no pet state (an older one) leaves the phone without one, and the sync applies as before. A record with a field
    /// the phone cannot read is left out. An older phone, which has no reader for the kind, merges the changes and shows nothing.
    func testAMacWithoutPetStateLeavesNoneAndAnUnreadableRecordIsIgnored() async throws {
        let mac = try Mac(root: directory)
        await mac.setMood("working")
        let all = try mac.changes()
        XCTAssertFalse(all.filter { $0.recordType == SyncLog.petState }.isEmpty)

        let older = PhoneCacheDatabase(directory: directory.appendingPathComponent("older"))
        try older.apply(all.filter { $0.recordType != SyncLog.petState })
        XCTAssertNil(try phoneState(older, of: mac))

        let broken = PhoneCacheDatabase(directory: directory.appendingPathComponent("broken"))
        try broken.apply(all.map { change in
            guard change.field == "bubbles" else { return change }
            return Change(id: change.id, recordType: change.recordType, recordID: change.recordID, field: change.field, op: change.op,
                          entry: change.entry, value: "\"not json\"", version: change.version, nodeID: change.nodeID, agentID: change.agentID)
        })
        XCTAssertNil(try phoneState(broken, of: mac), "the bubbles do not decode")
    }

    /// A phone and a Mac that know nothing of the kind keep it in their log as they keep any record, and read the rest as before.
    func testTheKindDoesNotChangeWhatTheOtherRecordsDo() async throws {
        let mac = try Mac(root: directory)
        await mac.setMood("working")
        let phone = PhoneCacheDatabase(directory: directory)
        let applied = try phone.apply(try mac.changes())
        XCTAssertGreaterThan(applied, 0)
        XCTAssertNoThrow(try phone.apply(try mac.changes()), "the same changes again are known and change nothing")
    }
}
