import Foundation

/// Looking before handing over. A helper that says "it is not visible" has often not looked: `read_window` lists rows that are scrolled
/// away, and a scroll or the app's search field finds the rest. The first such hand-over of a task is refused with the way to look, and
/// the one after `read_window` plus a scroll or a search with a fresh screen goes through, with what was tried written down.
package enum DesktopHandoverPolicy {
    package static let refusal = "Before handing over, look for it: read_window, then scroll toward it or use the app's search field, then check the new screen."

    /// What the helper did in this task, in the front app.
    package struct Tried: Equatable, Sendable {
        package var readWindow = false
        package var scrolled = false
        package var searched = false
        /// A new screen was seen after the scroll or the search.
        package var freshScreen = false

        package init() {}

        package mutating func note(tool name: String) {
            switch name {
            case "read_window": readWindow = true
            case "scroll": scrolled = true; freshScreen = false
            case "type_text", "set_value": searched = true; freshScreen = false
            default: break
            }
        }

        /// A screen block was built for the model.
        package mutating func noteScreen() {
            if scrolled || searched { freshScreen = true }
        }

        /// Enough looking: the window was read, then a scroll or a search ran and its result was seen.
        package var looked: Bool { readWindow && (scrolled || searched) && freshScreen }

        /// "Looked in Calendar: read the window, scrolled, searched; not found."
        package func line(app: String) -> String {
            var steps: [String] = []
            if readWindow { steps.append("read the window") }
            if scrolled { steps.append("scrolled") }
            if searched { steps.append("used the search field") }
            return "Looked in \(app): \(steps.isEmpty ? "nothing" : steps.joined(separator: ", ")); not found."
        }
    }

    /// What makes looking pointless.
    package struct Conditions: Equatable, Sendable {
        /// No picture and no readable tree: nothing can be looked at.
        package var nothingToLookAt = false
        /// The front app is an excluded app or a password manager.
        package var protectedApp = false
        /// The task already had one refusal.
        package var refusedBefore = false
        /// The measured facts of the latest picture: a window the helper calls hidden or black is checked against them.
        package var frame: DesktopFrameFacts?

        package init(nothingToLookAt: Bool = false, protectedApp: Bool = false, refusedBefore: Bool = false, frame: DesktopFrameFacts? = nil) {
            self.nothingToLookAt = nothingToLookAt
            self.protectedApp = protectedApp
            self.refusedBefore = refusedBefore
            self.frame = frame
        }
    }

    package enum Verdict: Equatable, Sendable {
        /// `tried` says what was looked at, when the reason was about finding something.
        case allow(tried: Bool)
        case refuse(String)
    }

    private static let notFoundPhrases = ["not visible", "cannot find", "can't find", "cant find", "could not find", "couldn't find", "unreadable",
                                          "not on screen", "not on the screen", "isn't visible", "is not showing", "not showing", "can't see",
                                          "cannot see", "not readable", "can't read", "cannot read", "unable to find", "not shown",
                                          "hidden", "black", "blank", "empty screen"]

    /// Whether a hand-over reason says something could not be seen or found.
    package static func isAboutFinding(_ reason: String) -> Bool {
        let lower = reason.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        return notFoundPhrases.contains { lower.contains($0) }
    }

    /// The reason names the picture as black, hidden or empty.
    static func isAboutBlack(_ reason: String) -> Bool {
        let lower = reason.lowercased()
        return ["hidden", "black", "blank", "empty screen"].contains { lower.contains($0) }
    }

    package static func check(call: DesktopToolCall, triedSoFar: Tried, conditions: Conditions) -> Verdict {
        guard call.name == "hand_over" else { return .allow(tried: false) }
        let reason = (call.args["reason"] as? String) ?? ""
        guard isAboutFinding(reason) else { return .allow(tried: false) }
        if conditions.nothingToLookAt || conditions.protectedApp { return .allow(tried: false) }
        // The helper's own capture is not the user's screen: a window it calls black or hidden goes through only when the measurement
        // says black after every capture and the window's tree could not be read either.
        if conditions.frame?.measuredBlack == true { return .allow(tried: false) }
        if triedSoFar.looked { return .allow(tried: true) }
        if conditions.refusedBefore { return .allow(tried: triedSoFar.readWindow || triedSoFar.scrolled || triedSoFar.searched) }
        if let frame = conditions.frame, let mean = frame.windowMean ?? frame.mean, !frame.blackAfterAllCaptures, isAboutBlack(reason) {
            let app = frame.app.isEmpty ? "the window" : frame.app
            return .refuse("The picture of \(app) is not black (mean \(DesktopFrameFacts.level(mean))). Look at it, or use read_window, before you hand over.")
        }
        return .refuse(refusal)
    }
}
