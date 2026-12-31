import Foundation

/// The standalone phone's own database, `standalone.db` in the app's storage: its node id, its chats, meetings, memory and inbox, the
/// automations other devices sync to it, and the change log in the Mac's format (`SyncLog`), stamped with the phone's node id.
/// `apply(_:now:)` merges changes from another device into it.
///
/// The phone kept this data in four JSON files before. The first open imports each file once, then renames it to `<name>.imported`.
// @unchecked Sendable: `Database` serializes every write on its own queue, and nothing else here changes after init.
public final class StandaloneDatabase: @unchecked Sendable {
    /// The cache of the paired server, `phone-cache.db`. The database an earlier build kept under `legacyFileName` is deleted, not read.
    public static let fileName = "phone-cache.db"
    /// The file of the build that kept the phone's own node id and unsent changes.
    public static let legacyFileName = "standalone.db"

    /// The files the phone used before this database, in the order they are imported.
    public static let legacyFiles = [memoryFile, inboxFile, chatsFile, meetingsFile]
    static let memoryFile = "standalone-memory.json"
    static let inboxFile = "standalone-inbox.json"
    static let chatsFile = "standalone-chats.json"
    static let meetingsFile = "standalone-meetings.json"
    /// The suffix an imported JSON file gets. The file stays until the user erases the standalone data.
    public static let importedSuffix = ".imported"

