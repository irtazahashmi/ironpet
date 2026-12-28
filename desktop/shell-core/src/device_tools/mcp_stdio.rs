//! A client for an MCP server that runs as a local command: newline-delimited JSON-RPC 2.0 over the child's stdin and stdout, as the
//! Mac app's `MCPStdioClient` does it. No MCP crate.
//!
//! - `initialize` (protocol 2025-03-26, client "IronPet", 20 s), then `notifications/initialized`. `tools/list` follows `nextCursor` for
//!   up to 50 pages. `tools/call` waits 50 s, which is under the server's 60 s, so the agent gets this client's timeout.
//! - A request from the child is answered with error -32601. `notifications/tools/list_changed` sets a flag the owner reads.
//! - The child runs in its own process group (Windows: a Job Object), with stdin and stdout piped and stderr kept to its last 4 KB.
//!   A line over 1 MiB from the child ends it with an error.
//! - The environment is `base_environment` with the server's own values on top. The program is looked up on that PATH. On macOS and
//!   Linux the PATH comes once from the login shell, since an app started from the desktop has a short one.

use std::collections::{BTreeMap, HashMap};
use std::ffi::OsString;
use std::io::{BufRead, Read, Write};
use std::path::{Path, PathBuf};
use std::process::ChildStdin;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::{channel, Sender};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

use serde_json::{json, Value};

use super::shell::{spawn_with, Killer, SpawnSpec};
use super::text;

/// `MCPHTTPClient.protocolVersion` of the Mac app.
pub const PROTOCOL_VERSION: &str = "2025-03-26";
pub const INIT_TIMEOUT: Duration = Duration::from_secs(20);
pub const LIST_TIMEOUT: Duration = Duration::from_secs(20);
/// Under the server's 60 seconds for a device call.
pub const CALL_TIMEOUT: Duration = Duration::from_secs(50);
pub const MAX_PAGES: usize = 50;
/// A line of JSON from the child over this ends the child.
pub const MAX_LINE_BYTES: usize = 1 << 20;
/// What is kept of the child's stderr.
pub const STDERR_KEEP: usize = 4 * 1024;
/// Tools one server may list, as a guard on memory.
pub const MAX_TOOLS: usize = 1000;
/// A description is cut to this many characters.
pub const MAX_DESCRIPTION_CHARS: usize = 1000;
/// A tool whose input schema is larger than this (as JSON) is left out.
pub const MAX_SCHEMA_BYTES: usize = 64 * 1024;
/// The grace between SIGTERM and SIGKILL when a server is stopped.
pub const STOP_GRACE: Duration = Duration::from_millis(800);

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum McpError {
    /// The program could not be found or started.
    Start(String),
    /// The child ended: the reason and the end of its stderr, cleaned.
    Exited(String),
    /// No answer within the time.
    Timeout(String),
    /// The child said something that is not MCP.
    Protocol(String),
    /// The child answered a request with an error.
    Rpc(String),
}

impl std::fmt::Display for McpError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Start(m)
            | Self::Exited(m)
            | Self::Timeout(m)
            | Self::Protocol(m)
            | Self::Rpc(m) => f.write_str(m),
        }
    }
}

/// A tool a server lists, with the text and schema cut as the group needs them.
#[derive(Debug, Clone, PartialEq)]
pub struct McpTool {
    pub name: String,
    pub description: String,
    pub input_schema: Value,
}

/// The answer to `tools/call`.
#[derive(Debug, Clone, PartialEq)]
pub struct CallOutput {
    pub content: Vec<Value>,
    pub is_error: bool,
}

/// What to run.
#[derive(Clone)]
pub struct Launch {
    pub command: String,
    pub arguments: Vec<String>,
    /// The server's own values. They go over `base_environment`.
    pub environment: BTreeMap<String, String>,
}

impl std::fmt::Debug for Launch {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Launch")
            .field("command", &self.command)
            .field("arguments", &self.arguments)
            .field("environment", &self.environment.keys().collect::<Vec<_>>())
            .finish()
    }
}

// MARK: Environment and program lookup

const FALLBACK_PATH: &str = "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin";
const WINDOWS_VARIABLES: [&str; 11] = [
    "SystemRoot",
    "windir",
    "SystemDrive",
    "ComSpec",
    "PATHEXT",
    "TEMP",
    "TMP",
    "USERPROFILE",
    "APPDATA",
    "LOCALAPPDATA",
    "USERNAME",
];

