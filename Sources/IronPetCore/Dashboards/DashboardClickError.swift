import Foundation

/// A failed click, split for the banner: one line for the person, the stack behind a disclosure, and the one capability that would
/// have let the click run, when the failure was a refusal.
package struct DashboardClickError: Equatable {
    /// The capability a refused call needed. `value` is the exact command line or host from the error.
    package struct Need: Equatable {
        package enum Kind: String { case run, network }
        package var kind: Kind
        package var value: String

        /// The token `DashboardStore.allow` approves, such as `run:gh pr list` or `network:api.github.com`.
        package var token: String { "\(kind.rawValue):\(value)" }
    }

    package var summary: String
    /// The stack lines, one per line, or nil when the error has none.
    package var stack: String?
    package var need: Need?

    package init(summary: String, stack: String? = nil, need: Need? = nil) {
        self.summary = summary
        self.stack = stack
        self.need = need
    }

    /// Splits the message a script's error produced. Lines that start with "at " are the stack. The first other line is the message.
    package init(message: String) {
        var lines: [String] = []
        var stackLines: [String] = []
        for line in message.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if trimmed.hasPrefix("at ") { stackLines.append(trimmed) } else { lines.append(trimmed) }
        }
        var first = lines.first ?? "The dashboard failed."
        if first.hasPrefix("Error: ") { first = String(first.dropFirst(7)) }
        summary = first
        let rest = lines.dropFirst()
        let extra = (rest.isEmpty ? [] : Array(rest)) + stackLines
        stack = extra.isEmpty ? nil : extra.joined(separator: "\n")
        need = Self.need(in: first)
    }

    private static let runPrefix = "the dashboard may not run \""
    private static let runSuffix = "\": it is not an approved command"
    private static let hostPrefix = "the dashboard may not reach "
    private static let hostSuffix = ": it is not an approved host"

    private static func need(in line: String) -> Need? {
        if line.hasPrefix(runPrefix), line.hasSuffix(runSuffix), line.count > runPrefix.count + runSuffix.count {
            let value = String(line.dropFirst(runPrefix.count).dropLast(runSuffix.count))
            return Need(kind: .run, value: value)
        }
        if line.hasPrefix(hostPrefix), line.hasSuffix(hostSuffix), line.count > hostPrefix.count + hostSuffix.count {
            let value = String(line.dropFirst(hostPrefix.count).dropLast(hostSuffix.count))
            return DashboardValidator.isHost(value) ? Need(kind: .network, value: value.lowercased()) : nil
        }
        return nil
    }
}
