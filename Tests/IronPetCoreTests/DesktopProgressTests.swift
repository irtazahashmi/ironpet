import XCTest
@testable import IronPetCore

final class DesktopProgressTests: XCTestCase {
    private func press(_ id: Int) -> [DesktopToolCall] { [DesktopToolCall(name: "press", args: ["id": id])] }
    private func named(_ name: String, _ args: [String: Any] = [:]) -> [DesktopToolCall] { [DesktopToolCall(name: name, args: args)] }

    /// A search field after each typed query: only its value changes, the rest says "No Results".
    private func searched(_ query: String) -> String {
        "Frontmost app: App\nWindow: \"App\"\n[1] searchfield \"Search\" value=\"\(query)\" (focused)\n[2] statictext \"No Results\"\n[3] button \"Clear\""
    }

    func testDifferentQueriesTypedIntoTheSameSearchFieldWarnAtThreeAndStopAtFour() {
        var progress = DesktopProgress(tree: searched(""))
        var verdicts: [DesktopProgress.Verdict] = []
        for turn in 1...10 {
            let query = "Easter volleyball \(turn)"
            let calls = turn % 2 == 1 ? named("type_text", ["text": query]) : named("key", ["combo": "return"])
            let verdict = progress.record(calls: calls, tree: searched("Easter volleyball \(turn / 2 * 2 + 1)x\(turn)"), pictureChanged: false, held: false)
            verdicts.append(verdict)
            if case .stop = verdict { break }
        }
        guard case .stop(let why)? = verdicts.last else { return XCTFail("never stopped: \(verdicts)") }
        XCTAssertLessThanOrEqual(verdicts.count, 5, "the first entry is progress, then four counted turns")
        XCTAssertEqual(verdicts[3], .warn, "the third counted turn warns")
        XCTAssertTrue(why.contains("4 actions in a row left the screen unchanged"), why)
    }

    func testTheSameActionThreeTimesWithNothingChangingStops() {
        var progress = DesktopProgress(tree: "A")
        XCTAssertEqual(progress.record(calls: press(1), tree: "A", pictureChanged: false, held: false), .fine)
        XCTAssertEqual(progress.record(calls: press(1), tree: "A", pictureChanged: false, held: false), .fine)
        guard case .stop(let why) = progress.record(calls: press(1), tree: "A", pictureChanged: false, held: false) else { return XCTFail("no stop") }
        XCTAssertTrue(why.contains("3 times"), why)
    }

    func testFourDifferentActionsOnAPageThatDoesNotReactWarnAtThreeAndStopAtFour() {
        var progress = DesktopProgress(tree: "A")
        let calls = [press(1), named("click_at", ["x": 10, "y": 20]), named("key", ["combo": "tab"]), press(4)]
        var verdicts: [DesktopProgress.Verdict] = []
        for call in calls { verdicts.append(progress.record(calls: call, tree: "A", pictureChanged: false, held: false)) }
        XCTAssertEqual(Array(verdicts.prefix(2)), [.fine, .fine])
        XCTAssertEqual(verdicts[2], .warn)
        guard case .stop(let why) = verdicts[3] else { return XCTFail("\(verdicts[3])") }
        XCTAssertEqual(why, "4 actions in a row left the screen unchanged")
    }

    private func form(_ values: [String], focus: Int) -> String {
        (0..<5).map { "[\($0 + 1)] textfield \"Field \($0 + 1)\"" + ($0 < values.count ? " value=\"\(values[$0])\"" : "") + ($0 == focus ? " (focused)" : "") }
            .joined(separator: "\n") + "\n[9] button \"Save\""
    }

    func testTypingOnceIntoEachOfFiveFieldsIsNeverAStop() {
        var progress = DesktopProgress(tree: form([], focus: 0))
        var values: [String] = []
        for index in 0..<5 {
            values.append("v\(index)")
            let tree = form(values, focus: index)
            XCTAssertEqual(progress.record(calls: named("type_text", ["text": "v\(index)"]), tree: tree, pictureChanged: true, held: false,
                                           field: DesktopProgress.focusedField(in: tree)), .fine, "field \(index + 1)")
            if index < 4 {
                XCTAssertEqual(progress.record(calls: named("key", ["combo": "tab"]), tree: form(values, focus: index + 1), pictureChanged: false, held: false), .fine)
            }
        }
    }

    /// The value of the field is cut or not shown, so the tree never changes; the picture moves with every chunk.
    private func chunked(role: String) -> String { "[1] \(role) \"Body\" (focused)\n[2] button \"Save\"" }

    func testEightChunksIntoATextAreaWhoseTreeStaysTheSameNeverStop() {
        var progress = DesktopProgress(tree: chunked(role: "textarea"))
        for chunk in 1...8 {
            XCTAssertEqual(progress.record(calls: named("type_text", ["text": "paragraph \(chunk)"]), tree: chunked(role: "textarea"), pictureChanged: true, held: false,
                                           field: "id 1"), .fine, "chunk \(chunk)")
        }
    }

    func testEightEntriesIntoASearchFieldWithAMovingPictureStopByTheFifth() {
        var progress = DesktopProgress(tree: chunked(role: "searchfield"))
        var stopped = 0
        for entry in 1...8 {
            if case .stop = progress.record(calls: named("type_text", ["text": "query \(entry)"]), tree: chunked(role: "searchfield"), pictureChanged: true, held: false,
                                            field: "id 1") { stopped = entry; break }
        }
        XCTAssertEqual(stopped, 5, "the first entry is progress, then four counted ones")
    }

