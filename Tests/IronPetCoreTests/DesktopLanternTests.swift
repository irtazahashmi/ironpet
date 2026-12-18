import XCTest
@testable import IronPetCore

/// The "Lantern" look, as logic: the flame, the pet's reaction, step titles, the highlight plan, the flight, the capsule and its placement.
@MainActor
final class DesktopLanternTests: XCTestCase {
    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }

    // MARK: S107 and S109, the pet

    func testThePetNeverMovesDuringATask() async {
        XCTAssertFalse(DesktopPetReaction.movesPet)
        for presence in DesktopPresence.allCases { _ = DesktopPetReaction.mood(for: presence) }
    }

    func testEachStateHasOneClearExistingAnimation() async {
        XCTAssertNil(DesktopPetReaction.mood(for: .idle), "idle leaves the pet to its own mood")
        XCTAssertEqual(DesktopPetReaction.mood(for: .listening), .listening)
        XCTAssertEqual(DesktopPetReaction.mood(for: .typing), .working)
        XCTAssertEqual(DesktopPetReaction.mood(for: .paused), .needsInput)
        XCTAssertEqual(DesktopPetReaction.mood(for: .asking), .needsInput)
        XCTAssertEqual(DesktopPetReaction.mood(for: .finished), .done)
        XCTAssertEqual(DesktopPetReaction.mood(for: .failed), .failed)
        XCTAssertEqual(DesktopPetReaction.row(for: .finished, has: { _ in true }), PetMood.done.row)
    }

    func testAPetWithoutTheRowFallsBackToItsFallbackRowThenIdle() async {
        let wanted = PetMood.failed.row
        XCTAssertEqual(DesktopPetReaction.row(for: .failed, has: { $0 != wanted }), PetMood.failed.fallbackRow)
        XCTAssertEqual(DesktopPetReaction.row(for: .failed, has: { $0 == .idle }), .idle)
    }

    // MARK: S108, the flame

    func testTheFlameFollowsTheStateAndTheMic() async {
        XCTAssertEqual(DesktopLantern.flame(presence: .idle, micOpen: false, level: 0).mode, .hidden)
        XCTAssertEqual(DesktopLantern.flame(presence: .listening, micOpen: true, level: 0.7), DesktopFlame(.follow, height: 0.7))
        XCTAssertEqual(DesktopLantern.flame(presence: .gotIt, micOpen: true, level: 0.9).mode, .still, "stands still at Got it")
        XCTAssertEqual(DesktopLantern.flame(presence: .typing, micOpen: true, level: 0).mode, .low, "low while the mic is open")
        XCTAssertEqual(DesktopLantern.flame(presence: .typing, micOpen: true, level: 0.6).mode, .follow, "follows him when he talks mid-task")
        XCTAssertEqual(DesktopLantern.flame(presence: .typing, micOpen: false, level: 0).mode, .steady)
        XCTAssertEqual(DesktopLantern.flame(presence: .paused, micOpen: true, level: 0).mode, .blue)
        XCTAssertEqual(DesktopLantern.flame(presence: .failed, micOpen: true, level: 0.5).mode, .out)
    }

    func testTheLevelMapping() async {
        XCTAssertEqual(DesktopLantern.level(rms: 0), 0)
        XCTAssertEqual(DesktopLantern.level(rms: 0.005), 0, "a quiet room reads zero")
        let quiet = DesktopLantern.level(rms: 0.02), speech = DesktopLantern.level(rms: 0.1), loud = DesktopLantern.level(rms: 0.5)
        XCTAssertTrue(0 < quiet && quiet < speech && speech < loud)
        XCTAssertEqual(loud, 1)
        XCTAssertGreaterThan(speech, 0.5)
    }

    func testTheFlameRisesFastAndFallsSlowly() async {
        var smoother = DesktopLevelSmoother()
        smoother.add(1, seconds: 0.1)
        let risen = smoother.value
        XCTAssertGreaterThan(risen, 0.7)
        smoother.add(0, seconds: 0.1)
        XCTAssertGreaterThan(smoother.value, risen * 0.5, "falls slower than it rose")
    }

    // MARK: S112, step titles

    func testStepTitlesAreDerivedFromTheCall() async {
        XCTAssertEqual(DesktopStepTitle.title(for: call("open_app", ["name": "Calendar"])), "Opening Calendar")
        XCTAssertEqual(DesktopStepTitle.title(for: call("open_url", ["url": "https://www.apple.com/mac/?x=1"])), "Opening apple.com")
        XCTAssertEqual(DesktopStepTitle.title(for: call("press", ["id": 4]), label: "Save"), "Pressing \u{201C}Save\u{201D}")
        XCTAssertEqual(DesktopStepTitle.title(for: call("scroll", ["direction": "up"])), "Scrolling up")
        XCTAssertEqual(DesktopStepTitle.title(for: call("key", ["combo": "cmd+t"])), "Pressing cmd+t")
    }

    func testTheTitleNeverHasTypedTextOrAPasswordFieldName() async {
        let typing = call("type_text", ["text": "hunter2 and more"])
        XCTAssertFalse(DesktopStepTitle.title(for: typing, label: "Title").contains("hunter2"))
        XCTAssertEqual(DesktopStepTitle.title(for: call("set_value", ["id": 3, "text": "hunter2"]), label: "Password", secure: true), "Filling in a field")
        XCTAssertEqual(DesktopStepTitle.title(for: call("open_url", ["url": "https://user:secret@example.com/path?token=1"])), "Opening example.com")
    }

    func testAnUnknownCallGetsTheSimpleFallback() async {
        XCTAssertEqual(DesktopStepTitle.title(for: call("something_new")), DesktopStepTitle.fallback)
    }

    // MARK: S113, Reduce Motion

    func testReduceMotionMeansFadesOnly() async {
        let calm = DesktopMotionPlan.make(reduceMotion: true)
        XCTAssertEqual(calm, DesktopMotionPlan(flies: false, flickers: false, fades: true))
        XCTAssertEqual(calm.flight(distance: 800), 0)
        let normal = DesktopMotionPlan.make(reduceMotion: false)
        XCTAssertTrue(normal.flies && normal.flickers)
        XCTAssertEqual(normal.flight(distance: 0), 0.18, accuracy: 0.001)
        XCTAssertLessThanOrEqual(normal.flight(distance: 5_000), 0.45)
    }

    // MARK: S114 to S117, the highlight

    func testAnElementGetsAnOutlineThatFitsItsFrameAndALabel() async {
        let frame = DesktopRect(x: 100, y: 200, width: 120, height: 30)
        let target = DesktopTarget(point: frame.center, label: "Save", frame: frame)
        let plan = DesktopHighlightPlan.plan(call: call("press", ["id": 1]), target: target, frame: frame)
        XCTAssertEqual(plan?.shape, .outline(frame))
        XCTAssertEqual(plan?.label, "Pressing \u{201C}Save\u{201D}")
        XCTAssertEqual(plan?.effect, .click, "a click gets a ripple and sparks")
    }

    func testTypingLandsAtTheCornerOfTheField() async {
        let frame = DesktopRect(x: 100, y: 200, width: 300, height: 30)
        let target = DesktopTarget(point: frame.center, label: "Title", frame: frame)
        let plan = DesktopHighlightPlan.plan(call: call("set_value", ["id": 2, "text": "x"]), target: target, frame: frame)
        XCTAssertEqual(plan?.effect, .typing)
        XCTAssertEqual(plan?.landing, DesktopPoint(x: 114, y: 215), "the caret position is not known, so the flame rests at the field's corner")
    }

    func testADragShowsDashedOutlinesAtTheStartAndTheDropPlace() async {
        let start = DesktopRect(x: 10, y: 10, width: 50, height: 50), drop = DesktopRect(x: 300, y: 10, width: 80, height: 50)
        let target = DesktopTarget(point: start.center, label: "Event", frame: start, dropFrame: drop)
        let plan = DesktopHighlightPlan.plan(call: call("drag", ["from_id": 1, "to_id": 2]), target: target, frame: start, dropFrame: drop)
        XCTAssertEqual(plan?.shape, .outline(start))
        XCTAssertEqual(plan?.drop, .outline(drop))
        XCTAssertEqual(plan?.effect, .drag)
        XCTAssertEqual(DesktopFlight.sequence(for: plan!), [.fly(to: start.center), .drag(from: start.center, to: drop.center), .returnHome])
    }

    func testATargetWithNoFrameGetsARingAtThePoint() async {
        let target = DesktopTarget(point: DesktopPoint(x: 400, y: 300))
        let plan = DesktopHighlightPlan.plan(call: call("click_at", ["x": 1, "y": 2]), target: target, frame: nil)
        XCTAssertEqual(plan?.shape, .ring(DesktopPoint(x: 400, y: 300)))
        XCTAssertNil(DesktopHighlightPlan.plan(call: call("click_at"), target: DesktopTarget(), frame: nil), "no point, nothing to draw")
        XCTAssertNil(DesktopHighlightPlan.plan(call: call("key", ["combo": "cmd+t"]), target: DesktopTarget(point: DesktopPoint(x: 1, y: 1)), frame: nil))
    }

    func testThePasswordFieldLabelIsGeneric() async {
        let frame = DesktopRect(x: 0, y: 0, width: 200, height: 30)
        let target = DesktopTarget(point: frame.center, label: "Bank password", secure: true, frame: frame)
        let plan = DesktopHighlightPlan.plan(call: call("set_value", ["id": 3, "text": "hunter2"]), target: target, frame: frame)
        XCTAssertEqual(plan?.label, "Filling in a field")
        XCTAssertFalse(plan?.label.contains("password") ?? true)
    }

    func testTheOutlineFollowsTheElementAndGoesWhenItDoes() async {
        let shown = DesktopRect(x: 100, y: 100, width: 80, height: 30)
        XCTAssertEqual(DesktopHighlightPlan.follow(shown: shown, now: shown), .stay)
        let moved = DesktopRect(x: 100, y: 60, width: 80, height: 30)
        XCTAssertEqual(DesktopHighlightPlan.follow(shown: shown, now: moved), .move(moved), "it scrolled")
        XCTAssertEqual(DesktopHighlightPlan.follow(shown: shown, now: nil), .gone)
        XCTAssertEqual(DesktopHighlightPlan.follow(shown: shown, now: DesktopRect(x: 0, y: 0, width: 0, height: 0)), .gone)
    }

    func testTheFlightIsFlyThenTheEffectThenHome() async {
        let click = DesktopHighlight(shape: .ring(DesktopPoint(x: 5, y: 5)), label: "", effect: .click, landing: DesktopPoint(x: 5, y: 5))
        XCTAssertEqual(DesktopFlight.sequence(for: click), [.fly(to: DesktopPoint(x: 5, y: 5)), .ripple(at: DesktopPoint(x: 5, y: 5)), .returnHome])
    }

    // MARK: S111, the capsule

    func testTheCapsuleStatesMatchTheSheet() async {
        let listening = DesktopCapsule.make(presence: .listening, title: "Listening", detail: "Put the harbour walk on Saturday", micOpen: true)
        XCTAssertEqual(listening.icon, .flame)
        XCTAssertTrue(listening.showsStop)
        XCTAssertEqual(listening.micRow, "Say what to do", "listening has the mic row with its flames; the words are the detail")

        let working = DesktopCapsule.make(presence: .typing, title: "Moving it to Saturday at 10", detail: "Put the harbour walk on Saturday", micOpen: true)
        XCTAssertEqual(working.micRow, DesktopCapsule.micOpenText)
        let hearing = DesktopCapsule.make(presence: .typing, title: "Moving it", heard: "No, make it Sunday", micOpen: true)
        XCTAssertEqual(hearing.micRow, "\u{201C}No, make it Sunday\u{201D}")
        XCTAssertTrue(hearing.micHeard)

        let asking = DesktopCapsule.make(presence: .asking, title: "Send this to Nora?", countdown: 0.4)
        XCTAssertEqual(asking.buttons.map(\.title), ["Yes", "No"])
        XCTAssertEqual(asking.countdown, 0.4)

        let paused = DesktopCapsule.make(presence: .paused, title: "Paused. You have the mouse", micOpen: true)
        XCTAssertEqual(paused.icon, .blue)
        XCTAssertEqual(paused.buttons.map(\.title), ["Carry on", "Stop"])
        XCTAssertFalse(paused.showsStop)

        let done = DesktopCapsule.make(presence: .anythingElse, title: "Harbour walk is on Sunday", micOpen: true, countdown: 0.3)
        XCTAssertEqual(done.buttons.map(\.title), ["Done"])
        XCTAssertEqual(done.micRow, "Anything else? Just say it")

        let failed = DesktopCapsule.make(presence: .failed, title: "I couldn't find the Send button", canRetry: true)
        XCTAssertEqual(failed.icon, .warning)
        XCTAssertEqual(failed.buttons.map(\.title), ["Try again", "Close"])
    }

    func testAStepIsTheTitleWhileWorkingAndTheActionIsTheDetail() async {
        for presence in [DesktopPresence.onTheWay, .clicking, .typing, .dragging, .changingCourse] {
            let working = DesktopCapsule.make(presence: presence, title: "Pressing \u{201C}Add butter\u{201D}", detail: "put these in the cart", step: "3 of 8: butter")
            XCTAssertEqual(working.title, "3 of 8: butter", "\(presence)")
            XCTAssertEqual(working.detail, "Pressing \u{201C}Add butter\u{201D}", "\(presence)")
        }
        let plain = DesktopCapsule.make(presence: .clicking, title: "Pressing \u{201C}Add butter\u{201D}", detail: "put one thing in the cart")
        XCTAssertEqual(plain.title, "Pressing \u{201C}Add butter\u{201D}", "without steps it looks as today")
        XCTAssertEqual(plain.detail, "put one thing in the cart")
        let empty = DesktopCapsule.make(presence: .clicking, title: "Pressing", detail: "x", step: "")
        XCTAssertEqual(empty.title, "Pressing")
        // A question and the paused state keep their titles, and the question may use two lines so a total is never cut.
        let asking = DesktopCapsule.make(presence: .asking, title: "Pay \u{20AC}42.10 at shop.example?", step: "8 of 8: pay")
        XCTAssertEqual(asking.title, "Pay \u{20AC}42.10 at shop.example?")
        XCTAssertEqual(asking.titleLines, 2)
        let paused = DesktopCapsule.make(presence: .paused, title: "Paused. You have the mouse", step: "3 of 8: butter")
        XCTAssertEqual(paused.title, "Paused. You have the mouse")
        XCTAssertEqual(plain.titleLines, 1)
        XCTAssertEqual(plain.detailLines, 2)
    }

    func testTheEndOfATaskHasFourLinesOfDetailAndAFailedOneOffersContinue() async {
        XCTAssertEqual(DesktopCapsule.make(presence: .finished, title: "Done").detailLines, 4)
        XCTAssertEqual(DesktopCapsule.make(presence: .anythingElse, title: "Done").detailLines, 4)
        let failed = DesktopCapsule.make(presence: .failed, title: "Stuck at 4 of 8: butter", detail: "I stopped because...", canRetry: true, canResume: true)
        XCTAssertEqual(failed.detailLines, 4)
        XCTAssertEqual(failed.buttons.map(\.title), ["Continue", "Close"])
        let micFailed = DesktopCapsule.make(presence: .failed, title: "x", micOpen: true, canRetry: true, canResume: true)
        XCTAssertEqual(micFailed.micRow, "or say continue")
        XCTAssertEqual(DesktopCapsule.make(presence: .failed, title: "x", canRetry: true).buttons.map(\.title), ["Try again", "Close"])
    }

    func testACorrectionStrikesTheOldWordAndMarksTheNewOne() async {
        let fix = DesktopCorrection.make(request: "Put the harbour walk on Saturday at ten", correction: "No, make it Sunday")
        XCTAssertEqual(fix, DesktopCapsule.Correction(struck: "Saturday", inserted: "Sunday", request: "Put the harbour walk on Saturday at ten"))
        XCTAssertEqual(fix?.parts?.before, "Put the harbour walk on ")
        XCTAssertEqual(fix?.parts?.after, " at ten")
        XCTAssertNil(DesktopCorrection.make(request: "Open Safari", correction: "No, make it Sunday"), "nothing to strike")
        XCTAssertNil(DesktopCorrection.make(request: "Put it on Saturday", correction: "and tell Nora"), "not a correction")
    }

    func testTheCapsuleSitsBesideThePetNeverOverTheTargetAndOnScreen() async {
        let screen = DesktopRect(x: 0, y: 0, width: 1440, height: 900)
        let pet = DesktopRect(x: 1300, y: 40, width: 120, height: 120)
        let size = (width: 340.0, height: 110.0)
        let frame = DesktopCapsulePlacement.frame(size: size, pet: pet, target: nil, screens: [screen])
        XCTAssertEqual(frame.x + frame.width, pet.x - DesktopCapsulePlacement.gap, accuracy: 0.5, "beside the pet, on its left because the right edge is too close")
        XCTAssertGreaterThanOrEqual(frame.x, 8)
        XCTAssertLessThanOrEqual(frame.x + frame.width, 1440 - 8)

        let target = DesktopRect(x: frame.x, y: frame.y, width: 200, height: 60)
        let moved = DesktopCapsulePlacement.frame(size: size, pet: pet, target: target, screens: [screen])
        XCTAssertEqual(DesktopCapsulePlacement.overlap(moved, target), 0, "never covers the target")
    }

    func testTheCapsuleStaysOnTheSecondDisplayWithThePet() async {
        let main = DesktopRect(x: 0, y: 0, width: 1440, height: 900), second = DesktopRect(x: 1440, y: 0, width: 1920, height: 1080)
        let pet = DesktopRect(x: 3200, y: 900, width: 120, height: 120)
        let frame = DesktopCapsulePlacement.frame(size: (340, 110), pet: pet, target: nil, screens: [main, second])
        XCTAssertGreaterThanOrEqual(frame.x, second.x)
        XCTAssertLessThanOrEqual(frame.x + frame.width, second.x + second.width)
        XCTAssertLessThanOrEqual(frame.y + frame.height, second.y + second.height)
    }

    // MARK: Limits

    func testOverlayWindowsAreExcludedFromTheScreenshotFilter() async {
        let windows: [(id: UInt32, pid: Int32)] = [(1, 100), (2, 4242), (3, 4242), (4, 200)]
        XCTAssertEqual(DesktopOverlayWindows.excluded(windows: windows, ownPid: 4242), [2, 3])
    }

    // MARK: The agent feeds the look without waiting for it

    private var screen: FakeScreen!
    private var agent: DesktopAgent!
    private var shown: [DesktopHighlight?] = []
    private var titles: [String] = []

    private func makeAgent(_ script: [[DesktopToolCall]]) -> FakeProvider {
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        let provider = FakeProvider(script)
        agent.makeProvider = { provider }
        agent.showTarget = { [unowned self] in shown.append($0) }
        agent.onStatus = { [unowned self] in titles.append($0) }
        return provider
    }

    func testAnActionDoesNotWaitForTheAnimationAndTheTitleIsPlain() async {
        _ = makeAgent([[call("press", ["id": 2]), call("done")]])
        screen.frames = [2: DesktopRect(x: 50, y: 60, width: 100, height: 30)]
        // A flame that never lands: the hook returns at once and nothing in the agent depends on it.
        let result = await agent.run(transcript: "go", timing: DesktopTiming())
        XCTAssertEqual(result.kind, .done)
        XCTAssertEqual(screen.performed.map(\.name), ["press"])
        XCTAssertTrue(titles.contains("Pressing \u{201C}Cancel\u{201D}"), "\(titles)")
        XCTAssertEqual(shown.compactMap { $0 }.first?.shape, .outline(DesktopRect(x: 50, y: 60, width: 100, height: 30)))
        XCTAssertNil(shown.last ?? nil, "the highlight is cleared when the request ends")
    }

    func testThePresenceFollowsTheCallsAndAPause() async {
        _ = makeAgent([[call("set_value", ["id": 2, "text": "x"]), call("done")]])
        var seen: [DesktopPresence] = []
        agent.onPresence = { seen.append($0) }
        _ = await agent.run(transcript: "go", timing: DesktopTiming())
        XCTAssertEqual(seen.first, .typing)
        _ = makeAgent([[call("press", ["id": 2]), call("press", ["id": 2])], [call("done")]])
        var paused: [DesktopPresence] = []
        agent.onPresence = { paused.append($0) }
        screen.during = { [unowned self] _ in if screen.performed.count == 1 { agent.pause() } }
        let task = agent.start(transcript: "go")
        for _ in 0..<200 where agent.state != .paused { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(paused.contains(.paused))
        agent.stop(reason: "test")
        _ = await task?.value
    }

    func testThePresenceIsDerivedFromTheControllersMode() async {
        XCTAssertEqual(DesktopPresence.derive(mode: .working, starting: true, gotIt: false, step: nil, micOpen: false), .activated)
        XCTAssertEqual(DesktopPresence.derive(mode: .working, starting: false, gotIt: true, step: nil, micOpen: true), .gotIt)
        XCTAssertEqual(DesktopPresence.derive(mode: .working, starting: false, gotIt: false, step: .typing, micOpen: true), .typing)
        XCTAssertEqual(DesktopPresence.derive(mode: .finished, starting: false, gotIt: false, step: nil, micOpen: true), .anythingElse)
        XCTAssertEqual(DesktopPresence.derive(mode: .finished, starting: false, gotIt: false, step: nil, micOpen: false), .finished)
        XCTAssertEqual(DesktopPresence.derive(mode: .failed, starting: false, gotIt: false, step: nil, micOpen: true), .failed)
    }
}

