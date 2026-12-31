import Foundation

/// What kind of device a peer is. A phone and a Windows desktop shell pair to a Mac or a Windows host; a Mac pairs to a phone or another Mac; a watch pairs through its iPhone.
public enum SyncPeerKind: String, Codable, Sendable, CaseIterable {
    case mac
    case phone
    case windows
    case watch
}

/// Which side of the pair runs the sync. The device that paired (scanned or pasted the link) connects out and runs the loop; the other
/// side only serves it. One connection per pair.
public enum SyncPeerDirection: String, Codable, Sendable, CaseIterable {
    /// This device connects to the peer, at `endpoint` with `pin`.
    case outbound
    /// The peer connects to this device with a token this device handed out.
    case inbound
}

/// Whether a peer answers, from this device's own view: reachable when the last sync with it, in either direction, succeeded within
/// `SyncPeer.reachableWindow`.
public enum SyncPeerState: Equatable, Sendable {
    case reachable
    /// `since` is the time of the last success, nil when the two never synced.
    case unreachable(since: Date?)
}

/// One device this device is paired with, as `sync_peers` keeps it. The list holds this device's direct peers only and does not sync.
public struct SyncPeerRecord: Equatable, Sendable {
    /// A sync that succeeded within this many seconds makes the peer reachable.
    public static let reachableWindow: TimeInterval = 120

    public var nodeID: String
    public var name: String
    public var kind: SyncPeerKind
    public var direction: SyncPeerDirection
    /// The id of the token that links the two: on the device that serves, its `remote_devices` row; on the one that connects, the id
    /// the server gave it at pairing.
    public var deviceID: String?
    /// Where an outbound peer listens, and the SHA-256 of its certificate. Nil for an inbound peer.
    public var endpoint: URL?
    public var pin: String?
    public var lastSuccess: Date?
    /// Set when a sync with the peer failed after the last success: the time of that success. Cleared by the next success.
    public var unreachableSince: Date?

    public init(nodeID: String, name: String, kind: SyncPeerKind, direction: SyncPeerDirection, deviceID: String? = nil, endpoint: URL? = nil,
                pin: String? = nil, lastSuccess: Date? = nil, unreachableSince: Date? = nil) {
        self.nodeID = nodeID
        self.name = name
        self.kind = kind
        self.direction = direction
        self.deviceID = deviceID
        self.endpoint = endpoint
        self.pin = pin
        self.lastSuccess = lastSuccess
        self.unreachableSince = unreachableSince
    }

    /// Reachable when the last success is under two minutes old; otherwise unreachable since that success (decision 5 of sync step 3).
    public func state(now: Date = Date()) -> SyncPeerState {
        if let lastSuccess, now.timeIntervalSince(lastSuccess) <= Self.reachableWindow { return .reachable }
        return .unreachable(since: lastSuccess)
    }
}

/// The peer registry: `sync_peers` in the Mac's `ironpet.db` and in the standalone phone's `standalone.db`, with the same migration on
/// both. The Mac records a phone when it allows the pairing and each time a sync route answers it; the phone records each Mac it
/// syncs with after every run. Thread safe through `Database`.
// @unchecked Sendable: `Database` serializes every write on its own queue, and nothing else here changes after init.
public final class SyncPeerStore: @unchecked Sendable {
    /// Numbered above the Mac's and the phone's highest when it was written (616). The Mac and the phone run the same one.
    package static let migrations: [Database.Migration] = [
        .init(620, "sync: the devices this one is paired with", sql: """
            CREATE TABLE sync_peers(node_id TEXT PRIMARY KEY, name TEXT NOT NULL, kind TEXT NOT NULL, direction TEXT NOT NULL, device_id TEXT,
                                    endpoint TEXT, pin TEXT, created REAL NOT NULL, last_success REAL, unreachable_since REAL) WITHOUT ROWID;
            CREATE INDEX sync_peers_by_device ON sync_peers(device_id);
            """),
    ]

    /// The longest node id a peer may report. This install's own are `node_` and 16 hex digits.
    public static let maxNodeIDLength = 64

