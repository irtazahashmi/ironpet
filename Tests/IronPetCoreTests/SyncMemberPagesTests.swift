import XCTest
import IronPetKit
@testable import IronPetCore

/// #794: after pairing there is one page for the user with the facts of both devices, and pages with the same id keep the aliases of
/// both devices.
@MainActor
final class SyncMemberPagesTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sync-me-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func changes(_ database: Database) throws -> [Change] { try database.read { try SyncLog.changes($0) } }

    /// S1: the phone's About-you answers and the Mac's own `me` page become one page with every fact, on both devices.
    func testTheAboutYouAnswersAndTheMacsMePageBecomeOnePageWithTheFactsOfBoth() async throws {
        let mac = try Database(path: nil, migrations: AppMigrations.all)
        let phone = PhoneCacheDatabase(directory: directory)
        let memory = CachedMemory(database: phone)
        XCTAssertEqual(memory.saveAboutYou([("Works in", "Works in: Meetings and email")]), 1)
        let store = EntityMemoryStore(database: mac)
        _ = try store.addClaim("Lives in Belgrade", to: "me").get()

        let fromPhone = try phone.changes(), fromMac = try changes(mac)
        try mac.write { try SyncLog.apply($0, fromPhone) }
        try phone.apply(fromMac)

        let onMac = EntityMemoryStore(database: mac)
        XCTAssertEqual(onMac.entities().filter { $0.type == .me }.count, 1)
        XCTAssertEqual(Set(onMac.claims(of: "me").map(\.text)), ["Lives in Belgrade", "Works in: Meetings and email"])
        let pages = try memory.pages()
        XCTAssertEqual(pages.filter { $0.id == "me" }.count, 1)
        XCTAssertEqual(Set(pages.first { $0.id == "me" }?.facts ?? []), ["Lives in Belgrade", "Works in: Meetings and email"])
        XCTAssertFalse(pages.contains { $0.name.hasPrefix("About me:") })
        XCTAssertEqual(onMac.entities().first { $0.type == .me }?.name, "About me")
    }

    /// Facts the phone kept on "About me: <question>" pages move to `me` by changing their `entity`, so each stays valid on the Mac.
    func testOldAboutMePagesMoveIntoMeWithTheirFacts() async throws {
        let mac = try Database(path: nil, migrations: AppMigrations.all)
        let phone = PhoneCacheDatabase(directory: directory)
        let memory = CachedMemory(database: phone)
        XCTAssertFalse(memory.write(title: "About me: hours", body: "Works 9 to 5").isEmpty)
        XCTAssertEqual(memory.moveAboutMePages(), 1)
        XCTAssertEqual(try memory.pages().map(\.id), ["me"])

        try mac.write { try SyncLog.apply($0, try phone.changes()) }
        let onMac = EntityMemoryStore(database: mac)
        XCTAssertEqual(onMac.claims(of: "me").map(\.text), ["Works 9 to 5"])
    }

    /// #1315 S5: a note added and a fact edited on the phone reach the Mac once each through its own apply code, and a fact the Mac
    /// added shows on the phone.
    func testANoteAndAnEditOnThePhoneReachTheMacOnceAndAFactOfTheMacReachesThePhone() async throws {
        let mac = try Database(path: nil, migrations: AppMigrations.all)
        let phone = PhoneCacheDatabase(directory: directory)
        let memory = CachedMemory(database: phone)
        let id = memory.write(title: "Payments", body: "Moves to Stripe in March.")
        try mac.write { try SyncLog.apply($0, try phone.changes()) }
        let onMac = EntityMemoryStore(database: mac)
        XCTAssertEqual(onMac.claims(of: id).map(\.text), ["Moves to Stripe in March."])

        let sent = Set(try phone.changes().map(\.id))
        let note = try memory.add(note: "Invoices go out on Fridays.", toPage: id)
        let edited = try memory.edit(claim: try memory.claims(of: id)[0].ref, to: "Moves to Stripe in April.")
        let fresh = try phone.changes().filter { !sent.contains($0.id) }
        XCTAssertEqual(fresh.filter { $0.op == .append && $0.entry == note }.count, 1)
        XCTAssertEqual(fresh.filter { $0.op == .append && $0.entry == edited }.count, 1)
        try mac.write { try SyncLog.apply($0, fresh) }
        try mac.write { try SyncLog.apply($0, fresh) }
        XCTAssertEqual(Set(onMac.claims(of: id).map(\.text)), ["Invoices go out on Fridays.", "Moves to Stripe in April."])
        XCTAssertEqual(onMac.claims(of: id).count, 2, "a second apply adds nothing")

        _ = try onMac.addClaim("Payouts take two days.", to: id).get()
        try phone.apply(try changes(mac))
        XCTAssertTrue(try memory.claims(of: id).map(\.text).contains("Payouts take two days."))
    }

    // MARK: Aliases

    private let nodeA = "node_00000000000000aa", nodeB = "node_00000000000000bb"
    private var sequences: [String: Int64] = [:]

    private func change(_ node: String, _ field: String, _ value: String, wall: Int64) -> Change {
        sequences[node, default: 0] += 1
        return Change(id: Change.id(node: node, sequence: sequences[node]!), recordType: SyncLog.memoryEntity, recordID: "person:sam", field: field,
                      op: .set, entry: nil, value: value, version: FieldVersion(wallMs: wall, counter: 0, node: node), nodeID: node,
                      agentID: "\(node)/agent_default")
    }

    private func page(_ node: String, aliases: String, wall: Int64) -> [Change] {
        [("type", #""person""#), ("name", #""Sam""#), ("aliases", SyncLog.json(aliases)), ("identifiers", #""""#), ("mentions", "0"),
         ("ref", SyncLog.json("page_\(node.suffix(2))00000000")), ("sources", #""""#)].map { change(node, $0.0, $0.1, wall: wall) }
    }

    /// S2: two devices have `person:sam` with different aliases. After they sync, the page has both on both devices, and syncing again
    /// changes nothing.
    func testAPageBothDevicesHaveKeepsTheAliasesOfBothAndSyncingAgainChangesNothing() async throws {
        let fromA = page(nodeA, aliases: "Sammy", wall: 1_800_000_000_000)
        let fromB = page(nodeB, aliases: "Samuel", wall: 1_800_000_100_000)
        let mac = try Database(path: nil, migrations: AppMigrations.all)
        let phone = PhoneCacheDatabase(directory: directory)

        // The Mac met A's change first and B's second, and the phone the other way round: B's list wins the field on both.
        try mac.write { try SyncLog.apply($0, fromA) }
        try mac.write { try SyncLog.apply($0, fromB) }
        try phone.apply(fromB)
        try phone.apply(fromA)

        func aliases(_ rows: [[Database.Value]]) -> Set<String> {
            Set((rows.first?.first as? String)?.split(separator: "\n").map(String.init) ?? [])
        }
        let onMac = try mac.read { try $0.rows("SELECT aliases FROM memory_entities WHERE id = 'person:sam'") }
        let onPhone = try phone.database.read { try $0.rows("SELECT aliases FROM standalone_memory_entities WHERE id = 'person:sam'") }
        XCTAssertEqual(aliases(onMac), ["Sammy", "Samuel"])
        XCTAssertEqual(aliases(onPhone), ["Sammy", "Samuel"])
        XCTAssertEqual(onMac.first?.first as? String, onPhone.first?.first as? String, "both devices write the aliases in the same order")

        try mac.write { try SyncLog.apply($0, fromA + fromB) }
        try phone.apply(fromA + fromB)
        XCTAssertEqual(try mac.read { try $0.rows("SELECT aliases FROM memory_entities WHERE id = 'person:sam'") }.first?.first as? String,
                       onMac.first?.first as? String)
        XCTAssertEqual(try phone.database.read { try $0.rows("SELECT aliases FROM standalone_memory_entities WHERE id = 'person:sam'") }
            .first?.first as? String, onPhone.first?.first as? String)
    }

    // MARK: Removals

    private func aliasesOfMe(_ database: Database) throws -> [String] {
        let text = try database.read { try $0.rows("SELECT aliases FROM memory_entities WHERE id = 'me'") }.first?.first as? String ?? ""
        return text.split(separator: "\n").map(String.init)
    }

    /// An alias the user removed on one device stays removed after the other device, which still lists it, syncs, and syncing again
    /// changes nothing.
    func testAnAliasRemovedOnOneDeviceIsGoneOnBothAfterSyncAndSyncingAgainChangesNothing() async throws {
        let a = try Database(path: nil, migrations: AppMigrations.all)
        let b = try Database(path: nil, migrations: AppMigrations.all)
        let storeA = EntityMemoryStore(database: a), storeB = EntityMemoryStore(database: b)
        try storeA.syncedWrite { try $0.execute("UPDATE memory_entities SET aliases = 'me\nabout me\nSammy\nSamuel' WHERE id = 'me'") }
        // B learns the page and its aliases.
        try b.write { try SyncLog.apply($0, try self.changes(a)) }
        XCTAssertEqual(Set(try aliasesOfMe(b)), ["me", "about me", "Sammy", "Samuel"])

        XCTAssertTrue(storeA.removeFromUser("Sammy"))
        XCTAssertEqual(Set(try aliasesOfMe(a)), ["me", "about me", "Samuel"])
        // B edits something else meanwhile and still lists Sammy.
        try storeB.syncedWrite { try $0.execute("UPDATE memory_entities SET mentions = 5 WHERE id = 'me'") }

        let fromA = try changes(a), fromB = try changes(b)
        try a.write { try SyncLog.apply($0, fromB) }
        try b.write { try SyncLog.apply($0, fromA) }
        XCTAssertEqual(Set(try aliasesOfMe(a)), ["me", "about me", "Samuel"])
        XCTAssertEqual(try aliasesOfMe(a), try aliasesOfMe(b), "same list in the same order on both devices")
        let settled = try aliasesOfMe(a)
        let loggedA = try changes(a).count, loggedB = try changes(b).count

        try a.write { try SyncLog.apply($0, fromB) }
        try b.write { try SyncLog.apply($0, fromA) }
        XCTAssertEqual(try aliasesOfMe(a), settled)
        XCTAssertEqual(try aliasesOfMe(b), settled)
        XCTAssertEqual(try changes(a).count, loggedA, "applying again logs nothing")
        XCTAssertEqual(try changes(b).count, loggedB, "applying again logs nothing")
    }

    /// A device that still lists a removed alias and then edits the list (adds another alias, later than the removal) does not bring the
    /// removed alias back: it only carried it.
    func testAnAliasStaysRemovedWhenTheOtherDeviceEditsItsListAfterwards() async throws {
        let a = try Database(path: nil, migrations: AppMigrations.all)
        let b = try Database(path: nil, migrations: AppMigrations.all)
        let storeA = EntityMemoryStore(database: a), storeB = EntityMemoryStore(database: b)
        try storeA.syncedWrite { try $0.execute("UPDATE memory_entities SET aliases = 'me\nabout me\nSammy' WHERE id = 'me'") }
        try b.write { try SyncLog.apply($0, try self.changes(a)) }
        XCTAssertTrue(storeA.removeFromUser("Sammy"))
        try storeB.syncedWrite { try $0.execute("UPDATE memory_entities SET aliases = 'me\nabout me\nSammy\nSamuel' WHERE id = 'me'") }

        let fromA = try changes(a), fromB = try changes(b)
        try a.write { try SyncLog.apply($0, fromB) }
        try b.write { try SyncLog.apply($0, fromA) }
        XCTAssertEqual(Set(try aliasesOfMe(a)), ["me", "about me", "Samuel"])
        XCTAssertEqual(try aliasesOfMe(a), try aliasesOfMe(b))
    }

    /// The same with fixed versions: the other device's later edit of its list is newer than the removal.
    func testALaterEditOfTheListOnTheOtherDeviceDoesNotBringARemovedAliasBack() async throws {
        let removal = Change(id: Change.id(node: nodeA, sequence: 90), recordType: SyncLog.memoryEntity, recordID: "person:sam",
                             field: SyncLog.removalField("aliases"), op: .append, entry: SyncLog.removalEntry("person:sam", "aliases", "sammy"),
                             value: SyncLog.json(["text": "Sammy", "at": 2.0]), version: FieldVersion(wallMs: 1_800_000_200_000, counter: 0, node: nodeA),
                             nodeID: nodeA, agentID: "\(nodeA)/agent_default")
        let fromA = page(nodeA, aliases: "Sammy", wall: 1_800_000_000_000) + [removal, change(nodeA, "aliases", SyncLog.json(""), wall: 1_800_000_200_000)]
        let fromB = page(nodeB, aliases: "Sammy\nSamuel", wall: 1_800_000_300_000)
        let mac = try Database(path: nil, migrations: AppMigrations.all)
        let phone = PhoneCacheDatabase(directory: directory)
        try mac.write { try SyncLog.apply($0, fromA + fromB) }
        try phone.apply(fromB + fromA)
        func aliases(_ rows: [[Database.Value]]) -> String { rows.first?.first as? String ?? "" }
        XCTAssertEqual(aliases(try mac.read { try $0.rows("SELECT aliases FROM memory_entities WHERE id = 'person:sam'") }), "Samuel")
        XCTAssertEqual(aliases(try phone.database.read { try $0.rows("SELECT aliases FROM standalone_memory_entities WHERE id = 'person:sam'") }), "Samuel")
    }

    /// The device that removed an alias can add it again, and it stays on both devices.
    func testAnAliasRemovedAndAddedAgainOnTheSameDeviceComesBack() async throws {
        let a = try Database(path: nil, migrations: AppMigrations.all)
        let b = try Database(path: nil, migrations: AppMigrations.all)
        let storeA = EntityMemoryStore(database: a)
        try storeA.syncedWrite { try $0.execute("UPDATE memory_entities SET aliases = 'me\nabout me\nSammy' WHERE id = 'me'") }
        XCTAssertTrue(storeA.removeFromUser("Sammy"))
        try storeA.syncedWrite { try $0.execute("UPDATE memory_entities SET aliases = 'me\nabout me\nSammy' WHERE id = 'me'") }
        try b.write { try SyncLog.apply($0, try self.changes(a)) }
        XCTAssertEqual(Set(try aliasesOfMe(a)), ["me", "about me", "Sammy"])
        XCTAssertEqual(Set(try aliasesOfMe(b)), ["me", "about me", "Sammy"])
    }

    /// The phone merges the same removal.
    func testARemovalFromTheMacReachesThePhone() async throws {
        let mac = try Database(path: nil, migrations: AppMigrations.all)
        let phone = PhoneCacheDatabase(directory: directory)
        let store = EntityMemoryStore(database: mac)
        try store.syncedWrite { try $0.execute("UPDATE memory_entities SET aliases = 'me\nabout me\nSammy' WHERE id = 'me'") }
        try phone.apply(try changes(mac))
        func phoneAliases() throws -> String {
            try phone.database.read { try $0.rows("SELECT aliases FROM standalone_memory_entities WHERE id = 'me'") }.first?.first as? String ?? ""
        }
        XCTAssertTrue(try phoneAliases().contains("Sammy"))
        XCTAssertTrue(store.removeFromUser("Sammy"))
        try phone.apply(try changes(mac))
        XCTAssertEqual(try phoneAliases(), "me\nabout me")
    }
}
