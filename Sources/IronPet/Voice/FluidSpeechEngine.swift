import FluidAudio
import Foundation
import IronPetCore

/// The on-device speech models: Parakeet TDT 0.6B v3 for transcription, the same model the default mlx-audio server uses,
/// and Kokoro for speech. Both load from the cache that `OnDeviceVoiceModels` filled and never fetch anything, so a Mac with
/// the network off keeps working. Each model loads on first use and stays loaded.
actor FluidSpeechEngine: OnDeviceSpeechEngine {
    private var asr: AsrManager?
    private var kokoro: KokoroAneManager?

    func transcribe(samples: [Float]) async throws -> [TimedSegment] {
        let manager = try await loadedASR()
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        // Parakeet rejects audio shorter than one second, which a short dictation or the last meeting chunk can be. Silence pads it.
        let padded = samples.count < 16_000 ? samples + [Float](repeating: 0, count: 16_000 - samples.count) : samples
        let result = try await manager.transcribe(padded, decoderState: &state)
        return Self.segments(text: result.text, timings: result.tokenTimings ?? [], duration: Double(samples.count) / 16_000)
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
        asr = nil
        if let kokoro { await kokoro.cleanup() }
        kokoro = nil
    }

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

    /// Groups Parakeet's tokens into sentence-sized segments, so a meeting transcript has times to line up with. A segment ends at
    /// sentence punctuation or at a pause of more than 0.8 seconds. Without token times the whole text is one segment.
    nonisolated static func segments(text: String, timings: [TokenTiming], duration: TimeInterval) -> [TimedSegment] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard !timings.isEmpty else { return [TimedSegment(start: 0, end: duration, text: trimmed)] }
        var result: [TimedSegment] = []
        var words = ""
        var start = timings[0].startTime
        var end = start
        func flush() {
            let line = words.trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty { result.append(TimedSegment(start: start, end: max(start, end), text: line)) }
            words = ""
        }
        for token in timings {
            if !words.isEmpty, token.startTime - end > 0.8 { flush() }
            if words.isEmpty { start = token.startTime }
            words += token.token.replacingOccurrences(of: "\u{2581}", with: " ")
            end = token.endTime
            if let last = token.token.last, ".?!".contains(last) { flush() }
        }
        flush()
        return result
    }
}
