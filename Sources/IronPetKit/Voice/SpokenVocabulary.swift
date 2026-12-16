import Foundation

/// What a phone transcription path asks for: the prompt to hand the speech model and the correction of the text it returns. It reads the
/// terms when each call is made, so a term that synced in counts from the next recording. The default knows no term and changes nothing.
public struct SpokenVocabulary: Sendable {
    package let terms: @Sendable () -> [KnownTerm]
    package let budget: TimeInterval
    package let corrector: @Sendable (String, [KnownTerm]) async throws -> String

    package init(budget: TimeInterval = VocabularyRules.defaultBudget,
                 corrector: @escaping @Sendable (String, [KnownTerm]) async throws -> String = { TranscriptCorrector.correct($0, terms: $1) },
                 terms: @escaping @Sendable () -> [KnownTerm]) {
        self.terms = terms
        self.budget = budget
        self.corrector = corrector
    }

    /// No term: no prompt, and the text stays as the model wrote it.
    public static let none = SpokenVocabulary { [] }

    /// The terms of `wordList` plus the memory names `entityNames` returns.
    public init(wordList: PhoneWordList, entityNames: @escaping @Sendable () -> [String] = { [] }) {
        self.init { VocabularyRules.knownTerms(words: wordList.terms, names: entityNames()) }
    }

    public func prompt() -> String? { VocabularyRules.prompt(for: terms()) }

    public func correct(_ text: String) async -> String {
        await VocabularyRules.correct(text, terms: terms(), budget: budget, corrector: corrector)
    }

    /// The text of each segment corrected. A segment whose text is empty stays as it is.
    func correct(_ segments: [TimedSegment]) async -> [TimedSegment] {
        var result = segments
        for index in result.indices where !result[index].text.isEmpty { result[index].text = await correct(result[index].text) }
        return result
    }
}
