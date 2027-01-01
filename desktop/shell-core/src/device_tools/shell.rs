//! The commands of "Commands and files": `shell_run`, `shell_output` and `shell_stop`. A port of the Mac's `RemoteShell` with the
//! same arguments, limits and texts. A run belongs to one pairing, is keyed by the run id the server sent (or one made here), and
//! keeps running after the call that started it returns, so `shell_output` works after the channel dropped and came back.
//!
//! On macOS and Linux a run is `$SHELL -c <command>` (`/bin/sh` without `$SHELL`) in its own process group with stdin on the null
//! device, and a stop signals the group, so the command's children stop with it. On Windows a run is
//! `powershell.exe -NoProfile -NonInteractive -Command <command>` inside a Job Object that kills the whole tree.
//!
//! The registry keeps the last 1 MiB of each stream and forgets a run an hour after it ended. At most 64 runs live at once.
//! Starting a run checks the switch under the registry's lock, together with a generation counter that turning the switch off
//! increments, so a call that passed its check before the switch went off still does not start.

use std::collections::HashMap;
use std::io::Read;
use std::process::{Command, Stdio};
use std::sync::mpsc::{channel, RecvTimeoutError};
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::Duration;

use serde_json::{json, Map, Value};

use super::Failure;

pub const MAX_WAIT: i64 = 10;
pub const DEFAULT_WAIT: i64 = 8;
pub const DEFAULT_TIMEOUT: i64 = 600;
pub const MAX_TIMEOUT: i64 = 86_400;
/// A reply keeps the first `HEAD_BYTES` and the last `TAIL_BYTES` of each stream.
pub const HEAD_BYTES: usize = 4 * 1024;
pub const TAIL_BYTES: usize = 28 * 1024;
/// What a run keeps of each stream in memory.
pub const KEPT_BYTES: usize = 1024 * 1024;
/// What `shell_exec` keeps of each stream: the first 256 KiB.
pub const EXEC_STREAM_BYTES: usize = 256 * 1024;
/// The longest `shell_exec` may run. The server gives up on a call after 60 s.
/// The most the JSON reply of `shell_exec` may hold. The channel limit is 1 MiB.
pub const EXEC_REPLY_BYTES: usize = 900 * 1024;
pub const EXEC_MAX_TIMEOUT: i64 = 55;
pub const EXEC_DEFAULT_TIMEOUT: i64 = 30;
pub const RETENTION: Duration = Duration::from_secs(3600);
/// Seconds between the stop signal and the kill.
pub const DEFAULT_GRACE: Duration = Duration::from_secs(2);
/// Runs that are still going at one time. It guards memory and is not a policy limit.
pub const MAX_LIVE: usize = 64;
/// Runs of all pairings the registry holds, ended ones included. The oldest ended ones go first.
pub const MAX_KEPT: usize = 256;

type Hook = Arc<dyn Fn(&str, Option<i64>) + Send + Sync>;
type Now = Arc<dyn Fn() -> Duration + Send + Sync>;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Exit {
    Code(i32),
    #[cfg_attr(windows, allow(dead_code))]
    Signal(i32),
}

/// One stream of a run: the last `KEPT_BYTES` of it, and how far the agent has read.
#[derive(Default)]
struct Stream {
    data: Vec<u8>,
    /// Bytes dropped from the front, so `data` starts at this offset of the whole stream.
    dropped: usize,
    /// The offset the agent has been shown up to.
    read: usize,
    /// For `shell_exec`: keep only the first this many bytes and count the rest in `overflow`.
    head_limit: Option<usize>,
    overflow: usize,
}

impl Stream {
    fn total(&self) -> usize {
        self.dropped + self.data.len()
    }

    fn append(&mut self, chunk: &[u8]) {
        if let Some(limit) = self.head_limit {
            let room = limit.saturating_sub(self.data.len()).min(chunk.len());
            self.data.extend_from_slice(&chunk[..room]);
            self.overflow += chunk.len() - room;
            return;
        }
        self.data.extend_from_slice(chunk);
        if self.data.len() > KEPT_BYTES {
            let excess = self.data.len() - KEPT_BYTES;
            self.data.drain(..excess);
            self.dropped += excess;
        }
    }

    /// What is new since `read` (or everything kept), and how many bytes before it memory no longer holds.
    fn slice(&self, from_start: bool) -> (Vec<u8>, usize) {
        let from = if from_start { 0 } else { self.read };
        if from < self.dropped {
            (self.data.clone(), self.dropped - from)
        } else {
            (self.data[(from - self.dropped).min(self.data.len())..].to_vec(), 0)
        }
    }
}

#[derive(Default)]
struct RunData {
    out: Stream,
    err: Stream,
    exit: Option<Exit>,
    ended: Option<Duration>,
    timed_out: bool,
    stopped: bool,
}

struct Run {
    id: String,
    started: Duration,
    timeout: i64,
    data: Mutex<RunData>,
    changed: Condvar,
    killer: Killer,
}

impl Run {
    fn lock(&self) -> std::sync::MutexGuard<'_, RunData> {
        self.data.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn running(&self) -> bool {
        self.lock().exit.is_none()
    }
}

// MARK: Killing

/// What stops a run and everything it started.
pub(super) struct Killer {
    #[cfg(unix)]
    pid: i32,
    #[cfg(windows)]
    job: JobHandle,
}

#[cfg(windows)]
struct JobHandle(windows_sys::Win32::Foundation::HANDLE);

// SAFETY: a Job Object handle is a kernel object id, valid on any thread.
#[cfg(windows)]
unsafe impl Send for JobHandle {}
#[cfg(windows)]
unsafe impl Sync for JobHandle {}

