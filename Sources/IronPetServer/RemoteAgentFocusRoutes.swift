import Foundation
import IronPetCore

extension RemoteServer {
    /// `POST /v1/agents/:id/focus` brings the terminal or editor of a coding-agent session to the front on this computer. Only the
    /// desktop app on the server's own computer may ask: the window that opens is on this screen, and a phone or another computer
    /// would only move a window nobody there asked for. A server that cannot open windows (Linux) answers 503 `unavailable`.
    func addAgentFocusRoutes(to router: Router) {
        router.post("/v1/agents/:id/focus") { [self] _, context in
            return await Self.withDevice(context) { device in
                guard RemoteDesktopHost.isSameMachineDesktop(device, local: context.local) else {
                    return Self.error(403, "forbidden", "only the ironpet desktop app on this computer can focus an agent's terminal")
                }
                let id = Self.parameter(context, "id")
                let api = api
                return await Self.reply(200) {
                    try api.agents.focus(id)
                    return ["focused": id]
                }
            }
        }
    }
}
