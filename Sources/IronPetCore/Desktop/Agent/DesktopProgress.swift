import Foundation

/// Tells whether the request is getting anywhere. It replaces the old "same calls three times" check, which a press that toggles
/// between two screens, or five different actions on a page that does not react, got past.
///
/// A turn counts as a turn without change when its actions left the screen in a state that was already seen in this request (the tree
/// is compared with the values of text fields left out: a cart count that goes from "(3)" to "(4)" may be the only sign of progress, but
/// a search field that holds a new query on a page that still says "No Results" is not). The first text entry into a field is progress;
/// typing into a field that already got text in this request is not. A call that comes again
/// with nothing changing is a loop, and for that the tree is compared line by line with digits ignored: a playing page changes its
/// clock and progress line every second, and that is not progress. A picture counts only through the settle's masked difference of
/// fresh frames. Turns that only read,
/// write steps, ask the main agent or wait for a reply, and turns that were held for speech, neither count nor reset that number.
package struct DesktopProgress {
    package enum Verdict: Equatable {
        case fine
        /// Nothing changed for `warnAt` turns: tell the model.
        case warn
        /// Stop. `reason` is one sentence for the ending.
        case stop(String)
    }

    package static let warnAt = 3
    package static let stopAt = 4
    /// The same calls this many times in a row with nothing changing.
    package static let sameLimit = 3

    /// Turns whose calls are only these neither count nor reset the turns without change.
    static let quiet: Set<String> = ["list_windows", "read_window", "menu_bar", "element_at", "screenshot", "capture", "steps", "update_task", "ask_main_agent", "done", "wait", "draw", "read_text"]

    package private(set) var unchanged = 0
    private var same = 0
    private var lastSignature = ""
    private var seen: Set<String> = []
    /// The fields that got text in this request.
    private var typed: Set<String> = []
    private var lastTree: String?
    private var lastKeyedTree: String?
    /// The calls of the last three turns, one signature per call, newest last. A call that comes again within them is a repeat, with
    /// other calls between.
    private var recentCalls: [Set<String>] = []
    /// How many turns back a repeated call still counts.
    static let repeatWindow = 3

    /// The tree with the digits of clocks and progress ignored, line by line (`wait` ignores every digit, because it watches for the
    /// screen to change by itself; here a count such as a cart's "(3)" stays, since it may be the only sign that a press worked).
    /// A line that holds a time ("0:42 / 3:41"), a percent or a slider value is compared by its words.
    package static func keyed(_ tree: String) -> String {
        tree.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let text = String(line)
            guard text.range(of: #"\d+:\d+|\d\s*%|slider|progress|seek|elapsed|remaining"#, options: [.regularExpression, .caseInsensitive]) != nil else { return text }
            return DesktopWaitWatch.key(text)
        }.joined(separator: "\n")
    }

    /// The tree with the value of every one-line text field, search field and combo box removed. A text area keeps its value: a long text typed in chunks grows it, and that is progress.
    package static func masked(_ tree: String) -> String {
        tree.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let text = String(line)
            guard text.range(of: #"^\s*\[\d+\] (textfield|searchfield|combobox)\b"#, options: .regularExpression) != nil else { return text }
            return text.replacingOccurrences(of: #" value=".*""#, with: "", options: .regularExpression)
        }.joined(separator: "\n")
    }

    /// The id of the field that has the focus in `tree`, such as "id 12", or nil when no field has it.
    package static func focusedField(in tree: String) -> String? {
        for line in tree.split(separator: "\n") where line.contains("(focused)") {
            guard let match = line.range(of: #"^\s*\[(\d+)\] (textfield|textarea|searchfield|combobox)\b"#, options: .regularExpression) else { continue }
            let digits = line[match].filter(\.isNumber)
            return "id " + digits
        }
        return nil
    }

    /// The field a text entry goes into: the call's own element, else the field in focus.
    private static func entryField(_ call: DesktopToolCall, focused: String?) -> String {
        if let id = call.elementID { return "id \(id)" }
        if let ref = call.args["ref"] as? String, !ref.isEmpty { return "ref " + ref }
        return focused ?? "focus"
    }

    /// Whether `field` ("id 12") is a textfield, searchfield or combobox line of `tree`.
    private static func isOneLineField(_ field: String, in tree: String) -> Bool {
        guard field.hasPrefix("id "), let id = Int(field.dropFirst(3)) else { return false }
        return tree.range(of: #"(?m)^\s*\[\#(id)\] (textfield|searchfield|combobox)\b"#, options: .regularExpression) != nil
    }

    private static func isEntry(_ call: DesktopToolCall) -> Bool {
        switch call.name {
        case "type_text", "set_value": return true
        case "key":
            let combo = (call.args["combo"] as? String ?? call.args["keys"] as? String ?? "").lowercased().replacingOccurrences(of: " ", with: "")
            return combo == "cmd+v" || combo == "command+v"
        default: return false
        }
    }

    package init(tree: String? = nil) {
        if let tree { seen = [Self.masked(tree)]; lastTree = tree; lastKeyedTree = Self.keyed(tree) }
    }

    /// A sentence from the user is new information: every count starts again.
    package mutating func reset(tree: String? = nil) {
        unchanged = 0
        same = 0
        lastSignature = ""
        recentCalls = []
        seen = tree.map { [Self.masked($0)] } ?? []
        typed = []
        lastTree = tree
        lastKeyedTree = tree.map(Self.keyed)
    }

    /// The calls of a turn written as one string, equal for equal calls.
    package static func signature(_ calls: [DesktopToolCall]) -> String {
        calls.map { call in
            call.name + call.args.keys.sorted().map { key in "\(key)=\(String(describing: call.args[key] ?? ""))" }.joined(separator: ",")
        }.joined(separator: "|")
    }

    /// Records one turn: its calls, the tree read after it, and whether the settle saw the picture change. `held` is a turn whose actions
    /// were held for speech.
    ///
    /// `noChangeByResult` is a turn whose acting calls all said "already in front, nothing changed": nothing happened, whatever the tree
    /// shows now.
    package mutating func record(calls: [DesktopToolCall], tree rawTree: String, pictureChanged: Bool, held: Bool, noChangeByResult: Bool = false, field: String? = nil) -> Verdict {
        let names = Set(calls.map(\.name))
        let tree = rawTree
        let keyed = Self.keyed(rawTree)
        defer { lastTree = tree; lastKeyedTree = keyed }
        if held { return .fine }
        // A wait is waiting for something to happen, not a loop, and what it woke to is new information.
        if names.contains("wait") {
            same = 0
            lastSignature = ""
            return .fine
        }
        // Exact for "is this screen new", digits ignored for "is the same call looping on a page that only ticks".
        let treeSame = noChangeByResult || tree == lastTree
        let loopSame = noChangeByResult || keyed == lastKeyedTree
        let pictureMoved = treeSame && pictureChanged && !noChangeByResult
        let loopPictureMoved = loopSame && pictureChanged && !noChangeByResult
        let maskedTree = Self.masked(tree)
        let acted = !names.isSubset(of: Self.quiet)
        // Text entry: the first entry into a field is progress, a later one into the same field is not, whatever it did to the picture.
        let acting = calls.filter { !Self.quiet.contains($0.name) }
        let entryOnly = !acting.isEmpty && acting.allSatisfy(Self.isEntry)
        var firstEntry = false
        var oneLine = false
        if entryOnly {
            let fields = acting.map { Self.entryField($0, focused: field) }
            firstEntry = fields.contains { !typed.contains($0) }
            typed.formUnion(fields)
            // Only a one-line field is judged by its value alone. An editor, a field found by a ref or one not in the tree is typed into in
            // chunks, so a moved picture still counts there.
            oneLine = fields.allSatisfy { Self.isOneLineField($0, in: tree) }
        }
        let isNew = !noChangeByResult && (firstEntry || !seen.contains(maskedTree) || (pictureMoved && !(entryOnly && oneLine)))
        seen.insert(maskedTree)
        // The same calls again with nothing changing is a loop, whatever the calls are. A call that came within the last three turns
        // counts, also with other calls between (focus_window, open_app, focus_window).
        let signature = Self.signature(calls)
        let each = Set(calls.filter { !Self.quiet.contains($0.name) }.map { Self.signature([$0]) })
        let repeated = !each.isEmpty && recentCalls.contains { !$0.isDisjoint(with: each) }
        if acted { recentCalls.append(each); if recentCalls.count > Self.repeatWindow { recentCalls.removeFirst() } }
        let identical = !signature.isEmpty && signature == lastSignature
        if (identical || repeated), loopSame, !loopPictureMoved { same += 1 } else { same = 0 }
        lastSignature = signature
        if same >= Self.sameLimit - 1 { return .stop("the same actions ran \(same + 1) times and nothing changed on screen") }
        guard acted else { return .fine }
        if isNew {
            unchanged = 0
            return .fine
        }
        unchanged += 1
        if unchanged >= Self.stopAt { return .stop("\(unchanged) actions in a row left the screen unchanged") }
        return unchanged >= Self.warnAt ? .warn : .fine
    }

    /// What the model reads when `warn` came back.
    package static let warning = "No new screen for \(warnAt) turns in a row. "
        + "Look at the picture, then try another way or stop and say what is done and what is left. "
        + "If the task itself already went through and only your check fails, call done now with outcome partial and say what you could not confirm. "
        + "After \(stopAt) turns without a new screen the request ends."
}
