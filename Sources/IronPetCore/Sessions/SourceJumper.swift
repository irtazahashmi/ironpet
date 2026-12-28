import Foundation

/// Brings the app that owns a session to the front, opening its folder there when the app can. The decisions are here and the
/// Mac calls (opening a URL, activating an app, AppleScript) come in through `Effects`, so the Mac app and a Mac server share them.
package enum SourceJumper {
    package static let cursorBundleID = "com.todesktop.230313mzl4w4u92"

    /// What `open` does to the system, replaceable in tests.
    package struct Effects {
        /// Opens the URL with its registered handler. False when no app handles it.
        package var openURL: (URL) -> Bool
        /// Runs the program and reports whether it exited with status 0. Waits at most 2 seconds.
        package var run: (_ executable: String, _ arguments: [String]) -> Bool
        package var activate: (_ bundleID: String, _ folder: String?) -> Void
        /// A full path for a bare command name, or nil when it is not installed.
        package var findExecutable: (_ name: String, _ bundleID: String) -> String?
        /// The git worktree root that contains a folder, or the folder itself when none does. Orca matches `path:` exactly.
        package var worktreeRoot: (_ folder: String) -> String = { $0 }
        /// Selects the iTerm2 session that `ITERM_SESSION_ID` names. False when it is not found.
        package var focusITerm: (_ sessionID: String) -> Bool = { _ in false }
        /// Asks again for iTerm2 to come to the front, since AppleScript `activate` can lose to another app taking focus.
        package var raiseITerm: () -> Void = {}
        /// Shows the folder in Finder.
        package var revealFolder: (_ folder: String) -> Void = { _ in }

        package init(openURL: @escaping (URL) -> Bool, run: @escaping (_ executable: String, _ arguments: [String]) -> Bool,
                     activate: @escaping (_ bundleID: String, _ folder: String?) -> Void,
                     findExecutable: @escaping (_ name: String, _ bundleID: String) -> String?,
                     worktreeRoot: @escaping (_ folder: String) -> String = { $0 },
                     focusITerm: @escaping (_ sessionID: String) -> Bool = { _ in false },
                     raiseITerm: @escaping () -> Void = {},
                     revealFolder: @escaping (_ folder: String) -> Void = { _ in }) {
            self.openURL = openURL
            self.run = run
            self.activate = activate
            self.findExecutable = findExecutable
            self.worktreeRoot = worktreeRoot
            self.focusITerm = focusITerm
            self.raiseITerm = raiseITerm
            self.revealFolder = revealFolder
        }
    }

    package static func open(
        _ target: OpenTarget, folder: String?, itermSession: String? = nil, session: AgentSession? = nil,
        t3EnvironmentID: () -> String? = { Editors.t3EnvironmentID() }, effects: Effects
    ) {
        if target.bundleID == Editors.itermID, let iterm = itermSession, !iterm.isEmpty, effects.focusITerm(iterm) {
            effects.raiseITerm()
            return
        }
        let folder = folder.flatMap { $0.isEmpty ? nil : $0 }
        if target.bundleID == Editors.finderID {
            if let folder { effects.revealFolder(folder) } else { effects.activate(target.bundleID, nil) }
            return
        }
        let commandFolder = target.bundleID == Editors.orcaID ? folder.map(effects.worktreeRoot) : folder
        if let command = target.command, let arguments = Editors.arguments(command, target: target, session: session, folder: commandFolder) {
            runCommand(command, arguments, bundleID: target.bundleID, effects: effects)
            effects.activate(target.bundleID, nil)
            if let followUp = target.followUp,
               let more = Editors.arguments(followUp, target: target, session: session, folder: commandFolder) {
                runCommand(followUp, more, bundleID: target.bundleID, effects: effects)
            }
            return
        }
        if target.command == nil, let template = target.urlTemplate,
           let text = Editors.link(template, target: target, session: session, folder: folder, t3EnvironmentID: t3EnvironmentID),
           let url = URL(string: text), effects.openURL(url) {
            return
        }
        effects.activate(target.bundleID, target.folderFallback ? folder : nil)
    }

    /// Runs one command and logs a failure once. The caller activates the app either way.
    private static func runCommand(_ command: OpenCommand, _ arguments: [String], bundleID: String, effects: Effects) {
        guard let executable = effects.findExecutable(command.executable, bundleID) else {
            NSLog("ironpet: \(command.executable) not found, only activating \(bundleID)")
            return
        }
        if !effects.run(executable, arguments) {
            NSLog("ironpet: \(command.executable) \(arguments.prefix(2).joined(separator: " ")) failed")
        }
    }

    /// Walks up from `folder` to the first folder holding `.git` (a directory, or a file in a linked worktree).
    package static func worktreeRoot(_ folder: String) -> String {
        var url = URL(fileURLWithPath: folder).standardizedFileURL
        while url.path != "/" {
            if FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) { return url.path }
            url.deleteLastPathComponent()
        }
        return folder
    }

    /// Looks for `name` in `PATH`, the usual install folders and `appFolders`, the folders inside the app's bundle. Only a bare name is
    /// accepted, so nothing from a session can pick the program.
    package static func findExecutable(_ name: String, appFolders: [String]) -> String? {
        guard !name.isEmpty, !name.contains("/") else { return nil }
        var folders = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        folders += ["/opt/homebrew/bin", "/usr/local/bin", NSHomeDirectory() + "/.local/bin", NSHomeDirectory() + "/.cargo/bin"]
        folders += appFolders
        return folders.map { $0 + "/" + name }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Runs the program without a shell and reports whether it exited with status 0. Waits at most 2 seconds.
    package static func runProcess(_ executable: String, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch {
            NSLog("ironpet: could not run \(executable): \(error)")
            return false
        }
        if done.wait(timeout: .now() + 2) == .timedOut {
            process.terminate()
            NSLog("ironpet: \(executable) timed out")
            return false
        }
        return process.terminationStatus == 0
    }

    /// The AppleScript that selects an iTerm2 session. `ITERM_SESSION_ID` looks like `w0t1p0:<uuid>`; AppleScript exposes the uuid as the
    /// session id. The uuid is cut to letters, digits and `-` so no value from a session can end the string literal.
    package static func itermScript(_ raw: String) -> String {
        let uuid = String((raw.split(separator: ":").last.map(String.init) ?? raw).filter { $0.isLetter || $0.isNumber || $0 == "-" })
        return """
        tell application "iTerm2"
          repeat with w in windows
            repeat with t in tabs of w
              repeat with s in sessions of t
                if id of s is "\(uuid)" then
                  select w
                  select t
                  select s
                  activate
                  return true
                end if
              end repeat
            end repeat
          end repeat
        end tell
        return false
        """
    }
}
