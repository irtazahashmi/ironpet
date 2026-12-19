import Foundation

/// Removes filler sounds ("um", "uh", "hmm") and stutters from the final text of a transcription. It is a text pass with no model,
/// ported from Handy's `remove_filler_words` and `collapse_stutters`, and it runs on the final text only, never on live captions.
///
/// Two tiers decide what goes. Tokens that are not a real word in any language (a drawn-out "eee", "ööö", "эээ", "hmm") go in every
/// language, including `.automatic`. A token that is a real word somewhere else (German "um" means "at", Portuguese "um" means "a")
/// goes only when the transcript is in a language where it is a filler (`TranscriptLanguage` finds it). Words that are real discourse words, such as "like",
/// "also", "ovaj" or "cioè", are never removed. That needs a model.
public enum TranscriptCleanup {
    /// The text with fillers and stutters removed, or `text` unchanged when `enabled` is false. This is the entry point for callers
    /// that hold the "Remove filler words" setting.
    public static func clean(_ text: String, language: DictationLanguage, enabled: Bool) -> String {
        enabled ? clean(text, language: language) : text
    }

    public static func clean(_ text: String, language: DictationLanguage) -> String {
        let fillersRemoved = removeFillers(text, language: language)
        return collapseStutters(fillersRemoved)
    }

    /// The same for timed segments, as every engine returns them. A segment that was only a filler is dropped. Each segment is cleaned
    /// on its own, so a stutter that crosses two segments stays.
    public static func clean(_ segments: [TimedSegment], language: DictationLanguage, enabled: Bool) -> [TimedSegment] {
        guard enabled else { return segments }
        return segments.compactMap { segment in
            var cleaned = segment
            cleaned.text = clean(segment.text, language: language)
            return cleaned.text.isEmpty ? nil : cleaned
        }
    }

    /// The text cleaned in the language it is written in, found by `TranscriptLanguage`. `reported` is the language the engine detected,
    /// when it did. Nothing reads a user setting. This is the entry point for a final transcript.
    public static func cleanAutomatically(_ text: String, reported: DictationLanguage? = nil, enabled: Bool) -> String {
        let text = TranscriptLanguage.latinIfSerbian(text)
        guard enabled else { return text }
        return clean(text, language: TranscriptLanguage.resolve(reported: reported, text: text))
    }

    /// The same for timed segments. A segment the engine gave a language is cleaned in it. The others are cleaned in the language of
    /// the text of all of them together, because a few words are too short to detect reliably. Chunks are cleaned one call each, so a
    /// meeting that changes language between chunks is handled by chunk.
    public static func cleanAutomatically(_ segments: [TimedSegment], enabled: Bool) -> [TimedSegment] {
        var segments = segments
        // The script is decided for the whole chunk, because a segment without a Serbian letter is still Serbian.
        let joined = segments.map(\.text).joined(separator: " ")
        if TranscriptLanguage.latinIfSerbian(joined) != joined {
            for index in segments.indices { segments[index].text = SerbianScript.latin(segments[index].text) }
        }
        guard enabled else { return segments }
        let unreported = segments.filter { $0.reportedLanguage.map { $0 == .automatic } ?? true }
        let chunkLanguage = unreported.isEmpty ? DictationLanguage.automatic
            : TranscriptLanguage.detect(unreported.map(\.text).joined(separator: " "))
        return segments.compactMap { segment in
            var cleaned = segment
            let language = segment.reportedLanguage.flatMap { $0 == .automatic ? nil : $0 } ?? chunkLanguage
            cleaned.text = clean(segment.text, language: language)
            return cleaned.text.isEmpty ? nil : cleaned
        }
    }

    // MARK: Fillers

    /// Tokens that are fillers in every language.
    static let universalWords = ["uh", "uhm", "umm", "uhh", "uhhh", "ehh", "ehm", "ahm", "hmm", "hm", "mmm", "хм", "ммм"]

    /// One repeated hesitation letter, drawn out. `ö{2,}` is short because "öö" is not a word anywhere, and "aaa" is.
    static let universalPatterns = [
        "a{3,}", "e{3,}", "y{3,}", "ö{2,}", "ă{3,}", "î{3,}", "m{3,}", "h?m{2,}", "э{2,}", "м{3,}", "ε{3,}", "μ{3,}",
    ]

