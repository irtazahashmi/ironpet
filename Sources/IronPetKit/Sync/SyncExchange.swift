import Foundation

/// What a node holds of every node's change log: the highest sequence it has of each node id. A node it has nothing of is missing, which
/// counts as 0.
public typealias SyncVector = [String: Int64]

/// A part of the change log that two nodes exchange with a vector of its own. `records` is everything but chats; `chats` is the chat
/// sessions, each device's current session and each device's name (sync step 4). Chats got their own vector because the `records`
/// vector had already counted past the chat rows logged before step 4, so in one vector that history would never be sent.
public enum SyncStream: String, Codable, Sendable, CaseIterable {
    case records
    case chats
}

/// One page of changes the asking node lacks, from `POST /v1/sync/changes`.
public struct SyncPage: Codable, Equatable, Sendable {
    /// In log order per node: nodes by id, each node's changes by sequence.
    public var changes: [Change]
    /// The vector to ask with next: the request's vector raised to the last change of each node on this page. It is the asker's own
    /// vector once it has kept every change of the page.
    public var vector: SyncVector
    /// More changes wait past this page.
    public var more: Bool
    /// What the answering node holds now. The asker sends it the changes it lacks against this vector.
    public var have: SyncVector
    /// The answering node's id, so a device paired before node ids were exchanged learns its peer's. A Mac before sync step 3 sends none.
    public var node: String?
    /// The stream the page is of. A node before sync step 4 sends none and answers every request with `records`, so an asker that
    /// asked for `chats` and gets no stream back skips the chats with that peer.
    public var stream: SyncStream?
    /// True when the answering Mac holds no token for the asking Mac that it can read now (sync step 4, decision 4): it never got
    /// one, lost it, or the Keychain needs the user there. The asking Mac then gives it a new one. Sent only on `chats` pages; nil
    /// otherwise, and from a node before this step.
    public var peerTokenMissing: Bool?

    public init(changes: [Change], vector: SyncVector, more: Bool, have: SyncVector, node: String? = nil, stream: SyncStream? = nil,
                peerTokenMissing: Bool? = nil) {
        self.changes = changes
        self.vector = vector
        self.more = more
        self.have = have
        self.node = node
        self.stream = stream
        self.peerTokenMissing = peerTokenMissing
    }

    private enum CodingKeys: String, CodingKey {
        case changes, vector, more, have, node, stream
        case peerTokenMissing = "peer_token_missing"
    }
}

/// A batch of changes for `POST /v1/sync/push`: every change the sender has past `since` for the nodes in it, up to the batch's last one
/// per node. `since` is the receiver's `have` the sender read, so the receiver refuses a batch that would leave a gap in its log.
public struct SyncPush: Codable, Equatable, Sendable {
    public var since: SyncVector
    public var changes: [Change]
    /// The stream of `since` and of every change. Nil is `records`, as a node before sync step 4 sends it.
    public var stream: SyncStream?

    public init(since: SyncVector, changes: [Change], stream: SyncStream? = nil) {
        self.since = since
        self.changes = changes
        self.stream = stream
    }
}

/// What `POST /v1/sync/push` answers: how many changes the receiver took and what it holds now.
public struct SyncPushResult: Codable, Equatable, Sendable {
    public var accepted: Int
    public var have: SyncVector

    public init(accepted: Int, have: SyncVector) {
        self.accepted = accepted
        self.have = have
    }
}

