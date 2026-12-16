import Foundation

/// What the first-run screens of the desktop app ask the host for beyond the settings routes: the models of an agent, the built-in
/// agent's download and key, and the drawing of a new pet. Only a host that can do these attaches one (the Mac app does), and the
/// `/v1/onboarding/...` routes answer `503` without it.
@MainActor
package protocol OnboardingHostControl: AnyObject {
    /// The models `agent` offers, read without a chat. Nil when the agent cannot start, needs a sign-in or lists none.
    func models(agent id: String) async -> [ChatModel]?
    /// The built-in agent's download.
    var builtinState: BuiltinAgentSetup.State { get }
    /// Starts the download and returns at once. The state shows its progress.
    func installBuiltin()
    /// Whether a key is saved for the provider.
    func builtinKeySet(_ provider: BuiltinAgentProvider) -> Bool
    /// Saves the key in the secret store and makes the provider the built-in agent's. A blank key removes it. False when the store refused.
    func saveBuiltinKey(_ key: String, provider: BuiltinAgentProvider) -> Bool
    /// Makes the provider the built-in agent's and leaves every saved key alone.
    func setBuiltinProvider(_ provider: BuiltinAgentProvider)
    /// The provider the built-in agent uses now.
    var builtinProvider: BuiltinAgentProvider { get }
    /// Starts drawing a pet as a background job. Ignored for a blank description and while one runs.
    func startPet(description: String)
    var petState: PetCreation.State { get }
}
