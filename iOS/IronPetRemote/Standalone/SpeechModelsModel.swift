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

    private(set) var states: [SpeechModelID: State] = [:]
    @ObservationIgnored let provider: any SpeechModelProviding
    @ObservationIgnored let transcriber = ParakeetTranscriber()
    @ObservationIgnored let synthesizer = KokoroSynthesizer()
    /// Loads the downloaded models once per process, ahead of the first voice message.
    @ObservationIgnored private(set) lazy var warmup = SpeechWarmup(transcriber: transcriber, synthesizer: synthesizer, launchedAt: Self.launchedAt, log: { Self.logger.info("\($0, privacy: .public)") })
    /// Read first thing at launch (`PhoneCore`), so the time to a ready model counts from there.
    static let launchedAt = ContinuousClock.now
    private static let logger = Logger(subsystem: "com.ironpet.remote", category: "startup")
    @ObservationIgnored private var tasks: [SpeechModelID: Task<Void, Never>] = [:]

    init(provider: any SpeechModelProviding = SpeechModelsModel.makeProvider()) {
        self.provider = provider
        refresh()
    }

    /// UI tests pass `--stub-speech-models`, so the setup can be walked in the simulator without fetching the real models.
    nonisolated static func makeProvider() -> any SpeechModelProviding {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--stub-speech-models") { return FixtureSpeechModels() }
        #endif
        return FluidSpeechModelProvider()
    }

    func state(_ id: SpeechModelID) -> State { states[id] ?? .notDownloaded }

    var transcriptionReady: Bool { state(.parakeetUltra) == .ready }
    var speechReady: Bool { state(.kokoro) == .ready }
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

    /// Deletes the model's files, after the loaded copy is dropped.
    func remove(_ id: SpeechModelID) async {
        tasks[id]?.cancel()
        if id == .parakeetUltra { await transcriber.unload() } else { await synthesizer.unload() }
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
