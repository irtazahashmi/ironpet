import Foundation

/// Holds the text of a password a person typed into a `SecureField` until a handler passes its handle to `ironpet.run`. The script
/// only ever sees the handle id. A handle works once, for 60 seconds, in the dashboard and session it was minted for.
/// Called from script threads and from the main actor, so every access holds the lock.
package final class DashboardSecrets: @unchecked Sendable {
    package init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    /// How long a handle works, in seconds.
    package static let lifetime: TimeInterval = 60
    /// The longest password, in characters.
    package static let maxLength = 4096

    private struct Entry {
        var text: String
        var scope: String
        var expires: Date
    }

    private let lock = NSLock()
    private let now: () -> Date
    private var entries: [String: Entry] = [:]

    /// The scope of a dashboard's session: the same pair as the API's instance key.
    package static func scope(id: String, session: String) -> String { "\(id)|\(session)" }

    /// Stores `text` and returns its handle id, a random 128-bit token.
    package func mint(_ text: String, scope: String) -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255) }
        let handle = bytes.map { String(format: "%02x", $0) }.joined()
        lock.lock()
        defer { lock.unlock() }
        prune()
        entries[handle] = Entry(text: text, scope: scope, expires: now().addingTimeInterval(Self.lifetime))
        return handle
    }

    /// Removes the entry and returns its text. Nil when the handle is unknown, used, expired or from another scope.
    package func take(_ handle: String, scope: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        prune()
        guard let entry = entries[handle], entry.scope == scope else { return nil }
        entries[handle] = nil
        return entry.text
    }

    /// Forgets every handle of `scope`.
    package func discard(scope: String) {
        lock.lock()
        defer { lock.unlock() }
        entries = entries.filter { $0.value.scope != scope }
    }

    /// How many handles are held. For tests.
    package var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    private func prune() {
        let current = now()
        entries = entries.filter { $0.value.expires > current }
    }
}
