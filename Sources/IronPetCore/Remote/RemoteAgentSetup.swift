import Foundation

/// Settings, General for the desktop app: Claude Code's download and account, the built-in agent and the program each agent runs. Every
/// route is for the desktop app on this computer or one with Full control, and acts on the host's computer. No answer holds a code, a
/// token or a verifier. A sign-in answers its state, the account's label and, for ChatGPT, the address to open.
extension RemoteDesktopHost {
    private func agentSetupControl() throws -> any AgentSetupControl {
        try requireDesktop()
        guard let control = api.agentSetup else { throw Self.unavailable("Setting up agents") }
        return control
    }

    // MARK: State

    private static func claudeBody(_ control: any AgentSetupControl) -> [String: Any] {
        var object: [String: Any] = [:]
        switch control.claudeState {
        case .notInstalled: object["state"] = "not_installed"
        case .installing(let progress):
            object["state"] = "installing"
            object["phase"] = progress.phase
            object["detail"] = progress.detail
            if let fraction = progress.fraction { object["fraction"] = fraction }
        case .ready(let version):
            object["state"] = "ready"
            if !version.isEmpty { object["version"] = version }
        case .failed(let message):
            object["state"] = "failed"
            object["message"] = message
        }
        switch control.claudeSource {
        case .managed(let version):
            object["source"] = "managed"
            if !version.isEmpty { object["version"] = version }
        case .userInstalled(let path):
            object["source"] = "user"
            object["path"] = path
        case .notInstalled: object["source"] = "none"
        }
        if let offer = control.claudeOffer { object["size"] = offer.sizeDescription }
        switch control.claudeAuth {
        case .unknown: object["auth"] = "unknown"
        case .checking: object["auth"] = "checking"
        case .signedOut: object["auth"] = "signed_out"
        case .signingIn: object["auth"] = "signing_in"
        case .signedIn(let status):
            object["auth"] = "signed_in"
            object["account"] = status.displaySummary
        case .failed(let message):
            object["auth"] = "failed"
            object["auth_message"] = message
        }
        return object
    }

    private static func chatGPTBody(_ control: any AgentSetupControl) -> [String: Any] {
        var object: [String: Any] = [:]
        switch control.chatGPTState {
        case .signedOut: object["state"] = "signed_out"
        case .signingIn: object["state"] = "signing_in"
        case .signedIn(let account):
            object["state"] = "signed_in"
            object["account"] = account
        case .expired(let account):
            object["state"] = "expired"
            if let account { object["account"] = account }
        }
        if let error = control.chatGPTError, !error.isEmpty { object["error"] = error }
        return object
    }

    /// The programs list: the agents that are not built in and are installed here or have a saved program, as the Mac's Agent programs
    /// group lists them. `default` is the command ironpet runs for an empty field, and `problem` is the Mac's warning for a saved value
    /// that is not an executable.
    private func programsBody(_ control: any AgentSetupControl) async -> [[String: Any]] {
        let installed = await control.installedAgents()
        let programs = api.settings.config.chat.agentPrograms
        return AgentCatalog.all
            .filter { agent in
                !agent.builtin && (installed.contains { $0.id == agent.id } || ACPAgent.configuredProgram(for: agent.id, programs: programs) != nil)
            }
            .map { agent in
                var row: [String: Any] = ["id": agent.id, "name": agent.name, "default": agent.command, "value": programs[agent.id] ?? ""]
                if let value = ACPAgent.configuredProgram(for: agent.id, programs: programs), agent.executable(programs: programs) == nil {
                    row["problem"] = "\"\(value)\" is not an executable. Chats with \(agent.name) will fail until you fix or clear it."
                }
                return row
            }
    }

    private func agentSetupBody(_ control: any AgentSetupControl) async throws -> [String: Any] {
        var builtin = builtinState(try onboardingHost())
        builtin["openai_auth"] = BuiltinOpenAIAuth.resolve(api.settings.config.chat.builtinOpenAIAuth).rawValue
        builtin["chatgpt"] = Self.chatGPTBody(control)
        return ["claude": Self.claudeBody(control), "builtin": builtin, "programs": await programsBody(control)]
    }

