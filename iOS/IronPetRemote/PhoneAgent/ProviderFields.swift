import IronPetKit
import SwiftUI

/// Provider, key, model and, for a compatible endpoint, the base URL of one `AgentConfig`. The onboarding step and Settings share it.
struct ProviderFields: View {
    let title: String
    let keys: any AgentKeyStoring
    @Binding var config: AgentConfig
    let idPrefix: String
    /// Called after a key was saved, so the screen that holds the fields can check again whether it may go on.
    var keySaved: () -> Void = {}
    @State private var key = ""
    @State private var baseURLText = ""
    @State private var hasKey = false
    @State private var keyError: String?

    var body: some View {
        Section(title) {
            Picker("Provider", selection: $config.provider) {
                ForEach(AgentProvider.allCases) { Text($0.label).tag($0) }
            }
            .accessibilityIdentifier("\(idPrefix)-provider")
            if config.provider == .compatible {
                TextField("Base URL, such as https://example.com/v1", text: $baseURLText)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    .onChange(of: baseURLText) { _, text in config.baseURL = URL(string: text.trimmingCharacters(in: .whitespaces)) }
                    .accessibilityIdentifier("\(idPrefix)-base-url")
            }
            SecureField(hasKey ? "Key saved. Type to replace." : "API key", text: $key)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .onSubmit(saveKey)
                .accessibilityIdentifier("\(idPrefix)-key")
            if !key.isEmpty { Button("Save key", action: saveKey).accessibilityIdentifier("\(idPrefix)-save-key") }
            if let keyError { Text(keyError).font(.footnote).foregroundStyle(.red) }
            TextField("Model", text: $config.model, prompt: Text(config.provider.defaultModel.isEmpty ? "Model name" : config.provider.defaultModel))
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .accessibilityIdentifier("\(idPrefix)-model")
        }
        .onAppear { baseURLText = config.baseURL?.absoluteString ?? ""; hasKey = keys.hasKey(for: config.provider) }
        .onChange(of: config.provider) { _, provider in
            hasKey = keys.hasKey(for: provider)
            if config.model.isEmpty || AgentProvider.allCases.map(\.defaultModel).contains(config.model) { config.model = provider.defaultModel }
        }
    }

    private func saveKey() {
        do {
            try keys.setKey(key, for: config.provider)
            key = ""
            hasKey = keys.hasKey(for: config.provider)
            keyError = nil
            keySaved()
        } catch {
            keyError = error.localizedDescription
        }
    }
}
