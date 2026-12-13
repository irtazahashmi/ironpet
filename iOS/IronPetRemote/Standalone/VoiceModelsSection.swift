import IronPetKit
import SwiftUI

/// The speech models, one row each, with their size, a Download button and the progress. The setup step and Settings show the same rows.
struct VoiceModelRows: View {
    let models: SpeechModelsModel
    /// Settings offers Remove. The setup does not.
    var allowsRemove = false
    /// The dictation language, so the speech-to-text rows grade it. Automatic grades English, German and Croatian.
    var dictation = DictationLanguage.automatic

    var body: some View {
        ForEach(SpeechModelKind.allCases, id: \.self) { kind in
            Section {
                ForEach(SpeechModelCatalog.models(of: kind)) { model in row(model) }
            } header: {
                HStack { Text(Self.title(kind)); if kind != .speakers { Spacer(); RatingsLegendButton() } }
            } footer: {
                if kind == .speakers { Text(Self.voicesNotice).accessibilityIdentifier("voice-sync-notice") }
            }
        }
    }

    /// Where named voices go. The Mac settings say the same.
    static let voicesNotice = "Voiceprints are biometric data. This phone keeps them encrypted with a key in its Keychain. Voices you name sync to the Macs you have paired and nowhere else, and forgetting a voice forgets it on those Macs too."

    private static func title(_ kind: SpeechModelKind) -> String {
        switch kind {
        case .transcription: "Speech to text"
        case .speech: "Spoken replies"
        case .speakers: "Meetings"
        }
    }

    private func row(_ model: SpeechModel) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.name).font(.body)
                    Text(model.detail).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                trailing(model)
            }
            if model.kind != .speakers {
                // The row sits flat when it fits. Only a screen too narrow for it scrolls the row sideways.
                let ratings = ModelRatingsView(model: model, focus: RatingFocus.codes(dictation: model.kind == .transcription ? dictation : .automatic),
                                               sizeText: models.sizeText(model.id))
                ViewThatFits(in: .horizontal) {
                    ratings
                    ScrollView(.horizontal, showsIndicators: false) { ratings }
                }
            } else {
                Text(models.sizeText(model.id)).font(.footnote).foregroundStyle(.secondary)
            }
            if case .downloading(let fraction) = models.state(model.id) {
                ProgressView(value: fraction).accessibilityIdentifier("voice-progress-\(model.id.rawValue)")
                    .accessibilityValue("\(Int(fraction * 100)) percent")
            }
            if case .failed(let message) = models.state(model.id) {
                Text(message).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("voice-error-\(model.id.rawValue)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voice-model-\(model.id.rawValue)")
    }

    @ViewBuilder private func trailing(_ model: SpeechModel) -> some View {
        switch models.state(model.id) {
        case .notDownloaded:
            Button("Download") { models.download(model.id) }.buttonStyle(.bordered).accessibilityIdentifier("voice-download-\(model.id.rawValue)")
        case .failed:
            Button("Retry") { models.download(model.id) }.buttonStyle(.bordered).accessibilityIdentifier("voice-download-\(model.id.rawValue)")
        case .downloading:
            Button("Cancel") { models.cancel(model.id) }.buttonStyle(.bordered).accessibilityIdentifier("voice-cancel-\(model.id.rawValue)")
        case .ready:
            if allowsRemove {
                Button("Remove", role: .destructive) { Task { await models.remove(model.id) } }.buttonStyle(.bordered)
                    .disabled(models.isInUse(model.id))
                    .accessibilityIdentifier("voice-remove-\(model.id.rawValue)")
            } else {
                Label("Downloaded", systemImage: "checkmark.circle.fill").font(.footnote).foregroundStyle(.green)
                    .accessibilityIdentifier("voice-ready-\(model.id.rawValue)")
            }
        }
    }
}

extension VoiceSettingsRows {
    /// The transcription models the picker offers: the ones on this phone, and the chosen one so the picker always shows it.
    static func pickable(_ speech: SpeechModelsModel, chosen: SpeechModelID) -> [SpeechModel] {
        SpeechModelCatalog.models(of: .transcription).filter { speech.state($0.id) == .ready || $0.id == chosen }
    }
}

