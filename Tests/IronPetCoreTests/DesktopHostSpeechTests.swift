import XCTest
@testable import IronPetCore
import IronPetKit

/// How a Windows server reads the voice agent's recording: the models of its own computer when no voice key is set, and the sentence
/// that says what to do when none is downloaded (S10).
final class DesktopHostSpeechTests: XCTestCase {
    private struct FakeEngine: OnDeviceSpeechEngine {
        func transcribe(samples: [Float], model: SpeechModelID) async throws -> [TimedSegment] {
            [TimedSegment(start: 0, end: 1, text: "open the notes app")]
        }
        func synthesize(_ text: String, voice: String, speed: Double, model: SpeechModelID) async throws -> Data { Data() }
    }

    private func clip() -> Data {
        // A second of a tone, so the voice-activity check keeps the segment.
        WAV.encode((0..<16_000).map { Int16(8_000 * sin(Double($0) / 8)) })
    }

    private func config(provider: VoiceProvider) -> Config {
        var config = Config()
        config.voice.provider = provider
        return config
    }

    func testWithNoVoiceKeyTheModelsOfThisComputerReadTheClip() async throws {
        let speech = OnDeviceSpeech()
        speech.engine = FakeEngine()
        let key = VoiceKey(store: InMemorySecretStore())
        let text = try await DesktopHostSpeech.transcribe(clip(), config: config(provider: .onDevice), voiceKey: key, pickedKey: nil, onDevice: speech)
        XCTAssertEqual(text, "open the notes app")
    }

    func testWithNoModelAndNoVoiceKeyTheRequestSaysWhatToDo() async {
        let speech = OnDeviceSpeech()
        let key = VoiceKey(store: InMemorySecretStore())
        do {
            _ = try await DesktopHostSpeech.transcribe(clip(), config: config(provider: .onDevice), voiceKey: key, pickedKey: nil, onDevice: speech)
            XCTFail("expected a failure")
        } catch {
            XCTAssertEqual(error as? DesktopAgentRunnerError, .failed("Download a speech model in Settings, Models, or add a voice key."))
        }
    }

    func testASpeechServerChoiceWithNoAddressNamesTheSetting() async {
        var config = config(provider: .onDevice)
        config.desktopControl.speech = DesktopSpeechChoice(provider: .server, baseUrl: "", model: "")
        do {
            _ = try await DesktopHostSpeech.transcribe(clip(), config: config, voiceKey: VoiceKey(store: InMemorySecretStore()), pickedKey: nil, onDevice: OnDeviceSpeech())
            XCTFail("expected a failure")
        } catch {
            XCTAssertEqual(error as? DesktopAgentRunnerError, .failed("Set the speech server address in Settings, Desktop agent."))
        }
    }
}
