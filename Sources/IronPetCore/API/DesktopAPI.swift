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

    package var enabled: Bool { settings.config.desktopControl.enabled }

    /// Runs one `desktop_*` tool by name. The MCP endpoint calls it with the agent's arguments.
    package func callTool(_ name: String, _ args: [String: Any]) async -> Result<DesktopOutput, DesktopService.Failure> {
        if name == "desktop_do" { return await doTask(args["task"] as? String) }
        return await service.call(name, args)
    }

    /// `desktop_do`: the same loop as the shortcut, with the same questions in the pill, marker, pause and stop. A request that ended
    /// without finishing is an error, so the chat agent does not report it as done.
    private func doTask(_ task: String?) async -> Result<DesktopOutput, DesktopService.Failure> {
        guard enabled else { return .failure(.init(message: "Desktop control is off. The user turns it on in ironpet Settings under Screen.")) }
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
