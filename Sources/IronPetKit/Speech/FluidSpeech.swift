#if canImport(FluidAudio)
import FluidAudio
import Foundation

/// Groups Parakeet's tokens into sentence-sized segments, so a meeting transcript has times to line up with. A segment ends at
/// sentence punctuation or at a pause of more than 0.8 seconds. Without token times the whole text is one segment.
public enum ParakeetSegmenter {
    public static func segments(text: String, timings: [TokenTiming], duration: TimeInterval) -> [TimedSegment] {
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

/// Parakeet Ultra on this device. The model loads from the files `FluidSpeechModelProvider` downloaded and never fetches anything, so a
/// phone with no network keeps working. It loads on first use or at `warmUp`, once for any number of callers, and stays loaded.
public actor ParakeetTranscriber: SpeechTranscribing {
    private var manager: AsrManager?
    private var loading: Task<AsrManager, Error>?
    private let version = AsrModelVersion.ultra

    public init() {}

    public func transcribe(samples: [Float]) async throws -> [TimedSegment] {
        let manager = try await loadedManager()
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        // Parakeet rejects audio shorter than one second, which a short dictation or the last meeting chunk can be. Silence pads it.
        let padded = samples.count < 16_000 ? samples + [Float](repeating: 0, count: 16_000 - samples.count) : samples
        let result = try await manager.transcribe(padded, decoderState: &state, language: nil)
        return ParakeetSegmenter.segments(text: result.text, timings: result.tokenTimings ?? [], duration: Double(samples.count) / 16_000)
    }

    public func warmUp() async throws { _ = try await loadedManager() }

    /// Drops the loaded model, so Remove can delete its files.
    public func unload() {
        loading?.cancel()
        loading = nil
        manager = nil
    }

    /// A call while the model loads joins that load, so a warm-up and a transcription never load it twice.
    private func loadedManager() async throws -> AsrManager {
        if let manager { return manager }
        if let loading { return try await loading.value }
        let version = version
        let task = Task { try await Self.load(version) }
        loading = task
        do {
            let loaded = try await task.value
            if loading == task { manager = loaded; loading = nil }
            return loaded
        } catch {
            if loading == task { loading = nil }
            throw error
        }
    }

    private static func load(_ version: AsrModelVersion) async throws -> AsrManager {
        guard AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: version), version: version) else { throw OnDeviceSpeechError.notSetUp }
        do {
            let models = try await AsrModels.loadFromCache(version: version)
            let loaded = AsrManager(config: .default)
            try await loaded.loadModels(models)
            return loaded
        } catch {
            throw OnDeviceSpeechError.failed(error.localizedDescription)
        }
    }
}

/// Kokoro, the voice the Mac reads replies with. The text is cleaned and cut into pieces the model takes, and the audio is joined.
public actor KokoroSynthesizer: SpeechSynthesizing {
    public static let voice = "af_heart"
    private var manager: KokoroAneManager?
    private var loading: Task<KokoroAneManager, Error>?
    private let speed: Double

    public init(speed: Double = 1.0) { self.speed = speed }

    /// Kokoro takes 510 phonemes in one pass and ordinary English makes fewer than three per character, so a third is the usual fit.
    static let maxPieceCharacters = KokoroAneConstants.maxPhonemeLength / 3

    public func synthesize(_ text: String) async throws -> Data {
        let manager = try await loadedManager()
        let voice = Self.voice, speed = Float(self.speed)
        do {
            return try await OnDeviceSynthesis.speak(
                text, limit: Self.maxPieceCharacters,
                synthesize: { try await manager.synthesize(text: $0, voice: voice, speed: speed) },
                healthCheck: { _ = try await manager.synthesize(text: "Hello there.", voice: voice, speed: speed) }).audio
        } catch let error as OnDeviceSpeechError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw OnDeviceSpeechError.failed(error.localizedDescription)
        }
    }

    public func warmUp() async throws { _ = try await loadedManager() }

    public func unload() async {
        loading?.cancel()
        loading = nil
        if let manager { await manager.cleanup() }
        manager = nil
    }

    /// A call while the model loads joins that load, so a warm-up and a reply never load it twice.
    private func loadedManager() async throws -> KokoroAneManager {
        if let manager { return manager }
        if let loading { return try await loading.value }
        let task = Task { try await Self.load() }
        loading = task
        do {
            let loaded = try await task.value
            if loading == task { manager = loaded; loading = nil }
            return loaded
        } catch {
            if loading == task { loading = nil }
            throw error
        }
    }

    private static func load() async throws -> KokoroAneManager {
        guard FluidSpeechModelProvider.speechFilesPresent() else { throw OnDeviceSpeechError.notSetUp }
        do {
            let loaded = KokoroAneManager(defaultVoice: voice, directory: FluidSpeechModelProvider.speechRoot)
            try await loaded.initialize()
            return loaded
        } catch {
            throw OnDeviceSpeechError.modelFailed(error.localizedDescription)
        }
    }
}

