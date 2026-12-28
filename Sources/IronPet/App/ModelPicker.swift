import IronPetCore
import IronPetKit
import SwiftUI
import IronPetMacServer

extension OnDeviceVoiceModels.State {
    /// The state as the Core rows builder and the picker status function take it.
    var pageState: ModelsPageState {
        switch self {
        case .notDownloaded: .notDownloaded
        case .downloading(let fraction): .downloading(fraction: fraction)
        case .ready: .ready
        case .failed(let message): .failed(message)
        }
    }
}

extension SpeakerModels.State {
    var pageState: ModelsPageState {
        switch self {
        case .notDownloaded: .notDownloaded
        case .downloading(let fraction): .downloading(fraction: fraction)
        case .ready: .ready
        case .failed(let message): .failed(message)
        }
    }
}

/// The "Manage models" link every page with a model on it shows. It opens Settings → Models.
struct ManageModelsButton: View {
    let page: String
    var settings: SettingsModel?

    /// Selects the Models page.
    static func open(_ settings: SettingsModel?) { settings?.tab = "models" }

    var body: some View {
        Button("Manage models") { Self.open(settings) }
            .buttonStyle(.link)
            .disabled(settings == nil)
            .accessibilityIdentifier("manage-models-\(page)")
    }
}

/// The one picker the Voice, Meetings and Desktop agent pages show for a model. It lists the downloaded models and the chosen one, says
/// when the chosen one is not downloaded, and links to Settings → Models, where the downloads live. It never swaps the choice.
struct ModelPicker: View {
    let purpose: ModelsPage.Purpose
    /// The page it sits on, for the identifier of its "Manage models" button.
    let page: String
    var settings: SettingsModel?
    @ObservedObject var models: OnDeviceVoiceModels = .shared
    @ObservedObject private var store = SettingsAPI.live

    private var chosen: SpeechModelID {
        purpose == .speechToText ? store.config.voice.transcriptionModel : store.config.speech.onDeviceModel
    }

    private var choices: [SpeechModelID] {
        purpose == .speechToText ? models.transcriptionChoices(chosen: chosen) : models.speechChoices(chosen: chosen)
    }

    static func name(_ id: SpeechModelID) -> String { OnDeviceVoiceSection.engineName(id) }

    var title: String { purpose == .speechToText ? "Speech to text model" : "Spoken replies model" }

    var identifier: String { purpose == .speechToText ? "model-picker-speech-to-text" : "model-picker-spoken-replies" }

    var body: some View {
        Group {
            Picker(title, selection: Binding(get: { chosen }, set: choose)) {
                ForEach(choices) { id in
                    Text(ModelsPage.pickerLabel(name: Self.name(id), state: models.state(of: id).pageState)).tag(id)
                }
            }
            .accessibilityIdentifier(identifier)
            if let status = ModelsPage.pickerStatus(purpose: purpose, chosenName: Self.name(chosen), state: models.state(of: chosen).pageState) {
                Text(status).font(.caption).foregroundStyle(.orange).accessibilityIdentifier("\(identifier)-status")
            }
            if purpose == .speechToText, models.whisperPreparing {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(OnDeviceVoiceModels.whisperPreparingMessage).font(.caption).foregroundStyle(.secondary)
                }
            }
            ManageModelsButton(page: page, settings: settings)
        }
        .onAppear { models.refresh() }
    }

    private func choose(_ value: SpeechModelID) { Self.choose(value, purpose: purpose, models: models) }

    /// Writes the setting the pickers write and loads the model, so the first use does not wait. Settings → Models calls it too.
    static func choose(_ value: SpeechModelID, purpose: ModelsPage.Purpose, models: OnDeviceVoiceModels) {
        let store = SettingsAPI.live
        switch purpose {
        case .speechToText:
            store.update { $0.voice.transcriptionModel = value }
            Task { await models.warmUp(model: value) }
        case .spokenReplies:
            store.update { $0.speech.choose(onDeviceModel: value) }
            Task { await models.speechModelChosen(value) }
        }
    }
}

/// The desktop agent's speech to text on this Mac. It always listens with Parakeet, so there is nothing to pick: the model, its state
/// and the link to Settings → Models.
struct FixedModelRow: View {
    let page: String
    var settings: SettingsModel?
    @ObservedObject var models: OnDeviceVoiceModels = .shared

    var body: some View {
        LabeledContent("Speech to text model") { Text(SpeechModelCatalog.macParakeet.name).foregroundStyle(.secondary) }
            .accessibilityIdentifier("model-fixed-\(page)")
        if let status = Self.status(models.state(.transcription).pageState) {
            Text(status).font(.caption).foregroundStyle(.orange)
        }
        ManageModelsButton(page: page, settings: settings)
    }

    /// The line under the row. Parakeet is the only choice here, so a missing model says to download it, not to pick another.
    static func status(_ state: ModelsPageState) -> String? {
        let name = SpeechModelCatalog.macParakeet.name
        switch state {
        case .notDownloaded: return "\(name) is not downloaded. Download it in Models."
        default: return ModelsPage.pickerStatus(purpose: .speechToText, chosenName: name, state: state)
        }
    }
}
