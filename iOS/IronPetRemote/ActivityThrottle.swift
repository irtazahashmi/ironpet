import Foundation

/// Runs `action` after `delay` seconds on the main actor. Tests replace it with one they run by hand.
typealias ActivitySchedule = (TimeInterval, @escaping @MainActor () -> Void) -> Void

/// The real `ActivitySchedule`.
nonisolated func sleepThenRun(_ delay: TimeInterval, _ action: @escaping @MainActor () -> Void) {
    Task { @MainActor in
        try? await Task.sleep(for: .seconds(delay))
        action()
    }
}

/// Live Activity content that carries a loudness step next to its state. Shared with the widget extension through the content types.
protocol LevelledContent: Equatable {
    var level: Int { get set }
}

/// Keeps Live Activity updates inside the system's update budget. A change of state goes out at once. A change of the level alone goes
/// out at most once per `interval`, and the last level of a burst goes out when the interval ends, so the meter never stays stale.
/// Voice mode and the meeting recording use one throttle each, so the rule is the same.
@MainActor
final class ActivityThrottle<Content: LevelledContent> {
    /// About one level update per second fits the ActivityKit budget.
    nonisolated static var defaultInterval: TimeInterval { 1 }

    private let interval: TimeInterval
    private let now: () -> Date
    private let schedule: ActivitySchedule
    private let send: (Content) -> Void
    private var sent: Content?
    private var sentAt = Date.distantPast
    private var pending: Content?
    private var scheduled = false

    init(interval: TimeInterval = ActivityThrottle.defaultInterval, now: @escaping () -> Date = Date.init,
         schedule: @escaping ActivitySchedule = sleepThenRun, send: @escaping (Content) -> Void) {
        self.interval = interval
        self.now = now
        self.schedule = schedule
        self.send = send
    }

    /// Takes the newest content. It sends it now, or holds it until the interval ends.
    func submit(_ content: Content) {
        guard let previous = sent else { return emit(content) }
        if content == previous { pending = nil; return }
        var sameState = content
        sameState.level = previous.level
        if sameState != previous { return emit(content) }
        let elapsed = now().timeIntervalSince(sentAt)
        if elapsed >= interval { return emit(content) }
        pending = content
        wake(after: interval - elapsed)
    }

    /// Forgets what was sent and what waits. `shown` is the content the activity already has, so it is not sent again.
    func reset(shown: Content? = nil) {
        sent = shown
        sentAt = now()
        pending = nil
    }

    private func wake(after delay: TimeInterval) {
        guard !scheduled else { return }
        scheduled = true
        schedule(delay) { [weak self] in self?.fire() }
    }

    private func fire() {
        scheduled = false
        guard let content = pending else { return }
        let elapsed = now().timeIntervalSince(sentAt)
        if elapsed < interval { return wake(after: interval - elapsed) }
        pending = nil
        if content != sent { emit(content) }
    }

    private func emit(_ content: Content) {
        pending = nil
        sent = content
        sentAt = now()
        send(content)
    }
}
