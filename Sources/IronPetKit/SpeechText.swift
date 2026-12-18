import Foundation
#if canImport(NaturalLanguage)
import NaturalLanguage
#endif

/// Turns a markdown reply into the text Ghost reads aloud: prose only, in short chunks so the first one can play
/// while the next is synthesized.
package enum SpeechText {
    /// About a minute of speech. Reading stops at the end of the sentence that reaches it.
    package static let maxCharacters = 900
    /// Chunks after the first are grouped up to about this length; the first is one sentence so speech starts soon.
    package static let chunkCharacters = 220

    package static func chunks(of markdown: String, limit: Int = maxCharacters) -> [String] {
        var sentences: [String] = []
        var total = 0
        blocks: for text in spokenBlocks(of: markdown) {
            for sentence in self.sentences(in: text) {
                guard total < limit else { break blocks }
                // A single run-on sentence must not blow through the limit on its own.
                let kept = sentence.count > limit ? truncated(sentence, to: limit) : sentence
                sentences.append(kept)
                total += kept.count + 1
            }
        }
        guard let first = sentences.first else { return [] }
        var chunks = [first]
        var current = ""
        for sentence in sentences.dropFirst() {
            if !current.isEmpty, current.count + sentence.count + 1 > chunkCharacters {
                chunks.append(current)
                current = ""
            }
            current = current.isEmpty ? sentence : current + " " + sentence
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    /// A reply still being written: the sentences that are complete in `buffer`, and the text left over that may still
    /// grow. With `final`, nothing is left over. Each sentence is cleaned as `chunks(of:)` cleans prose.
    package static func completeSentences(_ buffer: String, final: Bool) -> (sentences: [String], rest: String) {
        var lines = buffer.components(separatedBy: "\n")
        // Markup is removed before the tail is split, so a marker opened in one sentence and closed in the next goes from both.
        let tail = stripMarkup(lines.removeLast())
        var done = lines.flatMap { prose(of: $0) }
        let parts = sentences(in: tail)
        // The last sentence of the tail may still be growing, unless the text ends with its punctuation.
        let endsSentence = tail.trimmingCharacters(in: .whitespaces).last.map { ".!?".contains($0) } ?? false
        if final || endsSentence {
            done += parts.flatMap { prose(of: $0) }
            return (done, "")
        }
        done += parts.dropLast().flatMap { prose(of: $0) }
        return (done, parts.last ?? "")
    }

    /// Cleaned prose of a piece of text, one entry per sentence.
    private static func prose(of text: String) -> [String] {
        spokenBlocks(of: text).flatMap { sentences(in: $0) }
    }

    /// Headings, paragraphs, quotes and list items, with inline markup removed. Code, tables and rules are skipped:
    /// read aloud they are noise.
    package static func spokenBlocks(of markdown: String) -> [String] {
        func spoken(_ text: String) -> String { clean(stripMarkup(text)) }
        return ChatMarkdown.parse(markdown).flatMap { block -> [String] in
            switch block {
            case .paragraph(let text), .quote(let text):
                return [spoken(text)]
            case .heading(_, let text):
                // A heading or item without closing punctuation still gets a pause before the next one.
                return [ending(spoken(text))]
            case .list(_, let items):
                return items.map { ending(spoken($0.task?.text ?? $0.text)) }
            case .code, .table, .rule:
                return []
            }
        }.filter(hasWord)
    }

    /// A sentence with no letter or digit, such as "." or ":" left behind by a removed path, is not read.
    private static func hasWord(_ text: String) -> Bool { text.contains { $0.isLetter || $0.isNumber } }

    /// Inline markdown and HTML removed, the text inside kept: `**bold**`, `__bold__`, `*italic*`, `_italic_`, `~~strike~~`,
    /// `[text](url)` (the text stays), images (dropped) and HTML tags. A code span in backticks stays only when it reads as prose,
    /// one to four plain words of at most 40 characters in all ("`Desktop control`"). A path, a file name, an identifier, a command
    /// or a hash in backticks is dropped. A marker with no partner, such as one whose closing half has not streamed in yet, is removed
    /// too. An asterisk or underscore inside a word or standing alone ("5 * 3", "snake_case") is prose and stays.
    package static func stripMarkup(_ text: String) -> String {
        var result = stripCodeSpans(text)
        for (pattern, template) in markupPatterns {
            result = pattern.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: template)
        }
        return result
    }

    private static let markupPatterns: [(NSRegularExpression, String)] = [
        (#"!\[[^\]]*\]\([^)]*\)"#, ""),
        (#"\[([^\]]*)\]\([^)]*\)"#, "$1"),
        (#"</?[A-Za-z][A-Za-z0-9-]*(?:\s+[\w:-]+\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+))*\s*/?>"#, ""),
        (#"(?<![\w*])\*\*(?=\S)(.+?)(?<=\S)\*\*(?![\w*])"#, "$1"),
        (#"(?<!\w)__(?=\S)(.+?)(?<=\S)__(?!\w)"#, "$1"),
        (#"~~(?=\S)(.+?)(?<=\S)~~"#, "$1"),
        (#"(?<![\w*])\*(?=[^\s*])([^*]+?)(?<=[^\s*])\*(?![\w*])"#, "$1"),
        (#"(?<!\w)_(?=[^\s_])([^_]+?)(?<=[^\s_])_(?!\w)"#, "$1"),
        // Unpaired markers: an opening one before a word, a closing one after a word.
        (#"(?<![\w*])(\*\*|\*|__|_|~~)(?=[^\s*_~])"#, ""),
        (#"(?<=[^\s*_~])(\*\*|\*|__|~~)(?![\w*])"#, ""),
        (#"`"#, ""),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    private static let codeSpan = try! NSRegularExpression(pattern: "`([^`]*)`")

    private static func stripCodeSpans(_ text: String) -> String {
        guard text.contains("`") else { return text }
        let source = text as NSString
        var result = ""
        var last = 0
        for match in codeSpan.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            result += source.substring(with: NSRange(location: last, length: match.range.location - last))
            let inner = source.substring(with: match.range(at: 1))
            if readsAsProse(inner) { result += inner }
            last = match.range.location + match.range.length
        }
        return result + source.substring(from: last)
    }

    /// One to four words of letters, with a single inner "-" or apostrophe, separated by single spaces, at most 40 characters.
    private static func readsAsProse(_ text: String) -> Bool {
        guard text.count <= 40 else { return false }
        let words = text.split(separator: " ", omittingEmptySubsequences: false)
        guard (1...4).contains(words.count) else { return false }
        return words.allSatisfy { word in
            guard let first = word.first, let last = word.last, first.isLetter, last.isLetter else { return false }
            var previousJoiner = false
            for character in word {
                let joiner = "-'\u{2019}".contains(character)
                if joiner ? previousJoiner : !character.isLetter { return false }
                previousJoiner = joiner
            }
            return true
        }
    }

    private static let bareURL = try! NSRegularExpression(pattern: #"https?://\S+"#)

    /// Links and paths in bare text. Each starts at the start of a token and ends on a word character or "/", so the full stop of
    /// the sentence stays. No pattern nests a quantifier, as this runs on every streamed character.
    private static let bareLocations: [NSRegularExpression] = [
        #"(?<![^\s(])www\.\S*[\w/]"#,
        #"(?<![^\s(])(?:[A-Za-z0-9-]+\.)+[A-Za-z]{2,}/(?:\S*[\w/])?"#,
        #"(?<![^\s(])(?:~|\.{1,2})?/\S*[\w/]"#,
        #"(?<![^\s(])[^\s/]+/[^\s/]+/(?:\S*[\w/])?"#,
        #"(?<![^\s(])[\w-]+(?:\.[A-Za-z]\w*)+:\d+(?::\d+)?"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    private static let spaceBeforePunctuation = try! NSRegularExpression(pattern: #" +([.,;:!?])"#)
    private static let emptyParentheses = try! NSRegularExpression(pattern: #"\(\s*\)"#)

    package static func clean(_ text: String) -> String {
        var result = text
        for expression in [bareURL] + bareLocations {
            result = expression.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "")
        }
        result = emptyParentheses.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "")
        result = result.filter { !isEmoji($0) }.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return spaceBeforePunctuation.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: "$1")
    }

    /// Emoji are read out by name ("ghost", "party popper"), so they are dropped. Digits, `#` and `*` also carry the
    /// emoji property, so a lone scalar counts only when it shows as emoji by default.
    private static func isEmoji(_ character: Character) -> Bool {
        guard let first = character.unicodeScalars.first else { return false }
        return first.properties.isEmojiPresentation || (first.properties.isEmoji && character.unicodeScalars.count > 1)
    }

    private static func ending(_ text: String) -> String {
        guard let last = text.last, !".!?:;".contains(last) else { return text }
        return text + "."
    }

    private static func sentences(in text: String) -> [String] {
        #if canImport(NaturalLanguage)
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var result: [String] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let sentence = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            if hasWord(sentence) { result.append(sentence) }
            return true
        }
        return result
        #else
        // Without NaturalLanguage a sentence ends at ".", "!" or "?" followed by white space, or at the end of the text.
        var result: [String] = []
        var current = ""
        var previous: Character?
        for character in text {
            if character.isWhitespace, let previous, ".!?".contains(previous) {
                let sentence = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if hasWord(sentence) { result.append(sentence) }
                current = ""
            } else {
                current.append(character)
            }
            previous = character
        }
        let rest = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if hasWord(rest) { result.append(rest) }
        return result
        #endif
    }

    private static func truncated(_ sentence: String, to limit: Int) -> String {
        let prefix = sentence.prefix(limit)
        guard let space = prefix.lastIndex(of: " ") else { return String(prefix) }
        return String(prefix[..<space]) + "…"
    }
}
