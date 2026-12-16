#if canImport(FluidAudio)
import FluidAudio
import Foundation
import NaturalLanguage

/// Where Supertonic-3 lives on disk and how it is fetched. It has its own folder inside FluidAudio's models folder, so Remove deletes
/// that folder and nothing of Kokoro or Parakeet.
public enum SupertonicModelStore {
    public static let repository = "FluidInference/supertonic-3-coreml"
    /// The Hugging Face commit the files are fetched from (`main` on 2026-12-13). Raise it together with FluidAudio.
    public static let pinnedRevision = "2b5b939dfa1bca362c5212dcafeb8aadde90b1bc"

    /// The int4 vector estimator in the three fixed-length builds that run on the Neural Engine. The synthesizer picks the smallest build
    /// that fits a piece. This is the build FluidAudio's published benchmark measures (Documentation/TTS/Benchmarks.md).
    static let vectorEstimator = Supertonic3VectorEstimator.aneBucketed(.int4)
    static let variant = "ane-int4"

    /// FluidAudio's models folder, `Application Support/FluidAudio/Models`, where Kokoro and Parakeet also live.
    public static var root: URL { MLModelConfigurationUtils.defaultModelsDirectory() }

    /// The folder FluidAudio writes the Supertonic files into.
    public static var folder: URL { root.appendingPathComponent(Repo.supertonic3.folderName, isDirectory: true) }

    /// The model bundles and the two companion files for the variant, and the ten voice presets.
    static var requiredFiles: Set<String> {
        ModelNames.Supertonic3.requiredFiles(veVariant: variant).union(Supertonic3Voice.allCases.map(\.fileName))
    }

    /// Whether every file is on disk and together they are at least half the expected size, which a download cut short is not.
    public static func isDownloaded() -> Bool {
        let fileManager = FileManager.default
        guard requiredFiles.allSatisfy({ fileManager.fileExists(atPath: folder.appendingPathComponent($0).path) }) else { return false }
        return FluidSpeechModelProvider.directoryBytes(folder) >= SpeechModelCatalog.model(.supertonic3).estimatedBytes / 2
    }

    public static func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        progress(0)
        ModelRegistry.revisionOverrides[repository] = pinnedRevision
        _ = try await Supertonic3ResourceDownloader.ensureModels(directory: root, veVariant: variant) { progress($0.fractionCompleted * 0.97) }
        for voice in Supertonic3Voice.allCases {
            _ = try await Supertonic3ResourceDownloader.downloadVoiceStyle(voice, directory: root)
        }
        progress(1)
    }

    public static func remove() throws {
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
    }

    public static func bytesOnDisk() -> Int64 { FluidSpeechModelProvider.directoryBytes(folder) }
}

/// The language tag Supertonic wants with every text. It describes the text it is given and never changes which model speaks. When the
/// text is too short or too mixed to tell, the tag is `na`, which Supertonic documents as language-agnostic.
public enum SupertonicLanguage {
    /// The ISO 639-1 codes Supertonic-3 accepts, as `NLLanguage` values.
    static let supported: [NLLanguage] = SpeechModelCatalog.model(.supertonic3).languages.map { NLLanguage(rawValue: $0) }

    public static func tag(for text: String) -> String {
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = supported
        recognizer.processString(text)
        guard let best = recognizer.dominantLanguage, recognizer.languageHypotheses(withMaximum: 1)[best] ?? 0 >= 0.5 else { return "na" }
        return best.rawValue
    }
}

