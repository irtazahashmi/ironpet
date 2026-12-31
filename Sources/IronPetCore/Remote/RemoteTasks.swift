import Foundation
import IronPetKit

/// A failure a route reports. `message` is the API's or the validator's text, unchanged.
package struct RemoteFailure: Error, Equatable {
    package var status: Int
    package var code: String
    package var message: String
    /// Headers the answer carries besides the JSON body, such as `Content-Range` on a 416.
    package var headers: [String: String] = [:]

    package static func invalid(_ message: String) -> RemoteFailure { RemoteFailure(status: 400, code: "invalid", message: message) }

    /// The HTTP status for an API error code.
    package static func status(for code: APIError.Code) -> Int {
        switch code {
        case .notFound: return 404
        case .invalid: return 400
        case .conflict: return 409
        case .unavailable: return 503
        case .unsupported: return 501
        case .failed: return 500
        }
    }

    package init(status: Int, code: String, message: String, headers: [String: String] = [:]) {
        self.status = status
        self.code = code
        self.message = message
        self.headers = headers
    }

    /// Turns what a call to `IronPetAPI` throws into a failure.
    package init(_ error: Error) {
        if let failure = error as? RemoteFailure {
            self = failure
        } else if let task = error as? TaskError {
            self.init(status: 400, code: APIError.Code.invalid.rawValue, message: task.message)
        } else {
            let api = APIError.wrap(error)
            self.init(status: Self.status(for: api.code), code: api.code.rawValue, message: api.message)
        }
    }
}

