import XCTest
@testable import IronPetCore

/// A transcriber that answers from how much audio it was given, so a test scripts what Parakeet would have heard at each moment.
final class FakeLiveTranscriber: DesktopLiveTranscribing, @unchecked Sendable {
    var words: (Double) -> String
    init(_ words: @escaping (Double) -> String) { self.words = words }
    func transcribe(_ samples: [Float]) async throws -> String { words(Double(samples.count) / 16_000) }
}

@MainActor
final class DesktopLiveSessionTests: XCTestCase {
    var session: DesktopLiveSession!
    var early: [[String]] = []
    var requests: [(text: String, gate: DesktopActionGate)] = []
    var cancelled = 0
    var finished: [DesktopAgentResult] = []
    var speechEnded = 0
    var timing = DesktopTiming()
    /// Seconds of audio fed so far.
    var heard = 0.0

    private func makeSession(parse: ((String) -> [DesktopToolCall]?)? = nil, words: @escaping (Double) -> String) {
        let fast = DesktopFastPath(appExists: { $0.lowercased() == "safari" })
        session = DesktopLiveSession(transcriber: FakeLiveTranscriber(words), timing: timing, parseFast: parse ?? { fast.parse($0) })
        session.runEarly = { [unowned self] calls in early.append(calls.map { $0.name + ":" + "\($0.args["name"] ?? $0.args["direction"] ?? $0.args["combo"] ?? "")" }); return nil }
        session.startRequest = { [unowned self] text, gate in
            requests.append((text, gate))
            if await gate.wait() { return DesktopAgentResult(kind: .done, path: "fake model", summary: "Done.") }
            return DesktopAgentResult(kind: .ignored, path: "dropped", summary: "You kept talking.")
        }
        session.cancelRequest = { [unowned self] in cancelled += 1 }
        session.onSpeechEnd = { [unowned self] in speechEnded += 1 }
        session.onFinish = { [unowned self] in finished.append($0) }
    }

    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    /// The fake model polls its gate every 10 ms of real time.
    private func waitForGate() async { try? await Task.sleep(nanoseconds: 80_000_000) }

    /// Feeds `seconds` of speech or silence in 50 ms chunks, running one turn of the loop after each.
    private func feed(_ seconds: Double, speech: Bool) async {
        let chunk = 800
        var left = Int(seconds * 16_000)
        while left > 0 {
            let count = min(chunk, left)
            session.feed(speech ? (0..<count).map { Float(sin(Double($0) * 0.3)) * 0.3 } : [Float](repeating: 0, count: count))
            heard += Double(count) / 16_000
            await session.step()
            await settle()
            left -= count
        }
    }

    // MARK: S1

    func testAFinishedSafeCommandRunsWhileTheUserStillTalks() async {
        makeSession { seconds in
            switch seconds {
            case ..<0.4: return "open"
            case ..<0.8: return "open Safari and"
            case ..<1.2: return "open Safari and scroll"
            default: return "open Safari and scroll down"
            }
        }
        await feed(1.3, speech: true)
        XCTAssertEqual(early.count, 1, "open Safari ran before the speech ended")
        XCTAssertEqual(early.first, ["open_app:safari"])
        XCTAssertTrue(finished.isEmpty)
        XCTAssertTrue(session.isListening)
        XCTAssertTrue(timing.rows.map(\.step).contains("first early action"))
        XCTAssertEqual(timing.rows.first { $0.step == "first early action" }?.note, "while you were talking")
        XCTAssertTrue(timing.rows.map(\.step).contains("first words"))

        await feed(0.2, speech: false)
        XCTAssertEqual(early.count, 2, "the last command runs after 150 ms of silence")
        XCTAssertEqual(early.last, ["scroll:down"])

        await feed(1.0, speech: false)
        XCTAssertTrue(requests.isEmpty, "everything ran, so no model call")
        XCTAssertEqual(finished.map(\.path), ["live, no model call"])
        XCTAssertEqual(finished.first?.kind, .done)
        XCTAssertEqual(finished.first?.actions, ["open_app", "scroll"])
        XCTAssertEqual(speechEnded, 1)
    }

