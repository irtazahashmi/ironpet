import Foundation

/// What "Hey <companion>" does with desktop mode. The controller passes its own steps, and tests pass fakes.
package enum DesktopWake {
    /// Turns the mode on unless it is on, then starts `firstRequest` when there is one. Returns whether the mode is on afterwards.
    /// A refusal (desktop control off, a missing key or speech model) leaves the mode off, starts no request and returns false.
    package static func handle(firstRequest: String, isOn: () -> Bool, turnOn: () -> Void, start: (String) -> Void) -> Bool {
        if isOn() { return true }
        turnOn()
        guard isOn() else { return false }
        let request = firstRequest.trimmingCharacters(in: .whitespacesAndNewlines)
        if !request.isEmpty { start(request) }
        return true
    }
}
