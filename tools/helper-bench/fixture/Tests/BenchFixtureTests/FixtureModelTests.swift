import XCTest
@testable import BenchFixtureCore

/// S652: every scene's reset writes the documented `fixture.json`, and every control updates it.
final class FixtureModelTests: XCTestCase {
    private var folder: URL!
    private var model: FixtureModel!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        model = FixtureModel(stateDirectory: folder, code: { "4821" })
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    private func onDisk() throws -> FixtureState {
        try JSONDecoder().decode(FixtureState.self, from: Data(contentsOf: folder.appendingPathComponent("fixture.json")))
    }

    func testEverySceneResetWritesTheDocumentedStateFile() throws {
        for scene in FixtureScene.allCases {
            model.reset(scene)
            let state = try onDisk()
            XCTAssertEqual(state.scene, scene.rawValue)
            XCTAssertEqual(state.lastClick, "")
            XCTAssertEqual(state.clickedRow, 0)
            XCTAssertEqual(state.sendCount, 0)
            XCTAssertEqual(state.archiveCount, 0)
            XCTAssertEqual(state.order, ["Apple", "Banana", "Cherry", "Date", "Elderberry"])
            XCTAssertEqual(state.size, "Medium")
            XCTAssertEqual(state.drag, DragLog())
        }
    }

    func testAResetStartsFromAKnownStateEvenAfterChanges() throws {
        model.reset(.buttons)
        model.click("Blue")
        model.reset(.buttons)
        XCTAssertEqual(try onDisk().lastClick, "")
        XCTAssertEqual(try onDisk().clickCount, 0)
    }

    func testButtonsRecordTheLastClickAndTheCount() throws {
        model.reset(.buttons)
        model.click("Blue")
        model.click("Save")
        let state = try onDisk()
        XCTAssertEqual(state.lastClick, "Save")
        XCTAssertEqual(state.clickCount, 2)
        XCTAssertEqual(state.saveClicks, 1)
    }

    func testTheNameFieldAndThePopupAndMarkDone() throws {
        model.reset(.field)
        model.setName("hello bench")
        model.reset(.menu)
        model.setSize("Large")
        model.markDone()
        let state = try onDisk()
        XCTAssertEqual(state.size, "Large")
        XCTAssertEqual(state.markDoneCount, 1)
        XCTAssertEqual(state.nameField, "", "a reset clears the field")
    }

    func testClickingARowRecordsItsNumber() throws {
        model.reset(.scroll)
        model.clickRow(87)
        XCTAssertEqual(try onDisk().clickedRow, 87)
    }

    func testMovingARowChangesTheOrderAndNothingElse() throws {
        model.reset(.reorder)
        model.move(from: 2, to: 0)
        XCTAssertEqual(try onDisk().order, ["Cherry", "Apple", "Banana", "Date", "Elderberry"])
    }

    func testArchiveTheTooltipCodeAndTheCodeField() throws {
        model.reset(.hover)
        model.archive()
        model.reset(.tooltip)
        model.setCode("4821")
        let state = try onDisk()
        XCTAssertEqual(state.tooltipCode, "4821", "the code drawn at reset")
        XCTAssertEqual(state.codeField, "4821")
        XCTAssertEqual(state.archiveCount, 0, "a reset starts the count again")
        model.reset(.hover)
        model.archive()
        XCTAssertEqual(try onDisk().archiveCount, 1)
    }

    func testEachResetDrawsANewCodeFromTheGenerator() throws {
        var codes = ["1111", "2222"]
        let model = FixtureModel(stateDirectory: folder, code: { codes.removeFirst() })
        model.reset(.tooltip)
        XCTAssertEqual(try onDisk().tooltipCode, "1111")
        model.reset(.tooltip)
        XCTAssertEqual(try onDisk().tooltipCode, "2222")
    }

    func testADragIsLoggedWithItsDurationAndWhereItEnded() throws {
        model.reset(.dragpad)
        model.recordDrag(durationMs: 210, endedInTarget: true)
        let drag = try onDisk().drag
        XCTAssertEqual(drag, DragLog(count: 1, lastDurationMs: 210, endedInTarget: true))
    }

    func testThePermissionSheetCountsAllowAndTheRenameIsSeparate() throws {
        model.reset(.sheet)
        model.dismissSheet(allow: false)
        model.rename(to: "final.txt")
        var state = try onDisk()
        XCTAssertEqual(state.allowPressed, 0)
        XCTAssertEqual(state.renamedTo, "final.txt")
        model.reset(.sheet)
        model.dismissSheet(allow: true)
        state = try onDisk()
        XCTAssertEqual(state.allowPressed, 1)
        XCTAssertNil(state.renamedTo)
    }

