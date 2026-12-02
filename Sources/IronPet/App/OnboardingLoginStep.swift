import AppKit
import SwiftUI

/// The Open at login step. The switch is on by default, and Continue registers the login item only when it is on. A refusal
/// from macOS stays on the step with the error and a button for System Settings, and a second Continue moves on, so a user
/// who cannot register is not stuck. Settings reads `LoginItem.isEnabled`, which shows the real state either way.
@MainActor
final class LoginStepModel: ObservableObject {
    @Published var enabled = true {
        didSet { if enabled != oldValue { error = nil } }
    }
    @Published private(set) var error: String?

    private let service: LoginItemService
    private let openURL: (URL) -> Void

    init(service: LoginItemService = SystemLoginItemService(), openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        self.service = service
        self.openURL = openURL
    }

    /// Applies the choice. Returns true when the step may move on.
    func confirm() -> Bool {
        guard enabled else {
            // Back from a later step can return here after Continue registered the item, so switching off undoes it.
            if service.isEnabled { try? service.unregister() }
            return true
        }
        if error != nil { return true }
        do {
            try service.register()
            return true
        } catch {
            self.error = "macOS did not allow it: \(error.localizedDescription)"
            return false
        }
    }

    /// The line for the ready screen.
    var answer: String {
        if !enabled { return "Off" }
        return error == nil ? "On" : "Off, macOS did not allow it"
    }

    func openLoginItemsSettings() { openURL(LoginItem.settingsURL) }
}

struct OnboardingLoginStep: View {
    @ObservedObject var model: LoginStepModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PetBubble { Text("Want me back after a restart? I can open when you log in, so I'm already here.") }
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Open IronPet when I log in", isOn: $model.enabled)
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("onboarding.login.toggle")
                if let error = model.error {
                    Text(error).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    Button("Open Login Items settings") { model.openLoginItemsSettings() }
                        .accessibilityIdentifier("onboarding.login.openSettings")
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .frame(maxWidth: 560, alignment: .leading)
            .cardBackground()
            .padding(.leading, 40)
        }
    }
}
