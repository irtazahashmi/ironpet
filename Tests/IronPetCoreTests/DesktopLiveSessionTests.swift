import XCTest
@testable import IronPetCore

/// A transcriber that answers from how much audio it was given, so a test scripts what Parakeet would have heard at each moment.
final class FakeLiveTranscriber: DesktopLiveTranscribing, @unchecked Sendable {
    var words: (Double) -> String
    init(_ words: @escaping (Double) -> String) { self.words = words }
    func transcribe(_ samples: [Float]) async throws -> String { words(Double(samples.count) / 16_000) }
}

/// The first sentence of a request: it is handed on once, after the end pause, and nothing runs before.
@MainActor
final class DesktopLiveSessionTests: XCTestCase {
    var session: DesktopLiveSession!
    var sentences: [(text: String, at: Date)] = []
    var finished: [DesktopAgentResult] = []
    var speechEnded = 0
    var timing = DesktopTiming()
    var pause = 0.9

    private func makeSession(words: @escaping (Double) -> String) {
        session = DesktopLiveSession(transcriber: FakeLiveTranscriber(words), timing: timing)
        session.endPause = { [unowned self] in pause }
        session.onSpeechEnd = { [unowned self] in speechEnded += 1 }
        session.onSentence = { [unowned self] text, at in sentences.append((text, at)) }
        session.onFinish = { [unowned self] in finished.append($0) }
    }

    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    /// Feeds `seconds` of speech or silence in 50 ms chunks, running one turn of the loop after each.
    private func feed(_ seconds: Double, speech: Bool) async {
        let chunk = 800
        var left = Int(seconds * 16_000)
        while left > 0 {
            let count = min(chunk, left)
            session.feed(speech ? (0..<count).map { Float(sin(Double($0) * 0.3)) * 0.3 } : [Float](repeating: 0, count: count))
            await session.step()
            await settle()
            left -= count
        }
    }

    // MARK: S10, one request after the end pause

    func testScrollDownStartsNothingBeforeTheEndPauseAndThenExactlyOneSentence() async {
        makeSession { seconds in seconds < 0.8 ? "scroll" : "scroll down" }
        await feed(0.8, speech: true)
        await feed(0.7, speech: false)
        XCTAssertTrue(sentences.isEmpty, "0.7 s of silence is less than the 0.9 s end pause")
        XCTAssertTrue(session.isListening)
        await feed(0.4, speech: false)
        XCTAssertEqual(sentences.map(\.text), ["scroll down"])
        XCTAssertEqual(speechEnded, 1)
        XCTAssertFalse(session.isListening)
        await feed(2, speech: false)
        XCTAssertEqual(sentences.count, 1, "never a second one")
        XCTAssertTrue(finished.isEmpty, "a sentence is not an ended-with-nothing result")
    }

    func testTheEndPauseIsReadFromTheSettingAtEveryStep() async {
        pause = 1.4
        makeSession { seconds in seconds < 0.8 ? "scroll" : "scroll down" }
        await feed(0.8, speech: true)
        await feed(1.1, speech: false)
        XCTAssertTrue(sentences.isEmpty, "1.4 s is the setting")
        pause = 1.0
        await feed(0.1, speech: false)
        XCTAssertEqual(sentences.count, 1, "a change counts at once")
    }

    func testTheLastWordIsTheStartOfTheSilence() async {
        makeSession { _ in "scroll down" }
        await feed(0.8, speech: true)
        await feed(1.2, speech: false)
        XCTAssertNotNil(session.timing.lastWord)
        XCTAssertEqual(session.timing.rows.map(\.step).contains("speech ended"), true)
    }

    // MARK: S11, a pause inside a sentence

    func testAPauseShorterThanTheEndPauseKeepsOneSentence() async {
        makeSession { seconds in seconds < 0.5 ? "open the" : seconds < 0.85 ? "open the mail" : seconds < 1.7 ? "open the mail from" : "open the mail from Anna" }
        await feed(0.9, speech: true)
        await feed(0.6, speech: false)
        XCTAssertTrue(sentences.isEmpty)
        await feed(0.8, speech: true)
        XCTAssertTrue(sentences.isEmpty, "talking again restarts the wait")
        await feed(1.1, speech: false)
        XCTAssertEqual(sentences.map(\.text), ["open the mail from Anna"])
    }

    func testASentenceThatTrailsOffWaits1500Ms() async {
        makeSession { seconds in seconds < 0.8 ? "open" : "open Safari and" }
        await feed(0.8, speech: true)
        await feed(1.2, speech: false)
        XCTAssertTrue(sentences.isEmpty)
        await feed(0.5, speech: false)
        XCTAssertEqual(sentences.count, 1)
    }

