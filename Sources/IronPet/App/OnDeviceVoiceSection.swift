import IronPetCore
import IronPetKit
import SwiftUI

/// Settings, Voice: where speech runs. Shows which source is in use, the two on-device models with their sizes and progress, and
/// Remove. Nothing downloads until the user presses the button, and the button names the size.
struct OnDeviceVoiceSection: View {
    @ObservedObject private var store = SettingsAPI.live
    @ObservedObject var models: OnDeviceVoiceModels = .shared
    @State private var removing = false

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
        case .onDevice: return ready ? "In use: models on this Mac" : "Not set up. Download the models below."
        }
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
                ForEach(OnDeviceVoiceModels.Kind.allCases) { kind in
                    modelRow(kind)
                }
                if models.whisperPreparing {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(OnDeviceVoiceModels.whisperPreparingMessage).font(.caption).foregroundStyle(.secondary)
                    }
                }
                enginePicker
                if models.isDownloading {
                    ProgressView(value: models.overallFraction)
                }
                actions
            }
        } header: {
            Text("Speech models")
        } footer: {
            if Self.showsModels(provider: provider) {
                Text("On this Mac, voice notes, dictation, spoken messages, meeting transcripts and spoken replies run on models ironpet downloads once. They need no server and no network after the download. Choosing a speech server keeps recordings and reply text going to it, as before.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func modelRow(_ kind: OnDeviceVoiceModels.Kind) -> some View {
        LabeledContent {
            switch models.state(kind) {
            case .notDownloaded:
                HStack {
                    Text("Not downloaded, \(Self.sizeText(OnDeviceVoiceModels.estimatedBytes(kind)))").lineLimit(1).fixedSize().foregroundStyle(.secondary)
                    Button("Download") { models.download(kind) }.disabled(!OnDeviceVoiceModels.isSupported)
                }
            case .downloading(let fraction):
                Text("\(Int(fraction * 100))%").monospacedDigit().foregroundStyle(.secondary)
            case .ready:
                HStack {
                    Text(Self.sizeText(models.bytesOnDisk(kind))).foregroundStyle(.secondary)
                    if kind == .whisper {
                        Button("Remove", role: .destructive) { removeWhisper() }.disabled(removing)
                    }
                }
            case .failed(let message):
                HStack {
                    Text(message).foregroundStyle(.red).lineLimit(2).textSelection(.enabled)
                    Button("Retry") { models.download(kind) }.disabled(!OnDeviceVoiceModels.isSupported)
                }
            }
        } label: {
            VStack(alignment: .leading) {
                Text(kind.title)
                Text(kind.modelName).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// The engines that are downloaded. Parakeet is always offered: it is the default, and voice needs it for the wake word.
    static func availableEngines(whisperReady: Bool) -> [SpeechModelID] {
        whisperReady ? [.parakeetUltra, .whisperTurbo] : [.parakeetUltra]
    }

    /// The engine the config names, or Parakeet when that engine is not downloaded.
    static func effectiveEngine(chosen: SpeechModelID, whisperReady: Bool) -> SpeechModelID {
        availableEngines(whisperReady: whisperReady).contains(chosen) ? chosen : .parakeetUltra
    }

    private func removeWhisper() {
        removing = true
        Task {
            await models.removeWhisper()
            if store.config.voice.transcriptionModel == .whisperTurbo { store.update { $0.voice.transcriptionModel = .parakeetUltra } }
            removing = false
        }
    }

    @ViewBuilder
    private var enginePicker: some View {
        let whisperReady = models.state(.whisper) == .ready
        Picker("Speech to text engine", selection: Binding(
            get: { Self.effectiveEngine(chosen: store.config.voice.transcriptionModel, whisperReady: whisperReady) },
            set: { value in
                store.update { $0.voice.transcriptionModel = value }
                Task { await models.warmUp(model: value) }
            })) {
            ForEach(Self.availableEngines(whisperReady: whisperReady)) { Text(SpeechModelCatalog.model($0).name).tag($0) }
        }
        .accessibilityIdentifier("voice-engine-picker")
        Picker("Dictation language", selection: Binding(
            get: { store.config.voice.dictationLanguage },
            set: { value in store.update { $0.voice.dictationLanguage = value } })) {
            ForEach(DictationLanguage.allCases) { Text($0.title).tag($0) }
        }
        .accessibilityIdentifier("voice-language-picker")
    }

    @ViewBuilder
    private var actions: some View {
        let missing = OnDeviceVoiceModels.Kind.required.filter { models.state($0) != .ready }
        HStack {
            if models.isDownloading {
                Button("Cancel") { models.cancel() }
            } else if !missing.isEmpty {
                let bytes = missing.reduce(Int64(0)) { $0 + OnDeviceVoiceModels.estimatedBytes($1) }
                let retry = missing.contains { if case .failed = models.state($0) { return true } else { return false } }
                Button(retry ? "Retry download (\(Self.sizeText(bytes)))" : "Download (\(Self.sizeText(bytes)))") {
                    models.downloadAll()
                }
                .disabled(!OnDeviceVoiceModels.isSupported)
            }
            if models.totalBytesOnDisk > 0, !models.isDownloading {
                Button("Remove", role: .destructive) {
                    removing = true
                    Task {
                        await models.removeAll()
                        removing = false
                    }
                }
                .disabled(removing)
                Text("Frees \(Self.sizeText(models.totalBytesOnDisk))").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
