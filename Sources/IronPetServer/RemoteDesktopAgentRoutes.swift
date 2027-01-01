import Foundation
import NIOCore
import NIOHTTP1
import IronPetCore

extension RemoteServer {
    /// The voice agent's routes for the desktop app, on the server's own computer or on another one that holds Full control and has a tool
    /// channel open (`voiceGate`). The app records the request, posts it, draws the avatar, the card and the marker from
    /// `GET /v1/desktop-agent`, and sends the answer to a question. The agent acts on the computer of the app that spoke. One device owns
    /// a run at a time: another gets 409. Any other caller gets 403. A host with no engine attached answers 503 `unavailable`.
    func addDesktopAgentRoutes(to router: Router) {
        // `?part=ink` or `?part=chip` reads that part alone, `?part=state` all but those two, and no part everything.
        router.get("/v1/desktop-agent") { [self] request, context in
            let gated = await voiceGate(context)
            guard let caller = gated.caller else { return gated.refusal ?? Self.error(403, "forbidden", "forbidden") }
            let api = api
            let part = Self.query(request)["part"]?.first
            guard [nil, "state", "ink", "chip"].contains(part) else { return Self.error(400, "invalid", "part is state, ink or chip") }
            return await Self.reply(200) { try Self.agent(api).json(part: part, viewer: caller.deviceID) }
        }
        // The recording began: the avatar shows Listening.
        router.post("/v1/desktop-agent/listening") { [self] _, context in
            let gated = await voiceGate(context)
            guard let caller = gated.caller else { return gated.refusal ?? Self.error(403, "forbidden", "forbidden") }
            let api = api
            return await Self.reply(200) { try Self.agent(api).listening(caller: caller); return ["listening": true] }
        }
        // The recording ended. The body is the clip (`audio/wav` or another type the speech engine reads), or JSON with `transcript`.
        router.post("/v1/desktop-agent/start") { [self] request, context in
            let gated = await voiceGate(context)
            guard let caller = gated.caller else { return gated.refusal ?? Self.error(403, "forbidden", "forbidden") }
            let api = api
            let type = request.headers[.contentType] ?? ""
            let body = try await request.body.collect(upTo: context.maxUploadSize)
            let bytes = Data(body.readableBytesView)
            if type.hasPrefix("application/json") {
                // `{text}` is the wake word's first request: `DesktopWake` decides whether it starts the agent or goes on with the chat.
                if let text = DesktopAgentTranscript.wakeText(in: bytes) {
                    return await Self.reply(200) { ["handled": try Self.agent(api).wake(text: text, caller: caller)] }
                }
                let words = DesktopAgentTranscript.words(in: bytes)
                return await Self.reply(202) { try Self.agent(api).start(transcript: words, caller: caller); return ["started": true] }
            }
            let mime = type.isEmpty ? "audio/wav" : String(type.split(separator: ";").first ?? "audio/wav")
            return await Self.reply(202) { try Self.agent(api).start(clip: bytes, mime: mime, caller: caller); return ["started": true] }
        }
        router.post("/v1/desktop-agent/stop") { [self] request, context in
            let gated = await voiceGate(context)
            guard let caller = gated.caller else { return gated.refusal ?? Self.error(403, "forbidden", "forbidden") }
            let api = api
            // The body is optional: `{"by":"esc"}` says that Esc stopped the task.
            let body = (try? await Self.object(request, context)) ?? [:]
            let by = body["by"] as? String
            return await Self.reply(200) { try Self.agent(api).stop(by: by, caller: caller); return ["stopped": true] }
        }
        router.post("/v1/desktop-agent/approve") { [self] _, context in
            let gated = await voiceGate(context)
            guard let caller = gated.caller else { return gated.refusal ?? Self.error(403, "forbidden", "forbidden") }
            let api = api
            return await Self.reply(200) { try Self.agent(api).approve(caller: caller); return ["approved": true] }
        }
        router.post("/v1/desktop-agent/deny") { [self] _, context in
            let gated = await voiceGate(context)
            guard let caller = gated.caller else { return gated.refusal ?? Self.error(403, "forbidden", "forbidden") }
            let api = api
            return await Self.reply(200) { try Self.agent(api).deny(caller: caller); return ["denied": true] }
        }
        router.post("/v1/desktop-agent/areas") { [self] request, context in
            let gated = await voiceGate(context)
            guard let caller = gated.caller else { return gated.refusal ?? Self.error(403, "forbidden", "forbidden") }
            let api = api
            let body = try await Self.object(request, context)
            let areas = (body["areas"] as? [[String: Any]] ?? []).prefix(16).compactMap { item -> DesktopRect? in
                func number(_ key: String) -> Double? { (item[key] as? Double) ?? (item[key] as? Int).map(Double.init) }
                guard let x = number("x"), let y = number("y"), let width = number("width"), let height = number("height") else { return nil }
                return DesktopRect(x: x, y: y, width: width, height: height)
            }
            return await Self.reply(200) { try Self.agent(api).areas(Array(areas), caller: caller); return ["areas": areas.count] }
        }
        router.post("/v1/desktop-agent/ink/clear") { [self] request, context in
            let gated = await voiceGate(context)
            guard let caller = gated.caller else { return gated.refusal ?? Self.error(403, "forbidden", "forbidden") }
            let api = api
            let body = (try? await Self.object(request, context)) ?? [:]
            let messageOnly = body["message_only"] as? Bool ?? false
            return await Self.reply(200) { try Self.agent(api).clearInk(messageOnly: messageOnly, caller: caller); return ["cleared": true] }
        }
        router.post("/v1/desktop-agent/task/stop") { [self] _, context in
            let gated = await voiceGate(context)
            guard let caller = gated.caller else { return gated.refusal ?? Self.error(403, "forbidden", "forbidden") }
            let api = api
            return await Self.reply(200) { try Self.agent(api).stopTask(caller: caller); return ["stopped": true] }
        }
        // The flame's resting spot: `{display_id, x, y}` as fractions of the display's visible frame, or `{clear: true}` for beside the pet.
        router.post("/v1/desktop-agent/flame-home") { [self] request, context in
            let gated = await voiceGate(context)
            guard let caller = gated.caller else { return gated.refusal ?? Self.error(403, "forbidden", "forbidden") }
            let api = api
            let body = try await Self.object(request, context)
            var home: DesktopFlameHome?
            if body["clear"] as? Bool != true {
                func number(_ key: String) -> Double? { (body[key] as? Double) ?? (body[key] as? Int).map(Double.init) }
                guard let id = body["display_id"] as? String, !id.isEmpty, let x = number("x"), let y = number("y"), x.isFinite, y.isFinite else {
                    return Self.error(400, "invalid", "give display_id, x and y, or clear")
                }
                home = DesktopFlameHome(displayID: id, x: min(max(x, 0), 1), y: min(max(y, 0), 1))
            }
            return await Self.reply(200) { try Self.agent(api).setFlameHome(home); return ["saved": true] }
        }
        // Desktop mode: `{"on": true}` turns it on, `{"on": false, "reason": "<tag>"}` off. The reason is one of the desktop app's own:
        // shortcut, esc-twice, close-button, voice-shortcut, voice-mode, mic-failed or mic-stalled. The server turns the mode off for the
        // reasons it sees itself (a call, a meeting, a locked screen, Settings) and publishes `mode_on: false`.
        router.post("/v1/desktop-agent/mode") { [self] request, context in
            let gated = await voiceGate(context)
            guard let caller = gated.caller else { return gated.refusal ?? Self.error(403, "forbidden", "forbidden") }
            let api = api
            let body = try await Self.object(request, context)
            guard let on = body["on"] as? Bool else { return Self.error(400, "invalid", "give on as true or false") }
            let reason = body["reason"] as? String
            return await Self.reply(200) {
                let agent = try Self.agent(api)
                try agent.setMode(on: on, reason: reason, caller: caller)
                return ["on": agent.runner.modeOn]
            }
        }
        // What the user did on the computer the run acts on: `{"event": "key" | "escape" | "esc_twice" | "mouse_down" | "scroll" |
        // "mouse_moved", "distance": <points, for mouse_moved only>}`. The desktop app sends the kind and a distance, never a key code but
        // Esc, a typed character or a pointer position. Another device than the run's owner gets 409. No run of this device answers 204.
        router.post("/v1/desktop-agent/input") { [self] request, context in
            let gated = await voiceGate(context)
            guard let caller = gated.caller else { return gated.refusal ?? Self.error(403, "forbidden", "forbidden") }
            let api = api
            let body = try await Self.object(request, context)
            let distance = (body["distance"] as? Double) ?? (body["distance"] as? Int).map(Double.init)
            var accepted = false
            let reply = await Self.reply(200) {
                let input = try DesktopAgentAPI.RemoteInput(event: body["event"] as? String, distance: distance)
                accepted = try Self.agent(api).input(input, caller: caller)
                return ["accepted": accepted]
            }
            return reply.status.code == 200 && !accepted ? Response(status: .noContent) : reply
        }
        // "New desktop conversation" of the pet menu: the next request starts with no earlier ones.
        router.post("/v1/desktop-agent/new-conversation") { [self] _, context in
            let gated = await voiceGate(context)
            guard let caller = gated.caller else { return gated.refusal ?? Self.error(403, "forbidden", "forbidden") }
            let api = api
            return await Self.reply(200) { try Self.agent(api).newConversation(caller: caller); return ["cleared": true] }
        }
        router.post("/v1/desktop-agent/resume") { [self] _, context in
            let gated = await voiceGate(context)
            guard let caller = gated.caller else { return gated.refusal ?? Self.error(403, "forbidden", "forbidden") }
            let api = api
            return await Self.reply(200) { try Self.agent(api).resume(caller: caller); return ["resumed": true] }
        }
    }

    @MainActor
    private static func agent(_ api: IronPetAPI) throws -> DesktopAgentAPI {
        guard let agent = api.desktopAgent else { throw APIError.unavailable(DesktopAgentAPI.hostUnavailableText) }
        return agent
    }
}