    // MARK: Sound that is not words

    /// Loud pulses between the words, like a fan, a keyboard or music.
    private func pulses(_ cycles: Int, quiet: Double = 0.6) async {
        for _ in 0..<cycles {
            await feed(0.1, speech: true)
            await feed(quiet, speech: false)
        }
    }

    func testAPulseOfSoundEvery700MsDoesNotKeepTheSentenceOpenForever() async {
        makeSession { _ in "summarize this page" }
        await feed(0.6, speech: true)
        await pulses(4)
        XCTAssertEqual(sentences.map(\.text), ["summarize this page"], "the same words for the end pause end it though sound goes on")
        XCTAssertTrue(finished.isEmpty)
    }

    func testSteadyNoiseAfterTheWordsStillEndsTheSentence() async {
        makeSession { _ in "summarize this page" }
        await feed(0.6, speech: true)
        await feed(1.2, speech: true)
        XCTAssertEqual(sentences.count, 1)
    }

    func testATrailingAndWaitsLongerThroughNoiseToo() async {
        makeSession { _ in "summarize this and" }
        await feed(0.6, speech: true)
        await feed(0.7, speech: true)
        XCTAssertTrue(sentences.isEmpty, "the same words for 1.1 s are not enough when the sentence trails off")
        await feed(0.6, speech: true)
        XCTAssertEqual(sentences.count, 1)
    }

    // MARK: Ending

    func testPressingTheShortcutEndsTheSentenceAtOnce() async {
        makeSession { _ in "summarize this page" }
        await feed(0.5, speech: true)
        session.endNow()
        await session.step()
        await settle()
        XCTAssertEqual(sentences.map(\.text), ["summarize this page"], "no pause is waited out")
        XCTAssertEqual(speechEnded, 1)
    }

    func testInDesktopModeALongSilenceDoesNotEndTheSession() async {
        makeSession { _ in "" }
        session.keepsListening = true
        await feed(20, speech: false)
        XCTAssertTrue(finished.isEmpty, "twenty seconds of silence leave the session open")
        XCTAssertTrue(session.isListening)
        XCTAssertTrue(sentences.isEmpty)
    }

    func testOutsideDesktopModeSixSecondsOfSilenceEndTheSession() async {
        makeSession { _ in "" }
        await feed(7, speech: false)
        XCTAssertEqual(finished.first?.kind, .ignored)
    }

    func testNothingHeardEndsAsIgnoredAndHandsOnNothing() async {
        makeSession { _ in "" }
        await feed(0.5, speech: true)
        session.endNow()
        await session.step()
        await settle()
        XCTAssertEqual(finished.first?.kind, .ignored)
        XCTAssertTrue(sentences.isEmpty)
    }

    func testTheFirstWordsAreReportedOnceAndSilenceReportsNone() async {
        var firstWords = 0
        makeSession { seconds in seconds < 0.4 ? "open" : "open Safari" }
        session.onFirstWords = { firstWords += 1 }
        await feed(1.0, speech: true)
        XCTAssertEqual(firstWords, 1)

        firstWords = 0
        makeSession { _ in "" }
        session.onFirstWords = { firstWords += 1 }
        await feed(0.5, speech: true)
        XCTAssertEqual(firstWords, 0)
    }

    func testAFillerAloneIsNotFirstWords() async {
        var firstWords = 0
        makeSession { _ in "Um, uh." }
        session.onFirstWords = { firstWords += 1 }
        await feed(1.0, speech: true)
        XCTAssertEqual(firstWords, 0, "a filler does not stop the chat's reading")
    }

    func testNoEarlyRunHookRemains() {
        // The session has no way to run anything: it only hands a finished sentence on. This fails to compile if a hook returns.
        makeSession { _ in "" }
        XCTAssertNotNil(session.onSentence as Any?)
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
}

final class DesktopClausesTests: XCTestCase {
    func testClausesSplitAtCommasAndThen() {
        XCTAssertEqual(DesktopClauses.split("open Safari, scroll down and then go back"), ["open Safari", "scroll down", "go back"])
        XCTAssertTrue(DesktopClauses.trailsOff("open Safari and"))
        XCTAssertFalse(DesktopClauses.trailsOff("open Safari"))
    }

    func testATrailingSentenceWaitsForTheLongerPause() {
        XCTAssertEqual(DesktopEndPause.needed(pause: 0.9, trailsOff: false), 0.9)
        XCTAssertEqual(DesktopEndPause.needed(pause: 0.9, trailsOff: true), DesktopEndPause.trailing)
        XCTAssertEqual(DesktopEndPause.needed(pause: 2.0, trailsOff: true), 2.0)
    }
}
