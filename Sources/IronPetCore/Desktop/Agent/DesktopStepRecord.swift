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

    package init(step: Int, firstToken: TimeInterval?, model: TimeInterval, actions: TimeInterval, settle: TimeInterval, picture: TimeInterval,
                 usage: DesktopUsage?) {
        self.step = step
        self.firstToken = firstToken
        self.model = model
        self.actions = actions
        self.settle = settle
        self.picture = picture
        self.usage = usage
    }

    /// "Step 3: first token 0.58 s, model 1.21 s, actions 0.31 s, settle 0.42 s, picture 0.06 s, input 640, cache read 7,912, cache write 702, output 85"
    package var line: String {
        let first = firstToken.map { "first token \(Self.seconds($0))" } ?? "first token not reported"
        var parts = [first, "model \(Self.seconds(model))", "actions \(Self.seconds(actions))", "settle \(Self.seconds(settle))",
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
