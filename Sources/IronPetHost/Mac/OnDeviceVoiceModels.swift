import FluidAudio
import Foundation
import IronPetCore
import IronPetKit

/// The two models that let voice run on this Mac: one transcribes, one speaks. Each downloads on its own with its own progress, so the
/// Settings pane and the onboarding Voice step can show both and wait for `isReady`. A download starts only when a caller asks, and the
/// caller shows `estimatedBytes` first. FluidAudio keeps a `.partial` file per file and resumes it with a byte range, so a download
/// that failed or was interrupted continues from what is on disk when `download` runs again.
@MainActor
package final class OnDeviceVoiceModels: ObservableObject {
    package enum Kind: String, CaseIterable, Identifiable {
        case transcription, speech, whisper, whisperLargeV3, supertonic
        package var id: String { rawValue }

        /// The catalog entry that describes the model: its description, languages, grades, speed and size.
        package var modelID: SpeechModelID {
            switch self {
            case .transcription: .parakeetUltra
            case .speech: .kokoro
            case .whisper: .whisperTurbo
            case .whisperLargeV3: .whisperLargeV3
            case .supertonic: .supertonic3
            }
        }

        /// What the row shows. The Mac runs Parakeet v3, so its row shows the v3 numbers and not the iPhone's Ultra ones.
        package var model: SpeechModel { self == .transcription ? SpeechModelCatalog.macParakeet : SpeechModelCatalog.model(modelID) }

        /// Whether voice needs the model to run. The others are optional and download only from their own row.
        package var isOptional: Bool { self == .whisper || self == .whisperLargeV3 || self == .supertonic }

        /// Whether the model is a Whisper one, so it is a speech-to-text engine the user can choose.
        package var isWhisper: Bool { self == .whisper || self == .whisperLargeV3 }

        package var title: String {
            switch self {
            case .transcription: "Speech to text"
            case .speech: "Text to speech"
            case .whisper, .whisperLargeV3: "Speech to text, optional"
            case .supertonic: "Text to speech, optional"
            }
        }

        /// The model's name, the same one the engine picker shows.
        package var modelName: String { self == .transcription ? SpeechModelCatalog.macParakeet.name : model.name }

        /// The models voice needs to run. Whisper is optional: Parakeet transcribes without it.
        package static let required: [Kind] = [.transcription, .speech]
    }

    package enum State: Equatable {
        case notDownloaded
        case downloading(fraction: Double)
        case ready
        case failed(String)
    }

    /// Moves Kokoro out of `~/.cache` before the first check of the files, so an existing download counts as downloaded.
    package static let shared: OnDeviceVoiceModels = {
        migrateLegacySpeechFiles()
        WhisperModelStore.cleanUpAll()
        return OnDeviceVoiceModels()
    }()

    /// What each download fetches, rounded. Shown before anything is downloaded; the size on disk replaces it afterwards.
    package nonisolated static func estimatedBytes(_ kind: Kind) -> Int64 {
        switch kind {
        case .transcription: SpeechModelCatalog.macParakeet.estimatedBytes
        case .speech, .whisper, .whisperLargeV3, .supertonic: SpeechModelCatalog.model(kind.modelID).estimatedBytes
        }
    }

    /// Whether this Mac can run the models. FluidAudio's Core ML models need Apple silicon.
    package static var isSupported: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    /// The Hugging Face commits the models are fetched from, so a change on the repository's `main` branch cannot alter what a
    /// release of ironpet downloads. Raise them together with FluidAudio.
    package static let pinnedRevisions = [
        "FluidInference/parakeet-tdt-0.6b-v3-coreml": "7dd20fe6b1797d35f5e3307e8b1732d9a178edfe",
        "FluidInference/kokoro-82m-coreml": "2a6fab11d9a58509115c37b56a82a1b3357893b9",
        SupertonicModelStore.repository: SupertonicModelStore.pinnedRevision,
    ]

    /// Applies `pinnedRevisions` to FluidAudio's registry. Runs before any download or load.
    package nonisolated static func pinRevisions() {
        ModelRegistry.revisionOverrides.merge(pinnedRevisions) { _, pinned in pinned }
    }

    package static let missingFilesMessage = "The download finished but the model files are not on disk. Try again."

    package static let unsupportedMessage = "On-device voice needs a Mac with Apple silicon. Use a speech server instead."

    @Published package private(set) var states: [Kind: State]
    /// True while Whisper loads. The first load on a Mac includes Core ML's compile, which takes a minute or more.
    @Published package private(set) var whisperPreparing = false
    /// The desktop agent's live Parakeet is loading (compiling on a first run), so the Desktop agent section and the pill say "Preparing…".
    @Published package var desktopPreparing = false
    package static let whisperPreparingMessage = "Preparing Whisper for this device…"
    /// Downloads one model and reports progress from 0 to 1. Tests replace it.
    package var download: (Kind, @escaping @Sendable (Double) -> Void) async throws -> Void
    /// Whether a model's files are on disk. Tests replace it.
    package var filesPresent: (Kind) -> Bool
    /// Deletes a model's files. Tests replace it.
    package var deleteFiles: (Kind) throws -> Void
    /// The bytes a model uses on disk. Tests replace it.
    package var bytesOnDisk: (Kind) -> Int64
    private let defaults: UserDefaults
    private let engine: FluidSpeechEngine?
    private var tasks: [Kind: Task<Void, Never>] = [:]
    package private(set) var downloadCount = 0

    package init(defaults: UserDefaults = .standard,
         engine: FluidSpeechEngine? = FluidSpeechEngine(),
         download: @escaping (Kind, @escaping @Sendable (Double) -> Void) async throws -> Void = OnDeviceVoiceModels.fluidDownload,
         filesPresent: @escaping (Kind) -> Bool = OnDeviceVoiceModels.defaultFilesPresent,
         deleteFiles: @escaping (Kind) throws -> Void = OnDeviceVoiceModels.defaultDelete,
         bytesOnDisk: @escaping (Kind) -> Int64 = OnDeviceVoiceModels.defaultBytes) {
        Self.pinRevisions()
        self.defaults = defaults
        self.engine = engine
        self.download = download
        self.filesPresent = filesPresent
        self.deleteFiles = deleteFiles
        self.bytesOnDisk = bytesOnDisk
        var initial: [Kind: State] = [:]
        for kind in Kind.allCases {
            initial[kind] = defaults.bool(forKey: Self.readyKey(kind)) && filesPresent(kind) ? .ready : .notDownloaded
        }
        states = initial
        registerEngineIfReady()
        engine?.setPreparingHandler { [weak self] preparing in Task { @MainActor in self?.whisperPreparing = preparing } }
        if let engine {
            Task { await engine.setModelFailedHandler { [weak self] id, message in Task { @MainActor in self?.markSpeechFailed(message, kind: id == .supertonic3 ? .supertonic : .speech) } } }
        }
    }

    /// A model that is on disk but cannot run, such as a truncated file. Settings shows it as failed, and Retry downloads it again.
    /// The ready flag is cleared so the next launch does not trust it, and the files are deleted so Retry fetches them whole.
    package func markSpeechFailed(_ message: String, kind: Kind = .speech) {
        guard state(kind) == .ready else { return }
        defaults.set(false, forKey: Self.readyKey(kind))
        states[kind] = .failed(message)
        // Kokoro and the last speech-to-text model are what voice needs, so the failure of either takes the engine away.
        dropEngineIfNotReady()
        try? deleteFiles(kind)
    }

    private static func readyKey(_ kind: Kind) -> String { "onDeviceVoiceReady." + kind.rawValue }

    package func state(_ kind: Kind) -> State { states[kind] ?? .notDownloaded }

    /// Checks the disk again. A model recorded as ready whose files are gone becomes not downloaded, and the stored flag is cleared.
    /// Running downloads are left alone. Settings and onboarding call this when they appear.
    package func refresh() {
        for kind in Kind.allCases {
            guard state(kind) == .ready, !filesPresent(kind) else { continue }
            defaults.set(false, forKey: Self.readyKey(kind))
            states[kind] = .notDownloaded
        }
        dropEngineIfNotReady()
    }

    /// True when Parakeet and Kokoro are downloaded. The onboarding Voice step waits for this, and the wake word needs it.
    package var isReady: Bool { Kind.required.allSatisfy { state($0) == .ready } }

    /// True when Parakeet is downloaded: the wake word, the desktop agent and live text need it. Voice input does not.
    package var parakeetReady: Bool { state(.transcription) == .ready }

    /// True when voice input can run: Kokoro and at least one speech-to-text model (Parakeet or a Whisper one) are downloaded. The
    /// engine is registered then. Which model transcribes is the user's choice, passed with each call, and a call whose model is not
    /// downloaded fails by naming it.
    package var voiceInputReady: Bool {
        state(.speech) == .ready && [Kind.transcription, .whisper, .whisperLargeV3].contains { state($0) == .ready }
    }

    package var isDownloading: Bool { Kind.allCases.contains { if case .downloading = state($0) { return true } else { return false } } }

    /// The two downloads as one fraction from 0 to 1, weighted by size.
    package var overallFraction: Double {
        let total = Kind.required.reduce(0.0) { $0 + Double(Self.estimatedBytes($1)) }
        let done = Kind.required.reduce(0.0) { sum, kind in
            switch state(kind) {
            case .ready: return sum + Double(Self.estimatedBytes(kind))
            case .downloading(let fraction): return sum + fraction * Double(Self.estimatedBytes(kind))
            default: return sum
            }
        }
        return total == 0 ? 0 : done / total
    }

    package var totalBytesOnDisk: Int64 { Kind.allCases.reduce(0) { $0 + bytesOnDisk($1) } }

    /// Starts the downloads of every model voice needs that is not ready or already downloading. Failed ones start again and resume.
    /// Whisper downloads only from its own row.
    package func downloadAll() {
        for kind in Kind.required { download(kind) }
    }

    package func download(_ kind: Kind) {
        guard Self.isSupported else {
            states[kind] = .failed(Self.unsupportedMessage)
            return
        }
        switch state(kind) {
        case .ready, .downloading: return
        case .notDownloaded, .failed: break
        }
        states[kind] = .downloading(fraction: 0)
        tasks[kind] = Task { [weak self] in
            guard let self else { return }
            do {
                downloadCount += 1
                try await GraphicsFootprint.track("models.download") { try await download(kind) { fraction in
                    Task { @MainActor [weak self] in
                        if case .downloading = self?.state(kind) { self?.states[kind] = .downloading(fraction: min(1, max(0, fraction))) }
                    }
                } }
                try Task.checkCancellation()
                // A download that returns without error but leaves no files must not count as done.
                guard filesPresent(kind) else {
                    defaults.set(false, forKey: Self.readyKey(kind))
                    states[kind] = .failed(Self.missingFilesMessage)
                    tasks[kind] = nil
                    return
                }
                defaults.set(true, forKey: Self.readyKey(kind))
                states[kind] = .ready
                registerEngineIfReady()
            } catch is CancellationError {
                states[kind] = .notDownloaded
            } catch {
                defaults.set(false, forKey: Self.readyKey(kind))
                states[kind] = .failed(error.localizedDescription)
            }
            tasks[kind] = nil
        }
    }

    /// Stops a running download. The partial files stay, so the next download resumes.
    package func cancel() {
        for task in tasks.values { task.cancel() }
    }

    /// Stops the running download of one model, as the Cancel button on its row does.
    package func cancel(_ kind: Kind) { tasks[kind]?.cancel() }

    /// Deletes both models and frees their disk space. Voice then shows as not set up.
    package func removeAll() async {
        cancel()
        for task in tasks.values { await task.value }
        OnDeviceSpeech.shared.engine = nil
        OnDeviceSpeech.shared.missing = .notSetUp
        await engine?.unload()
        for kind in Kind.allCases {
            defaults.set(false, forKey: Self.readyKey(kind))
            do {
                try deleteFiles(kind)
                states[kind] = .notDownloaded
            } catch {
                states[kind] = .failed("Could not delete the files: \(error.localizedDescription)")
            }
        }
    }

    /// Deletes Whisper's files after its loaded copy is dropped. Parakeet and Kokoro stay.
    package func removeWhisper() async { await remove(.whisper) }
    package func removeWhisperLargeV3() async { await remove(.whisperLargeV3) }

    /// Deletes Supertonic-3's files after its loaded copy is dropped. Kokoro stays, and so does the user's choice of model.
    package func removeSupertonic() async { await remove(.supertonic) }

    /// Deletes one model's files after its loaded copy is dropped. Nothing else changes: the user's choice keeps naming the model, so
    /// the pickers say that no model is set and voice fails with "not set up" until it is downloaded again or another is picked.
    /// Kokoro and the last speech-to-text model are what voice needs to run, so deleting either also takes the engine away.
    package func remove(_ kind: Kind) async {
        tasks[kind]?.cancel()
        if let task = tasks[kind] { await task.value }
        if state(kind) == .ready {
            states[kind] = .notDownloaded
            dropEngineIfNotReady()
        }
        if kind.isOptional {
            if kind.isWhisper { await engine?.unloadTranscribers() } else { await engine?.unloadSpeakers() }
        } else {
            await engine?.unload()
        }
        defaults.set(false, forKey: Self.readyKey(kind))
        do {
            try deleteFiles(kind)
            states[kind] = .notDownloaded
        } catch {
            states[kind] = .failed("Could not delete the files: \(error.localizedDescription)")
        }
    }

    /// The row of the engine `model` names.
    package static func kind(of model: SpeechModelID) -> Kind {
        switch model {
        case .whisperTurbo: .whisper
        case .whisperLargeV3: .whisperLargeV3
        default: .transcription
        }
    }

    /// Loads the engine `model` names, so the first dictation does not wait for it. Does nothing when its files are missing, and a load
    /// that fails is tried again by the next call. Runs a short silent clip afterwards, because Core ML specialises a model on its first run.
    package func warmUp(model: SpeechModelID) async {
        let kind: Kind = Self.kind(of: model)
        guard let engine, Self.isSupported, state(kind) == .ready else { return }
        let start = ContinuousClock.now
        do {
            try await engine.warmUp(model: model)
            _ = try? await engine.transcribe(samples: [Float](repeating: 0, count: 16_000), model: model)
            NSLog("ironpet: voice model %@ ready in %d ms", model.rawValue, Int(start.duration(to: .now) / .milliseconds(1)))
        } catch {
            NSLog("ironpet: voice model %@ did not warm up: %@", model.rawValue, error.localizedDescription)
        }
    }

    /// The text-to-speech models the picker offers: the downloaded ones, and the chosen one so the picker always shows it. Kokoro comes
    /// first. Nothing here picks a model. A chosen model that is not downloaded stays chosen and fails with "not set up".
    package func speechChoices(chosen: SpeechModelID) -> [SpeechModelID] {
        [SpeechModelID.kokoro, .supertonic3].filter { id in
            id == chosen || state(id == .kokoro ? .speech : .supertonic) == .ready
        }
    }

    /// The speech-to-text models the picker offers: the downloaded ones, and the chosen one so the picker always shows it. Parakeet comes
    /// first. A chosen model that is not downloaded stays chosen, and dictation then fails with "not set up".
    package func transcriptionChoices(chosen: SpeechModelID) -> [SpeechModelID] {
        [SpeechModelID.parakeetUltra, .whisperTurbo, .whisperLargeV3].filter { id in
            id == chosen || state(Self.kind(of: id)) == .ready
        }
    }

    /// The state of the model a choice names.
    package func state(of model: SpeechModelID) -> State {
        switch model {
        case .kokoro: state(.speech)
        case .supertonic3: state(.supertonic)
        default: state(Self.kind(of: model))
        }
    }

    /// Frees the text-to-speech model that is not `model`, after the user switched.
    package func speechModelChosen(_ model: SpeechModelID) async { await engine?.releaseSpeech(except: model) }

    /// Shows a state without downloading anything. Used by the rendered previews.
    package func setStatesForPreview(_ new: [Kind: State]) { states = new }

    /// Waits for running downloads. For tests.
    package func waitForDownloads() async {
        for task in tasks.values { await task.value }
    }

    /// Called when Parakeet and Kokoro are on disk and the engine is registered. The Mac app uses it to start the wake word listener.
    package var engineReady: (() -> Void)?

    /// Lets `Transcriber` and `Synthesizer` use the models once Kokoro and a speech-to-text model are on disk. The wake word is told
    /// only when Parakeet is there too.
    private func registerEngineIfReady() {
        OnDeviceSpeech.shared.missing = state(.speech) == .ready ? .needsTranscriptionModel : .notSetUp
        guard voiceInputReady, let engine else { return }
        OnDeviceSpeech.shared.engine = engine
        if isReady { engineReady?() }
    }

    /// Takes the engine away when voice input can no longer run, and says which model is missing for the next request.
    private func dropEngineIfNotReady() {
        OnDeviceSpeech.shared.missing = state(.speech) == .ready ? .needsTranscriptionModel : .notSetUp
        guard !voiceInputReady else { return }
        OnDeviceSpeech.shared.engine = nil
    }

    // MARK: FluidAudio

    private nonisolated static var transcriptionDirectory: URL { AsrModels.defaultCacheDirectory(for: .v3) }
    /// The folder FluidAudio gets for Kokoro: the one Parakeet uses, `~/Library/Application Support/FluidAudio/Models`. FluidAudio adds
    /// the model folder and the grapheme-to-phoneme folder under it. Without it FluidAudio uses `~/.cache`, which cleanup tools wipe.
    package nonisolated static var speechRoot: URL { MLModelConfigurationUtils.defaultModelsDirectory() }

    /// Where FluidAudio kept the Kokoro files before ironpet passed a folder.
    package nonisolated static var legacySpeechRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/fluidaudio/Models", isDirectory: true)
    }

    package nonisolated static let speechFolderNames = ["kokoro-82m-coreml", "kokoro"]

    /// The model folder, and the grapheme-to-phoneme folder beside it.
    package nonisolated static func speechDirectories(root: URL = speechRoot) -> [URL] {
        speechFolderNames.map { root.appendingPathComponent($0, isDirectory: true) }
    }

    private nonisolated static var speechDirectories: [URL] { speechDirectories() }

    /// Moves the Kokoro folders from the old `~/.cache` root to the new one, once. Nothing moves when the new root already has Kokoro
    /// files or the old folder is missing. A failed move is logged and the app starts anyway; Settings then offers the download.
    package nonisolated static func migrateLegacySpeechFiles(from legacy: URL = legacySpeechRoot, to root: URL = speechRoot) {
        let fileManager = FileManager.default
        let target = speechDirectories(root: root)
        guard !target.contains(where: { directoryBytes($0) > 0 }) else { return }
        let sources = speechFolderNames.map { legacy.appendingPathComponent($0, isDirectory: true) }.filter { fileManager.fileExists(atPath: $0.path) }
        guard !sources.isEmpty else { return }
        do {
            try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
            for source in sources {
                let destination = root.appendingPathComponent(source.lastPathComponent, isDirectory: true)
                if fileManager.fileExists(atPath: destination.path) { try fileManager.removeItem(at: destination) }
                try fileManager.moveItem(at: source, to: destination)
            }
        } catch {
            NSLog("ironpet: could not move the Kokoro files to Application Support: \(error.localizedDescription)")
        }
    }

    package nonisolated static func fluidDownload(_ kind: Kind, progress: @escaping @Sendable (Double) -> Void) async throws {
        switch kind {
        case .transcription:
            try await AsrModels.download(version: .v3) { progress($0.fractionCompleted) }
        case .whisper:
            try await WhisperModelStore.turbo.download(progress: progress)
        case .whisperLargeV3:
            try await WhisperModelStore.largeV3.download(progress: progress)
        case .supertonic:
            try await SupertonicModelStore.download(progress: progress)
        case .speech:
            let manager = KokoroAneManager(defaultVoice: "af_heart", directory: speechRoot)
            progress(0)
            // The manager has no progress callback, so report by the voice packs it fetches after the model itself.
            try await manager.initialize(preloadVoices: Set(Synthesizer.kokoroVoices))
            await manager.cleanup()
            progress(1)
        }
    }

    package nonisolated static func defaultFilesPresent(_ kind: Kind) -> Bool {
        switch kind {
        case .transcription: return AsrModels.modelsExist(at: transcriptionDirectory, version: .v3)
        case .speech: return speechFilesPresent()
        case .whisper: return WhisperModelStore.turbo.isDownloaded()
        case .whisperLargeV3: return WhisperModelStore.largeV3.isDownloaded()
        case .supertonic: return SupertonicModelStore.isDownloaded()
        }
    }

    package nonisolated static func speechFilesPresent() -> Bool {
        speechDirectories.allSatisfy { directoryBytes($0) > 0 }
    }

    /// Whether the speech files look whole: none is empty, and together they are at least half of `estimatedBytes`. A download cut short
    /// leaves smaller or empty files, and Core ML then fails in a stage with an error that says nothing about the files.
    package nonisolated static func speechFilesIntact(in directories: [URL]? = nil) -> Bool {
        let directories = directories ?? speechDirectories
        var total: Int64 = 0
        for directory in directories {
            guard let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return false }
            for case let file as URL in walker {
                guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), values.isRegularFile == true else { continue }
                let size = Int64(values.fileSize ?? 0)
                if size == 0 { return false }
                total += size
            }
        }
        return total >= estimatedBytes(.speech) / 2
    }

    package nonisolated static func defaultDelete(_ kind: Kind) throws {
        try removeFolders(folders(kind))
    }

    private nonisolated static func folders(_ kind: Kind) -> [URL] {
        switch kind {
        case .transcription: [transcriptionDirectory]
        case .speech: speechDirectories
        case .whisper: [WhisperModelStore.turbo.root]
        case .whisperLargeV3: [WhisperModelStore.largeV3.root]
        case .supertonic: [SupertonicModelStore.folder]
        }
    }

    package nonisolated static func removeFolders(_ directories: [URL]) throws {
        for directory in directories where FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    package nonisolated static func defaultBytes(_ kind: Kind) -> Int64 {
        folders(kind).reduce(0) { $0 + directoryBytes($1) }
    }

    package nonisolated static func directoryBytes(_ url: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in walker {
            guard let values = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}