    /// The phone's migrations. The numbers are the Mac's (`AppMigrations`), so no number means two things: 560 is the Mac's node identity,
    /// and the phone's own start above the Mac's highest when they were written. `MigrationOrderTests` fails if the Mac takes one of them.
    package static let migrations: [Database.Migration] = NodeIdentity.migrations + [
        .init(612, "phone: standalone chats, meetings, memory and inbox, with the change log") { db in
            try db.script(SyncLog.schema)
            try db.script(tables)
        },
        .init(616, "phone: memory as the Mac's pages and facts, and the automations synced from other devices") { db in
            try db.script(syncedTables)
            try LocalMemory.migratePages(db)
        },
    ] + SyncPeerStore.migrations + [
        .init(633, "phone: the device that owns each chat, the title of a synced one, and image placeholders") { db in
            try db.script("""
                ALTER TABLE standalone_conversations ADD COLUMN owner TEXT;
                ALTER TABLE standalone_conversations ADD COLUMN title TEXT;
                ALTER TABLE standalone_messages ADD COLUMN image TEXT;
                UPDATE standalone_conversations SET owner = (SELECT node_id FROM node_identity WHERE id = 1);
                """)
            // Other devices learn which chat is open here without waiting for the next save.
            try LocalChatStore.logCurrent(db)
        },
        // NULL until a label is first set, then the text of a JSON array, as the Mac's `task_suggestions.labels` (635). Items the phone
        // already has keep every value; they just have no labels.
        .init(636, "phone: labels on inbox items") { db in
            try db.script("ALTER TABLE standalone_inbox ADD COLUMN labels TEXT;")
        },
        // The photos the user attached on this phone, as base64 text because the database binds no blobs. They are read one message at a
        // time, so listing the chats does not load them.
        .init(637, "phone: photos attached to chat messages") { db in
            try db.script("""
                CREATE TABLE standalone_photos(conversation TEXT NOT NULL, message TEXT NOT NULL, position INTEGER NOT NULL, media_type TEXT NOT NULL,
                                               data TEXT NOT NULL, PRIMARY KEY(message, position)) WITHOUT ROWID;
                CREATE INDEX standalone_photos_by_conversation ON standalone_photos(conversation);
                """)
        },
        // NULL for a line with no tool record, then the text of a `ToolRun` as JSON.
        .init(639, "phone: the tool, asking device and agent, and running device of a tool line") { db in
            try db.script("ALTER TABLE standalone_messages ADD COLUMN run TEXT;")
        },
        // `ref` is the id the change log knows a meeting by, the same on every device (the row's id is the recording's). `recorder` is the
        // node id of the device that recorded it, `transcript` the text of one another device recorded (it has no lines here). Meetings the
        // phone already has are its own, and are logged again, under their new ref, so the log holds the recorder.
        .init(641, "phone: the device that recorded each meeting, its title and the transcript of a synced one") { db in
            try db.script("""
                ALTER TABLE standalone_meetings ADD COLUMN recorder TEXT;
                ALTER TABLE standalone_meetings ADD COLUMN title TEXT;
                ALTER TABLE standalone_meetings ADD COLUMN transcript TEXT;
                ALTER TABLE standalone_meetings ADD COLUMN ref TEXT;
                UPDATE standalone_meetings SET recorder = (SELECT node_id FROM node_identity WHERE id = 1),
                                               ref = 'meeting_' || lower(hex(randomblob(6)));
                CREATE UNIQUE INDEX standalone_meetings_by_ref ON standalone_meetings(ref);
                """)
            try LocalMeetingStore.logAll(db)
        },
        // The dashboards other devices sync: the manifest fields the list shows, and the last view a Mac rendered (`view`, the tree as JSON
        // text, NULL when none fits the 512 KB limit) with when it was rendered. The phone never runs a dashboard's script.
        .init(644, "phone: dashboards synced from other devices, with the last view a Mac rendered") { db in
            try db.script("""
                CREATE TABLE standalone_dashboards(id TEXT PRIMARY KEY, title TEXT NOT NULL, icon TEXT NOT NULL, color TEXT NOT NULL,
                                                   count_flag INTEGER NOT NULL DEFAULT 0, view TEXT, viewed_at TEXT, ordinal INTEGER NOT NULL);
                """)
        },
    ] + SyncPeerStore.summaryMigrations + WordTerms.migrations + [
        // The Mac that runs each dashboard (`host`, a node id), so the phone talks to that Mac and says which one is away.
        .init(647, "phone: the host of each synced dashboard") { db in
            try db.script("ALTER TABLE standalone_dashboards ADD COLUMN host TEXT;")
        },
        .init(649, "phone: the notes typed about a meeting") { db in
            try db.script("ALTER TABLE standalone_meetings ADD COLUMN notes TEXT;")
        },
        // What an inbox item keeps besides its text: the sources (JSON), the link, when it was filed, the origin and when this phone marked
        // it done. They come from the change log, so items already here get them without a new sync: each is applied again from its log.
        // `created` starts from the first change the log has for the item. Nothing existing changes.
        .init(661, "phone: sources, link, created time, origin and done time of inbox items") { db in
            try db.script("""
                ALTER TABLE standalone_inbox ADD COLUMN sources TEXT;
                ALTER TABLE standalone_inbox ADD COLUMN url TEXT;
                ALTER TABLE standalone_inbox ADD COLUMN created REAL;
                ALTER TABLE standalone_inbox ADD COLUMN meeting TEXT;
                ALTER TABLE standalone_inbox ADD COLUMN automation TEXT;
                ALTER TABLE standalone_inbox ADD COLUMN automation_name TEXT;
                ALTER TABLE standalone_inbox ADD COLUMN waiting_on TEXT;
                ALTER TABLE standalone_inbox ADD COLUMN source_ref TEXT;
                ALTER TABLE standalone_inbox ADD COLUMN done_at REAL;
                UPDATE standalone_inbox SET created = (SELECT MIN(at) FROM sync_changes
                                                       WHERE record_type = 'inbox_item' AND record_id = standalone_inbox.id);
                """)
            try backfillInbox(db)
        },
        // The phone no longer keeps voices or a word list. Their rows in the log are sealed under a key the phone dropped, so a push
        // that read them would throw `SyncSeal.Unavailable` on every run. The Mac and the server keep their own.
        .init(665, "phone: the voices and the word list leave the change log") { db in
            try db.script("""
                DELETE FROM sync_changes WHERE record_type IN ('voice', 'word_term');
                DELETE FROM sync_versions WHERE record_type IN ('voice', 'word_term');
                DELETE FROM word_terms;
                """)
        },
    ]

    /// Memory in the Mac's model (`memory_entities` and `memory_claims`), with the ids pages had before as second names, and the
    /// automations other devices sync here. A synced automation keeps the device that runs it in `host`.
    private static let syncedTables = """
        CREATE TABLE standalone_memory_entities(id TEXT PRIMARY KEY, type TEXT NOT NULL, name TEXT NOT NULL, aliases TEXT NOT NULL DEFAULT '',
                                                identifiers TEXT NOT NULL DEFAULT '', mentions INTEGER NOT NULL DEFAULT 0, ref TEXT,
                                                sources TEXT NOT NULL DEFAULT '');
        CREATE TABLE standalone_memory_claims(ref TEXT PRIMARY KEY, entity TEXT NOT NULL, text TEXT NOT NULL, date TEXT NOT NULL DEFAULT '',
                                              sources TEXT NOT NULL DEFAULT '', pinned INTEGER NOT NULL DEFAULT 0, invalid_at REAL,
                                              node_id TEXT, agent_id TEXT);
        CREATE INDEX standalone_memory_claims_by_entity ON standalone_memory_claims(entity, invalid_at);
        CREATE TABLE standalone_memory_ids(legacy TEXT PRIMARY KEY, entity TEXT NOT NULL) WITHOUT ROWID;
        CREATE TABLE standalone_automations(id TEXT PRIMARY KEY, name TEXT NOT NULL, enabled INTEGER NOT NULL, host TEXT, definition TEXT NOT NULL);
        """

