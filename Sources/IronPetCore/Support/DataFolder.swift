import Foundation

/// Where ironpet keeps its data on this machine. `Paths.root` is the answer for the running process.
package enum DataFolder {
    package enum Platform: Equatable, Sendable {
        case macOS, windows, other

        package static var current: Platform {
            #if os(Windows)
            return .windows
            #elseif os(macOS)
            return .macOS
            #else
            return .other
            #endif
        }
    }

    /// `IRONPET_ROOT` when it is set and not empty, so a test or a second copy of the app keeps its own data. Otherwise
    /// `%LOCALAPPDATA%\IronPet` on Windows, falling back to `<home>\AppData\Local\IronPet` when that variable is missing,
    /// and `<home>/.ironpet` on macOS and every other platform.
    package static func resolve(environment: [String: String], home: URL, platform: Platform) -> URL {
        if let root = environment["IRONPET_ROOT"], !root.isEmpty { return URL(fileURLWithPath: root) }
        switch platform {
        case .windows:
            if let local = environment["LOCALAPPDATA"], !local.isEmpty {
                return URL(fileURLWithPath: local).appendingPathComponent("IronPet")
            }
            return home.appendingPathComponent("AppData").appendingPathComponent("Local").appendingPathComponent("IronPet")
        case .macOS, .other:
            return home.appendingPathComponent(".ironpet")
        }
    }
}
