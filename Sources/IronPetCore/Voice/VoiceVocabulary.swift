import Foundation
import IronPetKit

/// The terms voice input should spell correctly: the user's word list plus the names IronPet's memory already knows.
/// Every voice path asks this for a prompt to send with the audio and for the correction of the transcript it gets back.
@MainActor
package final class VoiceVocabulary {
    /// The app's vocabulary. Tests build their own.
    package static var shared = VoiceVocabulary()

    /// A prompt carries at most this many terms and characters, so a long list does not crowd out the audio's context.
    package static let maxPromptTerms = VocabularyRules.maxPromptTerms
    package static let maxPromptCharacters = VocabularyRules.maxPromptCharacters

    package let wordList: WordListStore
    /// The names of memory entities. The default reads the app's memory store.
    package var entityNames: () -> [String]
    /// How long correcting may take. Past it, the raw transcript is delivered.
    package var budget: TimeInterval = VocabularyRules.defaultBudget
    /// Rewrites a transcript. Tests replace it to make it fail or stall.
    package var corrector: @Sendable (String, [KnownTerm]) async throws -> String = { TranscriptCorrector.correct($0, terms: $1) }

    package init(wordList: WordListStore? = nil,
                 entityNames: (() -> [String])? = nil) {
        self.wordList = wordList ?? WordListStore(database: nil)
        self.entityNames = entityNames ?? { EntityMemoryStore.shared.entities().map(\.name) }
    }

    /// Word list terms first, then memory names the list does not already have. Read when a transcript arrives, so a change
    /// in Settings or in memory counts from the next recording.
    package func knownTerms() -> [KnownTerm] {
        VocabularyRules.knownTerms(words: wordList.terms, names: entityNames())
    }

    /// The `prompt` field for the transcription request, or nil when no term is known.
    package func prompt() -> String? {
        Self.prompt(for: knownTerms())
    }

    package static func prompt(for terms: [KnownTerm]) -> String? { VocabularyRules.prompt(for: terms) }

    /// The transcript with known terms spelled correctly. Any failure, or running past `budget`, gives back `text` unchanged.
    package func correct(_ text: String) async -> String {
        await VocabularyRules.correct(text, terms: knownTerms(), budget: budget, corrector: corrector)
    }

    /// The user corrected a word in a transcript and chose to add it to the word list.
    package func learn(heard: String, spelled: String) {
        wordList.add(spelled, misheard: [heard])
    }

    nonisolated static func within<T: Sendable>(_ seconds: TimeInterval, _ work: @escaping @Sendable () async throws -> T) async -> T? {
        await VocabularyRules.within(seconds, work)
    }
}
