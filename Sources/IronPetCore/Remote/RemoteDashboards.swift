import Foundation
import IronPetKit

/// The dashboard routes, as calls on `IronPetAPI.dashboards`. The Mac runs every script, so a phone gets a finished view and sends
/// back the id of the handler a tap runs. A phone can change a dashboard's name, icon and colour, and approve or deny the capabilities it
/// shows as pending. The decision carries the token list the phone showed, and the store refuses it when that is not the list the
/// Mac would show now. The local desktop app is a viewer too: its requests relay to the hosting Mac (`relay`).
@MainActor
package struct RemoteDashboards {
    /// `relay` lets a dashboard another Mac hosts be read and driven there. Only the local desktop app's requests set it. A phone's
    /// never do, so a Mac does not relay a phone's request to another Mac.
    package init(api: IronPetAPI, relay: Bool = false) { self.api = api; self.relay = relay }

    package let api: IronPetAPI
    package let relay: Bool

    package func list() -> [String: Any] { ["dashboards": RemoteWire.array(api.dashboards.list())] }

    package func view(_ id: String) async throws -> [String: Any] { RemoteWire.object(try await api.dashboards.view(id, session: DashboardsAPI.remoteSession, relay: relay)) }

    package func click(_ id: String, _ body: [String: Any]) async throws -> [String: Any] {
        guard let handler = body["handler"] as? String, !handler.isEmpty else { throw RemoteFailure.invalid("handler is required") }
        let value = body["value"] as? String
        let secret = body["secret"] as? String
        return RemoteWire.object(try await api.dashboards.click(DashboardClickRequest(id: id, handler: handler, value: value, secret: secret), session: DashboardsAPI.remoteSession, relay: relay))
    }

    /// A phone's back gesture on a dashboard that said `canGoBack`.
    package func back(_ id: String) async throws -> [String: Any] {
        RemoteWire.object(try await api.dashboards.back(id, session: DashboardsAPI.remoteSession, relay: relay))
    }

    /// A phone answered the question a script waits on. `accepted` is false when the question was not pending any more.
    package func answer(_ id: String, _ body: [String: Any]) throws -> [String: Any] {
        guard let confirm = body["confirm"] as? String, !confirm.isEmpty, let yes = body["yes"] as? Bool else {
            throw RemoteFailure.invalid("confirm and yes are required")
        }
        return ["accepted": api.dashboards.answer(DashboardAnswerRequest(id: id, confirm: confirm, yes: yes), session: DashboardsAPI.remoteSession, relay: relay)]
    }

    /// A phone closed the dashboard or went to the background. Its instance, with the timers and async work, stops.
    package func close(_ id: String) { api.dashboards.close(id, session: DashboardsAPI.remoteSession, relay: relay) }

    /// Another Mac's agent or automation wrote to a dashboard this Mac runs (`dashboards_post` on a viewer). A dashboard that runs on
    /// another Mac refuses it: this Mac does not pass it on.
    package func post(_ id: String, _ body: [String: Any]) throws -> [String: Any] {
        guard let data = body["data"] as? [String: Any], let text = (try? JSONSerialization.data(withJSONObject: data)).map({ String(decoding: $0, as: UTF8.self) }) else {
            throw RemoteFailure.invalid("data must be an object")
        }
        return RemoteWire.object(try api.dashboards.post(DashboardPostRequest(id: id, data: text, by: "remote"), agent: .default))
    }

    package func approve(_ id: String, _ body: [String: Any]) throws -> [String: Any] {
        try api.dashboards.approve(id, tokens: try Self.tokens(body))
        return try summary(id)
    }

    package func deny(_ id: String, _ body: [String: Any]) throws -> [String: Any] {
        try api.dashboards.deny(id, tokens: try Self.tokens(body))
        return try summary(id)
    }

    /// "Ask again": the dashboard waits for a decision as if it were new.
    package func resetApproval(_ id: String) throws -> [String: Any] {
        try api.dashboards.resetApproval(id)
        return try summary(id)
    }

    /// The decision of the local desktop app on a dashboard another Mac runs: the host saves it. A phone's decision on such a
    /// dashboard is refused by `approve`. Without `relay` this is `approve`.
    package func decide(_ id: String, _ body: [String: Any], approving: Bool) async throws -> [String: Any] {
        guard relay else { return try approving ? approve(id, body) : deny(id, body) }
        let tokens = try Self.tokens(body)
        if approving { try await api.dashboards.approveHosted(id, tokens: tokens) } else { try await api.dashboards.denyHosted(id, tokens: tokens) }
        return try summary(id)
    }

    /// A decision without the list the user saw is refused, so a stale or scripted call cannot approve more than was shown.
    private static func tokens(_ body: [String: Any]) throws -> Set<String> {
        guard let list = body["tokens"] as? [String] else { throw RemoteFailure.invalid("tokens is required: the list the request showed") }
        return Set(list)
    }

    private func summary(_ id: String) throws -> [String: Any] {
        guard let updated = api.dashboards.list().first(where: { $0.id == id }) else { throw APIError.notFound("no dashboard \(id)") }
        return RemoteWire.object(updated)
    }

    package func setAppearance(_ id: String, _ body: [String: Any]) throws -> [String: Any] {
        let icon = body["icon"] as? String, color = body["color"] as? String
        if body["title"] != nil, !(body["title"] is String) { throw RemoteFailure.invalid("title must be a string") }
        let title = body["title"] as? String
        guard title != nil || icon != nil || color != nil else { throw RemoteFailure.invalid("send title, icon, color or a mix") }
        try api.dashboards.setAppearance(id: id, title: title, icon: icon, color: color, agent: .default)
        guard let updated = api.dashboards.list().first(where: { $0.id == id }) else { throw APIError.notFound("no dashboard \(id)") }
        return RemoteWire.object(updated)
    }
}
