import Foundation
import IronPetKit
import Observation

/// The Inbox tab: what the Mac collected for the person (meeting follow-ups, automation finds), each one done or removed from here.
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
    /// An item a memory page's Inbox list asked to open. The Inbox tab pushes its page, then clears this.
    var focusItem: String?
    /// Ids the person has finished or removed. A read that was already in flight when they did it must not bring them back.
    @ObservationIgnored private var hidden: Set<String> = []
    /// The phone's own inbox, which the phone's tabs read (`localOnly`). The "Mac did not answer" fallback to it stays until the demo moves onto the local database; the demo is never offline.
    @ObservationIgnored var local: LocalInboxSource?
    @ObservationIgnored var localOnly = false
    @ObservationIgnored private var showsLocal = false

    override func reload() async {
        if localOnly, let local {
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
            if let local, lastError.map(RequestRetry.isTransient) ?? false {
                showsLocal = true
                items = await local.items().filter { !hidden.contains($0.id) }
            }
            return
        }
        showsLocal = false
        hidden.formIntersection(list.map(\.id))
        items = list.filter { !hidden.contains($0.id) }
        dropStaleFilter()
    }

    /// The items that show under the current label filter.
    var shownItems: [RemoteSuggestion] { RemoteSuggestion.filter(items, label: labelFilter) }

    /// The groups under the current label filter and grouping mode.
    var groups: [InboxGroup<RemoteSuggestion>] { RemoteSuggestion.groups(shownItems, mode: grouping) }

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
            // Over the phone's own copy (no computer, or the Mac does not answer) the form saves to the phone, and sync sends it later.
            let backend: any InboxEditBackend = (self.localOnly || self.showsLocal) ? (self.local?.editor ?? self.editor) : self.editor
            if let item { return try await backend.editItem(id: item.id, form) }
            return try await backend.addItem(form)
        }
        defer { errorMessage = nil }
        guard let saved else { return failureText(editing: item != nil) }
        hidden.remove(saved.id)
        if let index = items.firstIndex(where: { $0.id == saved.id }) { items[index] = saved } else { items.append(saved) }
        return nil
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

    /// Marks the item done on the Mac.
    func done(_ item: RemoteSuggestion) async {
        if showsLocal, let local { return await take(item) { try await local.done(item.id) } }
        await take(item) { try await self.client.acceptSuggestion(id: item.id) }
    }

    /// Removes the item on the Mac.
    func remove(_ item: RemoteSuggestion) async {
        if showsLocal, let local { return await take(item) { try await local.remove(item.id) } }
        await take(item) { try await self.client.rejectSuggestion(id: item.id) }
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

    /// Takes the item off the list at once and puts it back, with the reason in `errorMessage`, when the Mac does not take the change.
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
            if error is CancellationError { return }
            if error as? ClientError == .unauthorized { return onUnauthorized() }
            network.report(error)
            errorMessage = error.localizedDescription
        }
    }
}
