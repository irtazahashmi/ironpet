import Foundation

/// Every database and file writer that queues work in the background, so a quit or a suspension can wait for all of them.
/// `Database` and `BackgroundFiles` register themselves when they are created and are held weakly.
public enum BackgroundIO {
    private final class WeakBox<T: AnyObject> { weak var value: T?; init(_ value: T) { self.value = value } }

    private static let lock = NSLock()
    private static var databases: [WeakBox<Database>] = []
    private static var files: [WeakBox<BackgroundFiles>] = []

    static func register(_ database: Database) {
        lock.lock(); defer { lock.unlock() }
        databases.removeAll { $0.value == nil }
        databases.append(WeakBox(database))
    }

    static func register(_ writer: BackgroundFiles) {
        lock.lock(); defer { lock.unlock() }
        files.removeAll { $0.value == nil }
        files.append(WeakBox(writer))
    }

    private static func live() -> (databases: [Database], files: [BackgroundFiles]) {
        lock.lock(); defer { lock.unlock() }
        return (databases.compactMap(\.value), files.compactMap(\.value))
    }

    /// Returns when every database write and file write queued before this call is on disk. The Mac calls it last in
    /// `applicationWillTerminate`. Never call it on a database's write queue.
    public static func waitForAll() {
        let (databases, files) = live()
        // A file job can queue a database write (a store's file change and its log entry), so the files go first.
        for writer in files { writer.waitForPendingWrites() }
        for database in databases { database.waitForPendingWrites() }
    }

    /// The same wait without blocking the caller. The iPhone awaits it inside a background task.
    public static func waitForAll() async {
        let (databases, files) = live()
        for writer in files { await writer.pendingWritesFinished() }
        for database in databases { await database.pendingWritesFinished() }
    }
}
