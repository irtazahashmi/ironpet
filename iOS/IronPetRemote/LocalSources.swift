import Foundation
import IronPetKit

/// An event source that never sends. The phone's own Inbox and Memory use it where a computer's would use the socket.
struct NoEvents: EventSignalSource {
    func signals() -> AsyncStream<EventSignal> { AsyncStream { $0.finish() } }
}

/// What the phone says when a tap needs a Mac that does not answer. Inbox, memory and alert edits wait in the queue; automation actions and dashboard taps cannot.
enum NeedsMac {
    static let message = "This needs the Mac and cannot wait for a sync. Nothing changed."
    /// The notice for a change that failed because the Mac did not answer.
    static let unreachable = "This needs your Mac, and it can't be reached now. Try again when it is back."
}

/// The cached inbox of the server, shaped as the server's items so the Inbox screen shows it unchanged. Reads come from the cache, and
/// a change writes the cache row at once and queues the edit for the server (`PhoneEdits`).
struct LocalInboxSource {
    /// Where the Add and Edit form saves while the Inbox shows the cache.
    let editor: any InboxEditBackend

    private let local: CachedInboxRemote
    private let edits: PhoneEdits

    init(database: PhoneCacheDatabase, edits: PhoneEdits) {
        local = CachedInboxRemote(database: database)
        self.edits = edits
        editor = edits
    }

    func items() async -> [RemoteSuggestion] {
        let entries = (try? await local.entries()) ?? []
        return entries.map { RemoteSuggestion($0) }
    }

    /// Puts an item this phone marked done back in the list. It comes back under a new id.
    func reopen(_ id: String) async throws -> RemoteSuggestion { RemoteSuggestion(try edits.reopen(id: id)) }

    /// The items this phone marked done since local midnight, newest first.
    func resolvedToday() async -> [InboxResolvedEntry] { (try? await local.resolvedToday()) ?? [] }

    func done(_ id: String) async throws { try edits.markDone(id: id) }
    func remove(_ id: String) async throws { try edits.remove(id: id) }
}

/// The cached memory of the server, shaped as the server's pages and facts so the Memory screen shows it unchanged. A fact is one line
/// of a page. A change writes the cache and queues the edit.
struct LocalMemorySource {
    let memory: CachedMemory
    let edits: PhoneEdits

    func list(filter: RemoteMemoryFilter, query: String) -> RemoteMemoryList {
        // The cache lists every page as a topic, as the Mac files a page written by title.
        let pages = (filter == .all || filter == .topics) ? ((try? memory.pages()) ?? []) : []
        let words = query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        let rows = pages.compactMap { page -> RemoteMemoryRow? in
            let inName = words.allSatisfy { page.name.lowercased().contains($0) }
            let inFact = !inName && words.allSatisfy { word in page.facts.contains { $0.lowercased().contains(word) } }
            guard words.isEmpty || inName || inFact else { return nil }
            return RemoteMemoryRow(id: page.id, type: "topic", typeLabel: "Topic", name: page.name, summary: page.facts.first ?? "",
                                   factCount: page.facts.count, matchedInFact: inFact)
        }
        let label = rows.count == 1 ? "1 page" : "\(rows.count) pages"
        return RemoteMemoryList(pages: rows, total: pages.count, countLabel: label, otherMatches: [:])
    }

    func page(_ id: String) -> RemoteMemoryPage? {
        guard let page = try? memory.pages().first(where: { $0.id == id }) else { return nil }
        // A fact's id is its ref in the sync log, so a forget or a pin names the same fact on the server.
        let claims = (try? memory.claims(of: page.id)) ?? []
        let facts = claims.map { RemoteMemoryFact(id: $0.ref, text: $0.text, date: $0.date, pinned: $0.pinned, sources: []) }
        return RemoteMemoryPage(id: page.id, type: "topic", typeLabel: "Topic", title: page.name, facts: facts)
    }

    func forgetPage(_ id: String) { try? edits.delete(page: id) }

    /// False when the fact is not in the cache any more.
    @discardableResult
    func forgetFact(_ id: String) -> Bool { (try? edits.forget(claim: id)) != nil }

    @discardableResult
    func pinFact(_ id: String, pinned: Bool) -> Bool { (try? edits.pin(claim: id, pinned: pinned)) != nil }

    /// Adds a note to the page with this id. Throws a sentence for the form when the note is empty, too long or already on the page.
    @discardableResult
    func addNote(_ text: String, toPage id: String) throws -> String { try edits.addNote(text, toPage: id) }

    /// Adds a note to the page with this title. The server has the page, or the note is refused with a sentence. Returns the page's id.
    @discardableResult
    func addNote(_ text: String, title: String) throws -> String { try edits.addNote(text, title: title) }

    func editFact(_ id: String, to text: String) throws { try edits.editNote(ref: id, to: text) }
}
