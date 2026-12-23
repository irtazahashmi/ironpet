#if canImport(WhisperKit)
import Foundation
import WhisperKit

/// Where one Whisper model lives on disk and how it is fetched. Each model has its own folder, so Remove deletes one model and the size on
/// disk counts only that one.
public struct WhisperModelStore: Sendable {
    /// The model in the catalog this store holds.
    public let model: SpeechModelID
    /// The folder name of the WhisperKit variant in `repository`.
    let variant: String
    /// The folder under `Application Support/IronPet` that holds the model and its tokenizer.
    let folderName: String
    /// A test points the store at a temp folder. Nil is `Application Support/IronPet/<folderName>`.
    var rootOverride: URL?

    static let repository = "argmaxinc/whisperkit-coreml"

    /// The compressed Large v3 Turbo in argmaxinc's Core ML repository, about 630 MB. Its folder keeps the name earlier versions used.
    public static let turbo = WhisperModelStore(model: .whisperTurbo, variant: "openai_whisper-large-v3-v20240930_turbo_632MB", folderName: "WhisperKit")
    /// The compressed full Large v3 (the 2024-09-30 weights), about 626 MB. It sits beside the turbo folder, not inside it.
    public static let largeV3 = WhisperModelStore(model: .whisperLargeV3, variant: "openai_whisper-large-v3-v20240930_626MB", folderName: "WhisperKit-large-v3")

    /// The store of a Whisper model, or nil for a model that is not a Whisper one.
    public static func store(for model: SpeechModelID) -> WhisperModelStore? {
        switch model {
        case .whisperTurbo: turbo
        case .whisperLargeV3: largeV3
        default: nil
        }
    }

    /// On macOS: `~/.ironpet/models/<folder>` (respecting `IRONPET_ROOT`). On iOS: `Application Support/IronPet/<folder>`.
    /// Core ML recompiles a model it cannot find compiled, so the files stay out of Caches.
    public var root: URL {
        if let rootOverride { return rootOverride }
        #if os(macOS)
        let envRoot = ProcessInfo.processInfo.environment["IRONPET_ROOT"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = (envRoot?.isEmpty == false) ? URL(fileURLWithPath: envRoot!, isDirectory: true)
            : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ironpet", isDirectory: true)
        return base.appendingPathComponent("models", isDirectory: true).appendingPathComponent(folderName, isDirectory: true)
        #else
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("IronPet", isDirectory: true).appendingPathComponent(folderName, isDirectory: true)
        #endif
    }

    private var hub: HubApiWrapper { HubApiWrapper(downloadBase: root) }

    /// The Core ML files, in the folder layout WhisperKit's downloader writes.
    var modelFolder: URL { hub.localRepoLocation(HubApiWrapper.Repo(id: Self.repository)).appendingPathComponent(variant, isDirectory: true) }

    /// Both models use the tokenizer of `openai/whisper-large-v3`, a separate repository. Fetching it at download time is what lets a
    /// load need no network.
    var tokenizerFile: URL { hub.localRepoLocation(HubApiWrapper.Repo(id: "openai/whisper-large-v3")).appendingPathComponent("tokenizer.json") }

    static let requiredFolders = ["AudioEncoder.mlmodelc", "MelSpectrogram.mlmodelc", "TextDecoder.mlmodelc"]

    /// Whether the model and the tokenizer are on disk, and the model is at least half its expected size, which a download cut short is not.
    public func isDownloaded() -> Bool {
        let fileManager = FileManager.default
        guard Self.requiredFolders.allSatisfy({ fileManager.fileExists(atPath: modelFolder.appendingPathComponent($0).path) }),
              fileManager.fileExists(atPath: tokenizerFile.path) else { return false }
        return FluidSpeechModelProvider.directoryBytes(modelFolder) >= SpeechModelCatalog.model(model).estimatedBytes / 2
    }

    public func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        try await download(progress: progress) { store, progress in
            _ = try await WhisperKit.download(variant: store.variant, downloadBase: store.root, from: Self.repository) { progress($0.fractionCompleted * 0.97) }
            _ = try await ModelUtilities.loadTokenizer(for: .largev3, tokenizerFolder: store.root)
        }
    }

    /// `fetch` does the network work. A test passes one that writes `.incomplete` files and then throws or waits to be cancelled.
    func download(progress: @escaping @Sendable (Double) -> Void,
                  fetch: (WhisperModelStore, @escaping @Sendable (Double) -> Void) async throws -> Void) async throws {
        progress(0)
        // A model that was whole before this run stays; anything else this run wrote is partial, whatever the size check says.
        let wasWhole = isDownloaded()
        do {
            try await fetch(self, progress)
            // A cancel that the downloader swallowed still counts as a cancel.
            try Task.checkCancellation()
        } catch {
            // A failed or cancelled download leaves `.incomplete` files and half a model. Neither is worth keeping.
            WhisperDownloadCleanup.clean(root: root, isWhole: wasWhole)
            throw error
        }
        WhisperDownloadCleanup.removeIncompleteFiles(in: root)
        progress(1)
    }

