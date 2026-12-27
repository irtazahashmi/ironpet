import Foundation
import IronPetKit

/// The half of a browser sign-in that waits for the redirect, for Composio and for any MCP server. The server sends the browser back to a loopback address, and
/// the host that signs in owns that address. The Mac app listens itself (`ComposioBrowserSignIn`), and the Windows and Linux host
/// supplies one for `POST /v1/composio/sign-in`.
package protocol ComposioRedirectListener: Sendable {
    /// Starts listening and answers the redirect address to register with Composio.
    func start() async throws -> String
    /// Waits for the one redirect and answers the address the browser was sent to. Throws when none arrives in time.
    func result() async throws -> URL
    /// Gives up waiting: `result()` throws and the port closes. A listener with nothing to close may keep the default.
    func cancel()
}

extension ComposioRedirectListener {
    package func cancel() {}
}

/// The Composio account the Mac's Settings → Connections page shows, for the desktop app. Every route here, reads too, is for the desktop
/// app on this machine: the list of apps is account data. The API key goes to the host's secret store and is never answered or logged.
@MainActor
package struct RemoteComposio {
    /// `desktop` is the answer of `RemoteDesktopHost.isLocalDesktop(_:local:)` for the calling device and connection. `redirect`
    /// makes the listener of one browser sign-in, and is nil on a host that has none.
    package init(composio: ComposioAPI?, desktop: Bool, sameMachine: Bool, redirect: (@Sendable () -> any ComposioRedirectListener)? = nil) {
        self.composio = composio
        self.desktop = desktop
        self.sameMachine = sameMachine
        self.redirect = redirect
    }

    private let composio: ComposioAPI?
    private let desktop: Bool
    /// `RemoteDesktopHost.isSameMachineDesktop(_:local:)`. The browser sign-in returns to this computer's loopback address, so only the
    /// desktop app on this computer can finish it.
    private let sameMachine: Bool
    private let redirect: (@Sendable () -> any ComposioRedirectListener)?

    private func account() throws -> ComposioAPI {
        guard desktop else { throw RemoteDesktopHost.desktopOnly() }
        guard let composio else { throw RemoteFailure(status: 503, code: APIError.Code.unavailable.rawValue, message: "this host has no Composio account") }
        return composio
    }

    /// Slugs are lowercase words, so a path cannot name anything else.
    private static func slug(_ text: String) throws -> String {
        let slug = text.lowercased()
        guard (1...64).contains(slug.count), slug.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else {
            throw RemoteFailure.invalid("an app is named by its slug, such as gmail")
        }
        return slug
    }

    private static func object(_ composio: ComposioAPI) -> [String: Any] {
        var state = "signed_out", label: Any = NSNull()
        switch composio.state {
        case .signedOut: break
        case .signingIn: state = "signing_in"
        case .signedIn(let account): state = "signed_in"; label = account
        }
        return [
            "state": state, "account": label, "uses_api_key": composio.usesAPIKey, "can_disconnect": composio.canDisconnectInApp,
            "loading": composio.loadingApps, "error": composio.error ?? NSNull(),
            "apps": composio.apps.map { app in
                [
                    "slug": app.slug, "name": app.name, "connected": app.connected, "account": app.account ?? NSNull(),
                    "accounts": app.accounts.map { ["id": $0.id, "label": $0.label ?? NSNull()] as [String: Any] },
                    "sign_in": composio.catalog.entry(app.slug)?.signIn.rawValue ?? "browser",
                ] as [String: Any]
            },
        ]
    }

    private static func object(_ entry: ComposioCatalog.Entry) -> [String: Any] {
        [
            "slug": entry.slug, "name": entry.name, "sign_in": entry.signIn.rawValue, "mark": entry.signIn.mark ?? NSNull(),
            "description": entry.description ?? NSNull(), "category": entry.category ?? NSNull(),
            "route": entry.route == .direct && entry.url != nil ? "direct" : "composio", "url": entry.url?.absoluteString ?? NSNull(),
        ]
    }

    /// `GET /v1/composio/catalog`: the picked apps by category, in order. The catalogue is compiled in, so this needs no Composio account.
    package func catalog() throws -> [String: Any] {
        guard desktop else { throw RemoteDesktopHost.desktopOnly() }
        let catalog = composio?.catalog ?? .shared
        return ["categories": catalog.categories.map { name in
            ["name": name, "apps": catalog.picked(in: name).map(Self.object)] as [String: Any]
        }, "total": catalog.entries.count]
    }

    /// `GET /v1/composio/search?q=`: up to 50 apps of the whole catalogue whose name or slug matches, best first.
    package func search(_ query: String) throws -> [String: Any] {
        guard desktop else { throw RemoteDesktopHost.desktopOnly() }
        let catalog = composio?.catalog ?? .shared
        return ["apps": catalog.search(String(query.prefix(100))).map(Self.object)]
    }

    /// `GET /v1/composio`. `refresh` reads the apps from Composio again, as the Mac page does when it opens.
    package func status(refresh: Bool) async throws -> [String: Any] {
        let composio = try account()
        await composio.loadCredential()
        if composio.isSignedIn, refresh || composio.apps.isEmpty { await composio.refreshApps() }
        return Self.object(composio)
    }

    /// `POST /v1/composio/sign-in`: starts the browser sign-in and answers `{url}`, the Composio page the desktop app opens in the
    /// system browser. The host finishes the sign-in itself when Composio redirects the browser to the host's loopback listener, and
    /// `GET /v1/composio` then says `signed_in` (or `signed_out` with the error). Until then the state is `signing_in`.
    package func signIn() async throws -> [String: Any] {
        let composio = try account()
        guard sameMachine else {
            throw RemoteDesktopHost.serverComputerOnly(reason: "the browser sign-in returns to this computer's loopback address, which a browser on another computer cannot reach.")
        }
        guard let makeListener = redirect else { throw RemoteDesktopHost.unavailable("Signing in with the browser") }
        // The saved credential is read first, so that reading it later cannot overwrite the state of this sign-in.
        await composio.loadCredential()
        if case .signingIn = composio.state {
            throw RemoteFailure(status: 409, code: APIError.Code.conflict.rawValue, message: "a sign-in is already waiting for the browser")
        }
        let listener = makeListener()
        let (links, link) = AsyncStream<URL?>.makeStream()
        let browser = ComposioAPI.Browser(redirect: { try await listener.start() }, authorize: { url in
            link.yield(url)
            return try await listener.result()
        })
        Task {
            await composio.signIn(browser: browser)
            // A sign-in that ended before it had a page to open (Composio did not answer) ends the wait with no address.
            link.yield(nil)
            link.finish()
        }
        for await url in links {
            guard let url else { break }
            return ["url": url.absoluteString]
        }
        throw RemoteFailure(status: 502, code: "composio", message: composio.error ?? "Composio's sign-in could not start")
    }

    /// `PUT /v1/composio/key` with `{key}`.
    package func saveKey(_ body: [String: Any]) async throws -> [String: Any] {
        let composio = try account()
        guard let key = (body["key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty, key.count <= 512 else {
            throw RemoteFailure.invalid("key must be the Composio API key")
        }
        composio.saveAPIKey(key)
        guard composio.isSignedIn else { throw RemoteFailure(status: 500, code: APIError.Code.failed.rawValue, message: "the host could not store the key") }
        await composio.refreshApps()
        return Self.object(composio)
    }

    /// `DELETE /v1/composio`.
    package func signOut() throws -> [String: Any] {
        let composio = try account()
        composio.signOut()
        return Self.object(composio)
    }

    /// `POST /v1/composio/apps/:slug/connect`: the address where the person approves the connection, or `{connected:true}` when Composio
    /// already has an active account for the app.
    package func connect(_ slug: String) async throws -> [String: Any] {
        let composio = try account()
        let app = try Self.slug(slug)
        do {
            switch try await composio.connect(app) {
            case .connected: return ["connected": true]
            case .link(let url): return ["url": url.absoluteString]
            }
        } catch {
            throw RemoteFailure(status: 502, code: "composio", message: error.localizedDescription)
        }
    }

    /// `POST /v1/composio/apps/:slug/disconnect`.
    package func disconnect(_ slug: String) async throws -> [String: Any] {
        let composio = try account()
        let app = try Self.slug(slug)
        do { try await composio.disconnect(app) } catch {
            throw RemoteFailure(status: 502, code: "composio", message: error.localizedDescription)
        }
        return Self.object(composio)
    }
}
