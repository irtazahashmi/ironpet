import IronPetCore
import SwiftUI

/// The short step before the first Composio app connects: what Composio is, then "Continue with Composio" or an API key. After the
/// Composio sign-in the flow goes on to the app's own page, so the user does not press Connect twice.
struct ConnectStepView: View {
    @ObservedObject var flow: ConnectFlow
    @State private var usingKey: Bool
    @State private var key = ""

    init(flow: ConnectFlow, usingKey: Bool = false) {
        self.flow = flow
        _usingKey = State(initialValue: usingKey)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                if let slug = flow.slug { AppIcon(slug: slug, name: flow.appName).frame(width: 36, height: 36) }
                Text(flow.step?.title ?? "Connect with Composio").font(.title3.weight(.semibold))
            }
            Text(flow.step?.body ?? "").fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
            if flow.state == .signingInComposio(flow.slug ?? "") {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(flow.message ?? "")
                }
                .accessibilityIdentifier("connect.step.waiting")
            } else if usingKey {
                SecureField("Composio API key", text: $key).textFieldStyle(.roundedBorder).accessibilityIdentifier("connect.step.key")
            }
            HStack {
                Button("Cancel", role: .cancel) { flow.cancel() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("connect.step.cancel")
                Spacer()
                if usingKey {
                    Button("Back") { usingKey = false }.disabled(flow.state != .composioStep(flow.slug ?? ""))
                    Button("Use key") { Task { await flow.useAPIKey(key) } }
                        .disabled(key.trimmingCharacters(in: .whitespaces).isEmpty || flow.state != .composioStep(flow.slug ?? ""))
                        .keyboardShortcut(.defaultAction).accessibilityIdentifier("connect.step.useKey")
                } else {
                    Button(flow.step?.apiKeyTitle ?? "Use an API key") { usingKey = true }
                        .disabled(flow.state != .composioStep(flow.slug ?? "")).accessibilityIdentifier("connect.step.apiKey")
                    Button(flow.step?.continueTitle ?? "Continue with Composio") { Task { await flow.continueWithComposio() } }
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        .disabled(flow.state != .composioStep(flow.slug ?? "")).accessibilityIdentifier("connect.step.continue")
                }
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}

extension View {
    /// Shows the Composio step as a sheet while `flow` is in it. Closing the sheet cancels the flow.
    func connectStepSheet(_ flow: ConnectFlow) -> some View {
        sheet(isPresented: Binding(get: { flow.showsStep }, set: { if !$0, flow.showsStep { flow.cancel() } })) { ConnectStepView(flow: flow) }
    }
}
