import XCTest
@testable import IronPetCore

/// Part BA: the model sets its own effort, within a start level and a maximum. The state, the settings and the result texts (S607, S608,
/// S612 to S616, S620, S621). Plain XCTestCase: none of it needs the main actor.
final class DesktopEffortTests: XCTestCase {
    private func state(_ start: DesktopEffortLevel = .low, max: DesktopEffortLevel = .high, support: DesktopEffortSupport = .perMessage) -> DesktopEffort {
        DesktopEffort(start: start, max: max, support: support)
    }

    // MARK: Settings (S607, S608, S621)

    func testTheDefaultsAreLowAtStartAndHighAtMost() {
        let control = Config.DesktopControl()
        XCTAssertEqual(control.agentEffort, .low)
        XCTAssertEqual(control.agentEffortMax, .high)
    }

    func testAStartAboveTheMaximumIsClampedAndLoweringTheMaximumLowersTheStart() {
        var config = Config()
        config.desktopControl.agentEffort = .high
        config.desktopControl.agentEffortMax = .medium
        XCTAssertEqual(config.sanitized().desktopControl.agentEffort, .medium, "a start above the maximum is clamped to it")
        config.desktopControl.agentEffort = .medium
        config.desktopControl.agentEffortMax = .low
        let lowered = config.sanitized().desktopControl
        XCTAssertEqual(lowered.agentEffort, .low, "lowering the maximum lowers the start with it")
        XCTAssertEqual(lowered.agentEffortMax, .low)
        config.desktopControl.agentEffort = .medium
        config.desktopControl.agentEffortMax = .high
        XCTAssertEqual(config.sanitized().desktopControl.agentEffort, .medium, "a start within the maximum is kept")
    }

    func testAnOldConfigAndAnUnknownValueKeepTheDefaults() throws {
        let old = try JSONDecoder().decode(Config.DesktopControl.self, from: Data("{}".utf8))
        XCTAssertEqual(old.agentEffort, .low)
        XCTAssertEqual(old.agentEffortMax, .high)
        let odd = try JSONDecoder().decode(Config.DesktopControl.self, from: Data("{\"agentEffort\": \"extreme\", \"agentEffortMax\": \"medium\"}".utf8))
        XCTAssertEqual(odd.agentEffort, .low)
        XCTAssertEqual(odd.agentEffortMax, .medium)
        let set = try JSONDecoder().decode(Config.DesktopControl.self, from: Data("{\"agentEffort\": \"medium\", \"agentEffortMax\": \"high\"}".utf8))
        XCTAssertEqual(set.agentEffort, .medium)
    }

    /// S624: changing one picker moves the other only when it must.
    func testTheTwoPickersKeepTheStartWithinTheMaximum() {
        XCTAssertEqual(DesktopEffortPickers.choosingMax(.low, start: .medium).start, .low)
        XCTAssertEqual(DesktopEffortPickers.choosingMax(.low, start: .medium).max, .low)
        XCTAssertEqual(DesktopEffortPickers.choosingMax(.high, start: .medium).start, .medium)
        XCTAssertEqual(DesktopEffortPickers.choosingStart(.high, max: .medium).start, .medium)
        XCTAssertEqual(DesktopEffortPickers.choosingStart(.high, max: .medium).max, .medium)
        XCTAssertEqual(DesktopEffortPickers.choosingStart(.low, max: .high).start, .low)
    }

    func testTheStartIsClampedByTheStateToo() {
        XCTAssertEqual(state(.high, max: .medium).current, .medium)
        XCTAssertEqual(state(.high, max: .medium).start, .medium)
    }

    // MARK: set_effort (S612, S613, S615)

    func testTheModelCanRaiseAndLowerWithinTheMaximumAndTheStartIsNoFloor() {
        var effort = state(.medium)
        XCTAssertEqual(effort.set(level: "low").text, "Effort is now low for the next steps.", "the start is not a floor")
        XCTAssertEqual(effort.current, .low)
        XCTAssertEqual(effort.source, .model)
        XCTAssertEqual(effort.set(level: "high").text, "Effort is now high for the next steps.")
        XCTAssertEqual(effort.current, .high)
    }

    func testALevelAboveTheMaximumIsClampedAndSaysSo() {
        var effort = state(.low, max: .medium)
        let result = effort.set(level: "high")
        XCTAssertEqual(result.text, "Effort is now medium for the next steps (the highest the user allows).")
        XCTAssertFalse(result.isError)
        XCTAssertEqual(effort.current, .medium)
        XCTAssertEqual(effort.source, .clamped)
    }

    func testTheSameLevelAndAnUnknownLevel() {
        var effort = state(.medium)
        XCTAssertEqual(effort.set(level: "medium").text, "Effort is already medium.")
        XCTAssertEqual(effort.source, .picker, "nothing changed, so the source did not")
        let bad = effort.set(level: "max")
        XCTAssertTrue(bad.isError)
        XCTAssertEqual(bad.text, "set_effort needs level low, medium or high.")
        XCTAssertTrue(effort.set(level: nil).isError)
        XCTAssertEqual(effort.current, .medium)
    }

