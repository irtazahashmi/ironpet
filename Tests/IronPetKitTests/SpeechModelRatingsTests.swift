import XCTest
@testable import IronPetKit

final class SpeechModelRatingsTests: XCTestCase {
    /// S1: every model carries a description, a size, languages, a speed level and a grade per rated language.
    func testTheCatalogDescribesEveryModel() {
        for id in [SpeechModelID.parakeetUltra, .whisperTurbo, .whisperLargeV3, .kokoro, .supertonic3] {
            let model = SpeechModelCatalog.model(id)
            XCTAssertFalse(model.detail.isEmpty, "\(id) has a one-line description")
            XCTAssertFalse(model.detail.contains("\n"))
            XCTAssertGreaterThan(model.estimatedBytes, 0)
            XCTAssertFalse(model.languages.isEmpty)
            XCTAssertGreaterThan(model.languageCount, 0)
        }
        let kokoro = SpeechModelCatalog.model(.kokoro)
        XCTAssertEqual(kokoro.languages, ["en"])
        XCTAssertEqual(kokoro.languageSummary, "English only")
        XCTAssertEqual(kokoro.rating(for: "de"), .unsupported)
        let supertonic = SpeechModelCatalog.model(.supertonic3)
        XCTAssertTrue(supertonic.supports("de") && supertonic.supports("hr"))
        XCTAssertEqual(supertonic.languageCount, 31)
        XCTAssertEqual(supertonic.languages.count, 31)
        XCTAssertEqual(supertonic.rating(for: "de"), .untested, "no published German number, so no letter")
        XCTAssertEqual(supertonic.rating(for: "en"), .grade(.a))
        XCTAssertEqual(supertonic.speedLevel, .four)
        XCTAssertEqual(SpeechModelCatalog.model(.whisperTurbo).speedLevel, nil, "no published speed, so not rated")
        XCTAssertEqual(SpeechModelCatalog.model(.whisperTurbo).rating(for: "en"), .grade(.b))
        XCTAssertEqual(SpeechModelCatalog.model(.whisperTurbo).rating(for: "de"), .untested)
        XCTAssertEqual(SpeechModelCatalog.model(.whisperLargeV3).rating(for: "en"), .grade(.b))
        XCTAssertEqual(SpeechModelCatalog.model(.whisperLargeV3).rating(for: "de"), .untested)
    }

    func testNoModelDescriptionSinglesOutALanguage() {
        for model in SpeechModelCatalog.all {
            XCTAssertFalse(model.detail.contains(", including"), model.detail)
        }
    }

    func testParakeetUltraGradesGermanAtLeastAsWellAsCroatian() throws {
        for parakeet in [SpeechModelCatalog.model(.parakeetUltra), SpeechModelCatalog.macParakeet] {
            guard case .grade(let german) = parakeet.rating(for: "de"), case .grade(let croatian) = parakeet.rating(for: "hr") else {
                return XCTFail("German and Croatian are graded")
            }
            XCTAssertLessThanOrEqual(german, croatian, "A is the best grade, so a smaller letter is better or equal")
        }
        let ultra = SpeechModelCatalog.model(.parakeetUltra)
        XCTAssertEqual(ultra.wer(for: "en"), 5.80)
        XCTAssertEqual(ultra.wer(for: "de"), 3.61)
        XCTAssertEqual(ultra.wer(for: "hr"), 9.65)
        XCTAssertEqual(ultra.speedLevel, .four)
        XCTAssertEqual(SpeechModelCatalog.macParakeet.name, "Parakeet TDT 0.6B v3")
        XCTAssertEqual(SpeechModelCatalog.macParakeet.id, .parakeetUltra, "the stored id stays, so existing configs load")
        XCTAssertEqual(SpeechModelCatalog.macParakeet.wer(for: "hr"), 10.93)
    }

    func testSerbianIsNotClaimedForParakeet() {
        XCTAssertEqual(SpeechModelCatalog.model(.parakeetUltra).rating(for: "sr"), .unsupported)
        XCTAssertEqual(SpeechModelCatalog.model(.whisperTurbo).rating(for: "sr"), .untested)
    }

