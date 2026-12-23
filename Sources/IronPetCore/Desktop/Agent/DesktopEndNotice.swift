import Foundation

/// Why a task ended, and how, as far as the user must be told. Every end of every task is one of these, so every end has a written
/// reason. The one thing that ends with no reason is nothing being asked.
package enum DesktopEndReason: Equatable {
    /// How the model said the task went with `done`.
    package enum Outcome: String, Equatable { case done, partial, wrongResult, notFound, failed }

    case done(Outcome)
    /// A fast-path command, checked on screen with no model call.
    case fastCommand
    /// The task's estimated cost reached the money limit of this amount.
    case moneyLimit(Double)
    /// Nothing changed on screen for too long. `why` is the sentence the stop gives.
    case noProgress(why: String)
    /// The model, the screen or the key failed. `message` says what.
    case error(message: String)
    /// The model's stream stalled on both tries.
    case modelStalled
    case declined
    /// The user, or the main assistant, ended the task.
    case stopped(by: DesktopTask.Stopper)
    /// Desktop mode turned off. `taskRunning` is whether a request was running, so an off the user caused still says what it stopped.
    case modeOff(DesktopModeOffReason, taskRunning: Bool)
    case handedOver(String)
    case question(String)
}

/// One end of a request: the reason, what the check of the result found, and the model's or the code's summary.
package struct DesktopRequestOutcome: Equatable {
    package var reason: DesktopEndReason
    package var check: DesktopEndCheck.Result
    package var summary: String
    /// The information he asked for, from `done`'s `answer` (part BB). Empty when the model only did something.
    package var answer: String

    package init(reason: DesktopEndReason, check: DesktopEndCheck.Result = .notRun, summary: String = "", answer: String = "") {
        self.reason = reason
        self.check = check
        self.summary = summary
        self.answer = answer
    }

    /// `targetName` is the agent a hand over went to. Nil for `.ignored`: nothing was asked, so nothing is said.
    package init?(result: DesktopAgentResult, targetName: String) {
        let summary = result.summary
        // A blocker that only the user can clear ends as a question to him (part BB): the card stays until he answers.
        if let blocker = result.blocker, blocker.kind == "needs_user", result.kind != .stopped, result.kind != .ignored {
            let ask = blocker.reason.isEmpty ? summary : blocker.reason
            self.init(reason: .question(ask), check: result.check, summary: summary)
            return
        }
        switch result.kind {
        case .ignored:
            return nil
        case .stopped:
            if let limit = result.moneyLimit { self.init(reason: .moneyLimit(limit), check: result.check, summary: summary) }
            else { self.init(reason: .stopped(by: result.stopper ?? .voice), check: result.check, summary: summary) }
        case .declined:
            self.init(reason: .declined, check: result.check, summary: summary)
        case .done where result.path.hasPrefix("fast path"):
            self.init(reason: .fastCommand, check: result.check, summary: summary)
        case .failed where result.path.hasPrefix("fast path"):
            self.init(reason: .fastCommand, check: .failed, summary: summary)
        case .done:
            if result.handedOver { self.init(reason: .handedOver(targetName), check: result.check, summary: summary) }
            else if DesktopCard.asksBack(summary) { self.init(reason: .question(summary), check: result.check, summary: summary) }
            else { self.init(reason: .done(.done), check: result.check, summary: summary, answer: result.answer ?? "") }
        case .failed:
            switch (result.early, result.shortfall) {
            case (.noProgress(let why)?, _): self.init(reason: .noProgress(why: why), check: result.check, summary: summary)
            case (.error(let message)?, _): self.init(reason: .error(message: message), check: result.check, summary: summary)
            case (.modelStalled?, _): self.init(reason: .modelStalled, check: .notRun, summary: summary)
            case (nil, .partial?): self.init(reason: .done(.partial), check: result.check, summary: summary)
            case (nil, .wrongResult?): self.init(reason: .done(.wrongResult), check: result.check, summary: summary)
            case (nil, .notFound?): self.init(reason: .done(.notFound), check: result.check, summary: summary)
            case (nil, nil):
                // A `done` with outcome failed names itself. A failed fast-path command is `.fastCommand` above.
                self.init(reason: .done(.failed), check: result.check, summary: summary)
            }
        }
    }

    /// Desktop mode turned off.
    package static func modeOff(_ reason: DesktopModeOffReason, taskRunning: Bool) -> DesktopRequestOutcome {
        DesktopRequestOutcome(reason: .modeOff(reason, taskRunning: taskRunning), check: .notRun, summary: "")
    }

    /// Desktop mode turned off with no task running.
    package static func modeOff(_ reason: DesktopModeOffReason) -> DesktopRequestOutcome { modeOff(reason, taskRunning: false) }

    package static func moneyLimit(_ dollars: Double) -> DesktopRequestOutcome {
        DesktopRequestOutcome(reason: .moneyLimit(dollars), check: .notRun, summary: "")
    }

    /// The controller's own failures (a card the controller wrote for a request that never started).
    package static func error(_ message: String) -> DesktopRequestOutcome {
        DesktopRequestOutcome(reason: .error(message: message), check: .notRun, summary: message)
    }

    /// One value per reason and check, so the test walks every pair. A new reason does not compile in the test until it is listed here.
    package static let examples: [DesktopRequestOutcome] = {
        let line = "Opened YouTube."
        var out: [DesktopRequestOutcome] = []
        for check in [DesktopEndCheck.Result.passed, .notRun, .failed] {
            out.append(DesktopRequestOutcome(reason: .fastCommand, check: check, summary: "Scrolled down."))
            for outcome in [DesktopEndReason.Outcome.done, .partial, .wrongResult, .notFound, .failed] {
                out.append(DesktopRequestOutcome(reason: .done(outcome), check: check, summary: line))
            }
        }
        let user: [DesktopTask.Stopper] = [.voice, .esc, .shortcut, .helperX, .taskX, .mainAgent]
        out += user.map { DesktopRequestOutcome(reason: .stopped(by: $0), check: .notRun, summary: "") }
        out += [
            DesktopRequestOutcome(reason: .moneyLimit(10), check: .notRun, summary: ""),
            DesktopRequestOutcome(reason: .noProgress(why: "the same action ran three times"), check: .notRun, summary: "2 of 5 done."),
            DesktopRequestOutcome(reason: .error(message: "The key is missing."), check: .notRun, summary: ""),
            DesktopRequestOutcome(reason: .modelStalled, check: .notRun, summary: ""),
            DesktopRequestOutcome(reason: .declined, check: .notRun, summary: ""),
            DesktopRequestOutcome(reason: .handedOver("Ghost"), check: .notRun, summary: ""),
            DesktopRequestOutcome(reason: .question("Which profile?"), check: .notRun, summary: ""),
            .modeOff(.call(apps: ["com.google.Chrome"]), taskRunning: true),
            .modeOff(.shortcut, taskRunning: true),
            .modeOff(.shortcut, taskRunning: false),
        ]
        return out
    }()
}

