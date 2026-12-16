import Foundation

/// The synthesizer of the text-to-speech model the user chose. It asks `model` at each call, so a change in Settings applies to the next
/// reply. When the model differs from the last call's, the others are unloaded first, which frees their memory. Nothing here picks a
/// model: not by the language of the text, and not as a fallback when the chosen model is missing. A missing model fails as "not set up".
public actor SwitchingSynthesizer: SpeechSynthesizing {
    private let engines: [SpeechModelID: any SpeechSynthesizing]
    private let model: @Sendable () -> SpeechModelID
    private var active: SpeechModelID?

    /// `engines` holds one synthesizer per text-to-speech model. `model` is read at each call.
    public init(engines: [SpeechModelID: any SpeechSynthesizing], model: @escaping @Sendable () -> SpeechModelID) {
        self.engines = engines
        self.model = model
    }

    public func synthesize(_ text: String) async throws -> Data { try await select(model()).synthesize(text) }

    public func synthesize(_ text: String, voice: String, speed: Double) async throws -> Data {
        try await select(model()).synthesize(text, voice: voice, speed: speed)
    }

    /// A call that names its model, for a caller that holds the choice itself.
    public func synthesize(_ text: String, voice: String, speed: Double, using chosen: SpeechModelID) async throws -> Data {
        try await select(chosen).synthesize(text, voice: voice, speed: speed)
    }

    public func warmUp() async throws { try await select(model()).warmUp() }

    public func warmUp(using chosen: SpeechModelID) async throws { try await select(chosen).warmUp() }

    /// Unloads every engine.
    public func unload() async {
        for engine in engines.values { await engine.unload() }
        active = nil
    }

    /// Unloads the engines but `chosen`, when the user switches models, so the old one's memory comes back before the next reply.
    public func release(except chosen: SpeechModelID) async {
        for (id, engine) in engines where id != chosen { await engine.unload() }
        active = chosen
    }

    private func select(_ chosen: SpeechModelID) async throws -> any SpeechSynthesizing {
        guard let engine = engines[chosen] else { throw OnDeviceSpeechError.notSetUp }
        if let active, active != chosen {
            for (id, other) in engines where id != chosen { await other.unload() }
        }
        active = chosen
        return engine
    }
}
