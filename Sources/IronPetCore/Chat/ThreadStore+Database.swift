import Foundation
import IronPetKit

extension ThreadStore {
    /// When set (at app launch), threads are stored in `chat_threads` and `chat_thread_items` in `ironpet.db`
    /// instead of JSON files under `~/.ironpet/threads/`. Nil in unit tests that exercise file-based storage.
    package nonisolated(unsafe) static var database: Database?

    /// Schema migration 655: chat threads and their items in `ironpet.db` (#1148 PR 3).
    package static let migrations: [Database.Migration] = [
        .init(655, "chat_threads", sql: """
            CREATE TABLE chat_threads (
                id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                workspace TEXT NOT NULL,
                updated_at REAL NOT NULL,
                agent TEXT NOT NULL,
                automation TEXT,
                automation_name TEXT,
                runs INTEGER,
                job TEXT,
                voice INTEGER,
                session TEXT,
                previous_sessions TEXT,
                handoff TEXT,
                agent_id TEXT,
                owner TEXT,
                item_count INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX idx_chat_threads_updated ON chat_threads(updated_at DESC);
            CREATE INDEX idx_chat_threads_automation ON chat_threads(automation) WHERE automation IS NOT NULL;

            CREATE TABLE chat_thread_items (
                thread_id TEXT NOT NULL,
                position INTEGER NOT NULL,
                item_id TEXT NOT NULL,
                payload TEXT NOT NULL,
                PRIMARY KEY (thread_id, position),
                FOREIGN KEY (thread_id) REFERENCES chat_threads(id) ON DELETE CASCADE
            );
            CREATE INDEX idx_chat_thread_items_id ON chat_thread_items(thread_id, item_id);
        """)
    ]

    /// Stable sync stamp for a DB-backed thread.
    static func dbStamp(_ thread: ChatThread) -> String {
        let count = thread.storedCount ?? (thread.windowStart + thread.items.count)
        return "\(thread.updatedAt.timeIntervalSince1970):\(count)"
    }

    // MARK: - DB Operations

    static func dbSave(_ thread: ChatThread, in database: Database) throws -> (changed: [ChatSession.Item], removed: [UUID]) {
        let start = thread.windowStart
        let window = thread.items
        let total = start + window.count

        let encodedItems: [(offset: Int, id: UUID, payload: String)] = try window.enumerated().map { offset, item in
            let data = try encoder.encode(item)
            guard let payload = String(data: data, encoding: .utf8) else { throw CocoaError(.fileWriteInapplicableStringEncoding) }
            return (offset, item.id, payload)
        }
        let prevSessionsJSON: String? = thread.previousSessions.flatMap { list in
            (try? encoder.encode(list)).flatMap { String(data: $0, encoding: .utf8) }
        }

        return try database.write { db in
            // Load existing window rows to compute changed / removed items for memory indexing.
            let existingRows = try db.rows(
                "SELECT position, item_id, payload FROM chat_thread_items WHERE thread_id = ? AND position >= ? ORDER BY position ASC",
                [thread.id, Int64(start)]
            )
            var existingByPos: [Int: (id: String, payload: String)] = [:]
            var existingIDs: [UUID] = []
            for row in existingRows {
                guard let pos = row[0] as? Int64, let idStr = row[1] as? String, let payload = row[2] as? String else { continue }
                existingByPos[Int(pos)] = (idStr, payload)
                if let uuid = UUID(uuidString: idStr) { existingIDs.append(uuid) }
            }

            var changed: [ChatSession.Item] = []
            for entry in encodedItems {
                let pos = start + entry.offset
                if let old = existingByPos[pos], old.id == entry.id.uuidString, old.payload == entry.payload {
                    continue
                }
                changed.append(window[entry.offset])
            }
            let keptIDs = Set(window.map(\.id))
            let removed = existingIDs.filter { !keptIDs.contains($0) }

            // Upsert header using ON CONFLICT DO UPDATE (never INSERT OR REPLACE, which fires ON DELETE CASCADE!).
            try db.execute("""
                INSERT INTO chat_threads (
                    id, title, workspace, updated_at, agent, automation, automation_name, runs, job, voice,
                    session, previous_sessions, handoff, agent_id, owner, item_count
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    title = excluded.title,
                    workspace = excluded.workspace,
                    updated_at = excluded.updated_at,
                    agent = excluded.agent,
                    automation = excluded.automation,
                    automation_name = excluded.automation_name,
                    runs = excluded.runs,
                    job = excluded.job,
                    voice = excluded.voice,
                    session = excluded.session,
                    previous_sessions = excluded.previous_sessions,
                    handoff = excluded.handoff,
                    agent_id = excluded.agent_id,
                    owner = excluded.owner,
                    item_count = excluded.item_count
            """, [
                thread.id,
                thread.title,
                thread.workspace,
                thread.updatedAt.timeIntervalSince1970,
                thread.agent,
                thread.automation,
                thread.automationName,
                thread.runs.map { Int64($0) },
                thread.job,
                thread.voice.map { Int64($0 ? 1 : 0) },
                thread.session,
                prevSessionsJSON,
                thread.handoff,
                thread.agentId,
                thread.owner,
                Int64(total)
            ])

            for entry in encodedItems {
                let pos = start + entry.offset
                if let old = existingByPos[pos], old.id == entry.id.uuidString, old.payload == entry.payload {
                    continue
                }
                try db.execute("""
                    INSERT INTO chat_thread_items (thread_id, position, item_id, payload)
                    VALUES (?, ?, ?, ?)
                    ON CONFLICT(thread_id, position) DO UPDATE SET
                        item_id = excluded.item_id,
                        payload = excluded.payload
                """, [thread.id, Int64(pos), entry.id.uuidString, entry.payload])
            }

            // Remove any trailing items if the thread became shorter.
            try db.execute("DELETE FROM chat_thread_items WHERE thread_id = ? AND position >= ?", [thread.id, Int64(total)])

            return (changed, removed)
        }
    }