    /// A node id another device sent: `node_` and then letters, digits or `_`, at most 64 characters in all.
    public static func isValidNodeID(_ value: String) -> Bool {
        guard value.hasPrefix(NodeIdentity.prefix), value.count > NodeIdentity.prefix.count, value.count <= maxNodeIDLength else { return false }
        return value.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "_" }
    }

    let database: Database

    package init(database: Database) { self.database = database }

    /// Every peer, oldest first. Empty when the database has no `sync_peers` table.
    public func all() -> [SyncPeerRecord] {
        let rows = (try? database.read { try $0.rows("SELECT \(Self.columns) FROM sync_peers ORDER BY created, node_id") }) ?? []
        return rows.compactMap(Self.record)
    }

    public func peer(nodeID: String) -> SyncPeerRecord? {
        let rows = (try? database.read { try $0.rows("SELECT \(Self.columns) FROM sync_peers WHERE node_id = ?", [nodeID]) }) ?? []
        return rows.first.flatMap(Self.record)
    }

    /// Adds the peer or changes its name, kind, direction, token id, endpoint and pin. The sync times stay. A row of the same token and
    /// direction under another node id goes: the device reinstalled and has a new node id.
    public func upsert(_ record: SyncPeerRecord, now: Date = Date()) throws {
        try database.write { try Self.upsert($0, record, now: now) }
    }

    /// A sync with the peer succeeded at `at`: adds or updates it as `upsert` does, sets its last success and clears unreachable.
    public func recordSuccess(_ record: SyncPeerRecord, at: Date) throws {
        try recordSuccess(record, at: at) { _ in true }
    }

    /// As `recordSuccess(_:at:)`, but only when `condition` holds, checked in the same write. The Mac passes "the device is still
    /// paired", so a sync that ends after Revoke records nothing.
    package func recordSuccess(_ record: SyncPeerRecord, at: Date, if condition: (Database.Connection) throws -> Bool) throws {
        try database.write { db in
            guard try condition(db) else { return }
            try Self.upsert(db, record, now: at)
            try db.execute("UPDATE sync_peers SET last_success = ?, unreachable_since = NULL WHERE node_id = ?", [at.timeIntervalSince1970, record.nodeID])
        }
    }

    /// A sync with the peer failed: adds or updates it as `upsert` does and, unless it is already unreachable, marks it unreachable
    /// since its last success. A peer that never synced keeps no time.
    public func recordFailure(_ record: SyncPeerRecord, at: Date) throws {
        try recordFailure(record, at: at) { _ in true }
    }

    /// As `recordFailure(_:at:)`, but only when `condition` holds, checked in the same write.
    package func recordFailure(_ record: SyncPeerRecord, at: Date, if condition: (Database.Connection) throws -> Bool) throws {
        try database.write { db in
            guard try condition(db) else { return }
            try Self.upsert(db, record, now: at)
            try db.execute("UPDATE sync_peers SET unreachable_since = COALESCE(unreachable_since, last_success) WHERE node_id = ?", [record.nodeID])
        }
    }

    @discardableResult
    public func remove(nodeID: String) -> Bool {
        let before = all().count
        try? database.write {
            try $0.execute("DELETE FROM sync_peers WHERE node_id = ?", [nodeID])
            try $0.execute("DELETE FROM sync_pairing_summaries WHERE node_id = ?", [nodeID])
        }
        return all().count < before
    }

    /// Drops the peers that use the token `deviceID`, as when the Mac revokes a device.
    package func remove(deviceID: String) {
        try? database.write {
            try $0.execute("DELETE FROM sync_pairing_summaries WHERE node_id IN (SELECT node_id FROM sync_peers WHERE device_id = ?)", [deviceID])
            try $0.execute("DELETE FROM sync_peers WHERE device_id = ?", [deviceID])
        }
    }

    private static let columns = "node_id, name, kind, direction, device_id, endpoint, pin, last_success, unreachable_since"

    private static func upsert(_ db: Database.Connection, _ record: SyncPeerRecord, now: Date) throws {
        if let device = record.deviceID {
            try db.execute("DELETE FROM sync_peers WHERE device_id = ? AND direction = ? AND node_id <> ?",
                           [device, record.direction.rawValue, record.nodeID])
        }
        try db.execute("""
            INSERT INTO sync_peers(node_id, name, kind, direction, device_id, endpoint, pin, created) VALUES(?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(node_id) DO UPDATE SET name = excluded.name, kind = excluded.kind, direction = excluded.direction,
                device_id = excluded.device_id, endpoint = excluded.endpoint, pin = excluded.pin
            """, [record.nodeID, record.name, record.kind.rawValue, record.direction.rawValue, record.deviceID, record.endpoint?.absoluteString,
                  record.pin, now.timeIntervalSince1970])
    }

    private static func record(_ row: [Database.Value]) -> SyncPeerRecord? {
        guard let node = row[0] as? String, let name = row[1] as? String, let kind = (row[2] as? String).flatMap(SyncPeerKind.init),
              let direction = (row[3] as? String).flatMap(SyncPeerDirection.init) else { return nil }
        let date = { (value: Database.Value) in (value as? Double).map { Date(timeIntervalSince1970: $0) } }
        return SyncPeerRecord(nodeID: node, name: name, kind: kind, direction: direction, deviceID: row[4] as? String,
                              endpoint: (row[5] as? String).flatMap(URL.init(string:)), pin: row[6] as? String,
                              lastSuccess: date(row[7]), unreachableSince: date(row[8]))
    }
}

extension SyncPeerState {
    /// The status line under a paired device: "Reachable", "Unreachable since today 09:12", "Unreachable since yesterday 18:40",
    /// "Unreachable since 4 Dec 14:32", or "Not synced yet" for a peer that never synced.
    public func label(now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
        switch self {
        case .reachable:
            return "Reachable"
        case .unreachable(since: nil):
            return "Not synced yet"
        case .unreachable(since: let since?):
            let time = DateFormatter()
            time.locale = locale
            time.calendar = calendar
            time.timeZone = calendar.timeZone
            time.dateStyle = .none
            time.timeStyle = .short
            let clock = time.string(from: since)
            if calendar.isDate(since, inSameDayAs: now) { return "Unreachable since today \(clock)" }
            if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(since, inSameDayAs: yesterday) {
                return "Unreachable since yesterday \(clock)"
            }
            let day = DateFormatter()
            day.locale = locale
            day.calendar = calendar
            day.timeZone = calendar.timeZone
            day.setLocalizedDateFormatFromTemplate(calendar.isDate(since, equalTo: now, toGranularity: .year) ? "MMMd" : "yMMMd")
            return "Unreachable since \(day.string(from: since)) \(clock)"
        }
    }
}
