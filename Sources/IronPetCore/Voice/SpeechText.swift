import Foundation
import IronPetKit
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
        }.filter { !$0.isEmpty }
    }

    /// Inline markdown and HTML removed, the text inside kept: `**bold**`, `__bold__`, `*italic*`, `_italic_`, `~~strike~~`,
    /// `` `code` ``, `[text](url)` (the text stays), images (dropped) and HTML tags. A marker with no partner, such as one whose
    /// closing half has not streamed in yet, is removed too. An asterisk or underscore inside a word or standing alone
    /// ("5 * 3", "snake_case") is prose and stays.
    package static func stripMarkup(_ text: String) -> String {
        var result = text
        for (pattern, template) in markupPatterns {
            result = pattern.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: template)
        }
        return result
    }

    private static let markupPatterns: [(NSRegularExpression, String)] = [
        (#"!\[[^\]]*\]\([^)]*\)"#, ""),
        (#"\[([^\]]*)\]\([^)]*\)"#, "$1"),
        (#"`([^`]*)`"#, "$1"),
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

    private static let bareURL = try! NSRegularExpression(pattern: #"https?://\S+"#)

    package static func clean(_ text: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        let withoutURLs = bareURL.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        return withoutURLs.filter { !isEmoji($0) }.split(whereSeparator: \.isWhitespace).joined(separator: " ")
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
            if !sentence.isEmpty { result.append(sentence) }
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
                if !sentence.isEmpty { result.append(sentence) }
                current = ""
            } else {
                current.append(character)
            }
            previous = character
        }
        let rest = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rest.isEmpty { result.append(rest) }
        return result
        #endif
    }

    private static func truncated(_ sentence: String, to limit: Int) -> String {
        let prefix = sentence.prefix(limit)
        guard let space = prefix.lastIndex(of: " ") else { return String(prefix) }
        return String(prefix[..<space]) + "…"
    }
}
