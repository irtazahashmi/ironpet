import Foundation
import IronPetKit
import Observation

/// The Inbox tab as a task list: what the Mac collected for the person (meeting follow-ups, automation finds) and what they added,
/// each one ticked, reopened, dated or removed from here. A ticked item stays in its place, crossed out, until the person leaves the tab.
@MainActor @Observable
final class InboxModel: SocketModel {
    private(set) var items: [RemoteSuggestion] = []
    /// Where the form saves. The paired Mac by default; the phone's own inbox when the Inbox screen runs over local data.
    @ObservationIgnored lazy var editor: any InboxEditBackend = client

    /// The label the list is filtered by, or nil for every item. It resets when no item has the label any more.
    var labelFilter: String?
    /// How the list is grouped. The phone keeps its own choice under `InboxGroupingStore.phoneKey`.
    var grouping: InboxGroupingMode = InboxGroupingStore(key: InboxGroupingStore.phoneKey).mode {
        didSet { InboxGroupingStore(key: InboxGroupingStore.phoneKey).mode = grouping }
    }
    /// An item a memory page's Inbox list asked to open. The Inbox tab opens its details sheet, then clears this.
    var focusItem: String?
    /// The items ticked during this visit, drawn crossed out in their place. The tick itself is written at once.
    private(set) var visit = InboxVisit<RemoteSuggestion>()
    /// What the phone or the server marked done today, newest first. Empty when the server is too old to list it.
    private(set) var resolved: [InboxResolvedEntry] = []
    /// The clock and calendar the groups and the date choices use. Tests set them.
    @ObservationIgnored var now: () -> Date = { Date() }
    @ObservationIgnored var calendar: Calendar = .current
    /// Ids the person has finished or removed. A read that was already in flight when they did it must not bring them back.
    @ObservationIgnored private var hidden: Set<String> = []
    /// The phone's cache of the inbox. It shows when the server does not answer and while edits wait in the queue, so they show at once.
    @ObservationIgnored var local: LocalInboxSource?
    @ObservationIgnored private var showsLocal = false

    override func reload() async {
        await readItems()
        await refreshResolved()
    }

    private func readItems() async {
        // Edits that wait in the queue are in the cache and not on the server yet, whose list would leave them out.
        if let local, hasWaitingEdits() {
            showsLocal = true
            items = await local.items().filter { !hidden.contains($0.id) }
            loaded = true
            return
        }
        // A Mac that has no inbox route, or that answers it with an error or with something this phone cannot read, is a Mac on another
        // version. The phone shows an empty Inbox for it. Only a failure to reach the Mac counts as a failed read.
        let list = await read { () async throws -> [RemoteSuggestion] in
            do {
                return try await self.client.suggestions()
            } catch ClientError.api(_, _, _), ClientError.invalidResponse {
                return []
            }
        }
        guard let list else {
            // The Mac did not answer. The screen shows what the phone has, and the Mac's items come back when it answers.
            if let local, couldNotReach {
                showsLocal = true
                items = await local.items().filter { !hidden.contains($0.id) }
                loaded = true
            }
            return
        }
        showsLocal = false
        hidden.formIntersection(list.map(\.id))
        items = list.filter { !hidden.contains($0.id) }
        dropStaleFilter()
    }

    /// Reads Resolved today from where the items are kept now.
    private func refreshResolved() async {
        if usesLocal, let local {
            resolved = await local.resolvedToday()
        } else {
            // A Mac from before the route has no list. Any other failure keeps what the section showed.
            do { resolved = try await client.resolvedSuggestions() } catch {
                if case ClientError.api(404, _, _) = error { resolved = [] }
            }
        }
    }

    private var usesLocal: Bool { showsLocal && local != nil }

    /// The items that show under the current label filter.
    var shownItems: [RemoteSuggestion] { RemoteSuggestion.filter(items, label: labelFilter) }

