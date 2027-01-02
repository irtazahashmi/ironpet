import Foundation
import IronPetCore

/// What the Wispr Flow bridge reads. The Mac server supplies the real one, over Wispr Flow's local history.
package protocol WisprFeed: AnyObject, Sendable {
    /// False when Wispr Flow is not installed on this computer.
    var isAvailable: Bool { get }
    /// The newest history row now, so a client that starts listening skips what was said before.
    func newestRow() -> Int64
    /// The dictations after `row` that Wispr addressed to the app `app`, oldest first, and the newest row seen.
    func dictations(after row: Int64, app: String) -> (cursor: Int64, texts: [String])
}

extension RemoteServer {
    /// The apps whose dictations a client may read. Wispr Flow's history holds what was typed into every app, so the route answers
    /// only for ironpet's own bundle ids and only for the desktop app on this computer.
    nonisolated static func isIronPetBundleID(_ id: String) -> Bool {
        id.count <= 120 && (id.hasPrefix("ai.ironpet.") || id.hasPrefix("dev.ironpet."))
            && id.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }
    }

    /// `GET /v1/wispr?app=<bundle id>&after=<row>`. Without `after` it answers the newest row and no text. With it, it answers
    /// the dictations since then, each once for a client that passes back the `cursor` it got.
    func addWisprRoutes(to router: Router) {
        router.get("/v1/wispr") { [self] request, context in
            return await Self.withDevice(context) { device in
                guard RemoteDesktopHost.isSameMachineDesktop(device, local: context.local) else {
                    return Self.error(403, "forbidden", "only the ironpet desktop app on this computer can read Wispr Flow dictations")
                }
                let query = Self.query(request)
                guard let app = query["app"]?.first, Self.isIronPetBundleID(app) else {
                    return Self.error(400, "invalid", "app must be an ironpet bundle id")
                }
                let feed = await MainActor.run { self.wisprFeed }
                guard let feed, feed.isAvailable else { return Self.json(200, ["available": false, "cursor": 0, "items": [Any]()] as [String: Any]) }
                guard let rawAfter = query["after"]?.first else {
                    return Self.json(200, ["available": true, "cursor": feed.newestRow(), "items": [Any]()] as [String: Any])
                }
                guard let after = Int64(rawAfter), after >= 0 else { return Self.error(400, "invalid", "after must be a row number") }
                let found = feed.dictations(after: after, app: app)
                return Self.json(200, ["available": true, "cursor": found.cursor, "items": found.texts.map { ["text": $0] }] as [String: Any])
            }
        }
    }
}