/// The environment a command gets besides the server's own values: PATH, HOME, LANG, TMPDIR and USER, and on Windows the system
/// variables. It holds nothing else of this app's or the user's shell. `source` reads a variable of this process.
pub fn base_environment(
    path: &str,
    windows: bool,
    source: &dyn Fn(&str) -> Option<String>,
) -> BTreeMap<String, String> {
    let home = source("HOME")
        .or_else(|| source("USERPROFILE"))
        .unwrap_or_default();
    let mut environment = BTreeMap::new();
    environment.insert(
        "PATH".to_string(),
        if path.is_empty() {
            FALLBACK_PATH.to_string()
        } else {
            path.to_string()
        },
    );
    environment.insert("HOME".to_string(), home);
    environment.insert("LANG".to_string(), "en_US.UTF-8".to_string());
    environment.insert(
        "TMPDIR".to_string(),
        std::env::temp_dir().to_string_lossy().to_string(),
    );
    if let Some(user) = source("USER") {
        environment.insert("USER".to_string(), user);
    }
    if windows {
        for name in WINDOWS_VARIABLES {
            if let Some(value) = source(name) {
                environment.insert(name.to_string(), value);
            }
        }
    }
    environment
}

/// The user's values over `base`. On Windows names match without regard to case, so `path` replaces `PATH` and no variable appears
/// twice.
pub fn merged(
    base: &BTreeMap<String, String>,
    user: &BTreeMap<String, String>,
    windows: bool,
) -> Vec<(String, String)> {
    let mut result = base.clone();
    for (name, value) in user {
        if windows {
            let same: Vec<String> = result
                .keys()
                .filter(|k| k.eq_ignore_ascii_case(name))
                .cloned()
                .collect();
            for key in same {
                result.remove(&key);
            }
        }
        result.insert(name.clone(), value.clone());
    }
    result.into_iter().collect()
}

fn variable<'a>(environment: &'a [(String, String)], name: &str, windows: bool) -> Option<&'a str> {
    environment
        .iter()
        .find(|(k, _)| {
            if windows {
                k.eq_ignore_ascii_case(name)
            } else {
                k == name
            }
        })
        .map(|(_, v)| v.as_str())
}

/// Finds `program` the way a shell would. A name with a path separator is taken as it is. Otherwise each folder of `path` is tried.
/// On Windows a name without one of the `PATHEXT` extensions is also tried with each (`npx` finds `npx.cmd`).
pub fn find_program(
    program: &str,
    path: &str,
    pathext: &str,
    windows: bool,
    is_program: &dyn Fn(&Path) -> bool,
) -> Option<PathBuf> {
    if program.is_empty() {
        return None;
    }
    let separators: &[char] = if windows { &['/', '\\'] } else { &['/'] };
    let candidates = |base: PathBuf| -> Vec<PathBuf> {
        let mut found = Vec::new();
        if windows {
            let has_extension = pathext.split(';').filter(|e| !e.is_empty()).any(|e| {
                program
                    .to_ascii_lowercase()
                    .ends_with(&e.to_ascii_lowercase())
            });
            if has_extension {
                found.push(base.clone());
            } else {
                for extension in pathext.split(';').filter(|e| !e.is_empty()) {
                    let mut name: OsString = base.clone().into_os_string();
                    name.push(extension);
                    found.push(PathBuf::from(name));
                }
                found.push(base.clone());
            }
        } else {
            found.push(base);
        }
        found
    };
    if program.contains(separators) {
        return candidates(PathBuf::from(program))
            .into_iter()
            .find(|p| is_program(p));
    }
    let separator = if windows { ';' } else { ':' };
    path.split(separator)
        .filter(|folder| !folder.is_empty())
        .find_map(|folder| {
            candidates(Path::new(folder).join(program))
                .into_iter()
                .find(|p| is_program(p))
        })
}

fn is_program_file(path: &Path) -> bool {
    let Ok(metadata) = std::fs::metadata(path) else {
        return false;
    };
    if !metadata.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        metadata.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        true
    }
}

/// PATH of the user's login shell, read once. Windows and a shell that does not answer give an empty string.
pub fn login_shell_path() -> &'static str {
    static PATH: OnceLock<String> = OnceLock::new();
    PATH.get_or_init(|| {
        #[cfg(unix)]
        {
            read_login_path().unwrap_or_default()
        }
        #[cfg(not(unix))]
        {
            std::env::var("PATH").unwrap_or_default()
        }
    })
}

#[cfg(unix)]
fn read_login_path() -> Option<String> {
    use std::process::{Command, Stdio};
    let shell = std::env::var("SHELL")
        .ok()
        .filter(|s| !s.is_empty() && Path::new(s).is_file())
        .unwrap_or_else(|| "/bin/sh".to_string());
    let mut child = Command::new(shell)
        .args(["-lc", "printf %s \"$PATH\""])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    let mut stdout = child.stdout.take()?;
    let (tx, rx) = channel();
    thread::spawn(move || {
        let mut out = String::new();
        let _ = stdout.by_ref().take(64 * 1024).read_to_string(&mut out);
        let _ = tx.send(out);
    });
    match rx.recv_timeout(Duration::from_secs(5)) {
        Ok(out) => {
            let _ = child.wait();
            let path = out.lines().last().unwrap_or("").trim().to_string();
            (!path.is_empty()).then_some(path)
        }
        Err(_) => {
            let _ = child.kill();
            let _ = child.wait();
            None
        }
    }
}

// MARK: The client

