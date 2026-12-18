import Foundation

/// Who reads the open microphone's samples while desktop mode is on. There is always exactly one consumer, so no word falls between two
/// sessions and no sentence is handled twice. With the mode off there is none and the microphone closes.
package enum DesktopMicRoute {
    package enum Consumer: Equatable {
        /// The mode is off: nobody listens.
        case none
        /// The follow-up listener is open (while a task runs, or after a request that left it open).
        case followUp
        /// A live session already waits for words.
        case live
        /// Neither is open: the end that is being handled starts a live session now, in the same call.
        case startLive
    }

    package static func consumer(modeOn: Bool, taskRunning: Bool, followUpOpen: Bool, liveOpen: Bool) -> Consumer {
        guard modeOn else { return .none }
        if followUpOpen { return .followUp }
        if liveOpen { return .live }
        return .startLive
    }

    /// How a request began.
    package enum Start: Equatable {
        /// A live session sent its first sentence early. The session still listens and hands over to the follow-up listener when the
        /// speech ends (`speechEnded`).
        case liveEarly
        /// Anything else: the shortcut on the recorder path, a follow-up or leftover request, `desktop_do`, a fast path, a task whose live
        /// session ended early.
        case other
    }

    package enum FollowUp: Equatable {
        case keep
        /// Open the follow-up listener on the open microphone.
        case open
        /// A live session that waits for a first sentence is put aside, and the follow-up listener opens: while a request runs, what is
        /// said is for that request, not for a new session.
        case replaceLive
    }

    /// What a request that starts does about the listener (part AO). While the mode is on and the microphone open, a request runs with
    /// the follow-up listener on it whatever started it, so what he says during it reaches the agent.
    package static func followUp(modeOn: Bool, micOpen: Bool, followUpOpen: Bool, liveOpen: Bool, start: Start) -> FollowUp {
        guard modeOn, micOpen, !followUpOpen, start == .other else { return .keep }
        return liveOpen ? .replaceLive : .open
    }
}

/// What the microphone, the ring and the label do when a task ends. They depend on whether the mode is on, not on how the task ended.
package enum DesktopListenState {
    package enum End: Equatable { case done, fastPath, failed, stopped }
    package enum Label: Equatable { case listening, endWord }

    package struct State: Equatable {
        package var micLive: Bool
        package var ringOn: Bool
        package var label: Label
    }

    /// `speaking` is the helper's own voice. It never closes the microphone: the echo guard decides what counts as his words.
    package static func after(end: End, modeOn: Bool, speaking: Bool) -> State {
        State(micLive: modeOn, ringOn: modeOn, label: modeOn ? .listening : .endWord)
    }
}

/// The last 0.5 s of microphone audio, kept while the mode is on. A new live session starts with it, so words said in the moment
/// between two sessions are not lost.
package struct DesktopPreRoll {
    package static let seconds = 0.5
    package static let rate = 16_000
    private var samples: [Float] = []
    private var limit: Int { Int(Self.seconds * Double(Self.rate)) }

    package init() {}

    package mutating func push(_ chunk: [Float]) {
        samples += chunk
        if samples.count > limit { samples.removeFirst(samples.count - limit) }
    }

    /// The buffered audio, oldest first. The buffer is emptied: the next session owns these samples now.
    package mutating func take() -> [Float] {
        defer { samples.removeAll(keepingCapacity: true) }
        return samples
    }

    package mutating func clear() { samples.removeAll(keepingCapacity: true) }
}

/// The time from a task's end to the next session's start, for the Helper log and the timing table.
package struct DesktopListenTiming {
    private var endedAt: Date?

    package init() {}

    package mutating func ended(at date: Date) { endedAt = date }

    /// The log line when the next session has started, once per end. Nil when no end is pending.
    package mutating func listening(at date: Date) -> (ms: Int, line: String)? {
        guard let endedAt else { return nil }
        self.endedAt = nil
        let ms = max(0, Int((date.timeIntervalSince(endedAt) * 1000).rounded()))
        return (ms, "Listening again after \(ms) ms")
    }
}
