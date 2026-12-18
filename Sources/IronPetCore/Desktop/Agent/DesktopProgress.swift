import Foundation

/// Tells whether the request is getting anywhere. It replaces the old "same calls three times" check, which a press that toggles
/// between two screens, or five different actions on a page that does not react, got past.
///
/// A turn counts as a turn without change when its actions left the screen in a state that was already seen in this request
/// (the tree is compared exactly: a cart count that goes from "(3)" to "(4)" may be the only sign of progress). Turns that only read,
/// write steps, ask the main agent or wait for a reply, and turns that were held for speech, neither count nor reset that number.
package struct DesktopProgress {
    package enum Verdict: Equatable {
        case fine
        /// Nothing changed for `warnAt` turns: tell the model, and attach a picture each turn from now on.
        case warn
        /// Stop. `reason` is one sentence for the ending.
        case stop(String)
    }

    package static let warnAt = 3
    package static let stopAt = 5
    /// The same calls this many times in a row with nothing changing.
    package static let sameLimit = 3

    /// Turns whose calls are only these neither count nor reset the turns without change.
    static let quiet: Set<String> = ["list_windows", "read_window", "menu_bar", "element_at", "screenshot", "capture", "steps", "ask_main_agent", "wait_for_reply", "wait_for_change", "done", "wait", "draw", "read_text"]

    package private(set) var unchanged = 0
    private var same = 0
    private var lastSignature = ""
    private var seen: Set<String> = []
    private var lastTree: String?
    private var lastShot: Data?

    /// The next turns carry a picture, because the tree alone did not change.
    package var wantsPicture: Bool { unchanged >= Self.warnAt }

    package init(tree: String? = nil) {
        if let tree { seen = [tree]; lastTree = tree }
    }

    /// A sentence from the user is new information: every count starts again.
    package mutating func reset(tree: String? = nil) {
        unchanged = 0
        same = 0
        lastSignature = ""
        seen = tree.map { [$0] } ?? []
        lastTree = tree
        lastShot = nil
    }

    /// The calls of a turn written as one string, equal for equal calls.
    package static func signature(_ calls: [DesktopToolCall]) -> String {
        calls.map { call in
            call.name + call.args.keys.sorted().map { key in "\(key)=\(String(describing: call.args[key] ?? ""))" }.joined(separator: ",")
        }.joined(separator: "|")
    }

    /// Records one turn: its calls, and the tree and picture read after it. `held` is a turn whose actions were held for speech.
    package mutating func record(calls: [DesktopToolCall], tree: String, shot: Data?, held: Bool) -> Verdict {
        let names = Set(calls.map(\.name))
        defer {
            lastTree = tree
            if let shot { lastShot = shot }
        }
        if held || names.contains("wait_for_reply") || names.contains("wait_for_change") { return .fine }
        let treeSame = tree == lastTree
        let pictureMoved = treeSame && shot != nil && lastShot != nil && shot != lastShot
        let isNew = !seen.contains(tree) || pictureMoved
        seen.insert(tree)
        let acted = !names.isSubset(of: Self.quiet)
        // The same calls again with nothing changing is a loop, whatever the calls are.
        let signature = Self.signature(calls)
        if !signature.isEmpty, signature == lastSignature, treeSame, !pictureMoved { same += 1 } else { same = 0 }
        lastSignature = signature
        if same >= Self.sameLimit - 1 { return .stop("the same actions ran \(same + 1) times and nothing changed on screen") }
        guard acted else { return .fine }
        if isNew {
            unchanged = 0
            return .fine
        }
        unchanged += 1
        if unchanged >= Self.stopAt { return .stop("\(unchanged) actions in a row brought no new screen") }
        return unchanged >= Self.warnAt ? .warn : .fine
    }

    /// What the model reads when `warn` came back.
    package static let warning = "No new screen for \(warnAt) turns in a row. A picture is attached to each turn from now on. "
        + "Look at it, then try another way or stop and say what is done and what is left. After \(stopAt) turns without a new screen the request ends."
}
