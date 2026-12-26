import Foundation

/// Runs a closure after a delay. Tests replace it with a clock they advance by hand.
@MainActor
package protocol JobClock {
    /// Schedules `fire` once. The returned closure cancels it.
    func schedule(after delay: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> () -> Void
}

/// Timers on the main run loop, with a tolerance so the system can merge wakeups.
package struct TimerClock: JobClock {
    package init() {}

    @MainActor package func schedule(after delay: TimeInterval, _ fire: @escaping @MainActor () -> Void) -> () -> Void {
        let timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { _ in
            MainActor.assumeIsolated { fire() }
        }
        timer.tolerance = min(delay * 0.1, 5)
        return { timer.invalidate() }
    }
}

/// A repeating job whose interval is `base * PowerState.multiplier`. It reads the multiplier each time it schedules,
/// and schedules again at once when the power state changes, so a switch to battery or back applies without a restart.
/// `stretches: false` keeps `base` whatever the power state is, for work the user waits on.
@MainActor
package final class RepeatingJob {
    package let base: TimeInterval
    private let stretches: Bool
    private let power: PowerState
    private let clock: JobClock
    private let action: @MainActor () -> Void
    private var cancel: (() -> Void)?
    private var token: ChangeToken?

    package init(every base: TimeInterval, stretches: Bool = true, power: PowerState? = nil,
                 clock: JobClock? = nil, action: @escaping @MainActor () -> Void) {
        self.base = base
        self.stretches = stretches
        self.power = power ?? .shared
        self.clock = clock ?? TimerClock()
        self.action = action
    }

    deinit { cancel?() }

    package var isRunning: Bool { cancel != nil }

    /// The delay the next fire uses.
    package var interval: TimeInterval { stretches ? base * power.multiplier : base }

    package func start() {
        guard !isRunning else { return }
        if stretches {
            // `PowerState` sends after its source changed, so the multiplier read here is the new one.
            token = power.changes.observe { [weak self] in self?.reschedule() }
        }
        schedule()
    }

    package func stop() {
        cancel?()
        cancel = nil
        token = nil
    }

    /// Schedules again with the current interval. Tests call it directly.
    package func reschedule() {
        guard isRunning else { return }
        schedule()
    }

    private func schedule() {
        cancel?()
        cancel = clock.schedule(after: interval) { [weak self] in
            guard let self else { return }
            self.action()
            if self.isRunning { self.schedule() }
        }
    }
}
