import XCTest
@testable import IronPetCore

/// The pieces of the desktop agent that need no screen and no model: the fast path, the confirmation rules, the answer, the
/// timing table, the input guard and the tree text.
final class DesktopAgentParsingTests: XCTestCase {
    // MARK: Fast path (S1)

    private func parse(_ text: String, apps: Set<String> = ["safari"], last: [DesktopToolCall] = []) -> [DesktopToolCall]? {
        DesktopFastPath(appExists: { apps.contains($0.lowercased()) }).parse(text, last: last)
    }

    func testScrollPhrasesBecomeOneScrollCallWithoutAModel() throws {
        let down = try XCTUnwrap(parse("Scroll down."))
        XCTAssertEqual(down.map(\.name), ["scroll"])
        XCTAssertEqual(down[0].args["direction"] as? String, "down")
        XCTAssertEqual(down[0].args["amount"] as? Double, 1)
        XCTAssertEqual(try XCTUnwrap(parse("please scroll up a bit"))[0].args["amount"] as? Double, 0.4)
        XCTAssertEqual(try XCTUnwrap(parse("scroll down a lot"))[0].args["amount"] as? Double, 3)
        XCTAssertEqual(try XCTUnwrap(parse("Page down"))[0].args["direction"] as? String, "down")
    }

    func testKeyPhrasesBecomeKeyCalls() throws {
        XCTAssertEqual(try XCTUnwrap(parse("new tab"))[0].args["combo"] as? String, "cmd+t")
        XCTAssertEqual(try XCTUnwrap(parse("Go back"))[0].args["combo"] as? String, "cmd+[")
        XCTAssertEqual(try XCTUnwrap(parse("scroll to the top"))[0].args["combo"] as? String, "cmd+up")
        XCTAssertEqual(try XCTUnwrap(parse("press command shift t"))[0].args["combo"] as? String, "cmd+shift+t")
        XCTAssertEqual(try XCTUnwrap(parse("press control tab"))[0].args["combo"] as? String, "ctrl+tab")
    }

    func testOpenPhrasesNeedAnInstalledAppOrADomain() throws {
        XCTAssertEqual(try XCTUnwrap(parse("open Safari")).map(\.name), ["open_app"])
        XCTAssertEqual(try XCTUnwrap(parse("open apple dot com"))[0].args["url"] as? String, "apple.com")
        XCTAssertEqual(try XCTUnwrap(parse("go to github.com"))[0].name, "open_url")
        XCTAssertNil(parse("open Photoshop"), "an app that is not installed goes to the model")
        XCTAssertNil(parse("open Safari and go to apple.com"), "two steps go to the model")
        XCTAssertNil(parse("go to Safari"), "go to is only for addresses")
    }

    func testAnythingElseNeedsTheModel() {
        XCTAssertNil(parse("approve this pull request"))
        XCTAssertNil(parse(""))
        XCTAssertNil(parse("again"), "nothing to repeat yet")
    }

    func testAgainRepeatsTheLastCalls() throws {
        let last = [DesktopToolCall(name: "scroll", args: ["direction": "down"])]
        XCTAssertEqual(try XCTUnwrap(parse("do it again", last: last)).map(\.name), ["scroll"])
        XCTAssertTrue(DesktopFastPath.isAgain("Again."))
        XCTAssertFalse(DesktopFastPath.isAgain("scroll down"))
    }

    // MARK: Confirmation (S2)

    private func reason(_ name: String, _ label: String = "", args: [String: Any] = [:], secure: Bool = false) -> String? {
        DesktopConfirmation.reason(for: DesktopToolCall(name: name, args: args), label: label, secure: secure)
    }

    func testButtonsThatSendDeletePayOrSubmitAsk() {
        for label in ["Submit review", "Send", "Delete", "Pay", "Pay now", "Place order", "Remove from cart", "Unsubscribe", "Empty trash", "Buy", "Check out"] {
            XCTAssertNotNil(reason("press", label), label)
            XCTAssertNotNil(reason("click", label), label)
        }
    }

    func testOrdinaryButtonsDoNotAsk() {
        for label in ["Cancel", "Save draft", "Reviewers", "Files changed", "Comment", ""] {
            XCTAssertNil(reason("press", label), label)
        }
        XCTAssertNil(reason("scroll"))
        XCTAssertNil(reason("key", args: ["combo": "cmd+t"]))
    }

    func testAPasswordFieldAndTheModelsFlagAsk() {
        XCTAssertNotNil(reason("set_value", "Password", args: ["text": "x"], secure: true))
        XCTAssertNotNil(reason("type_text", args: ["text": "x"], secure: true))
        XCTAssertNotNil(reason("press", "Looks harmless", args: ["needs_confirmation": true]))
        XCTAssertNil(reason("press", "Looks harmless", args: ["needs_confirmation": false]))
    }

