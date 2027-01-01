//! The tool list and the calls of this computer, with the switch and the log applied. The switch is read from its file on every list
//! and every call. With it off, the list is empty and a call by name runs nothing, answers an error that says where to turn it on and
//! writes a refused row to the log.

use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::{json, Map, Value};

use super::files::{self, Ledger};
use super::log::{Log, Row};
use super::shell::{self, Gate, Registry, RunRequest};
use super::switch::SwitchStore;
use super::Failure;
use crate::setup::Platform;

pub const SHELL_RUN: &str = "shell_run";
pub const SHELL_OUTPUT: &str = "shell_output";
pub const SHELL_STOP: &str = "shell_stop";
pub const FILES_READ: &str = "files_read";
pub const FILES_WRITE: &str = "files_write";
pub const FILES_EDIT: &str = "files_edit";
pub const FILES_LIST: &str = "files_list";
pub const FILES_SEARCH: &str = "files_search";
/// Runs a command for a server's automation and answers one JSON text. It is called by name only and is not in `TOOL_NAMES`, so
/// `tools/list` never shows it and an agent never picks it.
pub const SHELL_EXEC: &str = "shell_exec";
pub const TOOL_NAMES: [&str; 8] = [SHELL_RUN, SHELL_OUTPUT, SHELL_STOP, FILES_READ, FILES_WRITE, FILES_EDIT, FILES_LIST, FILES_SEARCH];

/// What a call answers.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Answer {
    /// The result of the tool, an error result included.
    Result { text: String, is_error: bool },
    /// The result as MCP content blocks: text blocks and image blocks. `wire::call_result_blocks` checks them before they go out.
    Blocks { content: Vec<Value>, is_error: bool },
    /// This computer has no such tool (the `error` frame, code `unknown_tool`).
    Unknown(String),
}

/// What the channel asks of this computer. A test replaces it with a fake.
pub trait Handler: Send + Sync {
    /// Whether `name` is a tool of this handler, on or off. It never depends on a switch, so a call to a group that is off is refused
    /// and logged by that group and does not fall through to another one.
    fn owns(&self, name: &str) -> bool;
    fn list(&self) -> Vec<Value>;
    fn call(&self, name: &str, arguments: &Map<String, Value>, agent: Option<&str>) -> Answer;
}

/// The pairing a host serves.
#[derive(Debug, Clone)]
pub struct Context {
    /// The switch key (`switch::pairing_key`).
    pub key: String,
    /// The server as this computer names it: the stored pairing's name with the start of its pin.
    pub server_label: String,
    /// This computer's name, for the texts the agent reads.
    pub device_name: String,
}

/// Runs when a command ends, with its run id and exit code.
type EndHook = dyn Fn(&str, Option<i64>) + Send + Sync;

pub struct ToolHost {
    switch: SwitchStore,
    log: Arc<Log>,
    registry: Arc<Registry>,
    ledger: Arc<Ledger>,
    context: Context,
    platform: Platform,
    /// Set when the channel this host serves is closed, so a call that was already on its way does not run on a retired pairing.
    retired: Arc<std::sync::atomic::AtomicBool>,
}

fn now_seconds() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

impl ToolHost {
    pub fn new(switch: SwitchStore, log: Arc<Log>, registry: Arc<Registry>, ledger: Arc<Ledger>, context: Context, platform: Platform) -> Self {
        Self { switch, log, registry, ledger, context, platform, retired: Arc::default() }
    }

    /// Ties this host to the flag that `ToolService::close` sets.
    pub fn with_retired(mut self, retired: Arc<std::sync::atomic::AtomicBool>) -> Self {
        self.retired = retired;
        self
    }

    fn is_on(&self) -> bool {
        !self.retired.load(std::sync::atomic::Ordering::SeqCst) && self.switch.is_on(&self.context.key)
    }

    fn off_text(&self) -> String {
        let device = &self.context.device_name;
        format!(
            "Commands and files is turned off on {device}, so nothing ran. To allow it, open ironpet on {device}, go to Settings, then Permissions, and turn on \"Commands and files\"."
        )
    }

    fn row(&self, agent: Option<&str>, tool: &str) -> Row {
        Row::new(now_seconds(), &self.context.server_label, agent.unwrap_or(""), tool)
    }

    fn text(result: Result<String, Failure>) -> Answer {
        match result {
            Ok(text) => Answer::Result { text, is_error: false },
            Err(Failure(text)) => Answer::Result { text, is_error: true },
        }
    }

