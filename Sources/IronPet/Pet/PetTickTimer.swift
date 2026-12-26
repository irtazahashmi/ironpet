import AppKit

/// A one-shot timer that runs `fire`, then sleeps for the delay `fire` returns. `kick()` runs it again at once.
@MainActor
final class PetTickTimer {
    private var timer: Timer?
    private let fire: () -> TimeInterval
    private var firing = false
    private var kickedWhileFiring = false

    init(fire: @escaping () -> TimeInterval) { self.fire = fire }

    func start() { schedule(after: 0) }

    /// Something changed that the next tick must show: run it on the next turn of the run loop.
    func kick() {
        // A kick during `fire` (a mood change inside the tick) must not be overwritten by the delay `fire` returns.
        if firing { kickedWhileFiring = true } else { schedule(after: 0) }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func schedule(after delay: TimeInterval) {
        timer?.invalidate()
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.firing = true
                self.kickedWhileFiring = false
                let delay = self.fire()
                self.firing = false
                self.schedule(after: self.kickedWhileFiring ? 0 : delay)
            }
        }
        // Lets the system merge this wakeup with others; a frame that comes 5 ms late is not visible.
        timer.tolerance = min(0.01, delay / 5)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
}
