import Foundation

/// Finds "Hey <pet name>" at the start of what the speech model heard, and returns what was said after it.
///
/// The phrase must open the utterance. The bare name, or "hey ghost" in the middle of a sentence, is not a wake-up, because in an
/// office those happen all day. The pet's name is free text, so each word of it is compared with a little tolerance: a name of five
/// letters or more may differ by one letter, since a speech model spells an unusual name the way it sounds. Shorter names must match
/// exactly, because one wrong letter turns them into another word.
package enum WakePhrase {
    package struct Match: Equatable {
        /// What followed the phrase, in the words the model wrote, or "" when the user only said the phrase.
        package var rest: String
    }

    /// What a speech model writes for "hey".
    private static let greetings: Set<String> = ["hey", "hay"]

    package static func match(_ heard: String, petName: String) -> Match? {
        let name = words(in: petName).map(\.text)
        guard !name.isEmpty else { return nil }
        let spoken = words(in: heard)
        guard spoken.count >= 1 + name.count, greetings.contains(spoken[0].text) else { return nil }
        for (index, expected) in name.enumerated() where !sameWord(spoken[index + 1].text, expected) { return nil }
        let end = spoken[name.count].range.upperBound
        // The comma or dash after the phrase is not part of the message, but a question mark at its end is.
        let rest = heard[end...].drop { $0.isWhitespace || $0.isPunctuation || $0.isSymbol }
        return Match(rest: rest.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private struct Word {
        var text: String
        var range: Range<String.Index>
    }

    /// The words of `text`, lowercased and without accents, with where each one ends in the original. An apostrophe inside a word
    /// stays, so "what's" is one word.
    private static func words(in text: String) -> [Word] {
        var result: [Word] = []
        var start: String.Index?
        var index = text.startIndex
        func close(at end: String.Index) {
            guard let from = start else { return }
            let raw = String(text[from..<end])
            let folded = raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
                .replacingOccurrences(of: "\u{2019}", with: "'")
            result.append(Word(text: folded, range: from..<end))
            start = nil
        }
        while index < text.endIndex {
            let character = text[index]
            let next = text.index(after: index)
            let inWord = character.isLetter || character.isNumber
                || ((character == "'" || character == "\u{2019}") && start != nil && next < text.endIndex && text[next].isLetter)
            if inWord {
                if start == nil { start = index }
            } else {
                close(at: index)
            }
            index = next
        }
        close(at: text.endIndex)
        return result
    }

    private static func sameWord(_ heard: String, _ expected: String) -> Bool {
        if heard == expected { return true }
        guard expected.count >= 5, abs(heard.count - expected.count) <= 1 else { return false }
        return editDistance(Array(heard), Array(expected)) <= 1
    }

    private static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        var previous = Array(0...b.count)
        for i in 1...max(a.count, 1) where i <= a.count {
            var row = [i]
            for j in 1...max(b.count, 1) where j <= b.count {
                row.append(min(previous[j] + 1, row[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)))
            }
            previous = row
        }
        return previous[b.count]
    }
}
