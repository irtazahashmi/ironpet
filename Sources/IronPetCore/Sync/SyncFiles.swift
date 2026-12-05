#if canImport(Glibc)
import Glibc
#endif
import Foundation
import IronPetKit

/// Logs the data ironpet keeps in files, chat threads and meetings, into the change log (`SyncLog`).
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
    private let lock = NSLock()
    private var meetingsPending = false

    package init(database: Database) {
        self.database = database
    }

    // MARK: Threads

    /// Logs a thread just written to `file`: its fields, and each message as an entry under the message's id, with the thread's
    /// agent. A message whose text changed since it was logged (a reply saved while it streamed) is logged again under the same id.
    package func thread(_ thread: ChatThread, file: URL) {
        record(Self.snapshot(thread), path: Self.key(file), stamp: Self.stamp(file), recheck: nil, agent: AgentID(thread.ownerAgentID))
    }

    /// The fields and messages of a thread. `updatedAt` changes on every save and the agent session fields only mean something on this
    /// Mac, so they are not logged.
    static func snapshot(_ thread: ChatThread) -> SyncLog.Snapshot {
        let fields: [(String, Database.Value)] = [
            ("title", thread.title), ("workspace", thread.workspace), ("agent", thread.agent), ("agent_id", thread.ownerAgentID),
            ("automation", thread.automation), ("automation_name", thread.automationName), ("job", thread.job),
            ("voice", thread.voice.map { Int64($0 ? 1 : 0) }),
        ]
        let entries = thread.items.compactMap { item -> (field: String, entry: String, value: String)? in
            guard let data = try? itemEncoder.encode(item), let text = String(data: data, encoding: .utf8) else { return nil }
            return ("items", item.id.uuidString, text)
        }
        return SyncLog.Snapshot(type: SyncLog.chatThread, id: thread.id, fields: fields, entries: entries)
    }

    private static let itemEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    // MARK: Meetings

    /// Logs a meeting's title, transcript and summary as they are on disk now, under the meeting's `meeting_` ref. A missing file is
    /// `null`. Rewriting a file with the same text logs nothing. A folder that is not a meeting is skipped.
    package func meeting(_ folder: URL) {
        let stamp = Self.meetingStamp(folder)
        guard let record = meetingSnapshot(folder) else { return }
        self.record(record, path: Self.key(folder), stamp: stamp, recheck: { Self.meetingStamp(folder) }, agent: .default)
    }

    private func meetingSnapshot(_ folder: URL) -> SyncLog.Snapshot? {
        guard MeetingLibrary.date(folderName: folder.lastPathComponent) != nil,
              (try? folder.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
              let ref = MeetingIdentity.ref(folder: folder, records: RecordRefs(database: database)) else { return nil }
        var fields: [(String, Database.Value)] = [("folder", folder.lastPathComponent)]
        for (field, file) in Self.meetingFiles {
            var text = try? String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
            if field == "title" { text = text?.trimmingCharacters(in: .whitespacesAndNewlines) }
            fields.append((field, text))
        }
        return SyncLog.Snapshot(type: SyncLog.meeting, id: ref, fields: fields)
    }

    // MARK: Removal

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

    /// Waits for the scheduled work. For tests.
    package func wait() { queue.sync {} }

    package func catchUpThreads(_ directory: URL) {
        // A folder that cannot be read says nothing about which threads are gone.
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        let known = stamps(SyncLog.chatThread)
        for file in files where file.pathExtension == "json" {
            let path = Self.key(file), stamp = Self.stamp(file)
            guard known[path] != stamp, let data = try? Data(contentsOf: file), let thread = ThreadStore.decode(data) else { continue }
            record(Self.snapshot(thread), path: path, stamp: stamp, recheck: { Self.stamp(file) }, agent: AgentID(thread.ownerAgentID))
        }
        removeMissing(SyncLog.chatThread, under: directory)
    }

    package func catchUpMeetings(_ root: URL) {
        guard let folders = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        let known = stamps(SyncLog.meeting)
        for folder in folders where known[Self.key(folder)] != Self.meetingStamp(folder) { meeting(folder) }
        removeMissing(SyncLog.meeting, under: root)
    }

    private func removeMissing(_ type: String, under directory: URL) {
        let prefix = Self.real(directory.path) + "/"
        for path in stamps(type).keys where path.hasPrefix(prefix) && !FileManager.default.fileExists(atPath: path) {
            removed(URL(fileURLWithPath: path))
        }
    }

    // MARK: Writing

    /// Logs `record` and remembers `stamp` for `path`, in one transaction. `recheck` reads the stamp again inside the transaction: when
    /// the file changed after it was read, nothing is logged, and the save that changed it, or the next catch-up, logs the newer text.
    private func record(_ record: SyncLog.Snapshot, path: String, stamp: String, recheck: (() -> String)?, agent: AgentID) {
        do {
            try database.write { db in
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
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// A file's size and modification time, or `-` when it does not exist.
    static func stamp(_ url: URL) -> String {
        // Read from the file system each time: a URL caches its resource values.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attributes[.modificationDate] as? Date else { return "-" }
        return "\((attributes[.size] as? NSNumber)?.int64Value ?? 0):\(modified.timeIntervalSince1970)"
    }

    /// The stamps of a meeting's text files.
    static func meetingStamp(_ folder: URL) -> String {
        meetingFiles.map { stamp(folder.appendingPathComponent($0.file)) }.joined(separator: "|")
    }
}
