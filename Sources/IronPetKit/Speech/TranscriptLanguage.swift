import Foundation
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

/// Which language a final transcript is in, so `TranscriptCleanup` knows which gated fillers it may remove. The user never chooses.
/// A language the speech engine reports wins. Without one, the text decides, and a text that is too short or too uncertain gives
/// `.automatic`, which removes only the tokens that are fillers in every language. A wrong guess is worse than none, because a
/// German guess for an English line keeps "um" and an English guess for a German line deletes "um" ("at").
public enum TranscriptLanguage {
    /// Fewer words than this, not counting fillers, are not enough for the recognizer to be right.
    static let minimumWords = 3
    /// The recognizer's probability for its best language must reach this.
    static let minimumConfidence = 0.75

    /// The language of `text`, or `.automatic` when it is too short or the recognizer is unsure.
    public static func detect(_ text: String) -> DictationLanguage {
        #if canImport(NaturalLanguage)
        // Fillers are removed first: the recognizer reads "um" as Portuguese or Icelandic and misjudges a short sentence around it.
        let words = text.split(whereSeparator: \.isWhitespace).filter { !isFiller($0) }
        guard words.count >= minimumWords else { return .automatic }
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = DictationLanguage.allCases.compactMap(\.whisperCode).flatMap { code -> [NLLanguage] in
            code == "no" ? [NLLanguage(rawValue: "nb"), NLLanguage(rawValue: "nn")] : [NLLanguage(rawValue: code)]
        }
        recognizer.processString(words.joined(separator: " "))
        let best = recognizer.languageHypotheses(withMaximum: 1).first
        guard let best, best.value >= minimumConfidence else { return .automatic }
        return DictationLanguage(code: best.key.rawValue) ?? .automatic
        #else
        return .automatic
        #endif
    }

    /// Every token that is a filler in some language, in lower case.
    private static let fillerTokens: Set<String> = Set(TranscriptCleanup.universalWords + TranscriptCleanup.gatedWords.values.flatMap { $0 })

    private static func isFiller(_ word: Substring) -> Bool {
        fillerTokens.contains(word.trimmingCharacters(in: .punctuationCharacters).lowercased())
    }

    /// Serbian written in Cyrillic, which Parakeet does when it hears Serbian, becomes Latin script (issue 546). The letters ђ ћ љ њ џ
    /// mark it, and ѓ ќ ѕ mark Macedonian, which stays. The recognizer cannot tell Serbian Cyrillic from other Cyrillic, so the letters decide.
    public static func latinIfSerbian(_ text: String) -> String {
        let serbian: Set<Character> = ["ђ", "ћ", "љ", "њ", "џ", "Ђ", "Ћ", "Љ", "Њ", "Џ"]
        let macedonian: Set<Character> = ["ѓ", "ќ", "ѕ", "Ѓ", "Ќ", "Ѕ"]
        guard text.contains(where: serbian.contains), !text.contains(where: macedonian.contains) else { return text }
        return SerbianScript.latin(text)
    }

    /// The language for a chunk: the one the engine reported when it is a language the cleanup knows, otherwise the text's.
    public static func resolve(reported: DictationLanguage?, text: String) -> DictationLanguage {
        if let reported, reported != .automatic { return reported }
        return detect(text)
    }
}

extension DictationLanguage {
    /// A language an engine reported: an ISO code ("de", "nb", "de-DE") or an English name ("german"), as Whisper and OpenAI-style
    /// servers return them. Nil for anything the cleanup has no table for.
    public init?(code reported: String) {
        let value = reported.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !value.isEmpty else { return nil }
        let base = value.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? value
        let aliases = ["nb": "no", "nn": "no", "norwegian": "no"]
        let key = aliases[base] ?? base
        guard let match = DictationLanguage.allCases.first(where: { $0 != .automatic && ($0.whisperCode == key || $0.rawValue == key) }) else {
            return nil
        }
        self = match
    }
}
