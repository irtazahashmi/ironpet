import Foundation

/// `ISO8601DateFormatter` output without building a formatter per date. Building one costs more than formatting with it, and a reply
/// of 40 automations asked for about 100 of them.
///
/// There is one formatter per time zone, kept under a lock, because a formatter is not safe to mutate or use from several threads
/// at once on every platform ironpet builds for. The lock is held for the formatting itself, which takes microseconds.
package enum ISO8601Formats {
    // @unchecked Sendable: `lock` guards `formatters`, and a formatter is only used while it is held.
    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var formatters: [String: ISO8601DateFormatter] = [:]
        var builds = 0
    }

    private static let cache = Cache()

    /// `date` as `2026-12-27T08:00:00Z` (UTC, as `ISO8601DateFormatter()` writes it) or, with `timeZone`, with that zone's offset.
    package static func string(from date: Date, timeZone: TimeZone? = nil) -> String {
        let key = timeZone?.identifier ?? ""
        cache.lock.lock()
        defer { cache.lock.unlock() }
        if let known = cache.formatters[key] { return known.string(from: date) }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        if let timeZone { formatter.timeZone = timeZone }
        cache.formatters[key] = formatter
        cache.builds += 1
        return formatter.string(from: date)
    }

    /// How many formatters were built so far. For tests.
    package static var formattersBuilt: Int {
        cache.lock.lock()
        defer { cache.lock.unlock() }
        return cache.builds
    }
}