    func testAnEntryIntoAFieldNotInTheTreeKeepsTheNormalRule() {
        var progress = DesktopProgress(tree: "[2] button \"Save\"")
        for chunk in 1...8 {
            XCTAssertEqual(progress.record(calls: named("type_text", ["text": "t\(chunk)"]), tree: "[2] button \"Save\"", pictureChanged: true, held: false), .fine, "chunk \(chunk)")
        }
    }

    func testThePromptAndTheWarningTellTheModelToEndPartialWhenOnlyTheCheckFails() {
        for effort in [false, true] {
            XCTAssertTrue(DesktopAgentPrompt.system(effort: effort).contains("When checking your own work does not show the result after two tries, stop checking. Call done with outcome partial and say what you could not confirm."))
        }
        XCTAssertTrue(DesktopProgress.warning.contains("only your check fails, call done now with outcome partial"))
    }

    func testFocusedFieldReadsTheFieldWithFocus() {
        XCTAssertEqual(DesktopProgress.focusedField(in: form(["a"], focus: 2)), "id 3")
        XCTAssertNil(DesktopProgress.focusedField(in: form([], focus: 7)))
    }

    func testAPressThatTogglesBetweenTwoScreensStops() {
        var progress = DesktopProgress(tree: "A")
        var stopped = 0
        for turn in 1...10 {
            let tree = turn % 2 == 1 ? "B" : "A"
            if case .stop = progress.record(calls: press(turn), tree: tree, pictureChanged: false, held: false) { stopped = turn; break }
        }
        XCTAssertEqual(stopped, 5, "the first move to B is new, then four turns only revisit screens that were seen")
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
                                          named("ask_main_agent", ["question": "what size"]), named("wait", ["max_seconds": 5]),
                                          named("menu_bar", ["name": "File"])]
        for calls in quiet { XCTAssertEqual(progress.record(calls: calls, tree: "A", pictureChanged: false, held: false), .fine) }
        XCTAssertEqual(progress.unchanged, 2, "six quiet turns did not move the count")
        XCTAssertEqual(progress.record(calls: press(3), tree: "A", pictureChanged: false, held: false), .warn)
    }

    func testFiveWaitTurnsDoNotStop() {
        var progress = DesktopProgress(tree: "A")
        for turn in 1...5 {
            XCTAssertEqual(progress.record(calls: named("wait", ["max_seconds": 60]), tree: "A", pictureChanged: false, held: false), .fine, "turn \(turn)")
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
        for id in 1...3 { _ = progress.record(calls: press(id), tree: "canvas", pictureChanged: false, held: false) }
        XCTAssertEqual(progress.unchanged, 3)
    }

    // MARK: Part AM, the 22:14 sequences (S365, S368)

    /// A playing page: a clock and a progress line change every turn, nothing else does.
    private func playing(_ second: Int) -> String {
        "Chrome - YouTube Music\n[1] button \"Pause\"\n[2] text \"0:\(String(format: "%02d", second)) / 3:41\"\n[3] text \"\(second * 100 / 221)%\"\n[4] list \"Up next\""
    }

    func testThreeScrollDown12OnAPlayingPageStopAtTheThirdBecauseTheClockIsNotProgress() {
        var progress = DesktopProgress(tree: playing(10))
        let scroll = named("scroll", ["direction": "down", "amount": 12.0])
        XCTAssertEqual(progress.record(calls: scroll, tree: playing(11), pictureChanged: false, held: false), .fine)
        XCTAssertEqual(progress.record(calls: scroll, tree: playing(12), pictureChanged: false, held: false), .fine)
        guard case .stop(let why) = progress.record(calls: scroll, tree: playing(13), pictureChanged: false, held: false) else {
            return XCTFail("the third identical scroll on a page that only ticks must stop")
        }
        XCTAssertTrue(why.contains("3 times"), why)
    }

    func testFocusWindowWithOpenAppBetweenIsARepeatWithinThreeTurns() {
        var progress = DesktopProgress(tree: playing(20))
        let focus = named("focus_window", ["window": "w3"])
        let open = named("open_app", ["name": "Chrome"])
        var verdicts: [DesktopProgress.Verdict] = []
        for (turn, calls) in [focus, open, focus, open, focus].enumerated() {
            verdicts.append(progress.record(calls: calls, tree: playing(21 + turn), pictureChanged: false, held: false))
        }
        XCTAssertEqual(verdicts[0], .fine)
        XCTAssertEqual(verdicts[1], .fine)
        guard verdicts.contains(where: { if case .stop = $0 { return true } else { return false } }) else {
            return XCTFail("three focus_window calls with open_app between them must end in a stop: \(verdicts)")
        }
    }

    func testAnActionAnswerAlreadyInFrontCountsAsNoChangeWhateverTheTree() {
        var progress = DesktopProgress(tree: "A")
        for turn in 1...3 {
            // The window list changed (a new tab title), but the result said "already in front, nothing changed".
            let verdict = progress.record(calls: named("focus_window", ["window": "w\(turn)"]), tree: "A \(turn)x", pictureChanged: false, held: false,
                                          noChangeByResult: true)
            if turn == 3 { XCTAssertEqual(verdict, .warn) } else { XCTAssertEqual(verdict, .fine) }
        }
    }

    func testAPictureThatMovedStillCountsAsProgressOnATickingPage() {
        var progress = DesktopProgress(tree: playing(30))
        let scroll = named("scroll", ["direction": "down"])
        for second in 31...36 {
            XCTAssertEqual(progress.record(calls: scroll, tree: playing(second), pictureChanged: true, held: false), .fine, "turn \(second)")
        }
    }

}
