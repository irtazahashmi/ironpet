#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Keeps private fields of the change log encrypted on disk: a voice's centroid, which is a voiceprint, and a word list term with its
/// misheard forms (`WordTerms`). `sync_changes` and `sync_versions` hold them only as AES-GCM text under the device's own voice store
/// key. The wire carries the plain value, as for every other change: the connection between paired devices is authenticated, and each receiver seals it again under its own key.
///
/// The encryption is deterministic: the nonce is an HMAC of the plain text. Sealing the same value twice gives the same text, so the
/// log's check "does the stored value differ from this one" works on sealed text and a voice or term that did not change is not logged again.
package enum SyncSeal {
    /// The key is not available, so a voiceprint can be neither sealed nor opened. The batch or page is not written or sent, and the
    /// next sync tries again.
    package struct Unavailable: Error, LocalizedError, Equatable {
        package init() {}
        package var errorDescription: String? { "The voice store key is not available, so voices cannot sync now." }
    }

    private static let prefix = "sealed1:"

    /// Whether `field` of a record of `type` is sealed in the log.
    package static func covers(_ type: String, _ field: String) -> Bool {
        (type == SyncLog.voice && field == SyncLog.voiceCentroid) || (type == SyncLog.wordTerm && field == WordTerms.field)
    }

    /// `json`, the JSON text of a field value, as the JSON text of a string that holds it sealed. `null` stays `null`.
    package static func seal(_ json: String, key: SymmetricKey) throws -> String {
        guard json != "null", !isSealed(json) else { return json }
        let plain = Data(json.utf8)
        let (box, nonce) = (SymmetricKey.derived(key, "seal"), SymmetricKey.derived(key, "nonce"))
        let mac = Data(HMAC<SHA256>.authenticationCode(for: plain, using: nonce)).prefix(12)
        let sealed = try AES.GCM.seal(plain, using: box, nonce: AES.GCM.Nonce(data: mac))
        guard let combined = sealed.combined else { throw Unavailable() }
        return SyncLog.json(prefix + combined.base64EncodedString())
    }

    /// The reverse of `seal`. A value that is not sealed (`null`) comes back as it is.
    package static func open(_ json: String, key: SymmetricKey) throws -> String {
        guard isSealed(json), let text = SyncLog.value(json) as? String, let data = Data(base64Encoded: String(text.dropFirst(prefix.count))) else {
            return json
        }
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: SymmetricKey.derived(key, "seal"))
        guard let opened = String(data: plain, encoding: .utf8) else { throw Unavailable() }
        return opened
    }

    /// Seals every value of the change log that is sealed under `old` and not openable under `new` again under `new`. It reads
    /// `sync_changes` and `sync_versions`, which hold voiceprints and word list terms. Answers how many word list terms it changed.
    /// A value `new` opens already is left alone. Call it inside a `Database.write`.
    package static func rekey(_ db: Database.Connection, from old: SymmetricKey, to new: SymmetricKey) throws -> Int {
        var terms = 0
        func again(_ type: String, _ field: String, _ json: String) -> String? {
            guard covers(type, field), isSealed(json), (try? open(json, key: new)) == nil, let plain = try? open(json, key: old) else { return nil }
            return try? seal(plain, key: new)
        }
        for row in (try? db.rows("SELECT id, record_type, field, value FROM sync_changes")) ?? [] {
            guard let id = row[0] as? String, let type = row[1] as? String, let field = row[2] as? String, let value = row[3] as? String,
                  let sealed = again(type, field, value) else { continue }
            try db.execute("UPDATE sync_changes SET value = ? WHERE id = ?", [sealed, id])
        }
        for row in (try? db.rows("SELECT record_type, record_id, field, value FROM sync_versions")) ?? [] {
            guard let type = row[0] as? String, let record = row[1] as? String, let field = row[2] as? String, let value = row[3] as? String,
                  let sealed = again(type, field, value) else { continue }
            try db.execute("UPDATE sync_versions SET value = ? WHERE record_type = ? AND record_id = ? AND field = ?", [sealed, type, record, field])
            if type == SyncLog.wordTerm { terms += 1 }
        }
        return terms
    }

    private static func isSealed(_ json: String) -> Bool {
        (SyncLog.value(json) as? String)?.hasPrefix(prefix) == true
    }
}

private extension SymmetricKey {
    /// A key for one purpose, derived from the voice store key, so the encryption key and the nonce key differ.
    static func derived(_ key: SymmetricKey, _ purpose: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key, info: Data("ironpet.sync.voice.\(purpose)".utf8), outputByteCount: 32)
    }
}

extension Database.Connection {
    /// The text a field value is stored under in the log: sealed for a voiceprint, as it is for every other field. Throws
    /// `SyncSeal.Unavailable` when a voiceprint cannot be sealed.
    func sealed(_ type: String, _ field: String, _ json: String) throws -> String {
        guard SyncSeal.covers(type, field), json != "null" else { return json }
        guard let key = voices?.store.sealingKey() else { throw SyncSeal.Unavailable() }
        return try SyncSeal.seal(json, key: key)
    }

    /// The value as the wire and the stores read it. The reverse of `sealed`.
    func opened(_ type: String, _ field: String, _ json: String) throws -> String {
        guard SyncSeal.covers(type, field), json != "null" else { return json }
        guard let key = voices?.store.sealingKey() else { throw SyncSeal.Unavailable() }
        do { return try SyncSeal.open(json, key: key) } catch { throw SyncSeal.Unavailable() }
    }
}