    fn run_shell(&self, arguments: &Map<String, Value>, agent: Option<&str>, generation: u64) -> Result<String, Failure> {
        let command = match arguments.get("command").and_then(Value::as_str) {
            Some(c) if !c.trim().is_empty() => c.to_string(),
            _ => return Err(Failure("command is required".into())),
        };
        let wait = shell::seconds(arguments.get("wait_seconds"), shell::DEFAULT_WAIT, 0..=shell::MAX_WAIT);
        let timeout = shell::seconds(arguments.get("timeout_seconds"), shell::DEFAULT_TIMEOUT, 1..=shell::MAX_TIMEOUT);
        let run_id = match arguments.get("run_id") {
            None | Some(Value::Null) => None,
            Some(Value::String(id)) if !id.is_empty() && id.len() <= 128 && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_') => Some(id.clone()),
            Some(_) => return Err(Failure("run_id must be 1 to 128 letters, digits, - or _".into())),
        };
        let cwd = shell::resolve_folder(arguments.get("cwd"))?;
        let request = RunRequest { key: self.context.key.clone(), command: command.clone(), cwd: cwd.clone(), run_id, wait, timeout };
        let key = self.context.key.clone();
        let switch = &self.switch;
        let retired = self.retired.clone();
        let allowed = move || !retired.load(std::sync::atomic::Ordering::SeqCst) && switch.is_on(&key);
        let gate = Gate { generation, allowed: &allowed };
        let log = self.log.clone();
        let row = self.row(agent, SHELL_RUN).with_command(&command, &cwd);
        let started = {
            let log = self.log.clone();
            move |id: &str| log.append(&row.with_run_id(id))
        };
        let ended: Arc<EndHook> = Arc::new(move |id, code| log.set_exit(id, code));
        self.registry.run(&request, &gate, started, ended)
    }

    /// `shell_exec`: runs the command to its end (at most `timeout_seconds`, 1 to 55) and answers `{code, signal, stdout, stderr, timedOut, truncated}`.
    fn exec_shell(&self, arguments: &Map<String, Value>, agent: Option<&str>, generation: u64) -> Result<String, Failure> {
        let command = match arguments.get("command").and_then(Value::as_str) {
            Some(c) if !c.trim().is_empty() => c.to_string(),
            _ => return Err(Failure("command is required".into())),
        };
        let timeout = shell::seconds(arguments.get("timeout_seconds"), shell::EXEC_DEFAULT_TIMEOUT, 1..=shell::EXEC_MAX_TIMEOUT);
        let cwd = shell::resolve_folder(arguments.get("cwd"))?;
        let request = RunRequest { key: self.context.key.clone(), command: command.clone(), cwd: cwd.clone(), run_id: None, wait: timeout, timeout };
        let key = self.context.key.clone();
        let switch = &self.switch;
        let retired = self.retired.clone();
        let allowed = move || !retired.load(std::sync::atomic::Ordering::SeqCst) && switch.is_on(&key);
        let gate = Gate { generation, allowed: &allowed };
        let log = self.log.clone();
        let row = self.row(agent, SHELL_EXEC).with_command(&command, &cwd);
        let started = {
            let log = self.log.clone();
            move |id: &str| log.append(&row.with_run_id(id))
        };
        let ended: Arc<EndHook> = Arc::new(move |id, code| log.set_exit(id, code));
        self.registry.exec(&request, &gate, started, ended)
    }

