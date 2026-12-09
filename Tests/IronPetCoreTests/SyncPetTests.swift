import XCTest
import IronPetKit
@testable import IronPetCore

/// One pet across Macs (#792): a `pet` record holds the name and sprite, the newest change wins on every Mac, and another Mac's
/// agent 1 is neither a pet nor an agent here.
@MainActor
final class SyncPetTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceNow: 3_600)

    private func fresh() throws -> Database { try Database(path: nil, migrations: AppMigrations.all) }
    private func node(_ database: Database) throws -> String { try XCTUnwrap(NodeIdentity.nodeID(in: database)) }
    private func changes(_ database: Database) throws -> [Change] { try database.read { try SyncLog.changes($0) } }

    private func sync(_ a: Database, _ b: Database) throws {
        let fromA = try changes(a), fromB = try changes(b)
        try a.write { try SyncLog.apply($0, fromB, now: t0) }
        try b.write { try SyncLog.apply($0, fromA, now: t0) }
    }

    /// What the user does in Settings: the pet changes in `config.json` and the app copies it onto agent 1.
    private func setPet(_ database: Database, name: String, sprite: String?, at: Date) throws {
        let registry = AgentRegistry(database: database, now: { at })
        try registry.update(AgentID.default.rawValue, AgentRecordPatch(name: name, pet: .some(sprite)))
    }

    private func agentOne(_ database: Database) throws -> AgentRecord { try XCTUnwrap(AgentRegistry(database: database).get(AgentID.default.rawValue)) }

    /// S1: Bunny on Mac A, Ghost chosen later on Mac B. After the sync both name one pet, the one changed last.
    func testTheNewestPetWinsOnBothMacs() async throws {
        let a = try fresh(), b = try fresh()
        try setPet(a, name: "Bunny", sprite: "~/pets/bunny.png", at: t0)
        try setPet(b, name: "Ghost", sprite: nil, at: t0.addingTimeInterval(60))
        try setPet(b, name: "Ghosty", sprite: nil, at: t0.addingTimeInterval(61))
        try sync(a, b)
        for database in [a, b] {
            let pet = try agentOne(database)
            XCTAssertEqual(pet.name, "Ghosty")
            XCTAssertNil(pet.pet)
        }
    }

    /// S1: neither Mac lists or shows an agent or pet for the other Mac's agent 1, though the record is kept.
    func testAnotherMacsAgentOneIsNotAnAgentOrAPet() async throws {
        let a = try fresh(), b = try fresh()
        try sync(a, b)
        for (mine, theirs) in [(a, b), (b, a)] {
            let other = "\(try node(theirs))/agent_default"
            let registry = AgentRegistry(database: mine)
            XCTAssertNotNil(registry.get(other), "the record stays in the data")
            XCTAssertEqual(registry.list().map(\.id), [AgentID.default.rawValue])
            XCTAssertEqual(registry.enabledAgents().map(\.id), [AgentID.default.rawValue])
        }
    }

    /// S1, the pet set: records that include another Mac's agent 1 give one pet, one process and one switcher choice.
    func testThePetSetSkipsAnotherMacsAgentOne() async {
        let own = AgentRecord(id: "agent_default", number: 1, name: "Bunny", agentCli: "cursor")
        let other = AgentRecord(id: "abc123/agent_default", number: 2, name: "Ghost", agentCli: "cursor")
        let extra = AgentRecord(id: "agent_x", number: 3, name: "Rex", agentCli: "cursor")
        XCTAssertEqual(AgentPetSet.slots(for: [own, other, extra]).map(\.agentID), ["agent_default", "agent_x"])
        XCTAssertEqual(AgentSwitcher(records: [own, other], current: "agent_default").choices.map(\.id), ["agent_default"])
        let launcher = FakeLauncher()
        let supervisor = AgentSupervisor(records: { [own, other] }, launcher: launcher)
        supervisor.reconcile()
        XCTAssertEqual(Set(supervisor.running.keys), ["agent_default"])
    }

    /// S2: a rename on either Mac reaches the other, and a second sync changes nothing.
    func testARenameReachesTheOtherMacAndSyncingAgainChangesNothing() async throws {
        let a = try fresh(), b = try fresh()
        try setPet(a, name: "Bunny", sprite: nil, at: t0)
        try sync(a, b)
        XCTAssertEqual(try agentOne(b).name, "Bunny")

        try setPet(b, name: "Hopper", sprite: nil, at: t0.addingTimeInterval(120))
        try sync(a, b)
        XCTAssertEqual(try agentOne(a).name, "Hopper")
        XCTAssertEqual(try agentOne(b).name, "Hopper")

        let before = try [a, b].map { try changes($0).count }
        try sync(a, b)
        XCTAssertEqual(try [a, b].map { try changes($0).count }, before)
        XCTAssertEqual(try agentOne(a).name, "Hopper")
    }

    /// An agent 1 edit that is not about the pet logs no pet change, so it cannot beat another Mac's pet.
    func testAnUnrelatedEditLogsNoPetChange() async throws {
        let a = try fresh()
        let before = try changes(a).filter { $0.recordType == SyncLog.pet }.count
        _ = try AgentRegistry(database: a).update(AgentID.default.rawValue, AgentRecordPatch(instructions: "Be brief"))
        XCTAssertEqual(try changes(a).filter { $0.recordType == SyncLog.pet }.count, before)
    }

    /// A pet of another Mac that was cleared back to the bundled Ghost clears the sprite here too.
    func testAClearedSpriteReachesTheOtherMac() async throws {
        let a = try fresh(), b = try fresh()
        try setPet(a, name: "Bunny", sprite: "~/pets/bunny.png", at: t0)
        try sync(a, b)
        XCTAssertEqual(try agentOne(b).pet, "~/pets/bunny.png")
        try setPet(a, name: "Bunny", sprite: nil, at: t0.addingTimeInterval(60))
        try sync(a, b)
        XCTAssertNil(try agentOne(b).pet)
    }

    /// The app copies a synced pet from agent 1 into the settings, and a second copy changes nothing.
    func testASyncedPetIsCopiedIntoTheSettings() async throws {
        let a = try fresh(), b = try fresh()
        try setPet(a, name: "Bunny", sprite: "~/pets/bunny.png", at: t0)
        try sync(a, b)
        let settings = SettingsAPI(store: ConfigStore(memory: Config()))
        let records = AgentRecordsAPI(registry: AgentRegistry(database: b))
        records.adoptSyncedPet(into: settings)
        XCTAssertEqual(settings.config.pet, Config.Pet(name: "Bunny", sprite: "~/pets/bunny.png"))
        let changes = try self.changes(b).count
        records.mirror(pet: settings.config.pet)
        XCTAssertEqual(try self.changes(b).count, changes, "the copy is not logged as a new change")
    }
}