struct Shared {
    stdin: Mutex<Option<ChildStdin>>,
    pending: Mutex<HashMap<u64, Sender<Result<Value, McpError>>>>,
    next_id: AtomicU64,
    stderr_tail: Mutex<Vec<u8>>,
    /// The server's environment values, which are replaced by `***` wherever its stderr is shown.
    secrets: Vec<String>,
    /// Why the child is gone. Set once.
    exit: Mutex<Option<String>>,
    list_changed: AtomicBool,
    /// Set by `stop`, so the end of the child is not reported as a crash.
    stopped: AtomicBool,
}

impl Shared {
    fn stderr_text(&self) -> String {
        let tail = self
            .stderr_tail
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        let bytes: Vec<u8> = tail.into_iter().filter(|b| *b != 0).collect();
        let mut shown = String::from_utf8_lossy(&bytes).trim().to_string();
        for secret in &self.secrets {
            shown = shown.replace(secret.as_str(), "***");
        }
        text::clean_lines_to(&shown, STDERR_KEEP)
    }

    /// Records why the child ended and fails every request that waits for it.
    fn finish(&self, reason: String) {
        {
            let mut exit = self.exit.lock().unwrap_or_else(|e| e.into_inner());
            if exit.is_some() {
                return;
            }
            *exit = Some(reason.clone());
        }
        // Whatever the child printed last is read by the stderr thread; give it a moment so the error carries it.
        thread::sleep(Duration::from_millis(50));
        let stderr = self.stderr_text();
        let message = if stderr.is_empty() {
            reason
        } else {
            format!("{reason}. Its last output on stderr:\n{stderr}")
        };
        let pending: Vec<_> = self
            .pending
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .drain()
            .collect();
        for (_, tx) in pending {
            let _ = tx.send(Err(McpError::Exited(message.clone())));
        }
    }

    fn write_line(&self, value: &Value) -> Result<(), McpError> {
        let mut line = value.to_string();
        line.push('\n');
        let mut stdin = self.stdin.lock().unwrap_or_else(|e| e.into_inner());
        let Some(pipe) = stdin.as_mut() else {
            return Err(McpError::Exited(self.exit_message()));
        };
        pipe.write_all(line.as_bytes())
            .and_then(|()| pipe.flush())
            .map_err(|_| McpError::Exited(self.exit_message()))
    }

    fn exit_message(&self) -> String {
        let reason = self
            .exit
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
            .unwrap_or_else(|| "its input is closed".into());
        let stderr = self.stderr_text();
        if stderr.is_empty() {
            reason
        } else {
            format!("{reason}. Its last output on stderr:\n{stderr}")
        }
    }
}

/// A running MCP server.
pub struct McpClient {
    shared: Arc<Shared>,
    killer: Killer,
}

impl McpClient {
    /// Starts the command and runs `initialize`. Takes up to `INIT_TIMEOUT`, so a caller that must not wait runs it on its own thread.
    pub fn start(launch: &Launch) -> Result<Arc<McpClient>, McpError> {
        Self::start_with(launch, INIT_TIMEOUT)
    }

    pub fn start_with(launch: &Launch, init_timeout: Duration) -> Result<Arc<McpClient>, McpError> {
        Self::start_registered(launch, init_timeout, &mut |_| {})
    }

