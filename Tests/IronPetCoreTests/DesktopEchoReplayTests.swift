import XCTest
@testable import IronPetCore

/// S119: nothing the app itself says becomes a request, an early command or a barge-in. This replays a spoken reply through the
/// agent's hearing the way the follow-up listener delivers it: exact, badly transcribed, late and split.
@MainActor
final class DesktopEchoReplayTests: XCTestCase {
    private var agent: DesktopAgent!
    private var barged = 0

    override func setUp() async throws {
        agent = DesktopAgent(screen: FakeScreen(), fastPath: DesktopFastPath(appExists: { _ in false }))
        agent.onBargeIn = { [unowned self] in barged += 1 }
    }

    private let reply = "Done. I added the harbour walk on Sunday at ten and told Nora."

    func testABadlyTranscribedEchoWhileTheVoiceSpeaksIsNeitherARequestNorABargeIn() async {
        agent.echo.began(reply)
        // The room and the speakers mangled the words: little matches word for word.
        let heard = agent.hear("Dun I add it harbor wok on sundae at tin and toll nora")
        XCTAssertEqual(heard, .ignored, "an echo must never become a request")
        XCTAssertEqual(barged, 0, "and must never stop the voice")
    }

    func testALateTranscriptPastTheTailIsStillTheEcho() async {
        let spoken = Date()
        agent.echo.began(reply)
        agent.echo.ended(at: spoken)
        agent.now = { spoken.addingTimeInterval(DesktopEchoGuard.tail + 1) }
        let heard = agent.hear("I added the harbour walk on Sunday at ten and told Nora")
        XCTAssertEqual(heard, .ignored, "its words, transcribed after the tail, are still its words")
    }

    func testASplitEchoIsDroppedInBothHalves() async {
        agent.echo.began(reply)
        XCTAssertEqual(agent.hear("Done. I added the harbour walk"), .ignored)
        XCTAssertEqual(agent.hear("on Sunday at ten and told Nora"), .ignored)
        XCTAssertEqual(barged, 0)
    }

    func testHisRealSpeechOverTheVoiceStillStopsItAndBecomesARequest() async {
        agent.echo.began(reply)
        XCTAssertEqual(agent.hear("open Calendar instead"), .request("open Calendar instead"))
        XCTAssertEqual(barged, 1)
    }

    func testTheChatsReadAloudIsCoveredByTheSharedGuard() async {
        let guardian = DesktopEchoGuard()
        let id = guardian.began("The build passed on all three machines")
        agent.echo = guardian
        XCTAssertEqual(agent.hear("the build passed on all three machines"), .ignored)
        guardian.ended([id])
        XCTAssertTrue(guardian.isActive(at: Date()), "its tail still counts")
    }

