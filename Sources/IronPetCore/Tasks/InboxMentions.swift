import Foundation

/// A name in an inbox item's text that is the name or an alias of one memory page.
package struct InboxMention: Equatable {
    package init(range: Range<String.Index>, page: String, ref: String) {
        self.range = range
        self.page = page
        self.ref = ref
    }

    /// The words as written, in the text that was searched.
    package let range: Range<String.Index>
    /// The id of the page.
    package let page: String
    /// The page's public `page_` ref.
    package let ref: String
}

/// The memory pages an inbox item's title and notes name. Mentions are worked out from the pages as they are now and never stored, so
/// a renamed page keeps its links (its old name is an alias), a merged page's links move to the page it was merged into, and a deleted
/// page's names are plain text again.
///
/// Matching uses `EntityMatcher`'s normalisation and its refusal to pick one of several pages. Only whole words match, so "Ana" does not
/// match inside "Banana". Nothing is rewritten: a mention is a range of the words the user wrote.
package struct InboxMentionIndex {
    /// The built-in aliases of the user's page. A plain "me" in an item is not a link.
    private static let builtIn: Set<String> = ["me", "about me"]

    private let pages: [EntityRecord]
    private let refs: [String: String]
    /// The page each name resolves to, by folded name. A name that fits more than one page is not in it.
    private let byName: [String: String]
    private let longest: Int

    /// `pages` are the ones the Memory section shows. A page it hides (a person seen once, with no facts) is not linked.
    package init(pages: [MemoryEntity]) {
        self.pages = pages.map(\.record)
        refs = Dictionary(pages.map { ($0.id, $0.ref) }, uniquingKeysWith: { first, _ in first })
        var owners: [String: Set<String>] = [:]
        for page in pages {
            for name in [page.name] + page.aliases {
                let key = EntityMatcher.fold(name)
                if key.isEmpty || (page.type == .me && Self.builtIn.contains(key)) { continue }
                owners[key, default: []].insert(page.id)
            }
        }
        // A name two pages share is ambiguous, so the matcher's own answer decides it, and a name with no single page is left out.
        let records = self.pages
        var resolved: [String: String] = [:]
        var words = 0
        for (key, ids) in owners {
            let id: String
            if ids.count == 1, let only = ids.first {
                id = only
            } else if case .found(let found) = EntityMatcher.match(name: key, in: records), ids.contains(found) {
                id = found
            } else {
                continue
            }
            resolved[key] = id
            words = max(words, key.split(separator: " ").count)
        }
        byName = resolved
        longest = words
    }

    /// The mentions in `text`, in order and not overlapping. The longest name wins where two start at the same word, so "Rabbit
    /// Checkout" is one mention and not "Rabbit" followed by "Checkout".
    package func mentions(in text: String) -> [InboxMention] {
        guard !byName.isEmpty, !text.isEmpty else { return [] }
        let words = Self.words(in: text)
        var found: [InboxMention] = []
        var i = 0
        while i < words.count {
            var matched = false
            var size = min(longest, words.count - i)
            while size > 0 {
                let window = words[i..<(i + size)]
                let key = window.map(\.folded).joined(separator: " ")
                if let id = byName[key], let ref = refs[id] {
                    found.append(InboxMention(range: window.first!.range.lowerBound..<window.last!.range.upperBound, page: id, ref: ref))
                    i += size
                    matched = true
                    break
                }
                size -= 1
            }
            if !matched { i += 1 }
        }
        return found
    }

    /// `text` cut into runs, in order, so the words of a mention are their own run with the page it names. Joined, the runs are `text`.
    package func segments(in text: String) -> [InboxTextSegment] {
        var runs: [InboxTextSegment] = []
        var cursor = text.startIndex
        for mention in mentions(in: text) {
            if cursor < mention.range.lowerBound { runs.append(InboxTextSegment(text: String(text[cursor..<mention.range.lowerBound]), page: nil)) }
            runs.append(InboxTextSegment(text: String(text[mention.range]), page: mention.page, ref: mention.ref))
            cursor = mention.range.upperBound
        }
        if cursor < text.endIndex { runs.append(InboxTextSegment(text: String(text[cursor...]), page: nil)) }
        return runs
    }

    /// Markdown for display: each mention becomes a link and the rest of the text is unchanged. A mention that holds a character Markdown
    /// reads (a bracket, a star, a backtick) is left as plain text so it cannot change how the notes render. The stored notes are not touched.
    package func markdown(_ text: String) -> String {
        segments(in: text).map { run in
            guard let page = run.page, !run.text.contains(where: { "[]()*_`\\\n".contains($0) }), let url = InboxMentionLink.url(page: page) else { return run.text }
            return "[\(run.text)](\(url.absoluteString))"
        }.joined()
    }

    /// The pages named in an item's title or notes, each once.
    package func pages(in item: TaskSuggestion) -> Set<String> {
        Set((mentions(in: item.title) + mentions(in: item.notes)).map(\.page))
    }

    /// One word of the text and how `EntityMatcher.fold` writes it. A word that folds to nothing (punctuation) is not a word.
    private struct Word {
        let range: Range<String.Index>
        let folded: String
    }

    /// The runs of letters and digits, with the range of each. A name written with a hyphen or a dot ("Rabbit-Checkout") is two words
    /// here and in `EntityMatcher.fold`, so both read the same.
    private static func words(in text: String) -> [Word] {
        var words: [Word] = []
        var start: String.Index?
        func close(at end: String.Index) {
            guard let from = start else { return }
            start = nil
            let range = from..<end
            let folded = EntityMatcher.fold(String(text[range]))
            guard !folded.isEmpty else { return }
            // A folded run can still hold a space (an accent that decomposes to a symbol), so it counts as the words it holds.
            for part in folded.split(separator: " ") { words.append(Word(range: range, folded: String(part))) }
        }
        var index = text.startIndex
        while index < text.endIndex {
            let isWordCharacter = text[index].unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
            if isWordCharacter {
                if start == nil { start = index }
            } else {
                close(at: index)
            }
            index = text.index(after: index)
        }
        close(at: text.endIndex)
        return words
    }
}

/// A run of an item's text. `page` is set when the run is a mention.
package struct InboxTextSegment: Equatable {
    package init(text: String, page: String?, ref: String? = nil) {
        self.text = text
        self.page = page
        self.ref = ref
    }

    package let text: String
    package let page: String?
    /// The page's public `page_` ref, the id the phone uses.
    package let ref: String?
}

/// The address a mention link opens. The Inbox view turns a click on it into opening that page in the Memory section.
package enum InboxMentionLink {
    package static let scheme = "ironpet-memory"

    package static func url(page: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = "page"
        parts.queryItems = [URLQueryItem(name: "id", value: page)]
        return parts.url
    }

    /// The page id in a mention link, or nil for any other address.
    package static func page(from url: URL) -> String? {
        guard url.scheme == scheme, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        return parts.queryItems?.first { $0.name == "id" }?.value
    }
}
