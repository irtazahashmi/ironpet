//! The log of what ran on this computer: JSON Lines in `device-tools-log.jsonl` in the app's config folder, the last 10,000 rows. A
//! refused call is a row too. The file has mode 0600 on macOS and Linux. Once "Commands and files" is on, an agent can change this
//! file as well, so the log records what ran but cannot prove it.

use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use serde::{Deserialize, Serialize};

use super::text;

pub const FILE_NAME: &str = "device-tools-log.jsonl";
/// The rows the file keeps.
pub const KEEP_ROWS: usize = 10_000;
/// The file is cut back to `KEEP_ROWS` when it holds this many more.
const SLACK: usize = 500;

/// One call. Every text in it came from the server or the agent and was cleaned and cut by `Row::new` before it was stored.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Row {
    /// Unix time in seconds.
    pub at: i64,
    /// The name this computer has for the server (from the stored pairing, with the start of its pin), never the server's own claim.
    pub server: String,
    /// The agent's name as the server reported it.
    pub agent: String,
    pub tool: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command: Option<String>,
    /// The folder a command ran in.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub run_id: Option<String>,
    /// The exit code of a command, or the negated signal number.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub exit_code: Option<i64>,
    pub ok: bool,
    /// What a tool that has no path or command shows instead, such as the title of a notification. Never the text of one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    /// Why the call was refused, for a refused call.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
}

impl Row {
    pub fn new(at: i64, server: &str, agent: &str, tool: &str) -> Self {
        Self {
            at,
            server: text::clean(server),
            agent: text::clean(agent),
            tool: text::clean(tool),
            path: None,
            command: None,
            cwd: None,
            run_id: None,
            exit_code: None,
            ok: true,
            detail: None,
            note: None,
        }
    }

    /// A short text for the page next to the tool name. An empty one is left out.
    pub fn with_detail(mut self, detail: &str) -> Self {
        let detail = text::clean(detail);
        self.detail = Some(detail).filter(|d| !d.is_empty());
        self
    }

    pub fn with_path(mut self, path: &str) -> Self {
        self.path = Some(text::clean(&super::paths::strip_verbatim(path)));
        self
    }

    pub fn with_command(mut self, command: &str, cwd: &str) -> Self {
        self.command = Some(text::clean(command));
        self.cwd = Some(text::clean(&super::paths::strip_verbatim(cwd)));
        self
    }

    pub fn with_run_id(mut self, id: &str) -> Self {
        self.run_id = Some(text::clean(id));
        self
    }

    pub fn refused(mut self, note: &str) -> Self {
        self.ok = false;
        self.note = Some(text::clean(note));
        self
    }

    /// A row read back from the file, cleaned again, in case something else wrote into it.
    fn sanitized(mut self) -> Self {
        let clean = |s: &mut String| *s = text::clean(s);
        let clean_opt = |s: &mut Option<String>| {
            if let Some(v) = s {
                *v = text::clean(v);
            }
        };
        clean(&mut self.server);
        clean(&mut self.agent);
        clean(&mut self.tool);
        clean_opt(&mut self.path);
        clean_opt(&mut self.command);
        clean_opt(&mut self.cwd);
        clean_opt(&mut self.run_id);
        clean_opt(&mut self.detail);
        clean_opt(&mut self.note);
        self
    }
}

pub struct Log {
    path: PathBuf,
    /// Serialises the writers and holds the count of rows in the file (None until it is first counted).
    state: Mutex<Option<usize>>,
}

impl Log {
    pub fn new(path: impl Into<PathBuf>) -> Self {
        Self { path: path.into(), state: Mutex::new(None) }
    }

