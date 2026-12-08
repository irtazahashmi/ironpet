import Foundation

/// One line of a conversation on the phone, as it is kept on disk.
public struct StoredChatMessage: Codable, Equatable, Sendable {
    public enum Role: String, Codable, Sendable { case user, assistant, tool, error }
    /// Made once, when the line is first shown, and kept with it, so the change log appends each line once under the same id.
    public var id: String
    public var role: Role
    public var text: String
    /// An image of a session synced from another device, which stays on that device. The line's text says what it is.
    public var image: SyncedImage?
    /// For a tool line: the tool, the device and agent that asked for it and the device that ran it. Nil for other lines and for
    /// tool lines saved before it existed.
    public var run: ToolRun?
    /// Photos the user attached on this phone, to hand to the store when the line is saved. The store keeps them apart and a read does not
    /// fill this in: it sets `photoCount`, and `LocalChatStore.photos(of:)` has the bytes.
    public var photos: [AgentImage] = []
    /// How many photos the store holds for this line.
    public var photoCount = 0

    public init(id: String = UUID().uuidString, role: Role, text: String, image: SyncedImage? = nil, run: ToolRun? = nil,
                photos: [AgentImage] = [], photoCount: Int? = nil) {
        self.id = id; self.role = role; self.text = text; self.image = image; self.run = run
        self.photos = photos
        self.photoCount = photoCount ?? photos.count
    }

    private enum CodingKeys: String, CodingKey { case id, role, text, image, run }

    /// Lines saved before they had an id get one when they are read.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        role = try container.decode(Role.self, forKey: .role)
        text = try container.decode(String.self, forKey: .text)
        image = try container.decodeIfPresent(SyncedImage.self, forKey: .image)
        run = try? container.decodeIfPresent(ToolRun.self, forKey: .run)
    }
}