/// Downloads, checks and deletes the models in FluidAudio's own folders under Application Support, the folders the Mac uses. Whisper
/// The Whisper models are the exception: `WhisperModelStore` keeps each in its own folder. Supertonic-3 has its own folder inside FluidAudio's.
public struct FluidSpeechModelProvider: SpeechModelProviding {
    /// The Hugging Face commits the models are fetched from, so a change on a repository's `main` branch cannot alter what a release
    /// downloads. Raise them together with FluidAudio. Parakeet Ultra is not pinned: it follows FluidAudio's own revision.
    static let pinnedRevisions = [
        "FluidInference/kokoro-82m-coreml": "2a6fab11d9a58509115c37b56a82a1b3357893b9",
        SupertonicModelStore.repository: SupertonicModelStore.pinnedRevision,
    ]

    public init() { ModelRegistry.revisionOverrides.merge(Self.pinnedRevisions) { _, pinned in pinned } }

    private static var transcriptionDirectory: URL { AsrModels.defaultCacheDirectory(for: .ultra) }
    static var speechRoot: URL { MLModelConfigurationUtils.defaultModelsDirectory() }
    private static var speechDirectories: [URL] { ["kokoro-82m-coreml", "kokoro"].map { speechRoot.appendingPathComponent($0, isDirectory: true) } }

    static func speechFilesPresent() -> Bool { speechDirectories.allSatisfy { directoryBytes($0) > 0 } }

    public func isDownloaded(_ id: SpeechModelID) -> Bool {
        switch id {
        case .parakeetUltra: return AsrModels.modelsExist(at: Self.transcriptionDirectory, version: .ultra)
        case .kokoro: return Self.speechFilesPresent()
        case .speakerLabels: return Self.diarizerFilesPresent()
        case .whisperTurbo, .whisperLargeV3: return WhisperModelStore.store(for: id)!.isDownloaded()
        case .supertonic3: return SupertonicModelStore.isDownloaded()
        // Whisper Small runs only on a Windows or Linux server, through `ironpet-speech`. A Mac never has it.
        case .whisperSmall: return false
        }
    }

    /// FluidAudio keeps each model repo in `Application Support/FluidAudio/Models/<repo folder>`.
    static func diarizerFilesPresent() -> Bool {
        let repo = diarizerDirectory
        return ModelNames.OfflineDiarizer.requiredModels.allSatisfy { FileManager.default.fileExists(atPath: repo.appendingPathComponent($0).path) }
    }

    private static var diarizerDirectory: URL { OfflineDiarizerModels.defaultModelsDirectory().appendingPathComponent(Repo.diarizer.folderName) }

    public func download(_ id: SpeechModelID, progress: @escaping @Sendable (Double) -> Void) async throws {
        switch id {
        case .parakeetUltra:
            _ = try await AsrModels.download(version: .ultra) { progress($0.fractionCompleted) }
        case .kokoro:
            let manager = KokoroAneManager(defaultVoice: KokoroSynthesizer.voice, directory: Self.speechRoot)
            progress(0)
            // The manager has no progress callback, so the bar goes from empty to full around the one call.
            try await manager.initialize()
            await manager.cleanup()
            progress(1)
        case .speakerLabels:
            _ = try await OfflineDiarizerModels.load(progressHandler: { progress($0.fractionCompleted) })
        case .whisperTurbo, .whisperLargeV3:
            try await WhisperModelStore.store(for: id)!.download(progress: progress)
        case .supertonic3:
            try await SupertonicModelStore.download(progress: progress)
        case .whisperSmall:
            throw OnDeviceSpeechError.failed("Whisper Small is for a Windows or Linux server.")
        }
    }

    public func remove(_ id: SpeechModelID) throws {
        let folders = Self.folders(id)
        for folder in folders where FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
    }

    public func bytesOnDisk(_ id: SpeechModelID) -> Int64 {
        Self.folders(id).reduce(0) { $0 + Self.directoryBytes($1) }
    }

    private static func folders(_ id: SpeechModelID) -> [URL] {
        switch id {
        case .parakeetUltra: return [transcriptionDirectory]
        case .kokoro: return speechDirectories
        case .speakerLabels: return [diarizerDirectory]
        case .whisperTurbo, .whisperLargeV3: return [WhisperModelStore.store(for: id)!.root]
        case .supertonic3: return [SupertonicModelStore.folder]
        case .whisperSmall: return []
        }
    }

    static func directoryBytes(_ url: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in walker {
            guard let values = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}
#endif
