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

    /// The apps outside the picked list that are known to be connected. See `ComposioKnownApps`.
    package let known: ComposioKnownApps
    package let catalog: ComposioCatalog

    /// `known` defaults to a store that is not saved, so a test or a preview never writes to the data folder.
    package init(store: ComposioCredentialStore, transport: @escaping ComposioOAuth.Transport, now: @escaping () -> Date = Date.init,
                 known: ComposioKnownApps = ComposioKnownApps(), catalog: ComposioCatalog = .shared) {
        account = ComposioAccount(store: store, transport: transport, now: now, deferringLoad: true)
        self.known = known
        self.catalog = catalog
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
    package func signOut() { account.signOut(); known.clear() }
    /// Reads the saved credential off the main thread. See `ComposioAccount.loadCredential()`.
    package func loadCredential() async { await account.loadCredential() }
    /// Reads the credential again after the key it uses was replaced or another was picked.
    package func reloadCredential() async { await account.reloadCredential() }
    @discardableResult package func renewIfNeeded() async -> Bool { await account.renewIfNeeded() }
    package func scheduleRenewal() { account.scheduleRenewal() }

    /// The apps to ask Composio about: the picked apps, then the others known to be connected.
    package var requestedApps: [(slug: String, name: String)] {
        let picked = catalog.picked.map { ($0.slug, $0.name) }
        let taken = Set(picked.map(\.0))
        return picked + known.slugs.filter { !taken.contains($0) }.map { ($0, catalog.name(of: $0)) }
    }

    /// Reloads the status of the picked and known apps, and remembers the ones connected.
    package func refreshApps() async {
        await account.refreshApps(requested: requestedApps)
        remember()
    }

    /// Checks one app again, such as when the app becomes active after the user approved it in the browser.
    @discardableResult package func recheck(_ app: String) async -> ComposioApp? {
        let row = await account.recheck(app, name: catalog.name(of: app.lowercased()))
        remember()
        return row
    }

    package typealias ConnectResult = ComposioAccount.ConnectResult

    package func connect(_ app: String) async throws -> ConnectResult {
        let result = try await account.connect(app, name: catalog.name(of: app.lowercased()))
        remember()
        return result
    }

    /// Waits for the user to approve `app` in the browser: checks it every few seconds for up to three minutes.
    @discardableResult package func watchConnection(_ app: String, every interval: Duration = .seconds(3), for timeout: Duration = .seconds(180)) async -> Bool {
        let connected = await account.watchConnection(app, every: interval, for: timeout)
        remember()
        return connected
    }

    package func disconnect(_ app: String) async throws { try await account.disconnect(app, name: catalog.name(of: app.lowercased())) }

    /// Notes the apps an agent named in a `COMPOSIO_MANAGE_CONNECTIONS` call, so Settings lists them at the next refresh.
    package func noteAgentCall(_ arguments: [String: Any]) {
        known.add(ComposioKnownApps.slugs(inArguments: arguments))
    }

    private func remember() {
        known.add(apps.filter(\.connected).map(\.slug).filter { catalog.entry($0)?.isPicked != true })
    }

    /// Sends an agent's Composio request (`tools/list`, `tools/call`) to Composio with the credential held here, renewed first. The agents
    /// reach this through ironpet's own MCP server, so none of them is given the credential. Throws while signed out.
    package func mcpRequest(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        guard await renewIfNeeded(), let client = account.client else { throw ComposioOAuth.Failure(message: "Sign in to Composio first.") }
        return try await client.request(method, params)
    }
}
