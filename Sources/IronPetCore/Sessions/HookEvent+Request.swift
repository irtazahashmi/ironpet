import Foundation

extension HookEvent {
    /// The hook script's `POST /event`: the source, the event name and the origin come in `X-Ironpet-*` headers and the agent's own
    /// payload in the body. Nil when the source or the event name is missing or unknown.
    package init?(request: HTTPRequest) {
        guard let source = request.header("x-ironpet-source").flatMap(AgentSource.init(rawValue:)),
              let name = request.header("x-ironpet-event"), !name.isEmpty else { return nil }
        let payload = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any] ?? [:]
        var origin = SessionOrigin(
            workspace: request.header("x-ironpet-cwd").flatMap { $0.isEmpty ? nil : $0 },
            termProgram: request.header("x-ironpet-term-program"),
            itermSessionID: request.header("x-ironpet-iterm-session"),
            pid: request.header("x-ironpet-pid").flatMap { Int32($0) }
        )
        origin.cmuxWorkspaceID = AppIDs.clean(request.header("x-ironpet-cmux-workspace"))
        origin.cmuxSurfaceID = AppIDs.clean(request.header("x-ironpet-cmux-surface"))
        origin.t3ThreadID = AppIDs.clean(request.header("x-ironpet-t3-thread"))
        origin.herdrTerminalID = AppIDs.clean(request.header("x-ironpet-herdr-terminal"))
        origin.orcaTerminalHandle = AppIDs.clean(request.header("x-ironpet-orca-terminal"))
        // The agent that launched the session, when the caller says so. No header is agent 1.
        self.init(source: source, name: name, payload: payload, origin: origin, agentId: AppIDs.clean(request.header("x-ironpet-agent")))
    }
}

extension SessionStore {
    /// Applies a hook event as the Mac app does. With tracking off, a hook that is still installed (an agent started before the hooks
    /// were removed) is ignored, and Cursor's replay of its events through Claude Code hooks is dropped in favour of the Cursor copy.
    package func ingest(_ event: HookEvent, trackAgents: Bool) {
        guard trackAgents else { return }
        if event.source == .claude, event.payload["cursor_version"] != nil { return }
        apply(event)
    }
}
