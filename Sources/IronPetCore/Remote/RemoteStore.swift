#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import IronPetKit

/// A paired device. The token is never stored, only its SHA-256.
package struct RemoteDevice: Equatable, Identifiable {
    package init(
        id: String,
        name: String,
        created: Date,
        lastSeen: Date? = nil,
        origin: String? = nil,
        publicKey: String? = nil,
        scopes: Set<String> = [],
        nodeID: String? = nil,
        kind: SyncPeerKind = .phone,
        localPairing: Bool = false
    ) {
        self.id = id
        self.name = name
        self.created = created
        self.lastSeen = lastSeen
        self.origin = origin
        self.publicKey = publicKey
        self.scopes = scopes
        self.nodeID = nodeID
        self.kind = kind
        self.localPairing = localPairing
    }

    package let id: String
    package var name: String
    package var created: Date
    package var lastSeen: Date?
    /// The `X-Forwarded-For` value of the last request, as the client sent it. Shown to the user, never trusted.
    package var origin: String?
    /// The device's own public key (base64), when it sent one at pairing. Kept for a later push step; nothing uses it yet.
    package var publicKey: String?
    /// What the user allowed this device beyond the basics, set on the Mac only. See `RemoteScope`.
    package var scopes: Set<String> = []
    /// The device's node id, from pairing or, for a device paired before sync step 3, from its first sync.
    package var nodeID: String?
    /// A phone, or (from sync step 3) another Mac.
    package var kind: SyncPeerKind = .phone
    /// The pairing request reached the host directly on its loopback listener, with no forwarded origin, so the device was on this machine when
    /// it paired. A device the user approved over the network, or through a TLS front, never has this. See `RemoteDesktopHost.isLocalDesktop`.
    package var localPairing = false

    package func has(_ scope: String) -> Bool { scopes.contains(scope) }
}

/// Extra access a device gets only when the user grants it on the Mac (Settings → Devices). Every scope is off for a new device.
package enum RemoteScope {
    /// Redacted screen capture text: the `/v1/screen/*` routes.
    package static let screen = "screen"
    /// Run commands and change files on the Mac the device is. Only a device of kind `.mac` can hold it. See `RemoteMacControl`.
    package static let control = "control"
    /// Full control: the desktop-only routes, for a desktop app on another computer. Only kind `.windows`. The user sets it on the
    /// server's own computer, and `RemoteDesktopHost.isLocalDesktop` reads it from the store on every request.
    package static let desktop = "desktop"
}

/// One row of the access log.
package struct RemoteAccessRow: Equatable {
    package init(at: Date, deviceID: String? = nil, method: String, route: String, status: Int, bytes: Int, durationMs: Int) {
        self.at = at
        self.deviceID = deviceID
        self.method = method
        self.route = route
        self.status = status
        self.bytes = bytes
        self.durationMs = durationMs
    }

    package var at: Date
    package var deviceID: String?
    package var method: String
    /// The route template (`/v1/tasks/:id`), never the concrete path or the query.
    package var route: String
    package var status: Int
    package var bytes: Int
    package var durationMs: Int
}

