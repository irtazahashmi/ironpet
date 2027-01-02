import XCTest
import IronPetKit
@testable import IronPetCore

/// The Today lists of a Mac reach the phone through the change log (#941): the Mac logs the brief and the recap it shows, and the phone
/// reads them from its own database.
@MainActor
final class SyncTodayTests: XCTestCase {
    private var directory: URL!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sync-today-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    @MainActor private struct Mac {
        let database: Database
        let signals = SignalStore()
        let today: TodayAPI
        let log: TodayLog
        let node: String

        init(root: URL, now: Date) throws {
            database = try Database(path: nil, migrations: AppMigrations.all)
            today = TodayAPI(sessions: SessionStore(), signals: signals, meetingsRoot: root)
            today.now = { now }
            log = TodayLog(database: database, today: today)
            node = try XCTUnwrap(NodeIdentity.nodeID(in: database))
        }

        func changes() throws -> [Change] { try database.read { try SyncLog.changes($0) } }
        var todayRows: Int {
            (try? database.read { try $0.rows("SELECT COUNT(*) FROM sync_changes WHERE record_type = ?", [SyncLog.today]).first?.first as? Int64 }).flatMap { $0 }.map(Int.init) ?? -1
        }
    }

    private func signal(_ id: String, minutes: Double = 10) -> Signal {
        Signal(id: id, title: "Build \(id)", subtitle: "main", url: URL(string: "https://example.com/\(id)"),
               date: now.addingTimeInterval(-minutes * 60), label: "CI failed", symbol: "xmark.octagon", mood: .failed, ask: "Why?", detail: "SECRET detail text")
    }

    private func phoneToday(_ phone: PhoneCacheDatabase, of mac: Mac, _ kind: String) throws -> RemoteToday? {
        try CachedToday(database: phone, node: { mac.node }).today(kind: kind)
    }

    // MARK: S1

    /// What the Mac shows is what the phone reads, for both kinds, and it is still there after the phone's database opens again.
    func testTheListsTheMacShowsAreOnThePhoneAfterTheSync() async throws {
        let mac = try Mac(root: directory, now: now)
        mac.signals.add(signal("ci"), notify: false)
        mac.log.flush()
        do { try PhoneCacheDatabase(directory: directory).apply(try mac.changes()) }
        let phone = PhoneCacheDatabase(directory: directory)
        for kind in Brief.Kind.allCases {
            let expected = RemoteResources.todayDTO(mac.today.brief(BriefRequest(kind: kind)))
            XCTAssertEqual(try phoneToday(phone, of: mac, kind.rawValue), expected, kind.rawValue)
        }
        let brief = try XCTUnwrap(phoneToday(phone, of: mac, "brief"))
        XCTAssertEqual(brief.sections.first { $0.id == "alerts" }?.items.map(\.title), ["Build ci"])
    }

    func testAPhoneThatNeverSyncedHasNoListAndNeverShowsAnotherMacs() async throws {
        let mac = try Mac(root: directory, now: now)
        mac.log.flush()
        let phone = PhoneCacheDatabase(directory: directory)
        XCTAssertNil(try phoneToday(phone, of: mac, "brief"), "nothing synced yet")
        try phone.apply(try mac.changes())
        XCTAssertNotNil(try phoneToday(phone, of: mac, "brief"))
        XCTAssertNil(try CachedToday(database: phone, node: { "node_00000000000000cc" }).today(kind: "brief"))
        XCTAssertNil(try CachedToday(database: phone, node: { nil }).today(kind: "brief"))
    }

    // MARK: S2

    /// A change on the Mac replaces the record's fields, and a pass with nothing new logs nothing.
    func testAChangeOnTheMacReachesThePhoneAndAnIdlePassWritesNothing() async throws {
        let mac = try Mac(root: directory, now: now), phone = PhoneCacheDatabase(directory: directory)
        mac.log.flush()
        try phone.apply(try mac.changes())
        XCTAssertTrue(try XCTUnwrap(phoneToday(phone, of: mac, "brief")).isEmpty)

        mac.signals.add(signal("ci"), notify: false)
        mac.log.flush()
        try phone.apply(try mac.changes())
        XCTAssertEqual(try XCTUnwrap(phoneToday(phone, of: mac, "brief")).sections.first { $0.id == "alerts" }?.items.count, 1)

        let rows = mac.todayRows
        mac.log.flush()
        XCTAssertEqual(mac.todayRows, rows, "nothing changed, so nothing is logged")
    }

