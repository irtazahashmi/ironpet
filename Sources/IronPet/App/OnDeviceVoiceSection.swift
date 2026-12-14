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
            HStack { Text("Speech models"); RatingsLegendButton() }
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
                    Text("Not downloaded").lineLimit(1).fixedSize().foregroundStyle(.secondary)
                    Button("Download") { models.download(kind) }.disabled(!OnDeviceVoiceModels.isSupported)
                }
            case .downloading(let fraction):
                Text("\(Int(fraction * 100))%").monospacedDigit().foregroundStyle(.secondary)
            case .ready:
                // The size sits in the row's SIZE column, so it is not repeated here.
                if kind.isOptional {
                    Button("Remove", role: .destructive) { removeOptional(kind) }.disabled(removing || isInUse(kind))
                }
            case .failed(let message):
                HStack {
                    Text(message).foregroundStyle(.red).lineLimit(2).textSelection(.enabled)
                    Button("Retry") { models.download(kind) }.disabled(!OnDeviceVoiceModels.isSupported)
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(kind.title)
                Text(kind.modelName).font(.caption).foregroundStyle(.secondary)
                Text(kind.model.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ModelRatingsView(model: kind.model, focus: RatingFocus.codes(dictation: kind.model.kind == .transcription ? store.config.voice.dictationLanguage : .automatic),
                                 sizeText: Self.sizeText(models.state(kind) == .ready ? models.bytesOnDisk(kind) : OnDeviceVoiceModels.estimatedBytes(kind)))
                    .padding(.top, 2)
            }
        }
        .accessibilityIdentifier("voice-model-\(kind.rawValue)")
    }

    /// The chosen model cannot be removed, so the user's choice never ends up pointing at nothing. Pick Kokoro first.
    private func isInUse(_ kind: OnDeviceVoiceModels.Kind) -> Bool {
        (kind == .supertonic && store.config.speech.onDeviceModel == .supertonic3) || (kind.isWhisper && store.config.voice.transcriptionModel == kind.modelID)
    }

    /// The engines that are downloaded. Parakeet is always offered: it is the default, and voice needs it for the wake word.
    static func availableEngines(whisperReady: Bool, largeV3Ready: Bool = false) -> [SpeechModelID] {
        [.parakeetUltra] + (whisperReady ? [.whisperTurbo] : []) + (largeV3Ready ? [.whisperLargeV3] : [])
    }

    /// The name the picker shows. The Mac runs Parakeet v3 under the stored id `parakeetUltra`, so it uses the name of its row.
    static func engineName(_ id: SpeechModelID) -> String {
        id == .parakeetUltra ? SpeechModelCatalog.macParakeet.name : SpeechModelCatalog.model(id).name
    }

    /// The engine the config names, or Parakeet when that engine is not downloaded.
    static func effectiveEngine(chosen: SpeechModelID, whisperReady: Bool, largeV3Ready: Bool = false) -> SpeechModelID {
        availableEngines(whisperReady: whisperReady, largeV3Ready: largeV3Ready).contains(chosen) ? chosen : .parakeetUltra
    }

    private func removeOptional(_ kind: OnDeviceVoiceModels.Kind) {
        removing = true
        Task {
            if kind.isWhisper {
                if kind == .whisper { await models.removeWhisper() } else { await models.removeWhisperLargeV3() }
                if store.config.voice.transcriptionModel == kind.modelID { store.update { $0.voice.transcriptionModel = .parakeetUltra } }
            } else {
                await models.removeSupertonic()
            }
            removing = false
        }
    }

    @ViewBuilder
    private var enginePicker: some View {
        let whisperReady = models.state(.whisper) == .ready
        let largeV3Ready = models.state(.whisperLargeV3) == .ready
        Picker("Speech to text engine", selection: Binding(
            get: { Self.effectiveEngine(chosen: store.config.voice.transcriptionModel, whisperReady: whisperReady, largeV3Ready: largeV3Ready) },
            set: { value in
                store.update { $0.voice.transcriptionModel = value }
                Task { await models.warmUp(model: value) }
            })) {
            ForEach(Self.availableEngines(whisperReady: whisperReady, largeV3Ready: largeV3Ready)) { Text(Self.engineName($0)).tag($0) }
        }
        .accessibilityIdentifier("voice-engine-picker")
        Picker("Dictation language", selection: Binding(
            get: { store.config.voice.dictationLanguage },
            set: { value in store.update { $0.voice.dictationLanguage = value } })) {
            ForEach(DictationLanguage.allCases) { Text($0.title).tag($0) }
        }
        .accessibilityIdentifier("voice-language-picker")
        Picker("Spoken replies model", selection: Binding(
            get: { store.config.speech.onDeviceModel },
            set: { value in
                store.update { $0.speech.choose(onDeviceModel: value) }
                Task { await models.speechModelChosen(value) }
            })) {
            ForEach(models.speechChoices(chosen: store.config.speech.onDeviceModel), id: \.self) { Text(SpeechModelCatalog.model($0).name).tag($0) }
        }
        .accessibilityIdentifier("voice-speech-model-picker")
        if store.config.speech.onDeviceModel == .supertonic3, models.state(.supertonic) != .ready {
            Text("Supertonic-3 is chosen but not downloaded, so replies cannot be read aloud. Download it above or pick Kokoro.")
                .font(.caption).foregroundStyle(.orange)
        }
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