package enum RemoteHash {
    package static func hex(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    package static func hex(_ text: String) -> String { hex(Data(text.utf8)) }

    /// Compares without stopping at the first difference.
    package static func equal(_ a: String, _ b: String) -> Bool {
        let (x, y) = (Array(a.utf8), Array(b.utf8))
        guard x.count == y.count else { return false }
        var difference: UInt8 = 0
        for index in x.indices { difference |= x[index] ^ y[index] }
        return difference == 0
    }

    /// `count` random bytes as unpadded base64url.
    package static func random(_ count: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        #if canImport(Security)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "no random bytes")
        #else
        var generator = SystemRandomNumberGenerator()
        for index in bytes.indices { bytes[index] = UInt8.random(in: .min ... .max, using: &generator) }
        #endif
        return Data(bytes).base64URL
    }
}

extension Data {
    package var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// The remote API's tables in `ironpet.db`: devices, pairing codes and the access log. Thread safe through `Database`.
package final class RemoteStore: @unchecked Sendable {
    /// The access log is kept this long.
    package static let logRetention: TimeInterval = 30 * 86_400

    package static let migrations: [Database.Migration] = [
        .init(540, "remote: devices", sql: """
            CREATE TABLE remote_devices(id TEXT PRIMARY KEY, name TEXT NOT NULL, token_hash TEXT NOT NULL, created REAL NOT NULL,
                                        last_seen REAL, origin TEXT, public_key TEXT) WITHOUT ROWID;
            """),
        .init(541, "remote: pairing codes", sql: """
            CREATE TABLE remote_pairing(id TEXT PRIMARY KEY, code_hash TEXT NOT NULL, created REAL NOT NULL, expires REAL NOT NULL, used REAL) WITHOUT ROWID;
            CREATE INDEX remote_pairing_by_hash ON remote_pairing(code_hash);
            """),
        .init(542, "remote: access log", sql: """
            CREATE TABLE remote_access_log(id INTEGER PRIMARY KEY AUTOINCREMENT, at REAL NOT NULL, device_id TEXT, method TEXT NOT NULL,
                                           route TEXT NOT NULL, status INTEGER NOT NULL, bytes INTEGER NOT NULL, duration_ms INTEGER NOT NULL);
            CREATE INDEX remote_access_log_by_time ON remote_access_log(at);
            """),
        .init(543, "remote: device scopes", sql: """
            ALTER TABLE remote_devices ADD COLUMN scopes TEXT NOT NULL DEFAULT '';
            """),
        .init(621, "remote: device node ids and kinds", sql: """
            ALTER TABLE remote_devices ADD COLUMN node_id TEXT;
            ALTER TABLE remote_devices ADD COLUMN kind TEXT NOT NULL DEFAULT 'phone';
            """),
        .init(634, "remote: where the Mac holding a token this Mac gave it confirmed it reaches this Mac", sql: """
            ALTER TABLE remote_devices ADD COLUMN confirmed_endpoint TEXT;
            """),
        .init(645, "remote: whether a device paired from this machine's loopback", sql: """
            ALTER TABLE remote_devices ADD COLUMN local_pairing INTEGER NOT NULL DEFAULT 0;
            """),
        RemoteToolLog.migration,
        RemoteToolLog.shellMigration,
    ]

    package let database: Database
    /// The devices this Mac syncs with (`sync_peers`), in the same database.
    package let peers: SyncPeerStore

    package init(database: Database) {
        self.database = database
        peers = SyncPeerStore(database: database)
    }

    /// This Mac's node id. Nil when the database has no `node_identity` table, as in a test that opens only these migrations.
    package var nodeID: String? { NodeIdentity.nodeID(in: database) }

    // MARK: Devices

    /// For a token this Mac gave another Mac (sync step 4): the address and pin that Mac confirmed it holds the token with, as
    /// `PeerTokenIssuer.key` writes them. Nil until it confirmed.
    package func confirmedEndpoint(device id: String) -> String? {
        (try? database.read { try $0.rows("SELECT confirmed_endpoint FROM remote_devices WHERE id = ?", [id]) })?.first?.first as? String
    }

    package func setConfirmedEndpoint(_ endpoint: String?, device id: String) throws {
        try database.write { try $0.execute("UPDATE remote_devices SET confirmed_endpoint = ? WHERE id = ?", [endpoint, id]) }
    }

    package func devices() -> [RemoteDevice] {
        let rows = (try? database.read { try $0.rows("SELECT \(Self.deviceColumns) FROM remote_devices ORDER BY created, id") }) ?? []
        return rows.compactMap(Self.device)
    }

    /// The names and kinds the devices logged for themselves (`SyncLog.device`), which the Devices page shows in place of the name
    /// given at pairing.
    package func syncedDevices() -> [SyncedDevice] {
        (try? database.read { try SyncLog.devices($0) }) ?? []
    }

    /// The device whose token hashes to `hash`. Every row is compared, so the time does not tell how much of a hash matched.
    /// The device that holds the token with `hash`, nil when none does. Throws when the table cannot be read, so the caller does not
    /// take a failed read for a revoked token: a device that syncs forgets this Mac on a 401.
    package func device(tokenHash hash: String) throws -> RemoteDevice? {
        let rows = try database.read { try $0.rows("SELECT \(Self.deviceColumns), token_hash FROM remote_devices") }
        var found: RemoteDevice?
        for row in rows {
            if let stored = row[10] as? String, RemoteHash.equal(stored, hash) { found = Self.device(row) }
        }
        return found
    }

    package func add(_ device: RemoteDevice, tokenHash: String) throws {
        try database.write {
            try $0.execute("INSERT INTO remote_devices(id, name, token_hash, created, last_seen, origin, public_key, node_id, kind, local_pairing, scopes) VALUES(?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?)",
                           [device.id, device.name, tokenHash, device.created.timeIntervalSince1970, device.origin, device.publicKey, device.nodeID,
                            device.kind.rawValue, device.localPairing ? 1 : 0, device.scopes.sorted().joined(separator: ",")])
        }
    }

    /// Records the node id a device reported. Returns false when the device is gone.
    @discardableResult
    package func setNodeID(_ nodeID: String, device id: String) -> Bool {
        (try? database.write { db -> Bool in
            try db.execute("UPDATE remote_devices SET node_id = ? WHERE id = ?", [nodeID, id])
            return !(try db.rows("SELECT 1 FROM remote_devices WHERE id = ?", [id])).isEmpty
        }) ?? false
    }

    package func touch(_ id: String, at: Date, origin: String?) {
        try? database.write { try $0.execute("UPDATE remote_devices SET last_seen = ?, origin = ? WHERE id = ?", [at.timeIntervalSince1970, origin, id]) }
    }

    @discardableResult
    package func remove(_ id: String) -> Bool {
        let before = devices().count
        try? database.write { try $0.execute("DELETE FROM remote_devices WHERE id = ?", [id]) }
        return devices().count < before
    }

    package func removeAll() { try? database.write { try $0.execute("DELETE FROM remote_devices") } }

    private static let deviceColumns = "id, name, created, last_seen, origin, public_key, scopes, node_id, kind, local_pairing"

    private static func device(_ row: [Database.Value]) -> RemoteDevice? {
        guard let id = row[0] as? String, let name = row[1] as? String, let created = row[2] as? Double else { return nil }
        return RemoteDevice(id: id, name: name, created: Date(timeIntervalSince1970: created),
                            lastSeen: (row[3] as? Double).map { Date(timeIntervalSince1970: $0) }, origin: row[4] as? String, publicKey: row[5] as? String,
                            scopes: Set((row[6] as? String ?? "").split(separator: ",").map(String.init)), nodeID: row[7] as? String,
                            kind: (row[8] as? String).flatMap(SyncPeerKind.init) ?? .phone,
                            localPairing: (row[9] as? Int64).map { $0 != 0 } ?? false)
    }

    /// Grants or takes back one scope of a device. Returns false when the device is gone.
    @discardableResult
    package func setScope(_ scope: String, granted: Bool, device id: String) -> Bool {
        guard let current = devices().first(where: { $0.id == id }) else { return false }
        var scopes = current.scopes
        if granted { scopes.insert(scope) } else { scopes.remove(scope) }
        try? database.write { try $0.execute("UPDATE remote_devices SET scopes = ? WHERE id = ?", [scopes.sorted().joined(separator: ","), id]) }
        return true
    }

    // MARK: Pairing codes

    package func addCode(hash: String, now: Date, ttl: TimeInterval) {
        try? database.write {
            try $0.execute("INSERT INTO remote_pairing(id, code_hash, created, expires, used) VALUES(?, ?, ?, ?, NULL)",
                           [UUID().uuidString, hash, now.timeIntervalSince1970, now.addingTimeInterval(ttl).timeIntervalSince1970])
        }
    }

    /// Marks the code used when it is known, unused and not expired. A code works once.
    package func consumeCode(hash: String, now: Date) -> Bool {
        let at = now.timeIntervalSince1970
        var consumed = false
        try? database.write { db in
            let rows = try db.rows("SELECT id FROM remote_pairing WHERE code_hash = ? AND used IS NULL AND expires > ?", [hash, at])
            guard let id = rows.first?[0] as? String else { return }
            try db.execute("UPDATE remote_pairing SET used = ? WHERE id = ?", [at, id])
            consumed = true
        }
        return consumed
    }

    /// Drops every code that is still unused, so a QR code on screen stops working.
    package func closeCodes() { try? database.write { try $0.execute("DELETE FROM remote_pairing WHERE used IS NULL") } }

    package func pruneCodes(now: Date) {
        try? database.write { try $0.execute("DELETE FROM remote_pairing WHERE expires < ?", [now.addingTimeInterval(-86_400).timeIntervalSince1970]) }
    }

    // MARK: Access log

    package func log(_ row: RemoteAccessRow) {
        do {
            try database.write {
                try $0.execute("INSERT INTO remote_access_log(at, device_id, method, route, status, bytes, duration_ms) VALUES(?, ?, ?, ?, ?, ?, ?)",
                               [row.at.timeIntervalSince1970, row.deviceID, row.method, row.route, row.status, row.bytes, row.durationMs])
            }
        } catch { NSLog("ironpet: remote access log write failed: \(error.localizedDescription)") }
    }

    package func accessLog(limit: Int = 200) -> [RemoteAccessRow] {
        let rows = (try? database.read {
            try $0.rows("SELECT at, device_id, method, route, status, bytes, duration_ms FROM remote_access_log ORDER BY id DESC LIMIT ?", [limit])
        }) ?? []
        return rows.compactMap { row in
            guard let at = row[0] as? Double, let method = row[2] as? String, let route = row[3] as? String, let status = row[4] as? Int64,
                  let bytes = row[5] as? Int64, let ms = row[6] as? Int64 else { return nil }
            return RemoteAccessRow(at: Date(timeIntervalSince1970: at), deviceID: row[1] as? String, method: method, route: route,
                                   status: Int(status), bytes: Int(bytes), durationMs: Int(ms))
        }
    }

    /// How many successful `GET`s on routes under `prefix` the device made since `since`. The rows hold the route template, never a query.
    package func reads(device id: String, routePrefix prefix: String, since: Date) -> Int {
        let rows = (try? database.read {
            try $0.rows("SELECT COUNT(*) FROM remote_access_log WHERE device_id = ? AND method = 'GET' AND status >= 200 AND status < 300 AND route LIKE ? AND at >= ?",
                        [id, prefix + "%", since.timeIntervalSince1970])
        }) ?? []
        return Int((rows.first?[0] as? Int64) ?? 0)
    }

    package func pruneLog(now: Date) {
        try? database.write { try $0.execute("DELETE FROM remote_access_log WHERE at < ?", [now.addingTimeInterval(-Self.logRetention).timeIntervalSince1970]) }
    }
}
