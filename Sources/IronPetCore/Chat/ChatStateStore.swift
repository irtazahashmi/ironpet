import Foundation
import IronPetKit

/// Chat draft text, draft attachment paths, and per-agent cached model lists in `ironpet.db`.
/// Replaces the `chatDraft`, `chatAttachments`, and `cachedModels.<agent>` UserDefaults keys.
// @unchecked Sendable: holds only the thread-safe `Database` reference.
package final class ChatStateStore: @unchecked Sendable {
    /// The app's store. Set once on the main actor when `ironpet.db` opens, before chat views or sessions read it.
    // nonisolated(unsafe): written once at launch on the main actor before concurrent readers start.
    package nonisolated(unsafe) static var shared: ChatStateStore?

    package struct Draft: Equatable, Sendable {
        package init(text: String = "", attachments: [String] = []) {
            self.text = text
            self.attachments = attachments
        }

        package var text: String
        package var attachments: [String]
    }

    package static let migrations: [Database.Migration] = [
        .init(651, "chat: draft text, draft attachments and per-agent cached models", sql: """
            CREATE TABLE IF NOT EXISTS chat_draft (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                text TEXT NOT NULL,
                attachments_json TEXT NOT NULL,
                updated_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS chat_cached_models (
                agent_id TEXT PRIMARY KEY,
                models_json TEXT NOT NULL,
                updated_at REAL NOT NULL
            );
            """),
        .init(660, "chat: the open thread of each agent", sql: """
            CREATE TABLE IF NOT EXISTS chat_open_thread (
                agent_id TEXT PRIMARY KEY,
                thread_id TEXT NOT NULL,
                updated_at REAL NOT NULL
            );
            """),
    ]

    private let database: Database

    package init(database: Database) {
        self.database = database
    }

    // MARK: Draft

    package func draft() -> Draft {
        (try? database.read { db -> Draft in
            let rows = try db.rows("SELECT text, attachments_json FROM chat_draft WHERE id = 1")
            guard let row = rows.first, let text = row[0] as? String else { return Draft() }
            let json = (row[1] as? String) ?? "[]"
            let paths = (try? JSONDecoder().decode([String].self, from: Data(json.utf8))) ?? []
            return Draft(text: text, attachments: paths)
        }) ?? Draft()
    }

    package func saveDraft(text: String, attachments: [String], now: Date = Date()) throws {
        let data = try JSONEncoder().encode(attachments)
        let json = String(data: data, encoding: .utf8) ?? "[]"
        try database.write { db in
            try db.execute(
                "INSERT INTO chat_draft (id, text, attachments_json, updated_at) VALUES (1, ?, ?, ?) " +
                "ON CONFLICT(id) DO UPDATE SET text = excluded.text, attachments_json = excluded.attachments_json, updated_at = excluded.updated_at",
                [text, json, now.timeIntervalSince1970]
            )
        }
    }

    package func saveDraftText(_ text: String, now: Date = Date()) throws {
        let current = draft()
        try saveDraft(text: text, attachments: current.attachments, now: now)
    }

    package func saveDraftAttachments(_ attachments: [String], now: Date = Date()) throws {
        let current = draft()
        try saveDraft(text: current.text, attachments: attachments, now: now)
    }

    // MARK: Open thread

    package func openThread(agent: String) -> String? {
        (try? database.read { db -> String? in
            try db.rows("SELECT thread_id FROM chat_open_thread WHERE agent_id = ?", [agent]).first?.first as? String
        }) ?? nil
    }

    /// Remembers which thread is open for `agent`. Nil forgets it.
    package func saveOpenThread(_ id: String?, agent: String, now: Date = Date()) throws {
        try database.write { db in
            guard let id else {
                try db.execute("DELETE FROM chat_open_thread WHERE agent_id = ?", [agent])
                return
            }
            try db.execute(
                "INSERT INTO chat_open_thread (agent_id, thread_id, updated_at) VALUES (?, ?, ?) " +
                "ON CONFLICT(agent_id) DO UPDATE SET thread_id = excluded.thread_id, updated_at = excluded.updated_at",
                [agent, id, now.timeIntervalSince1970]
            )
        }
    }

    // MARK: Cached models

    package func cachedModels(for agentID: String) -> [ChatModel] {
        (try? database.read { db -> [ChatModel] in
            let rows = try db.rows("SELECT models_json FROM chat_cached_models WHERE agent_id = ?", [agentID])
            guard let json = rows.first?.first as? String else { return [] }
            let pairs = (try? JSONDecoder().decode([[String]].self, from: Data(json.utf8))) ?? []
            return pairs.compactMap { $0.count == 2 ? ChatModel(id: $0[0], name: $0[1]) : nil }
        }) ?? []
    }

    package func saveCachedModels(_ models: [ChatModel], for agentID: String, now: Date = Date()) throws {
        let pairs = models.map { [$0.id, $0.name] }
        let data = try JSONEncoder().encode(pairs)
        let json = String(data: data, encoding: .utf8) ?? "[]"
        try database.write { db in
            try db.execute(
                "INSERT INTO chat_cached_models (agent_id, models_json, updated_at) VALUES (?, ?, ?) " +
                "ON CONFLICT(agent_id) DO UPDATE SET models_json = excluded.models_json, updated_at = excluded.updated_at",
                [agentID, json, now.timeIntervalSince1970]
            )
        }
    }

    package func removeCachedModels(for agentID: String) throws {
        try database.write { db in
            try db.execute("DELETE FROM chat_cached_models WHERE agent_id = ?", [agentID])
        }
    }
}
