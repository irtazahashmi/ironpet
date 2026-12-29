import Foundation

/// What Settings, General on the desktop app asks the host for beyond the settings routes: Claude Code's download and Claude account,
/// the ChatGPT account of the built-in agent, and the list of installed agents. Only a host that runs agents attaches one, and the
/// `/v1/settings/agent-setup` routes answer `503` without it. Everything here acts on the host's own computer.
@MainActor
package protocol AgentSetupControl: AnyObject {
    var claudeState: ClaudeAgentSetup.State { get }
    var claudeSource: ClaudeAgentSetup.Source { get }
    var claudeOffer: ClaudeAgentSetup.Offer? { get }
    var claudeAuth: ClaudeAgentSetup.AuthState { get }
    /// Reads where Claude Code comes from, its sign-in and the size of the download. Costs a few processes, so a caller that polls
    /// asks at most every few seconds.
    func refreshClaude() async
    /// Starts the download and returns once the state shows it. The state then shows its progress.
    func installClaude() async
    /// Stops the download and removes what it fetched so far.
    func cancelClaudeInstall()
    /// Starts `claude auth login --claudeai`, which opens the browser of this computer, and returns once the state shows it.
    func signInClaude() async
    func cancelClaudeSignIn()
    func signOutClaude() async

    var chatGPTState: ChatGPTAccount.State { get }
    var chatGPTError: String? { get }
    /// Starts the ChatGPT sign-in and answers the address to open, or nil when the sign-in did not start (`chatGPTError` says why).
    /// The address is for the client to open. It is not stored or logged.
    func chatGPTSignIn() async -> URL?
    func cancelChatGPTSignIn()
    func chatGPTSignOut()

    /// The agents installed on this computer, as the first-run screens find them.
    func installedAgents() async -> [ACPAgent]
}

/// The one a host attaches: Claude Code's setup, the ChatGPT account and the process spawner that probes agents.
@MainActor
package final class LiveAgentSetup: AgentSetupControl {
    /// `browser` listens for the redirect of ChatGPT's sign-in and waits for it. It must not open a browser: the address goes to the
    /// client of the route.
    package init(claude: ClaudeAgentSetup = .shared, account: ChatGPTAccount = .shared, spawner: ProcessSpawner,
                 browser: @escaping @Sendable () -> ChatGPTAccount.Browser, now: @escaping () -> Date = Date.init) {
        self.claude = claude
        self.account = account
        self.spawner = spawner
        self.browser = browser
        self.now = now
    }

    private let claude: ClaudeAgentSetup
    private let account: ChatGPTAccount
    private let spawner: ProcessSpawner
    private let browser: @Sendable () -> ChatGPTAccount.Browser
    private let now: () -> Date
    private var refreshedAt: Date?
    private var refreshing: Task<Void, Never>?
    private var authorizeURL: URL?

    package var claudeState: ClaudeAgentSetup.State { claude.state }
    package var claudeSource: ClaudeAgentSetup.Source { claude.source }
    package var claudeOffer: ClaudeAgentSetup.Offer? { claude.offer }
    package var claudeAuth: ClaudeAgentSetup.AuthState { claude.authState }

    /// How long a read of the install and the sign-in stays good. A poll each second reads the answer of the last one.
    private static let refreshInterval: TimeInterval = 5

    package func refreshClaude() async {
        if let refreshing { return await refreshing.value }
        if let refreshedAt, now().timeIntervalSince(refreshedAt) < Self.refreshInterval { return }
        guard !claude.isInstalling, !claude.authState.isSigningIn else { return }
        let task = Task { [claude] in
            await claude.refresh()
            if claude.isReady { await claude.refreshAuth() } else { await claude.loadOffer() }
        }
        refreshing = task
        await task.value
        refreshing = nil
        refreshedAt = now()
    }

    package func installClaude() async {
        guard !claude.isInstalling else { return }
        claude.dismissFailure()
        if claude.isReady { return }
        let finished = Flag()
        Task { [claude] in
            await claude.install()
            finished.set()
        }
        await settle { claude.isInstalling || finished.value }
    }

    /// Waits, for at most a second, until `done` holds, so the answer to a start already shows the state that the start caused.
    private func settle(_ done: @MainActor () -> Bool) async {
        for _ in 0..<100 where !done() { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    @MainActor private final class Flag {
        private(set) var value = false
        func set() { value = true }
    }

    package func cancelClaudeInstall() { claude.cancelInstall() }

    package func signInClaude() async {
        guard !claude.authState.isSigningIn else { return }
        let finished = Flag()
        Task { [claude] in
            await claude.signIn()
            finished.set()
        }
        await settle { claude.authState.isSigningIn || finished.value }
    }

    package func cancelClaudeSignIn() { claude.cancelSignIn() }

    package func signOutClaude() async {
        await claude.signOut()
        refreshedAt = nil
    }

    package var chatGPTState: ChatGPTAccount.State { account.state }
    package var chatGPTError: String? { account.error }

    package func chatGPTSignIn() async -> URL? {
        if account.state == .signingIn {
            // A second press while the listener starts waits for the same address.
            for _ in 0..<500 where authorizeURL == nil && account.state == .signingIn {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
            return authorizeURL
        }
        authorizeURL = nil
        let base = browser()
        let wrapped = ChatGPTAccount.Browser(redirect: base.redirect, authorize: { [weak self] url in
            await MainActor.run { self?.authorizeURL = url }
            return try await base.authorize(url)
        })
        let finished = Flag()
        Task { [account] in
            await account.signIn(browser: wrapped)
            finished.set()
        }
        // The address arrives once the listener is up. A listener that cannot start (the port is busy) ends the sign-in instead.
        for _ in 0..<500 {
            if let authorizeURL { return authorizeURL }
            if finished.value { return nil }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        account.cancelSignIn()
        return nil
    }

    package func cancelChatGPTSignIn() {
        authorizeURL = nil
        account.cancelSignIn()
    }

    package func chatGPTSignOut() {
        authorizeURL = nil
        account.signOut()
    }

    private var installed: (agents: [ACPAgent], at: Date)?
    private var probing: Task<Void, Never>?

    /// The probe starts each agent, which takes seconds, and the page reads this every second while a download runs. So the answer is
    /// the last probe (kept for a minute), or while the first one runs the agents found on the login-shell PATH.
    package func installedAgents() async -> [ACPAgent] {
        if let installed, now().timeIntervalSince(installed.at) < 60 { return installed.agents }
        if probing == nil {
            probing = Task { [spawner] in
                let agents = await ACPProbe.installed(spawner: spawner)
                self.installed = (agents, self.now())
                self.probing = nil
            }
        }
        return installed?.agents ?? AgentCatalog.present().filter { !$0.builtin }
    }
}
