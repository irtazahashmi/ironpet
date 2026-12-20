import Foundation

/// What the helper is doing, as far as the one label under the flame tells it. The label costs no model call and no screenshot: every
/// state comes from what the loop already knows.
package enum DesktopStatusState: Equatable {
    case listening
    case thinking
    /// A model request whose previous turn ran an acting call: the turn that checks the result on screen.
    case checking
    /// The work after a turn: the settle and the picture. No model request is in flight.
    case looking
    /// The tree read of the front window after a turn.
    case reading
    case acting(DesktopToolCall, label: String, secure: Bool)
    case waiting(until: Date?)
    /// Words heard while the task runs, queued for its next step (part AO). The text is what was said.
    case heard(String)
    case ended(DesktopEndReason, check: DesktopEndCheck.Result)

    package static func == (lhs: DesktopStatusState, rhs: DesktopStatusState) -> Bool {
        switch (lhs, rhs) {
        case (.listening, .listening), (.thinking, .thinking), (.checking, .checking), (.looking, .looking), (.reading, .reading): return true
        case let (.acting(a, la, sa), .acting(b, lb, sb)): return a.id == b.id && a.name == b.name && la == lb && sa == sb
        case let (.waiting(a), .waiting(b)): return a == b
        case let (.heard(a), .heard(b)): return a == b
        case let (.ended(a, ca), .ended(b, cb)): return a == b && ca == cb
        default: return false
        }
    }
}

/// The one builder for the label's words. The action words are the capsule's (`DesktopStepTitle`); the end words are the Helper log's.
package enum DesktopStatusLabel {
    package static let maxLength = 28

    /// The text for a state, cut to `maxLength`. Nil when nothing is shown: a `done` call never gets a label, because the end text replaces it.
    package static func text(for state: DesktopStatusState, timeZone: TimeZone = .current) -> String? {
        switch state {
        case .listening: return "Listening"
        case .thinking: return "Thinking"
        case .checking: return "Checking"
        case .looking: return "Looking at the screen"
        case .reading: return "Reading the window"
        case .heard(let text):
            // A typed text is dictation and can hold a secret: the label never shows it.
            if DesktopFastPath.isTypeCommand(text) { return "Heard: typing text" }
            return cut("Heard: " + text)
        case .waiting(let until):
            guard let until else { return "Waiting for a change" }
            return "Waiting until " + clock(until, timeZone: timeZone)
        case .acting(let call, let label, let secure):
            switch call.name {
            case "done": return nil
            case "wait": return text(for: .waiting(until: nil), timeZone: timeZone)
            default: return cut(DesktopStepTitle.title(for: call, label: label, secure: secure))
            }
        case .ended(let reason, let check): return cut(endingWord(reason, check: check))
        }
    }

    /// The ending word of the Helper log for a reason and what the check of the result found.
    package static func endingWord(_ reason: DesktopEndReason, check: DesktopEndCheck.Result) -> String {
        switch reason {
        case .done(let outcome):
            switch outcome {
            case .done:
                switch check {
                case .passed: return "Done"
                case .notRun: return "Not checked"
                case .failed: return "Not done"
                }
            case .partial: return "Partly done"
            case .wrongResult: return "Wrong result"
            case .notFound: return "Not found"
            case .failed: return "Failed"
            }
        case .fastCommand:
            switch check {
            case .passed: return "Done"
            case .notRun: return "Not checked"
            case .failed: return "Not done"
            }
        case .moneyLimit: return "Money limit reached"
        case .noProgress: return "No progress"
        case .error: return "Failed"
        case .modelStalled: return "Model stopped answering"
        case .declined: return "Cancelled"
        case .stopped(let by):
            switch by {
            case .voice: return "Stopped: you said stop"
            case .esc: return "Stopped: Esc"
            case .shortcut: return "Stopped: shortcut"
            case .helperX, .taskX: return "Stopped: x"
            case .mainAgent: return "Stopped: main assistant"
            case .moneyLimit: return "Money limit reached"
            case .modeOff: return "Desktop mode off"
            case .replaced: return "Replaced"
            }
        case .modeOff: return "Desktop mode off"
        case .handedOver(let name): return "Passed to \(name)"
        case .question: return "Waiting for your answer"
        }
    }

    /// At most `maxLength` characters: the cut one is 27 characters and an ellipsis, on a word boundary when there is one in the last 8
    /// characters. A cut inside a quoted label keeps its closing quote.
    package static func cut(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        guard flat.count > maxLength else { return flat }
        let open: Character = "\u{201C}"
        let close: Character = "\u{201D}"
        var head = String(flat.prefix(maxLength - 1))
        let quoted = (head.lastIndex(of: open) != nil) && head.lastIndex(of: close) == nil
        let reserve = quoted ? 1 : 0
        if reserve == 1 { head = String(flat.prefix(maxLength - 2)) }
        let tail = head.suffix(8)
        if let space = tail.lastIndex(of: " "), flat.count > head.count, flat[flat.index(flat.startIndex, offsetBy: head.count)] != " " {
            head = String(head[..<space])
        }
        head = head.trimmingCharacters(in: .whitespaces)
        return head + "\u{2026}" + (quoted ? String(close) : "")
    }

    private static func clock(_ date: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }
}

