import Foundation
import IronPetCore

extension RemoteServer {
    /// Settings, General for the desktop app: Claude Code, the built-in agent's sign-in and the agent programs. Only the desktop app on
    /// the server's computer or a paired phone or desktop app may ask, and a host with no agent setup attached (the Mac app's own server)
    /// answers `503`. Every answer is the state, so a client reads progress with the same GET.
    func addAgentSetupRoutes(to router: Router) {
        router.get("/v1/settings/agent-setup") { [self] _, context in
            await self.desktopHost(context) { try await $0.agentSetupState() }
        }
        router.post("/v1/settings/agent-setup/claude/download") { [self] _, context in
            await self.desktopHost(context) { try await $0.claudeDownload() }
        }
        router.delete("/v1/settings/agent-setup/claude/download") { [self] _, context in
            await self.desktopHost(context) { try await $0.claudeCancelDownload() }
        }
        router.post("/v1/settings/agent-setup/claude/sign-in") { [self] request, context in
            let body = try await Self.object(request, context)
            let device = context.device?.id ?? ""
            return await self.desktopHost(context) { try await $0.claudeSignIn(body, redirects: self.redirects, device: device) }
        }
        router.delete("/v1/settings/agent-setup/claude/sign-in") { [self] _, context in
            await self.desktopHost(context) { try await $0.claudeCancelSignIn(redirects: self.redirects) }
        }
        router.post("/v1/settings/agent-setup/claude/sign-out") { [self] _, context in
            await self.desktopHost(context) { try await $0.claudeSignOut() }
        }
        router.post("/v1/settings/agent-setup/chatgpt/sign-in") { [self] request, context in
            let body = try await Self.object(request, context)
            let device = context.device?.id ?? ""
            return await self.desktopHost(context) { try await $0.chatGPTSignIn(body, redirects: self.redirects, device: device) }
        }
        router.delete("/v1/settings/agent-setup/chatgpt/sign-in") { [self] _, context in
            await self.desktopHost(context) { try await $0.chatGPTCancelSignIn(redirects: self.redirects) }
        }
        router.post("/v1/settings/agent-setup/chatgpt/sign-out") { [self] _, context in
            await self.desktopHost(context) { try await $0.chatGPTSignOut() }
        }
        router.put("/v1/settings/agent-programs") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { try await $0.saveAgentProgram(body) }
        }
    }
}
