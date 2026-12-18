import XCTest
@testable import IronPetCore

@MainActor
private final class StubPlayer: DesktopBargePlayer {
    var isPlaying = true
    var calls: [String] = []
    var onStop: () -> Void = {}
    func pause() { calls.append("pause") }
    func resume() { calls.append("resume") }
    func stop() { calls.append("stop"); isPlaying = false; onStop() }
}

@MainActor
private final class StubChat: DesktopBargeChat {
    var isPlaying = false
    var calls: [String] = []
    func pause() { calls.append("pause") }
    func resume() { calls.append("resume") }
    func userWordsHeard() { calls.append("cut") }
}

/// S295, S296, S384 to S389: the driver with a stub player and a stub chat link on an injected clock.
@MainActor
final class DesktopBargeInDriverTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private var current = Date(timeIntervalSince1970: 1_000_000)
    private let player = StubPlayer()
    private let chat = StubChat()
    private var logged: [String] = []

    private func makeDriver() -> DesktopBargeInDriver {
        current = start
        player.onStop = { [unowned self] in current = current.addingTimeInterval(0.010) }
        return DesktopBargeInDriver(player: player, chat: chat, now: { [unowned self] in current }, log: { [unowned self] in logged.append($0) })
    }

    private func at(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }

    func testANoiseOnlyChunkPausesAndThenResumesTheReply() async {
        let driver = makeDriver()
        driver.sound(rms: 0.05, seconds: 0.02)
        driver.sound(rms: 0.001, seconds: 0.7)
        XCTAssertEqual(player.calls, ["pause", "resume"])
        XCTAssertEqual(chat.calls, ["pause", "resume"])
    }

    func testANonEchoFirstWordStopsThePlayerAndTheChatWithin220Ms() async {
        let driver = makeDriver()
        current = at(0.210)
        driver.partial("actually", echoLikely: false, chunkStart: at(0), decodeEnd: at(0.210))
        XCTAssertEqual(player.calls, ["stop"])
        XCTAssertEqual(chat.calls, ["cut"], "the handover reply stops through the chat's owner call")
        XCTAssertEqual(driver.timing?.totalMs, 220)
        XCTAssertEqual(driver.timing?.recognitionMs, 210)
        XCTAssertEqual(driver.timing?.stopMs, 10)
        XCTAssertTrue(logged.contains { $0.hasPrefix("Playback stopped by speech after 220 ms (recognition 210 ms, echo check 0 ms, stop 10 ms)") }, "\(logged)")
    }

    func testAFirstWordThatMatchesTheEchoWaitsOnePartialAndStopsWithin370Ms() async {
        let driver = makeDriver()
        current = at(0.210)
        driver.partial("open", echoLikely: true, chunkStart: at(0), decodeEnd: at(0.210))
        XCTAssertTrue(player.calls.isEmpty)
        current = at(0.360)
        driver.partial("open calendar", echoLikely: false, chunkStart: at(0.150), decodeEnd: at(0.360))
        XCTAssertEqual(player.calls, ["stop"])
        XCTAssertEqual(driver.timing?.totalMs, 370)
    }

    func testStopOnlyForGoodAndTheFinalWordsComeBackAsTheNextCommand() async {
        let driver = makeDriver()
        driver.partial("actually", echoLikely: false, chunkStart: at(0), decodeEnd: at(0.2))
        XCTAssertEqual(driver.final("actually open Calendar"), "actually open Calendar")
    }

    func testAStopWordStopsAtOnceAndNoFinalCommandFollowsFromNoise() async {
        let driver = makeDriver()
        driver.partial("stop", echoLikely: false, chunkStart: at(0), decodeEnd: at(0.2))
        XCTAssertEqual(player.calls, ["stop"])
        XCTAssertTrue(logged.contains { $0.contains("stop word") })
        XCTAssertNil(driver.final("..."))
    }

    func testNoiseAFillerAndTheEchoNeverStop() async {
        let driver = makeDriver()
        driver.partial("um", echoLikely: false, chunkStart: at(0), decodeEnd: at(0.2))
        driver.partial("", echoLikely: false, chunkStart: at(0.15), decodeEnd: at(0.35))
        XCTAssertTrue(player.calls.isEmpty)
        XCTAssertTrue(chat.calls.isEmpty)
        XCTAssertNil(driver.final("hmm"))
    }
}
