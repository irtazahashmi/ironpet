import Foundation
import IronPetKit
import UIKit

/// Keeps the app alive while queued database and file writes finish after the scene goes to the background. `begin` starts a background
/// task and returns its identifier; the closure it gets runs when the system is about to end the task. `end` ends the task.
final class BackgroundFlush {
    typealias Begin = (_ expiration: @escaping @Sendable () -> Void) -> Int
    typealias End = (Int) -> Void

    private let begin: Begin
    private let end: End
    private let wait: @Sendable () async -> Void
    private let lock = NSLock()
    private var ended = Set<Int>()

    /// `wait` is `BackgroundIO.waitForAll` in the app, and a fake in tests.
    init(begin: @escaping Begin, end: @escaping End, wait: @escaping @Sendable () async -> Void = { await BackgroundIO.waitForAll() }) {
        self.begin = begin
        self.end = end
        self.wait = wait
    }

    /// Starts the task, waits for the writes off the main thread, then ends the task. The expiration handler ends it too.
    @discardableResult
    func flush() -> Task<Void, Never> {
        // The identifier exists only after `begin` returns, so a handler that runs early reads it through the lock.
        let box = IdentifierBox()
        let identifier = begin { [weak self, box] in self?.finish(box.value) }
        box.value = identifier
        return Task.detached(priority: .userInitiated) { [self, wait] in
            await wait()
            finish(identifier)
        }
    }

    private func finish(_ identifier: Int?) {
        guard let identifier else { return }
        lock.lock()
        let first = ended.insert(identifier).inserted
        lock.unlock()
        if first { end(identifier) }
    }

    /// The one the app uses: a UIKit background task.
    @MainActor static let application = BackgroundFlush(
        begin: { expiration in UIApplication.shared.beginBackgroundTask(withName: "ironpet.flush", expirationHandler: expiration).rawValue },
        end: { identifier in DispatchQueue.main.async { UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: identifier)) } })

    private final class IdentifierBox: @unchecked Sendable { var value: Int? }
}
