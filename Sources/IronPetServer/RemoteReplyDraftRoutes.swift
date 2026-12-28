import Foundation
import IronPetCore

/// The reply draft engine of the Mac server, as the routes see it. The engine reads the focused field of another app through
/// Accessibility, asks an agent for a draft and writes it back, so it only exists on a Mac.
@MainActor
package protocol ReplyDraftRemote: AnyObject {
    /// The shortcut went down: starts a draft, or cancels the one that is running.
    func press()
    /// Esc while the draft is being made.
    func cancel()
    /// What the overlay shows: `state` is `idle`, `working` or `message`, `message` is the line for the `message` state, and `anchor` is the
    /// focused field's frame with the origin at the top left of the primary screen, or null when it is not known. `seq` changes with the state.
    func status() -> [String: Any]
}

extension RemoteServer {
    /// `GET /v1/reply-draft`, `POST /v1/reply-draft/press` and `POST /v1/reply-draft/cancel`. The draft reads another app's window and writes into
    /// its field, so only the ironpet desktop app on this computer may ask: not a phone, and not a tunnel to the loopback port.
    func addReplyDraftRoutes(to router: Router) {
        router.get("/v1/reply-draft") { [self] _, context in await self.replyDraftCall(context, status: 200) { $0.status() } }
        router.post("/v1/reply-draft/press") { [self] _, context in
            await self.replyDraftCall(context, status: 200) { engine in
                engine.press()
                return engine.status()
            }
        }
        router.post("/v1/reply-draft/cancel") { [self] _, context in
            await self.replyDraftCall(context, status: 200) { engine in
                engine.cancel()
                return engine.status()
            }
        }
    }

    private func replyDraftCall(_ context: RemoteContext, status: Int, _ body: @MainActor (ReplyDraftRemote) -> [String: Any]) async -> Response {
        guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
        guard RemoteDesktopHost.isSameMachineDesktop(device, local: context.local) else {
            return Self.error(403, "forbidden", "only the ironpet desktop app on this computer can draw a reply")
        }
        let result: [String: Any]? = await MainActor.run {
            guard let engine = self.replyDraft else { return nil }
            return body(engine)
        }
        guard let result else { return Self.error(503, "unavailable", "this server cannot fill another app's field") }
        return Self.json(status, result)
    }
}
