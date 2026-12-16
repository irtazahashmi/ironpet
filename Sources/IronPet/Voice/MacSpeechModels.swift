import IronPetCore
import IronPetKit

/// The Mac's on-device models, served to the desktop app through `IronPetAPI.speechModels`.
@MainActor
final class MacSpeechModels: SpeechModelsControl {
    private let models: OnDeviceVoiceModels

    init(models: OnDeviceVoiceModels = .shared) { self.models = models }

    var supported: Bool { OnDeviceVoiceModels.isSupported }
    var unsupportedMessage: String { OnDeviceVoiceModels.unsupportedMessage }
    var preparing: Bool { models.whisperPreparing }

    var rows: [SpeechModelRow] {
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

    var engines: [(id: String, name: String)] {
        OnDeviceVoiceSection.availableEngines(whisperReady: models.state(.whisper) == .ready).map { ($0.rawValue, SpeechModelCatalog.model($0).name) }
    }

    func download(_ id: String?) {
        guard let id else { return models.downloadAll() }
        if let kind = OnDeviceVoiceModels.Kind(rawValue: id) { models.download(kind) }
    }

    func cancel() { models.cancel() }

    func remove(_ id: String?) async {
        if id == OnDeviceVoiceModels.Kind.whisper.rawValue {
            await models.removeWhisper()
            // Whisper was the chosen engine: back to Parakeet, as the Mac's own Remove does.
            if SettingsAPI.live.config.voice.transcriptionModel == .whisperTurbo { SettingsAPI.live.update { $0.voice.transcriptionModel = .parakeetUltra } }
        } else {
            await models.removeAll()
        }
    }

    func warmUp(engine: String) async {
        guard let id = SpeechModelID(rawValue: engine) else { return }
        await models.warmUp(model: id)
    }
}
