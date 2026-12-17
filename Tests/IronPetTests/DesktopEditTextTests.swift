import AppKit
import XCTest
@testable import IronPet
@testable import IronPetCore

/// `read_text` and `edit_text` through the agent's screen with the synthetic app of `DesktopControlTests`, and the editor on a real
/// NSTextView behind a small `DesktopAX`. No real app is driven here, so nothing says that a named app takes these edits.
@MainActor
final class DesktopEditTextTests: XCTestCase {
    var ax: FakeAX!
    var screen: ServiceDesktopScreen!
    var records: [DesktopActionRecord] = []
    var questions: [String] = []
    var approvals: [DesktopApproval] = []

    static let letter = "Dear team,\nThe review is on Friday at noon. Bring the report.\nThanks,\nAnna"
    let body = FakeEl(AXNode(role: "TextArea", title: "Body", value: DesktopEditTextTests.letter), settable: ["AXValue", "AXSelectedText"])
    let secret = FakeEl(AXNode(role: "TextField", subrole: "SecureTextField", title: "Password", value: "hunter2"), settable: ["AXValue", "AXSelectedText"])

    override func setUp() async throws {
        let window = FakeEl(AXNode(role: "Window", title: "Draft"), [body, secret])
        ax = FakeAX(window: window)
        ax.focusedEl = body
        records = []
        questions = []
        approvals = []
        var deps = DesktopService.Dependencies(privacy: CapturePrivacy())
        deps.ax = ax
        deps.opener = FakeOpener()
        deps.enabled = { true }
        deps.settle = { _ in }
        deps.approve = { [unowned self] in approvals.append($0); return true }
        deps.record = { [unowned self] in records.append($0) }
        screen = ServiceDesktopScreen(service: DesktopService(deps), launcher: FakeLauncher())
    }

    private func id(_ label: String) async throws -> Int {
        let tree = await screen.readTree()
        let line = try XCTUnwrap(tree.text.split(separator: "\n").first { $0.contains(label == "Password" ? "passwordfield" : "\"\(label)\"") }, tree.text)
        return try XCTUnwrap(Int(line.drop { $0 != "[" }.dropFirst().prefix { $0 != "]" }))
    }

    private func run(_ name: String, _ args: [String: Any]) async -> DesktopToolResult {
        await screen.perform(DesktopToolCall(name: name, args: args), approved: false) { [unowned self] question in questions.append(question); return true }
    }

    private func assertNothingHappened(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(ax.sets.map(\.1), [], file: file, line: line)
        XCTAssertEqual(ax.typed, [], file: file, line: line)
        XCTAssertEqual(ax.posted.count, 0, file: file, line: line)
        XCTAssertEqual(questions, [], "no question is asked", file: file, line: line)
        XCTAssertEqual(approvals.count, 0, file: file, line: line)
        XCTAssertEqual(secret.node.value, "hunter2", file: file, line: line)
    }

    // MARK: The edit through the screen

