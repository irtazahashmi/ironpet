import Foundation
import IronPetKit
#if canImport(Combine)
import Combine
#endif

/// An item an agent adds to the inbox.
package struct SuggestTaskRequest: Codable, Equatable {
    package init(draft: TaskSuggestion.Draft, kind: TaskSource, sourceRef: String) {
        self.draft = draft
        self.kind = kind
        self.sourceRef = sourceRef
    }

    package var draft: TaskSuggestion.Draft
    package var kind: TaskSource
    package var sourceRef: String
}

/// Takes an inbox item off the list because it is wrong or a duplicate.
package struct RemoveSuggestionRequest: Codable, Equatable {
    package init(id: String, note: String? = nil) {
        self.id = id
        self.note = note
    }

    package var id: String
    package var note: String?
}

/// Takes an inbox item off the list because its source settled it. `id` is the item's id, or the id the agent added it under. `reason`
/// is the evidence and must not be empty. `by` names who resolved it, such as an automation's name or an agent; it is stored and shown.
package struct ResolveSuggestionRequest: Codable, Equatable {
    package init(id: String, reason: String, by: String? = nil) {
        self.id = id
        self.reason = reason
        self.by = by
    }

    package var id: String
    package var reason: String
    package var by: String?
}

/// Replaces an open item's title, description (`notes`), due date and labels, as the user's edit form does. A blank `due` clears the
/// date. `due` is `yyyy-MM-dd`, or the item's own text when it is not changed.
package struct EditSuggestionRequest: Codable, Equatable {
    package init(id: String, title: String, notes: String = "", due: String? = nil, labels: [String] = []) {
        self.id = id
        self.title = title
        self.notes = notes
        self.due = due
        self.labels = labels
    }

    package var id: String
    package var title: String
    package var notes: String
    package var due: String?
    package var labels: [String]
}

