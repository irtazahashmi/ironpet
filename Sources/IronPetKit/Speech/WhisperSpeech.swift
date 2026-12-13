#if canImport(WhisperKit)
import Foundation
import WhisperKit

/// Where Whisper Large v3 Turbo lives on disk and how it is fetched. One folder holds everything, so Remove deletes one folder and
/// the size on disk counts all of it.
public enum WhisperModelStore {
    /// The compressed Large v3 Turbo in argmaxinc's Core ML repository, about 630 MB.
    static let variant = "openai_whisper-large-v3-v20240930_turbo_632MB"
    static let repository = "argmaxinc/whisperkit-coreml"

    /// `Application Support/IronPet/WhisperKit`. Core ML recompiles a model it cannot find compiled, so the files stay out of Caches.
    public static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("IronPet", isDirectory: true).appendingPathComponent("WhisperKit", isDirectory: true)
    }

    private static var hub: HubApiWrapper { HubApiWrapper(downloadBase: root) }

    /// The Core ML files, in the folder layout WhisperKit's downloader writes.
    static var modelFolder: URL { hub.localRepoLocation(HubApiWrapper.Repo(id: repository)).appendingPathComponent(variant, isDirectory: true) }

    /// The tokenizer is a separate repository (`openai/whisper-large-v3`). Fetching it at download time is what lets a load need no network.
    static var tokenizerFile: URL { hub.localRepoLocation(HubApiWrapper.Repo(id: "openai/whisper-large-v3")).appendingPathComponent("tokenizer.json") }

    static let requiredFolders = ["AudioEncoder.mlmodelc", "MelSpectrogram.mlmodelc", "TextDecoder.mlmodelc"]

    /// Whether the model and the tokenizer are on disk, and the model is at least half its expected size, which a download cut short is not.
    public static func isDownloaded() -> Bool {
        let fileManager = FileManager.default
        guard requiredFolders.allSatisfy({ fileManager.fileExists(atPath: modelFolder.appendingPathComponent($0).path) }),
              fileManager.fileExists(atPath: tokenizerFile.path) else { return false }
        return FluidSpeechModelProvider.directoryBytes(modelFolder) >= SpeechModelCatalog.model(.whisperTurbo).estimatedBytes / 2
    }

    public static func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        progress(0)
        _ = try await WhisperKit.download(variant: variant, downloadBase: root, from: repository) { progress($0.fractionCompleted * 0.97) }
        _ = try await ModelUtilities.loadTokenizer(for: .largev3, tokenizerFolder: root)
        progress(1)
    }

    public static func remove() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    public static func bytesOnDisk() -> Int64 { FluidSpeechModelProvider.directoryBytes(root) }
}

/// Whisper Large v3 Turbo on this device. It loads from the files `WhisperModelStore` downloaded and never fetches anything. It loads on
/// first use or at `warmUp`, once for any number of callers, and stays loaded until `unload`.
public actor WhisperTranscriber: SpeechTranscribing {
    private var kit: WhisperKit?
    private var loading: Task<WhisperKit, Error>?
    private let onPreparing: @Sendable (Bool) -> Void

    /// `onPreparing` is called with true when a load starts and false when it ends. The first load of a model on a device includes Core
    /// ML's one-time compile, which takes a minute or more, and the app shows "Preparing Whisper for this device…" meanwhile.
    public init(onPreparing: @escaping @Sendable (Bool) -> Void = { _ in }) { self.onPreparing = onPreparing }

    public func transcribe(samples: [Float], language: DictationLanguage) async throws -> [TimedSegment] {
        let kit = try await loadedKit()
        let options = DecodingOptions(task: .transcribe, language: language.whisperCode, usePrefillPrompt: true,
                                      detectLanguage: language.whisperCode == nil, skipSpecialTokens: true, withoutTimestamps: false)
        let results: [TranscriptionResult]
        do {
            results = try await kit.transcribe(audioArray: samples, decodeOptions: options)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw OnDeviceSpeechError.failed(error.localizedDescription)
        }
        return Self.segments(results.flatMap(\.segments).map { ($0.start, $0.end, $0.text) }, language: language)
    }

    /// Turns Whisper's segments into transcript segments. Empty ones go, and Serbian is written in Latin script.
    static func segments(_ raw: [(start: Float, end: Float, text: String)], language: DictationLanguage) -> [TimedSegment] {
        raw.compactMap { piece in
            var text = piece.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if language.writesLatin { text = SerbianScript.latin(text) }
            return text.isEmpty ? nil : TimedSegment(start: Double(piece.start), end: Double(max(piece.start, piece.end)), text: text)
        }
    }

    public func warmUp() async throws { _ = try await loadedKit() }

    /// Drops the loaded model, so Remove can delete its files and the memory comes back.
    public func unload() async {
        loading?.cancel()
        loading = nil
        let old = kit
        kit = nil
        await old?.unloadModels()
    }

    /// A call while the model loads joins that load, so a warm-up and a transcription never load it twice.
    private func loadedKit() async throws -> WhisperKit {
        if let kit { return kit }
        if let loading { return try await loading.value }
        let onPreparing = onPreparing
        let task = Task { () -> WhisperKit in
            onPreparing(true)
            defer { onPreparing(false) }
            return try await Self.load()
        }
        loading = task
        do {
            let loaded = try await task.value
            // `unload` ran while this load was in flight. Keeping the result would leave a model loaded that Remove is about to delete.
            guard loading == task else {
                await loaded.unloadModels()
                throw CancellationError()
            }
            kit = loaded
            loading = nil
            return loaded
        } catch {
            if loading == task { loading = nil }
            throw error
        }
    }

    private static func load() async throws -> WhisperKit {
        guard WhisperModelStore.isDownloaded() else { throw OnDeviceSpeechError.notSetUp }
        // `download: false` and a model folder keep WhisperKit off the network. The tokenizer is found under `tokenizerFolder`.
        let config = WhisperKitConfig(modelFolder: WhisperModelStore.modelFolder.path, tokenizerFolder: WhisperModelStore.root,
                                      verbose: false, logLevel: .none, prewarm: false, load: true, download: false)
        do {
            return try await WhisperKit(config)
        } catch {
            throw OnDeviceSpeechError.failed(error.localizedDescription)
        }
    }
}
#endif
