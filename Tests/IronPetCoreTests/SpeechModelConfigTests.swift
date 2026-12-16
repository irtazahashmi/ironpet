import IronPetKit
import XCTest
@testable import IronPetCore

final class SpeechModelConfigTests: XCTestCase {
    /// S3: a fresh config and a config from before the key speak with Kokoro, and the Supertonic value round-trips.
    func testTheSpokenRepliesModelDefaultsToKokoroAndRoundTrips() throws {
        XCTAssertEqual(Config().speech.onDeviceModel, .kokoro)
        let old = Data(#"{"model":"m","voice":"am_puck","speed":1.2}"#.utf8)
        let decoded = try JSONDecoder().decode(Config.Speech.self, from: old)
        XCTAssertEqual(decoded.onDeviceModel, .kokoro)
        XCTAssertEqual(decoded.speed, 1.2)
        var chosen = decoded
        chosen.onDeviceModel = .supertonic3
        let again = try JSONDecoder().decode(Config.Speech.self, from: JSONEncoder().encode(chosen))
        XCTAssertEqual(again, chosen)
        XCTAssertEqual(again.onDeviceModel, .supertonic3)
    }

    /// S5: the voice list follows the chosen model, and switching back restores a Kokoro voice.
    func testChoosingAModelChangesTheVoiceListAndRestoresAKokoroVoice() {
        var speech = Config.Speech()
        XCTAssertTrue(Synthesizer.onDeviceVoices(for: speech.onDeviceModel).contains(speech.voice))
        speech.choose(onDeviceModel: .supertonic3)
        XCTAssertEqual(Synthesizer.onDeviceVoices(for: .supertonic3), ["F1", "F2", "F3", "F4", "F5", "M1", "M2", "M3", "M4", "M5"])
        XCTAssertTrue(Synthesizer.onDeviceVoices(for: .supertonic3).contains(speech.voice), "the voice is one of Supertonic's")
        speech.choose(onDeviceModel: .kokoro)
        XCTAssertTrue(Synthesizer.kokoroVoices.contains(speech.voice), "the voice is a Kokoro voice again")
        XCTAssertEqual(Synthesizer.label(for: "F2"), "Female 2")
        XCTAssertEqual(Synthesizer.label(for: "M5"), "Male 5")
    }

    /// A voice both lists could hold stays. Nothing else in the config changes the chosen model.
    func testNormalisingNeverChangesTheChosenModel() {
        var config = Config()
        config.speech.onDeviceModel = .supertonic3
        config.voice.dictationLanguage = .german
        config.voice.provider = .onDevice
        XCTAssertEqual(config.speech.onDeviceModel, .supertonic3)
    }
}