    /// `GET /v1/settings/agent-setup`: `{claude: {state: not_installed|installing|ready|failed, phase?, fraction?, detail?, version?,
    /// message?, source: managed|user|none, path?, size?, auth: unknown|checking|signed_out|signing_in|signed_in|failed, account?,
    /// auth_message?}, builtin: {the built-in agent's state of GET /v1/onboarding/builtin-agent, openai_auth: apiKey|chatgpt,
    /// chatgpt: {state: signed_out|signing_in|signed_in|expired, account?, error?}}, programs: [{id, name, default, value, problem?}]}`.
    package func agentSetupState() async throws -> [String: Any] {
        let control = try agentSetupControl()
        await control.refreshClaude()
        return try await agentSetupBody(control)
    }

    // MARK: Claude Code

    /// `POST /v1/settings/agent-setup/claude/download`: starts the download of Claude Code, checked against Anthropic's published SHA-256,
    /// and answers the state at once.
    package func claudeDownload() async throws -> [String: Any] {
        let control = try agentSetupControl()
        await control.installClaude()
        return try await agentSetupBody(control)
    }

    /// `DELETE /v1/settings/agent-setup/claude/download`: Cancel. Stops the download and removes what it fetched.
    package func claudeCancelDownload() async throws -> [String: Any] {
        let control = try agentSetupControl()
        control.cancelClaudeInstall()
        return try await agentSetupBody(control)
    }

    /// `POST /v1/settings/agent-setup/claude/sign-in`: starts `claude auth login --claudeai`. Claude Code opens the browser of this
    /// computer itself, so the answer holds no address.
    package func claudeSignIn() async throws -> [String: Any] {
        let control = try agentSetupControl()
        await control.signInClaude()
        return try await agentSetupBody(control)
    }

    /// `DELETE /v1/settings/agent-setup/claude/sign-in`: Cancel.
    package func claudeCancelSignIn() async throws -> [String: Any] {
        let control = try agentSetupControl()
        control.cancelClaudeSignIn()
        return try await agentSetupBody(control)
    }

    /// `POST /v1/settings/agent-setup/claude/sign-out`.
    package func claudeSignOut() async throws -> [String: Any] {
        let control = try agentSetupControl()
        await control.signOutClaude()
        return try await agentSetupBody(control)
    }

    // MARK: ChatGPT

    /// `POST /v1/settings/agent-setup/chatgpt/sign-in`: starts the sign-in and answers the state plus `url`, the address the client opens
    /// in its browser. `url` is null when the sign-in could not start, and `builtin.chatgpt.error` says why.
    package func chatGPTSignIn() async throws -> [String: Any] {
        let control = try agentSetupControl()
        let url = await control.chatGPTSignIn()
        var body = try await agentSetupBody(control)
        body["url"] = url?.absoluteString ?? NSNull()
        return body
    }

    package func chatGPTCancelSignIn() async throws -> [String: Any] {
        let control = try agentSetupControl()
        control.cancelChatGPTSignIn()
        return try await agentSetupBody(control)
    }

    package func chatGPTSignOut() async throws -> [String: Any] {
        let control = try agentSetupControl()
        control.chatGPTSignOut()
        return try await agentSetupBody(control)
    }

    // MARK: Programs

    private static let programLimit = 1024

    /// `PUT /v1/settings/agent-programs` with `{id, program}`: the program ironpet runs for an agent. An empty or blank program removes
    /// the entry, so new chats use the agent's own command. A path that is no program is saved and shows as `problem`, as on the Mac. A
    /// chat that has started keeps the program it started with. Answers the programs list.
    package func saveAgentProgram(_ body: [String: Any]) async throws -> [String: Any] {
        let control = try agentSetupControl()
        guard let id = body["id"] as? String, let agent = AgentCatalog.all.first(where: { $0.id == id }), !agent.builtin else {
            throw RemoteFailure.invalid("id must be the id of an agent that is not built in")
        }
        guard let program = body["program"] as? String, program.count <= Self.programLimit, !program.contains(where: \.isNewline) else {
            throw RemoteFailure.invalid("program must be one line of up to \(Self.programLimit) characters")
        }
        let trimmed = program.trimmingCharacters(in: .whitespacesAndNewlines)
        api.settings.update { config in
            if trimmed.isEmpty { config.chat.agentPrograms.removeValue(forKey: id) } else { config.chat.agentPrograms[id] = trimmed }
        }
        return ["programs": await programsBody(control)]
    }
}
