import XCTest
import IronPetKit
@testable import IronPetCore

/// The alerts of a Mac reach the phone through the change log (#940): the Mac logs the alerts it has open, the phone reads and dismisses
/// them in its own database, and the Mac closes what the phone dismissed.
@MainActor
final class SyncAlertsTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sync-alerts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    @MainActor private struct Mac {
        let database: Database
        let store = SignalStore()
        let log: AlertLog
        let node: String

        init() throws {
            database = try Database(path: nil, migrations: AppMigrations.all)
            log = AlertLog(database: database, store: store)
            node = try XCTUnwrap(NodeIdentity.nodeID(in: database))
        }

        func raise(_ signal: Signal) {
            store.add(signal, notify: false)
            log.flush()
        }

        func flush() { log.flush() }
        func changes() throws -> [Change] { try database.read { try SyncLog.changes($0) } }
        var alertRows: Int { (try? database.read { try $0.rows("SELECT COUNT(*) FROM sync_changes WHERE record_type = ?", [SyncLog.alert]).first?.first as? Int64 }).flatMap { $0 }.map(Int.init) ?? -1 }
    }

    private func signal(_ id: String, mood: PetMood = .failed, at: TimeInterval = 0, ask: String? = "Why did CI fail?", detail: String? = nil) -> Signal {
        Signal(id: id, title: "Build \(id)", subtitle: "main", url: URL(string: "https://example.com/\(id)"),
               date: Date(timeIntervalSince1970: 1_800_000_000 + at), label: "CI failed", symbol: "xmark.octagon", mood: mood, ask: ask, detail: detail)
    }

    private func phoneAlerts(_ phone: PhoneCacheDatabase, of mac: Mac) throws -> [RemoteAlert] {
        try CachedAlerts(database: phone, node: { mac.node }).list()
    }

    // MARK: S1 and S3

    /// S3: an alert raised on the Mac shows on the phone after it applies the log.
    func testAnAlertRaisedOnTheMacShowsOnThePhoneAfterTheSync() async throws {
        let mac = try Mac(), phone = PhoneCacheDatabase(directory: directory)
        mac.raise(signal("ci"))
        try phone.apply(try mac.changes())
        let first = try phoneAlerts(phone, of: mac)
        XCTAssertEqual(first.map(\.id), ["ci"])
        XCTAssertEqual(first.first?.title, "Build ci")
        XCTAssertEqual(first.first?.mood, "failed")
        XCTAssertEqual(first.first?.url, "https://example.com/ci")
        XCTAssertEqual(first.first?.canAsk, true)

        mac.raise(signal("pr", mood: .needsInput, at: 60, ask: nil))
        try phone.apply(try mac.changes())
        let second = try phoneAlerts(phone, of: mac)
        XCTAssertEqual(second.map(\.id), ["pr", "ci"], "the newest first")
        XCTAssertEqual(second.first?.canAsk, false)
    }

    /// S1: the alerts are in the phone's database, so a launch with the Mac away reads them.
    func testTheSyncedAlertsAreThereAfterTheDatabaseOpensAgain() async throws {
        let mac = try Mac()
        mac.raise(signal("ci"))
        do { try PhoneCacheDatabase(directory: directory).apply(try mac.changes()) }
        let reopened = PhoneCacheDatabase(directory: directory)
        XCTAssertEqual(try phoneAlerts(reopened, of: mac).map(\.id), ["ci"])
    }

    /// An alert that closes on the Mac leaves the phone's list.
    func testAnAlertThatClosesOnTheMacLeavesThePhone() async throws {
        let mac = try Mac(), phone = PhoneCacheDatabase(directory: directory)
        mac.raise(signal("ci"))
        mac.raise(signal("pr"))
        try phone.apply(try mac.changes())
        mac.store.dismiss("ci")
        mac.flush()
        try phone.apply(try mac.changes())
        XCTAssertEqual(try phoneAlerts(phone, of: mac).map(\.id), ["pr"])
    }

    // MARK: S2

    /// S2: the phone dismisses an alert and it is gone at once on the phone. The Mac closes it when it applies the phone's delete.
    func testADismissOnThePhoneClosesTheAlertOnTheMac() async throws {
        let mac = try Mac(), phone = PhoneCacheDatabase(directory: directory)
        var dismissed: [String] = []
        mac.store.onDismiss = { dismissed.append($0) }
        mac.raise(signal("ci"))
        mac.raise(signal("pr"))
        try phone.apply(try mac.changes())

        let local = CachedAlerts(database: phone, node: { mac.node })
        try local.dismiss("ci")
        XCTAssertEqual(try local.list().map(\.id), ["pr"], "gone on the phone before any sync")
        XCTAssertEqual(mac.store.signals.map(\.id), ["pr", "ci"], "the Mac still has it")

        try mac.database.write { try SyncLog.apply($0, try phone.database.read { try SyncLog.changes($0) }.filter { $0.nodeID != mac.node }) }
        XCTAssertEqual(mac.log.applyDismissals(), ["ci"])
        XCTAssertEqual(mac.store.signals.map(\.id), ["pr"])
        XCTAssertEqual(dismissed, ["ci"], "the store's own dismissal ran, so the stored payload is cleared")
        XCTAssertEqual(mac.log.applyDismissals(), [], "a second pass closes nothing")
    }

    /// S2: dismiss all.
    func testDismissAllOnThePhoneClosesEveryAlertOnTheMac() async throws {
        let mac = try Mac(), phone = PhoneCacheDatabase(directory: directory)
        for id in ["a", "b", "c"] { mac.raise(signal(id)) }
        try phone.apply(try mac.changes())
        let local = CachedAlerts(database: phone, node: { mac.node })
        try local.dismissAll()
        XCTAssertEqual(try local.list(), [])
        try mac.database.write { try SyncLog.apply($0, try phone.database.read { try SyncLog.changes($0) }.filter { $0.nodeID != mac.node }) }
        XCTAssertEqual(Set(mac.log.applyDismissals()), ["a", "b", "c"])
        XCTAssertTrue(mac.store.signals.isEmpty)
    }

    /// An automation raises a dismissed alert again: the Mac shows it, the phone shows it, and the old dismissal does not close it.
    func testAnAlertRaisedAgainAfterItsDismissalShowsAgain() async throws {
        let mac = try Mac(), phone = PhoneCacheDatabase(directory: directory)
        mac.raise(signal("ci"))
        try phone.apply(try mac.changes())
        try CachedAlerts(database: phone, node: { mac.node }).dismiss("ci")
        try mac.database.write { try SyncLog.apply($0, try phone.database.read { try SyncLog.changes($0) }.filter { $0.nodeID != mac.node }) }
        XCTAssertEqual(mac.log.applyDismissals(), ["ci"])
        mac.flush()

        mac.raise(signal("ci", at: 3_600))
        XCTAssertEqual(mac.log.applyDismissals(), [], "the alert is newer than the dismissal")
        XCTAssertEqual(mac.store.signals.map(\.id), ["ci"])
        try phone.apply(try mac.changes())
        XCTAssertEqual(try phoneAlerts(phone, of: mac).map(\.id), ["ci"])
    }

    // MARK: S4

    /// S4: a phone that does not know the kind keeps working, and a Mac that does not send it leaves the list empty.
    func testAnUnknownKindAndAMissingKindAreBothHandled() async throws {
        let mac = try Mac(), phone = PhoneCacheDatabase(directory: directory)
        let version = FieldVersion(wallMs: 1_800_000_000_000, counter: 1, node: mac.node)
        let future = Change(id: Change.id(node: mac.node, sequence: 1), recordType: "future_kind", recordID: "x", field: "name", op: .set, value: "\"a\"",
                            version: version, nodeID: mac.node, agentID: nil)
        XCTAssertNoThrow(try phone.apply([future]))
        XCTAssertEqual(try phoneAlerts(phone, of: mac), [])
        mac.flush()
        XCTAssertNoThrow(try phone.apply(try mac.changes()))
        XCTAssertEqual(try phoneAlerts(phone, of: mac), [])
        XCTAssertEqual(try CachedAlerts(database: phone, node: { nil }).list(), [], "a pairing without a node id has none")
        XCTAssertNoThrow(try CachedAlerts(database: phone, node: { nil }).dismissAll())
    }

    /// Only the paired Mac's alerts show, and another node cannot make a Mac show an alert it did not raise.
    func testOnlyTheAlertsOfTheNamedMacShow() async throws {
        let one = try Mac(), two = try Mac(), phone = PhoneCacheDatabase(directory: directory)
        one.raise(signal("a"))
        two.raise(signal("z"))
        let forged = RemoteAlert(id: "fake", title: "evil")
        try two.database.write { try SyncLog.logAlert($0, forged, node: one.node) }
        try phone.apply(try one.changes())
        try phone.apply(try two.changes())
        XCTAssertEqual(try phoneAlerts(phone, of: one).map(\.id), ["a"])
        XCTAssertEqual(try phoneAlerts(phone, of: two).map(\.id), ["z"])
    }

    /// Another Mac that receives the records takes them into its log and shows none of them as its own.
    func testAnotherMacTakesTheRecordsWithoutChangingItsOwnAlerts() async throws {
        let one = try Mac(), two = try Mac()
        one.raise(signal("a"))
        XCTAssertNoThrow(try two.database.write { try SyncLog.apply($0, try one.changes()) })
        two.flush()
        XCTAssertEqual(try two.database.read { try SyncLog.loggedAlerts($0, node: two.node) }, [])
        XCTAssertEqual(two.log.applyDismissals(), [])
        XCTAssertTrue(two.store.signals.isEmpty)
    }

    // MARK: Size and secrets

    /// A pass with nothing new logs nothing, and an alert that only moved its date is not logged again.
    func testALogPassLogsOnlyWhatTheAlertsScreenDraws() async throws {
        let mac = try Mac()
        mac.raise(signal("ci"))
        let rows = mac.alertRows
        mac.flush()
        mac.raise(signal("ci", at: 5))
        XCTAssertEqual(mac.alertRows, rows)
        mac.raise(signal("ci", mood: .needsInput, at: 10))
        XCTAssertGreaterThan(mac.alertRows, rows)
    }

    /// Alerts that close leave only their delete, on the Mac and on the phone.
    func testClosedAlertsLeaveOnlyTheirDeleteInTheLogOfTheMacAndThePhone() async throws {
        let mac = try Mac(), phone = PhoneCacheDatabase(directory: directory)
        for round in 0..<20 {
            let id = "ci-\(round)"
            mac.raise(signal(id))
            mac.raise(signal(id, mood: .needsInput, at: 5))
            try phone.apply(try mac.changes())
            mac.store.dismiss(id)
            mac.flush()
        }
        mac.raise(signal("open"))
        try phone.apply(try mac.changes())
        let live = SyncLog.alertFields.count
        XCTAssertLessThanOrEqual(mac.alertRows, live + 20, "the open alert's fields and one delete for each closed alert")
        let phoneRows = try phone.database.read { try $0.rows("SELECT COUNT(*) FROM sync_changes WHERE record_type = ?", [SyncLog.alert]).first?.first as? Int64 }
        XCTAssertLessThanOrEqual(Int(phoneRows ?? 0), live + 20)
        XCTAssertEqual(try phoneAlerts(phone, of: mac).map(\.id), ["open"])
    }

    /// An earlier run's alerts that are not open now are deleted at the first pass.
    func testAFreshRunDeletesTheAlertsOfAnEarlierRun() async throws {
        let mac = try Mac()
        mac.raise(signal("ci"))
        XCTAssertEqual(try mac.database.read { try SyncLog.loggedAlerts($0, node: mac.node) }, ["ci"])
        AlertLog(database: mac.database, store: SignalStore()).flush()
        XCTAssertEqual(try mac.database.read { try SyncLog.loggedAlerts($0, node: mac.node) }, [])
    }

    /// The full text of an alert and its prompt stay on the Mac, and every field is cut to a length.
    func testTheFieldsAreOnlyWhatARowDrawsAndAreCut() async throws {
        let mac = try Mac()
        var long = signal("ci", detail: "token=hunter2 and the whole log")
        long = Signal(id: long.id, title: String(repeating: "t", count: 5_000), subtitle: String(repeating: "s", count: 5_000), url: long.url, date: long.date,
                      label: long.label, symbol: long.symbol, mood: long.mood, ask: "Look at /Users/me/secret.txt", detail: long.detail)
        mac.raise(long)
        let changes = try mac.changes().filter { $0.recordType == SyncLog.alert }
        XCTAssertEqual(Set(changes.map(\.field)), Set(SyncLog.alertFields))
        XCTAssertLessThan(changes.map(\.value.count).max() ?? 0, 600)
        XCTAssertFalse(changes.contains { $0.value.contains("hunter2") || $0.value.contains("secret.txt") })
    }
}
