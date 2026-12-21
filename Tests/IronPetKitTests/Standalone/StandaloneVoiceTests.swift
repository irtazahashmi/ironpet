import XCTest
@testable import IronPetKit

/// A fixed answer for what the microphone heard, and a record of the audio it was given.
final class StubTranscriber: SpeechTranscribing, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var received: [[Float]] = []
    let text: String
    init(_ text: String) { self.text = text }

    func transcribe(samples: [Float]) async throws -> [TimedSegment] {
        lock.withLock { received.append(samples) }
        return [TimedSegment(start: 0, end: Double(samples.count) / 16_000, text: text)]
    }
}

struct FailingTranscriber: SpeechTranscribing {
    func transcribe(samples: [Float]) async throws -> [TimedSegment] { throw OnDeviceSpeechError.notSetUp }
}

struct StubSynthesizer: SpeechSynthesizing {
    var wav: Data
    func synthesize(_ text: String) async throws -> Data { wav }
}

/// Counts every request that goes through `URLSession.shared`, which is where a stray download would go.
final class CountingProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var count = 0
    override class func canInit(with request: URLRequest) -> Bool { count += 1; return false }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

enum AudioFixture {
    /// Two seconds of a 220 Hz tone, then two of 330 Hz, as 16 kHz 16-bit PCM. Two "speakers" that differ in what the models see.
    static func pcm(seconds: Double = 4) -> Data {
        var samples: [Int16] = []
        for index in 0..<Int(seconds * 16_000) {
            let hz = index < Int(seconds * 8_000) ? 220.0 : 330.0
            samples.append(Int16(sin(Double(index) * 2 * .pi * hz / 16_000) * 8_000))
        }
        return samples.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    static func wav(seconds: Double = 4) -> Data { MeetingRecordingFormat.wav(pcm: pcm(seconds: seconds)) }
}

/// Reads what the channel says until `done` is true for a message.
private func collect(_ channel: LocalVoiceChannel, until done: @escaping (VoiceInbound) -> Bool) async throws -> [VoiceInbound] {
    var seen: [VoiceInbound] = []
    for try await item in channel.incoming() {
        seen.append(item)
        if done(item) { break }
    }
    return seen
}

private func isEnd(_ item: VoiceInbound) -> Bool {
    if case .text(let text) = item, case .ttsEnd? = VoiceServerMessage.parse(text) { return true }
    return false
}

private func isTranscript(_ item: VoiceInbound) -> Bool {
    if case .text(let text) = item, case .transcript? = VoiceServerMessage.parse(text) { return true }
    return false
}

private func speak(_ pcm: Data, id: String, mode: VoiceMode, on channel: LocalVoiceChannel, ttsOn: Bool) async throws {
    try await channel.send(text: VoiceClientMessage.ttsEnable(ttsOn).json)
    try await channel.send(text: VoiceClientMessage.start(id: id, mode: mode).json)
    var framer = VoiceFramer()
    for frame in framer.append(pcm) { try await channel.send(binary: frame) }
    if let last = framer.flush() { try await channel.send(binary: last) }
    try await channel.send(text: VoiceClientMessage.end(id: id).json)
}

/// S6, S9 and the voice settings: speech to text on the phone, the text to the agent, the reply spoken.
final class StandaloneVoiceTests: XCTestCase {
    func testSpeakingToTheAgentTranscribesSendsTheTextAndSpeaksTheReply() async throws {
        let transcriber = StubTranscriber("what is on my calendar")
        let said = LockedBox<[String]>([])
        let reply = AudioFixture.wav(seconds: 1)
        let channel = LocalVoiceChannel(transcriber: transcriber, synthesizer: StubSynthesizer(wav: reply),
                                        respond: { text in said.mutate { $0.append(text) }; return "Nothing today." })
        let events = Task { try await collect(channel, until: isEnd) }
        try await speak(AudioFixture.pcm(), id: "a1", mode: .send, on: channel, ttsOn: true)
        let seen = try await events.value

        XCTAssertEqual(transcriber.received.count, 1)
        XCTAssertEqual(transcriber.received[0].count, 64_000, "the four seconds of the fixture reach the model")
        XCTAssertGreaterThan(transcriber.received[0].map(abs).max() ?? 0, 0.1, "the samples are the audio, not silence")
        XCTAssertEqual(said.value, ["what is on my calendar"], "the transcript goes to the agent")
        guard case .text(let first) = seen[0] else { return XCTFail("the first message is the transcript") }
        XCTAssertEqual(VoiceServerMessage.parse(first), .transcript(id: "a1", text: "what is on my calendar"))
        let audio = seen.compactMap { item -> Data? in if case .binary(let data) = item { return VoiceWire.parseTTSFrame(data)?.wav }; return nil }
        XCTAssertEqual(audio, [reply], "the spoken reply is the synthesizer's audio")
        XCTAssertTrue(seen.contains { if case .text(let t) = $0, case .ttsChunk? = VoiceServerMessage.parse(t) { return true }; return false })
    }