extension VoiceSettingsRows {
    /// The text-to-speech models the picker offers: the downloaded ones, and the chosen one so the picker always shows it.
    static func pickableSpeech(_ speech: SpeechModelsModel, chosen: SpeechModelID) -> [SpeechModel] {
        SpeechModelCatalog.models(of: .speech).filter { speech.state($0.id) == .ready || $0.id == chosen }
    }
}

/// The voice choices of Settings: the speech model, spoken replies on or off, and the language of dictation.
struct VoiceSettingsRows: View {
    @Bindable var agent: StandaloneAgentModel

    var body: some View {
        Section {
            Picker("Speech model", selection: $agent.voiceSettings.transcriptionModel) {
                ForEach(Self.pickable(agent.speech, chosen: agent.voiceSettings.transcriptionModel)) { Text($0.name).tag($0.id) }
            }.accessibilityIdentifier("voice-model-picker")
            if agent.speech.whisperPreparing {
                Label(VoiceModel.preparingLabel, systemImage: "gearshape.2").font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("voice-whisper-preparing")
            }
            Picker("Spoken replies model", selection: $agent.voiceSettings.speechModel) {
                ForEach(Self.pickableSpeech(agent.speech, chosen: agent.voiceSettings.speechModel)) { Text($0.name).tag($0.id) }
            }.accessibilityIdentifier("voice-speech-model-picker")
            Toggle("Spoken replies", isOn: $agent.voiceSettings.spokenReplies).accessibilityIdentifier("voice-spoken-replies")
            Picker("Keep voice ready", selection: $agent.voiceSettings.keepVoiceReady) {
                ForEach(KeepVoiceReady.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .accessibilityIdentifier("voice-keep-ready")
            Picker("Dictation language", selection: $agent.voiceSettings.dictationLanguage) {
                ForEach(DictationLanguage.allCases) { Text($0.title).tag($0) }
            }.accessibilityIdentifier("voice-language")
            Toggle("Remove filler words", isOn: $agent.voiceSettings.removeFillerWords).accessibilityIdentifier("voice-remove-fillers")
        } header: {
            Text("Voice")
        } footer: {
            Text("Dictation and voice mode run on this phone and need the models below. Replies are read aloud in voice mode only. Remove filler words takes \"um\", \"uh\" and stutters out of what you dictate. Pick the dictation language so words that are fillers only in it go too. Keep voice ready runs a muted audio engine in the background after a voice message, so the speech model stays loaded. It stops, and the model is released, when the time is up.")
        }
        VoiceModelRows(models: agent.speech, allowsRemove: true, dictation: agent.voiceSettings.dictationLanguage)
    }
}

/// Where this phone's meetings are made into transcripts and summaries: on this iPhone, or on the Mac that runs the background jobs.
/// "On this iPhone" is offered only when every model it needs is installed, and says which one is missing when it is not.
struct MeetingProcessingSection: View {
    @Bindable var agent: StandaloneAgentModel
    let sync: StandaloneSync

    private var devices: PhoneSessionDevices { sync.sessionDevices(thisDevice: PhoneDeviceName().current) }
    private var hostName: String? { agent.database.jobHostNode.map { devices.device($0).name } }
    private var setting: MeetingProcessingSetting { agent.processingSetting(hostName: hostName) }

    var body: some View {
        let setting = setting
        Section {
            choiceRow(.thisPhone, title: "On this iPhone", detail: setting.phoneDetail, enabled: setting.phoneOffered, setting: setting)
            choiceRow(.jobHost, title: setting.hostLabel, detail: "The Mac makes the transcript and summary and sends them back.", enabled: true, setting: setting)
        } header: {
            Text("Meeting processing")
        } footer: {
            Text("Each meeting is processed once, on the device you pick here.")
        }
    }

    private func choiceRow(_ choice: MeetingProcessingSetting.Choice, title: String, detail: String, enabled: Bool, setting: MeetingProcessingSetting) -> some View {
        Button { agent.meetingProcessing = choice } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(enabled ? Color.primary : Color.secondary)
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                if setting.effective == choice { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
            }
        }
        .disabled(!enabled)
        .accessibilityIdentifier("meeting-processing-\(choice.rawValue)")
    }
}
