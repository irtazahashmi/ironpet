import Foundation
import IronPetKit

/// Secrets in `~/.ironpet/secrets/`, one file each, for a host that has no Keychain. The file is readable by its owner only (mode 0600),
/// like the identity key. A host can pass `seal` and `open` to encrypt the bytes: the Windows host passes DPAPI (`CryptProtectData`, tied
/// to the signed-in user), so another user of the PC cannot read them. Core stays free of platform frameworks, so the DPAPI code lives in
/// `IronPetHost`. Neither the name of a file nor a log line ever holds a value.
package struct FileSecretStore: SecretStore {
    package init(folder: URL = Paths.root.appendingPathComponent("secrets", isDirectory: true),
                 seal: @escaping @Sendable (Data) -> Data? = { $0 }, open: @escaping @Sendable (Data) -> Data? = { $0 }) {
        self.folder = folder
        self.seal = seal
        self.open = open
    }

    private let folder: URL
    private let seal: @Sendable (Data) -> Data?
    private let open: @Sendable (Data) -> Data?

    private func file(_ service: String, _ account: String) -> URL {
        // The name is a hash, so a service or account with a slash cannot leave the folder.
        folder.appendingPathComponent(Self.name(service, account))
    }

    package static func name(_ service: String, _ account: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in "\(service)\u{0}\(account)".utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return String(hash, radix: 16) + ".secret"
    }

    package func get(service: String, account: String) throws -> Data? {
        guard let stored = try? Data(contentsOf: file(service, account)) else { return nil }
        return open(stored)
    }

    package func set(_ value: Data, service: String, account: String) throws {
        guard let sealed = seal(value) else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // A folder that already existed keeps its old mode through the call above, so the private mode is set again.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let url = file(service, account)
        // Only the owner can open the 0700 folder, so the file is not readable by others while it is written.
        guard FileManager.default.createFile(atPath: url.path, contents: sealed, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    package func delete(service: String, account: String) throws {
        let url = file(service, account)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }
}