    /// Like `start_with`, and calls `registered` with the client as soon as its child runs, before `initialize`. A caller that must be
    /// able to stop a start in progress keeps the client there.
    pub fn start_registered(
        launch: &Launch,
        init_timeout: Duration,
        registered: &mut dyn FnMut(&Arc<McpClient>),
    ) -> Result<Arc<McpClient>, McpError> {
        let windows = cfg!(windows);
        let source = |name: &str| std::env::var(name).ok();
        let environment = merged(
            &base_environment(login_shell_path(), windows, &source),
            &launch.environment,
            windows,
        );
        let path = variable(&environment, "PATH", windows).unwrap_or("");
        let pathext = variable(&environment, "PATHEXT", windows).unwrap_or(".COM;.EXE;.BAT;.CMD");
        // A relative path would resolve against this app's folder here but against the home folder in the child.
        if launch.command.contains(['/', '\\']) && !Path::new(&launch.command).is_absolute() {
            return Err(McpError::Start(format!(
                "the command \"{}\" is a relative path. Use a program name or a full path.",
                text::clean_to(&launch.command, 100)
            )));
        }
        let Some(program) = find_program(&launch.command, path, pathext, windows, &is_program_file)
        else {
            return Err(McpError::Start(format!(
                "the command \"{}\" was not found on PATH",
                text::clean_to(&launch.command, 100)
            )));
        };
        let home = variable(
            &environment,
            if windows { "USERPROFILE" } else { "HOME" },
            windows,
        )
        .filter(|h| Path::new(h).is_dir())
        .unwrap_or(".")
        .to_string();
        let args: Vec<OsString> = launch.arguments.iter().map(OsString::from).collect();
        let spawned = spawn_with(&SpawnSpec {
            program: program.as_os_str(),
            args: &args,
            cwd: &home,
            env: &environment,
            env_only: true,
            stdin_piped: true,
        })
        .map_err(|e| {
            McpError::Start(format!(
                "could not start \"{}\": {}",
                text::clean_to(&launch.command, 100),
                text::clean_to(&e.to_string(), 200)
            ))
        })?;
        let mut child = spawned.child;
        let shared = Arc::new(Shared {
            stdin: Mutex::new(child.stdin.take()),
            pending: Mutex::new(HashMap::new()),
            next_id: AtomicU64::new(1),
            stderr_tail: Mutex::new(Vec::new()),
            secrets: {
                // Short values would hide ordinary words, so only values of four characters or more.
                let mut values: Vec<String> = launch
                    .environment
                    .values()
                    .filter(|v| v.chars().count() >= 4)
                    .cloned()
                    .collect();
                values.sort_by_key(|v| std::cmp::Reverse(v.len()));
                values
            },
            exit: Mutex::new(None),
            list_changed: AtomicBool::new(false),
            stopped: AtomicBool::new(false),
        });
        let client = Arc::new(McpClient {
            shared: shared.clone(),
            killer: spawned.killer,
        });
        if let Some(mut stderr) = child.stderr.take() {
            let shared = shared.clone();
            thread::spawn(move || {
                let mut buffer = [0u8; 4096];
                while let Ok(n) = stderr.read(&mut buffer) {
                    if n == 0 {
                        break;
                    }
                    let mut tail = shared.stderr_tail.lock().unwrap_or_else(|e| e.into_inner());
                    tail.extend_from_slice(&buffer[..n]);
                    let excess = tail.len().saturating_sub(STDERR_KEEP);
                    tail.drain(..excess);
                }
            });
        }
        if let Some(stdout) = child.stdout.take() {
            let (shared, client_for_kill) = (shared.clone(), Arc::downgrade(&client));
            thread::spawn(move || read_loop(stdout, &shared, &client_for_kill));
        }
        {
            // Reaps the child and reports how it ended.
            let shared = shared.clone();
            thread::spawn(move || {
                let reason = match child.wait() {
                    Ok(status) => match status.code() {
                        Some(code) => format!("exited with code {code}"),
                        None => "was ended by a signal".to_string(),
                    },
                    Err(e) => format!("could not be waited for: {e}"),
                };
                shared.finish(reason);
            });
        }
        registered(&client);
        let started = client.initialize(init_timeout);
        match started {
            Ok(()) => Ok(client),
            Err(e) => {
                client.stop();
                Err(e)
            }
        }
    }

    fn initialize(&self, timeout: Duration) -> Result<(), McpError> {
        let result = self.request(
            "initialize",
            json!({"protocolVersion": PROTOCOL_VERSION, "capabilities": {}, "clientInfo": {"name": "IronPet", "version": env!("CARGO_PKG_VERSION")}}),
            timeout,
        )?;
        if !result.is_object() {
            return Err(McpError::Protocol(
                "answered initialize with something that is not MCP".into(),
            ));
        }
        self.shared
            .write_line(&json!({"jsonrpc": "2.0", "method": "notifications/initialized"}))
    }

