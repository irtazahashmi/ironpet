import FluidAudio
import Foundation
import IronPetCore
import IronPetKit

/// The on-device speech models: Parakeet TDT 0.6B v3 for transcription, the same model the default mlx-audio server uses,
/// and Kokoro or Supertonic-3 for speech. Both load from the cache that `OnDeviceVoiceModels` filled and never fetch anything, so a Mac with
/// the network off keeps working. Each model loads on first use and stays loaded.
package actor FluidSpeechEngine: OnDeviceSpeechEngine {
    /// Kokoro and Supertonic-3. Speaking with one unloads the other, so only the model in use holds memory. Which one speaks is the
    /// user's choice, passed with each call, and nothing here picks one.
    private let speakers: SwitchingSynthesizer
    private let kokoro = MacKokoroVoice { NSLog("ironpet: on-device speech skipped a piece of %d characters: %@", $0, $1) }
    /// Parakeet and Whisper. Choosing one unloads the other, so only the engine in use holds memory.
    private let transcribers: SwitchingTranscriber

    /// Told when Whisper starts and stops loading, which includes Core ML's compile on its first run on this Mac.
    private let preparing = PreparingRelay()

    /// The same Parakeet the switcher holds. The wake word calls it directly, so a chunk never makes the switcher unload Whisper.
    private let parakeet = ParakeetV3Transcriber()

    package init(speakers: [SpeechModelID: any SpeechSynthesizing]? = nil) {
        let relay = preparing, parakeet = parakeet
        transcribers = SwitchingTranscriber(
            engines: [.parakeetUltra: parakeet, .whisperTurbo: WhisperTranscriber(onPreparing: { relay.report($0) }),
                      .whisperLargeV3: WhisperTranscriber(store: .largeV3, onPreparing: { relay.report($0) })],
            model: { .parakeetUltra })
        self.speakers = SwitchingSynthesizer(engines: speakers ?? [.kokoro: kokoro, .supertonic3: SupertonicSynthesizer()], model: { .kokoro })
    }

    package nonisolated func setPreparingHandler(_ handler: (@Sendable (Bool) -> Void)?) { preparing.handler = handler }

    /// Drops the loaded transcription models, so Remove can delete their files.
    package func unloadTranscribers() async { await transcribers.unload() }

    package func transcribe(samples: [Float], model: SpeechModelID) async throws -> [TimedSegment] {
        try await GraphicsFootprint.track("speech.transcribe") { try await transcribers.transcribe(samples: samples, using: try Self.usable(model)) }
    }

    package func transcribeForWakeWord(samples: [Float]) async throws -> [TimedSegment] {
        try await GraphicsFootprint.track("speech.wake-word") { try await parakeet.transcribe(samples: samples) }
    }

    package func warmUp(model: SpeechModelID) async throws {
        try await GraphicsFootprint.track("speech.warm-up") { try await transcribers.warmUp(using: try Self.usable(model)) }
    }

    /// The words in `samples`, from the Parakeet the wake word uses, for the desktop agent's live transcription. It never touches
    /// the switcher, so Whisper stays loaded.
    package func transcribeLive(samples: [Float]) async throws -> String {
        try await GraphicsFootprint.track("speech.live") { try await parakeet.transcribeText(samples: samples) }
    }

    /// Loads Parakeet and runs one decode, so the first live request does not wait. The first load on a Mac compiles the model.
    package func warmUpLive() async throws {
        try await GraphicsFootprint.track("speech.warm-up-live") {
            try await parakeet.warmUp()
            _ = try await parakeet.transcribeText(samples: [Float](repeating: 0, count: 16_000))
        }
    }

    /// The model the user chose. A Whisper model that is not downloaded fails with "not set up". It never falls back to Parakeet.
    private static func usable(_ model: SpeechModelID) throws -> SpeechModelID {
        guard let store = WhisperModelStore.store(for: model) else { return model }
        guard store.isDownloaded() else { throw OnDeviceSpeechError.modelNotDownloaded(model: SpeechModelCatalog.model(model).name) }
        return model
    }

    /// Called when a speech model cannot run, with the model and the reason, so Settings shows it as failed with Retry.
    private var onModelFailed: (@Sendable (SpeechModelID, String) -> Void)?

    package func setModelFailedHandler(_ handler: (@Sendable (SpeechModelID, String) -> Void)?) { onModelFailed = handler }

    /// Speaks with the model the user chose. A model that is not downloaded fails with "not set up". It never speaks with the other one.
    package func synthesize(_ text: String, voice: String, speed: Double, model: SpeechModelID) async throws -> Data {
        do {
            return try await GraphicsFootprint.track("speech.synthesize") { try await speakers.synthesize(text, voice: voice, speed: speed, using: model) }
        } catch let error as OnDeviceSpeechError {
            if case .modelFailed = error { await modelFailed(model, error) }
            throw error
        }
    }

    /// Frees the text-to-speech model that is no longer chosen.
    package func releaseSpeech(except model: SpeechModelID) async { await speakers.release(except: model) }

    /// Forgets the loaded model, so the next speech or a Retry loads it again, and tells the owner of the download state.
    private func modelFailed(_ model: SpeechModelID, _ error: OnDeviceSpeechError) async {
        await speakers.release(except: model == .kokoro ? .supertonic3 : .kokoro)
        onModelFailed?(model, error.errorDescription ?? "The speech model cannot run.")
    }

    /// Drops the loaded models so Remove can delete their files.
    package func unload() async {
        await transcribers.unload()
        await speakers.unload()
    }

    /// Drops the loaded speech models, so Remove can delete their files.
    package func unloadSpeakers() async { await speakers.unload() }

    /// Groups Parakeet's tokens into sentence-sized segments. The grouping is shared with the iPhone, in IronPetKit.
    package nonisolated static func segments(text: String, timings: [TokenTiming], duration: TimeInterval) -> [TimedSegment] {
        ParakeetSegmenter.segments(text: text, timings: timings, duration: duration)
    }
}

