import XCTest
import IronPetKit
@testable import IronPetCore

/// A standalone phone and a Mac exchange their change logs (#659): the phone's memory is in the Mac's model, so a page made on either
/// device shows on the other, and neither logs what it applied as its own change.
@MainActor
final class SyncPhoneTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sync-phone-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func changes(_ database: Database) throws -> [Change] { try database.read { try SyncLog.changes($0) } }

    func testPagesAndItemsMadeOnEitherDeviceShowOnTheOtherWithoutBeingLoggedAgain() async throws {
        let mac = try Database(path: nil, migrations: AppMigrations.all)
        let phone = PhoneCacheDatabase(directory: directory)
        let phoneNode = try XCTUnwrap(phone.nodeID), macNode = try XCTUnwrap(NodeIdentity.nodeID(in: mac))

        let memory = CachedMemory(database: phone)
        XCTAssertEqual(memory.write(title: "Payments", body: "Moves to Stripe in March.\nOwned by Maya."), "topic:payments")
        try await CachedInboxRemote(database: phone).deliver(QueuedInboxItem(id: "phone-1", title: "Call Maya", notes: "about Stripe"))
        _ = try EntityMemoryStore(database: mac).remember("Leads payments", scope: .people, person: "Maya", source: "chat:a").get()

        let fromPhone = try phone.changes(), fromMac = try changes(mac)
        try mac.write { try SyncLog.apply($0, fromPhone) }
        try phone.apply(fromMac)

        let page = EntityMemoryStore(database: mac).claims(of: "topic:payments").map(\.text).sorted()
        XCTAssertEqual(page, ["Moves to Stripe in March.", "Owned by Maya."])
        let item = try mac.read { try $0.rows("SELECT title, notes, node_id FROM task_suggestions WHERE id = ?", ["phone-1"]).first }
        XCTAssertEqual(item?.compactMap { $0 as? String }, ["Call Maya", "about Stripe", phoneNode])
        let maya = try await memory.page("person:maya")
        XCTAssertEqual(maya, "# Maya\n\nLeads payments")

        XCTAssertEqual(try changes(mac).filter { $0.nodeID == macNode }.count, fromMac.count, "the Mac logs nothing it applied")
        XCTAssertEqual(try phone.changes().filter { $0.nodeID == phoneNode }.count, fromPhone.count, "the phone logs nothing it applied")
    }
    /// S5 of #701: an item added and edited on the standalone phone shows the edited values on the Mac after the next exchange, and a
    /// date the phone cleared is cleared there.
    func testAnItemEditedOnThePhoneShowsTheEditedValuesOnTheMac() async throws {
        let mac = try Database(path: nil, migrations: AppMigrations.all)
        let phone = PhoneCacheDatabase(directory: directory)
        let inbox = CachedInboxRemote(database: phone)
        let added = try await inbox.addByHand(InboxForm(title: "Book the MOT", notes: "Ask about tyres", due: "2026-12-24", labels: ["car"]))
        try mac.write { try SyncLog.apply($0, try phone.changes()) }
        let first = try XCTUnwrap(TaskStore(database: mac).suggestions.first { $0.id == added.id })
        XCTAssertEqual([first.title, first.notes, first.due ?? "none"] + first.labels, ["Book the MOT", "Ask about tyres", "2026-12-24", "car"])

        try await inbox.edit(id: added.id, InboxForm(title: "Book the MOT and service", notes: "Winter tyres", due: nil, labels: ["car", "Home"]))
        try mac.write { try SyncLog.apply($0, try phone.changes()) }
        let edited = try XCTUnwrap(TaskStore(database: mac).suggestions.first { $0.id == added.id })
        XCTAssertEqual(edited.title, "Book the MOT and service")
        XCTAssertEqual(edited.notes, "Winter tyres")
        XCTAssertNil(edited.due)
        XCTAssertEqual(edited.labels, ["car", "Home"])
    }
}
