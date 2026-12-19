import Foundation

/// What one summary call returned and what it used.
package struct DesktopSummary: Equatable, Sendable {
    package var text: String
    package var usage: DesktopUsage?
    package var cost: Double?

    package init(text: String, usage: DesktopUsage? = nil, cost: Double? = nil) {
        self.text = text
        self.usage = usage
        self.cost = cost
    }
}

/// Writes the summary that replaces the older steps of a long task. One request with no tools to the provider's cheap model.
package protocol DesktopSummaryWriter: Sendable {
    /// The model that writes it, for the log.
    var model: String { get }
    func summarize(_ text: String) async throws -> DesktopSummary
    /// One text-only call with another system text, for the short decisions that are not a summary (part AO's redirect decision).
    func complete(system: String, text: String, maxTokens: Int) async throws -> DesktopSummary
}

extension DesktopSummaryWriter {
    /// A writer with no such call fails, and the caller falls back.
    package func complete(system: String, text: String, maxTokens: Int) async throws -> DesktopSummary {
        throw DesktopProviderError("This model writer has no short calls.")
    }
}

/// When a long task's history is folded into one summary, and what is folded. The size is the provider's own count of the last
/// request, so it is the real history, not a guess. The newest turns stay as they are, and nothing after the fold changes, so the
/// prompt cache is written again once and then reads the new prefix.
package enum DesktopCompaction {
    /// The history size, in tokens, past which the older steps are folded.
    package static let threshold = 60_000
    /// The newest turns that stay as they are.
    package static let keep = 6
    /// The summary call gives up after this long and the loop folds the step list instead.
    package static let timeout: TimeInterval = 20
    package static let maxTokens = 1_500
    /// What the cheap model is told.
    package static let system = "You summarise the earlier steps of a desktop task for the agent that continues it. Write what the task is now, what was done, what was learned (names, positions, values, scores) and what is left. Keep ids only when they are still needed. At most 400 words, plain text."
    /// The tokens one picture counts for in the estimate of a screen block.
    package static let pictureTokens = 1_400

    package struct Plan: Equatable {
        /// The number of oldest turns to fold, always whole turns.
        package var fold: Int
        /// The history size that asked for it, in tokens.
        package var size: Int
    }

    /// The estimated tokens of a screen block: its text and each picture.
    package static func screenEstimate(_ block: DesktopScreenBlock, limit: DesktopImageLimit? = nil) -> Int {
        let text = Int((Double(block.text.utf8.count) / DesktopHistory.bytesPerToken).rounded(.up))
        guard let limit else {
            let pictures = (block.picture == nil ? 0 : 1) + block.extras.count + (block.region == nil ? 0 : 1)
            return text + pictures * pictureTokens
        }
        // The provider's own patch rule, for each picture as it is sent.
        let sent = block.sentPictures.reduce(0) { total, picture in
            total + (picture.width > 0 && picture.height > 0 ? limit.tokens(width: picture.width, height: picture.height) : pictureTokens)
        }
        return text + sent
    }

    /// Asks for a compaction when the history passed `threshold`. `reportedPrompt` is the last request's input plus cache read plus
    /// cache write, nil when the provider reported nothing. With fewer than `keep + 2` turns it never asks.
    package static func plan(history: DesktopHistory, reportedPrompt: Int?, screenEstimate: Int) -> Plan? {
        guard history.turnCount >= keep + 2 else { return nil }
        let size: Int
        if let reportedPrompt, reportedPrompt > 0 {
            size = max(reportedPrompt - screenEstimate, 0)
        } else {
            size = DesktopHistory.estimate(history.messages, system: "", tools: [])
        }
        guard size > threshold else { return nil }
        return Plan(fold: history.turnCount - keep, size: size)
    }

    /// Runs `writer` with the time limit. Throws when it fails, answers nothing or runs out of time.
    package static func write(_ text: String, with writer: DesktopSummaryWriter, timeout: TimeInterval = timeout) async throws -> DesktopSummary {
        let summary = try await withThrowingTaskGroup(of: DesktopSummary.self) { group in
            group.addTask { try await writer.summarize(text) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(timeout, 0) * 1_000_000_000))
                throw DesktopProviderError("The summary took more than \(Int(timeout)) s.")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw DesktopProviderError("No summary.") }
            return first
        }
        guard !summary.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw DesktopProviderError("The summary was empty.") }
        return summary
    }

    /// "Compacted the earlier steps (about 61,000 tokens to 2,400)" for the Helper log. Numbers only.
    package static func line(from: Int, to: Int) -> String {
        "Compacted the earlier steps (about \(DesktopStepRecord.count(from)) tokens to \(DesktopStepRecord.count(to)))"
    }
}
