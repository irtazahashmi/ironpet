import IronPetCore
import SwiftUI

/// The state behind one provider's API key field. Onboarding and Settings share it, so both show the same saved row and
/// behave the same when the user replaces or removes the key.
@MainActor
final class BuiltinKeyModel: ObservableObject {
    @Published var draft = ""
    /// The saved key in display form (prefix, bullets, last 4), or nil when none is saved.
    @Published private(set) var saved: String?
    @Published private(set) var refused = false
    /// True after Replace, while the field is empty and waiting for the new key.
    @Published private(set) var replacing = false

    private let keys: () -> BuiltinAgentKeys
    private(set) var provider: BuiltinAgentProvider

    init(provider: BuiltinAgentProvider, keys: @escaping () -> BuiltinAgentKeys = { BuiltinAgent.keys }) {
        self.provider = provider
        self.keys = keys
        load(provider)
    }

    /// Shows `provider`'s state: the saved row when it has a key, the empty field when it has none.
    func load(_ provider: BuiltinAgentProvider) {
        self.provider = provider
        draft = ""
        refused = false
        replacing = false
        saved = keys().maskedKey(provider)
    }

    var showsSavedRow: Bool { saved != nil && !replacing }

    /// Saves the pasted key at once. On a refusal the text stays in the field so the user can see and retry it.
    func commit() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let store = keys()
        guard store.save(trimmed, for: provider) else {
            refused = true
            return
        }
        draft = ""
        refused = false
        replacing = false
        saved = store.maskedKey(provider)
    }

    func beginReplace() {
        draft = ""
        refused = false
        replacing = true
    }

    func cancelReplace() {
        draft = ""
        refused = false
        replacing = false
    }

    func remove() {
        keys().delete(provider)
        load(provider)
    }
}

/// One provider's API key: an empty field with "Paste a key", or the saved row with Replace and Remove.
struct BuiltinKeyField: View {
    let provider: BuiltinAgentProvider
    @StateObject private var model: BuiltinKeyModel
    @FocusState private var focused: Bool
    @State private var confirmRemove = false

    init(provider: BuiltinAgentProvider) {
        self.provider = provider
        _model = StateObject(wrappedValue: BuiltinKeyModel(provider: provider))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let saved = model.saved, model.showsSavedRow {
                savedRow(saved)
            } else {
                field
            }
            if model.refused {
                Text("The Keychain refused the key.").font(.caption).foregroundStyle(.red)
            }
        }
        .onChange(of: provider) { _, new in model.load(new) }
        .onAppear { model.load(provider) }
    }

    private var field: some View {
        HStack {
            SecureField("", text: $model.draft, prompt: Text("Paste a key"))
                .labelsHidden().textFieldStyle(.roundedBorder)
                .accessibilityLabel("\(provider.displayName) API key")
                .focused($focused)
                // The field only exists after Replace is pressed, so focus it once it appears.
                .onAppear { if model.replacing { focused = true } }
                .onSubmit(model.commit)
                .onChange(of: model.draft) { _, _ in model.commit() }
            if model.replacing { Button("Cancel", action: model.cancelReplace).buttonStyle(.bordered).pointerCursor() }
        }
    }

    private func savedRow(_ saved: String) -> some View {
        HStack(spacing: 10) {
            Text(saved).font(.system(size: 13, design: .monospaced)).textSelection(.disabled)
                .accessibilityLabel("\(provider.displayName) API key, saved, ending \(saved.suffix(4))")
            Label("Saved", systemImage: "checkmark.circle.fill")
                .font(.system(size: 12)).foregroundStyle(.green)
            Spacer(minLength: 8)
            Button("Replace", action: model.beginReplace)
            .buttonStyle(.bordered).pointerCursor()
            Button("Remove", role: .destructive) { confirmRemove = true }
                .buttonStyle(.bordered).pointerCursor()
        }
        .confirmationDialog("Remove the \(provider.displayName) API key?", isPresented: $confirmRemove) {
            Button("Remove", role: .destructive, action: model.remove)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("ironpet deletes it from the Keychain. The built-in agent cannot use \(provider.displayName) until you paste a key again.")
        }
    }
}
