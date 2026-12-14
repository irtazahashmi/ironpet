import Foundation
#if canImport(os)
import os
#endif

/// Debug-level timestamps for each hop a phone message takes through the Mac, so the delay can be measured per hop. A line has the hop name
/// and a wall-clock time in milliseconds, never message content. Read them with
/// `log stream --level debug --predicate 'subsystem == "com.ironpet" AND category == "send-latency"'`. Other platforms log nothing.
package enum HopLog {
    #if canImport(os)
    private static let logger = Logger(subsystem: "com.ironpet", category: "send-latency")
    #endif

    package static func mark(_ hop: String) {
        #if canImport(os)
        logger.debug("hop=\(hop, privacy: .public) t=\(Int(Date().timeIntervalSince1970 * 1000), privacy: .public)")
        #endif
    }
}
