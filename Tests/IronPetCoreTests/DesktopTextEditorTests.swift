import XCTest
@testable import IronPetCore

/// A text element with the behaviours the editor has to cope with: an app that takes a selection range, one that does not, one that
/// ignores an Accessibility write, one that ignores keys, and one that changes what it is given.
private final class TextEl {
    var text: String
    var selection = NSRange(location: 0, length: 0)
    var secure = false
    // Behaviours.
    var takesRange = true
    var readsRange = true
    var takesWrite = true
    var takesKeys = true
    var settable: Set<String> = ["AXSelectedText"]
    /// Changes what a write or a key puts in, such as an auto-indent or an autocorrect.
    var mutate: (String) -> String = { $0 }
    /// Runs on the first key event, to move the focus somewhere else.
    var onKey: (() -> Void)?
    /// Runs when a selection range is set.
    var onSelect: (() -> Void)?
    // Record.
    var valueWrites = 0
    var writes: [String] = []
    var typed: [String] = []
    var keys: [String] = []

    init(_ text: String) { self.text = text }

    func replaceSelection(_ new: String) {
        let whole = text as NSString
        text = whole.replacingCharacters(in: selection, with: mutate(new))
        selection = NSRange(location: selection.location + (mutate(new) as NSString).length, length: 0)
    }

    private func clusterEnd(from index: Int) -> Int {
        let whole = text as NSString
        return index >= whole.length ? whole.length : NSMaxRange(whole.rangeOfComposedCharacterSequence(at: index))
    }

    private func clusterStart(before index: Int) -> Int {
        index <= 0 ? 0 : (text as NSString).rangeOfComposedCharacterSequence(at: index - 1).location
    }

    func press(_ label: String) {
        switch label {
        case "left":
            selection = NSRange(location: selection.length > 0 ? selection.location : clusterStart(before: selection.location), length: 0)
        case "right":
            selection = NSRange(location: selection.length > 0 ? NSMaxRange(selection) : clusterEnd(from: selection.location), length: 0)
        case "shift+right":
            selection.length = clusterEnd(from: NSMaxRange(selection)) - selection.location
        case "delete":
            if selection.length == 0 { selection = NSRange(location: clusterStart(before: selection.location), length: selection.location - clusterStart(before: selection.location)) }
            replaceSelection("")
        default: break
        }
    }
}

private final class TextAX: DesktopAX {
    let el: TextEl
    var frontmost = true
    var focused: AnyObject?
    var focusedSecure = false
    var passwordField = TextEl("secret")
    init(_ el: TextEl) { self.el = el; focused = el; passwordField.secure = true }

