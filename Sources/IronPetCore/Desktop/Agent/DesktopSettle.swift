import Foundation

/// Waits until the screen stops moving after an action. It takes a grey print of the display every `interval` seconds and feeds
/// `DesktopChangeTracker`, which masks a clock or a blinking caret that keeps changing. The screen is settled when nothing unmasked moved for
/// `quiet` seconds, and the wait ends at `cap` seconds either way. It reads prints only: an accessibility read can take 50 to 200 ms.
package struct DesktopSettle {
    package static let interval: TimeInterval = 0.15
    package static let quiet: TimeInterval = 0.4
    package static let cap: TimeInterval = 1.5

    package enum Outcome: Equatable {
        case settled(after: TimeInterval)
        case stillChanging
        case stopped
        /// There is no print source (no stream and no Screen Recording access).
        case noSource
    }

    package struct Result: Equatable {
        package var outcome: Outcome
        /// The first and the last print, to say whether the picture changed.
        package var first: DesktopPixelPrint?
        package var last: DesktopPixelPrint?
        package var elapsed: TimeInterval

        package var changed: Bool { first != nil && last != nil && first != last }
    }

    package var interval = DesktopSettle.interval
    package var quiet = DesktopSettle.quiet
    package var cap = DesktopSettle.cap
    package var now: () -> TimeInterval
    package var sleep: (TimeInterval) async -> Void

    package init(now: @escaping () -> TimeInterval = { Date().timeIntervalSinceReferenceDate },
                 sleep: @escaping (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1e9)) }) {
        self.now = now
        self.sleep = sleep
    }

    package func run(sample: () async -> DesktopPixelPrint?, stopped: () -> Bool = { false }) async -> Result {
        let started = now()
        guard let first = await sample() else { return Result(outcome: .noSource, first: nil, last: nil, elapsed: 0) }
        var tracker = DesktopChangeTracker(baseline: DesktopChangeSnapshot(app: "", lines: [], pixels: first), at: 0)
        var last = first
        var lastMove = 0.0
        var firstSample = true
        while true {
            if stopped() { return Result(outcome: .stopped, first: first, last: last, elapsed: now() - started) }
            await sleep(interval)
            let elapsed = now() - started
            if stopped() { return Result(outcome: .stopped, first: first, last: last, elapsed: elapsed) }
            if let print = await sample() {
                last = print
                let before = tracker.quietSince
                _ = tracker.add(DesktopChangeSnapshot(app: "", lines: [], pixels: print), at: elapsed)
                // The tracker's first sample always sets its own clock, so it counts as a move only when the print really differs.
                if tracker.quietSince != before, !firstSample || print != first { lastMove = elapsed }
                firstSample = false
            }
            if elapsed - lastMove >= quiet - 0.0001 {
                return Result(outcome: .settled(after: elapsed), first: first, last: last, elapsed: elapsed)
            }
            if elapsed >= cap - 0.0001 { return Result(outcome: .stillChanging, first: first, last: last, elapsed: elapsed) }
        }
    }
}
