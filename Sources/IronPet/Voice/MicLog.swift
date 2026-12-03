import Foundation
import os

enum MicLog {
    private static let logger = Logger(subsystem: "ironpet", category: "microphone")

    /// The error domain and code are marked public. `localizedDescription` alone is redacted to `<private>` in `log show`.
    static func restartFailed(_ error: Error, attempt: Int, reason: String) {
        let ns = error as NSError
        logger.error("microphone restart failed (\(reason, privacy: .public)), attempt \(attempt, privacy: .public): \(ns.domain, privacy: .public) \(ns.code, privacy: .public) \(ns.localizedDescription, privacy: .public)")
    }

    static func restarted(reason: String, attempt: Int) {
        logger.notice("microphone restarted (\(reason, privacy: .public)), attempt \(attempt, privacy: .public)")
    }

    static func gaveUp(_ error: Error) {
        let ns = error as NSError
        logger.error("microphone gave up: \(ns.domain, privacy: .public) \(ns.code, privacy: .public)")
    }
}
