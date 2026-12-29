import XCTest
@testable import IronPetCore

/// The "Lantern" look, as logic: the avatar's looks, the pet's reaction, step titles, the highlight plan, the flight, the card and its placement.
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

    // MARK: S3, S4 and S10, the avatar's looks

    func testEveryLookIsReachableFromTheState() async {
        func look(_ presence: DesktopPresence, thinking: Bool = false, result: DesktopAvatarLook.Result? = nil, modeOn: Bool = true, mic: Bool = false, level: Double = 0) -> DesktopAvatarLook {
            DesktopAvatarLook.look(presence: presence, agentThinking: thinking, result: result, modeOn: modeOn, micOpen: mic, level: level)
        }
        XCTAssertEqual(look(.idle, modeOn: false), .off)
        XCTAssertEqual(look(.idle), .listening)
        XCTAssertEqual(look(.listening, mic: true, level: 0.5), .hearing)
        XCTAssertEqual(look(.gotIt), .gotIt)
        XCTAssertEqual(look(.activated), .gotIt)
        XCTAssertEqual(look(.onTheWay, thinking: true), .thinking)
        XCTAssertEqual(look(.onTheWay), .actingClick)
        XCTAssertEqual(look(.clicking), .actingClick)
        XCTAssertEqual(look(.dragging), .actingClick)
        XCTAssertEqual(look(.typing), .actingTyping)
        XCTAssertEqual(look(.asking), .asking)
        XCTAssertEqual(look(.finished, result: .done), .done)
        XCTAssertEqual(look(.failed, result: .failed), .failed)
        XCTAssertEqual(look(.finished, result: .stopped), .stopped)
        XCTAssertEqual(Set(DesktopAvatarLook.allCases).count, 11)
        // Every presence maps to one look and a spoken correction keeps the working look.
        for presence in DesktopPresence.allCases { _ = look(presence, mic: true, level: 0.5) }
        XCTAssertEqual(look(.correction), .actingClick)
        XCTAssertEqual(look(.changingCourse, mic: true, level: 0.9), .actingClick, "the ring shows he was heard, the look stays")
    }

    func testPausedAndAnythingElseAndTheEndOfATaskWithAnOpenMicShowListening() async {
        XCTAssertEqual(DesktopAvatarLook.look(presence: .paused, agentThinking: false, result: nil, modeOn: true, micOpen: true), .listening)
        XCTAssertEqual(DesktopAvatarLook.look(presence: .anythingElse, agentThinking: false, result: .done, modeOn: true, micOpen: true), .listening,
                       "after the Done play, an open mic shows Listening with no countdown ring")
        XCTAssertEqual(DesktopAvatarLook.look(presence: .finished, agentThinking: false, result: .handedOver, modeOn: true, micOpen: true), .listening, "Passed to X")
        XCTAssertEqual(DesktopAvatarLook.look(presence: .finished, agentThinking: false, result: .done, modeOn: true, micOpen: false), .done)
        XCTAssertEqual(DesktopPresence.derive(mode: .finished, starting: false, gotIt: false, step: nil, micOpen: true, playingDone: true), .finished)
    }

    func testOnlyTheRingFollowsTheVoice() async {
        let quiet = DesktopAvatarRing.make(level: 0, reduceMotion: false), mid = DesktopAvatarRing.make(level: 0.5, reduceMotion: false)
        let loud = DesktopAvatarRing.make(level: 1, reduceMotion: false)
        XCTAssertLessThan(quiet.scale, mid.scale)
        XCTAssertLessThan(mid.scale, loud.scale)
        XCTAssertLessThan(quiet.opacity, mid.opacity)
        XCTAssertLessThan(mid.opacity, loud.opacity)
        XCTAssertGreaterThan(quiet.pulsePeriod, mid.pulsePeriod, "louder pulses faster")
        XCTAssertGreaterThan(mid.pulsePeriod, loud.pulsePeriod)
        let calm = DesktopAvatarRing.make(level: 0, reduceMotion: true), shouting = DesktopAvatarRing.make(level: 1, reduceMotion: true)
        XCTAssertEqual(calm.scale, shouting.scale, "Reduce Motion changes brightness only")
        XCTAssertEqual(shouting.pulsePeriod, 0)
        XCTAssertLessThan(calm.opacity, shouting.opacity)
    }

    func testTheAppearAndDisappearDurations() async {
        let plan = DesktopMotionPlan.make(reduceMotion: false), reduced = DesktopMotionPlan.make(reduceMotion: true)
        XCTAssertEqual(plan.appearSeconds, 1.1)
        XCTAssertEqual(plan.disappearSeconds, 0.8)
        XCTAssertTrue(plan.squashesPet)
        XCTAssertEqual(reduced.appearSeconds, 0.15)
        XCTAssertEqual(reduced.disappearSeconds, 0.15)
        XCTAssertFalse(reduced.squashesPet)
    }

    func testTheLevelMapping() async {
        XCTAssertEqual(DesktopLantern.level(rms: 0), 0)
        XCTAssertEqual(DesktopLantern.level(rms: 0.005), 0, "a quiet room reads zero")
        let quiet = DesktopLantern.level(rms: 0.02), speech = DesktopLantern.level(rms: 0.1), loud = DesktopLantern.level(rms: 0.5)
        XCTAssertTrue(0 < quiet && quiet < speech && speech < loud)
        XCTAssertEqual(loud, 1)
        XCTAssertGreaterThan(speech, 0.5)
    }

    func testTheLevelRisesFastAndFallsSlowly() async {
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
        XCTAssertEqual(DesktopStepTitle.title(for: call("press", ["id": 4]), label: "Save"), "Clicking \u{201C}Save\u{201D}")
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
        XCTAssertEqual(plan?.label, "Clicking \u{201C}Save\u{201D}")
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

    // MARK: S5, S6 and S7, the card

    func testAnApprovalHasYesAndNoAndASendingStepSaysYesSend() async {
        XCTAssertEqual(DesktopCard.approval("Pay \u{20AC}42.10 at shop.example?").buttons.map(\.title), ["Yes", "No"])
        XCTAssertEqual(DesktopCard.approval("Send this to Nora?").buttons.map(\.title), ["Yes, send", "No"])
        XCTAssertEqual(DesktopCard.approval("Send this to Nora?").hint, "Or say yes or no.")
        XCTAssertEqual(DesktopCard.fadeSeconds, 0.2)
        XCTAssertEqual(DesktopCard.questionFontSize, 16)
        XCTAssertNil(DesktopCard.approval("Send it?").lifetime, "an approval stays until it is answered")
    }

    func testAClarifyingQuestionHasNoButtons() async {
        let card = DesktopCard.question("Which Nora?")
        XCTAssertEqual(card.kind, .question)
        XCTAssertTrue(card.buttons.isEmpty)
        XCTAssertTrue(DesktopCard.asksBack("I found two. Which Nora?"))
        XCTAssertTrue(DesktopCard.asksBack("Which one?  "))
        XCTAssertFalse(DesktopCard.asksBack("Done."))
    }

    func testAFailureCardShowsTheReasonAndOffersSettingsOnlyWhenSomethingIsMissing() async {
        let plain = DesktopCard.failure("I couldn't find the Send button", offersSettings: false)
        XCTAssertEqual(plain.text, "I couldn't find the Send button")
        XCTAssertTrue(plain.buttons.isEmpty)
        XCTAssertFalse(plain.offersSettings)
        let missing = DesktopCard.failure("There is no Anthropic key.", offersSettings: true)
        XCTAssertEqual(missing.buttons.map(\.title), ["Open Settings"])
        XCTAssertTrue(missing.offersSettings)
        XCTAssertEqual(missing.lifetime, 6)
        XCTAssertEqual(DesktopCard.failureSeconds, 6)
    }

    func testSettingsAreOfferedForAMissingKeyPermissionOrSpeechSetup() async {
        let key = "There is no Anthropic key. Add one in Settings, under the built-in agent."
        func needs(_ reason: String) -> Bool { DesktopCard.needsSettings(reason, missingKey: key) }
        XCTAssertTrue(needs(key))
        XCTAssertTrue(needs("ironpet can't use the microphone. Allow it under System Settings \u{2192} Privacy & Security \u{2192} Microphone, then try again."))
        XCTAssertTrue(needs("ironpet has no Accessibility access. The user allows it in System Settings > Privacy & Security > Accessibility."))
        XCTAssertTrue(needs("ironpet has no Screen Recording access. The user allows it in System Settings > Privacy & Security > Screen Recording."))
        XCTAssertTrue(needs(DesktopSTT.problem(.server(baseURL: "", model: ""), parakeet: .ready)!))
        XCTAssertTrue(needs(DesktopSTT.problem(.device, parakeet: .missing)!))
        XCTAssertFalse(needs("I couldn't find the Send button"))
        XCTAssertFalse(needs("The desktop agent is busy."))
    }

    func testTheEndOfARequestHoldsItsLookBrieflyAndAFailureAsLongAsItsCard() async {
        XCTAssertEqual(DesktopAvatarHold.seconds(.done), 1.4)
        XCTAssertEqual(DesktopAvatarHold.seconds(.stopped), 1)
        XCTAssertEqual(DesktopAvatarHold.seconds(.failed), DesktopCard.failureSeconds)
        XCTAssertEqual(DesktopAvatarHold.seconds(.handedOver), 0)
    }

    func testACorrectionStrikesTheOldWordAndMarksTheNewOne() async {
        let fix = DesktopCorrection.make(request: "Put the harbour walk on Saturday at ten", correction: "No, make it Sunday")
        XCTAssertEqual(fix, DesktopCorrection.Swap(struck: "Saturday", inserted: "Sunday", request: "Put the harbour walk on Saturday at ten"))
        XCTAssertNil(DesktopCorrection.make(request: "Open Safari", correction: "No, make it Sunday"), "nothing to strike")
        XCTAssertNil(DesktopCorrection.make(request: "Put it on Saturday", correction: "and tell Nora"), "not a correction")
    }

    func testTheCardSitsBesideTheAvatarNeverOverTheTargetAndOnScreen() async {
        let screen = DesktopRect(x: 0, y: 0, width: 1440, height: 900)
        let pet = DesktopRect(x: 1300, y: 40, width: 120, height: 120)
        let size = (width: 340.0, height: 110.0)
        let frame = DesktopCardPlacement.frame(size: size, anchor: pet, target: nil, screens: [screen])
        XCTAssertEqual(frame.x + frame.width, pet.x - DesktopCardPlacement.gap, accuracy: 0.5, "beside the pet, on its left because the right edge is too close")
        XCTAssertGreaterThanOrEqual(frame.x, 8)
        XCTAssertLessThanOrEqual(frame.x + frame.width, 1440 - 8)

        let target = DesktopRect(x: frame.x, y: frame.y, width: 200, height: 60)
        let moved = DesktopCardPlacement.frame(size: size, anchor: pet, target: target, screens: [screen])
        XCTAssertEqual(DesktopCardPlacement.overlap(moved, target), 0, "never covers the target")
    }

    // S77
    func testTheCardOpensOnTheHelpersSideAndNeverOverThePet() async {
        let screen = DesktopRect(x: 0, y: 0, width: 1440, height: 900)
        let pet = DesktopRect(x: 1100, y: 200, width: 120, height: 120)
        let helper = DesktopRect(x: 1076, y: 198, width: 40, height: 40)
        let size = (width: 340.0, height: 110.0)
        let left = DesktopCardPlacement.frame(size: size, anchor: helper, target: nil, screens: [screen], side: .left, pet: pet)
        XCTAssertEqual(left.x + left.width, helper.x - DesktopCardPlacement.gap, accuracy: 0.5, "left of the helper")
        XCTAssertEqual(DesktopCardPlacement.overlap(left, pet), 0)
        // With no room on the helper's side the card goes elsewhere, never over the pet.
        let cramped = DesktopRect(x: 0, y: 0, width: 520, height: 900)
        let tight = DesktopCardPlacement.frame(size: size, anchor: DesktopRect(x: 340, y: 198, width: 40, height: 40), target: nil,
                                               screens: [cramped], side: .right, pet: DesktopRect(x: 220, y: 200, width: 120, height: 120))
        XCTAssertEqual(DesktopCardPlacement.overlap(tight, DesktopRect(x: 220, y: 200, width: 120, height: 120)), 0)
        // The defaults keep today's result.
        let anchor = DesktopRect(x: 300, y: 300, width: 40, height: 40)
        XCTAssertEqual(DesktopCardPlacement.frame(size: size, anchor: anchor, target: nil, screens: [screen]),
                       DesktopCardPlacement.frame(size: size, anchor: anchor, target: nil, screens: [screen], side: .right, pet: nil))
    }

    func testTheCardStaysOnTheSecondDisplayWithTheAvatar() async {
        let main = DesktopRect(x: 0, y: 0, width: 1440, height: 900), second = DesktopRect(x: 1440, y: 0, width: 1920, height: 1080)
        let pet = DesktopRect(x: 3200, y: 900, width: 120, height: 120)
        let frame = DesktopCardPlacement.frame(size: (340, 110), anchor: pet, target: nil, screens: [main, second])
        XCTAssertGreaterThanOrEqual(frame.x, second.x)
        XCTAssertLessThanOrEqual(frame.x + frame.width, second.x + second.width)
        XCTAssertLessThanOrEqual(frame.y + frame.height, second.y + second.height)
    }

    // MARK: Limits

    func testTheDesktopAppsWindowsAreExcludedToo() async {
        let windows: [(id: UInt32, pid: Int32, bundleId: String?)] = [
            (1, 100, "com.apple.Notes"), (2, 4242, "ai.ironpet.mac"), (3, 300, "ai.ironpet.desktop"), (4, 301, "ai.ironpet.desktop.dev"), (5, 302, nil),
        ]
        XCTAssertEqual(DesktopOverlayWindows.excluded(windows: windows, ownPid: 4242), [2, 3, 4])
        XCTAssertTrue(DesktopOverlayWindows.isDesktopApp(bundleId: "ai.ironpet.desktop"))
        XCTAssertFalse(DesktopOverlayWindows.isDesktopApp(bundleId: "ai.ironpet.mac"))
        XCTAssertFalse(DesktopOverlayWindows.isDesktopApp(bundleId: nil))
        XCTAssertEqual(DesktopRecordingGeometry.excludedWindows(all: windows, ownPid: 4242, refused: [1, 9]), [2, 3, 4, 1])
    }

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
        XCTAssertTrue(titles.contains("Clicking \u{201C}Cancel\u{201D}"), "\(titles)")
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
    func testTheCompanionDecodesWithAFlameDefault() throws {
        func decode(_ json: String) throws -> Config.DesktopControl { try JSONDecoder().decode(Config.DesktopControl.self, from: Data(json.utf8)) }
        XCTAssertEqual(try decode("{}").companion, .flame)
        XCTAssertEqual(try decode(#"{"companion":"heart"}"#).companion, .heart)
        XCTAssertEqual(try decode(#"{"companion":"star"}"#).companion, .star)
        XCTAssertEqual(try decode(#"{"companion":"unicorn"}"#).companion, .flame)
        XCTAssertEqual(try decode(#"{"companion":7}"#).companion, .flame)
    }
}