    /// Tokens that are fillers only in these languages, because each is a real word in another one.
    static let gatedWords: [DictationLanguage: [String]] = {
        var table: [DictationLanguage: [String]] = [
            .english: ["um", "er", "erm", "ah", "eh"],
            .german: ["äh", "ähm", "öh", "öhm", "hm"],
            .french: ["euh", "heu", "hein"],
            .spanish: ["eh", "ehm", "em", "mmm"],
            .italian: ["ehm", "eh"],
            .portuguese: ["hã", "ahn", "éh", "hum"],
            .dutch: ["eh", "ehm", "uhm"],
            .polish: ["yyy", "eee", "eem", "yhm"],
            .finnish: ["öö", "ööh", "hmm"],
            .hungarian: ["ööö", "hmm"],
            .romanian: ["ăă", "ăăă", "îî", "hmm"],
            .greek: ["εε", "εμ", "μμ"],
        ]
        for language in [DictationLanguage.czech, .slovak] { table[language] = ["ehm", "eee", "hm"] }
        for language in [DictationLanguage.slovenian, .croatian, .serbian, .bosnian] { table[language] = ["eee", "mmm", "hm"] }
        for language in [DictationLanguage.russian, .ukrainian, .bulgarian] { table[language] = ["э", "эээ", "хм", "ммм", "гм"] }
        for language in [DictationLanguage.swedish, .norwegian, .danish] { table[language] = ["eh", "öh", "øh", "øhm", "äh"] }
        return table
    }()

    /// Every token that is a filler in some language, in lower case.
    static let fillerTokens: Set<String> = Set(universalWords + gatedWords.values.flatMap { $0 })

    /// Whether one token is a filler in some language ("um", "äh", "hmm"), ignoring case and punctuation around it. Unlike `clean`, it does
    /// not need the language of the text, so a caller that knows a filler can only stand at the start of a spoken command can use it.
    public static func isFillerToken(_ token: String) -> Bool {
        let word = token.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        guard !word.isEmpty else { return false }
        if fillerTokens.contains(word) { return true }
        let range = NSRange(word.startIndex..., in: word)
        return fillerPatterns.contains { $0.firstMatch(in: word, range: range) != nil }
    }

    private static let fillerPatterns: [NSRegularExpression] = universalPatterns.compactMap {
        try? NSRegularExpression(pattern: "^(?:\($0))$", options: [.caseInsensitive])
    }

    /// Whether `text` holds a real word once fillers are gone. A filler in any language does not count, so a short utterance
    /// whose language is unknown ("um") has no word either. A stutter or a repeated word is still a word. The
    /// "Remove filler words" setting does not matter here.
    public static func hasWords(_ text: String) -> Bool {
        let cleaned = cleanAutomatically(text, enabled: true)
        return cleaned.split(whereSeparator: \.isWhitespace).contains { token in
            let word = token.trimmingCharacters(in: CharacterSet.letters.union(.decimalDigits).inverted).lowercased()
            guard !word.isEmpty, !fillerTokens.contains(word) else { return false }
            let range = NSRange(word.startIndex..., in: word)
            return !fillerPatterns.contains { $0.firstMatch(in: word, range: range) != nil }
        }
    }

    /// One expression per language. A token counts only when no letter, digit, hyphen or apostrophe touches it, so "uh-huh", "e-mail"
    /// and "m'ha" stay. `\b` is not used because it is unreliable next to non-ASCII letters. A comma or full stop after the token
    /// belongs to it.
    private static let expressions: [DictationLanguage: NSRegularExpression] = {
        var result: [DictationLanguage: NSRegularExpression] = [:]
        for language in DictationLanguage.allCases {
            let words = (universalWords + (gatedWords[language] ?? [])).map(NSRegularExpression.escapedPattern(for:))
            let alternatives = (words + universalPatterns).joined(separator: "|")
            let pattern = "(?<![\\p{L}\\p{N}_'’-])(?:\(alternatives))(?![\\p{L}\\p{N}_'’-])[,.]?"
            result[language] = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        }
        return result
    }()

