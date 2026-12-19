import Foundation

/// Reads a long text and changes one passage of it through Accessibility. The rest of the text stays as it is, so its formatting stays.
/// Every change is read back: the editor reports success only when the text now equals the text it expected, and says why when it does not.
///
/// The editor never writes AXValue. It selects the passage, then replaces the selection, either by writing AXSelectedText or, when the
/// app ignores that, by typing over the selection. Key events go out only while the app is in front, the focus is on this element and
/// the element is not a password field.
package struct DesktopTextEditor {
    package enum Mode: String {
        case replace, insertBefore = "insert_before", insertAfter = "insert_after", select
    }

    /// What succeeded. `how` names the method and never holds the text.
    package struct Done {
        package var how: String
        package var summary: String
    }

    /// Why an edit did not happen. `message` is for the model and may quote the document. `note` is for the log and never does.
    package struct Fault: Error {
        package var message: String
        package var note: String
        package init(_ message: String, note: String? = nil) {
            self.message = message
            self.note = note ?? message
        }
    }

    /// A slice of the text, with where the next one starts.
    package struct Page {
        package var text: String
        package var offset: Int
        package var next: Int?
        package var total: Int
    }

    package static let readLimit = 12_000
    package static let maxPresses = 400
    private static let maxMatchesShown = 5
    private static let contextWidth = 40

    private let ax: DesktopAX
    private let app: CaptureApp
    private let element: DesktopElement
    private let settle: (TimeInterval) -> Void
    private let clean: (String) -> String
    private let reviewTyped: (String) -> String?

    /// `settle` waits this many seconds, and tests make it instant. `clean` redacts what an error quotes. `reviewTyped` returns a reason
    /// to refuse when typing this text could send a message (a line break), or nil.
    package init(ax: DesktopAX, app: CaptureApp, element: DesktopElement, settle: @escaping (TimeInterval) -> Void,
                 clean: @escaping (String) -> String = { $0 }, reviewTyped: @escaping (String) -> String? = { _ in nil }) {
        self.ax = ax
        self.app = app
        self.element = element
        self.settle = settle
        self.clean = clean
        self.reviewTyped = reviewTyped
    }

    // MARK: Reading

    /// Up to `readLimit` characters of the text from `offset`, in UTF-16 units. The raw text: the caller cleans it.
    package func read(offset: Int = 0) -> Result<Page, Fault> {
        if let problem = secureProblem() { return .failure(problem) }
        guard let text = ax.textContent(of: element) else { return .failure(Fault("this element does not show its text.")) }
        let whole = text as NSString
        guard offset >= 0, offset <= whole.length else { return .failure(Fault("offset is past the end of the text, which has \(whole.length) characters.")) }
        if whole.length == 0 { return .success(Page(text: "", offset: 0, next: nil, total: 0)) }
        let start = min(offset, whole.length - 1)
        let range = whole.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: min(Self.readLimit, whole.length - start)))
        let end = range.location + range.length
        return .success(Page(text: whole.substring(with: range), offset: range.location, next: end < whole.length ? end : nil, total: whole.length))
    }

    // MARK: Editing

    package func edit(find: String, mode: Mode, text new: String) -> Result<Done, Fault> {
        if let problem = secureProblem() { return .failure(problem) }
        guard !find.isEmpty else { return .failure(Fault("find is empty. Give the passage to change, quoted exactly as read_text shows it.")) }
        if mode == .replace, find == new { return .failure(Fault("the new text is the same as the old text, so there is nothing to change.")) }
        if mode == .insertBefore || mode == .insertAfter, new.isEmpty { return .failure(Fault("text is empty, so there is nothing to insert.")) }
        guard let doc = ax.textContent(of: element) else { return .failure(Fault("the text of this element could not be read, so nothing was changed.")) }
        let whole = doc as NSString
        let matches = Self.ranges(of: find, in: whole)
        if matches.isEmpty {
            return .failure(Fault("the text to change was not found in this element. Read it again with read_text and quote the passage exactly, with the same spaces and case.",
                                  note: "the text was not found"))
        }
        if matches.count > 1 { return .failure(ambiguous(matches, in: whole)) }
        let plan = Self.plan(doc: whole, match: matches[0], mode: mode, find: find, new: new)

        // Select the passage, and read the selection back.
        var route = "set the selection"
        if !select(plan) {
            switch walk(to: plan, in: whole) {
            case .failure(let fault): return .failure(fault)
            case .success: route = "arrow keys"
            }
        }
        if mode == .select {
            return .success(Done(how: route, summary: "The passage is selected, and the selection was read back. The text is unchanged."))
        }
        // The app may have changed the text since it was read.
        guard ax.textContent(of: element) == doc else {
            return .failure(Fault("the text changed while the edit was prepared, so nothing was written. Read it again with read_text.", note: "the text changed before the write"))
        }
        return write(plan, doc: doc, route: route)
    }

    // MARK: Plan

    private struct Plan {
        var mode: Mode
        /// The range to select first.
        var selection: NSRange
        /// What the selection must read as. For an insertion it is the passage next to the insertion point.
        var selected: String
        /// For an insertion, where the caret goes after the passage is selected.
        var caret: NSRange?
        var replacement: String
        var expected: String
    }

    private static func plan(doc: NSString, match: NSRange, mode: Mode, find: String, new: String) -> Plan {
        switch mode {
        case .select:
            return Plan(mode: mode, selection: match, selected: find, caret: nil, replacement: "", expected: doc as String)
        case .insertBefore, .insertAfter:
            let at = mode == .insertBefore ? match.location : match.location + match.length
            let expected = doc.replacingCharacters(in: NSRange(location: at, length: 0), with: new)
            return Plan(mode: mode, selection: match, selected: find, caret: NSRange(location: at, length: 0), replacement: new, expected: expected)
        case .replace:
            let words = reduce(old: find, new: new)
            let range = NSRange(location: match.location + words.offset, length: (words.old as NSString).length)
            return Plan(mode: mode, selection: range, selected: words.old, caret: nil, replacement: words.new,
                        expected: doc.replacingCharacters(in: NSRange(location: match.location, length: match.length), with: new))
        }
    }

    private static func isWord(_ character: Character) -> Bool { character.isLetter || character.isNumber || character == "_" }

    /// The words that differ. The common start and end are dropped, then the part widens to whole words and whole grapheme clusters, and
    /// at least one word stays, so the selection can be checked. `offset` is where the old part starts in `old`, in UTF-16 units.
    static func reduce(old: String, new: String) -> (old: String, new: String, offset: Int) {
        let o = Array(old), n = Array(new)
        func same(_ a: Character, _ b: Character) -> Bool { a.unicodeScalars.elementsEqual(b.unicodeScalars) }
        var prefix = 0
        while prefix < min(o.count, n.count), same(o[prefix], n[prefix]) { prefix += 1 }
        var suffix = 0
        while suffix < min(o.count, n.count) - prefix, same(o[o.count - 1 - suffix], n[n.count - 1 - suffix]) { suffix += 1 }
        var start = prefix, endOld = o.count - suffix, endNew = n.count - suffix
        // A change inside a word takes the whole word with it.
        while start > 0, isWord(o[start - 1]), (start < o.count && isWord(o[start])) || (start < n.count && isWord(n[start])) { start -= 1 }
        while endOld < o.count, isWord(o[endOld]), (endOld > 0 && isWord(o[endOld - 1])) || (endNew > 0 && isWord(n[endNew - 1])) {
            endOld += 1
            endNew += 1
        }
        if endOld == start {
            // Only an insertion: keep the next word, or the word before it when nothing follows.
            var end = endOld
            while end < o.count, !isWord(o[end]) { end += 1 }
            while end < o.count, isWord(o[end]) { end += 1 }
            if end > endOld {
                endNew += end - endOld
                endOld = end
            } else {
                var begin = start
                while begin > 0, !isWord(o[begin - 1]) { begin -= 1 }
                while begin > 0, isWord(o[begin - 1]) { begin -= 1 }
                start = begin
            }
        }
        return (String(o[start..<endOld]), String(n[start..<endNew]), String(o[0..<start]).utf16.count)
    }

    /// Every place `find` occurs, overlaps included.
    static func ranges(of find: String, in text: NSString) -> [NSRange] {
        let needle = find as NSString
        var found: [NSRange] = []
        var from = 0
        while needle.length > 0, from + needle.length <= text.length {
            let range = text.range(of: find, options: .literal, range: NSRange(location: from, length: text.length - from))
            guard range.location != NSNotFound else { break }
            found.append(range)
            from = range.location + 1
        }
        return found
    }

    private func ambiguous(_ matches: [NSRange], in text: NSString) -> Fault {
        var lines: [String] = []
        for (index, range) in matches.prefix(Self.maxMatchesShown).enumerated() {
            let before = max(0, range.location - Self.contextWidth)
            let after = min(text.length, range.location + range.length + Self.contextWidth)
            let head = text.substring(with: NSRange(location: before, length: range.location - before))
            let hit = text.substring(with: range)
            let tail = text.substring(with: NSRange(location: range.location + range.length, length: after - range.location - range.length))
            let quote = clean("\(before > 0 ? "…" : "")\(head)[\(hit)]\(tail)\(after < text.length ? "…" : "")")
            lines.append("\(index + 1). \(quote.replacingOccurrences(of: "\n", with: "\\n"))")
        }
        let more = matches.count > Self.maxMatchesShown ? " The first \(Self.maxMatchesShown) are shown." : ""
        return Fault("the text to change occurs \(matches.count) times, so nothing was changed.\(more) Each match is in square brackets:\n"
                     + lines.joined(separator: "\n")
                     + "\nQuote more text around the one the user meant, or ask the user which one.",
                     note: "the text occurs \(matches.count) times")
    }

    // MARK: Selecting

    private func secureProblem() -> Fault? {
        if ax.attributes(of: element)?.isSecure == true { return Fault("ironpet never reads or acts on a password field.") }
        return nil
    }

    /// Why key events must not go out now, or nil: the app is in front, the focus is on this element, and the focus is not secure.
    private func keyProblem() -> Fault? {
        guard ax.isFrontmost(app) else { return Fault("\(app.name) is not in front, so no keys were sent.", note: "the app is not in front") }
        guard let focused = ax.focusedElement(of: app) else { return Fault("the keyboard focus could not be read, so no keys were sent.", note: "no focus") }
        if ax.attributes(of: focused)?.isSecure == true { return Fault("the keyboard focus is on a password field, so no keys were sent.", note: "the focus is a password field") }
        guard ax.sameElement(focused, element) else { return Fault("the keyboard focus is not on this text, so no keys were sent. Click the text first.", note: "the focus is elsewhere") }
        return nil
    }

    private func reads(_ plan: Plan) -> Bool {
        if let caret = plan.caret {
            if let range = ax.selectedRange(of: element) { return range == caret }
            return true
        }
        guard ax.selectedText(of: element) == plan.selected else { return false }
        if let range = ax.selectedRange(of: element) { return range == plan.selection }
        return true
    }

    /// Whether `condition` holds now or within `seconds`.
    private func wait(_ seconds: Double, until condition: () -> Bool) -> Bool {
        var waited = 0.0
        while !condition() {
            if waited >= seconds { return false }
            settle(0.05)
            waited += 0.05
        }
        return true
    }

    /// Selects through Accessibility. For an insertion the passage is selected first and checked, then the caret is put at its start or end.
    private func select(_ plan: Plan) -> Bool {
        guard ax.setSelectedRange(plan.selection, on: element) else { return false }
        var anchored = plan
        anchored.caret = nil
        guard wait(0.2, until: { reads(anchored) }) else { return false }
        guard let caret = plan.caret else { return true }
        if ax.selectedRange(of: element) != nil {
            return ax.setSelectedRange(caret, on: element) && wait(0.2, until: { reads(plan) })
        }
        guard keyProblem() == nil, let key = key(plan.mode == .insertBefore ? "left" : "right") else { return false }
        return (ax.pressKey(key, in: app) == .posted)
    }

    private func key(_ name: String) -> DesktopKeyStroke? {
        if case .success(let stroke) = DesktopKeys.parse(name) { return stroke }
        return nil
    }

    /// Moves the caret with arrow keys, one press per grapheme cluster, then extends the selection over the passage.
    private func walk(to plan: Plan, in text: NSString) -> Result<Void, Fault> {
        guard ax.selectedRange(of: element) != nil else {
            return .failure(Fault("the passage could not be selected: this element does not accept a selection range and does not say where the caret is. Click just before the passage, then try again.",
                                  note: "the selection could not be set and the caret is unreadable"))
        }
        if let problem = prepareKeys() { return .failure(problem) }
        guard let left = key("left"), let right = key("right"), let extend = key("shift+right") else { return .failure(Fault("the arrow keys are unknown.")) }
        guard var caret = ax.selectedRange(of: element) else { return .failure(Fault("the caret could not be read.")) }
        var presses = 0
        func graphemes(_ range: NSRange) -> Int { range.length == 0 ? 0 : text.substring(with: text.rangeOfComposedCharacterSequences(for: range)).count }
        func press(_ stroke: DesktopKeyStroke, _ count: Int) -> Bool {
            for _ in 0..<count {
                if !(ax.pressKey(stroke, in: app) == .posted) { return false }
            }
            return true
        }
        let target = plan.caret?.location ?? plan.selection.location
        if caret.length > 0 {
            guard press(left, 1) else { return .failure(Fault("the arrow key could not be sent.")) }
            presses += 1
            caret = ax.selectedRange(of: element) ?? caret
            caret.length = 0
        }
        let travel = target >= caret.location
            ? graphemes(NSRange(location: caret.location, length: target - caret.location))
            : graphemes(NSRange(location: target, length: caret.location - target))
        let selecting = plan.caret == nil ? graphemes(plan.selection) : 0
        guard presses + travel + selecting <= Self.maxPresses else {
            return .failure(Fault("the passage is too far from the caret to reach with arrow keys. Click near the passage first, then try again.",
                                  note: "too far from the caret"))
        }
        guard press(target >= caret.location ? right : left, travel), press(extend, selecting) else {
            return .failure(Fault("the arrow keys could not be sent.", note: "the arrow keys could not be sent"))
        }
        guard wait(0.5, until: { reads(plan) }) else {
            return .failure(Fault("after moving with the arrow keys the selection did not read as the passage, so nothing was typed. Click near the passage and try again.",
                                  note: "the selection did not match after the arrow keys"))
        }
        return .success(())
    }

    /// Brings the app to the front and focuses the element, then checks that keys may go out.
    private func prepareKeys() -> Fault? {
        if !ax.isFrontmost(app) {
            ax.activate(app)
            settle(0.2)
        }
        _ = ax.focus(element)
        return keyProblem()
    }

    // MARK: Writing

    private func write(_ plan: Plan, doc: String, route: String) -> Result<Done, Fault> {
        var how = route
        if ax.isSettable("AXSelectedText", on: element), ax.set("AXSelectedText", to: plan.replacement, on: element) {
            how += ", wrote AXSelectedText"
            let now = waitForChange(from: doc, seconds: 0.5)
            if now == plan.expected { return .success(done(plan, how)) }
            guard let now else {
                return .failure(Fault("the text could not be read back, so it is not known whether the edit worked. Do not say it worked.", note: "the text could not be read back"))
            }
            if now != doc { return .failure(changedOtherwise(from: doc, to: now)) }
        }
        // The app took no write, or ignored it. Typing over the selection is the way left, and only when the selection still reads right.
        if plan.replacement.contains(where: \.isNewline), let reason = reviewTyped(plan.replacement) {
            return .failure(Fault(reason, note: "the text has a line break that could send a message"))
        }
        if let problem = prepareKeys() { return .failure(problem) }
        guard reads(plan) else {
            return .failure(Fault("the selection no longer reads as the passage, so nothing was typed.", note: "the selection changed before typing"))
        }
        if let problem = keyProblem() { return .failure(problem) }
        let posted: Bool
        if plan.replacement.isEmpty {
            guard let delete = key("delete") else { return .failure(Fault("the delete key is unknown.")) }
            posted = (ax.pressKey(delete, in: app) == .posted)
        } else {
            posted = (ax.typeKeys(plan.replacement, in: app) == .posted)
        }
        guard posted else { return .failure(Fault("the key events could not be posted, so the text did not change.", note: "the key events could not be posted")) }
        how += ", typed over the selection"
        let now = waitForChange(from: doc, seconds: 1)
        if now == plan.expected { return .success(done(plan, how)) }
        guard let now else {
            return .failure(Fault("the text could not be read back, so it is not known whether the edit worked. Do not say it worked.", note: "the text could not be read back"))
        }
        if now == doc {
            return .failure(Fault("the text did not change. The app ignored the write and the key events. Do not say it worked.", note: "the text did not change"))
        }
        return .failure(changedOtherwise(from: doc, to: now))
    }

    private func waitForChange(from doc: String, seconds: Double) -> String? {
        var now = ax.textContent(of: element)
        _ = wait(seconds) {
            now = ax.textContent(of: element)
            return now != doc
        }
        return now
    }

    private func done(_ plan: Plan, _ how: String) -> Done {
        let what: String
        switch plan.mode {
        case .replace: what = "The passage was replaced"
        case .insertBefore: what = "The text was inserted before the passage"
        case .insertAfter: what = "The text was inserted after the passage"
        case .select: what = "The passage is selected"
        }
        return Done(how: how, summary: "\(what). The text was read back and is as expected.")
    }

    /// The area that differs, with some text around it, as the app shows it now.
    private func changedOtherwise(from old: String, to now: String) -> Fault {
        let a = old as NSString, b = now as NSString
        var prefix = 0
        while prefix < min(a.length, b.length), a.character(at: prefix) == b.character(at: prefix) { prefix += 1 }
        var suffix = 0
        while suffix < min(a.length, b.length) - prefix, a.character(at: a.length - 1 - suffix) == b.character(at: b.length - 1 - suffix) { suffix += 1 }
        let from = max(0, prefix - Self.contextWidth)
        let to = min(b.length, b.length - suffix + Self.contextWidth)
        let area = b.substring(with: b.rangeOfComposedCharacterSequences(for: NSRange(location: from, length: to - from)))
        let quote = clean(area).replacingOccurrences(of: "\n", with: "\\n")
        return Fault("the app changed the text in another way than asked. The passage reads now: \"\(quote)\". Do not say the edit worked. Read the text again with read_text.",
                     note: "the text reads differently than asked")
    }
}
