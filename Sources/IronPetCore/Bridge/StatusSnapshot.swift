import Foundation

/// Thread-safe copy of the pet's state for the server's `GET /status` debug endpoint. The sessions and the mood are kept up to date
/// on every pet refresh. The automations are built when `/status` is requested, because their summaries query the database.
package final class StatusSnapshot: @unchecked Sendable {
    package init() {}

    private let lock = NSLock()
    private var mood = PetMood.idle.rawValue
    private var sessions: [[String: String]] = []
    private var provider: (@MainActor () -> [[String: Any]])?

    /// Cached sessions and mood as JSON, with no automations. Kept for readers that need no main-thread hop.
    package var data: Data { lock.withLock { Self.encode(mood: mood, sessions: sessions, automations: []) } }

    /// Builds the automation part, on the main actor, each time `/status` is read.
    @MainActor
    package func setAutomations(_ provider: @escaping @MainActor () -> [[String: Any]]) {
        lock.withLock { self.provider = provider }
    }

    @MainActor
    package func update(store: SessionStore, mood: PetMood) {
        let sessions = store.sessions.values.map { s in
            ["id": s.id, "source": s.source.rawValue, "status": s.status.label, "workspace": s.workspaceName,
             "prompt": s.prompt ?? "", "detail": s.detail ?? "", "iterm": s.origin.itermSessionID ?? "",
             "summary": s.summary ?? ""]
        }
        lock.withLock {
            self.mood = mood.rawValue
            self.sessions = sessions
        }
    }

    /// The full JSON, with the automations built now. Call it on the main actor.
    @MainActor
    package func request() -> Data {
        let (provider, mood, sessions) = lock.withLock { (self.provider, self.mood, self.sessions) }
        return Self.encode(mood: mood, sessions: sessions, automations: provider?() ?? [])
    }

    private static func encode(mood: String, sessions: [[String: String]], automations: [[String: Any]]) -> Data {
        let object: [String: Any] = ["mood": mood, "sessions": sessions, "automations": automations]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])) ?? Data()
    }
}
