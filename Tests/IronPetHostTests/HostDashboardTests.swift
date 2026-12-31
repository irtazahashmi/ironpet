import Foundation
import IronPetKit
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// #1389: a headless host logs its dashboards and runs the ones whose manifest names its node id, so a phone that is paired with it
/// opens them live and has a saved copy when the host is away.
@MainActor
final class HostDashboardTests: XCTestCase {
    private var host: HostApp?
    private var ids: [String] = []

    private static let script = """
        export default { view(ctx) { return Column([Text("hello"), Button({ label: "Go", onClick: () => ironpet.setData({ ran: true }) })]); } };
        """

    override func setUp() async throws {
        // A folder of its own each time: a root another test left behind can hold voices, and a server that holds voices makes no voice key.
        setEnvironment("IRONPET_ROOT", FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-host-dash-\(UUID().uuidString)").path)
    }

    override func tearDown() async throws {
        await host?.stop()
        host = nil
        AgentRegistry.live = nil
        for id in ids { try? FileManager.default.removeItem(at: DashboardPaths.standard.folder(id)) }
        ids = []
    }

    /// A dashboard folder on disk, as an agent or a hand edit leaves it, before the host reads the folders.
    private func writeDashboard(host: String?) throws -> String {
        let id = "dash-\(UUID().uuidString.prefix(8).lowercased())"
        ids.append(id)
        let paths = DashboardPaths.standard
        try FileManager.default.createDirectory(at: paths.folder(id), withIntermediateDirectories: true)
        try JSONEncoder().encode(DashboardManifest(title: "Test", host: host)).write(to: paths.manifest(id))
        try Data(Self.script.utf8).write(to: paths.script(id))
        return id
    }

    private func startHost() async throws -> HostApp {
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Dash host", autoAllowPairing: true))
        try await app.start()
        host = app
        return app
    }

    /// The node id of this data folder, which every host started on it announces.
    private func nodeID() async throws -> String {
        let app = try await startHost()
        let node = try XCTUnwrap(NodeIdentity.nodeID(in: app.database))
        await app.stop()
        host = nil
        return node
    }

    /// S1 and S3.
    func testADashboardOfTheHostsNodeRunsLiveForAPhoneAndItsViewIsLogged() async throws {
        let node = try await nodeID()
        let id = try writeDashboard(host: node)
        let app = try await startHost()
        XCTAssertEqual(app.api.dashboards.hosting.node(), node)
        guard case .here = app.api.dashboards.placement(id) else { return XCTFail("the host runs its own dashboard") }

        let view = try await app.api.dashboards.view(id, session: "phone", relay: false)
        XCTAssertNil(view.notice)
        XCTAssertNil(view.error)
        XCTAssertEqual(view.root?.children?.first?.text, "hello")

        let click = try await app.api.dashboards.click(DashboardClickRequest(id: id, handler: "h0"), session: "phone", relay: false)
        XCTAssertNil(click.error)
        XCTAssertEqual(app.api.dashboards.store.data(id)["ran"] as? Bool, true)

        let log = try XCTUnwrap(SyncFiles.shared)
        log.waitForDashboardViews()
        XCTAssertNotNil(log.savedView(id), "the view is in the change log for a phone that syncs")
    }

    /// S2.
    func testADashboardWithoutAHostGetsTheHostsNodeAndItIsInTheChangeLog() async throws {
        let id = try writeDashboard(host: nil)
        let app = try await startHost()
        let node = try XCTUnwrap(NodeIdentity.nodeID(in: app.database))
        XCTAssertEqual(app.api.dashboards.store.dashboard(id)?.manifest.host, node)
        await BackgroundIO.waitForAll()
        let changes = try app.database.read { try SyncLog.changes($0) }
        // The folder is logged once without a host, then the host is set, so the log holds both values of the field.
        let values = try changes.filter { $0.recordType == SyncLog.dashboard && $0.recordID == id && $0.field == "host" }
            .map { try JSONSerialization.jsonObject(with: Data($0.value.utf8), options: .fragmentsAllowed) as? String }
        XCTAssertTrue(values.contains(node), "sync_changes holds the host \(node), not only \(values)")
    }
}
