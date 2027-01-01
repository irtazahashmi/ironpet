import Foundation

/// Adds ironpet's status hooks to the global config of each agent the user chose to watch, leaving every other
/// tool's hooks untouched. The agents differ in file and format, so each `Agent` names its own way in; they all run
/// the same `ironpet-hook <source> <event>` program, and `SessionStore` turns the events into session status. The program is the bash
/// script on a Mac and Linux, and `ironpet-hook.exe` (the Rust crate in `desktop/hook`) on Windows.
package struct HookInstaller {
    package static let cursorEvents = ["sessionStart", "beforeSubmitPrompt", "postToolUse", "afterAgentResponse", "stop", "sessionEnd"]
    /// Events that older versions installed for chat approvals. Installing removes them.
    package static let retiredCursorEvents = ["beforeShellExecution", "preToolUse", "beforeMCPExecution"]
    package static let claudeEvents = ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest",
                               "Notification", "Stop", "StopFailure", "SessionEnd"]
    package static let claudeToolEvents: Set<String> = ["PreToolUse", "PostToolUse"]
    /// Codex reads `~/.codex/hooks.json` in Claude's layout. It only runs hooks the user has trusted in its `/hooks` screen.
    package static let codexEvents = ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PermissionRequest", "Stop", "SessionEnd"]
    package static let geminiEvents = ["SessionStart", "BeforeAgent", "BeforeTool", "AfterTool", "Notification", "AfterAgent", "SessionEnd"]
    package static let copilotEvents = ["sessionStart", "userPromptSubmitted", "preToolUse", "postToolUse", "permissionRequest",
                                "agentStop", "errorOccurred", "sessionEnd"]
    /// First line of the Pi extension, so uninstall only removes a file ironpet wrote.
    package static let piMarker = "// ironpet status hook (managed by ironpet; removed when you turn off Watch Pi)"

    package enum Agent: String, CaseIterable {
        case cursor, claude, codex, gemini, copilot, pi

        package var displayName: String {
            switch self {
            case .cursor: return "Cursor"
            case .claude: return "Claude Code"
            case .codex: return "Codex"
            case .gemini: return "Gemini CLI"
            case .copilot: return "GitHub Copilot"
            case .pi: return "Pi"
            }
        }

        /// The default config file, for display.
        package var configFile: URL {
            switch self {
            case .cursor: return Paths.cursorHooks
            case .claude: return Paths.claudeSettings
            case .codex: return Paths.home.appendingPathComponent(".codex/hooks.json")
            case .gemini: return Paths.home.appendingPathComponent(".gemini/settings.json")
            case .copilot: return Paths.home.appendingPathComponent(".copilot/hooks/ironpet.json")
            case .pi: return Paths.home.appendingPathComponent(".pi/agent/extensions/ironpet.ts")
            }
        }

        /// The command the agent is started with, and the folder it keeps its settings in.
        private var command: String {
            switch self {
            case .cursor: return "cursor-agent"
            case .claude: return "claude"
            case .codex: return "codex"
            case .gemini: return "gemini"
            case .copilot: return "copilot"
            case .pi: return "pi"
            }
        }

        private var settingsFolder: String {
            switch self {
            case .cursor: return ".cursor"
            case .claude: return ".claude"
            case .codex: return ".codex"
            case .gemini: return ".gemini"
            case .copilot: return ".copilot"
            case .pi: return ".pi"
            }
        }

        /// Whether the tool looks installed: its config folder, app or CLI exists.
        package var isPresent: Bool {
            let fm = FileManager.default
            if fm.fileExists(atPath: Paths.home.appendingPathComponent(settingsFolder).path) || LoginShell.find(command) != nil { return true }
            guard self == .cursor else { return false }
            // The Mac app, and the Windows app that the Cursor installer puts under the user's local programs.
            if fm.fileExists(atPath: "/Applications/Cursor.app") { return true }
            if let local = ProcessInfo.processInfo.environment["LOCALAPPDATA"], !local.isEmpty {
                return fm.fileExists(atPath: URL(fileURLWithPath: local).appendingPathComponent("Programs/cursor/Cursor.exe").path)
            }
            return false
        }

        /// A note shown next to the switch when watching needs a step in the agent itself.
        package var watchNote: String? {
            switch self {
            case .codex: return "Codex asks you to trust new hooks: open /hooks in Codex once and approve ironpet's."
            case .pi: return "Adds an extension file; restart Pi or run /reload."
            default: return nil
            }
        }
    }

    /// Where the hook script and the agents' config files live; tests point these at a temporary folder.
    package struct Locations {
        package var cursorHooks = Paths.cursorHooks
        package var claudeSettings = Paths.claudeSettings
        package var hookScript = Paths.hookScript
        package var codexHooks = Agent.codex.configFile
        package var geminiSettings = Agent.gemini.configFile
        package var copilotHooks = Agent.copilot.configFile
        package var piExtension = Agent.pi.configFile
        /// Whether the agents run `hookScript` as a Windows program. Tests set it to check the Windows command forms on any platform.
        package var windows = Locations.onWindows
        /// Windows only: the `ironpet-hook.exe` to copy to `hookScript`, the one that ships beside the host.
        package var hookSource: URL?

        package static var onWindows: Bool {
            #if os(Windows)
            return true
            #else
            return false
            #endif
        }

        package init(cursorHooks: URL = Paths.cursorHooks, claudeSettings: URL = Paths.claudeSettings, hookScript: URL = Paths.hookScript,
             codexHooks: URL = Agent.codex.configFile, geminiSettings: URL = Agent.gemini.configFile,
             copilotHooks: URL = Agent.copilot.configFile, piExtension: URL = Agent.pi.configFile,
             windows: Bool = Locations.onWindows, hookSource: URL? = nil) {
            self.cursorHooks = cursorHooks
            self.claudeSettings = claudeSettings
            self.hookScript = hookScript
            self.codexHooks = codexHooks
            self.geminiSettings = geminiSettings
            self.copilotHooks = copilotHooks
            self.piExtension = piExtension
            self.windows = windows
            self.hookSource = hookSource
        }
    }

    package let locations: Locations
    private let fm = FileManager.default

    package init(locations: Locations = Locations()) {
        self.locations = locations
    }

    package func file(for agent: Agent) -> URL {
        switch agent {
        case .cursor: return locations.cursorHooks
        case .claude: return locations.claudeSettings
        case .codex: return locations.codexHooks
        case .gemini: return locations.geminiSettings
        case .copilot: return locations.copilotHooks
        case .pi: return locations.piExtension
        }
    }

    /// Adds (or refreshes) the hooks for these agents. Returns the config files that changed.
    @discardableResult
    package func install(_ agents: [Agent]) throws -> [URL] {
        guard !agents.isEmpty else { return [] }
        try writeScript()
        return try agents.filter { try update($0, install: true) }.map(file(for:))
    }

    /// Removes ironpet's hooks for these agents, leaving everything else in their configs alone.
    @discardableResult
    package func uninstall(_ agents: [Agent] = Agent.allCases) throws -> [URL] {
        try agents.filter { try update($0, install: false) }.map(file(for:))
    }

    package func isInstalled(_ agent: Agent) -> Bool {
        guard let data = fm.contents(atPath: file(for: agent).path) else { return false }
        return Self.mentionsHook(String(decoding: data, as: UTF8.self))
    }

    /// Whether a command or a whole config file runs ironpet's hook. The folder is `~/.ironpet/bin` on a Mac and Linux and
    /// `%LOCALAPPDATA%\IronPet\bin` on Windows, and JSON writes a backslash as two, so each backslash or pair of them becomes a slash and the
    /// case is ignored. The same text also matches `/.ironpet/bin/ironpet-hook`.
    package static func mentionsHook(_ text: String) -> Bool {
        text.lowercased().replacingOccurrences(of: "\\\\", with: "/").replacingOccurrences(of: "\\", with: "/").contains("ironpet/bin/ironpet-hook")
    }

    /// The file name of the Windows hook program.
    package static let programName = "ironpet-hook.exe"

    /// Windows: `IRONPET_HOOK_EXE` (a test or a custom install), else `ironpet-hook.exe` beside the host's executable. Nil when neither exists,
    /// and then the host installs no hooks.
    package static func bundledProgram(environment: [String: String] = ProcessInfo.processInfo.environment,
                                       executableFolder: URL? = Bundle.main.executableURL?.deletingLastPathComponent(),
                                       fileManager: FileManager = .default) -> URL? {
        if let path = environment["IRONPET_HOOK_EXE"], !path.isEmpty {
            return fileManager.isExecutableFile(atPath: path) ? URL(fileURLWithPath: path) : nil
        }
        guard let beside = executableFolder?.appendingPathComponent(programName), fileManager.isExecutableFile(atPath: beside.path) else { return nil }
        return beside
    }

    /// A config file's path for display: the home folder shortened to `~`, on Windows whichever way the slashes and the case of the
    /// drive letter are written.
    package static func displayPath(_ path: String, home: String, windows: Bool) -> String {
        guard windows else { return path.replacingOccurrences(of: home, with: "~") }
        func normal(_ text: String) -> String {
            var text = text.replacingOccurrences(of: "\\", with: "/")
            if text.hasPrefix("/"), text.dropFirst().dropFirst().first == ":" { text.removeFirst() }
            return text
        }
        let (path, home) = (normal(path), normal(home))
        guard !home.isEmpty, path.lowercased().hasPrefix(home.lowercased()) else { return path }
        return "~" + path.dropFirst(home.count)
    }

    /// A path the way a Windows command names it: forward slashes, which Git Bash, cmd and PowerShell all accept, and no slash before
    /// the drive letter that `URL.path` may put there.
    package static func windowsPath(_ url: URL) -> String {
        var path = url.path.replacingOccurrences(of: "\\", with: "/")
        if path.count > 2, path.hasPrefix("/"), path.dropFirst().dropFirst().first == ":" { path.removeFirst() }
        return path
    }

    private func update(_ agent: Agent, install: Bool) throws -> Bool {
        switch agent {
        case .cursor: return try updateCursor(install: install)
        case .claude: return try updateGroups(.claude, events: Self.claudeEvents, matchAllTools: true, timeout: 5, named: false, install: install)
        case .codex: return try updateGroups(.codex, events: Self.codexEvents, matchAllTools: false, timeout: 5, named: false, install: install)
        case .gemini: return try updateGroups(.gemini, events: Self.geminiEvents, matchAllTools: false, timeout: 5_000, named: true, install: install)
        case .copilot: return try updateCopilot(install: install)
        case .pi: return try updatePi(install: install)
        }
    }

    private func writeScript() throws {
        try fm.createDirectory(at: locations.hookScript.deletingLastPathComponent(), withIntermediateDirectories: true)
        if locations.windows { return try copyProgram() }
        let data = Data(HookScript.contents.utf8)
        if fm.contents(atPath: locations.hookScript.path) != data {
            try data.write(to: locations.hookScript, options: .atomic)
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locations.hookScript.path)
    }

    /// Windows: copies `ironpet-hook.exe` to where the agents' configs name it, when the bytes differ. An exe that a running agent holds
    /// open cannot be replaced, so a failed copy is logged and the older copy stays. Only a missing program is an error.
    private func copyProgram() throws {
        let target = locations.hookScript
        let exists = fm.fileExists(atPath: target.path)
        guard let source = locations.hookSource, let data = fm.contents(atPath: source.path) else {
            if exists { return }
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: locations.hookSource?.path ?? target.path])
        }
        guard fm.contents(atPath: target.path) != data else { return }
        do { try data.write(to: target, options: .atomic) } catch {
            if !exists { throw error }
            NSLog("ironpet: could not update \(target.path), the older copy stays: \(error)")
        }
    }

    /// What an agent runs. Claude Code and Cursor run it through Git Bash or cmd on Windows, so the path is in double quotes with
    /// forward slashes. Everywhere else the bash script path is in single quotes.
    private func command(_ source: String, _ event: String) -> String {
        if locations.windows { return "\"\(Self.windowsPath(locations.hookScript))\" \(source) \(event)" }
        return "'\(locations.hookScript.path)' \(source) \(event)"
    }

    /// Copilot CLI's `powershell` key: the call operator and a single-quoted path, in which a single quote is doubled.
    private func powershellCommand(_ source: String, _ event: String) -> String {
        "& '\(Self.windowsPath(locations.hookScript).replacingOccurrences(of: "'", with: "''"))' \(source) \(event)"
    }

    private func isOurs(_ command: Any?) -> Bool {
        (command as? String).map(Self.mentionsHook) == true
    }

    private func updateCursor(install: Bool) throws -> Bool {
        guard install || fm.fileExists(atPath: locations.cursorHooks.path) else { return false }
        var root = try readJSON(locations.cursorHooks) ?? ["version": 1]
        var hooks = root["hooks"] as? [String: Any] ?? [:]
        for (event, value) in hooks {
            guard let entries = value as? [[String: Any]] else { continue }
            hooks[event] = entries.filter { !isOurs($0["command"]) }
        }
        if install {
            for event in Self.cursorEvents {
                var entries = hooks[event] as? [[String: Any]] ?? []
                entries.append(["command": command("cursor", event), "timeout": 5])
                hooks[event] = entries
            }
        }
        for event in Self.cursorEvents + Self.retiredCursorEvents where (hooks[event] as? [Any])?.isEmpty == true { hooks[event] = nil }
        root["hooks"] = hooks
        return try writeIfChanged(root, to: locations.cursorHooks)
    }

    /// Claude Code, Codex and Gemini CLI share a layout: `hooks.<Event>` is a list of groups, each with a `hooks` list of
    /// commands. Gemini wants a name and a timeout in milliseconds; Claude wants tool events matched with `*`.
    private func updateGroups(_ agent: Agent, events: [String], matchAllTools: Bool, timeout: Int, named: Bool, install: Bool) throws -> Bool {
        let url = file(for: agent)
        guard install || fm.fileExists(atPath: url.path) else { return false }
        var root = try readJSON(url) ?? [:]
        var hooks = root["hooks"] as? [String: Any] ?? [:]
        for (event, value) in hooks {
            guard let groups = value as? [[String: Any]] else { continue }
            hooks[event] = groups.filter { group in
                !((group["hooks"] as? [[String: Any]]) ?? []).contains { isOurs($0["command"]) }
            }
        }
        if install {
            for event in events {
                var groups = hooks[event] as? [[String: Any]] ?? []
                var entry: [String: Any] = ["type": "command", "command": command(agent.rawValue, event), "timeout": timeout]
                if named { entry["name"] = "ironpet" }
                // Codex reads `commandWindows` in place of `command` on Windows, so it gets the same command.
                if agent == .codex, locations.windows { entry["commandWindows"] = command(agent.rawValue, event) }
                var group: [String: Any] = ["hooks": [entry]]
                if matchAllTools, Self.claudeToolEvents.contains(event) { group["matcher"] = "*" }
                groups.append(group)
                hooks[event] = groups
            }
        }
        for event in events where (hooks[event] as? [Any])?.isEmpty == true { hooks[event] = nil }
        if hooks.isEmpty { root["hooks"] = nil } else { root["hooks"] = hooks }
        return try writeIfChanged(root, to: url)
    }

    /// Copilot CLI loads every file in `~/.copilot/hooks/`, so ironpet owns one file there and deletes it on uninstall.
    private func updateCopilot(install: Bool) throws -> Bool {
        let url = locations.copilotHooks
        if !install {
            guard fm.fileExists(atPath: url.path), isInstalled(.copilot) else { return false }
            try fm.removeItem(at: url)
            return true
        }
        var hooks: [String: Any] = [:]
        for event in Self.copilotEvents {
            let entry: [String: Any] = locations.windows ? ["type": "command", "powershell": powershellCommand("copilot", event), "timeoutSec": 5]
                : ["type": "command", "bash": command("copilot", event), "timeoutSec": 5]
            hooks[event] = [entry]
        }
        return try writeIfChanged(["version": 1, "hooks": hooks], to: url)
    }

    /// Pi has no hook list; extensions are TypeScript files it loads from `~/.pi/agent/extensions/`. The extension
    /// hands each event to the same hook script, so Pi is one more `source` to the rest of the app.
    private func updatePi(install: Bool) throws -> Bool {
        let url = locations.piExtension
        if !install {
            guard fm.fileExists(atPath: url.path), isInstalled(.pi) else { return false }
            try fm.removeItem(at: url)
            return true
        }
        let path = locations.windows ? Self.windowsPath(locations.hookScript) : locations.hookScript.path
        let script = path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let text = Self.piExtension(script: script)
        if let existing = fm.contents(atPath: url.path), existing == Data(text.utf8) { return false }
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url, options: .atomic)
        return true
    }

    package static func piExtension(script: String) -> String {
        """
        \(piMarker)
        import { spawn } from "node:child_process";

        const HOOK = "\(script)";

        function send(event: string, ctx: any, extra: Record<string, unknown> = {}) {
          try {
            const child = spawn(HOOK, ["pi", event], { stdio: ["pipe", "ignore", "ignore"], detached: true });
            child.on("error", () => {});
            child.stdin.on("error", () => {});
            child.stdin.end(JSON.stringify({ session_id: ctx.sessionManager.getSessionId(), cwd: ctx.cwd, ...extra }));
            child.unref();
          } catch {}
        }

        export default function (pi: any) {
          pi.on("session_start", (_event: any, ctx: any) => send("session_start", ctx));
          pi.on("before_agent_start", (event: any, ctx: any) => send("agent_start", ctx, { prompt: event?.prompt }));
          pi.on("tool_execution_start", (event: any, ctx: any) => send("tool", ctx, { tool_name: event?.toolName ?? event?.tool_name }));
          pi.on("agent_settled", (_event: any, ctx: any) => send("agent_settled", ctx));
          pi.on("session_shutdown", (_event: any, ctx: any) => send("session_shutdown", ctx));
        }

        """
    }

    private func readJSON(_ url: URL) throws -> [String: Any]? {
        guard let data = fm.contents(atPath: url.path), !data.isEmpty else { return nil }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
        }
        return object
    }

    private func writeIfChanged(_ object: [String: Any], to url: URL) throws -> Bool {
        // Compared as text: `NSDictionary.isEqual` does not see two nested Swift arrays as equal on Windows.
        let canonical: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        if let existing = try readJSON(url), try JSONSerialization.data(withJSONObject: existing, options: canonical) == JSONSerialization.data(withJSONObject: object, options: canonical) { return false }
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let backup = url.appendingPathExtension("ironpet-backup")
        if fm.fileExists(atPath: url.path), !fm.fileExists(atPath: backup.path) {
            try fm.copyItem(at: url, to: backup)
        }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys])
        try data.write(to: url, options: .atomic)
        return true
    }
}
