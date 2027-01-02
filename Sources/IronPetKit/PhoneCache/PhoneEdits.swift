import Foundation

/// What the paired phone does when the user edits something: the cache row changes at once, and an entry goes on the queue
/// (`PhoneEditQueue`) for the server. Nothing here writes the change log. The log holds what the server sent and nothing else, so the
/// next pull replaces each row with the server's own.
///
/// An edit sends only the fields the user changed, found by comparing the form with the cached row at the moment of the edit.
// @unchecked Sendable: the only state is the `Database`, which runs every write on its own serial queue, and the queue, which has a lock.
public final class PhoneEdits: @unchecked Sendable {
    private let database: Database
    private let queue: PhoneEditQueue
    private let now: @Sendable () -> Date

    public init(database: PhoneCacheDatabase, queue: PhoneEditQueue, now: @escaping @Sendable () -> Date = { Date() }) {
        self.database = database.database
        self.queue = queue
        self.now = now
    }

    /// A new `inbox_`, `claim_` id: the kind's prefix and 12 lowercase hex digits, the form the server accepts for a client id.
    static func newID(_ kind: String) -> String {
        kind + "_" + String((0..<12).map { _ in Array("0123456789abcdef").randomElement()! })
    }

    private func unavailable() throws {
        if let reason = database.unavailableReason { throw AgentError("The phone's database is unavailable: \(reason)") }
    }

    // MARK: Inbox

    /// Adds an item the user typed in the form. Its id is the one the server keeps, so the pulled row replaces this one.
    @discardableResult
    public func addTask(_ form: InboxForm) throws -> InboxEntry {
        try unavailable()
        let values = try form.validated()
        let id = Self.newID("inbox")
        let entry: InboxEntry = try database.write { db in
            try db.execute("""
                INSERT INTO standalone_inbox(id, title, notes, due, done, labels, created, automation, automation_name)
                VALUES(?, ?, ?, ?, 0, ?, ?, 'agent:user', 'You')
                """, [id, values.title, values.notes, values.due, values.labels.isEmpty ? nil : InboxLabels.encode(values.labels), now().timeIntervalSince1970])
            return try CachedInboxRemote.stored(id, db) ?? InboxEntry(id: id, title: values.title, due: values.due, notes: values.notes, labels: values.labels)
        }
        var edit = PhoneEdit(kind: .addTask, target: id)
        edit.title = values.title; edit.notes = values.notes; edit.due = values.due; edit.labels = values.labels
        queue.append(edit)
        return entry
    }

    /// Replaces an open item's title, description, due date and labels with what the form holds. The entry carries only the fields that
    /// differ from the cached row, so a field the server changed meanwhile is not overwritten with an old value.
    @discardableResult
    public func editTask(id: String, _ form: InboxForm) throws -> InboxEntry {
        try unavailable()
        let (entry, edit): (InboxEntry, PhoneEdit?) = try database.write { db in
            guard let row = try db.rows("SELECT due, labels, title, notes FROM standalone_inbox WHERE id = ? AND done = 0", [id]).first else {
                throw AgentError("There is no open inbox item with that id.")
            }
            let values = try form.validated(keepingDue: row[0] as? String)
            let oldLabels = InboxLabels.parse(row[1] as? String)
            var edit = PhoneEdit(kind: .changeTask, target: id)
            var changed = false
            if values.title != (row[2] as? String) { edit.title = values.title; changed = true }
            if values.notes != (row[3] as? String ?? "") { edit.notes = values.notes; changed = true }
            if values.due != (row[0] as? String) { edit.due = values.due; edit.dueChanged = true; changed = true }
            if values.labels != oldLabels { edit.labels = values.labels; changed = true }
            try db.execute("UPDATE standalone_inbox SET title = ?, notes = ?, due = ?, labels = ? WHERE id = ?",
                           [values.title, values.notes, values.due, CachedInboxRemote.storedLabels(values.labels, hadLabels: row[1] != nil), id])
            let entry = try CachedInboxRemote.stored(id, db) ?? InboxEntry(id: id, title: values.title, due: values.due, notes: values.notes, labels: values.labels)
            return (entry, changed ? edit : nil)
        }
        if let edit { queue.append(edit) }
        return entry
    }

