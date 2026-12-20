import Foundation

/// Part AY: a task with a stated end is kept to it. The model states the end with `update_task` (mode end, `ends_when`), never a phrase
/// list. While an end is set, a `done` with outcome partial or failed and no blocker is refused, and the loop goes on. A blocker the code
/// can verify passes at once. The exits that do not go through `done` (the user's stop, a redirect, the money limit, the no-progress stop,
/// the stall guard, the step watchdog, a declined approval) are not affected: they never reach this guard.
package struct DesktopEndGuard: Equatable {
    /// The third `done` in a row with a blocker the code cannot verify passes; the first two are refused.
    package static let attempts = 3

    /// What the model says stops it: `kind` is error_dialog, app_closed, needs_user or impossible, `reason` is one line.
    package struct Blocker: Equatable {
        package var kind: String
        package var reason: String

        package init(kind: String, reason: String) {
            self.kind = kind
            self.reason = reason
        }

        /// The `blocker` argument of `done`, or nil when there is none.
        package static func parse(_ raw: Any?) -> Blocker? {
            guard let map = raw as? [String: Any], let kind = (map["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !kind.isEmpty else { return nil }
            let reason = ((map["reason"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return Blocker(kind: kind, reason: reason)
        }
    }

    /// What the code can see of the screen when `done` comes.
    package struct Facts: Equatable {
        /// The task's app, as the model knows it ("Chrome").
        package var appName: String
        package var appHasWindow = true
        /// A sheet or dialog is in the front window's tree.
        package var dialogInFront = false
        package var approvalWaiting = false
        package var passwordFieldVisible = false
        /// The model's own summary asks the user something.
        package var modelAsksQuestion = false

        package init(appName: String = "", appHasWindow: Bool = true, dialogInFront: Bool = false, approvalWaiting: Bool = false,
                     passwordFieldVisible: Bool = false, modelAsksQuestion: Bool = false) {
            self.appName = appName
            self.appHasWindow = appHasWindow
            self.dialogInFront = dialogInFront
            self.approvalWaiting = approvalWaiting
            self.passwordFieldVisible = passwordFieldVisible
            self.modelAsksQuestion = modelAsksQuestion
        }

        /// The facts the tree text of the front window gives. The tree names roles in lower case, one element per line.
        package static func read(treeText: String, app: String) -> Facts {
            var facts = Facts(appName: app)
            if treeText.contains(" has no window") { facts.appHasWindow = false }
            for line in treeText.split(separator: "\n") {
                guard let close = line.firstIndex(of: "]"), line.hasPrefix("[") else { continue }
                let role = line[line.index(after: close)...].split(separator: " ").first.map(String.init) ?? ""
                if ["sheet", "dialog", "systemdialog"].contains(role) { facts.dialogInFront = true }
                if role == "passwordfield" { facts.passwordFieldVisible = true }
            }
            return facts
        }
    }

    package enum Verdict: Equatable {
        /// The done goes through. `log` is the Helper log line for a blocker that passed.
        case allow(log: String?)
        /// The done comes back to the model as this tool error, and the loop goes on.
        case refuse(text: String, log: String)
    }

    /// The refusals since the screen last changed.
    package private(set) var refusals = 0

    package init() {}

    /// An action changed the screen: the count starts again.
    package mutating func screenChanged() { refusals = 0 }
    package mutating func reset() { refusals = 0; listRefusals = 0 }

    package static func refusalText(end: String) -> String {
        "The user asked to keep going until \(end); the screen does not show it yet. Keep going."
    }

    /// The note of the first request after a model turn that stated no end.
    package static let askNote = "Say when this task ends: update_task with mode end and ends_when (or none)."

    package mutating func check(outcome: String?, end: String?, blocker: Blocker?, facts: Facts) -> Verdict {
        guard let end = end?.trimmingCharacters(in: .whitespacesAndNewlines), !end.isEmpty, end.lowercased() != "none" else { return .allow(log: nil) }
        guard let outcome, outcome == "partial" || outcome == "failed" else { return .allow(log: nil) }
        let shown = outcome
        guard let blocker else { return refuse(shown, end: end, text: Self.refusalText(end: end)) }
        let passed = "Done with a blocker: \(blocker.kind)" + (blocker.reason.isEmpty ? "" : " (\(blocker.reason))")
        let hint = "keep going or name the blocker you see."
        switch blocker.kind {
        case "app_closed":
            if !facts.appHasWindow { return .allow(log: passed) }
            return refuse(shown, end: end, text: "\(facts.appName.isEmpty ? "The app" : facts.appName) is still open; \(hint)")
        case "error_dialog":
            if facts.dialogInFront { return .allow(log: passed) }
            return refuse(shown, end: end, text: "No dialog or sheet shows in the front window; \(hint)")
        case "needs_user":
            // A permission prompt is a sheet or a dialog in the front window.
            if facts.approvalWaiting || facts.passwordFieldVisible || facts.modelAsksQuestion || facts.dialogInFront { return .allow(log: passed) }
            return refuse(shown, end: end, text: "Nothing waits for the user; \(hint)")
        default:
            // impossible, and any kind the code cannot verify: the third done in a row passes.
            if refusals >= Self.attempts - 1 { return .allow(log: passed) }
            return refuse(shown, end: end, text: Self.refusalText(end: end))
        }
    }

    private mutating func refuse(_ outcome: String, end: String, text: String) -> Verdict {
        refusals += 1
        return .refuse(text: text, log: "Refused done (\(outcome)): the end '\(end)' is not shown yet (\(refusals) of \(Self.attempts))")
    }

    // MARK: A "not found" while a list is short of its end (CHANGE54, bench test 4)

    /// One scroll area of the front window and where its scroll bar sits (0 at the top, 1 at the end).
    package struct ScrollArea: Equatable {
        package var id: Int
        package var name: String
        package var position: Double

        package init(id: Int, name: String, position: Double) {
            self.id = id
            self.name = name
            self.position = position
        }

        package var percent: Int { Int((position * 100).rounded()) }
    }

    /// A scroll bar at or past this value is at the end. The check reads the bar, never the model's words.
    package static let endValue = 0.99
    /// A third `not_found` in a row with no screen change in between passes: the list may simply not scroll further.
    package static let listAttempts = 3

    /// The `not_found` refusals since the screen last changed.
    package private(set) var listRefusals = 0

    package mutating func listScreenChanged() { listRefusals = 0 }

    /// A `done` with outcome not_found is refused while a scroll area of the front window is short of its end and nothing was typed into a
    /// search field. The text names the list and where its bar is.
    package mutating func checkNotFound(outcome: String?, areas: [ScrollArea], searched: Bool) -> Verdict {
        let short = areas.filter { $0.position < Self.endValue }
        guard outcome == "not_found", !searched, let area = short.min(by: { $0.position < $1.position }) else { return .allow(log: nil) }
        if listRefusals >= Self.listAttempts - 1 { return .allow(log: "Done: not found, passed after \(listRefusals) refusals, the list is still at \(area.percent) percent") }
        listRefusals += 1
        let name = area.name.isEmpty ? "scroll area" : area.name
        let text = "The list \(name) is not scrolled to its end (its scroll bar is at \(area.percent) percent). Press End or scroll it to the end, "
            + "or use its search field, before you say the item is not there."
        return .refuse(text: text, log: "Refused done (not found): \(name) is at \(area.percent) percent (\(listRefusals) of \(Self.listAttempts - 1))")
    }

    // MARK: A done right after an edit in a field that is still open (CHANGE55, bench test 9)

    package static let openEditRefusal = "Your last change is still open in the field or editor you used, and many apps save it only when you leave the field or close the editor. Finish it the way this app keeps changes, then check the value where the app shows it saved, such as the item in its list or calendar view. If the user only asked you to type into the field, call done again."

    /// How many times a `done` after an open edit is refused in one task, then it goes through. A sentence from the user starts the count again.
    package static let maxOpenEditRefusals = 3
    package private(set) var openEditRefusals = 0
    /// The refusals are used up, so the next such `done` goes through.
    package var openEditRefused: Bool { openEditRefusals >= Self.maxOpenEditRefusals }
    package mutating func userSpoke() { openEditRefusals = 0 }

    package static let escapedEditRefusal = "You pressed Escape right after your change, and in many apps Escape cancels an edit. Check the value where the app shows it saved; if it shows the old value, make the change again and close the editor the way this app keeps changes."

    /// A `done` with outcome done right after an edit and the Escape key is refused too (CHANGE60). It looks at the key, not at words, and
    /// shares the limit of three refusals with the open-edit check.
    package mutating func checkEscapedEdit(outcome: String?, escapedEdit: Bool, note: String = "") -> Verdict {
        guard outcome == "done", escapedEdit, !openEditRefused else { return .allow(log: nil) }
        openEditRefusals += 1
        let text = [Self.escapedEditRefusal, note].filter { !$0.isEmpty }.joined(separator: " ")
        return .refuse(text: text, log: "Refused done: Escape came right after the last edit (\(openEditRefusals) of \(Self.maxOpenEditRefusals))")
    }

    /// A `done` with outcome done is refused, up to three times per task, while the task's last acting call typed into a field that still
    /// reads open (`editStillOpen`). The caller decides the facts; nothing here reads the model's words. The text starts with the cause when
    /// the caller has one and ends with the app's note when it has one.
    package mutating func checkOpenEdit(outcome: String?, editStillOpen: Bool, cause: String = "", note: String = "") -> Verdict {
        guard outcome == "done", editStillOpen, !openEditRefused else { return .allow(log: nil) }
        openEditRefusals += 1
        let text = [cause, Self.openEditRefusal, note].filter { !$0.isEmpty }.joined(separator: " ")
        return .refuse(text: text, log: "Refused done: the last edit may still be open in its field (\(openEditRefusals) of \(Self.maxOpenEditRefusals))")
    }
}
