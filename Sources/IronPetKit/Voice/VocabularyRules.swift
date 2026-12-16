import Foundation

/// How the word list and the names memory knows become a transcription prompt and a correction of the transcript. The Mac's
/// `VoiceVocabulary` and the phone's `SpokenVocabulary` both call these, so a term is spelled the same on both.
package enum VocabularyRules {
    /// A prompt carries at most this many terms and characters, so a long list does not crowd out the audio's context.
    package static let maxPromptTerms = 200
    package static let maxPromptCharacters = 800
    /// A memory name shorter than this is more likely a word than a name.
    package static let minMemoryNameLength = 3
    /// How long correcting may take. Past it, the raw transcript is delivered.
    package static let defaultBudget: TimeInterval = 0.15

    /// Word list terms first, then memory names the list does not already have.
    package static func knownTerms(words: [WordTerm], names: [String]) -> [KnownTerm] {
        var terms = words.map { KnownTerm(spelling: $0.term, misheard: $0.misheard) }
        var seen = Set(terms.map { $0.spelling.lowercased() })
        for name in names {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count >= minMemoryNameLength, seen.insert(trimmed.lowercased()).inserted {
                terms.append(KnownTerm(spelling: trimmed))
            }
        }
        return terms
    }

    /// The `prompt` field for a transcription request, or nil when no term is known.
    package static func prompt(for terms: [KnownTerm]) -> String? {
        var result = ""
        for term in terms.prefix(maxPromptTerms) {
            let next = result.isEmpty ? term.spelling : result + ", " + term.spelling
            if next.count > maxPromptCharacters { break }
            result = next
        }
        return result.isEmpty ? nil : result
    }

    /// The transcript with `terms` spelled correctly. Any failure of `corrector`, or running past `budget`, gives back `text` unchanged.
    package static func correct(_ text: String, terms: [KnownTerm], budget: TimeInterval = defaultBudget,
                                corrector: @escaping @Sendable (String, [KnownTerm]) async throws -> String = { TranscriptCorrector.correct($0, terms: $1) }) async -> String {
        guard !terms.isEmpty, !text.isEmpty else { return text }
        let corrected = await within(budget) { try await corrector(text, terms) }
        return corrected ?? text
    }

    /// Runs `work` and returns its result, or nil when it throws or takes longer than `seconds`. The caller is released at the
    /// deadline even when `work` ignores cancellation.
    package static func within<T: Sendable>(_ seconds: TimeInterval, _ work: @escaping @Sendable () async throws -> T) async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let once = Once(continuation)
            let job = Task {
                let value = try? await work()
                once.resume(value)
            }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                once.resume(nil)
                job.cancel()
            }
        }
    }

    // @unchecked Sendable: the lock guards `continuation`.
    private final class Once<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T?, Never>?

        init(_ continuation: CheckedContinuation<T?, Never>) { self.continuation = continuation }

        func resume(_ value: T?) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(returning: value)
        }
    }
}
