import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import IronPetKit
import XCTest
@testable import IronPetCore
@testable import IronPetHostKit

/// A helper that answers from a script, so no `ironpet-speech` program runs.
final class FakeSpeechHelper: SpeechHelperTransport, @unchecked Sendable {
    typealias Handler = @Sendable (String, [String: Any]) throws -> [String: Any]
    private let lock = NSLock()
    private var log: [(op: String, fields: [String: Any])] = []
    private let handler: Handler

    init(_ handler: @escaping Handler) { self.handler = handler }

    var requests: [(op: String, fields: [String: Any])] { lock.lock(); defer { lock.unlock() }; return log }
    func count(_ op: String) -> Int { requests.filter { $0.op == op }.count }

    func request(_ op: String, _ fields: [String: Any], progress: (@Sendable ([String: Any]) -> Void)?) async throws -> [String: Any] {
        lock.lock(); log.append((op, fields)); lock.unlock()
        if op == "download" { progress?(["bytes": 50, "total": 100, "file": "a"]) }
        return try handler(op, fields)
    }

    func shutdown() {}

    /// A 16-bit mono WAV of `seconds` of silence at 44.1 kHz, what Supertonic writes.
    static func silence(_ seconds: Double = 0.1) -> Data { WAV.encode([Int16](repeating: 0, count: Int(44_100 * seconds)), sampleRate: 44_100) }
}

final class HelperSpeechEngineTests: XCTestCase {
    private let temp = FileManager.default.temporaryDirectory

    func testTranscribeWritesAWavAndMapsTheSegments() async throws {
        let seen = SeenWav()
        let helper = FakeSpeechHelper { op, fields in
            XCTAssertEqual(op, "transcribe")
            let path = try XCTUnwrap(fields["wav"] as? String)
            seen.set(try Data(contentsOf: URL(fileURLWithPath: path)))
            XCTAssertEqual(fields["model"] as? String, "whisper-small")
            return ["language": "de", "segments": [
                ["start": 0.0, "end": 1.5, "text": " Guten Tag. ", "no_speech_prob": 0.01, "avg_logprob": -0.2],
                ["start": 1.5, "end": 2.0, "text": "  ", "no_speech_prob": 0.9, "avg_logprob": -2.0],
            ]]
        }
        let engine = HelperSpeechEngine(helper: helper, temporaryFolder: temp)
        let segments = try await engine.transcribe(samples: [Float](repeating: 0.1, count: 16_000), model: .whisperSmall)
        XCTAssertEqual(segments.count, 1, "an empty segment goes")
        XCTAssertEqual(segments[0].text, "Guten Tag.")
        XCTAssertEqual(segments[0].reportedLanguage, .german)
        XCTAssertEqual(segments[0].noSpeechProb, 0.01)
        XCTAssertEqual(WAV.samples(of: try XCTUnwrap(seen.value)).count, 16_000)
    }

    func testSerbianInCyrillicBecomesLatin() async throws {
        let helper = FakeSpeechHelper { _, _ in ["language": "sr", "segments": [["start": 0.0, "end": 2.0, "text": "Добар дан", "no_speech_prob": 0.0, "avg_logprob": -0.1]]] }
        let engine = HelperSpeechEngine(helper: helper, temporaryFolder: temp)
        let segments = try await engine.transcribe(samples: [Float](repeating: 0, count: 16_000), model: .whisperTurbo)
        XCTAssertEqual(segments.first?.text, "Dobar dan")
        XCTAssertEqual(segments.first?.reportedLanguage, .serbian)
    }

    func testTheMacsModelsUseTheWhisperThatIsDownloaded() async {
        let onlyLarge = FakeSpeechHelper { _, _ in ["models": [["id": "whisper-small", "state": "notDownloaded"], ["id": "whisper-turbo", "state": "ready"]]] }
        let name = await HelperSpeechEngine.resolve(.parakeetUltra, helper: onlyLarge)
        XCTAssertEqual(name, "whisper-turbo")
        let both = FakeSpeechHelper { _, _ in ["models": [["id": "whisper-small", "state": "ready"], ["id": "whisper-turbo", "state": "ready"]]] }
        let small = await HelperSpeechEngine.resolve(.parakeetUltra, helper: both)
        XCTAssertEqual(small, "whisper-small")
        let named = await HelperSpeechEngine.resolve(.whisperTurbo, helper: both)
        XCTAssertEqual(named, "whisper-turbo")
    }