#[cfg(windows)]
impl Drop for JobHandle {
    fn drop(&mut self) {
        // The job has `KILL_ON_JOB_CLOSE`, so closing the handle also ends anything the command left behind.
        // SAFETY: the handle came from `CreateJobObjectW` and is closed once.
        unsafe { windows_sys::Win32::Foundation::CloseHandle(self.0) };
    }
}

impl Killer {
    /// Asks the run to end: SIGTERM to its process group, SIGKILL after `grace` when something is left. Windows ends the tree at once.
    pub(super) fn terminate(&self, grace: Duration) {
        #[cfg(unix)]
        {
            let pid = self.pid;
            if pid > 1 {
                // SAFETY: `killpg` takes a process group id and a signal number.
                unsafe { libc::killpg(pid, libc::SIGTERM) };
                thread::spawn(move || {
                    thread::sleep(grace);
                    Killer::kill_group(pid);
                });
            }
        }
        #[cfg(windows)]
        {
            let _ = grace;
            // SAFETY: the job handle is open while the run exists.
            unsafe { windows_sys::Win32::System::JobObjects::TerminateJobObject(self.job.0, 1) };
        }
    }

    #[cfg(unix)]
    fn group_alive(pid: i32) -> bool {
        // ESRCH when the group is gone, so a reused pid is not signalled in practice.
        // SAFETY: signal 0 only checks that the group exists.
        pid > 1 && unsafe { libc::killpg(pid, 0) } == 0
    }

    #[cfg(unix)]
    fn kill_group(pid: i32) {
        if Self::group_alive(pid) {
            // SAFETY: as above.
            unsafe { libc::killpg(pid, libc::SIGKILL) };
        }
    }

    /// True while something of the run still lives.
    pub(super) fn alive(&self) -> bool {
        #[cfg(unix)]
        {
            Self::group_alive(self.pid)
        }
        #[cfg(windows)]
        {
            false
        }
    }

    /// Kills now, for a quit that cannot wait for a timer thread.
    pub(super) fn kill_now(&self) {
        #[cfg(unix)]
        Self::kill_group(self.pid);
        #[cfg(windows)]
        // SAFETY: the job handle is open while the run exists.
        unsafe {
            windows_sys::Win32::System::JobObjects::TerminateJobObject(self.job.0, 1)
        };
    }
}

// MARK: Spawning

pub(super) struct Spawned {
    pub(super) child: std::process::Child,
    pub(super) killer: Killer,
}

/// What to start. Shared by `shell_run` (a shell with the user's environment, stdin on the null device) and the local MCP servers (a
/// program with a built environment and piped stdin).
pub(super) struct SpawnSpec<'a> {
    pub program: &'a std::ffi::OsStr,
    pub args: &'a [std::ffi::OsString],
    pub cwd: &'a str,
    /// Variables set on the child. With `env_only` they are all it gets, otherwise they are added to this process's own.
    pub env: &'a [(String, String)],
    pub env_only: bool,
    /// stdin is a pipe the caller writes to. Otherwise it is the null device.
    pub stdin_piped: bool,
}

