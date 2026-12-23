import Foundation

/// Whether a task's result was seen on screen before it ended. The check is the model turn the loop already makes after the last
/// action: that request carries the tool results and the screen taken after the settle, so the model's `done` with its `check` is the
/// check. No request is sent to verify anything.
package enum DesktopEndCheck {
    package enum Result: Equatable { case passed, failed, notRun }

    package enum Verdict: Equatable {
        /// The done came in the same message as an action. The screen it should check did not exist yet.
        case refuse
        case end(Result)
    }

    /// The model's `done` call.
    package struct Done: Equatable {
        /// `done`, `partial`, `wrong_result`, `not_found`, `failed`, or nil.
        package var outcome: String?
        /// What the screen shows after the last action, in the model's words.
        package var check: String

        package init(outcome: String?, check: String) {
            self.outcome = outcome
            self.check = check
        }
    }

    /// The tool result of a refused done.
    package static let refusalText = "Not finished yet: the screen after your last action comes with the next message. Check it, then call done with check and outcome."

    /// `lastActionTurn` is the turn of the newest action that ran, nil when none ran. `doneTurn` is the turn of this done.
    /// `actedBeforeInMessage` is whether an action precedes the done in its own message. `screenSeen` is whether the request that
    /// produced the done carried a screen taken after the last action.
    package static func evaluate(done: Done, lastActionTurn: Int?, doneTurn: Int, actedBeforeInMessage: Bool, screenSeen: Bool) -> Verdict {
        if actedBeforeInMessage { return .refuse }
        if done.check.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .end(.notRun) }
        guard let last = lastActionTurn, last <= doneTurn else { return .end(.passed) }
        guard screenSeen else { return .end(.notRun) }
        return .end(done.outcome == nil || done.outcome == "done" ? .passed : .failed)
    }
}
