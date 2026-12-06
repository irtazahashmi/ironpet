import Foundation

/// A chat session as the session lists show it on any device: the Mac's threads and the phone's conversations, the device's own and
/// those synced from other devices (sync step 4).
public struct ChatSessionSummary: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    /// The node id of the device that runs the session. Only that device runs a turn in it.
    public var owner: String
    /// True when this device owns the session.
    public var isLocal: Bool
    public var updated: Date

    public init(id: String, title: String, owner: String, isLocal: Bool, updated: Date) {
        self.id = id
        self.title = title
        self.owner = owner
        self.isLocal = isLocal
        self.updated = updated
    }
}

/// The chat open on a device for one agent, from the device's `chat_current` record.
public struct CurrentChatSession: Codable, Equatable, Sendable {
    /// The device's node id.
    public var node: String
    /// The agent's id on that device. The phone has one agent, `agent_default`.
    public var agent: String
    /// The id of the open session.
    public var session: String

    public init(node: String, agent: String, session: String) {
        self.node = node
        self.agent = agent
        self.session = session
    }
}

/// A device that runs chat sessions, from its `device` record: the name and kind it gave itself. Other devices label its sessions with
/// them, also when it is not paired with them (a phone of another Mac, or a Mac paired only to another Mac).
public struct SyncedDevice: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case mac, phone
    }

    /// The device's node id.
    public var node: String
    public var name: String
    public var kind: Kind

    public init(node: String, name: String, kind: Kind) {
        self.node = node
        self.name = name
        self.kind = kind
    }
}

/// An image of a chat that stays on the device that made it, as other devices hold it: a reference to the device, the session and
/// the item, written `ironpet-image://<node>/<session>/<item>`. Sync never carries the file or a path another device could open; a
/// device fetches the image from its owner when it shows it (sync step 4b).
public struct SyncedImage: Codable, Equatable, Hashable, Sendable {
    public static let scheme = "ironpet-image"

    public var node: String
    public var session: String
    public var item: String

    public init(node: String, session: String, item: String) {
        self.node = node
        self.session = session
        self.item = item
    }

    private static let allowed: CharacterSet = {
        var set = CharacterSet.urlPathAllowed
        set.remove(charactersIn: "/?#%")
        return set
    }()

    /// The reference as text. Each part is percent-encoded, so a session id with a `/` stays one part.
    public var reference: String {
        [node, session, item].map { $0.addingPercentEncoding(withAllowedCharacters: Self.allowed) ?? $0 }
            .reduce("\(Self.scheme):/") { $0 + "/" + $1 }
    }

    /// Reads a reference written by `reference`. Nil for any other text, such as a file path.
    public init?(reference: String) {
        let prefix = "\(Self.scheme)://"
        guard reference.hasPrefix(prefix) else { return nil }
        let parts = reference.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.removingPercentEncoding }
        guard parts.count == 3, let node = parts[0], let session = parts[1], let item = parts[2],
              !node.isEmpty, !session.isEmpty, !item.isEmpty else { return nil }
        self.init(node: node, session: session, item: item)
    }
}

/// A chat session as the change log holds it after a merge, for the device that stores another device's session: the Mac writes it
/// into a thread file, the phone into its standalone tables. Both read it the same way, so they show the same messages.
package struct SyncedChat {
    package var id: String
    /// Each logged field as its JSON text.
    package var fields: [String: String]
    package var deleted: Bool
    /// The device that runs the session: its `owner` field, or the node of its first change for a session logged before sync step 4.
    package var owner: String?
    /// Each message as the JSON text of its latest append, in the order the messages were first logged. A reply appended again while
    /// it streamed (a log from before sync step 4) is one message with its latest text.
    package var items: [(entry: String, value: String)]
    /// The time of the session's latest change.
    package var updated: Date

    /// A field as a string. Nil when it is missing, `null` or not a string.
    package func text(_ field: String) -> String? {
        fields[field].map(SyncLog.value) as? String
    }
}

