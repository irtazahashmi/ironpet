import Foundation

/// One model step of a request as the Helper log and the unified log show it: how long each part took and what the provider counted.
/// The line holds numbers only, never the user's words, a label or picture data.
package struct DesktopStepRecord: Equatable, Sendable {
    package var step: Int
    /// Seconds from sending the request to the first streamed token. Nil when the provider does not report it.
    package var firstToken: TimeInterval?
    /// Seconds from sending the request to the end of the stream. The step's actions run while it streams, so model and action time overlap.
    package var model: TimeInterval
    /// The sum of the time spent inside the step's actions.
    package var actions: TimeInterval
    /// Seconds spent waiting for the screen to settle after the actions.
    package var settle: TimeInterval
    /// Seconds spent taking the picture and the screen text for the next request.
    package var picture: TimeInterval
    package var usage: DesktopUsage?
    /// Seconds from sending the request to the first line of any kind, a ping included.
    package var firstByte: TimeInterval?
    /// Seconds from the first line to the end of the stream.
    package var streamTime: TimeInterval?
    /// The tries of the request. More than one means the stream stalled.
    package var attempts: [DesktopAttempt]

    package init(step: Int, firstToken: TimeInterval?, model: TimeInterval, actions: TimeInterval, settle: TimeInterval, picture: TimeInterval,
                 usage: DesktopUsage?, firstByte: TimeInterval? = nil, streamTime: TimeInterval? = nil, attempts: [DesktopAttempt] = []) {
        self.firstByte = firstByte
        self.streamTime = streamTime
        self.attempts = attempts
        self.step = step
        self.firstToken = firstToken
        self.model = model
        self.actions = actions
        self.settle = settle
        self.picture = picture
        self.usage = usage
    }

    /// "Step 3: first byte 0.41 s, first token 0.58 s, stream 0.80 s, model 1.21 s, actions 0.31 s, settle 0.42 s, picture 0.06 s, input 640, cache read 7,912, cache write 702, output 85"
    package var line: String {
        let byte = firstByte.map { "first byte \(Self.seconds($0))" } ?? "first byte not reported"
        let first = firstToken.map { "first token \(Self.seconds($0))" } ?? "first token not reported"
        let stream = streamTime.map { "stream \(Self.seconds($0))" } ?? "stream not reported"
        var parts = [byte, first, stream, "model \(Self.seconds(model))", "actions \(Self.seconds(actions))", "settle \(Self.seconds(settle))",
                     "picture \(Self.seconds(picture))"]
        if let usage, !usage.isEmpty {
            // A token field the provider does not report is left out, not shown as 0 (OpenAI has no cache write).
            if let input = usage.input { parts.append("input \(Self.count(input))") }
            if let read = usage.cacheRead { parts.append("cache read \(Self.count(read))") }
            if let write = usage.cacheWrite { parts.append("cache write \(Self.count(write))") }
            if let output = usage.output { parts.append("output \(Self.count(output))") }
        } else {
            parts.append("tokens not reported")
        }
        return "Step \(step): " + parts.joined(separator: ", ")
    }

    /// One line per stalled try: "Stall: Anthropic, attempt 1, no answer for 8.0 s, retried". The last try says "gave up" when it stalled too.
    /// A try that stalled after calls ran says "Stall after 2 actions ran; kept them, no retry". A try with no usage adds "usage not reported".
    package func stallLines(provider: String) -> [String] {
        var lines: [String] = []
        for (index, attempt) in attempts.enumerated() {
            guard let stalled = attempt.stalled else { continue }
            let last = index == attempts.count - 1
            var line: String
            if attempt.ran > 0 {
                line = "Stall after \(attempt.ran) action\(attempt.ran == 1 ? "" : "s") ran; kept them, no retry"
            } else {
                line = "Stall: \(provider), attempt \(index + 1), no answer for \(String(format: "%.1f s", stalled.waited)), \(last ? "gave up" : "retried")"
            }
            if attempt.usage == nil { line += ", usage not reported" }
            lines.append(line)
        }
        return lines
    }

    private static func seconds(_ value: TimeInterval) -> String { String(format: "%.2f s", value) }

    package static func count(_ value: Int?) -> String {
        guard let value else { return "n/a" }
        // A fixed grouping, so the line reads the same in every locale.
        let digits = String(max(value, 0))
        var out = ""
        for (index, character) in digits.reversed().enumerated() {
            if index > 0, index % 3 == 0 { out.append(",") }
            out.append(character)
        }
        return String(out.reversed())
    }
}
