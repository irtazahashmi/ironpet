import XCTest
@testable import IronPetCore

/// S295: his words said over a spoken reply must survive the echo check and become the next request.
@MainActor
final class DesktopBargeInEchoMixTests: XCTestCase {
    private var requests: [String] = []
    private var firstWords = 0
    private var fed = 0.0

    private func makeSession(echo: DesktopEchoGuard, words: @escaping (Double) -> String) -> DesktopLiveSession {
        let session = DesktopLiveSession(transcriber: FakeLiveTranscriber({ [unowned self] _ in words(fed) }), timing: DesktopTiming(), parseFast: { _ in nil })
        session.echo = echo
        session.keepsListening = true
        session.startRequest = { [unowned self] text, gate in
            requests.append(text)
            if await gate.wait() { return DesktopAgentResult(kind: .done, path: "fake model", summary: "Done.") }
            return DesktopAgentResult(kind: .ignored, path: "dropped", summary: "dropped")
        }
        session.onFirstWords = { [unowned self] in firstWords += 1 }
        return session
    }

    private func feed(_ session: DesktopLiveSession, _ seconds: Double, speech: Bool) async {
        var left = Int(seconds * 16_000)
        while left > 0 {
            let count = min(800, left)
            fed += Double(count) / 16_000
            session.feed(speech ? (0..<count).map { Float(sin(Double($0) * 0.3)) * 0.3 } : [Float](repeating: 0, count: count))
            await session.step()
            for _ in 0..<20 { await Task.yield() }
            left -= count
        }
    }

    func testAStopWordOverAPlayingLineEndsTheSessionWithoutARequest() async {
        let echo = DesktopEchoGuard()
        echo.began("Opened YouTube, the video is playing now.")
        let session = makeSession(echo: echo) { _ in "stop" }
        var partials: [String] = []
        var finished: [DesktopAgentResult] = []
        session.onPartial = { text, _, _, _ in partials.append(text) }
        session.onFinish = { finished.append($0) }
        session.start()
        await feed(session, 1.0, speech: true)
        session.cancel()
        XCTAssertTrue(requests.isEmpty, "stop runs no command")
        XCTAssertEqual(partials.first, "stop")
        XCTAssertEqual(finished.first?.path, "stop word")
    }

    func testTheSessionReportsEachPartialWithTheVoiceTakenOut() async {
        let echo = DesktopEchoGuard()
        echo.began("Opened YouTube, the video is playing now.")
        let session = makeSession(echo: echo) { _ in "opened youtube the video is playing actually open calendar" }
        var partials: [String] = []
        session.onPartial = { text, _, _, _ in partials.append(text) }
        session.start()
        await feed(session, 0.6, speech: true)
        session.cancel()
        XCTAssertEqual(partials.first, "actually open calendar")
    }

    func testHisWordsMixedWithTheEchoOfAPlayingReplyBecomeTheRequestWithTheFirstWordIntact() async {
        let echo = DesktopEchoGuard()
        echo.began("Opened YouTube, the video is playing now.")
        let session = makeSession(echo: echo) { seconds in
            seconds < 0.6 ? "opened youtube the video" : "opened youtube the video is playing actually open calendar"
        }
        session.start()
        await feed(session, 2.5, speech: true)
        await feed(session, 1.6, speech: false)
        try? await Task.sleep(nanoseconds: 150_000_000)
        session.cancel()
        XCTAssertEqual(requests.count, 1, "his words were thrown away with the echo")
        XCTAssertTrue(requests.first?.lowercased().hasPrefix("actually open calendar") ?? false, "the request starts with his first word: \(requests)")
        XCTAssertFalse(requests.first?.lowercased().contains("youtube") ?? true, "the echo is not part of the request")
        XCTAssertGreaterThan(firstWords, 0)
    }
}

/// S294: the residual of a transcript heard over a playing line.
@MainActor
final class DesktopEchoResidualTests: XCTestCase {
    private func guardPlaying(_ line: String) -> DesktopEchoGuard {
        let echo = DesktopEchoGuard()
        echo.began(line, at: Date().addingTimeInterval(-1))
        return echo
    }

    private func residual(_ heard: String, _ echo: DesktopEchoGuard) -> String {
        echo.residual(heard, from: Date().addingTimeInterval(-2), to: Date())
    }

    func testHisWordsAfterTheEchoSurviveWithTheirFirstWord() async {
        XCTAssertEqual(residual("Opened YouTube actually open Calendar", guardPlaying("Opened YouTube.")), "actually open Calendar")
    }

    func testTheEchoAloneLeavesNothing() async {
        XCTAssertEqual(residual("Opened YouTube", guardPlaying("Opened YouTube.")), "")
    }

    func testAnUnrelatedLineLeavesTheTranscriptAsItWas() async {
        XCTAssertEqual(residual("open my calendar", guardPlaying("The video is playing now.")), "open my calendar")
    }

    func testWordsBeforeTheEchoSurviveToo() async {
        XCTAssertEqual(residual("actually open Calendar the video is playing", guardPlaying("Opened YouTube, the video is playing now.")), "actually open Calendar")
    }

    func testNoLineMeansNoChange() async {
        XCTAssertEqual(DesktopEchoGuard().residual("open my calendar", from: Date().addingTimeInterval(-2), to: Date()), "open my calendar")
    }

    func testASingleWordThatTheVoiceJustSaidIsFlaggedAsLikelyEcho() async {
        let echo = guardPlaying("Opened YouTube, the video is playing now.")
        let partial = echo.partial("open", from: Date().addingTimeInterval(-2), to: Date(), path: "test")
        XCTAssertEqual(partial, DesktopEchoGuard.Partial(residual: "open", echoLikely: true))
        XCTAssertFalse(echo.partial("calendar", from: Date().addingTimeInterval(-2), to: Date(), path: "test").echoLikely)
    }

    func testAStopWordIsKeptUnlessALineStartsWithIt() async {
        XCTAssertEqual(residual("stop", guardPlaying("Say stop to end it.")), "stop")
        let echo = guardPlaying("Stop: you said stop.")
        XCTAssertTrue(echo.partial("stop", from: Date().addingTimeInterval(-2), to: Date(), path: "test").echoLikely, "a line that starts with the word may be its echo")
    }
}
