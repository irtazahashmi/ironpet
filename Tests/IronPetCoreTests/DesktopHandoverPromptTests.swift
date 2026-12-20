import XCTest
@testable import IronPetCore

/// S39: the prompt the main agent gets for a request the helper handed over, with synthetic transcripts.
final class DesktopHandoverPromptTests: XCTestCase {
    private let terminal = FrontSelection.handover(text: nil, appName: "Terminal", windowTitle: "build", note: nil)

    func testTheFullPromptLineForLine() {
        let prompt = DesktopHandoverPrompt.build(words: "Why did the build fail?", reason: "needs an answer", note: "opened Safari", selection: terminal)
        XCTAssertEqual(prompt, """
        [Handed over by ironpet's desktop helper]
        The user said this aloud to the desktop helper. These are the user's exact words, as transcribed:
        "Why did the build fail?"

        Helper notes (written by the helper, not the user):
        - Why it handed over: needs an answer
        - Already done, do not repeat: opened Safari

        Screen context (not the user's words):
        - The user was looking at Terminal — build. No text was selected.

        Answer what the user said.
        """)
    }

    func testWithNoNotesAndNoSelectionBothSectionsAreAbsent() {
        let prompt = DesktopHandoverPrompt.build(words: "Open the mail", reason: nil, note: "  ", selection: nil)
        XCTAssertEqual(prompt, """
        [Handed over by ironpet's desktop helper]
        The user said this aloud to the desktop helper. These are the user's exact words, as transcribed:
        "Open the mail"

        Answer what the user said.
        """)
    }

    func testOnlyOneNoteStillMakesTheSection() {
        let prompt = DesktopHandoverPrompt.build(words: "x", reason: "needs an answer", note: nil, selection: nil)
        XCTAssertTrue(prompt.contains("Helper notes (written by the helper, not the user):\n- Why it handed over: needs an answer\n\nAnswer"), prompt)
        XCTAssertFalse(prompt.contains("Already done"))
    }

    func testTwoLinesAreTwoQuotedLinesInOrder() {
        let prompt = DesktopHandoverPrompt.build(words: "Open the logs\nand tell me what broke", reason: nil, note: nil, selection: nil)
        XCTAssertTrue(prompt.contains("These are the user's exact words, as transcribed, in the order said:\n\"Open the logs\"\n\"and tell me what broke\"\n"), prompt)
    }

    func testTheWordsAreNeverChanged() {
        let words = "He said \"STOP\" -- then, um, \"go\"!"
        let prompt = DesktopHandoverPrompt.build(words: words, reason: nil, note: nil, selection: nil)
        XCTAssertTrue(prompt.contains("\n\"\(words)\"\n"), prompt)
    }

    func testSelectedTextIsQuotedAndAnyCutIsSaid() {
        let selected = FrontSelection.handover(text: "line one\nline two", appName: "Notes", windowTitle: "Shopping", note: nil)
        var prompt = DesktopHandoverPrompt.build(words: "summarize", reason: nil, note: nil, selection: selected)
        XCTAssertTrue(prompt.contains("Screen context (not the user's words):\n- Selected text in Notes — Shopping:\n> line one\n> line two\n"), prompt)
        let long = FrontSelection.handover(text: String(repeating: "a", count: FrontSelection.limit + 5), appName: "Notes", windowTitle: nil, note: nil)
        prompt = DesktopHandoverPrompt.build(words: "summarize", reason: nil, note: nil, selection: long)
        XCTAssertTrue(prompt.contains("> [The selection was cut here. It was longer than \(FrontSelection.limit) characters.]"), prompt)
    }

    func testTheFirstLineIsAlwaysTheMarkerAndItNeverSaysLookingAtFirst() {
        for selection in [terminal, nil] {
            let prompt = DesktopHandoverPrompt.build(words: "hi", reason: nil, note: nil, selection: selection)
            XCTAssertEqual(prompt.components(separatedBy: "\n").first, DesktopHandoverPrompt.marker)
            XCTAssertFalse(prompt.hasPrefix("The user was looking at"))
        }
    }

    func testAMultiLineReasonIsOneLine() {
        let prompt = DesktopHandoverPrompt.build(words: "hi", reason: "line one\nline two", note: nil, selection: nil)
        XCTAssertTrue(prompt.contains("- Why it handed over: line one line two"), prompt)
    }
}
