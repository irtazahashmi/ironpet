import Foundation
import IronPetCore

/// The first-run helpers the desktop app reaches through `/v1/onboarding/...`: the Mac's own agent probe, built-in agent download and
/// pet creation, so a Windows or Linux desktop app does what the Mac's onboarding does.
@MainActor
final class MacOnboardingHost: OnboardingHostControl {
    init(spawner: ProcessSpawner, creation: PetCreation, setup: BuiltinAgentSetup = .shared) {
        self.spawner = spawner
        self.creation = creation
        self.setup = setup
    }

    private let spawner: ProcessSpawner
    private let creation: PetCreation
    private let setup: BuiltinAgentSetup

    func models(agent id: String) async -> [ChatModel]? {
        guard let agent = AgentCatalog.all.first(where: { $0.id == id }) else { return nil }
        return await ACPProbe.models(for: agent, spawner: spawner)
    }

    var builtinState: BuiltinAgentSetup.State { setup.state }

    func installBuiltin() {
        guard !setup.isInstalling, !setup.isReady else { return }
        setup.dismissFailure()
        Task { await setup.install() }
    }

    func builtinKeySet(_ provider: BuiltinAgentProvider) -> Bool { BuiltinAgent.keys.isSet(provider) }

    func setBuiltinProvider(_ provider: BuiltinAgentProvider) {
        ConfigStore.shared.update { $0.chat.builtinProvider = provider.rawValue }
    }

    func saveBuiltinKey(_ key: String, provider: BuiltinAgentProvider) -> Bool {
        let saved: Bool
        if key.isEmpty {
            BuiltinAgent.keys.delete(provider)
            saved = true
        } else {
            saved = BuiltinAgent.keys.save(key, for: provider)
        }
        if saved { ConfigStore.shared.update { $0.chat.builtinProvider = provider.rawValue } }
        return saved
    }

    var builtinProvider: BuiltinAgentProvider { BuiltinAgent.provider() }

    /// The last attempt that finished. The app acknowledges a finished attempt at once, so this keeps it for the desktop app's next read.
    private var finished: PetCreation.State?

    func record(_ state: PetCreation.State) {
        switch state {
        case .ready, .failed: finished = state
        default: break
        }
    }

    func startPet(description: String) {
        guard !creation.state.isCreating else { return }
        finished = nil
        creation.start(description: description)
    }

    var petState: PetCreation.State {
        creation.state == .idle ? (finished ?? .idle) : creation.state
    }
}