    func testADropIsLoggedWithoutItsWords() async {
        var lines: [String] = []
        agent.echo.log = { lines.append($0) }
        agent.echo.began(reply)
        _ = agent.hear("added the harbour walk on Sunday")
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines[0].contains("path hear"))
        XCTAssertTrue(lines[0].contains("% of the words matched"))
        XCTAssertFalse(lines[0].lowercased().contains("harbour"), "no heard text in the log")
    }

    // MARK: Through the follow-up listener and the live session

    private func feedListener(_ listener: DesktopFollowUpListener, _ seconds: Double, speech: Bool) async {
        var left = Int(seconds * 16_000)
        while left > 0 {
            let count = min(800, left)
            listener.feed(speech ? (0..<count).map { Float(sin(Double($0) * 0.3)) * 0.3 } : [Float](repeating: 0, count: count))
            await listener.step()
            for _ in 0..<10 { await Task.yield() }
            left -= count
        }
    }

    private func replayThroughListener(_ heard: String, endedAgo: TimeInterval?) async -> (sentences: [String], early: Int) {
        let guardian = DesktopEchoGuard()
        let id = guardian.began(reply, at: Date().addingTimeInterval(-(endedAgo ?? 0) - 4))
        if let endedAgo { guardian.ended([id], at: Date().addingTimeInterval(-endedAgo)) }
        var sentences: [String] = [], early = 0
        let listener = DesktopFollowUpListener(transcriber: FakeLiveTranscriber { _ in heard })
        listener.echo = guardian
        listener.onSentence = { text, _ in sentences.append(text) }
        listener.onEarly = { _ in early += 1 }
        await feedListener(listener, 3, speech: true)
        await feedListener(listener, 2, speech: false)
        return (sentences, early)
    }

    func testTheFollowUpListenerDropsAnExactEchoWhileSpeaking() async {
        let result = await replayThroughListener(reply, endedAgo: nil)
        XCTAssertTrue(result.sentences.isEmpty)
    }

    func testTheFollowUpListenerDropsABadlyTranscribedEcho() async {
        let result = await replayThroughListener("Dun I add it harbor wok on sundae at tin and toll nora", endedAgo: nil)
        XCTAssertTrue(result.sentences.isEmpty)
    }

    func testTheFollowUpListenerDropsAnEchoDecodedAfterTheTail() async {
        let result = await replayThroughListener(reply, endedAgo: 3)
        XCTAssertTrue(result.sentences.isEmpty, "the chain: a transcript 2 to 3 s after the reply ended")
    }

    func testTheFollowUpListenerDropsHalfAReplyAndAStopInsideIt() async {
        let result = await replayThroughListener("stop the harbour walk on Sunday at ten", endedAgo: nil)
        XCTAssertTrue(result.sentences.isEmpty)
        XCTAssertEqual(result.early, 0, "an early stop that is the reply's own words never fires")
    }

    func testTheFollowUpListenerStillHearsHimOverTheVoice() async {
        let result = await replayThroughListener("open Calendar instead", endedAgo: nil)
        XCTAssertEqual(result.sentences.first, "open Calendar instead", "a real sentence over the voice is delivered")
    }

    private func runLive(heard: String, spoken: String?, endedAgo: TimeInterval? = nil, log: ((String) -> Void)? = nil) async -> (ranEarly: Int, requests: [String]) {
        let guardian = DesktopEchoGuard()
        if let log { guardian.log = log }
        if let spoken {
            let id = guardian.began(spoken, at: Date().addingTimeInterval(-(endedAgo ?? 0) - 6))
            if let endedAgo { guardian.ended([id], at: Date().addingTimeInterval(-endedAgo)) }
        }
        var ranEarly = 0
        var requests: [String] = []
        let session = DesktopLiveSession(transcriber: FakeLiveTranscriber { _ in heard }, timing: DesktopTiming(),
                                         parseFast: { text in text.lowercased().contains("safari") ? [DesktopToolCall(id: "1", name: "open_app", args: ["name": "Safari"])] : nil })
        session.echo = guardian
        session.runEarly = { _ in ranEarly += 1; return nil }
        session.startRequest = { text, gate in requests.append(text); return DesktopAgentResult(kind: .done, path: "m", summary: "") }
        for _ in 0..<80 {
            session.feed((0..<800).map { Float(sin(Double($0) * 0.3)) * 0.3 })
            await session.step()
            for _ in 0..<10 { await Task.yield() }
        }
        for _ in 0..<160 {
            session.feed([Float](repeating: 0, count: 800))
            await session.step()
            for _ in 0..<10 { await Task.yield() }
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        return (ranEarly, requests)
    }

    func testTheLiveSessionDropsAnEchoWithoutAnEarlyCommandOrARequest() async {
        let result = await runLive(heard: "Opening Safari and scrolling down", spoken: "Opening Safari and scrolling down. Done.")
        XCTAssertEqual(result.ranEarly, 0)
        XCTAssertTrue(result.requests.isEmpty)
    }

    func testTheLiveSessionDropsABadlyTranscribedEcho() async {
        let result = await runLive(heard: "Openin safari an scrollin dun", spoken: "Opening Safari and scrolling down. Done.")
        XCTAssertEqual(result.ranEarly, 0)
        XCTAssertTrue(result.requests.isEmpty)
    }

    func testTheLiveSessionDropsAnEchoInsideTheTail() async {
        let result = await runLive(heard: "Opening Safari and scrolling down", spoken: "Opening Safari and scrolling down. Done.", endedAgo: 1)
        XCTAssertEqual(result.ranEarly, 0)
        XCTAssertTrue(result.requests.isEmpty)
    }

    func testTheLiveSessionStillTakesHisRealRequestOverTheVoice() async {
        let result = await runLive(heard: "open Calendar and add lunch", spoken: "Opening Safari and scrolling down. Done.")
        XCTAssertEqual(result.requests, ["open Calendar and add lunch"])
    }

    func testEveryPathLogsItsDropWithoutTheWords() async {
        var lines: [String] = []
        _ = await runLive(heard: "Opening Safari and scrolling down", spoken: "Opening Safari and scrolling down. Done.", log: { lines.append($0) })
        XCTAssertFalse(lines.isEmpty)
        XCTAssertTrue(lines.allSatisfy { $0.contains("path live") && !$0.lowercased().contains("safari") })
    }
}
