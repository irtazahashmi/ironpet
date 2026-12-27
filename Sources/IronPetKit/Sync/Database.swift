import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// ironpet's common app database, `~/.ironpet/ironpet.db`, on the system SQLite in WAL mode. It is opened once and shared.
/// This layer knows nothing about the features that use it: each feature contributes ordered `Migration`s that create its own
/// prefixed tables, and runs its own queries through `read` and `write`.
///
/// All writes go through one serial queue, each in its own transaction. Each read in flight uses its own read-only connection,
/// taken from a small pool, so a read does not wait for a write (WAL lets readers and the writer work at once) and sees every
/// write that returned before it started, even while another read holds an older snapshot. An in-memory database has one
/// connection, and reads share the write queue.
package final class Database {
    /// A column value: `Int64`, `Double`, `String` or nil.
    package typealias Value = Any?

    package struct Failure: Error, LocalizedError, Equatable {
        package init(message: String) {
            self.message = message
        }

        package let message: String
        package var errorDescription: String? { message }
    }

    /// One step of the schema. `version` numbers all migrations of the app in order, with no gaps in meaning but gaps allowed in
    /// number, so features can leave room. The runner applies the ones above `PRAGMA user_version`, each in its own
    /// transaction, and stores the new version in the same transaction.
    package struct Migration {
        package let version: Int
        package let name: String
        package let apply: (Connection) throws -> Void

        package init(_ version: Int, _ name: String, apply: @escaping (Connection) throws -> Void) {
            self.version = version
            self.name = name
            self.apply = apply
        }

        /// A migration that is a script of SQL statements.
        package init(_ version: Int, _ name: String, sql: String) {
            self.init(version, name) { try $0.script(sql) }
        }
    }

    /// One SQLite connection. Only used inside `read` and `write` closures.
    package final class Connection {
        fileprivate var handle: OpaquePointer?
        /// The voice sync of the database this connection belongs to. It holds the key that seals voiceprints in the change log.
        package var voices: SyncVoices?

        /// `uri` opens `path` as an SQLite URI (`file:...?immutable=1`).
        fileprivate init(path: String, readOnly: Bool, uri: Bool = false) throws {
            let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) | SQLITE_OPEN_FULLMUTEX | (uri ? SQLITE_OPEN_URI : 0)
            guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK else {
                let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "out of memory"
                sqlite3_close(handle)
                throw Failure(message: "cannot open \(path): \(message)")
            }
            sqlite3_busy_timeout(handle, 3000)
        }

        deinit { sqlite3_close(handle) }

        private var message: String { String(cString: sqlite3_errmsg(handle)) }

        /// Runs several statements without parameters.
        package func script(_ sql: String) throws {
            guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw Failure(message: message) }
        }

        /// Runs one statement with `?` parameters.
        package func execute(_ sql: String, _ args: [Value] = []) throws {
            _ = try rows(sql, args)
        }

        /// Runs one statement and returns its rows.
        @discardableResult
        package func rows(_ sql: String, _ args: [Value] = []) throws -> [[Value]] {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw Failure(message: "\(message) in \(sql)") }
            defer { sqlite3_finalize(statement) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for (index, value) in args.enumerated() {
                let position = Int32(index + 1)
                switch value {
                case let v as String: sqlite3_bind_text(statement, position, v, -1, transient)
                case let v as Int64: sqlite3_bind_int64(statement, position, v)
                case let v as Int: sqlite3_bind_int64(statement, position, Int64(v))
                case let v as Double: sqlite3_bind_double(statement, position, v)
                default: sqlite3_bind_null(statement, position)
                }
            }
            var result: [[Value]] = []
            while true {
                let code = sqlite3_step(statement)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw Failure(message: "\(message) in \(sql)") }
                result.append((0..<sqlite3_column_count(statement)).map { column -> Value in
                    switch sqlite3_column_type(statement, column) {
                    case SQLITE_INTEGER: return sqlite3_column_int64(statement, column)
                    case SQLITE_FLOAT: return sqlite3_column_double(statement, column)
                    case SQLITE_TEXT: return String(cString: sqlite3_column_text(statement, column))
                    default: return nil
                    }
                })
            }
            return result
        }
    }

    /// `nil` for an in-memory database.
    package let path: URL?
    /// Set when this is the in-memory stand-in for a file that could not be opened. Nothing in it reaches the disk.
    package private(set) var unavailableReason: String?
    /// The file that could not be opened, when `unavailableReason` is set.
    package private(set) var unavailablePath: URL?
    private let writer: Connection
    private let writeQueue = DispatchQueue(label: "ironpet.database.write")
    /// Guards `idleReaders`, and the `voices` copied to them.
    private let readLock = NSLock()
    /// Read-only connections not in use. Empty for an in-memory database.
    private var idleReaders: [Connection] = []
    /// How many idle read connections are kept. A read that finds none open a new one, and one returned beyond this is closed.
    private static let idleReaderLimit = 4
    /// Set on the write queue, so DEBUG builds can catch a wait that would deadlock.
    private static let onWriteQueue = DispatchSpecificKey<Bool>()
    /// Called after each committed write, on the write queue. Read and changed only on that queue.
    private var commitObservers: [@Sendable () -> Void] = []

    /// Opens (creating it if needed), switches to WAL and applies the migrations that are due.
    /// Throws, leaving the file as it was before the failing migration, when one fails or the file is from a newer ironpet.
    package init(path: URL?, migrations: [Migration]) throws {
        self.path = path
        if let path { try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true) }
        writer = try Connection(path: path?.path ?? ":memory:", readOnly: false)
        // Check the version before switching to WAL, because that switch rewrites the header of a file that is not in WAL mode.
        try Self.refuseNewer(writer, migrations)
        if path != nil {
            // A new file gets incremental auto-vacuum, so free pages can go back to the file system. It only takes effect before the
            // first table exists; an older file gets it once, from `compactHistory`.
            if try writer.rows("SELECT 1 FROM sqlite_master LIMIT 1").isEmpty { try writer.script("PRAGMA auto_vacuum = INCREMENTAL;") }
            try writer.script("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA secure_delete = ON;")
        }
        try Self.migrate(writer, migrations)
        if let path { idleReaders = [try Connection(path: path.path, readOnly: true)] }
        writeQueue.setSpecific(key: Self.onWriteQueue, value: true)
        BackgroundIO.register(self)
    }

    /// Opens the database. When it cannot be opened or migrated, logs why and uses an in-memory one, so the app still runs.
    package static func open(path: URL?, migrations: [Migration]) -> (database: Database, error: String?) {
        do { return (try Database(path: path, migrations: migrations), nil) } catch {
            NSLog("ironpet: database \(path?.path ?? ":memory:") unavailable, using memory only: \(error.localizedDescription)")
            // An in-memory database with the same migrations cannot fail the way a damaged file can.
            let fallback = try! Database(path: nil, migrations: migrations)
            fallback.unavailableReason = error.localizedDescription
            fallback.unavailablePath = path
            return (fallback, error.localizedDescription)
        }
    }

    /// Runs `body` on a read-only connection to the file at `path`, without migrating it and without creating it. Nil when the file
    /// does not exist or cannot be opened. Pairing reads the phone's node id this way, so pairing stores nothing.
    ///
    /// A plain read-only open of a WAL database creates its `-shm` file when it is missing. So when the write-ahead log and its index
    /// are both there (the app was stopped without closing the database) it opens read-only and reads the log too; otherwise every
    /// change is in the main file and it opens `immutable`, which touches no other file.
    package static func peek<T>(path: URL, _ body: (Connection) throws -> T) -> T? {
        let files = FileManager.default
        guard files.fileExists(atPath: path.path) else { return nil }
        let wal = (try? files.attributesOfItem(atPath: path.path + "-wal")[.size] as? Int) ?? 0
        let connection: Connection?
        if wal > 0 {
            guard files.fileExists(atPath: path.path + "-shm") else { return nil }
            connection = try? Connection(path: path.path, readOnly: true)
        } else {
            connection = try? Connection(path: URL(fileURLWithPath: path.path).absoluteString + "?immutable=1", readOnly: true, uri: true)
        }
        guard let connection else { return nil }
        return try? body(connection)
    }

    /// The voice sync that seals and applies voiceprints for this database. Set once at launch, before any change is applied.
    package private(set) var voices: SyncVoices? {
        didSet {
            writer.voices = voices
            readLock.lock()
            for reader in idleReaders { reader.voices = voices }
            readLock.unlock()
        }
    }

    package func attach(voices: SyncVoices) { self.voices = voices }

    /// The version the schema is at.
    package var schemaVersion: Int { (try? read { Self.version($0) }) ?? 0 }

    /// Folds the write-ahead log into the database file and empties it, so text deleted earlier is no longer in the log. Best effort: it
    /// does nothing while a reader holds the log, and an in-memory database has none.
    package func checkpoint() {
        guard path != nil else { return }
        let probe = MainThreadIOProbe.begin(.write)
        defer { probe?.end() }
        writeQueue.sync { try? writer.script("PRAGMA wal_checkpoint(TRUNCATE);") }
    }

    /// Rebuilds the file with `VACUUM` and sets its auto-vacuum mode (2 is incremental, 0 is none), so free pages are returned.
    /// `VACUUM` cannot run in a transaction.
    package func vacuumIncremental(autoVacuum: Int64 = Database.incrementalAutoVacuum) throws {
        let probe = MainThreadIOProbe.begin(.write)
        defer { probe?.end() }
        return try writeQueue.sync {
            try writer.script("PRAGMA auto_vacuum = \(autoVacuum);")
            try writer.script("VACUUM;")
        }
    }

    /// Runs `body` on the write queue inside one transaction. A throw rolls the transaction back and rethrows.
    @discardableResult
    package func write<T>(_ body: (Connection) throws -> T) throws -> T {
        let probe = MainThreadIOProbe.begin(.write)
        defer { probe?.end() }
        return try writeQueue.sync { try transaction(body) }
    }

    /// One transaction on the write queue. Call it only from there.
    private func transaction<T>(_ body: (Connection) throws -> T) throws -> T {
        try writer.script("BEGIN IMMEDIATE")
        do {
            let value = try body(writer)
            try writer.script("COMMIT")
            for observer in commitObservers { observer() }
            return value
        } catch {
            try? writer.script("ROLLBACK")
            throw error
        }
    }

    // MARK: Background access

    // Order guarantee: every write of this database, sync or not, runs on `writeQueue`, which is serial. So writes commit in the order
    // the calls were made, and a background read that started after an `enqueueWrite` call sees that write.
    //
    // The closures of these functions run off the calling thread. They must not capture a main-actor object: capture values and
    // thread-safe references (a `Database`, a `MemoryIndex`) instead.

    /// Runs `body` as one transaction on the write queue and returns its result. The caller suspends instead of blocking, so it is safe on
    /// the main thread. It runs after every write enqueued before this call, and before every write enqueued after it.
    package func writeInBackground<T>(_ body: @escaping @Sendable (Connection) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            writeQueue.async { [self] in
                continuation.resume(with: Result { try transaction(body) })
            }
        }
    }

    /// Queues `body` as one transaction on the write queue and returns at once. It commits in call order with every other write of this
    /// database. A throw rolls the transaction back and calls `onError` on the write queue, and later writes still run. `onError` must
    /// return quickly. Without it the error is logged. `onCommit` runs on the write queue after the commit succeeded, and never after
    /// `onError`.
    package func enqueueWrite(_ body: @escaping @Sendable (Connection) throws -> Void, onError: (@Sendable (Error) -> Void)? = nil,
                              onCommit: (@Sendable () -> Void)? = nil) {
        writeQueue.async { [self] in
            do { try transaction(body); onCommit?() } catch {
                if let onError { onError(error) } else { NSLog("ironpet: a queued database write failed: \(error.localizedDescription)") }
            }
        }
    }

    /// Runs `body` on a read connection after every write enqueued before this call has committed, so a store sees its own earlier
    /// writes. The caller suspends instead of blocking. An in-memory database has no read connection, so it reads on the write queue.
    package func readInBackground<T>(_ body: @escaping @Sendable (Connection) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            writeQueue.async { [self] in
                guard path != nil else {
                    continuation.resume(with: Result { try body(writer) })
                    return
                }
                // Every write enqueued before this call has committed by now, and `read` sees every write that returned before it started.
                DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try self.read(body) }) }
            }
        }
    }

    /// Returns when every write enqueued before this call has finished. For a quit and for tests. Never call it on the write queue, nor
    /// from a commit observer: it would wait for itself.
    package func waitForPendingWrites() {
        #if DEBUG
        assert(DispatchQueue.getSpecific(key: Self.onWriteQueue) == nil, "waitForPendingWrites called on the write queue")
        #endif
        writeQueue.sync {}
    }

    /// The same wait without blocking the caller.
    package func pendingWritesFinished() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writeQueue.async { continuation.resume() }
        }
    }

    /// Calls `observer` after every write that commits, on the write queue, so it must return at once and must not write. The standalone
    /// phone's sync loop uses it to learn of a local change.
    package func observeCommits(_ observer: @escaping @Sendable () -> Void) {
        writeQueue.sync { commitObservers.append(observer) }
    }

    /// Runs `body` on the calling thread with a read-only connection of its own, so it sees every write that returned before it
    /// started. Several reads can run at once, and in a file database a read can run another read.
    package func read<T>(_ body: (Connection) throws -> T) throws -> T {
        let probe = MainThreadIOProbe.begin(.read)
        defer { probe?.end() }
        guard let path else { return try writeQueue.sync { try body(writer) } }
        readLock.lock()
        let idle = idleReaders.popLast()
        let current = voices
        readLock.unlock()
        let reader = try idle ?? Connection(path: path.path, readOnly: true)
        reader.voices = current
        defer {
            // A body that began a transaction and returned or threw would otherwise pin its snapshot for the next read.
            // When the rollback fails, the connection is closed instead of pooled.
            var reusable = true
            if sqlite3_get_autocommit(reader.handle) == 0 {
                do { try reader.script("ROLLBACK") } catch { reusable = false }
            }
            readLock.lock()
            if reusable, idleReaders.count < Self.idleReaderLimit { idleReaders.append(reader) }
            readLock.unlock()
        }
        return try body(reader)
    }

    // MARK: Migrations

    private static func version(_ connection: Connection) -> Int {
        ((try? connection.rows("PRAGMA user_version"))?.first?.first as? Int64).map(Int.init) ?? 0
    }

    private static func refuseNewer(_ connection: Connection, _ migrations: [Migration]) throws {
        let current = version(connection)
        if let latest = migrations.map(\.version).max(), current > latest {
            throw Failure(message: "the database is at version \(current), newer than this ironpet knows (\(latest)). "
                + "A newer ironpet build created it. Install that build or a newer one again; your data is untouched.")
        }
    }

    private static func migrate(_ connection: Connection, _ migrations: [Migration]) throws {
        let ordered = migrations.sorted { $0.version < $1.version }
        for (a, b) in zip(ordered, ordered.dropFirst()) where a.version == b.version {
            throw Failure(message: "two migrations have version \(a.version): \(a.name) and \(b.name)")
        }
        try refuseNewer(connection, migrations)
        let current = version(connection)
        for migration in ordered where migration.version > current {
            try connection.script("BEGIN IMMEDIATE")
            do {
                try migration.apply(connection)
                try connection.script("PRAGMA user_version = \(migration.version)")
                try connection.script("COMMIT")
            } catch {
                try? connection.script("ROLLBACK")
                throw Failure(message: "migration \(migration.version) (\(migration.name)) failed: \(error.localizedDescription)")
            }
        }
    }
}
