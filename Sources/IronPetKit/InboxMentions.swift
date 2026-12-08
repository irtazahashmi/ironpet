import Foundation

/// A run of an inbox item's title or notes, as the Mac cut it. `page` is the `page_` ref of the memory page the words name, and is nil for
/// plain text. Joined, the runs are the text. The Mac finds the names, so an older Mac sends no runs and the phone shows plain text.
public struct RemoteTextRun: Codable, Equatable, Hashable, Sendable {
    public var text: String
    public var page: String?

    public init(text: String, page: String? = nil) {
        self.text = text
        self.page = page
    }
}

/// The address a mention opens on the phone. The Inbox turns a tap on it into the memory page.
public enum MemoryMentionLink {
    public static let scheme = "ironpet-memory"

    public static func url(page: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = "page"
        parts.queryItems = [URLQueryItem(name: "id", value: page)]
        return parts.url
    }

    /// The page ref in a mention link, or nil for any other address.
    public static func page(from url: URL) -> String? {
        guard url.scheme == scheme, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        return parts.queryItems?.first { $0.name == "id" }?.value
    }
}

extension RemoteSuggestion {
    /// The title with each mention a link and the other words unchanged. Plain when the Mac sent no runs.
    public var linkedTitle: AttributedString { Self.linked(titleRuns, fallback: title) }

    /// The notes as `shownNotes` reads them, with each mention a link.
    public var linkedNotes: AttributedString {
        guard !notesRuns.isEmpty else { return AttributedString(shownNotes) }
        return Self.linked(Self.trimmed(notesRuns), fallback: shownNotes)
    }

    /// True when the title or the notes name a memory page.
    public var hasMentions: Bool { (titleRuns + notesRuns).contains { $0.page != nil } }

    private static func linked(_ runs: [RemoteTextRun], fallback: String) -> AttributedString {
        // Runs that do not join to the text belong to another version of the item, so the plain text wins.
        guard !runs.isEmpty, runs.map(\.text).joined() == fallback else { return AttributedString(fallback) }
        var text = AttributedString()
        for run in runs {
            var piece = AttributedString(run.text)
            if let page = run.page, let url = MemoryMentionLink.url(page: page) { piece.link = url }
            text += piece
        }
        return text
    }

    /// The runs without the blank space around the whole text, as `shownNotes` trims it.
    private static func trimmed(_ runs: [RemoteTextRun]) -> [RemoteTextRun] {
        var runs = runs
        while let first = runs.first, first.page == nil {
            let rest = String(first.text.drop(while: \.isWhitespace))
            if rest.isEmpty { runs.removeFirst() } else { runs[0].text = rest; break }
        }
        while let last = runs.last, last.page == nil {
            var text = last.text
            while let end = text.last, end.isWhitespace { text.removeLast() }
            if text.isEmpty { runs.removeLast() } else { runs[runs.count - 1].text = text; break }
        }
        return runs
    }
}

/// An open inbox item a memory page lists. `id` is the item's id in the Inbox.
public struct RemoteMemoryInboxItem: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}
