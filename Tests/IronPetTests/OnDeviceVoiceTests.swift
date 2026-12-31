import FluidAudio
import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetKit
@testable import IronPetMacServer

private struct FakeEngine: OnDeviceSpeechEngine {
    var segments: [TimedSegment] = [TimedSegment(start: 0, end: 1, text: "hello from this mac")]
    func transcribe(samples: [Float], model: SpeechModelID) async throws -> [TimedSegment] { segments }
    func synthesize(_ text: String, voice: String, speed: Double, model: SpeechModelID) async throws -> Data {
        WAV.encode([Int16](repeating: 500, count: 100))
    }
}

@MainActor
final class OnDeviceVoiceModelsTests: XCTestCase {
    private func defaults() -> UserDefaults {
        makeTestDefaults("ironpet.test.ondevice").defaults
    }

    /// A models object whose "files" are two flags, so no test touches the real FluidAudio cache.
    private func models(defaults: UserDefaults? = nil, onDownload: @escaping (OnDeviceVoiceModels.Kind) async throws -> Void = { _ in },
                        files: Box = Box()) -> OnDeviceVoiceModels {
        OnDeviceVoiceModels(
            defaults: defaults ?? self.defaults(), engine: nil,
            download: { kind, progress in
                progress(0.5)
                try await onDownload(kind)
                files.present.insert(kind)
            },
            filesPresent: { files.present.contains($0) },
            deleteFiles: { files.present.remove($0) },
            bytesOnDisk: { files.present.contains($0) ? 1_000 : 0 })
    }

    final class Box { var present: Set<OnDeviceVoiceModels.Kind> = [] }

    func testNothingDownloadsUntilAskedAndBothModelsAreNeededToBeReady() async {
        let files = Box()
        let models = models(files: files)
        XCTAssertEqual(models.downloadCount, 0)
        XCTAssertFalse(models.isReady)
        models.download(.transcription)
        await models.waitForDownloads()
        XCTAssertEqual(models.state(.transcription), .ready)
        XCTAssertEqual(models.state(.speech), .notDownloaded)
        XCTAssertFalse(models.isReady)
        models.downloadAll()
        await models.waitForDownloads()
        XCTAssertTrue(models.isReady)
        XCTAssertEqual(models.downloadCount, 2, "a ready model is not downloaded again")
    }

    /// A models object with a real (unloaded) engine, so registration is observable. Whatever a test registers is removed after it.
    private func modelsWithEngine(files: Box) -> OnDeviceVoiceModels {
        addTeardownBlock { OnDeviceSpeech.shared.engine = nil; OnDeviceSpeech.shared.missing = .notSetUp }
        OnDeviceSpeech.shared.engine = nil
        return OnDeviceVoiceModels(
            defaults: defaults(), engine: FluidSpeechEngine(),
            download: { kind, _ in files.present.insert(kind) },
            filesPresent: { files.present.contains($0) },
            deleteFiles: { files.present.remove($0) },
            bytesOnDisk: { files.present.contains($0) ? 1_000 : 0 })
    }

    /// S3: Kokoro and Whisper Large v3 are enough for voice input. Parakeet stays what the wake word needs, so it is not told to start.
    func testVoiceInputRunsWithoutParakeet() async {
        let files = Box()
        let models = modelsWithEngine(files: files)
        var wakeWordStarts = 0
        models.engineReady = { wakeWordStarts += 1 }
        models.download(.speech)
        await models.waitForDownloads()
        XCTAssertFalse(models.voiceInputReady, "no speech-to-text model yet")
        XCTAssertNil(OnDeviceSpeech.shared.engine)
        XCTAssertEqual(OnDeviceSpeech.shared.missing, .needsTranscriptionModel)
        XCTAssertThrowsError(try OnDeviceSpeech.shared.requireEngine()) { XCTAssertEqual($0 as? OnDeviceSpeechError, .needsTranscriptionModel) }
        models.download(.whisperLargeV3)
        await models.waitForDownloads()
        XCTAssertTrue(models.voiceInputReady)
        XCTAssertFalse(models.isReady, "the wake word and onboarding still wait for Parakeet")
        XCTAssertFalse(models.parakeetReady)
        XCTAssertNotNil(OnDeviceSpeech.shared.engine)
        XCTAssertEqual(wakeWordStarts, 0)
        models.download(.transcription)
        await models.waitForDownloads()
        XCTAssertTrue(models.isReady)
        XCTAssertEqual(wakeWordStarts, 1, "the wake word starts once Parakeet is there")
    }

    /// Removing the last speech-to-text model, or Kokoro, takes the engine away. Removing Parakeet while Whisper is there does not.
    func testTheEngineGoesWhenTheLastSpeechToTextModelOrKokoroGoes() async {
        let files = Box()
        let models = modelsWithEngine(files: files)
        models.downloadAll()
        models.download(.whisperLargeV3)
        await models.waitForDownloads()
        XCTAssertNotNil(OnDeviceSpeech.shared.engine)
        await models.remove(.transcription)
        XCTAssertNotNil(OnDeviceSpeech.shared.engine, "Whisper Large v3 still transcribes")
        await models.removeWhisperLargeV3()
        XCTAssertNil(OnDeviceSpeech.shared.engine)
        XCTAssertEqual(OnDeviceSpeech.shared.missing, .needsTranscriptionModel)
        models.download(.whisper)
        await models.waitForDownloads()
        XCTAssertNotNil(OnDeviceSpeech.shared.engine)
        await models.remove(.speech)
        XCTAssertNil(OnDeviceSpeech.shared.engine)
        XCTAssertEqual(OnDeviceSpeech.shared.missing, .notSetUp)
    }

