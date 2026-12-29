import Foundation
import IronPetKit

/// An event source that never sends. The phone's own Inbox and Memory use it where a computer's would use the socket.
struct NoEvents: EventSignalSource {
    func signals() -> AsyncStream<EventSignal> { AsyncStream { $0.finish() } }
}

/// What the phone says when a tap needs a Mac that does not answer. Memory edits sync later; automation actions and dashboard taps cannot.
enum NeedsMac {
    static let message = "This needs the Mac and cannot wait for a sync. Nothing changed."
}

/// The phone's own inbox, shaped as the Mac's items so the Inbox screen shows it unchanged. It is what the Inbox shows when no computer
/// answers: the items the phone's agent added and those synced from a computer.
struct LocalInboxSource {
    let inbox: PhoneInbox
    /// Where the Add and Edit form saves while the Inbox shows the phone's own copy: the phone's database, as a paired Mac's inbox would.
    let editor: any InboxEditBackend

    private let local: LocalInboxRemote

    init(inbox: PhoneInbox, database: StandaloneDatabase) {
        self.inbox = inbox
        local = LocalInboxRemote(database: database)
        editor = local
    }

    func items() async -> [RemoteSuggestion] {
        let entries = (try? await inbox.entries()) ?? []
        return entries.map { RemoteSuggestion($0) }
    }

    /// Puts an item this phone marked done back in the list. It comes back under a new id.
    func reopen(_ id: String) async throws -> RemoteSuggestion { RemoteSuggestion(try await local.reopen(id: id)) }

    /// The items this phone marked done since local midnight, newest first.
    func resolvedToday() async -> [InboxResolvedEntry] { (try? await local.resolvedToday()) ?? [] }

    func done(_ id: String) async throws { try await inbox.done(id) }
    func remove(_ id: String) async throws { try await inbox.remove(id, note: nil) }
}

/// The phone's own memory, shaped as the Mac's pages and facts so the Memory screen shows it unchanged. A fact is one line of a page.
struct LocalMemorySource {
    let memory: LocalMemory

    func list(filter: RemoteMemoryFilter, query: String) -> RemoteMemoryList {
        // The phone's pages are all topics, as the Mac files a page written by title.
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
        // A fact's id is its ref in the sync log, so a forget or a pin names the same fact on the Mac.
        let claims = (try? memory.claims(of: page.id)) ?? []
        let facts = claims.map { RemoteMemoryFact(id: $0.ref, text: $0.text, date: $0.date, pinned: $0.pinned, sources: []) }
        return RemoteMemoryPage(id: page.id, type: "topic", typeLabel: "Topic", title: page.name, facts: facts)
    }

    func forgetPage(_ id: String) { try? memory.delete(id: id) }

    /// False when the fact is not on the phone any more.
    @discardableResult
    func forgetFact(_ id: String) -> Bool { (try? memory.forget(claim: id)) != nil }

    @discardableResult
    func pinFact(_ id: String, pinned: Bool) -> Bool { (try? memory.pin(claim: id, pinned: pinned)) != nil }

    /// Adds a note to the page with this id. Throws a sentence for the form when the note is empty, too long or already on the page.
    @discardableResult
    func addNote(_ text: String, toPage id: String) throws -> String { try memory.add(note: text, toPage: id) }

    /// Adds a note to the page with this title, which becomes a topic page when it is new. Returns the page's id.
    @discardableResult
    func addNote(_ text: String, title: String) throws -> String { try memory.add(note: text, title: title).page }

    func editFact(_ id: String, to text: String) throws { try memory.edit(claim: id, to: text) }
}
