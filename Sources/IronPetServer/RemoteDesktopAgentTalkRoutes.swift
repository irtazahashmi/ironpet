import Foundation
import NIOCore
import NIOHTTP1
import IronPetCore

extension RemoteServer {
    /// The routes that let the desktop app talk to the helper while a task runs and hear it answer. They have the gate of the other
    /// desktop-agent routes (`voiceGate`). A host with no desktop engine answers 503.
    func addDesktopAgentTalkRoutes(to router: Router) {
        // A sentence heard while a task runs, asks or waits paused: a WAV clip. The answer says what the server made of it.
        router.post("/v1/desktop-agent/heard") { [self] request, context in
            let gated = await voiceGate(context)
            guard let caller = gated.caller else { return gated.refusal ?? Self.error(403, "forbidden", "forbidden") }
            let api = api
            let type = request.headers[.contentType] ?? ""
            let body = try await request.body.collect(upTo: context.maxUploadSize)
            let bytes = Data(body.readableBytesView)
            let mime = type.isEmpty ? "audio/wav" : String(type.split(separator: ";").first ?? "audio/wav")
            return await Self.reply(200) {
                guard let agent = api.desktopAgent else { throw APIError.unavailable("the voice agent runs only on a Mac server") }
                return ["outcome": try await agent.heard(clip: bytes, mime: mime, caller: caller).rawValue]
            }
        }
        // The audio of the line the view's `speak` named, as WAV chunks in base64.
        router.post("/v1/desktop-agent/speech/:id") { [self] _, context in
            let gated = await voiceGate(context)
            guard let caller = gated.caller else { return gated.refusal ?? Self.error(403, "forbidden", "forbidden") }
            guard let id = Int(Self.parameter(context, "id")) else { return Self.error(400, "invalid", "the id is a number") }
            let api = api
            return await self.desktopHost(context) { host in
                try api.desktopAgent?.requireOwner(caller)
                return try await host.agentSpeech(id: id)
            }
        }
        // The app finished playing the line, so the echo guard counts its tail from now.
        router.post("/v1/desktop-agent/speech/:id/ended") { [self] _, context in
            let gated = await voiceGate(context)
            guard let caller = gated.caller else { return gated.refusal ?? Self.error(403, "forbidden", "forbidden") }
            guard let id = Int(Self.parameter(context, "id")) else { return Self.error(400, "invalid", "the id is a number") }
            let api = api
            return await Self.reply(200) {
                guard let agent = api.desktopAgent else { throw APIError.unavailable("the voice agent runs only on a Mac server") }
                try agent.requireOwner(caller)
                agent.speechEnded(id: id)
                return ["ended": true]
            }
        }
    }
}
