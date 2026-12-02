import Foundation

/// Where voice notes, dictation, spoken messages, meetings and spoken replies get their speech models from.
package enum VoiceProvider: String, Codable, CaseIterable, Equatable {
    /// An OpenAI-compatible server at `voice.baseUrl`, as before. This is the default, so a configured server keeps working.
    case server
    /// Models that ironpet downloads once and runs on this Mac, with no server and no network.
    case onDevice
}

/// Why the on-device models cannot be used right now.
package enum OnDeviceSpeechError: LocalizedError, Equatable {
    case notSetUp
    case unsupported(String)
    case failed(String)
    /// The model itself cannot run, even on a short plain sentence. Its files are damaged or incomplete.
    case modelFailed(String)

    package var errorDescription: String? {
        switch self {
        case .notSetUp:
            return "On-device voice is not set up. Download the models in Settings, Voice."
        case .unsupported(let reason):
            return reason
        case .failed(let reason):
            return "On-device voice failed: \(reason)"
        case .modelFailed(let reason):
            return "The on-device speech model cannot run: \(reason). Download it again in Settings, Voice."
        }
    }
}

/// The speech models that run on this machine. The Mac app supplies one that wraps Core ML models. Core only routes to it.
package protocol OnDeviceSpeechEngine: Sendable {
    /// Transcribes 16 kHz mono samples in the range -1 to 1. Segment times are seconds from the first sample.
    func transcribe(samples: [Float]) async throws -> [TimedSegment]
    /// Speaks `text` and returns a 16-bit PCM WAV.
    func synthesize(_ text: String, voice: String, speed: Double) async throws -> Data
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

    /// The engine when the models are ready. Throws `notSetUp` otherwise, so a request never silently goes to a server.
    package func requireEngine() throws -> OnDeviceSpeechEngine {
        guard let engine else { throw OnDeviceSpeechError.notSetUp }
        return engine
    }
}

extension WAV {
    /// The samples of a 16-bit PCM WAV as floats in -1...1, or empty when `wav` is not one.
    package static func floatSamples(of wav: Data) -> [Float] {
        samples(of: wav).map { Float($0) / 32768 }
    }
}
