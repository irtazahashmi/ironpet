import XCTest
@testable import IronPetCore

/// The desktop agent's own speech-to-text choice (S26 to S34).
final class DesktopSTTTests: XCTestCase {
    private func tone(_ seconds: Double, level: Float = 0.3) -> [Float] {
        (0..<Int(seconds * 16_000)).map { Float(sin(Double($0) * 0.2)) * level }
    }
    private func quiet(_ seconds: Double) -> [Float] { [Float](repeating: 0, count: Int(seconds * 16_000)) }

    func testTheDefaultIsOnThisMacAndExistingUsersSeeNoChange() throws {
        XCTAssertEqual(DesktopSTT.engine(for: Config.DesktopControl()), .device)
        let old = try JSONDecoder().decode(Config.DesktopControl.self, from: Data(#"{"enabled":true,"actWhileTalking":true}"#.utf8))
        XCTAssertNil(old.speech, "nothing stored means as before")
        XCTAssertEqual(DesktopSTT.engine(for: old), .device)
        XCTAssertTrue(DesktopSTT.actWhileTalking(.device).available)
    }

    func testTheChoiceIsStoredAlongsideAndNotInVoice() throws {
        var control = Config.DesktopControl()
        control.speech = DesktopSpeechChoice(provider: .server, baseUrl: " https://stt.example.com/v1 ", model: "whisper-1")
        let data = try JSONEncoder().encode(control)
        let back = try JSONDecoder().decode(Config.DesktopControl.self, from: data)
        XCTAssertEqual(DesktopSTT.engine(for: back), .server(baseURL: "https://stt.example.com/v1", model: "whisper-1"))
        var config = Config()
        let voiceBefore = config.voice
        config.desktopControl = control
        XCTAssertEqual(config.voice, voiceBefore, "choosing the desktop agent's engine never changes voice")
    }

    func testActWhileTalkingIsUnavailableWithAServerAndSaysWhy() {
        let engine = DesktopSTT.Engine.server(baseURL: "https://stt.example.com", model: "m")
        let status = DesktopSTT.actWhileTalking(engine)
        XCTAssertFalse(status.available)
        XCTAssertNotNil(status.reason)
        XCTAssertFalse(status.reason?.contains("\n") ?? true, "one line")
    }

    func testTheSectionSaysSpeechLeavesTheMacWithAServer() {
        XCTAssertTrue(DesktopSTT.privacyNote(.server(baseURL: "https://stt.example.com", model: "")).contains("sent to the server at https://stt.example.com"))
        XCTAssertTrue(DesktopSTT.privacyNote(.device).contains("never sent"))
    }

    func testProblemsAreSaidPlainly() {
        XCTAssertNil(DesktopSTT.problem(.device, parakeet: .ready))
        XCTAssertTrue(DesktopSTT.problem(.device, parakeet: .missing)?.contains("slower recorder") ?? false, "S32: says what it does instead")
        XCTAssertEqual(DesktopSTT.problem(.device, parakeet: .preparing), "Preparing\u{2026}", "S33")
        XCTAssertTrue(DesktopSTT.problem(.server(baseURL: "", model: ""), parakeet: .ready)?.contains("address") ?? false)
        XCTAssertTrue(DesktopSTT.problem(.server(baseURL: "not a url", model: ""), parakeet: .ready)?.contains("needs http:// or https://") ?? false)
        XCTAssertTrue(DesktopSTT.problem(.server(baseURL: "https://x.example", model: ""), parakeet: .ready, hasKeyIfRequired: false)?.contains("API key") ?? false)
        XCTAssertNil(DesktopSTT.problem(.server(baseURL: "https://x.example", model: ""), parakeet: .missing), "the server needs no Parakeet")
    }

    // MARK: The server transcriber

    func testASentenceIsSentOnceWhenItEndsAndNotWhileItRuns() async throws {
        let counter = Counter()
        let transcriber = DesktopServerTranscriber(send: { _ in counter.add(); return "open Calendar" }, onError: { _ in })
        let got1 = try await transcriber.transcribe(tone(1.0))
        XCTAssertEqual(got1, "", "still talking: nothing is sent")
        XCTAssertEqual(counter.value, 0)
        let ended = tone(1.0) + quiet(0.8)
        let got2 = try await transcriber.transcribe(ended)
        XCTAssertEqual(got2, "open Calendar")
        let got3 = try await transcriber.transcribe(ended + quiet(0.2))
        XCTAssertEqual(got3, "open Calendar")
        XCTAssertEqual(counter.value, 1, "each finished sentence is sent once")
    }

    func testSilenceAndBackgroundNoiseAreNeverUploaded() async throws {
        let counter = Counter()
        let transcriber = DesktopServerTranscriber(send: { _ in counter.add(); return "x" }, onError: { _ in })
        _ = try await transcriber.transcribe(quiet(3))
        _ = try await transcriber.transcribe(tone(0.3, level: 0.005) + quiet(1))
        _ = try await transcriber.transcribe(tone(0.1) + quiet(1))
        XCTAssertEqual(counter.value, 0)
    }

    func testAPauseInsideASentenceSendsTheWholeSentenceAgain() async throws {
        let counter = Counter()
        let transcriber = DesktopServerTranscriber(send: { samples in counter.add(); return samples.count > 40_000 ? "open Calendar and Mail" : "open Calendar" }, onError: { _ in })
        let first = tone(1.0) + quiet(0.8)
        let got4 = try await transcriber.transcribe(first)
        XCTAssertEqual(got4, "open Calendar")
        let second = first + tone(1.0) + quiet(0.8)
        let got5 = try await transcriber.transcribe(second)
        XCTAssertEqual(got5, "open Calendar and Mail")
        XCTAssertEqual(counter.value, 2)
    }

    func testAFailedRequestIsReportedAndThereIsNoFallback() async throws {
        struct Down: Error, LocalizedError { var errorDescription: String? { "connection refused" } }
        let errors = Errors()
        let transcriber = DesktopServerTranscriber(send: { _ in throw Down() }, onError: { errors.add($0) })
        let text = try await transcriber.transcribe(tone(1.0) + quiet(0.8))
        XCTAssertEqual(text, "")
        XCTAssertEqual(errors.list.count, 1)
        XCTAssertTrue(errors.list[0].contains("connection refused"))
        XCTAssertTrue(errors.list[0].contains("Settings, Desktop agent"))
    }

    func testANewSentenceStartsFreshAfterTheBufferResets() async throws {
        let counter = Counter()
        let transcriber = DesktopServerTranscriber(send: { _ in counter.add(); return "word \(counter.value)" }, onError: { _ in })
        let got6 = try await transcriber.transcribe(tone(1.0) + quiet(0.8))
        XCTAssertEqual(got6, "word 1")
        let got7 = try await transcriber.transcribe(tone(0.6) + quiet(0.8))
        XCTAssertEqual(got7, "word 2", "a shorter buffer is a new sentence")
    }

    func testTheKeyComesFromTheVoiceKeyInOnePlace() {
        XCTAssertNil(DesktopSpeechKey.load(picked: nil, voiceKey: .unsupported))
        XCTAssertFalse(DesktopSpeechKey.isSet(picked: nil, voiceKey: .unsupported))
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

private final class Errors: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ text: String) { lock.lock(); items.append(text); lock.unlock() }
    var list: [String] { lock.lock(); defer { lock.unlock() }; return items }
}
