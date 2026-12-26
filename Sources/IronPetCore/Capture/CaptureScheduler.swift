import Foundation

/// Decides when a capture is due. It is event-driven: a signal sets a short settle time, and the capture runs
/// when that time passes with nothing newer. Typing and scrolling push the time back, so a burst of keys makes one capture, taken after
/// the pause. Nothing here reads a clock: the caller passes `now`, so a test drives it with its own.
package struct CaptureScheduler {
    package struct Timing: Equatable {
        package init(
            appSwitch: Double = 0.3,
            windowFocus: Double = 0.3,
            typingPause: Double = 0.5,
            scrollStop: Double = 0.4,
            click: Double = 0.2,
            idle: Double = 10.0,
            maxIdle: Double = 300.0,
            minGap: Double = 0.2
        ) {
            self.appSwitch = appSwitch
            self.windowFocus = windowFocus
            self.typingPause = typingPause
            self.scrollStop = scrollStop
            self.click = click
            self.idle = idle
            self.maxIdle = maxIdle
            self.minGap = minGap
        }

        /// Seconds to wait after the signal for the window to settle.
        package var appSwitch = 0.3
        package var windowFocus = 0.3
        package var typingPause = 0.5
        package var scrollStop = 0.4
        package var click = 0.2
        /// With nothing else going on, a capture is taken this often.
        package var idle = 10.0
        /// The idle gap doubles after each idle capture that found nothing new, up to this.
        package var maxIdle = 300.0
        /// Two captures are never closer than this.
        package var minGap = 0.2
    }

    package let timing: Timing
    private var due: (at: TimeInterval, trigger: CaptureTrigger)?
    private var lastCapture: TimeInterval?
    /// The first time the scheduler saw, so the idle capture counts from the start when nothing has been captured yet.
    private var anchor: TimeInterval?
    /// Idle captures in a row that found nothing new since the last signal or stored capture. Each one doubles the idle gap.
    private var unchangedIdle = 0
    private var lastTrigger: CaptureTrigger?
    /// Multiplies the idle gap and its cap: 1 on AC, 2 on battery, 4 in Low Power Mode (`PowerState.multiplier`).
    package var multiplier: Double = 1

    /// The seconds between the last capture and the next idle one: 10 s, doubled for each unchanged idle capture, never above the cap.
    package var idleGap: Double {
        let scale = max(1, multiplier)
        return min(timing.idle * scale * pow(2, Double(unchangedIdle)), timing.maxIdle * scale)
    }

    package init(timing: Timing = Timing()) { self.timing = timing }

    /// Records a signal. A key or a scroll replaces a pending capture of the same kind with a later one. Any other signal keeps the
    /// earlier of the two, so a click during typing does not postpone the capture the typing already earned.
    package mutating func signal(_ signal: CaptureSignal, at now: TimeInterval) {
        let (delay, trigger): (TimeInterval, CaptureTrigger)
        switch signal {
        case .appSwitch: (delay, trigger) = (timing.appSwitch, .appSwitch)
        case .windowFocus: (delay, trigger) = (timing.windowFocus, .windowFocus)
        case .key: (delay, trigger) = (timing.typingPause, .typingPause)
        case .scroll: (delay, trigger) = (timing.scrollStop, .scrollStop)
        case .click: (delay, trigger) = (timing.click, .click)
        }
        let candidate = (at: now + delay, trigger: trigger)
        if anchor == nil { anchor = now }
        unchangedIdle = 0
        guard let pending = due else { due = candidate; return }
        if pending.trigger == trigger { due = candidate; return }
        // Typing and scrolling keep their own timer running; the other kinds are one-off events that make the capture sooner.
        if candidate.at < pending.at { due = candidate }
    }

    /// When the next capture is due, for arming a timer: a pending signal's time or the idle time, whichever is first.
    package func nextDue(now: TimeInterval) -> TimeInterval {
        let idleAt = (lastCapture ?? anchor ?? now) + idleGap
        var at = due?.at ?? idleAt
        if let lastCapture { at = max(at, lastCapture + timing.minGap) }
        return at
    }

    /// The trigger of a capture that is due now, or nil. Calling it again before the next signal returns nil until the idle time passes.
    package mutating func poll(now: TimeInterval) -> CaptureTrigger? {
        if anchor == nil { anchor = now }
        if let lastCapture, now < lastCapture + timing.minGap { return nil }
        if let pending = due, now >= pending.at {
            due = nil
            lastCapture = now
            lastTrigger = pending.trigger
            return pending.trigger
        }
        let idleAt = (lastCapture ?? anchor ?? now) + idleGap
        if due == nil, now >= idleAt {
            lastCapture = now
            lastTrigger = .idle
            return .idle
        }
        return nil
    }

    /// Reports what the capture `poll` returned found. A stored capture sets the idle gap back to its base. An idle capture
    /// that found nothing new doubles it. A capture a signal caused leaves the gap at its base, because the signal reset it.
    package mutating func captured(changed: Bool) {
        if changed { unchangedIdle = 0 } else if lastTrigger == .idle { unchangedIdle += 1 }
    }

    /// Forgets pending signals, as when capture is paused.
    package mutating func reset() {
        due = nil
        lastCapture = nil
        anchor = nil
        unchangedIdle = 0
        lastTrigger = nil
    }
}
