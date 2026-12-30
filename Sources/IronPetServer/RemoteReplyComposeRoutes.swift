import Foundation
import IronPetCore

/// The reply draft engine that works on a window another computer read: the desktop app on Windows reads the focused field and the
/// window around it, and this writes the draft. It never touches a screen, so every host has one (`IronPetHostKit.ReplyComposer`).
@MainActor
package protocol ReplyComposing: AnyObject {
    /// Drafts for the window in `body`. Answers `{id, outcome, text?, mode?, message?}`, where `outcome` is `draft`, `no_reply`, `message` or
    /// `cancelled`. Throws a `RemoteFailure` for a refused or invalid request. Returns when the draft is ready, the agent failed or the
    /// request was cancelled, so it can take a minute.
    /// `deviceName` is the paired device's name from this server's own record, as screen capture labels the computer.
    func compose(deviceID: String, deviceName: String, body: [String: Any]) async throws -> [String: Any]
    /// Stops the compose `id` of this device, or forgets a draft that waits for its result. Answers `{cancelled}`.
    func cancel(id: String, deviceID: String) -> [String: Any]
    /// What the desktop app did with the draft: `{state: written|copied|skipped, detail?}`. Throws 404 for an id this device does not have.
    func result(id: String, deviceID: String, body: [String: Any]) throws -> [String: Any]
}

extension RemoteServer {
    /// `POST /v1/reply-draft/compose`, `POST /v1/reply-draft/compose/:id/cancel` and `POST /v1/reply-draft/compose/:id/result`. They carry the
    /// text of another computer's window, so they have the gate of `POST /v1/screen/captures`: the ironpet desktop app on this computer, or a
    /// Windows desktop app with Full control. A phone or a watch gets `403 desktop_only`.
    func addReplyComposeRoutes(to router: Router) {
        router.post("/v1/reply-draft/compose") { [self] request, context in
            let body = try await Self.object(request, context)
            guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
            return await self.desktopHost(context) { host in
                try host.requireDesktop()
                guard let engine = self.replyComposer else { throw RemoteDesktopHost.unavailable("reply drafts") }
                return try await engine.compose(deviceID: device.id, deviceName: device.name, body: body)
            }
        }
        router.post("/v1/reply-draft/compose/:id/cancel") { [self] _, context in
            guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
            let id = Self.parameter(context, "id")
            return await self.desktopHost(context) { host in
                try host.requireDesktop()
                guard let engine = self.replyComposer else { throw RemoteDesktopHost.unavailable("reply drafts") }
                return engine.cancel(id: id, deviceID: device.id)
            }
        }
        router.post("/v1/reply-draft/compose/:id/result") { [self] request, context in
            let body = try await Self.object(request, context)
            guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
            let id = Self.parameter(context, "id")
            return await self.desktopHost(context) { host in
                try host.requireDesktop()
                guard let engine = self.replyComposer else { throw RemoteDesktopHost.unavailable("reply drafts") }
                return try engine.result(id: id, deviceID: device.id, body: body)
            }
        }
    }
}
