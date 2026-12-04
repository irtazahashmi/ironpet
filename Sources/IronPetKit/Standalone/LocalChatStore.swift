import Foundation

/// One line of a conversation on the phone, as it is kept on disk.
public struct StoredChatMessage: Codable, Equatable, Sendable {
    public enum Role: String, Codable, Sendable { case user, assistant, tool, error }
    public var role: Role
    public var text: String

    public init(role: Role, text: String) { self.role = role; self.text = text }
}

/// A conversation with the phone's agent.
public struct StoredConversation: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var updated: Date
    public var messages: [StoredChatMessage]

    public init(id: String = UUID().uuidString, updated: Date = Date(), messages: [StoredChatMessage] = []) {
        self.id = id; self.updated = updated; self.messages = messages
    }

    /// The first thing the user said, which names the conversation in the history.
    public var title: String {
        let first = messages.first { $0.role == .user }?.text ?? "New conversation"
        return first.count > 60 ? String(first.prefix(60)) + "…" : first
    }

    /// What the model sees on the next turn. Tool calls are not kept, so the model gets the words of both sides.
    public var turns: [AgentTurn] {
        messages.compactMap { message in
            switch message.role {
            case .user: return .user(message.text)
            case .assistant: return message.text.isEmpty ? nil : .assistant(text: message.text, calls: [])
            case .tool, .error: return nil
            }
        }
    }
}

/// The conversations of a standalone phone, newest last. Starting a new conversation keeps the old one, and the last one is open again
/// after a restart or after a trip through the computer mode.
public final class LocalChatStore: @unchecked Sendable {
    /// The most conversations kept. The oldest go first.
    public static let limit = 50
    private let store: JSONFileStore<[StoredConversation]>
    private let lock = NSLock()

    public init(url: URL) { store = JSONFileStore(url: url, empty: []) }

    public func conversations() -> [StoredConversation] { lock.withLock { store.load() } }

    /// The conversation that is open: the last one, or nil when there is none yet.
    public func current() -> StoredConversation? { conversations().last }

    /// Saves `conversation`, replacing the one with the same id. An empty conversation is not kept.
    public func save(_ conversation: StoredConversation) {
        lock.withLock {
            var all = store.load()
            all.removeAll { $0.id == conversation.id }
            if conversation.messages.contains(where: { $0.role == .user }) { all.append(conversation) }
            store.save(Array(all.suffix(Self.limit)))
        }
    }

    public func delete(id: String) {
        lock.withLock { store.save(store.load().filter { $0.id != id }) }
    }
}