    /// S3: Kokoro and Whisper Large v3 downloaded, Parakeet not, Whisper chosen: the voice route's `Transcriber` returns the engine's text.
    func testTranscriberReturnsTextFromWhisperWhenParakeetIsAbsent() async throws {
        let files = Box()
        let models = modelsWithEngine(files: files)
        models.download(.speech)
        models.download(.whisperLargeV3)
        await models.waitForDownloads()
        XCTAssertFalse(models.parakeetReady)
        // The models object registered its real engine; a fake one stands in for the Core ML model behind the same registration.
        final class Recorder: @unchecked Sendable { var models: [SpeechModelID] = [] }
        let recorder = Recorder()
        struct Fake: OnDeviceSpeechEngine {
            let recorder: Recorder
            func transcribe(samples: [Float], model: SpeechModelID) async throws -> [TimedSegment] {
                recorder.models.append(model)
                return [TimedSegment(start: 0, end: 1, text: "hello from whisper")]
            }
            func synthesize(_ text: String, voice: String, speed: Double, model: SpeechModelID) async throws -> Data { Data() }
        }
        XCTAssertNotNil(OnDeviceSpeech.shared.engine, "voice input is ready without Parakeet")
        OnDeviceSpeech.shared.engine = Fake(recorder: recorder)
        let wav = WAV.encode((0..<16_000).map { Int16(truncatingIfNeeded: ($0 % 50) * 300) })
        let text = try await Transcriber(baseURL: "", model: "", apiKey: nil, timeout: 30, onDevice: OnDeviceSpeech.shared, onDeviceModel: .whisperLargeV3).transcribe(wav: wav)
        XCTAssertEqual(text, "hello from whisper")
        XCTAssertEqual(recorder.models, [.whisperLargeV3])
        // Live text is Parakeet only and answers with nothing, not an error, when the engine is not Parakeet's.
        let live = try await LiveParakeet().transcribe([Float](repeating: 0, count: 16_000))
        XCTAssertEqual(live, "")
    }

    /// S4: each missing model has its own message.
    func testTheErrorsNameTheMissingModel() async {
        XCTAssertEqual(OnDeviceSpeechError.needsTranscriptionModel.errorDescription,
                       "Voice input needs a speech-to-text model. Download Whisper Large v3 or Parakeet in Settings > Models.")
        XCTAssertEqual(OnDeviceSpeechError.needsParakeet(feature: "Live text").errorDescription,
                       "Live text needs Parakeet. Download it in Settings > Models.")
        XCTAssertEqual(OnDeviceSpeechError.modelNotDownloaded(model: "Whisper Large v3").errorDescription,
                       "Whisper Large v3 is not downloaded. Download it in Settings > Models.")
    }

    /// S4: the engine names the chosen Whisper model when it is not downloaded, and Parakeet's live text names Parakeet.
    func testTheEngineNamesTheChosenWhisperModelThatIsNotDownloaded() async throws {
        try XCTSkipIf(WhisperModelStore.largeV3.isDownloaded(), "Whisper Large v3 is on this Mac")
        do {
            _ = try await FluidSpeechEngine().transcribe(samples: [Float](repeating: 0, count: 16_000), model: .whisperLargeV3)
            XCTFail("expected the missing model")
        } catch {
            XCTAssertEqual(error as? OnDeviceSpeechError, .modelNotDownloaded(model: SpeechModelCatalog.model(.whisperLargeV3).name))
        }
    }