    func testTheReplyIsNotSpokenWhenSpokenRepliesAreOff() async throws {
        let channel = LocalVoiceChannel(transcriber: StubTranscriber("hi"), synthesizer: StubSynthesizer(wav: AudioFixture.wav(seconds: 1)),
                                        spokenReplies: { false }, respond: { _ in "Hello." })
        let events = Task { try await collect(channel, until: isEnd) }
        try await speak(AudioFixture.pcm(seconds: 1), id: "b", mode: .send, on: channel, ttsOn: true)
        let seen = try await events.value
        XCTAssertFalse(seen.contains { if case .binary = $0 { return true }; return false }, "no audio is made")
    }

    func testDictationOnlyReturnsTheTextAndNeverCallsTheAgent() async throws {
        let called = LockedBox(false)
        let channel = LocalVoiceChannel(transcriber: StubTranscriber("buy milk"), synthesizer: nil, respond: { _ in called.mutate { $0 = true }; return "" })
        let events = Task { try await collect(channel, until: isTranscript) }
        try await speak(AudioFixture.pcm(seconds: 1), id: "c", mode: .draft, on: channel, ttsOn: false)
        let seen = try await events.value
        guard case .text(let text) = seen.last else { return XCTFail("a transcript arrives") }
        XCTAssertEqual(VoiceServerMessage.parse(text), .transcript(id: "c", text: "buy milk"))
        XCTAssertFalse(called.value)
    }

    /// #886: the final text of the phone's voice channel goes through the cleanup, unless the setting is off.
    func testDictationTextLosesFillersUnlessTheSettingIsOff() async throws {
        for (removing, expected) in [(true, "So I think we should go"), (false, "Um, so I think uh we should go")] {
            let channel = LocalVoiceChannel(transcriber: StubTranscriber("Um, so I think uh we should go"), synthesizer: nil,
                                            removeFillerWords: { removing }, respond: { _ in "" })
            let events = Task { try await collect(channel, until: isTranscript) }
            try await speak(AudioFixture.pcm(seconds: 1), id: "f", mode: .draft, on: channel, ttsOn: false)
            let seen = try await events.value
            guard case .text(let text) = seen.last else { return XCTFail("a transcript arrives") }
            XCTAssertEqual(VoiceServerMessage.parse(text), .transcript(id: "f", text: expected))
        }
    }

    /// #1143 S6: text the engine invents over silence is not sent to the agent, and filler removal still keeps the raw text.
    func testAVoiceMessageOverSilenceComesBackEmptyAndSendsNothingToTheAgent() async throws {
        actor Asked { var texts: [String] = []; func add(_ text: String) { texts.append(text) } }
        let asked = Asked()
        let channel = LocalVoiceChannel(transcriber: StubTranscriber("Gracias por ver el video."), synthesizer: nil,
                                        removeFillerWords: { true }, respond: { await asked.add($0); return "" })
        let events = Task { try await collect(channel, until: isTranscript) }
        try await speak(Data(count: 2 * 16_000 * 2), id: "s", mode: .send, on: channel, ttsOn: false)
        let seen = try await events.value
        guard case .text(let text) = seen.last else { return XCTFail("a transcript arrives") }
        XCTAssertEqual(VoiceServerMessage.parse(text), .transcript(id: "s", text: ""))
        let texts = await asked.texts
        XCTAssertEqual(texts, [])
    }

    /// #928 (S4): text that is only fillers is kept as spoken, so the dictation is not silently empty.
    func testDictationOfOnlyFillersKeepsTheRawText() async throws {
        let channel = LocalVoiceChannel(transcriber: StubTranscriber("Uh, hmm."), synthesizer: nil,
                                        removeFillerWords: { true }, respond: { _ in "" })
        let events = Task { try await collect(channel, until: isTranscript) }
        try await speak(AudioFixture.pcm(seconds: 1), id: "g", mode: .draft, on: channel, ttsOn: false)
        let seen = try await events.value
        guard case .text(let text) = seen.last else { return XCTFail("a transcript arrives") }
        XCTAssertEqual(VoiceServerMessage.parse(text), .transcript(id: "g", text: "Uh, hmm."))
    }

    /// #928 (S2): a model that is missing or fails to load ends the dictation with an error, not an empty transcript.
    func testDictationWithAModelThatCannotLoadSendsAnError() async throws {
        let channel = LocalVoiceChannel(transcriber: FailingTranscriber(), synthesizer: nil, respond: { _ in "" })
        let events = Task { try await collect(channel, until: { item in
            if case .text(let text) = item, case .error? = VoiceServerMessage.parse(text) { return true }
            return false
        }) }
        try await speak(AudioFixture.pcm(seconds: 1), id: "h", mode: .draft, on: channel, ttsOn: false)
        let seen = try await events.value
        guard case .text(let text) = seen.last, case .error(let id, let message)? = VoiceServerMessage.parse(text) else { return XCTFail("an error arrives") }
        XCTAssertEqual(id, "h")
        XCTAssertEqual(message, OnDeviceSpeechError.notSetUp.errorDescription)
    }

