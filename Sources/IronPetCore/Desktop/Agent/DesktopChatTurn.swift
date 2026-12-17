import Foundation

/// When the chat's `desktop_do` may start its task. The controller reads its own state into `State`, and this type decides, so the rule
/// is tested without a microphone.
package enum DesktopChatTurn {
    /// What the microphone does now.
    package enum Listening: Equatable {
        /// No live session.
        case none
        /// A live session waits for its first words: nothing heard, nobody speaking.
        case waiting
        /// A live session has words or hears the user speak.
        case talking
    }

    package struct State: Equatable {
        /// The one-shot recorder is recording a request.
        package var recording: Bool
        package var listening: Listening
        /// A desktop request runs.
        package var running: Bool

        package init(recording: Bool, listening: Listening, running: Bool) {
            self.recording = recording
            self.listening = listening
            self.running = running
        }
    }

    package enum Decision: Equatable {
        /// Start now.
        case run
        /// Start now, after the live session that waits for words is put aside.
        case runReplacingSession
        /// The user speaks or a request runs. Try again shortly.
        case wait
    }

    /// How long a call waits for its turn.
    package static let patience: TimeInterval = 30

    package static func decide(_ state: State) -> Decision {
        if state.recording || state.running || state.listening == .talking { return .wait }
        return state.listening == .waiting ? .runReplacingSession : .run
    }

    /// Whether desktop mode opens its microphone again once a task ended: it listens, and no session, follow-up listener or request holds it.
    /// After a chat task the follow-up listener handed over by `runForChat` still holds it, so nothing opens twice.
    package static func listensAgain(modeListens: Bool, sessionOpen: Bool, followUpOpen: Bool, running: Bool) -> Bool {
        modeListens && !sessionOpen && !followUpOpen && !running
    }

    /// What a chat-started task leaves behind, however it ended (done, stopped by Esc or "stop", declined, failed).
    package struct Ending {
        /// The result, marked as the chat's so the controller hands it on and the speech policy stays silent.
        package var result: DesktopAgentResult
        /// The microphone is as before the task: open when desktop mode listened, closed when it did not.
        package var microphoneOpen: Bool
        /// A session that waited for words was put aside, so the follow-up listener or `rearm` opens the microphone again.
        package var reopensSession: Bool
        /// What the desktop agent says aloud. Nil for every ending: the main agent reports it and the chat's voice reads that reply.
        package var spoken: String?
        /// What the main agent is told. A normal end is a success, a stop, refusal or failure is an error.
        package var told: Result<DesktopOutput, DesktopService.Failure>
    }

    @MainActor
    package static func ending(of result: DesktopAgentResult, modeListened: Bool, replacedSession: Bool, speakReplies: Bool) -> Ending {
        var marked = result
        marked.startedByChat = true
        return Ending(result: marked, microphoneOpen: modeListened, reopensSession: modeListened && replacedSession,
                      spoken: DesktopSpeechPolicy.line(for: marked, speakReplies: speakReplies), told: DesktopAPI.outcome(marked))
    }

    /// Checks the state, and while the answer is `wait` checks again every `poll` seconds, for `patience` seconds at most. Returns nil when
    /// the time ran out or the task was cancelled. Nothing awaits between the check that returns a decision and the caller's use of it.
    @MainActor
    package static func wait(
        patience: TimeInterval = DesktopChatTurn.patience,
        poll: TimeInterval = 0.25,
        state: () -> State,
        now: () -> Date,
        sleep: (TimeInterval) async -> Void
    ) async -> Decision? {
        let deadline = now().addingTimeInterval(patience)
        while true {
            if Task.isCancelled { return nil }
            let decision = decide(state())
            if decision != .wait { return decision }
            if now() >= deadline { return nil }
            await sleep(poll)
        }
    }
}