    /// A capitalised filler is replaced by this, so the next word can take over the capital.
    private static let capitalMarker: Character = "\u{1}"
    private static let plainMarker: Character = "\u{2}"

    static func removeFillers(_ text: String, language: DictationLanguage) -> String {
        guard let expression = expressions[language] else { return text }
        let whole = NSRange(text.startIndex..., in: text)
        let matches = expression.matches(in: text, range: whole)
        guard !matches.isEmpty else { return text }

        var marked = text as NSString
        for match in matches.reversed() {
            let token = marked.substring(with: match.range)
            let before = marked.substring(to: match.range.location)
            let capitalised = token.first?.isUppercase == true && opensSentence(before)
            var replacement = String(capitalised ? capitalMarker : plainMarker)
            // A full stop that ended the sentence stays when words came before it in the same sentence: "we go um." is "we go."
            if token.hasSuffix("."), endsMidSentence(before) { replacement += "." }
            marked = marked.replacingCharacters(in: match.range, with: replacement) as NSString
        }
        return tidy(marked as String)
    }

    /// True at the start of the text and after a full stop, question mark or exclamation mark.
    private static func opensSentence(_ before: String) -> Bool {
        guard let last = before.last(where: { !$0.isWhitespace && $0 != capitalMarker && $0 != plainMarker }) else { return true }
        return ".!?…".contains(last)
    }

    /// True when the last thing before the filler is a word, not the end of a sentence or the start of the text.
    private static func endsMidSentence(_ before: String) -> Bool {
        guard let last = before.last(where: { !$0.isWhitespace && $0 != capitalMarker && $0 != plainMarker }) else { return false }
        return last.isLetter || last.isNumber
    }

    /// Takes the markers out, hands a removed capital to the next word, and closes the gaps the removal left.
    private static func tidy(_ marked: String) -> String {
        var characters: [Character] = []
        var capitalNext = false
        for character in marked {
            if character == capitalMarker { capitalNext = true; continue }
            if character == plainMarker { continue }
            if capitalNext, character.isLetter {
                characters.append(contentsOf: String(character).uppercased())
                capitalNext = false
            } else {
                if capitalNext, character.isNumber { capitalNext = false }
                characters.append(character)
            }
        }
        var text = String(characters)
        for (pattern, template) in gaps {
            text = text.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Cleanups that run only after something was removed, in order.
    private static let gaps: [(String, String)] = [
        ("[ \\t]{2,}", " "),
        (" +([,.;:!?])", "$1"),
        ("^[\\s,;]+", ""),
        (",(?:\\s*,)+", ","),
        (",\\s*([.!?])", "$1"),
        ("[\\s,;]+$", ""),
    ]

    // MARK: Stutters

    /// A word said three or more times in a row becomes one. Two repeats stay, because "no no" and "very very" are on purpose.
    static func collapseStutters(_ text: String) -> String {
        let words = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard words.count >= 3 else { return text }
        var kept: [String] = []
        var index = 0
        var changed = false
        while index < words.count {
            let key = Self.key(words[index])
            var end = index + 1
            while !key.isEmpty, end < words.count, Self.key(words[end]) == key { end += 1 }
            if end - index >= 3 {
                // The run keeps its first word, with the punctuation that opened it and the punctuation that closed the run.
                let head = words[index].prefix { !$0.isLetter && !$0.isNumber }
                let tail = words[end - 1].reversed().prefix { !$0.isLetter && !$0.isNumber }.reversed()
                kept.append(String(head) + Self.bare(words[index]) + String(tail))
                changed = true
            } else {
                kept.append(contentsOf: words[index..<end])
            }
            index = end
        }
        return changed ? kept.joined(separator: " ") : text
    }

    /// The word without the punctuation around it, in lower case, to compare two repeats.
    private static func key(_ word: String) -> String { bare(word).lowercased() }

    private static func bare(_ word: String) -> String {
        word.trimmingCharacters(in: CharacterSet.letters.union(.decimalDigits).inverted)
    }
}