extension SyncLog {
    /// The merged state of a chat session. Nil when the log has nothing of it.
    package static func chat(_ db: Database.Connection, _ id: String) throws -> SyncedChat? {
        var fields: [String: String] = [:]
        var tombstone: FieldVersion?
        for row in try db.rows("SELECT field, value, version FROM sync_versions WHERE record_type = ? AND record_id = ?", [chatThread, id]) {
            guard let field = row[0] as? String, let value = row[1] as? String else { continue }
            if field.isEmpty { tombstone = (row[2] as? String).flatMap(FieldVersion.init) } else { fields[field] = value }
        }
        // Versions are zero-padded text, so the smallest string is the earliest version.
        let span = try db.rows("SELECT MIN(version), MAX(version) FROM sync_changes WHERE record_type = ? AND record_id = ?", [chatThread, id]).first
        guard let earliest = (span?[0] as? String), let latest = (span?[1] as? String).flatMap(FieldVersion.init) else { return nil }
        let first = try db.rows("SELECT node_id FROM sync_changes WHERE record_type = ? AND record_id = ? AND version = ? LIMIT 1",
                                [chatThread, id, earliest]).first?.first as? String
        let items = try db.rows("""
            SELECT c.entry, MIN(c.version) AS first, v.value FROM sync_changes c
            JOIN sync_versions v ON v.record_type = ? AND v.record_id = c.entry AND v.field = 'entry'
            WHERE c.record_type = ? AND c.record_id = ? AND c.op = 'append' AND c.entry IS NOT NULL
            GROUP BY c.entry ORDER BY first
            """, ["\(chatThread).items", chatThread, id]).compactMap { row -> (entry: String, value: String)? in
                guard let entry = row[0] as? String, let value = row[2] as? String else { return nil }
                return (entry, value)
            }
        var chat = SyncedChat(id: id, fields: fields, deleted: tombstone != nil, owner: nil, items: items,
                              updated: Date(timeIntervalSince1970: Double(latest.wallMs) / 1000))
        chat.owner = chat.text("owner") ?? first
        return chat
    }

    /// Logs that the chat of `agent` on this device shows `session` now, or nothing (nil). Logs nothing when it already says so, and
    /// nothing for an empty chat of an agent that never had one open, so a new device's log starts empty.
    package static func logCurrent(_ db: Database.Connection, agent: String, session: String?, now: Date = Date()) throws {
        guard let node = NodeIdentity.nodeID(db) else { return }
        if session == nil, try version(db, chatCurrent, node, agent) == nil { return }
        try log(db, Snapshot(type: chatCurrent, id: node, fields: [(agent, session)]), agent: nil, now: now)
    }

    /// Logs this device's name and kind (`device`), so other devices name its sessions. Logs nothing when the record already says so.
    package static func logDevice(_ db: Database.Connection, name: String, kind: SyncedDevice.Kind, now: Date = Date()) throws {
        guard let node = NodeIdentity.nodeID(db) else { return }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        try log(db, Snapshot(type: device, id: node, fields: [("name", String(name.prefix(60))), ("kind", kind.rawValue)]), agent: nil, now: now)
    }

    /// Each device's name and kind, as the devices logged them. As for `currentSessions`, only a field a device logged under its own
    /// node counts, and a record without a name or with a kind this version does not know is left out.
    package static func devices(_ db: Database.Connection) throws -> [SyncedDevice] {
        let rows = try db.rows("""
            SELECT v.record_id, v.field, v.value FROM sync_versions v
            WHERE v.record_type = ? AND v.field IN ('name', 'kind') AND EXISTS (
                SELECT 1 FROM sync_changes c WHERE c.record_type = v.record_type AND c.record_id = v.record_id AND c.field = v.field
                AND c.version = v.version AND c.node_id = v.record_id)
            ORDER BY v.record_id
            """, [device])
        var fields: [String: [String: String]] = [:]
        for row in rows {
            guard let node = row[0] as? String, let field = row[1] as? String, let text = (row[2] as? String).map(value) as? String
            else { continue }
            fields[node, default: [:]][field] = text
        }
        return fields.sorted { $0.key < $1.key }.compactMap { node, fields in
            guard let name = fields["name"], !name.isEmpty, let kind = fields["kind"].flatMap(SyncedDevice.Kind.init(rawValue:)) else { return nil }
            return SyncedDevice(node: node, name: name, kind: kind)
        }
    }

    /// The chat open on each device for each agent, as the devices logged it. A device whose record names another device's node is
    /// skipped: only a device itself says what it shows.
    package static func currentSessions(_ db: Database.Connection) throws -> [CurrentChatSession] {
        let rows = try db.rows("""
            SELECT v.record_id, v.field, v.value FROM sync_versions v
            WHERE v.record_type = ? AND v.field <> '' AND EXISTS (
                SELECT 1 FROM sync_changes c WHERE c.record_type = v.record_type AND c.record_id = v.record_id AND c.field = v.field
                AND c.version = v.version AND c.node_id = v.record_id)
            ORDER BY v.record_id, v.field
            """, [chatCurrent])
        return rows.compactMap { row in
            guard let node = row[0] as? String, let agent = row[1] as? String, let session = (row[2] as? String).map(value) as? String
            else { return nil }
            return CurrentChatSession(node: node, agent: agent, session: session)
        }
    }
}
