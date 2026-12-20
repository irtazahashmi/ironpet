import XCTest
@testable import IronPetCore

/// S64 to S66: the voice gate on the helper's microphone, with a counting stub classifier.
@MainActor
final class DesktopHelperGateTests: XCTestCase {
    private final class Counting: VoiceGateClassifier, @unchecked Sendable {
        var probs: [Float]
        private(set) var calls = 0
        init(_ probs: [Float]) { self.probs = probs }
        func probabilities(for tokens: VoiceGateTokens) async throws -> [Float] { calls += 1; return probs }
    }

    private var screen: FakeScreen!
    private var agent: DesktopAgent!
    private var log: VoiceGateLog!
    private var classifier: Counting!
    private var bargeIns = 0

    /// Twelve turns of one press each, so the request is still running while the gate answers.
    private static let longScript: [[DesktopToolCall]] = Array(repeating: [DesktopToolCall(name: "press", args: ["id": 2])], count: 12)
        + [[DesktopToolCall(name: "done", args: ["summary": "ok"])]]

    private func make(_ probs: [Float], script: [[DesktopToolCall]] = DesktopHelperGateTests.longScript) {
        screen = FakeScreen()
        agent = DesktopAgent(screen: screen, fastPath: DesktopFastPath(appExists: { _ in false }))
        classifier = Counting(probs)
        agent.voiceGate = VoiceGate(classifier: classifier)
        log = VoiceGateLog()
        agent.gateLog = log
        agent.onBargeIn = { [unowned self] in bargeIns += 1 }
        let provider = FakeProvider(script)
        agent.makeProvider = { provider }
        agent.sleeper = { _ in await Task.yield() }
        bargeIns = 0
    }

    private func entries() -> [VoiceGateDecision] { log.entries(at: Date()) }

