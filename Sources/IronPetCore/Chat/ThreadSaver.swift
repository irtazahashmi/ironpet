import Foundation

/// Writes chat threads in the background. A long thread takes tens of milliseconds to encode, so the chat hands its
/// snapshot here instead of writing on the main actor.
///
/// Saves of one thread coalesce: the first one arms a timer, later ones replace the snapshot, and one write follows
/// when the timer fires. All writes run on one serial queue and each takes the newest snapshot of its thread, so an
/// older snapshot never overwrites a newer one.
package final class ThreadSaver: @unchecked Sendable {
    /// The saver every chat uses, so a reader can flush the writes of all of them.
    package static let shared = ThreadSaver()

    private let delay: TimeInterval
    private let write: @Sendable (ChatThread) -> Void
    private let queue = DispatchQueue(label: "ironpet.thread-saver", qos: .utility)
    private let lock = NSLock()
    private var pending: [String: ChatThread] = [:]
    private var timerArmed = false

    /// `write` is a parameter so tests can count and time the writes.
    package init(delay: TimeInterval = 1, write: @escaping @Sendable (ChatThread) -> Void = { ThreadStore.save($0) }) {
        self.delay = delay
        self.write = write
    }

    /// Writes `thread` within `delay` seconds, or at the next `flush`. A save made before then replaces it.
    package func schedule(_ thread: ChatThread) {
        lock.lock()
        pending[thread.id] = thread
        let arm = !timerArmed
        timerArmed = true
        lock.unlock()
        if arm { queue.asyncAfter(deadline: .now() + delay) { [self] in drain() } }
    }

    /// Writes `thread` as soon as the queue is free, without blocking the caller.
    package func scheduleNow(_ thread: ChatThread) {
        lock.lock()
        pending[thread.id] = thread
        lock.unlock()
        queue.async { [self] in drain() }
    }

    /// Writes every pending thread and returns when the files are on disk. For quitting, and before reading a file back.
    package func flush() {
        queue.sync { drain() }
    }

    /// Writes every pending thread, then runs `body` on the saver's queue so no write overlaps it. For changing the folder the
    /// writes go to. Never call it from the saver's queue.
    package func flush(then body: () -> Void) {
        queue.sync {
            drain()
            body()
        }
    }

    /// Writes the pending save of one thread, if there is one, and returns when it is on disk. Other threads keep waiting.
    package func flush(id: String) {
        queue.sync { drain(only: id) }
    }

    private func drain(only id: String? = nil) {
        lock.lock()
        var threads = pending
        if let id {
            threads = pending[id].map { [id: $0] } ?? [:]
            pending[id] = nil
        } else {
            pending = [:]
            timerArmed = false
        }
        lock.unlock()
        for thread in threads.values { write(thread) }
    }
}
