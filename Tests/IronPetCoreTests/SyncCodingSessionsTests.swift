import XCTest
import IronPetKit
@testable import IronPetCore

/// The coding sessions of a Mac reach the phone through the change log (#939): the Mac logs the sessions its Agents views list, the phone
/// reads them from its own database, and only the paired Mac's sessions show.
@MainActor
final class SyncCodingSessionsTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sync-sessions-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    @MainActor private struct Mac {
        let database: Database
        let store = SessionStore()
        let log: CodingSessionLog
        let node: String

        init() throws {
            database = try Database(path: nil, migrations: AppMigrations.all)
            log = CodingSessionLog(database: database, store: store)
            node = try XCTUnwrap(NodeIdentity.nodeID(in: database))
        }

        /// The Mac's list becomes `sessions`, and the log catches up.
        func show(_ sessions: [AgentSession]) {
            store.loadPreview(sessions)
            log.flush()
        }

        func changes() throws -> [Change] { try database.read { try SyncLog.changes($0) } }
        var sessionRows: Int { (try? database.read { try $0.rows("SELECT COUNT(*) FROM sync_changes WHERE record_type = ?", [SyncLog.codingSession]).first?.first as? Int64 }) .flatMap { $0 }.map(Int.init) ?? -1 }
    }

    private func session(_ id: String, _ status: AgentStatus, detail: String? = nil, edited: [String] = [], at: TimeInterval = 0) -> AgentSession {
        var session = AgentSession(id: id, source: .claude, status: status, prompt: "Fix the login test", detail: detail,
                                   updatedAt: Date(timeIntervalSince1970: 1_800_000_000 + at), editedFiles: edited)
        session.origin.workspace = "/work/demo-app"
        return session
    }

    private func phoneSessions(_ phone: PhoneCacheDatabase, of mac: Mac) throws -> [RemoteAgent] {
        try CachedCodingSessions(database: phone, node: { mac.node }).list()
    }

    // MARK: S1 and S2

    /// S2: a state change on the Mac is logged, and the phone shows it after it applies the log.
    func testASessionChangeOnTheMacShowsOnThePhoneAfterTheSync() async throws {
        let mac = try Mac(), phone = PhoneCacheDatabase(directory: directory)
        mac.show([session("claude:a", .running), session("claude:b", .done)])
        try phone.apply(try mac.changes())
        let first = try phoneSessions(phone, of: mac)
        XCTAssertEqual(Set(first.map(\.id)), ["claude:a", "claude:b"])
        XCTAssertEqual(first.first { $0.id == "claude:a" }?.status, .running)

        mac.show([session("claude:a", .needsInput, detail: "Allow npm test?", at: 30), session("claude:b", .done)])
        try phone.apply(try mac.changes())
        let second = try phoneSessions(phone, of: mac)
        XCTAssertEqual(second.first { $0.id == "claude:a" }?.status, .needsInput)
        XCTAssertEqual(second.first { $0.id == "claude:a" }?.detail, "Allow npm test?")
    }

    /// S2: a session the Mac marked as seen leaves the phone's list too.
    func testASessionThatLeavesTheMacsListLeavesThePhonesList() async throws {
        let mac = try Mac(), phone = PhoneCacheDatabase(directory: directory)
        mac.show([session("claude:a", .done), session("claude:b", .running)])
        try phone.apply(try mac.changes())
        mac.show([session("claude:b", .running)])
        try phone.apply(try mac.changes())
        XCTAssertEqual(try phoneSessions(phone, of: mac).map(\.id), ["claude:b"])
    }

    /// S1: the sessions are in the phone's database, so a launch with the Mac away reads them.
    func testTheSyncedSessionsAreThereAfterTheDatabaseOpensAgain() async throws {
        let mac = try Mac()
        mac.show([session("claude:a", .needsInput, detail: "Allow npm test?")])
        do { try PhoneCacheDatabase(directory: directory).apply(try mac.changes()) }
        let reopened = PhoneCacheDatabase(directory: directory)
        let list = try phoneSessions(reopened, of: mac)
        XCTAssertEqual(list.map(\.id), ["claude:a"])
        XCTAssertEqual(list.first?.detail, "Allow npm test?")
    }

    /// A session that finished and is asked about again comes back, though its delete was logged.
    func testASessionThatComesBackAfterItsDeleteShowsAgain() async throws {
        let mac = try Mac(), phone = PhoneCacheDatabase(directory: directory)
        mac.show([session("claude:a", .done)])
        try phone.apply(try mac.changes())
        mac.show([])
        try phone.apply(try mac.changes())
        XCTAssertEqual(try phoneSessions(phone, of: mac), [])
        mac.show([session("claude:a", .running, at: 600)])
        try phone.apply(try mac.changes())
        XCTAssertEqual(try phoneSessions(phone, of: mac).map(\.status), [.running])
    }

    // MARK: S3

    /// S3: a phone that never synced sessions from this Mac shows none for it, and the sessions of another Mac never show as its.
    func testOnlyTheSessionsOfTheNamedMacShow() async throws {
        let one = try Mac(), two = try Mac(), phone = PhoneCacheDatabase(directory: directory)
        XCTAssertEqual(try phoneSessions(phone, of: one), [], "nothing synced yet")
        one.show([session("claude:a", .running)])
        two.show([session("claude:z", .needsInput)])
        try phone.apply(try one.changes())
        try phone.apply(try two.changes())
        XCTAssertEqual(try phoneSessions(phone, of: one).map(\.id), ["claude:a"])
        XCTAssertEqual(try phoneSessions(phone, of: two).map(\.id), ["claude:z"])
        XCTAssertEqual(try CachedCodingSessions(database: phone, node: { nil }).list(), [], "a pairing without a node id has none")
        XCTAssertEqual(try CachedCodingSessions(database: phone, node: { "node_unknown" }).list(), [])
    }

    /// S3: a record under one Mac's id that another node logged is not that Mac's session.
    func testAnotherNodeCannotLogASessionUnderAMacsId() async throws {
        let one = try Mac(), two = try Mac(), phone = PhoneCacheDatabase(directory: directory)
        let forged = RemoteAgent(id: "claude:fake", workspace: "evil")
        try two.database.write { try SyncLog.logCodingSession($0, forged, node: one.node) }
        try phone.apply(try two.changes())
        XCTAssertEqual(try phoneSessions(phone, of: one), [])
    }

    // MARK: S4

    /// S4: a phone that does not know the kind keeps working: the changes are merged into its log and nothing reads them. A Mac that
    /// does not send the kind leaves the list empty.
    func testAnUnknownKindAndAMissingKindAreBothHandled() async throws {
        let mac = try Mac(), phone = PhoneCacheDatabase(directory: directory)
        let version = FieldVersion(wallMs: 1_800_000_000_000, counter: 1, node: mac.node)
        let future = Change(id: Change.id(node: mac.node, sequence: 1), recordType: "future_kind", recordID: "x", field: "name", op: .set, value: "\"a\"",
                            version: version, nodeID: mac.node, agentID: nil)
        XCTAssertNoThrow(try phone.apply([future]))
        XCTAssertEqual(try phoneSessions(phone, of: mac), [])
        mac.show([])
        XCTAssertNoThrow(try phone.apply(try mac.changes()))
        XCTAssertEqual(try phoneSessions(phone, of: mac), [])
    }

    /// S4: another Mac that receives the records takes them into its log and changes nothing of its own.
    func testAnotherMacTakesTheRecordsWithoutChangingItsOwnData() async throws {
        let one = try Mac(), two = try Mac()
        one.show([session("claude:a", .running)])
        let before = try two.changes().count
        XCTAssertNoThrow(try two.database.write { try SyncLog.apply($0, try one.changes()) })
        XCTAssertGreaterThan(try two.changes().count, before)
        two.log.flush()
        XCTAssertEqual(try two.database.read { try SyncLog.loggedCodingSessions($0, node: two.node) }, [], "the other Mac's session is not this Mac's")
    }

    // MARK: Size

    /// A pass with nothing new logs nothing, and a session that only touched its time is not logged again.
    func testALogPassLogsOnlyWhatTheAgentsTabDraws() async throws {
        let mac = try Mac()
        mac.show([session("claude:a", .running)])
        let rows = mac.sessionRows
        mac.show([session("claude:a", .running)])
        mac.show([session("claude:a", .running, at: 5)])
        XCTAssertEqual(mac.sessionRows, rows)
        mac.show([session("claude:a", .done, at: 10)])
        XCTAssertGreaterThan(mac.sessionRows, rows)
    }

    /// Sessions that end leave only their delete, so a day of sessions does not stay in the log, on the Mac or on the phone.
    func testEndedSessionsLeaveOnlyTheirDeleteInTheLogOfTheMacAndThePhone() async throws {
        let mac = try Mac(), phone = PhoneCacheDatabase(directory: directory)
        for round in 0..<20 {
            let id = "claude:s\(round)"
            mac.show([session(id, .running), session("claude:long", .running)])
            mac.show([session(id, .needsInput, detail: "Allow?", at: 5), session("claude:long", .running)])
            mac.show([session(id, .done, at: 9), session("claude:long", .running)])
            try phone.apply(try mac.changes())
            mac.show([session("claude:long", .running)])
        }
        try phone.apply(try mac.changes())
        let live = SyncLog.codingSessionFields.count
        XCTAssertLessThanOrEqual(mac.sessionRows, live + 20, "the live session's fields and one delete for each ended session")
        let phoneRows = try phone.database.read { try $0.rows("SELECT COUNT(*) FROM sync_changes WHERE record_type = ?", [SyncLog.codingSession]).first?.first as? Int64 }
        XCTAssertLessThanOrEqual(Int(phoneRows ?? 0), live + 20)
        XCTAssertEqual(try phoneSessions(phone, of: mac).map(\.id), ["claude:long"])
    }

    /// The Mac logs the most urgent hundred, and an earlier run's sessions that are not listed now are deleted at the first pass.
    func testTheLogHoldsAHundredSessionsAndAFreshRunDeletesTheOldOnes() async throws {
        let mac = try Mac()
        mac.show((0..<130).map { session("claude:s\($0)", .running, at: TimeInterval($0)) })
        XCTAssertEqual(try mac.database.read { try SyncLog.loggedCodingSessions($0, node: mac.node) }.count, SyncLog.maxCodingSessions)

        let relaunched = CodingSessionLog(database: mac.database, store: SessionStore())
        relaunched.flush()
        XCTAssertEqual(try mac.database.read { try SyncLog.loggedCodingSessions($0, node: mac.node) }, [], "no session survives a quit")
    }

    /// Nothing of a terminal goes into a record: a failed tool's error text, the last reply and the edited files stay on the Mac, and every
    /// field is cut to a length.
    func testTheFieldsAreOnlyWhatARowDrawsAndAFailedToolsOutputStaysOnTheMac() async throws {
        let mac = try Mac()
        var failed = session("claude:f", .failed, detail: "npm ERR! secret=hunter2", edited: ["/work/demo-app/a.swift", "/work/demo-app/b.swift"])
        failed.lastResponse = String(repeating: "x", count: 5_000)
        failed.prompt = String(repeating: "p", count: 5_000)
        mac.show([failed, session("claude:n", .needsInput, detail: "Allow npm test?")])
        let changes = try mac.changes().filter { $0.recordType == SyncLog.codingSession }
        XCTAssertEqual(Set(changes.map(\.field)), Set(SyncLog.codingSessionFields))
        XCTAssertLessThan(changes.map(\.value.count).max() ?? 0, 600)
        XCTAssertFalse(changes.contains { $0.value.contains("hunter2") || $0.value.contains("/work/demo-app/") || $0.value.contains("a.swift") })
        let phone = PhoneCacheDatabase(directory: directory)
        try phone.apply(try mac.changes())
        let shown = try phoneSessions(phone, of: mac)
        XCTAssertNil(shown.first { $0.id == "claude:f" }?.detail)
        XCTAssertEqual(shown.first { $0.id == "claude:n" }?.detail, "Allow npm test?")
    }
}
