import Foundation
import IronPetKit
import Observation
import os

/// The speech models of a phone that runs on its own: what is downloaded, what is downloading and how far it got. The setup's Voice
/// step and Settings both show it. A download starts only when the user taps it, and the size is shown first.
@MainActor @Observable
final class SpeechModelsModel {
    enum State: Equatable {
        case notDownloaded
        case downloading(Double)
        case ready
        case failed(String)
    }

    private(set) var states: [SpeechModelID: State] = [:] {
        didSet {
            selection.whisperReady = states[.whisperTurbo] == .ready
            selection.largeV3Ready = states[.whisperLargeV3] == .ready
        }
    }
    @ObservationIgnored let provider: any SpeechModelProviding
    /// The transcription engines. Parakeet is the default. Choosing Whisper in Settings loads it on the next message and releases Parakeet.
    @ObservationIgnored let transcriber: SwitchingTranscriber
    @ObservationIgnored private let selection = EngineSelection()
    @ObservationIgnored let preparingRelay = PreparingRelay()
    /// True while Whisper loads. The first load on a device includes Core ML's one-time compile, which takes a minute or more.
    private(set) var whisperPreparing = false
    /// The text-to-speech models. The one the user chose in Settings speaks, and choosing the other unloads this one. Nothing picks a model
    /// from the text, and a model that is not downloaded fails as not set up. It never hands over to the other one.
    @ObservationIgnored let synthesizer: SwitchingSynthesizer
    /// Loads the downloaded models once per process, ahead of the first voice message.
    @ObservationIgnored private(set) lazy var warmup = SpeechWarmup(transcriber: transcriber, synthesizer: synthesizer, launchedAt: Self.launchedAt, log: { Self.logger.info("\($0, privacy: .public)") })
    /// Read first thing at launch (`PhoneCore`), so the time to a ready model counts from there.
    static let launchedAt = ContinuousClock.now
    private static let logger = Logger(subsystem: "com.ironpet.remote", category: "startup")
    @ObservationIgnored private var tasks: [SpeechModelID: Task<Void, Never>] = [:]

    init(provider: any SpeechModelProviding = SpeechModelsModel.makeProvider(), engines: [SpeechModelID: any SpeechTranscribing]? = nil,
         speakers: [SpeechModelID: any SpeechSynthesizing]? = nil) {
        self.provider = provider
        let selection = selection, relay = preparingRelay
        synthesizer = SwitchingSynthesizer(engines: speakers ?? [.kokoro: KokoroSynthesizer(), .supertonic3: SupertonicSynthesizer()], model: { selection.speech })
        transcriber = SwitchingTranscriber(
            engines: engines ?? [.parakeetUltra: ParakeetTranscriber(), .whisperTurbo: WhisperTranscriber(onPreparing: { relay.report($0) }),
                                   .whisperLargeV3: WhisperTranscriber(store: .largeV3, onPreparing: { relay.report($0) })],
            model: { selection.engine })
        refresh()
        relay.handler = { [weak self] preparing in Task { @MainActor in self?.whisperPreparing = preparing } }
    }

    /// The engine that transcribes the next message. Whisper counts only when it is downloaded, so a removed model cannot leave voice stuck.
    var engine: SpeechModelID { selection.engine }

    /// Tells the model which engine the user chose in Settings, and releases the other engine's memory at once, not at the next message.
    func choose(_ id: SpeechModelID) {
        selection.chosen = id
        Task { await transcriber.release(except: selection.engine) }
    }

    /// The text-to-speech model that reads the next reply, as the user chose it in Settings.
    var speechModel: SpeechModelID { selection.speech }

    /// Tells the model which text-to-speech model the user chose in Settings, and releases the other one's memory at once.
    func chooseSpeech(_ id: SpeechModelID) {
        selection.speech = id
        Task { await synthesizer.release(except: id) }
    }

    /// UI tests pass `--stub-speech-models`, so the setup can be walked in the simulator without fetching the real models.
    nonisolated static func makeProvider() -> any SpeechModelProviding {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--stub-speech-models") { return FixtureSpeechModels() }
        #endif
        return FluidSpeechModelProvider()
    }

    func state(_ id: SpeechModelID) -> State { states[id] ?? .notDownloaded }

    var transcriptionReady: Bool { state(engine) == .ready }
    /// Whether the chosen text-to-speech model is downloaded. It is the chosen one that counts, so a missing Supertonic never hands over to Kokoro.
    var speechReady: Bool { state(speechModel) == .ready }
    var speakerLabelsReady: Bool { state(.speakerLabels) == .ready }

