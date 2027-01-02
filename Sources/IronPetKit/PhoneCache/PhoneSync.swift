import Foundation

/// One run of the paired phone with its one server: send the queued edits in order, then pull what changed on the server into the
/// cache. The phone pushes no change log and sends no node id.
///
/// A queued edit is sent once. A 4xx answer means the server decided: the entry is dropped with a log line, and the cache goes back
/// to what the server has. A network error, a 5xx, 401, 408 or 429 stops the run and leaves the entry for the next run. The pull happens only when the
/// queue is empty, so it never replaces a row the user changed and the server has not heard about.
public enum PhoneSync {
    public struct Report: Equatable, Sendable {
        /// Edits the server took.
        public var sent = 0
        /// Edits the server refused with a 4xx answer.
        public var dropped = 0
        /// Changes the pull received, and how many of them won a field in the cache. Both stay 0 when edits are still waiting.
        public var pulled = 0
        public var applied = 0
        /// The server's node id, as its first page named it.
        public var serverNode: String?
        /// Whether the run reached the end of the pull.
        public var pullDone = false
    }

    /// Runs once. Throws on the first network error, 5xx, 401, 408 or 429; what was sent and applied until then stays.
    /// `limit` is the page size to ask for (nil lets the server choose).
    public static func run(database: PhoneCacheDatabase, client: IronPetClient, queue: PhoneEditQueue, edits: PhoneEdits, limit: Int? = nil,
                           log: @Sendable (String) -> Void = { NSLog("ironpet: %@", $0) }) async throws -> Report {
        var report = Report()
        while let edit = queue.pending.first {
            try Task.checkCancellation()
            do {
                try await send(edit, client: client, edits: edits)
                report.sent += 1
            } catch let ClientError.api(status, _, message) where (400..<500).contains(status) && ![401, 408, 429].contains(status) {
                log("the server refused a queued edit (\(edit.kind.rawValue) \(edit.target), \(status): \(message)); it is dropped")
                edits.revert(edit)
                report.dropped += 1
            }
            queue.remove(id: edit.id)
        }
        try await pull(database: database, client: client, queue: queue, limit: limit, into: &report)
        return report
    }

    private static func send(_ edit: PhoneEdit, client: IronPetClient, edits: PhoneEdits) async throws {
        switch edit.kind {
        case .addTask:
            _ = try await client.addSuggestion(title: edit.title ?? "", notes: edit.notes ?? "", due: edit.due, labels: edit.labels ?? [], id: edit.target)
        case .changeTask:
            let due: String?? = edit.dueChanged == true ? .some(edit.due) : nil
            _ = try await client.changeSuggestion(id: edit.target, title: edit.title, notes: edit.notes, due: due, labels: edit.labels)
        case .doneTask: try await client.acceptSuggestion(id: edit.target)
        case .removeTask: try await client.rejectSuggestion(id: edit.target)
        case .reopenTask: _ = try await client.reopenSuggestion(id: edit.target)
        case .addNote:
            let added = try await client.addMemoryNote(page: edit.page ?? "", text: edit.text ?? "", id: edit.target)
            // The server names the note itself. The row made here goes, and the pull brings the server's.
            if added.ref != edit.target { edits.forgetOptimistic(claim: edit.target) }
        case .editNote: _ = try await client.editMemoryNote(ref: edit.target, text: edit.text ?? "")
        case .pinNote: try await client.pinMemoryFact(id: edit.target, pinned: edit.pinned ?? false)
        case .forgetNote: try await client.forgetMemoryFact(id: edit.target)
        case .forgetPage: try await client.forgetMemoryPage(id: edit.target)
        case .dismissAlert: try await client.dismissAlert(id: edit.target)
        }
    }

    /// Pulls the `records` stream and then the `chats` stream, page by page, and applies each page. A server from before the `chats`
    /// stream answers a page of no stream, and the run leaves chats out.
    static func pull(database: PhoneCacheDatabase, client: IronPetClient, queue: PhoneEditQueue, limit: Int?, into report: inout Report) async throws {
        for stream in SyncStream.allCases {
            var since = try database.syncVector(stream)
            while true {
                try Task.checkCancellation()
                let page = try await client.syncChanges(since: since, limit: limit, stream: stream)
                if stream != .records, page.stream != stream { break }
                // An edit made while the run was pulling waits for the next run, so a page never replaces a row the server has not heard of.
                guard queue.count == 0 else { return }
                if report.serverNode == nil, let node = page.node, SyncPeerStore.isValidNodeID(node) { report.serverNode = node }
                if !page.changes.isEmpty {
                    report.applied += try database.apply(page.changes)
                    report.pulled += page.changes.count
                }
                let before = since
                since.merge(page.vector, uniquingKeysWith: max)
                // A page always moves the vector; one that does not would be asked for again forever.
                guard page.more, since != before else { break }
            }
        }
        report.pullDone = true
    }
}
