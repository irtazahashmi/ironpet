import XCTest
@testable import IronPetCore

/// Part AV: the helper's stop and wait words are two editable lists. Every test restores the defaults.
@MainActor
final class DesktopInterruptWordsTests: XCTestCase {
    private final class Counting: VoiceGateClassifier, @unchecked Sendable {
        func probabilities(for tokens: VoiceGateTokens) async throws -> [Float] { [0.02, 0.97, 0.01] }
    }

    private var screen: FakeScreen!
    private var agent: DesktopAgent!
    private static let longScript: [[DesktopToolCall]] = Array(repeating: [DesktopToolCall(name: "press", args: ["id": 2])], count: 12)
        + [[DesktopToolCall(name: "done", args: ["summary": "ok"])]]

    override func setUp() async throws {
        DesktopInterruptWords.current = DesktopInterruptWords.defaults
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        agent.voiceGate = VoiceGate(classifier: Counting())
        let provider = FakeProvider(Self.longScript)
        agent.makeProvider = { provider }
        agent.sleeper = { _ in await Task.yield() }
    }

    override func tearDown() async throws {
        DesktopInterruptWords.current = DesktopInterruptWords.defaults
    }

    private func hearWhileRunning(_ text: String) async -> DesktopHeard? {
        var task: Task<DesktopHeard, Never>?
        screen.during = { [unowned self] _ in
            guard task == nil else { return }
            agent.pause()
            task = Task { @MainActor in
                let heard = await self.agent.hearGated(text)
                if self.agent.state == .paused { self.agent.resume() }
                return heard
            }
        }
        _ = await agent.run(transcript: "go", timing: DesktopTiming())
        return await task?.value
    }

    private func set(stop: [String]? = nil, wait: [String]? = nil) {
        let now = DesktopInterruptWords.current
        DesktopInterruptWords.current = DesktopInterruptWords.Lists(stop: stop ?? now.stop, wait: wait ?? now.wait)
    }

    // S487
    func testACustomStopWordStopsARunningTaskAndTheRestStartsTheNextOne() async {
        set(stop: DesktopInterruptWords.defaults.stop + ["enough"])
        XCTAssertEqual(DesktopInterrupt.classify("enough"), .stop(rest: ""))
        XCTAssertEqual(DesktopInterrupt.classify("enough, open Calendar instead"), .stop(rest: "open Calendar instead"))
        XCTAssertEqual(agent.gateBypass("enough", main: nil), "stop or wait word")
        let heard = await hearWhileRunning("enough, open Calendar instead")
        XCTAssertEqual(heard, .stopped(rest: "open Calendar instead"))
    }

    // S488
    func testARemovedDefaultNoLongerPausesTheTaskAndIsDeliveredAsWords() async {
        set(wait: DesktopInterruptWords.defaults.wait.filter { $0 != "pause" })
        XCTAssertEqual(DesktopInterrupt.classify("pause it"), .none)
        XCTAssertNil(agent.gateBypass("pause it", main: nil))
        let heard = await hearWhileRunning("pause it")
        XCTAssertEqual(heard, .queued)
    }

    // S489
    func testEmptyListsNeverInterruptAnywhere() async {
        set(stop: [], wait: [])
        for text in ["stop", "wait", "pause it", "never mind", "hold on", "cancel", "stop, open Mail"] {
            XCTAssertEqual(DesktopInterrupt.classify(text), .none, text)
            XCTAssertFalse(DesktopInterrupt.isInterruptWord(text), text)
            XCTAssertNil(agent.gateBypass(text, main: nil), text)
            XCTAssertFalse(DesktopInterrupt.isLoneHoldOn(text), text)
            let route = DesktopHeardRoute.outcome(transcript: text, verdict: VoiceGateVerdict(basis: .noModel), state: .acting)
            XCTAssertNotEqual(route, .stop(rest: ""), text)
            XCTAssertNotEqual(route, .pause, text)
        }
        let heard = await hearWhileRunning("stop")
        XCTAssertEqual(heard, .queued, "a bare stop is words for the task, as part AO says")
    }

    func testEmptyStopListLeavesTheWaitListAndTheOtherWayAround() async {
        set(stop: [])
        XCTAssertEqual(DesktopInterrupt.classify("stop"), .none)
        XCTAssertEqual(DesktopInterrupt.classify("wait"), .wait(rest: ""))
        set(stop: DesktopInterruptWords.defaults.stop, wait: [])
        XCTAssertEqual(DesktopInterrupt.classify("stop"), .stop(rest: ""))
        XCTAssertEqual(DesktopInterrupt.classify("wait"), .none)
    }

    // S490
    func testTheIdleRuleFollowsTheConfiguredLists() async {
        XCTAssertEqual(agent.hear("wait"), .ignored)
        XCTAssertEqual(agent.hear("never mind"), .ignored)
        XCTAssertEqual(agent.hear("pause it"), .request("pause it"))
        set(wait: DesktopInterruptWords.defaults.wait.filter { $0 != "wait" })
        XCTAssertEqual(agent.hear("wait"), .request("wait"), "with wait removed from the list a lone wait starts a request")
        XCTAssertEqual(agent.hear("hold on"), .ignored)
    }

