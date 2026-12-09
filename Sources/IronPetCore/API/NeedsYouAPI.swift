import Foundation
#if canImport(Combine)
import Combine
#endif

/// The Needs you list at the top of the Inbox: coding agents that wait for the user and the user's pull requests that wait for a merge
/// or a review. It reads live state and keeps nothing. While a client calls `start()`, the terminals refresh every `terminalInterval`
/// and the pull requests every `pullRequestInterval`. A session stopped at a prompt comes from the session store, so it appears and
/// goes with that store's changes.
@MainActor
package final class NeedsYouAPI {
    package let changes = ChangeSignal()
    private let provider: NeedsYouProvider
    private let sessions: () -> [AgentSession]
    private var forwarding: [ChangeToken] = []
    private var terminalEntries: [NeedsYouEntry] = []
    private var pullRequestEntries: [NeedsYouEntry] = []
    private var loop: Task<Void, Never>?
    private var watchers = 0
    private var lastPullRequests: Date?

    /// Seconds between two `hc` reads while the list is visible.
    package var terminalInterval: TimeInterval = 5
    /// Seconds between two `gh` reads while the list is visible. A read that is younger than this is reused.
    package var pullRequestInterval: TimeInterval = 60
    /// Brings a session's terminal or editor to the front. `IronPetAPI` sets it to `AgentsAPI.focus`.
    package var focusSession: (String) -> Void = { _ in }
    /// The clock a test replaces.
    package var now: () -> Date = { Date() }

    package init(provider: NeedsYouProvider, sessions: @escaping () -> [AgentSession], sessionChanges: ChangeSignal? = nil) {
        self.provider = provider
        self.sessions = sessions
        if let sessionChanges {
            forwarding = [sessionChanges.observe { [weak self] in self?.changes.send() }]
        }
    }

    /// A fixed list for `--render-previews` and tests that draw the view. It never reads a command.
    package init(sample: [NeedsYouEntry]) {
        provider = NeedsYouProvider(spawner: UnsupportedProcessSpawner())
        sessions = { [] }
        fixed = sample
    }

    private var fixed: [NeedsYouEntry]?

    /// The entries, terminals first, then sessions, then pull requests to merge and to review.
    package var entries: [NeedsYouEntry] {
        fixed ?? terminalEntries + NeedsYouProvider.sessionEntries(sessions(), excluding: terminalEntries) + pullRequestEntries
    }

    /// Reads `hc` (and `gh`, when its last read is older than `pullRequestInterval`) once.
    package func refresh(force: Bool = false) async {
        guard fixed == nil else { return }
        // Terminals apply as soon as `hc` answers, so a slow `gh` never delays them.
        async let requests: [NeedsYouEntry]? = pullRequestsIfDue(force: force)
        let freshTerminals = await provider.terminals()
        if freshTerminals != terminalEntries {
            changes.send()
            terminalEntries = freshTerminals
        }
        if let freshRequests = await requests, freshRequests != pullRequestEntries {
            changes.send()
            pullRequestEntries = freshRequests
        }
    }

    private func pullRequestsIfDue(force: Bool) async -> [NeedsYouEntry]? {
        let due = force || lastPullRequests.map { now().timeIntervalSince($0) >= pullRequestInterval } ?? true
        guard due else { return nil }
        lastPullRequests = now()
        return await provider.pullRequests()
    }

    /// A client that shows the list calls this when it appears and `stop()` when it goes. The first start begins the refresh loop.
    package func start() {
        watchers += 1
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                let seconds = self.terminalInterval
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            }
        }
    }

    package func stop() {
        watchers = max(0, watchers - 1)
        guard watchers == 0 else { return }
        loop?.cancel()
        loop = nil
    }

    /// Brings the entry's terminal or session to the front. A pull request has its URL instead, which the client opens.
    package func focus(_ entry: NeedsYouEntry) {
        switch entry.kind {
        case .terminal(let address): Task { _ = await provider.focus(terminal: address) }
        case .agentPrompt(let id): focusSession(id)
        case .pullRequestToMerge, .pullRequestToReview: break
        }
    }
}

#if canImport(Combine)
extension NeedsYouAPI: ObservableObject {
    package nonisolated var objectWillChange: ObservableObjectPublisher { changes.objectWillChange }
}
#endif
