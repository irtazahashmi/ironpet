import Foundation

/// The voice agent as the desktop app on this computer sees it. The Mac server owns the engine (`DesktopAgentRunner` with the Mac's
/// adapters); this is the part the routes call. Every change of the view publishes `desktop_agent.changed` with the view's revision as
/// the id, and the desktop app reads `GET /v1/desktop-agent` for what to draw. The events carry no text.
@MainActor
package final class DesktopAgentAPI {
    package let runner: DesktopAgentRunner
    private let events: APIEventBus
    private let settings: SettingsAPI

    package init(runner: DesktopAgentRunner, events: APIEventBus, settings: SettingsAPI) {
        self.runner = runner
        self.events = events
        self.settings = settings
        runner.onChange = { [weak events, weak runner] view in
            events?.publish(.desktopAgentChanged, id: String(view.revision), part: runner?.lastPart ?? "state")
        }
    }

    /// Whether Desktop control is on in Settings. The agent does nothing while it is off.
    package var enabled: Bool { settings.config.desktopControl.enabled }

    private static let offMessage = "Desktop control is off. Turn it on in Settings under Screen."

    /// What the avatar, the card and the marker show now.
    package func state() -> DesktopAgentView { runner.view }

    /// The JSON of `GET /v1/desktop-agent`. `part` is nil for everything, `state` for all but the ink and the chip, and `ink` or `chip` for
    /// that part alone. The state also carries the flame's saved resting spot and the phrase "Hey <companion>" listens for, which come
    /// from Settings and so change with no event of this area.
    package func json(part: String? = nil) -> [String: Any] {
        var object = runner.view.json(part: part)
        guard part == nil || part == "state" else { return object }
        let config = settings.config
        if let home = config.desktopControl.flameHome { object["flame_home"] = ["display_id": home.displayID, "x": home.x, "y": home.y] }
        if let name = config.desktopWakeName { object["wake_name"] = name }
        return object
    }

    /// The x on the big message clears the ink, or only the message when marks are left (`messageOnly`).
    package func clearInk(messageOnly: Bool = false) { runner.clearInk(reason: "the x on the message", messageOnly: messageOnly) }

    /// The x on the task chip: the task ends as stopped by the x. Nothing else changes.
    package func stopTask() { runner.stop(reason: "the task chip", by: .taskX) }

    /// The flame was dropped at a new resting spot, or `nil` puts it back to the default. It is the setting `desktopControl.flameHome`.
    package func setFlameHome(_ home: DesktopFlameHome?) throws {
        let value: Any = home.map { ["displayID": $0.displayID, "x": $0.x, "y": $0.y] as [String: Any] } ?? NSNull()
        try settings.set(key: "desktopControl.flameHome", value: value)
    }

    /// "Hey <companion>" with a first request, from the desktop app's wake word. `DesktopWake` decides as it does in the Swift app: the
    /// first request starts the agent unless it already runs, and a refusal (Desktop control off) reports false so the caller listens
    /// for the phrase again, as the Mac does. The text does not go to the chat.
    package func wake(text: String) -> Bool {
        var on = runner.isActive
        return DesktopWake.handle(firstRequest: text, isOn: { on }, turnOn: { on = enabled }, start: { try? start(transcript: $0) })
    }

    /// The recording began.
    package func listening() throws {
        guard enabled else { throw APIError.unavailable(Self.offMessage) }
        runner.listening()
    }

    /// The run the last start began. Tests await it. A client does not wait: it follows the events.
    package private(set) var currentRun: Task<Void, Never>?

    /// Starts a recorded request and returns at once. The request's states arrive as events.
    package func start(clip: Data, mime: String) throws {
        guard enabled else { throw APIError.unavailable(Self.offMessage) }
        guard !clip.isEmpty else { throw APIError.invalid("the recording is empty") }
        guard let run = runner.start(clip: clip, mime: mime) else { throw APIError.conflict("The desktop agent is busy with another request.") }
        currentRun = run
    }

    /// Starts a request that was already transcribed and returns at once.
    package func start(transcript: String) throws {
        guard enabled else { throw APIError.unavailable(Self.offMessage) }
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw APIError.invalid("the request is empty") }
        guard let run = runner.start(transcript: transcript) else { throw APIError.conflict("The desktop agent is busy with another request.") }
        currentRun = run
    }

    /// The x and the shortcut stop the task as `.shortcut`. With `by: "esc"` the desktop app says that Esc did.
    package func stop(by: String? = nil) {
        if by == "esc" { runner.stop(reason: "Esc", by: .esc) } else { runner.stop(reason: "stop", by: .shortcut) }
    }
    package func approve() { runner.approve() }
    package func deny() { runner.deny() }
    package func resume() { runner.resume() }
    package func areas(_ rects: [DesktopRect]) { runner.areas = rects }
}
