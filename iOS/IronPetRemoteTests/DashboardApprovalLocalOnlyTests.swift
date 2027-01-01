import IronPetKit
import XCTest
@testable import IronPetRemote

/// #1214: in the one app mode the list is the phone's synced copy and carries no approval state. A pending dashboard whose host
/// answers shows the host's view, with its approval card and capabilities. Approve and Deny go to the host.
@MainActor
final class DashboardApprovalLocalOnlyTests: XCTestCase {
    private var defaults: UserDefaults!
    private var directory: URL!
    private var server: MockIronPetServer!

    private let hostNode = "node_00000000000000aa"
    private var sequence: Int64 = 0

    override func setUpWithError() throws {
        let name = "dashboard-approval-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: name)
        defaults.removePersistentDomain(forName: name)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        server = MockIronPetServer()
        try server.start()
    }

    override func tearDownWithError() throws {
        server.stop()
        try? FileManager.default.removeItem(at: directory)
    }

    private func change(_ field: String, _ value: String) -> Change {
        sequence += 1
        return Change(id: Change.id(node: hostNode, sequence: sequence), recordType: "dashboard", recordID: "work", field: field, op: .set, value: value,
                      version: FieldVersion(wallMs: 1_800_000_000_000 + sequence, counter: 0, node: hostNode), nodeID: hostNode, agentID: "\(hostNode)/agent_default")
    }

