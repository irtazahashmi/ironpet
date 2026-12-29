import Foundation
#if canImport(Combine)
import Combine
#endif

/// The agent sessions Ghost watches (Cursor, Claude Code, Codex and others), folded from their hook events.
@MainActor
package final class AgentsAPI {
    /// Fires before anything this API reads changes.
    package let changes = ChangeSignal()
    private let store: SessionStore
    private var forwarding: [ChangeToken] = []

    /// Brings the session's terminal or editor to the front. Only the Mac can do this, so the app owner sets it.
    package var focusHandler: ((AgentSession) -> Void)?
    /// The server's check whether an app with this bundle id is installed. Nil where the server cannot open windows. The desktop app's
    /// "Open sessions in" list uses it, so the list names the apps of the server's computer.
    package var isAppInstalled: ((String) -> Bool)?
    /// Starts a conversation about a session: shows the chat with a prompt about it in the input. The app owner sets it.
    package var askHandler: ((String) -> Void)?

    package init(store: SessionStore) {
        self.store = store
        forwarding = [
            store.changes.observe { [weak self] in self?.changes.send() },
        ]
    }

    /// Folds a hook event the agent's hook script posted into the sessions, as the Mac app does.
    package func ingest(_ event: HookEvent, trackAgents: Bool) { store.ingest(event, trackAgents: trackAgents) }

    /// Drops sessions whose agent went quiet without a closing event.
    package func sweep() { store.sweep() }

    /// Finds the app that owns an agent's process, so a session's button opens that app.
    package func attach(appInfo: AppInfo) { store.appInfo = appInfo }

    /// Sessions that are not idle, most urgent first.
    package var sessions: [AgentSession] { store.ordered }
    /// The most urgent status and how many sessions share it.
    package var summary: (status: AgentStatus, count: Int) { store.summary }

    /// The agents on this install, for checking an agent id a call names. Set by the API owner when there is a database.
    package var registry: AgentRegistry?

    package func list() -> [AgentSession] { store.ordered }

    /// The sessions this agent owns, most urgent first. Nil is agent 1, and so is a session no hook attributed to an agent. An id no
    /// agent has is `notFound`.
    package func list(agentId: String?) throws -> [AgentSession] {
        store.ordered(agent: try AgentOwner.resolve(agentId, registry: registry))
    }

    package func get(_ id: String) throws -> AgentSession {
        guard let session = store.sessions[id] else { throw APIError.notFound("no session with id \"\(id)\"") }
        return session
    }

    /// Marks a finished or failed session as seen.
    package func acknowledge(_ id: String) throws {
        _ = try get(id)
        store.acknowledge(id)
    }

    package func acknowledgeAll() { store.acknowledgeAll() }

    /// Jumps to the session's terminal or editor, and marks it seen.
    package func focus(_ id: String) throws {
        let session = try get(id)
        guard let focusHandler else { throw APIError.unavailable("this device cannot open the session's window") }
        focusHandler(session)
    }

    /// Asks Ghost about a session: what it did, or why it needs input.
    package func ask(_ id: String) throws {
        let session = try get(id)
        guard let askHandler else { throw APIError.unavailable("the chat is not available") }
        askHandler(Self.prompt(for: session))
    }

    package static func prompt(for session: AgentSession) -> String {
        "What is going on with the \(session.source.displayName) session in \(session.workspaceName)? It is \(session.status.label.lowercased())."
    }
}

#if canImport(Combine)

extension AgentsAPI: ObservableObject {
    package nonisolated var objectWillChange: ObservableObjectPublisher { changes.objectWillChange }
}
#endif
