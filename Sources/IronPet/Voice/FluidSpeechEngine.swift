import FluidAudio
import Foundation
import IronPetCore
import IronPetKit

/// The on-device speech models: Parakeet TDT 0.6B v3 for transcription, the same model the default mlx-audio server uses,
/// and Kokoro for speech. Both load from the cache that `OnDeviceVoiceModels` filled and never fetch anything, so a Mac with
/// the network off keeps working. Each model loads on first use and stays loaded.
actor FluidSpeechEngine: OnDeviceSpeechEngine {
    private var kokoro: KokoroAneManager?
    /// Parakeet and Whisper. Choosing one unloads the other, so only the engine in use holds memory.
    private let transcribers: SwitchingTranscriber

    /// Told when Whisper starts and stops loading, which includes Core ML's compile on its first run on this Mac.
    private let preparing = PreparingRelay()

    /// The same Parakeet the switcher holds. The wake word calls it directly, so a chunk never makes the switcher unload Whisper.
    private let parakeet = ParakeetV3Transcriber()

    init() {
        let relay = preparing, parakeet = parakeet
        transcribers = SwitchingTranscriber(
            engines: [.parakeetUltra: parakeet, .whisperTurbo: WhisperTranscriber(onPreparing: { relay.report($0) })],
            model: { .parakeetUltra })
    }

    nonisolated func setPreparingHandler(_ handler: (@Sendable (Bool) -> Void)?) { preparing.handler = handler }

    /// Drops the loaded transcription models, so Remove can delete their files.
    func unloadTranscribers() async { await transcribers.unload() }

    func transcribe(samples: [Float], model: SpeechModelID, language: DictationLanguage) async throws -> [TimedSegment] {
        try await transcribers.transcribe(samples: samples, language: language, using: Self.usable(model))
    }

    func transcribeForWakeWord(samples: [Float]) async throws -> [TimedSegment] {
        try await parakeet.transcribe(samples: samples, language: .automatic)
    }

    func warmUp(model: SpeechModelID) async throws { try await transcribers.warmUp(using: Self.usable(model)) }

    /// Whisper when it is downloaded, Parakeet otherwise, so a removed model never leaves dictation failing with "not set up".
    private static func usable(_ model: SpeechModelID) -> SpeechModelID {
        model == .whisperTurbo && !WhisperModelStore.isDownloaded() ? .parakeetUltra : model
    }

    /// Characters per piece. The model takes 510 phonemes in one pass (`KokoroAneConstants.maxPhonemeLength`). Ordinary English makes
    /// fewer than three phonemes per character, so a third of that is the usual fit. Digits can make more, which is safe: FluidAudio
    /// splits a longer phoneme string itself. Pieces this size keep each pass short and a failure local to one piece.
    nonisolated static let maxPieceCharacters = KokoroAneConstants.maxPhonemeLength / 3

    /// Called when the speech model cannot run, so Settings shows it as failed with Retry.
    private var onModelFailed: (@Sendable (String) -> Void)?

    func setModelFailedHandler(_ handler: (@Sendable (String) -> Void)?) { onModelFailed = handler }

    func synthesize(_ text: String, voice: String, speed: Double) async throws -> Data {
        do {
            let manager = try await loadedKokoro()
            let result = try await OnDeviceSynthesis.speak(
                text, limit: Self.maxPieceCharacters,
                synthesize: { try await manager.synthesize(text: $0, voice: voice, speed: Float(speed)) },
                healthCheck: { _ = try await manager.synthesize(text: "Hello there.", voice: voice, speed: Float(speed)) })
            for failure in result.failures {
                NSLog("ironpet: on-device speech skipped a piece of %d characters: %@", failure.length, failure.reason)
            }
            return result.audio
        } catch let error as OnDeviceSpeechError {
            if case .modelFailed = error { await modelFailed(error) }
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw OnDeviceSpeechError.failed(error.localizedDescription)
        }
    }

    /// Forgets the loaded model, so the next speech or a Retry loads it again, and tells the owner of the download state.
    private func modelFailed(_ error: OnDeviceSpeechError) async {
        if let kokoro { await kokoro.cleanup() }
        kokoro = nil
        onModelFailed?(error.errorDescription ?? "The speech model cannot run.")
    }

    /// Drops the loaded models so Remove can delete their files.
    func unload() async {
        await transcribers.unload()
        if let kokoro { await kokoro.cleanup() }
        kokoro = nil
    }

    private func loadedKokoro() async throws -> KokoroAneManager {
        if let kokoro { return kokoro }
        guard OnDeviceVoiceModels.speechFilesPresent() else { throw OnDeviceSpeechError.notSetUp }
        guard OnDeviceVoiceModels.speechFilesIntact() else { throw OnDeviceSpeechError.modelFailed("The model files are incomplete.") }
        do {
            let manager = KokoroAneManager(defaultVoice: "af_heart", directory: OnDeviceVoiceModels.speechRoot)
            try await manager.initialize()
            kokoro = manager
            return manager
        } catch {
            // The files are on disk but the model does not load: truncated or damaged.
            throw OnDeviceSpeechError.modelFailed(error.localizedDescription)
        }
    }

    /// Groups Parakeet's tokens into sentence-sized segments. The grouping is shared with the iPhone, in IronPetKit.
    nonisolated static func segments(text: String, timings: [TokenTiming], duration: TimeInterval) -> [TimedSegment] {
        ParakeetSegmenter.segments(text: text, timings: timings, duration: duration)
    }
}

/// Parakeet TDT 0.6B v3, the Mac's default engine. It loads from the files `OnDeviceVoiceModels` downloaded, once, and stays loaded
/// until `unload`.
actor ParakeetV3Transcriber: SpeechTranscribing {
    private var asr: AsrManager?

    func transcribe(samples: [Float], language: DictationLanguage) async throws -> [TimedSegment] {
        let manager = try await loadedASR()
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        // Parakeet rejects audio shorter than one second, which a short dictation or the last meeting chunk can be. Silence pads it.
        let padded = samples.count < 16_000 ? samples + [Float](repeating: 0, count: 16_000 - samples.count) : samples
        let result = try await manager.transcribe(padded, decoderState: &state)
        return FluidSpeechEngine.segments(text: result.text, timings: result.tokenTimings ?? [], duration: Double(samples.count) / 16_000)
    }

    func warmUp() async throws { _ = try await loadedASR() }

    func unload() async { asr = nil }

    private func loadedASR() async throws -> AsrManager {
        if let asr { return asr }
        guard AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: .v3), version: .v3) else {
            throw OnDeviceSpeechError.notSetUp
        }
        do {
            let models = try await AsrModels.loadFromCache(version: .v3)
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            asr = manager
            return manager
        } catch {
            throw OnDeviceSpeechError.failed(error.localizedDescription)
        }
    }
}
