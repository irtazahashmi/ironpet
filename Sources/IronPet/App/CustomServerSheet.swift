import IronPetCore
import SwiftUI

/// The sheet for adding or editing a custom MCP server. Test shows the tools the server has or the error, and Save stays off until the
/// fields as they are now passed it. A local command shows its full command line and asks before it first runs.
struct CustomServerSheet: View {
    @ObservedObject var form: CustomServerForm
    let close: () -> Void
    @State private var asking: Bool

    init(form: CustomServerForm, asking: Bool = false, close: @escaping () -> Void) {
        self.form = form
        self.close = close
        _asking = State(initialValue: asking)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $form.name, prompt: Text("My server")).accessibilityIdentifier("custom.name")
                    Picker("Connect by", selection: $form.kind) {
                        ForEach(CustomServerForm.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).accessibilityIdentifier("custom.kind")
                }
                if form.kind == .remote { remoteFields } else { commandFields }
                Section {
                    testRow
                    if let error = form.validationError, !(form.name.isEmpty && form.address.isEmpty && form.command.isEmpty) {
                        Text(error).font(.caption).foregroundStyle(.secondary)
                    }
                } header: { Text("Test") }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if let error = form.saveError { Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange).lineLimit(2) }
                Spacer()
                Button("Cancel", role: .cancel, action: close).keyboardShortcut(.cancelAction).accessibilityIdentifier("custom.cancel")
                Button(form.saveTitle) { Task { if await form.save() { close() } } }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!form.canSave)
                    .accessibilityIdentifier("custom.save")
            }
            .padding(14)
        }
        .frame(width: 500, height: 640)
    }

    // MARK: Fields

    @ViewBuilder private var remoteFields: some View {
        Section {
            TextField("Address", text: $form.address, prompt: Text("https://example.com/mcp")).accessibilityIdentifier("custom.address")
            Picker("Sign-in", selection: $form.auth) {
                ForEach(CustomServerForm.authChoices, id: \.self) { Text(CustomServerForm.title(of: $0)).tag($0) }
            }
            .accessibilityIdentifier("custom.auth")
            switch form.auth {
            case .token:
                SecureField("Token", text: $form.token).accessibilityIdentifier("custom.token")
            case .header:
                TextField("Header name", text: $form.headerName, prompt: Text("X-Api-Key")).accessibilityIdentifier("custom.headerName")
                SecureField("Header value", text: $form.headerValue).accessibilityIdentifier("custom.headerValue")
            case .oauth, .none:
                EmptyView()
            }
        } footer: {
            if form.auth == .oauth {
                Text("The server's own sign-in page opens in your browser when you press Save. Tokens are kept in your Keychain.").font(.caption)
            } else if form.auth != .none {
                Text("The value is kept in your Keychain, not in a settings file.").font(.caption)
            }
        }
    }

    @ViewBuilder private var commandFields: some View {
        Section {
            TextField("Command", text: $form.command, prompt: Text("npx")).accessibilityIdentifier("custom.command")
            TextField("Arguments", text: $form.arguments, prompt: Text("-y @example/mcp-server")).accessibilityIdentifier("custom.arguments")
            ForEach($form.environment) { $row in
                HStack {
                    TextField("Name", text: $row.name, prompt: Text("API_TOKEN")).frame(maxWidth: 160)
                    SecureField("Value", text: $row.value)
                    Button { form.environment.removeAll { $0.id == row.id } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.plain).accessibilityLabel("Remove value")
                }
            }
            Button("Add environment value") { form.environment.append(.init()) }.accessibilityIdentifier("custom.addEnvironment")
        } header: {
            Text("Command")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let line = form.commandLine, !form.command.isEmpty {
                    Text("IronPet will run:").font(.caption)
                    Text(line).font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled).padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                        .accessibilityIdentifier("custom.commandLine")
                }
                Text("Environment values are kept in your Keychain. Only you can add a command: no agent can.").font(.caption)
            }
        }
    }

    // MARK: Test

    @ViewBuilder private var testRow: some View {
        if asking, let line = form.commandLine {
            VStack(alignment: .leading, spacing: 8) {
                Text("Run this command on your Mac?").font(.system(size: 13, weight: .semibold))
                Text(line).font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled)
                Text("It runs with your user's permissions, once now to list its tools.").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Cancel") { asking = false }
                    Button("Run and test") { form.confirmCommand(); asking = false; Task { await form.test() } }
                        .buttonStyle(.borderedProminent).accessibilityIdentifier("custom.confirmRun")
                }
            }
        } else {
            HStack {
                Button("Test") { if form.needsConfirmation { asking = true } else { Task { await form.test() } } }
                    .disabled(!form.canTest).accessibilityIdentifier("custom.test")
                if form.outcome == .testing { ProgressView().controlSize(.small) }
                if !form.testsBeforeSaving { Text("Signing in is the test. It runs when you press Save.").font(.caption).foregroundStyle(.secondary) }
            }
            switch form.visibleOutcome {
            case .tools(let tools):
                Label(tools.isEmpty ? "Connected. The server lists no tools." : "Found \(tools.count) \(tools.count == 1 ? "tool" : "tools")",
                      systemImage: "checkmark.circle").foregroundStyle(.green).accessibilityIdentifier("custom.result")
                ForEach(tools.prefix(8), id: \.name) { tool in
                    VStack(alignment: .leading, spacing: 0) {
                        Text(tool.name).font(.system(size: 12, design: .monospaced))
                        if let description = tool.description { Text(description).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    }
                }
                if tools.count > 8 { Text("and \(tools.count - 8) more").font(.caption).foregroundStyle(.secondary) }
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
                    .accessibilityIdentifier("custom.result")
            case .untested, .testing:
                EmptyView()
            }
        }
    }
}