    /// Tables with a rowid keep the order rows were added in, as the JSON arrays did. `standalone_imports` names each file imported and when, in
    /// the transaction that imported it. It is a record only: what stops a record being imported twice is the skip of stored ids.
    private static let tables = """
        CREATE TABLE standalone_conversations(id TEXT PRIMARY KEY, updated REAL NOT NULL, saved INTEGER NOT NULL);
        CREATE TABLE standalone_messages(conversation TEXT NOT NULL, position INTEGER NOT NULL, id TEXT NOT NULL, role TEXT NOT NULL,
                                         text TEXT NOT NULL, PRIMARY KEY(conversation, position)) WITHOUT ROWID;
        CREATE TABLE standalone_meetings(id TEXT PRIMARY KEY, started_at REAL NOT NULL, duration REAL NOT NULL, lines TEXT NOT NULL,
                                         speakers TEXT NOT NULL, summary TEXT, summary_error TEXT);
        CREATE TABLE standalone_memory(id TEXT PRIMARY KEY, title TEXT NOT NULL, body TEXT NOT NULL);
        CREATE TABLE standalone_inbox(id TEXT PRIMARY KEY, title TEXT NOT NULL, notes TEXT NOT NULL, due TEXT, done INTEGER NOT NULL);
        CREATE TABLE standalone_imports(file TEXT PRIMARY KEY, at REAL NOT NULL) WITHOUT ROWID;
        """

    package let database: Database
    /// The Macs this phone syncs with (`sync_peers`).
    public let peers: SyncPeerStore

    /// Opens the database in `directory` and imports the JSON files found there. When the file cannot be opened, the phone runs on an
    /// in-memory database for this launch and imports nothing, so the JSON files stay for the next launch.
    /// `importStep` runs inside each file's import transaction; a test throws from it to stop an import half way.
    public convenience init(directory: URL) { self.init(directory: directory, importStep: nil) }

    package init(directory: URL, importStep: ((String) throws -> Void)?) {
        database = Database.open(path: directory.appendingPathComponent(Self.fileName), migrations: Self.migrations).database
        peers = SyncPeerStore(database: database)
        guard database.unavailableReason == nil else { return }
        // SQLite deletes the WAL files when the last connection closes and makes them again at the next open, so each open marks all three.
        for name in [Self.fileName, Self.fileName + "-wal", Self.fileName + "-shm"] {
            excludeFromBackup(directory.appendingPathComponent(name))
        }
        importLegacyFiles(from: directory, step: importStep)
        // A database from before pruning is pruned and shrunk once, off the calling thread.
        database.compactHistoryInBackground { try SyncLog.pruneReplacedDashboards($0, limit: 5000) }
    }

    /// The node id of the job host as this phone knows it: the Mac that recorded itself as host, otherwise the lowest of the Macs it
    /// knows. Nil when it knows no Mac.
    public var jobHostNode: String? { JobHost.hostNode(database, thisNode: nil) }

    /// Why the file could not be opened, when the phone runs on memory only.
    public var unavailableReason: String? { database.unavailableReason }

    /// The phone's node id, made by the first open: `node_` and 16 hex digits, as the Mac's.
    public var nodeID: String? { NodeIdentity.nodeID(in: database) }