/// Supertonic-3 on this device. It loads from the files `SupertonicModelStore` downloaded and never fetches anything. It loads on first
/// use or at `warmUp`, once for any number of callers, and stays loaded until `unload`.
public actor SupertonicSynthesizer: SpeechSynthesizing {
    public static let voices = Supertonic3Voice.allCases.map(\.rawValue)
    public static let defaultVoice = Supertonic3Voice.default.rawValue

    /// Supertonic degrades as a piece nears its 128-token window: FluidAudio measured 17.6 % WER on a 105-character piece and 0 % on a
    /// 71-character one (FluidAudio Documentation/TTS/Benchmarks.md, note c). Pieces of 70 characters stay in the clean range.
    static let maxPieceCharacters = 70

    private var manager: Supertonic3Manager?
    private var loading: Task<Supertonic3Manager, Error>?
    private var styles: [String: Supertonic3VoiceStyle] = [:]

    public init() {}

    public func synthesize(_ text: String) async throws -> Data { try await synthesize(text, voice: Self.defaultVoice, speed: 1) }

    public func synthesize(_ text: String, voice: String, speed: Double) async throws -> Data {
        let manager = try await loadedManager()
        let name = Supertonic3Voice(name: voice) ?? .default
        let style = try loadedStyle(name)
        let pace = Supertonic3Constants.defaultSpeed * Float(speed)
        do {
            return try await OnDeviceSynthesis.speak(
                text, limit: Self.maxPieceCharacters,
                synthesize: { piece in
                    let (samples, _) = try await manager.synthesize(text: piece, language: SupertonicLanguage.tag(for: piece), style: style, speed: pace)
                    return try Self.wav(samples)
                },
                healthCheck: {
                    let (samples, _) = try await manager.synthesize(text: "Hello there.", language: "en", style: style, speed: pace)
                    _ = try Self.wav(samples)
                }).audio
        } catch let error as OnDeviceSpeechError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw OnDeviceSpeechError.failed(error.localizedDescription)
        }
    }

    /// 44.1 kHz mono floats as a 16-bit WAV. No samples, or a non-finite one, is a failed piece and not silence.
    static func wav(_ samples: [Float]) throws -> Data {
        guard !samples.isEmpty, samples.allSatisfy(\.isFinite) else { throw OnDeviceSpeechError.failed("Supertonic returned no usable audio.") }
        return WAV.encode(samples.map { Int16(max(-1, min(1, $0)) * 32767) }, sampleRate: Supertonic3Constants.sampleRate)
    }

    public func warmUp() async throws { _ = try await loadedManager() }

    /// Drops the loaded model, so Remove can delete its files and the memory comes back.
    public func unload() async {
        loading?.cancel()
        loading = nil
        styles = [:]
        let old = manager
        manager = nil
        await old?.cleanup()
    }

    private func loadedStyle(_ voice: Supertonic3Voice) throws -> Supertonic3VoiceStyle {
        if let style = styles[voice.rawValue] { return style }
        do {
            let style = try Supertonic3VoiceStyle.load(from: SupertonicModelStore.folder.appendingPathComponent(voice.fileName))
            styles[voice.rawValue] = style
            return style
        } catch {
            throw OnDeviceSpeechError.modelFailed(error.localizedDescription)
        }
    }

    /// A call while the model loads joins that load, so a warm-up and a reply never load it twice.
    private func loadedManager() async throws -> Supertonic3Manager {
        if let manager { return manager }
        if let loading { return try await loading.value }
        let task = Task { try await Self.load() }
        loading = task
        do {
            let loaded = try await task.value
            // `unload` ran while this load was in flight. Keeping the result would leave a model loaded that Remove is about to delete.
            guard loading == task else {
                await loaded.cleanup()
                throw CancellationError()
            }
            manager = loaded
            loading = nil
            return loaded
        } catch {
            if loading == task { loading = nil }
            throw error
        }
    }

    private static func load() async throws -> Supertonic3Manager {
        guard SupertonicModelStore.isDownloaded() else { throw OnDeviceSpeechError.notSetUp }
        do {
            let loaded = Supertonic3Manager(directory: SupertonicModelStore.root, vectorEstimator: SupertonicModelStore.vectorEstimator)
            try await loaded.initialize()
            return loaded
        } catch {
            throw OnDeviceSpeechError.modelFailed(error.localizedDescription)
        }
    }
}
#endif
