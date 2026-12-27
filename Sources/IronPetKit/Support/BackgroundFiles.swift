import Foundation

/// Atomic file writes off the calling thread, on one serial queue. Writes to one URL are coalesced: only the newest pending payload is
/// written, so an older payload never lands after a newer one. A `read` waits for the pending write to its URL first.
///
/// Closures and payloads must not capture main-actor objects.
public final class BackgroundFiles: @unchecked Sendable {
    public static let shared = BackgroundFiles()

    private let queue = DispatchQueue(label: "ironpet.background.files")
    private let readQueue = DispatchQueue(label: "ironpet.background.files.read", attributes: .concurrent)
    private let lock = NSLock()
    /// The newest payload not yet written, per path. Guarded by `lock`.
    private var pending: [String: Data] = [:]

    public init() { BackgroundIO.register(self) }

    /// Queues `data` for `url` and returns at once. `onError` runs on the writer queue.
    public func write(_ data: Data, to url: URL, onError: (@Sendable (Error) -> Void)? = nil) {
        let key = url.standardizedFileURL.path
        lock.lock(); pending[key] = data; lock.unlock()
        queue.async { [self] in
            lock.lock(); let latest = pending.removeValue(forKey: key); lock.unlock()
            // An earlier job for this URL already wrote the newest payload.
            guard let latest else { return }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try latest.write(to: url, options: .atomic)
            } catch {
                if let onError { onError(error) } else { NSLog("ironpet: could not write \(url.path): \(error.localizedDescription)") }
            }
        }
    }

    /// Runs `job` on the writer queue, after every write and job queued before it, so a store can order several file changes with the
    /// log entries they cause. `job` must not capture main-actor objects and must not call `waitForPendingWrites` on this writer.
    public func run(_ job: @escaping @Sendable () -> Void) { queue.async(execute: job) }

    /// The file's contents after every write queued before this call, or nil when it does not exist or cannot be read.
    public func read(_ url: URL) async -> Data? {
        await withCheckedContinuation { continuation in
            queue.async { [readQueue] in
                readQueue.async { continuation.resume(returning: try? Data(contentsOf: url)) }
            }
        }
    }

    /// Returns when every write queued before this call is on disk. Not for the writer queue itself.
    public func waitForPendingWrites() { queue.sync {} }

    public func pendingWritesFinished() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { continuation.resume() }
        }
    }
}