    func testAModelThatIsNotDownloadedSaysWhereToGetIt() async {
        let helper = FakeSpeechHelper { _, _ in throw SpeechHelperError(code: "not_set_up", message: "whisper-small is not downloaded") }
        let engine = HelperSpeechEngine(helper: helper, temporaryFolder: temp)
        do {
            _ = try await engine.transcribe(samples: [0.1], model: .whisperSmall)
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Settings"), error.localizedDescription)
        }
    }

    func testTheWakeWordIsNotAvailable() async {
        let engine = HelperSpeechEngine(helper: FakeSpeechHelper { _, _ in [:] }, temporaryFolder: temp)
        do {
            _ = try await engine.transcribeForWakeWord(samples: [0])
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("desktop app"))
        }
    }

    func testSpeechIsCutIntoPiecesOfSeventyCharactersWithTheirLanguage() async throws {
        let helper = FakeSpeechHelper { op, fields in
            XCTAssertEqual(op, "synthesize")
            try FakeSpeechHelper.silence().write(to: URL(fileURLWithPath: try XCTUnwrap(fields["out"] as? String)))
            return ["out": fields["out"] as Any]
        }
        let engine = HelperSpeechEngine(helper: helper, temporaryFolder: temp)
        let text = "Das ist der erste Satz, und er ist nicht zu kurz. Das ist der zweite Satz, und er ist es auch nicht. Und der dritte ist auch da."
        let wav = try await engine.synthesize(text, voice: "F2", speed: 1.1, model: .supertonic3)
        let calls = helper.requests
        XCTAssertGreaterThan(calls.count, 1)
        for call in calls {
            XCTAssertLessThanOrEqual((call.fields["text"] as? String)?.count ?? 0, 70)
            XCTAssertEqual(call.fields["voice"] as? String, "F2")
            XCTAssertEqual(call.fields["speed"] as? Double, 1.1)
            XCTAssertEqual(call.fields["lang"] as? String, "de")
        }
        XCTAssertEqual(WAV.samples(of: wav).count, calls.count * 4_410, "the pieces are joined in order")
        for call in calls { XCTAssertFalse(FileManager.default.fileExists(atPath: call.fields["out"] as? String ?? "")) }
    }

    func testReplyLanguage() {
        XCTAssertEqual(ReplyLanguage.tag(for: "This is the first test and it is not long"), "en")
        XCTAssertEqual(ReplyLanguage.tag(for: "Das ist nicht der Fall und ich bin auch nicht da"), "de")
        XCTAssertEqual(ReplyLanguage.tag(for: "Ovo je samo test i ne znam što da kažem"), "hr")
        XCTAssertEqual(ReplyLanguage.tag(for: "OK"), "na")
        XCTAssertEqual(ReplyLanguage.tag(forCode: "sr"), "hr")
        XCTAssertEqual(ReplyLanguage.tag(forCode: "de"), "de")
        XCTAssertEqual(ReplyLanguage.tag(forCode: "xx"), "na")
    }
}

private final class SeenWav: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data?
    var value: Data? { lock.lock(); defer { lock.unlock() }; return stored }
    func set(_ data: Data) { lock.lock(); stored = data; lock.unlock() }
}

final class HelperDiarizerTests: XCTestCase {
    /// Two made-up voices: embeddings near two directions, with a little noise. Turns alternate A, B, A, B, A.
    private func vector(_ axis: Int, noise: Float) -> [Float] {
        var v = [Float](repeating: 0, count: 256)
        v[axis] = 1
        v[(axis + 7) % 256] = noise
        return v
    }

    func testTwoVoicesBecomeTwoSpeakers() async throws {
        let helper = FakeSpeechHelper { op, _ in
            switch op {
            case "transcribe":
                return ["language": "en", "segments": (0..<5).map { ["start": Double($0) * 2, "end": Double($0) * 2 + 1.8, "text": "word \($0)", "no_speech_prob": 0.0, "avg_logprob": -0.1] }]
            default:
                let axes = [0, 1, 0, 1, 0]
                return ["embeddings": axes.enumerated().map { self.vector($0.element, noise: Float($0.offset) * 0.05) }]
            }
        }
        let result = try await HelperDiarizer(helper: helper).diarize(wav: URL(fileURLWithPath: "/tmp/chunk.wav"))
        XCTAssertEqual(result.speakers.count, 2)
        XCTAssertEqual(result.speakers[0].turns.count, 3)
        XCTAssertEqual(result.speakers[1].turns.count, 2)
        XCTAssertEqual(result.speakers.map(\.localId), ["1", "2"])
        XCTAssertEqual(result.speakers[0].embedding.count, 256)
    }

