import Foundation

/// Part BB: what an end shows him. Only three things earn a message: an answer he asked for, a need for his input, or a failure. Every
/// other end shows nothing, says nothing, and the flame flies home and listens. The rule is a pure function of the outcome, with no
/// phrase list: whether there is an answer is the `answer` field of `done`, never the words of the summary.
package enum DesktopEndPresentation: Equatable {
    /// No card, no bubble, nothing spoken, no hold.
    case none
    /// The information he asked for.
    case answer(String)
    /// The helper needs him: a question, an approval, a password to type, or a blocker only he can clear.
    case input(String)
    /// The task did not finish, or the helper stopped it: the plain text with the reason.
    case failure(String)

    package var isNone: Bool { self == .none }

    /// The end of a request sorted into one of the four. A reason that is not listed here does not compile.
    package static func decide(_ outcome: DesktopRequestOutcome) -> DesktopEndPresentation {
        let said = outcome.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = DesktopEndNotice.make(for: outcome).text
        switch outcome.reason {
        case .done(.done):
            if outcome.check == .failed { return .failure(text) }
            let answer = outcome.answer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !answer.isEmpty { return .answer(answer) }
            // A result nobody saw on screen is said so. A passed check with nothing to tell is silent.
            return outcome.check == .notRun ? .failure(text) : .none
        case .fastCommand:
            return outcome.check == .passed ? .none : .failure(text)
        case .done(.partial), .done(.wrongResult), .done(.notFound), .done(.failed):
            return .failure(text)
        case .moneyLimit, .noProgress, .error, .modelStalled:
            return .failure(text)
        case .declined:
            return .none
        case .stopped(let by):
            switch by {
            case .voice, .esc, .shortcut, .helperX, .taskX, .replaced: return .none
            case .mainAgent, .moneyLimit: return .failure(text)
            case .modeOff(let off): return decide(DesktopRequestOutcome(reason: .modeOff(off, taskRunning: true), check: outcome.check, summary: said))
            }
        case .modeOff(let off, _):
            // An off he caused shows nothing. Every other off names its cause.
            return off.notifies ? .failure(text) : .none
        case .handedOver:
            // The main assistant's reply comes back as an answer through `showHandoverReply`.
            return .none
        case .question(let question):
            return .input(question)
        }
    }

    /// The Helper log line that names why a stop or an end made no message (decision 6).
    package static func reasonLine(for reason: DesktopEndReason) -> String? {
        switch reason {
        case .stopped(let by):
            switch by {
            case .voice: return "Stopped by the user (voice)"
            case .esc: return "Stopped by the user (Esc)"
            case .shortcut: return "Stopped by the user (shortcut)"
            case .helperX: return "Stopped by the user (the x)"
            case .taskX: return "Stopped by the user (the task chip's x)"
            case .mainAgent: return "Stopped by the main assistant"
            case .moneyLimit: return "Stopped: money limit"
            case .modeOff: return "Stopped: desktop mode turned off"
            case .replaced: return "Stopped: replaced by a new request"
            }
        case .moneyLimit: return "Stopped: money limit"
        case .noProgress: return "Stopped: no progress"
        case .modelStalled: return "Stopped: the model stalled"
        case .declined: return "Stopped: the user declined"
        default: return nil
        }
    }

    /// The word after "Flame returned to the pet:" for an end with no message: "stop", "done" or "no message".
    package static func returnWord(for reason: DesktopEndReason) -> String {
        switch reason {
        case .stopped, .moneyLimit, .noProgress, .modelStalled, .declined: return "stop"
        case .done(.done), .fastCommand: return "done"
        default: return "no message"
        }
    }
}
