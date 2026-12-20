import Foundation

/// One decision of the voice gate: what was heard, what the gate made of it, and what happened to it.
package struct VoiceGateDecision: Equatable, Sendable {
    package enum Source: Equatable, Sendable { case voiceMode, helper }
    package enum Outcome: Equatable, Sendable {
        case sent, dropped, replyStopped, replyResumed
        /// The sentence skipped the gate, with the reason.
        case bypassed(String)
    }

    package var at: Date
    package var source: Source
    package var text: String
    /// Nil for a bypass, which never asked the model.
    package var verdict: VoiceGateVerdict?
    package var outcome: Outcome
    /// Why a sentence was dropped before the model was asked ("phantom transcript", "no words"). Nil for every other decision.
    package var reason: String?

    package init(at: Date, source: Source, text: String, verdict: VoiceGateVerdict?, outcome: Outcome, reason: String? = nil) {
        self.reason = reason
        self.at = at
        self.source = source
        self.text = text
        self.verdict = verdict
        self.outcome = outcome
    }
}

/// What the voice gate decided lately, for the Helper log and the unified log: one hour, 200 entries, in memory only. It is bigger than
/// `DesktopActivity`'s list because every sentence heard makes one entry.
@MainActor
package final class VoiceGateLog {
    package static let maxAge: TimeInterval = 3600
    package static let maxEntries = 200

    private var stored: [VoiceGateDecision] = []

    /// Called with every decision after it is stored.
    package var onRecord: (VoiceGateDecision) -> Void = { _ in }

    package init() {}

    package func record(_ decision: VoiceGateDecision) {
        stored.append(decision)
        stored = Self.recent(stored, at: decision.at)
        onRecord(decision)
    }

    /// The decisions of the last hour, newest first, at most 200.
    package func entries(at now: Date) -> [VoiceGateDecision] {
        Array(Self.recent(stored, at: now).reversed())
    }

    /// The sentences the helper dropped, newest first.
    package func droppedHelperSentences(at now: Date, limit: Int = 20) -> [VoiceGateDecision] {
        Array(entries(at: now).filter { $0.source == .helper && $0.outcome == .dropped }.prefix(limit))
    }

    private static func recent(_ list: [VoiceGateDecision], at now: Date) -> [VoiceGateDecision] {
        Array(list.filter { now.timeIntervalSince($0.at) <= maxAge }.suffix(maxEntries))
    }

    /// One line for the unified log and the tests. It names the source, the verdict and the outcome, and never the words.
    package nonisolated static func line(for decision: VoiceGateDecision) -> String {
        let source = decision.source == .voiceMode ? "voice mode" : "helper"
        if case .bypassed(let reason) = decision.outcome { return "\(source), not gated (\(reason))" }
        if let reason = decision.reason { return "\(source), \(reason), dropped" }
        let verdict: String
        switch decision.verdict?.basis {
        case .noWords: verdict = "no words"
        case .noModel: verdict = "no model"
        case .model:
            let name: String
            switch decision.verdict?.label {
            case .command: name = "command"
            case .question: name = "question"
            default: name = "noise"
            }
            verdict = name + " " + String(format: "%.2f", Double(decision.verdict?.confidence ?? 0))
        case nil: verdict = "no verdict"
        }
        let outcome: String
        switch decision.outcome {
        case .sent: outcome = "sent"
        case .dropped: outcome = "dropped"
        case .replyStopped: outcome = "reply stopped"
        case .replyResumed: outcome = "reply resumed"
        case .bypassed: outcome = ""
        }
        return "\(source), \(verdict), \(outcome)"
    }
}