    /// Removes the leftovers of a download that did not finish, including one an earlier version left: the `.incomplete` files, and
    /// the whole folder when the model is not whole.
    public func cleanUp() { WhisperDownloadCleanup.clean(root: root, isWhole: isDownloaded()) }

    /// `cleanUp` for every Whisper model. The app calls it at launch.
    public static func cleanUpAll() { [turbo, largeV3].forEach { $0.cleanUp() } }

    public func remove() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    public func bytesOnDisk() -> Int64 { FluidSpeechModelProvider.directoryBytes(root) }
}

/// One Whisper model on this device, Large v3 Turbo or the full Large v3. It loads from the files its `WhisperModelStore` downloaded and
/// never fetches anything. It loads on first use or at `warmUp`, once for any number of callers, and stays loaded until `unload`.
public actor WhisperTranscriber: SpeechTranscribing {
    private var kit: WhisperKit?
    private var loading: Task<WhisperKit, Error>?
    private let onPreparing: @Sendable (Bool) -> Void
    private let store: WhisperModelStore

    /// `onPreparing` is called with true when a load starts and false when it ends. The first load of a model on a device includes Core
    /// ML's one-time compile, which takes a minute or more, and the app shows "Preparing Whisper for this device…" meanwhile.
    public init(store: WhisperModelStore = .turbo, onPreparing: @escaping @Sendable (Bool) -> Void = { _ in }) {
        self.store = store
        self.onPreparing = onPreparing
    }

    public func transcribe(samples: [Float]) async throws -> [TimedSegment] {
        try await transcribe(samples: samples, prompt: nil)
    }

    /// `prompt` goes to Whisper as its previous text, so the terms in it lean the spelling. The special tokens are dropped from it.
    public func transcribe(samples: [Float], prompt: String?) async throws -> [TimedSegment] {
        let kit = try await loadedKit()
        var promptTokens: [Int]?
        if let prompt, !prompt.isEmpty, let tokenizer = kit.tokenizer {
            promptTokens = tokenizer.encode(text: " " + prompt).filter { $0 < tokenizer.specialTokens.specialTokenBegin }
        }
        let options = DecodingOptions(task: .transcribe, language: nil, usePrefillPrompt: true,
                                      detectLanguage: true, skipSpecialTokens: true, withoutTimestamps: false,
                                      promptTokens: promptTokens)
        let results: [TranscriptionResult]
        do {
            results = try await kit.transcribe(audioArray: samples, decodeOptions: options)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw OnDeviceSpeechError.failed(error.localizedDescription)
        }
        return results.flatMap { result in
            Self.segments(result.segments.map { ($0.start, $0.end, $0.text, $0.noSpeechProb, $0.avgLogprob) }, detected: DictationLanguage(code: result.language))
        }
    }

    /// Turns Whisper's segments into transcript segments. Empty ones go, and Serbian that Whisper detected is written in Latin script.
    static func segments(_ raw: [(start: Float, end: Float, text: String, noSpeechProb: Float?, avgLogprob: Float?)], detected: DictationLanguage? = nil) -> [TimedSegment] {
        raw.compactMap { piece in
            var text = piece.text.trimmingCharacters(in: .whitespacesAndNewlines)
            // Whisper writes Serbian in Cyrillic, and the app writes it in Latin script.
            if detected == .serbian { text = SerbianScript.latin(text) }
            return text.isEmpty ? nil : TimedSegment(start: Double(piece.start), end: Double(max(piece.start, piece.end)), text: text,
                                                  noSpeechProb: piece.noSpeechProb.map(Double.init),
                                                  avgLogprob: piece.avgLogprob.map(Double.init), reportedLanguage: detected)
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
        let onPreparing = onPreparing, store = store
        let task = Task { () -> WhisperKit in
            onPreparing(true)
            defer { onPreparing(false) }
            return try await Self.load(store)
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

    private static func load(_ store: WhisperModelStore) async throws -> WhisperKit {
        guard store.isDownloaded() else { throw OnDeviceSpeechError.notSetUp }
        // `download: false` and a model folder keep WhisperKit off the network. The tokenizer is found under `tokenizerFolder`.
        let config = WhisperKitConfig(modelFolder: store.modelFolder.path, tokenizerFolder: store.root,
                                      verbose: false, logLevel: .none, prewarm: false, load: true, download: false)
        do {
            return try await WhisperKit(config)
        } catch {
            throw OnDeviceSpeechError.failed(error.localizedDescription)
        }
    }
}
#endif