    func testKeysThatSendOrDeleteAsk() {
        XCTAssertNotNil(reason("key", args: ["combo": "cmd+return"]))
        XCTAssertNotNil(reason("key", args: ["combo": "Cmd + Delete"]))
        XCTAssertNil(reason("key", args: ["combo": "return"]))
    }

    func testTheWordListIncludesEverythingTheDesktopToolsAskAbout() {
        for word in ["send", "pay", "delete", "submit", "buy", "purchase", "check out", "transfer"] {
            XCTAssertNotNil(DesktopSafety.riskyVerb(in: word), word)
            XCTAssertNotNil(DesktopConfirmation.riskyWord(in: word), word)
        }
    }

    func testOnlyAClearYesContinues() {
        for yes in ["yes", "Yes.", "yeah", "Okay", "go ahead", "do it", "yes please"] { XCTAssertTrue(DesktopAnswer.isYes(yes), yes) }
        for no in ["no", "stop", "cancel", "", "maybe", "yes but not that one", "I don't know"] { XCTAssertFalse(DesktopAnswer.isYes(no), no) }
    }

    func testTheQuestionNamesWhatWillHappen() {
        XCTAssertEqual(DesktopConfirmation.question(for: DesktopToolCall(name: "press"), label: "Submit review", secure: false), "Press \"Submit review\"?")
        XCTAssertEqual(DesktopConfirmation.question(for: DesktopToolCall(name: "set_value", args: ["text": "hunter2"]), label: "Password", secure: true),
                       "Type into a password field?")
    }

    // MARK: Timing (S5)

    func testTheTableListsEveryRowAndBothTotals() {
        var now = Date(timeIntervalSince1970: 1_000)
        let timing = DesktopTiming(started: now, clock: { now })
        timing.add("listen", ms: 2_400, note: "includes the 0.9 s end pause")
        timing.add("transcribe", ms: 180)
        timing.add("model → 1st action (turn 1)", ms: 650, note: "press")
        timing.add("action press", ms: 40, note: "AXPress")
        timing.add("tree read", ms: 55, note: "42 elements")
        now = now.addingTimeInterval(3.5)
        timing.lastWord = now.addingTimeInterval(-1.0)
        let table = timing.table(path: "Anthropic claude-haiku-5-5", result: "Done.")
        for expected in ["Desktop agent request [Anthropic claude-haiku-5-5]", "listen", "transcribe", "model → 1st action (turn 1)", "action press", "AXPress",
                         "tree read", "42 elements", "total (from shortcut)", "3500", "total (from last word)", "1000", "result: Done."] {
            XCTAssertTrue(table.contains(expected), "\(expected) is missing from:\n\(table)")
        }
    }

    func testAFastPathTableHasNoModelRows() {
        let timing = DesktopTiming()
        timing.add("action scroll", ms: 12, note: "wheel events")
        let table = timing.table(path: "fast path, no model call", result: "Done.")
        XCTAssertTrue(table.contains("fast path, no model call"))
        XCTAssertFalse(table.contains("model →"))
        XCTAssertFalse(table.contains("from last word"), "a typed request has no last word")
    }

    // MARK: Input guard (S4)

    func testAKeyOrAClickPausesARunningRequest() {
        var guardian = DesktopInputGuard()
        let now = Date()
        XCTAssertEqual(guardian.handle(.key(code: 0), at: now, running: true, confirming: false), .pause)
        XCTAssertEqual(guardian.handle(.mouseDown, at: now, running: true, confirming: false), .pause)
        XCTAssertEqual(guardian.handle(.scroll, at: now, running: true, confirming: false), .pause)
        XCTAssertEqual(guardian.handle(.key(code: 0), at: now, running: false, confirming: false), .none, "nothing runs, nothing to pause")
    }

    func testASmallPointerMoveIsIgnoredAndALargeOneAddsUp() {
        var guardian = DesktopInputGuard()
        let now = Date()
        XCTAssertEqual(guardian.handle(.mouseMoved(distance: 10), at: now, running: true, confirming: false), .none)
        XCTAssertEqual(guardian.handle(.mouseMoved(distance: 20), at: now, running: true, confirming: false), .none)
        XCTAssertEqual(guardian.handle(.mouseMoved(distance: 20), at: now, running: true, confirming: false), .pause)
    }