/// The inbox routes, as calls on `IronPetAPI`. They answer with the `IronPetKit` types the phone decodes. The route paths keep the
/// `suggestions` name, so a phone and a Mac that are on different versions still reach each other: `accept` marks an item done and
/// `reject` removes it.
@MainActor
package struct RemoteTasks {
    package init(api: IronPetAPI) {
        self.api = api
    }

    package let api: IronPetAPI

    private var tasks: TasksAPI { api.tasks }

    private func available() throws {
        if let reason = tasks.unavailable { throw RemoteFailure(status: 503, code: "unavailable", message: DatabaseNotice.toolError(reason)) }
    }

    package func suggestions() throws -> [String: Any] {
        try available()
        let index = tasks.mentionIndex()
        return RemoteWire.object(SuggestionListResponse(suggestions: tasks.suggestions.map { RemoteSuggestion($0, mentions: index) }))
    }

    /// `POST /v1/suggestions`: an item the agent on a phone queued while the Mac was out of reach. `id` is the stable id the phone made
    /// when it queued the item, so a delivery that is sent again, or sent by a phone that never saw the answer, adds nothing twice, also
    /// after the user removed the item. The answer says whether the Mac added it, and the id the item has in the inbox.
    package func add(_ args: [String: Any], device: String) throws -> [String: Any] {
        try available()
        var args = args
        args["origin"] = ["kind": TaskSource.agent.rawValue, "ref": "iphone:\(device)", "reason": "Added by the agent on the user's iPhone"]
        switch TaskJSON.call(tasks, "add", args, by: "iphone") {
        case .failure(let error): throw RemoteFailure(status: 400, code: APIError.Code.invalid.rawValue, message: error.message)
        case .success(let value):
            let object = value as? [String: Any] ?? [:]
            let item = object["item"] as? [String: Any]
            var answer: [String: Any] = ["added": object["added"] as? Bool ?? false]
            if let id = item?["id"] as? String { answer["id"] = id }
            return answer
        }
    }

    /// `POST /v1/suggestions/manual`: an item the user typed in the phone's Inbox form. It is the user's, not the agent's. An optional
    /// `id` (`inbox_` and hex digits) is the id the phone made when it queued the item. A request that is sent again with that id
    /// answers the item it made and adds nothing. Without an `id`, a request that is sent twice adds two items. The answer is the item
    /// as the list shows it.
    package func addByHand(_ args: [String: Any]) throws -> [String: Any] {
        try available()
        var id: String?
        if let raw = args["id"] {
            guard let text = raw as? String, RecordID.parse(text)?.kind == .inbox else { throw RemoteFailure.invalid("id must look like inbox_ followed by hex digits") }
            id = text
        }
        guard let title = args["title"] as? String else { throw RemoteFailure.invalid("title is required") }
        let form = try Self.form(args, title: title, current: nil)
        let item = try tasks.add(title: form.title, notes: form.notes, due: form.due, labels: form.labels, id: id)
        return RemoteWire.object(RemoteSuggestion(item, mentions: tasks.mentionIndex()))
    }

    /// `POST /v1/suggestions/:id/edit`: changes the item's title, description, due date and labels. A key the body leaves out keeps
    /// what the item has, so a phone sends only what it changed. An empty `due` clears the date, an empty `notes` clears the
    /// description and an empty `labels` list removes the labels. The title may be left out but not empty. The answer is the item as
    /// the list shows it.
    package func edit(_ id: String, _ args: [String: Any]) throws -> [String: Any] {
        try available()
        guard let current = tasks.suggestions.first(where: { $0.id == id }) else {
            throw RemoteFailure(status: 404, code: APIError.Code.notFound.rawValue, message: "no inbox item \"\(id)\"")
        }
        if let title = args["title"], !(title is String) { throw RemoteFailure.invalid("title must be text") }
        let form = try Self.form(args, title: args["title"] as? String ?? current.title, current: current)
        let item = try tasks.edit(EditSuggestionRequest(id: id, title: form.title, notes: form.notes, due: form.due, labels: form.labels), agent: nil)
        return RemoteWire.object(RemoteSuggestion(item, mentions: tasks.mentionIndex()))
    }

    /// The fields a request carries, with `current`'s value for each key the request leaves out.
    private static func form(_ args: [String: Any], title: String, current: TaskSuggestion?) throws
        -> (title: String, notes: String, due: String?, labels: [String]) {
        if let labels = args["labels"], !(labels is [String]) { throw RemoteFailure.invalid("labels must be a list of text") }
        if let notes = args["notes"], !(notes is String) { throw RemoteFailure.invalid("notes must be text") }
        if let raw = args["due"], !(raw is String), !(raw is NSNull) { throw RemoteFailure.invalid("due must be text") }
        let due: String?
        if let raw = args["due"] as? String { due = raw.trimmingCharacters(in: .whitespaces).isEmpty ? nil : raw } else if args["due"] is NSNull { due = nil } else { due = current?.due }
        return (title, args["notes"] as? String ?? current?.notes ?? "", due, args["labels"] as? [String] ?? current?.labels ?? [])
    }

    /// Marks the item done. It leaves the list on the Mac and on every phone.
    package func accept(_ id: String) throws -> [String: Any] {
        try available()
        try tasks.done(id, agent: nil)
        return RemoteWire.object(RemoteDone(done: id))
    }

    /// `POST /v1/suggestions/:id/reopen`: puts an item this server marked done in this run back in the list. The answer is the reopened
    /// item as the list shows it, with its new `id`. When the server no longer remembers the item the answer is `409`.
    package func reopen(_ id: String) throws -> [String: Any] {
        try available()
        let item = try tasks.reopen(id, agent: nil)
        return RemoteWire.object(RemoteSuggestion(item, mentions: tasks.mentionIndex()))
    }

    /// `GET /v1/suggestions/resolved`: what `TasksAPI.resolvedToday()` gives, newest first.
    package func resolvedToday() throws -> [String: Any] {
        try available()
        return ["resolved": RemoteWire.array(tasks.resolvedToday().map(RemoteResolved.init))]
    }

    /// `GET /v1/needs-you`: the Needs you list, read now. It is empty where `hc` and `gh` are missing.
    package func needsYou() async throws -> [String: Any] {
        await api.needsYou.refresh()
        return ["entries": RemoteWire.array(api.needsYou.entries.map(RemoteNeedsYou.init))]
    }

    /// `POST /v1/needs-you/:id/focus`: brings the entry's terminal or session forward on this computer.
    package func focusNeedsYou(_ id: String) throws -> [String: Any] {
        guard let entry = api.needsYou.entries.first(where: { $0.id == id }) else {
            throw RemoteFailure(status: 404, code: APIError.Code.notFound.rawValue, message: "no needs-you entry \"\(id)\"")
        }
        api.needsYou.focus(entry)
        return ["focused": id]
    }

    package func reject(_ id: String, _ args: [String: Any]) throws -> [String: Any] {
        try available()
        try tasks.remove(RemoveSuggestionRequest(id: id, note: try args["note"].map { try TaskValidator.notes($0) }))
        return RemoteWire.object(RemoteRejected(rejected: id))
    }
}

