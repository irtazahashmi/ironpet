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

    func synthesize(_ text: String, voice: String, speed: Double) async throws -> Data {
        let manager = try await loadedKokoro()
        do {
            return try await manager.synthesize(text: text, voice: voice, speed: Float(speed))
        } catch {
            throw OnDeviceSpeechError.failed(error.localizedDescription)
        }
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
        do {
            let manager = KokoroAneManager(defaultVoice: "af_heart")
            try await manager.initialize()
            kokoro = manager
            return manager
        } catch {
            throw OnDeviceSpeechError.failed(error.localizedDescription)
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
