import Foundation

/// How a request that did not finish ended, in one place. The text comes from the steps and the last actions, with no model call.
package enum DesktopEnding {
    package enum Reason: Equatable {
        /// The user stopped it: Esc twice, the shortcut or "stop".
        case stopped
        /// No progress. `why` is one clause, such as "the same actions ran 3 times and nothing changed on screen".
        case stuck(why: String)
        /// The provider failed. `message` is its error text.
        case failure(String)
        /// The model stream stalled on every try.
        case stalled
        /// A step of the loop gave no sign of life for the watchdog's silence. `step` names it: "taking the screen".
        case stepHung(String)
    }

    package struct Text: Equatable {
        /// The full text, for speech and for `desktop_do`.
        package var summary: String
        /// One line for the pill's title.
        package var headline: String
    }

    /// `recent` are the titles of the last actions ("Pressing “Add”"), newest last. `lastText` is the last thing the model said.
    /// `resumable` is whether anything ran or is listed, so "continue" has something to go on from.
    package static func make(_ reason: Reason, steps: DesktopSteps, recent: [String], lastText: String, resumable: Bool = true) -> Text {
        let place = steps.title ?? ""
        var lead: String
        var headline: String
        switch reason {
        case .stopped:
            lead = "Stopped."
            headline = place.isEmpty ? "Stopped" : "Stopped at \(place)"
        case .stuck(let why):
            let because = why.hasSuffix(".") ? why : why + "."
            lead = "Stopped because nothing changed on screen: \(because)"
            headline = place.isEmpty ? "Stuck" : "Stuck at \(place)"
        case .stepHung(let step):
            lead = "The helper stopped responding at \(step)."
            headline = place.isEmpty ? "No response" : "Stopped at \(place)"
        case .stalled:
            lead = DesktopProviderError.stalledMessage.replacingOccurrences(of: " Say continue to try again.", with: "")
            headline = place.isEmpty ? "No answer" : "Stopped at \(place)"
        case .failure(let message):
            lead = "Stopped because of an error: " + (message.hasSuffix(".") ? message : message + ".")
            headline = place.isEmpty ? "Something went wrong" : "Stopped at \(place)"
        }
        var parts = [lead]
        if steps.isEmpty {
            if !recent.isEmpty { parts.append("The last actions were: " + recent.suffix(3).joined(separator: ", ") + ".") }
            if !lastText.isEmpty { parts.append("Last I said: \(lastText)") }
        } else {
            parts.append(stepsText(steps))
            if case .stuck = reason, let last = recent.last { parts.append("The last action was: \(last).") }
        }
        if resumable { parts.append("Say continue to go on from here.") }
        return Text(summary: parts.joined(separator: " "), headline: headline)
    }

    /// What is done, what was not found and what is left.
    static func stepsText(_ steps: DesktopSteps) -> String {
        func names(_ list: [String]) -> String {
            list.count > 8 ? list.prefix(8).joined(separator: ", ") + " and \(list.count - 8) more" : list.joined(separator: ", ")
        }
        let done = steps.items.filter { $0.state == .done }.map(\.text)
        var out = "\(steps.doneCount) of \(steps.items.count) done"
        out += done.isEmpty ? "." : ": " + names(done) + "."
        let notFound = steps.notFoundItems.map(\.text)
        if !notFound.isEmpty { out += " Not found: " + names(notFound) + "." }
        let open = steps.openItems.map(\.text)
        if !open.isEmpty { out += " Left: " + names(open) + "." }
        return out
    }
}

/// What a request that ended early leaves, so "continue" goes on from there. The agent holds one at most. Starting another model
/// request, `newConversation()` and ten minutes (the age of the conversation) end it.
package struct DesktopResume: Equatable {
    package static let maxAge = DesktopConversation.maxAge
    static let words: Set<String> = ["continue", "go on", "keep going", "carry on", "try again", "retry"]

    package var request: String
    package var steps: DesktopSteps
    /// What ran in the request, as `DesktopConversation.describe` writes it, newest last.
    package var actions: [String]
    package var reason: String
    package var at: Date

    package init(request: String, steps: DesktopSteps, actions: [String], reason: String, at: Date) {
        self.request = request
        self.steps = steps
        self.actions = Array(actions.suffix(12))
        self.reason = reason
        self.at = at
    }

    /// Whether `transcript` asks to go on.
    package static func isContinue(_ transcript: String) -> Bool { words.contains(DesktopFastPath.normalize(transcript)) }

    package func isFresh(at now: Date) -> Bool { now.timeIntervalSince(at) < Self.maxAge }

    /// What the model reads after the request: the parts marked, the actions since, and a reminder to look first.
    package var note: String {
        var out = "You stopped this request earlier (\(reason)). Go on from here, and do not start again."
        if !steps.isEmpty { out += "\nSteps so far:\n" + steps.listing }
        if !actions.isEmpty { out += "\nActions that ran: " + actions.joined(separator: "; ") + "." }
        out += "\nThe last action may have run before its step was marked. Look at the screen (the cart, the list, the form) before you repeat a step."
        return out
    }
}
