import Foundation

/// The phase 5 calls: screen capture. They need the `screen` scope, which the user grants per device on the Mac. Without it the Mac
/// answers 403, and `ClientError.api(status: 403, ...)` carries the reason.
extension IronPetClient {
    public func screenStatus() async throws -> RemoteScreenStatus { try await get(RemoteScreenStatus.self, APIPath.screenStatus) }

    /// The change list from `since` (`today`, `2h`, `2026-11-18`) to `until`, grouped by window.
    public func screenChanges(since: String, until: String? = nil, app: String? = nil, window: String? = nil) async throws -> [RemoteScreenWindow] {
        var query = [URLQueryItem(name: "since", value: since)]
        if let until { query.append(URLQueryItem(name: "until", value: until)) }
        if let app { query.append(URLQueryItem(name: "app", value: app)) }
        if let window { query.append(URLQueryItem(name: "window", value: window)) }
        return try await get(RemoteScreenChanges.self, APIPath.screenChanges, query: query).changes
    }

    /// The outline of a capture's window, of the subtree `root`, or the elements with `role`.
    public func screenCapture(id: Int, root: String? = nil, role: String? = nil, text: String? = nil, depth: Int? = nil) async throws -> RemoteScreenCapture {
        var query: [URLQueryItem] = []
        if let root { query.append(URLQueryItem(name: "root", value: root)) }
        if let role { query.append(URLQueryItem(name: "role", value: role)) }
        if let text { query.append(URLQueryItem(name: "text", value: text)) }
        if let depth { query.append(URLQueryItem(name: "depth", value: String(depth))) }
        return try await get(RemoteScreenCaptureResponse.self, APIPath.screenCapture(id), query: query).capture
    }

    public func screenSearch(_ query: String, app: String? = nil, since: String? = nil, until: String? = nil, limit: Int? = nil) async throws -> [RemoteScreenHit] {
        var items = [URLQueryItem(name: "q", value: query)]
        if let app { items.append(URLQueryItem(name: "app", value: app)) }
        if let since { items.append(URLQueryItem(name: "since", value: since)) }
        if let until { items.append(URLQueryItem(name: "until", value: until)) }
        if let limit { items.append(URLQueryItem(name: "limit", value: String(limit))) }
        return try await get(RemoteScreenSearch.self, APIPath.screenSearch, query: items).hits
    }

    /// Pauses capture for `minutes`, or until tomorrow. Only pausing is possible from the phone; resuming happens on the Mac.
    @discardableResult
    public func pauseScreen(minutes: Int) async throws -> RemoteScreenStatus {
        try await post(RemoteScreenStatus.self, APIPath.screenPause, json: ["minutes": minutes])
    }

    @discardableResult
    public func pauseScreenUntilTomorrow() async throws -> RemoteScreenStatus {
        try await post(RemoteScreenStatus.self, APIPath.screenPause, json: ["until": "tomorrow"])
    }
}

// MARK: Tools of a Mac

extension IronPetClient {
    /// The tools this Mac serves. `scope` is `job` for the list a background job sees.
    public func tools(scope: String? = nil) async throws -> RemoteToolList {
        try await get(RemoteToolList.self, APIPath.tools, query: scope.map { [URLQueryItem(name: "scope", value: $0)] } ?? [])
    }

    /// Runs a tool on the Mac. `agent` is the id of the asking agent on this device. A call that needs approval returns
    /// `.needsApproval` and waits on the Mac; answer it with `decideTool`.
    public func callTool(_ name: String, arguments: [String: Any] = [:], agent: String? = nil, scope: String? = nil) async throws -> RemoteToolOutcome {
        var body: [String: Any] = ["name": name, "arguments": arguments]
        if let agent { body["agent"] = agent }
        if let scope { body["scope"] = scope }
        return try await toolOutcome(APIPath.toolsCall, body)
    }

    /// Approves or declines the call that raised `approval`. The tool runs only on approval.
    public func decideTool(_ approval: RemoteToolApprovalRequest, approve: Bool) async throws -> RemoteToolOutcome {
        try await toolOutcome(APIPath.toolApproval(approval.id), ["approve": approve])
    }

    private func toolOutcome(_ path: String, _ body: [String: Any]) async throws -> RemoteToolOutcome {
        let reply = try await post(RemoteToolReply.self, path, json: body)
        guard let outcome = reply.outcome else { throw ClientError.invalidResponse }
        return outcome
    }
}
