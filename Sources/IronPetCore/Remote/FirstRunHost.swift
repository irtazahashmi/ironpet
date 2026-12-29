import Foundation

/// The first-run helpers the desktop app reaches through `/v1/onboarding/...`: the agent probe, the built-in agent's download and keys,
/// and pet creation. The Mac app and the Windows and Linux host each build one over their own spawner and pet creation.
@MainActor
package final class FirstRunHost: OnboardingHostControl {
    package init(spawner: ProcessSpawner, creation: PetCreation, setup: BuiltinAgentSetup = .shared, config: ConfigStore = .shared) {
        self.spawner = spawner
        self.creation = creation
        self.setup = setup
        self.config = config
    }

    private let spawner: ProcessSpawner
    private let creation: PetCreation
    private let setup: BuiltinAgentSetup
    private let config: ConfigStore

    package func models(agent id: String) async -> [ChatModel]? {
        guard let agent = AgentCatalog.all.first(where: { $0.id == id }) else { return nil }
        return await ACPProbe.models(for: agent, spawner: spawner)
    }

    package var builtinState: BuiltinAgentSetup.State { setup.state }

    package func installBuiltin() {
        guard !setup.isInstalling, !setup.isReady else { return }
        setup.dismissFailure()
        Task { await setup.install() }
    }

    package func builtinKeySet(_ provider: BuiltinAgentProvider) -> Bool { BuiltinAgent.keys.isSet(provider) }

    package func setBuiltinProvider(_ provider: BuiltinAgentProvider) {
        config.update { $0.chat.builtinProvider = provider.rawValue }
    }

    package func saveBuiltinKey(_ key: String, provider: BuiltinAgentProvider) -> Bool {
        let saved: Bool
        if key.isEmpty {
            BuiltinAgent.keys.delete(provider)
            saved = true
        } else {
            saved = BuiltinAgent.keys.save(key, for: provider)
        }
        if saved { config.update { $0.chat.builtinProvider = provider.rawValue } }
        return saved
    }

    package var builtinProvider: BuiltinAgentProvider { BuiltinAgent.provider(config: config.config) }

    /// The last attempt that finished. The app acknowledges a finished attempt at once, so this keeps it for the desktop app's next read.
    private var finished: PetCreation.State?

    package func record(_ state: PetCreation.State) {
        switch state {
        case .ready, .failed: finished = state
        default: break
        }
    }

    package func startPet(description: String) {
        guard !creation.state.isCreating else { return }
        finished = nil
        creation.start(description: description)
    }

    package var petState: PetCreation.State {
        creation.state == .idle ? (finished ?? .idle) : creation.state
    }
}
