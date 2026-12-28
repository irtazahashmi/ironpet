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
        runner.onChange = { [weak events] view in events?.publish(.desktopAgentChanged, id: String(view.revision)) }
    }

    /// Whether Desktop control is on in Settings. The agent does nothing while it is off.
    package var enabled: Bool { settings.config.desktopControl.enabled }

    private static let offMessage = "Desktop control is off. Turn it on in Settings under Screen."

    /// What the avatar, the card and the marker show now.
    package func state() -> DesktopAgentView { runner.view }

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

    package func stop() { runner.stop(reason: "stop", by: .shortcut) }
    package func approve() { runner.approve() }
    package func deny() { runner.deny() }
    package func resume() { runner.resume() }
    package func areas(_ rects: [DesktopRect]) { runner.areas = rects }
}