    /// Sends a request and waits for its answer.
    fn request(&self, method: &str, params: Value, timeout: Duration) -> Result<Value, McpError> {
        let id = self.shared.next_id.fetch_add(1, Ordering::SeqCst);
        let (tx, rx) = channel();
        self.shared
            .pending
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(id, tx);
        if self
            .shared
            .exit
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_some()
        {
            self.shared
                .pending
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&id);
            return Err(McpError::Exited(self.shared.exit_message()));
        }
        if let Err(e) = self
            .shared
            .write_line(&json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}))
        {
            self.shared
                .pending
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&id);
            return Err(e);
        }
        match rx.recv_timeout(timeout) {
            Ok(answer) => answer,
            Err(_) => {
                self.shared
                    .pending
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .remove(&id);
                Err(McpError::Timeout(format!(
                    "did not answer {method} within {} seconds",
                    timeout.as_secs()
                )))
            }
        }
    }

    /// Every tool of the server, following `nextCursor` for up to 50 pages. A tool whose schema is over 64 KiB is left out, and a
    /// description is cut to 1,000 characters.
    pub fn list_tools(&self) -> Result<Vec<McpTool>, McpError> {
        let mut tools = Vec::new();
        let mut cursor: Option<String> = None;
        for _ in 0..MAX_PAGES {
            let params = match &cursor {
                Some(c) => json!({"cursor": c}),
                None => json!({}),
            };
            let result = self.request("tools/list", params, LIST_TIMEOUT)?;
            let Some(page) = result.get("tools").and_then(Value::as_array) else {
                return Err(McpError::Protocol(
                    "answered tools/list without a tools list".into(),
                ));
            };
            for tool in page {
                if let Some(tool) = parse_tool(tool) {
                    if tools.len() < MAX_TOOLS {
                        tools.push(tool);
                    }
                }
            }
            match result
                .get("nextCursor")
                .and_then(Value::as_str)
                .filter(|c| !c.is_empty())
            {
                Some(next) if cursor.as_deref() != Some(next) => cursor = Some(next.to_string()),
                _ => break,
            }
        }
        Ok(tools)
    }

    /// Calls a tool by the server's own name, with the arguments as they came.
    pub fn call(
        &self,
        name: &str,
        arguments: Value,
        timeout: Duration,
    ) -> Result<CallOutput, McpError> {
        let result = self.request(
            "tools/call",
            json!({"name": name, "arguments": arguments}),
            timeout,
        )?;
        let content = result
            .get("content")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        let is_error = result
            .get("isError")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        Ok(CallOutput { content, is_error })
    }

    /// True while the child runs.
    pub fn is_alive(&self) -> bool {
        self.shared
            .exit
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_none()
    }

    /// Why the child is gone, with the end of its stderr. None while it runs.
    pub fn exit_reason(&self) -> Option<String> {
        self.shared
            .exit
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()?;
        Some(self.shared.exit_message())
    }

    /// The end of the child's stderr, cleaned.
    pub fn stderr(&self) -> String {
        self.shared.stderr_text()
    }

    /// True once after the child sent `notifications/tools/list_changed`.
    pub fn take_list_changed(&self) -> bool {
        self.shared.list_changed.swap(false, Ordering::SeqCst)
    }

    /// Stops the child and everything it started: closes its stdin, signals the group, and kills what is left after a short grace.
    /// Returns when the group is gone (macOS and Linux) or at once (Windows ends the Job Object).
    pub fn stop(&self) {
        self.shared.stopped.store(true, Ordering::SeqCst);
        // Signal first. A writer blocked on a child that does not read holds the stdin lock, and the signal ends that write.
        self.killer.terminate(STOP_GRACE);
        self.shared
            .stdin
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take();
        let deadline = Instant::now() + STOP_GRACE + Duration::from_millis(400);
        while self.killer.alive() && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(10));
        }
        self.killer.kill_now();
        // The killed leader is reaped by its waiter thread, which takes a moment.
        let reaped = Instant::now() + Duration::from_secs(1);
        while self.killer.alive() && Instant::now() < reaped {
            thread::sleep(Duration::from_millis(5));
        }
        let waiting: Vec<_> = self
            .shared
            .pending
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .drain()
            .collect();
        for (_, tx) in waiting {
            let _ = tx.send(Err(McpError::Exited("was stopped".into())));
        }
    }

    #[cfg(all(test, unix))]
    pub(super) fn group_alive(&self) -> bool {
        self.killer.alive()
    }
}

impl Drop for McpClient {
    fn drop(&mut self) {
        // A client nobody holds any more must not leave its child behind.
        if !self.shared.stopped.load(Ordering::SeqCst) {
            self.shared.stopped.store(true, Ordering::SeqCst);
            self.killer.kill_now();
        }
    }
}

fn parse_tool(value: &Value) -> Option<McpTool> {
    let object = value.as_object()?;
    let name = object.get("name")?.as_str()?.to_string();
    if name.is_empty() || name.len() > 256 {
        return None;
    }
    let schema = object
        .get("inputSchema")
        .filter(|s| s.is_object())
        .cloned()
        .unwrap_or_else(|| json!({"type": "object"}));
    if schema.to_string().len() > MAX_SCHEMA_BYTES {
        return None;
    }
    let description = text::clean_to(
        object
            .get("description")
            .and_then(Value::as_str)
            .unwrap_or(""),
        MAX_DESCRIPTION_CHARS,
    );
    Some(McpTool {
        name,
        description,
        input_schema: schema,
    })
}

/// Reads the child's lines until it closes stdout, sends an oversized line or the owner is gone.
fn read_loop(
    stdout: std::process::ChildStdout,
    shared: &Arc<Shared>,
    client: &std::sync::Weak<McpClient>,
) {
    let mut reader = std::io::BufReader::new(stdout);
    let mut line = Vec::new();
    loop {
        line.clear();
        let read = reader
            .by_ref()
            .take(MAX_LINE_BYTES as u64 + 1)
            .read_until(b'\n', &mut line);
        match read {
            Ok(0) | Err(_) => break,
            Ok(_) => {}
        }
        if line.len() > MAX_LINE_BYTES {
            shared.finish("sent a line of more than 1 MiB and was ended".into());
            if let Some(client) = client.upgrade() {
                client.killer.kill_now();
            }
            return;
        }
        let Ok(value) = serde_json::from_slice::<Value>(line.trim_ascii()) else {
            continue;
        };
        handle_message(shared, &value);
    }
    // Stdout closed: the child is ending. The waiter thread records how.
}

