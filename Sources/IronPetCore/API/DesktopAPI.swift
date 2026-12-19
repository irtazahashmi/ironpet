import Foundation

/// What the `desktop_*` tools do on this Mac: read other apps' windows through Accessibility and press, type, select and open.
/// Off until the user turns on `desktopControl.enabled` in settings, and every call checks that again.
@MainActor
package final class DesktopAPI {
    private let service: DesktopService
    private let settings: SettingsAPI

    package init(service: DesktopService, settings: SettingsAPI) {
        self.service = service
        self.settings = settings
    }

    /// Runs a task in the desktop agent's loop and returns how it ended, or nil when that loop already has a request. The app sets it.
    package var runTask: (@MainActor (String) async -> DesktopAgentResult?)?
    /// Whether the desktop agent waits for an answer from this chat. A `desktop_do` then returns an error, so the two cannot wait on each other.
    package var isAskingMain: (@MainActor () -> Bool)?
    /// Whether the screen is locked. `desktop_do` then says so at once instead of failing on the login window.
    package var isLocked: (@MainActor () -> Bool)?

    /// The rules the user made by voice. The app sets it, and `DesktopAPI+Triggers.swift` is what Settings calls.
    package var triggerStore: DesktopTriggerRules?

    /// Stops the desktop agent, turns desktop mode off and hides the helper, as the helper's x does. It returns whether anything was running
    /// or showing. The app sets it.
    package var closeHelper: (@MainActor (DesktopModeOffReason) -> Bool)?
    /// Whether desktop mode is on, read before the helper closes, so the result says what was turned off.
    package var modeOn: (@MainActor () -> Bool)?

    /// What the desktop agent did lately. The app sets it.
    package var activity: DesktopActivity?
    package var now: () -> Date = { Date() }
    /// What the voice gate decided lately, for the Helper log.
    package var gateLog: VoiceGateLog?

    package var enabled: Bool { settings.config.desktopControl.enabled }

    /// Runs one `desktop_*` tool by name. The MCP endpoint calls it with the agent's arguments.
    package func callTool(_ name: String, _ args: [String: Any]) async -> Result<DesktopOutput, DesktopService.Failure> {
        if name == "desktop_do" { return await doTask(args["task"] as? String) }
        if name == "desktop_helper_stop" { return stopHelper() }
        if name == "desktop_activity" { return activityText(limit: (args["limit"] as? Int) ?? (args["limit"] as? Double).flatMap { $0.isFinite ? Int(min(max($0, -1000), 1000)) : nil }) }
        return await service.call(name, args)
    }

    /// `desktop_helper_stop`: the x on the helper, for the main agent. It has no `enabled` guard: stopping is always safe, and a helper can
    /// still show after Desktop control was turned off.
    private func stopHelper() -> Result<DesktopOutput, DesktopService.Failure> {
        guard let closeHelper else { return .failure(.init(message: "The desktop agent is not available right now.")) }
        let modeWasOn = modeOn?() == true
        if closeHelper(.mainAgent) {
            return .success(.value(modeWasOn ? "Stopped the desktop agent, turned desktop mode off and hid the helper." : "Stopped the desktop agent and hid the helper."))
        }
        return .success(.value("Nothing to stop: the desktop agent was idle and the helper was hidden."))
    }

    /// `desktop_activity`: the desktop agent's recent requests as plain text, one block per request, newest first.
    private func activityText(limit: Int?) -> Result<DesktopOutput, DesktopService.Failure> {
        guard enabled else { return .failure(.init(message: Self.offMessage)) }
        guard let activity else { return .failure(.init(message: "The desktop agent is not available right now.")) }
        let now = now()
        let entries = activity.entries(limit: limit, at: now)
        guard !entries.isEmpty else { return .success(.value("The desktop agent has not run a request in the last hour.")) }
        let time = Date.FormatStyle(date: .omitted, time: .shortened)
        let blocks = entries.map { entry -> String in
            let minutes = Int(now.timeIntervalSince(entry.at) / 60)
            let ending = entry.outcome == .done ? entry.handedTo.map { "handed over to \($0)" } ?? "done" : entry.endingWords
            var lines = ["\(entry.at.formatted(time)) (\(minutes == 0 ? "just now" : "\(minutes) min ago")), \(entry.source.rawValue), \(ending)",
                         "request: \(entry.request)"]
            if !entry.actions.isEmpty { lines.append("actions: " + entry.actions.joined(separator: "; ")) }
            if entry.outcome != .running { lines.append("answer: \(entry.summary)") }
            return lines.joined(separator: "\n")
        }
        return .success(.value(blocks.joined(separator: "\n\n")))
    }

    /// The rows of Settings → Desktop agent → Helper log: the same requests `desktop_activity` reads, newest first, whether or not
    /// Desktop control is on, because the log only reads what already ran.
    package func helperLog() -> [DesktopHelperLog.Row] {
        let now = now()
        let probe = dragProbe.row(now: now).map { [$0] } ?? []
        guard let activity else { return probe + DesktopHelperLog.rows(from: [], dropped: gateLog?.droppedHelperSentences(at: now) ?? [], now: now) }
        return probe + DesktopHelperLog.rows(from: activity.entries(limit: DesktopActivity.maxEntries, at: now),
                                             dropped: gateLog?.droppedHelperSentences(at: now) ?? [], now: now)
    }

    /// The card the drag experiment writes into the Helper log.
    package let dragProbe = DesktopDragProbeLog()
    private var dragVariantsCancel: DesktopCancelFlag?

    /// Whether "Try drag variants..." is offered: only while Save the helper's pictures is on, because it saves pictures too.
    package func canTryDragVariants(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        DesktopFrameSaver.folder(setting: settings.config.desktopControl.saveFramesFolder, environment: environment) != nil
    }

    /// The last drag that had no effect in this session, for the button's question. Nil when there is none.
    package func lastNoEffectDrag() async -> DesktopDragVariantTarget? { await service.lastNoEffectDragTarget() }

    /// Runs the drag experiment on the last no-effect drag, with the pointer of the installed app. One run at a time. The caller has
    /// asked the user first (`DesktopDragVariant.question`).
    package func tryDragVariants(files: DesktopDragProbeFiles) async -> (results: [DesktopDragVariantResult], problem: String?) {
        guard enabled else { return ([], Self.offMessage) }
        guard canTryDragVariants() else { return ([], "Turn on Save the helper's pictures first.") }
        guard dragVariantsCancel == nil, !dragProbe.isRunning else { return ([], "The drag experiment is already running.") }
        guard let target = await service.lastNoEffectDragTarget() else { return ([], "There is no drag that had no effect to try again.") }
        let cancel = DesktopCancelFlag()
        dragVariantsCancel = cancel
        let probe = dragProbe
        probe.begin(title: "Try drag variants in \(target.appName)", at: now())
        let result = await service.tryDragVariants(files: files, cancelled: cancel, log: { probe.add($0) })
        var problem: String?
        var results: [DesktopDragVariantResult] = []
        switch result {
        case .failure(let failure): problem = failure.message; probe.add("Stopped: \(failure.message)")
        case .success(let list): results = list
        }
        probe.end()
        dragVariantsCancel = nil
        return (results, problem)
    }

    /// Stops the experiment after the try that is under way (Esc in the Helper log).
    package func stopDragVariants() { dragVariantsCancel?.set() }

    private static let offMessage = "Desktop control is off. The user turns it on in ironpet Settings under Screen."

    /// `desktop_do`: the same loop as the shortcut, with the same questions in the pill, marker, pause and stop. A request that ended
    /// without finishing is an error, so the chat agent does not report it as done.
    private func doTask(_ task: String?) async -> Result<DesktopOutput, DesktopService.Failure> {
        guard enabled else { return .failure(.init(message: Self.offMessage)) }
        guard let task = task?.trimmingCharacters(in: .whitespacesAndNewlines), !task.isEmpty else { return .failure(.init(message: "task is required.")) }
        if isLocked?() == true { return .failure(.init(message: DesktopAgent.lockedMessage)) }
        if isAskingMain?() == true {
            return .failure(.init(message: "The desktop agent is waiting for an answer from this chat, so it cannot start a desktop task from here. Answer its question first."))
        }
        guard let runTask else { return .failure(.init(message: "The desktop agent is not available right now.")) }
        guard let result = await runTask(task) else {
            return .failure(.init(message: "The desktop agent is busy with another request. Try again when it has finished."))
        }
        return Self.outcome(result)
    }

    static func outcome(_ result: DesktopAgentResult) -> Result<DesktopOutput, DesktopService.Failure> {
        let actions = result.actions.isEmpty ? "Actions taken: none." : "Actions taken: " + result.actions.joined(separator: ", ") + "."
        switch result.kind {
        case .done: return .success(.value("Done. \(result.summary)\n\(actions)"))
        case .stopped: return .failure(.init(message: "The user stopped the desktop agent before it finished. \(actions)"))
        case .declined: return .failure(.init(message: "The user refused a confirmation, so the desktop agent cancelled the task. \(actions)"))
        case .failed: return .failure(.init(message: "The desktop agent failed: \(result.summary)\n\(actions)"))
        case .ignored: return .failure(.init(message: "The desktop agent found no request in the task."))
        }
    }

    /// Opens a web address in a browser, by name or bundle id, or the frontmost browser when nil.
    package func openURL(_ url: String, browser: String? = nil) async throws {
        var args: [String: Any] = ["url": url]
        if let browser { args["browser"] = browser }
        if case .failure(let error) = await service.call("desktop_open_url", args) { throw Self.error(error) }
    }

    /// Presses an element by the ref that `desktop_snapshot` or `desktop_find` gave.
    package func press(ref: String) async throws {
        if case .failure(let error) = await service.call("desktop_press", ["ref": ref]) { throw Self.error(error) }
    }

    /// Presses a key, such as "return" or "cmd+l", in one app.
    package func key(app: String, key: String) async throws {
        if case .failure(let error) = await service.call("desktop_key", ["app": app, "key": key]) { throw Self.error(error) }
    }

    private static func error(_ failure: DesktopService.Failure) -> APIError {
        failure.message.contains("is off") ? .unavailable(failure.message) : .failed(failure.message)
    }
}