/// The label as a function of the state that draws the ring: the avatar's look and the agent's step. The controller computes it in the
/// same pass that draws the ring, so a ring on screen has a label whatever order the events came in (S290).
package enum DesktopStatusModel {
    /// The words under the flame. Nil when the setting or the mode is off, and when the helper is inside the pet (look `off`). A step text
    /// (an action, an end word) wins over the look's own word; a step with no text (the `done` call) falls back to the look's word.
    package static func make(look: DesktopAvatarLook, step: DesktopStatusState?, modeOn: Bool, setting: Bool, timeZone: TimeZone = .current) -> String? {
        guard setting, modeOn, look != .off else { return nil }
        if let step, step != .listening, let text = DesktopStatusLabel.text(for: step, timeZone: timeZone) { return text }
        return word(for: look)
    }

    /// What each look shows when no step text applies.
    package static func word(for look: DesktopAvatarLook) -> String? {
        switch look {
        case .off: return nil
        case .listening, .hearing: return "Listening"
        case .gotIt: return "Got it"
        case .thinking: return "Thinking"
        case .actingClick, .actingTyping: return "Working"
        case .asking: return "Waiting for your answer"
        case .done: return "Done"
        case .failed: return "Failed"
        case .stopped: return "Stopped"
        }
    }
}

/// Where the label sits, in global top-left points: centred 6 pt under the flame, always. The only adjustments are a horizontal clamp at a
/// display edge and, for a display too short to leave room, a vertical clamp that moves it up by the least amount. It is never above
/// the flame and never beside it. Cards and the task chip make room for the label, not the reverse.
package enum DesktopStatusPlacement {
    package static let gap = 6.0
    package static let inset = 4.0
    /// The label's height (the canvas draws it 24 pt high).
    package static let labelHeight = 24.0
    /// The room the flame keeps under it: the label's height, the gap and the inset.
    package static let labelRoom = labelHeight + gap + inset

    package static func frame(flame: DesktopRect, size: DesktopPoint, display: DesktopRect) -> DesktopRect {
        let low = display.x + inset
        let high = display.x + display.width - inset - size.x
        let x = min(max(flame.x + flame.width / 2 - size.x / 2, low), max(low, high))
        let top = flame.y + flame.height + gap
        let maxY = display.y + display.height - inset - size.y
        return DesktopRect(x: x, y: min(top, max(maxY, display.y + inset)), width: size.x, height: size.y)
    }
}

/// Each text stays up for at least `minShow`, and the latest one wins: a burst of calls in one turn shows its last title instead of
/// flickering through each. An end shows at once. The same text again does not restart the timer.
/// A text counts as shown only when the marker confirms it drew it (`markDrawn`). One that could not be drawn (no resting point yet,
/// no panel) is offered again at the next draw chance.
package struct DesktopStatusThrottle {
    package static let minShow: TimeInterval = 0.6
    /// The text the marker confirmed it drew.
    package private(set) var shown: String?
    package private(set) var pending: String?
    private var shownAt: Date?

    package init() {}

    /// The text to draw now, or nil when it is not yet time (the text waits as `pending`) or it is already on screen.
    package mutating func offer(_ text: String, at now: Date, immediate: Bool = false) -> String? {
        if text == shown {
            pending = nil
            return nil
        }
        if immediate || shown == nil || shownAt.map({ now.timeIntervalSince($0) >= Self.minShow }) ?? true {
            pending = nil
            return text
        }
        pending = text
        return nil
    }

    /// The marker drew `text`: it is on screen from `now`.
    package mutating func markDrawn(_ text: String, at now: Date) {
        if shown == text {
            if pending == text { pending = nil }
            return
        }
        shown = text
        shownAt = now
        if pending == text { pending = nil }
    }

    /// The label went away (it was hidden or cleared), so the same text shows again when it is next offered.
    package mutating func markHidden() {
        shown = nil
        shownAt = nil
    }

    /// When the waiting text may be drawn.
    package var nextDue: Date? { pending == nil ? nil : shownAt.map { $0.addingTimeInterval(Self.minShow) } }

    /// The waiting text when its time has come. It is drawn next, and shown once the marker confirms it.
    package mutating func due(at now: Date) -> String? {
        guard let pending, let nextDue, now >= nextDue else { return nil }
        self.pending = nil
        return pending
    }

    package mutating func clear() {
        shown = nil
        pending = nil
        shownAt = nil
    }
}
