import Foundation
import IronPetKit

/// Runs the model for a sentence. The Mac one is `CoreMLVoiceGate`.
package protocol VoiceGateClassifier: Sendable {
    /// The probabilities of command, question and noise, in that order.
    func probabilities(for tokens: VoiceGateTokens) async throws -> [Float]
}

/// The voice gate: a small on-device classifier that decides whether a sound heard while the pet reads, or a message said to the
/// chat, is a request. Nothing leaves the Mac.
///
/// `TranscriptCleanup.hasWords` runs first, so a filler or an empty transcript never reaches the model. Without a model, or when
/// it fails, `hasWords` alone decides and the first failure is logged.
package struct VoiceGate: Sendable {
    package enum Label: Int { case command, question, noise }

    /// The confidence a decision needs. Tuned on the development set so that fewer than 1 % of commands are decided as noise, which
    /// gave 0.8901 for the Core ML model and 0.8942 for the int8 ONNX model, so 0.89 (`scripts/voice_gate_coreml.py` prints both).
    package static let threshold: Float = 0.89

    package var classifier: (any VoiceGateClassifier)?
    package var tokenizer: VoiceGateTokenizer?
    /// Why there is no model, for the log line. Nil when there is one.
    package var unavailableReason: String?
    private let reported = Reported()

    // @unchecked Sendable: `done` is only read and written under `lock`.
    private final class Reported: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func firstTime() -> Bool { lock.lock(); defer { lock.unlock() }; let first = !done; done = true; return first }
    }

    /// `tokenizer` may be nil with a stub classifier, which then gets empty tokens.
    package init(classifier: (any VoiceGateClassifier)? = nil, tokenizer: VoiceGateTokenizer? = nil, unavailableReason: String? = nil) {
        self.classifier = classifier
        self.tokenizer = tokenizer
        self.unavailableReason = unavailableReason
    }

    /// Whether `transcript`, heard while the pet reads, is a request that stops the reading: a command or a question at or above the
    /// threshold. Anything else lets the reading continue. With no model, any real word stops it.
    package func stopsReply(_ transcript: String) async -> Bool {
        guard TranscriptCleanup.hasWords(transcript) else { return false }
        guard let result = await classify(transcript) else { return true }
        return result.label != .noise && result.probability >= Self.threshold
    }

    /// Whether a message said to the chat is sent. Only a clear `noise` is dropped. With no model, any real word is sent.
    package func sends(_ message: String) async -> Bool {
        guard TranscriptCleanup.hasWords(message) else { return false }
        guard let result = await classify(message) else { return true }
        return !(result.label == .noise && result.probability >= Self.threshold)
    }

    private func classify(_ transcript: String) async -> (label: Label, probability: Float)? {
        guard let classifier else {
            note(unavailableReason ?? "no model is loaded")
            return nil
        }
        let text = TranscriptCleanup.cleanAutomatically(transcript, enabled: true)
        do {
            let probabilities = try await classifier.probabilities(for: tokenizer?.encode(text) ?? VoiceGateTokens(ids: [], mask: []))
            guard probabilities.count == 3, let top = probabilities.indices.max(by: { probabilities[$0] < probabilities[$1] }),
                  let label = Label(rawValue: top)
            else {
                note("the model answered with \(probabilities.count) values instead of 3")
                return nil
            }
            return (label, probabilities[top])
        } catch {
            note("the model failed: \(error.localizedDescription)")
            return nil
        }
    }

    private func note(_ reason: String) {
        if reported.firstTime() { NSLog("ironpet: the voice gate is off, a real word decides alone: \(reason)") }
    }
}
