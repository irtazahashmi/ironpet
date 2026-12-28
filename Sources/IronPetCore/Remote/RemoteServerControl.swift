import Foundation

/// The two routes the desktop app uses to look after the server it started: `GET /v1/server` says what runs and where the phone
/// listener would bind, and `POST /v1/server/quit` stops it. Only the desktop app on the server's own computer may call them. The host
/// supplies the answers through `Hooks`, so this file knows nothing of the process.
@MainActor
package struct RemoteServerControl {
    package struct Hooks {
        package init(info: @escaping @MainActor () async -> [String: Any], quit: @escaping @MainActor () -> Void) {
            self.info = info
            self.quit = quit
        }

        package var info: @MainActor () async -> [String: Any]
        package var quit: @MainActor () -> Void
    }

    package init(hooks: Hooks?, sameMachine: Bool) {
        self.hooks = hooks
        self.sameMachine = sameMachine
    }

    private let hooks: Hooks?
    /// The answer of `RemoteDesktopHost.isSameMachineDesktop` for the caller.
    private let sameMachine: Bool

    private func allowed() throws -> Hooks {
        guard let hooks else { throw RemoteFailure(status: 404, code: "not_found", message: "this server has no control routes") }
        guard sameMachine else {
            throw RemoteFailure(status: 403, code: "server_computer_only",
                                message: "This can only be done by the desktop app on the computer that runs ironpet.")
        }
        return hooks
    }

    /// `{version, build, schema, pid, phone: {enabled, address, port}, machineName, nodeId}`.
    package func info() async throws -> [String: Any] {
        await try allowed().info()
    }

    /// Answers at once. The host stops its agents and exits after the answer is sent.
    package func quit() throws -> [String: Any] {
        try allowed().quit()
        return ["quitting": true]
    }
}
