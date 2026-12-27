import Foundation

/// One call of a tool that runs with "Run commands and change files on this Mac" on: a file tool of `RemoteMacControl`, or `files_read`
/// in its open form. A call that the switch refused is a row with `ok` false.
package struct RemoteToolLogRow: Equatable {
    package init(at: Date, deviceID: String, deviceName: String, agent: String, tool: String, path: String?, ok: Bool,
                  command: String? = nil, cwd: String? = nil, exitCode: Int? = nil, runID: String? = nil) {
        self.command = command
        self.cwd = cwd
        self.exitCode = exitCode
        self.runID = runID
        self.at = at
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.agent = agent
        self.tool = tool
        self.path = path
        self.ok = ok
    }

    package var at: Date
    package var deviceID: String
    package var deviceName: String
    package var agent: String
    package var tool: String
    /// The path the call named, as the device sent it.
    package var path: String?
    package var ok: Bool
    /// For `shell_run`: the command line, the folder it ran in, and its exit code once it ended (the negated signal number for a signal).
    package var command: String?
    package var cwd: String?
    package var exitCode: Int?
    /// The id of the command run the row is about, for `shell_run`, `shell_output` and `shell_stop`.
    package var runID: String?
}

package enum RemoteToolLog {
    package static let migration = Database.Migration(658, "remote: tool log", sql: """
        CREATE TABLE remote_tool_log(id INTEGER PRIMARY KEY AUTOINCREMENT, at REAL NOT NULL, device_id TEXT NOT NULL, device_name TEXT NOT NULL,
                                     agent TEXT NOT NULL, tool TEXT NOT NULL, path TEXT, ok INTEGER NOT NULL);
        CREATE INDEX remote_tool_log_by_time ON remote_tool_log(at);
        """)
}

extension RemoteToolLog {
    package static let shellMigration = Database.Migration(659, "remote: tool log keeps shell commands", sql: """
        ALTER TABLE remote_tool_log ADD COLUMN command TEXT;
        ALTER TABLE remote_tool_log ADD COLUMN cwd TEXT;
        ALTER TABLE remote_tool_log ADD COLUMN exit_code INTEGER;
        ALTER TABLE remote_tool_log ADD COLUMN run_id TEXT;
        """)
}

/// The `remote_tool_log` table. It holds paths, so it stays on the Mac that ran the call: it is not in `sync_changes` and not in `remote_access_log`.
extension RemoteStore {
    package func logTool(_ row: RemoteToolLogRow) {
        do {
            try database.write {
                try $0.execute("INSERT INTO remote_tool_log(at, device_id, device_name, agent, tool, path, ok, command, cwd, exit_code, run_id) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                               [row.at.timeIntervalSince1970, row.deviceID, row.deviceName, row.agent, row.tool, row.path, row.ok ? 1 : 0,
                                row.command, row.cwd, row.exitCode, row.runID])
            }
        } catch { NSLog("ironpet: remote tool log write failed: \(error.localizedDescription)") }
    }

    /// Fills the exit code of the `shell_run` row of a run when it ended. A nil code means the command never started, so the row is not ok.
    package func logToolExit(deviceID: String, runID: String, exitCode: Int?) {
        try? database.write {
            try $0.execute("UPDATE remote_tool_log SET exit_code = ?, ok = ? WHERE device_id = ? AND run_id = ? AND tool = 'shell_run'",
                           [exitCode, exitCode == nil ? 0 : 1, deviceID, runID])
        }
    }

    /// The newest rows first.
    package func toolLog(limit: Int = 200) -> [RemoteToolLogRow] {
        let rows = (try? database.read {
            try $0.rows("SELECT at, device_id, device_name, agent, tool, path, ok, command, cwd, exit_code, run_id FROM remote_tool_log ORDER BY id DESC LIMIT ?", [limit])
        }) ?? []
        return rows.compactMap { row in
            guard let at = row[0] as? Double, let device = row[1] as? String, let name = row[2] as? String, let agent = row[3] as? String,
                  let tool = row[4] as? String, let ok = row[6] as? Int64 else { return nil }
            return RemoteToolLogRow(at: Date(timeIntervalSince1970: at), deviceID: device, deviceName: name, agent: agent, tool: tool,
                                    path: row[5] as? String, ok: ok != 0, command: row[7] as? String, cwd: row[8] as? String,
                                    exitCode: (row[9] as? Int64).map(Int.init), runID: row[10] as? String)
        }
    }

    /// Drops the rows older than `logRetention`, with the access log.
    package func pruneToolLog(now: Date) {
        try? database.write { try $0.execute("DELETE FROM remote_tool_log WHERE at < ?", [now.addingTimeInterval(-Self.logRetention).timeIntervalSince1970]) }
    }
}