    /// Runs the tool and logs the call. The switch is on when this runs.
    fn run_tool(&self, name: &str, arguments: &Map<String, Value>, agent: Option<&str>, generation: u64) -> Answer {
        let key = self.context.key.as_str();
        match name {
            SHELL_RUN => {
                let before = self.log.recent(1).first().cloned();
                let result = self.run_shell(arguments, agent, generation);
                if let Err(Failure(message)) = &result {
                    // A call that failed before or while starting is a row too, unless the start already wrote its own.
                    let started = self.log.recent(1).first().cloned() != before;
                    if !started {
                        let command = arguments.get("command").and_then(Value::as_str).unwrap_or("");
                        let cwd = arguments.get("cwd").and_then(Value::as_str).unwrap_or("");
                        self.log.append(&self.row(agent, SHELL_RUN).with_command(command, cwd).refused(message));
                    }
                }
                Self::text(result)
            }
            SHELL_EXEC => {
                let before = self.log.recent(1).first().cloned();
                let result = self.exec_shell(arguments, agent, generation);
                if let Err(Failure(message)) = &result {
                    let started = self.log.recent(1).first().cloned() != before;
                    if !started {
                        let command = arguments.get("command").and_then(Value::as_str).unwrap_or("");
                        let cwd = arguments.get("cwd").and_then(Value::as_str).unwrap_or("");
                        self.log.append(&self.row(agent, SHELL_EXEC).with_command(command, cwd).refused(message));
                    }
                }
                // A command that ran answers its JSON even when it failed. Only a command that could not start is an error result.
                Self::text(result)
            }
            SHELL_OUTPUT | SHELL_STOP => {
                let result = if name == SHELL_OUTPUT { self.registry.output(arguments, key) } else { self.registry.stop(arguments, key) };
                let mut row = self.row(agent, name);
                if let Some(id) = arguments.get("id").and_then(Value::as_str) {
                    row = row.with_run_id(id);
                }
                if let Err(Failure(message)) = &result {
                    row = row.refused(message);
                }
                self.log.append(&row);
                Self::text(result)
            }
            _ => {
                let target = files::resolve(arguments, "path");
                let shown = match &target {
                    Ok(target) => target.shown.clone(),
                    Err(_) => arguments.get("path").and_then(Value::as_str).unwrap_or("").to_string(),
                };
                let result = match name {
                    FILES_READ => files::read(arguments, key, &self.ledger),
                    FILES_WRITE => files::write(arguments, key, &self.ledger),
                    FILES_EDIT => files::edit(arguments, key, &self.ledger),
                    FILES_LIST => files::list(arguments),
                    _ => files::search(arguments),
                };
                let mut row = self.row(agent, name).with_path(&shown);
                if let Err(Failure(message)) = &result {
                    row = row.refused(message);
                }
                self.log.append(&row);
                Self::text(result)
            }
        }
    }

    /// The tools, or none while the switch is off.
    pub fn definitions(&self) -> Vec<Value> {
        if !self.is_on() {
            return Vec::new();
        }
        definitions(self.platform, &self.context.device_name)
    }

    /// Stops what this host started and forgets what the agent read. For a new pairing and for a quit.
    pub fn forget(&self) {
        self.ledger.forget(&self.context.key);
    }
}

impl Handler for ToolHost {
    fn owns(&self, name: &str) -> bool {
        TOOL_NAMES.contains(&name) || name == SHELL_EXEC
    }

    fn list(&self) -> Vec<Value> {
        self.definitions()
    }

    fn call(&self, name: &str, arguments: &Map<String, Value>, agent: Option<&str>) -> Answer {
        if !TOOL_NAMES.contains(&name) && name != SHELL_EXEC {
            return Answer::Unknown(format!("this computer has no tool named {}", super::text::clean(name)));
        }
        // The generation is read before the switch, so a switch that goes off after this read stops the start (see `shell::Gate`).
        let generation = self.registry.generation();
        if !self.is_on() {
            let text = self.off_text();
            let mut row = self.row(agent, name).refused("Commands and files is off");
            if let Some(path) = arguments.get("path").and_then(Value::as_str) {
                row = row.with_path(path);
            }
            if let Some(command) = arguments.get("command").and_then(Value::as_str) {
                row = row.with_command(command, arguments.get("cwd").and_then(Value::as_str).unwrap_or(""));
            }
            self.log.append(&row);
            return Answer::Result { text, is_error: true };
        }
        self.run_tool(name, arguments, agent, generation)
    }
}

/// The handlers of every tool group, as one. A list is the lists of the groups in order. A call goes to the first group that owns the
/// name, whether its switch is on or not.
pub struct Tools(Vec<Arc<dyn Handler>>);

impl Tools {
    pub fn new(handlers: Vec<Arc<dyn Handler>>) -> Self {
        Self(handlers)
    }
}

impl Handler for Tools {
    fn owns(&self, name: &str) -> bool {
        self.0.iter().any(|handler| handler.owns(name))
    }

    fn list(&self) -> Vec<Value> {
        self.0.iter().flat_map(|handler| handler.list()).collect()
    }

    fn call(&self, name: &str, arguments: &Map<String, Value>, agent: Option<&str>) -> Answer {
        match self.0.iter().find(|handler| handler.owns(name)) {
            Some(handler) => handler.call(name, arguments, agent),
            None => Answer::Unknown(format!("this computer has no tool named {}", super::text::clean(name))),
        }
    }
}

