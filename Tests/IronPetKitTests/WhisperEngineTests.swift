import XCTest
@testable import IronPetKit

/// Records what it was asked and whether it is loaded, so a test can see which engine ran and which one was released.
private actor FakeEngine: SpeechTranscribing {
    let text: String
    private(set) var loaded = false
    private(set) var unloads = 0

    init(text: String) { self.text = text }

    func warmUp() async throws { loaded = true }

    func transcribe(samples: [Float]) async throws -> [TimedSegment] {
        loaded = true
        return [TimedSegment(start: 0, end: 1, text: text)]
    }

    func unload() async { loaded = false; unloads += 1 }
}

private final class Choice: @unchecked Sendable {
    private let lock = NSLock()
    private var current = SpeechModelID.parakeetUltra
    var value: SpeechModelID {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

final class WhisperEngineTests: XCTestCase {
    /// S4: automatic detects the language, and the others name theirs.
    func testEachDictationLanguageMapsToAWhisperCode() {
        XCTAssertNil(DictationLanguage.automatic.whisperCode, "no code makes Whisper detect the language")
        XCTAssertEqual(DictationLanguage.english.whisperCode, "en")
        XCTAssertEqual(DictationLanguage.serbian.whisperCode, "sr")
        XCTAssertEqual(DictationLanguage.croatian.whisperCode, "hr")
        XCTAssertEqual(DictationLanguage.bosnian.whisperCode, "bs")
        XCTAssertEqual(DictationLanguage.german.whisperCode, "de")
        XCTAssertFalse(DictationLanguage.allCases.contains { $0 != .automatic && $0.whisperCode == nil }, "every named language has a code")
    }

    /// S1: Whisper writes Serbian in Cyrillic, and the text must come back in Latin.
    func testSerbianCyrillicBecomesLatin() {
        XCTAssertEqual(SerbianScript.latin("Добар дан, како сте?"), "Dobar dan, kako ste?")
        XCTAssertEqual(SerbianScript.latin("Љубав њежна, џеп, ђак, ћуприја, шума, чаша, жаба"), "Ljubav nježna, džep, đak, ćuprija, šuma, čaša, žaba")
        XCTAssertEqual(SerbianScript.latin("Љубав Њ Џ Ђ"), "Ljubav Nj Dž Đ", "a capital digraph takes the title-case form")
        XCTAssertEqual(SerbianScript.latin("Already Latin 123, ok."), "Already Latin 123, ok.")
    }

#if canImport(WhisperKit)
    func testWhisperSegmentsAreTrimmedAndCarryTheDetectedLanguage() {
        let raw: [(start: Float, end: Float, text: String, noSpeechProb: Float?, avgLogprob: Float?)] = [
            (0, 2.5, " Wir treffen uns. ", 0.25, -0.5), (2.5, 3, "   ", 0, 0), (3, 2, "Danke", nil, nil)]
        let segments = WhisperTranscriber.segments(raw, detected: .german)
        XCTAssertEqual(segments.map(\.text), ["Wir treffen uns.", "Danke"])
        XCTAssertEqual(segments.map(\.reportedLanguage), [.german, .german])
        XCTAssertEqual(segments[0].start, 0)
        XCTAssertEqual(segments[0].end, 2.5)
        XCTAssertGreaterThanOrEqual(segments[1].end, segments[1].start, "a segment never ends before it starts")
        XCTAssertEqual(segments[0].noSpeechProb, 0.25)
        XCTAssertEqual(segments[0].avgLogprob, -0.5)
        XCTAssertNil(segments[1].noSpeechProb)
        XCTAssertEqual(WhisperTranscriber.segments([(0, 1, "Здраво", nil, nil)], detected: .serbian).first?.text, "Zdravo")
        XCTAssertEqual(WhisperTranscriber.segments([(0, 1, "Здраво", nil, nil)], detected: .croatian).first?.text, "Здраво", "only Serbian is converted")
    }

    func testWhisperIsInTheCatalogWithItsSizeAndTheDefaultStaysParakeet() {
        XCTAssertEqual(SpeechModelCatalog.models(of: .transcription).map(\.id), [.parakeetUltra, .whisperTurbo, .whisperLargeV3])
        XCTAssertEqual(SpeechModelCatalog.model(.whisperTurbo).estimatedBytes, 632_000_000)
        XCTAssertEqual(SpeechModelCatalog.model(.whisperLargeV3).estimatedBytes, 626_000_000)
        XCTAssertTrue(SpeechModelCatalog.model(.whisperLargeV3).detail.contains("slower"), "the row warns about speed")
        XCTAssertTrue(SpeechModelCatalog.model(.whisperLargeV3).detail.contains("memory"), "and about memory")
        XCTAssertEqual(SpeechModelID(rawValue: "whisper-large-v3"), .whisperLargeV3)
        XCTAssertEqual(PhoneVoiceSettings().transcriptionModel, .parakeetUltra)
        XCTAssertEqual(SpeechModelID(rawValue: "whisper-turbo"), .whisperTurbo)
    }

    func testWhisperDownloadsToItsOwnFolderAndNeedsTheTokenizer() {
        for store in [WhisperModelStore.turbo, .largeV3] {
            XCTAssertTrue(store.modelFolder.path.hasPrefix(store.root.path))
            XCTAssertTrue(store.tokenizerFile.path.hasPrefix(store.root.path), "everything is under one folder, so Remove deletes it all")
        }
        let turbo = WhisperModelStore.turbo.root.path + "/", largeV3 = WhisperModelStore.largeV3.root.path + "/"
        XCTAssertFalse(largeV3.hasPrefix(turbo) || turbo.hasPrefix(largeV3), "Remove on one model never deletes the other")
        XCTAssertEqual(WhisperModelStore.store(for: .whisperLargeV3)?.model, .whisperLargeV3)
        XCTAssertNil(WhisperModelStore.store(for: .parakeetUltra))
    }
#endif

    /// S3: switching back to Parakeet uses Parakeet for the next message and releases Whisper.
    func testSwitchingBackToParakeetReleasesWhisper() async throws {
        let parakeet = FakeEngine(text: "parakeet"), whisper = FakeEngine(text: "whisper")
        let choice = Choice()
        let switching = SwitchingTranscriber(engines: [.parakeetUltra: parakeet, .whisperTurbo: whisper], model: { choice.value })

        choice.value = .whisperTurbo
        var segments = try await switching.transcribe(samples: [0])
        XCTAssertEqual(segments.map(\.text), ["whisper"])
        let whisperLoaded = await whisper.loaded
        XCTAssertTrue(whisperLoaded)

        choice.value = .parakeetUltra
        segments = try await switching.transcribe(samples: [0])
        XCTAssertEqual(segments.map(\.text), ["parakeet"], "the next message uses Parakeet")
        let whisperStillLoaded = await whisper.loaded
        XCTAssertFalse(whisperStillLoaded, "Whisper's model is released")
    }

    /// S4: switching between the two Whisper models unloads the first one before the second runs, so only one holds memory.
    func testSwitchingBetweenTheWhisperModelsKeepsOnlyOneLoaded() async throws {
        let parakeet = FakeEngine(text: "parakeet"), turbo = FakeEngine(text: "turbo"), large = FakeEngine(text: "large")
        let choice = Choice()
        let switching = SwitchingTranscriber(engines: [.parakeetUltra: parakeet, .whisperTurbo: turbo, .whisperLargeV3: large], model: { choice.value })
        choice.value = .whisperTurbo
        _ = try await switching.transcribe(samples: [0])
        choice.value = .whisperLargeV3
        let segments = try await switching.transcribe(samples: [0])
        XCTAssertEqual(segments.map(\.text), ["large"])
        let turboLoaded = await turbo.loaded, largeLoaded = await large.loaded
        XCTAssertFalse(turboLoaded, "turbo is unloaded")
        XCTAssertTrue(largeLoaded)
        await switching.release(except: .whisperTurbo)
        let largeStill = await large.loaded
        XCTAssertFalse(largeStill)
    }

    func testReleaseExceptUnloadsTheOtherEngineAtOnce() async {
        let parakeet = FakeEngine(text: "parakeet"), whisper = FakeEngine(text: "whisper")
        let switching = SwitchingTranscriber(engines: [.parakeetUltra: parakeet, .whisperTurbo: whisper], model: { .whisperTurbo })
        try? await switching.warmUp()
        await switching.release(except: .parakeetUltra)
        let whisperLoaded = await whisper.loaded
        XCTAssertFalse(whisperLoaded)
        let parakeetUnloads = await parakeet.unloads
        XCTAssertEqual(parakeetUnloads, 0, "the engine that stays is not touched")
    }

    func testAnEngineThatIsNotRegisteredFallsBackToParakeet() async throws {
        let parakeet = FakeEngine(text: "parakeet")
        let switching = SwitchingTranscriber(engines: [.parakeetUltra: parakeet], model: { .whisperTurbo })
        let segments = try await switching.transcribe(samples: [0])
        XCTAssertEqual(segments.map(\.text), ["parakeet"])
    }

    func testTheSettingsDecodeWithoutTheEngineKeyAndKeepParakeet() throws {
        let old = Data(#"{"spokenReplies":false,"dictationLanguage":"serbian"}"#.utf8)
        let settings = try JSONDecoder().decode(PhoneVoiceSettings.self, from: old)
        XCTAssertEqual(settings.transcriptionModel, .parakeetUltra)
        var chosen = PhoneVoiceSettings()
        chosen.transcriptionModel = .whisperTurbo
        let again = try JSONDecoder().decode(PhoneVoiceSettings.self, from: JSONEncoder().encode(chosen))
        XCTAssertEqual(again.transcriptionModel, .whisperTurbo)
    }
}
