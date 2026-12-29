import IronPetCore
import IronPetKit

/// The Mac's on-device models, served to the desktop app through `IronPetAPI.speechModels`.
@MainActor
package final class MacSpeechModels: SpeechModelsControl {
    private let models: OnDeviceVoiceModels
    private let speakers: SpeakerModels

    package init(models: OnDeviceVoiceModels = .shared, speakers: SpeakerModels = .shared) {
        self.models = models
        self.speakers = speakers
    }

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
        Self.availableEngines(whisperReady: models.state(.whisper) == .ready, largeV3Ready: models.state(.whisperLargeV3) == .ready).map { ($0.rawValue, SpeechModelCatalog.model($0).name) }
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

    // MARK: Settings > Models

    package func modelStates() -> [String: ModelsPageState] {
        models.refresh()
        var states: [String: ModelsPageState] = [:]
        for kind in OnDeviceVoiceModels.Kind.allCases { states[kind.rawValue] = Self.pageState(models.state(kind)) }
        states[ModelsPage.speakers] = Self.pageState(speakers.state)
        return states
    }

    package func modelBytes() -> [String: Int64] {
        var bytes: [String: Int64] = [:]
        for kind in OnDeviceVoiceModels.Kind.allCases { bytes[kind.rawValue] = models.bytesOnDisk(kind) }
        return bytes
    }

    package func downloadModel(_ id: String) {
        if id == ModelsPage.speakers { speakers.prepare() } else if let kind = OnDeviceVoiceModels.Kind(rawValue: id) { models.download(kind) }
    }

    package func cancelModel(_ id: String) {
        if id == ModelsPage.speakers { speakers.cancel() } else if let kind = OnDeviceVoiceModels.Kind(rawValue: id) { models.cancel(kind) }
    }

    package func removeModel(_ id: String) async {
        if id == ModelsPage.speakers { await speakers.remove() } else if let kind = OnDeviceVoiceModels.Kind(rawValue: id) { await models.remove(kind) }
    }

    package func speechModelChosen(engine: String) async {
        guard let id = SpeechModelID(rawValue: engine) else { return }
        await models.speechModelChosen(id)
    }

    /// The same mapping the Mac's Settings > Models uses, for the app target's `pageState` extensions.
    private static func pageState(_ state: OnDeviceVoiceModels.State) -> ModelsPageState {
        switch state {
        case .notDownloaded: .notDownloaded
        case .downloading(let fraction): .downloading(fraction: fraction)
        case .ready: .ready
        case .failed(let message): .failed(message)
        }
    }

    private static func pageState(_ state: SpeakerModels.State) -> ModelsPageState {
        switch state {
        case .notDownloaded: .notDownloaded
        case .downloading(let fraction): .downloading(fraction: fraction)
        case .ready: .ready
        case .failed(let message): .failed(message)
        }
    }
}
