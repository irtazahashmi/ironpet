import Foundation
import IronPetKit

/// "Run commands and change files on this Mac": what a paired Mac sync peer's agent can do here once the user turns the switch on for that
/// peer in Settings → Devices. The switch is the `control` scope of the device row. It is off for a new peer, and only a device of
/// kind `.mac` can hold it. A paired phone or desktop app always has these tools, because pairing gives it full access. A watch never does. With the tools on, `files_read` loses its folder and secret-file limits and the file
/// tools are listed. There is no approval per call and no list of allowed folders. Every call is a row of `remote_tool_log`.
package enum RemoteMacControl {
    package static let writeName = "files_write"
    package static let editName = "files_edit"
    package static let listName = "files_list"
    package static let searchName = "files_search"
    /// The tools the switch adds. `files_read` is not in the list: it exists with the switch off, in its folder-limited form.
    package static let toolNames = [writeName, editName, listName, searchName] + RemoteShell.names

    private final class StartedFlag: @unchecked Sendable { var value = false } // Set by the start hook on the calling task before any await, read after.

    /// True for a paired phone or desktop app, and for a Mac sync peer that holds the control scope. A watch never does, even with the scope written to the store.
    package static func allowed(_ device: RemoteDevice) -> Bool {
        switch device.kind {
        case .phone, .windows: return true
        case .mac: return device.has(RemoteScope.control)
        default: return false
        }
    }

    package static let offMessage = "Run commands and change files is off for this device on this Mac. Turn on \"Run commands and change files on this Mac\" for it in Settings → Devices on this Mac."

    // MARK: Definitions

    private static func schema(_ properties: [String: Any], required: [String]) -> [String: Any] {
        ["type": "object", "properties": properties, "required": required]
    }

    private static let pathProperty: [String: Any] = ["type": "string", "description": "An absolute path, or one starting with ~/."]

    /// `files_read` with the switch on: any text file this Mac's user can read, in line ranges.
    package static var readDefinition: [String: Any] {
        [
            "name": RemoteFileTool.name,
            "description": "Reads a text file on this Mac, any file its user account can read. Returns lines \(RemoteFileTools.defaultLines) at a time from offset, with a header \"lines a-b of N\". Read a file before you edit it.",
            "inputSchema": schema([
                "path": pathProperty,
                "offset": ["type": "integer", "description": "The first line to return, counting from 1. Default 1."],
                "limit": ["type": "integer", "description": "How many lines to return. Default \(RemoteFileTools.defaultLines)."],
            ], required: ["path"]),
        ]
    }

    package static var definitions: [[String: Any]] {
        [
            [
                "name": writeName,
                "description": "Writes a text file on this Mac, replacing it when it exists and creating missing folders. No approval is asked.",
                "inputSchema": schema(["path": pathProperty, "content": ["type": "string", "description": "The whole new content of the file."]],
                                      required: ["path", "content"]),
            ],
            [
                "name": editName,
                "description": "Replaces text in a file on this Mac. Read the file with files_read first. The edit fails when the file changed since that read, when old_text is not found, or when it is found more than once and replace_all is not true.",
                "inputSchema": schema([
                    "path": pathProperty,
                    "old_text": ["type": "string", "description": "The exact text to replace."],
                    "new_text": ["type": "string", "description": "The text to put in its place."],
                    "replace_all": ["type": "boolean", "description": "Replace every occurrence. Default false."],
                ], required: ["path", "old_text", "new_text"]),
            ],
            [
                "name": listName,
                "description": "Lists a folder on this Mac: type (d, f or l), size in bytes, modified time and name. At most \(RemoteFileTools.maxListEntries) entries.",
                "inputSchema": schema([
                    "path": pathProperty,
                    "depth": ["type": "integer", "description": "How many levels to list, 1 to \(RemoteFileTools.maxDepth). Default 1."],
                ], required: ["path"]),
            ],
            [
                "name": searchName,
                "description": "Searches the text files under a folder on this Mac for a regular expression and returns path:line: text. Skips .git, binary files and files over 2 MiB. At most \(RemoteFileTools.maxMatches) matches.",
                "inputSchema": schema([
                    "pattern": ["type": "string", "description": "A regular expression."],
                    "path": pathProperty,
                    "glob": ["type": "string", "description": "Only files whose name matches, such as *.swift. A glob with a / matches the path under the folder."],
                    "ignore_case": ["type": "boolean", "description": "Match without regard to case. Default false."],
                ], required: ["pattern", "path"]),
            ],
        ] + RemoteShell.definitions
    }

    // MARK: Running

    /// Runs a call of a tool the switch governs, or returns nil for any other call. The nil cases are `files_read` while the switch is off
    /// (the folder-limited tool answers it) and every tool that is not a file tool. A call of a new tool while the switch is off is
    /// refused and logged, so the Mac keeps a record of the attempt.
    package static func run(_ name: String, _ arguments: [String: Any], device: RemoteDevice, agent: String, jobScope: Bool,
                            ledger: RemoteReadLedger, shell: RemoteShell, log: @escaping @Sendable (RemoteToolLogRow) -> Void,
                            logExit: @escaping @Sendable (_ deviceID: String, _ runID: String, _ exitCode: Int?) -> Void = { _, _, _ in },
                            now: @escaping @Sendable () -> Date = Date.init) async -> [String: Any]? {
        let isNew = toolNames.contains(name)
        let open = name == RemoteFileTool.name && allowed(device) && !jobScope
        guard isNew || open else { return nil }
        let result: Result<String, RemoteFailure>
        // `shell_run` writes its own row when the command starts, and fills the exit code when it ends.
        let started = StartedFlag()
        if !allowed(device) || jobScope {
            result = .failure(RemoteFailure(status: 403, code: "control_off",
                                            message: jobScope && allowed(device) ? "\(name) is not available in a background job." : offMessage))
        } else {
            let id = device.id
            if RemoteShell.names.contains(name) {
                let hooks = RemoteShell.Hooks(
                    started: { runID, command, cwd in
                        started.value = true
                        log(RemoteToolLogRow(at: now(), deviceID: id, deviceName: device.name, agent: agent, tool: name, path: nil, ok: true,
                                             command: String(command.prefix(4096)), cwd: cwd, runID: runID))
                    },
                    ended: { runID, code in logExit(id, runID, code) })
                switch name {
                case RemoteShell.shellRunName:
                    result = await shell.run(arguments, device: id, hooks: hooks)
                case RemoteShell.shellOutputName: result = await shell.output(arguments, device: id)
                default: result = await shell.stop(arguments, device: id)
                }
            } else {
            result = await Task.detached {
                switch name {
                case RemoteFileTool.name: return RemoteFileTools.read(arguments, device: id, ledger: ledger)
                case writeName: return RemoteFileTools.write(arguments, device: id, ledger: ledger)
                case editName: return RemoteFileTools.edit(arguments, device: id, ledger: ledger)
                case listName: return RemoteFileTools.list(arguments)
                default: return RemoteFileTools.search(arguments)
                }
            }.value
            }
        }
        var ok = true
        let text: String
        switch result {
        case .success(let value): text = value
        case .failure(let failure): text = failure.message; ok = false
        }
        let shellRow = RemoteShell.names.contains(name)
        // A `shell_run` that started has its row. One that was refused or had a bad argument has none yet.
        if !started.value {
            log(RemoteToolLogRow(at: now(), deviceID: device.id, deviceName: device.name, agent: agent, tool: name,
                                 path: (arguments["path"] as? String).map { String($0.prefix(1024)) }, ok: ok,
                                 command: shellRow ? (arguments["command"] as? String).map { String($0.prefix(4096)) } : nil,
                                 cwd: shellRow ? arguments["cwd"] as? String : nil,
                                 runID: shellRow ? (arguments["id"] as? String ?? arguments["run_id"] as? String) : nil))
        }
        return ["content": [["type": "text", "text": text]], "isError": !ok]
    }
}