/// The card and the spoken line for one end of a request. Pure: the app draws the card and says the line.
package struct DesktopEndNotice: Equatable {
    package var text: String
    /// What the helper says aloud, or nil when it says nothing.
    package var spoken: String?
    package var kind: DesktopCard.Kind
    /// Every notice has the x.
    package var closable: Bool
    /// The card carries the answer he asked for. It stays as long as a failure's text, so he can read it (part BB).
    package var isAnswer = false

    package init(text: String, spoken: String?, kind: DesktopCard.Kind, closable: Bool, isAnswer: Bool = false) {
        self.text = text
        self.spoken = spoken
        self.kind = kind
        self.closable = closable
        self.isAnswer = isAnswer
    }

    /// The one builder of an end card and its line. The check says whether the result was seen on screen. Every pair other than a
    /// done whose check passed names why in words, so a task never ends with a bare "Done.".
    package static func make(reason: DesktopEndReason, check: DesktopEndCheck.Result, summary: String) -> DesktopEndNotice {
        func failure(_ text: String) -> DesktopEndNotice { DesktopEndNotice(text: text, spoken: text, kind: .failure, closable: true) }
        func silent(_ text: String) -> DesktopEndNotice { DesktopEndNotice(text: text, spoken: nil, kind: .notice, closable: true) }
        let said = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        switch reason {
        case .done(.done):
            switch check {
            case .passed:
                let text = said.isEmpty ? "Done: checked on screen." : said
                return DesktopEndNotice(text: text, spoken: spokenLine(text), kind: .notice, closable: true)
            case .notRun:
                return failure("Finished, but I could not check the result on screen. " + said)
            case .failed:
                return failure("Not done: " + said)
            }
        case .fastCommand:
            switch check {
            case .passed: return DesktopEndNotice(text: said, spoken: spokenLine(said), kind: .notice, closable: true)
            case .notRun:
                let text = DesktopFastCheck.uncheckedLine(said)
                return DesktopEndNotice(text: text, spoken: text, kind: .notice, closable: true)
            case .failed: return failure("Not done: " + said)
            }
        case .done(.partial): return failure("Partly done: " + said)
        case .done(.wrongResult): return failure("Wrong result: " + said)
        case .done(.notFound): return failure("Not found: " + said)
        case .done(.failed): return failure("Failed: " + said)
        case .moneyLimit(let limit):
            let text = DesktopTaskBudget.stopText(limit: limit)
            return DesktopEndNotice(text: text, spoken: text, kind: .notice, closable: true)
        case .noProgress(let why):
            let lead = "Stopped because nothing changed on screen: "
            return failure(said.hasPrefix(lead) ? said : lead + why + (said.isEmpty ? "" : " " + said))
        case .error(let message):
            let lead = "Stopped because of an error: "
            return failure(said.hasPrefix(lead) ? said : lead + message + (said.isEmpty || said == message ? "" : " " + said))
        case .modelStalled:
            return failure(DesktopProviderError.stalledMessage)
        case .declined:
            return silent("Cancelled: you said no.")
        case .stopped(let by):
            switch by {
            case .voice: return silent("Stopped: you said stop.")
            case .esc: return silent("Stopped with Esc.")
            case .shortcut: return silent("Stopped with the shortcut.")
            case .helperX: return silent("Stopped with the x.")
            case .taskX: return silent("Stopped with the x.")
            case .mainAgent:
                let text = "Stopped by the main assistant."
                return DesktopEndNotice(text: text, spoken: text, kind: .notice, closable: true)
            case .moneyLimit(let limit): return make(reason: .moneyLimit(limit), check: check, summary: summary)
            case .modeOff(let off): return make(reason: .modeOff(off, taskRunning: true), check: check, summary: summary)
            case .replaced(let task): return silent("Replaced by your new request: \(task).")
            }
        case .modeOff(let off, let running):
            if off.notifies { return DesktopEndNotice(text: off.text, spoken: off.text, kind: .notice, closable: true) }
            return silent(running ? "Stopped: desktop mode turned off." : off.text)
        case .handedOver(let name):
            return silent("Passed to \(name).")
        case .question(let text):
            return DesktopEndNotice(text: text, spoken: text, kind: .question, closable: true)
        }
    }

    package static func make(for outcome: DesktopRequestOutcome) -> DesktopEndNotice {
        make(reason: outcome.reason, check: outcome.check, summary: outcome.summary)
    }

    /// The notice to show, or nil for an end that shows nothing (part BB): a success with no answer, a passed fast command, his own
    /// stops, a declined approval, a redirect, a hand-over and an off he caused.
    package static func notice(for outcome: DesktopRequestOutcome) -> DesktopEndNotice? {
        switch DesktopEndPresentation.decide(outcome) {
        case .none: return nil
        case .answer(let text): return DesktopEndNotice(text: text, spoken: text, kind: .notice, closable: true, isAnswer: true)
        case .input, .failure: return make(for: outcome)
        }
    }

    /// Seconds this notice stays. An answer holds like a failure's text, since he has to read it.
    package func hold(spokenSeconds: TimeInterval) -> TimeInterval {
        Self.holdSeconds(kind: isAnswer ? .failure : kind, text: text, spokenSeconds: spokenSeconds)
    }

    /// The first sentence of a summary, or "Done." when it is over 20 words.
    package static func spokenLine(_ summary: String) -> String {
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Done." }
        var sentence = trimmed
        var index = trimmed.startIndex
        while index < trimmed.endIndex {
            let character = trimmed[index]
            let next = trimmed.index(after: index)
            if ".!?".contains(character), next == trimmed.endIndex || trimmed[next].isWhitespace {
                sentence = String(trimmed[..<next])
                break
            }
            index = next
        }
        return sentence.split(whereSeparator: \.isWhitespace).count > 20 ? "Done." : sentence
    }

    /// What decides whether the line is said.
    package struct SpeakContext: Equatable {
        /// `config.speech.canSpeak`.
        package var speechOn: Bool
        /// A call, a meeting or a locked screen: the helper does not talk.
        package var quiet: Bool
        package var voiceModeActive: Bool
        /// The chat is reading an answer aloud.
        package var chatReading: Bool
        /// `desktop_do` started the request. The main agent reports its end.
        package var startedByChat: Bool
        /// `desktopControl.speakReplies`. Off, nothing the helper says is spoken.
        package var speakReplies: Bool

        package init(speechOn: Bool, quiet: Bool, voiceModeActive: Bool, chatReading: Bool, startedByChat: Bool, speakReplies: Bool) {
            self.speakReplies = speakReplies
            self.speechOn = speechOn
            self.quiet = quiet
            self.voiceModeActive = voiceModeActive
            self.chatReading = chatReading
            self.startedByChat = startedByChat
        }
    }

    package static func speaks(_ notice: DesktopEndNotice, context: SpeakContext) -> Bool {
        notice.spoken != nil && DesktopSpeakGate.speaks(origin: notice.kind == .approval ? .helperQuestion : .helperNotice, setting: context.speakReplies, context: context)
    }

    /// Seconds the card stays. A notice holds 4. Any other card holds 6 plus 0.35 per word, between 6 and 30, and never less than
    /// the spoken line plus 2.
    package static func holdSeconds(kind: DesktopCard.Kind, text: String, spokenSeconds: TimeInterval) -> TimeInterval {
        if kind == .notice { return noticeSeconds }
        let words = Double(text.split(whereSeparator: \.isWhitespace).count)
        return max(min(30, max(6, 6 + 0.35 * words)), spokenSeconds + 2)
    }

    package static let noticeSeconds: TimeInterval = 4

    /// A rough length of a spoken line, for the hold: 2.5 words a second.
    package static func estimatedSeconds(of spoken: String?) -> TimeInterval {
        guard let spoken else { return 0 }
        return Double(spoken.split(whereSeparator: \.isWhitespace).count) / 2.5
    }
}