/// The wire exchange of the change log between two nodes. Each side tells the other what it has as a `SyncVector`, and gets back the
/// changes it lacks, in pages. The Mac (`SyncAPI`) and the standalone iPhone read their own `sync_changes` through the same functions.
///
/// Each `SyncStream` has its own vector and pages: a vector counts only the rows of its stream. Meetings and screen text are not
/// exchanged yet (sync step 7). Their rows are left out of every page and vector, so a vector only counts what can be sent and two
/// nodes that have exchanged everything hold the same vectors.
package enum SyncExchange {
    /// The record types whose changes are not exchanged yet.
    package static let unsentTypes: Set<String> = [SyncLog.meeting, SyncLog.screen]
    /// The record types of the `chats` stream. Every other type that is sent is in `records`.
    package static let chatTypes: Set<String> = [SyncLog.chatThread, SyncLog.chatCurrent, SyncLog.device]

    /// The stream a record type is sent in. Nil for a type that is not exchanged.
    package static func stream(of type: String) -> SyncStream? {
        if unsentTypes.contains(type) { return nil }
        return chatTypes.contains(type) ? .chats : .records
    }

    /// The most changes one page or one push carries.
    package static let maxChanges = 1000
    /// The changes a page carries when the request names no limit.
    package static let defaultLimit = 200
    /// A page stops adding changes once their JSON passes this size, so a push of a page stays under the remote API's 1 MiB body limit.
    /// A page always carries at least one change, so a single larger change still goes, alone.
    package static let maxPageBytes = 512 << 10
    /// The most nodes a vector may name. Step 2 has two; the cap only keeps a request from building a huge query.
    package static let maxNodes = 64

    /// The SQL condition on `record_type` that keeps a stream's rows, and its arguments.
    private static func filter(_ stream: SyncStream) -> (sql: String, args: [Database.Value]) {
        switch stream {
        case .records:
            let types = (unsentTypes.union(chatTypes)).sorted()
            return ("record_type NOT IN (\(types.map { _ in "?" }.joined(separator: ", ")))", types)
        case .chats:
            let types = chatTypes.sorted()
            return ("record_type IN (\(types.map { _ in "?" }.joined(separator: ", ")))", types)
        }
    }

    // MARK: Reading

    /// This node's vector of `stream`: the highest sequence of each node in `sync_changes`, over that stream's changes.
    package static func vector(_ db: Database.Connection, stream: SyncStream = .records) throws -> SyncVector {
        let filter = filter(stream)
        var vector: SyncVector = [:]
        for node in try nodes(db) {
            // Read from the node's newest row back, on the (node_id, sequence) index, so the cost does not grow with the log.
            let row = try db.rows("""
                SELECT sequence FROM sync_changes WHERE node_id = ? AND \(filter.sql)
                ORDER BY sequence DESC LIMIT 1
                """, [node] + filter.args).first
            if let sequence = row?[0] as? Int64 { vector[node] = sequence }
        }
        return vector
    }

    /// The node ids in the log, in order. Each step is one seek on the (node_id, sequence) index.
    private static func nodes(_ db: Database.Connection) throws -> [String] {
        var nodes: [String] = []
        while let node = try db.rows("SELECT node_id FROM sync_changes WHERE node_id > ? ORDER BY node_id LIMIT 1",
                                     [nodes.last ?? ""]).first?.first as? String {
            nodes.append(node)
        }
        return nodes
    }

    /// The changes past `since`, up to `limit` and `maxBytes` of JSON, ordered by node id and then sequence. Every page is a prefix of
    /// each node's changes past `since`, so asking again with the page's `vector` neither repeats nor skips a change, wherever a request
    /// was cut off.
    package static func page(_ db: Database.Connection, since: SyncVector, stream: SyncStream = .records, limit: Int = defaultLimit,
                             maxBytes: Int = maxPageBytes) throws -> SyncPage {
        try check(since)
        let limit = min(max(limit, 1), maxChanges)
        let filter = filter(stream)
        // One query per node, each a seek on the (node_id, sequence) index past what the asker has, so a page costs what it returns and
        // not the size of the log.
        var rows: [[Database.Value]] = []
        for node in try nodes(db) where rows.count <= limit {
            rows += try db.rows("""
                SELECT \(SyncLog.changeColumns), sequence FROM sync_changes
                WHERE node_id = ? AND sequence > ? AND \(filter.sql)
                ORDER BY sequence LIMIT ?
                """, [node, since[node] ?? 0] + filter.args + [limit + 1 - rows.count])
        }
        let encoder = WireJSON.makeEncoder()
        var changes: [Change] = []
        var vector = since
        var bytes = 0
        var more = rows.count > limit
        for row in rows.prefix(limit) {
            guard let sequence = row[10] as? Int64, let node = row[8] as? String else { continue }
            // A row that does not read back is passed over, not asked for again: a page of only such rows must still move the vector.
            guard let change = try SyncLog.change(row, db: db) else {
                vector[node] = max(vector[node] ?? 0, sequence)
                continue
            }
            let size = (try? encoder.encode(change).count) ?? change.value.utf8.count
            if !changes.isEmpty && bytes + size > maxBytes {
                more = true
                break
            }
            bytes += size
            changes.append(change)
            vector[change.nodeID] = max(vector[change.nodeID] ?? 0, sequence)
        }
        return SyncPage(changes: changes, vector: vector, more: more, have: try self.vector(db, stream: stream), stream: stream)
    }

    // MARK: Checking

    /// Why a request was refused. The message names the change or the node.
    package struct Invalid: Error, Equatable, LocalizedError {
        package let message: String
        package init(_ message: String) { self.message = message }
        package var errorDescription: String? { message }
    }

    /// `node_` and at least one more character. A push and a vector use the same test, so a node a push kept is one a vector may name.
    package static func isNodeID(_ id: String) -> Bool {
        id.hasPrefix(NodeIdentity.prefix) && id.count > NodeIdentity.prefix.count
    }

    /// A vector names at most `maxNodes` nodes, by id, with sequences of 0 or more.
    package static func check(_ vector: SyncVector) throws {
        guard vector.count <= maxNodes else { throw Invalid("a vector names at most \(maxNodes) nodes") }
        for (node, sequence) in vector {
            guard isNodeID(node) else { throw Invalid("\(node) is not a node id") }
            guard sequence >= 0 else { throw Invalid("the sequence of \(node) is below 0") }
        }
    }

    /// Checks a batch a node received before it is applied: at most `maxChanges`, none from the receiving node itself (`own`), each of a
    /// type of the push's stream, each well formed, and each node's changes in sequence order past `since`. A change of `own` is refused
    /// because a sequence of this node's that it never wrote would block its next local change.
    package static func check(_ push: SyncPush, own: String) throws {
        try check(push.since)
        guard push.changes.count <= maxChanges else { throw Invalid("a push carries at most \(maxChanges) changes") }
        var last: [String: Int64] = [:]
        for change in push.changes {
            let node = change.nodeID
            guard node != own else { throw Invalid("\(change.id) is a change of this node") }
            guard isNodeID(node), let sequence = change.sequence else { throw Invalid("\(change.id) is not a change id") }
            guard change.version.node == node else { throw Invalid("\(change.id) has a version of another node") }
            guard let stream = stream(of: change.recordType) else { throw Invalid("\(change.recordType) changes are not exchanged yet") }
            guard stream == push.stream ?? .records else { throw Invalid("\(change.recordType) changes are in the \(stream.rawValue) stream") }
            guard !change.recordType.isEmpty, !change.recordID.isEmpty else { throw Invalid("\(change.id) names no record") }
            guard (try? JSONSerialization.jsonObject(with: Data(change.value.utf8), options: .fragmentsAllowed)) != nil else {
                throw Invalid("\(change.id) has a value that is not JSON")
            }
            switch change.op {
            case .set: guard !change.field.isEmpty, change.entry == nil else { throw Invalid("\(change.id) is a set without a field") }
            case .append: guard !change.field.isEmpty, change.entry?.isEmpty == false else { throw Invalid("\(change.id) is an append without an entry") }
            case .delete:
                guard change.field.isEmpty, change.entry == nil, change.value == "null" else { throw Invalid("\(change.id) is a delete with a field or a value") }
            }
            let floor = last[node] ?? push.since[node] ?? 0
            guard sequence > floor else { throw Invalid("\(change.id) is out of order") }
            last[node] = sequence
        }
    }

    /// Throws when keeping `push` would make the receiver's vector (`have`) name more than `maxNodes` nodes, which every later request
    /// would then be refused for.
    package static func checkNodes(_ push: SyncPush, have: SyncVector) throws {
        guard Set(have.keys).union(push.changes.map(\.nodeID)).count <= maxNodes else {
            throw Invalid("the batch would make this node's vector name more than \(maxNodes) nodes")
        }
    }

    /// The first node whose changes in `push` start past what the receiver has of it (`have`), so keeping them would leave a gap. The
    /// sender then asks for the receiver's vector again. Nil when the batch follows on.
    package static func gap(_ push: SyncPush, have: SyncVector) -> String? {
        Set(push.changes.map(\.nodeID)).sorted().first { (push.since[$0] ?? 0) > (have[$0] ?? 0) }
    }
}
