import XCTest
@testable import IronPetCore

/// Part AU: with nothing running, "pause it" and "stop the music" are requests, and a lone "wait" does nothing (S475, S477, S478, S480, S481).
@MainActor
final class DesktopIdleInterruptTests: XCTestCase {
    private final class Counting: VoiceGateClassifier, @unchecked Sendable {
        private(set) var calls = 0
        func probabilities(for tokens: VoiceGateTokens) async throws -> [Float] { calls += 1; return [0.02, 0.97, 0.01] }
    }

    private var agent: DesktopAgent!
    private var log: [String] = []
    private var bargeIns = 0
    private var classifier: Counting!

    override func setUp() async throws {
        agent = DesktopAgent(screen: FakeScreen(), fastPath: DesktopFastPath(appExists: { _ in false }))
        log = []
        bargeIns = 0
        agent.writeLog = { [unowned self] in log.append($0) }
        agent.onBargeIn = { [unowned self] in bargeIns += 1 }
        classifier = Counting()
        agent.voiceGate = VoiceGate(classifier: classifier)
    }

    // S475
    func testIdleStopAndPauseSentencesAreRequestsWithTheWholeTranscript() async {
        XCTAssertEqual(agent.hear("pause it"), .request("pause it"))
        XCTAssertEqual(agent.hear("stop the music"), .request("stop the music"))
        XCTAssertEqual(agent.hear("stop it"), .request("stop it"))
        XCTAssertEqual(agent.hear("stop"), .request("stop"))
        XCTAssertEqual(agent.hear("pause"), .request("pause"))
    }

    func testAnIdleLoneWaitIsIgnoredAndLogged() async {
        XCTAssertEqual(agent.hear("wait"), .ignored)
        XCTAssertEqual(agent.hear("never mind"), .ignored)
        XCTAssertEqual(log, ["Heard \"wait\" with nothing running; nothing to wait for.", "Heard \"never mind\" with nothing running; nothing to wait for."])
    }

    // S481
    func testEveryIdleWordThatStartsARequestIsLogged() async {
        _ = agent.hear("pause it")
        _ = agent.hear("stop the music")
        XCTAssertEqual(log, ["Heard \"pause it\" with nothing running; started a request.", "Heard \"stop the music\" with nothing running; started a request."])
        log = []
        _ = agent.hear("open Calendar")
        XCTAssertTrue(log.isEmpty, "ordinary words add no line")
    }

    // S477
    func testTheGateIsNeverAskedForPauseItWithNothingRunning() async {
        let heard = await agent.hearGated("pause it")
        XCTAssertEqual(heard, .request("pause it"))
        XCTAssertEqual(classifier.calls, 0, "a stop or wait word skips the gate in every state")
    }

    // S478
    func testASpokenReplyStopsAtOnceAndThenTheSentenceFollowsTheIdleRule() async {
        agent.echo.began("Opened YouTube, the video is playing now.")
        XCTAssertEqual(agent.hear("pause it"), .request("pause it"))
        XCTAssertEqual(bargeIns, 1, "the reply stops first")
        XCTAssertEqual(agent.hear("wait"), .ignored)
        XCTAssertEqual(bargeIns, 2)
    }

    // S480
    func testPausePlayAndStopTheMusicAreNotFastPathCommands() async {
        let fast = DesktopFastPath(appExists: { _ in true })
        for text in ["pause it", "pause", "play", "stop the music", "stop it"] {
            XCTAssertNil(fast.parse(text), text)
        }
    }
}
