import XCTest
import IronPetKit
@testable import IronPetCore

/// #705 across three devices that were each used alone: a phone, Mac A and Mac B. The phone pairs with A, A with B, and the phone with
/// B, and after each pairing the devices exchange their logs both ways, as `PeerSync` does. The tests cover what the per-task tests
/// do not: the merges together, through a device in between, and a second round that changes nothing.
@MainActor
final class SyncMergeOnPairTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sync-merge-on-pair-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        SyncFiles.shared = nil
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Devices

    private enum Device {
        case mac(Database)
        case phone(PhoneCacheDatabase)

        func changes() throws -> [Change] {
            switch self {
            case .mac(let database): return try database.read { try SyncLog.changes($0) }
            case .phone(let phone): return try phone.changes()
            }
        }

        func apply(_ changes: [Change]) throws {
            switch self {
            case .mac(let database): try database.write { try SyncLog.apply($0, changes) }
            case .phone(let phone): try phone.apply(changes)
            }
        }

        var database: Database {
            switch self {
            case .mac(let database): return database
            case .phone(let phone): return phone.database
            }
        }
    }

    /// A Mac opens its memory store at launch, which makes its `me` page; the test does the same so that no read makes it later.
    private func mac() throws -> Device {
        let database = try Database(path: nil, migrations: AppMigrations.all)
        _ = EntityMemoryStore(database: database)
        return .mac(database)
    }

    private func phone(_ name: String) -> Device {
        .phone(PhoneCacheDatabase(directory: directory.appendingPathComponent(name, isDirectory: true)))
    }

    /// One sync of a pair: each side applies what the other held before either applied anything. Two passes, as the exchange runs until
    /// neither side has more.
    private func sync(_ x: Device, _ y: Device) throws {
        for _ in 0..<2 {
            let fromX = try x.changes(), fromY = try y.changes()
            try x.apply(fromY)
            try y.apply(fromX)
        }
    }

    // MARK: Data

    private func inbox(_ device: Device, id: String, title: String) throws {
        try device.database.write { db in
            try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.inboxItem, id: id, fields: [("title", title)]), agent: nil)
        }
    }

    private func session(_ device: Device, id: String, owner: String) throws {
        try device.database.write { db in
            try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.chatThread, id: id, fields: [("owner", owner)]), agent: .default)
        }
    }

    private func setMacPet(_ device: Device, name: String, sprite: String?, at: Date) throws {
        guard case .mac(let database) = device else { return XCTFail("a Mac") }
        try AgentRegistry(database: database, now: { at }).update(AgentID.default.rawValue, AgentRecordPatch(name: name, pet: .some(sprite)))
    }

    private func addAgent(_ device: Device, id: String, name: String, instructions: String = "Review diffs.", created: Double) throws {
        try device.database.write { db in
            let number = ((try db.rows("SELECT MAX(number) FROM agents").first?.first as? Int64) ?? 1) + 1
            try db.execute("""
                INSERT INTO agents(id, number, name, pet, agent_cli, model, cli_models, instructions, permissions, legacy_imported, created, updated, enabled)
                VALUES(?, ?, ?, NULL, 'claude', 'sonnet', '{}', ?, '{}', 1, ?, ?, 1)
                """, [id, number, name, instructions, created, created])
            try SyncLog.record(db, now: Date(timeIntervalSince1970: created))
        }
    }

    private func page(_ device: Device, id: String, name: String, fact: String) throws {
        try device.database.write { db in
            try db.execute("INSERT INTO memory_entities(id, type, name, mentions, ref, sources) VALUES(?, 'person', ?, 1, ?, 'chat:test')",
                           [id, name, "page_" + id.replacingOccurrences(of: ":", with: "_")])
            try SyncLog.record(db, now: Date())
        }
        _ = try? EntityMemoryStore(database: device.database).addClaim(fact, to: id).get()
    }

    // MARK: Reads

    private func ids(_ device: Device, _ type: String) throws -> [String] {
        try device.database.read { try $0.rows("SELECT DISTINCT record_id FROM sync_versions WHERE record_type = ? ORDER BY 1", [type]) }
            .compactMap { $0[0] as? String }
    }

    /// The agents a user sees: other nodes' agent 1 is left out, as the registry's list leaves it out.
    private func agents(_ device: Device) throws -> [String] {
        guard case .mac(let database) = device else { return [] }
        return AgentRegistry(database: database).list().map(\.id).sorted()
    }

    private func pagesOfMe(_ device: Device) throws -> Set<String> {
        switch device {
        case .mac(let database): return Set(EntityMemoryStore(database: database).claims(of: "me").map(\.text))
        case .phone(let phone): return Set(try CachedMemory(database: phone).pages().first { $0.id == "me" }?.facts ?? [])
        }
    }

    private func pageNames(_ device: Device) throws -> [String] {
        switch device {
        case .mac(let database): return EntityMemoryStore(database: database).entities().map(\.name).sorted()
        // Plain SQL: `CachedMemory.pages()` creates the default page, which logs a change and would move the counts under test.
        case .phone(let phone):
            return try phone.database.read { try $0.rows("SELECT name FROM standalone_memory_entities") }.compactMap { $0[0] as? String }.sorted()
        }
    }

    /// The numbers a second sync must leave as they are.
    private struct Counts: Equatable {
        var changes: Int
        var inbox: [String]
        var sessions: [String]
        var pages: [String]
        var agents: [String]
    }

    private func counts(_ device: Device) throws -> Counts {
        Counts(changes: try device.changes().count, inbox: try ids(device, SyncLog.inboxItem), sessions: try ids(device, SyncLog.chatThread),
               pages: try pageNames(device), agents: try agents(device))
    }

    // MARK: Scenarios

    /// S1, S2, S3, S6: a phone with its own sessions, inbox, About-you answers and pet, and two Macs with theirs. After they pair in a
    /// chain, every device has all items once, one `me` page with every fact, and one pet, and a second round changes nothing.
    func testAPhoneAndTwoMacsEndWithOneOfEachAndASecondRoundChangesNothing() async throws {
        let a = try mac(), b = try mac(), phone = phone("phone")
        guard case .phone(let standalone) = phone else { return XCTFail("a phone") }

        // The phone alone: 3 sessions, 5 inbox items, an About-you answer and a pet.
        for index in 0..<3 { try session(phone, id: "phone-session-\(index)", owner: "phone") }
        for index in 0..<5 { try inbox(phone, id: "phone-item-\(index)", title: "Phone item \(index)") }
        XCTAssertEqual(CachedMemory(database: standalone).saveAboutYou([("Works in", "Works in: Meetings and email")]), 1)
        standalone.setPet(SyncedPet(id: "bunny", name: "Bunny"), now: Date(timeIntervalSinceNow: 10))

        // Mac A: sessions, inbox, a `me` fact, a pet chosen earlier than the phone's.
        for index in 0..<2 { try session(a, id: "a-session-\(index)", owner: "a") }
        for index in 0..<2 { try inbox(a, id: "a-item-\(index)", title: "A item \(index)") }
        guard case .mac(let databaseA) = a, case .mac(let databaseB) = b else { return XCTFail("Macs") }
        _ = try EntityMemoryStore(database: databaseA).addClaim("Lives in Belgrade", to: "me").get()
        try setMacPet(a, name: "Ghost", sprite: nil, at: Date(timeIntervalSinceNow: 1))

        // Mac B: its own, with a different fact about the user and a person page both Macs have.
        try session(b, id: "b-session-0", owner: "b")
        try inbox(b, id: "b-item-0", title: "B item 0")
        _ = try EntityMemoryStore(database: databaseB).addClaim("Prefers short replies", to: "me").get()
        try page(a, id: "person:maya", name: "Maya", fact: "Leads payments")
        try page(b, id: "person:maya", name: "Maya", fact: "Runs the Berlin office")

        try sync(phone, a)
        try sync(a, b)
        try sync(phone, b)
        try sync(phone, a)
        try sync(a, b)

        let all = [phone, a, b]
        for device in all {
            XCTAssertEqual(try ids(device, SyncLog.chatThread).count, 6, "all 6 sessions on every device")
            XCTAssertEqual(try ids(device, SyncLog.inboxItem).count, 8, "all 8 inbox items on every device")
            XCTAssertEqual(try pagesOfMe(device), ["Lives in Belgrade", "Prefers short replies", "Works in: Meetings and email"],
                           "one me page with the facts of all three")
            XCTAssertEqual(try pageNames(device).filter { $0 == "Maya" }.count, 1, "one page for a person both Macs had")
        }
        for device in [a, b] {
            guard case .mac(let database) = device else { continue }
            let pet = try XCTUnwrap(AgentRegistry(database: database).get(AgentID.default.rawValue))
            XCTAssertEqual(pet.name, "Bunny", "the pet changed last wins on every device")
            XCTAssertEqual(AgentRegistry(database: database).list().map(\.id), [AgentID.default.rawValue],
                           "another device's agent 1 is no second pet or agent")
        }
        XCTAssertEqual(standalone.pet?.name, "Bunny")

        // S6: another round, in both directions and in every pairing, changes no list and no count.
        let before = try all.map(counts)
        try sync(phone, a)
        try sync(a, b)
        try sync(phone, b)
        try sync(b, a)
        XCTAssertEqual(try all.map(counts), before)
    }

    /// The agents of #795: the same agent made on both Macs, with a phone that never held either,
    /// leave one of them on both Macs after a chain of pairings, and a second round merges nothing again.
    func testSameAgentsOnTwoMacsMergeOnceAndAPhoneInBetweenChangesNothing() async throws {
        let a = try mac(), b = try mac(), phone = phone("phone")
        try addAgent(a, id: "agent_bbbb", name: "Reviewer", created: 1_000)
        try addAgent(b, id: "agent_aaaa", name: "Reviewer", created: 1_001)
        try addAgent(b, id: "agent_writer", name: "Writer", created: 1_002)
        try addAgent(a, id: "agent_writer2", name: "Writer", instructions: "Write long.", created: 1_003)

        try sync(a, b)
        try sync(phone, a)
        try sync(phone, b)
        try sync(a, b)

        for device in [a, b] {
            let reviewers = try device.database.read { try $0.rows("SELECT id FROM agents WHERE name = 'Reviewer'") }.compactMap { $0[0] as? String }
            XCTAssertEqual(reviewers, ["agent_aaaa"], "the lower id survives on every Mac")
            XCTAssertEqual(try device.database.read { try $0.rows("SELECT COUNT(*) FROM agents WHERE name = 'Writer'") }.first?.first as? Int64, 2,
                           "Writers with a different setup stay apart")
        }

        let before = try [a, b, phone].map(counts)
        try sync(a, b)
        try sync(phone, a)
        try sync(phone, b)
        XCTAssertEqual(try [a, b, phone].map(counts), before)
    }

    /// People with different names stay two pages on every device, and an alias removed on one Mac stays removed on all three.
    func testDifferentNamesStayApartAndARemovedAliasStaysRemoved() async throws {
        let a = try mac(), b = try mac(), phone = phone("phone")
        guard case .mac(let databaseA) = a else { return XCTFail("a Mac") }
        try page(a, id: "person:sam", name: "Sam", fact: "Plays chess")
        try page(b, id: "person:sam-lee", name: "Sam Lee", fact: "Plays chess")
        try databaseA.write { db in try db.execute("UPDATE memory_entities SET aliases = 'Sammy\nSamuel' WHERE id = 'person:sam'") }
        try databaseA.write { try SyncLog.record($0, now: Date()) }

        try sync(a, b)
        try sync(phone, a)
        try sync(phone, b)

        for device in [a, b, phone] {
            let names = try pageNames(device)
            XCTAssertTrue(names.contains("Sam") && names.contains("Sam Lee"), "no fuzzy matching of different names")
            XCTAssertEqual(names.filter { $0 == "Sam" || $0 == "Sam Lee" }.count, 2)
        }

        let store = EntityMemoryStore(database: databaseA)
        try store.syncedWrite { try $0.execute("UPDATE memory_entities SET aliases = 'Sammy' WHERE id = 'person:sam'") }
        try sync(a, b)
        try sync(phone, a)
        try sync(phone, b)
        try sync(a, b)
        func aliases(_ device: Device) throws -> Set<String> {
            let table = { if case .phone = device { return "standalone_memory_entities" } else { return "memory_entities" } }()
            let text = try device.database.read { try $0.rows("SELECT aliases FROM \(table) WHERE id = 'person:sam'") }.first?.first as? String ?? ""
            return Set(text.split(separator: "\n").map(String.init))
        }
        for device in [a, b, phone] { XCTAssertEqual(try aliases(device), ["Sammy"], "Samuel stays removed") }
    }
}
