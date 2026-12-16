import IronPetCore
import SwiftUI

/// One provider's API key: a drop-down of the saved keys. Onboarding and Settings share it.
struct BuiltinKeyField: View {
    let provider: BuiltinAgentProvider

    var body: some View {
        APIKeyPicker(use: .builtin(provider), label: "\(provider.displayName) API key")
    }
}
