import XCTest
@testable import IronPetCore

/// Desktop mode on the server (S1, S4, S5, S8): the mode stays on between requests, and every off path ends it with the Swift app's wording.
@MainActor
final class DesktopModeServerTests: XCTestCase {
    private var screen: FakeScreen!
    private var agent: DesktopAgent!
    private var runner: DesktopAgentRunner!
    private var api: DesktopAgentAPI!
    private var provider: FakeProvider?
    private var store: ConfigStore!
    private var clock = Date(timeIntervalSince1970: 1_000_000)
    private var quiet: DesktopQuiet?
    private var logged: [String] = []

    override func setUp() async throws {
        try await super.setUp()
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { [unowned self] in screen.appExists($0) }))
        agent.makeProvider = { [unowned self] in provider }
        var config = Config()
        config.desktopControl.enabled = true
        store = ConfigStore(memory: config)
        runner = DesktopAgentRunner(agent: agent, config: { [unowned self] in store.config })
        runner.sleeper = { seconds in
            if seconds >= DesktopAgentRunner.answerTimeout { try? await Task.sleep(nanoseconds: 3_600_000_000_000) }
        }
        runner.transcribe = { clip, _ in String(decoding: clip, as: UTF8.self) }
        runner.writeLog = { [unowned self] in logged.append($0) }
        api = DesktopAgentAPI(runner: runner, events: APIEventBus(), settings: SettingsAPI(store: store))
        api.now = { [unowned self] in clock }
        api.quiet = { [unowned self] in quiet }
    }

    private func call(_ name: String, _ args: [String: Any] = [:]) -> DesktopToolCall { DesktopToolCall(name: name, args: args) }
    private func done(_ summary: String = "Finished.") -> DesktopToolCall { call("done", ["summary": summary]) }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), what)
    }

    // MARK: S1

    func testTheModeKeepsListeningAfterARequestAndAcceptsTheNextOne() async throws {
        try api.setMode(on: true, reason: nil)
        XCTAssertEqual(runner.view.mode, .listening)
        XCTAssertTrue(runner.view.modeOn)
        XCTAssertEqual(runner.view.json["mode_on"] as? Bool, true)

        let first = FakeProvider([[done("First request.")]])
        provider = first
        try api.start(clip: Data("press cancel".utf8), mime: "audio/wav")
        let run = try XCTUnwrap(api.currentRun)
        XCTAssertEqual(runner.view.mode, .working)
        await run.value
        XCTAssertEqual(first.histories.count, 1, "the first clip ran")
        try await waitUntil("the view returns to listening") { self.runner.view.mode == .listening }
        XCTAssertTrue(runner.view.modeOn)
        XCTAssertNotEqual(runner.view.look, .off, "the look is not off while the mode listens")

        provider = FakeProvider([[done("Second request.")]])
        try api.start(clip: Data("press ok".utf8), mime: "audio/wav")
        try await XCTUnwrap(api.currentRun).value
        XCTAssertEqual(provider?.histories.count, 1, "the second clip ran with no second press")
        try await waitUntil("listening again") { self.runner.view.mode == .listening }
        XCTAssertTrue(runner.view.modeOn)
    }

    func testTheModeIsRefusedWhileDesktopControlIsOffAndAnUnknownReasonIsInvalid() async throws {
        store.update { $0.desktopControl.enabled = false }
        XCTAssertThrowsError(try api.setMode(on: true, reason: nil)) { error in
            XCTAssertEqual((error as? APIError)?.code, .unavailable)
        }
        XCTAssertFalse(runner.modeOn)
        store.update { $0.desktopControl.enabled = true }
        try api.setMode(on: true, reason: nil)
        for reason in [nil, "call", "bogus"] as [String?] {
            XCTAssertThrowsError(try api.setMode(on: false, reason: reason)) { error in
                XCTAssertEqual((error as? APIError)?.code, .invalid)
            }
        }
        XCTAssertTrue(runner.modeOn, "a refused reason leaves the mode on")
    }

    // MARK: S4

    func testTheShortcutOffStopsARunningTaskPublishesModeOffAndShowsNoCard() async throws {
        try api.setMode(on: true, reason: nil)
        provider = FakeProvider([[call("press", ["id": 2, "needs_confirmation": true])], [done()]])
        try api.start(clip: Data("cancel the review".utf8), mime: "audio/wav")
        let run = try XCTUnwrap(api.currentRun)
        try await waitUntil("the question shows") { self.runner.view.mode == .asking }

        try api.setMode(on: false, reason: "shortcut")
        await run.value
        XCTAssertTrue(screen.performed.isEmpty)
        XCTAssertEqual(agent.currentTask?.ending, .stopped(by: .modeOff(.shortcut)))
        XCTAssertFalse(runner.view.modeOn)
        XCTAssertEqual(runner.view.json["mode_on"] as? Bool, false)
        XCTAssertNil(runner.view.card, "the user's own off shows no card")
        XCTAssertEqual(runner.view.look, .off)
        XCTAssertNil(runner.view.flame)
        XCTAssertTrue(logged.contains("Desktop mode off: shortcut"), "\(logged)")
        // The mode stays off: a later view does not listen.
        try await waitUntil("the helper goes back into the pet") { self.runner.view.mode == .idle }
    }

    func testTheMainAgentClosingTheHelperTurnsTheModeOff() async {
        try? api.setMode(on: true, reason: nil)
        XCTAssertTrue(runner.closeHelper())
        XCTAssertFalse(runner.modeOn)
        XCTAssertEqual(runner.view.card?.text, DesktopModeOffReason.mainAgent.text)
    }

    // MARK: S5

    func testACallTurnsTheModeOffAfterFourSecondsAndNamesTheApp() async throws {
        try api.setMode(on: true, reason: nil)
        quiet = .call(apps: ["com.google.Chrome"])
        api.tickMode()
        clock += 3
        api.tickMode()
        XCTAssertTrue(runner.modeOn, "a call of 3 s does not count")
        quiet = nil
        clock += 0.5
        api.tickMode()
        quiet = .call(apps: ["com.google.Chrome"])
        clock += 0.5
        api.tickMode()
        clock += 3.9
        api.tickMode()
        XCTAssertTrue(runner.modeOn, "the hold starts again after a gap")
        clock += 0.2
        api.tickMode()
        XCTAssertFalse(runner.modeOn)
        XCTAssertEqual(runner.view.card?.text, "Google Chrome is using the microphone, so desktop mode turned off.")
        XCTAssertEqual(runner.view.json["mode_on"] as? Bool, false)
        quiet = nil
        clock += 10
        api.tickMode()
        XCTAssertFalse(runner.modeOn, "the mode stays off after the call ends")
    }

    func testAMeetingAndALockedScreenTurnTheModeOffOnTheFirstTick() async throws {
        for (reason, text) in [(DesktopQuiet.meeting, "A meeting is being recorded, so desktop mode turned off."),
                               (.lockedScreen, "The screen is locked, so desktop mode turned off.")] {
            try api.setMode(on: true, reason: nil)
            quiet = reason
            api.tickMode()
            XCTAssertFalse(runner.modeOn)
            XCTAssertEqual(runner.view.card?.text, text)
            quiet = nil
            api.tickMode()
            XCTAssertFalse(runner.modeOn)
        }
    }

    func testTurningDesktopControlOffInSettingsTurnsTheModeOff() async throws {
        try api.setMode(on: true, reason: nil)
        store.update { $0.desktopControl.enabled = false }
        api.tickMode()
        XCTAssertFalse(runner.modeOn)
        XCTAssertEqual(runner.view.card?.text, DesktopModeOffReason.settings.text)
    }

    // MARK: S6, S8

    func testTheClientsOwnReasonsKeepTheSwiftAppsWording() async throws {
        let cases: [(String, String?)] = [
            ("esc-twice", nil), ("close-button", nil), ("voice-shortcut", nil),
            ("voice-mode", "Voice mode took the microphone, so desktop mode turned off."),
            ("mic-failed", "The microphone stopped working, so desktop mode turned off."),
            ("mic-stalled", "The microphone stopped delivering sound, so desktop mode turned off."),
        ]
        for (tag, text) in cases {
            try api.setMode(on: true, reason: nil)
            try api.setMode(on: false, reason: tag)
            XCTAssertFalse(runner.modeOn, tag)
            XCTAssertEqual(runner.view.card?.text, text, tag)
        }
    }

    func testTheClientsMeetingReasonTurnsTheModeOffWithTheMeetingWording() async throws {
        try api.setMode(on: true, reason: nil)
        try api.setMode(on: false, reason: "meeting")
        XCTAssertFalse(runner.modeOn)
        XCTAssertEqual(runner.view.card?.text, "A meeting is being recorded, so desktop mode turned off.")
    }

    func testAnOffWithTheModeAlreadyOffDoesNothing() async throws {
        let before = runner.view.revision
        try api.setMode(on: false, reason: "shortcut")
        XCTAssertEqual(runner.view.revision, before)
    }
}
