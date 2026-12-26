@testable import IronPetKit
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
        for step in [OnboardingStep.apps, .voice, .screen, .aboutYou, .pet, .openAtLogin] { XCTAssertTrue(step.canSkip) }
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
        progress.step = .apps
        // A build that has no Apps screen. Every slot has a screen now, so the list is explicit.
        let flow = OnboardingFlow(progress: progress, steps: [.welcome, .ready])
        XCTAssertEqual(flow.current, .welcome)
    }

    func testCorruptOrUnknownFileDoesNotCrash() throws {
        try Data("{\"step\":\"bogus\",\"answers\":{\"nope\":\"x\"}}".utf8).write(to: store.file)
        let progress = try XCTUnwrap(store.load())
        XCTAssertEqual(progress.step, .welcome)
        XCTAssertTrue(progress.answers.isEmpty)
    }

    // MARK: S7 indicator

    func testIndicatorNamesEveryStepAndItsNumberOfNine() {
        let expected = ["Welcome · 1 of 9", "Agent · 2 of 9", "Apps · 3 of 9", "Voice · 4 of 9", "Screen · 5 of 9",
                        "About you · 6 of 9", "Pet · 7 of 9", "Open at login · 8 of 9", "Ready · 9 of 9"]
        XCTAssertEqual(all.map(\.indicator), expected)
    }

    func testWindowShowsOnlyImplementedStepsButKeepsTheirNumbers() {
        var flow = OnboardingFlow(steps: [.welcome, .aboutYou, .ready])
        XCTAssertEqual(flow.steps, [.welcome, .aboutYou, .ready])
        flow.next()
        XCTAssertEqual(flow.current, .aboutYou)
        XCTAssertEqual(flow.current.indicator, "About you · 6 of 9")
        flow.next()
        XCTAssertEqual(flow.current, .ready)
        XCTAssertEqual(flow.current.indicator, "Ready · 9 of 9")
        XCTAssertTrue(flow.isLast)
        XCTAssertEqual(flow.summary.map(\.step), [.aboutYou])
    }

    // MARK: S4 Open at login slot

    func testOpenAtLoginSitsBeforeReadyAndBackFromReadyReturnsToIt() {
        let steps = OnboardingStep.implemented
        XCTAssertEqual(steps.count, OnboardingStep.total)
        XCTAssertEqual(steps.suffix(2), [.openAtLogin, .ready])
        var flow = OnboardingFlow(steps: steps)
        while flow.current != .ready { flow.next() }
        flow.back()
        XCTAssertEqual(flow.current, .openAtLogin)
        XCTAssertEqual(OnboardingStep.openAtLogin.settingsPage, "general")
        XCTAssertEqual(flow.summary.last?.step, .openAtLogin)
    }

    // MARK: Apps step

    func testNotSignedInDisablesTilesAndContinueButSkipWorks() {
        let step = OnboardingApps(state: .signedOut, apps: [])
        XCTAssertFalse(step.tilesEnabled)
        XCTAssertFalse(step.canContinue)
        XCTAssertNil(step.answer)
        XCTAssertEqual(OnboardingApps.tiles.map(\.name), ["Gmail", "Google Calendar", "Slack", "Notion", "Outlook", "GitHub"])

        var flow = OnboardingFlow(steps: [.welcome, .apps, .ready])
        flow.next()
        XCTAssertEqual(flow.current, .apps)
        XCTAssertTrue(flow.canSkip)
        flow.skip()
        XCTAssertEqual(flow.current, .ready)
    }

    func testSigningInWhileTheBrowserIsOpenKeepsTilesAndContinueOff() {
        let step = OnboardingApps(state: .signingIn, apps: [])
        XCTAssertTrue(step.signingIn)
        XCTAssertFalse(step.tilesEnabled)
        XCTAssertFalse(step.canContinue)
    }

    func testSignedInWithGmailAndCalendarShowsChecksAndEnablesContinue() {
        let apps = [ComposioApp(slug: "gmail", name: "Gmail", connected: true), ComposioApp(slug: "googlecalendar", name: "Google Calendar", connected: true),
                    ComposioApp(slug: "slack", name: "Slack", connected: false), ComposioApp(slug: "googledrive", name: "Google Drive", connected: true)]
        let step = OnboardingApps(state: .signedIn(account: "me@example.com"), apps: apps)
        XCTAssertTrue(step.tilesEnabled)
        XCTAssertTrue(step.canContinue)
        let connected = OnboardingApps.tiles.filter(step.isConnected).map(\.slug)
        XCTAssertEqual(connected, ["gmail", "googlecalendar"], "an app outside the six tiles does not count")
        XCTAssertEqual(step.answer, "Gmail, Google Calendar")
    }

    func testSignedInWithNothingConnectedStillAnswers() {
        XCTAssertEqual(OnboardingApps(state: .signedIn(account: "x"), apps: []).answer, "Signed in to Composio")
    }

    func testSkippingAppsShowsSetUpInSettingsOnTheReadySummary() {
        var flow = OnboardingFlow(steps: [.welcome, .apps, .ready])
        flow.next()                      // apps
        flow.skip()
        let row = flow.summary.first { $0.step == .apps }
        XCTAssertNil(row?.detail)
        XCTAssertEqual(row?.settingsPage, "integrations")
    }

    func testConnectingAppsFillsTheReadySummary() {
        var flow = OnboardingFlow(steps: [.welcome, .apps, .ready])
        flow.next()
        flow.answer("Gmail, Google Calendar")
        flow.next()
        XCTAssertEqual(flow.summary.first { $0.step == .apps }?.detail, "Gmail, Google Calendar")
    }
}
