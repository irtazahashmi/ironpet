import IronPetCore
import IronPetKit
import SwiftUI

/// A drop-down of the saved API keys for one feature. Its last item adds a key and selects it here.
struct APIKeyPicker: View {
    let use: APIKeyUse
    let label: String
    @ObservedObject private var keys = APIKeys.live
    @State private var adding = false

    private static let addTag = "add-new-key"

    init(use: APIKeyUse, label: String = "API key") {
        self.use = use
        self.label = label
    }

    var body: some View {
        Picker(label, selection: Binding(
            get: { keys.selectedID(for: use) ?? "" },
            set: { id in
                if id == Self.addTag { adding = true } else { keys.select(use, id.isEmpty ? nil : id) }
            })) {
            Text("No key selected").tag("")
            ForEach(keys.choices(for: use)) { Text($0.title).tag($0.id) }
            Divider()
            Text("Add new key…").tag(Self.addTag)
        }
        .accessibilityIdentifier("apikey.picker.\(use.rawValue)")
        .sheet(isPresented: $adding) { AddAPIKeySheet(use: use) }
    }
}

/// Asks for a title and a value. With `use` the new key is selected for that feature.
struct AddAPIKeySheet: View {
    let use: APIKeyUse?
    @ObservedObject private var keys = APIKeys.live
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var value = ""
    @State private var problem: String?

    init(use: APIKeyUse?) {
        self.use = use
        _title = State(initialValue: "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add new key").font(.headline)
            TextField("Title", text: $title, prompt: Text("For example, OpenAI work"))
                .accessibilityIdentifier("apikey.add.title")
            SecureField("Key", text: $value, prompt: Text("Paste the key"))
                .accessibilityIdentifier("apikey.add.value")
            if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
            Text("ironpet keeps the key in your Keychain. The title is all that goes in config.json.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Save", action: save).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func save() {
        do {
            try keys.add(title: title, value: value, use: use)
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}

private struct ReplaceAPIKeySheet: View {
    let entry: Config.APIKeyList.Entry
    @ObservedObject private var keys = APIKeys.live
    @Environment(\.dismiss) private var dismiss
    @State private var value = ""
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Replace \"\(entry.title)\"").font(.headline)
            SecureField("New key", text: $value, prompt: Text("Paste the new key"))
            if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
            Text("Every feature that uses this key switches to the new one at its next request.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Replace") {
                    do {
                        try keys.replace(entry.id, value: value)
                        dismiss()
                    } catch { problem = error.localizedDescription }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}

private struct RenameAPIKeySheet: View {
    let entry: Config.APIKeyList.Entry
    @ObservedObject private var keys = APIKeys.live
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var problem: String?

    init(entry: Config.APIKeyList.Entry) {
        self.entry = entry
        _title = State(initialValue: entry.title)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename key").font(.headline)
            TextField("Title", text: $title)
            if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Rename") {
                    do {
                        try keys.rename(entry.id, to: title)
                        dismiss()
                    } catch { problem = error.localizedDescription }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}

/// Settings → API keys: every saved key with the features that use it.
struct APIKeysSettings: View {
    @ObservedObject private var keys = APIKeys.live
    @State private var adding = false
    @State private var replacing: Config.APIKeyList.Entry?
    @State private var renaming: Config.APIKeyList.Entry?
    @State private var removing: Config.APIKeyList.Entry?

    var body: some View {
        Form {
            Section {
                if keys.keys.isEmpty {
                    Text("No keys yet.").foregroundStyle(.secondary)
                }
                ForEach(keys.keys) { entry in row(entry) }
                Button("Add key…") { adding = true }
                    .accessibilityIdentifier("apikeys.add")
            } header: {
                Text("API keys")
            } footer: {
                Text("Each feature that needs a key has a drop-down of these keys. Keys are kept in your Keychain. config.json holds only each key's title.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $adding) { AddAPIKeySheet(use: nil) }
        .sheet(item: $replacing) { ReplaceAPIKeySheet(entry: $0) }
        .sheet(item: $renaming) { RenameAPIKeySheet(entry: $0) }
        .confirmationDialog(removing.map { "Remove \"\($0.title)\"?" } ?? "", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { entry in
            Button("Remove", role: .destructive) { keys.remove(entry.id) }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            Text(keys.removalPrompt(for: entry.id))
        }
    }

    private func row(_ entry: Config.APIKeyList.Entry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(entry.title).fontWeight(.medium)
                Spacer(minLength: 8)
                if let masked = keys.masked(entry.id) {
                    Text(masked).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary).textSelection(.disabled)
                }
            }
            Text(keys.usage(of: entry.id)).font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Replace…") { replacing = entry }
                Button("Rename…") { renaming = entry }
                Button("Remove", role: .destructive) { removing = entry }
            }
            .buttonStyle(.bordered).controlSize(.small)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(entry.title), \(keys.usage(of: entry.id))")
    }
}
