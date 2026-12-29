import Foundation
import IronPetCore

extension RemoteServer {
    /// `GET` and `PUT /v1/settings/sessions`: where Open takes a session, and which coding agents ironpet watches. The desktop app
    /// may call them on this computer or, with Full control, from another one. A phone gets `403 desktop_only`.
    func addSessionSettingsRoutes(to router: Router) {
        router.get("/v1/settings/sessions") { [self] _, context in
            await self.desktopHost(context) { host in
                guard host.desktop else { throw RemoteDesktopHost.desktopOnly() }
                return RemoteSessionSettings(api: host.api).get()
            }
        }
        router.put("/v1/settings/sessions") { [self] request, context in
            let body = try await Self.object(request, context)
            return await self.desktopHost(context) { host in
                guard host.desktop else { throw RemoteDesktopHost.desktopOnly() }
                return try RemoteSessionSettings(api: host.api).put(body)
            }
        }
    }
}