    func testAClauseWaitsForTwoAgreeingDecodes() async {
        // The first words change between decodes, so "open Safari" is not finished until two decodes agree.
        var decodes = 0
        makeSession { _ in
            decodes += 1
            return decodes == 2 ? "open Chrome and scroll" : "open Safari and scroll"
        }
        await feed(0.16, speech: true)
        XCTAssertTrue(early.isEmpty, "one decode is not enough")
        await feed(0.16, speech: true)
        XCTAssertTrue(early.isEmpty, "the words changed between decodes")
        await feed(0.3, speech: true)
        XCTAssertEqual(early.count, 1, "two decodes now agree")
    }

    // MARK: S2

    func testACommandThatIsNotSafeEarlyWaitsFor350MsOfSilence() async {
        makeSession { _ in "close tab" }
        await feed(0.5, speech: true)
        XCTAssertTrue(early.isEmpty, "close tab never runs during speech")
        await feed(0.25, speech: false)
        XCTAssertTrue(early.isEmpty, "250 ms is not enough for a command that is not safe early")
        await feed(0.15, speech: false)
        XCTAssertEqual(early.count, 1)
        XCTAssertEqual(early.first, ["key:cmd+w"])
        XCTAssertTrue(requests.isEmpty, "no model request starts before the command ran")
    }

    func testAClauseThatLooksRiskyNeverRunsEarly() async {
        makeSession(parse: { _ in [DesktopToolCall(name: "open_app", args: ["name": "Mail"])] }) { _ in "open send money and scroll down" }
        await feed(0.8, speech: true)
        await feed(0.5, speech: false)
        XCTAssertTrue(early.isEmpty, "send looks risky")
        XCTAssertEqual(requests.count, 1, "the model gets it and asks before sending")
    }

    // MARK: S3

    func testTheModelStartsAfter250MsWithActionsHeldAndReleasesAfter800Ms() async {
        makeSession { _ in "summarize this page" }
        await feed(0.6, speech: true)
        await feed(0.2, speech: false)
        XCTAssertTrue(requests.isEmpty, "200 ms is too early")
        await feed(0.1, speech: false)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.text, "summarize this page")
        XCTAssertFalse(requests[0].gate.released, "its actions are held")
        await feed(0.4, speech: false)
        XCTAssertFalse(requests[0].gate.released, "750 ms of silence is not final yet")
        XCTAssertTrue(finished.isEmpty)
        await feed(0.1, speech: false)
        XCTAssertTrue(requests[0].gate.released)
        XCTAssertEqual(speechEnded, 1)
        await waitForGate()
        XCTAssertEqual(finished.map(\.path), ["fake model"])
        for step in ["model start", "speech ended", "held actions released"] {
            XCTAssertTrue(timing.rows.map(\.step).contains(step), step)
        }
    }

    func testASentenceThatTrailsOffWaits1500Ms() async {
        makeSession { _ in "summarize this and" }
        await feed(0.6, speech: true)
        await feed(1.0, speech: false)
        XCTAssertEqual(requests.count, 1, "the model request started early")
        XCTAssertFalse(requests[0].gate.released, "1 s is not enough when the sentence trails off")
        await feed(0.5, speech: false)
        XCTAssertTrue(requests[0].gate.released)
    }

    func testTalkingOnDropsTheEarlyRequestAndItsActionsNeverRun() async {
        var speaking = true
        makeSession { seconds in speaking ? "summarize this page" : "summarize this page and tell me the title" }
        await feed(0.6, speech: true)
        await feed(0.4, speech: false)
        XCTAssertEqual(requests.count, 1)
        let first = requests[0].gate
        speaking = false
        await feed(0.2, speech: true)
        XCTAssertTrue(first.dropped)
        XCTAssertFalse(first.released)
        XCTAssertEqual(cancelled, 1)
        XCTAssertTrue(finished.isEmpty, "the dropped request reports nothing")
        let waited = await first.wait()
        XCTAssertFalse(waited, "its held actions are told to stop")
        XCTAssertTrue(timing.rows.map(\.step).contains("early model request dropped"))

        await feed(1.0, speech: false)
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[1].text, "summarize this page and tell me the title")
        XCTAssertTrue(requests[1].gate.released)
        await waitForGate()
        XCTAssertEqual(finished.map(\.path), ["fake model"])
    }

    func testTheModelIsToldWhatAlreadyRan() async {
        makeSession { _ in "open Safari and summarize the page" }
        await feed(0.6, speech: true)
        await feed(0.3, speech: false)
        XCTAssertEqual(early.first, ["open_app:safari"])
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(requests[0].text.contains("already did this"))
        XCTAssertTrue(requests[0].text.contains("open_app safari"))
    }

    func testPressingTheShortcutEndsTheRequestAtOnce() async {
        makeSession { _ in "summarize this page" }
        await feed(0.5, speech: true)
        session.endNow()
        await session.step()
        await settle()
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(requests[0].gate.released, "no pause is waited out")
        XCTAssertEqual(speechEnded, 1)
    }

    func testNothingHeardEndsAsIgnored() async {
        makeSession { _ in "" }
        await feed(0.5, speech: true)
        session.endNow()
        await session.step()
        await settle()
        XCTAssertEqual(finished.first?.kind, .ignored)
        XCTAssertTrue(requests.isEmpty)
    }
}