/// Parakeet TDT 0.6B v3, the Mac's default engine. It loads from the files `OnDeviceVoiceModels` downloaded, once, and stays loaded
/// until `unload`.
package actor ParakeetV3Transcriber: SpeechTranscribing {
    private var asr: AsrManager?

    package func transcribe(samples: [Float]) async throws -> [TimedSegment] {
        let manager = try await loadedASR(missing: .modelNotDownloaded(model: SpeechModelCatalog.macParakeet.name))
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        // Parakeet rejects audio shorter than one second, which a short dictation or the last meeting chunk can be. Silence pads it.
        let padded = samples.count < 16_000 ? samples + [Float](repeating: 0, count: 16_000 - samples.count) : samples
        let result = try await manager.transcribe(padded, decoderState: &state)
        return FluidSpeechEngine.segments(text: result.text, timings: result.tokenTimings ?? [], duration: Double(samples.count) / 16_000)
    }

    /// The text of `samples` alone, for live transcription: no tokens and no segments.
    package func transcribeText(samples: [Float]) async throws -> String {
        let manager = try await loadedASR(missing: .needsParakeet(feature: "Live text"))
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        let padded = samples.count < 16_000 ? samples + [Float](repeating: 0, count: 16_000 - samples.count) : samples
        return try await manager.transcribe(padded, decoderState: &state).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    package func warmUp() async throws { _ = try await loadedASR(missing: .modelNotDownloaded(model: SpeechModelCatalog.macParakeet.name)) }

    package func unload() async { asr = nil }

    /// `missing` is what to throw when Parakeet is not downloaded, so each caller names what needs it.
    private func loadedASR(missing: OnDeviceSpeechError) async throws -> AsrManager {
        if let asr { return asr }
        guard AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: .v3), version: .v3) else {
            throw missing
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

/// Kokoro on this Mac. The text is cleaned and cut into pieces the model takes, and the audio is joined. It loads from the files
/// `OnDeviceVoiceModels` downloaded, on first use, and stays loaded until `unload`.
package actor MacKokoroVoice: SpeechSynthesizing {
    private var manager: KokoroAneManager?
    private let logFailure: @Sendable (Int, String) -> Void

    package init(logFailure: @escaping @Sendable (Int, String) -> Void = { _, _ in }) { self.logFailure = logFailure }

    /// Characters per piece. The model takes 510 phonemes in one pass (`KokoroAneConstants.maxPhonemeLength`). Ordinary English makes
    /// fewer than three phonemes per character, so a third of that is the usual fit. Digits can make more, which is safe: FluidAudio
    /// splits a longer phoneme string itself. Pieces this size keep each pass short and a failure local to one piece.
    package nonisolated static let maxPieceCharacters = KokoroAneConstants.maxPhonemeLength / 3

    package func synthesize(_ text: String) async throws -> Data { try await synthesize(text, voice: "af_heart", speed: 1) }

    package func synthesize(_ text: String, voice: String, speed: Double) async throws -> Data {
        do {
            let manager = try await loadedKokoro()
            let result = try await OnDeviceSynthesis.speak(
                text, limit: Self.maxPieceCharacters,
                synthesize: { try await manager.synthesize(text: $0, voice: voice, speed: Float(speed)) },
                healthCheck: { _ = try await manager.synthesize(text: "Hello there.", voice: voice, speed: Float(speed)) })
            for failure in result.failures { logFailure(failure.length, failure.reason) }
            return result.audio
        } catch let error as OnDeviceSpeechError {
            if case .modelFailed = error { await unload() }
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw OnDeviceSpeechError.failed(error.localizedDescription)
        }
    }

    package func warmUp() async throws { _ = try await loadedKokoro() }

    package func unload() async {
        if let manager { await manager.cleanup() }
        manager = nil
    }

    private func loadedKokoro() async throws -> KokoroAneManager {
        if let manager { return manager }
        guard OnDeviceVoiceModels.speechFilesPresent() else { throw OnDeviceSpeechError.notSetUp }
        guard OnDeviceVoiceModels.speechFilesIntact() else { throw OnDeviceSpeechError.modelFailed("The model files are incomplete.") }
        do {
            let loaded = KokoroAneManager(defaultVoice: "af_heart", directory: OnDeviceVoiceModels.speechRoot)
            try await loaded.initialize()
            manager = loaded
            return loaded
        } catch {
            // The files are on disk but the model does not load: truncated or damaged.
            throw OnDeviceSpeechError.modelFailed(error.localizedDescription)
        }
    }
}
