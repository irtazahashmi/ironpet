import Foundation

/// Opens Terminal.app with the command an agent's `terminal` sign-in method asks for.
@MainActor
package enum TerminalLauncher {
    package static func shellCommand(agent: ACPAgent, method: AuthMethod, spawner: ProcessSpawner,
                                     programs: [String: String] = Config.load().config.chat.agentPrograms,
                                     path: String = LoginShell.path) -> String? {
        guard let launch = try? ACPBackend.launch(for: agent, spawner: spawner, programs: programs, path: path) else { return nil }
        let base = agent.viaHelper ? launch.arguments : []
        let words = [launch.executable.path] + base + method.args
        var mergedEnv = method.env
        if let helper = agent.helper, let path = launch.environment[helper.pathVariable], mergedEnv[helper.pathVariable] == nil {
            mergedEnv[helper.pathVariable] = path
        }
        let env = mergedEnv.sorted { $0.key < $1.key }.map { "\($0.key)=\(quote($0.value))" }
        return (env + words.map(quote)).joined(separator: " ")
    }

    /// Shell command that runs `claude auth login --claudeai` directly on the native `claude` binary,
    /// so Terminal sign-in works even when Node 22+/Bun or the bundled ACP adapter is not present.
    nonisolated package static func claudeSignInCommand(programs: [String: String] = Config.load().config.chat.agentPrograms,
                                                        path: String = LoginShell.path) -> String? {
        guard let executable = ClaudeAgent.resolvedExecutable(programs: programs, path: path) else { return nil }
        return ([executable.path, "auth", "login", "--claudeai"]).map(quote).joined(separator: " ")
    }

    nonisolated package static func quote(_ word: String) -> String {
        "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    package static func open(command: String, spawner: ProcessSpawner) {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = "tell application \"Terminal\"\nactivate\ndo script \"\(escaped)\"\nend tell"
        DispatchQueue.global().async {
            _ = try? spawner.spawn(ProcessSpec(executable: "/usr/bin/osascript", arguments: ["-e", script], output: .null, error: .null))
        }
    }

    package static func open(agent: ACPAgent, method: AuthMethod, spawner: ProcessSpawner) {
        guard let command = shellCommand(agent: agent, method: method, spawner: spawner) else { return }
        open(command: command, spawner: spawner)
    }

    /// Opens Terminal.app running `claude auth login --claudeai` directly on whichever `claude` binary is active.
    package static func openClaudeSignIn(spawner: ProcessSpawner) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard let command = Self.claudeSignInCommand() else { return }
            Task { @MainActor in open(command: command, spawner: spawner) }
        }
    }
}
