import Foundation

/// What a node holds of every node's change log: the highest sequence it has of each node id. A node it has nothing of is missing, which
/// counts as 0.
public typealias SyncVector = [String: Int64]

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

    public init(changes: [Change], vector: SyncVector, more: Bool, have: SyncVector) {
        self.changes = changes
        self.vector = vector
        self.more = more
        self.have = have
    }
}

/// A batch of changes for `POST /v1/sync/push`: every change the sender has past `since` for the nodes in it, up to the batch's last one
/// per node. `since` is the receiver's `have` the sender read, so the receiver refuses a batch that would leave a gap in its log.
public struct SyncPush: Codable, Equatable, Sendable {
    public var since: SyncVector
    public var changes: [Change]

    public init(since: SyncVector, changes: [Change]) {
        self.since = since
        self.changes = changes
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
/// Chats, meetings and screen text are not exchanged yet (sync steps 4 and 7). Their rows are left out of pages and out of the vector,
/// so a vector only counts what can be sent and two nodes that have exchanged everything hold the same vector.
package enum SyncExchange {
    /// The record types whose changes are not exchanged yet.
    package static let unsentTypes: Set<String> = [SyncLog.chatThread, SyncLog.meeting, SyncLog.screen]

    /// The most changes one page or one push carries.
    package static let maxChanges = 1000
    /// The changes a page carries when the request names no limit.
    package static let defaultLimit = 200
    /// A page stops adding changes once their JSON passes this size, so a push of a page stays under the remote API's 1 MiB body limit.
    /// A page always carries at least one change, so a single larger change still goes, alone.
    package static let maxPageBytes = 512 << 10
    /// The most nodes a vector may name. Step 2 has two; the cap only keeps a request from building a huge query.
    package static let maxNodes = 64

    private static var unsentList: [String] { unsentTypes.sorted() }
    private static var unsentPlaceholders: String { unsentList.map { _ in "?" }.joined(separator: ", ") }

    // MARK: Reading

    /// This node's vector: the highest sequence of each node in `sync_changes`, over the changes that are exchanged.
    package static func vector(_ db: Database.Connection) throws -> SyncVector {
        var vector: SyncVector = [:]
        for node in try nodes(db) {
            // Read from the node's newest row back, on the (node_id, sequence) index, so the cost does not grow with the log.
            let row = try db.rows("""
                SELECT sequence FROM sync_changes WHERE node_id = ? AND record_type NOT IN (\(unsentPlaceholders))
                ORDER BY sequence DESC LIMIT 1
                """, [node] + unsentList).first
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
    package static func page(_ db: Database.Connection, since: SyncVector, limit: Int = defaultLimit, maxBytes: Int = maxPageBytes) throws -> SyncPage {
        try check(since)
        let limit = min(max(limit, 1), maxChanges)
        // One query per node, each a seek on the (node_id, sequence) index past what the asker has, so a page costs what it returns and
        // not the size of the log.
        var rows: [[Database.Value]] = []
        for node in try nodes(db) where rows.count <= limit {
            rows += try db.rows("""
                SELECT \(SyncLog.changeColumns), sequence FROM sync_changes
                WHERE node_id = ? AND sequence > ? AND record_type NOT IN (\(unsentPlaceholders))
                ORDER BY sequence LIMIT ?
                """, [node, since[node] ?? 0] + unsentList + [limit + 1 - rows.count])
        }
        let encoder = WireJSON.makeEncoder()
        var changes: [Change] = []
        var vector = since
        var bytes = 0
        var more = rows.count > limit
        for row in rows.prefix(limit) {
            guard let sequence = row[10] as? Int64, let node = row[8] as? String else { continue }
            // A row that does not read back is passed over, not asked for again: a page of only such rows must still move the vector.
            guard let change = SyncLog.change(row) else {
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
        return SyncPage(changes: changes, vector: vector, more: more, have: try self.vector(db))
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

    /// Checks a batch a node received before it is applied: at most `maxChanges`, none from the receiving node itself (`own`), none of a
    /// type that is not exchanged, each well formed, and each node's changes in sequence order past `since`. A change of `own` is refused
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
            guard !unsentTypes.contains(change.recordType) else { throw Invalid("\(change.recordType) changes are not exchanged yet") }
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

    // MARK: Keeping

    /// Keeps received changes in `sync_changes` under their own node and sequence, and nothing else: no store and no field version
    /// changes. A change already there is skipped. Returns how many were new.
    ///
    /// This is the stand-in until the merge engine (sync step 2a) applies received changes to the stores. It advances the vector, so the
    /// exchange can be tested end to end, and it is replaced, not extended.
    package static func keep(_ db: Database.Connection, _ changes: [Change], now: Date = Date()) throws -> Int {
        var added = 0
        for change in changes {
            guard let sequence = change.sequence else { continue }
            let known = try db.rows("SELECT 1 FROM sync_changes WHERE id = ? OR (node_id = ? AND sequence = ?)",
                                    [change.id, change.nodeID, sequence])
            guard known.isEmpty else { continue }
            try db.execute("""
                INSERT INTO sync_changes(id, node_id, sequence, record_type, record_id, field, op, entry, value, version, agent_id, at)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [change.id, change.nodeID, sequence, change.recordType, change.recordID, change.field, change.op.rawValue, change.entry,
                      change.value, change.version.description, change.agentID, now.timeIntervalSince1970])
            added += 1
        }
        return added
    }
}