    private func syncedPhone() throws -> StandaloneAgentModel {
        let agent = StandaloneAgentModel(settings: StandaloneSettings(defaults: defaults), directory: directory)
        try agent.database.apply([change("title", #""Work""#), change("icon", #""chart.bar""#), change("color", #""green""#),
                                  change("count", "false"), change("host", "\"\(hostNode)\"")])
        return agent
    }

    private let capability = RemoteDashboardCapability(kind: "run", title: "Run herdr-app", detail: "do agent.focus", isNew: true)

    private func pendingView(approval: String = "pending") -> RemoteDashboardView {
        let dashboard = RemoteDashboard(id: "work", title: "Work", icon: "chart.bar", approval: approval,
                                        capabilities: [capability], pendingTokens: approval == "pending" ? ["run:herdr-app do agent.focus"] : [],
                                        decided: false, host: hostNode)
        return RemoteDashboardView(dashboard: dashboard, root: DashboardNode(type: "text", text: "Hello"), updated: Date())
    }

    private func pair(_ client: IronPetClient) async throws -> (DashboardsModel, DashboardViewModel) {
        let agent = try syncedPhone()
        // The list reads the phone's copy, because its own server does not answer. The host that runs the dashboard is `client`.
        let list = DashboardsModel(client: unreachable, events: NoEvents(), onUnauthorized: {})
        list.local = CachedDashboards(database: agent.database)
        list.hostClient = { _ in client }
        let model = DashboardViewModel(id: "work", client: client, events: NoEvents(), onUnauthorized: {})
        model.local = CachedDashboards(database: agent.database)
        await list.reload()
        await model.reload()
        return (list, model)
    }

    private var host: IronPetClient { IronPetClient(endpoint: ServerEndpoint(baseURL: server.baseURL), token: server.token) }
    private var unreachable: IronPetClient { IronPetClient(endpoint: ServerEndpoint(baseURL: URL(string: "http://127.0.0.1:9")!), token: "ipt_x") }

    // MARK: S1, S4

    func testAPendingDashboardShowsTheHostsViewAndCapabilitiesInTheOneAppMode() async throws {
        server.dashboardViews = ["work": pendingView()]
        let (list, model) = try await pair(host)
        XCTAssertEqual(list.dashboards.first?.approval, "approved", "the synced row carries no approval state")
        XCTAssertFalse(model.showsLocal)
        let shown = try XCTUnwrap(DashboardDetailView.shownDashboard(list: list, model: model))
        XCTAssertEqual(shown.approval, "pending")
        XCTAssertEqual(shown.capabilities, [capability], "the Capabilities sheet reads the same dashboard")
        XCTAssertTrue(DashboardDetailView.showsApprovalCard(list: list, model: model))
    }

    // MARK: S2

    func testApproveAndDenyGoToTheHostAndThePageReloads() async throws {
        for action in ["approve", "deny"] {
            server.dashboardViews = ["work": pendingView()]
            let (list, model) = try await pair(host)
            let shown = try XCTUnwrap(DashboardDetailView.shownDashboard(list: list, model: model))
            if action == "approve" { await list.approve(shown) } else { await list.deny(shown) }
            XCTAssertNil(list.decisionNotice)
            let posted = server.requests.last { $0.path == "/v1/dashboards/work/\(action)" }
            XCTAssertNotNil(posted, "the \(action) reached the host")
            XCTAssertEqual(posted?.json["tokens"] as? [String], ["run:herdr-app do agent.focus"])

            server.dashboardViews = ["work": pendingView(approval: "approved")]
            await model.reload()
            XCTAssertFalse(DashboardDetailView.showsApprovalCard(list: list, model: model), "the card is gone after the decision")
        }
    }

    // MARK: S3

    func testAnUnreachableHostOrASavedCopyShowsNoCard() async throws {
        let (list, model) = try await pair(unreachable)
        XCTAssertTrue(model.showsLocal || model.view == nil)
        XCTAssertFalse(DashboardDetailView.showsApprovalCard(list: list, model: model))

        let agent = try syncedPhone()
        let saved = DashboardViewModel(id: "work", client: host, events: NoEvents(), onUnauthorized: {})
        saved.local = CachedDashboards(database: agent.database)
        saved.localOnly = true
        await saved.reload()
        XCTAssertTrue(saved.showsLocal)
        XCTAssertFalse(DashboardDetailView.showsApprovalCard(list: list, model: saved))
    }

    // MARK: S7

    /// The host's three capabilities reach the card unchanged, in the Mac's words and order.
    func testTheCardReadsTheHostsCapabilitiesWithTheirFullDetail() async throws {
        let rows = [
            RemoteDashboardCapability(kind: "run", title: "Run commands", detail: "vault status, vault list, vault sync. Runs as you, without a shell."),
            RemoteDashboardCapability(kind: "terminal", title: "Open terminals", detail: "vault shell. Opens an interactive terminal that runs as you, without a shell."),
            RemoteDashboardCapability(kind: "prompt", title: "Prompt the pet", detail: "Buttons can send the pet a message. Each one shows in Chat as sent by the dashboard."),
        ]
        let vault = RemoteDashboard(id: "work", title: "Vault", icon: "lock.shield", approval: "pending", capabilities: rows,
                                    pendingTokens: ["prompt", "run:vault list", "run:vault status", "run:vault sync", "terminal:vault shell"],
                                    decided: false, host: hostNode)
        server.dashboardViews = ["work": RemoteDashboardView(dashboard: vault, root: DashboardNode(type: "text", text: "Hello"), updated: Date())]
        let (list, model) = try await pair(host)
        let shown = try XCTUnwrap(DashboardDetailView.shownDashboard(list: list, model: model))
        XCTAssertEqual(shown.capabilities, rows)
        XCTAssertTrue(shown.canDecide)
        XCTAssertEqual(DashboardApprovalCopy(shown, decidedBefore: shown.decided).title, "Add dashboard \"Vault\"?")
    }

    // MARK: S5

    func testTheOlderRemoteModeKeepsTheListRow() async throws {
        server.dashboardViews = ["work": pendingView()]
        server.dashboardList = [RemoteDashboard(id: "work", title: "Work", icon: "chart.bar", approval: "approved")]
        let list = DashboardsModel(client: host, events: NoEvents(), onUnauthorized: {})
        await list.reload()
        XCTAssertFalse(list.showsLocal)
        let model = DashboardViewModel(id: "work", client: host, events: NoEvents(), onUnauthorized: {})
        await model.reload()
        XCTAssertEqual(DashboardDetailView.shownDashboard(list: list, model: model)?.approval, "approved", "the list row wins, as before")
    }
}