    var isTrusted: Bool { true }
    var screenRecordingGranted: Bool { true }
    func runningApp(matching query: String) -> CaptureApp? { nil }
    func windows(of app: CaptureApp) -> [DesktopWindowInfo] { [] }
    func read(app: CaptureApp, window: DesktopWindowInfo, budget: CaptureReadBudget) -> DesktopRead? { nil }
    func attributes(of element: DesktopElement) -> AXNode? {
        guard let e = element as? TextEl else { return nil }
        return AXNode(role: "TextArea", subrole: e.secure ? "SecureTextField" : nil, value: e.secure ? nil : e.text)
    }
    func actions(of element: DesktopElement) -> [String] { [] }
    func perform(_ action: String, on element: DesktopElement) -> Bool { false }
    func isSettable(_ attribute: String, on element: DesktopElement) -> Bool { el.settable.contains(attribute) }
    func set(_ attribute: String, to text: String, on element: DesktopElement) -> Bool {
        guard el.settable.contains(attribute) else { return false }
        if attribute == "AXValue" { el.valueWrites += 1; el.text = text; return true }
        el.writes.append(text)
        if el.takesWrite { el.replaceSelection(text) }
        return true
    }
    func focus(_ element: DesktopElement) -> Bool { true }
    func screenshot(of window: DesktopWindowInfo, app: CaptureApp) -> Data? { nil }
    func children(of element: DesktopElement) -> [DesktopElement] { [] }
    func boolean(_ attribute: String, of element: DesktopElement) -> Bool? { nil }
    func setBoolean(_ attribute: String, to value: Bool, on element: DesktopElement) -> Bool { false }
    func isFrontmost(_ app: CaptureApp) -> Bool { frontmost }
    func activate(_ app: CaptureApp) {}
    func focusedElement(of app: CaptureApp) -> DesktopElement? { focused }
    func post(_ stroke: DesktopKeyStroke, to app: CaptureApp) -> Bool {
        el.keys.append(stroke.label)
        if let hook = el.onKey { el.onKey = nil; hook() }
        if el.takesKeys { el.press(stroke.label) }
        return true
    }
    func typeText(_ text: String, to app: CaptureApp) -> Bool {
        el.typed.append(text)
        if let hook = el.onKey { el.onKey = nil; hook() }
        if el.takesKeys { el.replaceSelection(text) }
        return true
    }
    func frame(of element: DesktopElement) -> DesktopRect? { nil }
    func element(at point: DesktopPoint, in app: CaptureApp) -> DesktopElement? { nil }
    func post(_ events: [DesktopMouseEvent], to app: CaptureApp) -> DesktopMouseOutcome { .failed }
    func scroll(_ direction: DesktopScrollDirection, lines: Int, at point: DesktopPoint, to app: CaptureApp) -> DesktopMouseOutcome { .failed }

    func textContent(of element: DesktopElement) -> String? { (element as? TextEl).flatMap { $0.secure ? nil : $0.text } }
    func selectedRange(of element: DesktopElement) -> NSRange? { el.readsRange ? el.selection : nil }
    func setSelectedRange(_ range: NSRange, on element: DesktopElement) -> Bool {
        guard el.takesRange, NSMaxRange(range) <= (el.text as NSString).length else { return false }
        el.selection = range
        el.onSelect?()
        return true
    }
    func selectedText(of element: DesktopElement) -> String? { (el.text as NSString).substring(with: el.selection) }
    func sameElement(_ a: DesktopElement?, _ b: DesktopElement?) -> Bool { a === b }
}

final class DesktopTextEditorTests: XCTestCase {
    private let app = CaptureApp(bundleId: "com.example.notes", name: "Notes", pid: 1)
    private let letter = "Dear team,\nThe review is on Friday at noon. Bring the report.\nThanks,\nAnna"

    private func make(_ text: String, configure: (TextEl, TextAX) -> Void = { _, _ in }) -> (TextEl, TextAX, DesktopTextEditor) {
        let el = TextEl(text)
        let ax = TextAX(el)
        configure(el, ax)
        let editor = DesktopTextEditor(ax: ax, app: app, element: el, settle: { _ in })
        return (el, ax, editor)
    }

    private func failure(_ result: Result<DesktopTextEditor.Done, DesktopTextEditor.Fault>, file: StaticString = #filePath, line: UInt = #line) -> DesktopTextEditor.Fault {
        guard case .failure(let fault) = result else { XCTFail("expected an error", file: file, line: line); return .init("") }
        return fault
    }

    // S1
    func testReplacesOneWordAndNeverWritesTheWholeValue() throws {
        let (el, _, editor) = make(letter) { el, _ in el.settable = ["AXValue", "AXSelectedText"] }
        let done = try editor.edit(find: "Friday", mode: .replace, text: "Monday").get()
        XCTAssertEqual(el.text, letter.replacingOccurrences(of: "Friday", with: "Monday"))
        XCTAssertEqual(el.valueWrites, 0)
        XCTAssertEqual(el.writes, ["Monday"])
        XCTAssertTrue(done.summary.contains("read back"))
    }

    func testReplaceReducesALongPassageToTheWordsThatDiffer() throws {
        let (el, _, editor) = make(letter)
        _ = try editor.edit(find: "The review is on Friday at noon.", mode: .replace, text: "The review is on Monday at noon.").get()
        XCTAssertEqual(el.writes, ["Monday"])
        XCTAssertEqual(el.text, letter.replacingOccurrences(of: "Friday", with: "Monday"))
    }

