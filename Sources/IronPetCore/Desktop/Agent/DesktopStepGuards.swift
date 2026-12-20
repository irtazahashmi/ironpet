import Foundation

/// How long each wait on the world may take in the task loop. A call that passes its cap is abandoned: the loop stops waiting for it, and
/// does not cancel it, since an Accessibility call cannot be cancelled. Its result is treated as missing, and the screen block says so.
/// `wait` has its own `max_seconds`, `ask_main_agent` waits for a person, and the model request has the stall guard (part AC).
package struct DesktopStepDeadline: Equatable {
    /// The settle, its samples included.
    package var settle: TimeInterval = 2
    /// The front state read after a turn.
    package var frontState: TimeInterval = 4
    /// The tree read of the front window.
    package var tree: TimeInterval = 4
    /// The screen block with its picture, part AF's retries included.
    package var picture: TimeInterval = 5
    /// One tool call.
    package var tool: TimeInterval = 30

    package init() {}

    /// The settle ends itself at its own cap; the whole wait gets this much more before the sample that hung is given up on.
    package static let settleGrace: TimeInterval = 0.25

    /// Runs `work`, and gives its value, or nil when it did not finish within `cap` seconds. The work keeps running when the cap passes.
    /// While `paused` is set (a question to the user is open) the clock stands still.
    package static func race<T>(cap: TimeInterval, paused: DesktopPauseFlag? = nil, _ work: @escaping () async -> T) async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let once = Once<T>(continuation)
            Task { once.finish(await work()) }
            Task {
                var left = max(0, cap)
                let step = min(0.05, max(0.001, left))
                while left > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(min(step, left) * 1_000_000_000))
                    if paused?.isSet != true { left -= step }
                    if once.isFinished { return }
                }
                once.finish(nil)
            }
        }
    }

    // @unchecked Sendable: `continuation` is read and cleared only while holding `lock`.
    private final class Once<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T?, Never>?
        init(_ continuation: CheckedContinuation<T?, Never>) { self.continuation = continuation }
        var isFinished: Bool { lock.withLock { continuation == nil } }
        func finish(_ value: T?) {
            let taken: CheckedContinuation<T?, Never>? = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            taken?.resume(returning: value)
        }
    }
}

/// Ends a task whose step gives no sign of life. Every event of the loop (a tool result, a settle, a screen, a tree read) calls `pulse`;
/// a task with no pulse for `silence` seconds, while no model request is in flight (the stall guard owns that wait), is over. The call
/// that hung may still hold the service queue, so the task is not retried.
// @unchecked Sendable: every field is read and written only while holding `lock`.
package final class DesktopStepWatchdog: @unchecked Sendable {
    package static let stepSilence: TimeInterval = 20

    package static let takingTheScreen = "taking the screen"
    package static let readingTheWindow = "reading the window"
    package static let waitingForTheModel = "waiting for the model"
    package static func running(_ tool: String) -> String { "running \(tool)" }

    package enum Outcome<T> {
        case value(T)
        case hung(step: String)
    }

    package let silence: TimeInterval
    /// How often the watchdog looks at the clock.
    package var poll: TimeInterval
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var last: Date
    private var step = "starting"
    private var pausedBy = 0

    package init(silence: TimeInterval = DesktopStepWatchdog.stepSilence, poll: TimeInterval? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.silence = silence
        self.poll = poll ?? min(1, max(0.01, silence / 4))
        self.now = now
        last = now()
    }

    /// Something happened. `step` names what the loop is on now, or nil to keep the name.
    package func pulse(_ step: String? = nil) {
        lock.withLock {
            last = now()
            if let step { self.step = step }
        }
    }

    /// A model request is in flight: its silence is the stall guard's, not this one's.
    package func requestStarted() { lock.withLock { pausedBy += 1; last = now() } }
    package func requestEnded() { lock.withLock { pausedBy = max(0, pausedBy - 1); last = now() } }

    package var currentStep: String { lock.withLock { step } }

    /// The pure rule: whether a step with this last pulse is hung at `time`.
    package static func isHung(lastPulse: Date, now time: Date, silence: TimeInterval, requestInFlight: Bool) -> Bool {
        !requestInFlight && time.timeIntervalSince(lastPulse) >= silence
    }

    /// Runs `work` and gives its value, or `.hung` when the loop went quiet. The work keeps running when it hangs. A cancel of the caller
    /// (a stop) cancels the work, which runs in a task of its own: without that, a stop waited for the model response in flight.
    package func guarding<T>(_ work: @escaping () async -> T) async -> Outcome<T> {
        let running = Running()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Outcome<T>, Never>) in
                let once = Once<T>(continuation)
                running.set(Task { once.finish(.value(await work())) })
                // The poll is not cancelled with the work: a cancelled sleep returns at once, and the loop would spin.
                Task { [self] in
                    while !once.isFinished {
                        try? await Task.sleep(nanoseconds: UInt64(poll * 1_000_000_000))
                        let state = lock.withLock { (last, step, pausedBy > 0) }
                        if Self.isHung(lastPulse: state.0, now: now(), silence: silence, requestInFlight: state.2) {
                            once.finish(.hung(step: state.1))
                        }
                    }
                }
            }
        } onCancel: { running.cancel() }
    }

    // @unchecked Sendable: `work` and `cancelled` are read and written only while holding `lock`.
    private final class Running: @unchecked Sendable {
        private let lock = NSLock()
        private var work: Task<Void, Never>?
        private var cancelled = false
        func set(_ task: Task<Void, Never>) {
            let late = lock.withLock { () -> Bool in work = task; return cancelled }
            if late { task.cancel() }
        }
        func cancel() {
            let task = lock.withLock { () -> Task<Void, Never>? in cancelled = true; return work }
            task?.cancel()
        }
    }

    // @unchecked Sendable: `continuation` and `finished` are read and written only while holding `lock`.
    private final class Once<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Outcome<T>, Never>?
        private var finished = false
        init(_ continuation: CheckedContinuation<Outcome<T>, Never>) { self.continuation = continuation }
        var isFinished: Bool { lock.withLock { finished } }
        func finish(_ value: Outcome<T>) {
            let taken: CheckedContinuation<Outcome<T>, Never>? = lock.withLock {
                finished = true
                defer { continuation = nil }
                return continuation
            }
            taken?.resume(returning: value)
        }
    }
}

