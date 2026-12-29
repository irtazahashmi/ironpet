import AVFoundation
import XCTest
@testable import IronPetCore
import IronPetHostKit
import IronPetKit
@testable import IronPetMacServer

/// The Mac server's on-device speech (S1, S2 of the speech task). The first test is cheap. The second downloads the real models,
/// so it runs only with `IRONPET_REAL_MODELS=1`, on a Mac without the models. FluidAudio keeps them in its own cache folder, which
/// `IRONPET_ROOT` does not move, so the test skips when models are already there and never removes someone's models.
@MainActor
final class MacServerSpeechTests: XCTestCase {
    func testTheSpeechAttachmentIsRegisteredWithTheMacExtras() async throws {
        XCTAssertTrue(MacHostExtras.attachments.contains { $0.name == "speech" })
    }

    /// The host with the Mac extras installed answers the Settings, Models page and decodes the audio formats the Mac reads.
    func testTheInstalledHostHasTheSpeechModelsAndTheDecoder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-mac-speech-\(UUID().uuidString)")
        if ProcessInfo.processInfo.environment["IRONPET_ROOT"] == nil { setenv("IRONPET_ROOT", root.path, 1) }
        let realRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ironpet").standardizedFileURL.path
        guard Paths.root.standardizedFileURL.path != realRoot else { throw XCTSkip("Paths.root is the real \(realRoot).") }
        let app = try HostApp(settings: HostSettings(port: 0, bindAddress: "none", name: "Speech host", autoAllowPairing: true))
        MacHostExtras.install(on: app)
        defer {
            AgentRegistry.live = nil
            app.stopFileWatching()
        }
        XCTAssertNotNil(app.api.speechModels)
        XCTAssertTrue(app.api.voice.transcoder is MacAudioTranscoder)
        XCTAssertEqual(app.api.speechModels?.supported, OnDeviceVoiceModels.isSupported)
    }

    func testModelRowsListEveryKindWithoutAnEngine() async throws {
        let defaults = makeTestDefaults("macserverspeech").defaults
        let control = MacSpeechModels(models: OnDeviceVoiceModels(defaults: defaults, engine: nil))
        XCTAssertEqual(Set(control.rows.map(\.id)), Set(OnDeviceVoiceModels.Kind.allCases.map(\.rawValue)))
        XCTAssertEqual(control.engines.first?.id, SpeechModelID.parakeetUltra.rawValue)
    }

    /// The Models page reads the disk state per row, acts on one row, and lists Whisper Large v3 as an engine once it is downloaded.
    func testModelRowsActOnOneModelAndLargeV3IsAnEngine() async throws {
        final class Files { var present: Set<OnDeviceVoiceModels.Kind> = [.whisperLargeV3] }
        let files = Files()
        let defaults = makeTestDefaults("macserverspeech-models").defaults
        defaults.set(true, forKey: "onDeviceVoiceReady.whisperLargeV3")
        let models = OnDeviceVoiceModels(defaults: defaults, engine: nil,
                                         download: { kind, _ in files.present.insert(kind) },
                                         filesPresent: { files.present.contains($0) },
                                         deleteFiles: { files.present.remove($0) },
                                         bytesOnDisk: { files.present.contains($0) ? 7 : 0 })
        let speakers = SpeakerModels(defaults: makeTestDefaults("macserverspeech-speakers").defaults, cachePresent: { false }, download: { _ in })
        let control = MacSpeechModels(models: models, speakers: speakers)
        XCTAssertEqual(Set(control.modelStates().keys), Set(OnDeviceVoiceModels.Kind.allCases.map(\.rawValue) + [ModelsPage.speakers]))
        XCTAssertEqual(control.modelStates()["whisperLargeV3"], .ready, "a model already on disk is recognised")
        XCTAssertEqual(control.modelBytes()["whisperLargeV3"], 7)
        XCTAssertEqual(control.engines.map(\.id), ["parakeet-ultra", "whisper-large-v3"])
        control.downloadModel("speakers")
        await speakers.waitUntilSettled()
        XCTAssertEqual(control.modelStates()[ModelsPage.speakers], .ready)
        XCTAssertEqual(models.downloadCount, 0, "a speaker download starts no speech model")
        await control.removeModel("whisperLargeV3")
        XCTAssertEqual(control.modelStates()["whisperLargeV3"], .notDownloaded)
        XCTAssertEqual(control.modelStates()[ModelsPage.speakers], .ready, "delete acts on one row")
    }

    private func say(_ text: String, to url: URL) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        process.arguments = ["-v", "Samantha", "-o", url.path, "--data-format=LEI16@16000", text]
        try process.run()
        process.waitUntilExit()
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let data = try XCTUnwrap(buffer.floatChannelData)
        let samples = UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)).map { Int16(max(-1, min(1, $0)) * 32767) }
        return WAV.encode(samples)
    }

    /// S1 and S2 through the pieces `/v1/voice` and the `tts.*` frames use: `Transcriber` and `Synthesizer` with the engine the server registers.
    func testRealModelsTranscribeASpokenSentenceAndSpeakAReply() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["IRONPET_REAL_MODELS"] == "1" else { throw XCTSkip("Set IRONPET_REAL_MODELS=1 to download the models.") }
        let defaults = makeTestDefaults("macserverspeech-real").defaults
        let models = OnDeviceVoiceModels(defaults: defaults, engine: FluidSpeechEngine())
        guard models.totalBytesOnDisk == 0 else { throw XCTSkip("The models are already on this Mac, and the test removes them at the end.") }
        addTeardownBlock { @MainActor in await models.removeAll() }
        models.downloadAll()
        await models.waitForDownloads()
        XCTAssertTrue(models.isReady)
        XCTAssertNotNil(OnDeviceSpeech.shared.engine)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-server-speech-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let wav = try say("Good morning everyone. Thanks for joining the call today.", to: dir.appendingPathComponent("a.wav"))
        let text = try await Transcriber(baseURL: "", model: "", apiKey: nil, timeout: 60, onDevice: OnDeviceSpeech.shared, onDeviceModel: .parakeetUltra).transcribe(wav: wav)
        XCTAssertTrue(text.lowercased().contains("good morning everyone"), text)

        let audio = try await Synthesizer(baseURL: "", model: "", voice: "am_puck", onDevice: OnDeviceSpeech.shared, onDeviceModel: .kokoro).speak("The build finished.")
        XCTAssertEqual(audio.prefix(4), Data("RIFF".utf8))
        XCTAssertGreaterThan(WAV.duration(of: audio) ?? 0, 0.5)
    }
}