    func testOverallGradeNeedsEveryLanguageMeasured() {
        let ultra = SpeechModelCatalog.model(.parakeetUltra)
        XCTAssertEqual(ultra.overallGrade(for: ["en", "de", "hr"]), .b, "geometric mean of 5.80, 3.61 and 9.65 is about 5.9 %")
        XCTAssertNil(ultra.overallGrade(for: ["en", "fr"]), "French has no number")
        XCTAssertNil(ultra.overallGrade(for: ["en", "sr"]), "Serbian is not supported")
        XCTAssertNil(ultra.overallGrade(for: []))
    }

    /// S2: the bands the legend shows.
    func testWERMapsToTheLegendBands() {
        XCTAssertEqual(AccuracyGrade.grade(wer: 0), .a)
        XCTAssertEqual(AccuracyGrade.grade(wer: 4.99), .a)
        XCTAssertEqual(AccuracyGrade.grade(wer: 5), .b)
        XCTAssertEqual(AccuracyGrade.grade(wer: 9.99), .b)
        XCTAssertEqual(AccuracyGrade.grade(wer: 10), .c)
        XCTAssertEqual(AccuracyGrade.grade(wer: 19.9), .c)
        XCTAssertEqual(AccuracyGrade.grade(wer: 20), .d)
        XCTAssertEqual(AccuracyGrade.grade(wer: 29.9), .d)
        XCTAssertEqual(AccuracyGrade.grade(wer: 30), .f)
        XCTAssertEqual(AccuracyGrade.grade(wer: 100), .f)
        XCTAssertEqual(AccuracyGrade.allCases.map(\.band).count, 5)
    }

    func testAMissingOrBrokenNumberIsNeverAGrade() {
        XCTAssertNil(AccuracyGrade.grade(wer: nil))
        XCTAssertNil(AccuracyGrade.grade(wer: .nan))
        XCTAssertNil(AccuracyGrade.grade(wer: -1))
        XCTAssertNil(SpeedLevel.level(nil))
        XCTAssertNil(SpeedLevel.level(waitSeconds: nil))
        XCTAssertNil(SpeedLevel.level(.realTimeFactor(0)))
        XCTAssertNil(SpeedLevel.level(waitSeconds: .infinity))
    }

    func testSpeedBandsFollowTheWaitFor30SecondsOfSpeechOrOnePhrase() {
        XCTAssertEqual(SpeedLevel.level(.realTimeFactor(126.7)), .four, "30 s of speech in 0.24 s")
        XCTAssertEqual(SpeedLevel.level(.realTimeFactor(128.6)), .four)
        XCTAssertEqual(SpeedLevel.level(.realTimeFactor(10)), .three, "3 s")
        XCTAssertEqual(SpeedLevel.level(.realTimeFactor(5)), .two, "6 s")
        XCTAssertEqual(SpeedLevel.level(.realTimeFactor(2)), .one, "15 s")
        XCTAssertEqual(SpeedLevel.level(.secondsPerPhrase(0.241)), .four)
        XCTAssertEqual(SpeedLevel.level(waitSeconds: 2), .three, "a band starts at its lower cutoff")
        XCTAssertEqual(SpeedLevel.level(waitSeconds: 3.5), .two)
        XCTAssertEqual(SpeedLevel.level(waitSeconds: 7.5), .one)
        XCTAssertEqual(SpeedLevel.allCases.map(\.band), ["over 7.5 s", "3.5 to 7.5 s", "2 to 3.5 s", "under 2 s"])
    }

    /// A row shows one grade per language or one overall grade, never both.
    func testARowShowsPerLanguageGradesOrTheOverallGradeButNotBoth() {
        #if canImport(SwiftUI)
        XCTAssertFalse(ModelRatingsView.showsOverall(focus: RatingFocus.codes()))
        XCTAssertFalse(ModelRatingsView.showsOverall(focus: ["en", "de", "hr", "fr", "es"]))
        XCTAssertTrue(ModelRatingsView.showsOverall(focus: ["en", "de", "hr", "fr", "es", "it"]))
        #endif
    }

    func testTheFocusIsTheBenchmarkedThreeWhateverTheOldDictationLanguage() {
        XCTAssertEqual(RatingFocus.codes(), ["en", "de", "hr"])
    }

