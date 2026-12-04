import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetKit

@MainActor
private final class FakeClips: ClipPlaying {
    var played: [String] = []
    var stops = 0
    /// Holds each clip until the test releases it, so a stop can land mid-clip.
    var hold = false
    private(set) var maxConcurrent = 0
    private var active = 0
    private var waiting: CheckedContinuation<Void, Error>?

    func play(_ audio: Data) async throws {
        played.append(String(decoding: audio, as: UTF8.self))
        active += 1
        maxConcurrent = max(maxConcurrent, active)
        defer { active -= 1 }
        guard hold else { return }
        try await withCheckedThrowingContinuation { waiting = $0 }
    }

    /// Ends the clip that is playing.
    func finish() {
        waiting?.resume()
        waiting = nil
    }

    func stop() {
        stops += 1
        waiting?.resume(throwing: CancellationError())
        waiting = nil
    }
}

@MainActor
final class SpeechPlayerTests: XCTestCase {
    private var clips: FakeClips!
    private var speech: SpeechPlayer!
    private var requested: [String] = []

    override func setUp() async throws {
        clips = FakeClips()
        speech = SpeechPlayer(player: clips)
        speech.isEnabled = { true }
        speech.sleep = { _ in }
        requested = []
        speech.synthesize = { [unowned self] text in
            self.requested.append(text)
            return Data(text.utf8)
        }
    }

