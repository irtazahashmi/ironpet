import Foundation

/// The dashboard calls. The Mac runs each dashboard's script, so the phone reads a finished view and reports taps by handler id.
extension IronPetClient {
    public func dashboards() async throws -> [RemoteDashboard] { try await get(DashboardListResponse.self, APIPath.dashboards).dashboards }

    public func dashboardView(id: String) async throws -> RemoteDashboardView { try await get(RemoteDashboardView.self, APIPath.dashboardView(id)) }

    /// Runs the handler a tapped element named. The Mac sends a prompt and changes the data itself. The answer lists what the phone should do.
    /// `value` is the text of a `textfield` or `search`, sent with the id of its change or submit handler. `secret` is the text of a `securefield`, sent with its submit handler and no `value`.
    public func dashboardClick(id: String, handler: String, value: String? = nil, secret: String? = nil) async throws -> RemoteDashboardClick {
        var body: [String: Any] = ["handler": handler]
        if let value { body["value"] = value }
        if let secret { body["secret"] = secret }
        // A handler may wait for a confirmation. The Mac gives the person up to ten minutes, so the request waits a little longer.
        var request = request("POST", APIPath.dashboardClick(id), body: try JSONSerialization.data(withJSONObject: body))
        request.timeoutInterval = 660
        return try decode(RemoteDashboardClick.self, from: try await perform(request))
    }

    /// Runs the dashboard's `back(cx)` for the phone's back gesture. Send it only while the view says `canGoBack`. The Mac answers with an
    /// error text when the script failed, and the view changes through `dashboards.changed`.
    public func dashboardBack(id: String) async throws -> RemoteDashboardClick { try await post(RemoteDashboardClick.self, APIPath.dashboardBack(id)) }

    /// Answers the question a script asked with `await ironpet.confirm(text)` (`RemoteDashboardView.confirm`). False when it was not pending any more.
    @discardableResult
    public func dashboardAnswer(id: String, confirm: String, yes: Bool) async throws -> Bool {
        let result: [String: Bool] = try await post([String: Bool].self, APIPath.dashboardAnswer(id), json: ["confirm": confirm, "yes": yes])
        return result["accepted"] ?? false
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

    /// Changes the name, the icon or the colour, or a mix. A field left nil stays.
    public func setDashboardAppearance(id: String, title: String? = nil, icon: String? = nil, color: String? = nil) async throws -> RemoteDashboard {
        var change: [String: Any] = [:]
        if let title { change["title"] = title }
        if let icon { change["icon"] = icon }
        if let color { change["color"] = color }
        let data = try JSONSerialization.data(withJSONObject: change)
        return try decode(RemoteDashboard.self, from: try await perform(request("PATCH", APIPath.dashboard(id), body: data)))
    }

    /// Merges `data` (a JSON object) into the dashboard's saved data on the Mac that runs it. An agent or automation on another Mac
    /// posts this way (`dashboards_post`).
    public func postDashboard(id: String, data: [String: Any]) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["data": data])
        _ = try await perform(request("POST", APIPath.dashboardPost(id), body: body))
    }
}
