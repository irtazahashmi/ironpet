import Foundation

/// Retries a microphone restart with a growing delay. After an audio configuration change the hardware is often not ready
/// for the first start, and a Bluetooth headset can need a few seconds to finish switching profile. One run is a cycle:
/// the first attempt happens at once, the next ones after 0.25 s, 0.5 s, 1 s and 2 s, then every 4 s until about 30 s have
/// passed since the cycle began. Starting a new run, or calling `cancel()`, drops the cycle that is running.
package final class RestartRetry: @unchecked Sendable { // `lock` guards `generation` and `cancelTimer`; the rest is immutable
    package static let delays: [TimeInterval] = [0.25, 0.5, 1, 2]
    package static let steadyDelay: TimeInterval = 4
    package static let window: TimeInterval = 30

    private let clock: CaptureClock
    private let lock = NSLock()
    private var generation = 0
    private var cancelTimer: (() -> Void)?

    package init(clock: CaptureClock) {
        self.clock = clock
    }

    /// `attempt` throws when the microphone did not start. `onFailure` sees every failed attempt with its number, starting at 1.
    /// Exactly one of `onSuccess` and `onGiveUp` ends a cycle that is not cancelled or replaced.
    package func run(attempt: @escaping @Sendable () throws -> Void,
             onFailure: @escaping @Sendable (Error, Int) -> Void,
             onSuccess: @escaping @Sendable (Int) -> Void,
             onGiveUp: @escaping @Sendable (Error) -> Void) {
        lock.lock()
        generation += 1
        let current = generation
        cancelTimer?()
        cancelTimer = nil
        lock.unlock()
        step(current, number: 1, started: clock.now, attempt, onFailure, onSuccess, onGiveUp)
    }

    package func cancel() {
        lock.lock()
        generation += 1
        cancelTimer?()
        cancelTimer = nil
        lock.unlock()
    }

    private func isCurrent(_ id: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == id
    }

    private func step(_ id: Int, number: Int, started: TimeInterval,
                      _ attempt: @escaping @Sendable () throws -> Void,
                      _ onFailure: @escaping @Sendable (Error, Int) -> Void,
                      _ onSuccess: @escaping @Sendable (Int) -> Void,
                      _ onGiveUp: @escaping @Sendable (Error) -> Void) {
        guard isCurrent(id) else { return }
        do {
            try attempt()
            if isCurrent(id) { onSuccess(number) }
        } catch {
            guard isCurrent(id) else { return }
            onFailure(error, number)
            let delay = number <= Self.delays.count ? Self.delays[number - 1] : Self.steadyDelay
            guard clock.now + delay - started <= Self.window else { return onGiveUp(error) }
            lock.lock()
            if generation == id {
                cancelTimer = clock.after(delay) { [weak self] in
                    self?.step(id, number: number + 1, started: started, attempt, onFailure, onSuccess, onGiveUp)
                }
            }
            lock.unlock()
        }
    }
}