extension RemoteSuggestion {
    /// `mentions` is the Mac's index of the memory pages an item may name. The title and the notes are sent in runs, with the page ref on
    /// each mention, so the phone never matches names itself. A text that names no page sends no runs.
    package init(_ suggestion: TaskSuggestion, mentions: InboxMentionIndex? = nil) {
        let origin: String, detail: String
        switch suggestion.origin {
        case .meeting(let folder): origin = "meeting"; detail = folder.path
        case .automation(let id, let name): origin = "automation"; detail = "\(name) (\(id))"
        }
        self.init(id: suggestion.id, title: suggestion.title, created: suggestion.created, origin: origin, originDetail: detail, due: suggestion.due,
                  notes: suggestion.notes, url: suggestion.url?.absoluteString, waitingOn: suggestion.waitingOn,
                  sourceRef: suggestion.sourceRef.map { RemoteJSON(reference: $0) },
                  sources: suggestion.sources.map { RemoteSource(kind: $0.kind.rawValue, ref: $0.ref, url: $0.url?.absoluteString, label: $0.label) },
                  labels: suggestion.labels, titleRuns: Self.runs(suggestion.title, mentions), notesRuns: Self.runs(suggestion.notes, mentions))
    }

    private static func runs(_ text: String, _ index: InboxMentionIndex?) -> [RemoteTextRun] {
        guard let index else { return [] }
        let runs = index.segments(in: text)
        guard runs.contains(where: { $0.ref != nil }) else { return [] }
        return runs.map { RemoteTextRun(text: $0.text, page: $0.ref) }
    }
}

/// One row of `GET /v1/suggestions/resolved`.
struct RemoteResolved: Encodable {
    var id: String, title: String, reason: String, resolved: Date, resolvedBy: String?, created: Date, due: String?, sources: [RemoteSource]

    init(_ record: ResolvedSuggestion) {
        id = record.id; title = record.title; reason = record.reason; resolved = record.resolved; resolvedBy = record.resolvedBy
        created = record.created; due = record.due
        sources = record.sources.map { RemoteSource(kind: $0.kind.rawValue, ref: $0.ref, url: $0.url?.absoluteString, label: $0.label) }
    }

    enum CodingKeys: String, CodingKey {
        case id, title, reason, resolved, created, due, sources
        case resolvedBy = "resolved_by"
    }
}

/// One entry of `GET /v1/needs-you`.
struct RemoteNeedsYou: Encodable {
    var id: String, kind: String, title: String, detail: String, url: String?

    init(_ entry: NeedsYouEntry) {
        id = entry.id; title = entry.title; detail = entry.detail; url = entry.url?.absoluteString
        switch entry.kind {
        case .terminal: kind = "terminal"
        case .agentPrompt: kind = "agent_prompt"
        case .pullRequestToMerge: kind = "pull_request_to_merge"
        case .pullRequestToReview: kind = "pull_request_to_review"
        }
    }
}
