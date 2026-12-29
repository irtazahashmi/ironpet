import Foundation
import NIOCore
import NIOHTTP1
import IronPetCore

extension RemoteServer {
    /// `GET /v1/desktop-agent/log`: the Helper log, the requests of the last hour with their steps and endings, newest first. It has the
    /// gate of the other desktop-agent routes: the desktop app on the server's own computer only. A host with no desktop engine answers 503.
    func addDesktopAgentLogRoutes(to router: Router) {
        router.get("/v1/desktop-agent/log") { [self] _, context in
            guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
            guard RemoteDesktopHost.isSameMachineDesktop(device, local: context.local) else {
                return Self.error(403, "forbidden", "only the ironpet desktop app on this computer can read the helper log")
            }
            let api = api
            return await Self.reply(200) {
                guard let desktop = api.desktop else { throw APIError.unavailable("the helper runs only on a Mac server") }
                return ["rows": desktop.helperLog().map(Self.logRow)]
            }
        }
    }

    nonisolated static func logRow(_ row: DesktopHelperLog.Row) -> [String: Any] {
        var json: [String: Any] = ["id": row.id, "source": row.source, "time": row.time, "ago": row.ago, "words": row.words,
                                   "actions": row.actions, "steps": row.steps, "ending": row.ending]
        if let cost = row.cost { json["cost"] = cost }
        if let answer = row.answer { json["answer"] = answer }
        return json
    }
}