fn handle_message(shared: &Shared, value: &Value) {
    let method = value.get("method").and_then(Value::as_str);
    let id = value.get("id");
    match (method, id) {
        (Some(method), Some(id)) if !id.is_null() => {
            // A request from the child: this client offers nothing.
            let _ = method;
            let _ = shared.write_line(&json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32601, "message": "Method not found"}}));
        }
        (Some("notifications/tools/list_changed"), _) => {
            shared.list_changed.store(true, Ordering::SeqCst)
        }
        (Some(_), _) => {}
        (None, Some(id)) => {
            let Some(id) = id.as_u64() else { return };
            let Some(tx) = shared
                .pending
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&id)
            else {
                return;
            };
            let answer = match value.get("error") {
                Some(error) => {
                    let message = error
                        .get("message")
                        .and_then(Value::as_str)
                        .unwrap_or("the server answered with an error");
                    Err(McpError::Rpc(text::clean_to(message, 500)))
                }
                None => Ok(value.get("result").cloned().unwrap_or(Value::Null)),
            };
            let _ = tx.send(answer);
        }
        (None, None) => {}
    }
}

/// Used by the group to check the program exists before starting, for the page's test button.
pub fn program_exists(command: &str, environment: &BTreeMap<String, String>) -> bool {
    let windows = cfg!(windows);
    let source = |name: &str| std::env::var(name).ok();
    let environment = merged(
        &base_environment(login_shell_path(), windows, &source),
        environment,
        windows,
    );
    let path = variable(&environment, "PATH", windows).unwrap_or("");
    let pathext = variable(&environment, "PATHEXT", windows).unwrap_or(".COM;.EXE;.BAT;.CMD");
    find_program(command, path, pathext, windows, &is_program_file).is_some()
}

#[cfg(test)]
pub(super) mod fixture {
    use super::*;

    /// The fixture server: a `python3 -I` script that speaks MCP, steered by environment variables.
    pub fn script() -> String {
        format!(
            "{}/tests/fixtures/mcp_fixture.py",
            env!("CARGO_MANIFEST_DIR")
        )
    }

