import Foundation

/// The transcriber of the engine the user chose. It asks `model` at each call, so a change in Settings applies to the next message. When
/// the choice changes, the engine that is no longer chosen is unloaded, which frees its memory.
public actor SwitchingTranscriber: SpeechTranscribing {
    private let engines: [SpeechModelID: any SpeechTranscribing]
    private let model: @Sendable () -> SpeechModelID
    private var active: SpeechModelID?

    /// `engines` holds one transcriber per transcription model. A `model` that has no engine uses Parakeet's.
    public init(engines: [SpeechModelID: any SpeechTranscribing], model: @escaping @Sendable () -> SpeechModelID) {
        self.engines = engines
        self.model = model
    }

    public func transcribe(samples: [Float]) async throws -> [TimedSegment] {
        try await transcribe(samples: samples, using: model())
    }

    public func transcribe(samples: [Float], prompt: String?) async throws -> [TimedSegment] {
        try await select(model()).transcribe(samples: samples, prompt: prompt)
    }

    public func warmUp() async throws { try await warmUp(using: model()) }

    /// A call that names its engine, for a caller that holds the choice itself and has no closure to give.
    public func transcribe(samples: [Float], using chosen: SpeechModelID) async throws -> [TimedSegment] {
        try await select(chosen).transcribe(samples: samples)
    }

    public func warmUp(using chosen: SpeechModelID) async throws { try await select(chosen).warmUp() }

    /// Unloads every engine.
    public func unload() async {
        for engine in engines.values { await engine.unload() }
        active = nil
    }

    /// Unloads every engine but `chosen`, when the user switches engines, so the memory of the old one comes back before the next message.
    public func release(except chosen: SpeechModelID) async {
        for (id, engine) in engines where id != chosen { await engine.unload() }
        active = chosen
    }

    /// The engine for `chosen`. When the choice differs from the last call's, every other engine is unloaded first.
    private func select(_ chosen: SpeechModelID) async -> any SpeechTranscribing {
        let wanted = engines[chosen] != nil ? chosen : .parakeetUltra
        if let active, active != wanted {
            for (id, engine) in engines where id != wanted { await engine.unload() }
        }
        active = wanted
        return engines[wanted]!
    }
}

/// Passes "a model is preparing" from a transcriber to whoever shows it. The handler is set after the transcriber exists, so it sits
/// behind a lock.
public final class PreparingRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var current: (@Sendable (Bool) -> Void)?

    public init() {}

    public var handler: (@Sendable (Bool) -> Void)? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    public func report(_ preparing: Bool) { handler?(preparing) }
}