// MARK: The companion beside the pet

final class DesktopCompanionTests: XCTestCase {
    func testIdleWithTheModeOnIsALowFlameAndOffIsHidden() {
        XCTAssertEqual(DesktopLantern.flame(presence: .idle, micOpen: false, level: 0, modeOn: true), DesktopFlame(.low, height: 0.22))
        XCTAssertEqual(DesktopLantern.flame(presence: .idle, micOpen: false, level: 0, modeOn: false).mode, .hidden)
        XCTAssertEqual(DesktopLantern.flame(presence: .idle, micOpen: false, level: 0).mode, .hidden)
    }

    func testTheCompanionDecodesWithAFlameDefault() throws {
        func decode(_ json: String) throws -> Config.DesktopControl { try JSONDecoder().decode(Config.DesktopControl.self, from: Data(json.utf8)) }
        XCTAssertEqual(try decode("{}").companion, .flame)
        XCTAssertEqual(try decode(#"{"companion":"heart"}"#).companion, .heart)
        XCTAssertEqual(try decode(#"{"companion":"star"}"#).companion, .star)
        XCTAssertEqual(try decode(#"{"companion":"unicorn"}"#).companion, .flame)
        XCTAssertEqual(try decode(#"{"companion":7}"#).companion, .flame)
    }

    func testTheNoteStaysForTheKindOfRequest() {
        XCTAssertEqual(DesktopNoteDuration.seconds(kind: .done, offersSettings: false, modeOn: true), 4)
        XCTAssertEqual(DesktopNoteDuration.seconds(kind: .failed, offersSettings: false, modeOn: true), 8)
        XCTAssertEqual(DesktopNoteDuration.seconds(kind: .failed, offersSettings: true, modeOn: true), 12)
        XCTAssertEqual(DesktopNoteDuration.seconds(kind: .done, offersSettings: false, modeOn: false), 3.5)
        XCTAssertEqual(DesktopNoteDuration.seconds(kind: .done, offersSettings: false, modeOn: false, followUpGrace: 6), 6)
    }
}
