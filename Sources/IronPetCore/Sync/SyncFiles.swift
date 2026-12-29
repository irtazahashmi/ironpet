#if canImport(Glibc)
import Glibc
#endif
import Foundation
import IronPetKit

/// Logs the data ironpet keeps in files, chat threads, meetings, `automations.json` and the dashboard folders, into the change log
/// (`SyncLog`). The automation and dashboard stores call it on every write and on every reload that read a changed file, so a hand
/// edit is logged as the user's and the store's own write once, as its agent's.
///
/// A file cannot share the log's transaction, so the log may miss a change: the write to the log fails, or the app quits between the
/// file and the log. `sync_files` keeps the size and modification time each file had when it was last logged, written in the same
/// transaction as its changes. `catchUp` rereads every file whose stamp differs and logs what changed, so the log catches up with the
/// files at the next launch. The log only takes what differs from the logged value, and an entry's id comes from the file (a message's
/// id), so reading a file again never logs anything twice. The first launch after the update logs every thread and meeting this way.
package final class SyncFiles: @unchecked Sendable {
    /// The log the stores write to. Set once at launch, before any thread is saved. Nil in tests that do not set it.
    package nonisolated(unsafe) static var shared: SyncFiles?

    /// Created by migration 610. `path` is the thread's file or the meeting's folder.
    static let schema = """
        CREATE TABLE sync_files(path TEXT PRIMARY KEY, record_type TEXT NOT NULL, record_id TEXT NOT NULL, stamp TEXT NOT NULL) WITHOUT ROWID;
        """

    /// A meeting's text files, by the field each one is logged as. Audio chunks and the other files in the folder are never logged.
    static let meetingFiles: [(field: String, file: String)] = [("title", MeetingSuggestions.titleFileName), ("transcript", "transcript.md"),
                                                                 ("summary", "summary.md")]

    package let database: Database
    private let queue = DispatchQueue(label: "ironpet.sync-files", qos: .utility)
    /// Runs `enqueueDashboardView`, one at a time, so a later view of a dashboard is never written before an earlier one.
    private let viewQueue = DispatchQueue(label: "ironpet.sync-files.views", qos: .utility)
    private let lock = NSLock()
    /// Held while a meeting folder is read for the log and while one is removed (`removing`).
    private let removal = NSLock()
    private var meetingsPending = false
    private var threadsPending = false
    private var meetingFilesPending = false
    private var cachedNode: String?

    package init(database: Database) {
        self.database = database
    }

    // MARK: Threads

    /// Logs a thread just written to `file`: its fields, and each message as an entry under the message's id, with the thread's
    /// agent. A message whose text changed since it was logged is logged again under the same id. A reply still streaming
    /// (`ChatThread.streaming`) waits for the save at the end of its turn, and the file's stamp is not kept, so a turn the app quit in
    /// is logged by the next catch-up with the text it ended with.
    ///
    /// A thread of another device (sync step 4) is never logged here: sync wrote it from the log, so it holds nothing new, and this Mac
    /// changes nothing in it. Only its stamp is kept, so a delete of its file is logged (`removed`) and the catch-up skips it.
    package func thread(_ thread: ChatThread, file: URL) {
        let path = Self.key(file), stamp = Self.stamp(file)
        guard thread.isOwned(by: nodeID) else { return remember(path: path, id: thread.id, stamp: stamp) }
        record(Self.snapshot(thread, node: nodeID), path: path, stamp: thread.streaming == nil ? stamp : Self.unlogged, recheck: nil,
               agent: AgentID(thread.ownerAgentID))
    }

    /// Logs a DB-backed thread (`ThreadStore.database != nil`) into the change log.
    package func threadInDatabase(_ thread: ChatThread) {
        let path = Self.dbThreadPath(thread.id)
        let stamp = ThreadStore.dbStamp(thread)
        guard thread.isOwned(by: nodeID) else { return remember(path: path, id: thread.id, stamp: stamp) }
        recordInDatabase(Self.snapshot(thread, node: nodeID), path: path, stamp: thread.streaming == nil ? stamp : Self.unlogged,
                         agent: AgentID(thread.ownerAgentID))
    }

    /// Logs the delete of a DB-backed thread.
    package func removedThread(_ id: String, agent: AgentID = .default) {
        let path = Self.dbThreadPath(id)
        do {
            try database.write { db in
                guard let row = try db.rows("SELECT record_type, record_id FROM sync_files WHERE path = ?", [path]).first,
                      let type = row[0] as? String, let recordID = row[1] as? String else { return }
                try SyncLog.logDelete(db, type, recordID, agent: agent)
                try db.execute("DELETE FROM sync_files WHERE path = ?", [path])
            }
        } catch {
            NSLog("ironpet: could not log a removed thread in the change log: \(error.localizedDescription)")
        }
    }

    static func dbThreadPath(_ id: String) -> String { "db://chat_threads/\(id)" }

    private func recordInDatabase(_ record: SyncLog.Snapshot, path: String, stamp: String, agent: AgentID) {
        do {
            try database.write { db in
                try SyncLog.log(db, record, agent: agent)
                guard (try? db.rows("SELECT 1 FROM sync_clock WHERE id = 1"))?.isEmpty == false else { return }
                try db.execute("""
                    INSERT INTO sync_files (path, record_type, record_id, stamp) VALUES (?, ?, ?, ?)
                    ON CONFLICT(path) DO UPDATE SET record_type = excluded.record_type, record_id = excluded.record_id, stamp = excluded.stamp
                """, [path, record.type, record.id, stamp])
            }
        } catch {
            NSLog("ironpet: could not log \(record.type) \(record.id) in the change log: \(error.localizedDescription)")
        }
    }

    /// The stamp of a file whose latest text is not all logged yet. No file has it, so the next catch-up reads the file again.
    static let unlogged = "unlogged"

    /// The fields and messages of a thread. `updatedAt` changes on every save and the agent session fields only mean something on this
    /// Mac, so they are not logged. `owner` is the device that runs it: `node` for a thread of this Mac. A reply still streaming is
    /// left out until its final text is saved.
    static func snapshot(_ thread: ChatThread, node: String? = nil) -> SyncLog.Snapshot {
        var fields: [(String, Database.Value)] = [
            ("title", thread.title), ("workspace", thread.workspace), ("agent", thread.agent), ("agent_id", thread.ownerAgentID),
            ("automation", thread.automation), ("automation_name", thread.automationName), ("job", thread.job),
            ("voice", thread.voice.map { Int64($0 ? 1 : 0) }),
        ]
        if let owner = thread.owner ?? node { fields.append(("owner", owner)) }
        let entries = thread.items.compactMap { item -> (field: String, entry: String, value: String)? in
            guard item.id != thread.streaming, let data = try? itemEncoder.encode(item), let text = String(data: data, encoding: .utf8) else { return nil }
            return ("items", item.id.uuidString, text)
        }
        return SyncLog.Snapshot(type: SyncLog.chatThread, id: thread.id, fields: fields, entries: entries)
    }

    /// Keeps the stamp of a thread file of another device, without logging it.
    private func remember(path: String, id: String, stamp: String) {
        remember(path: path, type: SyncLog.chatThread, id: id, stamp: stamp)
    }

    private func remember(path: String, type: String, id: String, stamp: String) {
        _ = write("a synced \(type)") { db in
            try Self.remember(db, path: path, type: type, id: id, stamp: stamp)
        }
    }

    private static let itemEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    // MARK: Meetings

    /// `logUnloggedNotes` on the log's queue, for notes typed on this Mac. It logs the notes alone, and a meeting the log does not have
    /// yet not at all: while a meeting records, its transcript is half written, and the end of the recording logs the whole meeting.
    package func scheduleMeeting(_ folder: URL) {
        queue.async { [self] in logUnloggedNotes(folder, wholeIfNew: false) }
    }

    /// Logs the notes typed on this Mac that the log does not have yet, and nothing else of the meeting, so a change another device made
    /// cannot overwrite them (`SyncedMeetings.writeNotes`). The notes part of the folder's stamp says whether the file changed since it
    /// was logged or written from the log. A meeting with no stamp yet is logged whole, as the catch-up would, unless `wholeIfNew` is false.
    package func logUnloggedNotes(_ folder: URL, wholeIfNew: Bool = true) {
        guard Self.notesStamp(folder) != nil else { return }
        // `meeting` takes the removal lock too, and `NSLock` is not recursive, so a new meeting is logged after this one is released.
        let isNew: Bool = {
            removal.lock()
            defer { removal.unlock() }
            let key = Self.key(folder)
            guard let stored = stamps(SyncLog.meeting)[key] else { return true }
            let parts = stored.components(separatedBy: "|")
            guard let current = Self.notesStamp(folder) else { return false }
            let known = Self.meetingFiles.count + 1
            guard (parts.count > known ? parts[known] : nil) != current, let snapshot = meetingSnapshot(folder),
                  !isDeleted(snapshot.id) else { return false }
            let notes = SyncLog.Snapshot(type: SyncLog.meeting, id: snapshot.id, fields: snapshot.fields.filter { $0.0 == MeetingNotes.field })
            let kept = (Array(parts.prefix(known)) + [current]).joined(separator: "|")
            _ = write("the notes of a meeting") { db in
                try SyncLog.log(db, notes, agent: .default)
                try Self.remember(db, path: key, type: SyncLog.meeting, id: snapshot.id, stamp: kept)
            }
            return false
        }()
        if isNew && wholeIfNew { meeting(folder) }
    }

    /// Records the notes file as the log's, after sync wrote it, so `logUnloggedNotes` does not log the log's own text again as a newer
    /// change that would overwrite an edit that merged meanwhile. The other parts of the stamp stay, so the catch-up still sees them.
    package func keepNotes(_ folder: URL) {
        removal.lock()
        defer { removal.unlock() }
        let key = Self.key(folder)
        guard let stored = stamps(SyncLog.meeting)[key] else { return }
        let known = Self.meetingFiles.count + 1
        let kept = (Array(stored.components(separatedBy: "|").prefix(known)) + [Self.notesStamp(folder) ?? "-"]).joined(separator: "|")
        _ = write("the notes of a meeting") { db in
            try db.execute("UPDATE sync_files SET stamp = ? WHERE path = ?", [kept, key])
        }
    }

    /// Logs a meeting as it is on disk now, under the meeting's `meeting_` ref. A meeting this Mac recorded is logged with its
    /// `recorder` (this Mac's node), start, length, title, transcript and summary; a missing file is `null`. A meeting another device
    /// recorded (sync wrote its folder) is logged with its title only, the one thing this Mac can change in it. Rewriting a file with the
    /// same text logs nothing. A folder that is not a meeting is skipped.
    package func meeting(_ folder: URL) {
        // Reading a meeting can write its `meeting.id` marker. Holding the removal lock keeps that write out of a folder being removed.
        removal.lock()
        defer { removal.unlock() }
        let stamp = Self.meetingStamp(folder)
        guard let record = meetingSnapshot(folder), !isDeleted(record.id) else { return }
        // The recheck runs inside the database write, and the stamp of a database-backed meeting reads the database.
        self.record(record, path: Self.key(folder), stamp: stamp, recheck: MeetingStore.database == nil ? { Self.meetingStamp(folder) } : nil, agent: .default)
    }

    /// Whether the log deletes the meeting `ref`. A folder under a deleted ref is never logged again: a merge drops every change to a
    /// deleted meeting, so its texts would only be lost.
    private func isDeleted(_ ref: String) -> Bool { merged(SyncLog.meeting, ref)?.deleted == true }

    private func meetingSnapshot(_ folder: URL) -> SyncLog.Snapshot? {
        guard MeetingLibrary.date(folderName: folder.lastPathComponent) != nil,
              (try? folder.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
              let ref = MeetingIdentity.ref(folder: folder, records: RecordRefs(database: database)) else { return nil }
        // The title, transcript and summary are read where the app keeps them: the `meetings` table, or the files when there is no database.
        let title = MeetingSuggestions.title(in: folder)
        let transcript = MeetingStore.readTranscript(folder)
        let summary = MeetingStore.readSummary(folder)
        // A meeting keeps the recorder it was first logged with. The first log of a meeting with none is by the Mac that recorded it.
        let node = nodeID
        let recorder = meetingRecorders()[ref] ?? node
        // Notes are logged only once they exist, so a folder sync has not written yet never logs them as cleared. `MeetingNotes.read`
        // returns an empty text for none, so it is not used here.
        let notes: [(String, Database.Value)] = Self.notesText(folder).map { [(MeetingNotes.field, $0)] } ?? []
        let claimed = (try? database.read { try MeetingProcessing.fields($0, ref: ref)?.processedBy }) ?? nil
        guard let recorder, recorder == node, let started = MeetingLibrary.date(folderName: folder.lastPathComponent) else {
            var fields: [(String, Database.Value)] = [("title", title)] + notes
            // This Mac processed a meeting another device recorded: its saved text is the log's, and the log may still hold the empty
            // text an earlier version left there. Text this Mac has not saved is never logged as missing.
            if claimed == node {
                if let transcript, !transcript.isEmpty { fields.append(("transcript", transcript)) }
                if let summary, !summary.isEmpty { fields.append(("summary", summary)) }
            }
            return SyncLog.Snapshot(type: SyncLog.meeting, id: ref, fields: fields)
        }
        // Another device processed this meeting: its transcript and summary are the log's, and a file this Mac has not written yet must
        // not log them as missing.
        var fields: [(String, Database.Value)] = [("recorder", recorder), ("started_at", started.timeIntervalSince1970)] + notes
        if let duration = MeetingDuration.of(folder: folder) { fields.append(("duration", duration)) }
        if let claimed, claimed != node {
            fields.append(("title", title))
            return SyncLog.Snapshot(type: SyncLog.meeting, id: ref, fields: fields)
        }
        fields += [("title", title), ("transcript", transcript), ("summary", summary)]
        // A transcript saved here is this Mac's own work, so it is the claim, unless the log has one already.
        if claimed == nil, transcript != nil { fields.append((MeetingProcessing.processedByField, node)) }
        return SyncLog.Snapshot(type: SyncLog.meeting, id: ref, fields: fields)
    }

    /// The node that recorded each logged meeting, by the meeting's ref.
    package func meetingRecorders() -> [String: String] {
        let rows = (try? database.read {
            try $0.rows("SELECT record_id, value FROM sync_versions WHERE record_type = ? AND field = 'recorder'", [SyncLog.meeting])
        }) ?? []
        return Dictionary(rows.compactMap { row -> (String, String)? in
            guard let ref = row[0] as? String, let value = row[1] as? String, let node = SyncLog.value(value) as? String else { return nil }
            return (ref, node)
        }, uniquingKeysWith: { a, _ in a })
    }

    /// Keeps the stamp of a meeting folder sync wrote, so the catch-up does not read it as a change made here.
    package func keep(meeting folder: URL, id: String) {
        remember(path: Self.key(folder), type: SyncLog.meeting, id: id, stamp: Self.meetingStamp(folder))
    }

    // MARK: Automations

    /// The fields of an automation, as `automations.json` names them. The id is the record's id. Approvals are this device's decisions,
    /// kept in `ironpet.db`, and are never logged. `createdBy` is left out too: `"user"` skips the approval of a shell command or prompt
    /// (`AutomationService.needsApproval`), so it is an approval decision of this device.
    /// `host` is the node that runs it, so another node knows not to.
    static let automationFields = ["name", "enabled", "note", "agentId", "until", "trigger", "action", "presentation", "host"]

    /// Logs the automations of `file` as the store read or wrote them: a `set` for each field that differs from the logged value, and
    /// the delete of each automation logged before that `list` no longer has. `agent` made the change; nil is the user editing the
    /// file by hand. The first time a file is logged, each automation is logged as its owner's and nothing as the user's.
    /// Returns false when the log could not be written; the store tries again on its next reload.
    @discardableResult
    package func automations(_ list: [Automation], file: URL, agent: AgentID?) -> Bool {
        let fileKey = Self.key(file), stamp = Self.stamp(file), prefix = Self.key(file) + "#"
        return write("automations.json") { db in
            let baseline = try db.rows("SELECT 1 FROM sync_files WHERE path = ?", [fileKey]).isEmpty
            let logged = try Self.ids(db, SyncLog.automation, under: prefix)
            for automation in list {
                let author = baseline ? AgentID(automation.ownerAgentID ?? AgentID.default.rawValue) : agent
                try SyncLog.log(db, Self.snapshot(automation), agent: author)
                try Self.remember(db, path: prefix + automation.id, type: SyncLog.automation, id: automation.id, stamp: stamp)
            }
            let ids = Set(list.map(\.id))
            for id in logged where !ids.contains(id) {
                try SyncLog.logDelete(db, SyncLog.automation, id, agent: agent)
                try db.execute("DELETE FROM sync_files WHERE path = ?", [prefix + id])
            }
            try Self.remember(db, path: fileKey, type: Self.automationsFile, id: "", stamp: stamp)
        }
    }

    /// The row that says `automations.json` was logged once, so a later automation that is new to the log is the user's or an agent's.
    static let automationsFile = "automations_file"

    static func snapshot(_ automation: Automation) -> SyncLog.Snapshot {
        SyncLog.Snapshot(type: SyncLog.automation, id: automation.id, fields: fields(of: automation, automationFields))
    }

    // MARK: Dashboards

    /// The fields of a dashboard's manifest, as `manifest.json` names them. `host` is the node that runs it.
    static let manifestFields = ["title", "icon", "color", "count", "capabilities", "host"]

    /// Logs the dashboards in `list`, each as read from its folder under `root`: its manifest fields, `script` (main.js) and `storage`
    /// (storage.json, `null` when it is missing or not a JSON object). A dashboard logged before whose folder is not in `present` is
    /// logged as deleted. `agent` gives who changed each dashboard; nil is the user. The first time `root` is logged, every dashboard
    /// is agent 1's. The approvals in `approvals.json` are this device's decisions and are never logged.
    /// Returns false when the log could not be written; the store tries again on its next reload.
    @discardableResult
    package func dashboards(_ list: [Dashboard], root: URL, present: Set<String>, agent: (String) -> AgentID?) -> Bool {
        let records = list.map { Self.dashboardRecord($0, root: root) }
        return write("dashboards") { db in try Self.logDashboards(db, records, root: root, present: present, agent: agent) }
    }

    /// A dashboard as the log takes it: its files read now, so a log write that runs later logs what the folder held at this moment.
    package struct DashboardRecord {
        var snapshot: SyncLog.Snapshot
        var id: String
        var stamp: String
    }

    /// Reads the dashboard's `storage.json` and the stamps of its files. Run it off the main thread.
    package static func dashboardRecord(_ dashboard: Dashboard, root: URL) -> DashboardRecord {
        let folder = root.appendingPathComponent(dashboard.id, isDirectory: true)
        return DashboardRecord(snapshot: snapshot(dashboard, storage: try? Data(contentsOf: folder.appendingPathComponent("storage.json"))),
                               id: dashboard.id, stamp: dashboardStamp(folder))
    }

    /// `dashboards` for records already read, queued on the database's write queue so the caller never waits for the log. It commits in
    /// call order with every other write of the database. `completion` gets the result on that queue: false when the log could not be
    /// written, so the store tries again on its next reload.
    package func enqueueDashboards(_ records: [DashboardRecord], root: URL, present: Set<String>, agent: @escaping @Sendable (String) -> AgentID?,
                                   completion: @escaping @Sendable (Bool) -> Void) {
        database.enqueueWrite({ db in
            guard (try? db.rows("SELECT 1 FROM sync_clock WHERE id = 1"))?.isEmpty == false else { return }
            try Self.logDashboards(db, records, root: root, present: present, agent: agent)
        }, onError: { error in
            NSLog("ironpet: could not log dashboards in the change log: \(error.localizedDescription)")
            completion(false)
        }, onCommit: { completion(true) })
    }

    /// What another node has logged for each of `ids`: every field with its version, leaving out the versions of this node. A record
    /// whose fingerprint is the same later has had no change from another node since. Run it off the main thread.
    package func foreignVersions(_ type: String, _ ids: [String]) -> [String: [String: String]] {
        let own = nodeID
        return (try? database.read { db in try Self.foreignVersions(db, type, ids, own: own) }) ?? [:]
    }

    private static func foreignVersions(_ db: Database.Connection, _ type: String, _ ids: [String], own: String?) throws -> [String: [String: String]] {
        var result: [String: [String: String]] = [:]
        for id in ids {
            var fields: [String: String] = [:]
            for row in try db.rows("SELECT field, version FROM sync_versions WHERE record_type = ? AND record_id = ?", [type, id]) {
                guard let field = row[0] as? String, let version = row[1] as? String else { continue }
                if let node = FieldVersion(version)?.node, node == own { continue }
                fields[field] = version
            }
            result[id] = fields
        }
        return result
    }

    /// Drops the marks of merged records once their files took the values, on the database's write queue. A record gets its mark
    /// dropped only when no other node logged a change to it since `seen` (`foreignVersions`), because a push that landed while the
    /// file was written marked it again and its file still has to take that change.
    package func enqueueApplied(_ type: String, seen: [String: [String: String]]) {
        guard !seen.isEmpty else { return }
        let own = nodeID
        database.enqueueWrite({ db in
            let now = try Self.foreignVersions(db, type, Array(seen.keys), own: own)
            for (id, versions) in seen where now[id] == versions {
                try db.execute("DELETE FROM sync_files_pending WHERE record_type = ? AND record_id = ?", [type, id])
            }
        }, onError: { NSLog("ironpet: could not clear the merged \(type) marks: \($0.localizedDescription)") })
    }

    private static func logDashboards(_ db: Database.Connection, _ records: [DashboardRecord], root: URL, present: Set<String>,
                                      agent: (String) -> AgentID?) throws {
        // Keyed like a file, by its parent folder, so the key is the same before and after the folder is created.
        let rootKey = key(root) + "/"
        let baseline = try db.rows("SELECT 1 FROM sync_files WHERE path = ?", [rootKey]).isEmpty
        for record in records {
            try SyncLog.log(db, record.snapshot, agent: baseline ? .default : agent(record.id))
            try remember(db, path: rootKey + record.id, type: SyncLog.dashboard, id: record.id, stamp: record.stamp)
            try SyncLog.pruneReplacedDashboards(db, id: record.id)
        }
        for id in try ids(db, SyncLog.dashboard, under: rootKey) where !present.contains(id) {
            try SyncLog.logDelete(db, SyncLog.dashboard, id, agent: agent(id))
            try db.execute("DELETE FROM sync_files WHERE path = ?", [rootKey + id])
        }
        try remember(db, path: rootKey, type: dashboardsRoot, id: "", stamp: "-")
    }

    /// Logs the last view a dashboard rendered, as the `view` field (the tree as JSON text) and `viewed_at` (ISO 8601), so a phone that
    /// cannot reach this Mac shows it read-only. A tree over `DashboardRuntime.maxTreeBytes` is not logged, and neither is a view that
    /// is the one already logged, so a dashboard that renders the same again adds nothing to the log. When the view is too large or is
    /// gone (`root` nil), a view logged before is set to null, so the phone says no saved view is available and not an older one.
    /// Only a dashboard that is in the log gets a view: a dashboard whose first log write failed gets its view with the next render.
    /// Returns false when the log could not be written.
    @discardableResult
    package func dashboardView(_ id: String, root: DashboardNode?, at date: Date = Date()) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var tree = root.flatMap { try? encoder.encode($0) }
        if let size = tree?.count, size > DashboardRuntime.maxTreeBytes { tree = nil }
        let text = tree.flatMap { String(data: $0, encoding: .utf8) }
        return write("a dashboard view") { db in
            let stored = try db.rows("SELECT field, value FROM sync_versions WHERE record_type = ? AND record_id = ? AND field IN (?, ?)",
                                     [SyncLog.dashboard, id, Self.viewField, Self.viewedField])
            let logged = Dictionary(stored.compactMap { row -> (String, String)? in
                guard let field = row[0] as? String, let value = row[1] as? String else { return nil }
                return (field, value)
            }, uniquingKeysWith: { first, _ in first })
            // A dashboard the log does not hold yet has no manifest field.
            guard try !db.rows("SELECT 1 FROM sync_versions WHERE record_type = ? AND record_id = ? AND field = 'title'", [SyncLog.dashboard, id]).isEmpty else { return }
            let value: Database.Value = text
            guard logged[Self.viewField] != SyncLog.json(value) else { return }
            // A view that is not there, for a dashboard that never had one, is not a change.
            guard text != nil || (logged[Self.viewField].map { $0 != "null" } ?? false) else { return }
            let stamp: Database.Value = text == nil ? nil : ISO8601DateFormatter().string(from: date)
            try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.dashboard, id: id, fields: [(Self.viewField, value), (Self.viewedField, stamp)]), agent: nil)
            try SyncLog.pruneReplacedDashboards(db, id: id)
        }
    }

    /// `dashboardView` on a background queue, for a caller on the main actor: encoding a tree and the SQLite write both take milliseconds.
    /// Views run in the order they were enqueued, so the last one for a dashboard is the one that stays logged. `completion` gets the
    /// result on the queue.
    package func enqueueDashboardView(_ id: String, root: DashboardNode?, at date: Date = Date(), completion: (@Sendable (Bool) -> Void)? = nil) {
        viewQueue.async { [self] in
            let logged = dashboardView(id, root: root, at: date)
            completion?(logged)
        }
    }

    /// Returns when every view enqueued before this call has been written. For tests and for a shutdown.
    package func waitForDashboardViews() { viewQueue.sync {} }

    /// The dashboard fields that hold the last rendered view and when it was rendered. They are written by `dashboardView`, never by
    /// the folder log, and the dashboard's files do not hold them.
    static let viewField = "view"
    static let viewedField = "viewed_at"

    /// The node that logged a dashboard's latest view, so a dashboard that has no host yet goes to the Mac that rendered it last.
    /// Nil when no view is logged or the view was cleared.
    package func viewNode(_ id: String) -> String? {
        let row = try? database.read { db in
            try db.rows("SELECT version, value FROM sync_versions WHERE record_type = ? AND record_id = ? AND field = ?",
                        [SyncLog.dashboard, id, Self.viewField]).first
        }
        guard let row, let version = row[0] as? String, (row[1] as? String) != "null" else { return nil }
        return FieldVersion(version)?.node
    }

    /// The last view a Mac logged for a dashboard and when, as a viewer shows it while the host cannot be reached. Nil when none is
    /// logged, it was cleared, or it cannot be read.
    package func savedView(_ id: String) -> (root: DashboardNode, at: Date?)? {
        let rows = (try? database.read { db in
            try db.rows("SELECT field, value FROM sync_versions WHERE record_type = ? AND record_id = ? AND field IN (?, ?)",
                        [SyncLog.dashboard, id, Self.viewField, Self.viewedField])
        }) ?? []
        var texts: [String: Any] = [:]
        for row in rows {
            guard let field = row[0] as? String, let value = row[1] as? String else { continue }
            if let decoded = SyncLog.value(value) { texts[field] = decoded }
        }
        guard let tree = texts[Self.viewField] as? String, let root = try? JSONDecoder().decode(DashboardNode.self, from: Data(tree.utf8)) else { return nil }
        return (root, (texts[Self.viewedField] as? String).flatMap { ISO8601DateFormatter().date(from: $0) })
    }

    /// The row that says the dashboards folder was logged once.
    static let dashboardsRoot = "dashboards_root"

    static func snapshot(_ dashboard: Dashboard, storage: Data?) -> SyncLog.Snapshot {
        var fields = fields(of: dashboard.manifest, manifestFields)
        fields.append(("script", dashboard.script))
        let object = storage.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        fields.append(("storage", object.flatMap(jsonText)))
        return SyncLog.Snapshot(type: SyncLog.dashboard, id: dashboard.id, fields: fields)
    }

    /// The stamps of a dashboard's three files.
    static func dashboardStamp(_ folder: URL) -> String {
        ["manifest.json", "main.js", "storage.json"].map { stamp(folder.appendingPathComponent($0)) }.joined(separator: "|")
    }

    // MARK: Merged changes

    /// Created by migration 615. A record another node changed, whose file has not taken the merged values yet.
    static let pendingSchema = """
        CREATE TABLE sync_files_pending(record_type TEXT NOT NULL, record_id TEXT NOT NULL, PRIMARY KEY(record_type, record_id)) WITHOUT ROWID;
        """

    /// The record types whose merged values go into files here.
    static let fileTypes: Set<String> = [SyncLog.automation, SyncLog.dashboard, SyncLog.chatThread, SyncLog.meeting]

    /// Marks the automations and dashboards a merge touched, inside its transaction, so their files take the merged values after it,
    /// also when the app quits first. Does nothing before migration 615 (the replay of 614 runs before it).
    static func mark(_ db: Database.Connection, _ records: [SyncMerge.Record]) throws {
        let files = records.filter { fileTypes.contains($0.type) }
        guard !files.isEmpty, try !db.rows("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'sync_files_pending'").isEmpty else { return }
        for record in files {
            try db.execute("INSERT OR IGNORE INTO sync_files_pending(record_type, record_id) VALUES(?, ?)", [record.type, record.id])
        }
    }

    /// Marks every automation and dashboard another node logged (migration 615).
    static func markOthers(_ db: Database.Connection) throws {
        guard let own = NodeIdentity.nodeID(db) else { return }
        try db.execute("""
            INSERT OR IGNORE INTO sync_files_pending(record_type, record_id)
            SELECT DISTINCT record_type, record_id FROM sync_changes WHERE node_id <> ? AND record_type IN (?, ?)
            """, [own, SyncLog.automation, SyncLog.dashboard])
    }

    /// A record's merged state, for its store to write into its file.
    package struct Merged {
        package var id: String
        /// Each logged field as its JSON text. A field no node logged is missing.
        package var fields: [String: String]
        /// The node that wrote each field's value.
        package var fieldNodes: [String: String] = [:]
        package var deleted: Bool
        /// The node of the record's first change, and of its latest one.
        package var firstNode: String?
        package var lastNode: String?

        /// A field as a JSON value: nil when it is missing, `NSNull` for `null`.
        package func value(_ field: String) -> Any? {
            guard let text = fields[field], let data = text.data(using: .utf8) else { return nil }
            return try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        }
    }

    /// The records of `type` that wait for their file, with their merged fields. Empty when the database has no such table.
    package func pending(_ type: String) -> [Merged] {
        (try? database.read { db -> [Merged] in
            try db.rows("SELECT record_id FROM sync_files_pending WHERE record_type = ? ORDER BY record_id", [type])
                .compactMap { $0[0] as? String }.map { try Self.merged(db, type, $0) }
        }) ?? []
    }

    /// One record's merged state, whether or not it waits for its file. Nil when the database cannot be read.
    package func merged(_ type: String, _ id: String) -> Merged? {
        try? database.read { try Self.merged($0, type, id) }
    }

    private static func merged(_ db: Database.Connection, _ type: String, _ id: String) throws -> Merged {
        var fields: [String: String] = [:]
        var tombstone: FieldVersion?
        var writers: [String: String] = [:]
        for row in try db.rows("SELECT field, value, version FROM sync_versions WHERE record_type = ? AND record_id = ?", [type, id]) {
            guard let field = row[0] as? String, let value = row[1] as? String else { continue }
            if field.isEmpty { tombstone = (row[2] as? String).flatMap(FieldVersion.init) } else { fields[field] = value; writers[field] = (row[2] as? String).flatMap(FieldVersion.init)?.node }
        }
        let nodes = try db.rows("SELECT node_id, version FROM sync_changes WHERE record_type = ? AND record_id = ?", [type, id])
            .compactMap { row -> (String, FieldVersion)? in
                guard let node = row[0] as? String, let version = (row[1] as? String).flatMap(FieldVersion.init) else { return nil }
                return (node, version)
            }
        return Merged(id: id, fields: fields, fieldNodes: writers, deleted: SyncLog.deleted(type, tombstone: tombstone) { _ in nil },
                      firstNode: nodes.min { $0.1 < $1.1 }?.0, lastNode: nodes.max { $0.1 < $1.1 }?.0)
    }

    /// Drops the marks of records whose file took their merged values.
    package func applied(_ type: String, _ ids: [String]) {
        guard !ids.isEmpty else { return }
        do {
            try database.write { db in
                for id in ids { try db.execute("DELETE FROM sync_files_pending WHERE record_type = ? AND record_id = ?", [type, id]) }
            }
        } catch {
            NSLog("ironpet: could not clear the merged \(type) marks: \(error.localizedDescription)")
        }
    }

    /// This node's id. Nil when the database has no node identity. A node id never changes once made, so it is read once.
    package var nodeID: String? {
        lock.lock()
        defer { lock.unlock() }
        if let cachedNode { return cachedNode }
        cachedNode = NodeIdentity.nodeID(in: database)
        return cachedNode
    }

    /// Ids of the records of `type` that wait for their file. Empty when the database has no such table.
    package func pendingIDs(_ type: String) -> [String] {
        (try? database.read { db in
            try db.rows("SELECT record_id FROM sync_files_pending WHERE record_type = ? ORDER BY record_id", [type]).compactMap { $0[0] as? String }
        }) ?? []
    }

    /// A chat session as the log holds it (`SyncLog.chat`).
    package func chat(_ id: String) -> SyncedChat? {
        (try? database.read { try SyncLog.chat($0, id) }) ?? nil
    }

    /// Logs the thread the chat of `agent` shows now (`SyncLog.chatCurrent`), on the log's queue, so a chat never waits for the
    /// database.
    package func current(agent: String, thread: String?) {
        queue.async { [self] in
            _ = write("the open chat") { try SyncLog.logCurrent($0, agent: agent, session: thread) }
        }
    }

    // MARK: JSON fields

    /// The top-level keys `names` of `value` encoded as JSON, each as JSON text with sorted keys. A key the encoding leaves out is `null`.
    private static func fields<T: Encodable>(of value: T, _ names: [String]) -> [(String, Database.Value)] {
        let object = (try? JSONEncoder().encode(value)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:]
        return names.map { name in (name, object[name].flatMap(jsonText)) }
    }

    private static func jsonText(_ value: Any) -> Database.Value {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return SyncLog.JSONText(text)
    }

    /// The record ids of the `sync_files` rows of a type whose path starts with `prefix`.
    private static func ids(_ db: Database.Connection, _ type: String, under prefix: String) throws -> [String] {
        try db.rows("SELECT record_id FROM sync_files WHERE record_type = ? AND substr(path, 1, ?) = ?",
                    [type, Int64(prefix.unicodeScalars.count), prefix]).compactMap { $0[0] as? String }
    }

    private static func remember(_ db: Database.Connection, path: String, type: String, id: String, stamp: String) throws {
        try db.execute("""
            INSERT INTO sync_files(path, record_type, record_id, stamp) VALUES(?, ?, ?, ?)
            ON CONFLICT(path) DO UPDATE SET record_type = excluded.record_type, record_id = excluded.record_id, stamp = excluded.stamp
            """, [path, type, id, stamp])
    }

    /// Runs `body` in one transaction when the database has a change log. False when the transaction failed.
    private func write(_ what: String, _ body: (Database.Connection) throws -> Void) -> Bool {
        do {
            try database.write { db in
                guard (try? db.rows("SELECT 1 FROM sync_clock WHERE id = 1"))?.isEmpty == false else { return }
                try body(db)
            }
            return true
        } catch {
            NSLog("ironpet: could not log \(what) in the change log: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: Removal

    /// Runs `remove`, which deletes a meeting folder, with the log's reads of meeting folders held back. A catch-up on the log's queue
    /// that finds a folder half removed would write its `meeting.id` marker again (`MeetingIdentity.ref`). On Linux, `removeItem` walks the
    /// folder once and then calls `rmdir`, so the new file makes `rmdir` fail with ENOTEMPTY, which Foundation reports as EPERM (#859).
    /// A read that waits here finds the folder gone and logs nothing.
    package func removing<T>(_ remove: () throws -> T) rethrows -> T {
        removal.lock()
        defer { removal.unlock() }
        return try remove()
    }

    /// Logs the delete of the thread or meeting that was logged from `url`, once the file or folder is gone. `agent` made the delete.
    package func removed(_ url: URL, agent: AgentID = .default) {
        let path = Self.key(url)
        do {
            try database.write { db in
                guard !FileManager.default.fileExists(atPath: url.path),
                      let row = try db.rows("SELECT record_type, record_id FROM sync_files WHERE path = ?", [path]).first,
                      let type = row[0] as? String, let id = row[1] as? String else { return }
                try SyncLog.logDelete(db, type, id, agent: agent)
                try db.execute("DELETE FROM sync_files WHERE path = ?", [path])
            }
        } catch {
            NSLog("ironpet: could not log a removed file in the change log: \(error.localizedDescription)")
        }
    }

    // MARK: Catching up

    /// Logs every thread in `threads` and meeting in `meetings` whose file changed since it was last logged, and the delete of each one
    /// that is gone. Runs on the caller's thread; the app calls `scheduleCatchUp`.
    package func catchUp(threads: URL, meetings: URL) {
        catchUpThreads(threads)
        catchUpMeetings(meetings)
    }

    /// `catchUp` on a background queue.
    package func scheduleCatchUp(threads: URL, meetings: URL) {
        queue.async { [self] in catchUp(threads: threads, meetings: meetings) }
    }

    /// Catches up on the meetings on a background queue, for a reload of the meeting list. Calls made while one waits are dropped.
    package func scheduleMeetings(_ root: URL) {
        lock.lock()
        let start = !meetingsPending
        meetingsPending = true
        lock.unlock()
        guard start else { return }
        queue.async { [self] in
            lock.lock()
            meetingsPending = false
            lock.unlock()
            catchUpMeetings(root)
        }
    }

    /// Runs `work` on the log's queue, for the threads another node changed (`ThreadStore.scheduleSynced`). A call made while one
    /// waits to run is dropped, since the waiting one reads the newest state.
    package func scheduleThreads(_ work: @escaping @Sendable () -> Void) {
        lock.lock()
        let start = !threadsPending
        threadsPending = true
        lock.unlock()
        guard start else { return }
        queue.async { [self] in
            lock.lock()
            threadsPending = false
            lock.unlock()
            work()
        }
    }

    /// Runs `work` on the log's queue, for the meetings another node changed (`SyncedMeetings.schedule`). A call made while one waits to
    /// run is dropped, since the waiting one reads the newest state.
    package func scheduleMeetingFiles(_ work: @escaping @Sendable () -> Void) {
        lock.lock()
        let start = !meetingFilesPending
        meetingFilesPending = true
        lock.unlock()
        guard start else { return }
        queue.async { [self] in
            lock.lock()
            meetingFilesPending = false
            lock.unlock()
            work()
        }
    }

    /// Waits for the scheduled work. For tests.
    package func wait() { queue.sync {} }

    package func catchUpThreads(_ directory: URL) {
        if let db = ThreadStore.database {
            let known = stamps(SyncLog.chatThread)
            let node = nodeID
            let headers = ThreadStore.dbAll(agent: nil, items: false, in: db)
            let livePaths = Set(headers.map { Self.dbThreadPath($0.id) })
            for header in headers {
                let path = Self.dbThreadPath(header.id)
                let stamp = ThreadStore.dbStamp(header)
                guard known[path] != stamp else { continue }
                guard header.isOwned(by: node) else {
                    remember(path: path, id: header.id, stamp: stamp)
                    continue
                }
                let full = ThreadStore.dbHydrate(header, in: db)
                recordInDatabase(Self.snapshot(full, node: node), path: path, stamp: stamp, agent: AgentID(full.ownerAgentID))
            }
            for row in records(SyncLog.chatThread) where row.path.hasPrefix("db://chat_threads/") && !livePaths.contains(row.path) {
                removedThread(row.id)
            }
            return
        }
        // A folder that cannot be read says nothing about which threads are gone.
        guard (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) != nil else { return }
        let known = stamps(SyncLog.chatThread)
        let node = nodeID
        for file in ThreadStore.headerFiles(in: directory) {
            let path = Self.key(file), stamp = Self.stamp(file)
            guard known[path] != stamp, let data = try? Data(contentsOf: file), let header = ThreadStore.decode(data) else { continue }
            guard header.isOwned(by: node) else {
                remember(path: path, id: header.id, stamp: stamp)
                continue
            }
            let thread = ThreadStore.hydrate(header)
            record(Self.snapshot(thread, node: node), path: path, stamp: stamp, recheck: { Self.stamp(file) }, agent: AgentID(thread.ownerAgentID))
        }
        removeMissing(SyncLog.chatThread, under: directory)
    }

    package func catchUpMeetings(_ root: URL) {
        guard (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) != nil else { return }
        if MeetingStore.database != nil {
            // The order matters: a folder made first would be logged under the ref of a deleted meeting, which every device drops.
            reissueDeletedMeetings(root)
            restoreMissingFolders(root)
        }
        guard let folders = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        let known = stamps(SyncLog.meeting)
        for folder in folders where known[Self.key(folder)] != Self.meetingStamp(folder) { meeting(folder) }
        removeMissing(SyncLog.meeting, under: root)
    }

    /// The `meetings` rows as (folder name, ref), and the node that wrote the tombstone of each deleted meeting ref.
    private func meetingRows() -> (rows: [(id: String, ref: String?)], tombstones: [String: String]) {
        guard let db = MeetingStore.database else { return ([], [:]) }
        let rows = ((try? db.read { try $0.rows("SELECT id, meeting_ref FROM meetings") }) ?? []).compactMap { row -> (String, String?)? in
            (row[0] as? String).map { ($0, row[1] as? String) }
        }
        let stones = (try? database.read {
            try $0.rows("SELECT record_id, version FROM sync_versions WHERE record_type = ? AND field = ''", [SyncLog.meeting])
        }) ?? []
        var tombstones: [String: String] = [:]
        for row in stones {
            if let ref = row[0] as? String, let node = (row[1] as? String).flatMap(FieldVersion.init)?.node { tombstones[ref] = node }
        }
        return (rows, tombstones)
    }

    /// A version before this one logged the delete of a meeting whose texts moved into the database, because the folder was empty and
    /// the migration removed it (#1362). The row stayed, and every device dropped the meeting. The meeting gets a new ref and is logged
    /// whole under it, with the recorder, start, length and claim of the old record, so the other devices show it again. A meeting the
    /// user deleted here has no row, and one another device deleted keeps its row and is left alone.
    private func reissueDeletedMeetings(_ root: URL) {
        let node = nodeID
        let found = meetingRows()
        for row in found.rows {
            guard let old = row.ref, found.tombstones[old] == node, !row.id.contains("/"),
                  MeetingLibrary.date(folderName: row.id) != nil else { continue }
            removal.lock()
            defer { removal.unlock() }
            // A delete in flight removes the row first, under this lock.
            let current = meetingRows()
            guard let again = current.rows.first(where: { $0.id == row.id }), again.ref == old, current.tombstones[old] == node,
                  let record = merged(SyncLog.meeting, old) else { continue }
            let folder = root.appendingPathComponent(row.id, isDirectory: true)
            do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) } catch { continue }
            var fields: [(String, Database.Value)] = []
            if let recorder = record.value("recorder") as? String { fields.append(("recorder", recorder)) }
            if let started = (record.value("started_at") as? NSNumber)?.doubleValue { fields.append(("started_at", started)) }
            if let duration = (record.value("duration") as? NSNumber)?.doubleValue { fields.append(("duration", duration)) }
            if let claimed = record.value(MeetingProcessing.processedByField) as? String { fields.append((MeetingProcessing.processedByField, claimed)) }
            // A text this Mac has not saved is left out and never logged as missing.
            if let title = MeetingSuggestions.title(in: folder) { fields.append(("title", title)) }
            if let transcript = MeetingStore.readTranscript(folder) { fields.append(("transcript", transcript)) }
            if let summary = MeetingStore.readSummary(folder) { fields.append(("summary", summary)) }
            if let notes = Self.notesText(folder) { fields.append((MeetingNotes.field, notes)) }
            let stamp = Self.meetingStamp(folder), key = Self.key(folder)
            _ = write("a meeting that was dropped") { db in
                let new = try RecordRefs.replace(db, .meeting, row.id)
                try db.execute("UPDATE meetings SET meeting_ref = ? WHERE id = ?", [new, row.id])
                try SyncLog.log(db, SyncLog.Snapshot(type: SyncLog.meeting, id: new, fields: fields), agent: .default)
                try Self.remember(db, path: key, type: SyncLog.meeting, id: new, stamp: stamp)
            }
        }
    }

    /// Makes the folder of a `meetings` row that has none, so a meeting whose texts are all in the database is still a folder the log
    /// stamps and `removeMissing` does not read as deleted. A meeting another device deleted keeps its row and gets no folder.
    private func restoreMissingFolders(_ root: URL) {
        let found = meetingRows()
        for row in found.rows where !row.id.contains("/") && MeetingLibrary.date(folderName: row.id) != nil {
            let folder = root.appendingPathComponent(row.id, isDirectory: true)
            guard !FileManager.default.fileExists(atPath: folder.path), row.ref.map({ found.tombstones[$0] == nil }) ?? true else { continue }
            removal.lock()
            defer { removal.unlock() }
            // A delete in flight removes the row first, under this lock, so a folder made now would outlive the meeting.
            let current = meetingRows()
            guard let again = current.rows.first(where: { $0.id == row.id }), again.ref.map({ current.tombstones[$0] == nil }) ?? true,
                  !FileManager.default.fileExists(atPath: folder.path) else { continue }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    private func removeMissing(_ type: String, under directory: URL) {
        let prefix = Self.real(directory.path) + "/"
        let rows = records(type)
        // A record that still has a file under another path is not gone: a thread has its header and, from a build before paging, its
        // single file, and a row for one of them can outlive the file.
        let present = Set(rows.filter { FileManager.default.fileExists(atPath: $0.path) }.map(\.id))
        for row in rows where row.path.hasPrefix(prefix) && !FileManager.default.fileExists(atPath: row.path) {
            if present.contains(row.id) {
                forget(path: row.path)
            } else {
                removed(URL(fileURLWithPath: row.path))
            }
        }
    }

    /// The path and record id of each logged file of a type.
    private func records(_ type: String) -> [(path: String, id: String)] {
        let rows = (try? database.read { try $0.rows("SELECT path, record_id FROM sync_files WHERE record_type = ?", [type]) }) ?? []
        return rows.compactMap { row in
            guard let path = row[0] as? String, let id = row[1] as? String else { return nil }
            return (path, id)
        }
    }

    private func forget(path: String) {
        _ = write("a file that moved") { try $0.execute("DELETE FROM sync_files WHERE path = ?", [path]) }
    }

    /// Follows a thread that moved from `old` to `new` (a thread of the old format split into a folder): the row for `old` becomes one
    /// for `new`, so the log keeps the thread and the missing `old` is not a delete. The stamp is `unlogged`, so the next catch-up reads
    /// the thread again and logs what changed, which is nothing when the file was caught up.
    package func moved(from old: URL, to new: URL) {
        let oldPath = Self.key(old), newPath = Self.key(new)
        _ = write("a moved thread") { db in
            guard let row = try db.rows("SELECT record_type, record_id FROM sync_files WHERE path = ?", [oldPath]).first,
                  let type = row[0] as? String, let id = row[1] as? String else { return }
            try db.execute("DELETE FROM sync_files WHERE path = ?", [oldPath])
            try Self.remember(db, path: newPath, type: type, id: id, stamp: Self.unlogged)
        }
    }

    // MARK: Writing

    /// Logs `record` and remembers `stamp` for `path`, in one transaction. `recheck` reads the stamp again inside the transaction: when
    /// the file changed after it was read, nothing is logged, and the save that changed it, or the next catch-up, logs the newer text.
    private func record(_ record: SyncLog.Snapshot, path: String, stamp: String, recheck: (() -> String)?, agent: AgentID) {
        do {
            try database.write { db in
                // A file or folder removed since it was read is not logged again. `removed` has logged, or will log, its delete, and a
                // folder that is emptied file by file (`removeItem` on Linux) can still look unchanged to `recheck` once it is empty.
                guard FileManager.default.fileExists(atPath: path) else { return }
                if let recheck, recheck() != stamp { return }
                try SyncLog.log(db, record, agent: agent)
                guard (try? db.rows("SELECT 1 FROM sync_clock WHERE id = 1"))?.isEmpty == false else { return }
                try db.execute("""
                    INSERT INTO sync_files(path, record_type, record_id, stamp) VALUES(?, ?, ?, ?)
                    ON CONFLICT(path) DO UPDATE SET record_type = excluded.record_type, record_id = excluded.record_id, stamp = excluded.stamp
                    """, [path, record.type, record.id, stamp])
            }
        } catch {
            NSLog("ironpet: could not log \(record.type) \(record.id) in the change log: \(error.localizedDescription)")
        }
    }

    /// The stamp each logged file of a type had, by path. Empty when the database has no change log.
    private func stamps(_ type: String) -> [String: String] {
        let rows = (try? database.read { try $0.rows("SELECT path, stamp FROM sync_files WHERE record_type = ?", [type]) }) ?? []
        return Dictionary(rows.compactMap { row -> (String, String)? in
            guard let path = row[0] as? String, let stamp = row[1] as? String else { return nil }
            return (path, stamp)
        }, uniquingKeysWith: { a, _ in a })
    }

    // MARK: Stamps

    /// The path a file is kept under in `sync_files`: its folder with symbolic links resolved (`/var` is `/private/var`), so a file
    /// reached from a listing and from its store has one row. The folder exists even once the file is gone.
    static func key(_ url: URL) -> String {
        real(url.deletingLastPathComponent().path) + "/" + url.lastPathComponent
    }

    /// A folder's path with every symbolic link resolved. `URL.resolvingSymlinksInPath` keeps `/var` for `/private/var`, so it is not used.
    static func real(_ path: String) -> String {
        #if os(Windows)
        // No realpath on Windows. Foundation resolves the links, and a folder that is gone keeps its own path.
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        #else
        guard let resolved = realpath(path, nil) else {
            // A folder that is gone (a deleted thread's) resolves through the nearest one that exists.
            let url = URL(fileURLWithPath: path)
            guard url.path != "/", url.deletingLastPathComponent().path != url.path else { return path }
            let parent = real(url.deletingLastPathComponent().path)
            return (parent == "/" ? "" : parent) + "/" + url.lastPathComponent
        }
        defer { free(resolved) }
        return String(cString: resolved)
        #endif
    }

    /// A file's size and modification time, or `-` when it does not exist.
    static func stamp(_ url: URL) -> String {
        // Read from the file system each time: a URL caches its resource values.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attributes[.modificationDate] as? Date else { return "-" }
        return "\((attributes[.size] as? NSNumber)?.int64Value ?? 0):\(modified.timeIntervalSince1970)"
    }

    /// The stamp of a meeting: the version of the fields logged, then the title, transcript and summary, then the notes file when there
    /// is one. With a database behind `MeetingStore`, those three parts are a digest of the stored text (`-` for none), because the text
    /// is not in a file. Without one they are the stamps of the files. Raising the version makes the catch-up log every meeting again.
    /// `v2` gave meetings the `recorder`, `started_at` and `duration` fields. `v3` logs the stored text, which repairs a log that holds
    /// `null` or an empty text for a meeting whose transcript is only in the database (#1360).
    static func meetingStamp(_ folder: URL) -> String {
        var parts = ["v3"]
        if MeetingStore.database != nil {
            parts += [MeetingSuggestions.title(in: folder), MeetingStore.readTranscript(folder), MeetingStore.readSummary(folder)].map(digest)
        } else {
            parts += meetingFiles.map { stamp(folder.appendingPathComponent($0.file)) }
        }
        // Only a meeting with notes has a fifth part, so adding notes did not log every meeting again.
        if let notes = notesStamp(folder) { parts.append(notes) }
        return parts.joined(separator: "|")
    }

    /// The notes of a meeting where the app keeps them: its `meetings` row with a database behind `MeetingStore`, `notes.md` without.
    /// Nil when there are none.
    private static func notesText(_ folder: URL) -> String? {
        if MeetingStore.database != nil { return MeetingStore.readNotes(folder) }
        return try? String(contentsOf: folder.appendingPathComponent(MeetingNotes.fileName), encoding: .utf8)
    }

    /// The notes part of a meeting's stamp: a digest of the stored notes with a database, the file's stamp without. Nil when there are none.
    private static func notesStamp(_ folder: URL) -> String? {
        if MeetingStore.database != nil { return MeetingStore.readNotes(folder).map(digest) }
        let url = folder.appendingPathComponent(MeetingNotes.fileName)
        return FileManager.default.fileExists(atPath: url.path) ? stamp(url) : nil
    }

    /// A stable digest of a text: its length and a 64-bit FNV-1a hash of its UTF-8 bytes. `hashValue` differs on every launch.
    static func digest(_ text: String?) -> String {
        guard let text else { return "-" }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        return "\(text.utf8.count):\(String(hash, radix: 16))"
    }
}
