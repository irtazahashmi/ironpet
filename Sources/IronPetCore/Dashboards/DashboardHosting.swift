import Foundation
import IronPetKit

/// The calls a viewer makes to the Mac that runs a dashboard. `IronPetClient` makes them over the Mac-to-Mac connection; tests fake them.
package protocol DashboardHostClient: Sendable {
    func dashboards() async throws -> [RemoteDashboard]
    func dashboardView(id: String) async throws -> RemoteDashboardView
    func dashboardClick(id: String, handler: String, value: String?, secret: String?) async throws -> RemoteDashboardClick
    func dashboardBack(id: String) async throws -> RemoteDashboardClick
    func dashboardAnswer(id: String, confirm: String, yes: Bool) async throws -> Bool
    func closeDashboard(id: String) async throws
    func approveDashboard(id: String, tokens: [String]) async throws -> RemoteDashboard
    func denyDashboard(id: String, tokens: [String]) async throws -> RemoteDashboard
    func postDashboard(id: String, data: [String: Any]) async throws
}

extension IronPetClient: DashboardHostClient {}

/// Where a dashboard runs, as `DashboardsAPI` sees it from this Mac.
package enum DashboardPlacement {
    /// This Mac runs it: its script, timers and storage are here.
    case here
    /// Another Mac runs it. `client` is nil when this Mac cannot reach it now (not paired, offline, no token).
    case viewer(node: String, name: String, client: (any DashboardHostClient)?)
}

/// What `DashboardsAPI` needs to tell where a dashboard runs and to reach that Mac. The app wires it to the paired Macs
/// (`ChatDevices`); tests pass their own. The default has no node id, so every dashboard runs here.
@MainActor
package struct DashboardHosting {
    package init(node: @escaping @MainActor () -> String? = { nil },
                 name: @escaping @MainActor (String) -> String = { _ in SessionDevices.unknownName },
                 client: @escaping @MainActor (String) -> (any DashboardHostClient)? = { _ in nil },
                 devices: @escaping @MainActor () -> SessionDevices? = { nil }) {
        self.node = node
        self.name = name
        self.client = client
        self.devices = devices
    }

    /// The devices a host can be picked from, as the Host picker of an automation offers them.
    package var devices: @MainActor () -> SessionDevices?

    /// This Mac's node id.
    package var node: @MainActor () -> String?
    /// The name of the Mac `node`.
    package var name: @MainActor (String) -> String
    /// A client for the Mac `node`, or nil when that Mac is not reachable from this one now.
    package var client: @MainActor (String) -> (any DashboardHostClient)?

    /// The wiring of the running app: names, reachability and tokens of the Macs paired with this one.
    package static var paired: DashboardHosting {
        DashboardHosting(node: { SyncFiles.shared?.nodeID },
                         name: { node in ChatDevices.shared?.current().device(node).name ?? SessionDevices.unknownName },
                         client: { node in
                             guard let devices = ChatDevices.shared?.current(tokenFor: node), devices.access(owner: node) == .online else { return nil }
                             return ChatDevices.shared?.dashboardClient(for: node)
                         },
                         devices: { ChatDevices.shared?.current() })
    }

    /// Where the dashboard whose manifest says `host` runs. A dashboard with no host, or this Mac as host, runs here.
    package func placement(host: String?) -> DashboardPlacement {
        guard let host, let own = node(), host != own else { return .here }
        return .viewer(node: host, name: name(host), client: client(host))
    }
}
