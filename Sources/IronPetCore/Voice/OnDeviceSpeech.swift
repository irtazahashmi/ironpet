import Foundation
import IronPetKit

/// Where voice notes, dictation, spoken messages, meetings and spoken replies get their speech models from.
package enum VoiceProvider: String, Codable, CaseIterable, Equatable {
    /// An OpenAI-compatible server at `voice.baseUrl`, as before. This is the default, so a configured server keeps working.
    case server
    /// Models that ironpet downloads once and runs on this Mac, with no server and no network.
    case onDevice
}

/// The speech models that run on this machine. The Mac app supplies one that wraps Core ML models. Core only routes to it.
package protocol OnDeviceSpeechEngine: Sendable {
    /// Transcribes 16 kHz mono samples in the range -1 to 1 with the engine `model` names, which is Parakeet or Whisper. Segment times are
    /// seconds from the first sample. Choosing the other engine than the last call unloads the last one.
    func transcribe(samples: [Float], model: SpeechModelID) async throws -> [TimedSegment]
    /// Loads the engine `model` names, so the first `transcribe` does not wait for it.
    func warmUp(model: SpeechModelID) async throws
    /// Transcribes a wake word chunk. Always Parakeet, and it never unloads Whisper. This is a protocol requirement so that a call
    /// through `any OnDeviceSpeechEngine` reaches the engine's own version and not the default below.
    func transcribeForWakeWord(samples: [Float]) async throws -> [TimedSegment]
    /// Speaks `text` with the text-to-speech model `model` names, Kokoro or Supertonic-3, and returns a 16-bit PCM WAV. The model is the
    /// user's choice. When it is not downloaded the call throws `notSetUp`. It never speaks with the other model instead.
    func synthesize(_ text: String, voice: String, speed: Double, model: SpeechModelID) async throws -> Data
    /// Drops the loaded text-to-speech model that is not `model`, so a switch frees the old one's memory at once.
    func releaseSpeech(except model: SpeechModelID) async
}

extension OnDeviceSpeechEngine {
    package func transcribeForWakeWord(samples: [Float]) async throws -> [TimedSegment] {
        try await transcribe(samples: samples, model: .parakeetUltra)
    }

    package func warmUp(model: SpeechModelID) async throws {}
    package func releaseSpeech(except model: SpeechModelID) async {}
}

/// Holds the engine the app registered, so `Transcriber` and `Synthesizer` can route to it without knowing the Mac framework.
package final class OnDeviceSpeech: @unchecked Sendable {
    package static let shared = OnDeviceSpeech()

    private let lock = NSLock()
    private var registered: OnDeviceSpeechEngine?

    package init() {}

    /// The engine, or nil before the app registers one (tests, Linux).
    package var engine: OnDeviceSpeechEngine? {
        get { lock.withLock { registered } }
        set { lock.withLock { registered = newValue } }
    }

    /// Why there is no engine, said by the owner of the models. `notSetUp` until one says better.
    package var missing: OnDeviceSpeechError {
        get { lock.withLock { missingReason } }
        set { lock.withLock { missingReason = newValue } }
    }

    private var missingReason = OnDeviceSpeechError.notSetUp

    /// The engine when the models are ready. Throws `missing` (`notSetUp` by default) otherwise, so a request never silently goes to a server.
    package func requireEngine() throws -> OnDeviceSpeechEngine {
        guard let engine else { throw missing }
        return engine
    }
}

extension WAV {
    /// The samples of a 16-bit PCM WAV as floats in -1...1, or empty when `wav` is not one.
    package static func floatSamples(of wav: Data) -> [Float] {
        samples(of: wav).map { Float($0) / 32768 }
    }
}
