@testable import IronPetKit
import XCTest
@testable import IronPet
@testable import IronPetCore

/// The phone's voice socket without the socket: frames in, messages out, the voice server stubbed.
@MainActor
final class RemoteVoiceTests: XCTestCase {
    private var session: ChatSession!
    private var api: IronPetAPI!
    private var voice: RemoteVoice!
    private var out: [RemoteVoice.Output] = []
    private var logged: [String] = []
    private let device = "phone-1"

    override func setUp() async throws {
        session = ChatSession(restore: false, speech: SpeechPlayer())
        session.workspace = FileManager.default.temporaryDirectory
        api = APITestSupport.makeAPI(chat: session)
        api.settings.update { $0.voice.enabled = true }
        out = []
        logged = []
        voice = RemoteVoice(api: api, device: device) { [unowned self] in out.append($0) }
        voice.log = { [unowned self] in logged.append($0) }
    }

    override func tearDown() async throws { voice.close() }

    // MARK: Helpers

    private func fixtureSamples() throws -> [Int16] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("IronPetCoreTests/Fixtures/thank-you.wav")
        let samples = WAV.samples(of: try Data(contentsOf: url))
        XCTAssertFalse(samples.isEmpty)
        return samples
    }

    private func pcm(_ samples: ArraySlice<Int16>) -> Data {
        var data = Data()
        for sample in samples { withUnsafeBytes(of: sample.littleEndian) { data.append(contentsOf: $0) } }
        return data
    }

    private func start(_ id: String = "v1", mode: VoiceMode = .draft) { voice.receive(text: VoiceClientMessage.start(id: id, mode: mode).json) }
    private func end(_ id: String = "v1") { voice.receive(text: VoiceClientMessage.end(id: id).json) }

    private var messages: [VoiceServerMessage] {
        out.compactMap { if case .text(let text) = $0 { return VoiceServerMessage.parse(text) } else { return nil } }
    }

    private func wait(_ what: String = "output", until condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "timed out waiting for \(what)")
    }

    private func transcript() -> (id: String, text: String)? {
        for case .transcript(let id, let text) in messages { return (id, text) }
        return nil
    }

    // MARK: S1

    func testFramesBecomeTheWAVTheTranscriberReceives() async throws {
        let samples = try fixtureSamples()
        var received: Data?
        api.voice.transcribeAudio = { audio, name, mime in received = audio; return "hello there" }
        start()
        var seq: UInt32 = 0
        var offset = 0
        while offset < samples.count {
            let end = min(offset + VoiceWire.frameSamples, samples.count)
            voice.receive(binary: VoiceWire.audioFrame(seq: seq, pcm: pcm(samples[offset..<end])))
            seq += 1
            offset = end
        }
        end()
        await wait("the transcript") { transcript() != nil }
        XCTAssertEqual(transcript()?.id, "v1")
        XCTAssertEqual(transcript()?.text, "hello there")
        XCTAssertEqual(WAV.samples(of: try XCTUnwrap(received)), samples, "the stub receives the original samples")
        XCTAssertTrue(logged.isEmpty)
    }

    func testDuplicateAndShuffledFramesChangeNothing() async throws {
        let samples = Array(try fixtureSamples().prefix(VoiceWire.frameSamples * 4))
        var received: Data?
        api.voice.transcribeAudio = { audio, _, _ in received = audio; return "ok" }
        start()
        let frames = (0..<4).map { VoiceWire.audioFrame(seq: UInt32($0), pcm: pcm(samples[$0 * VoiceWire.frameSamples..<($0 + 1) * VoiceWire.frameSamples])) }
        for index in [2, 0, 1, 1, 3, 0] { voice.receive(binary: frames[index]) }
        end()
        await wait("the transcript") { transcript() != nil }
        XCTAssertEqual(WAV.samples(of: try XCTUnwrap(received)), samples)
    }

    func testSendModePutsTheTextInTheChatAsAMessageFromThisDevice() async throws {
        var prompts: [String] = []
        session.turnRunner = { turn, _ in prompts.append(turn.prompt) }
        api.voice.transcribeAudio = { _, _, _ in "run the tests" }
        start(mode: .send)
        voice.receive(binary: VoiceWire.audioFrame(seq: 0, pcm: Data(count: VoiceWire.frameBytes)))
        end()
        await wait("the transcript") { transcript() != nil }
        await wait("the turn") { !prompts.isEmpty }
        XCTAssertEqual(transcript()?.text, "run the tests")
        XCTAssertTrue(prompts[0].contains("run the tests"))
        XCTAssertTrue(session.items.contains { $0.origin == ChatOrigin.iosClient })
    }

    /// Voice mode sends one `voice.start` and `voice.end` per message. Each lands in the one chat the Mac has, the primary chat: the
    /// first starts a turn, the second waits in that chat's queue behind it.
    func testEachVoiceModeMessageLandsInThePrimaryChatFromThisDevice() async throws {
        var prompts: [String] = []
        session.turnRunner = { turn, _ in prompts.append(turn.prompt) }
        var words = ["first message", "second message"]
        api.voice.transcribeAudio = { _, _, _ in words.removeFirst() }
        for id in ["m1", "m2"] {
            start(id, mode: .send)
            voice.receive(binary: VoiceWire.audioFrame(seq: 0, pcm: Data(count: VoiceWire.frameBytes)))
            end(id)
            if id == "m1" { await wait("the first turn") { prompts.count == 1 } } else { await wait("the second message") { self.session.queue.count == 1 } }
        }
        XCTAssertTrue(prompts[0].contains("first message"))
        XCTAssertEqual(session.queue.count, 1)
        XCTAssertEqual(messages.compactMap { if case .transcript(_, let text) = $0 { text } else { nil } }, ["first message", "second message"])
    }

    func testASentVoiceMessageMarksEachHopOnTheMacInOrderWithoutContent() async throws {
        var hops: [String] = []
        voice.hop = { hops.append($0) }
        session.turnRunner = { _, _ in }
        api.voice.transcribeAudio = { _, _, _ in "secret words" }
        start(mode: .send)
        voice.receive(binary: VoiceWire.audioFrame(seq: 0, pcm: Data(count: VoiceWire.frameBytes)))
        end()
        await wait("the item") { hops.contains("mac.voice.item") }
        XCTAssertEqual(hops, ["mac.voice.receive", "mac.voice.transcribe.start", "mac.voice.transcribe.done", "mac.voice.transcript", "mac.voice.item"])
        XCTAssertFalse(hops.contains { $0.contains("secret") })
    }

    func testDraftModeSendsNothingToTheChat() async throws {
        var prompts: [String] = []
        session.turnRunner = { turn, _ in prompts.append(turn.prompt) }
        api.voice.transcribeAudio = { _, _, _ in "just a draft" }
        start(mode: .draft)
        voice.receive(binary: VoiceWire.audioFrame(seq: 0, pcm: Data(count: VoiceWire.frameBytes)))
        end()
        await wait("the transcript") { transcript() != nil }
        XCTAssertEqual(transcript()?.text, "just a draft")
        XCTAssertTrue(prompts.isEmpty)
    }

    func testAFailedTranscriptionIsAnError() async throws {
        api.voice.transcribeAudio = { _, _, _ in throw TranscriptionError.timedOut }
        start()
        voice.receive(binary: VoiceWire.audioFrame(seq: 0, pcm: Data(count: VoiceWire.frameBytes)))
        end()
        await wait("the error") { messages.contains { if case .error = $0 { return true } else { return false } } }
        XCTAssertNil(transcript())
    }

    func testAnUnsupportedFormatIsRefused() {
        voice.receive(text: #"{"type":"voice.start","id":"v9","format":"pcm_s16le","rate":44100,"channels":2,"mode":"draft"}"#)
        guard case .error(let id, _)? = messages.first else { return XCTFail("expected voice.error, got \(messages)") }
        XCTAssertEqual(id, "v9")
    }

    func testCancelDropsTheStream() async throws {
        var called = false
        api.voice.transcribeAudio = { _, _, _ in called = true; return "x" }
        start()
        voice.receive(binary: VoiceWire.audioFrame(seq: 0, pcm: Data(count: VoiceWire.frameBytes)))
        voice.receive(text: VoiceClientMessage.cancel(id: "v1").json)
        end()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(called)
        XCTAssertTrue(out.isEmpty)
    }

    // MARK: S2

    func testAMissingFrameBecomesSilenceAndIsLogged() async throws {
        var received: Data?
        api.voice.transcribeAudio = { audio, _, _ in received = audio; return "gap" }
        let loud = Int16(1000)
        start()
        for seq in [0, 1, 4, 5] as [UInt32] {
            voice.receive(binary: VoiceWire.audioFrame(seq: seq, pcm: pcm(ArraySlice(repeating: loud, count: VoiceWire.frameSamples))))
        }
        end()
        await wait("the transcript") { transcript() != nil }
        let samples = WAV.samples(of: try XCTUnwrap(received))
        XCTAssertEqual(samples.count, 6 * VoiceWire.frameSamples, "frames 2 and 3 keep their place")
        XCTAssertTrue(samples[(2 * VoiceWire.frameSamples)..<(4 * VoiceWire.frameSamples)].allSatisfy { $0 == 0 })
        XCTAssertTrue(samples[0..<(2 * VoiceWire.frameSamples)].allSatisfy { $0 == loud })
        XCTAssertTrue(samples[(4 * VoiceWire.frameSamples)...].allSatisfy { $0 == loud })
        XCTAssertEqual(logged.count, 1)
        XCTAssertTrue(logged[0].contains("2 frames never arrived"), logged[0])
    }

    // MARK: S3

    func testAStreamPastFiveMinutesEndsWithAnError() async throws {
        var called = false
        api.voice.transcribeAudio = { _, _, _ in called = true; return "long" }
        start()
        let frame = pcm(ArraySlice(repeating: 5, count: VoiceWire.frameSamples))
        // Five minutes and one second.
        for seq in 0..<3_010 { voice.receive(binary: VoiceWire.audioFrame(seq: UInt32(seq), pcm: frame)) }
        end()
        try await Task.sleep(for: .milliseconds(50))
        let errors = messages.filter { if case .error = $0 { return true } else { return false } }
        XCTAssertEqual(errors.count, 1, "one voice.error, not one per extra frame")
        guard case .error(let id, _)? = errors.first else { return XCTFail() }
        XCTAssertEqual(id, "v1")
        // Pieces were already sent while the frames came in, before the stream passed the cap. Their text is thrown away.
        _ = called
        XCTAssertNil(transcript())
    }

    // MARK: Streaming

    /// 15 s of speech with a pause after about 4.5 s and 9.3 s, as 100 ms frames.
    private func fifteenSeconds() -> [Int16] {
        func tone(_ seconds: Double) -> [Int16] { (0..<Int(seconds * 16_000)).map { Int16(8_000 * sin(Double($0) * 0.3)) } }
        func quiet(_ seconds: Double) -> [Int16] { [Int16](repeating: 4, count: Int(seconds * 16_000)) }
        return tone(4.5) + quiet(0.3) + tone(4.5) + quiet(0.3) + tone(5.4)
    }

    private func feed(_ audio: [Int16], seqs: [UInt32]? = nil) {
        let frames = stride(from: 0, to: audio.count, by: VoiceWire.frameSamples).map { Array(audio[$0..<min($0 + VoiceWire.frameSamples, audio.count)]) }
        for (index, frame) in frames.enumerated() {
            voice.receive(binary: VoiceWire.audioFrame(seq: seqs?[index] ?? UInt32(index), pcm: pcm(frame[...])))
        }
    }

    func testFifteenSecondsOfFramesAreTranscribedBeforeTheEndAndTheTranscriptFollowsQuickly() async throws {
        let audio = fifteenSeconds()
        var sizes: [Int] = []
        var starts: [Int] = []
        // Name each piece by where it starts in the audio. Naming it by call order made the expected text depend on which
        // piece's request started first, and the requests do not start in piece order.
        api.voice.transcribeAudio = { wav, _, _ in
            let samples = WAV.samples(of: wav)
            sizes.append(samples.count)
            let head = Array(samples.prefix(32))
            let start = audio.indices.first { index in
                index + head.count <= audio.count && audio[index..<index + head.count].elementsEqual(head)
            } ?? -1
            starts.append(start)
            try await Task.sleep(for: .milliseconds(300))
            return "at\(start)"
        }
        start()
        feed(audio)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertGreaterThanOrEqual(sizes.count, 2, "pieces were sent while the phone was still talking")
        let began = ContinuousClock.now
        end()
        await wait("the transcript") { transcript() != nil }
        let took = ContinuousClock.now - began
        XCTAssertLessThan(took, .seconds(1), "voice.end to voice.transcript took \(took)")
        XCTAssertEqual(sizes.reduce(0, +), audio.count, "no sample is lost or sent twice")
        XCTAssertFalse(starts.contains(-1), "every piece is a slice of the audio")
        XCTAssertEqual(transcript()?.text, starts.sorted().map { "at\($0)" }.joined(separator: " "), "the pieces' texts follow the audio order")
    }

    func testFramesOutOfOrderGiveTheSameAudioAsInOrder() async throws {
        let audio = fifteenSeconds()
        var sizes: [Int] = []
        api.voice.transcribeAudio = { wav, _, _ in sizes.append(WAV.samples(of: wav).count); return "x" }
        start()
        let count = (audio.count + VoiceWire.frameSamples - 1) / VoiceWire.frameSamples
        var order = (0..<count).map { UInt32($0) }
        order.swapAt(10, 11)
        order.swapAt(60, 62)
        feed(audio, seqs: order)
        end()
        await wait("the transcript") { transcript() != nil }
        XCTAssertEqual(sizes.reduce(0, +), audio.count)
    }

    func testAServerThatRejectsPiecesGetsTheWholeClip() async throws {
        struct Rejected: Error {}
        let audio = fifteenSeconds()
        var sizes: [Int] = []
        api.voice.transcribeAudio = { wav, _, _ in
            let count = WAV.samples(of: wav).count
            sizes.append(count)
            if count < audio.count { throw Rejected() }
            return "whole"
        }
        start()
        feed(audio)
        end()
        await wait("the transcript") { transcript() != nil }
        XCTAssertEqual(transcript()?.text, "whole")
    }

    func testTheBufferTakesThreeThousandFramesAndRefusesTheNext() {
        var buffer = VoiceStreamBuffer()
        let frame = Data(count: VoiceWire.frameBytes)
        for seq in 0..<UInt32(VoiceWire.maxFrames) { XCTAssertEqual(buffer.add(seq: seq, pcm: frame), .stored) }
        XCTAssertEqual(buffer.add(seq: UInt32(VoiceWire.maxFrames), pcm: frame), .tooLong)
        XCTAssertEqual(buffer.add(seq: 0, pcm: frame), .duplicate)
        var fresh = VoiceStreamBuffer()
        XCTAssertEqual(fresh.add(seq: 0, pcm: Data([1])), .malformed)
        XCTAssertEqual(VoiceWire.maxFrames * VoiceWire.frameSamples, 300 * VoiceWire.sampleRate, "five minutes")
    }

    // MARK: S4

    /// A short first sentence, then two sentences that are too long to share a chunk.
    private let reply = "The build is done. The tests in the Mac suite all passed on the first run, which is not what the reviewer expected to see today. "
        + "The iPhone suite also passed after the new mic code went in, and the screenshots for the pull request are ready to look at."

    func testAReadAloudRequestIsSpokenToTheDeviceChunkByChunk() async throws {
        var synthesized: [String] = []
        api.voice.synthesize = { text in synthesized.append(text); return Data("wav-\(synthesized.count)".utf8) }
        XCTAssertEqual(SpeechText.chunks(of: reply).count, 3)
        let item = ChatItem(kind: .assistant(reply))
        session.items = [ChatItem(kind: .user("question")), item]
        voice.receive(text: VoiceClientMessage.ttsSpeak(item: item.id.uuidString).json)
        await wait("tts.end") { messages.contains { if case .ttsEnd = $0 { return true } else { return false } } }
        let chunks = messages.compactMap { message -> (String, Int, Bool)? in
            if case .ttsChunk(let reply, let index, let last) = message { return (reply, index, last) } else { return nil }
        }
        XCTAssertEqual(chunks.map(\.1), [0, 1, 2])
        XCTAssertEqual(chunks.map(\.2), [false, false, true])
        XCTAssertEqual(Set(chunks.map(\.0)).count, 1)
        // Each tts.chunk message is followed by its audio.
        var order: [String] = []
        for output in out {
            switch output {
            case .text(let text): if case .ttsChunk(_, let index, _)? = VoiceServerMessage.parse(text) { order.append("chunk\(index)") } else { order.append("end") }
            case .binary(let data): order.append("audio\(try XCTUnwrap(VoiceWire.parseTTSFrame(data)).index)")
            }
        }
        XCTAssertEqual(order, ["chunk0", "audio0", "chunk1", "audio1", "chunk2", "audio2", "end"])
        XCTAssertFalse(api.voice.status.speaking, "nothing played on this Mac")
    }

    func testRepliesAreSilentOutsideVoiceMode() async throws {
        api.voice.synthesize = { _ in Data([1]) }
        try finishTurn(reply)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(out.isEmpty)
    }

    func testATypedReplyStaysSilentEvenWhileTheDeviceIsInVoiceMode() async throws {
        api.voice.synthesize = { _ in Data([1]) }
        voice.receive(text: VoiceClientMessage.ttsEnable(true).json)
        try finishTurn(reply)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(out.isEmpty)
    }

    func testAnotherDevicesTurnIsNotSpoken() async throws {
        api.voice.synthesize = { _ in Data([1]) }
        voice.receive(text: VoiceClientMessage.ttsEnable(true).json)
        try finishTurn(reply, from: ChatOrigin.ios(device: "someone-else"))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(out.isEmpty)
    }

    func testStopAfterTheFirstChunkStartsNoFurtherSynthesis() async throws {
        var synthesized: [String] = []
        var gate: CheckedContinuation<Void, Never>?
        api.voice.synthesize = { text in
            synthesized.append(text)
            // The second chunk waits, so the stop arrives while it is being made.
            if synthesized.count == 2 { await withCheckedContinuation { gate = $0 } }
            return Data([1, 2, 3])
        }
        let item = ChatItem(kind: .assistant(reply))
        session.items = [ChatItem(kind: .user("question")), item]
        voice.receive(text: VoiceClientMessage.ttsSpeak(item: item.id.uuidString).json)
        await wait("the first chunk") { messages.contains { if case .ttsChunk(_, 0, _) = $0 { return true } else { return false } } }
        await wait("the second synthesis") { gate != nil }
        voice.receive(text: VoiceClientMessage.ttsStop.json)
        gate?.resume()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(synthesized.count, 2, "the third chunk was never started")
        XCTAssertEqual(messages.filter { if case .ttsChunk = $0 { return true } else { return false } }.count, 1)
        XCTAssertFalse(messages.contains { if case .ttsEnd = $0 { return true } else { return false } })
    }

    func testTheMacsQuietSettingDoesNotSilenceThePhone() async throws {
        api.voice.synthesize = { _ in Data([1]) }
        session.isQuiet = { true }
        var deliver: ((AgentEvent) -> Void)?
        session.turnRunner = { _, onEvent in deliver = onEvent }
        voice.receive(text: VoiceClientMessage.ttsEnable(true).json)
        await sayMessage("status?")
        await wait("the turn") { deliver != nil }
        deliver?(.assistant("One short reply."))
        deliver?(.finished(error: nil))
        await wait("tts.end") { ended() }
        XCTAssertFalse(chunks().isEmpty, "the phone got the audio while the Mac's speaker stayed quiet")
    }

    // MARK: Read aloud (tts.speak)

    private func chunks() -> [(reply: String, index: Int)] {
        messages.compactMap { if case .ttsChunk(let reply, let index, _) = $0 { return (reply, index) } else { return nil } }
    }

    private func errors() -> [String] {
        messages.compactMap { if case .error(_, let message) = $0 { return message } else { return nil } }
    }

    func testASpeakRequestReadsThatMessageOutsideVoiceMode() async throws {
        var synthesized: [String] = []
        api.voice.synthesize = { text in synthesized.append(text); return Data([1, 2]) }
        let item = ChatItem(kind: .assistant(reply))
        session.items = [ChatItem(kind: .user("question")), item]
        voice.receive(text: VoiceClientMessage.ttsSpeak(item: item.id.uuidString).json)
        await wait("tts.end") { messages.contains { if case .ttsEnd = $0 { return true } else { return false } } }
        XCTAssertEqual(chunks().map(\.index), [0, 1, 2])
        XCTAssertEqual(Set(chunks().map(\.reply)), [item.id.uuidString], "the reply id is the message id, so the phone can match its button")
        XCTAssertEqual(messages.last, .ttsEnd(reply: item.id.uuidString))
        XCTAssertEqual(synthesized.count, 3)
        XCTAssertFalse(api.voice.status.speaking, "nothing played on this Mac")
    }

    /// S2 on the server side, with no microphone and no speaker: an utterance (a fake audio frame) becomes a message in the primary chat, the
    /// turn runs with a fake agent, and the reply is read to the device through `tts.*`, chunk by chunk, for the desktop app to play.
    func testASpokenTurnGoesFromAnUtteranceToTheChatAndTheReplyIsReadThroughTTS() async throws {
        var prompts: [String] = []
        session.turnRunner = { turn, _ in prompts.append(turn.prompt) }
        api.voice.transcribeAudio = { _, _, _ in "how are the builds" }
        api.voice.synthesize = { _ in Data([1, 2]) }
        start(mode: .send)
        voice.receive(binary: VoiceWire.audioFrame(seq: 0, pcm: Data(count: VoiceWire.frameBytes)))
        end()
        await wait("the turn") { !prompts.isEmpty }
        XCTAssertTrue(prompts[0].contains("how are the builds"))
        // The fake agent answers. The desktop app then asks for that reply to be read.
        let answer = ChatItem(kind: .assistant(reply))
        session.items.append(answer)
        voice.receive(text: VoiceClientMessage.ttsSpeak(item: answer.id.uuidString).json)
        await wait("tts.end") { messages.contains { if case .ttsEnd = $0 { return true } else { return false } } }
        XCTAssertEqual(Set(chunks().map(\.reply)), [answer.id.uuidString])
        XCTAssertFalse(chunks().isEmpty)
        XCTAssertEqual(messages.last, .ttsEnd(reply: answer.id.uuidString))
    }

    func testASpeakRequestForAMessageThatIsNotAReplyIsRefused() async throws {
        api.voice.synthesize = { _ in Data([1]) }
        let user = ChatItem(kind: .user("question"))
        session.items = [user]
        voice.receive(text: VoiceClientMessage.ttsSpeak(item: user.id.uuidString).json)
        await wait("the error") { !errors().isEmpty }
        XCTAssertTrue(chunks().isEmpty)
        XCTAssertEqual(messages.last, .ttsEnd(reply: user.id.uuidString), "the phone's button resets")
    }

    func testASpeakRequestForAnUnknownOrMalformedIdIsRefused() async throws {
        api.voice.synthesize = { _ in Data([1]) }
        session.items = []
        let unknown = UUID().uuidString
        voice.receive(text: VoiceClientMessage.ttsSpeak(item: unknown).json)
        await wait("the error") { !errors().isEmpty }
        XCTAssertEqual(messages.last, .ttsEnd(reply: unknown))
        out = []
        voice.receive(text: VoiceClientMessage.ttsSpeak(item: "../../etc/passwd").json)
        await wait("the second error") { !errors().isEmpty }
        XCTAssertTrue(chunks().isEmpty)
    }

    func testStopCancelsAReadRequest() async throws {
        var synthesized = 0
        var gate: CheckedContinuation<Void, Never>?
        api.voice.synthesize = { _ in
            synthesized += 1
            if synthesized == 2 { await withCheckedContinuation { gate = $0 } }
            return Data([1])
        }
        let item = ChatItem(kind: .assistant(reply))
        session.items = [item]
        voice.receive(text: VoiceClientMessage.ttsSpeak(item: item.id.uuidString).json)
        await wait("the second synthesis") { gate != nil }
        voice.receive(text: VoiceClientMessage.ttsStop.json)
        gate?.resume()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(synthesized, 2)
        XCTAssertFalse(messages.contains { if case .ttsEnd = $0 { return true } else { return false } })
    }

    // MARK: Spoken reply

    private func sayMessage(_ text: String, id: String = "v1") async {
        api.voice.transcribeAudio = { _, _, _ in text }
        start(id, mode: .send)
        voice.receive(binary: VoiceWire.audioFrame(seq: 0, pcm: Data(count: VoiceWire.frameBytes)))
        end(id)
        await wait("the transcript") { transcript() != nil }
    }

    private func ended() -> Bool { messages.contains { if case .ttsEnd = $0 { return true } else { return false } } }

    func testASpokenMessageIsReadToThePhoneSentenceBySentenceAsItStreams() async throws {
        var prompts: [String] = []
        var deliver: ((AgentEvent) -> Void)?
        session.turnRunner = { turn, onEvent in prompts.append(turn.prompt); deliver = onEvent }
        var synthesized: [String] = []
        api.voice.synthesize = { text in synthesized.append(text); return Data([1]) }
        voice.receive(text: VoiceClientMessage.ttsEnable(true).json)
        await sayMessage("fix the build")
        await wait("the turn") { deliver != nil }
        XCTAssertTrue(prompts[0].contains(ReplySpeech.note))
        deliver?(.assistant("The build is fixed. I changed"))
        await wait("the first sentence") { !chunks().isEmpty }
        XCTAssertEqual(synthesized, ["The build is fixed."])
        XCTAssertFalse(ended(), "the turn goes on")
        deliver?(.toolStarted(id: "t", summary: "Run tests"))
        await wait("the second sentence") { chunks().count == 2 }
        deliver?(.toolFinished(id: "t", ok: true))
        deliver?(.assistant("All tests pass."))
        deliver?(.finished(error: nil))
        await wait("tts.end") { ended() }
        XCTAssertEqual(synthesized, ["The build is fixed.", "I changed", "All tests pass."])
        let indexes = messages.compactMap { message -> Int? in if case .ttsChunk(_, let index, _) = message { return index } else { return nil } }
        XCTAssertEqual(indexes, [0, 1, 2], "the chunks of one turn count up in order")
        let replies = Set(messages.compactMap { message -> String? in
            switch message {
            case .ttsChunk(let reply, _, _), .ttsEnd(let reply): return reply
            default: return nil
            }
        })
        XCTAssertEqual(replies.count, 1, "one reply id for the whole turn")
        XCTAssertEqual(messages.filter { if case .ttsEnd = $0 { return true } else { return false } }.count, 1)
        XCTAssertTrue(session.items.contains { if case .assistant(let text) = $0.kind { return text.contains("All tests pass.") } else { return false } })
    }

    /// Sync step 4 stamps a phone's chat messages with its name. A spoken message sent through the chat route with that stamp is still
    /// this device's turn, so its reply reaches the voice socket.
    func testASpokenMessageStampedWithTheSenderIsStillReadToThePhone() async throws {
        var deliver: ((AgentEvent) -> Void)?
        session.turnRunner = { _, onEvent in deliver = onEvent }
        api.voice.synthesize = { _ in Data([1]) }
        voice.receive(text: VoiceClientMessage.ttsEnable(true).json)
        let chat = RemoteChat(api: api, device: device, uploads: RemoteUploads(), sender: ChatSender(device: device, kind: ChatSender.phone, name: "Ana's iPhone"))
        _ = try await chat.send(["text": "fix the build", "spoken": true])
        await wait("the turn") { deliver != nil }
        XCTAssertEqual(session.items.last { if case .user = $0.kind { true } else { false } }?.sender?.name, "Ana's iPhone")
        deliver?(.assistant("The build is fixed."))
        deliver?(.finished(error: nil))
        await wait("tts.end") { ended() }
        XCTAssertFalse(chunks().isEmpty)
    }

    func testAMidTurnLineIsWrittenBeforeTheToolsFinishAndTheReplyFollowsInOrder() async throws {
        var deliver: ((AgentEvent) -> Void)?
        session.turnRunner = { _, onEvent in deliver = onEvent }
        api.voice.synthesize = { _ in Data([1]) }
        voice.receive(text: VoiceClientMessage.ttsEnable(true).json)
        await sayMessage("fix the build")
        await wait("the turn") { deliver != nil }
        deliver?(.assistant("Got it, I will check. "))
        deliver?(.toolStarted(id: "t", summary: "Run tests"))
        await wait("the mid-turn line") { chunks().count == 1 }
        XCTAssertFalse(ended(), "written while the tool still runs, and the phone is not told to listen")
        deliver?(.toolFinished(id: "t", ok: true))
        deliver?(.assistant("First sentence. Second sentence. Third sentence."))
        deliver?(.finished(error: nil))
        await wait("tts.end") { ended() }
        XCTAssertEqual(chunks().map(\.index), [0, 1, 2, 3], "one index sequence, in order")
        XCTAssertEqual(Set(chunks().map(\.reply)).count, 1)
        guard case .ttsEnd? = messages.last else { return XCTFail("tts.end must come last, once") }
    }

    func testStopOnThePhoneDropsTheRestOfTheTurnsSentences() async throws {
        var deliver: ((AgentEvent) -> Void)?
        session.turnRunner = { _, onEvent in deliver = onEvent }
        var synthesized: [String] = []
        api.voice.synthesize = { text in synthesized.append(text); return Data([1]) }
        voice.receive(text: VoiceClientMessage.ttsEnable(true).json)
        await sayMessage("fix the build")
        await wait("the turn") { deliver != nil }
        deliver?(.assistant("Looking now. "))
        deliver?(.toolStarted(id: "t", summary: "Run tests"))
        await wait("the first line") { chunks().count == 1 }
        voice.receive(text: VoiceClientMessage.ttsStop.json)
        deliver?(.toolFinished(id: "t", ok: true))
        deliver?(.assistant("First sentence. Second sentence."))
        deliver?(.finished(error: nil))
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(synthesized, ["Looking now."], "nothing after the stop is synthesized")
        XCTAssertEqual(chunks().count, 1)
        XCTAssertFalse(ended(), "the phone already listens again")
    }

    func testATypedMessageFromThePhoneHasNoBriefPromptAndNothingIsRead() async throws {
        var prompts: [String] = []
        session.turnRunner = { turn, _ in prompts.append(turn.prompt) }
        _ = try await api.chat.send(SendChatRequest(text: "typed message", origin: ChatOrigin.ios(device: device)))
        await wait("the turn") { !prompts.isEmpty }
        XCTAssertFalse(prompts[0].contains(ReplySpeech.note))
        var synthesized: [String] = []
        api.voice.synthesize = { text in synthesized.append(text); return Data([1]) }
        voice.receive(text: VoiceClientMessage.ttsEnable(true).json)
        try finishTurn(reply)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(synthesized.isEmpty)
        XCTAssertTrue(out.isEmpty)
    }

    func testADictationSentOutsideVoiceModeIsNotSpoken() async throws {
        var prompts: [String] = []
        var deliver: ((AgentEvent) -> Void)?
        session.turnRunner = { turn, onEvent in prompts.append(turn.prompt); deliver = onEvent }
        var synthesized: [String] = []
        api.voice.synthesize = { text in synthesized.append(text); return Data([1]) }
        voice.receive(text: VoiceClientMessage.ttsEnable(false).json)
        await sayMessage("dictated and sent at once")
        await wait("the turn") { deliver != nil }
        XCTAssertFalse(prompts[0].contains(ReplySpeech.note))
        deliver?(.assistant("Done.\n\nMore detail follows here."))
        deliver?(.finished(error: nil))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(synthesized.isEmpty)
        XCTAssertFalse(ended())
    }

    func testLeavingVoiceModeStopsTheReplyThatIsBeingMade() async throws {
        var gate: CheckedContinuation<Void, Never>?
        api.voice.synthesize = { _ in await withCheckedContinuation { gate = $0 }; return Data([1]) }
        let item = ChatItem(kind: .assistant(reply))
        session.items = [item]
        voice.receive(text: VoiceClientMessage.ttsSpeak(item: item.id.uuidString).json)
        await wait("the synthesis") { gate != nil }
        voice.receive(text: VoiceClientMessage.ttsEnable(false).json)
        gate?.resume()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(chunks().isEmpty)
    }

    func testAMessageOutsideVoiceModeAddsNoBriefPrompt() async throws {
        var prompts: [String] = []
        session.turnRunner = { turn, _ in prompts.append(turn.prompt) }
        await sayMessage("hello")
        await wait("the turn") { !prompts.isEmpty }
        XCTAssertFalse(prompts[0].contains(ReplySpeech.note))
    }

    func testAFailedSpokenTurnEndsTheSpeechSoThePhoneListensAgain() async throws {
        var deliver: ((AgentEvent) -> Void)?
        session.turnRunner = { _, onEvent in deliver = onEvent }
        voice.receive(text: VoiceClientMessage.ttsEnable(true).json)
        await sayMessage("do it")
        await wait("the turn") { deliver != nil }
        deliver?(.finished(error: "the agent crashed"))
        await wait("tts.end") { ended() }
        XCTAssertFalse(messages.contains { if case .ttsChunk = $0 { return true } else { return false } })
    }

    func testAReplyWithNoTextEndsTheSpeechToo() async throws {
        var deliver: ((AgentEvent) -> Void)?
        session.turnRunner = { _, onEvent in deliver = onEvent }
        voice.receive(text: VoiceClientMessage.ttsEnable(true).json)
        await sayMessage("do it")
        await wait("the turn") { deliver != nil }
        deliver?(.finished(error: nil))
        await wait("tts.end") { ended() }
    }

    /// Ends a turn the way the chat does, through the listeners `ChatAPI` keeps.
    private func finishTurn(_ answer: String, from origin: ChatOrigin? = nil) throws {
        let sender = origin ?? ChatOrigin.ios(device: device)
        session.onTurn?(sender, .finished(answer))
    }
}
