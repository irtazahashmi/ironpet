import XCTest
@testable import IronPetCore

final class DesktopEndingTests: XCTestCase {
    func steps() -> DesktopSteps {
        var steps = DesktopSteps()
        _ = steps.apply(["items": ["milk", "butter", "eggs", "flour"], "done": [1, 2, 3], "current": 4])
        return steps
    }

    func testAStuckRequestNamesTheStepTheLastActionAndWhatIsDone() {
        let text = DesktopEnding.make(.stuck(why: "nothing changed on screen"), steps: steps(), recent: ["Pressing “Add flour”"], lastText: "")
        XCTAssertEqual(text.headline, "Stuck at 4 of 4: flour")
        XCTAssertTrue(text.summary.hasPrefix("Stopped because nothing changed on screen: "), text.summary)
        XCTAssertTrue(text.summary.contains("The last action was: Pressing “Add flour”"), text.summary)
        XCTAssertTrue(text.summary.contains("3 of 4 done: milk, butter, eggs"), text.summary)
        XCTAssertTrue(text.summary.contains("Left: flour"), text.summary)
        XCTAssertTrue(text.summary.hasSuffix("Say continue to go on from here."))
    }

    func testWithoutStepsTheLastActionsAndTheLastTextAreUsed() {
        let text = DesktopEnding.make(.stopped, steps: DesktopSteps(), recent: ["Opening shop.example", "Scrolling down", "Pressing “Next”", "Scrolling down"], lastText: "Still looking.")
        XCTAssertTrue(text.summary.hasPrefix("Stopped."))
        XCTAssertTrue(text.summary.contains("Scrolling down, Pressing “Next”, Scrolling down"), text.summary)
        XCTAssertTrue(text.summary.contains("Last I said: Still looking."))
        XCTAssertEqual(text.headline, "Stopped")
    }

    func testWhenNothingRanThereIsNothingToContinue() {
        let text = DesktopEnding.make(.failure("There is no Anthropic key"), steps: DesktopSteps(), recent: [], lastText: "", resumable: false)
        XCTAssertEqual(text.summary, "Stopped because of an error: There is no Anthropic key.")
    }

    func testTheResumeNoteHasTheStepsTheActionsAndAReminderToLook() {
        let record = DesktopResume(request: "fill the cart", steps: steps(), actions: ["press \"Add milk\"", "press \"Add butter\""], reason: "you stopped it", at: Date())
        XCTAssertTrue(record.note.contains("1. milk (done)"))
        XCTAssertTrue(record.note.contains("4. flour (open)"))
        XCTAssertTrue(record.note.contains("press \"Add butter\""))
        XCTAssertTrue(record.note.contains("Look at the screen"))
    }

    func testContinueWordsAndAge() {
        for word in ["Continue", "continue.", "Go on", "keep going", "Carry on!"] { XCTAssertTrue(DesktopResume.isContinue(word), word) }
        XCTAssertFalse(DesktopResume.isContinue("continue with the milk"))
        let record = DesktopResume(request: "r", steps: DesktopSteps(), actions: [], reason: "x", at: Date(timeIntervalSince1970: 1000))
        XCTAssertTrue(record.isFresh(at: Date(timeIntervalSince1970: 1599)))
        XCTAssertFalse(record.isFresh(at: Date(timeIntervalSince1970: 1601)))
    }
}
