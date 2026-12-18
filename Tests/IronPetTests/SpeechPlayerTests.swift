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

    private func failingText(_ failing: Set<String>) {
        speech.synthesize = { [unowned self] text in
            self.requested.append(text)
            if failing.contains(text) { throw OnDeviceSpeechError.textFailed("cannot read") }
            return Data(text.utf8)
        }
    }

    func testAPieceTheModelCannotReadIsSkippedAndTheRestPlays() async {
        var failures: [String] = []
        speech.onFailure = { failures.append($0) }
        failingText(["Two."])
        speech.enqueue("One.", id: UUID())
        speech.enqueue("Two.", id: UUID())
        speech.enqueue("Three.", id: UUID())
        await waitUntilIdle()
        XCTAssertEqual(clips.played, ["One.", "Three."])
        XCTAssertEqual(failures, [])
    }

    func testEveryPieceFailingAsTextReportsOnceAndPlaysNothing() async {
        var failures: [String] = []
        speech.onFailure = { failures.append($0) }
        failingText(["One.", "Two."])
        speech.enqueue("One.", id: UUID())
        speech.enqueue("Two.", id: UUID())
        await waitUntilIdle()
        XCTAssertEqual(clips.played, [])
        XCTAssertEqual(failures.count, 1)
    }

    func testAChunkTheModelCannotReadIsSkippedWhenReadingAReply() async {
        var failures: [String] = []
        speech.onFailure = { failures.append($0) }
        let sentences = (1...3).map { "Sentence number \($0) " + String(repeating: "word ", count: 30) + "ends here." }
        let reply = sentences.joined(separator: " ")
        let chunks = SpeechText.chunks(of: reply)
        XCTAssertEqual(chunks.count, 3)
        failingText([chunks[1]])
        speech.speak(reply, id: UUID())
        await waitUntilIdle()
        XCTAssertEqual(clips.played, [chunks[0], chunks[2]])
        XCTAssertEqual(failures, [])
    }

    func testEveryChunkFailingAsTextReportsOnceWhenReadingAReply() async {
        var failures: [String] = []
        speech.onFailure = { failures.append($0) }
        let reply = (1...3).map { "Sentence number \($0) " + String(repeating: "word ", count: 30) + "ends here." }.joined(separator: " ")
        let chunks = SpeechText.chunks(of: reply)
        XCTAssertEqual(chunks.count, 3)
        failingText(Set(chunks))
        speech.speak(reply, id: UUID())
        await waitUntilIdle()
        XCTAssertEqual(clips.played, [])
        XCTAssertEqual(failures.count, 1)
    }

    // MARK: Holds (the desktop agent's turn to talk)

    private func holdWhile(_ flag: @escaping () -> Bool) {
        speech.holds = flag
        speech.holdPoll = { _ in try await Task.sleep(nanoseconds: 2_000_000) }
    }

    func testPiecesWaitWhileTheUserSpeaksAndAllPlayAfterwards() async {
        var held = true
        holdWhile { held }
        speech.enqueue("One.", id: UUID())
        speech.enqueue("Two.", id: UUID())
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertTrue(clips.played.isEmpty, "nothing plays while the user speaks or the agent asks")
        XCTAssertTrue(speech.isSpeaking, "the pieces are still queued")
        held = false
        await waitUntilIdle()
        XCTAssertEqual(clips.played, ["One.", "Two."], "no sentence is lost, and the order stays")
    }

    func testAPieceThatIsHeldHoldsBetweenClipsToo() async {
        var held = false
        holdWhile { held }
        clips.hold = true
        speech.enqueue("One.", id: UUID())
        speech.enqueue("Two.", id: UUID())
        for _ in 0..<200 where clips.played.isEmpty { try? await Task.sleep(nanoseconds: 5_000_000) }
        held = true
        clips.hold = false
        clips.finish()
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(clips.played, ["One."], "the second piece waits for the agent to finish")
        held = false
        await waitUntilIdle()
        XCTAssertEqual(clips.played, ["One.", "Two."])
    }

    func testAHeldPieceIsNotInTheEchoGuardUntilItsClipPlays() async {
        DesktopEchoGuard.shared.clear()
        var held = true
        holdWhile { held }
        clips.hold = true
        speech.enqueue("The meeting moved to Thursday.", id: UUID())
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertFalse(DesktopEchoGuard.shared.isSpeaking, "a line that waits is not speaking, so the user's next sentence is not talking over it")
        held = false
        for _ in 0..<200 where clips.played.isEmpty { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(DesktopEchoGuard.shared.isSpeaking, "it is registered when its clip starts")
        clips.hold = false
        clips.finish()
        await waitUntilIdle()
        XCTAssertFalse(DesktopEchoGuard.shared.isSpeaking, "and ended with the reading")
        DesktopEchoGuard.shared.clear()
    }

    func testAStopWhilePiecesAreHeldDropsThemAll() async {
        holdWhile { true }
        speech.enqueue("One.", id: UUID())
        speech.enqueue("Two.", id: UUID())
        try? await Task.sleep(nanoseconds: 30_000_000)
        speech.stop()
        speech.holds = { false }
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertTrue(clips.played.isEmpty)
        XCTAssertFalse(speech.isSpeaking)
    }
    // MARK: S8: the answer through the speakers

    @MainActor
    private final class QuietScreen: DesktopScreen {
        var unavailable: String? { nil }
        func appExists(_ name: String) -> Bool { false }
        func reset() {}
        func readTree() async -> DesktopTree { DesktopTree(text: "", count: 0) }
        func readLines(app: String?) async -> DesktopLines? { nil }
        func target(of call: DesktopToolCall) async -> DesktopTarget { DesktopTarget() }
        func perform(_ call: DesktopToolCall, approved: Bool, ask: @escaping (String) async -> Bool) async -> DesktopToolResult { DesktopToolResult(text: "ok") }
    }

    func testAnAnswerThePlayerReadsIsNeitherARequestNorABargeInWhenTheMicrophoneHearsIt() async {
        DesktopEchoGuard.shared.clear()
        let agent = DesktopAgent(screen: QuietScreen(), fastPath: DesktopFastPath(appExists: { _ in false }))
        agent.echo = .shared
        var barged = 0
        agent.onBargeIn = { barged += 1 }
        clips.hold = true
        speech.enqueue("You have three new emails, and one is from Nora about Thursday.", id: UUID())
        for _ in 0..<200 where clips.played.isEmpty { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(agent.hear("You have three new emails and one is from Nora about Thursday"), .ignored, "whole")
        XCTAssertEqual(agent.hear("yo have tree new email wand one is from nora a bout thursday"), .ignored, "garbled")
        XCTAssertEqual(agent.hear("one is from Nora"), .ignored, "a part of it")
        XCTAssertEqual(barged, 0, "and none of it stops the reading")
        // Something the user says over it still does.
        XCTAssertEqual(agent.hear("open the calendar instead"), .request("open the calendar instead"))
        XCTAssertEqual(barged, 1)
        clips.hold = false
        clips.finish()
        await waitUntilIdle()
        DesktopEchoGuard.shared.clear()
    }

    // MARK: S9: the desktop agent's own turns (through ChatVoiceSharing)

    private func sharing(_ link: ChatVoiceLink = ChatVoiceLink()) -> ChatVoiceSharing {
        let sharing = ChatVoiceSharing()
        sharing.link = link
        speech.holds = { sharing.holds }
        speech.holdPoll = { _ in try await Task.sleep(nanoseconds: 2_000_000) }
        return sharing
    }

    func testTheAnswerWaitsWhileTheDesktopAgentSpeaksAndThenPlaysEverySentence() async {
        var agentSpeaking = true
        let sharing = sharing()
        sharing.ownVoiceSpeaking = { agentSpeaking }
        speech.enqueue("One.", id: UUID())
        speech.enqueue("Two.", id: UUID())
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertTrue(clips.played.isEmpty)
        agentSpeaking = false
        await waitUntilIdle()
        XCTAssertEqual(clips.played, ["One.", "Two."])
    }

    func testTheAnswerWaitsWhileAQuestionWaitsAndAQuestionMidReadingPausesTheClip() async {
        var events: [String] = []
        var asking = false
        let link = ChatVoiceLink(isSpeaking: { true }, isPlaying: { !self.clips.played.isEmpty && asking == false }, pause: { events.append("pause") },
                                 resume: { events.append("resume") }, cutMessage: {}, canSpeak: { true })
        let sharing = sharing(link)
        sharing.questionWaiting = { asking }
        clips.hold = true
        speech.enqueue("One.", id: UUID())
        speech.enqueue("Two.", id: UUID())
        for _ in 0..<200 where clips.played.isEmpty { try? await Task.sleep(nanoseconds: 5_000_000) }
        // A question comes up while "One." plays.
        sharing.questionAsked()
        asking = true
        XCTAssertEqual(events, ["pause"])
        clips.hold = false
        clips.finish()
        try? await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(clips.played, ["One."], "\"Two.\" waits for the answer")
        // The user's voice letting go meanwhile does not restart the clip.
        sharing.voiceCutResumed()
        XCTAssertEqual(events, ["pause"])
        asking = false
        sharing.questionResolved()
        XCTAssertEqual(events, ["pause", "resume"])
        await waitUntilIdle()
        XCTAssertEqual(clips.played, ["One.", "Two."], "no sentence is lost")
    }

    func testAQuestionWhileNothingPlaysPausesNothing() async {
        var events: [String] = []
        let sharing = sharing(ChatVoiceLink(isPlaying: { false }, pause: { events.append("pause") }, resume: { events.append("resume") }))
        sharing.questionAsked()
        sharing.questionResolved()
        XCTAssertTrue(events.isEmpty)
    }

    func testAnOpenQuestionHoldsTheAnswerPastThirtySeconds() {
        var clock = Date(timeIntervalSince1970: 1_000)
        let sharing = ChatVoiceSharing()
        sharing.now = { clock }
        sharing.questionWaiting = { true }
        XCTAssertTrue(sharing.holds)
        clock.addTimeInterval(120)
        XCTAssertTrue(sharing.holds, "only the answer, its timeout or Esc ends it")
        sharing.ownVoiceSpeaking = { true }
        sharing.questionWaiting = { false }
        clock.addTimeInterval(120)
        XCTAssertTrue(sharing.holds, "and the agent's own voice holds until its clip ends")
    }

    func testAUserWhoKeepsTalkingHoldsTheAnswerPastThirtySeconds() {
        var clock = Date(timeIntervalSince1970: 1_000)
        var words = "open"
        let sharing = ChatVoiceSharing()
        sharing.now = { clock }
        sharing.liveTranscript = { words }
        sharing.userSpeaking = { true }
        for step in 0..<10 {
            clock.addTimeInterval(6)
            words += " word\(step)"
            XCTAssertTrue(sharing.holds, "talking for \(step * 6) s")
        }
        // Talking without a new decode still counts while speech is heard.
        clock.addTimeInterval(60)
        XCTAssertTrue(sharing.holds)
    }

    func testAStaleTranscriptReleasesTheAnswer() {
        var clock = Date(timeIntervalSince1970: 1_000)
        let sharing = ChatVoiceSharing()
        sharing.now = { clock }
        sharing.liveTranscript = { "thank you" }
        XCTAssertTrue(sharing.holds, "a fresh transcript holds")
        clock.addTimeInterval(5)
        XCTAssertTrue(sharing.holds)
        clock.addTimeInterval(6)
        XCTAssertFalse(sharing.holds, "unchanged for \(Int(sharing.staleAfter)) s with no speech: left over, so it lets go")
        sharing.liveTranscript = { "thank you for" }
        XCTAssertTrue(sharing.holds, "a new word holds again")
    }

    func testAStaleTranscriptLetsTheQueuedAnswerPlay() async {
        var clock = Date(timeIntervalSince1970: 1_000)
        let sharing = sharing()
        sharing.now = { clock }
        sharing.liveTranscript = { "thank you" }
        speech.holdPoll = { _ in clock.addTimeInterval(3); try await Task.sleep(nanoseconds: 1_000_000) }
        speech.enqueue("One.", id: UUID())
        speech.enqueue("Two.", id: UUID())
        await waitUntilIdle()
        XCTAssertEqual(clips.played, ["One.", "Two."])
    }
}
