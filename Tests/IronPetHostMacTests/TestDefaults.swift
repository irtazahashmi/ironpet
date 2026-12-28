import Foundation
import XCTest

/// Hands tests a `UserDefaults` suite that leaves nothing in `~/Library/Preferences`.
///
/// A named suite writes `~/Library/Preferences/<name>.plist`, and `removePersistentDomain(forName:)` leaves a 42-byte empty plist
/// behind. Deleting that file right after is racy, because cfprefsd rewrites it, even after `synchronize()`. So on macOS the suite
/// name is an absolute path inside a temp folder. CFPreferences then writes `<path>.plist` there, and `cleanup` removes the folder.
/// A test that reopens a suite by name, as the relaunch tests do, passes the returned `name` to `TestDefaults.reopen`.
/// `UserDefaults(suiteName:` may appear only in the `TestDefaults.swift` files; `TestDefaultsIsolationTests` fails otherwise.
/// Tests call `makeTestDefaults` and never `make` directly.
enum TestDefaults {
    static func make(_ label: String = "suite") -> (defaults: UserDefaults, name: String, cleanup: () -> Void) {
        #if canImport(Darwin)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ironpet-test-defaults-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = folder.appendingPathComponent(label).path
        let defaults = UserDefaults(suiteName: name)!
        return (defaults, name, {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: folder)
        })
        #else
        let name = "ironpet-test-defaults-\(label)-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        return (defaults, name, { defaults.removePersistentDomain(forName: name) })
        #endif
    }

    /// Opens the suite an earlier `make` call returned, to read what another instance wrote.
    static func reopen(_ name: String) -> UserDefaults {
        UserDefaults(suiteName: name)!
    }
}

extension XCTestCase {
    func makeTestDefaults(_ label: String = "suite") -> (defaults: UserDefaults, name: String) {
        let made = TestDefaults.make(label)
        addTeardownBlock { made.cleanup() }
        return (made.defaults, made.name)
    }
}