    func testTheNextTurnWordingForTheChatGPTPlan() {
        var effort = state(.low, support: .nextTurn)
        XCTAssertEqual(effort.set(level: "high").text, "Effort is now high from the next turn.")
    }

    func testTwoCallsInOneStepSendOnlyTheLast() {
        var effort = state(.low)
        _ = effort.set(level: "high")
        _ = effort.set(level: "medium")
        XCTAssertEqual(effort.unsent, .medium, "one change is sent: the last")
        effort.markSent()
        XCTAssertNil(effort.unsent)
        _ = effort.set(level: "high")
        _ = effort.set(level: "medium")
        XCTAssertNil(effort.unsent, "back to what was sent: nothing to send")
    }

    // MARK: A refused partial done raises one level (S616)

    func testARefusedDoneRaisesOneLevelAtATimeWithinTheMaximum() {
        var effort = state(.low)
        XCTAssertEqual(effort.raiseAfterRefusedDone(), .raised(.medium))
        XCTAssertEqual(effort.current, .medium)
        XCTAssertEqual(effort.source, .refusedDone)
        XCTAssertEqual(effort.raiseAfterRefusedDone(), .raised(.high))
        XCTAssertEqual(effort.raiseAfterRefusedDone(), .atMax, "at the maximum it stays")
        XCTAssertEqual(effort.current, .high)
        XCTAssertEqual(effort.source, .atMax)
        var capped = state(.low, max: .medium)
        _ = capped.raiseAfterRefusedDone()
        XCTAssertEqual(capped.raiseAfterRefusedDone(), .atMax)
        XCTAssertEqual(capped.current, .medium, "with a maximum of medium it stops at medium")
    }

    func testARaisedLevelStaysUntilTheModelSetsAnother() {
        var effort = state(.low)
        _ = effort.raiseAfterRefusedDone()
        XCTAssertEqual(effort.current, .medium)
        _ = effort.set(level: "low")
        XCTAssertEqual(effort.current, .low)
        XCTAssertEqual(effort.source, .model)
    }

    func testAModelWithoutPerMessageEffortNeverRaises() {
        var effort = state(.low, support: .none)
        XCTAssertEqual(effort.raiseAfterRefusedDone(), .unavailable)
        XCTAssertEqual(effort.current, .low)
        XCTAssertFalse(effort.offered)
        XCTAssertTrue(effort.set(level: "high").isError)
        XCTAssertEqual(effort.current, .low)
    }

    // MARK: The reset (S614)

    func testAResetGoesBackToTheStartAndIsSentLikeAnyChange() {
        var effort = state(.medium)
        _ = effort.set(level: "high")
        effort.markSent()
        effort.reset()
        XCTAssertEqual(effort.current, .medium)
        XCTAssertEqual(effort.source, .picker)
        XCTAssertEqual(effort.unsent, .medium, "the reset is sent like a change")
    }

    func testAResetThatChangesNothingSendsNothing() {
        var effort = state(.low)
        effort.reset()
        XCTAssertNil(effort.unsent)
    }

    // MARK: The Helper log and the frame JSON (S620)

    func testTheStepLineSaysTheLevelAndWhyWithoutAModelOrAKey() {
        var effort = state(.medium)
        XCTAssertEqual(effort.stepLine(7), "Step 7: effort medium (picker)")
        _ = effort.set(level: "high")
        XCTAssertEqual(effort.stepLine(8), "Step 8: effort high (set by the model)")
        var capped = state(.low, max: .medium)
        _ = capped.set(level: "high")
        XCTAssertEqual(capped.stepLine(9), "Step 9: effort medium (clamped to max)")
        var refused = state(.low)
        _ = refused.raiseAfterRefusedDone()
        XCTAssertEqual(refused.stepLine(10), "Step 10: effort medium (raised: refused done)")
        _ = refused.raiseAfterRefusedDone()
        _ = refused.raiseAfterRefusedDone()
        XCTAssertEqual(refused.stepLine(11), "Step 11: effort high (at max, no raise)")
    }

    func testTheFrameSourceNames() {
        XCTAssertEqual(DesktopEffortSource.picker.rawValue, "picker")
        XCTAssertEqual(DesktopEffortSource.model.rawValue, "model")
        XCTAssertEqual(DesktopEffortSource.clamped.rawValue, "clamped")
        XCTAssertEqual(DesktopEffortSource.refusedDone.rawValue, "refused_done")
    }

    // MARK: Reading the level back from a history

    func testTheLevelInAHistoryIsTheLastOneSentOrTheStart() {
        func results(_ effort: String?) -> DesktopMessage {
            var result = DesktopMessage.Result(call: DesktopToolCall(id: "a", name: "set_effort"), outcome: DesktopToolResult(text: "ok"))
            result.effort = effort
            return .results([result], note: "")
        }
        XCTAssertEqual(DesktopEffort.level(in: [.user("go")], start: .low), .low)
        XCTAssertEqual(DesktopEffort.level(in: [.user("go"), .assistant(text: "", calls: []), results("high")], start: .low), .high)
        XCTAssertEqual(DesktopEffort.level(in: [.user("go"), results("high"), .assistant(text: "", calls: []), results("medium"), .assistant(text: "", calls: []), results(nil)], start: .low), .medium)
    }
}