/// The inbox: items waiting for the user to mark them done or remove them. The one way a client reads or changes them.
///
/// This is an `ObservableObject` on Apple platforms, so a SwiftUI view can redraw when the list changes. The list itself is read through the
/// properties and calls below, never from the store.
@MainActor
package final class TasksAPI {
    /// Fires before anything this API reads changes.
    package let changes = ChangeSignal()
    private let store: TaskStore

    /// Reads the inbox again, after sync wrote its tables.
    package func reload() { store.reload() }

    /// Reloads after changes from another device and returns the items that arrived.
    @discardableResult
    package func reloadSynced() -> [TaskSuggestion] { store.reloadSynced() }
    private var forwarding: [ChangeToken] = []

    package init(store: TaskStore) {
        self.store = store
        forwarding = [
            store.changes.observe { [weak self] in self?.changes.send() },
        ]
    }

    /// The public id of a record kept in the same database, created on first use.
    package func ref(_ kind: RecordKind, _ key: String) -> String? { store.records.ref(kind, key) }

    /// Why the inbox is only in memory, when the database could not be opened.
    package var unavailable: String? { store.unavailable }

    /// The memory pages a name in an item can link to. The app sets it once memory exists; until then no item has a mention.
    package var linkablePages: @MainActor () -> [MemoryEntity] = { [] }

    /// The names that link to a memory page, read from the pages as they are now.
    package func mentionIndex() -> InboxMentionIndex { InboxMentionIndex(pages: linkablePages()) }

    /// The names in `text` that link to a memory page. Titles and notes are searched one at a time, so a name never spans the two.
    package func mentions(in text: String) -> [InboxMention] { mentionIndex().mentions(in: text) }

    /// The open items whose title or notes name a memory page (its id or `page_` ref), oldest first. An item that was done, removed or
    /// resolved is not open, so it is not listed. Mentions follow the item's text, so an edit that drops the name drops the item.
    package func items(mentioning page: String) -> [TaskSuggestion] {
        let pages = linkablePages()
        guard let target = pages.first(where: { $0.id == page || $0.ref == page }) else { return [] }
        let index = InboxMentionIndex(pages: pages)
        return suggestions.filter { index.pages(in: $0).contains(target.id) }
    }

    /// Every item, oldest first.
    package var suggestions: [TaskSuggestion] { store.suggestions }

    /// The item the request ended up in: a new item, an item that took the new text, or an item that gained a source. None when it
    /// was ignored (the id's item is gone, or the title is already in the inbox).
    @discardableResult
    package func suggest(_ request: SuggestTaskRequest, agent: AgentID = .default) -> [TaskSuggestion] {
        store.suggest(request.draft, agent: request.kind, sourceRef: request.sourceRef, by: agent)
    }

    /// `suggest` with what happened to the request.
    package func file(_ request: SuggestTaskRequest, agent: AgentID = .default) -> SuggestFiling {
        store.file(request.draft, agent: request.kind, sourceRef: request.sourceRef, by: agent).first ?? SuggestFiling(change: .ignored("nothing was filed"))
    }

    /// Adds an item the user typed in the app. `agent` is nil because only the app calls it.
    @discardableResult
    package func add(title: String, notes: String = "", due: String? = nil, labels: [String] = [], id: String? = nil) throws -> TaskSuggestion {
        try run { try store.addByHand(title: title, notes: notes, due: due, labels: labels, id: id) }
    }

    /// Changes an open item's title, description, due date and labels, and records the edit as a note by `user`. `agent` nil is the user, in the app.
    @discardableResult
    package func edit(_ request: EditSuggestionRequest, agent: AgentID? = .default) throws -> TaskSuggestion {
        try run { try store.edit(request.id, title: request.title, notes: request.notes, due: request.due, labels: request.labels, by: agent) }
    }

    /// Items that left the list because their source settled them, newest first, with the reason.
    package func resolved(limit: Int = 100) -> [ResolvedSuggestion] { store.resolved(limit: limit) }

    /// Takes the item off the list and keeps the reason. The id is an item id or the id an agent added the item under.
    @discardableResult
    package func resolve(_ request: ResolveSuggestionRequest, agent: AgentID = .default) throws -> ResolvedSuggestion {
        try run {
            guard let item = store.item(named: request.id, scopes: store.agentScopes) else {
                throw TaskError(message: "no inbox item \"\(request.id)\"")
            }
            return try store.resolve(item.id, reason: request.reason, by: request.by ?? "API client", agent: agent)
        }
    }

    /// The items resolved since local midnight, newest first.
    package func resolvedToday(now: Date = Date(), calendar: Calendar = .current) -> [ResolvedSuggestion] {
        let start = calendar.startOfDay(for: now)
        return store.resolved().filter { $0.resolved >= start }
    }

    /// The notes on an item, oldest first.
    package func notes(for id: String) -> [InboxNote] { store.notes(for: id) }

    /// Adds a note to an item. `by` says who wrote it, such as `cli` or `agent:mcp`.
    package func addNote(_ id: String, text: String, by: String, agent: AgentID = .default) throws {
        try run { try store.addNote(id, text: text, by: by, agent: agent) }
    }

    /// Takes the item off the list and records it under Resolved today. `agent` nil is the user, in the app.
    package func done(_ id: String, agent: AgentID? = .default, resolvedBy: String? = nil) throws {
        try run { try store.done(id, by: agent, resolvedBy: resolvedBy) }
    }

    /// Puts an item that was marked done in this run of the app back in the list. It comes back under a new id,
    /// `InboxReopen.id(after:)`, with everything it had. Fails with "This task can't be reopened any more." when the app does not
    /// remember the item. `agent` nil is the user, in the app.
    @discardableResult
    package func reopen(_ id: String, agent: AgentID? = nil) throws -> TaskSuggestion {
        do {
            return try store.reopen(id, by: agent)
        } catch let error as TaskError {
            throw error.message == InboxReopen.unavailable ? APIError.conflict(error.message) : APIError.invalid(error.message)
        } catch {
            throw APIError.wrap(error)
        }
    }

    /// Takes a wrong or duplicate item off the list. `agent` nil is the user, in the app.
    package func remove(_ request: RemoveSuggestionRequest, agent: AgentID? = .default) throws {
        try run { try store.remove(request.id, note: request.note, by: agent) }
    }

    // MARK: Errors

    private func run<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as TaskError {
            throw error.message.hasPrefix("no inbox item") ? APIError.notFound(error.message) : APIError.invalid(error.message)
        } catch {
            throw APIError.wrap(error)
        }
    }
}

#if canImport(Combine)

extension TasksAPI: ObservableObject {
    package nonisolated var objectWillChange: ObservableObjectPublisher { changes.objectWillChange }
}
#endif