    /// Reads the disk again. A model that was ready and whose files are gone becomes not downloaded. A running download is left alone.
    func refresh() {
        for model in SpeechModelCatalog.all {
            if case .downloading = state(model.id) { continue }
            states[model.id] = provider.isDownloaded(model.id) ? .ready : .notDownloaded
        }
    }

    func download(_ id: SpeechModelID) {
        switch state(id) {
        case .ready, .downloading: return
        case .notDownloaded, .failed: break
        }
        states[id] = .downloading(0)
        tasks[id] = Task { [weak self, provider] in
            do {
                try await provider.download(id) { fraction in
                    Task { @MainActor [weak self] in
                        if case .downloading = self?.state(id) { self?.states[id] = .downloading(min(1, max(0, fraction))) }
                    }
                }
                try Task.checkCancellation()
                // A download that returns and leaves no files must not count as done.
                self?.states[id] = provider.isDownloaded(id) ? .ready : .failed("The download finished but the model files are not on disk. Try again.")
            } catch is CancellationError {
                self?.states[id] = .notDownloaded
            } catch {
                self?.states[id] = .failed(error.localizedDescription)
            }
            self?.tasks[id] = nil
        }
    }

    /// Drops the loaded models, when "Keep voice ready" runs out. The next voice message, or the app in front, loads them again.
    func releaseModels() async {
        await transcriber.unload()
        await synthesizer.unload()
        await warmup.reset()
    }

    func cancel(_ id: SpeechModelID) { tasks[id]?.cancel() }

    /// Loads the downloaded models. The synthesizer loads only with `spokenReplies`, which holds memory a phone without them does not need.
    func warmUp(spokenReplies: Bool) async {
        await warmup.run(transcription: transcriptionReady, speech: spokenReplies && speechReady)
    }

    /// Whether the user is using the model right now. The chosen spoken replies model cannot be removed, so the choice never points at
    /// nothing. Pick the other model first, as on the Mac.
    func isInUse(_ id: SpeechModelID) -> Bool {
        SpeechModelCatalog.model(id).kind == .speech && id == speechModel
    }

    /// Deletes the model's files, after the loaded copy is dropped. Does nothing for the chosen spoken replies model.
    func remove(_ id: SpeechModelID) async {
        guard !isInUse(id) else { return }
        tasks[id]?.cancel()
        switch id {
        case .parakeetUltra, .whisperTurbo, .whisperLargeV3, .whisperSmall: await transcriber.unload()
        // Removing one text-to-speech model leaves the other one loaded and its files alone.
        case .kokoro: await synthesizer.release(except: .supertonic3)
        case .supertonic3: await synthesizer.release(except: .kokoro)
        case .speakerLabels: await synthesizer.unload()
        }
        await warmup.reset()
        do {
            try provider.remove(id)
            states[id] = .notDownloaded
        } catch {
            states[id] = .failed("Could not delete the files: \(error.localizedDescription)")
        }
    }

    /// Waits for running downloads. For tests.
    func waitForDownloads() async { for task in tasks.values { await task.value } }

    func sizeText(_ id: SpeechModelID) -> String {
        let bytes = state(id) == .ready ? max(provider.bytesOnDisk(id), 1) : SpeechModelCatalog.model(id).estimatedBytes
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// The engine the user chose and whether Whisper is downloaded, readable from the transcriber's actor.
final class EngineSelection: @unchecked Sendable {
    private let lock = NSLock()
    private var chosenModel = SpeechModelID.parakeetUltra
    private var whisperDownloaded = false
    private var largeV3Downloaded = false
    private var speechModel = SpeechModelID.kokoro

    /// The text-to-speech model the user chose. Only Settings changes it.
    var speech: SpeechModelID {
        get { lock.withLock { speechModel } }
        set { lock.withLock { speechModel = newValue } }
    }

    var chosen: SpeechModelID {
        get { lock.withLock { chosenModel } }
        set { lock.withLock { chosenModel = newValue } }
    }

    var whisperReady: Bool {
        get { lock.withLock { whisperDownloaded } }
        set { lock.withLock { whisperDownloaded = newValue } }
    }

    var largeV3Ready: Bool {
        get { lock.withLock { largeV3Downloaded } }
        set { lock.withLock { largeV3Downloaded = newValue } }
    }

    /// The Whisper model the user chose when it is on disk, Parakeet otherwise.
    var engine: SpeechModelID {
        lock.withLock {
            switch chosenModel {
            case .whisperTurbo where whisperDownloaded: .whisperTurbo
            case .whisperLargeV3 where largeV3Downloaded: .whisperLargeV3
            default: .parakeetUltra
            }
        }
    }
}