    func testShortTurnsAreNotEmbedded() async throws {
        let helper = FakeSpeechHelper { op, fields in
            if op == "transcribe" { return ["language": "en", "segments": [["start": 0.0, "end": 0.6, "text": "yes", "no_speech_prob": 0.0, "avg_logprob": -0.1]]] }
            XCTFail("a turn under one second is not embedded")
            return [:]
        }
        let result = try await HelperDiarizer(helper: helper).diarize(wav: URL(fileURLWithPath: "/tmp/chunk.wav"))
        XCTAssertTrue(result.speakers.isEmpty)
        XCTAssertEqual(helper.count("embed"), 0)
    }

    func testATurnTheHelperCouldNotEmbedIsLeftOut() {
        let result = HelperDiarizer.cluster(turns: [0...2, 3...5], embeddings: [nil, vector(0, noise: 0)])
        XCTAssertEqual(result.speakers.count, 1)
        XCTAssertEqual(result.speakers[0].turns, [3...5])
    }
}

@MainActor
final class HostSpeechModelsTests: XCTestCase {
    private nonisolated static func status(_ states: [String: String], onDisk: Int64 = 10) -> [String: Any] {
        ["supported": true, "models": states.map { ["id": $0.key, "state": $0.value, "bytes": 100, "bytes_on_disk": onDisk] as [String: Any] }]
    }

    func testStatesComeFromTheHelperAndTheCatalogIsTheHosts() async {
        let helper = FakeSpeechHelper { _, _ in Self.status(["whisper-small": "ready", "supertonic-3": "notDownloaded", "speakers": "notDownloaded", "whisper-turbo": "notDownloaded"]) }
        let models = HostSpeechModels(helper: helper)
        XCTAssertEqual(models.catalog, .windowsLinux)
        let states = models.modelStates()
        XCTAssertEqual(states["whisperSmall"], .ready)
        XCTAssertEqual(states["supertonic"], .notDownloaded)
        XCTAssertEqual(Set(states.keys), ["whisperSmall", "whisper", "supertonic", "speakers"])
        XCTAssertEqual(models.engines.map(\.id), ["whisper-small"])
        XCTAssertEqual(models.modelBytes()["whisperSmall"], 10)
    }