/// The gate holds a real agent's actions, and a drop stops them for good.
@MainActor
final class DesktopActionGateTests: XCTestCase {
    func testAHeldActionRunsOnlyAfterTheGateIsReleased() async throws {
        let screen = FakeScreen()
        let agent = DesktopAgent(screen: screen)
        agent.makeProvider = { FakeProvider([[DesktopToolCall(name: "key", args: ["combo": "cmd+l"])], [DesktopToolCall(name: "done", args: ["summary": "Done."])]]) }
        let gate = DesktopActionGate()
        let task = try XCTUnwrap(agent.start(transcript: "go to the address bar", gate: gate))
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(screen.performed.isEmpty, "held")
        gate.release()
        let result = await task.value
        XCTAssertEqual(screen.performed.map(\.name), ["key"])
        XCTAssertEqual(result.kind, .done)
    }

    func testADroppedRequestRunsNothingAndReportsIgnored() async throws {
        let screen = FakeScreen()
        let agent = DesktopAgent(screen: screen)
        agent.makeProvider = { FakeProvider([[DesktopToolCall(name: "key", args: ["combo": "cmd+l"])]]) }
        let gate = DesktopActionGate()
        let task = try XCTUnwrap(agent.start(transcript: "go to the address bar", gate: gate))
        try await Task.sleep(nanoseconds: 100_000_000)
        gate.drop()
        agent.stop(reason: "you kept talking")
        let result = await task.value
        XCTAssertTrue(screen.performed.isEmpty)
        XCTAssertEqual(result.kind, .ignored)
    }

    func testAnEarlyCommandRunsOnTheScreenAndAgainRepeatsIt() async {
        let screen = FakeScreen()
        let agent = DesktopAgent(screen: screen)
        let error = await agent.runEarly([DesktopToolCall(name: "key", args: ["combo": "cmd+t"])])
        XCTAssertNil(error)
        XCTAssertEqual(screen.performed.map(\.name), ["key"])
        XCTAssertEqual(agent.parseFast("again")?.map(\.name), ["key"])
        XCTAssertFalse(agent.isRunning)
    }
}

final class DesktopListenModeTests: XCTestCase {
    /// S4: the recorder path runs unless the setting is on and Parakeet is loaded.
    func testLiveNeedsTheSettingAndALoadedParakeet() {
        XCTAssertEqual(DesktopListenMode.choose(actWhileTalking: true, parakeetLoaded: true), .live)
        XCTAssertEqual(DesktopListenMode.choose(actWhileTalking: false, parakeetLoaded: true), .recorder)
        XCTAssertEqual(DesktopListenMode.choose(actWhileTalking: true, parakeetLoaded: false), .recorder)
        XCTAssertEqual(DesktopListenMode.choose(actWhileTalking: false, parakeetLoaded: false), .recorder)
    }

    func testTheSettingIsOnByDefaultAndOldFilesKeepIt() throws {
        XCTAssertTrue(Config.DesktopControl().actWhileTalking)
        let old = try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"enabled": true, "agentEndPauseSeconds": 1.2}"#.utf8))
        XCTAssertTrue(old.actWhileTalking)
        let off = try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"actWhileTalking": false}"#.utf8))
        XCTAssertFalse(off.actWhileTalking)
    }

    func testClausesSplitAtCommasAndThen() {
        XCTAssertEqual(DesktopClauses.split("open Safari, scroll down and then go back"), ["open Safari", "scroll down", "go back"])
        XCTAssertTrue(DesktopClauses.trailsOff("open Safari and"))
        XCTAssertFalse(DesktopClauses.trailsOff("open Safari"))
    }
}
