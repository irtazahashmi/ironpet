import Foundation
#if canImport(Combine)
import Combine
#endif
import IronPetKit

/// Signing in to Composio and the apps connected through it. Settings and the onboarding Apps step read `state` and `apps` and call
/// `signIn`, `signOut`, `saveAPIKey` and `connect`. The agents never call this: ironpet's own MCP server lists Composio's tools
/// and passes their calls on through `mcpRequest`. The sign-in itself is `ComposioAccount` in IronPetKit, which the iPhone app uses too.
@MainActor
package final class ComposioAPI: ObservableObject {
    package typealias State = ComposioAccount.State
    package typealias Browser = ComposioAccount.Browser

    private let account: ComposioAccount

    package init(store: ComposioCredentialStore, transport: @escaping ComposioOAuth.Transport, now: @escaping () -> Date = Date.init) {
        account = ComposioAccount(store: store, transport: transport, now: now, deferringLoad: true)
        // Linux has no Combine, and nothing there observes the account.
        #if canImport(Combine)
        account.onChange = { [weak self] in self?.objectWillChange.send() }
        #endif
    }

    package var state: State { account.state }
    package var apps: [ComposioApp] { account.apps }
    package var error: String? { account.error }
    package var loadingApps: Bool { account.loadingApps }

    package static let serverName = ComposioApproval.server

    package var isSignedIn: Bool { account.isSignedIn }
    package var usesAPIKey: Bool { account.usesAPIKey }
    package var canDisconnectInApp: Bool { account.canDisconnectInApp }

    package func signIn(browser: Browser) async { await account.signIn(browser: browser) }
    package func cancelSignIn() { account.cancelSignIn() }
    package func saveAPIKey(_ key: String) { account.saveAPIKey(key) }
    package func signOut() { account.signOut() }
    /// Reads the saved credential off the main thread. See `ComposioAccount.loadCredential()`.
    package func loadCredential() async { await account.loadCredential() }
    /// Reads the credential again after the key it uses was replaced or another was picked.
    package func reloadCredential() async { await account.reloadCredential() }
    @discardableResult package func renewIfNeeded() async -> Bool { await account.renewIfNeeded() }
    package func scheduleRenewal() { account.scheduleRenewal() }
    package func refreshApps() async { await account.refreshApps() }
    package func connect(_ app: String) async throws -> URL { try await account.connect(app) }
    package func disconnect(_ app: String) async throws { try await account.disconnect(app) }

    /// Sends an agent's Composio request (`tools/list`, `tools/call`) to Composio with the credential held here, renewed first. The agents
    /// reach this through ironpet's own MCP server, so none of them is given the credential. Throws while signed out.
    package func mcpRequest(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        guard await renewIfNeeded(), let client = account.client else { throw ComposioOAuth.Failure(message: "Sign in to Composio first.") }
        return try await client.request(method, params)
    }
}