fn command_of(spec: &SpawnSpec) -> Command {
    let mut process = Command::new(spec.program);
    process.args(spec.args).current_dir(spec.cwd);
    if spec.env_only {
        process.env_clear();
    }
    for (name, value) in spec.env {
        process.env(name, value);
    }
    process
        .stdin(if spec.stdin_piped {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    process
}

/// Starts the program in its own process group. stdout and stderr are pipes.
#[cfg(unix)]
pub(super) fn spawn_with(spec: &SpawnSpec) -> std::io::Result<Spawned> {
    use std::os::unix::process::CommandExt;
    let mut process = command_of(spec);
    process.process_group(0);
    let child = process.spawn()?;
    let pid = child.id() as i32;
    Ok(Spawned { child, killer: Killer { pid } })
}

/// Starts the program inside a Job Object that ends the whole tree. stdout and stderr are pipes.
#[cfg(windows)]
pub(super) fn spawn_with(spec: &SpawnSpec) -> std::io::Result<Spawned> {
    use std::os::windows::io::AsRawHandle;
    use std::os::windows::process::CommandExt;
    use windows_sys::Win32::System::JobObjects::{
        AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation, SetInformationJobObject,
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
    };
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    // SAFETY: null attributes and name make an unnamed job. The handle is checked and owned by `JobHandle`.
    let job = unsafe { CreateJobObjectW(std::ptr::null(), std::ptr::null()) };
    if job.is_null() {
        return Err(std::io::Error::last_os_error());
    }
    let job = JobHandle(job);
    // SAFETY: an all-zero value is a valid `JOBOBJECT_EXTENDED_LIMIT_INFORMATION`.
    let mut limits: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = unsafe { std::mem::zeroed() };
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    // SAFETY: `limits` is a live value of the size given.
    let set = unsafe {
        SetInformationJobObject(
            job.0,
            JobObjectExtendedLimitInformation,
            (&limits as *const JOBOBJECT_EXTENDED_LIMIT_INFORMATION).cast(),
            std::mem::size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
        )
    };
    if set == 0 {
        return Err(std::io::Error::last_os_error());
    }
    let child = command_of(spec).creation_flags(CREATE_NO_WINDOW).spawn()?;
    // SAFETY: both handles are open.
    if unsafe { AssignProcessToJobObject(job.0, child.as_raw_handle() as _) } == 0 {
        let mut child = child;
        let _ = child.kill();
        return Err(std::io::Error::last_os_error());
    }
    Ok(Spawned { child, killer: Killer { job } })
}

/// `shell_run`'s process: the user's shell (macOS, Linux) or PowerShell (Windows) running `command`.
#[cfg(unix)]
fn spawn_process(command: &str, cwd: &str) -> std::io::Result<Spawned> {
    let shell = std::env::var("SHELL")
        .ok()
        .filter(|s| !s.is_empty() && std::path::Path::new(s).is_file())
        .unwrap_or_else(|| "/bin/sh".to_string());
    let args = [
        std::ffi::OsString::from("-c"),
        std::ffi::OsString::from(command),
    ];
    let term = if std::env::var_os("TERM").is_none() {
        vec![("TERM".to_string(), "dumb".to_string())]
    } else {
        Vec::new()
    };
    spawn_with(&SpawnSpec {
        program: std::ffi::OsStr::new(&shell),
        args: &args,
        cwd,
        env: &term,
        env_only: false,
        stdin_piped: false,
    })
}

#[cfg(windows)]
fn spawn_process(command: &str, cwd: &str) -> std::io::Result<Spawned> {
    let args: Vec<std::ffi::OsString> = ["-NoProfile", "-NonInteractive", "-Command", command]
        .into_iter()
        .map(Into::into)
        .collect();
    spawn_with(&SpawnSpec {
        program: std::ffi::OsStr::new("powershell.exe"),
        args: &args,
        cwd,
        env: &[],
        env_only: false,
        stdin_piped: false,
    })
}

// MARK: The registry

pub struct RunRequest {
    pub key: String,
    pub command: String,
    pub cwd: String,
    pub run_id: Option<String>,
    pub wait: i64,
    pub timeout: i64,
}

/// What `run` checks under the lock before it starts anything.
pub struct Gate<'a> {
    /// The generation the caller read before it checked the switch.
    pub generation: u64,
    /// The switch, read again under the lock.
    pub allowed: &'a dyn Fn() -> bool,
}

struct Inner {
    runs: HashMap<String, HashMap<String, Arc<Run>>>,
    generation: u64,
}

pub struct Registry {
    inner: Mutex<Inner>,
    grace: Duration,
    now: Now,
}

impl Default for Registry {
    fn default() -> Self {
        Self::new()
    }
}

impl Registry {
    pub fn new() -> Self {
        let base = std::time::Instant::now();
        Self::with(DEFAULT_GRACE, Arc::new(move || base.elapsed()))
    }

    pub fn with(grace: Duration, now: Now) -> Self {
        Self { inner: Mutex::new(Inner { runs: HashMap::new(), generation: 0 }), grace, now }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// The counter that turning the switch off increments.
    pub fn generation(&self) -> u64 {
        self.lock().generation
    }

    /// The switch went off: no run that checked the switch before this starts, and every run stops and is forgotten.
    pub fn turn_off(&self) {
        let gone = {
            let mut inner = self.lock();
            inner.generation += 1;
            Self::take_all(&mut inner)
        };
        self.stop_runs(gone);
    }

    /// Stops and forgets every run of one pairing (a new pairing, or an unpair).
    pub fn forget(&self, key: &str) {
        let gone = {
            let mut inner = self.lock();
            inner.generation += 1;
            inner.runs.remove(key).map(|m| m.into_values().collect()).unwrap_or_default()
        };
        self.stop_runs(gone);
    }

    /// Stops every run now and waits up to the grace time for them to go, then kills what is left. For a quit, where no timer thread
    /// would get to run.
    pub fn shutdown(&self) {
        let gone = {
            let mut inner = self.lock();
            inner.generation += 1;
            Self::take_all(&mut inner)
        };
        for run in &gone {
            Self::mark_stopped(run);
            run.killer.terminate(self.grace);
        }
        let deadline = std::time::Instant::now() + self.grace;
        while gone.iter().any(|r| r.killer.alive()) && std::time::Instant::now() < deadline {
            thread::sleep(Duration::from_millis(20));
        }
        for run in &gone {
            run.killer.kill_now();
        }
    }

    fn take_all(inner: &mut Inner) -> Vec<Arc<Run>> {
        std::mem::take(&mut inner.runs).into_values().flat_map(|m| m.into_values()).collect()
    }

    fn mark_stopped(run: &Run) {
        let mut data = run.lock();
        if data.exit.is_none() {
            data.stopped = true;
        }
    }

    fn stop_runs(&self, runs: Vec<Arc<Run>>) {
        for run in runs {
            if run.running() {
                Self::mark_stopped(&run);
                run.killer.terminate(self.grace);
            }
        }
    }

    /// How many runs of the pairing the registry holds, finished ones included.
    pub fn count(&self, key: &str) -> usize {
        self.lock().runs.get(key).map_or(0, HashMap::len)
    }

    /// Drops runs that ended more than `RETENTION` ago, then the oldest ended runs past `MAX_KEPT`. Called with the lock held.
    fn prune(&self, inner: &mut Inner) {
        let now = (self.now)();
        for runs in inner.runs.values_mut() {
            runs.retain(|_, run| run.lock().ended.is_none_or(|ended| now.saturating_sub(ended) <= RETENTION));
        }
        inner.runs.retain(|_, runs| !runs.is_empty());
        let total: usize = inner.runs.values().map(HashMap::len).sum();
        if total > MAX_KEPT {
            let mut ended: Vec<(Duration, String, String)> = inner
                .runs
                .iter()
                .flat_map(|(k, runs)| runs.iter().filter_map(move |(id, r)| r.lock().ended.map(|e| (e, k.clone(), id.clone()))))
                .collect();
            ended.sort();
            for (_, key, id) in ended.into_iter().take(total - MAX_KEPT) {
                if let Some(runs) = inner.runs.get_mut(&key) {
                    runs.remove(&id);
                }
            }
            inner.runs.retain(|_, runs| !runs.is_empty());
        }
    }

    // MARK: Calls

    /// `shell_run`. A known `run_id` of the same pairing starts nothing and answers with that run's state and output from the start.
    /// `started` is called once with the id before the command is spawned, and `ended` once with the code (the negated signal number
    /// for a signal, `None` when the command never started).
    pub fn run(&self, request: &RunRequest, gate: &Gate, started: impl FnOnce(&str), ended: Hook) -> Result<String, Failure> {
        let (run, from_start) = self.start(request, gate, started, ended, None)?;
        self.wait_for(&run, request.wait, false);
        Ok(self.reply(&run, from_start))
    }

    /// `shell_exec`: runs the command to its end or `request.timeout` and answers one JSON object
    /// `{code, signal, stdout, stderr, timedOut, truncated}`. Each stream keeps its first `EXEC_STREAM_BYTES`. The run is forgotten
    /// when it ends, because nothing reads it again.
    pub fn exec(&self, request: &RunRequest, gate: &Gate, started: impl FnOnce(&str), ended: Hook) -> Result<String, Failure> {
        let (run, _) = self.start(request, gate, started, ended, Some(EXEC_STREAM_BYTES))?;
        // The timeout stops the command. The grace and the wait for the pipes come after it, so the wait allows for both.
        self.wait_for(&run, request.timeout + self.grace.as_secs() as i64 + 2, false);
        if run.running() {
            Self::mark_stopped(&run);
            run.killer.terminate(self.grace);
            self.wait_for(&run, self.grace.as_secs() as i64 + 1, false);
        }
        let text = Self::exec_reply(&run);
        if let Some(runs) = self.lock().runs.get_mut(&request.key) {
            runs.remove(&run.id);
        }
        Ok(text)
    }

    fn exec_reply(run: &Run) -> String {
        let data = run.lock();
        let (code, signal) = match data.exit {
            Some(Exit::Code(code)) => (Some(code as i64), None),
            Some(Exit::Signal(signal)) => (None, Some(signal as i64)),
            None => (None, None),
        };
        let timed_out = data.timed_out || data.exit.is_none();
        // JSON escaping can grow a stream several times (a control byte becomes six characters), and the channel drops a
        // message past 1 MiB. Halve both streams until the reply fits.
        let mut limit = EXEC_STREAM_BYTES;
        let mut cut = false;
        loop {
            let out = &data.out.data[..data.out.data.len().min(limit)];
            let err = &data.err.data[..data.err.data.len().min(limit)];
            let text = json!({
                "code": code,
                "signal": signal,
                "stdout": String::from_utf8_lossy(out),
                "stderr": String::from_utf8_lossy(err),
                "timedOut": timed_out,
                "truncated": cut || data.out.overflow > 0 || data.err.overflow > 0,
            })
            .to_string();
            if text.len() <= EXEC_REPLY_BYTES || limit <= 1024 {
                return text;
            }
            limit /= 2;
            cut = true;
        }
    }

    /// Checks the gate, starts the command and registers it. The flag is true when `run_id` named a run that was known already.
    fn start(&self, request: &RunRequest, gate: &Gate, started: impl FnOnce(&str), ended: Hook, head_limit: Option<usize>) -> Result<(Arc<Run>, bool), Failure> {
        let run: Arc<Run>;
        let from_start;
        {
            let mut inner = self.lock();
            if inner.generation != gate.generation || !(gate.allowed)() {
                return Err(Failure("Commands and files was turned off before the command started, so nothing ran.".into()));
            }
            self.prune(&mut inner);
            if let Some(known) = request.run_id.as_ref().and_then(|id| inner.runs.get(&request.key).and_then(|m| m.get(id))) {
                run = known.clone();
                from_start = true;
            } else {
                let id = request.run_id.clone().unwrap_or_else(new_run_id);
                if inner.runs.get(&request.key).is_some_and(|m| m.contains_key(&id)) {
                    return Err(Failure(format!("run_id {id} is in use")));
                }
                let live: usize = inner.runs.values().flat_map(HashMap::values).filter(|r| r.running()).count();
                if live >= MAX_LIVE {
                    return Err(Failure(format!("{MAX_LIVE} commands are running on this computer already. Stop one with shell_stop first.")));
                }
                started(&id);
                let spawned = match spawn_process(&request.command, &request.cwd) {
                    Ok(spawned) => spawned,
                    Err(e) => {
                        ended(&id, None);
                        return Err(Failure(format!("could not start the command: {e}")));
                    }
                };
                run = Arc::new(Run {
                    id: id.clone(),
                    started: (self.now)(),
                    timeout: request.timeout,
                    data: Mutex::new(RunData {
                        out: Stream { head_limit, ..Stream::default() },
                        err: Stream { head_limit, ..Stream::default() },
                        ..RunData::default()
                    }),
                    changed: Condvar::new(),
                    killer: spawned.killer,
                });
                self.watch(&run, spawned.child, ended);
                inner.runs.entry(request.key.clone()).or_default().insert(id, run.clone());
                from_start = false;
            }
        }
        Ok((run, from_start))
    }

    /// `shell_output`: only what is new since the last read, or everything kept with `from_start`.
    pub fn output(&self, arguments: &Map<String, Value>, key: &str) -> Result<String, Failure> {
        let run = self.find(arguments, key)?;
        let wait = seconds(arguments.get("wait_seconds"), DEFAULT_WAIT, 0..=MAX_WAIT);
        let from_start = arguments.get("from_start").and_then(Value::as_bool).unwrap_or(false);
        self.wait_for(&run, wait, !from_start);
        Ok(self.reply(&run, from_start))
    }

    /// `shell_stop`: SIGTERM to the group, SIGKILL after the grace time. Answers with what is new and that it stopped.
    pub fn stop(&self, arguments: &Map<String, Value>, key: &str) -> Result<String, Failure> {
        let run = self.find(arguments, key)?;
        if run.running() {
            Self::mark_stopped(&run);
            run.killer.terminate(self.grace);
            self.wait_for(&run, self.grace.as_secs() as i64 + 1, false);
        }
        Ok(self.reply(&run, false))
    }

    fn find(&self, arguments: &Map<String, Value>, key: &str) -> Result<Arc<Run>, Failure> {
        let id = match arguments.get("id").and_then(Value::as_str) {
            Some(id) if !id.is_empty() => id,
            _ => return Err(Failure("id is required".into())),
        };
        let mut inner = self.lock();
        self.prune(&mut inner);
        inner
            .runs
            .get(key)
            .and_then(|m| m.get(id))
            .cloned()
            .ok_or_else(|| Failure(format!("no command with id {id} is known here. It may have ended more than an hour ago.")))
    }

    // MARK: Watching a run

    /// Starts the threads of a run: one per pipe, and one that waits for the process, enforces the timeout and records the end.
    fn watch(&self, run: &Arc<Run>, mut child: std::process::Child, ended: Hook) {
        let (done_tx, done_rx) = channel::<()>();
        let mut readers = 0;
        let pipes: [(Option<Box<dyn Read + Send>>, bool); 2] = [
            (child.stdout.take().map(|p| Box::new(p) as Box<dyn Read + Send>), true),
            (child.stderr.take().map(|p| Box::new(p) as Box<dyn Read + Send>), false),
        ];
        for (pipe, is_out) in pipes {
            let Some(mut pipe) = pipe else { continue };
            readers += 1;
            let (run, done) = (run.clone(), done_tx.clone());
            thread::spawn(move || {
                let mut buffer = [0u8; 8192];
                loop {
                    match pipe.read(&mut buffer) {
                        Ok(0) | Err(_) => break,
                        Ok(n) => {
                            let mut data = run.lock();
                            if is_out { data.out.append(&buffer[..n]) } else { data.err.append(&buffer[..n]) }
                            drop(data);
                            run.changed.notify_all();
                        }
                    }
                }
                let _ = done.send(());
            });
        }
        drop(done_tx);
        let run = run.clone();
        let now = self.now.clone();
        let grace = self.grace;
        thread::spawn(move || {
            let status = loop {
                match child.try_wait() {
                    Ok(Some(status)) => break Some(status),
                    Ok(None) => {}
                    Err(_) => break None,
                }
                let elapsed = now().saturating_sub(run.started);
                if run.timeout > 0 && elapsed >= Duration::from_secs(run.timeout as u64) {
                    let first = {
                        let mut data = run.lock();
                        !std::mem::replace(&mut data.timed_out, true)
                    };
                    if first {
                        run.killer.terminate(grace);
                    }
                }
                thread::sleep(Duration::from_millis(15));
            };
            // A child that kept the pipes open must not hold the reply: wait a moment for them, then stop what is left.
            for _ in 0..readers {
                if let Err(RecvTimeoutError::Timeout) = done_rx.recv_timeout(Duration::from_secs(1)) {
                    break;
                }
            }
            if run.killer.alive() {
                run.killer.terminate(grace);
            }
            let exit = status.map(exit_of);
            let code = exit.map(|e| match e {
                Exit::Code(c) => c as i64,
                Exit::Signal(s) => -(s as i64),
            });
            // The log row has its exit code before any reply can say the command ended.
            ended(&run.id, code);
            let mut data = run.lock();
            data.exit = Some(exit.unwrap_or(Exit::Code(-1)));
            data.ended = Some(now());
            drop(data);
            run.changed.notify_all();
        });
    }

    /// Waits until the run ends, `seconds` pass or (with `new_output`) something new arrives.
    fn wait_for(&self, run: &Run, seconds: i64, new_output: bool) {
        let deadline = std::time::Instant::now() + Duration::from_secs(seconds.max(0) as u64);
        let mut data = run.lock();
        loop {
            let fresh = new_output && (data.out.total() > data.out.read || data.err.total() > data.err.read);
            if data.exit.is_some() || fresh {
                return;
            }
            let left = deadline.saturating_duration_since(std::time::Instant::now());
            if left.is_zero() {
                return;
            }
            data = run.changed.wait_timeout(data, left).unwrap_or_else(|e| e.into_inner()).0;
        }
    }

    /// The text of a reply. The read marks move to the end of what it shows.
    fn reply(&self, run: &Run, from_start: bool) -> String {
        let mut data = run.lock();
        let (out, out_lost) = data.out.slice(from_start);
        let (err, err_lost) = data.err.slice(from_start);
        data.out.read = data.out.total();
        data.err.read = data.err.total();
        let status = match data.exit {
            Some(Exit::Code(code)) if data.timed_out => format!("Timed out after {} s and was stopped (exit code {code}).", run.timeout),
            Some(Exit::Code(code)) if data.stopped => format!("Stopped (exit code {code})."),
            Some(Exit::Code(code)) => format!("Exit code {code}."),
            Some(Exit::Signal(signal)) if data.timed_out => format!("Timed out after {} s and was stopped (signal {signal}).", run.timeout),
            Some(Exit::Signal(signal)) if data.stopped => format!("Stopped (signal {signal})."),
            Some(Exit::Signal(signal)) => format!("Ended by signal {signal}."),
            None => {
                let seconds = (self.now)().saturating_sub(run.started).as_secs();
                format!("Still running as {id} after {seconds} s. Read more with shell_output, stop it with shell_stop (id {id}).", id = run.id)
            }
        };
        let mut text = status;
        let stdout = cap(&out, out_lost);
        let stderr = cap(&err, err_lost);
        if !stdout.is_empty() {
            text += "\nstdout:\n";
            text += &stdout;
        }
        if !stderr.is_empty() {
            text += "\nstderr:\n";
            text += &stderr;
        }
        if stdout.is_empty() && stderr.is_empty() {
            text += if data.out.total() + data.err.total() == 0 { "\n(no output)" } else { "\n(no new output)" };
        }
        text
    }
}

fn exit_of(status: std::process::ExitStatus) -> Exit {
    #[cfg(unix)]
    {
        use std::os::unix::process::ExitStatusExt;
        if let Some(signal) = status.signal() {
            return Exit::Signal(signal);
        }
    }
    Exit::Code(status.code().unwrap_or(-1))
}

fn new_run_id() -> String {
    let mut bytes = [0u8; 4];
    let _ = getrandom::getrandom(&mut bytes);
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// The first `HEAD_BYTES` and the last `TAIL_BYTES` of a stream, with a marker for what is left out.
pub fn cap(bytes: &[u8], lost: usize) -> String {
    let limit = HEAD_BYTES + TAIL_BYTES;
    if bytes.len() <= limit {
        let text = String::from_utf8_lossy(bytes);
        return if lost > 0 { format!("[{lost} bytes cut]\n{text}") } else { text.into_owned() };
    }
    let cut = lost + bytes.len() - limit;
    let head = String::from_utf8_lossy(&bytes[..HEAD_BYTES]);
    let tail = String::from_utf8_lossy(&bytes[bytes.len() - TAIL_BYTES..]);
    format!("{head}\n[{cut} bytes cut]\n{tail}")
}

/// A whole number of seconds from a JSON number, inside `range`.
pub fn seconds(value: Option<&Value>, default: i64, range: std::ops::RangeInclusive<i64>) -> i64 {
    let raw = value.and_then(|v| v.as_i64().or_else(|| v.as_f64().map(|f| f as i64))).unwrap_or(default);
    raw.clamp(*range.start(), *range.end())
}

/// The folder `cwd` names, or the home folder when it names none.
pub fn resolve_folder(value: Option<&Value>) -> Result<String, Failure> {
    resolve_folder_for(value, super::paths::Flavor::current(), super::paths::home_dir().as_deref())
}

pub fn resolve_folder_for(value: Option<&Value>, flavor: super::paths::Flavor, home: Option<&str>) -> Result<String, Failure> {
    let raw = match value.and_then(Value::as_str) {
        Some(raw) if !raw.is_empty() => raw,
        _ => return home.map(str::to_string).ok_or_else(|| Failure("this computer has no home folder, so cwd must be given".into())),
    };
    let path = super::paths::parse(raw, home, flavor, "cwd").map_err(Failure)?;
    let real = super::paths::resolve(&path);
    if !real.is_dir() {
        return Err(Failure(format!("cwd {} is not a folder on this computer", super::paths::display(&real))));
    }
    // The command starts in the folder as the agent named it, with symlinks resolved. A Windows `\\?\` prefix is dropped, because
    // PowerShell does not take it as a working folder.
    Ok(super::paths::display(&real))
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    fn registry() -> Registry {
        Registry::with(Duration::from_millis(300), Arc::new({
            let base = std::time::Instant::now();
            move || base.elapsed()
        }))
    }

    fn request(key: &str, command: &str, wait: i64) -> RunRequest {
        RunRequest { key: key.into(), command: command.into(), cwd: "/tmp".into(), run_id: None, wait, timeout: 60 }
    }

    fn run(registry: &Registry, request: &RunRequest) -> Result<String, Failure> {
        let gate = Gate { generation: registry.generation(), allowed: &|| true };
        registry.run(request, &gate, |_| {}, Arc::new(|_, _| {}))
    }

    fn args(value: Value) -> Map<String, Value> {
        value.as_object().unwrap().clone()
    }

    fn pid_alive(pid: i32) -> bool {
        // SAFETY: signal 0 only checks that the process exists.
        if unsafe { libc::kill(pid, 0) } != 0 {
            return false;
        }
        // A killed process whose parent never reaps it stays a zombie. In a
        // container without an init, PID 1 does not reap, so the zombie
        // still answers signal 0. A zombie is not running.
        match std::fs::read_to_string(format!("/proc/{pid}/stat")) {
            // The state letter follows the last ")" (the name can hold one).
            Ok(stat) => !stat.rsplit(')').next().is_some_and(|rest| rest.trim_start().starts_with('Z')),
            Err(_) => true,
        }
    }

    #[test]
    fn a_finished_command_answers_with_its_exit_code_stdout_and_stderr() {
        let registry = registry();
        let reply = run(&registry, &request("k", "echo out; echo err >&2; exit 3", 5)).unwrap();
        assert_eq!(reply, "Exit code 3.\nstdout:\nout\n\nstderr:\nerr\n");
        assert_eq!(run(&registry, &request("k", "true", 5)).unwrap(), "Exit code 0.\n(no output)");
    }

    #[test]
    fn a_running_command_keeps_running_and_shell_output_reads_what_is_new() {
        let registry = registry();
        let mut first = request("k", "echo one; sleep 1; echo two", 0);
        first.run_id = Some("job-1".into());
        let reply = run(&registry, &first).unwrap();
        assert!(reply.starts_with("Still running as job-1 after "), "{reply}");
        // New output returns at once, so read until the command has ended.
        let mut seen = String::new();
        for _ in 0..5 {
            let output = registry.output(&args(json!({"id": "job-1", "wait_seconds": 5})), "k").unwrap();
            seen += &output;
            if output.starts_with("Exit code 0.") {
                break;
            }
        }
        assert!(seen.contains("Exit code 0.") && seen.contains("two"), "{seen}");
        // Only what is new: nothing is, now.
        let again = registry.output(&args(json!({"id": "job-1", "wait_seconds": 0})), "k").unwrap();
        assert_eq!(again, "Exit code 0.\n(no new output)");
        let all = registry.output(&args(json!({"id": "job-1", "from_start": true})), "k").unwrap();
        assert!(all.contains("one\ntwo"), "{all}");
    }

    #[test]
    fn a_run_id_that_was_sent_before_starts_nothing() {
        let registry = registry();
        let dir = tempfile::tempdir().unwrap();
        let counter = dir.path().join("count");
        let mut req = request("k", &format!("echo x >> {}; echo done", counter.display()), 5);
        req.run_id = Some("same-id".into());
        let first = run(&registry, &req).unwrap();
        let second = run(&registry, &req).unwrap();
        assert!(first.contains("done") && second.contains("done"));
        assert_eq!(std::fs::read_to_string(&counter).unwrap().lines().count(), 1);
        // Another pairing with the same id is another run.
        let other = RunRequest { key: "k2".into(), ..req };
        run(&registry, &other).unwrap();
        assert_eq!(std::fs::read_to_string(&counter).unwrap().lines().count(), 2);
    }

    #[test]
    fn a_pairing_sees_only_its_own_runs() {
        let registry = registry();
        let mut req = request("k", "echo hi", 5);
        req.run_id = Some("mine".into());
        run(&registry, &req).unwrap();
        let error = registry.output(&args(json!({"id": "mine"})), "someone-else").unwrap_err().0;
        assert!(error.starts_with("no command with id mine is known here"), "{error}");
        assert_eq!(registry.output(&args(json!({})), "k").unwrap_err().0, "id is required");
    }

    #[test]
    fn stop_ends_the_command_and_the_processes_it_started() {
        let registry = registry();
        let dir = tempfile::tempdir().unwrap();
        let pid_file = dir.path().join("child.pid");
        let mut req = request("k", &format!("sleep 60 & echo $! > {}; wait", pid_file.display()), 0);
        req.run_id = Some("tree".into());
        run(&registry, &req).unwrap();
        let child: i32 = loop {
            if let Some(pid) = std::fs::read_to_string(&pid_file).ok().and_then(|t| t.trim().parse().ok()) {
                break pid;
            }
            thread::sleep(Duration::from_millis(10));
        };
        assert!(pid_alive(child));
        let reply = registry.stop(&args(json!({"id": "tree"})), "k").unwrap();
        assert!(reply.starts_with("Stopped ("), "{reply}");
        let deadline = std::time::Instant::now() + Duration::from_secs(3);
        while pid_alive(child) && std::time::Instant::now() < deadline {
            thread::sleep(Duration::from_millis(20));
        }
        assert!(!pid_alive(child), "the child of the shell is still running");
    }

    #[test]
    fn turning_off_and_shutting_down_stop_every_run() {
        for shutdown in [false, true] {
            let registry = registry();
            let dir = tempfile::tempdir().unwrap();
            let pid_file = dir.path().join("pid");
            let mut req = request("k", &format!("sleep 60 & echo $! > {}; wait", pid_file.display()), 0);
            req.run_id = Some("r".into());
            run(&registry, &req).unwrap();
            let child: i32 = loop {
                if let Some(pid) = std::fs::read_to_string(&pid_file).ok().and_then(|t| t.trim().parse().ok()) {
                    break pid;
                }
                thread::sleep(Duration::from_millis(10));
            };
            if shutdown { registry.shutdown() } else { registry.turn_off() }
            let deadline = std::time::Instant::now() + Duration::from_secs(3);
            while pid_alive(child) && std::time::Instant::now() < deadline {
                thread::sleep(Duration::from_millis(20));
            }
            assert!(!pid_alive(child), "shutdown={shutdown}: the command's child lives");
            assert_eq!(registry.count("k"), 0, "the runs are forgotten");
        }
    }

    #[test]
    fn a_call_that_checked_the_switch_before_it_went_off_does_not_start() {
        let registry = registry();
        let dir = tempfile::tempdir().unwrap();
        let marker = dir.path().join("ran");
        // The call read the generation and saw the switch on ...
        let gate_generation = registry.generation();
        // ... then the switch went off ...
        registry.turn_off();
        // ... and only now does it reach the registry.
        let gate = Gate { generation: gate_generation, allowed: &|| true };
        let error = registry
            .run(&request("k", &format!("touch {}", marker.display()), 5), &gate, |_| {}, Arc::new(|_, _| {}))
            .unwrap_err();
        assert!(error.0.contains("turned off before the command started"), "{}", error.0);
        thread::sleep(Duration::from_millis(200));
        assert!(!marker.exists(), "the command ran");
        // The switch is read again under the lock too.
        let gate = Gate { generation: registry.generation(), allowed: &|| false };
        assert!(registry.run(&request("k", "true", 5), &gate, |_| {}, Arc::new(|_, _| {})).is_err());
    }

    #[test]
    fn a_command_that_runs_too_long_is_stopped_and_says_so() {
        let registry = registry();
        let mut req = request("k", "sleep 30", 10);
        req.timeout = 1;
        let reply = run(&registry, &req).unwrap();
        assert!(reply.starts_with("Timed out after 1 s and was stopped ("), "{reply}");
    }

    #[test]
    fn the_hooks_see_the_start_and_the_end_with_the_code() {
        let registry = registry();
        let seen = Arc::new(Mutex::new(Vec::<String>::new()));
        let (s1, s2) = (seen.clone(), seen.clone());
        let gate = Gate { generation: registry.generation(), allowed: &|| true };
        registry
            .run(
                &request("k", "exit 4", 5),
                &gate,
                move |id| s1.lock().unwrap().push(format!("start {}", id.len())),
                Arc::new(move |_, code| s2.lock().unwrap().push(format!("end {code:?}"))),
            )
            .unwrap();
        assert_eq!(*seen.lock().unwrap(), ["start 8".to_string(), "end Some(4)".to_string()]);
        // A command that cannot start ends with None.
        let seen = Arc::new(Mutex::new(Vec::<String>::new()));
        let s = seen.clone();
        let mut bad = request("k", "true", 1);
        bad.cwd = "/no/such/folder".into();
        assert!(registry.run(&bad, &gate, |_| {}, Arc::new(move |_, code| s.lock().unwrap().push(format!("{code:?}")))).is_err());
        assert_eq!(*seen.lock().unwrap(), ["None".to_string()]);
    }

    #[test]
    fn a_run_is_forgotten_an_hour_after_it_ended() {
        let clock = Arc::new(AtomicU64::new(0));
        let c = clock.clone();
        let registry = Registry::with(Duration::from_millis(300), Arc::new(move || Duration::from_secs(c.load(Ordering::SeqCst))));
        let mut req = request("k", "echo hi", 5);
        req.run_id = Some("old".into());
        run(&registry, &req).unwrap();
        clock.store(3599, Ordering::SeqCst);
        assert!(registry.output(&args(json!({"id": "old", "wait_seconds": 0})), "k").is_ok());
        clock.store(3601, Ordering::SeqCst);
        assert!(registry.output(&args(json!({"id": "old"})), "k").unwrap_err().0.contains("more than an hour ago"));
        assert_eq!(registry.count("k"), 0);
    }

    #[test]
    fn at_most_64_commands_run_at_once() {
        let registry = registry();
        for n in 0..MAX_LIVE {
            let mut req = request("k", "sleep 30", 0);
            req.run_id = Some(format!("r{n}"));
            run(&registry, &req).unwrap();
        }
        let error = run(&registry, &request("k", "true", 0)).unwrap_err().0;
        assert!(error.contains("64 commands are running"), "{error}");
        registry.shutdown();
    }

    #[test]
    fn a_stream_keeps_only_its_last_mebibyte_and_says_how_much_it_dropped() {
        let mut stream = Stream::default();
        stream.append(&vec![b'a'; KEPT_BYTES]);
        stream.append(&[b'b'; 100]);
        assert_eq!(stream.dropped, 100);
        assert_eq!(stream.total(), KEPT_BYTES + 100);
        let (bytes, lost) = stream.slice(true);
        assert_eq!((bytes.len(), lost), (KEPT_BYTES, 100));
        stream.read = KEPT_BYTES + 50;
        let (bytes, lost) = stream.slice(false);
        assert_eq!((bytes.len(), lost), (50, 0));
    }

    #[test]
    fn a_long_reply_keeps_its_head_and_tail_with_a_marker() {
        let bytes: Vec<u8> = (0..100_000u32).map(|n| b'a' + (n % 26) as u8).collect();
        let text = cap(&bytes, 0);
        assert!(text.contains(&format!("\n[{} bytes cut]\n", 100_000 - HEAD_BYTES - TAIL_BYTES)));
        assert!(text.starts_with("abcdefghij") && text.len() < HEAD_BYTES + TAIL_BYTES + 40);
        assert_eq!(cap(b"short", 0), "short");
        assert_eq!(cap(b"short", 7), "[7 bytes cut]\nshort");
    }

    #[test]
    fn the_folder_defaults_to_home_and_must_exist() {
        use super::super::paths::Flavor;
        assert_eq!(resolve_folder_for(None, Flavor::Unix, Some("/home/a")).unwrap(), "/home/a");
        assert!(resolve_folder_for(Some(&json!("relative")), Flavor::Unix, Some("/home/a")).unwrap_err().0.contains("absolute path"));
        assert!(resolve_folder_for(Some(&json!("/no/such/place")), Flavor::Unix, Some("/home/a")).unwrap_err().0.contains("is not a folder"));
        assert!(resolve_folder_for(Some(&json!("/")), Flavor::Unix, None).is_ok());
    }

    use serde_json::json;
}

#[cfg(all(test, windows))]
mod windows_tests {
    use super::*;

    fn run(registry: &Registry, command: &str, wait: i64, id: Option<&str>) -> Result<String, Failure> {
        let request = RunRequest { key: "k".into(), command: command.into(), cwd: std::env::temp_dir().to_string_lossy().into_owned(), run_id: id.map(str::to_string), wait, timeout: 60 };
        let gate = Gate { generation: registry.generation(), allowed: &|| true };
        registry.run(&request, &gate, |_| {}, Arc::new(|_, _| {}))
    }

    #[test]
    fn a_powershell_command_answers_with_its_exit_code_and_output() {
        let registry = Registry::new();
        let reply = run(&registry, "Write-Output hi; exit 3", 10, None).unwrap();
        assert!(reply.starts_with("Exit code 3.") && reply.contains("stdout:\nhi"), "{reply}");
    }

    #[test]
    fn stopping_a_command_ends_it_through_the_job_object() {
        let registry = Registry::new();
        let reply = run(&registry, "Start-Sleep -Seconds 60", 0, Some("sleeper")).unwrap();
        assert!(reply.starts_with("Still running as sleeper"), "{reply}");
        let arguments = serde_json::json!({"id": "sleeper"});
        let stopped = registry.stop(arguments.as_object().unwrap(), "k").unwrap();
        assert!(stopped.starts_with("Stopped ("), "{stopped}");
    }
}
