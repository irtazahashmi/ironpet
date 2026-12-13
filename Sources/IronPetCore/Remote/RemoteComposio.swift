import Foundation
import IronPetKit

/// The Composio account the Mac's Settings → Connections page shows, for the desktop app. Every route here, reads too, is for the desktop
/// app on this machine: the list of apps is account data. The API key goes to the host's secret store and is never answered or logged.
@MainActor
package struct RemoteComposio {
    /// `desktop` is the answer of `RemoteDesktopHost.isLocalDesktop(_:local:)` for the calling device and connection.
    package init(composio: ComposioAPI?, desktop: Bool) {
        self.composio = composio
        self.desktop = desktop
    }

    private let composio: ComposioAPI?
    private let desktop: Bool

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
            "apps": composio.apps.map { ["slug": $0.slug, "name": $0.name, "connected": $0.connected, "account": $0.account ?? NSNull()] as [String: Any] },
        ]
    }

    /// `GET /v1/composio`. `refresh` reads the apps from Composio again, as the Mac page does when it opens.
    package func status(refresh: Bool) async throws -> [String: Any] {
        let composio = try account()
        await composio.loadCredential()
        if composio.isSignedIn, refresh || composio.apps.isEmpty { await composio.refreshApps() }
        return Self.object(composio)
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

    /// `POST /v1/composio/apps/:slug/connect`: the address where the person approves the connection.
    package func connect(_ slug: String) async throws -> [String: Any] {
        let composio = try account()
        let app = try Self.slug(slug)
        do { return ["url": try await composio.connect(app).absoluteString] } catch {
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
