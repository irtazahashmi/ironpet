import XCTest
@testable import IronPetCore

final class DesktopStepsTests: XCTestCase {
    private func list(_ names: String...) -> DesktopSteps {
        var steps = DesktopSteps()
        _ = steps.apply(["items": names])
        return steps
    }

    func testTheListIsSetAndTheTitleNamesTheFirstOpenStep() {
        let steps = list("milk", "butter", "eggs")
        XCTAssertEqual(steps.title, "1 of 3: milk")
        XCTAssertEqual(steps.progress, "0 of 3 done")
    }

    func testDoneAndCurrentMoveTheTitle() {
        var steps = list("milk", "butter", "eggs", "flour")
        let text = steps.apply(["done": [1, 2], "current": 3])
        XCTAssertEqual(steps.title, "3 of 4: eggs")
        XCTAssertEqual(steps.doneCount, 2)
        XCTAssertEqual(text, "ok, 2 of 4 done")
        _ = steps.apply(["done": [3]])
        XCTAssertEqual(steps.title, "4 of 4: flour", "the title moves to the next open step when the current one is done")
    }

    func testANumberOutsideTheListIsIgnoredAndNamed() {
        var steps = list("milk", "butter")
        let text = steps.apply(["done": [1, 9], "not_found": [0]])
        XCTAssertEqual(steps.doneCount, 1)
        XCTAssertTrue(text.contains("No such step: 9, 0"), text)
    }

    func testTheListIsCappedAt40ItemsAndEachTextAt60Characters() {
        var steps = DesktopSteps()
        _ = steps.apply(["items": (1...50).map { "item \($0)" } + [String(repeating: "x", count: 100)]])
        XCTAssertEqual(steps.items.count, 40)
        var long = DesktopSteps()
        _ = long.apply(["items": [String(repeating: "y", count: 100)]])
        XCTAssertEqual(long.items[0].text.count, 60)
    }

    func testSendingTheListAgainKeepsTheMarksOfStepsWithTheSameText() {
        var steps = list("milk", "butter")
        _ = steps.apply(["done": [1]])
        _ = steps.apply(["items": ["milk", "butter", "eggs"]])
        XCTAssertEqual(steps.items.map(\.state), [.done, .open, .open])
    }

    func testNotFoundKeepsItsReasonAndCountsAsFinished() {
        var steps = list("milk", "caviar")
        _ = steps.apply(["done": [1], "not_found": [2], "reason": "no such product"])
        XCTAssertEqual(steps.items[1].state, .notFound("no such product"))
        XCTAssertTrue(steps.finished)
        XCTAssertNil(steps.title)
    }

    func testMissingNamesTheItemsTheSummaryLeavesOut() {
        var steps = DesktopSteps()
        _ = steps.apply(["items": ["milk", "butter", "caviar", "saffron", "tea"], "done": [1], "not_found": [3, 4]])
        XCTAssertEqual(steps.missing(from: "Added milk."), "Not found: caviar, saffron. Not done: butter, tea.")
        XCTAssertNil(steps.missing(from: "Milk is in. No caviar, no saffron. Butter and tea are left."), "an item the summary names is not repeated")
        XCTAssertEqual(steps.missing(from: "No CAVIAR or saffron."), "Not done: butter, tea.", "names are compared without case")
    }

    func testASubstringIsNotAName() {
        var steps = DesktopSteps()
        _ = steps.apply(["items": ["milk"]])
        XCTAssertEqual(steps.missing(from: "Added buttermilk."), "Not done: milk.")
    }

    func testListingMarksEachLine() {
        var steps = list("milk", "caviar", "tea")
        _ = steps.apply(["done": [1], "not_found": [2]])
        XCTAssertEqual(steps.listing, "1. milk (done)\n2. caviar (not found)\n3. tea (open)")
    }
}
