import Foundation

/// Who calls a voice agent route: the paired device, and for a desktop app on another computer the calls of its tool channel. A call with
/// no caller (the Swift app, a test) is the server's own computer and owns nothing.
// @unchecked Sendable: a value type; `remote` is a main-actor object that is only called from the main actor.
package struct DesktopAgentCaller: @unchecked Sendable {
    package var deviceID: String
    /// The device's name, for the words of a note.
    package var name: String
    /// The device's tool calls when the caller is on another computer. Nil for the desktop app on the server's own computer.
    package var remote: DeviceDesktopCalls?

    package init(deviceID: String, name: String = "", remote: DeviceDesktopCalls? = nil) {
        self.deviceID = deviceID
        self.name = name
        self.remote = remote
    }
}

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
    /// The device that owns the run, the listening or the desktop mode now. Every other device gets 409 until it ends. Nil when none does.
    private var held: String?
    /// The device the run, the listening or the mode belongs to. Reading it lets go of a device whose run has ended, because the runner
    /// clears its busy flag after its last change, so no change event arrives once the agent is idle.
    package var owner: String? {
        releaseIfIdle(runner.view)
        return held
    }
    /// Builds the screen of a run for a desktop app on another computer. The Mac server sets it. Nil leaves such a caller unserved.
    package var makeRemoteScreen: ((DeviceDesktopCalls) -> DeviceDesktopScreen)?
    /// True on a server with no adapters of its own (Windows or Linux): every run, also the one of the desktop app on the server's own computer,
    /// acts through a desktop app's tool channel. The gate reads it (`RemoteDesktopHost.voiceAgentAccess`).
    package var actsThroughDevice = false

    /// What a server with no voice agent engine attached answers with 503.
    package static let hostUnavailableText = "this server has no voice agent"
    /// What a run on another computer replaces, so the next run on the server's own computer gets it back.
    private struct Local {
        var screen: DesktopScreen
        var displays: () -> [DesktopRect]
        var locked: () -> Bool
        var taskStarted: () -> Void
        var taskEnded: () -> Void
        var triggers: DesktopTriggerRules?
    }
    private var local: Local?
    private var remoteScreen: DeviceDesktopScreen?
    private var quietWatch = DesktopQuietWatch()
    private var watch: Task<Void, Never>?

    package init(runner: DesktopAgentRunner, events: APIEventBus, settings: SettingsAPI) {
        self.runner = runner
        self.events = events
        self.settings = settings
        runner.onChange = { [weak events, weak runner, weak self] view in
            self?.releaseIfIdle(view)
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
    package func json(part: String? = nil, viewer: String? = nil) -> [String: Any] {
        var shown = runner.view
        if let owner, let viewer, owner != viewer {
            // Another device's run: nothing of it, its words included, is sent here.
            shown = DesktopAgentView()
            shown.revision = runner.view.revision
            shown.companion = runner.view.companion
        }
        var object = shown.json(part: part)
        // Which device the run belongs to, from the asking device's side. A device that does not own the run draws none of it.
        if let owner, let viewer { object["owner"] = owner == viewer ? "you" : "other" }
        guard part == nil || part == "state" else { return object }
        let config = settings.config
        if let home = config.desktopControl.flameHome { object["flame_home"] = ["display_id": home.displayID, "x": home.x, "y": home.y] }
        if let name = config.desktopWakeName { object["wake_name"] = name }
        // How many earlier requests the next one carries along, for the pet menu's "New desktop conversation". It is a count, not words.
        object["earlierRequests"] = runner.agent.earlierRequests
        return object
    }

    /// "New desktop conversation": the next request starts with no history. The run that is going on is not touched.
    package func newConversation(caller: DesktopAgentCaller? = nil) throws {
        try requireOwner(caller)
        runner.agent.newConversation()
        events.publish(.desktopAgentChanged, id: String(runner.view.revision), part: "state")
    }

    /// The x on the big message clears the ink, or only the message when marks are left (`messageOnly`).
    package func clearInk(messageOnly: Bool = false, caller: DesktopAgentCaller? = nil) throws {
        try requireOwner(caller)
        runner.clearInk(reason: "the x on the message", messageOnly: messageOnly)
    }

    /// The x on the task chip: the task ends as stopped by the x. Nothing else changes.
    package func stopTask(caller: DesktopAgentCaller? = nil) throws {
        try requireOwner(caller)
        runner.stop(reason: "the task chip", by: .taskX)
    }

    /// The flame was dropped at a new resting spot, or `nil` puts it back to the default. It is the setting `desktopControl.flameHome`.
    package func setFlameHome(_ home: DesktopFlameHome?) throws {
        let value: Any = home.map { ["displayID": $0.displayID, "x": $0.x, "y": $0.y] as [String: Any] } ?? NSNull()
        try settings.set(key: "desktopControl.flameHome", value: value)
    }

    /// "Hey <companion>" with a first request, from the desktop app's wake word. `DesktopWake` decides as it does in the Swift app: the
    /// first request starts the agent unless it already runs, and a refusal (Desktop control off) reports false so the caller listens
    /// for the phrase again, as the Mac does. The text does not go to the chat.
    package func wake(text: String, caller: DesktopAgentCaller? = nil) throws -> Bool {
        try claim(caller)
        var on = runner.isActive
        return DesktopWake.handle(firstRequest: text, isOn: { on }, turnOn: { on = enabled }, start: { try? start(transcript: $0, caller: caller) })
    }

    // MARK: Owner

    private static let busyMessage = "The voice agent is working for another computer."

    /// The run, the listening and the mode belong to one device. Nothing owns once the avatar is idle and the mode is off.
    private func releaseIfIdle(_ view: DesktopAgentView) {
        // Marks that stay on screen after the answer belong to the device too: its scroll clears them.
        guard held != nil, view.mode == .idle, !view.modeOn, !runner.isActive, !runner.inkShowing else { return }
        held = nil
        // The next request, from the server's own computer or another device, starts on the screen it belongs to.
        useLocalScreen()
    }

    /// Refuses a caller that does not own the run (409) and gives an idle agent to the caller. A caller on another computer gets that
    /// computer's screen for the run. Returns when the caller may go on.
    private func claim(_ caller: DesktopAgentCaller?) throws {
        releaseIfIdle(runner.view)
        // The server's own computer starts nothing while another device owns the run. It can still stop it.
        guard let caller else {
            if owner != nil { throw APIError.conflict(Self.busyMessage) }
            return
        }
        if let owner, owner != caller.deviceID { throw APIError.conflict(Self.busyMessage) }
        // A run the server's own computer started keeps its screen. A device on another computer cannot take it over.
        if owner == nil, runner.isActive, caller.remote != nil { throw APIError.conflict(Self.busyMessage) }
        if owner == nil, !runner.isActive {
            if let calls = caller.remote {
                guard let make = makeRemoteScreen else { throw APIError.unavailable("the voice agent cannot act on another computer from this server") }
                useRemoteScreen(make(calls))
            } else {
                useLocalScreen()
            }
        }
        held = caller.deviceID
    }

    /// Whether a desktop app on another computer owns the run, the listening, the mode or the marks now. What the user does on the
    /// server's own computer says nothing about such a run.
    package var runsOnAnotherComputer: Bool { owner != nil && remoteScreen != nil }

    /// The user's own key, click, scroll or pointer move on the server's computer, from the Mac's event monitor. A run that acts on another
    /// computer ignores it: that computer's own desktop app reports what the user does there (`input`).
    package func receiveOnServer(_ event: DesktopInputGuard.Event, userData: Int64 = 0) {
        guard !runsOnAnotherComputer else { return }
        runner.receive(event, userData: userData)
    }

    /// What the user did on the computer a run acts on, as the desktop app on that computer reports it. It carries no key code but Esc,
    /// no typed character and no pointer position.
    package enum RemoteInput: Equatable {
        case key, escape, escTwice, mouseDown, scroll
        /// The pointer moved this many points since the last report.
        case mouseMoved(distance: Double)

        /// The event of a request body: `key`, `escape`, `esc_twice`, `mouse_down`, `scroll` or `mouse_moved` with a distance.
        package init(event: String?, distance: Double?) throws {
            switch event {
            case "key": self = .key
            case "escape": self = .escape
            case "esc_twice": self = .escTwice
            case "mouse_down": self = .mouseDown
            case "scroll": self = .scroll
            case "mouse_moved":
                let travelled = distance ?? 0
                guard travelled.isFinite, travelled >= 0 else { throw APIError.invalid("distance is a number of points, zero or more") }
                self = .mouseMoved(distance: min(travelled, 100_000))
            default:
                throw APIError.invalid("event is key, escape, esc_twice, mouse_down, scroll or mouse_moved")
            }
        }
    }

    /// The user's own input on the computer the run acts on. Only the device that owns the run may report it: another device gets 409.
    /// Returns false, and changes nothing, when no run of a desktop app on another computer belongs to the caller.
    @discardableResult
    package func input(_ input: RemoteInput, caller: DesktopAgentCaller?) throws -> Bool {
        try requireOwner(caller)
        guard let caller, caller.remote != nil, owner == caller.deviceID, remoteScreen != nil else { return false }
        switch input {
        // Any key but Esc, as a local key press that is not Esc.
        case .key: runner.receive(.key(code: 0))
        case .escape: runner.receive(.key(code: DesktopInputGuard.escapeCode))
        // The app saw two presses within `DesktopInputGuard.doubleEscape`: two posts over a network can arrive further apart.
        case .escTwice: if runner.isActive { runner.stop(reason: "Esc twice", by: .voice) }
        case .mouseDown: runner.receive(.mouseDown)
        case .scroll: runner.receive(.scroll)
        case .mouseMoved(let distance): runner.receive(.mouseMoved(distance: distance))
        }
        return true
    }

    /// For the routes that change a run that is not the caller's: refused with 409.
    package func requireOwner(_ caller: DesktopAgentCaller?) throws {
        guard let caller, let owner, owner != caller.deviceID else { return }
        throw APIError.conflict(Self.busyMessage)
    }

    private func useRemoteScreen(_ screen: DeviceDesktopScreen) {
        let agent = runner.agent
        if local == nil {
            local = Local(screen: agent.screen, displays: runner.displays, locked: agent.locked, taskStarted: agent.taskStarted,
                          taskEnded: agent.taskEnded, triggers: agent.triggers)
        }
        remoteScreen = screen
        agent.screen = screen
        agent.hiddenTools = DeviceDesktopScreen.unsupportedTools
        runner.displays = { [weak screen] in screen?.displays ?? [] }
        // The server's own lock, screen stream and rules say nothing about the computer the request acts on.
        agent.locked = { false }
        agent.taskStarted = {}
        agent.taskEnded = {}
        agent.triggers = nil
    }

    private func useLocalScreen() {
        guard let local else { return }
        let agent = runner.agent
        agent.screen = local.screen
        agent.hiddenTools = []
        runner.displays = local.displays
        agent.locked = local.locked
        agent.taskStarted = local.taskStarted
        agent.taskEnded = local.taskEnded
        agent.triggers = local.triggers
        remoteScreen = nil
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
        case "meeting": return .meeting
        default: return nil
        }
    }

    /// Turns desktop mode on, or off for a reason of the desktop app. Turning on is refused while Desktop control is off. A mode that is
    /// already in the state asked for stays as it is.
    package func setMode(on: Bool, reason: String?, caller: DesktopAgentCaller? = nil) throws {
        if on {
            guard enabled else { throw APIError.unavailable(Self.offMessage) }
            try claim(caller)
            runner.turnModeOn()
            startWatch()
            return
        }
        try requireOwner(caller)
        guard let off = Self.offReason(reason) else {
            throw APIError.invalid("reason is shortcut, esc-twice, close-button, voice-shortcut, voice-mode, mic-failed, mic-stalled or meeting")
        }
        runner.turnModeOff(off)
        stopWatch()
    }

    /// One look of the mode watch: Desktop control turned off in Settings, or a call, a meeting or a locked screen turns the mode off.
    package func tickMode() {
        guard runner.modeOn else { return stopWatch() }
        if !enabled {
            runner.turnModeOff(.settings)
        } else if remoteScreen == nil, let reason = quietWatch.feed(quiet(), at: now()) {
            // A run on another computer ends by that computer's own reasons, which its app sends. The server's lock, call and meeting say nothing about it.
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
    package func listening(caller: DesktopAgentCaller? = nil) throws {
        guard enabled else { throw APIError.unavailable(Self.offMessage) }
        try claim(caller)
        runner.listening()
    }

    /// The run the last start began. Tests await it. A client does not wait: it follows the events.
    package private(set) var currentRun: Task<Void, Never>?

    /// Starts a recorded request and returns at once. The request's states arrive as events.
    package func start(clip: Data, mime: String, caller: DesktopAgentCaller? = nil) throws {
        guard enabled else { throw APIError.unavailable(Self.offMessage) }
        guard !clip.isEmpty else { throw APIError.invalid("the recording is empty") }
        try claim(caller)
        guard let run = runner.start(clip: clip, mime: mime) else { throw APIError.conflict("The desktop agent is busy with another request.") }
        currentRun = run
    }

    /// Starts a request that was already transcribed and returns at once.
    package func start(transcript: String, caller: DesktopAgentCaller? = nil) throws {
        guard enabled else { throw APIError.unavailable(Self.offMessage) }
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw APIError.invalid("the request is empty") }
        try claim(caller)
        guard let run = runner.start(transcript: transcript) else { throw APIError.conflict("The desktop agent is busy with another request.") }
        currentRun = run
    }

    /// A sentence the desktop app heard while a task runs, asks or waits paused. It answers how the sentence was read.
    package func heard(clip: Data, mime: String, caller: DesktopAgentCaller? = nil) async throws -> DesktopAgentRunner.Heard {
        guard enabled else { throw APIError.unavailable(Self.offMessage) }
        try requireOwner(caller)
        guard !clip.isEmpty else { throw APIError.invalid("the recording is empty") }
        return await runner.heard(clip: clip, mime: mime)
    }

    /// The text of a line the view asked the app to read aloud.
    package func speechText(id: Int) -> String? { runner.speechText(id: id) }

    /// The app finished playing a line, so the echo guard counts its tail from now.
    package func speechEnded(id: Int) { runner.speechEnded(id: id) }

    /// The x and the shortcut stop the task as `.shortcut`. With `by: "esc"` the desktop app says that Esc did.
    package func stop(by: String? = nil, caller: DesktopAgentCaller? = nil) throws {
        try requireOwner(caller)
        if by == "esc" { runner.stop(reason: "Esc", by: .esc) } else { runner.stop(reason: "stop", by: .shortcut) }
    }
    package func approve(caller: DesktopAgentCaller? = nil) throws { try requireOwner(caller); runner.approve() }
    package func deny(caller: DesktopAgentCaller? = nil) throws { try requireOwner(caller); runner.deny() }
    package func resume(caller: DesktopAgentCaller? = nil) throws { try requireOwner(caller); runner.resume() }
    package func areas(_ rects: [DesktopRect], caller: DesktopAgentCaller? = nil) throws { try requireOwner(caller); runner.areas = rects }
}
