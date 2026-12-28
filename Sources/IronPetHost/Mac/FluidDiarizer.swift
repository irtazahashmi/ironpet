import FluidAudio
import Foundation
import IronPetCore
import IronPetKit

/// The diarization models (about 21 MB once compiled). They download only when the Settings toggle is first turned on,
/// never when a meeting starts, and a meeting that finds them missing runs as it did before.
@MainActor
package final class SpeakerModels: ObservableObject {
    package enum State: Equatable {
        case notDownloaded
        case downloading(fraction: Double)
        case ready
        case failed(String)
    }

    package static let shared = SpeakerModels()
    package static let readyKey = "speakerModelsReady"

    @Published package private(set) var state: State
    /// Downloads and compiles the models, reporting progress from 0 to 1. Tests replace it.
    package var download: (@escaping @Sendable (Double) -> Void) async throws -> Void
    /// True when the model files are on disk. Tests replace it.
    package var cachePresent: () -> Bool
    private let defaults: UserDefaults
    private var task: Task<Void, Never>?
    package private(set) var downloadCount = 0

    package init(defaults: UserDefaults = .standard,
         cachePresent: @escaping () -> Bool = SpeakerModels.defaultCachePresent,
         download: @escaping (@escaping @Sendable (Double) -> Void) async throws -> Void = SpeakerModels.fluidDownload) {
        self.defaults = defaults
        self.cachePresent = cachePresent
        self.download = download
        state = defaults.bool(forKey: Self.readyKey) && cachePresent() ? .ready : .notDownloaded
    }

    /// Whether a meeting may diarize right now. Cheap, so it can run per chunk.
    package var isReady: Bool { state == .ready && cachePresent() }

    /// Starts the download unless the models are ready or already downloading.
    package func prepare() {
        switch state {
        case .ready, .downloading: return
        case .notDownloaded, .failed: break
        }
        state = .downloading(fraction: 0)
        task = Task { [weak self] in
            guard let self else { return }
            do {
                downloadCount += 1
                try await download { fraction in
                    Task { @MainActor [weak self] in
                        if case .downloading = self?.state { self?.state = .downloading(fraction: min(1, max(0, fraction))) }
                    }
                }
                defaults.set(true, forKey: Self.readyKey)
                state = .ready
            } catch is CancellationError {
                state = .notDownloaded
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }

    /// Stops a running download. The next one starts again.
    package func cancel() { task?.cancel() }

    /// Deletes the model files and clears the ready flag, so a meeting runs without speaker labels until the models download again.
    /// A running download stops first.
    package func remove() async {
        task?.cancel()
        await task?.value
        defaults.set(false, forKey: Self.readyKey)
        do {
            try removeFiles()
            state = .notDownloaded
        } catch {
            state = .failed("Could not delete the files: \(error.localizedDescription)")
        }
    }

    /// Deletes the diarizer's model folder. Tests replace it.
    package var removeFiles: () throws -> Void = SpeakerModels.defaultRemove

    /// Waits for a running download. For tests.
    package func waitUntilSettled() async { await task?.value }

    package nonisolated static func fluidDownload(progress: @escaping @Sendable (Double) -> Void) async throws {
        _ = try await OfflineDiarizerModels.load(progressHandler: { progress($0.fractionCompleted) })
    }

    package nonisolated static func defaultRemove() throws {
        let repo = OfflineDiarizerModels.defaultModelsDirectory().appendingPathComponent(Repo.diarizer.folderName)
        if FileManager.default.fileExists(atPath: repo.path) { try FileManager.default.removeItem(at: repo) }
    }

    /// FluidAudio keeps each model repo in `Application Support/FluidAudio/Models/<repo folder>`.
    package nonisolated static func defaultCachePresent() -> Bool {
        let repo = OfflineDiarizerModels.defaultModelsDirectory().appendingPathComponent(Repo.diarizer.folderName)
        return ModelNames.OfflineDiarizer.requiredModels.allSatisfy {
            FileManager.default.fileExists(atPath: repo.appendingPathComponent($0).path)
        }
    }
}
