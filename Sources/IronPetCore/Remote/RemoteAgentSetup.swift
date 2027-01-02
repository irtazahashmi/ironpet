import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Settings, General for the desktop app: Claude Code's download and account, the built-in agent and the program each agent runs. Every
/// route is for the desktop app on this computer or a paired phone or desktop app, and acts on the host's computer. No answer holds a code, a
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
    ///
    /// A desktop app on another computer sends `{relay: true}` to have the browser open on its computer. The host reads the address
    /// Claude Code prints and, when that address returns to a loopback address, answers `url` (to open), `redirect_id`, and the `port`
    /// and `path` Claude Code listens on. The app listens on that port, catches the return and posts it to `POST /v1/redirects/:id`, and
    /// the host sends it to Claude Code's own listener here. When no address can be relayed the sign-in is ended and the answer holds
    /// `relay_unavailable`, the reason in words that hold no address.
    package func claudeSignIn(_ body: [String: Any] = [:], redirects: RemoteRedirects? = nil, device: String = "") async throws -> [String: Any] {
        let control = try agentSetupControl()
        guard !sameMachine, let redirects, body["relay"] as? Bool == true else {
            await control.signInClaude()
            return try await agentSetupBody(control)
        }
        redirects.cancelAgentSignIn(Self.claudeRelay)
        switch await control.signInClaudeRelayed() {
        case .unavailable(let reason):
            return try await relayUnavailable(control, reason)
        case .address(let url, let port, let path):
            // The registered address is the one the browser returns to on the app's computer, which the app named by the port and path.
            var target = URLComponents()
            target.scheme = "http"
            target.host = "localhost"
            target.port = Int(port)
            target.path = path
            guard let registered = target.url else {
                control.cancelClaudeSignIn()
                return try await relayUnavailable(control, "Claude Code's sign-in returns to a loopback address that cannot be passed on")
            }
            let relayed = redirects.relay(device: device, redirect: registered)
            let listener = relayed.listener
            redirects.setAgentSignIn(Self.claudeRelay, listener)
            do { _ = try await listener.start() } catch {
                redirects.cancelAgentSignIn(Self.claudeRelay)
                control.cancelClaudeSignIn()
                return try await relayUnavailable(control, "The host could not wait for the return of this sign-in")
            }
            Task { [weak control] in
                do {
                    let callback = try await listener.resultUntilCancelled()
                    if await !Self.sendToClaude(callback, port: port), let control, control.claudeAuth.isSigningIn {
                        control.failClaudeSignIn("Claude Code did not take the return of the sign-in")
                    }
                } catch {
                    // A cancel has ended the sign-in already. A relay that ran out (or was replaced) must not leave the account line waiting.
                    guard let control, redirects.isCurrentAgentSignIn(Self.claudeRelay, listener), control.claudeAuth.isSigningIn else { return }
                    control.failClaudeSignIn(error.localizedDescription)
                }
            }
            var answer = try await agentSetupBody(control)
            answer["url"] = url.absoluteString
            answer["redirect_id"] = relayed.id
            answer["port"] = Int(port)
            answer["path"] = path
            return answer
        }
    }

    private func relayUnavailable(_ control: any AgentSetupControl, _ reason: String) async throws -> [String: Any] {
        var answer = try await agentSetupBody(control)
        answer["relay_unavailable"] = reason
        return answer
    }

    private static let claudeRelay = "claude"
    private static let chatGPTRelay = "chatgpt"

    /// Hands the browser's return to Claude Code's own listener on this computer: the same path and query on the port its address
    /// named. The answer is not read and a redirect is not followed. The address holds the one-time code, so nothing here logs it.
    /// Answers false when Claude Code's listener could not be reached or refused the request.
    private static func sendToClaude(_ callback: URL, port: UInt16) async -> Bool {
        guard var parts = URLComponents(url: callback, resolvingAgainstBaseURL: false) else { return false }
        parts.scheme = "http"
        parts.host = "127.0.0.1"
        parts.port = Int(port)
        guard let target = parts.url else { return false }
        var request = URLRequest(url: target)
        request.timeoutInterval = 15
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        // Claude Code may print its address a moment before its listener accepts, so a refused connection is tried again for a few seconds.
        for attempt in 0..<30 {
            do {
                let (_, response) = try await session.data(for: request)
                return (response as? HTTPURLResponse).map { $0.statusCode < 400 } ?? true
            } catch let error as URLError where error.code == .cannotConnectToHost && attempt < 29 {
                try? await Task.sleep(nanoseconds: 100_000_000)
            } catch {
                // Claude Code took the request and the connection ended or timed out: its own exit says how the sign-in went.
                return (error as? URLError)?.code != .cannotConnectToHost
            }
        }
        return false
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    /// `DELETE /v1/settings/agent-setup/claude/sign-in`: Cancel. Ends the relay and Claude Code's own sign-in.
    package func claudeCancelSignIn(redirects: RemoteRedirects? = nil) async throws -> [String: Any] {
        let control = try agentSetupControl()
        redirects?.cancelAgentSignIn(Self.claudeRelay)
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
    ///
    /// A desktop app on another computer sends `redirect`, exactly `http://localhost:1455/auth/callback`, which OpenAI accepts and the
    /// app listens on. The answer then holds `redirect_id` too, and the app posts the browser's return to `POST /v1/redirects/:id`.
    /// The host exchanges the code, so the credential stays here.
    package func chatGPTSignIn(_ body: [String: Any] = [:], redirects: RemoteRedirects? = nil, device: String = "") async throws -> [String: Any] {
        let control = try agentSetupControl()
        guard !sameMachine, let redirects, let address = try RemoteRedirects.chatGPTRedirect(in: body) else {
            let url = await control.chatGPTSignIn()
            var answer = try await agentSetupBody(control)
            answer["url"] = url?.absoluteString ?? NSNull()
            return answer
        }
        // A sign-in that waits already ends first, so the app's listener of the earlier one is not the one that answers.
        if case .signingIn = control.chatGPTState { control.cancelChatGPTSignIn() }
        let relayed = redirects.relay(device: device, redirect: address)
        let listener = relayed.listener
        redirects.setAgentSignIn(Self.chatGPTRelay, listener)
        let browser = ChatGPTAccount.Browser(redirect: { try await listener.start() }, authorize: { _ in try await listener.resultUntilCancelled() })
        let url = await control.chatGPTSignIn(using: browser)
        if url == nil { listener.cancel() }
        var answer = try await agentSetupBody(control)
        answer["url"] = url?.absoluteString ?? NSNull()
        if url != nil { answer["redirect_id"] = relayed.id }
        return answer
    }

    package func chatGPTCancelSignIn(redirects: RemoteRedirects? = nil) async throws -> [String: Any] {
        let control = try agentSetupControl()
        redirects?.cancelAgentSignIn(Self.chatGPTRelay)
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
