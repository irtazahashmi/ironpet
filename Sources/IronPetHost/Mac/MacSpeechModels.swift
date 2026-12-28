import IronPetCore
import IronPetKit

/// The Mac's on-device models, served to the desktop app through `IronPetAPI.speechModels`.
@MainActor
package final class MacSpeechModels: SpeechModelsControl {
    private let models: OnDeviceVoiceModels

    package init(models: OnDeviceVoiceModels = .shared) { self.models = models }

    package var supported: Bool { OnDeviceVoiceModels.isSupported }
    package var unsupportedMessage: String { OnDeviceVoiceModels.unsupportedMessage }
    package var preparing: Bool { models.whisperPreparing }

    package var rows: [SpeechModelRow] {
        models.refresh()
        return OnDeviceVoiceModels.Kind.allCases.map { kind in
            var row = SpeechModelRow(id: kind.rawValue, title: kind.title, modelName: kind.modelName, state: "notDownloaded",
                                     bytesOnDisk: models.bytesOnDisk(kind), estimatedBytes: OnDeviceVoiceModels.estimatedBytes(kind),
                                     required: OnDeviceVoiceModels.Kind.required.contains(kind))
            switch models.state(kind) {
            case .notDownloaded: break
            case .downloading(let fraction): row.state = "downloading"; row.fraction = fraction
            case .ready: row.state = "ready"
            case .failed(let message): row.state = "failed"; row.message = message
            }
            return row
        }
    }

    package var engines: [(id: String, name: String)] {
        Self.availableEngines(whisperReady: models.state(.whisper) == .ready).map { ($0.rawValue, SpeechModelCatalog.model($0).name) }
    }

    /// The engines that are downloaded. Parakeet is always listed first, since the wake word and the desktop agent run on it.
    package static func availableEngines(whisperReady: Bool, largeV3Ready: Bool = false) -> [SpeechModelID] {
        [.parakeetUltra] + (whisperReady ? [.whisperTurbo] : []) + (largeV3Ready ? [.whisperLargeV3] : [])
    }

    package func download(_ id: String?) {
        guard let id else { return models.downloadAll() }
        if let kind = OnDeviceVoiceModels.Kind(rawValue: id) { models.download(kind) }
    }

    package func cancel() { models.cancel() }

    package func remove(_ id: String?) async {
        if id == OnDeviceVoiceModels.Kind.whisper.rawValue {
            // The choice keeps naming Whisper, so dictation says "not set up" and Settings → Models offers the download.
            await models.removeWhisper()
        } else {
            await models.removeAll()
        }
    }

    package func warmUp(engine: String) async {
        guard let id = SpeechModelID(rawValue: engine) else { return }
        await models.warmUp(model: id)
    }
}
