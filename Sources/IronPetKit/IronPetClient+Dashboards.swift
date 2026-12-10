import Foundation

/// The dashboard calls. The Mac runs each dashboard's script, so the phone reads a finished view and reports taps by handler id.
extension IronPetClient {
    public func dashboards() async throws -> [RemoteDashboard] { try await get(DashboardListResponse.self, APIPath.dashboards).dashboards }

    public func dashboardView(id: String) async throws -> RemoteDashboardView { try await get(RemoteDashboardView.self, APIPath.dashboardView(id)) }

    /// Runs the handler a tapped element named. The Mac sends a prompt and changes the data itself. The answer lists what the phone should do.
    /// `value` is the text of a `textfield` or `search`, sent with the id of its change or submit handler.
    public func dashboardClick(id: String, handler: String, value: String? = nil) async throws -> RemoteDashboardClick {
        var body: [String: Any] = ["handler": handler]
        if let value { body["value"] = value }
        return try await post(RemoteDashboardClick.self, APIPath.dashboardClick(id), json: body)
    }

    /// Tells the Mac the dashboard is no longer open on this phone, so a class dashboard's instance stops with its timers.
    public func closeDashboard(id: String) async throws { try await post(APIPath.dashboardClose(id)) }

    /// Approves what the dashboard asks for. `tokens` is the `pendingTokens` the person saw. The Mac refuses with a conflict when the
    /// request changed since, and the phone shows the new one.
    public func approveDashboard(id: String, tokens: [String]) async throws -> RemoteDashboard {
        try await post(RemoteDashboard.self, APIPath.dashboardApprove(id), json: ["tokens": tokens])
    }

    /// Denies the same list. The dashboard keeps what was approved before and the Mac does not ask again for these.
    public func denyDashboard(id: String, tokens: [String]) async throws -> RemoteDashboard {
        try await post(RemoteDashboard.self, APIPath.dashboardDeny(id), json: ["tokens": tokens])
    }

    /// Changes the icon or the colour, or both.
    public func setDashboardAppearance(id: String, icon: String? = nil, color: String? = nil) async throws -> RemoteDashboard {
        var change: [String: Any] = [:]
        if let icon { change["icon"] = icon }
        if let color { change["color"] = color }
        let data = try JSONSerialization.data(withJSONObject: change)
        return try decode(RemoteDashboard.self, from: try await perform(request("PATCH", APIPath.dashboard(id), body: data)))
    }
}