/// A conversation with the phone's agent.
public struct StoredConversation: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var updated: Date
    public var messages: [StoredChatMessage]
    /// The node id of the device that runs the conversation. Nil for one of this phone's that is not saved yet.
    public var owner: String?
    /// The title the owning device gave a synced session. Nil for the phone's own, which take theirs from the first message.
    public var syncedTitle: String?

    public init(id: String = UUID().uuidString, updated: Date = Date(), messages: [StoredChatMessage] = [], owner: String? = nil,
                syncedTitle: String? = nil) {
        self.id = id; self.updated = updated; self.messages = messages; self.owner = owner; self.syncedTitle = syncedTitle
    }

    /// The first thing the user said, which names the conversation in the history, or the title a synced session came with.
    public var title: String {
        if let syncedTitle, !syncedTitle.isEmpty { return syncedTitle }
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
/// Each conversation is a `chat_thread` record in the change log, as a Mac thread is: its title, agent and owner are fields, and each
/// line is an `append` to `items` under the line's id, in the JSON shape of a Mac chat item. An assistant line with no text yet is
/// stored but not logged: the phone saves a turn when it starts and when it ends, so a reply is logged once, with its final text.
///
/// Sessions of other devices arrive through sync (`StandaloneDatabase.apply`) and are kept in the same tables with their owner. They
/// are all kept; the 50-conversation cap counts only the phone's own. `conversations` and `current` are the phone's own, and `sessions`
/// lists every one. The phone runs no turn in another device's session, and `save` leaves one alone.
// @unchecked Sendable: the only state is the `Database`, which runs every write on its own serial queue.
public final class LocalChatStore: @unchecked Sendable {
    /// The most conversations of the phone's own kept. The oldest go first.
    public static let limit = 50
    private let database: Database

    public init(database: StandaloneDatabase) { self.database = database.database }

    /// The phone's own conversations, oldest first.
    public func conversations() -> [StoredConversation] {
        read("read the standalone chats", []) { db in try Self.conversations(db, own: true) }
    }

    /// A conversation by id, the phone's own or a synced one.
    public func conversation(id: String) -> StoredConversation? {
        read("read a chat", nil) { db in try Self.conversations(db, own: false, id: id).first }
    }

    /// Every session this phone has, its own and those synced from other devices, newest first.
    public func sessions() -> [ChatSessionSummary] {
        read("list the chats", []) { db in
            let node = NodeIdentity.nodeID(db)
            return try Self.conversations(db, own: false).map { conversation in
                let owner = conversation.owner ?? node ?? ""
                return ChatSessionSummary(id: conversation.id, title: conversation.title, owner: owner, isLocal: owner == node,
                                          updated: conversation.updated)
            }.sorted { $0.updated > $1.updated }
        }
    }

    /// The chat open on each device, as the devices logged it, this phone included.
    public func currentSessions() -> [CurrentChatSession] {
        read("read the current chats", []) { try SyncLog.currentSessions($0) }
    }

    /// Each device's name and kind, as the devices logged them (`SyncLog.device`), this phone included.
    public func devices() -> [SyncedDevice] {
        read("read the devices", []) { try SyncLog.devices($0) }
    }

    /// Logs this phone's name, so the other devices name its sessions, also those not paired with it. Nothing when it is logged already.
    public func logDevice(name: String) {
        perform("log this device's name") { try SyncLog.logDevice($0, name: name, kind: .phone) }
    }

    /// The agent that runs a synced session on its device, as that device logged it (`agent_id`). Nil when the log has none. The phone
    /// reads that agent's chat on the Mac while it chats in the session (sync step 4d).
    public func agentID(of id: String) -> String? {
        read("read a chat's agent", nil) { db in try SyncLog.chat(db, id)?.text("agent_id") }
    }

    /// What the model sees on the next turn: `StoredConversation.turns` with the photos of each user line put back.
    public func turns(of conversation: StoredConversation) -> [AgentTurn] {
        conversation.messages.compactMap { message in
            switch message.role {
            case .user: return .user(message.text, images: message.photoCount > 0 ? photos(of: message.id) : [])
            case .assistant: return message.text.isEmpty ? nil : .assistant(text: message.text, calls: [])
            case .tool, .error: return nil
            }
        }
    }

    /// The photos kept for the line `messageID`, in the order they were attached.
    public func photos(of messageID: String) -> [AgentImage] {
        read("read a chat's photos", []) { db in
            try db.rows("SELECT media_type, data FROM standalone_photos WHERE message = ? ORDER BY position", [messageID]).compactMap { row in
                guard let type = row[0] as? String, let text = row[1] as? String, let data = Data(base64Encoded: text) else { return nil }
                return AgentImage(mediaType: type, data: data)
            }
        }
    }

    /// The conversation that is open: the phone's last one, or nil when there is none yet.
    public func current() -> StoredConversation? { conversations().last }

    /// Saves `conversation`, replacing the one with the same id. An empty conversation is not kept. A session of another device is
    /// not the phone's to change, so it is left as it is.
    public func save(_ conversation: StoredConversation) {
        perform("save a chat") { db in
            if let owner = try Self.owner(conversation.id, db), owner != NodeIdentity.nodeID(db) { return }
            guard conversation.messages.contains(where: { $0.role == .user }) else { return try Self.remove(conversation.id, db) }
            try Self.write(conversation, db)
            let old = try db.rows("""
                SELECT id FROM standalone_conversations WHERE owner IS NULL OR owner = ? ORDER BY saved DESC LIMIT -1 OFFSET ?
                """, [NodeIdentity.nodeID(db), Self.limit])
            for row in old { if let id = row[0] as? String { try Self.remove(id, db) } }
            try Self.logCurrent(db)
        }
    }

    /// Deletes one of the phone's own conversations, on every device. A session of another device is left alone: only the device
    /// that owns a session deletes it (decision 8 of sync step 4), and the other devices would ignore the delete.
    public func delete(id: String) {
        perform("delete a chat") { db in
            if let owner = try Self.owner(id, db), owner != NodeIdentity.nodeID(db) { return }
            try Self.remove(id, db)
            try Self.logCurrent(db)
        }
    }

    private func read<T>(_ what: String, _ fallback: T, _ body: (Database.Connection) throws -> T) -> T {
        do { return try database.read(body) } catch {
            NSLog("ironpet: cannot \(what): \(error.localizedDescription)")
            return fallback
        }
    }

    private func perform(_ what: String, _ body: (Database.Connection) throws -> Void) {
        do { try database.write(body) } catch { NSLog("ironpet: cannot \(what): \(error.localizedDescription)") }
    }

    /// The conversations in the order they were saved: with `own`, only the phone's; with `id`, only that one.
    static func conversations(_ db: Database.Connection, own: Bool, id: String? = nil) throws -> [StoredConversation] {
        var conditions: [String] = [], args: [Database.Value] = []
        if own {
            conditions.append("(owner IS NULL OR owner = ?)")
            args.append(NodeIdentity.nodeID(db))
        }
        if let id {
            conditions.append("id = ?")
            args.append(id)
        }
        let condition = conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
        var messages: [String: [StoredChatMessage]] = [:]
        for row in try db.rows("""
            SELECT conversation, id, role, text, image, run FROM standalone_messages
            WHERE conversation IN (SELECT id FROM standalone_conversations \(condition)) ORDER BY conversation, position
            """, args) {
            guard let conversation = row[0] as? String, let id = row[1] as? String,
                  let role = (row[2] as? String).flatMap(StoredChatMessage.Role.init(rawValue:)), let text = row[3] as? String else { continue }
            messages[conversation, default: []].append(StoredChatMessage(id: id, role: role, text: text,
                                                                         image: (row[4] as? String).flatMap(SyncedImage.init(reference:)),
                                                                         run: (row[5] as? String).flatMap(ToolRun.init(json:))))
        }
        var photoCounts: [String: Int] = [:]
        for row in try db.rows("""
            SELECT message, COUNT(*) FROM standalone_photos
            WHERE conversation IN (SELECT id FROM standalone_conversations \(condition)) GROUP BY message
            """, args) {
            if let message = row[0] as? String, let count = row[1] as? Int64 { photoCounts[message] = Int(count) }
        }
        for key in messages.keys {
            for index in messages[key]!.indices { messages[key]![index].photoCount = photoCounts[messages[key]![index].id] ?? 0 }
        }
        return try db.rows("SELECT id, updated, owner, title FROM standalone_conversations \(condition) ORDER BY saved", args).compactMap { row in
            guard let id = row[0] as? String, let updated = row[1] as? Double else { return nil }
            return StoredConversation(id: id, updated: Date(timeIntervalSince1970: updated), messages: messages[id] ?? [],
                                      owner: row[2] as? String, syncedTitle: row[3] as? String)
        }
    }

    /// The owner of a stored conversation. Nil when there is no such conversation.
    private static func owner(_ id: String, _ db: Database.Connection) throws -> String? {
        try db.rows("SELECT owner FROM standalone_conversations WHERE id = ?", [id]).first?.first as? String
    }

    /// Stores the conversation as the phone's newest one and logs what changed.
    static func write(_ conversation: StoredConversation, _ db: Database.Connection) throws {
        let saved = (try db.rows("SELECT COALESCE(MAX(saved), 0) + 1 FROM standalone_conversations").first?.first as? Int64) ?? 1
        let node = NodeIdentity.nodeID(db)
        try db.execute("""
            INSERT INTO standalone_conversations(id, updated, saved, owner) VALUES(?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET updated = excluded.updated, saved = excluded.saved
            """, [conversation.id, conversation.updated.timeIntervalSince1970, saved, node])
        try db.execute("DELETE FROM standalone_messages WHERE conversation = ?", [conversation.id])
        for (position, message) in conversation.messages.enumerated() {
            try db.execute("INSERT INTO standalone_messages(conversation, position, id, role, text, run) VALUES(?, ?, ?, ?, ?, ?)",
                           [conversation.id, position, message.id, message.role.rawValue, message.text, message.run?.json])
            // A photo never changes once attached, so a line that is saved again keeps the rows it has.
            for (index, photo) in message.photos.enumerated() {
                try db.execute("INSERT OR IGNORE INTO standalone_photos(conversation, message, position, media_type, data) VALUES(?, ?, ?, ?, ?)",
                               [conversation.id, message.id, index, photo.mediaType, photo.data.base64EncodedString()])
            }
        }
        try SyncLog.log(db, snapshot(conversation, owner: node), agent: .default)
    }

    private static func remove(_ id: String, _ db: Database.Connection) throws {
        guard try StandaloneDatabase.exists(db, "standalone_conversations", id) else { return }
        try db.execute("DELETE FROM standalone_messages WHERE conversation = ?", [id])
        try db.execute("DELETE FROM standalone_photos WHERE conversation = ?", [id])
        try db.execute("DELETE FROM standalone_conversations WHERE id = ?", [id])
        try SyncLog.logDelete(db, SyncLog.chatThread, id, agent: .default)
    }

    /// Logs the phone's open conversation, its last own one, as its current session (`SyncLog.chatCurrent`).
    static func logCurrent(_ db: Database.Connection) throws {
        let current = try db.rows("""
            SELECT id FROM standalone_conversations WHERE owner IS NULL OR owner = ? ORDER BY saved DESC LIMIT 1
            """, [NodeIdentity.nodeID(db)]).first?.first as? String
        try SyncLog.logCurrent(db, agent: AgentID.default.rawValue, session: current)
    }

    /// The fields the Mac logs for a thread that the phone has: its title, its agent and its owner. `updated` changes on every save
    /// and is not logged.
    static func snapshot(_ conversation: StoredConversation, owner: String? = nil) -> SyncLog.Snapshot {
        let entries = conversation.messages.compactMap { message -> (field: String, entry: String, value: String)? in
            guard message.role != .assistant || !message.text.isEmpty else { return nil }
            return ("items", message.id, item(message))
        }
        var fields: [(String, Database.Value)] = [("title", conversation.title), ("agent_id", AgentID.default.rawValue)]
        if let owner { fields.append(("owner", owner)) }
        return SyncLog.Snapshot(type: SyncLog.chatThread, id: conversation.id, fields: fields, entries: entries)
    }

    /// A line as the Mac encodes a chat item: `{"id": …, "kind": {"user": {"_0": text}}}`, keys sorted. A tool line is a `tool` item.
    static func item(_ message: StoredChatMessage) -> String {
        var object: [String: Any] = ["id": message.id, "kind": [message.role.rawValue: ["_0": message.text]]]
        if message.role == .tool, let run = message.run?.object { object["run"] = run }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return "null" }
        return String(data: data, encoding: .utf8) ?? "null"
    }
}