/// Refuses the second press of a toggle that the first one may have already undone. Play, Pause and `system_key play_pause` flip what
/// plays: a model that presses Pause, sees nothing yet, and presses play_pause to check starts the music again.
///
/// A second action of the same family within `window` seconds in one task is refused once, as a tool error that costs one turn only on
/// that mistake. The same call after that refusal runs. A new sentence from the user lifts the guard: he may have asked to pause.
package struct DesktopToggleGuard {
    package static let window: TimeInterval = 60
    /// The second press of the same kind (a Pause control twice, play_pause twice).
    package static let refusal = "That toggles it again. Look at the current screen first: a player shows Pause while it plays. "
        + "If it already does what was asked, call done."
    /// The key after a control, or the control after the key.
    package static let mediaRefusal = "That media control toggles. Check the screen for the current state first."

    private static let playLabels: Set<String> = ["play", "pause", "play/pause", "resume"]
    private static let muteLabels: Set<String> = ["mute", "unmute"]

    private enum Family: Equatable { case playback, mute }
    private struct Ran { var family: Family; var key: Bool; var signature: String; var at: Date }

    private var ran: [Ran] = []
    private var refused: Set<String> = []

    package init() {}

    /// The label the way the guard compares it: lower case, without a shortcut hint after the name ("Pause (k)").
    package static func normalised(_ label: String) -> String {
        var text = label.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if let paren = text.firstIndex(of: "(") { text = String(text[..<paren]).trimmingCharacters(in: .whitespaces) }
        return text
    }

    private static func family(of call: DesktopToolCall, label: String) -> (Family, key: Bool)? {
        if call.name == "system_key" {
            let action = (call.args["name"] as? String ?? "").lowercased()
            return action == "play_pause" ? (.playback, true) : nil
        }
        guard ["press", "click", "click_at"].contains(call.name) else { return nil }
        let name = normalised(label)
        if playLabels.contains(name) { return (.playback, false) }
        if muteLabels.contains(name) { return (.mute, false) }
        return nil
    }

    private static func signature(_ call: DesktopToolCall, label: String) -> String {
        call.name + "|" + (call.name == "system_key" ? DesktopProgress.signature([call]) : normalised(label))
    }

    /// The refusal for this call, or nil when it may run. `label` is the name of the element it touches ("" when it has none).
    package mutating func check(_ call: DesktopToolCall, label: String, at time: Date) -> String? {
        guard let family = Self.family(of: call, label: label) else { return nil }
        let signature = Self.signature(call, label: label)
        ran.removeAll { time.timeIntervalSince($0.at) > Self.window }
        guard let before = ran.last(where: { $0.family == family.0 }) else { return nil }
        if refused.contains(signature) {
            refused.remove(signature)
            return nil
        }
        refused.insert(signature)
        return before.key != family.key ? Self.mediaRefusal : Self.refusal
    }

    /// The call ran. A refused call never reaches here.
    package mutating func noteRan(_ call: DesktopToolCall, label: String, at time: Date) {
        guard let family = Self.family(of: call, label: label) else { return }
        ran.append(Ran(family: family.0, key: family.key, signature: Self.signature(call, label: label), at: time))
    }

    /// A new sentence from the user: he may have asked for the opposite.
    package mutating func userSpoke() {
        ran = []
        refused = []
    }
}

/// When the last action of the task finished. A picture taken for the model after an action must be newer than this.
// @unchecked Sendable: `end` is read and written only while holding `lock`.
package final class DesktopActionClock: @unchecked Sendable {
    private let lock = NSLock()
    private var end: Date?

    package init() {}

    package func mark(_ time: Date) { lock.withLock { end = max(end ?? time, time) } }
    package func reset() { lock.withLock { end = nil } }
    package var lastActionEnd: Date? { lock.withLock { end } }
}

/// Whether a frame may stand for the screen after an action: it was captured after the action ended. A frame with no capture time is
/// trusted, as is any frame when no action ran.
package enum DesktopFrameStamp {
    /// How long a take waits for the stream to deliver a newer frame, before it captures one by itself.
    package static let wait: TimeInterval = 0.3
    /// How often the wait looks for the newer frame.
    package static let step: TimeInterval = 0.05
    package static let notRefreshedText = "The screen has not refreshed since your last action."

    package static func isFresh(capturedAt: Date?, actionEnd: Date?) -> Bool {
        guard let actionEnd, let capturedAt else { return true }
        return capturedAt > actionEnd
    }
}

/// A flag one task sets and another reads: a question to the user is open, so a tool call's clock stands still.
// @unchecked Sendable: `value` is read and written only while holding `lock`.
package final class DesktopPauseFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    package init() {}
    package func set(_ on: Bool) { lock.withLock { value = on } }
    package var isSet: Bool { lock.withLock { value } }
}
