import Foundation

/// The things the pet does on request, in menu order. The names are what `POST /v1/pet/tricks/:name` takes and `GET /v1/pet` lists.
/// The Mac plays one with its own `PetController.perform`. On a server with no pet window of its own, the server sends the name in a
/// `pet.trick` event and each desktop app that shows the pet plays it.
package enum PetTrick: String, CaseIterable, Sendable {
    case wave = "Wave", jump = "Jump", dance = "Dance", zoomies = "Zoomies"
    case stretch = "Stretch", drink = "Drink water", code = "Write some code"
    case ask = "Look curious", sulk = "Sulk", nap = "Take a nap", speak = "Say something"

    /// A `pet.trick` event older than this does not play: the app was away when it happened.
    package nonisolated static let staleAfter: TimeInterval = 10
}
