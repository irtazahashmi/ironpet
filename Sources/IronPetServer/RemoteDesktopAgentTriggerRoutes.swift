import Foundation
import NIOCore
import NIOHTTP1
import IronPetCore

extension RemoteServer {
    /// The voice triggers of Settings, Desktop agent: the list, a switch for each and Remove. Nothing here makes a trigger, because the
    /// Mac makes them by voice only. They have the gate of the other desktop-agent routes: the desktop app on the server's own computer.
    /// A host with no desktop engine answers 503, and a server from before these routes answers 404, which the page reads as "too old".
    func addDesktopAgentTriggerRoutes(to router: Router) {
        let gate: @Sendable (RemoteContext) -> Response? = { context in
            guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
            guard RemoteDesktopHost.isSameMachineDesktop(device, local: context.local) else {
                return Self.error(403, "forbidden", "only the ironpet desktop app on this computer can change the triggers")
            }
            return nil
        }
        router.get("/v1/desktop-agent/triggers") { [self] _, context in
            if let refused = gate(context) { return refused }
            let api = api
            return await Self.reply(200) {
                guard let desktop = api.desktop else { throw APIError.unavailable("the triggers run only on a Mac server") }
                return ["triggers": desktop.triggerRows.map(Self.triggerJSON)]
            }
        }
        router.post("/v1/desktop-agent/triggers/:id") { [self] request, context in
            if let refused = gate(context) { return refused }
            guard let id = UUID(uuidString: Self.parameter(context, "id")) else { return Self.error(404, "not_found", "no such trigger") }
            let body = try await Self.object(request, context)
            guard let enabled = body["enabled"] as? Bool else { return Self.error(400, "invalid", "enabled is true or false") }
            let api = api
            return await Self.reply(200) {
                guard let desktop = api.desktop else { throw APIError.unavailable("the triggers run only on a Mac server") }
                guard desktop.triggerRules.contains(where: { $0.id == id }) else {
                    throw RemoteFailure(status: 404, code: "not_found", message: "no such trigger")
                }
                desktop.setTriggerEnabled(id: id, enabled)
                return ["triggers": desktop.triggerRows.map(Self.triggerJSON)]
            }
        }
        router.delete("/v1/desktop-agent/triggers/:id") { [self] _, context in
            if let refused = gate(context) { return refused }
            guard let id = UUID(uuidString: Self.parameter(context, "id")) else { return Self.error(404, "not_found", "no such trigger") }
            let api = api
            return await Self.reply(200) {
                guard let desktop = api.desktop else { throw APIError.unavailable("the triggers run only on a Mac server") }
                guard desktop.triggerRules.contains(where: { $0.id == id }) else {
                    throw RemoteFailure(status: 404, code: "not_found", message: "no such trigger")
                }
                desktop.removeTrigger(id: id)
                return ["triggers": desktop.triggerRows.map(Self.triggerJSON)]
            }
        }
    }

    nonisolated static func triggerJSON(_ row: DesktopAPI.TriggerRow) -> [String: Any] {
        ["id": row.id.uuidString, "line": row.line, "enabled": row.rule.enabled]
    }
}
