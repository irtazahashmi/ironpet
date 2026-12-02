import Foundation

/// Finds "Hey <pet name>" at the start of what the speech model heard, and returns what was said after it.
///
/// The phrase must open the utterance. The bare name, or "hey ghost" in the middle of a sentence, is not a wake-up, because in an
/// office those happen all day. The pet's name is free text, so each word of it is compared with a little tolerance, since a speech
/// model spells a name the way it sounds ("Bonnie" for "Bunny"). A name of five letters or more may differ by one letter. A name of
/// four letters or more also matches a word that sounds the same: same first letter, same consonants in the same order and the same
/// number of vowel groups. A name of five letters or more also matches a word of the same length with the same first and last letter
/// and two letters different ("buddy" for "Bunny"). Shorter names must match exactly, because one wrong letter turns them into
/// another word.
package enum WakePhrase {
    package struct Match: Equatable {
        /// What followed the phrase, in the words the model wrote, or "" when the user only said the phrase.
        package var rest: String
    }

    /// What a speech model writes for "hey", including the short forms it picks when the greeting is quick or soft.
    private static let greetings: Set<String> = ["hey", "hay", "hi", "a", "ay", "heh"]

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
        if expected.count >= 5, abs(heard.count - expected.count) <= 1, editDistance(Array(heard), Array(expected)) <= 1 { return true }
        if expected.count >= 4 && abs(heard.count - expected.count) <= 2 && soundsAlike(heard, expected) { return true }
        return sameShape(heard, expected)
    }

    /// A name of five letters or more also matches a word of the same length that starts and ends with the same letters and differs
    /// by at most two. The speech model writes "Hey buddy" for "Hey Bunny". "Bunch" and "bonus" end differently, so they stay out.
    private static func sameShape(_ heard: String, _ expected: String) -> Bool {
        guard expected.count >= 5, heard.count == expected.count, heard.first == expected.first, heard.last == expected.last else { return false }
        return editDistance(Array(heard), Array(expected)) <= 2
    }

    private static let vowels: Set<Character> = ["a", "e", "i", "o", "u", "y"]

    /// Whether two words sound alike: the same first letter, the same consonants in the same order (a doubled letter counts once,
    /// and h and w are silent after the first letter) and the same number of vowel groups. "bunny", "bonny" and "bonnie" agree,
    /// "bonus", "buddy" and "bin" do not.
    private static func soundsAlike(_ a: String, _ b: String) -> Bool {
        let (keyA, groupsA) = soundKey(a)
        let (keyB, groupsB) = soundKey(b)
        return keyA.count >= 2 && keyA == keyB && groupsA == groupsB
    }

    private static func soundKey(_ word: String) -> (key: String, vowelGroups: Int) {
        var key = ""
        var groups = 0
        var inVowels = false
        for (index, character) in word.enumerated() {
            if vowels.contains(character) {
                if !inVowels { groups += 1 }
                inVowels = true
                if index == 0 { key.append(character) }
                continue
            }
            inVowels = false
            if index > 0, character == "h" || character == "w" { continue }
            if key.last != character { key.append(character) }
        }
        return (key, groups)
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
