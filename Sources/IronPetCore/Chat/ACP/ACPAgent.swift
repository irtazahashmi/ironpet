import Foundation

/// One agent from the ACP registry that ironpet can start.
package struct ACPAgent: Identifiable, Hashable {
    package init(id: String, name: String, command: String, args: [String], helper: Helper?, builtin: Bool = false) {
        self.id = id
        self.name = name
        self.command = command
        self.args = args
        self.helper = helper
        self.builtin = builtin
    }

    /// Claude Code, Codex and Pi have no ACP mode of their own. A bundled adapter speaks ACP and drives the user's CLI,
    /// which it finds through the environment variable `pathVariable`.
    package struct Helper: Hashable {
        package init(adapter: String, pathVariable: String) {
            self.adapter = adapter
            self.pathVariable = pathVariable
        }

        package let adapter: String
        package let pathVariable: String
    }

    package let id: String
    package let name: String
    /// The executable the user installed, looked up on the login-shell PATH.
    package let command: String
    package let args: [String]
    package let helper: Helper?
    /// The agent ironpet downloads and runs itself (`BuiltinAgent`). It has its own program and settings, so `agentPrograms` does not apply.
    package let builtin: Bool

    package var viaHelper: Bool { helper != nil }

    /// What the user typed for this agent under Settings, or nil when the field is empty (use `command`).
    package static func configuredProgram(for id: String, programs: [String: String]) -> String? {
        let value = (programs[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// The program this agent runs: the Settings value when set, else `command`. Read from the config file on every call, so a
    /// change applies to the next session without a restart.
    package func program(programs: [String: String] = Config.load().config.chat.agentPrograms) -> String {
        if builtin { return BuiltinAgent.executable.path }
        return Self.configuredProgram(for: id, programs: programs) ?? command
    }

    /// The executable for `program`, or nil. A configured value that is not executable gives nil; it never falls back to `command`.
    package func executable(programs: [String: String] = Config.load().config.chat.agentPrograms, path: String = LoginShell.path) -> URL? {
        if builtin { return BuiltinAgent.isInstalled ? BuiltinAgent.executable : nil }
        if let configured = Self.configuredProgram(for: id, programs: programs) {
            return LoginShell.find(configured, path: path)
        }
        if let onPath = LoginShell.find(command, path: path) { return onPath }
        if id == ClaudeAgent.id, ClaudeAgent.isInstalled { return ClaudeAgent.executable }
        return nil
    }
}

package enum AgentCatalog {
    /// The registry snapshot, then the built-in agent last, so a Mac with another agent installed prefers that one by default.
    package static let all: [ACPAgent] = snapshot + [BuiltinAgent.agent]

    package static func agent(id: String?) -> ACPAgent? {
        guard let id else { return nil }
        return all.first { $0.id == id }
    }

    /// Agents whose executable exists. Native agents are not yet checked against `initialize`; see `ACPProbe`.
    package static func present(path: String = LoginShell.path, programs: [String: String] = Config.load().config.chat.agentPrograms) -> [ACPAgent] {
        all.filter { $0.executable(programs: programs, path: path) != nil }
    }
}

/// The PATH of the user's login shell. A Finder-launched app has a minimal PATH that misses Homebrew and nvm.
package enum LoginShell {
    private static let condition = NSCondition()
    nonisolated(unsafe) private static var resolved: String? // Read and written only while holding `condition`.
    nonisolated(unsafe) private static var resolving = false // Same: only while holding `condition`.

    /// The login-shell PATH once `prepare(spawner:)` has found it. Until `prepare` was called it is the app's PATH plus the usual
    /// folders, without running a shell. While `prepare` is still working, a read waits for it, as the first read always did.
    package static var path: String {
        condition.lock()
        defer { condition.unlock() }
        while resolving { condition.wait() }
        return resolved ?? resolve(spawner: nil)
    }

    /// Runs the user's login shell to read its PATH, in the background, and stores the result. Call it once at launch. Reads of
    /// `path` made meanwhile wait for it.
    package static func prepare(spawner: ProcessSpawner) {
        condition.lock()
        guard resolved == nil, !resolving else { return condition.unlock() }
        resolving = true
        condition.unlock()
        DispatchQueue.global().async {
            let value = resolve(spawner: spawner)
            condition.lock()
            resolved = value
            resolving = false
            condition.broadcast()
            condition.unlock()
        }
    }

    /// The PATH of the user's login shell when `spawner` can run it, else the app's PATH and the usual folders.
    package static func resolve(spawner: ProcessSpawner?) -> String {
        if let forced = ProcessInfo.processInfo.environment["IRONPET_LOGIN_PATH"] { return forced }
        #if os(Windows)
        // Windows has no login shell whose PATH differs from the process's own.
        return processPath()
        #else
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let fallback = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "\(home)/.claude/local", "/usr/bin", "/bin"]
        var parts: [String] = []
        if let spawner, let output = run(shell: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh", spawner: spawner) {
            parts = parse(output)
        }
        parts += (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        parts += fallback
        var seen = Set<String>()
        return parts.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
        #endif
    }

    /// The shell prints rc-file noise before and after; the markers pick out the PATH.
    package static func parse(_ output: String) -> [String] {
        guard let start = output.range(of: "__IRONPET_PATH_BEGIN__"), let end = output.range(of: "__IRONPET_PATH_END__"),
              start.upperBound <= end.lowerBound else { return [] }
        return output[start.upperBound..<end.lowerBound].split(separator: ":").map(String.init)
    }

    private static func run(shell: String, spawner: ProcessSpawner) -> String? {
        let args = ["-ilc", #"printf '__IRONPET_PATH_BEGIN__%s__IRONPET_PATH_END__' "$PATH""#]
        guard let process = try? spawner.spawn(ProcessSpec(executable: shell, arguments: args, error: .null)) else { return nil }
        // A slow rc file must not stall the app: give the shell five seconds.
        let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: killer)
        let data = process.output?.readDataToEndOfFile() ?? Data()
        process.waitUntilExit()
        killer.cancel()
        return String(decoding: data, as: UTF8.self)
    }

    /// Separates the folders of a PATH: `;` on Windows, `:` elsewhere.
    package static var pathSeparator: Character {
        #if os(Windows)
        return ";"
        #else
        return ":"
        #endif
    }

    /// The PATH of this process. Windows names the variable `Path`.
    package static func processPath(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        environment["PATH"] ?? environment.first { $0.key.caseInsensitiveCompare("PATH") == .orderedSame }?.value ?? ""
    }

    /// Whether `name` is a full path rather than a program name: `/usr/bin/x`, or on Windows `C:\bin\x` and `C:/bin/x`.
    package static func isAbsolute(_ name: String) -> Bool {
        if name.hasPrefix("/") { return true }
        let scalars = Array(name.unicodeScalars)
        return scalars.count >= 3 && scalars[1] == ":" && (scalars[2] == "\\" || scalars[2] == "/")
            && (("a"..."z").contains(scalars[0]) || ("A"..."Z").contains(scalars[0]))
    }

    package static func find(_ name: String, path: String = LoginShell.path) -> URL? {
        findAll(name, path: path).first
    }

    /// Every program `name` on `path`, in PATH order, without repeats. An old node early on the PATH must not hide a newer one later.
    package static func findAll(_ name: String, path: String = LoginShell.path) -> [URL] {
        func isProgram(_ path: String) -> Bool {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
                && FileManager.default.isExecutableFile(atPath: path)
        }
        // Windows runs a program by its extension, so `claude` is `claude.exe` or `claude.cmd` on disk.
        let extensions: [String]
        #if os(Windows)
        let listed = (ProcessInfo.processInfo.environment["PATHEXT"] ?? ".COM;.EXE;.BAT;.CMD").split(separator: ";").map(String.init)
        // An npm install puts an extensionless `claude` shell script next to `claude.cmd`. Windows cannot run it, so the bare name comes last.
        extensions = listed + [""]
        #else
        extensions = [""]
        #endif
        if isAbsolute(name) {
            for ext in extensions where isProgram(name + ext) { return [URL(fileURLWithPath: name + ext)] }
            return []
        }
        var found: [URL] = []
        var seen = Set<String>()
        for dir in path.split(separator: pathSeparator) {
            for ext in extensions {
                let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent(name + ext)
                if isProgram(candidate.path), seen.insert(candidate.standardizedFileURL.path).inserted { found.append(candidate) }
            }
        }
        return found
    }

    /// The environment for agent processes: the user's own, with the login-shell PATH.
    package static func environment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        // Windows names it `Path`, and a second spelling would leave two entries in the child's environment.
        for key in env.keys where key != "PATH" && key.caseInsensitiveCompare("PATH") == .orderedSame { env[key] = nil }
        env["PATH"] = path
        return env
    }
}
