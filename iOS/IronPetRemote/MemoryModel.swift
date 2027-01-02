import Foundation
import IronPetKit
import Observation

/// The Memory screen: the list for a chip and a search, and the pages opened from it. The Mac decides what matches (the same rule as its
/// own Memory section), so the phone sends the chip and the text and shows what comes back.
@MainActor @Observable
final class MemoryModel: SocketModel {
    var filter: RemoteMemoryFilter = .all
    /// What the search field holds. The view reloads 250 ms after it stops changing.
    var query = ""
    private(set) var list: RemoteMemoryList?
    /// Pages already read, by id, so Back shows a page at once.
    private(set) var pages: [String: RemoteMemoryPage] = [:]
    /// Pages that were forgotten from the phone, so an open screen can close.
    private(set) var forgottenPages: Set<String> = []

    static let debounce: Duration = .milliseconds(250)

    /// The phone's cache of the memory. It shows when the server does not answer and while edits wait in the queue, so they show at once.
    @ObservationIgnored var local: LocalMemorySource?
    @ObservationIgnored private var showsLocal = false

    override func reload() async {
        let chip = filter, text = query
        if let local, hasWaitingEdits() {
            showsLocal = true
            list = local.list(filter: chip, query: text)
            loaded = true
            return
        }
        if let fresh = await run({ try await self.client.memory(filter: chip, query: text) }), chip == filter, text == query {
            showsLocal = false
            list = fresh
        } else if let local, couldNotReach, chip == filter, text == query {
            showsLocal = true
            list = local.list(filter: chip, query: text)
            loaded = true
        }
    }

    /// Selecting the chip that is already selected returns to All.
    func select(_ chip: RemoteMemoryFilter) async {
        filter = (chip == filter) ? .all : chip
        await reload()
    }

    /// Reads the page again, whether or not it is cached.
    func loadPage(_ id: String) async {
        if showsLocal, let local {
            if let page = local.page(id) { pages[id] = page }
            return
        }
        if let page = await run({ try await self.client.memoryPage(id: id) }) { pages[id] = page }
    }

    /// A pin or a forget goes to the server. When the server does not answer, it writes to the phone's database at once and the queue
    /// carries it to the server. The server's fact ids are the refs of the cache, so the same id names the fact in both.
    func pin(_ fact: RemoteMemoryFact, on page: String) async {
        if !showsLocal, await run({ try await self.client.pinMemoryFact(id: fact.id, pinned: !fact.pinned) }) != nil {
            await loadPage(page)
            await reload()
            return
        }
        guard let local, showsLocal || couldNotReach else { return }
        showsLocal = true
        local.pinFact(fact.id, pinned: !fact.pinned)
        await loadPage(page)
        await reload()
    }

    func forget(_ fact: RemoteMemoryFact, on page: String) async {
        if !showsLocal, await run({ try await self.client.forgetMemoryFact(id: fact.id) }) != nil {
            await loadPage(page)
            await reload()
            return
        }
        guard let local, showsLocal || couldNotReach else { return }
        showsLocal = true
        local.forgetFact(fact.id)
        await loadPage(page)
        await reload()
    }

    /// Whether a note can be added or edited. With the server answering they go to it. Without, they are written to the phone's database
    /// and the queue sends them later; a fact the cache does not hold yet is refused with a sentence in the form.
    var canEdit: Bool { local != nil }

    /// Adds a note. Returns nil when it is saved, otherwise the sentence for the form. A page is named by `page` (the id of the open page)
    /// or, for a new one, by `title`. A note made through the cache shows at once, and the queue sends it when the server answers.
    func addNote(_ text: String, page: String?, title: String) async -> String? {
        // A note on a page the server shows goes to the server. A new page by title, and a server that does not answer, use the cache and the queue.
        if let page, !showsLocal {
            if await run({ try await self.client.addMemoryNote(page: page, text: text) }) != nil {
                await loadPage(page)
                await reload()
                return nil
            }
            if !couldNotReach { return errorMessage ?? lastError?.localizedDescription }
        }
        guard let local else { return "This phone cannot keep notes yet." }
        do {
            let id: String
            if let page {
                try local.addNote(text, toPage: page)
                id = page
            } else {
                id = try local.addNote(text, title: title)
            }
            showSaved(local, page: id)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Changes the text of a fact. It goes to the server, or to the cache and the queue when the server does not answer. Returns nil when it is saved, otherwise the sentence for the form.
    func editFact(_ fact: RemoteMemoryFact, to text: String, on page: String) async -> String? {
        if !showsLocal {
            if await run({ try await self.client.editMemoryNote(ref: fact.id, text: text) }) != nil {
                await loadPage(page)
                await reload()
                return nil
            }
            if !couldNotReach { return errorMessage ?? lastError?.localizedDescription }
        }
        guard let local else { return "This phone cannot keep notes yet." }
        do {
            try local.editFact(fact.id, to: text)
            showSaved(local, page: page)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private func showSaved(_ local: LocalMemorySource, page: String) {
        showsLocal = true
        if let fresh = local.page(page) { pages[page] = fresh }
        list = local.list(filter: filter, query: query)
        loaded = true
    }

    func forgetPage(_ id: String) async {
        let sent: Void? = showsLocal ? nil : await run { try await self.client.forgetMemoryPage(id: id) }
        if sent == nil {
            guard let local, showsLocal || couldNotReach else { return }
            showsLocal = true
            local.forgetPage(id)
        }
        pages[id] = nil
        forgottenPages.insert(id)
        await reload()
    }
}

extension RemoteMemoryFact {
    /// "25 Nov 2026" for a `yyyy-MM-dd` date, empty for a note without one.
    var dateText: String { MemoryDay.parse(date)?.formatted(.dateTime.day().month(.abbreviated).year()) ?? date }
}