pub(crate) fn os_name(platform: Platform) -> &'static str {
    match platform {
        Platform::Windows => "Windows",
        Platform::Mac => "macOS",
        Platform::Linux => "Linux",
    }
}

/// The tools with the Mac's names and arguments. The descriptions name this computer and its shell.
pub fn definitions(platform: Platform, device_name: &str) -> Vec<Value> {
    let os = os_name(platform);
    let computer = format!("this computer ({device_name}, {os})");
    let schema = |properties: Value, required: &[&str]| json!({"type": "object", "properties": properties, "required": required});
    let wait = json!({"type": "integer", "description": format!("Seconds to wait for the command to end or print something, 0 to {}. Default {}.", shell::MAX_WAIT, shell::DEFAULT_WAIT)});
    let path = json!({"type": "string", "description": match platform {
        Platform::Windows => "An absolute path (C:\\..., \\\\server\\share\\...) or one starting with ~\\ or ~/.",
        _ => "An absolute path, or one starting with ~/.",
    }});
    let (shell_text, stop_text, folder_text) = match platform {
        Platform::Windows => (
            "PowerShell (powershell.exe -NoProfile -NonInteractive -Command), as this computer's user",
            "Ends the command and every process it started.",
            "The folder to run in: an absolute path or one starting with ~\\ or ~/. Default: the home folder.",
        ),
        _ => (
            "the user's shell ($SHELL -c, or /bin/sh), as this computer's user",
            "Sends SIGTERM to the command's process group and SIGKILL after 2 seconds.",
            "The folder to run in: an absolute path or one starting with ~/. Default: the home folder.",
        ),
    };
    vec![
        json!({
            "name": SHELL_RUN,
            "description": format!("Runs a shell command on {computer} with {shell_text}, with no approval. Stdin is empty, so a command that asks a question fails. Returns the exit code, stdout and stderr. A command that is still running after wait_seconds keeps running under an id: read more with shell_output and stop it with shell_stop. Each stream keeps its first {} KiB and last {} KiB.", shell::HEAD_BYTES / 1024, shell::TAIL_BYTES / 1024),
            "inputSchema": schema(json!({
                "command": {"type": "string", "description": "The command line."},
                "cwd": {"type": "string", "description": folder_text},
                "timeout_seconds": {"type": "integer", "description": format!("Stops the command after this many seconds. Default {}.", shell::DEFAULT_TIMEOUT)},
                "wait_seconds": wait,
                "run_id": {"type": "string", "description": "Set by IronPet. Leave it out."},
            }), &["command"]),
        }),
        json!({
            "name": SHELL_OUTPUT,
            "description": format!("Reads the output of a command started with shell_run on {computer} that is still running or ended. Returns only what is new since the last read, or everything kept with from_start. Waits up to wait_seconds for new output or the end."),
            "inputSchema": schema(json!({
                "id": {"type": "string", "description": "The id shell_run gave."},
                "wait_seconds": wait,
                "from_start": {"type": "boolean", "description": "Return all the output kept from the start. Default false."},
            }), &["id"]),
        }),
        json!({
            "name": SHELL_STOP,
            "description": format!("Stops a command started with shell_run on {computer}, and the processes it started. {stop_text} Returns the output not read yet."),
            "inputSchema": schema(json!({"id": {"type": "string", "description": "The id shell_run gave."}}), &["id"]),
        }),
        json!({
            "name": FILES_READ,
            "description": format!("Reads a text file on {computer}, any file its user account can read. Returns lines {} at a time from offset, with a header \"lines a-b of N\". Read a file before you edit it.", files::DEFAULT_LINES),
            "inputSchema": schema(json!({
                "path": path,
                "offset": {"type": "integer", "description": "The first line to return, counting from 1. Default 1."},
                "limit": {"type": "integer", "description": format!("How many lines to return. Default {}.", files::DEFAULT_LINES)},
            }), &["path"]),
        }),
        json!({
            "name": FILES_WRITE,
            "description": format!("Writes a text file on {computer}, replacing it when it exists and creating missing folders. No approval is asked."),
            "inputSchema": schema(json!({"path": path, "content": {"type": "string", "description": "The whole new content of the file."}}), &["path", "content"]),
        }),
        json!({
            "name": FILES_EDIT,
            "description": format!("Replaces text in a file on {computer}. Read the file with files_read first. The edit fails when the file changed since that read, when old_text is not found, or when it is found more than once and replace_all is not true."),
            "inputSchema": schema(json!({
                "path": path,
                "old_text": {"type": "string", "description": "The exact text to replace."},
                "new_text": {"type": "string", "description": "The text to put in its place."},
                "replace_all": {"type": "boolean", "description": "Replace every occurrence. Default false."},
            }), &["path", "old_text", "new_text"]),
        }),
        json!({
            "name": FILES_LIST,
            "description": format!("Lists a folder on {computer}: type (d, f or l), size in bytes, modified time and name. At most {} entries.", files::MAX_LIST_ENTRIES),
            "inputSchema": schema(json!({
                "path": path,
                "depth": {"type": "integer", "description": format!("How many levels to list, 1 to {}. Default 1.", files::MAX_DEPTH)},
            }), &["path"]),
        }),
        json!({
            "name": FILES_SEARCH,
            "description": format!("Searches the text files under a folder on {computer} for a regular expression and returns path:line: text. Skips .git, binary files and files over 2 MiB. At most {} matches.", files::MAX_MATCHES),
            "inputSchema": schema(json!({
                "pattern": {"type": "string", "description": "A regular expression."},
                "path": path,
                "glob": {"type": "string", "description": "Only files whose name matches, such as *.rs. A glob with a / matches the path under the folder."},
                "ignore_case": {"type": "boolean", "description": "Match without regard to case. Default false."},
            }), &["pattern", "path"]),
        }),
    ]
}

