import Foundation

/// The one Mac that runs the background jobs: the inbox scan, the inbox review, the memory digest, the journal and the writing style
/// learning. Every Mac that syncs knows the same answer, so two Macs never run the same job. Step 7 of sync gates meeting processing on
/// it too.
///
/// The host is a synced setting: the record `setting` / `job_host`, field `node`, holds a node id, and the later write wins (the
/// change log's field versions decide). Until a Mac records it, or when the recorded Mac is one this one does not know, the host is
/// the Mac with the lowest node id among the Macs this one knows, itself included.
///
/// `resolve` and `isHost` take plain values and are the whole of the rule. The database readers feed them.
public enum JobHost {
    /// The record the setting lives in.
    package static let recordID = "job_host"
    package static let field = "node"

    /// How long a recorded host that no known Mac matches still counts. A host's device record can arrive after its `job_host`
    /// record, so a fresh record of an unknown node is kept for this long before it is ignored.
    public static let unknownHostGrace: TimeInterval = 3600

    /// The node id of the job host: `recorded` when it names a Mac this one knows, otherwise the lowest of `macs`. Nil when both are
    /// empty. A recorded node that is not in `macs` (a Mac that was removed, or one this install never synced with) is ignored, so the
    /// jobs do not stop for a computer that cannot run them. The exception is a record made less than `unknownHostGrace` ago, which
    /// still wins because its Mac's device record may not have arrived yet. `recordedAt` is nil when the record carries no time, and
    /// the host is then ignored at once.
    public static func resolve(recorded: String?, recordedAt: Date? = nil, macs: [String], now: Date = Date()) -> String? {
        if let recorded, !recorded.isEmpty {
            if macs.contains(recorded) { return recorded }
            if let recordedAt, now.timeIntervalSince(recordedAt) < unknownHostGrace { return recorded }
        }
        return macs.min()
    }

    /// Whether `node` is the job host, by the rule of `resolve`.
    public static func isHost(_ node: String, recorded: String?, recordedAt: Date? = nil, macs: [String], now: Date = Date()) -> Bool {
        resolve(recorded: recorded, recordedAt: recordedAt, macs: macs, now: now) == node
    }

    /// Whether `recorded` names a host that `resolve` ignores: a node no known Mac matches, once its record is older than the grace.
    public static func isStale(recorded: String?, recordedAt: Date? = nil, macs: [String], now: Date = Date()) -> Bool {
        guard let recorded, !recorded.isEmpty else { return false }
        return resolve(recorded: recorded, recordedAt: recordedAt, macs: macs, now: now) != recorded
    }

    // MARK: Database

    /// The node id a Mac recorded as the job host. Nil when none did.
    package static func recorded(_ db: Database.Connection) throws -> String? {
        try recordedWithTime(db)?.node
    }

    /// The recorded host and when it was recorded, from the wall clock of the field's version. The time is nil for a version that
    /// does not parse.
    package static func recordedWithTime(_ db: Database.Connection) throws -> (node: String, at: Date?)? {
        let rows = try db.rows("SELECT value, version FROM sync_versions WHERE record_type = ? AND record_id = ? AND field = ?",
                               [SyncLog.setting, recordID, field])
        guard let json = rows.first?[0] as? String, let node = SyncLog.value(json) as? String else { return nil }
        let at = (rows.first?[1] as? String).flatMap(FieldVersion.init).map { Date(timeIntervalSince1970: Double($0.wallMs) / 1000) }
        return (node, at)
    }

    /// Records `node` as the job host, on this Mac's clock, so it wins over what every Mac recorded before. Logs nothing when the
    /// log already says so.
    package static func record(_ db: Database.Connection, node: String, now: Date = Date()) throws {
        guard !node.isEmpty, node.count <= SyncPeerStore.maxNodeIDLength else { return }
        try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.setting, id: recordID, fields: [(field, node)]), agent: nil, now: now)
    }

    /// The Macs `thisNode` knows: itself, the Macs it paired to or that paired to it, and the Macs that logged themselves as devices.
    package static func macs(_ database: Database, thisNode: String?) -> [String] {
        var nodes = Set(SyncPeerStore(database: database).all().filter { $0.kind == .mac }.map(\.nodeID))
        for device in (try? database.read { try SyncLog.devices($0) }) ?? [] where device.kind == .mac { nodes.insert(device.node) }
        if let thisNode { nodes.insert(thisNode) }
        return nodes.sorted()
    }

    /// The job host's node id as `database` has it now. Nil when this install has no node id and knows no Mac.
    package static func hostNode(_ database: Database, thisNode: String?) -> String? {
        let host = (try? database.read { try JobHost.recordedWithTime($0) }) ?? nil
        return resolve(recorded: host?.node, recordedAt: host?.at, macs: macs(database, thisNode: thisNode))
    }

    /// The recorded host when `resolve` ignores it, for the picker's note. Nil when the host is known or none was recorded.
    package static func staleHost(_ database: Database, thisNode: String?) -> String? {
        guard let host = (try? database.read { try JobHost.recordedWithTime($0) }) ?? nil,
              isStale(recorded: host.node, recordedAt: host.at, macs: macs(database, thisNode: thisNode)) else { return nil }
        return host.node
    }
}

extension SyncLog {
    /// A synced setting, by its name. The job host is `job_host`.
    package static let setting = "setting"
}