    func testNothingPausesWhileAQuestionIsAsked() {
        var guardian = DesktopInputGuard()
        XCTAssertEqual(guardian.handle(.key(code: 0), at: Date(), running: true, confirming: true), .none)
        XCTAssertEqual(guardian.handle(.mouseDown, at: Date(), running: true, confirming: true), .none)
    }

    func testEscapeTwiceStopsAndOnceDoesNot() {
        var guardian = DesktopInputGuard()
        let now = Date()
        XCTAssertEqual(guardian.handle(.key(code: 53), at: now, running: true, confirming: false), .none, "the first Esc does not pause")
        XCTAssertEqual(guardian.handle(.key(code: 53), at: now.addingTimeInterval(0.3), running: true, confirming: false), .stop)
        XCTAssertEqual(guardian.handle(.key(code: 53), at: now.addingTimeInterval(5), running: true, confirming: false), .none, "too slow")
        XCTAssertEqual(guardian.handle(.key(code: 53), at: now.addingTimeInterval(5.2), running: true, confirming: true), .stop, "also while a question waits")
    }

    // MARK: Tree text

    private func tree() -> AXNode {
        AXNode(role: "Window", title: "PR", children: [
            AXNode(role: "Toolbar", children: [
                AXNode(role: "Button", title: "Back"),
                AXNode(role: "Button", title: "Review changes"),
            ]),
            AXNode(role: "StaticText", value: "Fix the parser"),
            AXNode(role: "TextField", subrole: "SecureTextField", value: "hunter2"),
            AXNode(role: "Group", children: [AXNode(role: "Button", title: "Back")]),
        ])
    }

    func testIdsStayTheSameWhenTheWindowIsReadAgain() {
        let registry = DesktopIdRegistry()
        let first = DesktopTreeText.render(tree(), app: "Chrome", window: "PR", registry: registry)
        var changed = tree()
        changed.children.insert(AXNode(role: "Button", title: "New banner"), at: 0)
        let second = DesktopTreeText.render(changed, app: "Chrome", window: "PR", registry: registry)
        let before = first.items.values.first { $0.label == "Review changes" }?.id
        let after = second.items.values.first { $0.label == "Review changes" }?.id
        XCTAssertNotNil(before)
        XCTAssertEqual(before, after, "an element keeps its id")
        XCTAssertEqual(second.items.values.first { $0.label == "New banner" }?.id, (first.items.keys.max() ?? 0) + 1, "a new element gets the next number")
    }

    func testTwoIdenticalElementsGetTwoIds() {
        let rendered = DesktopTreeText.render(tree(), app: "Chrome", window: "PR", registry: DesktopIdRegistry())
        let backs = rendered.items.values.filter { $0.label == "Back" }
        XCTAssertEqual(backs.count, 2)
        XCTAssertEqual(Set(backs.map(\.id)).count, 2)
    }

    func testAPasswordFieldIsListedWithoutItsValueAndMarkedSecure() {
        let rendered = DesktopTreeText.render(tree(), app: "Chrome", window: "PR", registry: DesktopIdRegistry())
        XCTAssertFalse(rendered.text.contains("hunter2"))
        XCTAssertTrue(rendered.items.values.contains { $0.secure })
        XCTAssertTrue(rendered.text.contains("passwordfield"), rendered.text)
    }

    func testTheTextNamesTheAppTheWindowAndEveryActionableElement() {
        let rendered = DesktopTreeText.render(tree(), app: "Chrome", window: "PR", registry: DesktopIdRegistry())
        XCTAssertTrue(rendered.text.hasPrefix("Frontmost app: Chrome\nWindow: \"PR\"\n"))
        XCTAssertTrue(rendered.text.contains("button \"Review changes\""))
        XCTAssertTrue(rendered.text.contains("statictext \"Fix the parser\""))
        XCTAssertEqual(rendered.lineCount, rendered.text.split(separator: "\n").count - 2)
    }

    func testAnEmptyWindowSaysSo() {
        let rendered = DesktopTreeText.render(AXNode(role: "Window"), app: "Canvas", window: "", registry: DesktopIdRegistry())
        XCTAssertTrue(rendered.text.contains("no readable elements"))
        XCTAssertEqual(rendered.lineCount, 0)
    }

    func testTheLineCapTrimsALongTree() {
        let rows = (0..<400).map { AXNode(role: "Button", title: "Item \($0)") }
        let rendered = DesktopTreeText.render(AXNode(role: "Window", children: rows), app: "A", window: "", registry: DesktopIdRegistry())
        XCTAssertEqual(rendered.lineCount, 260)
        XCTAssertTrue(rendered.text.hasSuffix("(tree trimmed)"))
    }
}