    static func dbDelete(_ id: String, in database: Database) {
        _ = try? database.write { db in
            try db.execute("DELETE FROM chat_thread_items WHERE thread_id = ?", [id])
            try db.execute("DELETE FROM chat_threads WHERE id = ?", [id])
        }
    }

    static func dbHeader(_ id: String, in database: Database) -> ChatThread? {
        guard let row = (try? database.read { db in
            try db.rows("""
                SELECT id, title, workspace, updated_at, agent, automation, automation_name, runs, job, voice,
                       session, previous_sessions, handoff, agent_id, owner, item_count
                FROM chat_threads WHERE id = ?
            """, [id]).first
        }) ?? nil else { return nil }
        return decodeHeaderRow(row)
    }

    static func dbAll(agent: String?, items withItems: Bool, in database: Database) -> [ChatThread] {
        let rows = (try? database.read { db in
            try db.rows("""
                SELECT id, title, workspace, updated_at, agent, automation, automation_name, runs, job, voice,
                       session, previous_sessions, handoff, agent_id, owner, item_count
                FROM chat_threads ORDER BY updated_at DESC
            """)
        }) ?? []
        let threads = rows.compactMap(decodeHeaderRow)
            .filter { thread in agent.map { thread.ownerAgentID == AgentOwner.id($0) } ?? true }
        guard withItems else { return threads }
        return threads.map { dbHydrate($0, in: database) }
    }

    static func dbHydrate(_ thread: ChatThread, in database: Database) -> ChatThread {
        guard let count = thread.storedCount else { return thread }
        var full = thread
        full.items = dbItems(thread.id, from: 0, to: count, in: database) ?? []
        return full
    }

    static func dbTail(_ id: String, limit: Int, in database: Database) -> ChatThread? {
        guard var thread = dbHeader(id, in: database), let count = thread.storedCount else { return nil }
        let start = max(0, count - max(limit, 0))
        guard let items = dbItems(id, from: start, to: count, in: database) else { return nil }
        thread.items = items
        thread.windowStart = start
        return thread
    }

    static func dbItems(_ id: String, from lower: Int, to upper: Int, in database: Database) -> [ChatSession.Item]? {
        guard lower < upper else { return [] }
        guard let rows = try? database.read({ db in
            try db.rows(
                "SELECT payload FROM chat_thread_items WHERE thread_id = ? AND position >= ? AND position < ? ORDER BY position ASC",
                [id, Int64(lower), Int64(upper)]
            )
        }) else { return nil }
        var items: [ChatSession.Item] = []
        items.reserveCapacity(rows.count)
        for row in rows {
            guard let payload = row[0] as? String,
                  let item = try? decoder.decode(ChatSession.Item.self, from: Data(payload.utf8)) else { continue }
            itemDecodeCount += 1
            items.append(item)
        }
        return items
    }

    static func dbPosition(of item: UUID, in id: String, in database: Database) -> Int? {
        guard let row = (try? database.read { db in
            try db.rows(
                "SELECT position FROM chat_thread_items WHERE thread_id = ? AND item_id = ? LIMIT 1",
                [id, item.uuidString]
            ).first
        }) ?? nil, let pos = row[0] as? Int64 else { return nil }
        return Int(pos)
    }