    func testAnOldPhoneSettingDecodesWithKokoro() throws {
        let old = Data(#"{"transcriptionModel":"parakeet-ultra","spokenReplies":false}"#.utf8)
        let settings = try JSONDecoder().decode(PhoneVoiceSettings.self, from: old)
        XCTAssertEqual(settings.speechModel, .kokoro)
        XCTAssertFalse(settings.spokenReplies)
        var chosen = settings
        chosen.speechModel = .supertonic3
        XCTAssertEqual(try JSONDecoder().decode(PhoneVoiceSettings.self, from: JSONEncoder().encode(chosen)).speechModel, .supertonic3)
    }
}

private actor FakeVoice: SpeechSynthesizing {
    let name: String
    private(set) var loaded = false
    private(set) var unloads = 0
    private(set) var voices: [String] = []

    init(_ name: String) { self.name = name }

    func synthesize(_ text: String) async throws -> Data { try await synthesize(text, voice: "default", speed: 1) }

    func synthesize(_ text: String, voice: String, speed: Double) async throws -> Data {
        loaded = true
        voices.append(voice)
        return Data(name.utf8)
    }

    func unload() async { loaded = false; unloads += 1 }
}

private final class Chosen: @unchecked Sendable {
    private let lock = NSLock()
    private var current = SpeechModelID.kokoro
    var value: SpeechModelID {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

final class SwitchingSynthesizerTests: XCTestCase {
    /// S5 and S6: the chosen model speaks, switching releases the other one, and nothing else changes the choice.
    func testTheChosenModelSpeaksAndSwitchingUnloadsTheOther() async throws {
        let kokoro = FakeVoice("kokoro"), supertonic = FakeVoice("supertonic")
        let chosen = Chosen()
        let switcher = SwitchingSynthesizer(engines: [.kokoro: kokoro, .supertonic3: supertonic], model: { chosen.value })
        let first = try await switcher.synthesize("Hello")
        XCTAssertEqual(String(decoding: first, as: UTF8.self), "kokoro")
        chosen.value = .supertonic3
        let second = try await switcher.synthesize("Guten Tag, wie geht es dir?", voice: "F1", speed: 1)
        XCTAssertEqual(String(decoding: second, as: UTF8.self), "supertonic")
        let kokoroLoaded = await kokoro.loaded
        let supertonicLoaded = await supertonic.loaded
        XCTAssertFalse(kokoroLoaded, "Kokoro's memory came back when Supertonic took over")
        XCTAssertTrue(supertonicLoaded)
        chosen.value = .kokoro
        await switcher.release(except: .kokoro)
        let supertonicStillLoaded = await supertonic.loaded
        XCTAssertFalse(supertonicStillLoaded, "switching back releases Supertonic")
        let voices = await supertonic.voices
        XCTAssertEqual(voices, ["F1"])
    }

    func testTheLanguageOfTheTextNeverChangesTheModel() async throws {
        let kokoro = FakeVoice("kokoro"), supertonic = FakeVoice("supertonic")
        let switcher = SwitchingSynthesizer(engines: [.kokoro: kokoro, .supertonic3: supertonic], model: { .kokoro })
        for text in ["Guten Tag, wie geht es dir heute?", "Dobar dan, kako si danas?", "Good morning."] {
            let audio = try await switcher.synthesize(text)
            XCTAssertEqual(String(decoding: audio, as: UTF8.self), "kokoro")
        }
        let supertonicLoaded = await supertonic.loaded
        XCTAssertFalse(supertonicLoaded)
    }

    func testAModelWithNoEngineFailsAsNotSetUpAndNeverFallsBack() async {
        let kokoro = FakeVoice("kokoro")
        let switcher = SwitchingSynthesizer(engines: [.kokoro: kokoro], model: { .supertonic3 })
        do {
            _ = try await switcher.synthesize("Hello")
            XCTFail("expected a failure")
        } catch {
            XCTAssertEqual(error as? OnDeviceSpeechError, .notSetUp)
        }
        let kokoroLoaded = await kokoro.loaded
        XCTAssertFalse(kokoroLoaded, "Kokoro did not speak instead")
    }
}