    func testADownloadShowsItsFractionThenTheNewState() async throws {
        let ready = Flag()
        let helper = FakeSpeechHelper { op, _ in
            if op == "download" { ready.set(); return ["done": true] }
            return Self.status(["whisper-small": ready.isSet ? "ready" : "notDownloaded"])
        }
        let models = HostSpeechModels(helper: helper)
        _ = models.modelStates()
        models.downloadModel("whisperSmall")
        XCTAssertEqual(helper.count("download"), 0, "the request goes out on a task, not on the caller")
        for _ in 0..<100 where helper.count("download") == 0 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(helper.requests.last { $0.op == "download" }?.fields["model"] as? String, "whisper-small")
        for _ in 0..<100 {
            if models.modelStates()["whisperSmall"] == .ready { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(models.modelStates()["whisperSmall"], .ready)
    }

    func testAFailedDownloadShowsTheMessage() async throws {
        let helper = FakeSpeechHelper { op, _ in
            if op == "download" { throw SpeechHelperError(code: "failed", message: "the disk is full") }
            return ["models": []]
        }
        let models = HostSpeechModels(helper: helper)
        models.downloadModel("supertonic")
        for _ in 0..<100 {
            if case .failed = models.modelStates()["supertonic"] { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(models.modelStates()["supertonic"], .failed("the disk is full"))
    }

    func testRemoveAsksTheHelperForExactlyThatModel() async {
        let helper = FakeSpeechHelper { _, _ in ["models": []] }
        let models = HostSpeechModels(helper: helper)
        await models.removeModel("whisper")
        XCTAssertEqual(helper.requests.first { $0.op == "remove" }?.fields["model"] as? String, "whisper-turbo")
        XCTAssertEqual(helper.count("remove"), 1)
    }

    func testDownloadAllFetchesTheRequiredModelsOnly() async throws {
        let helper = FakeSpeechHelper { op, _ in op == "download" ? ["done": true] : ["models": []] }
        let models = HostSpeechModels(helper: helper)
        models.download(nil)
        for _ in 0..<100 where helper.count("download") < 2 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(Set(helper.requests.filter { $0.op == "download" }.compactMap { $0.fields["model"] as? String }), ["whisper-small", "supertonic-3"])
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return on }
    func set() { lock.lock(); on = true; lock.unlock() }
}

/// The body the desktop app reads for Settings, Models on a Windows or Linux server.
@MainActor
final class HostModelsJSONTests: XCTestCase {
    private func body() -> [String: Any] {
        var config = Config()
        config.voice.provider = .onDevice
        config.voice.transcriptionModel = .whisperSmall
        config.speech.onDeviceModel = .supertonic3
        let states: [String: ModelsPageState] = [
            "whisperSmall": .ready, "whisper": .downloading(fraction: 0.425), "supertonic": .ready, "speakers": .notDownloaded,
        ]
        let groups = ModelsPage.groups(states: states, bytes: ["whisperSmall": 487_601_967, "supertonic": 401_276_744], config: config,
                                       desktopOnDevice: false, catalog: .windowsLinux)
        return RemoteDesktopHost.modelsJSON(groups: groups, supported: true, message: "", preparing: false)
    }

    func testTheRowsCarryTheHostsNamesStatesAndActions() async throws {
        let groups = try XCTUnwrap(body()["groups"] as? [[String: Any]])
        XCTAssertEqual(groups.map { $0["id"] as? String }, ["speechToText", "textToSpeech", "speakerLabels"])
        let rows = groups.flatMap { $0["rows"] as? [[String: Any]] ?? [] }
        XCTAssertEqual(rows.map { $0["id"] as? String }, ["whisperSmall", "whisper", "supertonic", "speakers"])
        let small = try XCTUnwrap(rows.first)
        XCTAssertEqual(small["state"] as? String, "ready")
        XCTAssertEqual(small["chosen"] as? Bool, true)
        XCTAssertEqual(rows[1]["state"] as? String, "downloading")
        XCTAssertEqual(rows[1]["actions"] as? [String], ["cancel"])
        XCTAssertEqual(rows[3]["actions"] as? [String], ["download"])
    }

    /// With `IRONPET_WRITE_FIXTURE=<file>` the test writes the body, which `desktop/shell-core/tests/fixtures/models_host.json` holds.
    func testWritesTheFixtureWhenAsked() async throws {
        guard let path = ProcessInfo.processInfo.environment["IRONPET_WRITE_FIXTURE"], !path.isEmpty else { throw XCTSkip("IRONPET_WRITE_FIXTURE is not set") }
        let data = try JSONSerialization.data(withJSONObject: body(), options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: URL(fileURLWithPath: path))
    }
}

/// Answers every request to the voice server with one line of text and counts them.
private final class VoiceServerStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var seen: [URLRequest] = []
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "voice-stub.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.seen.append(request)
        let body = Data(#"{"text":"from the online service","segments":[{"start":0,"end":1,"text":"from the online service"}]}"#.utf8)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// A host whose speech helper is a script. S5 (on this computer), S6 (spoken replies) and S7 (the online service).
@MainActor
final class HostSpeechRouteTests: XCTestCase {
    private var host: HostApp?
    private var saved: Config?

    override func setUp() async throws {
        saved = ConfigStore.shared.config
        VoiceServerStub.seen = []
    }

    override func tearDown() async throws {
        await host?.stop()
        host = nil
        if let saved { ConfigStore.shared.update { $0 = saved } }
    }

    /// A tone loud enough to count as speech, one second at 16 kHz.
    private func toneWAV() -> Data {
        WAV.encode((0..<16_000).map { Int16(sin(Double($0) * 2 * .pi * 300 / 16_000) * 8_000) }, sampleRate: 16_000)
    }

    private func start(_ helper: FakeSpeechHelper, voiceKey: String?) async throws -> HostApp {
        let store = InMemorySecretStore()
        if let voiceKey { try store.set(Data(voiceKey.utf8), service: VoiceKey.service, account: VoiceKey.account) }
        var settings = HostSettings(port: 0, bindAddress: "none", name: "Speech host", autoAllowPairing: true)
        settings.speechHelper = helper
        let app = try HostApp(settings: settings, secrets: store)
        host = app
        // The host wires its speech when it starts.
        try await app.start()
        if voiceKey != nil {
            let deadline = Date().addingTimeInterval(30)
            while app.apiKeys.selectedTitle(for: .voice) == nil, Date() < deadline { try await Task.sleep(nanoseconds: 25_000_000) }
        }
        return app
    }

    private func onThisComputer() {
        ConfigStore.shared.update {
            $0.voice.provider = .onDevice
            $0.voice.enabled = true
            $0.voice.transcriptionModel = .whisperSmall
            $0.speech.onDeviceModel = .supertonic3
        }
    }

    // S5
    func testADictationIsTranscribedByTheHelperWithNoRequestToAnyServer() async throws {
        let helper = FakeSpeechHelper { op, _ in
            XCTAssertEqual(op, "transcribe")
            return ["language": "en", "segments": [["start": 0.0, "end": 1.0, "text": "on this computer", "no_speech_prob": 0.01, "avg_logprob": -0.2]]]
        }
        let app = try await start(helper, voiceKey: nil)
        onThisComputer()
        URLProtocol.registerClass(VoiceServerStub.self)
        defer { URLProtocol.unregisterClass(VoiceServerStub.self) }
        XCTAssertTrue(OnDeviceSpeech.shared.engine is HelperSpeechEngine)
        XCTAssertEqual(app.api.speechModels?.catalog, .windowsLinux)
        let text = try await app.api.voice.transcribe(TranscribeRequest(audio: toneWAV()))
        XCTAssertEqual(text, "on this computer")
        XCTAssertEqual(helper.count("transcribe"), 1)
        XCTAssertTrue(VoiceServerStub.seen.isEmpty)
    }

    // S6: what the voice socket sends as `tts.chunk` frames is these chunks, WAV audio each.
    func testASpokenReplyIsWavAudioFromTheHelper() async throws {
        let helper = FakeSpeechHelper { op, fields in
            XCTAssertEqual(op, "synthesize")
            try FakeSpeechHelper.silence().write(to: URL(fileURLWithPath: try XCTUnwrap(fields["out"] as? String)))
            return [:]
        }
        let app = try await start(helper, voiceKey: nil)
        onThisComputer()
        var chunks: [SpeechChunk] = []
        for try await chunk in try app.api.voice.audio(SpeakRequest(text: "Good morning. The build is green. Nothing needs you today.")) { chunks.append(chunk) }
        XCTAssertEqual(chunks.map(\.index), Array(0..<chunks.count))
        XCTAssertGreaterThanOrEqual(chunks.count, 2)
        XCTAssertTrue(chunks.allSatisfy { $0.mime == "audio/wav" && $0.audio.prefix(4) == Data("RIFF".utf8) })
        XCTAssertGreaterThanOrEqual(helper.count("synthesize"), chunks.count)
    }

    // S7
    func testTheOnlineServiceIsUsedAndTheHelperNeverRunsWhenItIsChosen() async throws {
        let helper = FakeSpeechHelper { op, _ in
            XCTFail("the helper was asked for \(op)")
            return [:]
        }
        let app = try await start(helper, voiceKey: "sk-test")
        ConfigStore.shared.update {
            $0.voice.provider = .server
            $0.voice.enabled = true
            $0.voice.baseUrl = "http://voice-stub.test/v1"
        }
        URLProtocol.registerClass(VoiceServerStub.self)
        defer { URLProtocol.unregisterClass(VoiceServerStub.self) }
        #if os(macOS)
        let text = try await app.api.voice.transcribe(TranscribeRequest(audio: toneWAV()))
        XCTAssertEqual(text, "from the online service")
        XCTAssertEqual(VoiceServerStub.seen.count, 1)
        XCTAssertEqual(VoiceServerStub.seen.first?.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")
        #else
        // Foundation on Windows and Linux does not route `URLSession.shared` through a registered protocol, so the request goes to a
        // host name that does not exist. The test still shows that the online service was asked and the helper was not.
        do {
            _ = try await app.api.voice.transcribe(TranscribeRequest(audio: toneWAV()))
            XCTFail("the made-up host answered")
        } catch let error as APIError {
            XCTAssertTrue(error.message.contains("transcription server"), error.message)
        }
        #endif
        XCTAssertTrue(helper.requests.isEmpty, "the helper ran: \(helper.requests.map(\.op))")
    }
}

#if !os(Windows)
/// The real `SpeechHelper` over a script that speaks the helper's line protocol, so a process starts, answers, fails and ends.
final class SpeechHelperProcessTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-helper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    /// A helper script. It reads one request per line and answers by `op`; `ended` is written when its stdin closes.
    private func script(_ body: String) throws -> URL {
        let url = folder.appendingPathComponent("helper.sh")
        let text = """
        #!/bin/sh
        echo $$ >> '\(folder.path)/starts'
        while IFS= read -r line; do
          id=$(printf '%s' "$line" | sed 's/.*"id":\\([0-9]*\\).*/\\1/')
          case "$line" in
        \(body)
          esac
        done
        echo closed > '\(folder.path)/ended'
        """
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func helper(_ url: URL?) -> SpeechHelper { SpeechHelper(spawner: POSIXProcessSpawner(), dataFolder: folder, locate: { url }) }

    private var startCount: Int { ((try? String(contentsOf: folder.appendingPathComponent("starts"), encoding: .utf8)) ?? "").split(separator: "\n").count }

    private func waitFor(_ name: String) async -> Bool {
        let path = folder.appendingPathComponent(name).path
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: path) { return true }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return false
    }

    func testAnAnswerReachesItsRequestAndProgressComesFirst() async throws {
        let url = try script("""
            *'"op":"download"'*) echo "{\\"id\\":$id,\\"progress\\":{\\"bytes\\":5,\\"total\\":10}}"; echo "{\\"id\\":$id,\\"result\\":{\\"ok\\":true}}" ;;
            *) echo "{\\"id\\":$id,\\"result\\":{\\"language\\":\\"en\\",\\"segments\\":[]}}" ;;
        """)
        let helper = helper(url)
        defer { helper.shutdown() }
        let plain = try await helper.request("transcribe", ["model": "whisper-small"])
        XCTAssertEqual(plain["language"] as? String, "en")
        let seen = Flag()
        let result = try await helper.request("download", [:], progress: { if $0["bytes"] as? Int == 5 { seen.set() } })
        XCTAssertEqual(result["ok"] as? Bool, true)
        XCTAssertTrue(seen.isSet)
        XCTAssertEqual(startCount, 1, "one process serves both requests")
    }

    func testAnErrorAnswerKeepsItsCodeAndMessage() async throws {
        let url = try script(#"    *) echo "{\"id\":$id,\"error\":{\"code\":\"not_downloaded\",\"message\":\"Download it first.\"}}" ;;"#)
        let helper = helper(url)
        defer { helper.shutdown() }
        do {
            _ = try await helper.request("transcribe", [:])
            XCTFail("no error")
        } catch let error as SpeechHelperError {
            XCTAssertEqual(error.code, "not_downloaded")
            XCTAssertEqual(error.message, "Download it first.")
        }
    }

    func testAHelperThatExitsFailsTheWaitingRequestAndTheNextOneStartsAgain() async throws {
        let url = try script("""
            *'"op":"die"'*) exit 3 ;;
            *) echo "{\\"id\\":$id,\\"result\\":{}}" ;;
        """)
        let helper = helper(url)
        defer { helper.shutdown() }
        do {
            _ = try await helper.request("die", [:])
            XCTFail("no error")
        } catch let error as SpeechHelperError {
            XCTAssertTrue(error.message.contains("stopped"), error.message)
        }
        _ = try await helper.request("status", [:])
        XCTAssertEqual(startCount, 2)
    }

    func testShutdownEndsTheHelperProcess() async throws {
        let url = try script(#"    *) echo "{\"id\":$id,\"result\":{}}" ;;"#)
        let helper = helper(url)
        _ = try await helper.request("status", [:])
        let pid = try XCTUnwrap(Int32((try String(contentsOf: folder.appendingPathComponent("starts"), encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(pid, 0), 0, "the helper runs before shutdown")
        helper.shutdown()
        var gone = false
        for _ in 0..<200 {
            if kill(pid, 0) != 0 { gone = true; break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(gone, "pid \(pid) still runs after shutdown")
    }

    func testNoHelperProgramMeansUnsupportedAndNothingStarts() async {
        let helper = helper(nil)
        XCTAssertFalse(helper.isAvailable)
        do {
            _ = try await helper.request("status", [:])
            XCTFail("no error")
        } catch let error as SpeechHelperError {
            XCTAssertEqual(error.code, "unsupported")
        } catch {
            XCTFail("\(error)")
        }
        XCTAssertEqual(startCount, 0)
    }
}
#endif