    func testLiveTextNamesParakeetWhenItIsNotDownloaded() async throws {
        try XCTSkipIf(AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: .v3), version: .v3), "Parakeet is on this Mac")
        do {
            _ = try await FluidSpeechEngine().transcribeLive(samples: [Float](repeating: 0, count: 16_000))
            XCTFail("expected the missing model")
        } catch {
            XCTAssertEqual(error as? OnDeviceSpeechError, .needsParakeet(feature: "Live text"))
        }
    }

    private struct Boom: LocalizedError { var errorDescription: String? { "network down" } }

    private func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-kokoro-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func writeKokoro(in root: URL) throws {
        for name in OnDeviceVoiceModels.speechFolderNames {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(count: 100).write(to: folder.appendingPathComponent("file.bin"))
        }
    }

    func testSpeechFoldersAreUnderApplicationSupportNotCache() {
        let paths = OnDeviceVoiceModels.speechDirectories(root: OnDeviceVoiceModels.speechRoot).map(\.path)
        XCTAssertEqual(paths.count, 2)
        for path in paths {
            XCTAssertTrue(path.contains("/Library/Application Support/FluidAudio/Models/"), path)
            XCTAssertFalse(path.contains("/.cache/"), path)
        }
        XCTAssertEqual(paths.map { ($0 as NSString).lastPathComponent }, ["kokoro-82m-coreml", "kokoro"])
    }

    func testLegacyKokoroFilesMoveWhenTheNewFolderIsEmpty() throws {
        let legacy = try tempRoot(), root = try tempRoot().appendingPathComponent("new")
        try writeKokoro(in: legacy)
        OnDeviceVoiceModels.migrateLegacySpeechFiles(from: legacy, to: root)
        for name in OnDeviceVoiceModels.speechFolderNames {
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(name + "/file.bin").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.appendingPathComponent(name).path))
        }
        XCTAssertTrue(OnDeviceVoiceModels.speechDirectories(root: root).allSatisfy { OnDeviceVoiceModels.directoryBytes($0) > 0 })
    }

    func testLegacyKokoroFilesStayWhenTheNewFolderAlreadyHasFiles() throws {
        let legacy = try tempRoot(), root = try tempRoot()
        try writeKokoro(in: legacy)
        try writeKokoro(in: root)
        try Data(count: 5).write(to: root.appendingPathComponent("kokoro/marker.bin"))
        OnDeviceVoiceModels.migrateLegacySpeechFiles(from: legacy, to: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.appendingPathComponent("kokoro/file.bin").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("kokoro/marker.bin").path))
    }

    func testMovingWithoutAnOldFolderDoesNothing() throws {
        let legacy = try tempRoot().appendingPathComponent("missing"), root = try tempRoot().appendingPathComponent("new")
        OnDeviceVoiceModels.migrateLegacySpeechFiles(from: legacy, to: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testSizeIntactCheckAndRemoveUseTheGivenFolder() throws {
        let root = try tempRoot()
        try writeKokoro(in: root)
        let folders = OnDeviceVoiceModels.speechDirectories(root: root)
        XCTAssertTrue(folders.reduce(0) { $0 + OnDeviceVoiceModels.directoryBytes($1) } > 0)
        XCTAssertFalse(OnDeviceVoiceModels.speechFilesIntact(in: folders), "too small")
        try Data(count: Int(OnDeviceVoiceModels.estimatedBytes(.speech) / 2)).write(to: folders[0].appendingPathComponent("big.bin"))
        XCTAssertTrue(OnDeviceVoiceModels.speechFilesIntact(in: folders))
        try OnDeviceVoiceModels.removeFolders(folders)
        XCTAssertTrue(folders.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(folders.reduce(0) { $0 + OnDeviceVoiceModels.directoryBytes($1) }, 0)
    }

    func testSpeechFilesThatAreEmptyOrFarTooSmallAreNotIntact() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-kokoro-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("model.bin")
        try Data().write(to: file)
        XCTAssertFalse(OnDeviceVoiceModels.speechFilesIntact(in: [directory]), "an empty file")
        try Data(count: 1_000).write(to: file)
        XCTAssertFalse(OnDeviceVoiceModels.speechFilesIntact(in: [directory]), "far below the model size")
        try Data(count: Int(OnDeviceVoiceModels.estimatedBytes(.speech) / 2)).write(to: file)
        XCTAssertTrue(OnDeviceVoiceModels.speechFilesIntact(in: [directory]))
    }

    func testSpeechModelThatCannotRunIsShownAsFailedAndItsFilesAreRemoved() async {
        let files = Box()
        let models = models(files: files)
        models.downloadAll()
        await models.waitForDownloads()
        XCTAssertTrue(models.isReady)
        models.markSpeechFailed("postAlbert failed")
        XCTAssertEqual(models.state(.speech), .failed("postAlbert failed"))
        XCTAssertEqual(models.state(.transcription), .ready)
        XCTAssertFalse(files.present.contains(.speech))
        XCTAssertNil(OnDeviceSpeech.shared.engine)
        models.download(.speech)
        await models.waitForDownloads()
        XCTAssertEqual(models.state(.speech), .ready, "Retry downloads it again")
    }

    func testRecordedReadyWithoutFilesStartsAsNotDownloaded() {
        let defaults = defaults()
        defaults.set(true, forKey: "onDeviceVoiceReady.speech")
        defaults.set(true, forKey: "onDeviceVoiceReady.transcription")
        let models = models(defaults: defaults, files: Box())
        XCTAssertEqual(models.state(.speech), .notDownloaded)
        XCTAssertEqual(models.state(.transcription), .notDownloaded)
        XCTAssertFalse(models.isReady)
    }

    func testRefreshDemotesAReadyModelWhoseFilesWereDeleted() async {
        let files = Box()
        let defaults = defaults()
        let models = models(defaults: defaults, files: files)
        models.download(.speech)
        await models.waitForDownloads()
        XCTAssertEqual(models.state(.speech), .ready)
        files.present.removeAll()
        models.refresh()
        XCTAssertEqual(models.state(.speech), .notDownloaded)
        XCTAssertFalse(defaults.bool(forKey: "onDeviceVoiceReady.speech"))
    }

    func testAFailedDownloadShowsTheErrorAndIsNotRecordedAsReady() async {
        let defaults = defaults()
        let models = models(defaults: defaults, onDownload: { _ in throw Boom() })
        models.download(.speech)
        await models.waitForDownloads()
        XCTAssertEqual(models.state(.speech), .failed("network down"))
        XCTAssertFalse(defaults.bool(forKey: "onDeviceVoiceReady.speech"))
    }

    func testADownloadThatLeavesNoFilesFailsInsteadOfBecomingReady() async {
        let defaults = defaults()
        let models = OnDeviceVoiceModels(
            defaults: defaults, engine: nil,
            download: { _, _ in },
            filesPresent: { _ in false },
            deleteFiles: { _ in },
            bytesOnDisk: { _ in 0 })
        models.download(.speech)
        await models.waitForDownloads()
        XCTAssertEqual(models.state(.speech), .failed(OnDeviceVoiceModels.missingFilesMessage))
        XCTAssertFalse(defaults.bool(forKey: "onDeviceVoiceReady.speech"))
        models.download(.speech)
        await models.waitForDownloads()
        XCTAssertEqual(models.downloadCount, 2, "a failed model can be retried")
    }

    func testEstimatedSizesAreShownBeforeDownloading() {
        let total = OnDeviceVoiceModels.Kind.allCases.reduce(Int64(0)) { $0 + OnDeviceVoiceModels.estimatedBytes($1) }
        XCTAssertGreaterThan(total, 500_000_000)
        XCTAssertLessThan(total, 2_500_000_000, "every kind together, with both optional Whisper models")
    }

    func testRemoveFreesTheFilesAndVoiceShowsAsNotSetUp() async {
        let files = Box()
        let saved = defaults()
        let models = models(defaults: saved, files: files)
        models.downloadAll()
        await models.waitForDownloads()
        XCTAssertEqual(models.totalBytesOnDisk, 2_000)
        await models.removeAll()
        XCTAssertEqual(models.totalBytesOnDisk, 0)
        XCTAssertFalse(models.isReady)
        XCTAssertEqual(models.state(.transcription), .notDownloaded)
        XCTAssertEqual(models.state(.speech), .notDownloaded)
        XCTAssertNil(OnDeviceSpeech.shared.engine)
        // A restart after Remove does not think the models are there.
        XCTAssertFalse(OnDeviceVoiceModels(defaults: saved, engine: nil, filesPresent: { files.present.contains($0) }).isReady)
    }

    func testAnInterruptedDownloadCanBeRetriedAndKeepsWhatItFetched() async throws {
        // The partial file stands in for FluidAudio's `<file>.partial`, which a retry continues with a byte range.
        let partial = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-partial-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: partial) }
        var attempts = 0
        var resumedFrom = -1
        let models = models(onDownload: { kind in
            guard kind == .transcription else { return }
            attempts += 1
            if attempts == 1 {
                try Data(repeating: 1, count: 400).write(to: partial)
                throw URLError(.networkConnectionLost)
            }
            resumedFrom = (try? Data(contentsOf: partial).count) ?? 0
        })
        models.download(.transcription)
        await models.waitForDownloads()
        guard case .failed(let message) = models.state(.transcription) else { return XCTFail("expected failed") }
        XCTAssertFalse(message.isEmpty)
        XCTAssertFalse(models.isReady)
        models.download(.transcription)
        await models.waitForDownloads()
        XCTAssertEqual(models.state(.transcription), .ready)
        XCTAssertEqual(resumedFrom, 400)
    }

    func testCancelLeavesTheModelDownloadableAgain() async {
        let models = models(onDownload: { _ in try await Task.sleep(for: .seconds(30)) })
        models.download(.speech)
        models.cancel()
        await models.waitForDownloads()
        XCTAssertEqual(models.state(.speech), .notDownloaded)
    }

    func testOverallFractionWeighsBothModels() async {
        let models = models()
        XCTAssertEqual(models.overallFraction, 0)
        models.downloadAll()
        await models.waitForDownloads()
        XCTAssertEqual(models.overallFraction, 1, accuracy: 0.0001)
    }
}