    private func waitUntilIdle() async {
        for _ in 0..<200 where speech.isSpeaking { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    func testReadsEveryChunkInOrder() async {
        let id = UUID()
        speech.speak("First one. Second one. Third one.\n\n```\ncode\n```", id: id)
        XCTAssertEqual(speech.speakingID, id)
        await waitUntilIdle()
        XCTAssertEqual(clips.played, ["First one.", "Second one. Third one."])
        XCTAssertEqual(requested, clips.played)
        XCTAssertNil(speech.speakingID)
        XCTAssertEqual(speech.phase, .idle)
    }

    func testOnlyTheFirstClipOfAReplyWaitsForTheLeadIn() async {
        var sleeps: [Duration] = []
        speech.sleep = { sleeps.append($0) }
        speech.speak("First one. Second one. Third one.", id: UUID())
        await waitUntilIdle()
        XCTAssertEqual(clips.played.count, 2)
        XCTAssertEqual(sleeps, [SpeechPlayer.leadIn])
    }

    func testAStopDuringTheLeadInPlaysNothing() async {
        speech.sleep = { _ in try await Task.sleep(for: .seconds(30)) }
        speech.speak("First one.", id: UUID())
        await Task.yield()
        try? await Task.sleep(nanoseconds: 50_000_000)
        speech.stop()
        await waitUntilIdle()
        XCTAssertEqual(clips.played, [])
    }

    func testDoesNothingWhenThereIsNothingToSay() {
        speech.speak("```\nls\n```", id: UUID())
        XCTAssertFalse(speech.isSpeaking)
        XCTAssertEqual(requested, [])
    }

    func testSpeaksWithTheSwitchOffBecauseTheCallerChecksIt() async {
        speech.isEnabled = { false }
        speech.speak("Hello.", id: UUID())
        await waitUntilIdle()
        XCTAssertEqual(requested, ["Hello."])
    }

    func testStopCutsTheClipAndSkipsTheRest() async {
        clips.hold = true
        speech.speak("One. Two is a longer sentence. Three.", id: UUID())
        for _ in 0..<200 where clips.played.isEmpty { try? await Task.sleep(nanoseconds: 5_000_000) }
        speech.stop()
        XCTAssertFalse(speech.isSpeaking)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(clips.played, ["One."])
    }

    func testANewReplyReplacesTheOneBeingRead() async {
        clips.hold = true
        let first = UUID(), second = UUID()
        speech.speak("Old reply.", id: first)
        for _ in 0..<200 where clips.played.isEmpty { try? await Task.sleep(nanoseconds: 5_000_000) }
        speech.speak("New reply.", id: second)
        XCTAssertEqual(speech.speakingID, second)
        for _ in 0..<200 where clips.played.count < 2 { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(speech.speakingID, second, "the stopped read must not clear the new one")
        XCTAssertEqual(clips.played, ["Old reply.", "New reply."])
    }

    func testStopCutsAPreviewShort() async {
        clips.hold = true
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        let audio = WAV.encode([Int16](repeating: 1, count: 64))
        StubProtocol.respond = { _ in (200, audio, nil) }
        let synthesizer = Synthesizer(baseURL: "http://stub.test/v1", model: "m", voice: "v", apiKey: nil,
                                      session: URLSession(configuration: configuration))
        let preview = Task { try await speech.preview("Hi.", using: synthesizer) }
        for _ in 0..<200 where clips.played.isEmpty { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(speech.phase, .playing)
        speech.stop()
        do {
            try await preview.value
            XCTFail("expected the preview to be cut short")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(speech.phase, .idle)
    }

    func testAFailedRequestIsReported() async {
        var failures: [String] = []
        speech.onFailure = { failures.append($0) }
        speech.synthesize = { _ in throw SpeechError.noAudio }
        speech.speak("Hello there.", id: UUID())
        await waitUntilIdle()
        XCTAssertEqual(failures.count, 1)
        XCTAssertTrue(failures[0].contains("no audio"))
        XCTAssertEqual(clips.played, [])
    }

    // MARK: Queued pieces of a streaming reply

    func testQueuedPiecesPlayInOrderAndNeverOverlap() async {
        // The first piece takes longest to synthesize, so a player that started each as it arrived would play them out of order.
        speech.synthesize = { text in
            try? await Task.sleep(nanoseconds: text == "One." ? 60_000_000 : 5_000_000)
            return Data(text.utf8)
        }
        clips.hold = false
        let id = UUID()
        speech.enqueue("One.", id: id)
        speech.enqueue("Two.", id: id)
        speech.enqueue("Three.", id: id)
        await waitUntilIdle()
        XCTAssertEqual(clips.played, ["One.", "Two.", "Three."])
        XCTAssertEqual(clips.maxConcurrent, 1, "a piece starts only after the one before it ended")
        XCTAssertNil(speech.speakingID)
    }

    func testTheNextPieceIsSynthesizedWhileTheCurrentOneIsPlaying() async {
        clips.hold = true
        speech.enqueue("One.", id: UUID())
        speech.enqueue("Two.", id: UUID())
        for _ in 0..<200 where clips.played.isEmpty { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(clips.played, ["One."])
        XCTAssertEqual(requested.sorted(), ["One.", "Two."], "Two. is ready while One. still plays, so there is no gap")
        clips.finish()
        for _ in 0..<200 where clips.played.count < 2 { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(clips.played, ["One.", "Two."])
        clips.finish()
        await waitUntilIdle()
    }

    func testAPieceQueuedLaterPlaysAfterTheOnesBeforeIt() async {
        speech.enqueue("One.", id: UUID())
        await waitUntilIdle()
        speech.enqueue("Two.", id: UUID())
        await waitUntilIdle()
        XCTAssertEqual(clips.played, ["One.", "Two."])
    }

    func testStopDuringAPieceDropsThePiecesNotPlayedYet() async {
        clips.hold = true
        speech.enqueue("One.", id: UUID())
        speech.enqueue("Two.", id: UUID())
        speech.enqueue("Three.", id: UUID())
        for _ in 0..<200 where clips.played.isEmpty { try? await Task.sleep(nanoseconds: 5_000_000) }
        let before = speech.stopCount
        speech.stop()
        XCTAssertEqual(speech.stopCount, before + 1)
        XCTAssertFalse(speech.isSpeaking)
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(clips.played, ["One."], "the rest of the turn is not played")
        speech.enqueue("Later.", id: UUID())
        clips.hold = false
        await waitUntilIdle()
        XCTAssertEqual(clips.played, ["One.", "Later."], "a new reply plays after a stop")
    }

    func testAServerErrorDropsTheQueuedPiecesAndReportsOnce() async {
        var failures: [String] = []
        speech.onFailure = { failures.append($0) }
        struct Down: Error {}
        speech.synthesize = { _ in throw Down() }
        speech.enqueue("One.", id: UUID())
        speech.enqueue("Two.", id: UUID())
        await waitUntilIdle()
        XCTAssertEqual(failures.count, 1)
        XCTAssertEqual(clips.played, [])
    }
}