    /// Marks an item done. It stays in the table, so Resolved today and Reopen find it.
    public func markDone(id: String, at time: Date? = nil) throws {
        try unavailable()
        try database.write { db in
            guard try PhoneCacheDatabase.exists(db, "standalone_inbox", id) else { throw AgentError("There is no inbox item with that id.") }
            try db.execute("UPDATE standalone_inbox SET done = 1, done_at = ? WHERE id = ?", [(time ?? now()).timeIntervalSince1970, id])
        }
        queue.append(PhoneEdit(kind: .doneTask, target: id))
    }

    public func remove(id: String) throws {
        try unavailable()
        try database.write { db in
            guard try PhoneCacheDatabase.exists(db, "standalone_inbox", id) else { throw AgentError("There is no inbox item with that id.") }
            try db.execute("DELETE FROM standalone_inbox WHERE id = ?", [id])
        }
        queue.append(PhoneEdit(kind: .removeTask, target: id))
    }

    /// Puts an item this phone marked done back in the list under `InboxReopen.id(after:)`, the id the server gives it too. The old row
    /// stays done and leaves Resolved today. Throws `InboxReopen.unavailable` for an item that is not one this phone marked done.
    @discardableResult
    public func reopen(id: String) throws -> InboxEntry {
        try unavailable()
        let entry: InboxEntry = try database.write { db in
            guard let old = try db.rows("""
                SELECT id, title, due, notes, labels, created, url, sources, meeting, automation, automation_name, waiting_on, source_ref, done_at
                FROM standalone_inbox WHERE id = ? AND done = 1 AND done_at IS NOT NULL
                """, [id]).first.flatMap(CachedInboxRemote.entry) else { throw AgentError(InboxReopen.unavailable) }
            let newID = InboxReopen.id(after: id)
            try db.execute("UPDATE standalone_inbox SET done_at = NULL WHERE id = ?", [id])
            if let state = try db.rows("SELECT done FROM standalone_inbox WHERE id = ?", [newID]).first?.first as? Int64 {
                if state == 0 { return try CachedInboxRemote.stored(newID, db) ?? old }
                try db.execute("UPDATE standalone_inbox SET done = 0 WHERE id = ?", [newID])
                return try CachedInboxRemote.stored(newID, db) ?? old
            }
            try db.execute("""
                INSERT INTO standalone_inbox(id, title, notes, due, done, labels, url, created, meeting, automation, automation_name, waiting_on, source_ref)
                VALUES(?, ?, ?, ?, 0, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [newID, old.title, old.notes, old.due, old.labels.isEmpty ? nil : InboxLabels.encode(old.labels), old.url,
                      (old.created ?? now()).timeIntervalSince1970, old.meeting, old.automation, old.automationName, old.waitingOn, old.sourceRef])
            return try CachedInboxRemote.stored(newID, db) ?? old
        }
        queue.append(PhoneEdit(kind: .reopenTask, target: id))
        return entry
    }

    // MARK: Memory

    /// Adds a note to the page with this id. Throws a sentence for the form when the note is empty, too long or already on the page.
    /// The note's ref here is the id the phone made. The server gives its own, and the pull brings it.
    @discardableResult
    public func addNote(_ raw: String, toPage id: String) throws -> String {
        try unavailable()
        let text = try CachedMemory.cleanNote(raw)
        let at = now()
        let (ref, page): (String, String) = try database.write { db in
            guard let entity = try CachedMemory.resolve(id, db) else { throw AgentError("There is no memory page with that id.") }
            let held = try db.rows("SELECT text FROM standalone_memory_claims WHERE entity = ? AND invalid_at IS NULL", [entity]).compactMap { $0[0] as? String }
            guard !held.contains(where: { Self.same($0, text) }) else { throw AgentError("That note is already on this page.") }
            let ref = Self.newID("claim")
            try db.execute("INSERT INTO standalone_memory_claims(ref, entity, text, date, sources, pinned) VALUES(?, ?, ?, ?, '', 0)",
                           [ref, entity, text, CachedMemory.day(at)])
            let key = try db.rows("SELECT ref FROM standalone_memory_entities WHERE id = ?", [entity]).first?.first as? String ?? entity
            return (ref, key)
        }
        var edit = PhoneEdit(kind: .addNote, target: ref)
        edit.page = page; edit.text = text
        queue.append(edit)
        return ref
    }

    /// Adds a note to the page named `title`. The server adds notes to pages it has, so a title no page has throws. Returns the page's id.
    @discardableResult
    public func addNote(_ raw: String, title: String) throws -> String {
        try unavailable()
        let wanted = CachedMemory.normalize(title)
        guard !wanted.isEmpty else { throw AgentError("Give the page a title.") }
        let page = try database.read { db in
            try db.rows("SELECT id, name FROM standalone_memory_entities ORDER BY rowid").first { ($0[1] as? String).map(CachedMemory.normalize) == wanted }?.first as? String
        }
        guard let page else { throw AgentError("There is no page called \"\(title)\". Pick a page from the list, or ask the server to make it.") }
        try addNote(raw, toPage: page)
        return page
    }

    /// Changes the text of a note. The note keeps its ref here until the pull brings the server's.
    public func editNote(ref: String, to raw: String) throws {
        try unavailable()
        let text = try CachedMemory.cleanNote(raw)
        let changed: Bool = try database.write { db in
            guard let old = try db.rows("SELECT entity, text FROM standalone_memory_claims WHERE ref = ? AND invalid_at IS NULL", [ref]).first,
                  let entity = old[0] as? String, let oldText = old[1] as? String else { throw AgentError("There is no memory fact with that id.") }
            if text == oldText { return false }
            let others = try db.rows("SELECT text FROM standalone_memory_claims WHERE entity = ? AND ref != ? AND invalid_at IS NULL", [entity, ref]).compactMap { $0[0] as? String }
            guard !others.contains(where: { Self.same($0, text) }) else { throw AgentError("That note is already on this page.") }
            try db.execute("UPDATE standalone_memory_claims SET text = ? WHERE ref = ?", [text, ref])
            return true
        }
        guard changed else { return }
        // A note added here and not sent yet is still the add: it carries the new text.
        if !queue.replaceFirst(where: { $0.kind == .addNote && $0.target == ref }, { $0.text = text }) {
            var edit = PhoneEdit(kind: .editNote, target: ref)
            edit.text = text
            queue.append(edit)
        }
    }

    public func pin(claim ref: String, pinned: Bool) throws {
        try unavailable()
        try database.write { db in
            guard try !db.rows("SELECT 1 FROM standalone_memory_claims WHERE ref = ? AND invalid_at IS NULL", [ref]).isEmpty else {
                throw AgentError("There is no memory fact with that id.")
            }
            try db.execute("UPDATE standalone_memory_claims SET pinned = ? WHERE ref = ?", [Int64(pinned ? 1 : 0), ref])
        }
        var edit = PhoneEdit(kind: .pinNote, target: ref)
        edit.pinned = pinned
        queue.append(edit)
    }

    public func forget(claim ref: String) throws {
        try unavailable()
        let at = now().timeIntervalSince1970
        try database.write { db in
            guard try !db.rows("SELECT 1 FROM standalone_memory_claims WHERE ref = ? AND invalid_at IS NULL", [ref]).isEmpty else {
                throw AgentError("There is no memory fact with that id.")
            }
            try db.execute("UPDATE standalone_memory_claims SET invalid_at = ? WHERE ref = ?", [at, ref])
        }
        // A note added here and not sent yet needs no request at all.
        if !queue.removeFirst(where: { $0.kind == .addNote && $0.target == ref }) {
            queue.append(PhoneEdit(kind: .forgetNote, target: ref))
        }
    }

    public func delete(page id: String) throws {
        try unavailable()
        let at = now().timeIntervalSince1970
        let key: String = try database.write { db in
            guard let entity = try CachedMemory.resolve(id, db) else { throw AgentError("There is no memory page with that id.") }
            try db.execute("UPDATE standalone_memory_claims SET invalid_at = ? WHERE entity = ? AND invalid_at IS NULL", [at, entity])
            let ref = try db.rows("SELECT ref FROM standalone_memory_entities WHERE id = ?", [entity]).first?.first as? String
            try db.execute("DELETE FROM standalone_memory_entities WHERE id = ?", [entity])
            return ref ?? entity
        }
        queue.append(PhoneEdit(kind: .forgetPage, target: key))
    }

    private static func same(_ a: String, _ b: String) -> Bool {
        a.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == b.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    // MARK: Sent and dropped

    /// A note the server added got its own ref. The row the phone made for it goes, and the pull brings the server's.
    func forgetOptimistic(claim ref: String) {
        try? database.write { db in try db.execute("DELETE FROM standalone_memory_claims WHERE ref = ?", [ref]) }
    }

    /// The server refused an edit, so the cache goes back to what the server has: an item or note the phone made is dropped, and a
    /// row the edit changed is read from the change log again.
    func revert(_ edit: PhoneEdit) {
        do {
            switch edit.kind {
            case .addTask: try database.write { try $0.execute("DELETE FROM standalone_inbox WHERE id = ?", [edit.target]) }
            case .reopenTask:
                try database.write { try $0.execute("DELETE FROM standalone_inbox WHERE id = ?", [InboxReopen.id(after: edit.target)]) }
                // The old row left Resolved today when the phone reopened it; the log has the server's state.
                try restore(inbox: [edit.target])
            case .changeTask, .doneTask, .removeTask: try restore(inbox: [edit.target])
            case .addNote: forgetOptimistic(claim: edit.target)
            case .editNote, .pinNote, .forgetNote: try restore(claims: [edit.target])
            case .forgetPage: try restore(pages: [edit.target])
            case .dismissAlert: break
            }
        } catch {
            NSLog("ironpet: could not put the cache back after the server refused an edit: %@", error.localizedDescription)
        }
    }

    private func restore(inbox: [String] = [], claims: [String] = [], pages: [String] = []) throws {
        try database.write { try PhoneCacheDatabase.restoreRows($0, inbox: inbox, claims: claims, pages: pages) }
    }
}

extension PhoneEdits: InboxEditBackend {
    public func addItem(_ form: InboxForm) async throws -> RemoteSuggestion { RemoteSuggestion(try addTask(form)) }
    public func editItem(id: String, _ form: InboxForm) async throws -> RemoteSuggestion { RemoteSuggestion(try editTask(id: id, form)) }
}

/// The alerts the server synced, minus the ones the user dismissed that the server has not taken yet. Dismissing goes on the queue
/// and hides the alert at once.
public final class PhoneAlerts: @unchecked Sendable {
    private let alerts: CachedAlerts
    private let queue: PhoneEditQueue

    /// `node` is the server's node id, read at each call.
    public init(database: PhoneCacheDatabase, queue: PhoneEditQueue, node: @escaping () -> String?) {
        alerts = CachedAlerts(database: database, node: node)
        self.queue = queue
    }

    public func list() throws -> [RemoteAlert] {
        let hidden = Set(queue.pending.filter { $0.kind == .dismissAlert }.map(\.target))
        return try alerts.list().filter { !hidden.contains($0.id) }
    }

    public func dismiss(_ id: String) throws {
        queue.append(PhoneEdit(kind: .dismissAlert, target: id))
    }

    public func dismissAll() throws {
        for alert in try list() { try dismiss(alert.id) }
    }
}
