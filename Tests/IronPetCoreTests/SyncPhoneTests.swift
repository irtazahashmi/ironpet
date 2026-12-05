import XCTest
import IronPetKit
@testable import IronPetCore

/// A standalone phone and a Mac exchange their change logs (#659): the phone's memory is in the Mac's model, so a page made on either
/// device shows on the other, and neither logs what it applied as its own change.
@MainActor
final class SyncPhoneTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sync-phone-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func changes(_ database: Database) throws -> [Change] { try database.read { try SyncLog.changes($0) } }

    func testPagesAndItemsMadeOnEitherDeviceShowOnTheOtherWithoutBeingLoggedAgain() async throws {
        let mac = try Database(path: nil, migrations: AppMigrations.all)
        let phone = StandaloneDatabase(directory: directory)
        let phoneNode = try XCTUnwrap(phone.nodeID), macNode = try XCTUnwrap(NodeIdentity.nodeID(in: mac))

        let memory = LocalMemory(database: phone)
        XCTAssertEqual(memory.write(title: "Payments", body: "Moves to Stripe in March.\nOwned by Maya."), "topic:payments")
        try await LocalInboxRemote(database: phone).deliver(QueuedInboxItem(id: "phone-1", title: "Call Maya", notes: "about Stripe"))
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
}