    func testReduceWidensToWholeWordsAndKeepsOneWord() {
        XCTAssertEqual(DesktopTextEditor.reduce(old: "Friday", new: "Monday").old, "Friday")
        let insertion = DesktopTextEditor.reduce(old: "a b", new: "a X b")
        XCTAssertFalse(insertion.old.isEmpty)
        let ending = DesktopTextEditor.reduce(old: "color", new: "colors")
        XCTAssertEqual(ending.old, "color")
        XCTAssertEqual(ending.new, "colors")
        // A precomposed and a decomposed é differ, and the reduction keeps them apart.
        XCTAssertEqual(DesktopTextEditor.reduce(old: "caf\u{E9}", new: "cafe\u{301}").old, "caf\u{E9}")
    }

    func testReplaceCanDeleteAPassage() throws {
        let (el, _, editor) = make(letter) { el, _ in el.takesWrite = false }
        _ = try editor.edit(find: " Bring the report.", mode: .replace, text: "").get()
        XCTAssertEqual(el.text, letter.replacingOccurrences(of: " Bring the report.", with: ""))
        XCTAssertEqual(el.keys.filter { $0 == "delete" }.count, 1)
        XCTAssertEqual(el.typed, [])
    }

    // S3
    func testMissingTextWritesNothingAndSendsNoKey() {
        let (el, _, editor) = make(letter)
        let fault = failure(editor.edit(find: "Saturday", mode: .replace, text: "Monday"))
        XCTAssertTrue(fault.message.contains("not found"))
        XCTAssertEqual(el.text, letter)
        XCTAssertEqual(el.writes, [])
        XCTAssertEqual(el.keys + el.typed, [])
    }

