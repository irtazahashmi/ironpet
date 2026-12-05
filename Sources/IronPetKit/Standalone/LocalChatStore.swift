import Foundation

/// One line of a conversation on the phone, as it is kept on disk.
public struct StoredChatMessage: Codable, Equatable, Sendable {
    public enum Role: String, Codable, Sendable { case user, assistant, tool, error }
    /// Made once, when the line is first shown, and kept with it, so the change log appends each line once under the same id.
    public var id: String
    public var role: Role
    public var text: String

    public init(id: String = UUID().uuidString, role: Role, text: String) { self.id = id; self.role = role; self.text = text }

    /// Lines saved before they had an id get one when they are read.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        role = try container.decode(Role.self, forKey: .role)
        text = try container.decode(String.self, forKey: .text)
    }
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

/// The conversations of a standalone phone, newest last, in `StandaloneDatabase`. Starting a new conversation keeps the old one, and the
/// last one is open again after a restart or after a trip through the computer mode.
///
/// Each conversation is a `chat_thread` record in the change log, as a Mac thread is: its title and agent are fields, and each line is an
/// `append` to `items` under the line's id, in the JSON shape of a Mac chat item. A line whose text grew (a reply saved while it streamed)
/// is appended again under the same id. An assistant line with no text yet is stored but not logged.
// @unchecked Sendable: the only state is the `Database`, which runs every write on its own serial queue.
public final class LocalChatStore: @unchecked Sendable {
    /// The most conversations kept. The oldest go first.
    public static let limit = 50
    private let database: Database

    public init(database: StandaloneDatabase) { self.database = database.database }

    public func conversations() -> [StoredConversation] {
        do {
            return try database.read { db in
                var messages: [String: [StoredChatMessage]] = [:]
                for row in try db.rows("SELECT conversation, id, role, text FROM standalone_messages ORDER BY conversation, position") {
                    guard let conversation = row[0] as? String, let id = row[1] as? String,
                          let role = (row[2] as? String).flatMap(StoredChatMessage.Role.init(rawValue:)), let text = row[3] as? String else { continue }
                    messages[conversation, default: []].append(StoredChatMessage(id: id, role: role, text: text))
                }
                return try db.rows("SELECT id, updated FROM standalone_conversations ORDER BY saved").compactMap { row in
                    guard let id = row[0] as? String, let updated = row[1] as? Double else { return nil }
                    return StoredConversation(id: id, updated: Date(timeIntervalSince1970: updated), messages: messages[id] ?? [])
                }
            }
        } catch {
            NSLog("ironpet: cannot read the standalone chats: \(error.localizedDescription)")
            return []
        }
    }

    /// The conversation that is open: the last one, or nil when there is none yet.
    public func current() -> StoredConversation? { conversations().last }

    /// Saves `conversation`, replacing the one with the same id. An empty conversation is not kept.
    public func save(_ conversation: StoredConversation) {
        perform("save a chat") { db in
            guard conversation.messages.contains(where: { $0.role == .user }) else { return try Self.remove(conversation.id, db) }
            try Self.write(conversation, db)
            let old = try db.rows("SELECT id FROM standalone_conversations ORDER BY saved DESC LIMIT -1 OFFSET ?", [Self.limit])
            for row in old { if let id = row[0] as? String { try Self.remove(id, db) } }
        }
    }

    public func delete(id: String) {
        perform("delete a chat") { try Self.remove(id, $0) }
    }

    private func perform(_ what: String, _ body: (Database.Connection) throws -> Void) {
        do { try database.write(body) } catch { NSLog("ironpet: cannot \(what): \(error.localizedDescription)") }
    }

    /// Stores the conversation as the newest one and logs what changed.
    static func write(_ conversation: StoredConversation, _ db: Database.Connection) throws {
        let saved = (try db.rows("SELECT COALESCE(MAX(saved), 0) + 1 FROM standalone_conversations").first?.first as? Int64) ?? 1
        try db.execute("""
            INSERT INTO standalone_conversations(id, updated, saved) VALUES(?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET updated = excluded.updated, saved = excluded.saved
            """, [conversation.id, conversation.updated.timeIntervalSince1970, saved])
        try db.execute("DELETE FROM standalone_messages WHERE conversation = ?", [conversation.id])
        for (position, message) in conversation.messages.enumerated() {
            try db.execute("INSERT INTO standalone_messages(conversation, position, id, role, text) VALUES(?, ?, ?, ?, ?)",
                           [conversation.id, position, message.id, message.role.rawValue, message.text])
        }
        try SyncLog.log(db, snapshot(conversation), agent: .default)
    }

    private static func remove(_ id: String, _ db: Database.Connection) throws {
        guard try StandaloneDatabase.exists(db, "standalone_conversations", id) else { return }
        try db.execute("DELETE FROM standalone_messages WHERE conversation = ?", [id])
        try db.execute("DELETE FROM standalone_conversations WHERE id = ?", [id])
        try SyncLog.logDelete(db, SyncLog.chatThread, id, agent: .default)
    }

    /// The fields the Mac logs for a thread that the phone has: its title and its agent. `updated` changes on every save and is not logged.
    static func snapshot(_ conversation: StoredConversation) -> SyncLog.Snapshot {
        let entries = conversation.messages.compactMap { message -> (field: String, entry: String, value: String)? in
            guard message.role != .assistant || !message.text.isEmpty else { return nil }
            return ("items", message.id, item(message))
        }
        return SyncLog.Snapshot(type: SyncLog.chatThread, id: conversation.id,
                                fields: [("title", conversation.title), ("agent_id", AgentID.default.rawValue)], entries: entries)
    }

    /// A line as the Mac encodes a chat item: `{"id": …, "kind": {"user": {"_0": text}}}`, keys sorted. A tool line is a `tool` item.
    static func item(_ message: StoredChatMessage) -> String {
        let object: [String: Any] = ["id": message.id, "kind": [message.role.rawValue: ["_0": message.text]]]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return "null" }
        return String(data: data, encoding: .utf8) ?? "null"
    }
}