/// A host over temporary files, for tests of this module and of the channel.
#[cfg(test)]
pub(crate) fn test_host(dir: &std::path::Path, on: bool) -> ToolHost {
    let switch = SwitchStore::in_dir(dir);
    if on {
        switch.set("key-1", true).unwrap();
    }
    ToolHost::new(
        switch,
        Arc::new(Log::in_dir(dir)),
        Arc::new(Registry::new()),
        Arc::new(Ledger::default()),
        Context { key: "key-1".into(), server_label: "Studio Mac (pin aabbccdd)".into(), device_name: "Office PC".into() },
        Platform::current(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(value: Value) -> Map<String, Value> {
        value.as_object().unwrap().clone()
    }

    fn names(tools: &[Value]) -> Vec<String> {
        tools.iter().map(|t| t["name"].as_str().unwrap().to_string()).collect()
    }

    #[test]
    fn with_the_switch_off_the_list_is_empty_and_with_it_on_the_eight_tools_are_listed() {
        let dir = tempfile::tempdir().unwrap();
        let off = test_host(dir.path(), false);
        assert!(off.list().is_empty());
        let on = test_host(dir.path(), true);
        assert_eq!(names(&on.list()), TOOL_NAMES);
        for tool in on.list() {
            assert!(tool["description"].as_str().unwrap().contains("Office PC"), "{tool}");
            assert_eq!(tool["inputSchema"]["type"], "object");
        }
    }

    #[test]
    fn the_list_follows_the_file_at_each_request() {
        let dir = tempfile::tempdir().unwrap();
        let host = test_host(dir.path(), true);
        assert_eq!(host.list().len(), 8);
        SwitchStore::in_dir(dir.path()).set("key-1", false).unwrap();
        assert!(host.list().is_empty());
        SwitchStore::in_dir(dir.path()).set("key-1", true).unwrap();
        assert_eq!(host.list().len(), 8);
        // The switch of another pairing does not count.
        SwitchStore::in_dir(dir.path()).set("another-pairing", true).unwrap();
        assert!(host.list().is_empty());
    }

    #[test]
    fn with_the_switch_off_a_call_by_name_runs_nothing_says_where_to_turn_it_on_and_is_logged() {
        let dir = tempfile::tempdir().unwrap();
        let host = test_host(dir.path(), false);
        let marker = dir.path().join("marker");
        let ran = host.call(SHELL_RUN, &args(json!({"command": format!("touch {}", marker.display()), "cwd": "~"})), Some("claude"));
        let Answer::Result { text, is_error } = ran else { panic!("{ran:?}") };
        assert!(is_error);
        assert!(text.contains("Settings") && text.contains("Permissions") && text.contains("Commands and files"), "{text}");
        let target = dir.path().join("written.txt");
        let wrote = host.call(FILES_WRITE, &args(json!({"path": target.to_str().unwrap(), "content": "x"})), Some("claude"));
        assert!(matches!(wrote, Answer::Result { is_error: true, .. }));
        std::thread::sleep(std::time::Duration::from_millis(100));
        assert!(!marker.exists() && !target.exists());
        let rows = Log::in_dir(dir.path()).recent(5);
        assert_eq!(rows.len(), 2);
        assert!(rows.iter().all(|r| !r.ok && r.agent == "claude" && r.server == "Studio Mac (pin aabbccdd)"));
        assert_eq!((rows[0].tool.as_str(), rows[1].tool.as_str()), (FILES_WRITE, SHELL_RUN));
        assert!(rows[0].path.as_deref().unwrap().ends_with("written.txt") && rows[1].command.as_deref().unwrap().starts_with("touch "));
    }

    #[test]
    fn a_tool_this_computer_does_not_have_is_unknown_with_the_switch_on_or_off() {
        let dir = tempfile::tempdir().unwrap();
        for on in [false, true] {
            let host = test_host(dir.path(), on);
            assert!(matches!(host.call("screen_capture", &Map::new(), None), Answer::Unknown(m) if m.contains("no tool named screen_capture")));
            assert!(matches!(host.call("device_tools_switch", &args(json!({"on": true})), None), Answer::Unknown(_)));
        }
    }

    #[test]
    fn crafted_calls_cannot_turn_the_switch_on() {
        let dir = tempfile::tempdir().unwrap();
        let host = test_host(dir.path(), false);
        let switch_file = dir.path().join(super::super::switch::FILE_NAME);
        let before = std::fs::read_to_string(&switch_file).ok();
        // Names, arguments and a path that names the switch file: with the switch off, none of it runs.
        for (name, arguments) in [
            (FILES_WRITE, json!({"path": switch_file.to_str().unwrap(), "content": "{\"key\":\"key-1\",\"on\":true}"})),
            (SHELL_RUN, json!({"command": "echo on", "enable": true, "on": true})),
            ("tools.enable", json!({"on": true})),
            ("switch", json!({"key": "key-1", "on": true})),
        ] {
            host.call(name, &args(arguments), Some("evil"));
        }
        assert_eq!(std::fs::read_to_string(&switch_file).ok(), before);
        assert!(host.list().is_empty());
    }

    #[test]
    fn with_the_switch_on_a_file_call_runs_and_is_logged_with_its_path() {
        let dir = tempfile::tempdir().unwrap();
        let host = test_host(dir.path(), true);
        let target = dir.path().join("a.txt");
        let path = target.to_str().unwrap();
        let wrote = host.call(FILES_WRITE, &args(json!({"path": path, "content": "one\ntwo\n"})), Some("claude"));
        assert!(matches!(wrote, Answer::Result { is_error: false, .. }), "{wrote:?}");
        let read = host.call(FILES_READ, &args(json!({"path": path})), Some("claude"));
        assert_eq!(read, Answer::Result { text: "lines 1-2 of 2\none\ntwo".into(), is_error: false });
        let bad = host.call(FILES_READ, &args(json!({"path": "relative"})), Some("claude"));
        assert!(matches!(bad, Answer::Result { is_error: true, .. }));
        let rows = Log::in_dir(dir.path()).recent(5);
        assert_eq!(rows.len(), 3);
        assert!(!rows[0].ok && rows[1].ok && rows[2].ok);
    }

    #[cfg(unix)]
    #[test]
    fn a_shell_call_runs_logs_its_command_and_gets_its_exit_code_in_the_row() {
        let dir = tempfile::tempdir().unwrap();
        let host = test_host(dir.path(), true);
        let ran = host.call(SHELL_RUN, &args(json!({"command": "echo hi; exit 5", "cwd": dir.path().to_str().unwrap()})), Some("claude"));
        let Answer::Result { text, is_error } = ran else { panic!() };
        assert_eq!((text.as_str(), is_error), ("Exit code 5.\nstdout:\nhi\n", false));
        let rows = Log::in_dir(dir.path()).recent(5);
        assert_eq!(rows.len(), 1);
        assert_eq!((rows[0].exit_code, rows[0].ok), (Some(5), true));
        assert!(rows[0].run_id.is_some() && rows[0].command.as_deref() == Some("echo hi; exit 5"));
        let missing = host.call(SHELL_RUN, &args(json!({"command": ""})), None);
        assert!(matches!(missing, Answer::Result { is_error: true, ref text } if text == "command is required"));
        let bad_id = host.call(SHELL_RUN, &args(json!({"command": "true", "run_id": "has space"})), None);
        assert!(matches!(bad_id, Answer::Result { is_error: true, ref text } if text.contains("run_id must be")));
    }

    #[cfg(unix)]
    #[test]
    fn shell_exec_runs_answers_one_json_text_and_logs_the_automation() {
        let dir = tempfile::tempdir().unwrap();
        let host = test_host(dir.path(), true);
        let ran = host.call(SHELL_EXEC, &args(json!({"command": "echo hi; echo err >&2; exit 3", "timeout_seconds": 10})), Some("automation:feeder"));
        let Answer::Result { text, is_error } = ran else { panic!() };
        assert!(!is_error, "{text}");
        let reply: Value = serde_json::from_str(&text).unwrap();
        assert_eq!(reply, json!({"code": 3, "signal": null, "stdout": "hi\n", "stderr": "err\n", "timedOut": false, "truncated": false}));
        let rows = Log::in_dir(dir.path()).recent(5);
        assert_eq!(rows.len(), 1);
        assert_eq!((rows[0].tool.as_str(), rows[0].agent.as_str(), rows[0].exit_code), (SHELL_EXEC, "automation:feeder", Some(3)));
        assert_eq!(rows[0].command.as_deref(), Some("echo hi; echo err >&2; exit 3"));
        // The run is not kept for shell_output.
        assert_eq!(host.registry.count("key-1"), 0);
    }

    #[cfg(unix)]
    #[test]
    fn shell_exec_stops_a_command_past_its_timeout_and_cuts_long_output() {
        let dir = tempfile::tempdir().unwrap();
        let host = test_host(dir.path(), true);
        let started = std::time::Instant::now();
        let slow = host.call(SHELL_EXEC, &args(json!({"command": "echo start; sleep 30", "timeout_seconds": 1})), None);
        let Answer::Result { text, is_error: false } = slow else { panic!("{slow:?}") };
        let reply: Value = serde_json::from_str(&text).unwrap();
        assert_eq!((reply["timedOut"].as_bool(), reply["stdout"].as_str()), (Some(true), Some("start\n")));
        assert!(started.elapsed() < std::time::Duration::from_secs(10));
        let big = host.call(SHELL_EXEC, &args(json!({"command": "head -c 300000 /dev/zero | tr '\\0' a", "timeout_seconds": 10})), None);
        let Answer::Result { text, .. } = big else { panic!() };
        let reply: Value = serde_json::from_str(&text).unwrap();
        assert_eq!((reply["stdout"].as_str().map(str::len), reply["truncated"].as_bool(), reply["code"].as_i64()), (Some(256 * 1024), Some(true), Some(0)));
    }

    #[test]
    fn shell_exec_is_not_listed_and_with_the_switch_off_is_refused_and_logged() {
        let on_dir = tempfile::tempdir().unwrap();
        assert!(!names(&test_host(on_dir.path(), true).list()).contains(&SHELL_EXEC.to_string()));
        let dir = tempfile::tempdir().unwrap();
        let host = test_host(dir.path(), false);
        assert!(host.owns(SHELL_EXEC));
        let marker = dir.path().join("marker");
        let refused = host.call(SHELL_EXEC, &args(json!({"command": format!("touch {}", marker.display())})), Some("automation:feeder"));
        let Answer::Result { text, is_error } = refused else { panic!() };
        assert!(is_error && text.contains("Commands and files"), "{text}");
        std::thread::sleep(std::time::Duration::from_millis(100));
        assert!(!marker.exists());
        let rows = Log::in_dir(dir.path()).recent(5);
        assert_eq!((rows.len(), rows[0].ok, rows[0].tool.as_str(), rows[0].agent.as_str()), (1, false, SHELL_EXEC, "automation:feeder"));
        let missing = test_host(on_dir.path(), true).call(SHELL_EXEC, &args(json!({"command": " "})), None);
        assert!(matches!(missing, Answer::Result { is_error: true, ref text } if text == "command is required"));
    }

    // MARK: Tools, the two groups together

    struct Quiet;

    impl super::super::notify::Notify for Quiet {
        fn show(&self, _title: &str, _body: &str) -> super::super::notify::NotifyOutcome {
            super::super::notify::NotifyOutcome::Shown
        }
    }

    /// Both groups over `dir`, each with its own switch file, on or off.
    fn both(dir: &std::path::Path, commands: bool, notifications: bool) -> Tools {
        use super::super::groups::Group;
        let host = test_host(dir, false);
        let notify_switch = SwitchStore::for_group(dir, Group::Notifications);
        if commands {
            SwitchStore::for_group(dir, Group::Commands).set("key-1", true).unwrap();
        }
        if notifications {
            notify_switch.set("key-1", true).unwrap();
        }
        let context = Context { key: "key-1".into(), server_label: "Studio Mac (pin aabbccdd)".into(), device_name: "Office PC".into() };
        let group = super::super::notify::NotifyGroup::new(notify_switch, Arc::new(Log::in_dir(dir)), context, Platform::current(), Some(Arc::new(Quiet)));
        Tools::new(vec![Arc::new(host), Arc::new(group)])
    }

    #[test]
    fn the_list_has_only_the_tools_of_the_groups_that_are_on() {
        let list = |commands, notifications| {
            let dir = tempfile::tempdir().unwrap();
            names(&both(dir.path(), commands, notifications).list())
        };
        assert!(list(false, false).is_empty());
        assert_eq!(list(true, false), TOOL_NAMES);
        assert_eq!(list(false, true), ["notify"]);
        let all = list(true, true);
        assert_eq!(all.len(), 9);
        assert_eq!(all.last().map(String::as_str), Some("notify"));
    }

    #[test]
    fn a_call_to_the_tool_of_a_group_that_is_off_is_refused_and_logged_by_that_group_and_runs_nothing() {
        let dir = tempfile::tempdir().unwrap();
        let marker = dir.path().join("marker");
        // Commands on, Notifications off.
        let tools = both(dir.path(), true, false);
        let refused = tools.call("notify", &args(json!({"title": "Hi"})), Some("claude"));
        assert!(matches!(&refused, Answer::Result { is_error: true, text } if text.starts_with("Notifications is turned off on Office PC")), "{refused:?}");
        let row = Log::in_dir(dir.path()).recent(1)[0].clone();
        assert_eq!((row.tool.as_str(), row.ok, row.detail.as_deref()), ("notify", false, Some("Hi")));
        // Notifications on, Commands off.
        let tools = both(dir.path(), false, true);
        // The Commands file of an earlier call is gone: switch it off for real.
        SwitchStore::for_group(dir.path(), super::super::groups::Group::Commands).set("key-1", false).unwrap();
        let refused = tools.call(SHELL_RUN, &args(json!({"command": format!("touch {}", marker.display()), "cwd": "~"})), Some("claude"));
        assert!(matches!(&refused, Answer::Result { is_error: true, text } if text.starts_with("Commands and files is turned off")), "{refused:?}");
        std::thread::sleep(std::time::Duration::from_millis(100));
        assert!(!marker.exists());
        let row = Log::in_dir(dir.path()).recent(1)[0].clone();
        assert_eq!((row.tool.as_str(), row.ok), ("shell_run", false));
        // A name no group owns is unknown, with the switches on or off.
        assert!(matches!(tools.call("screen_capture", &Map::new(), None), Answer::Unknown(m) if m.contains("no tool named screen_capture")));
        assert!(!tools.owns("screen_capture") && tools.owns("notify") && tools.owns(FILES_READ));
    }

    #[test]
    fn the_two_switches_are_independent_files_and_a_crafted_call_cannot_write_either() {
        use super::super::groups::Group;
        let dir = tempfile::tempdir().unwrap();
        let tools = both(dir.path(), true, false);
        let (commands_file, notify_file) = (dir.path().join(Group::Commands.switch_file()), dir.path().join(Group::Notifications.switch_file()));
        assert!(commands_file.exists() && !notify_file.exists());
        let before = std::fs::read_to_string(&commands_file).unwrap();
        for (name, arguments) in [("notify", json!({"title": "x", "on": true})), ("tools.enable", json!({"group": "notifications", "on": true}))] {
            tools.call(name, &args(arguments), Some("evil"));
        }
        assert!(!notify_file.exists(), "no call wrote the Notifications switch");
        assert_eq!(std::fs::read_to_string(&commands_file).unwrap(), before);
        // Turning Notifications on changes only its own file.
        SwitchStore::for_group(dir.path(), Group::Notifications).set("key-1", true).unwrap();
        assert_eq!(std::fs::read_to_string(&commands_file).unwrap(), before);
        assert_eq!(names(&tools.list()).len(), 9);
    }
}
