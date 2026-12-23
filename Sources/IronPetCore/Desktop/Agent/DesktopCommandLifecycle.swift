import Foundation

/// Every transcript the card shows as the user's command ends one way: sent, or "Not sent: <reason>". A command that was shown and then
/// vanished, with the label on Thinking and no request in flight, is what this exists to rule out.
///
/// The words show at once, with a "sending" state (dimmed, with "…"). The state turns into the plain words when the command is sent, or
/// into the reason on the card by the flame and in the Helper log. `expire` is the net under all of it: a command still open one second
/// after its final transcript is closed as lost, so no state is "shown and nothing".
package struct DesktopCommandLifecycle {
    /// How long a final transcript may stay open.
    package static let limit: TimeInterval = 1

    package enum Reason: Equatable {
        /// The voice gate or the noise rules dropped it.
        case noise
        /// The helper waited for yes or no, and this was neither.
        case notAnswer
        /// A request was still winding down.
        case busy
        /// He talked on, so the early request was dropped.
        case keptTalking
        /// The queue of the running task was full.
        case tooMany
        /// A new request replaced the task this was queued for.
        case replaced
        /// Nothing closed it within the limit.
        case lost
    }

    package enum Outcome: Equatable {
        /// A request started, the words were added to or replaced the standing task, or they answered an approval.
        case sent
        /// Held until the running task ends (part AO), then delivered.
        case queued
        case notSent(Reason)
    }

    package struct Command: Equatable {
        package var id: Int
        package var text: String
        package var shownAt: Date
        /// When the transcript became final: the clock of the limit starts here.
        package var finalAt: Date?
        package var outcome: Outcome?
        package var resolvedAt: Date?
    }

    package private(set) var commands: [Command] = []
    private var nextID = 1

    package init() {}

    /// The id of the command still open, if any.
    package var current: Command? { commands.last { $0.outcome == nil } }

    /// A transcript is shown. While a command is open the new words are the same command, said further; otherwise it is a new one.
    @discardableResult
    package mutating func show(_ text: String, at time: Date) -> Int {
        if let index = commands.lastIndex(where: { $0.outcome == nil }) {
            commands[index].text = text
            return commands[index].id
        }
        let command = Command(id: nextID, text: text, shownAt: time)
        nextID += 1
        commands.append(command)
        return command.id
    }

    /// The transcript will not change any more.
    package mutating func finalised(at time: Date) {
        guard let index = commands.lastIndex(where: { $0.outcome == nil }), commands[index].finalAt == nil else { return }
        commands[index].finalAt = time
    }

    /// Gives the open command its end. Nothing happens for a command that already has one.
    @discardableResult
    package mutating func resolve(_ outcome: Outcome, at time: Date) -> Command? {
        guard let index = commands.lastIndex(where: { $0.outcome == nil }) else { return nil }
        commands[index].outcome = outcome
        commands[index].resolvedAt = time
        return commands[index]
    }

    /// Closes every command that has been open for `limit` seconds since its final transcript. The ones it closed, so the caller can show them.
    @discardableResult
    package mutating func expire(at time: Date) -> [Command] {
        var closed: [Command] = []
        for index in commands.indices where commands[index].outcome == nil {
            guard let final = commands[index].finalAt, time.timeIntervalSince(final) >= Self.limit else { continue }
            commands[index].outcome = .notSent(.lost)
            commands[index].resolvedAt = time
            closed.append(commands[index])
        }
        return closed
    }

    /// Whether any command is shown with no end.
    package var hasOpen: Bool { commands.contains { $0.outcome == nil } }

    // MARK: Words

    /// What the card says for a command that did not go.
    package static func notSentText(_ reason: Reason) -> String {
        switch reason {
        case .noise: return "Not sent: it sounded like noise."
        case .notAnswer: return "Not sent: I was waiting for yes or no."
        case .busy: return "Not sent: the helper was busy; say it again."
        case .keptTalking: return "Not sent: you kept talking."
        case .tooMany: return "Not sent: \(DesktopHeardQueue.tooManyText)"
        case .replaced: return "Not sent: replaced by your new request."
        case .lost: return "Not sent: it was not picked up; say it again."
        }
    }

    /// The Helper log line of a command and how it ended. The words of a command dropped as noise never go in: they may be a TV.
    package static func logLine(_ command: Command) -> String {
        let words: String
        switch command.outcome {
        case .notSent(.noise)?: words = "(words dropped)"
        default: words = "\"" + command.text + "\""
        }
        switch command.outcome {
        case .sent?: return "Command \(words): sent"
        case .queued?: return "Command \(words): queued until the task ends"
        case .notSent(let reason)?: return "Command \(words): " + notSentText(reason)
        case nil: return "Command \(words): shown, no end yet"
        }
    }
}
