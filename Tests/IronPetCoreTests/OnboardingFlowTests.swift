import XCTest
@testable import IronPetCore

final class OnboardingFlowTests: XCTestCase {
    private var directory: URL!
    private var store: OnboardingStore!
    private let all = OnboardingStep.allCases

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-onboarding-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = OnboardingStore(file: directory.appendingPathComponent("onboarding.json"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: S1, S2 first-run detection

    func testFirstRunOnAMacWhereIronPetNeverRan() {
        XCTAssertTrue(store.isNeeded(configExists: false, legacyCompleted: false))
    }

    func testNoOnboardingWhenConfigExistsOrOldWelcomeFinished() {
        XCTAssertFalse(store.isNeeded(configExists: true, legacyCompleted: false))
        XCTAssertFalse(store.isNeeded(configExists: false, legacyCompleted: true))
    }

    // MARK: S3 Back keeps answers

    func testBackReturnsToThePreviousStepWithItsAnswer() {
        var flow = OnboardingFlow(steps: all)
        flow.next()                      // agent
        flow.answer("Claude Code")
        flow.next()                      // apps
        flow.next()                      // voice
        flow.next()                      // screen
        XCTAssertEqual(flow.current, .screen)
        flow.back()
        XCTAssertEqual(flow.current, .voice)
        flow.back()
        flow.back()
        XCTAssertEqual(flow.current, .agent)
        XCTAssertEqual(flow.answer(for: .agent), "Claude Code")
    }

    func testBackIsUnavailableOnTheFirstStep() {
        var flow = OnboardingFlow(steps: all)
        XCTAssertFalse(flow.canGoBack)
        flow.back()
        XCTAssertEqual(flow.current, .welcome)
    }

    // MARK: S4 skipped steps on the ready summary

    func testSkippedStepShowsASettingsLinkOnTheSummary() {
        var flow = OnboardingFlow(steps: all)
        flow.next(); flow.answer("Claude Code"); flow.next()
        flow.skip()                      // apps
        XCTAssertTrue(flow.progress.skipped.contains(.apps))
        let apps = flow.summary.first { $0.step == .apps }
        XCTAssertNil(apps?.detail)
        XCTAssertEqual(apps?.settingsPage, "integrations")
        XCTAssertEqual(flow.summary.first { $0.step == .agent }?.detail, "Claude Code")
        XCTAssertNil(flow.summary.first { $0.step == .agent }?.settingsPage)
    }

    func testAnsweringAfterSkippingClearsTheSkip() {
        var flow = OnboardingFlow(steps: all)
        flow.next(); flow.next()
        flow.skip()
        flow.back()
        flow.answer("Gmail")
        XCTAssertFalse(flow.progress.skipped.contains(.apps))
        XCTAssertEqual(flow.summary.first { $0.step == .apps }?.detail, "Gmail")
    }

    func testWelcomeAgentAndReadyCannotBeSkipped() {
        for step in [OnboardingStep.welcome, .agent, .ready] { XCTAssertFalse(step.canSkip) }
        for step in [OnboardingStep.apps, .voice, .screen, .aboutYou, .pet] { XCTAssertTrue(step.canSkip) }
        var flow = OnboardingFlow(steps: all)
        flow.skip()
        XCTAssertEqual(flow.current, .welcome)
    }

    func testEverySettingsLinkPointsAtARealSettingsPage() {
        let pages: Set = ["general", "memory", "inbox", "prompts", "automations", "integrations", "voice", "meetings", "usage", "screen", "devices"]
        for step in all { if let page = step.settingsPage { XCTAssertTrue(pages.contains(page), "\(step)") } }
    }

    // MARK: S5 Not now

    func testNotNowIsSavedAndDoesNotReopen() {
        var flow = OnboardingFlow()
        flow.finish()
        store.save(flow.progress)
        XCTAssertFalse(store.isNeeded(configExists: false, legacyCompleted: false))
    }

    // MARK: S6 resume

    func testProgressResumesAtTheSavedStepEvenAfterConfigExists() {
        var flow = OnboardingFlow(steps: all)
        flow.next(); flow.answer("Codex"); flow.next(); flow.skip()
        store.save(flow.progress)
        XCTAssertTrue(store.isNeeded(configExists: true, legacyCompleted: false))
        let restored = OnboardingFlow(progress: store.load() ?? OnboardingProgress(), steps: all)
        XCTAssertEqual(restored.current, .voice)
        XCTAssertEqual(restored.answer(for: .agent), "Codex")
        XCTAssertTrue(restored.progress.skipped.contains(.apps))
    }

    func testSavedStepThatNoLongerExistsFallsBackToTheFirst() {
        var progress = OnboardingProgress()
        progress.step = .voice
        let flow = OnboardingFlow(progress: progress)   // implemented steps only
        XCTAssertEqual(flow.current, .welcome)
    }

    func testCorruptOrUnknownFileDoesNotCrash() throws {
        try Data("{\"step\":\"bogus\",\"answers\":{\"nope\":\"x\"}}".utf8).write(to: store.file)
        let progress = try XCTUnwrap(store.load())
        XCTAssertEqual(progress.step, .welcome)
        XCTAssertTrue(progress.answers.isEmpty)
    }

    // MARK: S7 indicator

    func testIndicatorNamesEveryStepAndItsNumberOfEight() {
        let expected = ["Welcome · 1 of 8", "Agent · 2 of 8", "Apps · 3 of 8", "Voice · 4 of 8", "Screen · 5 of 8",
                        "About you · 6 of 8", "Pet · 7 of 8", "Ready · 8 of 8"]
        XCTAssertEqual(all.map(\.indicator), expected)
    }

    func testWindowShowsOnlyImplementedStepsButKeepsTheirNumbers() {
        var flow = OnboardingFlow()
        XCTAssertEqual(flow.steps, [.welcome, .agent, .ready])
        flow.next()
        XCTAssertEqual(flow.current, .agent)
        XCTAssertEqual(flow.current.indicator, "Agent · 2 of 8")
        flow.answer("Claude Code · default models")
        flow.next()
        XCTAssertEqual(flow.current, .ready)
        XCTAssertEqual(flow.current.indicator, "Ready · 8 of 8")
        XCTAssertTrue(flow.isLast)
        XCTAssertEqual(flow.summary.map(\.detail), ["Claude Code · default models"])
    }
}
