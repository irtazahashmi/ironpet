import IronPetCore
import IronPetKit
import SwiftUI
import IronPetMacServer

/// Settings, Voice: where speech runs, and the two shared model pickers. The downloads, sizes and Delete live in Settings → Models
/// (`ModelsSettings`). Nothing downloads from here.
struct OnDeviceVoiceSection: View {
    @ObservedObject private var store = SettingsAPI.live
    @ObservedObject var models: OnDeviceVoiceModels = .shared
    var settings: SettingsModel?

    private var provider: VoiceProvider { store.config.voice.provider }

    static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// The on-device models, their sizes, the download button and the explanation only apply to "This Mac". The view hides them
    /// and clears nothing, so a running download and the typed server fields come back when the user switches back.
    static func showsModels(provider: VoiceProvider) -> Bool { provider == .onDevice }

    /// The Server section (base URL, models, API key, test) only applies to "A speech server".
    static func showsServer(provider: VoiceProvider) -> Bool { provider == .server }

    /// One line saying what voice uses right now.
    static func inUseText(provider: VoiceProvider, ready: Bool, baseUrl: String) -> String {
        switch provider {
        case .server: return "In use: the speech server at \(baseUrl)"
        case .onDevice: return ready ? "In use: models on this Mac" : "Not set up. Download the models in Models."
        }
    }

    /// The engines that are downloaded. Parakeet is always listed first, since the wake word and the desktop agent run on it.
    static func availableEngines(whisperReady: Bool, largeV3Ready: Bool = false) -> [SpeechModelID] {
        MacSpeechModels.availableEngines(whisperReady: whisperReady, largeV3Ready: largeV3Ready)
    }

    /// The name the picker shows. The Mac runs Parakeet v3 under the stored id `parakeetUltra`, so it uses the name of its row.
    static func engineName(_ id: SpeechModelID) -> String {
        id == .parakeetUltra ? SpeechModelCatalog.macParakeet.name : SpeechModelCatalog.model(id).name
    }

    var body: some View {
        content.onAppear { models.refresh() }
    }

    private var content: some View {
        Section {
            Picker("Voice runs on", selection: Binding(
                get: { provider },
                set: { value in store.update { $0.voice.provider = value } })) {
                Text("This Mac").tag(VoiceProvider.onDevice)
                Text("A speech server").tag(VoiceProvider.server)
            }
            .pickerStyle(.segmented)
            Text(Self.inUseText(provider: provider, ready: models.isReady, baseUrl: store.config.voice.baseUrl))
                .font(.caption).foregroundStyle(.secondary)
            if Self.showsModels(provider: provider) {
                if !OnDeviceVoiceModels.isSupported {
                    Text(OnDeviceVoiceModels.unsupportedMessage).font(.caption).foregroundStyle(.orange)
                }
                ModelPicker(purpose: .speechToText, page: "voice", settings: settings, models: models)
                ModelPicker(purpose: .spokenReplies, page: "voice", settings: settings, models: models)
            }
        } header: {
            HStack { Text("Speech models"); RatingsLegendButton() }
        } footer: {
            if Self.showsModels(provider: provider) {
                Text("On this Mac, voice notes, dictation, spoken messages, meeting transcripts and spoken replies run on models ironpet downloads once. They need no server and no network after the download. Download, delete and compare models in Settings, Models. Choosing a speech server keeps recordings and reply text going to it, as before.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
