import Foundation

/// The version of one field: a hybrid logical clock value. `wallMs` is the wall clock in milliseconds when the change was made, `counter`
/// orders changes that share a millisecond (or that happen while the wall clock is behind the last version), and `node` is the install
/// that made it. Versions are totally ordered: wall time, then counter, then node id, so two installs never produce equal versions.
public struct FieldVersion: Hashable, Comparable, Codable, Sendable, CustomStringConvertible {
    public let wallMs: Int64
    public let counter: Int
    public let node: String

    public init(wallMs: Int64, counter: Int, node: String) {
        self.wallMs = wallMs
        self.counter = counter
        self.node = node
    }

    public static func < (a: FieldVersion, b: FieldVersion) -> Bool {
        if a.wallMs != b.wallMs { return a.wallMs < b.wallMs }
        if a.counter != b.counter { return a.counter < b.counter }
        return a.node < b.node
    }

    /// The stored form: 15 digits of wall time, 10 digits of counter and the node id, joined by dots. Two texts compare as strings
    /// the way their versions compare, so SQL can order them with `MAX()` and `ORDER BY`.
    public var description: String {
        String(repeating: "0", count: max(0, 15 - String(wallMs).count)) + String(wallMs) + "."
            + String(repeating: "0", count: max(0, 10 - String(counter).count)) + String(counter) + "." + node
    }

    /// Reads the stored form. Nil for any other text.
    public init?(_ text: String) {
        let parts = text.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 15, parts[1].count == 10, let wall = Int64(parts[0]), let counter = Int(parts[1]),
              !parts[2].isEmpty else { return nil }
        self.init(wallMs: wall, counter: counter, node: String(parts[2]))
    }

    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let version = FieldVersion(text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not a field version: \(text)"))
        }
        self = version
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

/// A hybrid logical clock for one node. Each `tick` returns a version above every version this clock returned or `receive`d before, even
/// when the wall clock goes backwards: then the wall time stays at the last version's and the counter grows.
public struct HybridClock: Equatable, Sendable {
    public let node: String
    public private(set) var last: FieldVersion?

    public init(node: String, last: FieldVersion? = nil) {
        self.node = node
        self.last = last
    }

    /// The version of a change made now. `wallMs` is the wall clock in milliseconds.
    public mutating func tick(wallMs: Int64) -> FieldVersion {
        let next: FieldVersion
        if let last, wallMs <= last.wallMs {
            next = FieldVersion(wallMs: last.wallMs, counter: last.counter + 1, node: node)
        } else {
            next = FieldVersion(wallMs: wallMs, counter: 0, node: node)
        }
        last = next
        return next
    }

    /// The version of a change made now that must order after `seen` too, such as a version another node wrote.
    public mutating func receive(_ seen: FieldVersion, wallMs: Int64) -> FieldVersion {
        let lastWall = last?.wallMs ?? Int64.min
        let wall = max(lastWall, seen.wallMs, wallMs)
        let counter: Int
        if wall == lastWall && wall == seen.wallMs {
            counter = max(last?.counter ?? 0, seen.counter) + 1
        } else if wall == lastWall {
            counter = (last?.counter ?? 0) + 1
        } else if wall == seen.wallMs {
            counter = seen.counter + 1
        } else {
            counter = 0
        }
        let next = FieldVersion(wallMs: wall, counter: counter, node: node)
        last = next
        return next
    }
}

/// One entry of the change log: a field of a record set to a value, an entry appended to a list field, or a record deleted.
public struct Change: Codable, Equatable, Sendable {
    public enum Op: String, Codable, Sendable {
        /// The field now has `value`.
        case set
        /// `value` is one more entry of the list `field`, under its own id `entry`. An entry id seen before replaces that entry.
        case append
        /// The record is gone. `field` is empty.
        case delete
    }

    /// `<node_id>:<sequence>`, unique across installs.
    public let id: String
    /// What kind of record changed, such as `inbox_item` or `memory_entity`.
    public let recordType: String
    public let recordID: String
    /// The field that changed. Empty for a delete.
    public let field: String
    public let op: Op
    /// The id of an appended entry. Nil for `set` and `delete`.
    public let entry: String?
    /// The new value as JSON text: the field's value for `set`, the entry for `append`, `null` for `delete`.
    public let value: String
    public let version: FieldVersion
    public let nodeID: String
    /// The agent that made the change. Nil when the user made it: a hand edit of a file, or an automation or dashboard change in the app.
    public let agentID: String?

    public init(id: String, recordType: String, recordID: String, field: String, op: Op, entry: String? = nil, value: String,
                version: FieldVersion, nodeID: String, agentID: String?) {
        self.id = id
        self.recordType = recordType
        self.recordID = recordID
        self.field = field
        self.op = op
        self.entry = entry
        self.value = value
        self.version = version
        self.nodeID = nodeID
        self.agentID = agentID
    }

    /// The change id for a node's `sequence`th change.
    public static func id(node: String, sequence: Int64) -> String { "\(node):\(sequence)" }

    /// The sequence of this change in its node's log, read from `id`. Nil when the id is not `<node_id>:<sequence>`.
    public var sequence: Int64? {
        let prefix = nodeID + ":"
        guard id.hasPrefix(prefix), let sequence = Int64(id.dropFirst(prefix.count)), sequence > 0,
              Change.id(node: nodeID, sequence: sequence) == id else { return nil }
        return sequence
    }

    /// The keys on the wire are snake case, as every other remote API body is.
    enum CodingKeys: String, CodingKey {
        case id, field, op, entry, value, version
        case recordType = "record_type"
        case recordID = "record_id"
        case nodeID = "node_id"
        case agentID = "agent_id"
    }

    /// `entry` and `agent_id` are written as `null` when they are nil, so the phone and the Mac read the same keys every time.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(recordType, forKey: .recordType)
        try container.encode(recordID, forKey: .recordID)
        try container.encode(field, forKey: .field)
        try container.encode(op, forKey: .op)
        try container.encode(entry, forKey: .entry)
        try container.encode(value, forKey: .value)
        try container.encode(version, forKey: .version)
        try container.encode(nodeID, forKey: .nodeID)
        try container.encode(agentID, forKey: .agentID)
    }
}
