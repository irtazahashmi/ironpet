import IronPetKit
import SwiftUI

/// Signing in to Composio and connecting apps. The onboarding Apps step and Settings show the same section.
struct ComposioSection: View {
    let model: PhoneComposioModel
    @State private var apiKey = ""
    @State private var showsKey = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Section("Apps through Composio") {
            switch model.state {
            case .signedOut:
                Text("Composio connects Gmail, Calendar, Slack, Notion and more. The agent reads and acts in them from this phone.").font(.footnote).foregroundStyle(.secondary)
                Button("Sign in with Composio") { Task { await model.signIn() } }.accessibilityIdentifier("composio-sign-in")
                Button(showsKey ? "Hide API key" : "Use a Composio API key instead") { showsKey.toggle() }
                if showsKey {
                    SecureField("Composio API key", text: $apiKey).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("composio-key")
                    Button("Save key") { model.saveAPIKey(apiKey); apiKey = "" }.disabled(apiKey.trimmingCharacters(in: .whitespaces).isEmpty)
                        .accessibilityIdentifier("composio-save-key")
                }
            case .signingIn:
                HStack { ProgressView(); Text("Waiting for Composio") }
            case .signedIn(let account):
                LabeledContent("Signed in", value: account).accessibilityIdentifier("composio-account")
                ForEach(OnboardingApps.tiles) { tile in
                    let connected = model.apps.first { $0.slug == tile.slug }?.connected == true
                    HStack {
                        Text(tile.name)
                        Spacer()
                        if connected { Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green).labelStyle(.titleAndIcon).font(.footnote) }
                        else { Button("Connect") { Task { await model.connect(tile.slug) } }.buttonStyle(.bordered) }
                    }.accessibilityIdentifier("composio-app-\(tile.slug)")
                }
                if model.loadingApps { ProgressView() }
                Button("Sign out of Composio", role: .destructive) { model.signOut() }.accessibilityIdentifier("composio-sign-out")
            }
            if let error = model.error { Text(error).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("composio-error") }
        }
        .task { if model.isSignedIn { await model.refreshApps() } }
        // The person approved an app in the browser and came back, so the list reads again.
        .onChange(of: scenePhase) { _, phase in if phase == .active, model.isSignedIn { Task { await model.refreshApps() } } }
    }
}