    // S491
    func testAFillerBeforeTheWordStillMatchesAndALaterWordNeverDoes() async {
        XCTAssertEqual(DesktopInterrupt.classify("uh, stop"), .stop(rest: ""))
        XCTAssertEqual(DesktopInterrupt.classify("umm wait"), .wait(rest: ""))
        // "um" is a filler only where the language is English, and a short sentence does not say which language it is.
        // In front of a stop or wait word it is read as the filler.
        XCTAssertEqual(DesktopInterrupt.classify("um, stop"), .stop(rest: ""))
        XCTAssertEqual(DesktopInterrupt.classify("Um, wait a second"), .wait(rest: "a second"))
        XCTAssertEqual(DesktopInterrupt.classify("um, open Mail"), .none)
        XCTAssertEqual(DesktopInterrupt.classify("I can't stop now"), .none)
        set(stop: ["that is enough"])
        XCTAssertEqual(DesktopInterrupt.classify("that is enough, thanks"), .stop(rest: "thanks"))
        XCTAssertEqual(DesktopInterrupt.classify("that is enough"), .stop(rest: ""))
    }

    func testAFourWordPhraseMatchesLongestFirst() async {
        set(stop: ["never", "never mind that"], wait: [])
        XCTAssertEqual(DesktopInterrupt.classify("never mind that, open Mail"), .stop(rest: "open Mail"))
        XCTAssertEqual(DesktopInterrupt.classify("never mind"), .stop(rest: "mind"))
    }

    // S493
    func testAChangeOfEitherListMakesTheHelperLogLine() async {
        let old = DesktopInterruptWords.defaults
        XCTAssertNil(DesktopInterruptWords.changeLine(from: old, to: old))
        let new = DesktopInterruptWords.Lists(stop: old.stop + ["enough"], wait: [])
        XCTAssertEqual(DesktopInterruptWords.changeLine(from: old, to: new), "Interrupt words changed: stop words 8, wait words 0.")
    }

    // S494
    func testTheEchoGuardAndTheMainQuestionRouteFollowTheLists() async {
        let question = DesktopMainQuestion(text: "Which one?", askedAt: Date())
        XCTAssertEqual(question.route("stop", isCommand: false), .model)
        set(stop: [], wait: [])
        XCTAssertEqual(question.route("stop", isCommand: false), .answer, "with no stop words a bare stop can answer the question")
    }
}

/// S486: the field's text model, no UI.
final class DesktopInterruptWordsParserTests: XCTestCase {
    func testItSplitsOnCommasAndNewLinesTrimsLowerCasesAndDedups() {
        let parsed = DesktopInterruptWords.parse("  Stop, CANCEL\nhalt,, stop ,Never Mind!  ")
        XCTAssertEqual(parsed.words, ["stop", "cancel", "halt", "never mind"])
        XCTAssertTrue(parsed.notes.isEmpty, "\(parsed.notes)")
    }

    func testItRefusesLongEntriesPointerOnlyEntriesAndFiveWordPhrases() {
        let parsed = DesktopInterruptWords.parse("it, please, and, one two three four five, " + String(repeating: "x", count: 31) + ", ok stop")
        XCTAssertEqual(parsed.words, ["ok stop"])
        XCTAssertEqual(parsed.notes.count, 5, "\(parsed.notes)")
    }

    func testItKeepsTheFirstTwentyAndSaysHowManyWereDropped() {
        let text = (1...23).map { "word\($0)" }.joined(separator: ", ")
        let parsed = DesktopInterruptWords.parse(text)
        XCTAssertEqual(parsed.words.count, 20)
        XCTAssertEqual(parsed.words.last, "word20")
        XCTAssertTrue(parsed.notes.contains { $0.contains("3") }, "\(parsed.notes)")
    }

    func testAWordInBothListsCountsAsAStopWordWithANote() {
        let result = DesktopInterruptWords.resolve(stopText: "stop, pause", waitText: "wait, pause")
        XCTAssertEqual(result.lists.stop, ["stop", "pause"])
        XCTAssertEqual(result.lists.wait, ["wait"])
        XCTAssertEqual(result.notes, ["\u{2018}pause\u{2019} is in both lists; it counts as a stop word."])
    }

    func testEmptyTextIsAnEmptyListAndNotTheDefaults() {
        XCTAssertEqual(DesktopInterruptWords.parse("").words, [])
        XCTAssertEqual(DesktopInterruptWords.parse(" , ,\n").words, [])
    }

    func testTheDefaultsAreTheWordsThatWereHardCoded() {
        XCTAssertEqual(DesktopInterruptWords.defaults.stop, ["stop", "cancel", "abort", "halt", "nevermind", "never mind", "forget it"])
        XCTAssertEqual(DesktopInterruptWords.defaults.wait, ["wait", "pause", "hold on", "hang on", "hold up", "one second", "one sec"])
    }

    // S485
    func testAConfigWithoutTheKeysDecodesToTheDefaultsAndAnEmptyListStaysEmpty() throws {
        let old = try JSONDecoder().decode(Config.DesktopControl.self, from: Data("{\"enabled\": true}".utf8))
        XCTAssertEqual(old.stopWords, DesktopInterruptWords.defaults.stop)
        XCTAssertEqual(old.waitWords, DesktopInterruptWords.defaults.wait)
        let empty = try JSONDecoder().decode(Config.DesktopControl.self, from: Data("{\"stopWords\": [], \"waitWords\": [\"hold on\"]}".utf8))
        XCTAssertEqual(empty.stopWords, [])
        XCTAssertEqual(empty.waitWords, ["hold on"])
    }

    func testTheConfigNormaliserCleansBothLists() {
        var config = Config()
        config.desktopControl.stopWords = ["  Enough ", "it", "pause"]
        config.desktopControl.waitWords = ["pause", "Hold ON"]
        let normal = config.sanitized()
        XCTAssertEqual(normal.desktopControl.stopWords, ["enough", "pause"])
        XCTAssertEqual(normal.desktopControl.waitWords, ["hold on"])
    }
}