    pub fn python() -> &'static str {
        if cfg!(windows) {
            "python"
        } else {
            "python3"
        }
    }

    /// A launch of the fixture with `settings` as its environment and this process's PATH.
    pub fn launch(settings: &[(&str, &str)]) -> Launch {
        let mut environment: BTreeMap<String, String> = settings
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect();
        environment.insert("PATH".into(), std::env::var("PATH").unwrap_or_default());
        Launch {
            command: python().into(),
            arguments: vec!["-I".into(), script()],
            environment,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::fixture::launch;
    use super::*;

    fn record_file() -> (tempfile::TempDir, String) {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("record.txt").to_string_lossy().to_string();
        (dir, path)
    }

    #[test]
    fn it_lists_two_pages_through_next_cursor_and_calls_a_tool_with_the_arguments_unchanged() {
        let (_dir, record) = record_file();
        let client = McpClient::start(&launch(&[("FIXTURE_RECORD", &record)])).unwrap();
        let tools = client.list_tools().unwrap();
        let names: Vec<&str> = tools.iter().map(|t| t.name.as_str()).collect();
        assert_eq!(
            names,
            [
                "echo",
                "do.t-ted name",
                "image",
                "fail",
                "grow",
                "flood",
                "x".repeat(50).as_str()
            ],
            "page one, then page two"
        );
        assert!(tools[0].input_schema["properties"]["text"].is_object());
        let out = client
            .call(
                "echo",
                json!({"text": "hi", "n": [1, {"a": null}]}),
                Duration::from_secs(5),
            )
            .unwrap();
        assert!(!out.is_error);
        assert_eq!(out.content[0]["type"], "text");
        let echoed: Value = serde_json::from_str(out.content[0]["text"].as_str().unwrap()).unwrap();
        assert_eq!(echoed, json!({"text": "hi", "n": [1, {"a": null}]}));
        let image = client
            .call("image", json!({}), Duration::from_secs(5))
            .unwrap();
        assert_eq!(image.content[1]["type"], "image");
        let fail = client
            .call("fail", json!({}), Duration::from_secs(5))
            .unwrap();
        assert!(fail.is_error);
        client.stop();
    }

    #[test]
    fn a_request_from_the_child_gets_error_32601() {
        let (_dir, record) = record_file();
        let client = McpClient::start(&launch(&[
            ("FIXTURE_RECORD", &record),
            ("FIXTURE_ASK_ROOTS", "1"),
        ]))
        .unwrap();
        client.list_tools().unwrap();
        let mut seen = String::new();
        for _ in 0..100 {
            seen = std::fs::read_to_string(&record).unwrap_or_default();
            if seen.contains("reply ") {
                break;
            }
            thread::sleep(Duration::from_millis(50));
        }
        let reply = seen
            .lines()
            .find(|l| l.starts_with("reply "))
            .unwrap_or_else(|| panic!("no reply recorded: {seen}"));
        let reply: Value = serde_json::from_str(reply.trim_start_matches("reply ")).unwrap();
        assert_eq!(
            (reply["id"].clone(), reply["error"]["code"].clone()),
            (json!(99), json!(-32601))
        );
        client.stop();
    }

    #[test]
    fn a_list_changed_notification_sets_a_flag_once() {
        let client = McpClient::start(&launch(&[])).unwrap();
        assert!(!client.take_list_changed());
        client
            .call("grow", json!({}), Duration::from_secs(5))
            .unwrap();
        for _ in 0..100 {
            if client.take_list_changed() {
                let names: Vec<String> = client
                    .list_tools()
                    .unwrap()
                    .into_iter()
                    .map(|t| t.name)
                    .collect();
                assert!(names.contains(&"later".to_string()));
                assert!(!client.take_list_changed());
                client.stop();
                return;
            }
            thread::sleep(Duration::from_millis(30));
        }
        panic!("no list_changed seen");
    }

    #[test]
    fn a_missing_program_is_a_start_error_that_names_it() {
        let mut missing = launch(&[]);
        missing.command = "no-such-program-for-ironpet".into();
        let Err(McpError::Start(message)) = McpClient::start(&missing) else {
            panic!("expected a start error")
        };
        assert!(
            message.contains("no-such-program-for-ironpet") && message.contains("PATH"),
            "{message}"
        );
    }

    #[test]
    fn a_child_that_exits_during_initialize_reports_its_stderr() {
        let (_dir, record) = record_file();
        let err = McpClient::start(&launch(&[
            ("FIXTURE_RECORD", &record),
            ("FIXTURE_DIE_AT_START", "1"),
        ]))
        .err()
        .expect("start fails");
        let McpError::Exited(message) = err else {
            panic!("expected exited, got {err:?}")
        };
        assert!(message.contains("fixture: refusing to start"), "{message}");
    }

    #[test]
    fn an_environment_value_in_the_childs_stderr_is_replaced() {
        let (_dir, record) = record_file();
        // The fixture prints "refusing to start", so that word stands in for a secret value.
        let err = McpClient::start(&launch(&[
            ("FIXTURE_RECORD", &record),
            ("FIXTURE_DIE_AT_START", "1"),
            ("API_KEY", "refusing"),
        ]))
        .err()
        .expect("start fails");
        let McpError::Exited(message) = err else {
            panic!("expected exited, got {err:?}")
        };
        assert!(
            message.contains("fixture: *** to start") && !message.contains("refusing"),
            "{message}"
        );
    }

    #[test]
    fn a_relative_path_with_a_separator_is_refused() {
        let mut relative = launch(&[]);
        relative.command = "bin/server".into();
        let Err(McpError::Start(message)) = McpClient::start(&relative) else {
            panic!("expected a start error")
        };
        assert!(message.contains("relative path"), "{message}");
    }

    #[test]
    fn initialize_that_takes_too_long_is_a_timeout_and_the_child_is_gone() {
        let (_dir, record) = record_file();
        let started = Instant::now();
        let err = McpClient::start_with(
            &launch(&[("FIXTURE_RECORD", &record), ("FIXTURE_INIT_DELAY", "30")]),
            Duration::from_millis(400),
        )
        .err()
        .expect("times out");
        assert!(matches!(err, McpError::Timeout(_)), "{err:?}");
        assert!(started.elapsed() < Duration::from_secs(5));
    }

    #[cfg(unix)]
    #[test]
    fn stopping_ends_the_process_group_with_the_children_the_server_started() {
        let (_dir, record) = record_file();
        let client = McpClient::start(&launch(&[
            ("FIXTURE_RECORD", &record),
            ("FIXTURE_SPAWN_CHILD", "1"),
        ]))
        .unwrap();
        let pid = std::fs::read_to_string(&record)
            .unwrap()
            .lines()
            .find_map(|l| l.strip_prefix("child ").map(str::to_string))
            .expect("the child pid");
        let pid: i32 = pid.trim().parse().unwrap();
        assert!(crate::device_tools::pid_alive(pid), "the grandchild runs");
        assert!(client.group_alive());
        client.stop();
        // The group id answers signal 0 while an unreaped zombie of the group is left (a container without an init), so the
        // grandchild's own state is the check.
        let mut gone = false;
        for _ in 0..50 {
            if !crate::device_tools::pid_alive(pid) {
                gone = true;
                break;
            }
            thread::sleep(Duration::from_millis(40));
        }
        assert!(gone, "the grandchild is gone");
    }

    #[test]
    fn a_line_over_1_mib_ends_the_child_with_an_error() {
        let client = McpClient::start(&launch(&[])).unwrap();
        let err = client
            .call("flood", json!({}), Duration::from_secs(10))
            .unwrap_err();
        let McpError::Exited(message) = err else {
            panic!("{err:?}")
        };
        assert!(message.contains("1 MiB"), "{message}");
        assert!(!client.is_alive());
        client.stop();
    }

    #[test]
    fn a_call_after_the_child_exited_fails_at_once_with_the_end_of_its_stderr() {
        let (_dir, record) = record_file();
        let client = McpClient::start(&launch(&[
            ("FIXTURE_RECORD", &record),
            ("FIXTURE_EXIT_AFTER_CALLS", "1"),
        ]))
        .unwrap();
        let first = client.call("echo", json!({}), Duration::from_secs(5));
        assert!(first.is_ok() || matches!(first, Err(McpError::Exited(_))));
        for _ in 0..100 {
            if !client.is_alive() {
                break;
            }
            thread::sleep(Duration::from_millis(30));
        }
        let started = Instant::now();
        let McpError::Exited(message) = client
            .call("echo", json!({}), Duration::from_secs(5))
            .unwrap_err()
        else {
            panic!("expected exited")
        };
        assert!(started.elapsed() < Duration::from_secs(1));
        assert!(
            message.contains("fixture: leaving after 1 calls"),
            "{message}"
        );
    }

    #[test]
    fn a_tool_with_a_long_description_or_a_huge_schema_is_cut_or_left_out() {
        let long = parse_tool(&json!({"name": "a", "description": "d".repeat(5000), "inputSchema": {"type": "object"}})).unwrap();
        assert_eq!(long.description.chars().count(), MAX_DESCRIPTION_CHARS);
        let huge = json!({"name": "b", "inputSchema": {"type": "object", "properties": {"p": {"description": "x".repeat(MAX_SCHEMA_BYTES)}}}});
        assert!(parse_tool(&huge).is_none());
        assert!(parse_tool(&json!({"name": ""})).is_none());
        assert!(parse_tool(&json!({"description": "no name"})).is_none());
        let plain = parse_tool(&json!({"name": "c"})).unwrap();
        assert_eq!(plain.input_schema, json!({"type": "object"}));
    }

    #[test]
    fn the_base_environment_has_only_the_listed_variables_and_the_users_values_go_over_it() {
        let source = |name: &str| match name {
            "HOME" => Some("/home/me".to_string()),
            "USER" => Some("me".to_string()),
            "SECRET_TOKEN" => Some("must not leak".to_string()),
            "SystemRoot" => Some("C:\\Windows".to_string()),
            _ => None,
        };
        let base = base_environment("/a:/b", false, &source);
        assert_eq!(
            base.keys().map(String::as_str).collect::<Vec<_>>(),
            ["HOME", "LANG", "PATH", "TMPDIR", "USER"]
        );
        assert_eq!(base["PATH"], "/a:/b");
        assert!(!base.values().any(|v| v == "must not leak") && !base.contains_key("SystemRoot"));
        assert_eq!(base_environment("", false, &source)["PATH"], FALLBACK_PATH);
        let windows = base_environment("C:\\bin", true, &source);
        assert_eq!(windows["SystemRoot"], "C:\\Windows");
        let user: BTreeMap<String, String> = [
            ("path".to_string(), "D:\\mine".to_string()),
            ("API_KEY".to_string(), "k".to_string()),
        ]
        .into();
        let on_windows = merged(&windows, &user, true);
        assert_eq!(
            on_windows
                .iter()
                .filter(|(k, _)| k.eq_ignore_ascii_case("path"))
                .count(),
            1,
            "no variable twice"
        );
        assert!(on_windows.contains(&("path".to_string(), "D:\\mine".to_string())));
        let elsewhere = merged(
            &base,
            &[("PATH".to_string(), "/mine".to_string())].into(),
            false,
        );
        assert!(
            elsewhere.contains(&("PATH".to_string(), "/mine".to_string()))
                && elsewhere.contains(&("HOME".to_string(), "/home/me".to_string()))
        );
    }

    #[test]
    fn a_program_is_found_on_the_path_with_the_windows_extensions() {
        let exists = |p: &Path| {
            matches!(
                p.to_string_lossy()
                    .replace('\\', "/")
                    .to_lowercase()
                    .as_str(),
                "/usr/bin/node" | "c:/tools/npx.cmd" | "c:/tools/node.exe" | "d:/x/plain"
            )
        };
        let shown =
            |p: Option<PathBuf>| p.map(|p| p.to_string_lossy().replace('\\', "/").to_lowercase());
        assert_eq!(
            find_program("node", "/bin:/usr/bin", "", false, &exists),
            Some(PathBuf::from("/usr/bin/node"))
        );
        assert_eq!(
            find_program("nope", "/bin:/usr/bin", "", false, &exists),
            None
        );
        let pathext = ".COM;.EXE;.BAT;.CMD";
        assert_eq!(
            shown(find_program(
                "npx",
                "C:\\Windows;C:\\tools",
                pathext,
                true,
                &exists
            )),
            Some("c:/tools/npx.cmd".to_string())
        );
        assert_eq!(
            shown(find_program(
                "node.exe",
                "C:\\tools",
                pathext,
                true,
                &exists
            )),
            Some("c:/tools/node.exe".to_string())
        );
        assert_eq!(
            shown(find_program("D:\\x\\plain", "", pathext, true, &exists)),
            Some("d:/x/plain".to_string())
        );
        assert_eq!(find_program("", "/bin", "", false, &exists), None);
    }
}
