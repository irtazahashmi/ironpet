import Foundation
import IronPetCore

extension RemoteServer {
    /// `POST /v1/meetings/start` starts a recording on this computer, optionally of one app (`{"app": "us.zoom.xos"}`) or of the room
    /// (`{"app": "room"}`). Only the desktop app on the server's own computer may ask, because the microphone and the call audio that
    /// record are this computer's. Anyone else, a phone included, gets a plain 404, as if the route did not exist.
    func addMeetingStartRoutes(to router: Router) {
        router.post("/v1/meetings/start") { [self] request, context in
            guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
            guard RemoteDesktopHost.isSameMachineDesktop(device, local: context.local) else {
                return Self.error(404, "not_found", "not found")
            }
            let body = (try? await Self.object(request, context)) ?? [:]
            let app = body["app"] as? String
            let api = api
            return await Self.reply(200) { try RemoteMeetings(api: api).start(app: app) }
        }
    }
}
