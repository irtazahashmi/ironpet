import Foundation
import NIOCore
import NIOHTTP1
import IronPetCore

extension RemoteServer {
    /// The routes that let the desktop app talk to the helper while a task runs and hear it answer. They have the gate of the other
    /// desktop-agent routes: the desktop app on the server's own computer only. A host with no desktop engine answers 503.
    func addDesktopAgentTalkRoutes(to router: Router) {
        let gate: @Sendable (RemoteContext) -> Response? = { context in
            guard let device = context.device else { return Self.error(401, "unauthorized", "unauthorized") }
            guard RemoteDesktopHost.isSameMachineDesktop(device, local: context.local) else {
                return Self.error(403, "forbidden", "only the ironpet desktop app on this computer can use the voice agent")
            }
            return nil
        }
        // A sentence heard while a task runs, asks or waits paused: a WAV clip. The answer says what the server made of it.
        router.post("/v1/desktop-agent/heard") { [self] request, context in
            if let refused = gate(context) { return refused }
            let api = api
            let type = request.headers[.contentType] ?? ""
            let body = try await request.body.collect(upTo: context.maxUploadSize)
            let bytes = Data(body.readableBytesView)
            let mime = type.isEmpty ? "audio/wav" : String(type.split(separator: ";").first ?? "audio/wav")
            return await Self.reply(200) {
                guard let agent = api.desktopAgent else { throw APIError.unavailable("the voice agent runs only on a Mac server") }
                return ["outcome": try await agent.heard(clip: bytes, mime: mime).rawValue]
            }
        }
        // The audio of the line the view's `speak` named, as WAV chunks in base64.
        router.post("/v1/desktop-agent/speech/:id") { [self] _, context in
            if let refused = gate(context) { return refused }
            guard let id = Int(Self.parameter(context, "id")) else { return Self.error(400, "invalid", "the id is a number") }
            return await self.desktopHost(context) { host in try await host.agentSpeech(id: id) }
        }
        // The app finished playing the line, so the echo guard counts its tail from now.
        router.post("/v1/desktop-agent/speech/:id/ended") { [self] _, context in
            if let refused = gate(context) { return refused }
            guard let id = Int(Self.parameter(context, "id")) else { return Self.error(400, "invalid", "the id is a number") }
            let api = api
            return await Self.reply(200) {
                guard let agent = api.desktopAgent else { throw APIError.unavailable("the voice agent runs only on a Mac server") }
                agent.speechEnded(id: id)
                return ["ended": true]
            }
        }
    }
}