final class OnDeviceRoutingTests: XCTestCase {
    private let wav = WAV.encode((0..<1_600).map { Int16(truncatingIfNeeded: ($0 % 50) * 300) })

    override func setUp() {
        StubProtocol.requests = []
        StubProtocol.bodies = []
    }

    private func stubbedSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: configuration)
    }

    func testOnDeviceTranscriptionSendsNothingOverTheNetwork() async throws {
        let registry = OnDeviceSpeech()
        registry.engine = FakeEngine()
        let transcriber = Transcriber(baseURL: "http://stub.test/v1", model: "m", session: stubbedSession(), onDevice: registry)
        let text = try await transcriber.transcribe(wav: wav)
        XCTAssertEqual(text, "hello from this mac")
        XCTAssertTrue(StubProtocol.requests.isEmpty)
        let segments = try await transcriber.transcribeSegments(wav: wav)
        XCTAssertEqual(segments.map(\.text), ["hello from this mac"])
        XCTAssertTrue(StubProtocol.requests.isEmpty)
    }

    /// #886: the final text of the on-device engine and of a server goes through the cleanup, and `removeFillerWords` turns it off.
    func testFinalTextLosesFillersUnlessTheSettingIsOff() async throws {
        let registry = OnDeviceSpeech()
        registry.engine = FakeEngine(segments: [TimedSegment(start: 0, end: 1, text: "Hmm, so I I I want hmm this")])
        var transcriber = Transcriber(baseURL: "http://stub.test/v1", model: "m", session: stubbedSession(), onDevice: registry)
        let cleaned = try await transcriber.transcribe(wav: wav)
        let cleanedSegments = try await transcriber.transcribeSegments(wav: wav)
        XCTAssertEqual(cleaned, "So I want this")
        XCTAssertEqual(cleanedSegments.map(\.text), ["So I want this"])
        transcriber.removeFillerWords = false
        let raw = try await transcriber.transcribe(wav: wav)
        XCTAssertEqual(raw, "Hmm, so I I I want hmm this")

        StubProtocol.respond = { _ in (200, Data(#"{"text":"Hmm okay"}"#.utf8), nil) }
        var server = Transcriber(baseURL: "http://stub.test/v1", model: "m", session: stubbedSession())
        let fromWav = try await server.transcribe(wav: wav)
        let fromOgg = try await server.transcribe(audio: Data("OggS".utf8), filename: "a.ogg", mime: "audio/ogg")
        XCTAssertEqual(fromWav, "Okay")
        XCTAssertEqual(fromOgg, "Okay")
        server.removeFillerWords = false
        let untouched = try await server.transcribe(wav: wav)
        XCTAssertEqual(untouched, "Hmm okay")
    }

    func testTheFillerSettingIsOnByDefaultAndReachesTheTranscriber() throws {
        var voice = Config.Voice()
        XCTAssertTrue(voice.removeFillerWords)
        XCTAssertTrue(Transcriber.configured(voice, apiKey: nil).removeFillerWords)
        voice.removeFillerWords = false
        XCTAssertFalse(Transcriber.configured(voice, apiKey: nil).removeFillerWords)
        let decoded = try JSONDecoder().decode(Config.Voice.self, from: JSONEncoder().encode(voice))
        XCTAssertFalse(decoded.removeFillerWords, "the setting persists")
    }

    func testOnDeviceWithoutModelsFailsInsteadOfFallingBackToTheServer() async {
        let transcriber = Transcriber(baseURL: "http://stub.test/v1", model: "m", session: stubbedSession(), onDevice: OnDeviceSpeech())
        do {
            _ = try await transcriber.transcribe(wav: wav)
            XCTFail("expected notSetUp")
        } catch {
            XCTAssertEqual(error as? OnDeviceSpeechError, .notSetUp)
        }
        XCTAssertTrue(StubProtocol.requests.isEmpty)
    }

    func testOnDeviceRejectsNonWavAudioWithAClearMessage() async {
        let registry = OnDeviceSpeech()
        registry.engine = FakeEngine()
        let transcriber = Transcriber(baseURL: "http://stub.test/v1", model: "m", session: stubbedSession(), onDevice: registry)
        do {
            _ = try await transcriber.transcribe(audio: Data("OggS".utf8), filename: "a.ogg", mime: "audio/ogg")
            XCTFail("expected unsupported")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("WAV"))
        }
    }

    func testServerProviderStillPostsToTheConfiguredServerWithTheKey() async throws {
        StubProtocol.respond = { _ in (200, Data(#"{"text":"from the server"}"#.utf8), nil) }
        var voice = Config.Voice()
        voice.baseUrl = "http://stub.test/v1"
        var transcriber = Transcriber.configured(voice, apiKey: "sk-test")
        XCTAssertNil(transcriber.onDevice)
        transcriber.session = stubbedSession()
        let text = try await transcriber.transcribe(wav: wav)
        XCTAssertEqual(text, "from the server")
        XCTAssertEqual(StubProtocol.requests.first?.url?.absoluteString, "http://stub.test/v1/audio/transcriptions")
        XCTAssertEqual(StubProtocol.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")
    }

    func testConfiguredPicksOnDeviceOnlyWhenChosen() {
        var voice = Config.Voice()
        XCTAssertEqual(voice.provider, .server, "existing configs keep their server")
        voice.provider = .onDevice
        XCTAssertNotNil(Transcriber.configured(voice, apiKey: nil).onDevice)
    }

    func testProviderDefaultsToServerWhenTheFileHasNoKey() throws {
        let old = Data(#"{"voice":{"enabled":true,"baseUrl":"http://localhost:9/v1"}}"#.utf8)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: old) as? [String: Any])
        let defaults = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(Config())) as? [String: Any])
        let merged = try JSONSerialization.data(withJSONObject: Config.merge(object, over: defaults))
        let config = try JSONDecoder().decode(Config.self, from: merged)
        XCTAssertEqual(config.voice.provider, .server)
        XCTAssertEqual(config.voice.baseUrl, "http://localhost:9/v1")
    }

    func testOnDeviceSynthesisReturnsAudioWithoutTheNetwork() async throws {
        let registry = OnDeviceSpeech()
        registry.engine = FakeEngine()
        let synthesizer = Synthesizer(baseURL: "http://stub.test/v1", model: "m", voice: "am_puck", session: stubbedSession(), onDevice: registry)
        let audio = try await synthesizer.speak("Hello")
        XCTAssertGreaterThan(audio.count, 44)
        XCTAssertTrue(StubProtocol.requests.isEmpty)
        let voices = await synthesizer.voices()
        XCTAssertTrue(voices.contains("am_puck"))
    }

    func testTokensBecomeSentenceSegmentsWithTimes() {
        func token(_ text: String, _ start: Double, _ end: Double) -> TokenTiming {
            TokenTiming(token: text, tokenId: 0, startTime: start, endTime: end, confidence: 1)
        }
        let timings = [token("\u{2581}Hello", 0, 0.4), token("\u{2581}there", 0.4, 0.8), token(".", 0.8, 0.85),
                       token("\u{2581}Next", 3, 3.3), token("\u{2581}one", 3.3, 3.6)]
        let segments = FluidSpeechEngine.segments(text: "Hello there. Next one", timings: timings, duration: 4)
        XCTAssertEqual(segments.map(\.text), ["Hello there.", "Next one"])
        XCTAssertEqual(segments[1].start, 3, accuracy: 0.001)
        XCTAssertEqual(FluidSpeechEngine.segments(text: "  ", timings: [], duration: 1), [])
        XCTAssertEqual(FluidSpeechEngine.segments(text: "plain", timings: [], duration: 2).first?.end, 2)
    }
}

final class VoiceSettingsByChoiceTests: XCTestCase {
    func testModelsShowOnlyForThisMac() {
        XCTAssertTrue(OnDeviceVoiceSection.showsModels(provider: .onDevice))
        XCTAssertFalse(OnDeviceVoiceSection.showsModels(provider: .server))
    }

    func testServerSectionShowsOnlyForSpeechServer() {
        XCTAssertTrue(OnDeviceVoiceSection.showsServer(provider: .server))
        XCTAssertFalse(OnDeviceVoiceSection.showsServer(provider: .onDevice))
    }

    /// Switching the picker changes `provider` and nothing else, so the base URL and a running download stay.
    func testSwitchingProviderKeepsServerFields() {
        var config = Config()
        config.voice.baseUrl = "http://localhost:8000/v1"
        config.voice.provider = .onDevice
        config.voice.provider = .server
        config.voice.provider = .onDevice
        XCTAssertEqual(config.voice.baseUrl, "http://localhost:8000/v1")
    }
}

/// Remembers the engine each transcription asked for.
private final class RecordingEngine: OnDeviceSpeechEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [SpeechModelID] = []
    var seen: [SpeechModelID] { lock.withLock { calls } }
    private var wakeCalls = 0
    var wakeWordCalls: Int { lock.withLock { wakeCalls } }

    func transcribe(samples: [Float], model: SpeechModelID) async throws -> [TimedSegment] {
        lock.withLock { calls.append(model) }
        return [TimedSegment(start: 0, end: 1, text: "zdravo")]
    }

    func transcribeForWakeWord(samples: [Float]) async throws -> [TimedSegment] {
        lock.withLock { wakeCalls += 1 }
        return []
    }

    func synthesize(_ text: String, voice: String, speed: Double, model: SpeechModelID) async throws -> Data { Data() }
}

@MainActor
final class WhisperVoiceTests: XCTestCase {
    /// The wake word reaches the engine's own `transcribeForWakeWord` through the protocol, not the default that would run `transcribe`.
    func testWakeWordCallThroughTheProtocolReachesTheEnginesOwnMethod() async throws {
        let recording = RecordingEngine()
        let engine: any OnDeviceSpeechEngine = recording
        _ = try await engine.transcribeForWakeWord(samples: [0])
        XCTAssertEqual(recording.wakeWordCalls, 1)
        XCTAssertTrue(recording.seen.isEmpty, "the wake word must not go through transcribe, which would unload Whisper")
    }

    private func models(files: OnDeviceVoiceModelsTests.Box) -> OnDeviceVoiceModels {
        let defaults = makeTestDefaults("ironpet.test.whisper").defaults
        return OnDeviceVoiceModels(
            defaults: defaults, engine: nil,
            download: { kind, progress in progress(0.5); files.present.insert(kind) },
            filesPresent: { files.present.contains($0) },
            deleteFiles: { files.present.remove($0) },
            bytesOnDisk: { files.present.contains($0) ? 1_000 : 0 })
    }

    /// S5: Whisper has its own row, size and Remove, and voice does not wait for it.
    func testWhisperIsOptionalAndDownloadsOnlyFromItsOwnRow() async {
        let files = OnDeviceVoiceModelsTests.Box()
        let models = models(files: files)
        models.downloadAll()
        await models.waitForDownloads()
        XCTAssertTrue(models.isReady, "Parakeet and Kokoro are enough")
        XCTAssertEqual(models.state(.whisper), .notDownloaded, "the main download does not fetch 630 MB the user did not ask for")
        XCTAssertEqual(OnDeviceVoiceModels.estimatedBytes(.whisper), 632_000_000)
        models.download(.whisper)
        await models.waitForDownloads()
        XCTAssertEqual(models.state(.whisper), .ready)
        await models.removeWhisper()
        XCTAssertEqual(models.state(.whisper), .notDownloaded)
        XCTAssertTrue(models.isReady, "Remove on the Whisper row leaves the other models")
        XCTAssertEqual(files.present, [.transcription, .speech])
    }

    /// S1: Whisper large-v3 has its own optional row with its size, and Download and Remove leave turbo and the required models alone.
    func testWhisperLargeV3DownloadsAndRemovesFromItsOwnRow() async {
        let files = OnDeviceVoiceModelsTests.Box()
        let models = models(files: files)
        models.downloadAll()
        models.download(.whisper)
        await models.waitForDownloads()
        XCTAssertEqual(models.state(.whisperLargeV3), .notDownloaded, "nothing else fetches it")
        XCTAssertEqual(OnDeviceVoiceModels.estimatedBytes(.whisperLargeV3), 626_000_000)
        XCTAssertTrue(OnDeviceVoiceModels.Kind.whisperLargeV3.isOptional)
        models.download(.whisperLargeV3)
        await models.waitForDownloads()
        XCTAssertEqual(models.state(.whisperLargeV3), .ready)
        await models.removeWhisperLargeV3()
        XCTAssertEqual(models.state(.whisperLargeV3), .notDownloaded)
        XCTAssertEqual(models.state(.whisper), .ready, "Remove on large-v3 leaves turbo")
        XCTAssertEqual(files.present, [.transcription, .speech, .whisper])
        XCTAssertEqual(OnDeviceVoiceModels.kind(of: .whisperLargeV3), .whisperLargeV3)
    }

    func testTheEngineListOffersWhisperOnlyWhenItIsDownloaded() {
        XCTAssertEqual(OnDeviceVoiceSection.availableEngines(whisperReady: false), [.parakeetUltra])
        XCTAssertEqual(OnDeviceVoiceSection.availableEngines(whisperReady: true), [.parakeetUltra, .whisperTurbo])
        XCTAssertEqual(OnDeviceVoiceSection.availableEngines(whisperReady: true, largeV3Ready: true), [.parakeetUltra, .whisperTurbo, .whisperLargeV3])
        XCTAssertEqual(OnDeviceVoiceSection.availableEngines(whisperReady: false, largeV3Ready: true), [.parakeetUltra, .whisperLargeV3])
    }

    /// S1 and S3 on the Mac: the engine in the config reaches the engine, which is never told a language, and Parakeet stays the default.
    func testTheConfiguredEngineAndLanguageReachTheOnDeviceEngine() async throws {
        let engine = RecordingEngine()
        let speech = OnDeviceSpeech()
        speech.engine = engine
        var voice = Config.Voice(provider: .onDevice)
        XCTAssertEqual(voice.transcriptionModel, .parakeetUltra)
        let samples = WAV.encode([Int16](repeating: 4000, count: 16_000))
        var transcriber = Transcriber(baseURL: "", model: "", onDevice: speech, onDeviceModel: voice.transcriptionModel)
        _ = try await transcriber.transcribe(wav: samples)
        voice.transcriptionModel = .whisperTurbo
        transcriber = Transcriber(baseURL: "", model: "", onDevice: speech, onDeviceModel: voice.transcriptionModel)
        _ = try await transcriber.transcribe(wav: samples)
        let seen = engine.seen
        XCTAssertEqual(seen, [.parakeetUltra, .whisperTurbo])
    }

    func testAConfigWrittenBeforeTheEngineChoiceStillLoads() throws {
        let old = Data(#"{"enabled":true,"baseUrl":"http://x/v1","model":"m","holdToTalk":false,"provider":"onDevice"}"#.utf8)
        let voice = try JSONDecoder().decode(Config.Voice.self, from: old)
        XCTAssertEqual(voice.provider, .onDevice)
        XCTAssertFalse(voice.holdToTalk)
        XCTAssertEqual(voice.transcriptionModel, .parakeetUltra)
        var chosen = voice
        chosen.transcriptionModel = .whisperTurbo
        XCTAssertEqual(try JSONDecoder().decode(Config.Voice.self, from: JSONEncoder().encode(chosen)), chosen)
    }
}

@MainActor
final class SupertonicVoiceTests: XCTestCase {
    private func models(files: OnDeviceVoiceModelsTests.Box) -> OnDeviceVoiceModels {
        let defaults = makeTestDefaults("ironpet.test.supertonic").defaults
        return OnDeviceVoiceModels(
            defaults: defaults, engine: nil,
            download: { kind, progress in progress(0.5); files.present.insert(kind) },
            filesPresent: { files.present.contains($0) },
            deleteFiles: { files.present.remove($0) },
            bytesOnDisk: { files.present.contains($0) ? 1_000 : 0 })
    }

    /// S4: the picker offers only downloaded models, and the row describes the model before and after the download.
    func testThePickerOffersSupertonicOnlyOnceItIsDownloaded() async {
        let files = OnDeviceVoiceModelsTests.Box()
        let models = models(files: files)
        models.downloadAll()
        await models.waitForDownloads()
        XCTAssertEqual(models.speechChoices(chosen: .kokoro), [.kokoro])
        models.download(.supertonic)
        await models.waitForDownloads()
        XCTAssertEqual(models.speechChoices(chosen: .kokoro), [.kokoro, .supertonic3])
        for state in [OnDeviceVoiceModels.State.notDownloaded, .ready] {
            models.setStatesForPreview([.supertonic: state])
            let model = OnDeviceVoiceModels.Kind.supertonic.model
            XCTAssertEqual(model.id, .supertonic3)
            XCTAssertFalse(model.detail.isEmpty)
            XCTAssertEqual(model.rating(for: "en"), .grade(.a))
            XCTAssertEqual(model.speedLevel, .four)
            XCTAssertGreaterThan(OnDeviceVoiceModels.estimatedBytes(.supertonic), 0)
        }
    }

    /// The row and the engine picker name the Mac's Parakeet the same way.
    func testTheRowAndTheEnginePickerUseTheSameName() {
        XCTAssertEqual(OnDeviceVoiceSection.engineName(.parakeetUltra), OnDeviceVoiceModels.Kind.transcription.modelName)
        XCTAssertEqual(OnDeviceVoiceSection.engineName(.parakeetUltra), "Parakeet TDT 0.6B v3")
        XCTAssertEqual(OnDeviceVoiceSection.engineName(.whisperTurbo), OnDeviceVoiceModels.Kind.whisper.modelName)
        XCTAssertEqual(OnDeviceVoiceModels.Kind.supertonic.modelName, "Supertonic-3")
        XCTAssertFalse(OnDeviceVoiceModels.Kind.supertonic.model.detail.contains("Optional"), "the title says optional, the description does not repeat it")
    }

    /// The Mac's Parakeet row describes the v3 model it runs, under the stored id.
    func testTheMacParakeetRowDescribesV3() {
        let model = OnDeviceVoiceModels.Kind.transcription.model
        XCTAssertEqual(model.name, "Parakeet TDT 0.6B v3")
        XCTAssertEqual(model.wer(for: "en"), 6.26)
        XCTAssertEqual(OnDeviceVoiceModels.Kind.transcription.modelID, .parakeetUltra)
    }

    /// S5: a chosen model that is not downloaded stays chosen and stays in the picker. Nothing switches it.
    func testAMissingDownloadNeverSwitchesTheChosenModel() async {
        let files = OnDeviceVoiceModelsTests.Box()
        let models = models(files: files)
        models.downloadAll()
        await models.waitForDownloads()
        XCTAssertEqual(models.speechChoices(chosen: .supertonic3), [.kokoro, .supertonic3], "the chosen model is still shown")
        var config = Config()
        config.speech.choose(onDeviceModel: .supertonic3)
        XCTAssertEqual(config.speech.onDeviceModel, .supertonic3)
        XCTAssertTrue(Synthesizer.onDeviceVoices(for: config.speech.onDeviceModel).contains(config.speech.voice))
        config.speech.choose(onDeviceModel: .kokoro)
        XCTAssertTrue(Synthesizer.kokoroVoices.contains(config.speech.voice))
    }

    /// S7: Supertonic downloads only from its own row, and Remove deletes only its files.
    func testSupertonicDownloadsAndRemovesOnlyFromItsOwnRow() async {
        let files = OnDeviceVoiceModelsTests.Box()
        let models = models(files: files)
        models.downloadAll()
        await models.waitForDownloads()
        XCTAssertTrue(models.isReady)
        XCTAssertEqual(models.state(.supertonic), .notDownloaded, "the main download and onboarding fetch only Parakeet and Kokoro")
        XCTAssertEqual(files.present, [.transcription, .speech])
        models.download(.supertonic)
        await models.waitForDownloads()
        XCTAssertEqual(models.state(.supertonic), .ready)
        XCTAssertEqual(models.bytesOnDisk(.supertonic), 1_000)
        await models.removeSupertonic()
        XCTAssertEqual(models.state(.supertonic), .notDownloaded)
        XCTAssertEqual(files.present, [.transcription, .speech], "Remove left Parakeet and Kokoro")
        XCTAssertTrue(models.isReady)
    }

    func testAnOptionalModelThatFailsDoesNotTakeVoiceDown() async {
        let files = OnDeviceVoiceModelsTests.Box()
        let models = models(files: files)
        models.downloadAll()
        models.download(.supertonic)
        await models.waitForDownloads()
        models.markSpeechFailed("cannot run", kind: .supertonic)
        XCTAssertEqual(models.state(.supertonic), .failed("cannot run"))
        XCTAssertEqual(models.state(.speech), .ready)
        XCTAssertTrue(models.isReady)
    }
}


/// Settings → Models: downloads and deletes there reach the pickers on the other pages, and a delete never changes the choice.
@MainActor
final class ModelsPageModelsTests: XCTestCase {
    private func models(files: OnDeviceVoiceModelsTests.Box = OnDeviceVoiceModelsTests.Box(),
                        deleted: DeleteLog = DeleteLog()) -> OnDeviceVoiceModels {
        let defaults = makeTestDefaults("ironpet.test.modelspage").defaults
        return OnDeviceVoiceModels(
            defaults: defaults, engine: nil,
            download: { kind, progress in progress(0.5); files.present.insert(kind) },
            filesPresent: { files.present.contains($0) },
            deleteFiles: { kind in deleted.kinds.append(kind); files.present.remove(kind) },
            bytesOnDisk: { files.present.contains($0) ? 1_000 : 0 })
    }

    final class DeleteLog { var kinds: [OnDeviceVoiceModels.Kind] = [] }

    /// S4: a Whisper download from the Models page shows up as ready in the speech-to-text picker, and ran once.
    func testWhisperDownloadedOnTheModelsPageIsOfferedByThePicker() async {
        let models = models()
        XCTAssertEqual(models.transcriptionChoices(chosen: .parakeetUltra), [.parakeetUltra])
        models.download(.whisper)
        await models.waitForDownloads()
        XCTAssertEqual(models.transcriptionChoices(chosen: .parakeetUltra), [.parakeetUltra, .whisperTurbo])
        XCTAssertEqual(models.state(of: .whisperTurbo), .ready)
        XCTAssertEqual(models.downloadCount, 1)
    }

    /// S8: deleting the chosen model leaves the choice in place. The picker still lists it and says that no model is set.
    func testDeletingTheChosenModelKeepsTheChoiceAndThePickerSaysNoModelIsSet() async {
        let files = OnDeviceVoiceModelsTests.Box()
        let deleted = DeleteLog()
        let models = models(files: files, deleted: deleted)
        models.download(.whisper)
        await models.waitForDownloads()
        var config = Config()
        config.voice.transcriptionModel = .whisperTurbo
        await models.remove(.whisper)
        XCTAssertTrue(files.present.isEmpty)
        XCTAssertEqual(deleted.kinds, [.whisper])
        XCTAssertEqual(config.voice.transcriptionModel, .whisperTurbo)
        XCTAssertEqual(models.transcriptionChoices(chosen: config.voice.transcriptionModel), [.whisperTurbo], "the chosen model stays listed")
        let state = models.state(of: config.voice.transcriptionModel).pageState
        XCTAssertEqual(state, .notDownloaded)
        XCTAssertEqual(ModelsPage.pickerStatus(purpose: .speechToText, chosenName: ModelPicker.name(.whisperTurbo), state: state),
                       "No speech-to-text model set. Download one or pick another in Models.")
        XCTAssertEqual(ModelsPage.pickerLabel(name: "Whisper Large v3 Turbo", state: state), "Whisper Large v3 Turbo (not downloaded)")
    }

    /// Deleting Parakeet or Kokoro takes the engine away, so voice reports "not set up" and the wake word stops with it.
    func testDeletingARequiredModelTakesTheEngineAway() async {
        let models = models()
        models.downloadAll()
        await models.waitForDownloads()
        XCTAssertTrue(models.isReady)
        await models.remove(.transcription)
        XCTAssertFalse(models.isReady)
        XCTAssertNil(OnDeviceSpeech.shared.engine)
        XCTAssertEqual(models.state(.transcription), .notDownloaded)
        XCTAssertEqual(models.state(.speech), .ready)
    }

    /// S9: choosing Supertonic-3 keeps Kokoro's files.
    func testChoosingAnotherSpeechModelKeepsTheFirstOnDisk() async {
        let files = OnDeviceVoiceModelsTests.Box()
        let deleted = DeleteLog()
        let models = models(files: files, deleted: deleted)
        models.download(.speech)
        models.download(.supertonic)
        await models.waitForDownloads()
        var config = Config()
        config.speech.choose(onDeviceModel: .supertonic3)
        await models.speechModelChosen(.supertonic3)
        XCTAssertEqual(models.speechChoices(chosen: config.speech.onDeviceModel), [.kokoro, .supertonic3])
        XCTAssertTrue(deleted.kinds.isEmpty, "choosing never deletes")
        XCTAssertTrue(files.present.contains(.speech))
    }

    func testDesktopAgentStatusDoesNotAskToPickAnotherModel() {
        XCTAssertEqual(FixedModelRow.status(.notDownloaded), "Parakeet TDT 0.6B v3 is not downloaded. Download it in Models.")
        XCTAssertNil(FixedModelRow.status(.ready))
    }
}