    /// The groups under the current label filter and grouping mode, with the items ticked in this visit in their places.
    var list: InboxVisit<RemoteSuggestion>.List {
        var list = visit.list(open: shownItems, mode: grouping, now: now(), calendar: calendar, kind: \.groupKind, due: \.due, created: \.created)
        if let labelFilter, !labelFilter.isEmpty {
            // A ticked item that does not carry the filtered label stays out of the list, as an open one would.
            list.groups = list.groups.compactMap { group in
                var group = group
                group.items = group.items.filter { !list.tickedIDs.contains($0.id) || InboxLabels.contains($0.labels, labelFilter) }
                return group.items.isEmpty ? nil : group
            }
        }
        return list
    }

    /// The groups of `list`.
    var groups: [InboxGroup<RemoteSuggestion>] { list.groups }

    /// The number the header says: every open item, whatever the filter.
    var openCount: Int { items.count }

    /// Resolved today without the items ticked in this visit. They join it when the person leaves the tab.
    var resolvedToday: [InboxResolvedEntry] { visit.resolvedToday(resolved) }

    /// The item with this id, open or ticked in this visit.
    func item(_ id: String) -> RemoteSuggestion? { items.first { $0.id == id } ?? visit.ticked[id] }

    func isTicked(_ id: String) -> Bool { visit.isTicked(id) }

    /// The row's text for one item in its group.
    func row(_ item: RemoteSuggestion, in group: InboxGroup<RemoteSuggestion>) -> InboxPhoneRow {
        InboxPhoneRow(item: item, mode: grouping, groupKind: group.kind, ticked: isTicked(item.id), now: now(), calendar: calendar)
    }

    /// The person left the Inbox tab. Ticked rows go, and join Resolved today.
    func endVisit() async {
        guard !visit.ticked.isEmpty else { return }
        visit.end()
    }

    /// The labels on the open items, for the filter chips and the suggestions in the form.
    var labelsInUse: [String] { RemoteSuggestion.labelsInUse(items) }

    private func dropStaleFilter() {
        if let labelFilter, !labelsInUse.contains(where: { InboxLabels.contains([$0], labelFilter) }) { self.labelFilter = nil }
    }

    /// Adds an item, or changes `item`, on the Mac. Returns nil when the Mac took it, otherwise the sentence for the form, which stays
    /// open. The form is checked here first, so a blank title never reaches the Mac.
    func save(_ form: InboxForm, editing item: RemoteSuggestion?) async -> String? {
        do { _ = try form.validated(keepingDue: item?.due) } catch { return error.localizedDescription }
        errorMessage = nil
        let saved = await run { () async throws -> RemoteSuggestion in
            // Over the phone's cache (the server does not answer) the form saves to the phone, and the queue sends it later.
            try await self.serverOrQueue({ try await Self.write(self.editor, form, item) }, { try await Self.write($0.editor, form, item) })
        }
        defer { errorMessage = nil }
        guard let saved else { return failureText(editing: item != nil) }
        hidden.remove(saved.id)
        if let index = items.firstIndex(where: { $0.id == saved.id }) { items[index] = saved } else { items.append(saved) }
        return nil
    }

    /// Sends a change to the server. While the cache shows, or when the server does not answer, it goes to the cache and the queue instead,
    /// so it is not lost and sync sends it later.
    private func serverOrQueue<T>(_ server: () async throws -> T, _ queued: (LocalInboxSource) async throws -> T) async throws -> T {
        if usesLocal, let local { return try await queued(local) }
        do {
            return try await server()
        } catch where RequestRetry.isTransient(error) && local != nil {
            showsLocal = true
            return try await queued(local!)
        }
    }

    private static func write(_ backend: any InboxEditBackend, _ form: InboxForm, _ item: RemoteSuggestion?) async throws -> RemoteSuggestion {
        if let item { return try await backend.editItem(id: item.id, form) }
        return try await backend.addItem(form)
    }

    private func failureText(editing: Bool) -> String {
        if case ClientError.api(404, _, _)? = lastError {
            // A Mac from before this feature has no such route, or an edit named an item the Mac no longer has.
            return editing ? "The Mac does not have this task any more, or needs the latest ironpet to edit tasks." : "This Mac needs the latest ironpet to add tasks from the phone."
        }
        return errorMessage ?? lastError?.localizedDescription ?? "The Mac did not take the task."
    }

