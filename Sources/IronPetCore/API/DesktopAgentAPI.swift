import Foundation

/// The voice agent as the desktop app on this computer sees it. The Mac server owns the engine (`DesktopAgentRunner` with the Mac's
/// adapters); this is the part the routes call. Every change of the view publishes `desktop_agent.changed` with the view's revision as
/// the id, and the desktop app reads `GET /v1/desktop-agent` for what to draw. The events carry no text.
@MainActor
package final class DesktopAgentAPI {
    package let runner: DesktopAgentRunner
    private let events: APIEventBus
    private let settings: SettingsAPI

    /// What would turn desktop mode off now: a call, a meeting recording or a locked screen. The Mac server sets it. The default sees nothing.
    package var quiet: () -> DesktopQuiet? = { nil }
    /// Called when the mode watch stops, so the source of `quiet` can stop polling.
    package var quietStopped: () -> Void = {}
    /// How long the mode watch waits between two looks, and the clock it reads. Tests replace them.
    package var sleeper: (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1e9)) }
    package var now: () -> Date = { Date() }
    /// Seconds between two looks of the mode watch.
    package static let watchInterval: TimeInterval = 0.5
    private var quietWatch = DesktopQuietWatch()
    private var watch: Task<Void, Never>?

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

    /// The client's reasons for turning the mode off, as the tags of `DesktopModeOffReason`. Any other tag is refused.
    private static func offReason(_ tag: String?) -> DesktopModeOffReason? {
        switch tag {
        case "shortcut": return .shortcut
        case "esc-twice": return .escTwice
        case "close-button": return .closeButton
        case "voice-shortcut": return .voiceModeStarted
        case "voice-mode": return .voiceModeTookMicrophone
        case "mic-failed": return .micFailed("reported by the desktop app")
        case "mic-stalled": return .micStalled
        default: return nil
        }
    }

    /// Turns desktop mode on, or off for a reason of the desktop app. Turning on is refused while Desktop control is off. A mode that is
    /// already in the state asked for stays as it is.
    package func setMode(on: Bool, reason: String?) throws {
        if on {
            guard enabled else { throw APIError.unavailable(Self.offMessage) }
            runner.turnModeOn()
            startWatch()
            return
        }
        guard let off = Self.offReason(reason) else {
            throw APIError.invalid("reason is shortcut, esc-twice, close-button, voice-shortcut, voice-mode, mic-failed or mic-stalled")
        }
        runner.turnModeOff(off)
        stopWatch()
    }

    /// One look of the mode watch: Desktop control turned off in Settings, or a call, a meeting or a locked screen turns the mode off.
    package func tickMode() {
        guard runner.modeOn else { return stopWatch() }
        if !enabled {
            runner.turnModeOff(.settings)
        } else if let reason = quietWatch.feed(quiet(), at: now()) {
            runner.turnModeOff(reason)
        }
        if !runner.modeOn { stopWatch() }
    }

    private func startWatch() {
        guard watch == nil else { return }
        quietWatch.reset()
        watch = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await sleeper(Self.watchInterval)
                if Task.isCancelled { return }
                tickMode()
            }
        }
    }

    private func stopWatch() {
        watch?.cancel()
        watch = nil
        quietWatch.reset()
        quietStopped()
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

    /// A sentence the desktop app heard while a task runs, asks or waits paused. It answers how the sentence was read.
    package func heard(clip: Data, mime: String) async throws -> DesktopAgentRunner.Heard {
        guard enabled else { throw APIError.unavailable(Self.offMessage) }
        guard !clip.isEmpty else { throw APIError.invalid("the recording is empty") }
        return await runner.heard(clip: clip, mime: mime)
    }

    /// The text of a line the view asked the app to read aloud.
    package func speechText(id: Int) -> String? { runner.speechText(id: id) }

    /// The app finished playing a line, so the echo guard counts its tail from now.
    package func speechEnded(id: Int) { runner.speechEnded(id: id) }

    /// The x and the shortcut stop the task as `.shortcut`. With `by: "esc"` the desktop app says that Esc did.
    package func stop(by: String? = nil) {
        if by == "esc" { runner.stop(reason: "Esc", by: .esc) } else { runner.stop(reason: "stop", by: .shortcut) }
    }
    package func approve() { runner.approve() }
    package func deny() { runner.deny() }
    package func resume() { runner.resume() }
    package func areas(_ rects: [DesktopRect]) { runner.areas = rects }
}
