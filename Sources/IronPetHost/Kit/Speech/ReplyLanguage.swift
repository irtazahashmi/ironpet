import Foundation

/// The language tag Supertonic-3 wants with a text, for a computer without Apple's language recognizer. It counts common short words of
/// each language in the text and answers a tag only when one language clearly leads. Otherwise it answers `na`, which Supertonic
/// documents as language-agnostic, so a wrong guess cannot happen for a text this cannot tell. Serbian is spoken with the Croatian
/// voice (`hr`), after the text is in Latin script.
package enum ReplyLanguage {
    private static let words: [String: Set<String>] = [
        "en": ["the", "and", "is", "are", "to", "of", "that", "it", "you", "for", "with", "this", "have", "not", "was", "your"],
        "de": ["der", "die", "das", "und", "ist", "nicht", "ich", "zu", "mit", "ein", "eine", "auch", "für", "auf", "sie", "wir"],
        "fr": ["le", "la", "les", "des", "est", "et", "une", "que", "pour", "pas", "vous", "dans", "qui", "sur", "avec", "je"],
        "es": ["el", "los", "las", "es", "una", "que", "por", "para", "con", "no", "del", "se", "pero", "como", "muy", "está"],
        "it": ["il", "gli", "che", "non", "per", "una", "con", "sono", "della", "questo", "anche", "come", "più", "ma", "ho", "è"],
        "pt": ["os", "as", "uma", "que", "não", "para", "com", "por", "mais", "como", "está", "são", "você", "isso", "tem", "mas"],
        "nl": ["het", "een", "van", "en", "niet", "ik", "je", "dat", "met", "zijn", "voor", "ook", "maar", "wat", "dit", "deze"],
        "hr": ["je", "i", "se", "da", "za", "na", "su", "ne", "što", "sam", "li", "ali", "ovo", "kao", "bi", "će", "nije", "samo"],
        "pl": ["nie", "jest", "się", "na", "to", "że", "co", "jak", "ale", "dla", "tak", "czy", "już", "tylko", "jestem", "który"],
    ]

    package static func tag(for text: String) -> String {
        let tokens = text.lowercased().split { !$0.isLetter }.map(String.init)
        guard tokens.count >= 3 else { return "na" }
        let scores = words.mapValues { set in tokens.reduce(0) { $0 + (set.contains($1) ? 1 : 0) } }
        let ranked = scores.sorted { $0.value > $1.value }
        guard let best = ranked.first, best.value >= 2, best.value > (ranked.dropFirst().first?.value ?? 0) else { return "na" }
        return best.key
    }

    /// The tag for a language a transcript or a person named: `sr` becomes `hr`, and a language Supertonic does not speak becomes `na`.
    package static func tag(forCode code: String) -> String {
        let value = code.lowercased()
        if value == "sr" || value == "bs" { return "hr" }
        return supported.contains(value) ? value : "na"
    }

    package static let supported: Set<String> = [
        "en", "ko", "ja", "ar", "bg", "cs", "da", "de", "el", "es", "et", "fi", "fr", "hi", "hr", "hu", "id", "it", "lt", "lv", "nl", "pl", "pt",
        "ro", "ru", "sk", "sl", "sv", "tr", "uk", "vi",
    ]
}
