import IronPetCore
import SwiftUI

/// The one "Keychain access needed" state. ironpet keeps every secret in one Keychain item and reads it once per run without a
/// prompt. When that read needs the user (after an update changed the app's signature), this model shows one button, and the button
/// asks once for everything. Telegram, sync and the key list start by themselves afterwards.
@MainActor
final class KeychainAccessModel: ObservableObject {
    @Published private(set) var needsUnlock = false
    @Published private(set) var unlocking = false
    /// Runs after an unlock succeeded: whatever waited on a secret starts.
    var onUnlocked: () async -> Void = {}
    private var store: CombinedSecretStore?

    func attach(_ store: CombinedSecretStore) {
        self.store = store
        needsUnlock = store.access == .needsUnlock
        store.didChangeAccess = { [weak self] access in
            Task { @MainActor in self?.needsUnlock = access == .needsUnlock }
        }
    }

    /// The prompt runs on a background thread, so the main thread never waits on it.
    func unlock() {
        guard let store, !unlocking else { return }
        unlocking = true
        Task {
            let access = await Task.detached { store.unlock() }.value
            unlocking = false
            needsUnlock = access == .needsUnlock
            if access == .ready { await onUnlocked() }
        }
    }
}

/// The button at the top of Settings while the Keychain waits for the user.
struct KeychainAccessBanner: View {
    @ObservedObject var access: KeychainAccessModel

    var body: some View {
        if access.needsUnlock {
            KeychainAccessRow(allow: access.unlock)
                .disabled(access.unlocking)
                .padding(12)
                .background(.orange.opacity(0.12))
                .accessibilityIdentifier("keychain.access")
        }
    }
}