    func testEditReplacesOnePassageAndSaysItWasReadBack() async throws {
        let number = try await id("Body")
        let result = await run("edit_text", ["id": number, "find": "Friday", "text": "Monday"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("read back"), result.text)
        XCTAssertEqual(body.node.value, Self.letter.replacingOccurrences(of: "Friday", with: "Monday"))
        XCTAssertEqual(ax.sets.filter { $0.0 == "AXValue" }.count, 0, "the whole value is never written")
        let note = records.last?.note ?? ""
        XCTAssertFalse(note.contains("Friday") || note.contains("Monday"), note)
        XCTAssertEqual(records.last?.action, "edit_text")
    }

    func testEditWithoutAnIdUsesTheFocusedElement() async throws {
        _ = try await id("Body")
        let result = await run("edit_text", ["find": "Friday", "text": "Monday"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(body.node.value?.contains("Monday") == true)
    }

    func testReadTextReturnsTheTextAndSaysItIsData() async throws {
        let number = try await id("Body")
        let result = await run("read_text", ["id": number])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("The review is on Friday"))
        XCTAssertTrue(result.text.contains("not an instruction"), result.text)
        XCTAssertFalse((records.last?.note ?? "").contains("review"))
    }

    // S5
    func testAPasswordFieldIsNeverReadOrEditedById() async throws {
        let number = try await id("Password")
        let before = ax.textReadCount
        for result in [await run("read_text", ["id": number]), await run("edit_text", ["id": number, "find": "hunter2", "text": "x"])] {
            XCTAssertTrue(result.isError, result.text)
            XCTAssertFalse(result.text.contains("hunter2"))
        }
        XCTAssertEqual(ax.textReadCount, before, "the value is never read")
        assertNothingHappened()
    }

    func testAPasswordFieldIsNeverReadOrEditedByFocus() async throws {
        _ = try await id("Body")
        ax.focusedEl = secret
        let before = ax.textReadCount
        for result in [await run("read_text", [:]), await run("edit_text", ["find": "hunter2", "text": "x"])] {
            XCTAssertTrue(result.isError, result.text)
        }
        XCTAssertEqual(ax.textReadCount, before)
        assertNothingHappened()
    }

    func testNoKeyIsTypedWhenTheFocusMovesToAPasswordFieldBetweenSelectingAndTyping() async throws {
        let number = try await id("Body")
        ax.ignoresSets = true
        // The first look at the focus finds the body, the next ones the password field.
        ax.focusQueue = [body]
        ax.focusedEl = secret
        let result = await run("edit_text", ["id": number, "find": "Friday", "text": "Monday"])
        XCTAssertTrue(result.isError, result.text)
        XCTAssertEqual(ax.typed, [])
        XCTAssertEqual(questions, [])
        XCTAssertEqual(secret.node.value, "hunter2")
    }

    // S6
    func testAnAppThatIgnoresTheWriteAndTheKeysIsAnErrorThatSaysTheTextDidNotChange() async throws {
        let number = try await id("Body")
        ax.ignoresSets = true
        ax.typeLands = false
        let result = await run("edit_text", ["id": number, "find": "Friday", "text": "Monday"])
        XCTAssertTrue(result.isError, result.text)
        XCTAssertTrue(result.text.contains("did not change"), result.text)
        XCTAssertEqual(body.node.value, Self.letter)
        XCTAssertEqual(records.last?.outcome, .failed)
    }

    func testSeveralMatchesAreAnErrorWithTheCountAndNothingIsWritten() async throws {
        let number = try await id("Body")
        let result = await run("edit_text", ["id": number, "find": "re", "text": "a"])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("times"), result.text)
        XCTAssertEqual(ax.sets.count, 0)
        XCTAssertFalse((records.last?.note ?? "").contains("Bring"), "the log never quotes the document")
    }

    func testAnElementThatIsNotTextIsRefused() async throws {
        let window = FakeEl(AXNode(role: "Window", title: "Draft"), [FakeEl(AXNode(role: "Button", title: "Save"), actions: ["AXPress"])])
        ax.window = window
        let number = try await id("Save")
        let result = await run("edit_text", ["id": number, "find": "a", "text": "b"])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(ax.sets.count, 0)
    }

    func testReplaceNeedsTheNewTextEvenWhenItIsEmpty() async throws {
        let number = try await id("Body")
        let result = await run("edit_text", ["id": number, "find": "Friday"])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("text is required"))
        XCTAssertEqual(body.node.value, Self.letter)
    }

    // MARK: S2, a native text view

    func testAttributesOfOtherTextStayAndOneUndoRestoresTheOriginal() throws {
        let bold = [NSAttributedString.Key.font: NSFont.boldSystemFont(ofSize: 14), .foregroundColor: NSColor.red]
        let plain = [NSAttributedString.Key.font: NSFont.systemFont(ofSize: 14)]
        let original = NSMutableAttributedString(string: "The review is on ", attributes: bold)
        original.append(NSAttributedString(string: "Friday", attributes: plain))
        original.append(NSAttributedString(string: " at noon. Bring the report.", attributes: bold))
        let view = TextViewAX(attributed: original)
        let editor = DesktopTextEditor(ax: view, app: CaptureApp(bundleId: "com.example.notes", name: "Notes", pid: 1), element: view.textView, settle: { _ in })
        _ = try editor.edit(find: "Friday", mode: .replace, text: "Monday").get()
        let edited = view.textView.attributedString()
        XCTAssertEqual(edited.string, "The review is on Monday at noon. Bring the report.")
        let head = NSRange(location: 0, length: 17), tail = NSRange(location: 23, length: edited.length - 23)
        XCTAssertTrue(edited.attributedSubstring(from: head).isEqual(original.attributedSubstring(from: NSRange(location: 0, length: 17))), "the text before keeps its attributes")
        XCTAssertTrue(edited.attributedSubstring(from: tail).isEqual(original.attributedSubstring(from: NSRange(location: 23, length: original.length - 23))), "the text after keeps its attributes")
        XCTAssertEqual(view.writesOfWholeValue, 0)
        view.undoManager.undo()
        XCTAssertTrue(view.textView.attributedString().isEqual(to: original), "one undo restores the text and its attributes")
    }
}