    override func handle(_ event: RemoteEvent) async {
        if event.kind == RemoteEvent.suggestionsChanged { debouncer.run("inbox") { [weak self] in await self?.reload() } }
    }

    /// The checkbox: marks an open item done, and reopens one ticked in this visit.
    func toggle(_ item: RemoteSuggestion) async {
        if isTicked(item.id) { await reopen(item.id) } else { await done(item) }
    }

    /// Marks the item done at once. It stays in its place, crossed out, until the person leaves the tab.
    func done(_ item: RemoteSuggestion) async {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        items.remove(at: index)
        hidden.insert(item.id)
        visit.tick(item)
        do {
            try await serverOrQueue({ try await client.acceptSuggestion(id: item.id) }, { try await $0.done(item.id) })
            network.reportAnswered()
            errorMessage = nil
        } catch ClientError.api(404, _, _) {
            // The item was already gone on the Mac, which is what the person asked for.
            network.reportAnswered()
        } catch {
            hidden.remove(item.id)
            visit.untick(item.id)
            items.insert(item, at: min(index, items.count))
            fail(error)
            return
        }
        await refreshResolved()
    }

    /// Puts an item ticked in this visit back, in the same place. It comes back under a new id.
    func reopen(_ id: String) async {
        guard visit.isTicked(id) else { return }
        do {
            let back: RemoteSuggestion
            back = try await serverOrQueue({ try await client.reopenSuggestion(id: id) }, { try await $0.reopen(id) })
            visit.reopened(oldID: id, newItem: back)
            hidden.remove(back.id)
            if !items.contains(where: { $0.id == back.id }) { items.append(back) }
            network.reportAnswered()
            errorMessage = nil
        } catch ClientError.api(404, _, _) {
            errorMessage = "The server needs the latest ironpet to reopen a task."
            return
        } catch ClientError.api(409, _, let message) {
            errorMessage = message.isEmpty ? InboxReopen.unavailable : message
            return
        } catch {
            fail(error)
            return
        }
        await refreshResolved()
    }

    /// Changes the due date without opening the item. Returns nil when it worked, else the sentence to show.
    func setDue(_ item: RemoteSuggestion, _ choice: InboxDueChoice) async -> String? {
        var form = item.form
        form.due = choice.text(now: now(), calendar: calendar)
        let failure = await save(form, editing: item)
        if let failure { errorMessage = failure }
        return failure
    }

    /// Removes the item. It leaves the list at once.
    func remove(_ item: RemoteSuggestion) async {
        await take(item) { try await self.serverOrQueue({ try await self.client.rejectSuggestion(id: item.id) }, { try await $0.remove(item.id) }) }
        await refreshResolved()
    }

    /// Opens the chat thread an item came from, on the Mac, and shows the Chat tab. A thread the Mac no longer has says so in `errorMessage`.
    func showChat(_ thread: String) async -> Bool {
        do {
            try await client.openThread(id: thread)
            network.reportAnswered()
            return true
        } catch {
            if error is CancellationError { return false }
            if error as? ClientError == .unauthorized { onUnauthorized(); return false }
            errorMessage = (error as? ClientError).flatMap { if case .api(404, _, _) = $0 { return "That chat is no longer on the Mac." } else { return nil } }
                ?? error.localizedDescription
            return false
        }
    }

    /// Takes the item off the list at once and puts it back, with the reason in `errorMessage`, when the server does not take the change.
    private func take(_ item: RemoteSuggestion, _ call: () async throws -> Void) async {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        items.remove(at: index)
        hidden.insert(item.id)
        do {
            try await call()
            network.reportAnswered()
            errorMessage = nil
        } catch ClientError.api(404, _, _) {
            // The item was already gone on the Mac, which is what the person asked for.
            network.reportAnswered()
        } catch {
            hidden.remove(item.id)
            items.insert(item, at: min(index, items.count))
            fail(error)
        }
    }

    private func fail(_ error: Error) {
        if error is CancellationError { return }
        if error as? ClientError == .unauthorized { return onUnauthorized() }
        network.report(error)
        errorMessage = error.localizedDescription
    }
}