    /// Runs a request and, from inside its first action, says `text` to the helper. Returns what the helper heard.
    private func hearWhileRunning(_ text: String) async -> DesktopHeard? {
        var task: Task<DesktopHeard, Never>?
        screen.during = { [unowned self] _ in
            guard task == nil else { return }
            // A paused request stays running until the sentence is judged, however fast the fakes are.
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

    // S64
    func testNoiseWhileARequestRunsIsDroppedBeforeTheHelperSeesIt() async {
        make([0.02, 0.03, 0.95])
        let heard = await hearWhileRunning("Mm-hmm.")
        XCTAssertEqual(heard, .ignored)
        XCTAssertEqual(bargeIns, 0)
        XCTAssertNil(agent.takeLeftover())
        let list = entries()
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list.first?.source, .helper)
        XCTAssertEqual(list.first?.verdict?.label, .noise)
        XCTAssertEqual(list.first?.verdict?.confidence, 0.95)
        XCTAssertEqual(list.first?.outcome, .dropped)
    }

    func testWeakNoiseAndACommandReachTheHelper() async {
        make([0.10, 0.10, 0.80])
        let weak = await hearWhileRunning("Ja, das ist gut")
        XCTAssertEqual(weak, .queued)
        XCTAssertEqual(entries().first?.outcome, .sent)
        make([0.93, 0.03, 0.04])
        let command = await hearWhileRunning("open Safari")
        XCTAssertEqual(command, .queued)
        XCTAssertEqual(entries().first?.outcome, .sent)
    }

    // S65: the words that run or stop the helper never wait for the model.
    func testStopAndWaitWordsAndAnswersNeverReachTheModel() async {
        make([0.01, 0.0, 0.99])
        let stopped = await hearWhileRunning("stop")
        XCTAssertEqual(stopped, .stopped(rest: ""))
        XCTAssertEqual(classifier.calls, 0)
        XCTAssertEqual(entries().first?.outcome, .bypassed("stop or wait word"))

        make([0.01, 0.0, 0.99])
        let paused = await hearWhileRunning("wait")
        XCTAssertEqual(paused, .paused)
        XCTAssertEqual(classifier.calls, 0)

        make([0.01, 0.0, 0.99])
        let queued = await hearWhileRunning("wait, open Safari")
        XCTAssertEqual(queued, .queued)
        XCTAssertEqual(classifier.calls, 0)
    }

    func testAnApprovalAnswerNeverReachesTheModel() async {
        make([0.01, 0.0, 0.99], script: [[DesktopToolCall(name: "press", args: ["id": 1])], [DesktopToolCall(name: "done", args: ["summary": "ok"])]])
        var release: CheckedContinuation<Bool, Never>?
        agent.confirm = { _ in await withCheckedContinuation { release = $0 } }
        let task = agent.start(transcript: "submit")
        for _ in 0..<200 where agent.state != .confirming { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(agent.state, .confirming)
        let heard = await agent.hearGated("No.")
        XCTAssertEqual(heard, .answered(false))
        XCTAssertEqual(classifier.calls, 0)
        XCTAssertEqual(entries().first?.outcome, .bypassed("approval waiting"))
        release?.resume(returning: false)
        _ = await task?.value
    }

    // S722: the reply to the helper's own question card skips the model, as a reply to an approval does.
    func testAReplyToTheHelpersOpenQuestionSkipsTheGate() async {
        make([0.02, 0.03, 0.95])
        agent.questionOpen = true
        let heard = await agent.hearGated("I answered it, go on")
        XCTAssertEqual(heard, .request("I answered it, go on"))
        XCTAssertEqual(classifier.calls, 0, "the model never judged it")
        XCTAssertEqual(entries().first?.outcome, .bypassed("answer to the helper's question"))
    }

    func testTheSameSentenceIsJudgedWhenNoQuestionIsOpen() async {
        make([0.02, 0.03, 0.95])
        let heard = await agent.hearGated("I answered it, go on")
        XCTAssertEqual(heard, .ignored)
        XCTAssertEqual(classifier.calls, 1)
    }

    func testFillerAloneNeverPassesAnOpenQuestion() async {
        make([0.02, 0.03, 0.95])
        agent.questionOpen = true
        for filler in ["um", "uh", "Um."] {
            let heard = await agent.hearGated(filler)
            XCTAssertNotEqual(heard, .request(filler), "\(filler) is cleaned out before the bypass")
            XCTAssertTrue(entries().allSatisfy { $0.outcome != .bypassed("answer to the helper's question") || $0.text != filler })
        }
    }

    func testAKnownCommandWithNothingRunningIsARequestWithoutTheModel() async {
        make([0.01, 0.0, 0.99])
        let heard = await agent.hearGated("new tab")
        XCTAssertEqual(heard, .request("new tab"))
        XCTAssertEqual(classifier.calls, 0)
        XCTAssertEqual(entries().first?.outcome, .bypassed("known command"))
    }

    // S13: a sentence with no word, or a phantom transcript, starts nothing, asks no model and shows in the Helper log.
    func testAFillerAsTheFirstSentenceIsDroppedWithTheReasonNoWords() async {
        make([0.01, 0.0, 0.99])
        for text in ["um", "Um", "Um, uh."] {
            let heard = await agent.hearGated(text)
            XCTAssertEqual(heard, .ignored, text)
        }
        XCTAssertEqual(classifier.calls, 0)
        XCTAssertEqual(entries().count, 3)
        XCTAssertTrue(entries().allSatisfy { $0.outcome == .dropped && $0.reason == "no words" && $0.verdict == nil })
        XCTAssertEqual(log.droppedHelperSentences(at: Date()).count, 3)
    }

    func testAPhantomAsTheFirstSentenceIsDroppedWithTheReasonPhantomTranscript() async {
        make([0.96, 0.02, 0.02])
        for text in ["Thank you.", "Thanks for watching!", "Bye."] {
            let heard = await agent.hearGated(text)
            XCTAssertEqual(heard, .ignored, text)
        }
        XCTAssertEqual(classifier.calls, 0, "no model call")
        XCTAssertTrue(entries().allSatisfy { $0.outcome == .dropped && $0.reason == "phantom transcript" })
        XCTAssertEqual(agent.state, .idle)
    }

    func testTheHelperLogRowNamesTheReason() async {
        make([0.96, 0.02, 0.02])
        _ = await agent.hearGated("Thank you.")
        let now = Date()
        let rows = DesktopHelperLog.rows(from: [], dropped: log.droppedHelperSentences(at: now), now: now)
        XCTAssertEqual(rows.first?.words, "Thank you.")
        XCTAssertEqual(rows.first?.ending, "Dropped: phantom transcript")
    }

    func testTheLogLineForADropBeforeTheModelNamesTheReasonAndNeverTheWords() async {
        make([0.96, 0.02, 0.02])
        _ = await agent.hearGated("Thank you.")
        let line = VoiceGateLog.line(for: entries()[0])
        XCTAssertEqual(line, "helper, phantom transcript, dropped")
        XCTAssertFalse(line.contains("Thank"))
    }

    func testAnOkayAnswersTheMainAgentButIsAPhantomOtherwise() async {
        make([0.96, 0.02, 0.02])
        let heard = await agent.hearGated("okay")
        XCTAssertEqual(heard, .ignored)
        XCTAssertEqual(entries().first?.reason, "phantom transcript")
    }

    // S7 and S8: while a task runs, "stop" acts at once and any other sentence is heard and queued.
    func testStopWhileATaskRunsStopsItAtOnceWithNoModelCall() async {
        make([0.01, 0.0, 0.99])
        let heard = await hearWhileRunning("stop")
        XCTAssertEqual(heard, .stopped(rest: ""))
        XCTAssertEqual(classifier.calls, 0)
    }

    func testASentenceWhileATaskRunsIsAnnouncedAndQueued() async {
        make([0.93, 0.03, 0.04])
        var announced: [String] = []
        agent.onHeard = { announced.append($0) }
        let heard = await hearWhileRunning("open Safari")
        XCTAssertEqual(heard, .queued)
        XCTAssertEqual(announced, ["open Safari"])
    }

    // S66
    func testNothingRunningAYeahIsDroppedAndACommandStarts() async {
        make([0.02, 0.01, 0.97])
        let yeah = await agent.hearGated("Yeah.")
        XCTAssertEqual(yeah, .ignored)
        XCTAssertEqual(entries().count, 1)
        XCTAssertTrue(entries().allSatisfy { $0.outcome == .dropped })
        XCTAssertEqual(classifier.calls, 1)

        make([0.96, 0.02, 0.02])
        let heard = await agent.hearGated("open Safari")
        XCTAssertEqual(heard, .request("open Safari"))
        XCTAssertEqual(entries().count, 1)
    }

    func testWithoutAModelARealWordGoesThrough() async {
        make([0, 0, 1])
        agent.voiceGate = VoiceGate()
        let heard = await agent.hearGated("open Safari")
        XCTAssertEqual(heard, .request("open Safari"))
        XCTAssertEqual(entries().first?.verdict?.basis, .noModel)
    }
}
