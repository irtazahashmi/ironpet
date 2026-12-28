import Foundation
import IronPetCore
import IronPetKit
#if os(Windows)
import WinSDK

/// DPAPI for the host's secret files: `CryptProtectData` and `CryptUnprotectData`, tied to the signed-in Windows user.
enum WindowsSecrets {
    static func protect(_ data: Data) -> Data? { transform(data) { CryptProtectData($0, nil, nil, nil, nil, 0, $1) } }
    static func unprotect(_ data: Data) -> Data? { transform(data) { CryptUnprotectData($0, nil, nil, nil, nil, 0, $1) } }

    private static func transform(_ data: Data, _ run: (UnsafeMutablePointer<DATA_BLOB>, UnsafeMutablePointer<DATA_BLOB>) -> Bool) -> Data? {
        var bytes = [UInt8](data)
        var output = DATA_BLOB()
        let done: Bool = bytes.withUnsafeMutableBufferPointer { buffer in
            var input = DATA_BLOB(cbData: DWORD(buffer.count), pbData: buffer.baseAddress)
            return run(&input, &output)
        }
        guard done, let pointer = output.pbData else { return nil }
        defer { LocalFree(pointer) }
        return Data(bytes: pointer, count: Int(output.cbData))
    }
}
#endif

extension FileSecretStore {
    /// The host's store: DPAPI on Windows, the server's own Keychain item on macOS, a file readable by its owner only elsewhere.
    static func host() -> any SecretStore {
        #if os(Windows)
        return FileSecretStore(seal: WindowsSecrets.protect, open: WindowsSecrets.unprotect)
        #elseif os(macOS)
        return HostMacSecrets.shared.store
        #else
        return FileSecretStore()
        #endif
    }
}
