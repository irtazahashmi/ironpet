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

    /// The phone's own memory. It shows when no computer is paired (`localOnly`) or when the paired Mac does not answer.
    @ObservationIgnored var local: LocalMemorySource?
    @ObservationIgnored var localOnly = false
    @ObservationIgnored private var showsLocal = false

    override func reload() async {
        let chip = filter, text = query
        if localOnly, let local {
            showsLocal = true
            list = local.list(filter: chip, query: text)
            loaded = true
            return
        }
        if let fresh = await run({ try await self.client.memory(filter: chip, query: text) }), chip == filter, text == query {
            showsLocal = false
            list = fresh
        } else if let local, lastError.map(RequestRetry.isTransient) ?? false, chip == filter, text == query {
            showsLocal = true
            list = local.list(filter: chip, query: text)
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

    /// With the Mac away, a pin or a forget writes to the phone's database at once and the next sync carries it to the Mac.
    func pin(_ fact: RemoteMemoryFact, on page: String) async {
        if showsLocal, let local {
            local.pinFact(fact.id, pinned: !fact.pinned)
            await loadPage(page)
            await reload()
            return
        }
        guard await run({ try await self.client.pinMemoryFact(id: fact.id, pinned: !fact.pinned) }) != nil else { return }
        await loadPage(page)
        await reload()
    }

    func forget(_ fact: RemoteMemoryFact, on page: String) async {
        if showsLocal, let local {
            local.forgetFact(fact.id)
            await loadPage(page)
            await reload()
            return
        }
        guard await run({ try await self.client.forgetMemoryFact(id: fact.id) }) != nil else { return }
        await loadPage(page)
        await reload()
    }

    /// Whether the facts on screen come from the phone's own copy. Edit needs that, because a fact the paired Mac shows has an id the
    /// phone's copy does not hold. Adding a note switches the screen to the phone's copy, so Edit works after it.
    var canEdit: Bool { showsLocal && local != nil }

    /// Adds a note to the phone's own copy, which sync sends to the Mac later. Returns nil when it is saved, otherwise the sentence for
    /// the form. A page is named by `page` (the id of the open page) or, for a new one, by `title`. The list then shows the phone's copy,
    /// so the note is there at once even while a Mac answers.
    func addNote(_ text: String, page: String?, title: String) async -> String? {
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

    /// Changes the text of a fact in the phone's own copy. Returns nil when it is saved, otherwise the sentence for the form.
    func editFact(_ fact: RemoteMemoryFact, to text: String, on page: String) async -> String? {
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
        if showsLocal, let local {
            local.forgetPage(id)
            pages[id] = nil
            forgottenPages.insert(id)
            await reload()
            return
        }
        guard await run({ try await self.client.forgetMemoryPage(id: id) }) != nil else { return }
        pages[id] = nil
        forgottenPages.insert(id)
        await reload()
    }
}

extension RemoteMemoryFact {
    /// "25 Nov 2026" for a `yyyy-MM-dd` date, empty for a note without one.
    var dateText: String { MemoryDay.parse(date)?.formatted(.dateTime.day().month(.abbreviated).year()) ?? date }
}
