import Foundation
import IronPetKit
#if os(Windows)
import WinSDK
#endif

/// Secrets in `~/.ironpet/secrets/`, one file each, for a host that has no Keychain. On Windows the bytes are encrypted with DPAPI
/// (`CryptProtectData`, tied to the signed-in user), so another user of the PC cannot read them. Elsewhere the file is readable by
/// its owner only (mode 0600), like the identity key. Neither the name of a file nor a log line ever holds a value.
package struct FileSecretStore: SecretStore {
    package init(folder: URL = Paths.root.appendingPathComponent("secrets", isDirectory: true)) { self.folder = folder }

    private let folder: URL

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
        return Self.unprotect(stored)
    }

    package func set(_ value: Data, service: String, account: String) throws {
        guard let sealed = Self.protect(value) else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = file(service, account)
        // Created with the final mode, so the file is never readable by others even for an instant.
        guard FileManager.default.createFile(atPath: url.path, contents: sealed, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    package func delete(service: String, account: String) throws {
        let url = file(service, account)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    #if os(Windows)
    private static func protect(_ data: Data) -> Data? { transform(data) { CryptProtectData($0, nil, nil, nil, nil, 0, $1) } }
    private static func unprotect(_ data: Data) -> Data? { transform(data) { CryptUnprotectData($0, nil, nil, nil, nil, 0, $1) } }

    private static func transform(_ data: Data, _ run: (UnsafeMutablePointer<DATA_BLOB>, UnsafeMutablePointer<DATA_BLOB>) -> WindowsBool) -> Data? {
        var bytes = [UInt8](data)
        var output = DATA_BLOB()
        let done: Bool = bytes.withUnsafeMutableBufferPointer { buffer in
            var input = DATA_BLOB(cbData: DWORD(buffer.count), pbData: buffer.baseAddress)
            return run(&input, &output).boolValue
        }
        guard done, let pointer = output.pbData else { return nil }
        defer { LocalFree(pointer) }
        return Data(bytes: pointer, count: Int(output.cbData))
    }
    #else
    private static func protect(_ data: Data) -> Data? { data }
    private static func unprotect(_ data: Data) -> Data? { data }
    #endif
}
