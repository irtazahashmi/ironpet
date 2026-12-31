import Foundation
import IronPetKit
#if canImport(Combine)
import Combine
#endif

/// The inbox Ghost keeps, in `ironpet.db`: action items from meeting summaries and things watcher automations and agents found. An
/// item stays until the user marks it done or removes it. The store has no task list; the task tables are dropped by migration 590.
@MainActor
package final class TaskStore {
    /// Fires before `suggestions` change.
    package let changes = ChangeSignal()
    package private(set) var suggestions: [TaskSuggestion] = [] { willSet { changes.send() } }

    package nonisolated static let migrations: [Database.Migration] = [
        .init(200, "tasks: items, links, events, suggestions", sql: """
            CREATE TABLE task_items(id TEXT PRIMARY KEY, title TEXT NOT NULL, notes TEXT NOT NULL, status TEXT NOT NULL,
                                    source TEXT NOT NULL, due REAL, created REAL NOT NULL, updated REAL NOT NULL, closed REAL) WITHOUT ROWID;
            CREATE TABLE task_links(task TEXT NOT NULL, position INTEGER NOT NULL, kind TEXT NOT NULL, ref TEXT NOT NULL, label TEXT,
                                    PRIMARY KEY(task, position)) WITHOUT ROWID;
            CREATE TABLE task_events(id INTEGER PRIMARY KEY AUTOINCREMENT, task TEXT NOT NULL, at REAL NOT NULL, by TEXT NOT NULL,
                                     kind TEXT NOT NULL, detail TEXT NOT NULL);
            CREATE INDEX task_events_by_task ON task_events(task, id);
            CREATE TABLE task_suggestions(id TEXT PRIMARY KEY, title TEXT NOT NULL, due TEXT, meeting TEXT NOT NULL,
                                          created REAL NOT NULL) WITHOUT ROWID;
            """),
        // Versions after 300 because they came after screen capture's. A development build numbered them 201 to 203, so a
        // database may already have these changes: each step checks before it runs.
        .init(303, "tasks: suggestions from automations") { db in
            if try !TaskStore.columns(db, "task_suggestions").contains("automation") {
                try db.script("""
                    CREATE TABLE task_suggestions_303(id TEXT PRIMARY KEY, title TEXT NOT NULL, due TEXT, notes TEXT NOT NULL DEFAULT '', url TEXT,
                                                      meeting TEXT, automation TEXT, automation_name TEXT, created REAL NOT NULL,
                                                      CHECK ((meeting IS NULL) <> (automation IS NULL))) WITHOUT ROWID;
                    INSERT INTO task_suggestions_303(id, title, due, meeting, created) SELECT id, title, due, meeting, created FROM task_suggestions;
                    DROP TABLE task_suggestions;
                    ALTER TABLE task_suggestions_303 RENAME TO task_suggestions;
                    """)
            }
            try db.script("""
                CREATE TABLE IF NOT EXISTS task_suggestion_keys(automation TEXT NOT NULL, key TEXT NOT NULL, at REAL NOT NULL,
                                                                PRIMARY KEY(automation, key)) WITHOUT ROWID;
                """)
        },
        .init(304, "tasks: waiting on someone else") { db in
            for table in ["task_items", "task_suggestions"] where try !TaskStore.columns(db, table).contains("waiting_on") {
                try db.execute("ALTER TABLE \(table) ADD COLUMN waiting_on TEXT")
            }
        },
        .init(305, "tasks: due reminders", sql: """
            CREATE TABLE IF NOT EXISTS task_due_marks(task TEXT PRIMARY KEY, due REAL NOT NULL, snoozed_until REAL) WITHOUT ROWID;
            """),
        // A table's CHECK cannot change in place, so the table is rebuilt with every row copied. `capture` holds the
        // fingerprint of a screen capture proposal, and exactly one of the three origin columns is set.
        .init(421, "tasks: suggestions from screen capture") { db in
            if try !TaskStore.columns(db, "task_suggestions").contains("capture") {
                try db.script("""
                    CREATE TABLE task_suggestions_421(id TEXT PRIMARY KEY, title TEXT NOT NULL, due TEXT, notes TEXT NOT NULL DEFAULT '', url TEXT,
                                                      meeting TEXT, automation TEXT, automation_name TEXT, created REAL NOT NULL, waiting_on TEXT,
                                                      capture TEXT, kind TEXT, target TEXT, changes TEXT, diff TEXT, quote TEXT, evidence TEXT,
                                                      CHECK ((meeting IS NOT NULL) + (automation IS NOT NULL) + (capture IS NOT NULL) = 1)) WITHOUT ROWID;
                    INSERT INTO task_suggestions_421(id, title, due, notes, url, meeting, automation, automation_name, created, waiting_on)
                        SELECT id, title, due, notes, url, meeting, automation, automation_name, created, waiting_on FROM task_suggestions;
                    DROP TABLE task_suggestions;
                    ALTER TABLE task_suggestions_421 RENAME TO task_suggestions;
                    """)
            }
        },
        .init(422, "tasks: where a task or suggestion came from") { db in
            for table in ["task_items", "task_suggestions"] where try !TaskStore.columns(db, table).contains("source_ref") {
                try db.execute("ALTER TABLE \(table) ADD COLUMN source_ref TEXT")
            }
        },
        // Numbered above every migration in the app (usage's 430 is the highest), so a database already past 430 still runs it.
        // A resolved suggestion leaves task_suggestions, so this keeps what happened to each one for the batch that produced it.
        .init(431, "tasks: what became of each screen capture suggestion", sql: """
            CREATE TABLE IF NOT EXISTS task_suggestion_outcomes(id INTEGER PRIMARY KEY AUTOINCREMENT, send_log INTEGER NOT NULL,
                suggestion TEXT NOT NULL, kind TEXT NOT NULL, title TEXT NOT NULL, quote TEXT NOT NULL DEFAULT '', outcome TEXT NOT NULL,
                task TEXT, note TEXT, at REAL NOT NULL);
            CREATE INDEX IF NOT EXISTS task_suggestion_outcomes_by_log ON task_suggestion_outcomes(send_log, id);
            """),
        // The in-app screen capture analysis is gone, so its proposals, their columns and the outcome log go with it. Suggestions from
        // meetings and automations are copied over unchanged. A table's CHECK cannot change in place, so the table is rebuilt.
        .init(441, "tasks: drop screen capture suggestions and outcomes") { db in
            try db.script("""
                CREATE TABLE task_suggestions_441(id TEXT PRIMARY KEY, title TEXT NOT NULL, due TEXT, notes TEXT NOT NULL DEFAULT '', url TEXT,
                                                  meeting TEXT, automation TEXT, automation_name TEXT, created REAL NOT NULL, waiting_on TEXT,
                                                  source_ref TEXT, CHECK ((meeting IS NULL) <> (automation IS NULL))) WITHOUT ROWID;
                INSERT INTO task_suggestions_441(id, title, due, notes, url, meeting, automation, automation_name, created, waiting_on, source_ref)
                    SELECT id, title, due, notes, url, meeting, automation, automation_name, created, waiting_on, source_ref
                    FROM task_suggestions WHERE meeting IS NOT NULL OR automation IS NOT NULL;
                DROP TABLE task_suggestions;
                ALTER TABLE task_suggestions_441 RENAME TO task_suggestions;
                DROP TABLE IF EXISTS task_suggestion_outcomes;
                """)
        },
        // Numbered above every migration in the app (memory's 510 is the highest), so a database already past 510 still runs it.
        .init(520, "tasks: labels", sql: """
            CREATE TABLE IF NOT EXISTS task_labels(task TEXT NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL,
                                                   PRIMARY KEY(task, key)) WITHOUT ROWID;
            """),
        // The task scan files suggestions that belong to no meeting and no automation, and some of them change an existing task. The
        // table's CHECK cannot change in place, so it is rebuilt: exactly one of meeting, automation and scan names the origin. The
        // scan's cursors live here and not in memory, so Forget Everything does not make it read old text again.
        .init(550, "tasks: task scan suggestions, update suggestions and scan cursors") { db in
            try db.script("""
                CREATE TABLE task_suggestions_550(id TEXT PRIMARY KEY, title TEXT NOT NULL, due TEXT, notes TEXT NOT NULL DEFAULT '', url TEXT,
                                                  meeting TEXT, automation TEXT, automation_name TEXT, created REAL NOT NULL, waiting_on TEXT,
                                                  source_ref TEXT, scan INTEGER NOT NULL DEFAULT 0, update_task TEXT, update_title TEXT,
                                                  update_note TEXT, update_done INTEGER NOT NULL DEFAULT 0, update_waiting TEXT,
                                                  CHECK ((meeting IS NOT NULL) + (automation IS NOT NULL) + scan = 1)) WITHOUT ROWID;
                INSERT INTO task_suggestions_550(id, title, due, notes, url, meeting, automation, automation_name, created, waiting_on, source_ref)
                    SELECT id, title, due, notes, url, meeting, automation, automation_name, created, waiting_on, source_ref FROM task_suggestions;
                DROP TABLE task_suggestions;
                ALTER TABLE task_suggestions_550 RENAME TO task_suggestions;
                CREATE TABLE IF NOT EXISTS task_scan_cursors(key TEXT PRIMARY KEY, item TEXT NOT NULL, at REAL NOT NULL) WITHOUT ROWID;
                """)
        },
        // Which install and which agent made a change. Old rows keep both columns empty. On `task_items` the columns name the last writer;
        // `task_events` names the writer of each event, so the creator is the node and agent of the `created` event.
        .init(552, "tasks: node and agent on every change") { db in
            for table in ["task_items", "task_events"] {
                let existing = try TaskStore.columns(db, table)
                for column in ["node_id", "agent_id"] where !existing.contains(column) {
                    try db.execute("ALTER TABLE \(table) ADD COLUMN \(column) TEXT")
                }
            }
        },
        // The tickler: a task stays out of the list until `defer_until`. Nothing to fill in for existing tasks.
        .init(580, "tasks: defer until") { db in
            if !(try TaskStore.columns(db, "task_items")).contains("defer_until") {
                try db.execute("ALTER TABLE task_items ADD COLUMN defer_until REAL")
            }
        },
        // The task scan's clarify proposal on a new suggestion: context, area, two-minute and someday.
        .init(581, "tasks: clarify proposals on suggestions") { db in
            let existing = try TaskStore.columns(db, "task_suggestions")
            for (column, type) in [("clarify_context", "TEXT"), ("clarify_area", "TEXT"), ("clarify_two_minute", "INTEGER"),
                                   ("clarify_someday", "INTEGER")] where !existing.contains(column) {
                try db.execute("ALTER TABLE task_suggestions ADD COLUMN \(column) \(type)")
            }
        },
        // Waiting for: when the user asked. Tasks already waiting start from their last change.
        .init(583, "tasks: asked at") { db in
            if !(try TaskStore.columns(db, "task_items")).contains("asked_at") {
                try db.execute("ALTER TABLE task_items ADD COLUMN asked_at REAL")
                try db.execute("UPDATE task_items SET asked_at = updated WHERE waiting_on IS NOT NULL")
            }
        },
        // The task list, the board and the GTD views are gone, and every task with them. Nothing is exported. Inbox items from
        // meetings and automations keep their rows. The ones the task scan filed, its proposed changes to tasks, and the items waiting on someone else go. A table's CHECK
        // cannot change in place, so `task_suggestions` is rebuilt without the columns the tasks needed. Every drop is `IF EXISTS`,
        // because a database below 580 never had some of these tables.
        .init(590, "inbox: drop the tasks, keep the suggestions") { db in
            try db.script("""
                DROP TABLE IF EXISTS task_items;
                DROP TABLE IF EXISTS task_links;
                DROP TABLE IF EXISTS task_events;
                DROP TABLE IF EXISTS task_labels;
                DROP TABLE IF EXISTS task_due_marks;
                DROP TABLE IF EXISTS task_scan_cursors;
                DROP TABLE IF EXISTS task_projects;
                DROP TABLE IF EXISTS task_areas;
                DROP TABLE IF EXISTS task_goals;
                DROP TABLE IF EXISTS task_key_results;
                CREATE TABLE task_suggestions_590(id TEXT PRIMARY KEY, title TEXT NOT NULL, due TEXT, notes TEXT NOT NULL DEFAULT '', url TEXT,
                                                  meeting TEXT, automation TEXT, automation_name TEXT, created REAL NOT NULL, waiting_on TEXT,
                                                  source_ref TEXT, CHECK ((meeting IS NULL) <> (automation IS NULL))) WITHOUT ROWID;
                INSERT INTO task_suggestions_590(id, title, due, notes, url, meeting, automation, automation_name, created, waiting_on, source_ref)
                    SELECT id, title, due, notes, url, meeting, automation, automation_name, created, waiting_on, source_ref
                    FROM task_suggestions WHERE (meeting IS NOT NULL OR automation IS NOT NULL) AND update_task IS NULL AND waiting_on IS NULL;
                DROP TABLE task_suggestions;
                ALTER TABLE task_suggestions_590 RENAME TO task_suggestions;
                """)
            // The public ids of tasks and quick filters point at nothing now. Only a full database has the ref table.
            let hasRefs = try db.rows("SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'record_refs'")
            if !hasRefs.isEmpty { try db.execute("DELETE FROM record_refs WHERE kind IN ('task', 'filter')") }
        },
        // Notes added to an inbox item by the user, the CLI or an agent. They are append-only and go when the item does.
        .init(591, "inbox: notes on an item", sql: """
            CREATE TABLE IF NOT EXISTS task_suggestion_notes(id INTEGER PRIMARY KEY AUTOINCREMENT, item TEXT NOT NULL, at REAL NOT NULL,
                                                             by TEXT NOT NULL, text TEXT NOT NULL);
            CREATE INDEX IF NOT EXISTS task_suggestion_notes_by_item ON task_suggestion_notes(item, id);
            """),
        // An item lists every place it came from, so a mail about a meeting's item adds a source instead of a second item. Each row gets
        // its one source from its origin and url. A key remembers the item it made, so the same id arriving again updates that item
        // while it is in the inbox. A resolved item keeps its reason here after it leaves the list.
        .init(592, "inbox: sources, key to item, resolved items") { db in
            try db.script("""
                CREATE TABLE IF NOT EXISTS task_suggestion_sources(suggestion TEXT NOT NULL, position INTEGER NOT NULL, kind TEXT NOT NULL,
                                                                   ref TEXT NOT NULL, url TEXT, label TEXT,
                                                                   PRIMARY KEY(suggestion, position)) WITHOUT ROWID;
                INSERT OR IGNORE INTO task_suggestion_sources(suggestion, position, kind, ref, url, label)
                    SELECT id, 0, CASE WHEN meeting IS NOT NULL THEN 'meeting' ELSE 'automation' END, COALESCE(meeting, automation), url,
                           CASE WHEN meeting IS NOT NULL THEN 'Meeting' ELSE automation_name END
                    FROM task_suggestions;
                CREATE TABLE IF NOT EXISTS task_suggestion_resolved(id INTEGER PRIMARY KEY AUTOINCREMENT, item TEXT NOT NULL, title TEXT NOT NULL,
                                                                    due TEXT, notes TEXT NOT NULL DEFAULT '', created REAL NOT NULL,
                                                                    resolved REAL NOT NULL, reason TEXT NOT NULL, sources TEXT NOT NULL);
                """)
            if try !TaskStore.columns(db, "task_suggestion_keys").contains("item") {
                try db.execute("ALTER TABLE task_suggestion_keys ADD COLUMN item TEXT")
            }
        },
        // Where the inbox scan stopped reading: the last chat message and the last screen capture it has read. They live here and not
        // in memory, so Forget Everything does not make the scan read old text again.
        .init(593, "inbox: scan cursors", sql: """
            CREATE TABLE IF NOT EXISTS inbox_scan_cursors(key TEXT PRIMARY KEY, item TEXT NOT NULL, at REAL NOT NULL) WITHOUT ROWID;
            """),
        // Who resolved an item. Items resolved before this keep the column empty, and the Inbox says the resolver is unknown.
        // Numbered above every other feature's migrations, because a database already at a higher version would skip it. It was 594
        // once, below the 600 to 603 of other stores, and databases at 603 never got the column. `MigrationOrderTests` checks this.
        .init(604, "inbox: who resolved an item") { db in
            if try !TaskStore.columns(db, "task_suggestion_resolved").contains("resolved_by") {
                try db.execute("ALTER TABLE task_suggestion_resolved ADD COLUMN resolved_by TEXT")
            }
        },
        // The user's labels on an item: the text of a JSON array (`InboxLabels`). It is NULL until a label is first set, so an item that
        // never had one adds nothing to the sync log. Not the `task_labels` table of migration 520, which migration 590 dropped.
        // Numbered above every migration in the app (the sync log's 634 is the highest).
        .init(635, "inbox: labels") { db in
            if try !TaskStore.columns(db, "task_suggestions").contains("labels") {
                try db.execute("ALTER TABLE task_suggestions ADD COLUMN labels TEXT")
            }
        },
        // Recently closed items (done, removed or resolved), so inbox scans see what is already finished and never re-add it across scopes.
        // Numbered above every migration in the app (MeetingStore's 656 is the highest).
        .init(657, "inbox: closed item history for scan deduplication", sql: """
            CREATE TABLE IF NOT EXISTS task_suggestion_closed(
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                item TEXT NOT NULL,
                title TEXT NOT NULL,
                normalized_title TEXT NOT NULL,
                url TEXT,
                closed_at REAL NOT NULL,
                kind TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS task_suggestion_closed_at ON task_suggestion_closed(closed_at);
            CREATE INDEX IF NOT EXISTS task_suggestion_closed_title ON task_suggestion_closed(normalized_title);
            """),
    ]

    /// Where the inbox scan stopped in `key` (a chat's id, or `screen`), or nil when it has not read it.
    package func scanCursor(_ key: String) -> (item: String, at: Date)? {
        guard let row = (try? database.read { try $0.rows("SELECT item, at FROM inbox_scan_cursors WHERE key = ?", [key]) })?.first,
              let item = row[0] as? String else { return nil }
        return (item, Date(timeIntervalSince1970: row[1] as? Double ?? 0))
    }

    package func setScanCursor(_ key: String, item: String) {
        try? database.write {
            try $0.execute("""
                INSERT INTO inbox_scan_cursors(key, item, at) VALUES(?, ?, ?)
                ON CONFLICT(key) DO UPDATE SET item = excluded.item, at = excluded.at
                """, [key, item, now().timeIntervalSince1970])
        }
    }

    /// A source reference as stored: a JSON object, keys sorted.
    package nonisolated static func refText(_ object: [String: Any]) -> String? { TaskRef.text(object) }

    /// The column names of `table`, empty when it does not exist.
    package nonisolated static func columns(_ db: Database.Connection, _ table: String) throws -> Set<String> {
        Set(try db.rows("SELECT name FROM pragma_table_info(?)", [table]).compactMap { $0[0] as? String })
    }

    /// Items one automation can have waiting. More wait in the watcher until the user marks some done or removes them.
    package static let maxPendingPerAutomation = 50
    /// How long an automation's suggested keys are remembered, so a removed item does not come back.
    package static let keepSuggestedKeysDays = 365

    /// Called after any change.
    package var onChange: (() -> Void)?
    /// Called with the items a call added, after they are stored. Not called when a launch loads the items already there.
    package var onAdded: (([TaskSuggestion]) -> Void)?
    /// Called with an item that was marked done, before it leaves the list, so the activity log can keep what was finished.
    package var onDone: ((TaskSuggestion) -> Void)?
    /// Where changes are published for API clients: `suggestions.changed`.
    package weak var events: APIEventBus?

    func didChange() {
        events?.publish(.suggestionsChanged, id: nil)
        onChange?()
    }

    let database: Database
    let now: () -> Date
    private var lastPrune = Date.distantPast
    /// Whether the inbox tables have `node_id` and `agent_id` (migration 609). A test that opens only this store's migrations has neither.
    private let provenanceColumns: Bool
    /// Whether the table has `labels` (migration 635). A test that opens an older schema, such as the sync log's upgrade tests, does not.
    private let labelsColumn: Bool

    package init(database: Database, now: @escaping () -> Date = Date.init) {
        self.database = database
        self.now = now
        let existing = (try? database.read { try Self.columns($0, "task_suggestions") }) ?? []
        provenanceColumns = existing.contains("node_id")
        labelsColumn = existing.contains("labels")
        prune()
        reload()
    }

    // MARK: Reading

    /// The public ids of records kept in the same database.
    package var records: RecordRefs { RecordRefs(database: database) }

    /// Why the database is unavailable, when the inbox is only in memory.
    package var unavailable: String? { database.unavailableReason }

    // MARK: Suggestions

    /// Stores meeting action items. Items already in the inbox are skipped.
    @discardableResult
    package func suggest(_ items: [(title: String, due: String?, waitingOn: String?)], meeting: URL) -> [TaskSuggestion] {
        let drafts = items.map { TaskSuggestion.Draft(key: "", title: $0.title, due: $0.due, waitingOn: $0.waitingOn) }
        return Self.added(file(drafts, origin: .meeting(meeting), scope: nil, sourceRef: nil, kind: .meeting, ref: meeting.path))
    }

    /// Stores what a watcher automation proposed. A key this automation suggested before updates its item while the item is in the
    /// inbox, and is left out after the item was marked done, removed or resolved. Returns the new items.
    @discardableResult
    package func suggest(_ drafts: [TaskSuggestion.Draft], automation id: String, name: String, by agentID: AgentID = .default) -> [TaskSuggestion] {
        Self.added(file(drafts, automation: id, name: name, by: agentID))
    }

    /// `suggest` with what happened to each draft.
    package func file(_ drafts: [TaskSuggestion.Draft], automation id: String, name: String, by agentID: AgentID = .default) -> [SuggestFiling] {
        let name = TaskSuggestion.Draft.clean(name, limit: 100, newlines: false)
        return file(drafts, origin: .automation(id: id, name: name.isEmpty ? id : name), scope: id, sourceRef: nil, kind: .automation, ref: id,
                    agentID: agentID)
    }

    /// Stores what an agent proposed through `inbox_add`. It goes through the same path as a watcher's `suggest_task`, so the
    /// same dedupe and limits apply. Agent suggestions share one scope per origin kind (`agent:email`, `agent:pr`), so an id from
    /// mail never collides with an automation's id or with an id from another kind. `sourceRef` is the origin the agent gave.
    @discardableResult
    package func suggest(_ draft: TaskSuggestion.Draft, agent kind: TaskSource, sourceRef: String, by agentID: AgentID = .default) -> [TaskSuggestion] {
        file(draft, agent: kind, sourceRef: sourceRef, by: agentID).compactMap { $0.change.keepsItem ? $0.item : nil }
    }

    /// `suggest(_:agent:sourceRef:)` with what happened.
    package func file(_ draft: TaskSuggestion.Draft, agent kind: TaskSource, sourceRef: String, by agentID: AgentID = .default) -> [SuggestFiling] {
        let ref = (TaskJSON.refValue(sourceRef) as? [String: Any])?["ref"] as? String ?? ""
        return file([draft], origin: .automation(id: "agent:\(kind.rawValue)", name: "\(kind.rawValue) agent"), scope: "agent:\(kind.rawValue)",
                    sourceRef: sourceRef, kind: kind, ref: ref, agentID: agentID)
    }

    private static func added(_ filings: [SuggestFiling]) -> [TaskSuggestion] {
        filings.compactMap { $0.change == .added ? $0.item : nil }
    }

    /// The one path every draft takes. `scope` is the automation id or `agent:<kind>` the draft's id belongs to, nil for meetings.
    /// `agentID` is the agent the change log names as the writer.
    private func file(_ drafts: [TaskSuggestion.Draft], origin: TaskSuggestion.Origin, scope: String?, sourceRef: String?, kind: TaskSource,
                      ref: String, agentID: AgentID? = .default, fixedID: String? = nil) -> [SuggestFiling] {
        // Compared by `ActionItems.normalized`, so a regenerated summary that words an item with another case, spacing or
        // closing full stop does not offer it a second time.
        let time = now()
        var items = suggestions
        var filings: [SuggestFiling] = []
        var writes: [(TaskSuggestion, isNew: Bool, key: String?)] = []
        var newKeys: [(key: String, item: String?)] = []
        var taken = Set(items.map(\.id))
        var seenKeys = Set<String>()
        var waiting = scope.map { scope in items.filter { if case .automation(let other, _) = $0.origin { return other == scope } else { return false } }.count } ?? 0
        let known = scope.map(keyItems) ?? [:]
        var pendingKeys: [String: String?] = [:]

        func replace(_ item: TaskSuggestion) {
            if let index = items.firstIndex(where: { $0.id == item.id }) { items[index] = item }
            if let index = writes.firstIndex(where: { $0.0.id == item.id }) { writes[index].0 = item }
        }

        for draft in drafts {
            let key = draft.key
            if scope != nil {
                guard seenKeys.insert(key).inserted else { filings.append(SuggestFiling(change: .ignored("id \"\(key)\" appears twice in one call"))); continue }
            }
            let source = InboxSource(kind: kind, ref: ref, url: draft.url,
                                     label: Self.label(origin: origin, kind: kind))

            // 1. An id used before: update its item, or stay out when the item is gone.
            if scope != nil, let entry = pendingKeys[key] ?? known[key] {
                guard let itemID = entry, let current = items.first(where: { $0.id == itemID }) else {
                    filings.append(SuggestFiling(change: .ignored("this id was added before and the item is no longer in the inbox")))
                    continue
                }
                var changed = current
                let didChange = Self.apply(draft, source: source, to: &changed, replaceTitle: true)
                if didChange {
                    replace(changed)
                    if !writes.contains(where: { $0.0.id == changed.id }) { writes.append((changed, false, nil)) }
                }
                filings.append(SuggestFiling(change: didChange ? .updated : .ignored("this id is already in the inbox with the same text"), item: changed))
                continue
            }

            // 2. The caller named an existing item, or the url is one an item already has: add a source to it.
            if scope != nil {
                var target: TaskSuggestion?
                var byURL = false
                if let named = draft.sameAs?.trimmingCharacters(in: .whitespacesAndNewlines), !named.isEmpty {
                    guard let found = items.first(where: { $0.id == named }) ?? self.itemForKey(named, scope: scope, items: items, pending: pendingKeys) else {
                        filings.append(SuggestFiling(change: .ignored("same_as \"\(named)\" is not an item in the inbox. It may have been done, removed or resolved, or the id is wrong. Nothing was added.")))
                        continue
                    }
                    target = found
                } else if let url = draft.url {
                    target = items.first { $0.sources.contains { $0.url.map(InboxSource.normalized) == InboxSource.normalized(url) } }
                    byURL = true
                }
                if let target {
                    var changed = target
                    _ = Self.apply(draft, source: source, to: &changed, replaceTitle: false, keepDue: byURL)
                    replace(changed)
                    if !writes.contains(where: { $0.0.id == changed.id }) { writes.append((changed, false, nil)) }
                    pendingKeys[key] = .some(changed.id)
                    newKeys.append((key, changed.id))
                    filings.append(SuggestFiling(change: .merged, item: changed))
                    continue
                }
            }

            // 3. A new item.
            guard let title = try? TaskValidator.title(draft.title) else { filings.append(SuggestFiling(change: .ignored("bad title"))); continue }
            guard !items.contains(where: { ActionItems.normalized($0.title) == ActionItems.normalized(title) }) else {
                filings.append(SuggestFiling(change: .ignored("the title is already in the inbox")))
                continue
            }
            guard scope == nil || scope == Self.userScope || waiting < Self.maxPendingPerAutomation else {
                filings.append(SuggestFiling(change: .ignored("this source already has \(Self.maxPendingPerAutomation) items waiting")))
                continue
            }
            // A random id, so two devices that file the same title never pick the same id. Items from before keep their slug ids.
            let id = fixedID.flatMap { taken.contains($0) ? nil : $0 } ?? RecordID.make(.inbox, taken: { taken.contains($0) })
            taken.insert(id)
            let waitingOn = draft.waitingOn.flatMap { try? TaskValidator.waitingOn(String($0.prefix(TaskValidator.maxWaitingOn))) }
            let reference: [String: Any]
            switch origin {
            case .meeting(let folder):
                reference = ["ref": folder.path, "reason": "Action item from the meeting summary", "meeting": folder.path]
            case .automation(let automation, let name):
                reference = ["ref": automation, "reason": Self.suggestedByReason(name), "automation": automation,
                             "at": ISO8601DateFormatter().string(from: time)]
            }
            let item = TaskSuggestion(id: id, title: title, due: draft.due, notes: draft.notes, url: draft.url, origin: origin, created: time,
                                      waitingOn: waitingOn, sourceRef: sourceRef ?? draft.sourceRef ?? Self.refText(reference), sources: [source],
                                      labels: draft.labels)
            items.append(item)
            writes.append((item, true, scope == nil ? nil : key))
            if scope != nil { pendingKeys[key] = .some(id); newKeys.append((key, id)) }
            waiting += 1
            filings.append(SuggestFiling(change: .added, item: item))
        }
        guard !writes.isEmpty || !newKeys.isEmpty else { return filings }
        do {
            try database.write { db in
                for (key, item) in newKeys {
                    guard let scope else { continue }
                    try db.execute("INSERT OR REPLACE INTO task_suggestion_keys(automation, key, at, item) VALUES(?, ?, ?, ?)",
                                   [scope, key, time.timeIntervalSince1970, item])
                }
                let provenance = provenanceColumns ? Provenance.current(db, agent: agentID ?? .default) : nil
                for (item, isNew, _) in writes {
                    if isNew { try Self.insert(item, provenance, db) } else { try Self.update(item, provenance, db) }
                }
                try SyncLog.record(db, agent: agentID, now: time)
            }
        } catch {
            NSLog("ironpet: could not store inbox items: \(error.localizedDescription)")
            return drafts.map { _ in SuggestFiling(change: .ignored("the inbox could not be saved")) }
        }
        reload()
        didChange()
        let added = filings.compactMap { $0.change == .added ? $0.item : nil }
        if !added.isEmpty { onAdded?(added) }
        return filings
    }

    private static func label(origin: TaskSuggestion.Origin, kind: TaskSource) -> String {
        switch origin {
        case .meeting: return "Meeting"
        case .automation(let id, let name): return id.hasPrefix("agent:") ? InboxSource.displayName(kind) : name
        }
    }

    /// Applies a draft to an item the draft is about. Returns whether anything changed. Text the draft leaves out stays as it is, so a
    /// follow-up that only carries a new due date keeps the title and notes. A merge keeps the title and the notes that are there.
    private static func apply(_ draft: TaskSuggestion.Draft, source: InboxSource, to item: inout TaskSuggestion, replaceTitle: Bool, keepDue: Bool = false) -> Bool {
        let before = item
        if replaceTitle, let title = try? TaskValidator.title(draft.title) { item.title = title }
        // A merge by url keeps the due date the item has, since the url can match something that only looks the same.
        if let due = draft.due, !keepDue { item.due = due }
        if !draft.notes.isEmpty, replaceTitle || item.notes.isEmpty { item.notes = draft.notes }
        // An update takes the new page. A merge keeps the page the item has, and the new one is listed as a source.
        if let url = draft.url, replaceTitle || item.url == nil { item.url = url }
        // A source adds a place only when it names something and is not one the item lists. The same reference with a new page
        // changes that source's page, so a follow-up does not list the mail twice.
        if source.url != nil || !source.ref.isEmpty {
            if let index = item.sources.firstIndex(where: { $0.isSame(as: source) }) {
                if let url = source.url, item.sources[index].url == nil || replaceTitle { item.sources[index].url = url }
            } else {
                item.sources.append(source)
            }
        }
        return item != before
    }

    /// The item a caller's own id names: an id it used in its own scope, or for an agent an id any kind of agent used.
    private func itemForKey(_ name: String, scope: String?, items: [TaskSuggestion], pending: [String: String?]) -> TaskSuggestion? {
        guard let scope else { return nil }
        if let id = (pending[name] ?? keyItems(scope)[name]) ?? nil, let item = items.first(where: { $0.id == id }) { return item }
        guard scope.hasPrefix("agent:") else { return nil }
        for other in agentScopes where other != scope {
            if let id = keyItems(other)[name] ?? nil, let item = items.first(where: { $0.id == id }) { return item }
        }
        return nil
    }

    /// Every key of a scope with the item it made, nil once the item left the inbox.
    private func keyItems(_ scope: String) -> [String: String?] {
        let rows = (try? database.read { db in try db.rows("SELECT key, item FROM task_suggestion_keys WHERE automation = ?", [scope]) }) ?? []
        var result: [String: String?] = [:]
        for row in rows { if let key = row[0] as? String { result[key] = .some(row[1] as? String) } }
        return result
    }

    /// `provenance` is nil when the table has no node and agent columns.
    nonisolated static func insert(_ s: TaskSuggestion, _ provenance: Provenance?, _ db: Database.Connection) throws {
        var meeting: String?, automation: String?, name: String?
        switch s.origin {
        case .meeting(let folder): meeting = folder.path
        case .automation(let id, let n): (automation, name) = (id, n)
        }
        try db.execute("""
            INSERT INTO task_suggestions(id, title, due, notes, url, meeting, automation, automation_name, created, waiting_on, source_ref)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [s.id, s.title, s.due, s.notes, s.url?.absoluteString, meeting, automation, name, s.created.timeIntervalSince1970,
                  s.waitingOn, s.sourceRef])
        if !s.labels.isEmpty, try columns(db, "task_suggestions").contains("labels") {
            try db.execute("UPDATE task_suggestions SET labels = ? WHERE id = ?", [InboxLabels.encode(s.labels), s.id])
        }
        if provenance != nil { try number(s.id, db) }
        try stamp(s.id, provenance, db)
        try writeSources(s, db)
    }

    /// The node and agent columns name the last writer, as on the other stores' tables.
    private static func update(_ s: TaskSuggestion, _ provenance: Provenance?, _ db: Database.Connection) throws {
        try db.execute("UPDATE task_suggestions SET title = ?, due = ?, notes = ?, url = ? WHERE id = ?",
                       [s.title, s.due, s.notes, s.url?.absoluteString, s.id])
        // An item that never had a label keeps NULL, so it logs nothing. One whose labels were all removed stores `[]`, which syncs.
        if try columns(db, "task_suggestions").contains("labels") {
            let labels = InboxLabels.encode(s.labels)
            try db.execute("UPDATE task_suggestions SET labels = CASE WHEN ? = '[]' AND labels IS NULL THEN NULL ELSE ? END WHERE id = ?",
                           [labels, labels, s.id])
        }
        try stamp(s.id, provenance, db)
        try writeSources(s, db)
    }

    nonisolated private static func stamp(_ id: String, _ provenance: Provenance?, _ db: Database.Connection) throws {
        guard let provenance else { return }
        try db.execute("UPDATE task_suggestions SET node_id = ?, agent_id = ? WHERE id = ?", provenance.columns + [id])
    }

    /// Numbers a new item after every other, so items filed in one call keep their order. Ids are random and cannot order them.
    nonisolated private static func number(_ id: String, _ db: Database.Connection) throws {
        try db.execute("UPDATE task_suggestions SET filed = (SELECT COALESCE(MAX(filed), 0) + 1 FROM task_suggestions) WHERE id = ?", [id])
    }

    /// Rewrites an item's sources. A source that was there keeps its entry id in the change log, matched by kind and ref in order, so a
    /// source another node added is not logged again under this node's id. A new one gets this node's id for its position.
    nonisolated private static func writeSources(_ s: TaskSuggestion, _ db: Database.Connection) throws {
        let node = try columns(db, "task_suggestion_sources").contains("entry") ? NodeIdentity.nodeID(db) : nil
        var entries: [String: [String]] = [:]
        func key(_ kind: Any?, _ ref: Any?) -> String { "\(kind as? String ?? "")|\(ref as? String ?? "")" }
        if node != nil {
            for row in try db.rows("SELECT kind, ref, entry FROM task_suggestion_sources WHERE suggestion = ? ORDER BY position", [s.id]) {
                if let entry = row[2] as? String { entries[key(row[0], row[1]), default: []].append(entry) }
            }
        }
        try db.execute("DELETE FROM task_suggestion_sources WHERE suggestion = ?", [s.id])
        for (position, source) in s.sources.enumerated() {
            try db.execute("INSERT INTO task_suggestion_sources(suggestion, position, kind, ref, url, label) VALUES(?, ?, ?, ?, ?, ?)",
                           [s.id, position, source.kind.rawValue, source.ref, source.url?.absoluteString, source.label])
            guard let node else { continue }
            let match = key(source.kind.rawValue, source.ref)
            let entry = entries[match]?.isEmpty == false ? entries[match]!.removeFirst() : "\(node):\(s.id)/\(position)"
            try db.execute("UPDATE task_suggestion_sources SET entry = ? WHERE suggestion = ? AND position = ?", [entry, s.id, position])
        }
    }

    // MARK: Done, remove, resolve

    /// The reason recorded in `task_suggestion_resolved` when an item is marked done.
    package static let doneReason = "Marked done"

    /// Takes an item off the list because the user (or an agent) is done with it, and records it in `task_suggestion_resolved` so it
    /// appears under Resolved today. `agentID` nil is the user ("You"); otherwise the agent's name (or `resolvedBy` if given) is stored.
    package func done(_ suggestionID: String, by agentID: AgentID? = .default, resolvedBy: String? = nil) throws {
        guard let item = suggestions.first(where: { $0.id == suggestionID }) else { throw TaskError(message: "no inbox item \"\(suggestionID)\"") }
        onDone?(item)
        let resolvedAt = now()
        let snapshot = try TaskReopen.snapshot(item, database)
        try removeSuggestion(item, closedKind: "done", agentID: agentID) { db in
            let resolver = Self.doneResolver(resolvedBy: resolvedBy, agentID: agentID, db: db)
            try Self.insertResolved(item, reason: Self.doneReason, resolved: resolvedAt, resolver: resolver, db: db)
        }
        reopenable[suggestionID] = snapshot
    }

    // MARK: Reopen

    /// Items marked done in this run, by their old id.
    private var reopenable: [String: TaskReopen.Snapshot] = [:]

    /// "Suggested by the Gmail watcher" for an automation named "Gmail". A name that already ends in "watcher" is not given a second one.
    package static func suggestedByReason(_ name: String) -> String {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.lowercased().hasSuffix("watcher") ? "Suggested by the \(clean)" : "Suggested by the \(clean) watcher"
    }

    /// Puts an item marked done in this run back in the inbox, under `InboxReopen.id(after:)`. A delete is final in sync, so it is a
    /// new record with the old one's title, description, due date, labels, sources, created time, url, origin and notes. It adds no
    /// note, and the old id leaves Resolved today and the closed list. Two devices that reopen the same item make the same record.
    /// Throws "This task can't be reopened any more." after a restart, or for an item that was done on another device.
    @discardableResult
    package func reopen(_ suggestionID: String, by agentID: AgentID? = nil) throws -> TaskSuggestion {
        guard let snapshot = reopenable[suggestionID] else { throw TaskError(message: InboxReopen.unavailable) }
        let newID = TaskReopen.freeID(after: suggestionID, database)
        if let open = suggestions.first(where: { $0.id == newID }) {
            reopenable[suggestionID] = nil
            TaskReopen.forget(suggestionID, database)
            return open
        }
        let item = snapshot.item.reopened(as: newID)
        do {
            try TaskReopen.write(snapshot, as: item, from: suggestionID, agent: agentID, now: now(), provenanceColumns: provenanceColumns, database)
        } catch {
            throw TaskError(message: "could not reopen the item: \(error.localizedDescription)")
        }
        reopenable[suggestionID] = nil
        reload()
        didChange()
        return suggestions.first { $0.id == newID } ?? item
    }

    /// Takes an item off the list because it is wrong or a duplicate. `note` is checked and not kept.
    package func remove(_ suggestionID: String, note: String? = nil, by agentID: AgentID? = .default) throws {
        guard let item = suggestions.first(where: { $0.id == suggestionID }) else { throw TaskError(message: "no inbox item \"\(suggestionID)\"") }
        _ = try note.map { try TaskValidator.notes($0) }
        try removeSuggestion(item, closedKind: "removed", agentID: agentID)
    }

    /// Takes an item off the list because its source settled it (the mail was answered, the event passed). The reason and the resolver
    /// `by` are kept in a resolved record with the item's title, due date and sources, and the item's id stays ignored like a removed one.
    @discardableResult
    package func resolve(_ suggestionID: String, reason: String, by: String, agent agentID: AgentID = .default) throws -> ResolvedSuggestion {
        guard let item = suggestions.first(where: { $0.id == suggestionID }) else { throw TaskError(message: "no inbox item \"\(suggestionID)\"") }
        let reason = try Self.validReason(reason)
        let resolver = Self.resolverName(by)
        let record = ResolvedSuggestion(id: item.id, title: item.title, reason: reason, resolved: now(), created: item.created, due: item.due,
                                        sources: item.sources, resolvedBy: resolver)
        try removeSuggestion(item, closedKind: "resolved", agentID: agentID) { db in
            try Self.insertResolved(item, reason: reason, resolved: record.resolved, resolver: resolver, db: db)
        }
        return record
    }

    private static func insertResolved(_ item: TaskSuggestion, reason: String, resolved: Date, resolver: String, db: Database.Connection) throws {
        let sources = String(data: (try? JSONEncoder().encode(item.sources)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
        try db.execute("""
            INSERT INTO task_suggestion_resolved(item, title, due, notes, created, resolved, reason, sources, resolved_by)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [item.id, item.title, item.due, item.notes, item.created.timeIntervalSince1970, resolved.timeIntervalSince1970,
                  reason, sources, resolver])
    }

    private static func doneResolver(resolvedBy: String?, agentID: AgentID?, db: Database.Connection) -> String {
        if let resolvedBy {
            let clean = TaskSuggestion.Draft.clean(resolvedBy, limit: 60, newlines: false)
            if !clean.isEmpty { return clean }
        }
        guard let agentID else { return "You" }
        if let name = Self.agentName(for: agentID, db: db) { return Self.resolverName(name) }
        return "Agent"
    }

    private static func agentName(for agentID: AgentID, db: Database.Connection) -> String? {
        let id = agentID.rawValue.isEmpty ? AgentID.default.rawValue : agentID.rawValue
        let hasAgents = !((try? db.rows("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'agents'")) ?? []).isEmpty
        guard hasAgents else { return nil }
        return (try? db.rows("SELECT name FROM agents WHERE id = ?", [id]))?.first?.first as? String
    }

    /// The reason on one line, up to 200 characters.
    package static func validReason(_ value: String) throws -> String {
        let reason = TaskSuggestion.Draft.clean(value, limit: 200, newlines: false)
        guard !reason.isEmpty else { throw TaskError(message: TaskValidator.reasonRequired) }
        return reason
    }

    /// The resolver's name on one line, up to 60 characters. A blank name is "Agent".
    package static func resolverName(_ value: String) -> String {
        let name = TaskSuggestion.Draft.clean(value, limit: 60, newlines: false)
        return name.isEmpty ? "Agent" : name
    }

    /// Fills the fields an item lacks: its url, its due date and its notes. A field the item has stays as it is, so a scan that read a
    /// later message cannot overwrite what the user or another source wrote. A url fills the item's first source too, so the page is
    /// listed as a source. Returns the item, or nil when it is not in the inbox.
    @discardableResult
    package func fill(_ suggestionID: String, url: URL?, due: String?, notes: String?, replaceDue: Bool = false, by agentID: AgentID = .default) -> TaskSuggestion? {
        guard var item = suggestions.first(where: { $0.id == suggestionID }) else { return nil }
        let before = item
        if item.url == nil, let url { item.url = url }
        if let due, item.due == nil || replaceDue { item.due = due }
        if item.notes.isEmpty, let notes, !notes.isEmpty { item.notes = notes }
        if let url = item.url, let index = item.sources.indices.first, item.sources[index].url == nil { item.sources[index].url = url }
        guard item != before else { return item }
        do {
            try database.write { db in
                try Self.update(item, provenanceColumns ? Provenance.current(db, agent: agentID) : nil, db)
                try SyncLog.record(db, agent: agentID, now: now())
            }
        } catch {
            NSLog("ironpet: could not update an inbox item: \(error.localizedDescription)")
            return nil
        }
        reload()
        didChange()
        return item
    }

    // MARK: Add and edit by hand

    /// The scope of items the user added in the app. It has no cap on open items, unlike a watcher's or an agent's.
    package static let userScope = "agent:user"

    /// Adds an item the user typed in the app. It goes through the same path as an agent's item, so the title must not already be in
    /// the inbox, and the change log names no agent.
    @discardableResult
    package func addByHand(title: String, notes: String = "", due: String? = nil, labels: [String] = [], id: String? = nil) throws -> TaskSuggestion {
        if let id {
            guard RecordID.parse(id)?.kind == .inbox else { throw TaskError(message: "id must look like inbox_ followed by hex digits") }
            // A client that sends the same id again gets the item it made, so a retried delivery adds nothing.
            if let existing = suggestions.first(where: { $0.id == id }) { return existing }
        }
        let draft = TaskSuggestion.Draft(key: "user:\(UUID().uuidString)", title: try TaskValidator.title(title),
                                         due: try Self.validDue(due, keeping: nil), notes: try TaskValidator.notes(notes),
                                         labels: InboxLabels.clean(labels))
        let reason = TaskRef.text(["ref": "inbox", "reason": "Added by hand in the Inbox"]) ?? ""
        let filing = file([draft], origin: .automation(id: Self.userScope, name: "You"), scope: Self.userScope, sourceRef: reason, kind: .user,
                          ref: "inbox", agentID: nil, fixedID: id).first
        switch filing?.change {
        case .added: if let item = filing?.item { return item }
        case .ignored(let why): throw TaskError(message: "Nothing was added: \(why)")
        default: break
        }
        throw TaskError(message: "Nothing was added")
    }

    /// Replaces an open item's title, description, due date and labels with what the user's edit form holds, and adds a note by `user`
    /// that says which fields changed. The item keeps its sources and notes. Nothing is written, and no note added, when no field changed.
    /// `agentID` nil is the user in the app.
    @discardableResult
    package func edit(_ suggestionID: String, title: String, notes: String, due: String?, labels: [String], by agentID: AgentID? = nil) throws -> TaskSuggestion {
        guard let current = suggestions.first(where: { $0.id == suggestionID }) else { throw TaskError(message: "no inbox item \"\(suggestionID)\"") }
        var item = current
        item.title = try TaskValidator.title(title)
        item.notes = try TaskValidator.notes(notes)
        item.due = try Self.validDue(due, keeping: current.due)
        item.labels = InboxLabels.clean(labels)
        var changed: [String] = []
        if item.title != current.title { changed.append("title") }
        if item.notes != current.notes { changed.append("description") }
        if item.due != current.due { changed.append("due date") }
        if item.labels != current.labels { changed.append("labels") }
        guard !changed.isEmpty else { return current }
        let time = now()
        do {
            try database.write { db in
                let provenance = provenanceColumns ? Provenance.current(db, agent: agentID ?? .default) : nil
                try Self.update(item, provenance, db)
                try Self.insertNote(suggestionID, text: "Changed the " + Self.list(changed) + ".", by: "user", at: time, provenance: provenance, db)
                try SyncLog.record(db, agent: agentID, now: time)
            }
        } catch {
            throw TaskError(message: "could not save the item: \(error.localizedDescription)")
        }
        reload()
        didChange()
        return item
    }

    /// "title", "title and labels", "title, due date and labels".
    private static func list(_ names: [String]) -> String {
        names.count < 2 ? names.joined() : names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
    }

    /// A due date from the edit form: nil or blank for none, the item's own text unchanged (a meeting's "Friday"), or `yyyy-MM-dd`.
    private static func validDue(_ value: String?, keeping existing: String?) throws -> String? {
        guard let raw = value?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        if raw == existing { return raw }
        guard raw.count == 10, (try? TaskValidator.due(raw)) != nil else { throw TaskError(message: "due must be a date such as 2026-11-20") }
        return raw
    }

    /// Items that were resolved, newest first.
    package func resolved(limit: Int = 100) -> [ResolvedSuggestion] {
        let rows = (try? database.read { db in
            try db.rows("""
                SELECT item, title, due, created, resolved, reason, sources, resolved_by FROM task_suggestion_resolved
                ORDER BY resolved DESC, id DESC LIMIT ?
                """, [limit])
        }) ?? []
        return rows.compactMap { row in
            guard let id = row[0] as? String, let title = row[1] as? String, let created = row[3] as? Double, let resolved = row[4] as? Double,
                  let reason = row[5] as? String else { return nil }
            let sources = (row[6] as? String).flatMap { try? JSONDecoder().decode([InboxSource].self, from: Data($0.utf8)) } ?? []
            return ResolvedSuggestion(id: id, title: title, reason: reason, resolved: Date(timeIntervalSince1970: resolved),
                                      created: Date(timeIntervalSince1970: created), due: row[2] as? String, sources: sources,
                                      resolvedBy: (row[7] as? String).flatMap { $0.isEmpty ? nil : $0 })
        }
    }

    /// The item an id names: an item id, or an id the caller used when it added the item (a mail id) in one of `scopes`.
    package func item(named name: String, scopes: [String]) -> TaskSuggestion? {
        if let item = suggestions.first(where: { $0.id == name }) { return item }
        for scope in scopes {
            if let id = keyItems(scope)[name] ?? nil, let item = suggestions.first(where: { $0.id == id }) { return item }
        }
        return nil
    }

    /// The scopes of every kind of agent, for resolving an item by the id the agent added it under.
    package var agentScopes: [String] { TaskSource.originKinds.map { "agent:\($0.rawValue)" } }

    /// Recently closed items (done, removed or resolved), newest first, deduplicated by normalized title.
    package func recentlyClosed(limit: Int = 50) -> [ClosedSuggestion] {
        let rows = (try? database.read { db in
            try db.rows("""
                SELECT item, title, normalized_title, url, closed_at, kind
                FROM task_suggestion_closed
                ORDER BY closed_at DESC, id DESC
                LIMIT ?
                """, [max(limit * 3, limit)])
        }) ?? []
        var seen = Set<String>()
        var result: [ClosedSuggestion] = []
        result.reserveCapacity(min(rows.count, limit))
        for row in rows {
            guard let id = row[0] as? String, let title = row[1] as? String, let normalized = row[2] as? String,
                  let closedAt = row[4] as? Double, let kind = row[5] as? String else { continue }
            guard seen.insert(normalized).inserted else { continue }
            let url = (row[3] as? String).flatMap(URL.init(string:))
            result.append(ClosedSuggestion(id: id, title: title, url: url, closedAt: Date(timeIntervalSince1970: closedAt), kind: kind))
            if result.count >= limit { break }
        }
        return result
    }

    /// True when an item with the same normalized title or normalized URL was already marked done, removed or resolved.
    package func wasClosed(title: String, url: URL? = nil) -> Bool {
        let normalizedTitle = ActionItems.normalized(title)
        let normalizedURL = url.map(InboxSource.normalized)
        return (try? database.read { db in
            if !normalizedTitle.isEmpty,
               !(try db.rows("SELECT 1 FROM task_suggestion_closed WHERE normalized_title = ? LIMIT 1", [normalizedTitle])).isEmpty {
                return true
            }
            if let normalizedURL, !normalizedURL.isEmpty,
               !(try db.rows("SELECT 1 FROM task_suggestion_closed WHERE url = ? LIMIT 1", [normalizedURL])).isEmpty {
                return true
            }
            return false
        }) ?? false
    }

    /// Deletes an item, its sources and notes, records its closed tombstone, and logs the delete, in one transaction with `before` (the resolved record).
    /// `agentID` nil is the user in the app.
    private func removeSuggestion(_ item: TaskSuggestion, closedKind: String, agentID: AgentID?, before: (Database.Connection) throws -> Void = { _ in }) throws {
        let id = item.id
        let time = now()
        let normalizedTitle = ActionItems.normalized(item.title)
        let closedURL = (item.url ?? item.sources.compactMap(\.url).first).map(InboxSource.normalized)
        try database.write { db in
            try before(db)
            try db.execute("""
                INSERT INTO task_suggestion_closed(item, title, normalized_title, url, closed_at, kind)
                VALUES(?, ?, ?, ?, ?, ?)
                """, [id, item.title, normalizedTitle, closedURL, time.timeIntervalSince1970, closedKind])
            try db.execute("DELETE FROM task_suggestions WHERE id = ?", [id])
            try db.execute("DELETE FROM task_suggestion_sources WHERE suggestion = ?", [id])
            try db.execute("DELETE FROM task_suggestion_notes WHERE item = ?", [id])
            // The keys stay, so the same id arriving again is ignored. They stop naming the item, so a later item that gets the
            // same id is not changed by an old key.
            try db.execute("UPDATE task_suggestion_keys SET item = NULL WHERE item = ?", [id])
            try SyncLog.record(db, agent: agentID, now: time)
        }
        reload()
        didChange()
    }

    // MARK: Notes

    /// The notes on an item, oldest first.
    package func notes(for suggestionID: String) -> [InboxNote] {
        let rows = (try? database.read { db in
            try db.rows("SELECT at, by, text FROM task_suggestion_notes WHERE item = ? ORDER BY id", [suggestionID])
        }) ?? []
        return rows.compactMap { row in
            guard let at = row[0] as? Double, let by = row[1] as? String, let text = row[2] as? String else { return nil }
            return InboxNote(at: Date(timeIntervalSince1970: at), by: by, text: text)
        }
    }

    /// Adds a note to an item. The text is cleaned like any text from outside and must not be empty.
    package func addNote(_ suggestionID: String, text: String, by: String, agent agentID: AgentID = .default) throws {
        guard suggestions.contains(where: { $0.id == suggestionID }) else { throw TaskError(message: "no inbox item \"\(suggestionID)\"") }
        var clean = TaskSuggestion.Draft.clean(text, limit: TaskValidator.maxNotes, newlines: true)
        while clean.utf8.count > TaskValidator.maxNotes { clean.removeLast() }
        guard !clean.isEmpty else { throw TaskError(message: "the note is empty") }
        let time = now()
        do {
            try database.write { db in
                let provenance = self.provenanceColumns ? Provenance.current(db, agent: agentID) : nil
                try Self.insertNote(suggestionID, text: clean, by: by, at: time, provenance: provenance, db)
                try SyncLog.record(db, agent: agentID, now: time)
            }
        } catch {
            throw TaskError(message: "could not save the note: \(error.localizedDescription)")
        }
        didChange()
    }

    private static func insertNote(_ item: String, text: String, by: String, at time: Date, provenance: Provenance?, _ db: Database.Connection) throws {
        try db.execute("INSERT INTO task_suggestion_notes(item, at, by, text) VALUES(?, ?, ?, ?)", [item, time.timeIntervalSince1970, by, text])
        if let provenance {
            try db.execute("UPDATE task_suggestion_notes SET node_id = ?, agent_id = ? WHERE id = last_insert_rowid()", provenance.columns)
        }
    }

    // MARK: Storage

    /// Suggested keys older than `keepSuggestedKeysDays`, at launch and at most daily.
    package func prune() {
        let time = now()
        guard time.timeIntervalSince(lastPrune) > 86_400 else { return }
        lastPrune = time
        do {
            try database.write { db in
                let cutoff = time.addingTimeInterval(-Double(Self.keepSuggestedKeysDays) * 86_400).timeIntervalSince1970
                try db.execute("DELETE FROM task_suggestion_keys WHERE at < ?", [cutoff])
                try db.execute("DELETE FROM task_suggestion_resolved WHERE resolved < ?", [cutoff])
                try db.execute("DELETE FROM task_suggestion_closed WHERE closed_at < ?", [cutoff])
            }
        } catch {
            NSLog("ironpet: could not prune the inbox: \(error.localizedDescription)")
        }
    }

    /// Reloads after changes from another device and returns the items that were not here before.
    @discardableResult
    package func reloadSynced() -> [TaskSuggestion] {
        let known = Set(suggestions.map(\.id))
        reload()
        return suggestions.filter { !known.contains($0.id) }
    }

    package func reload() {
        prune()
        do {
            let suggested = try database.read { db -> [TaskSuggestion] in
                var sources: [String: [InboxSource]] = [:]
                for row in try db.rows("SELECT suggestion, kind, ref, url, label FROM task_suggestion_sources ORDER BY suggestion, position") {
                    guard let id = row[0] as? String, let kind = (row[1] as? String).flatMap(TaskSource.init(rawValue:)), let ref = row[2] as? String else { continue }
                    sources[id, default: []].append(InboxSource(kind: kind, ref: ref, url: (row[3] as? String).flatMap(URL.init(string:)), label: row[4] as? String))
                }
                return try db.rows("""
                    SELECT id, title, due, notes, url, meeting, automation, automation_name, created, waiting_on, source_ref, \(labelsColumn ? "labels" : "NULL")
                    FROM task_suggestions ORDER BY created, \(provenanceColumns ? "COALESCE(filed, 0), " : "")id
                    """).compactMap { row -> TaskSuggestion? in
                    guard let id = row[0] as? String, let title = row[1] as? String, let created = row[8] as? Double else { return nil }
                    let origin: TaskSuggestion.Origin
                    if let meeting = row[5] as? String {
                        origin = .meeting(URL(fileURLWithPath: meeting))
                    } else if let automation = row[6] as? String {
                        origin = .automation(id: automation, name: row[7] as? String ?? automation)
                    } else {
                        return nil
                    }
                    return TaskSuggestion(id: id, title: title, due: row[2] as? String, notes: row[3] as? String ?? "",
                                          url: (row[4] as? String).flatMap(URL.init(string:)), origin: origin,
                                          created: Date(timeIntervalSince1970: created), waitingOn: row[9] as? String,
                                          sourceRef: row[10] as? String, sources: sources[id], labels: InboxLabels.parse(row[11] as? String))
                }
            }
            if suggested != suggestions { suggestions = suggested }
        } catch {
            NSLog("ironpet: could not read the inbox: \(error.localizedDescription)")
        }
    }
}

#if canImport(Combine)

extension TaskStore: ObservableObject {
    package nonisolated var objectWillChange: ObservableObjectPublisher { changes.objectWillChange }
}
#endif