    static func dbPage(_ id: String, endingAt end: Int, limit: Int, visible: ((ChatSession.Item) -> Bool)?, in database: Database) -> (items: [ChatSession.Item], hasMore: Bool, start: Int)? {
        guard dbHeader(id, in: database) != nil else { return nil }
        var picked: [ChatSession.Item] = []
        var first = end
        var cursor = end
        while cursor > 0 {
            let batchStart = max(0, cursor - chunkSize)
            guard let rows = try? database.read({ db in
                try db.rows(
                    "SELECT position, payload FROM chat_thread_items WHERE thread_id = ? AND position >= ? AND position < ? ORDER BY position DESC",
                    [id, Int64(batchStart), Int64(cursor)]
                )
            }) else { return nil }
            for row in rows {
                guard let pos = row[0] as? Int64,
                      let payload = row[1] as? String,
                      let item = try? decoder.decode(ChatSession.Item.self, from: Data(payload.utf8)) else { continue }
                itemDecodeCount += 1
                guard visible?(item) ?? true else { continue }
                if picked.count == limit { return (picked.reversed(), true, first) }
                picked.append(item)
                first = Int(pos)
            }
            cursor = batchStart
        }
        return (picked.reversed(), false, first)
    }

    static func dbSearch(_ id: String, matches: (ChatSession.Item) -> Bool, in database: Database) -> [UUID] {
        var found: [UUID] = []
        dbForEach(id, in: database) { item in
            if matches(item) { found.append(item.id) }
        }
        return found
    }

    static func dbForEach(_ id: String, in database: Database, _ body: (ChatSession.Item) -> Void) {
        guard let count = dbHeader(id, in: database)?.storedCount, count > 0 else { return }
        var offset = 0
        while offset < count {
            let end = min(count, offset + chunkSize)
            if let batch = dbItems(id, from: offset, to: end, in: database) {
                batch.forEach(body)
            }
            offset = end
        }
    }

    /// Reads every thread stored as files in `directory` (format 1 or format 2) without mutating `ThreadStore.database`.
    /// Used by `StorageMigration` to migrate `~/.ironpet/threads/` into `ironpet.db`.
    package static func readAllFromFiles(in directory: URL) -> [ChatThread] {
        let files = headerFiles(in: directory)
        var result: [ChatThread] = []
        for url in files {
            guard let data = try? Data(contentsOf: url), var header = decode(data) else { continue }
            if let count = header.storedCount {
                let folder = url.deletingLastPathComponent()
                var items: [ChatSession.Item] = []
                items.reserveCapacity(count)
                if count > 0 {
                    for number in 0...((count - 1) / chunkSize) {
                        let chunkURL = folder.appendingPathComponent(String(format: "%06d.json", number))
                        guard let chunkData = try? Data(contentsOf: chunkURL),
                              let chunk = try? decoder.decode([ChatSession.Item].self, from: chunkData) else { continue }
                        items.append(contentsOf: chunk)
                    }
                }
                header.items = items
            }
            header.windowStart = 0
            result.append(header)
        }
        return result
    }

    /// Imports threads directly into `database` without firing `didSave` or `SyncFiles`.
    package static func importThreads(_ threads: [ChatThread], into database: Database) throws {
        for var thread in threads {
            thread.windowStart = 0
            _ = try dbSave(thread, in: database)
        }
    }

    private static func decodeHeaderRow(_ row: [Database.Value]) -> ChatThread? {
        guard row.count >= 16,
              let id = row[0] as? String,
              let title = row[1] as? String,
              let workspace = row[2] as? String,
              let updatedAt = row[3] as? Double,
              let agent = row[4] as? String else { return nil }
        let automation = row[5] as? String
        let automationName = row[6] as? String
        let runs = (row[7] as? Int64).map(Int.init)
        let job = row[8] as? String
        let voice = (row[9] as? Int64).map { $0 != 0 }
        let session = row[10] as? String
        let prevSessions: [String]? = (row[11] as? String).flatMap { try? decoder.decode([String].self, from: Data($0.utf8)) }
        let handoff = row[12] as? String
        let agentId = row[13] as? String
        let owner = row[14] as? String
        let itemCount = (row[15] as? Int64).map(Int.init) ?? 0
        return ChatThread(
            id: id, title: title, workspace: workspace, updatedAt: Date(timeIntervalSince1970: updatedAt),
            items: [], agent: agent, automation: automation, automationName: automationName,
            runs: runs, job: job, voice: voice, session: session, previousSessions: prevSessions,
            handoff: handoff, agentId: agentId, owner: owner, storedCount: itemCount
        )
    }
}
