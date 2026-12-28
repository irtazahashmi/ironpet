import IronPetHostKit

/// The Wispr Flow bridge of the Mac server: `GET /v1/wispr` reads Wispr Flow's local history for the desktop app.
package enum MacServerWispr {
    @MainActor
    package static func attach(to host: HostApp, history: WisprHistory = WisprHistory()) { host.server.wisprFeed = history }

    package static var hostExtension: HostApp.Extension { .init(name: "wispr", startup: { attach(to: $0) }) }
}
