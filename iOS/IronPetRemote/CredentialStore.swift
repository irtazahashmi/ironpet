import Foundation
import IronPetKit
import Security

/// Where the pairings live between launches: the list of Macs the phone is paired with. The phone talks to the current one. It also keeps
/// the requests to forget this phone that a removed Mac has not answered yet (`PendingForgets`).
protocol CredentialStore: AnyObject, PendingForgetStorage {
    func loadAll() -> PairedDevices
    func saveAll(_ devices: PairedDevices) throws
    /// Forgets every pairing.
    func deleteAll()
}

extension CredentialStore {
    /// The Mac the phone talks to: the one marked current, or the first.
    func load() -> PairedDevice? { loadAll().current }

    /// Adds a pairing and makes it the current Mac. A new pairing with a Mac already in the list replaces the old one.
    func save(_ device: PairedDevice) throws {
        var devices = loadAll()
        devices.add(device)
        try saveAll(devices)
    }

    /// Forgets the current Mac. The other pairings stay.
    func delete() {
        var devices = loadAll()
        guard let current = devices.current else { return }
        devices.remove(deviceID: current.deviceID)
        if devices.isEmpty { deleteAll() } else { try? saveAll(devices) }
    }

    /// Replaces the pairing with the same device id, as when the phone learns the Mac's node id from a sync.
    func update(_ device: PairedDevice) {
        var devices = loadAll()
        guard devices.update(device) else { return }
        try? saveAll(devices)
    }
}

/// The tokens sit in the Keychain, readable after the first unlock and never moved to another device by a backup or iCloud Keychain.
/// One item holds the whole list as JSON. A phone paired before the list existed kept one `PairedDevice` under `legacyAccount`; the
/// first load moves it into the list and removes the old item, so the user does not pair again.
final class KeychainCredentialStore: CredentialStore {
    let service: String
    let account = "paired-devices"
    let legacyAccount = "paired-device"
    /// The removed Macs still to be told to forget this phone, as a JSON list of pairings. `deleteAll` leaves it.
    let forgetAccount = "pending-forgets"

    init(service: String = "dev.ironpet.remote") { self.service = service }

    /// What identifies the item. `kSecAttrSynchronizable` false keeps it out of iCloud Keychain.
    static func baseQuery(service: String, account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }

    /// The attributes `save` adds: the base query, the data, and the accessibility class.
    static func addQuery(service: String, account: String, data: Data) -> [String: Any] {
        var query = baseQuery(service: service, account: account)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return query
    }

    struct KeychainError: Error, LocalizedError {
        let status: OSStatus
        var errorDescription: String? { "The Keychain refused the token (error \(status))." }
    }

    func loadAll() -> PairedDevices {
        if let data = read(account), let devices = try? JSONDecoder().decode(PairedDevices.self, from: data) { return devices }
        guard let data = read(legacyAccount), let device = try? JSONDecoder().decode(PairedDevice.self, from: data) else { return PairedDevices() }
        let devices = PairedDevices([device], currentID: device.deviceID)
        // The old item goes only once the list is written, so a failed write leaves the pairing where it was for the next launch.
        if (try? saveAll(devices)) != nil { remove(legacyAccount) }
        return devices
    }

    func saveAll(_ devices: PairedDevices) throws {
        let data = try JSONEncoder().encode(devices)
        remove(account)
        let status = SecItemAdd(Self.addQuery(service: service, account: account, data: data) as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    func deleteAll() {
        remove(account)
        remove(legacyAccount)
    }

    func loadForgets() -> [PairedDevice] {
        read(forgetAccount).flatMap { try? JSONDecoder().decode([PairedDevice].self, from: $0) } ?? []
    }

    func saveForgets(_ list: [PairedDevice]) throws {
        remove(forgetAccount)
        guard !list.isEmpty else { return }
        let status = SecItemAdd(Self.addQuery(service: service, account: forgetAccount, data: try JSONEncoder().encode(list)) as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    /// Writes one pairing the way a build before the list did. Tests use it to stand for a phone that updates.
    func saveLegacy(_ device: PairedDevice) throws {
        let data = try JSONEncoder().encode(device)
        remove(legacyAccount)
        let status = SecItemAdd(Self.addQuery(service: service, account: legacyAccount, data: data) as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    private func read(_ account: String) -> Data? {
        var query = Self.baseQuery(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    private func remove(_ account: String) {
        SecItemDelete(Self.baseQuery(service: service, account: account) as CFDictionary)
    }
}

final class MemoryCredentialStore: CredentialStore {
    var devices: PairedDevices
    init(_ device: PairedDevice? = nil) { devices = PairedDevices(device.map { [$0] } ?? []) }
    var device: PairedDevice? { devices.current }
    func loadAll() -> PairedDevices { devices }
    func saveAll(_ devices: PairedDevices) throws { self.devices = devices }
    func deleteAll() { devices = PairedDevices() }
    var forgets: [PairedDevice] = []
    func loadForgets() -> [PairedDevice] { forgets }
    func saveForgets(_ list: [PairedDevice]) throws { forgets = list }
}
