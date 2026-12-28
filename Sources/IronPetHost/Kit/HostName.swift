import Foundation
#if canImport(SystemConfiguration)
import SystemConfiguration
#endif
#if canImport(Glibc)
import Glibc
#endif

/// The name a paired device shows for this host. `ProcessInfo.processInfo.hostName` is not used on macOS and Linux: it can wait for
/// a reverse DNS lookup that takes seconds on a network without a resolver, and the host must listen within two seconds.
package enum HostName {
    /// `saved` (`remote.machineName`) when it is not blank, else the computer's own name, else "This computer".
    package static func resolve(saved: String, computerName: () -> String? = HostName.systemName) -> String {
        let trimmed = saved.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let name = computerName()?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        return "This computer"
    }

    /// The name from System Settings on macOS (`SCDynamicStoreCopyComputerName`), `gethostname` on Linux, and the name
    /// `ProcessInfo` reports on Windows, where the lookup is quick.
    package static func systemName() -> String? {
        #if canImport(SystemConfiguration)
        return SCDynamicStoreCopyComputerName(nil, nil) as String?
        #elseif canImport(Glibc)
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count) == 0 else { return nil }
        return String(cString: buffer)
        #else
        return ProcessInfo.processInfo.hostName
        #endif
    }
}