    /// S9: with the model on the phone and the network off, dictation makes a transcript and no request.
    func testDictationWithADownloadedModelMakesNoNetworkRequest() async throws {
        URLProtocol.registerClass(CountingProtocol.self)
        defer { URLProtocol.unregisterClass(CountingProtocol.self) }
        CountingProtocol.count = 0
        let models = FixtureSpeechModels(present: [.parakeetUltra])
        XCTAssertTrue(models.isDownloaded(.parakeetUltra))
        let channel = LocalVoiceChannel(transcriber: StubTranscriber("remind me at five"), synthesizer: nil, respond: { _ in "" })
        let events = Task { try await collect(channel, until: isTranscript) }
        try await speak(AudioFixture.pcm(seconds: 2), id: "e", mode: .draft, on: channel, ttsOn: false)
        let seen = try await events.value
        guard case .text(let text) = seen.last, case .transcript(_, let transcript)? = VoiceServerMessage.parse(text) else { return XCTFail("a transcript arrives") }
        XCTAssertEqual(transcript, "remind me at five")
        XCTAssertEqual(CountingProtocol.count, 0, "dictation sends nothing over the network")
    }

    #if canImport(FluidAudio)
    /// The real transcriber with no model on disk says it is not set up. It does not fetch the model.
    func testTheRealTranscriberWithoutAModelFailsWithoutTheNetwork() async throws {
        URLProtocol.registerClass(CountingProtocol.self)
        defer { URLProtocol.unregisterClass(CountingProtocol.self) }
        CountingProtocol.count = 0
        guard !FluidSpeechModelProvider().isDownloaded(.parakeetUltra) else { throw XCTSkip("The model is on this machine.") }
        do {
            _ = try await ParakeetTranscriber().transcribe(samples: [Float](repeating: 0, count: 16_000))
            XCTFail("a missing model must throw")
        } catch let error as OnDeviceSpeechError {
            XCTAssertEqual(error, .notSetUp)
        }
        XCTAssertEqual(CountingProtocol.count, 0)
    }
    #endif

    func testTheSpeakerButtonReadsAChatMessageAloud() async throws {
        let reply = AudioFixture.wav(seconds: 1)
        let channel = LocalVoiceChannel(transcriber: StubTranscriber(""), synthesizer: StubSynthesizer(wav: reply), respond: { _ in "" },
                                        messageText: { $0 == "m1" ? "Read me." : nil })
        let events = Task { try await collect(channel, until: isEnd) }
        try await channel.send(text: VoiceClientMessage.ttsSpeak(item: "m1").json)
        let seen = try await events.value
        XCTAssertTrue(seen.contains { if case .binary(let data) = $0 { return VoiceWire.parseTTSFrame(data)?.wav == reply }; return false })
    }
}

final class SpeechModelSettingsTests: XCTestCase {
    func testTheVoiceSettingsPersist() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "voice-settings-\(UUID().uuidString)"))
        let store = PhoneVoiceSettingsStore(defaults: defaults)
        XCTAssertEqual(store.settings, PhoneVoiceSettings(), "the defaults are Parakeet Ultra, spoken replies on, automatic language")
        var changed = store.settings
        changed.spokenReplies = false
        changed.keepVoiceReady = .off
        store.settings = changed
        XCTAssertEqual(PhoneVoiceSettingsStore(defaults: defaults).settings, changed, "a new store reads what the old one saved")
    }

    func testTheCatalogOffersOneModelForEachKind() {
        XCTAssertEqual(SpeechModelCatalog.models(of: .speakers).map(\.id), [.speakerLabels])
        XCTAssertEqual(SpeechModelCatalog.models(of: .transcription).map(\.id), [.parakeetUltra, .whisperTurbo, .whisperLargeV3])
        XCTAssertEqual(SpeechModelCatalog.models(of: .speech).map(\.id), [.kokoro, .supertonic3])
    }

    func testTheFixtureProviderReportsProgressAndMarksTheModelPresent() async throws {
        let models = FixtureSpeechModels(steps: 4, delay: .milliseconds(1))
        let seen = LockedBox<[Double]>([])
        XCTAssertFalse(models.isDownloaded(.kokoro))
        try await models.download(.kokoro) { fraction in seen.mutate { $0.append(fraction) } }
        XCTAssertEqual(seen.value, [0, 0.25, 0.5, 0.75, 1])
        XCTAssertTrue(models.isDownloaded(.kokoro))
        try models.remove(.kokoro)
        XCTAssertFalse(models.isDownloaded(.kokoro))
    }
}
