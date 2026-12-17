import XCTest
@testable import IronPetCore

/// Voice without the desktop agent: every request goes to the main agent when the desktop agent cannot act.
@MainActor
final class DesktopRouteTests: XCTestCase {
    private var screen: FakeScreen!
    private var agent: DesktopAgent!
    private var provider: FakeProvider!
    private var sent: [DesktopHandoverRequest] = []
    private var route: DesktopRoute = .mainAgent(.desktopControlOff)

    private func makeAgent(script: [[DesktopToolCall]] = [[DesktopToolCall(name: "done", args: ["summary": "On screen."])]]) {
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { $0.lowercased() == "safari" }))
        provider = FakeProvider(script)
        agent.makeProvider = { [unowned self] in provider }
        agent.mainAgentName = { "Ghost" }
        agent.handOver = { [unowned self] request in sent.append(request); return .passed }
        agent.route = { [unowned self] in route }
    }

    private func run(_ text: String, gate: DesktopActionGate? = nil) async -> DesktopAgentResult {
        await agent.run(transcript: text, timing: DesktopTiming(), gate: gate)
    }

    private func assertScreenUntouched(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(screen.reads, 0, "no window was read", file: file, line: line)
        XCTAssertTrue(screen.performed.isEmpty, "nothing was done on screen", file: file, line: line)
        XCTAssertTrue(screen.handoverAsked.isEmpty, "no context was taken", file: file, line: line)
        XCTAssertTrue(provider.histories.isEmpty, "no desktop model was called", file: file, line: line)
    }

    // MARK: The routing type (S1, S2, S3)

    func testDesktopControlOffSendsRequestsToTheMainAgent() {
        XCTAssertEqual(DesktopRoute.choose(desktopControl: false, accessibility: true, modelReady: true, locked: false), .mainAgent(.desktopControlOff))
    }

    func testEveryMissingPartGivesTheMainAgentAndNamesTheReason() {
        XCTAssertEqual(DesktopRoute.choose(desktopControl: true, accessibility: false, modelReady: true, locked: false), .mainAgent(.noAccessibility))
        XCTAssertEqual(DesktopRoute.choose(desktopControl: true, accessibility: true, modelReady: false, locked: false), .mainAgent(.noModel))
        XCTAssertEqual(DesktopRoute.choose(desktopControl: true, accessibility: true, modelReady: true, locked: true), .mainAgent(.locked))
    }

    func testAllPartsPresentKeepTheDesktopAgent() {
        XCTAssertEqual(DesktopRoute.choose(desktopControl: true, accessibility: true, modelReady: true, locked: false), .desktopAgent)
    }

    func testTheLogPhraseHoldsNoWords() {
        for why in [DesktopRoute.Why.desktopControlOff, .locked, .noAccessibility, .noModel] { XCTAssertFalse(why.logPhrase.isEmpty) }
    }

    // MARK: The request path (S1, S2, S3)

    func testWithDesktopControlOffTheExactWordsReachTheMainAgentAndNothingElseRuns() async {
        makeAgent()
        route = .mainAgent(.desktopControlOff)
        let result = await run("open Safari and check my email")
        XCTAssertEqual(sent.map(\.words), ["open Safari and check my email"], "not even a fast-path phrase runs here")
        XCTAssertNil(sent.first?.context)
        XCTAssertNil(sent.first?.note)
        XCTAssertEqual(result.kind, .done)
        XCTAssertTrue(result.handedOver, "the chat reads the answer, so this agent says nothing")
        XCTAssertNil(DesktopSpeechPolicy.line(for: result, speakReplies: true))
        assertScreenUntouched()
    }

    func testWithoutAccessibilityOrAModelTheSameHappens() async {
        for why in [DesktopRoute.Why.noAccessibility, .noModel] {
            makeAgent()
            route = .mainAgent(why)
            sent = []
            let result = await run("what is on my calendar")
            XCTAssertEqual(sent.map(\.words), ["what is on my calendar"])
            XCTAssertTrue(result.handedOver)
            assertScreenUntouched()
        }
    }

    func testALockedMacSendsTheWordsWithNoScreenContext() async {
        makeAgent()
        agent.locked = { true }
        route = .mainAgent(.locked)
        let result = await run("remind me to call Sam")
        XCTAssertEqual(sent.map(\.words), ["remind me to call Sam"])
        XCTAssertNil(sent.first?.context)
        XCTAssertEqual(result.kind, .done)
        assertScreenUntouched()
    }

    func testDesktopDoStaysRefusedOnALockedMac() async {
        makeAgent()
        agent.locked = { true }
        route = .mainAgent(.locked)
        agent.startedByChat = true
        let result = await run("open Safari")
        XCTAssertTrue(sent.isEmpty, "a request the chat waits for cannot go back to the chat")
        XCTAssertEqual(result.kind, .failed)
        XCTAssertEqual(result.summary, DesktopAgent.lockedMessage)
        assertScreenUntouched()
    }

    func testAFailedHandOverSaysSo() async {
        makeAgent()
        agent.handOver = { _ in .failed("Ghost has no folder yet.") }
        let result = await run("check my email")
        XCTAssertEqual(result.kind, .failed)
        XCTAssertEqual(result.summary, "Ghost has no folder yet.")
        XCTAssertFalse(result.handedOver)
    }

    func testWithNoMainAgentTheRequestFailsPlainly() async {
        makeAgent()
        agent.handOver = nil
        let result = await run("check my email")
        XCTAssertEqual(result.kind, .failed)
        XCTAssertFalse(result.summary.isEmpty)
    }

    func testNoiseIsNotSentToTheMainAgent() async {
        makeAgent()
        let result = await run("thank you")
        XCTAssertEqual(result.kind, .ignored)
        XCTAssertTrue(sent.isEmpty)
    }

    func testNothingRunsEarlyWhileRequestsGoToTheMainAgent() {
        makeAgent()
        route = .mainAgent(.desktopControlOff)
        XCTAssertNil(agent.parseFast("open Safari"))
    }

    // MARK: S5

    func testTheNextRequestTakesTheMatchingWayWithoutRestarting() async {
        makeAgent()
        route = .mainAgent(.desktopControlOff)
        _ = await run("check my email")
        XCTAssertEqual(sent.count, 1)
        route = .desktopAgent
        let result = await run("fill in the form")
        XCTAssertEqual(sent.count, 1, "the second request stayed on screen")
        XCTAssertEqual(result.path, "Fake model")
        route = .mainAgent(.locked)
        _ = await run("what time is it")
        XCTAssertEqual(sent.map(\.words), ["check my email", "what time is it"])
    }

    func testTheEarlyRouteCheckFollowsTheConditionsWithinASecond() async throws {
        makeAgent()
        route = .mainAgent(.desktopControlOff)
        var clock = Date()
        agent.now = { clock }
        XCTAssertNil(agent.parseFast("open Safari"))
        route = .desktopAgent
        clock = clock.addingTimeInterval(1.5)
        XCTAssertNotNil(agent.parseFast("open Safari"))
    }

    // MARK: S6

    func testWordsAfterAShortPauseGoAsOneMessage() async {
        makeAgent()
        route = .mainAgent(.desktopControlOff)
        var said = "remind me to"
        let transcriber = FakeLiveTranscriber { _ in said }
        let session = DesktopLiveSession(transcriber: transcriber, timing: DesktopTiming(), parseFast: { [unowned self] in agent.parseFast($0) })
        var finished: [DesktopAgentResult] = []
        session.startRequest = { [unowned self] text, gate in
            for _ in 0..<100 where agent.isRunning && !gate.dropped { try? await Task.sleep(nanoseconds: 20_000_000) }
            guard !gate.dropped, let task = agent.start(transcript: text, timing: DesktopTiming(), gate: gate) else {
                return DesktopAgentResult(kind: .ignored, path: "dropped", summary: "You kept talking.")
            }
            return await task.value
        }
        session.onFinish = { finished.append($0) }
        let loud: (Int) -> [Float] = { count in (0..<count).map { Float(sin(Double($0) * 0.3)) * 0.3 } }
        func feed(_ seconds: Double, speech: Bool) async {
            var left = Int(seconds * 16_000)
            while left > 0 {
                let count = min(800, left)
                session.feed(speech ? loud(count) : [Float](repeating: 0, count: count))
                await session.step()
                for _ in 0..<20 { await Task.yield() }
                left -= count
            }
        }
        await feed(0.9, speech: true)
        await feed(0.4, speech: false)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(sent.isEmpty, "nothing is sent before the pause is final: \(sent.map(\.words))")
        said = "remind me to call Sam tomorrow"
        await feed(0.9, speech: true)
        await feed(1.2, speech: false)
        try? await Task.sleep(nanoseconds: 300_000_000)
        await feed(0.1, speech: false)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(sent.map(\.words), ["remind me to call Sam tomorrow"], "one message with all the words")
        XCTAssertEqual(finished.last?.kind, .done)
        assertScreenUntouched()
    }

    // MARK: S4 and the quiet rule

    func testACallOrMeetingClosesTheMicrophoneAlsoOnALockedMac() {
        XCTAssertEqual(DesktopQuiet.reason(meetingRecording: false, call: true, locked: false), "a call")
        XCTAssertEqual(DesktopQuiet.reason(meetingRecording: false, call: true, locked: true), "a call")
        XCTAssertEqual(DesktopQuiet.reason(meetingRecording: true, call: false, locked: true), "a meeting recording")
        XCTAssertEqual(DesktopQuiet.reason(meetingRecording: true, call: true, locked: false), "a meeting recording")
    }

    func testALockedMacAloneClosesNothing() {
        XCTAssertNil(DesktopQuiet.reason(meetingRecording: false, call: false, locked: true))
    }

    func testTheModeSuspendsForACallOnALockedMacAndResumesAfterwards() {
        var mode = DesktopMode()
        mode.turnOn()
        XCTAssertEqual(mode.quiet(DesktopQuiet.reason(meetingRecording: false, call: false, locked: true)), .none)
        XCTAssertTrue(mode.listens, "locked: it keeps listening")
        XCTAssertEqual(mode.quiet(DesktopQuiet.reason(meetingRecording: false, call: true, locked: true)), .suspended("a call"))
        XCTAssertFalse(mode.listens)
        XCTAssertEqual(mode.quiet(DesktopQuiet.reason(meetingRecording: false, call: false, locked: true)), .resumed)
        XCTAssertTrue(mode.listens, "the call ended, the Mac is still locked, and the mode listens")
    }

    func testNothingIsSaidDuringACallOrMeeting() {
        let result = DesktopAgentResult(kind: .done, path: "Fake", summary: "Done.")
        XCTAssertEqual(DesktopSpeechPolicy.line(for: result, speakReplies: true), "Done.")
        XCTAssertNil(DesktopSpeechPolicy.line(for: result, speakReplies: true, quietReason: "a call"))
        XCTAssertNil(DesktopSpeechPolicy.question("Send it?", speakReplies: true, quietReason: "a meeting recording"))
        XCTAssertEqual(DesktopSpeechPolicy.question("Send it?", speakReplies: true, quietReason: nil), "Send it?")
    }

    // MARK: S7

    func testTheModeStartsOnlyWithVoiceNotesOn() {
        XCTAssertFalse(DesktopModeRule.canStart(voiceEnabled: false))
        XCTAssertTrue(DesktopModeRule.canStart(voiceEnabled: true))
    }

    func testOnlyVoiceOffEndsTheModeOnASettingsChange() {
        XCTAssertTrue(DesktopModeRule.endsOnSettings(voiceEnabled: false))
        XCTAssertFalse(DesktopModeRule.endsOnSettings(voiceEnabled: true), "desktop control off does not end it")
    }

    // MARK: The speech engine

    func testWithNoChoiceAMacWithoutParakeetFollowsTheVoiceServer() {
        var voice = Config.Voice()
        voice.provider = .server
        voice.baseUrl = " https://stt.example.com/v1 "
        voice.model = "whisper-1"
        let control = Config.DesktopControl()
        XCTAssertEqual(DesktopSTT.engine(for: control, voice: voice, localModelReady: false), .server(baseURL: "https://stt.example.com/v1", model: "whisper-1"))
        XCTAssertEqual(DesktopSTT.engine(for: control, voice: voice, localModelReady: true), .device, "this Mac's model wins when it is there")
    }

    func testAChoiceOfTheAgentIsNeverOverriddenByVoice() {
        var voice = Config.Voice()
        voice.provider = .server
        var control = Config.DesktopControl()
        control.speech = DesktopSpeechChoice(provider: .onDevice)
        XCTAssertEqual(DesktopSTT.engine(for: control, voice: voice, localModelReady: false), .device)
    }

    func testVoiceOnThisMacOrWithNoAddressStaysOnDevice() {
        var voice = Config.Voice()
        voice.provider = .onDevice
        XCTAssertEqual(DesktopSTT.engine(for: Config.DesktopControl(), voice: voice, localModelReady: false), .device)
        voice.provider = .server
        voice.baseUrl = "  "
        XCTAssertEqual(DesktopSTT.engine(for: Config.DesktopControl(), voice: voice, localModelReady: false), .device)
    }
}
