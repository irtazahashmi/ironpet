import SwiftUI

/// Whether the phone agent asks before it sends, and the tools it may run without asking. Shown in Settings under the phone agent.
struct ApprovalSection: View {
    @Bindable var policy: PhoneApprovalPolicy

    var body: some View {
        Section {
            Picker("Permission cards", selection: $policy.mode) {
                ForEach(PhoneApprovalMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline).labelsHidden()
            .accessibilityIdentifier("settings-approval-mode")
        } header: {
            Text("Sending and posting")
        } footer: {
            Text("With Don't ask, the agent sends email, posts messages, deletes and pays through Composio without confirmation. Tools on a computer still ask unless you allow them one by one.")
        }
        Section {
            if policy.allowed.isEmpty {
                Text("Nothing yet. Tap Always allow on a permission card to add a tool.").foregroundStyle(.secondary)
                    .accessibilityIdentifier("settings-always-allow-empty")
            }
            ForEach(policy.allowed) { tool in
                LabeledContent(tool.name, value: tool.kind == .mac ? "Computer" : "Composio")
                    .accessibilityIdentifier("settings-always-allow-\(tool.key)")
                    .swipeActions { Button("Remove", role: .destructive) { policy.remove(tool) } }
            }
        } header: {
            Text("Always allowed")
        }
    }
}