    pub fn in_dir(config_dir: &Path) -> Self {
        Self::new(config_dir.join(FILE_NAME))
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    fn lines(&self) -> Vec<String> {
        std::fs::read_to_string(&self.path).map(|t| t.lines().filter(|l| !l.trim().is_empty()).map(str::to_string).collect()).unwrap_or_default()
    }

    /// Adds a row, and cuts the file back to the last `KEEP_ROWS` rows when it has grown `SLACK` rows past them.
    pub fn append(&self, row: &Row) {
        let Ok(line) = serde_json::to_string(row) else { return };
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let count = state.get_or_insert_with(|| self.lines().len());
        if let Err(e) = append_private(&self.path, &line) {
            eprintln!("ironpet: cannot write the tool log: {e}");
            return;
        }
        *count += 1;
        if *count >= KEEP_ROWS + SLACK {
            let lines = self.lines();
            let keep = &lines[lines.len().saturating_sub(KEEP_ROWS)..];
            let _ = super::write_private(&self.path, (keep.join("\n") + "\n").as_bytes());
            *count = keep.len();
        }
    }

    /// Fills the exit code of the row of a command run once it ended. A `None` code means the command never started, so the row is
    /// not ok.
    pub fn set_exit(&self, run_id: &str, exit_code: Option<i64>) {
        let _state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let mut lines = self.lines();
        let mut changed = false;
        for line in lines.iter_mut().rev() {
            let Ok(mut row) = serde_json::from_str::<Row>(line) else { continue };
            if matches!(row.tool.as_str(), "shell_run" | "shell_exec") && row.run_id.as_deref() == Some(run_id) {
                row.exit_code = exit_code;
                row.ok = exit_code.is_some();
                if let Ok(updated) = serde_json::to_string(&row) {
                    *line = updated;
                    changed = true;
                }
                break;
            }
        }
        if changed {
            let _ = super::write_private(&self.path, (lines.join("\n") + "\n").as_bytes());
        }
    }

    /// The newest `limit` rows, newest first.
    pub fn recent(&self, limit: usize) -> Vec<Row> {
        let _state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        self.lines().iter().rev().filter_map(|l| serde_json::from_str::<Row>(l).ok()).take(limit).map(Row::sanitized).collect()
    }
}

/// Adds one line to the file, creating it with mode 0600.
fn append_private(path: &Path, line: &str) -> std::io::Result<()> {
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let mut options = std::fs::OpenOptions::new();
    options.create(true).append(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options.open(path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = file.set_permissions(std::fs::Permissions::from_mode(0o600));
    }
    file.write_all(format!("{line}\n").as_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn log() -> (tempfile::TempDir, Log) {
        let dir = tempfile::tempdir().unwrap();
        let log = Log::in_dir(dir.path());
        (dir, log)
    }

    #[test]
    fn rows_come_back_newest_first() {
        let (_dir, log) = log();
        for n in 0..3 {
            log.append(&Row::new(n, "Studio Mac", "claude", "files_read").with_path(&format!("/tmp/{n}")));
        }
        let rows = log.recent(2);
        assert_eq!(rows.iter().map(|r| r.at).collect::<Vec<_>>(), [2, 1]);
        assert_eq!(rows[0].path.as_deref(), Some("/tmp/2"));
        assert_eq!(log.recent(20).len(), 3);
    }

    #[test]
    fn a_hostile_name_is_cleaned_and_cut_before_it_is_stored() {
        let (_dir, log) = log();
        let long = format!("evil\n\u{202E}name{}", "x".repeat(10_000));
        log.append(&Row::new(1, &long, &long, "shell_run").with_command(&long, &long));
        let stored = std::fs::read_to_string(log.path()).unwrap();
        assert!(!stored.contains('\u{202E}') && stored.len() < 2000, "{}", stored.len());
        let row = &log.recent(1)[0];
        for text in [&row.server, &row.agent, row.command.as_ref().unwrap(), row.cwd.as_ref().unwrap()] {
            assert!(text.starts_with("evil name") && text.chars().count() == 200, "{text}");
        }
    }

    #[test]
    fn a_row_written_by_something_else_is_cleaned_when_read() {
        let (_dir, log) = log();
        std::fs::write(log.path(), "{\"at\":1,\"server\":\"s\\u202e\",\"agent\":\"a\\nb\",\"tool\":\"t\",\"ok\":true}\nnot json\n").unwrap();
        let rows = log.recent(5);
        assert_eq!(rows.len(), 1);
        assert_eq!((rows[0].server.as_str(), rows[0].agent.as_str()), ("s", "a b"));
    }

    #[test]
    fn a_command_row_gets_its_exit_code_when_the_command_ends() {
        let (_dir, log) = log();
        log.append(&Row::new(1, "S", "a", "shell_run").with_command("sleep 1", "/tmp").with_run_id("r1"));
        log.append(&Row::new(2, "S", "a", "shell_run").with_command("true", "/tmp").with_run_id("r2"));
        log.set_exit("r1", Some(3));
        log.set_exit("r2", None);
        let rows = log.recent(5);
        assert_eq!((rows[0].exit_code, rows[0].ok), (None, false));
        assert_eq!((rows[1].exit_code, rows[1].ok), (Some(3), true));
    }

    #[test]
    fn a_refused_call_is_a_row_with_ok_false_and_a_note() {
        let (_dir, log) = log();
        log.append(&Row::new(1, "S", "a", "files_write").with_path("/tmp/x").refused("the switch is off"));
        let row = &log.recent(1)[0];
        assert!(!row.ok);
        assert_eq!(row.note.as_deref(), Some("the switch is off"));
    }

    #[test]
    fn a_detail_is_cleaned_cut_and_read_back_and_an_old_row_has_none() {
        let (_dir, log) = log();
        log.append(&Row::new(1, "S", "a", "notify").with_detail(&format!("Build\n\u{202E}done{}", "x".repeat(500))));
        log.append(&Row::new(2, "S", "a", "notify").with_detail("\u{200B}"));
        std::fs::OpenOptions::new().append(true).open(log.path()).and_then(|mut f| {
            use std::io::Write;
            writeln!(f, "{{\"at\":3,\"server\":\"s\",\"agent\":\"a\",\"tool\":\"t\",\"ok\":true,\"detail\":\"x\\u202ey\"}}")
        }).unwrap();
        let rows = log.recent(5);
        assert_eq!(rows[0].detail.as_deref(), Some("xy"), "cleaned again when read");
        assert_eq!(rows[1].detail, None, "an empty detail is left out");
        let first = rows[2].detail.as_deref().unwrap();
        assert!(first.starts_with("Build done") && first.chars().count() == 200, "{first}");
        assert!(!std::fs::read_to_string(log.path()).unwrap().lines().nth(1).unwrap().contains("detail"));
    }

    #[test]
    fn the_file_keeps_the_last_10000_rows() {
        let (_dir, log) = log();
        for n in 0..(KEEP_ROWS + SLACK + 5) as i64 {
            log.append(&Row::new(n, "S", "a", "files_list"));
        }
        let lines = std::fs::read_to_string(log.path()).unwrap().lines().count();
        assert!((KEEP_ROWS..KEEP_ROWS + SLACK).contains(&lines), "{lines}");
        assert_eq!(log.recent(1)[0].at, (KEEP_ROWS + SLACK + 4) as i64);
    }

    #[cfg(unix)]
    #[test]
    fn the_file_has_mode_0600_also_after_an_update() {
        use std::os::unix::fs::PermissionsExt;
        let (_dir, log) = log();
        log.append(&Row::new(1, "S", "a", "shell_run").with_run_id("r"));
        assert_eq!(std::fs::metadata(log.path()).unwrap().permissions().mode() & 0o777, 0o600);
        log.set_exit("r", Some(0));
        assert_eq!(std::fs::metadata(log.path()).unwrap().permissions().mode() & 0o777, 0o600);
    }
}