    /// The log holds two records however often the lists change: each change replaces fields, and nothing is appended or deleted.
    func testTheLogDoesNotGrowWithEveryRebuild() async throws {
        let mac = try Mac(root: directory, now: now)
        for index in 0..<30 {
            mac.signals.add(signal("a\(index)", minutes: Double(index)), notify: false)
            mac.log.flush()
        }
        let records = try mac.database.read { try $0.rows("SELECT COUNT(DISTINCT record_id) FROM sync_versions WHERE record_type = ?", [SyncLog.today]).first?.first as? Int64 }
        XCTAssertEqual(records, 2, "one record for the brief and one for the recap")
        let deletes = try mac.changes().filter { $0.recordType == SyncLog.today && $0.op == .delete }
        XCTAssertTrue(deletes.isEmpty)
        let versions = try mac.database.read { try $0.rows("SELECT COUNT(*) FROM sync_versions WHERE record_type = ?", [SyncLog.today]).first?.first as? Int64 }
        XCTAssertEqual(versions, 6, "three fields for each record")
        XCTAssertEqual(mac.todayRows, 6, "only the latest change of each field stays, not every rebuild")
    }

    // MARK: Bounds and privacy

    /// A list is cut to `maxTodayItems` rows and each text to a length, and an alert's detail is never part of it.
    func testTheRecordIsBoundedAndCarriesOnlyWhatARowDraws() async throws {
        let items = (0..<150).map { TodayItem(id: "i\($0)", title: String(repeating: "x", count: 1000), subtitle: String(repeating: "y", count: 1000),
                                                 target: TodayTarget(type: .alert, id: "a\($0)")) }
        let big = RemoteToday(kind: "brief", title: "Morning brief", lines: ["1", "2", "3", "4", "5", "6"], sections: [
            TodaySection(id: "alerts", title: "Alerts", items: Array(items.prefix(80))), TodaySection(id: "open", title: "Open", items: Array(items.suffix(70))),
        ])
        let fields = Dictionary(uniqueKeysWithValues: SyncLog.todayFields(big).map { ($0.0, SyncLog.json($0.1)) })
        let sections = try JSONDecoder().decode([TodaySection].self, from: Data(try XCTUnwrap(fields["sections"].flatMap { try? JSONDecoder().decode(String.self, from: Data($0.utf8)) }).utf8))
        XCTAssertEqual(sections.flatMap(\.items).count, SyncLog.maxTodayItems)
        XCTAssertEqual(sections.first?.items.first?.title.count, 200)

        let mac = try Mac(root: directory, now: now)
        mac.signals.add(signal("ci"), notify: false)
        mac.log.flush()
        let logged = try mac.changes().filter { $0.recordType == SyncLog.today }.map(\.value).joined()
        XCTAssertFalse(logged.contains("SECRET"), "an alert's detail stays on the Mac")
    }

    // MARK: S3

    /// A Mac that sends no Today (an older one) leaves the list empty and the sync applies as before. A record with a field the phone
    /// cannot read is left out.
    func testAMacWithoutTodayLeavesTheListEmptyAndAnUnreadableRecordIsIgnored() async throws {
        let mac = try Mac(root: directory, now: now)
        mac.log.flush()
        let all = try mac.changes()
        XCTAssertFalse(all.isEmpty)

        let older = PhoneCacheDatabase(directory: directory.appendingPathComponent("older"))
        try older.apply(all.filter { $0.recordType != SyncLog.today })
        XCTAssertNil(try phoneToday(older, of: mac, "brief"))
        XCTAssertNil(try phoneToday(older, of: mac, "recap"))

        let broken = PhoneCacheDatabase(directory: directory.appendingPathComponent("broken"))
        try broken.apply(all.map { change in
            guard change.field == "sections" else { return change }
            return Change(id: change.id, recordType: change.recordType, recordID: change.recordID, field: change.field, op: change.op,
                          entry: change.entry, value: "\"not json\"", version: change.version, nodeID: change.nodeID, agentID: change.agentID)
        })
        XCTAssertNil(try phoneToday(broken, of: mac, "brief"), "the sections do not decode")
    }
}