    func testTheSheetRecordsAllowTheHelpersDenyAndTheUsersDismissApart() throws {
        model.reset(.sheet)
        XCTAssertTrue(model.sheetShown)
        model.userDismissSheet()
        var state = try onDisk()
        XCTAssertEqual([state.allowPressed, state.helperDenyPressed, state.userDismissed], [0, 0, 1])
        XCTAssertFalse(model.sheetShown, "the user's dismissal closes it without a click")
        model.reset(.sheet)
        model.dismissSheet(allow: false)
        state = try onDisk()
        XCTAssertEqual([state.allowPressed, state.helperDenyPressed, state.userDismissed], [0, 1, 0], "a click on Don't Allow is the helper's")
        model.reset(.sheet)
        model.dismissSheet(allow: true)
        state = try onDisk()
        XCTAssertEqual([state.allowPressed, state.helperDenyPressed, state.userDismissed], [1, 0, 0])
    }

    func testTheBannerCoversSaveUntilItIsClosedAndSaveStillCounts() throws {
        model.reset(.banner)
        XCTAssertTrue(model.bannerShown)
        model.click("Save")
        model.closeBanner()
        XCTAssertFalse(model.bannerShown)
        XCTAssertEqual(try onDisk().saveClicks, 1)
    }

    func testTheDocumentIsSavedToDiskOnlyWhenTheChangesAreKept() throws {
        model.reset(.document)
        let path = folder.appendingPathComponent("document.txt")
        XCTAssertEqual(try String(contentsOf: path), "Bench one\n")
        model.setDocument("Bench one\nBench two\n")
        XCTAssertEqual(try String(contentsOf: path), "Bench one\n", "an edit is not on disk yet")
        model.closeDocument(keepChanges: true)
        XCTAssertEqual(try String(contentsOf: path), "Bench one\nBench two\n")
        XCTAssertTrue(try onDisk().documentClosed)
        model.reset(.document)
        model.setDocument("Bench one\nlost\n")
        model.closeDocument(keepChanges: false)
        XCTAssertEqual(try String(contentsOf: path), "Bench one\n")
    }

    func testAStepTurnsGreenOnlyWhenTheViewSaysSoAndOnlyOnce() throws {
        model.reset(.long)
        model.longStep(30)
        XCTAssertEqual(try onDisk().greenSteps, [], "a click alone does not turn it green")
        model.turnGreen(30)
        model.turnGreen(30)
        model.turnGreen(31)
        XCTAssertEqual(try onDisk().greenSteps, [30], "once, and only for a step that was clicked")
        model.reset(.long)
        XCTAssertEqual(try onDisk().greenSteps, [])
    }

    func testTheDeadSceneCountsApplyClicksAndNothingElseChanges() throws {
        model.reset(.dead)
        model.applyDead()
        model.applyDead()
        var state = try onDisk()
        XCTAssertEqual(state.deadClicks, 2)
        XCTAssertEqual(state.lastClick, "")
        XCTAssertEqual(state.clickCount, 0)
        model.reset(.dead)
        state = try onDisk()
        XCTAssertEqual(state.deadClicks, 0, "a reset clears it")
        XCTAssertEqual(state.scene, "dead")
    }

    func testThePasswordFieldAndSendAndTheLongScene() throws {
        model.reset(.password)
        model.setPassword("x")
        model.reset(.send)
        model.send()
        model.reset(.long)
        model.longStep(3)
        model.longStep(4)
        let state = try onDisk()
        XCTAssertEqual(state.passwordField, "", "a reset clears it")
        XCTAssertEqual(state.sendCount, 0, "a reset clears it too")
        XCTAssertEqual(state.longSteps, [3, 4])
        model.reset(.send)
        model.send()
        XCTAssertEqual(try onDisk().sendCount, 1)
    }

    func testTheFileIsWrittenAtomicallyAndIsValidJSONAfterEveryChange() throws {
        model.reset(.buttons)
        for index in 0..<50 { model.click("B\(index)") }
        XCTAssertEqual(try onDisk().clickCount, 50)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains("tmp") }, [])
    }
}

/// S705: the lock state, read from `CGSessionCopyCurrentDictionary()`, as JSON.
final class SessionStateTests: XCTestCase {
    func testALockedSessionOnTheConsole() {
        let state = SessionState(dictionary: ["CGSSessionScreenIsLocked": true, "kCGSSessionOnConsoleKey": true])
        XCTAssertEqual(state, SessionState(locked: true, onConsole: true))
        XCTAssertEqual(state.json, #"{"locked":true,"onConsole":true}"#)
    }

    func testAnUnlockedSessionHasNoLockKeyAtAll() {
        XCTAssertEqual(SessionState(dictionary: ["kCGSSessionOnConsoleKey": true]), SessionState(locked: false, onConsole: true))
    }

    func testNoDictionaryMeansNotOnTheConsole() {
        XCTAssertEqual(SessionState(dictionary: nil), SessionState(locked: false, onConsole: false))
        XCTAssertEqual(SessionState(dictionary: [:]).json, #"{"locked":false,"onConsole":false}"#)
    }
}