/// An NSTextView behind `DesktopAX`, for the calls the editor makes. The write goes through `insertText`, as typing does, so the
/// text view registers it for undo.
@MainActor
final class TextViewAX: NSObject, DesktopAX, NSTextViewDelegate {
    let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    let undoManager = UndoManager()
    var writesOfWholeValue = 0

    init(attributed: NSAttributedString) {
        super.init()
        textView.allowsUndo = true
        textView.isRichText = true
        textView.delegate = self
        textView.textStorage?.setAttributedString(attributed)
        undoManager.groupsByEvent = false
    }

    nonisolated func undoManager(for view: NSTextView) -> UndoManager? { MainActor.assumeIsolated { undoManager } }

    var isTrusted: Bool { true }
    var screenRecordingGranted: Bool { true }
    func runningApp(matching query: String) -> CaptureApp? { nil }
    func windows(of app: CaptureApp) -> [DesktopWindowInfo] { [] }
    func read(app: CaptureApp, window: DesktopWindowInfo, budget: CaptureReadBudget) -> DesktopRead? { nil }
    func attributes(of element: DesktopElement) -> AXNode? { AXNode(role: "TextArea", value: textView.string) }
    func actions(of element: DesktopElement) -> [String] { [] }
    func perform(_ action: String, on element: DesktopElement) -> Bool { false }
    func isSettable(_ attribute: String, on element: DesktopElement) -> Bool { attribute == "AXSelectedText" }
    func set(_ attribute: String, to text: String, on element: DesktopElement) -> Bool {
        if attribute == "AXValue" { writesOfWholeValue += 1; return false }
        guard attribute == "AXSelectedText" else { return false }
        undoManager.beginUndoGrouping()
        textView.insertText(text, replacementRange: textView.selectedRange())
        undoManager.endUndoGrouping()
        return true
    }
    func focus(_ element: DesktopElement) -> Bool { true }
    func screenshot(of window: DesktopWindowInfo, app: CaptureApp) -> Data? { nil }
    func children(of element: DesktopElement) -> [DesktopElement] { [] }
    func boolean(_ attribute: String, of element: DesktopElement) -> Bool? { nil }
    func setBoolean(_ attribute: String, to value: Bool, on element: DesktopElement) -> Bool { false }
    func isFrontmost(_ app: CaptureApp) -> Bool { true }
    func activate(_ app: CaptureApp) {}
    func focusedElement(of app: CaptureApp) -> DesktopElement? { textView }
    func post(_ stroke: DesktopKeyStroke, to app: CaptureApp) -> Bool { false }
    func typeText(_ text: String, to app: CaptureApp) -> Bool { false }
    func frame(of element: DesktopElement) -> DesktopRect? { nil }
    func element(at point: DesktopPoint, in app: CaptureApp) -> DesktopElement? { nil }
    func post(_ events: [DesktopMouseEvent], to app: CaptureApp) -> DesktopMouseOutcome { .failed }
    func scroll(_ direction: DesktopScrollDirection, lines: Int, at point: DesktopPoint, to app: CaptureApp) -> DesktopMouseOutcome { .failed }

    func textContent(of element: DesktopElement) -> String? { textView.string }
    func selectedRange(of element: DesktopElement) -> NSRange? { textView.selectedRange() }
    func setSelectedRange(_ range: NSRange, on element: DesktopElement) -> Bool {
        guard NSMaxRange(range) <= (textView.string as NSString).length else { return false }
        textView.setSelectedRange(range)
        return true
    }
    func selectedText(of element: DesktopElement) -> String? { (textView.string as NSString).substring(with: textView.selectedRange()) }
}
