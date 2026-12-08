import IronPetKit
import SwiftUI

/// The speech models, one row each, with their size, a Download button and the progress. The setup step and Settings show the same rows.
struct VoiceModelRows: View {
    let models: SpeechModelsModel
    /// Settings offers Remove. The setup does not.
    var allowsRemove = false

    var body: some View {
        ForEach(SpeechModelKind.allCases, id: \.self) { kind in
            Section {
                ForEach(SpeechModelCatalog.models(of: kind)) { model in row(model) }
            } header: {
                Text(Self.title(kind))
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
                    Text("\(model.detail). \(models.sizeText(model.id))").font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                trailing(model)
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
                    .accessibilityIdentifier("voice-remove-\(model.id.rawValue)")
            } else {
                Label("Downloaded", systemImage: "checkmark.circle.fill").font(.footnote).foregroundStyle(.green)
                    .accessibilityIdentifier("voice-ready-\(model.id.rawValue)")
            }
        }
    }
}

/// The voice choices of Settings: the speech model, spoken replies on or off, and the language of dictation.
struct VoiceSettingsRows: View {
    @Bindable var agent: StandaloneAgentModel

    var body: some View {
        Section {
            Picker("Speech model", selection: $agent.voiceSettings.transcriptionModel) {
                ForEach(SpeechModelCatalog.models(of: .transcription)) { Text($0.name).tag($0.id) }
            }.accessibilityIdentifier("voice-model-picker")
            Toggle("Spoken replies", isOn: $agent.voiceSettings.spokenReplies).accessibilityIdentifier("voice-spoken-replies")
            Picker("Dictation language", selection: $agent.voiceSettings.dictationLanguage) {
                ForEach(DictationLanguage.allCases) { Text($0.title).tag($0) }
            }.accessibilityIdentifier("voice-language")
        } header: {
            Text("Voice")
        } footer: {
            Text("Dictation and voice mode run on this phone and need the models below. Replies are read aloud in voice mode only.")
        }
        VoiceModelRows(models: agent.speech, allowsRemove: true)
    }
}