    /// Deletes the database of the build before the cache (`standalone.db` and its write-ahead files). Its node id and the changes it had
    /// not sent are gone with it. Does nothing when there is no such file.
    public static func removeLegacyDatabase(in directory: URL) {
        for name in [legacyFileName, legacyFileName + "-wal", legacyFileName + "-shm"] {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// Removes the database, its write-ahead log and the imported JSON files, for "erase standalone data". Open stores keep the file open
    /// until they are released, so call it before a new `StandaloneDatabase` opens.
    public static func removeFiles(in directory: URL) {
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let imported = contents.filter { name in legacyFiles.contains { name.hasPrefix($0 + importedSuffix) } }
        for name in [fileName, fileName + "-wal", fileName + "-shm", legacyFileName, legacyFileName + "-wal", legacyFileName + "-shm"] + imported {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    // MARK: Import

    /// Imports each JSON file in its own transaction, which also records the file in `standalone_imports`, then renames the file. A record
    /// whose id is stored already is skipped, so a file imported by a launch that stopped before the rename, or a file an older build wrote
    /// again, adds only what is new. A file that fails to read or to import stays where it is and is tried again at the next launch. An
    /// earlier `.imported` copy is never replaced: a second one gets the time in its name.
    ///
    /// The `.imported` copies of a file that `standalone_imports` records are deleted at the start of the next launch: by then its records
    /// are in the database, and a copy would keep chats and meetings the user deletes later.
    private func importLegacyFiles(from directory: URL, step: ((String) throws -> Void)?) {
        removeImportedCopies(in: directory)
        for name in Self.legacyFiles {
            let url = directory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do {
                let data = try Data(contentsOf: url)
                try database.write { db in
                    try importFile(name, data: data, db)
                    try step?(name)
                    try db.execute("INSERT OR IGNORE INTO standalone_imports(file, at) VALUES(?, ?)", [name, Date().timeIntervalSince1970])
                }
                var imported = directory.appendingPathComponent(name + Self.importedSuffix)
                if FileManager.default.fileExists(atPath: imported.path) {
                    imported = directory.appendingPathComponent(name + Self.importedSuffix + "-\(Int64(Date().timeIntervalSince1970 * 1000))")
                }
                try FileManager.default.moveItem(at: url, to: imported)
            } catch {
                NSLog("ironpet: \(name) not imported yet, kept for the next launch: \(error.localizedDescription)")
            }
        }
    }

    private func removeImportedCopies(in directory: URL) {
        guard let recorded = try? database.read({ db in
            try db.rows("SELECT file FROM standalone_imports").compactMap { $0[0] as? String }
        }), !recorded.isEmpty else { return }
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in contents where recorded.contains(where: { name.hasPrefix($0 + Self.importedSuffix) }) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    private func importFile(_ name: String, data: Data, _ db: Database.Connection) throws {
        let decoder = JSONDecoder()
        switch name {
        case Self.memoryFile:
            for page in try decoder.decode([LocalMemoryPage].self, from: data) {
                try LocalMemory.importPage(page, db)
            }
        case Self.inboxFile:
            for record in try decoder.decode([LocalInboxRecord].self, from: data) where try !Self.exists(db, "standalone_inbox", record.id) {
                try LocalInboxRemote.insert(record, db)
            }
        case Self.chatsFile:
            for conversation in try decoder.decode([StoredConversation].self, from: data)
                where try !Self.exists(db, "standalone_conversations", conversation.id) {
                try LocalChatStore.write(conversation, db)
            }
            try LocalChatStore.logCurrent(db)
        case Self.meetingsFile:
            for meeting in try decoder.decode([LocalMeeting].self, from: data) where try !Self.exists(db, "standalone_meetings", meeting.id) {
                try LocalMeetingStore.write(meeting, db)
            }
        default: break
        }
    }

    static func exists(_ db: Database.Connection, _ table: String, _ id: String) throws -> Bool {
        try !db.rows("SELECT 1 FROM \(table) WHERE id = ?", [id]).isEmpty
    }

    private func excludeFromBackup(_ url: URL) {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var file = url
        try? file.setResourceValues(values)
    }
}

extension StandaloneDatabase {
    /// Empties the cache of the server: every `standalone_` table, the change log and the record versions (so the next pull starts from an
    /// empty vector) and the peer records. The phone's node id stays. For a phone that pairs with another server.
    public func clearCache() throws {
        try database.write { db in
            let names = try db.rows("SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE 'standalone\\_%' ESCAPE '\\'").compactMap { $0[0] as? String }
            for name in names + ["sync_changes", "sync_versions", "sync_peers"] { try db.execute("DELETE FROM \"\(name)\"") }
        }
    }

    /// Every change the phone logged, in order. For tests and for the peer sync of step 2.
    public func changes() throws -> [Change] { try database.read { try SyncLog.changes($0) } }
}
