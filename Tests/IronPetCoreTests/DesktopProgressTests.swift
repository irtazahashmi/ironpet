import XCTest
@testable import IronPetCore

final class DesktopProgressTests: XCTestCase {
    private func press(_ id: Int) -> [DesktopToolCall] { [DesktopToolCall(name: "press", args: ["id": id])] }
    private func named(_ name: String, _ args: [String: Any] = [:]) -> [DesktopToolCall] { [DesktopToolCall(name: name, args: args)] }

    func testTheSameActionThreeTimesWithNothingChangingStops() {
        var progress = DesktopProgress(tree: "A")
        XCTAssertEqual(progress.record(calls: press(1), tree: "A", pictureChanged: false, held: false), .fine)
        XCTAssertEqual(progress.record(calls: press(1), tree: "A", pictureChanged: false, held: false), .fine)
        guard case .stop(let why) = progress.record(calls: press(1), tree: "A", pictureChanged: false, held: false) else { return XCTFail("no stop") }
        XCTAssertTrue(why.contains("3 times"), why)
    }

    func testFiveDifferentActionsOnAPageThatDoesNotReactWarnAtThreeAndStopAtFive() {
        var progress = DesktopProgress(tree: "A")
        var verdicts: [DesktopProgress.Verdict] = []
        for id in 1...5 { verdicts.append(progress.record(calls: press(id), tree: "A", pictureChanged: false, held: false)) }
        XCTAssertEqual(Array(verdicts.prefix(2)), [.fine, .fine])
        XCTAssertEqual(verdicts[2], .warn)
        XCTAssertEqual(verdicts[3], .warn)
        guard case .stop = verdicts[4] else { return XCTFail("\(verdicts[4])") }
    }

    func testAPressThatTogglesBetweenTwoScreensStops() {
        var progress = DesktopProgress(tree: "A")
        var stopped = 0
        for turn in 1...10 {
            let tree = turn % 2 == 1 ? "B" : "A"
            if case .stop = progress.record(calls: press(turn), tree: tree, pictureChanged: false, held: false) { stopped = turn; break }
        }
        XCTAssertEqual(stopped, 6, "the first move to B is new, then five turns only revisit screens that were seen")
    }

    func testTheSameBackKeyThroughScreensSeenBeforeIsNotAnIdenticalTurnLoop() {
        var progress = DesktopProgress(tree: "A")
        for (tree, id) in [("B", 1), ("C", 2), ("D", 3)] { XCTAssertEqual(progress.record(calls: press(id), tree: tree, pictureChanged: false, held: false), .fine) }
        let back = named("key", ["combo": "cmd+["])
        XCTAssertEqual(progress.record(calls: back, tree: "C", pictureChanged: false, held: false), .fine)
        XCTAssertEqual(progress.record(calls: back, tree: "B", pictureChanged: false, held: false), .fine)
        XCTAssertEqual(progress.record(calls: back, tree: "A", pictureChanged: false, held: false), .warn, "three turns without a new screen warn, and nothing stops")
    }

    func testTwelveScrollsWithAChangingTreeDoNotStop() {
        var progress = DesktopProgress(tree: "page 0")
        for turn in 1...12 {
            let verdict = progress.record(calls: named("scroll", ["direction": "down", "amount": Double(turn)]), tree: "page \(turn)", pictureChanged: false, held: false)
            XCTAssertEqual(verdict, .fine, "turn \(turn)")
        }
    }

    func testACartCountThatGoesFromThreeToFourIsProgress() {
        var progress = DesktopProgress(tree: "Cart (3)\nlist")
        for count in 4...9 {
            XCTAssertEqual(progress.record(calls: press(1), tree: "Cart (\(count))\nlist", pictureChanged: false, held: false), .fine)
        }
        XCTAssertEqual(progress.unchanged, 0)
    }

    func testReadOnlyStepsAskAndWaitTurnsNeitherCountNorReset() {
        var progress = DesktopProgress(tree: "A")
        XCTAssertEqual(progress.record(calls: press(1), tree: "A", pictureChanged: false, held: false), .fine)
        XCTAssertEqual(progress.record(calls: press(2), tree: "A", pictureChanged: false, held: false), .fine)
        XCTAssertEqual(progress.unchanged, 2)
        let quiet: [[DesktopToolCall]] = [named("read_window", ["window": "w1"]), named("list_windows"), named("steps", ["done": [1]]),
                                          named("ask_main_agent", ["question": "what size"]), named("wait_for_reply", ["seconds": 5]),
                                          named("menu_bar", ["name": "File"])]
        for calls in quiet { XCTAssertEqual(progress.record(calls: calls, tree: "A", pictureChanged: false, held: false), .fine) }
        XCTAssertEqual(progress.unchanged, 2, "six quiet turns did not move the count")
        XCTAssertEqual(progress.record(calls: press(3), tree: "A", pictureChanged: false, held: false), .warn)
    }

    func testFiveWaitForReplyTurnsDoNotStop() {
        var progress = DesktopProgress(tree: "A")
        for turn in 1...5 {
            XCTAssertEqual(progress.record(calls: named("wait_for_reply", ["seconds": 60]), tree: "A", pictureChanged: false, held: false), .fine, "turn \(turn)")
        }
    }

    func testTheRuleOfThreeStillAppliesToReadOnlyTurnsExceptWaitForReply() {
        var progress = DesktopProgress(tree: "A")
        _ = progress.record(calls: named("list_windows"), tree: "A", pictureChanged: false, held: false)
        _ = progress.record(calls: named("list_windows"), tree: "A", pictureChanged: false, held: false)
        guard case .stop = progress.record(calls: named("list_windows"), tree: "A", pictureChanged: false, held: false) else { return XCTFail("no stop") }
    }

    func testATurnHeldForSpeechNeitherCountsNorResets() {
        var progress = DesktopProgress(tree: "A")
        _ = progress.record(calls: press(1), tree: "A", pictureChanged: false, held: false)
        XCTAssertEqual(progress.record(calls: press(2), tree: "A", pictureChanged: false, held: true), .fine)
        XCTAssertEqual(progress.unchanged, 1)
    }

    func testASentenceFromTheUserStartsTheCountsAgain() {
        var progress = DesktopProgress(tree: "A")
        for id in 1...4 { _ = progress.record(calls: press(id), tree: "A", pictureChanged: false, held: false) }
        XCTAssertEqual(progress.unchanged, 4)
        progress.reset(tree: "A")
        XCTAssertEqual(progress.unchanged, 0)
    }

    func testACanvasThatChangesWhileItsTreeDoesNotCountsAsProgress() {
        var progress = DesktopProgress(tree: "canvas")
        _ = progress.record(calls: press(1), tree: "canvas", pictureChanged: false, held: false)
        XCTAssertEqual(progress.unchanged, 1)
        XCTAssertEqual(progress.record(calls: press(2), tree: "canvas", pictureChanged: true, held: false), .fine)
        XCTAssertEqual(progress.unchanged, 0, "a changed picture resets the count")
    }

    func testWithoutAPictureTheTreeAloneDecides() {
        var progress = DesktopProgress(tree: "canvas")
        for id in 1...5 { _ = progress.record(calls: press(id), tree: "canvas", pictureChanged: false, held: false) }
        XCTAssertEqual(progress.unchanged, 5)
    }
}