    // S4
    func testSeveralMatchesWriteNothingAndListTheContext() {
        let text = "one cat, two cat, three cat, four cat, five cat, six cat"
        let (el, _, editor) = make(text)
        let fault = failure(editor.edit(find: "cat", mode: .replace, text: "dog"))
        XCTAssertTrue(fault.message.contains("6 times"), fault.message)
        XCTAssertEqual(fault.message.components(separatedBy: "\n").filter { $0.range(of: #"^\d\. "#, options: .regularExpression) != nil }.count, 5)
        XCTAssertTrue(fault.message.contains("[cat]"))
        XCTAssertFalse(fault.note.contains("one cat"))
        XCTAssertEqual(el.text, text)
        XCTAssertEqual(el.writes + el.typed + el.keys, [])
    }

    func testOverlappingMatchesCount() {
        let (el, _, editor) = make("aaa")
        let fault = failure(editor.edit(find: "aa", mode: .replace, text: "b"))
        XCTAssertTrue(fault.message.contains("2 times"))
        XCTAssertEqual(el.text, "aaa")
    }

    func testEmptyOrUnchangedEditsAreErrors() {
        let (el, _, editor) = make(letter)
        XCTAssertFalse(failure(editor.edit(find: "", mode: .replace, text: "x")).message.isEmpty)
        XCTAssertTrue(failure(editor.edit(find: "Friday", mode: .replace, text: "Friday")).message.contains("same"))
        XCTAssertEqual(el.writes, [])
    }

    // S6
    func testAnAppThatIgnoresTheWriteAndTheKeysIsAnError() {
        let (el, _, editor) = make(letter) { el, _ in el.takesWrite = false; el.takesKeys = false }
        let fault = failure(editor.edit(find: "Friday", mode: .replace, text: "Monday"))
        XCTAssertTrue(fault.message.contains("did not change"), fault.message)
        XCTAssertFalse(fault.message.lowercased().contains("worked.") && !fault.message.contains("Do not say"))
        XCTAssertEqual(el.text, letter)
    }

    // S7
    func testTypesOverTheCheckedSelectionWhenTheWriteIsIgnored() throws {
        let (el, _, editor) = make(letter) { el, _ in el.takesWrite = false }
        let done = try editor.edit(find: "Friday", mode: .replace, text: "Monday").get()
        XCTAssertEqual(el.text, letter.replacingOccurrences(of: "Friday", with: "Monday"))
        XCTAssertEqual(el.typed, ["Monday"])
        XCTAssertTrue(done.how.contains("typed"))
    }

    func testTypesWhenTheElementTakesNoAccessibilityWriteAtAll() throws {
        let (el, _, editor) = make(letter) { el, _ in el.settable = [] }
        _ = try editor.edit(find: "Friday", mode: .replace, text: "Monday").get()
        XCTAssertEqual(el.writes, [])
        XCTAssertEqual(el.typed, ["Monday"])
    }

    // S8
    func testArrowKeysSelectThePassageWhenTheRangeCannotBeSet() throws {
        let (el, _, editor) = make(letter) { el, _ in el.takesRange = false; el.takesWrite = false; el.selection = NSRange(location: 0, length: 0) }
        _ = try editor.edit(find: "Friday", mode: .replace, text: "Monday").get()
        XCTAssertEqual(el.text, letter.replacingOccurrences(of: "Friday", with: "Monday"))
        XCTAssertEqual(el.keys.filter { $0 == "shift+right" }.count, 6)
        XCTAssertEqual(el.keys.filter { $0 == "right" }.count, ("Dear team,\nThe review is on " as NSString).length)
    }

    func testNothingIsTypedWhenTheArrowKeysSelectSomethingElse() {
        // The app drops every other right arrow, so the caret ends up short of the passage.
        let (el, _, editor) = make(letter) { el, _ in el.takesRange = false; el.takesWrite = false; el.takesKeys = false }
        let fault = failure(editor.edit(find: "Friday", mode: .replace, text: "Monday"))
        XCTAssertTrue(fault.message.contains("nothing was typed"), fault.message)
        XCTAssertEqual(el.typed, [])
        XCTAssertFalse(el.keys.contains("delete"))
        XCTAssertEqual(el.text, letter)
    }

    func testAPassageTooFarForArrowKeysAsksToClickNearIt() {
        let far = String(repeating: "x ", count: 400) + "target"
        let (el, _, editor) = make(far) { el, _ in el.takesRange = false }
        let fault = failure(editor.edit(find: "target", mode: .replace, text: "goal"))
        XCTAssertTrue(fault.message.contains("Click near the passage"))
        XCTAssertEqual(el.keys, [])
    }

    func testWithoutAReadableCaretTheArrowRouteIsRefused() {
        let (el, _, editor) = make(letter) { el, _ in el.takesRange = false; el.readsRange = false }
        let fault = failure(editor.edit(find: "Friday", mode: .replace, text: "Monday"))
        XCTAssertTrue(fault.message.contains("Click just before"))
        XCTAssertEqual(el.keys + el.typed, [])
    }

    // S9
    func testAnAppThatChangesTheTextInAnotherWayIsAnErrorThatQuotesIt() {
        let (el, _, editor) = make(letter) { el, _ in el.mutate = { $0.uppercased() } }
        let fault = failure(editor.edit(find: "Friday", mode: .replace, text: "Monday"))
        XCTAssertTrue(fault.message.contains("MONDAY"), fault.message)
        XCTAssertFalse(fault.note.contains("MONDAY"))
        XCTAssertEqual(el.valueWrites, 0)
    }

    // S10
    func testInsertBeforeAfterAndSelect() throws {
        var (el, _, editor) = make(letter)
        _ = try editor.edit(find: "Bring the report.", mode: .insertBefore, text: "Please ").get()
        XCTAssertEqual(el.text, letter.replacingOccurrences(of: "Bring the report.", with: "Please Bring the report."))
        (el, _, editor) = make(letter)
        _ = try editor.edit(find: "Thanks,", mode: .insertAfter, text: " again").get()
        XCTAssertEqual(el.text, letter.replacingOccurrences(of: "Thanks,", with: "Thanks, again"))
        (el, _, editor) = make(letter)
        _ = try editor.edit(find: "Friday", mode: .select, text: "").get()
        XCTAssertEqual(el.text, letter)
        XCTAssertEqual(el.selection, NSRange(location: (letter as NSString).range(of: "Friday").location, length: 6))
        XCTAssertEqual(el.writes + el.typed + el.keys, [])
    }

    func testInsertByArrowKeysAndByTypingWhenTheRangeIsUnreadable() throws {
        let (el, _, editor) = make(letter) { el, _ in el.takesRange = false; el.takesWrite = false }
        _ = try editor.edit(find: "Thanks,", mode: .insertAfter, text: " again").get()
        XCTAssertEqual(el.text, letter.replacingOccurrences(of: "Thanks,", with: "Thanks, again"))
    }

    // Keys only while the focus is right.
    func testNoKeyIsSentWhenTheAppIsNotInFront() {
        let (el, ax, editor) = make(letter) { el, _ in el.takesWrite = false }
        ax.frontmost = false
        let fault = failure(editor.edit(find: "Friday", mode: .replace, text: "Monday"))
        XCTAssertTrue(fault.message.contains("not in front"))
        XCTAssertEqual(el.typed + el.keys, [])
    }

    func testNoKeyIsSentWhenTheFocusMovesToAPasswordFieldBeforeTyping() {
        let (el, ax, editor) = make(letter) { el, ax in el.takesWrite = false; el.takesRange = false }
        el.onKey = { ax.focused = ax.passwordField }
        let fault = failure(editor.edit(find: "Friday", mode: .replace, text: "Monday"))
        XCTAssertTrue(fault.message.contains("password") || fault.message.contains("focus"), fault.message)
        XCTAssertEqual(el.typed, [])
    }

    func testAPasswordFieldIsNeverRead() {
        let (_, _, editor) = make(letter)
        let secret = TextEl("hunter2")
        secret.secure = true
        let ax = TextAX(secret)
        let guarded = DesktopTextEditor(ax: ax, app: app, element: secret, settle: { _ in })
        if case .success = guarded.read() { XCTFail("read a password field") }
        if case .success = guarded.edit(find: "hunter2", mode: .replace, text: "x") { XCTFail("edited a password field") }
        XCTAssertEqual(secret.text, "hunter2")
        _ = editor
    }

    func testAChangeBetweenReadingAndWritingStopsTheEdit() {
        let (el, _, editor) = make(letter) { el, _ in
            // The app reflows its text when the selection is set.
            el.onSelect = { el.text = el.text.replacingOccurrences(of: "Dear", with: "Dean") }
        }
        let fault = failure(editor.edit(find: "Friday", mode: .replace, text: "Monday"))
        XCTAssertTrue(fault.message.contains("changed while"), fault.message)
        XCTAssertEqual(el.writes + el.typed + el.keys, [])
    }

    func testALineBreakThatCouldSendIsRefusedBeforeTyping() {
        let el = TextEl(letter)
        el.takesWrite = false
        let ax = TextAX(el)
        let editor = DesktopTextEditor(ax: ax, app: app, element: el, settle: { _ in }, reviewTyped: { _ in "the new text has a line break" })
        let fault = failure(editor.edit(find: "Friday", mode: .replace, text: "Mon\nday"))
        XCTAssertTrue(fault.message.contains("line break"))
        XCTAssertEqual(el.typed + el.keys, [])
    }

    // Reading.
    func testReadReturnsPiecesWithAnOffset() throws {
        let long = String(repeating: "word ", count: 5_000)
        let (_, _, editor) = make(long)
        let first = try editor.read().get()
        XCTAssertEqual(first.text.utf16.count, DesktopTextEditor.readLimit)
        let second = try editor.read(offset: try XCTUnwrap(first.next)).get()
        XCTAssertEqual(second.offset, first.text.utf16.count)
        XCTAssertEqual(first.total, long.utf16.count)
        XCTAssertNotNil(second.next)
        XCTAssertNil(try editor.read(offset: 24_000).get().next)
    }
}
