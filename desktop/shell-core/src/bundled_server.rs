//! The server that comes with the app: where it is, when the app starts it, how it starts, what its exit statuses mean, how the app
//! pairs with it, keeps it running and stops it. No GUI code. The windows that show a refusal live in the app.
//!
//! The process, the clock and the HTTP calls sit behind the `Io` trait, so the decisions are tested with a fake.
//!
//! - Find: `IRONPET_SERVER_EXE`, else `IronPetHost` next to the app. The phone front: `IRONPET_FRONT_EXE`, else `ironpet-front`.
//! - When: there is no pairing file, or the pairing names this computer. A pairing with another computer starts nothing.
//! - Start: detached, so the server keeps running when the app quits. The first start (no pairing file) runs with `--auto-allow` and
//!   the app pairs with the `pairing loopback <link>` line the server prints.

use std::collections::VecDeque;
use std::net::{SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use serde::Deserialize;

use crate::client::{Client, ClientError};
use crate::pairing::Pairing;

/// The release version of this app (`IRONPET_VERSION` at build time, the version every package gets), or "dev" for a local build. A
/// running server with another release version is replaced; "dev" on either side never replaces it.
pub const APP_VERSION: &str = match option_env!("IRONPET_VERSION") {
    Some(v) => v,
    None => DEV_VERSION,
};
/// The build number of this app (`IRONPET_BUILD`), where the package has one (macOS).
pub const APP_BUILD: Option<&str> = option_env!("IRONPET_BUILD");
/// What a build without a release version reports, and what a server without one answers.
pub const DEV_VERSION: &str = "dev";
/// `APP_VERSION` when it is a release version. The update notice on Windows and Linux compares this with the latest release, so it
/// and the server-replace rule read the same value.
pub const RELEASE_VERSION: Option<&str> = release_version(APP_VERSION);

/// The line `ironpet --version` prints, and the one `IronPetHost.version` holds: `<version>`, or `<version>+<build>` with a build.
pub fn version_line() -> String {
    match APP_BUILD {
        Some(build) if !build.is_empty() => format!("{APP_VERSION}+{build}"),
        _ => APP_VERSION.to_string(),
    }
}

/// The version as the tray shows it: "IronPet 0.1.15", or "IronPet dev" for a local build.
pub fn version_label() -> String {
    version_label_of(APP_VERSION)
}

/// What Copy version puts on the clipboard: the label, then ", build N" when the package has a build number.
pub fn copy_version_text() -> String {
    copy_version_text_of(APP_VERSION, APP_BUILD)
}

fn version_label_of(version: &str) -> String {
    format!("IronPet {version}")
}

fn copy_version_text_of(version: &str, build: Option<&str>) -> String {
    match build {
        Some(build) if !build.is_empty() => format!("{}, build {build}", version_label_of(version)),
        _ => version_label_of(version),
    }
}

/// `Some(version)` unless it is "dev" or empty.
pub const fn release_version(version: &'static str) -> Option<&'static str> {
    let (v, d) = (version.as_bytes(), DEV_VERSION.as_bytes());
    let mut same = v.len() == d.len();
    let mut i = 0;
    while same && i < v.len() {
        same = v[i] == d[i];
        i += 1;
    }
    if same || v.is_empty() { None } else { Some(version) }
}
/// The schema of the database the bundled server writes, when the build knows it (`IRONPET_SCHEMA` at build time).
pub const BUNDLED_SCHEMA: Option<&str> = option_env!("IRONPET_SCHEMA");

pub const DEFAULT_PORT: u16 = 47380;
/// How long the app waits for a server it started to print its pairing link, or to listen, while its process lives. A first start
/// opens the database, makes the backup and may migrate, which takes minutes on a large folder.
pub const START_TIMEOUT: Duration = Duration::from_secs(300);
/// How long the app waits for an earlier server of this app to let go of the data folder before it starts a new one.
pub const HOLDER_WAIT: Duration = Duration::from_secs(60);
/// How many times the app starts a server that stops at its start (any status but 3, 4 and 5) before it says so.
pub const START_ATTEMPTS: u32 = 3;
/// A pairing link of an interrupted first start is reused only while that server is younger than this. The server's code lives 300 s
/// from the moment it printed it, which is after the launch.
pub const REUSE_LINK_AGE: Duration = Duration::from_secs(240);
/// The file in the app's config folder that names the server the app started last.
pub const SERVER_FILE: &str = "server.pid";
/// The file in the data folder whose holder runs the data. It holds the holder's pid.
pub const LOCK_FILE: &str = "instance.lock";
/// The program name in the command line of the bundled server.
pub const SERVER_PROGRAM: &str = "IronPetHost";
/// How long the app waits for a replaced server to free its port.
pub const PORT_FREE_TIMEOUT: Duration = Duration::from_secs(15);
/// A server that does not answer for this long is started again.
pub const DOWN_FOR: Duration = Duration::from_secs(3);
/// The most starts of a crashed server in `RESTART_WINDOW`.
pub const MAX_RESTARTS: usize = 5;
pub const RESTART_WINDOW: Duration = Duration::from_secs(300);

pub const NEWER_DATA_TEXT: &str = "This data was written by a newer ironpet. Update IronPet Desktop.";
pub const CLOSE_OLD_APP_TEXT: &str = "Another ironpet is using your data. Close the old IronPet app, then press Try again.";

/// The exit statuses of the server that the app turns into windows.
pub const EXIT_FOLDER_HELD: i32 = 3;
pub const EXIT_BACKUP_FAILED: i32 = 4;
pub const EXIT_NEWER_DATA: i32 = 5;

// MARK: Paths

/// The data folder of the server: `IRONPET_ROOT`, else `%LOCALAPPDATA%\IronPet` on Windows, else `~/.ironpet`.
pub fn data_folder() -> Option<PathBuf> {
    data_folder_with(&|name| std::env::var_os(name).filter(|v| !v.is_empty()))
}

pub fn data_folder_with(var: &dyn Fn(&str) -> Option<std::ffi::OsString>) -> Option<PathBuf> {
    if let Some(root) = var("IRONPET_ROOT") {
        return Some(PathBuf::from(root));
    }
    if cfg!(windows) {
        if let Some(local) = var("LOCALAPPDATA") {
            return Some(PathBuf::from(local).join("IronPet"));
        }
        return var("USERPROFILE").map(|h| PathBuf::from(h).join("AppData").join("Local").join("IronPet"));
    }
    var("HOME").map(|h| PathBuf::from(h).join(".ironpet"))
}

/// The port of the server's API on 127.0.0.1: `IRONPET_PORT`, else the port of a stored pairing with this computer, else 47380.
pub fn api_port(env_port: Option<&str>, pairing_base_url: Option<&str>) -> u16 {
    if let Some(port) = env_port.and_then(|p| p.trim().parse::<u16>().ok()).filter(|p| *p > 0) {
        return port;
    }
    pairing_base_url
        .filter(|b| crate::pairing::base_is_same_computer(b))
        .and_then(|b| url::Url::parse(b).ok())
        .and_then(|u| u.port())
        .unwrap_or(DEFAULT_PORT)
}

/// The two programs that come with the app.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Binaries {
    pub server: Option<PathBuf>,
    pub front: Option<PathBuf>,
}

fn exe_name(base: &str) -> String {
    if cfg!(windows) { format!("{base}.exe") } else { base.to_string() }
}

/// `IronPetHost` and `ironpet-front`: the variable when it is set, else the file next to `current_exe` when it exists. On macOS the
/// app bundle holds both in `Contents/MacOS`, on Linux the package puts them in `/usr/lib/ironpet`.
pub fn locate(var: &dyn Fn(&str) -> Option<std::ffi::OsString>, current_exe: Option<&Path>) -> Binaries {
    let next_to = |name: &str, variable: &str| -> Option<PathBuf> {
        if let Some(path) = var(variable).filter(|v| !v.is_empty()) {
            return Some(PathBuf::from(path));
        }
        let dir = current_exe?.parent()?;
        let mut places = vec![dir.join(exe_name(name))];
        if cfg!(target_os = "linux") {
            places.push(PathBuf::from("/usr/lib/ironpet").join(name));
        }
        places.into_iter().find(|p| p.is_file())
    };
    Binaries { server: next_to("IronPetHost", "IRONPET_SERVER_EXE"), front: next_to("ironpet-front", "IRONPET_FRONT_EXE") }
}

// MARK: What runs now

/// What `GET /v1/server` answers (`version`, `build`, `schema`, `pid`, `phone`).
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct ServerInfo {
    pub version: String,
    #[serde(default)]
    pub build: Option<String>,
    #[serde(default)]
    pub schema: Option<u64>,
    #[serde(default)]
    pub pid: Option<u32>,
    #[serde(default)]
    pub phone: Option<PhoneInfo>,
    /// `remote.machineName`, the name a phone lists under "Pair a computer". Empty or absent means the computer's name.
    #[serde(default, rename = "machineName")]
    pub machine_name: Option<String>,
    /// The server's node id, sent in the local network announcement so a phone can tell which paired Mac it found.
    #[serde(default, rename = "nodeId", alias = "nodeID")]
    pub node_id: Option<String>,
}

/// The address and port the Swift app's phone listener would bind. `enabled` is false when remote access is off.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct PhoneInfo {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub address: Option<String>,
    #[serde(default)]
    pub port: Option<u16>,
}

/// What the app found on the port before it started anything.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Existing {
    /// Nothing listens.
    Nothing,
    /// A server answered `GET /v1/server`.
    Server(ServerInfo),
    /// Something listens and did not say what it is (no token, an older server, another program).
    Unknown,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Plan {
    Start,
    UseRunning,
    ReplaceRunning,
    /// The running server holds data of a newer schema than the bundled server knows. Start nothing.
    NewerData,
}

/// What to do about a server that may already run. `bundled_schema` is the schema the bundled server knows, when known.
///
/// A "dev" version on either side does not decide: the running server is used (the schema rule still applies). Two release versions
/// that differ replace it, and so do two that match but report different builds.
pub fn plan(existing: &Existing, app_version: &str, app_build: Option<&str>, bundled_schema: Option<u64>) -> Plan {
    match existing {
        Existing::Nothing | Existing::Unknown => Plan::Start,
        Existing::Server(info) if same_release(info, app_version, app_build) => match (info.schema, bundled_schema) {
            (Some(running), Some(known)) if running > known => Plan::NewerData,
            _ => Plan::UseRunning,
        },
        Existing::Server(info) => match (info.schema, bundled_schema) {
            (Some(running), Some(known)) if running > known => Plan::NewerData,
            _ => Plan::ReplaceRunning,
        },
    }
}

fn is_dev(version: &str) -> bool {
    version.is_empty() || version == DEV_VERSION
}

fn same_release(info: &ServerInfo, app_version: &str, app_build: Option<&str>) -> bool {
    if is_dev(app_version) || is_dev(&info.version) {
        return true;
    }
    if info.version != app_version {
        return false;
    }
    match (app_build, info.build.as_deref()) {
        (Some(app), Some(server)) if !is_dev(app) && !is_dev(server) => app == server,
        _ => true,
    }
}

// MARK: Exit statuses and the server's log

/// A window the app shows instead of going on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Screen {
    /// Another ironpet holds the data folder (on a Mac, the Swift app).
    CloseOldApp,
    /// The backup before the first open failed, so the server opened nothing.
    BackupFailed { reason: String, folder: PathBuf },
    NewerData,
    /// The server did not start or stopped, and `log` has the reason.
    StartFailed { log: PathBuf, detail: String },
    /// The server stopped at each of `starts` starts. `detail` is the last line it wrote.
    KeepsStopping { log: PathBuf, starts: u32, detail: String },
    /// The macOS take-over: the first open of the Swift app's folder.
    TakeOver,
}

/// The window for the exit status of a server that stopped at its start.
pub fn screen_for_exit(code: i32, err_tail: &str, folder: &Path, log: &Path) -> Screen {
    match code {
        EXIT_FOLDER_HELD => Screen::CloseOldApp,
        EXIT_BACKUP_FAILED => Screen::BackupFailed {
            reason: last_line(err_tail).unwrap_or_else(|| "The server gave no reason.".into()),
            folder: folder.to_path_buf(),
        },
        EXIT_NEWER_DATA => Screen::NewerData,
        other => Screen::StartFailed {
            log: log.to_path_buf(),
            detail: last_line(err_tail).unwrap_or_else(|| format!("The server stopped with status {other}.")),
        },
    }
}

fn last_line(text: &str) -> Option<String> {
    text.lines().rev().map(str::trim).find(|l| !l.is_empty()).map(|l| l.chars().take(300).collect())
}

/// What the app reads in the server's output.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct LogFacts {
    pub link: Option<String>,
    pub backup: Option<String>,
    pub tls_folder: Option<PathBuf>,
    pub listening: bool,
}

pub fn read_log(text: &str) -> LogFacts {
    let mut facts = LogFacts::default();
    for line in text.lines() {
        let line = line.trim();
        if let Some(link) = line.strip_prefix("pairing loopback ") {
            facts.link = link.split_whitespace().next().map(str::to_string);
        } else if let Some(path) = line.strip_prefix("backup ") {
            facts.backup = Some(path.trim().to_string());
        } else if let Some(path) = line.strip_prefix("tls folder ") {
            facts.tls_folder = Some(PathBuf::from(path.trim()));
        } else if line.starts_with("ironpet host listening") {
            facts.listening = true;
        }
    }
    facts
}

/// "A backup of your data is in <path>."
pub fn backup_notice(path: &str) -> String {
    format!("A backup of your data is in {path}.")
}

// MARK: Starting

/// How the server is started.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LaunchSpec {
    pub exe: PathBuf,
    pub args: Vec<String>,
    pub out_log: PathBuf,
    pub err_log: PathBuf,
}

/// `--port N`, and `--auto-allow` only while no pairing file exists, so the window in which any local process may pair is the first
/// start's.
pub fn server_args(port: u16, pairing_file_exists: bool) -> Vec<String> {
    let mut args = vec!["--port".to_string(), port.to_string()];
    if !pairing_file_exists {
        args.push("--auto-allow".into());
    }
    args
}

/// A started process that the app can ask whether it stopped.
pub trait Proc {
    /// `Some(code)` once the process ended. -1 when a signal ended it.
    fn exit_code(&mut self) -> Option<i32>;
    fn pid(&self) -> u32;
}

/// What the start-up needs from the system. A test replaces it.
pub trait Io {
    fn existing(&self, port: u16) -> Existing;
    /// Asks a running server to quit (`POST /v1/server/quit`).
    fn quit_running(&self, port: u16);
    fn port_open(&self, port: u16) -> bool;
    fn launch(&self, spec: &LaunchSpec) -> std::io::Result<Box<dyn Proc>>;
    fn file_len(&self, path: &Path) -> u64;
    fn read_from(&self, path: &Path, offset: u64) -> String;
    fn now(&self) -> Instant;
    fn sleep(&self, how_long: Duration);
    /// Seconds since 1970, for the age of a server that an earlier run of the app started.
    fn unix_now(&self) -> u64;
    fn read_text(&self, path: &Path) -> Option<String>;
    fn write_text(&self, path: &Path, text: &str);
    fn remove_file(&self, path: &Path);
    /// Whether `pid` is a live process of the bundled server.
    fn is_own_server(&self, pid: u32) -> bool;
    /// Asks the process `pid` to stop (SIGTERM, `taskkill` on Windows).
    fn terminate(&self, pid: u32);
}

/// What `server.pid` holds: the server the app launched last.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ServerFile {
    pub pid: u32,
    /// Seconds since 1970 at the launch.
    pub started: u64,
    /// The length of `host.log` at the launch, where this server's output begins.
    pub log_offset: u64,
}

impl ServerFile {
    pub fn render(&self) -> String {
        format!("{}\n{}\n{}\n", self.pid, self.started, self.log_offset)
    }

    pub fn parse(text: &str) -> Option<Self> {
        let mut lines = text.lines().map(str::trim);
        Some(Self { pid: lines.next()?.parse().ok()?, started: lines.next()?.parse().ok()?, log_offset: lines.next()?.parse().ok()? })
    }
}

/// The pid `instance.lock` holds, when it holds one. The Swift app and the bundled server both write theirs.
pub fn lock_holder(text: &str) -> Option<u32> {
    text.split_whitespace().next()?.parse().ok().filter(|pid| *pid > 0)
}

/// What a start settled on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Started {
    /// The server answers. `link` is the loopback pairing link of a first start. `backup` is the path of the backup it made.
    Running { link: Option<String>, backup: Option<String>, tls_folder: Option<PathBuf>, started_here: bool },
    Screen(Screen),
}

/// Everything a start needs to know, with no system calls.
#[derive(Debug, Clone)]
pub struct Plain {
    pub server_exe: PathBuf,
    pub port: u16,
    pub pairing_file_exists: bool,
    /// Where `host.log` and `host.err.log` go.
    pub log_dir: PathBuf,
    pub data_folder: PathBuf,
    /// The app's config folder, where `server.pid` lives.
    pub config_dir: PathBuf,
    /// How many times a server that stops at its start is launched before the "keeps stopping" window. The supervisor passes 1.
    pub attempts: u32,
    pub app_version: String,
    pub app_build: Option<String>,
    pub bundled_schema: Option<u64>,
}

/// Uses a running server, replaces one of another version, or starts one, and waits until it listens (and, on a first start, printed
/// its pairing link).
pub fn start_server(plain: &Plain, io: &dyn Io) -> Started {
    let out_log = plain.log_dir.join("host.log");
    let err_log = plain.log_dir.join("host.err.log");
    match plan(&io.existing(plain.port), &plain.app_version, plain.app_build.as_deref(), plain.bundled_schema) {
        Plan::UseRunning => return Started::Running { link: None, backup: None, tls_folder: None, started_here: false },
        Plan::NewerData => return Started::Screen(Screen::NewerData),
        Plan::ReplaceRunning => {
            io.quit_running(plain.port);
            let deadline = io.now() + PORT_FREE_TIMEOUT;
            while io.port_open(plain.port) {
                if io.now() >= deadline {
                    return Started::Screen(Screen::StartFailed {
                        log: out_log,
                        detail: "The server of another version did not stop.".into(),
                    });
                }
                io.sleep(Duration::from_millis(200));
            }
        }
        Plan::Start => {}
    }
    let pid_file = plain.config_dir.join(SERVER_FILE);
    if let Some(settled) = settle_own_server(plain, io, &pid_file, &out_log) {
        return settled;
    }
    let attempts = plain.attempts.max(1);
    let (mut failures, mut holder_rounds) = (0u32, 0u32);
    loop {
        let from = io.file_len(&out_log);
        let err_from = io.file_len(&err_log);
        let spec = LaunchSpec {
            exe: plain.server_exe.clone(),
            args: server_args(plain.port, plain.pairing_file_exists),
            out_log: out_log.clone(),
            err_log: err_log.clone(),
        };
        let mut process = match io.launch(&spec) {
            Ok(p) => p,
            Err(e) => {
                return Started::Screen(Screen::StartFailed { log: out_log, detail: format!("Cannot start {}: {e}", plain.server_exe.display()) })
            }
        };
        let file = ServerFile { pid: process.pid(), started: io.unix_now(), log_offset: from };
        io.write_text(&pid_file, &file.render());
        match wait_ready(plain, io, &out_log, &err_log, from, err_from, process.as_mut()) {
            Wait::Ready(facts) => {
                return Started::Running { link: facts.link, backup: facts.backup, tls_folder: facts.tls_folder, started_here: true };
            }
            Wait::TimedOut => return Started::Screen(timed_out(out_log)),
            Wait::Exited(code, tail) => {
                io.remove_file(&pid_file);
                match code {
                    EXIT_FOLDER_HELD => {
                        // Another process holds the data. The bundled server of an earlier run lets go soon, the Swift app does not.
                        let holder = lock_holder_of(plain, io).filter(|pid| io.is_own_server(*pid));
                        let Some(holder) = holder else { return Started::Screen(Screen::CloseOldApp) };
                        holder_rounds += 1;
                        if holder_rounds > MAX_HOLDER_ROUNDS || !wait_gone(io, holder, HOLDER_WAIT) {
                            return Started::Screen(Screen::StartFailed {
                                log: out_log,
                                detail: format!("The server that ran before did not let go of your data within {} seconds.", HOLDER_WAIT.as_secs()),
                            });
                        }
                    }
                    EXIT_BACKUP_FAILED | EXIT_NEWER_DATA => return Started::Screen(screen_for_exit(code, &tail, &plain.data_folder, &out_log)),
                    other => {
                        failures += 1;
                        if failures >= attempts {
                            if attempts == 1 {
                                return Started::Screen(screen_for_exit(other, &tail, &plain.data_folder, &out_log));
                            }
                            let detail = last_line(&tail).unwrap_or_else(|| format!("The server stopped with status {other}."));
                            return Started::Screen(Screen::KeepsStopping { log: out_log, starts: failures, detail });
                        }
                    }
                }
            }
        }
    }
}

/// Why "Run IronPet on this computer" in Settings did not switch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LocalSwitchError {
    /// The server did not start. The window for that screen says why.
    Screen(Screen),
    /// The server runs and printed no loopback link to pair with.
    NoLink,
    /// The pairing with the loopback link failed. The text is the reason.
    Pair(String),
    /// This app cannot start a server of its own. The text says why.
    Unavailable(String),
}

impl std::fmt::Display for LocalSwitchError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Screen(screen) => {
                let content = crate::server_screens::ScreenModel::for_screen(screen).content();
                write!(f, "{}. {}", content.title, content.paragraphs.first().cloned().unwrap_or_default())
            }
            Self::NoLink => f.write_str("The server on this computer started but gave no link to pair with."),
            Self::Pair(reason) => write!(f, "The server on this computer did not accept this app. {reason}"),
            Self::Unavailable(reason) => f.write_str(reason),
        }
    }
}

/// "Run IronPet on this computer" while the pairing names another computer. The server starts as on a first start (`plain` has no
/// pairing file, so it prints a fresh link), `pair` turns the printed loopback link into the saved pairing, and the remote pairing
/// stays in place until `pair` has saved the new one. When the start or the pairing fails, `stop` quits the server this call started
/// and the remote pairing is untouched.
pub fn switch_to_local(
    plain: &Plain,
    io: &dyn Io,
    pair: impl FnOnce(&str) -> Result<Pairing, String>,
    stop: impl FnOnce(),
) -> Result<Pairing, LocalSwitchError> {
    match start_server(plain, io) {
        Started::Running { link: Some(link), started_here, .. } => pair(&link).map_err(|reason| {
            if started_here {
                stop();
            }
            LocalSwitchError::Pair(reason)
        }),
        Started::Running { started_here, .. } => {
            if started_here {
                stop();
            }
            Err(LocalSwitchError::NoLink)
        }
        Started::Screen(screen) => Err(LocalSwitchError::Screen(screen)),
    }
}

/// The most times a start waits for an earlier server of this app and launches again.
const MAX_HOLDER_ROUNDS: u32 = 3;

fn timed_out(log: PathBuf) -> Screen {
    Screen::StartFailed {
        log,
        detail: format!("The server did not start within {} minutes.", START_TIMEOUT.as_secs() / 60),
    }
}

fn lock_holder_of(plain: &Plain, io: &dyn Io) -> Option<u32> {
    io.read_text(&plain.data_folder.join(LOCK_FILE)).and_then(|t| lock_holder(&t))
}

/// An earlier server of this app that still runs: the one `server.pid` names, else the one that holds the lock.
fn own_server(plain: &Plain, io: &dyn Io, pid_file: &Path) -> Option<(u32, Option<ServerFile>)> {
    let file = io.read_text(pid_file).and_then(|t| ServerFile::parse(&t));
    if let Some(f) = file.filter(|f| io.is_own_server(f.pid)) {
        return Some((f.pid, Some(f)));
    }
    lock_holder_of(plain, io).filter(|pid| io.is_own_server(*pid)).map(|pid| (pid, None))
}

fn wait_gone(io: &dyn Io, pid: u32, limit: Duration) -> bool {
    let deadline = io.now() + limit;
    while io.is_own_server(pid) {
        if io.now() >= deadline {
            return false;
        }
        io.sleep(Duration::from_millis(200));
    }
    true
}

/// Looks for a server of this app that runs already, before anything is launched, so a second one never opens the data. `Some` is the
/// answer of the start. `None` means nothing is left to wait for and the caller launches.
fn settle_own_server(plain: &Plain, io: &dyn Io, pid_file: &Path, out_log: &Path) -> Option<Started> {
    let (pid, file) = own_server(plain, io, pid_file)?;
    let err_log = plain.log_dir.join("host.err.log");
    if plain.pairing_file_exists {
        // The pairing works with it once it answers.
        let deadline = io.now() + HOLDER_WAIT;
        loop {
            if io.port_open(plain.port) {
                return Some(Started::Running { link: None, backup: None, tls_folder: None, started_here: false });
            }
            if !io.is_own_server(pid) {
                return None;
            }
            if io.now() >= deadline {
                return Some(Started::Screen(Screen::StartFailed {
                    log: out_log.to_path_buf(),
                    detail: format!("The server is running and did not answer within {} seconds.", HOLDER_WAIT.as_secs()),
                }));
            }
            io.sleep(Duration::from_millis(200));
        }
    }
    // No pairing yet: the code of that server is still good only while it is young.
    if let Some(f) = file.filter(|f| io.unix_now().saturating_sub(f.started) < REUSE_LINK_AGE.as_secs()) {
        let mut adopted = Adopted { pid, io };
        match wait_ready(plain, io, out_log, &err_log, f.log_offset, 0, &mut adopted) {
            Wait::Ready(facts) => {
                return Some(Started::Running { link: facts.link, backup: facts.backup, tls_folder: facts.tls_folder, started_here: false });
            }
            Wait::TimedOut => return Some(Started::Screen(timed_out(out_log.to_path_buf()))),
            // It ended while the app waited. Start another.
            Wait::Exited(..) => return None,
        }
    }
    io.terminate(pid);
    if wait_gone(io, pid, HOLDER_WAIT) {
        io.remove_file(pid_file);
        return None;
    }
    Some(Started::Screen(Screen::StartFailed {
        log: out_log.to_path_buf(),
        detail: format!("The server that ran before did not stop within {} seconds.", HOLDER_WAIT.as_secs()),
    }))
}

/// A server an earlier run started, watched like a process this run started.
struct Adopted<'a> {
    pid: u32,
    io: &'a dyn Io,
}

impl Proc for Adopted<'_> {
    fn exit_code(&mut self) -> Option<i32> {
        (!self.io.is_own_server(self.pid)).then_some(-1)
    }

    fn pid(&self) -> u32 {
        self.pid
    }
}

enum Wait {
    Ready(LogFacts),
    /// The process ended with this status. The text is its error output.
    Exited(i32, String),
    TimedOut,
}

/// Waits until the server listens (a first start: until it printed its pairing link), its process ends, or `START_TIMEOUT` passes.
fn wait_ready(plain: &Plain, io: &dyn Io, out_log: &Path, err_log: &Path, from: u64, err_from: u64, process: &mut dyn Proc) -> Wait {
    let deadline = io.now() + START_TIMEOUT;
    loop {
        let facts = read_log(&io.read_from(out_log, from));
        if let Some(code) = process.exit_code() {
            let tail = io.read_from(err_log, err_from);
            let tail = if tail.trim().is_empty() { io.read_from(out_log, from) } else { tail };
            return Wait::Exited(code, tail);
        }
        let ready = if plain.pairing_file_exists { facts.listening || io.port_open(plain.port) } else { facts.link.is_some() };
        if ready {
            return Wait::Ready(facts);
        }
        if io.now() >= deadline {
            return Wait::TimedOut;
        }
        io.sleep(Duration::from_millis(200));
    }
}

// MARK: Keeping it running

/// What the supervisor does about one look at the server.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Tick {
    Idle,
    Restart,
    /// Five starts in five minutes did not help.
    GiveUp,
}

/// Counts the time the server has not answered and the starts already made. Pure: the caller passes the clock.
#[derive(Debug, Default)]
pub struct Supervisor {
    down_since: Option<Instant>,
    starts: VecDeque<Instant>,
    gave_up: bool,
}

impl Supervisor {
    pub fn observe(&mut self, now: Instant, alive: bool) -> Tick {
        if self.gave_up {
            return Tick::Idle;
        }
        if alive {
            self.down_since = None;
            return Tick::Idle;
        }
        let since = *self.down_since.get_or_insert(now);
        if now.duration_since(since) < DOWN_FOR {
            return Tick::Idle;
        }
        while self.starts.front().is_some_and(|t| now.duration_since(*t) > RESTART_WINDOW) {
            self.starts.pop_front();
        }
        if self.starts.len() >= MAX_RESTARTS {
            self.gave_up = true;
            return Tick::GiveUp;
        }
        self.starts.push_back(now);
        self.down_since = None;
        Tick::Restart
    }

    /// A new pairing with this computer starts the count again.
    pub fn reset(&mut self) {
        *self = Self::default();
    }
}

// MARK: The phone front

/// What the phone front is started with.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FrontPlan {
    pub tls_folder: PathBuf,
    pub listen: SocketAddr,
    pub upstream: u16,
    /// The service name of the `_ironpet._tcp` announcement. `None` announces the computer's name.
    pub name: Option<String>,
    /// The TXT key `node` of the announcement.
    pub node_id: Option<String>,
}

/// Where the front listens, or `None` when it should not run.
///
/// With the server's `phone` answer enabled, the front takes the address and port it names, so phones paired with the Swift app
/// find the same address, port and certificate. Otherwise the switch of this app turns it on: on Linux and Windows on all addresses
/// at `front_port`, on macOS on the address found on this computer, never on all addresses.
#[allow(clippy::too_many_arguments)]
pub fn front_plan(
    phone: Option<&PhoneInfo>,
    remote_switch: bool,
    mac: bool,
    detected: Option<std::net::IpAddr>,
    api_port: u16,
    front_port: u16,
    tls_folder: PathBuf,
) -> Option<FrontPlan> {
    let upstream = api_port.checked_add(1)?;
    if let Some(PhoneInfo { enabled: true, address: Some(address), port: Some(port) }) = phone {
        if let Ok(ip) = address.parse::<std::net::IpAddr>() {
            if !ip.is_unspecified() {
                return Some(FrontPlan { tls_folder, listen: SocketAddr::new(ip, *port), upstream, name: None, node_id: None });
            }
        }
    }
    if !remote_switch {
        return None;
    }
    let ip = if mac { detected? } else { std::net::IpAddr::from([0, 0, 0, 0]) };
    Some(FrontPlan { tls_folder, listen: SocketAddr::new(ip, front_port), upstream, name: None, node_id: None })
}

/// The front a usable answer named, as the app remembers it between starts: where it listens and how it announces itself.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RememberedFront {
    pub address: String,
    pub port: u16,
    pub name: Option<String>,
    pub node_id: Option<String>,
}

impl RememberedFront {
    /// The front for this address and port, or `None` when the address is not a concrete one.
    pub fn plan(&self, upstream: u16, tls_folder: PathBuf) -> Option<FrontPlan> {
        let ip = self.address.parse::<std::net::IpAddr>().ok().filter(|ip| !ip.is_unspecified())?;
        Some(FrontPlan { tls_folder, listen: SocketAddr::new(ip, self.port), upstream, name: self.name.clone(), node_id: self.node_id.clone() })
    }
}

/// Why `GET /v1/server` gave the front nothing to follow.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Unusable {
    /// Nothing answered: the connection failed or timed out.
    NoAnswer(String),
    /// The port is open but the answer was an error status. 401 and 403 have their own variants.
    Http(u16),
    Unauthorized,
    Forbidden,
    /// The answer was not the JSON the app expects.
    BadJson,
    /// The answer has no `phone` part (an older server).
    PhoneMissing,
    PhoneDisabled,
    /// The phone part is enabled but names no concrete address or port.
    NoAddress,
    /// The pairing store could not be read, so there was no token to ask with.
    PairingStore(String),
}

impl Unusable {
    pub fn reason(&self) -> String {
        match self {
            Self::NoAnswer(_) => "the server did not answer".into(),
            Self::Http(status) => format!("the server answered HTTP {status}"),
            Self::Unauthorized => "the server answered 401, so it did not accept the token".into(),
            Self::Forbidden => "the server answered 403".into(),
            Self::BadJson => "the server's answer was not the expected JSON".into(),
            Self::PhoneMissing => "the server's answer has no phone part".into(),
            Self::PhoneDisabled => "remote access is off on the server".into(),
            Self::NoAddress => "the server names no usable address or port".into(),
            Self::PairingStore(e) => format!("the pairing store could not be read ({e})"),
        }
    }
}

/// What `GET /v1/server` gave the phone front.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PhoneAnswer {
    /// Enabled, with a concrete address and port.
    Usable(RememberedFront),
    Unusable(Unusable),
}

/// Sorts the result of `GET /v1/server` into a usable answer or the reason it is not one. Pure.
pub fn classify_phone_answer(result: Result<ServerInfo, ClientError>) -> PhoneAnswer {
    let info = match result {
        Ok(info) => info,
        Err(ClientError::Transport(e)) => return PhoneAnswer::Unusable(Unusable::NoAnswer(e)),
        Err(ClientError::Decode(_)) => return PhoneAnswer::Unusable(Unusable::BadJson),
        Err(ClientError::Api { status: 401, .. }) => return PhoneAnswer::Unusable(Unusable::Unauthorized),
        Err(ClientError::Api { status: 403, .. }) => return PhoneAnswer::Unusable(Unusable::Forbidden),
        Err(ClientError::Api { status, .. }) => return PhoneAnswer::Unusable(Unusable::Http(status)),
    };
    let Some(phone) = info.phone else { return PhoneAnswer::Unusable(Unusable::PhoneMissing) };
    if !phone.enabled {
        return PhoneAnswer::Unusable(Unusable::PhoneDisabled);
    }
    let concrete = phone.address.filter(|a| a.parse::<std::net::IpAddr>().is_ok_and(|ip| !ip.is_unspecified()));
    match (concrete, phone.port) {
        (Some(address), Some(port)) => PhoneAnswer::Usable(RememberedFront { address, port, name: info.machine_name, node_id: info.node_id }),
        _ => PhoneAnswer::Unusable(Unusable::NoAddress),
    }
}

/// `GET /v1/server` for the front, with the reason when it is not usable.
pub fn phone_answer(port: u16, token: &str) -> PhoneAnswer {
    classify_phone_answer(Client::new(&base(port), Some(token.to_string())).get::<ServerInfo>("/v1/server"))
}

/// What the app does about the front after one look at the server.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FrontAction {
    /// Leave the running front as it is.
    Keep,
    /// Run the front with these arguments. `FrontFile::ensure` does nothing when they already run.
    Start(FrontPlan, StartFrom),
    Stop,
}

/// Where a started front's arguments came from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StartFrom {
    /// The server's usable answer.
    Answer,
    /// The front the last usable answer named.
    Remembered,
    /// The address found on this computer.
    Detected,
}

/// The rule for the phone front. Pure.
///
/// - Usable answer: follow it, with the switch on or off. The server reports its phone address when the Mac app's remote API was on.
/// - Switch off and an unusable answer: stop.
/// - Unusable answer with a front running: leave it alone, so a worse front never replaces a good one.
/// - Unusable answer, nothing running: the remembered front, else `fallback`, else stop.
pub fn front_decision(
    answer: &PhoneAnswer,
    switch: bool,
    running: bool,
    remembered: Option<&RememberedFront>,
    fallback: Option<FrontPlan>,
    upstream: u16,
    tls_folder: &Path,
) -> FrontAction {
    let tls = || tls_folder.to_path_buf();
    match answer {
        PhoneAnswer::Usable(front) => match front.plan(upstream, tls()) {
            Some(plan) => FrontAction::Start(plan, StartFrom::Answer),
            None => FrontAction::Stop,
        },
        PhoneAnswer::Unusable(_) if !switch => FrontAction::Stop,
        PhoneAnswer::Unusable(_) if running => FrontAction::Keep,
        PhoneAnswer::Unusable(_) => {
            if let Some(plan) = remembered.and_then(|r| r.plan(upstream, tls())) {
                FrontAction::Start(plan, StartFrom::Remembered)
            } else if let Some(plan) = fallback {
                FrontAction::Start(plan, StartFrom::Detected)
            } else {
                FrontAction::Stop
            }
        }
    }
}

/// The address and port after `--listen` in a running front's arguments.
pub fn listen_of_args(args: &str) -> Option<SocketAddr> {
    let mut words = args.split_whitespace();
    words.find(|w| *w == "--listen")?;
    words.next()?.parse().ok()
}

/// How long after one apply the next is due.
pub const RETRY_SOON: Duration = Duration::from_secs(5);
pub const RETRY_LATER: Duration = Duration::from_secs(60);

/// When the app looks at the front again: soon after an unusable answer or a front that does not listen, later after a usable one.
/// Pure: the caller passes the clock.
#[derive(Debug, Default)]
pub struct FrontRetry {
    due: Option<Instant>,
}

impl FrontRetry {
    /// Whether an apply is due. The first call is always due.
    pub fn is_due(&self, now: Instant) -> bool {
        self.due.is_none_or(|due| now >= due)
    }

    /// Records that an apply ran. `settled` is true after a usable answer and a front that listens.
    pub fn applied(&mut self, now: Instant, settled: bool) {
        self.due = Some(now + if settled { RETRY_LATER } else { RETRY_SOON });
    }

    /// After a server restart the next look is due at once.
    pub fn reset(&mut self) {
        self.due = None;
    }
}

/// Keeps the log line of a front outcome from repeating: true only when `line` differs from the last one.
#[derive(Debug, Default)]
pub struct LogDedupe {
    last: Option<String>,
}

impl LogDedupe {
    pub fn is_new(&mut self, line: &str) -> bool {
        if self.last.as_deref() == Some(line) {
            return false;
        }
        self.last = Some(line.to_string());
        true
    }
}

/// `ironpet-front serve --tls <folder> --listen <addr:port> --upstream <port>`
pub fn front_args(plan: &FrontPlan) -> Vec<String> {
    let mut args = vec![
        "serve".into(),
        "--tls".into(),
        plan.tls_folder.display().to_string(),
        "--listen".into(),
        plan.listen.to_string(),
        "--upstream".into(),
        plan.upstream.to_string(),
    ];
    if let Some(name) = plan.name.as_deref().filter(|n| !n.trim().is_empty()) {
        args.extend(["--name".into(), name.to_string()]);
    }
    if let Some(node) = plan.node_id.as_deref().filter(|n| !n.is_empty()) {
        args.extend(["--node-id".into(), node.to_string()]);
    }
    args
}

// MARK: Take-over on macOS

/// Whether the server would open a folder that holds the Swift app's data for the first time: the database is there and the marker
/// the server writes after its backup is not.
pub fn is_first_open_of_existing_folder(data_folder: &Path) -> bool {
    data_folder.join("ironpet.db").exists() && !data_folder.join("server-opened.json").exists()
}

pub const OLD_APP_EXECUTABLE: &str = "/Applications/IronPet.app/Contents/MacOS/IronPet";
pub const OLD_APP_BUNDLE_ID: &str = "dev.ironpet.app";

/// What the take-over screen tells the person.
pub const TAKEOVER_WHAT_HAPPENS: &str = "ironpet Desktop will use the chats, inbox, automations and settings of the IronPet app as they are. It makes a backup of your data first. The old IronPet app must stay closed while this app runs.";
pub const TAKEOVER_KEYS_LINE: &str = "macOS will ask once for your login password so ironpet can use the keys you saved. Click Allow.";
pub const TAKEOVER_LOGIN_ITEM: &str = "Stop the old IronPet app from opening at login";
pub const TAKEOVER_LOGIN_ITEM_DETAIL: &str = "This runs the old app's own uninstall command. It removes the old app's agent hooks and its login item, and nothing else. To go back, open the old IronPet app and turn Open at login on again in its Settings.";

/// "macOS will ask N times" for the keys, from the server's count.
pub fn keys_prompt_text(prompts: u64) -> String {
    match prompts {
        0 => "No saved keys need your password.".into(),
        1 => format!("You will see 1 Keychain prompt. {TAKEOVER_KEYS_LINE}"),
        n => format!("You will see {n} Keychain prompts. {TAKEOVER_KEYS_LINE}"),
    }
}

/// How the old app's `--uninstall` is run. A test replaces it.
pub trait UninstallRunner {
    fn run(&self, exe: &Path) -> Result<Vec<String>, String>;
}

pub struct SystemUninstall;

impl UninstallRunner for SystemUninstall {
    fn run(&self, exe: &Path) -> Result<Vec<String>, String> {
        let output = std::process::Command::new(exe)
            .arg("--uninstall")
            .stdin(std::process::Stdio::null())
            .output()
            .map_err(|e| format!("Cannot run {}: {e}", exe.display()))?;
        let mut lines: Vec<String> = String::from_utf8_lossy(&output.stdout).lines().map(|l| l.trim().to_string()).filter(|l| !l.is_empty()).collect();
        lines.extend(String::from_utf8_lossy(&output.stderr).lines().map(|l| l.trim().to_string()).filter(|l| !l.is_empty()));
        if output.status.success() {
            Ok(lines)
        } else {
            Err(format!("The old app's uninstall stopped with {}. {}", output.status, lines.join(" ")))
        }
    }
}

/// The old app's executable: `explicit` (from Launch Services), else the one in /Applications.
pub fn old_app_executable(applications: &Path, from_launch_services: Option<PathBuf>) -> Option<PathBuf> {
    if applications.is_file() {
        return Some(applications.to_path_buf());
    }
    from_launch_services.filter(|p| p.is_file())
}

/// The path Launch Services gives for the old app's bundle id.
pub fn launch_services_executable() -> Option<PathBuf> {
    if !cfg!(target_os = "macos") {
        return None;
    }
    let out = std::process::Command::new("mdfind").arg(format!("kMDItemCFBundleIdentifier == '{OLD_APP_BUNDLE_ID}'")).output().ok()?;
    let first = String::from_utf8_lossy(&out.stdout).lines().next()?.trim().to_string();
    (!first.is_empty()).then(|| PathBuf::from(first).join("Contents").join("MacOS").join("IronPet"))
}

/// Runs the old app's `--uninstall` once. It does nothing a second time, and nothing when the person said no. The caller calls it only
/// after the backup succeeded and the person confirmed the take-over. `ran` is what `desktop-settings.json` holds.
pub fn stop_old_login_item(wanted: bool, ran: &mut bool, exe: Option<&Path>, runner: &dyn UninstallRunner) -> Result<Vec<String>, String> {
    if !wanted || *ran {
        return Ok(Vec::new());
    }
    let Some(exe) = exe else {
        return Err("The old IronPet app was not found, so there is nothing to stop.".into());
    };
    *ran = true;
    runner.run(exe)
}

/// Where the take-over is. The old app's `--uninstall` runs only in `finish`, and `finish` runs only after the person confirmed and the
/// server started, which means its backup succeeded. A cancel and a failed start end the flow with nothing run.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TakeoverPhase {
    Confirm,
    Starting,
    Started,
    Finished,
    Cancelled,
    Failed,
}

#[derive(Debug, Clone)]
pub struct Takeover {
    pub phase: TakeoverPhase,
    pub stop_login_item: bool,
    pub backup: Option<String>,
}

impl Takeover {
    pub fn new() -> Self {
        Self { phase: TakeoverPhase::Confirm, stop_login_item: true, backup: None }
    }

    /// The person closed the window or declined.
    pub fn cancel(&mut self) {
        if self.phase == TakeoverPhase::Confirm {
            self.phase = TakeoverPhase::Cancelled;
        }
    }

    /// The person pressed Continue with their answer to the login item question.
    pub fn confirm(&mut self, stop_login_item: bool) -> bool {
        if self.phase != TakeoverPhase::Confirm {
            return false;
        }
        self.stop_login_item = stop_login_item;
        self.phase = TakeoverPhase::Starting;
        true
    }

    /// The server's start settled. `Err` (a failed backup, a held folder, newer data) ends the flow.
    pub fn started(&mut self, result: Result<Option<String>, Screen>) -> Result<(), Screen> {
        if self.phase != TakeoverPhase::Starting {
            return Ok(());
        }
        match result {
            Ok(backup) => {
                self.backup = backup;
                self.phase = TakeoverPhase::Started;
                Ok(())
            }
            Err(screen) => {
                self.phase = TakeoverPhase::Failed;
                Err(screen)
            }
        }
    }

    /// The key import, then the old app's `--uninstall` once when the person asked. Returns the lines to show. Outside `Started` it
    /// does nothing at all.
    pub fn finish(&mut self, import: impl FnOnce() -> Vec<String>, exe: Option<&Path>, runner: &dyn UninstallRunner, ran: &mut bool) -> Vec<String> {
        if self.phase != TakeoverPhase::Started {
            return Vec::new();
        }
        self.phase = TakeoverPhase::Finished;
        let mut lines = import();
        match stop_old_login_item(self.stop_login_item, ran, exe, runner) {
            Ok(out) => lines.extend(out),
            Err(e) => lines.push(e),
        }
        lines
    }
}

impl Default for Takeover {
    fn default() -> Self {
        Self::new()
    }
}

#[derive(Debug, Deserialize)]
struct Prompts {
    #[serde(default, alias = "expected_prompts", alias = "count")]
    prompts: u64,
}

/// What `POST /v1/server/import-keys` answers: names only.
#[derive(Debug, Default, Clone, PartialEq, Eq, Deserialize)]
pub struct ImportResult {
    #[serde(default)]
    pub imported: Vec<String>,
    #[serde(default)]
    pub refused: Vec<String>,
    #[serde(default)]
    pub legacy_prompts: u64,
}

/// `GET /v1/server/import-keys`: how many Keychain prompts to expect.
pub fn expected_key_prompts(client: &Client) -> Result<u64, ClientError> {
    client.get::<Prompts>("/v1/server/import-keys").map(|p| p.prompts)
}

/// How long `import_keys` waits. The server answers after the person has answered every Keychain prompt, and the calls of a
/// `Client` give up after 30 s.
pub const IMPORT_KEYS_WAIT: Duration = Duration::from_secs(600);

/// `POST /v1/server/import-keys`: the server reads the old app's Keychain item once. macOS shows its prompt while this waits.
pub fn import_keys(client: &Client) -> Result<ImportResult, ClientError> {
    import_keys_within(client, IMPORT_KEYS_WAIT)
}

fn import_keys_within(client: &Client, wait: Duration) -> Result<ImportResult, ClientError> {
    client.post_waiting::<ImportResult>("/v1/server/import-keys", serde_json::json!({}), wait)
}

// MARK: The system

pub struct SystemIo {
    pub token: Option<String>,
}

fn base(port: u16) -> String {
    format!("http://127.0.0.1:{port}")
}

pub fn port_is_open(port: u16) -> bool {
    TcpStream::connect_timeout(&SocketAddr::from(([127, 0, 0, 1], port)), Duration::from_millis(300)).is_ok()
}

/// `GET /v1/server` with the pairing's token.
pub fn server_info(port: u16, token: Option<&str>) -> Existing {
    match Client::new(&base(port), token.map(str::to_string)).get::<ServerInfo>("/v1/server") {
        Ok(info) => Existing::Server(info),
        Err(ClientError::Transport(_)) => {
            if port_is_open(port) { Existing::Unknown } else { Existing::Nothing }
        }
        Err(_) => Existing::Unknown,
    }
}

pub fn quit_server(port: u16, token: Option<&str>) {
    let _ = Client::new(&base(port), token.map(str::to_string)).post::<serde_json::Value>("/v1/server/quit", serde_json::json!({}));
}

struct Child(std::process::Child);

impl Proc for Child {
    fn exit_code(&mut self) -> Option<i32> {
        self.0.try_wait().ok().flatten().map(|s| s.code().unwrap_or(-1))
    }

    fn pid(&self) -> u32 {
        self.0.id()
    }
}

/// CREATE_NEW_PROCESS_GROUP | CREATE_NO_WINDOW. DETACHED_PROCESS (0x8) is left out: Windows ignores CREATE_NO_WINDOW when both
/// are set, the server then has no console, and every console program it starts (tar.exe, node.exe) opens a visible window.
#[cfg_attr(not(windows), allow(dead_code))]
const WINDOWS_SERVER_FLAGS: u32 = 0x0000_0200 | 0x0800_0000;

/// Starts `spec` detached from this process: its own session on macOS and Linux, its own group with no window on Windows. Output
/// goes to the two log files, appended. A log over 1 MiB starts again empty.
pub fn launch_detached(spec: &LaunchSpec) -> std::io::Result<std::process::Child> {
    use std::process::{Command, Stdio};
    let open = |path: &Path| -> std::io::Result<std::fs::File> {
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir)?;
        }
        if std::fs::metadata(path).is_ok_and(|m| m.len() > 1 << 20) {
            let _ = std::fs::remove_file(path);
        }
        std::fs::OpenOptions::new().create(true).append(true).open(path)
    };
    let out = open(&spec.out_log)?;
    let err = open(&spec.err_log)?;
    let mut command = Command::new(&spec.exe);
    command.args(&spec.args).stdin(Stdio::null()).stdout(out).stderr(err);
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        // SAFETY: `setsid`, `sigemptyset` and `sigprocmask` are async-signal-safe and run in the child between fork and exec.
        unsafe {
            command.pre_exec(|| {
                libc::setsid();
                // The app's threads block signals, and a child inherits the mask through exec. A front that inherited a blocked
                // SIGTERM never sees "Quit and stop the server" and stays until its server has been gone for a minute.
                let mut none: libc::sigset_t = std::mem::zeroed();
                libc::sigemptyset(&mut none);
                libc::sigprocmask(libc::SIG_SETMASK, &none, std::ptr::null_mut());
                Ok(())
            });
        }
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(WINDOWS_SERVER_FLAGS);
    }
    command.spawn()
}

impl Io for SystemIo {
    fn existing(&self, port: u16) -> Existing {
        server_info(port, self.token.as_deref())
    }

    fn quit_running(&self, port: u16) {
        quit_server(port, self.token.as_deref());
    }

    fn port_open(&self, port: u16) -> bool {
        port_is_open(port)
    }

    fn launch(&self, spec: &LaunchSpec) -> std::io::Result<Box<dyn Proc>> {
        launch_detached(spec).map(|c| Box::new(Child(c)) as Box<dyn Proc>)
    }

    fn file_len(&self, path: &Path) -> u64 {
        std::fs::metadata(path).map(|m| m.len()).unwrap_or(0)
    }

    fn read_from(&self, path: &Path, offset: u64) -> String {
        use std::io::{Read, Seek, SeekFrom};
        let Ok(mut file) = std::fs::File::open(path) else { return String::new() };
        // `launch_detached` deletes a log over 1 MiB, so an offset taken before the launch can lie past the new end.
        let offset = if file.metadata().is_ok_and(|m| offset > m.len()) { 0 } else { offset };
        if file.seek(SeekFrom::Start(offset)).is_err() {
            return String::new();
        }
        let mut bytes = Vec::new();
        let _ = file.take(1 << 20).read_to_end(&mut bytes);
        String::from_utf8_lossy(&bytes).into_owned()
    }

    fn now(&self) -> Instant {
        Instant::now()
    }

    fn sleep(&self, how_long: Duration) {
        std::thread::sleep(how_long);
    }

    fn unix_now(&self) -> u64 {
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
    }

    fn read_text(&self, path: &Path) -> Option<String> {
        std::fs::read_to_string(path).ok()
    }

    fn write_text(&self, path: &Path, text: &str) {
        if let Some(dir) = path.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        let _ = std::fs::write(path, text);
    }

    fn remove_file(&self, path: &Path) {
        let _ = std::fs::remove_file(path);
    }

    fn is_own_server(&self, pid: u32) -> bool {
        process_is(pid, SERVER_PROGRAM)
    }

    fn terminate(&self, pid: u32) {
        terminate(pid);
    }
}

// MARK: Processes by pid

/// Whether `pid` is a running process whose command line contains `name`. A process that ended and was not waited for (a zombie) is
/// not running.
pub fn process_is(pid: u32, name: &str) -> bool {
    #[cfg(unix)]
    {
        std::process::Command::new("ps")
            .args(["-p", &pid.to_string(), "-o", "stat=", "-o", "command="])
            .output()
            .map(|o| {
                let text = String::from_utf8_lossy(&o.stdout);
                let line = text.trim_start();
                !line.starts_with('Z') && line.contains(name)
            })
            .unwrap_or(false)
    }
    #[cfg(windows)]
    {
        std::process::Command::new("tasklist")
            .args(["/FI", &format!("PID eq {pid}"), "/NH"])
            .output()
            .map(|o| String::from_utf8_lossy(&o.stdout).to_ascii_lowercase().contains(&name.to_ascii_lowercase()))
            .unwrap_or(false)
    }
}

pub fn terminate(pid: u32) {
    #[cfg(unix)]
    // SAFETY: a signal to a process id has no memory effect here.
    unsafe {
        libc::kill(pid as i32, libc::SIGTERM);
    }
    #[cfg(windows)]
    {
        let _ = std::process::Command::new("taskkill").args(["/PID", &pid.to_string(), "/F"]).output();
    }
}

/// The front's pid file: its pid on the first line and its arguments on the second, so a change of address starts it again.
pub struct FrontFile {
    path: PathBuf,
}

impl FrontFile {
    pub fn new(config_dir: &Path) -> Self {
        Self { path: config_dir.join("front.pid") }
    }

    pub fn read(&self) -> Option<(u32, String)> {
        let text = std::fs::read_to_string(&self.path).ok()?;
        let mut lines = text.lines();
        let pid = lines.next()?.trim().parse().ok()?;
        Some((pid, lines.next().unwrap_or_default().to_string()))
    }

    pub fn write(&self, pid: u32, args: &str) {
        if let Some(dir) = self.path.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        let _ = std::fs::write(&self.path, format!("{pid}\n{args}\n"));
    }

    pub fn clear(&self) {
        let _ = std::fs::remove_file(&self.path);
    }

    /// The running front's pid, when the file names a live `ironpet-front`.
    pub fn running(&self) -> Option<(u32, String)> {
        let (pid, args) = self.read()?;
        process_is(pid, "ironpet-front").then_some((pid, args))
    }

    /// Stops the front the file names, once.
    pub fn stop(&self) {
        if let Some((pid, _)) = self.running() {
            terminate(pid);
        }
        self.clear();
    }

    /// Starts the front for `plan`, or leaves the one that already runs with the same arguments.
    pub fn ensure(&self, exe: &Path, plan: &FrontPlan, log: &Path) -> std::io::Result<()> {
        let args = front_args(plan);
        let key = args.join(" ");
        if let Some((_, running)) = self.running() {
            if running == key {
                return Ok(());
            }
            self.stop();
            std::thread::sleep(Duration::from_millis(300));
        }
        let spec = LaunchSpec { exe: exe.to_path_buf(), args, out_log: log.to_path_buf(), err_log: log.to_path_buf() };
        let child = launch_detached(&spec)?;
        self.write(child.id(), &key);
        // The child is not waited for. It outlives this app.
        std::mem::forget(child);
        Ok(())
    }
}

/// Whether this pairing is one that starts a local server: no pairing, or a pairing with this computer.
pub fn wants_local_server(pairing_base_url: Option<&str>) -> bool {
    pairing_base_url.is_none_or(crate::pairing::base_is_same_computer)
}

/// The address a stored pairing file names, read without opening the token store.
pub fn pairing_base_url(pairing_file: &Path) -> Option<String> {
    let text = std::fs::read_to_string(pairing_file).ok()?;
    let value: serde_json::Value = serde_json::from_str(&text).ok()?;
    value.get("base_url")?.as_str().map(str::to_string)
}

/// Quits the local server with the token of `pairing`, waits until its port is free (at most 5 s) and stops the front.
pub fn quit_and_stop(pairing: Option<&Pairing>, port: u16, front: &FrontFile) {
    quit_server(port, pairing.map(|p| p.token.as_str()));
    front.stop();
    let deadline = Instant::now() + Duration::from_secs(5);
    while port_is_open(port) && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(100));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::{Cell, RefCell};

    /// A server that answers the import after `delay`, as the real one does once the Keychain prompts are answered.
    fn slow_import_server(delay: Duration) -> (String, std::thread::JoinHandle<()>) {
        use std::io::{Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let handle = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            // Read the whole request, body included, so closing the socket does not reset the connection under the client.
            let mut request = Vec::new();
            let mut buf = [0u8; 2048];
            while !request.ends_with(b"{}") {
                match stream.read(&mut buf) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => request.extend_from_slice(&buf[..n]),
                }
            }
            std::thread::sleep(delay);
            let body = r#"{"imported":["ironpet.voice/api-key"],"refused":[],"legacy_prompts":1}"#;
            let reply = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
            let _ = stream.write_all(reply.as_bytes());
        });
        (url, handle)
    }

    #[test]
    fn the_key_import_waits_longer_than_a_normal_call_for_the_keychain_prompts() {
        assert!(IMPORT_KEYS_WAIT > Duration::from_secs(120), "a person needs minutes to answer two Keychain prompts");
        let (url, server) = slow_import_server(Duration::from_millis(600));
        let client = Client::new(&url, Some("t".into()));
        let result = import_keys_within(&client, Duration::from_secs(10)).expect("the answer arrives after the delay");
        assert_eq!(result.imported, vec!["ironpet.voice/api-key".to_string()]);
        server.join().unwrap();
        let (url, server) = slow_import_server(Duration::from_millis(1500));
        let client = Client::new(&url, Some("t".into()));
        assert!(import_keys_within(&client, Duration::from_millis(200)).is_err(), "a shorter wait gives up");
        server.join().unwrap();
    }

    #[test]
    fn the_server_gets_a_hidden_console_not_none() {
        assert_eq!(super::WINDOWS_SERVER_FLAGS & 0x0000_0008, 0, "DETACHED_PROCESS makes Windows ignore CREATE_NO_WINDOW");
        assert_ne!(super::WINDOWS_SERVER_FLAGS & 0x0800_0000, 0);
        assert_ne!(super::WINDOWS_SERVER_FLAGS & 0x0000_0200, 0);
    }

    #[test]
    fn the_copy_text_is_the_label_with_the_build_when_there_is_one() {
        assert_eq!(copy_version_text_of("0.1.15", Some("42")), "IronPet 0.1.15, build 42");
        assert_eq!(copy_version_text_of("0.1.15", None), "IronPet 0.1.15");
        assert_eq!(copy_version_text_of("0.1.15", Some("")), "IronPet 0.1.15");
        assert_eq!(copy_version_text_of(DEV_VERSION, None), "IronPet dev");
        assert_eq!(version_label_of("0.1.15"), "IronPet 0.1.15");
        assert!(version_label().starts_with("IronPet "));
        assert!(copy_version_text().starts_with(&version_label()));
    }

    fn info(version: &str, schema: Option<u64>) -> ServerInfo {
        ServerInfo { version: version.into(), build: None, schema, pid: Some(1), phone: None, machine_name: None, node_id: None }
    }

    #[test]
    fn a_server_of_the_same_version_is_used_another_is_replaced_and_a_newer_schema_stops_the_start() {
        let same = Existing::Server(info("1.2.0", Some(5)));
        assert_eq!(plan(&same, "1.2.0", None, Some(5)), Plan::UseRunning);
        let other = Existing::Server(info("1.1.0", Some(5)));
        assert_eq!(plan(&other, "1.2.0", None, Some(5)), Plan::ReplaceRunning);
        assert_eq!(plan(&other, "1.2.0", None, None), Plan::ReplaceRunning, "an unknown schema does not block");
        let newer = Existing::Server(info("1.3.0", Some(9)));
        assert_eq!(plan(&newer, "1.2.0", None, Some(5)), Plan::NewerData);
        assert_eq!(plan(&Existing::Nothing, "1.2.0", None, Some(5)), Plan::Start);
        assert_eq!(plan(&Existing::Unknown, "1.2.0", None, Some(5)), Plan::Start);
        assert!(NEWER_DATA_TEXT.contains("Update IronPet Desktop"));
    }

    fn built(version: &str, build: &str) -> ServerInfo {
        ServerInfo { build: Some(build.into()), ..info(version, Some(5)) }
    }

    #[test]
    fn s2_two_release_versions_that_differ_replace_the_server_and_the_same_one_with_another_build_does_too() {
        assert_eq!(plan(&Existing::Server(info("0.1.15", Some(5))), "0.1.16", None, Some(5)), Plan::ReplaceRunning);
        assert_eq!(plan(&Existing::Server(built("0.1.16", "20")), "0.1.16", Some("21"), Some(5)), Plan::ReplaceRunning);
        assert_eq!(plan(&Existing::Server(built("0.1.16", "21")), "0.1.16", Some("21"), Some(5)), Plan::UseRunning);
        assert_eq!(plan(&Existing::Server(built("0.1.16", "dev")), "0.1.16", Some("21"), Some(5)), Plan::UseRunning);
        assert_eq!(plan(&Existing::Server(info("0.1.16", Some(5))), "0.1.16", Some("21"), Some(5)), Plan::UseRunning, "no server build");
    }

    #[test]
    fn s3_a_dev_version_on_either_side_never_replaces_the_server() {
        // A dev app and a release server, and a release app and a dev server.
        assert_eq!(plan(&Existing::Server(info("0.1.15", Some(5))), "dev", None, Some(5)), Plan::UseRunning);
        assert_eq!(plan(&Existing::Server(info("dev", Some(5))), "0.1.16", Some("21"), Some(5)), Plan::UseRunning);
        assert_eq!(plan(&Existing::Server(info("dev", Some(5))), "dev", None, Some(5)), Plan::UseRunning);
        // The schema rule still applies, and so does nothing running.
        assert_eq!(plan(&Existing::Server(info("dev", Some(9))), "0.1.16", None, Some(5)), Plan::NewerData);
        assert_eq!(plan(&Existing::Server(info("0.1.15", Some(9))), "dev", None, Some(5)), Plan::NewerData);
        assert_eq!(plan(&Existing::Nothing, "dev", None, Some(5)), Plan::Start);
    }

    #[test]
    fn the_update_notice_and_the_replace_rule_read_the_same_version() {
        assert_eq!(release_version("0.1.16"), Some("0.1.16"));
        assert_eq!(release_version("dev"), None);
        assert_eq!(release_version(""), None);
        // Whatever IRONPET_VERSION this test was built with, both sides see the same value.
        assert_eq!(RELEASE_VERSION, release_version(APP_VERSION));
        assert_eq!(APP_VERSION, option_env!("IRONPET_VERSION").unwrap_or("dev"));
    }

    #[test]
    fn exit_statuses_become_windows() {
        let folder = Path::new("/data");
        let log = Path::new("/data/host.log");
        assert_eq!(screen_for_exit(3, "", folder, log), Screen::CloseOldApp);
        assert_eq!(
            screen_for_exit(4, "ironpet host: backup failed\nno space left\n", folder, log),
            Screen::BackupFailed { reason: "no space left".into(), folder: folder.into() }
        );
        assert_eq!(screen_for_exit(5, "", folder, log), Screen::NewerData);
        assert!(matches!(screen_for_exit(1, "boom", folder, log), Screen::StartFailed { detail, .. } if detail == "boom"));
    }

    #[test]
    fn the_log_gives_the_link_the_backup_and_the_tls_folder() {
        let facts = read_log("ironpet host listening port=1 secure=none\npairing loopback ironpet://pair?u=x&c=y\nbackup /Users/a/.ironpet-backup-1\ntls folder /d/tls\n");
        assert!(facts.listening);
        assert_eq!(facts.link.as_deref(), Some("ironpet://pair?u=x&c=y"));
        assert_eq!(facts.backup.as_deref(), Some("/Users/a/.ironpet-backup-1"));
        assert_eq!(facts.tls_folder, Some(PathBuf::from("/d/tls")));
        assert_eq!(backup_notice("/b"), "A backup of your data is in /b.");
    }

    #[test]
    fn the_arguments_allow_pairing_only_while_no_pairing_file_exists() {
        assert_eq!(server_args(47380, false), ["--port", "47380", "--auto-allow"]);
        assert_eq!(server_args(47380, true), ["--port", "47380"]);
    }

    #[test]
    fn the_port_comes_from_the_variable_then_the_pairing_then_the_default() {
        assert_eq!(api_port(Some("5000"), Some("http://127.0.0.1:6000")), 5000);
        assert_eq!(api_port(None, Some("http://127.0.0.1:6000")), 6000);
        assert_eq!(api_port(None, Some("https://10.0.0.5:6000")), DEFAULT_PORT, "another computer's port is not ours");
        assert_eq!(api_port(Some("x"), None), DEFAULT_PORT);
    }

    #[test]
    fn only_no_pairing_or_a_pairing_with_this_computer_starts_a_server() {
        assert!(wants_local_server(None));
        assert!(wants_local_server(Some("http://127.0.0.1:47380")));
        assert!(!wants_local_server(Some("https://10.0.0.5:47380")));
    }

    #[test]
    fn the_server_is_found_by_the_variable_then_next_to_the_app() {
        let dir = tempfile::tempdir().unwrap();
        let app = dir.path().join(exe_name("ironpet"));
        std::fs::write(dir.path().join(exe_name("IronPetHost")), "").unwrap();
        let none = |_: &str| None;
        let found = locate(&none, Some(&app));
        assert_eq!(found.server, Some(dir.path().join(exe_name("IronPetHost"))));
        assert_eq!(found.front, None);
        let var = |name: &str| (name == "IRONPET_FRONT_EXE").then(|| std::ffi::OsString::from("/x/front"));
        assert_eq!(locate(&var, Some(&app)).front, Some(PathBuf::from("/x/front")));
    }

    #[test]
    fn the_data_folder_follows_the_servers_rule() {
        let root = |n: &str| (n == "IRONPET_ROOT").then(|| std::ffi::OsString::from("/r"));
        assert_eq!(data_folder_with(&root), Some(PathBuf::from("/r")));
        if !cfg!(windows) {
            let home = |n: &str| (n == "HOME").then(|| std::ffi::OsString::from("/home/a"));
            assert_eq!(data_folder_with(&home), Some(PathBuf::from("/home/a/.ironpet")));
        }
    }

    // A scripted system.
    struct Fake {
        existing: Existing,
        quit: Cell<bool>,
        listening: Cell<bool>,
        exit: Cell<Option<i32>>,
        /// The exit status of the launches in turn. When it is empty, `exit` applies.
        exits: RefCell<VecDeque<Option<i32>>>,
        log: RefCell<String>,
        /// The log shows only once the clock reaches this.
        log_after: Cell<Option<Instant>>,
        err: RefCell<String>,
        launched: RefCell<Vec<LaunchSpec>>,
        clock: Cell<Instant>,
        start: Instant,
        port_stays_open: bool,
        files: RefCell<std::collections::HashMap<PathBuf, String>>,
        /// Own servers that run, with the time they stop running (None: for ever).
        alive: RefCell<std::collections::HashMap<u32, Option<Instant>>>,
        terminated: RefCell<Vec<u32>>,
        /// A terminated server stops this long after the signal. None: it ignores it.
        stops_after: Cell<Option<Duration>>,
        terminated_at: Cell<Duration>,
        /// Files that appear when the first launch happens (a lock that another process took in the meantime).
        on_launch: RefCell<Vec<(String, String)>>,
    }

    const UNIX_AT_START: u64 = 1_800_000_000;

    impl Fake {
        fn new(existing: Existing) -> Self {
            let now = Instant::now();
            Self {
                existing,
                quit: Cell::new(false),
                listening: Cell::new(false),
                exit: Cell::new(None),
                exits: RefCell::default(),
                log: RefCell::default(),
                log_after: Cell::new(None),
                err: RefCell::default(),
                launched: RefCell::default(),
                clock: Cell::new(now),
                start: now,
                port_stays_open: false,
                files: RefCell::default(),
                alive: RefCell::default(),
                terminated: RefCell::default(),
                stops_after: Cell::new(Some(Duration::ZERO)),
                terminated_at: Cell::new(Duration::ZERO),
                on_launch: RefCell::default(),
            }
        }

        fn elapsed(&self) -> Duration {
            self.clock.get() - self.start
        }

        fn put(&self, path: &str, text: &str) {
            self.files.borrow_mut().insert(PathBuf::from(path), text.to_string());
        }

        /// An own server `age` seconds old, as `server.pid` names it.
        fn own_server(&self, pid: u32, age: u64, until: Option<Duration>) {
            let file = ServerFile { pid, started: UNIX_AT_START - age, log_offset: 0 };
            self.put("/config/server.pid", &file.render());
            self.alive.borrow_mut().insert(pid, until.map(|d| self.start + d));
        }
    }

    struct FakeProc(Option<i32>, u32);

    impl Proc for FakeProc {
        fn exit_code(&mut self) -> Option<i32> {
            self.0
        }
        fn pid(&self) -> u32 {
            self.1
        }
    }

    impl Io for Fake {
        fn existing(&self, _: u16) -> Existing {
            self.existing.clone()
        }
        fn quit_running(&self, _: u16) {
            self.quit.set(true);
        }
        fn port_open(&self, _: u16) -> bool {
            if self.launched.borrow().is_empty() { self.quit.get() && self.port_stays_open } else { self.listening.get() }
        }
        fn launch(&self, spec: &LaunchSpec) -> std::io::Result<Box<dyn Proc>> {
            self.launched.borrow_mut().push(spec.clone());
            for (path, text) in self.on_launch.borrow_mut().drain(..) {
                self.put(&path, &text);
            }
            let exit = self.exits.borrow_mut().pop_front().unwrap_or_else(|| self.exit.get());
            let pid = 5000 + self.launched.borrow().len() as u32;
            if exit.is_none() {
                self.alive.borrow_mut().insert(pid, None);
            }
            Ok(Box::new(FakeProc(exit, pid)))
        }
        fn file_len(&self, _: &Path) -> u64 {
            0
        }
        fn read_from(&self, path: &Path, _: u64) -> String {
            if path.to_string_lossy().ends_with("host.err.log") {
                self.err.borrow().clone()
            } else if self.log_after.get().is_some_and(|at| self.clock.get() < at) {
                String::new()
            } else {
                self.log.borrow().clone()
            }
        }
        fn now(&self) -> Instant {
            self.clock.get()
        }
        fn sleep(&self, how_long: Duration) {
            self.clock.set(self.clock.get() + how_long);
        }
        fn unix_now(&self) -> u64 {
            UNIX_AT_START + self.elapsed().as_secs()
        }
        fn read_text(&self, path: &Path) -> Option<String> {
            self.files.borrow().get(path).cloned()
        }
        fn write_text(&self, path: &Path, text: &str) {
            self.files.borrow_mut().insert(path.to_path_buf(), text.to_string());
        }
        fn remove_file(&self, path: &Path) {
            self.files.borrow_mut().remove(path);
        }
        fn is_own_server(&self, pid: u32) -> bool {
            let Some(until) = self.alive.borrow().get(&pid).copied() else { return false };
            if until.is_some_and(|t| self.clock.get() >= t) {
                return false;
            }
            match (self.terminated.borrow().contains(&pid), self.stops_after.get()) {
                (true, Some(after)) => self.elapsed() < self.terminated_at.get() + after,
                _ => true,
            }
        }
        fn terminate(&self, pid: u32) {
            self.terminated.borrow_mut().push(pid);
            self.terminated_at.set(self.elapsed());
        }
    }

    fn plain(pairing_file_exists: bool) -> Plain {
        Plain {
            server_exe: "/app/IronPetHost".into(),
            port: 47380,
            pairing_file_exists,
            log_dir: "/data".into(),
            data_folder: "/data".into(),
            config_dir: "/config".into(),
            attempts: START_ATTEMPTS,
            app_version: "1.2.0".into(),
            app_build: None,
            bundled_schema: Some(5),
        }
    }

    #[test]
    fn a_first_start_launches_with_auto_allow_and_returns_the_link() {
        let io = Fake::new(Existing::Nothing);
        *io.log.borrow_mut() = "ironpet host listening port=47380\npairing loopback ironpet://pair?u=a&c=b\n".into();
        let started = start_server(&plain(false), &io);
        assert!(matches!(&started, Started::Running { link: Some(l), started_here: true, .. } if l == "ironpet://pair?u=a&c=b"), "{started:?}");
        let spec = io.launched.borrow()[0].clone();
        assert_eq!(spec.args, ["--port", "47380", "--auto-allow"]);
        assert!(spec.out_log.ends_with("host.log") && spec.err_log.ends_with("host.err.log"));
    }

    fn remote_pairing() -> Pairing {
        Pairing {
            base_url: "https://192.0.2.10:47382".into(),
            token: "remote-token-123".into(),
            device_id: "dev_remote".into(),
            node_id: None,
            host_name: Some("Studio".into()),
            fingerprint: Some("ab".repeat(32)),
            pairing_id: None,
        }
    }

    fn local_pairing() -> Pairing {
        Pairing { base_url: "http://127.0.0.1:47380".into(), token: "local-token-456".into(), device_id: "dev_local".into(), fingerprint: None, ..remote_pairing() }
    }

    #[test]
    fn the_switch_back_starts_the_server_and_pairs_with_the_link_it_printed() {
        let io = Fake::new(Existing::Nothing);
        *io.log.borrow_mut() = "ironpet host listening port=47380\npairing loopback ironpet://pair?u=a&c=b\n".into();
        let (mut linked, mut stopped) = (None, false);
        let result = switch_to_local(
            &plain(false),
            &io,
            |link| {
                linked = Some(link.to_string());
                Ok(local_pairing())
            },
            || stopped = true,
        );
        assert_eq!(result.unwrap().base_url, "http://127.0.0.1:47380");
        assert_eq!(linked.as_deref(), Some("ironpet://pair?u=a&c=b"));
        assert!(!stopped);
        assert_eq!(io.launched.borrow()[0].args, ["--port", "47380", "--auto-allow"]);
    }

    #[test]
    fn a_failed_pairing_stops_the_server_it_started_and_a_failed_start_starts_nothing_to_stop() {
        let io = Fake::new(Existing::Nothing);
        *io.log.borrow_mut() = "ironpet host listening port=47380\npairing loopback ironpet://pair?u=a&c=b\n".into();
        let mut stopped = false;
        let failed = switch_to_local(&plain(false), &io, |_| Err("Refused.".into()), || stopped = true);
        assert_eq!(failed, Err(LocalSwitchError::Pair("Refused.".into())));
        assert!(stopped, "the server this call started is stopped again");
        assert!(failed.unwrap_err().to_string().contains("Refused."));

        // The server exits at its start: the window for that screen, and nothing to stop.
        let io = Fake::new(Existing::Nothing);
        io.exit.set(Some(1));
        *io.err.borrow_mut() = "boom\n".into();
        let mut stopped = false;
        let failed = switch_to_local(&plain(false), &io, |_| panic!("no pairing without a server"), || stopped = true);
        assert!(matches!(failed, Err(LocalSwitchError::Screen(_))), "{failed:?}");
        assert!(!stopped);
    }

    #[test]
    fn the_remote_pairing_is_kept_until_the_loopback_pairing_is_saved() {
        // The pairing step is the one that writes the file. It runs with the remote pairing still stored.
        let dir = tempfile::tempdir().unwrap();
        let store = crate::pairing::PairingStore::with_store(dir.path().join("p.json"), Box::new(crate::secret::MemoryStore::new()));
        store.save(&remote_pairing()).unwrap();
        let io = Fake::new(Existing::Nothing);
        *io.log.borrow_mut() = "ironpet host listening port=47380\npairing loopback ironpet://pair?u=a&c=b\n".into();
        let stored_during = std::cell::RefCell::new(None);
        let failed = switch_to_local(
            &plain(false),
            &io,
            |_| {
                *stored_during.borrow_mut() = store.load().unwrap().map(|p| p.base_url);
                Err("The link was already used.".into())
            },
            || {},
        );
        assert!(failed.is_err());
        assert_eq!(stored_during.borrow().as_deref(), Some("https://192.0.2.10:47382"));
        assert_eq!(store.load().unwrap().unwrap().base_url, "https://192.0.2.10:47382", "the remote pairing is still there after the failure");
    }

    #[test]
    fn a_later_start_waits_for_the_port_and_has_no_auto_allow() {
        let io = Fake::new(Existing::Nothing);
        io.listening.set(true);
        assert!(matches!(start_server(&plain(true), &io), Started::Running { link: None, .. }));
        assert_eq!(io.launched.borrow()[0].args, ["--port", "47380"]);
    }

    #[test]
    fn a_server_of_the_same_version_starts_no_second_one() {
        let io = Fake::new(Existing::Server(info("1.2.0", Some(5))));
        assert!(matches!(start_server(&plain(true), &io), Started::Running { started_here: false, .. }));
        assert!(io.launched.borrow().is_empty() && !io.quit.get());
    }

    #[test]
    fn a_server_of_another_version_is_asked_to_quit_and_replaced() {
        let io = Fake::new(Existing::Server(info("1.1.0", Some(5))));
        io.listening.set(true);
        // The new server listens as soon as the old one is gone.
        let started = start_server(&plain(true), &io);
        assert!(io.quit.get());
        assert!(matches!(started, Started::Running { started_here: true, .. }), "{started:?}");
        assert_eq!(io.launched.borrow().len(), 1);
    }

    #[test]
    fn a_replaced_server_that_keeps_its_port_gives_up_after_15_seconds() {
        let mut io = Fake::new(Existing::Server(info("1.1.0", Some(5))));
        io.port_stays_open = true;
        let started = start_server(&plain(true), &io);
        assert!(matches!(started, Started::Screen(Screen::StartFailed { .. })));
        assert!(io.launched.borrow().is_empty());
    }

    #[test]
    fn a_newer_schema_starts_nothing() {
        let io = Fake::new(Existing::Server(info("2.0.0", Some(9))));
        assert_eq!(start_server(&plain(true), &io), Started::Screen(Screen::NewerData));
        assert!(io.launched.borrow().is_empty() && !io.quit.get());
    }

    #[test]
    fn a_server_that_stops_with_3_shows_close_the_old_app_and_4_shows_the_reason() {
        let io = Fake::new(Existing::Nothing);
        io.exit.set(Some(3));
        assert_eq!(start_server(&plain(false), &io), Started::Screen(Screen::CloseOldApp));
        io.exit.set(Some(4));
        *io.err.borrow_mut() = "backup failed: disk full\n".into();
        assert!(matches!(start_server(&plain(false), &io), Started::Screen(Screen::BackupFailed { reason, .. }) if reason == "backup failed: disk full"));
        io.exit.set(Some(5));
        assert_eq!(start_server(&plain(false), &io), Started::Screen(Screen::NewerData));
    }

    const READY_LOG: &str = "ironpet host listening port=47380\npairing loopback ironpet://pair?u=a&c=b\n";

    #[test]
    fn a_server_that_never_listens_fails_after_5_minutes_with_the_log_path() {
        let io = Fake::new(Existing::Nothing);
        let started = start_server(&plain(false), &io);
        let Started::Screen(Screen::StartFailed { log, detail }) = started else { panic!("{started:?}") };
        assert!(log.ends_with("host.log"));
        assert!(detail.contains("5 minutes"), "{detail}");
        assert!(io.elapsed() >= Duration::from_secs(300) && io.elapsed() < Duration::from_secs(301), "{:?}", io.elapsed());
        assert_eq!(io.launched.borrow().len(), 1, "a server that lives is not started again");
    }

    #[test]
    fn s1_a_first_start_that_needs_60_seconds_pairs_with_its_link() {
        let io = Fake::new(Existing::Nothing);
        *io.log.borrow_mut() = READY_LOG.into();
        io.log_after.set(Some(io.start + Duration::from_secs(60)));
        let started = start_server(&plain(false), &io);
        assert!(matches!(&started, Started::Running { link: Some(l), started_here: true, .. } if l == "ironpet://pair?u=a&c=b"), "{started:?}");
        assert!(io.elapsed() >= Duration::from_secs(60));
        assert_eq!(io.launched.borrow().len(), 1);
    }

    #[test]
    fn a_launch_writes_server_pid_with_its_pid_time_and_log_offset() {
        let io = Fake::new(Existing::Nothing);
        *io.log.borrow_mut() = READY_LOG.into();
        start_server(&plain(false), &io);
        let file = ServerFile::parse(&io.read_text(Path::new("/config/server.pid")).unwrap()).unwrap();
        assert_eq!((file.pid, file.started, file.log_offset), (5001, UNIX_AT_START, 0));
    }

    #[test]
    fn s3_an_interrupted_first_start_under_240_seconds_old_is_waited_for_and_gives_its_link() {
        let io = Fake::new(Existing::Unknown);
        io.own_server(4242, 100, None);
        *io.log.borrow_mut() = READY_LOG.into();
        io.log_after.set(Some(io.start + Duration::from_secs(20)));
        let started = start_server(&plain(false), &io);
        assert!(matches!(&started, Started::Running { link: Some(l), started_here: false, .. } if l == "ironpet://pair?u=a&c=b"), "{started:?}");
        assert!(io.launched.borrow().is_empty(), "no second server");
        assert!(io.terminated.borrow().is_empty());
    }

    #[test]
    fn s3_one_older_than_240_seconds_is_stopped_waited_for_and_started_again_with_auto_allow() {
        let io = Fake::new(Existing::Unknown);
        io.own_server(4242, 250, None);
        io.stops_after.set(Some(Duration::from_secs(3)));
        *io.log.borrow_mut() = READY_LOG.into();
        let started = start_server(&plain(false), &io);
        assert!(matches!(&started, Started::Running { link: Some(_), started_here: true, .. }), "{started:?}");
        assert_eq!(*io.terminated.borrow(), [4242]);
        assert!(io.elapsed() >= Duration::from_secs(3), "it waited for the old one to go");
        assert_eq!(io.launched.borrow()[0].args, ["--port", "47380", "--auto-allow"]);
    }

    #[test]
    fn s3_a_server_named_only_by_the_lock_has_an_unknown_age_and_is_stopped_before_a_new_start() {
        let io = Fake::new(Existing::Unknown);
        io.alive.borrow_mut().insert(777, None);
        io.put("/data/instance.lock", "777\n");
        *io.log.borrow_mut() = READY_LOG.into();
        let started = start_server(&plain(false), &io);
        assert!(matches!(started, Started::Running { started_here: true, .. }));
        assert_eq!(*io.terminated.borrow(), [777]);
    }

    #[test]
    fn an_old_server_that_ignores_the_stop_gives_up_after_60_seconds_and_launches_nothing() {
        let io = Fake::new(Existing::Unknown);
        io.own_server(4242, 500, None);
        io.stops_after.set(None);
        let started = start_server(&plain(false), &io);
        assert!(matches!(started, Started::Screen(Screen::StartFailed { .. })), "{started:?}");
        assert!(io.launched.borrow().is_empty());
        assert!(io.elapsed() >= HOLDER_WAIT);
    }

    #[test]
    fn with_a_pairing_an_own_server_that_is_still_starting_is_waited_for_and_never_launched_over() {
        let io = Fake::new(Existing::Unknown);
        io.own_server(4242, 30, None);
        // It listens after 20 seconds.
        let listens_at = io.start + Duration::from_secs(20);
        let started = {
            struct Late<'a>(&'a Fake, Instant);
            impl Io for Late<'_> {
                fn existing(&self, p: u16) -> Existing { self.0.existing(p) }
                fn quit_running(&self, p: u16) { self.0.quit_running(p) }
                fn port_open(&self, _: u16) -> bool { self.0.clock.get() >= self.1 }
                fn launch(&self, s: &LaunchSpec) -> std::io::Result<Box<dyn Proc>> { self.0.launch(s) }
                fn file_len(&self, p: &Path) -> u64 { self.0.file_len(p) }
                fn read_from(&self, p: &Path, o: u64) -> String { self.0.read_from(p, o) }
                fn now(&self) -> Instant { self.0.now() }
                fn sleep(&self, d: Duration) { self.0.sleep(d) }
                fn unix_now(&self) -> u64 { self.0.unix_now() }
                fn read_text(&self, p: &Path) -> Option<String> { self.0.read_text(p) }
                fn write_text(&self, p: &Path, t: &str) { self.0.write_text(p, t) }
                fn remove_file(&self, p: &Path) { self.0.remove_file(p) }
                fn is_own_server(&self, p: u32) -> bool { self.0.is_own_server(p) }
                fn terminate(&self, p: u32) { self.0.terminate(p) }
            }
            start_server(&plain(true), &Late(&io, listens_at))
        };
        assert!(matches!(started, Started::Running { link: None, started_here: false, .. }), "{started:?}");
        assert!(io.launched.borrow().is_empty());
    }

    #[test]
    fn with_a_pairing_an_own_server_that_does_not_answer_for_60_seconds_is_not_launched_over() {
        let io = Fake::new(Existing::Unknown);
        io.own_server(4242, 30, None);
        let started = start_server(&plain(true), &io);
        assert!(matches!(started, Started::Screen(Screen::StartFailed { .. })), "{started:?}");
        assert!(io.launched.borrow().is_empty());
    }

    #[test]
    fn s4_a_server_that_holds_the_data_for_20_seconds_is_waited_for_before_the_launch() {
        let io = Fake::new(Existing::Unknown);
        io.listening.set(true);
        io.alive.borrow_mut().insert(900, Some(io.start + Duration::from_secs(20)));
        io.put("/data/instance.lock", "900\n");
        let started = start_server(&plain(true), &io);
        assert!(matches!(started, Started::Running { started_here: true, .. }), "{started:?}");
        assert_eq!(io.launched.borrow().len(), 1);
        assert!(io.elapsed() >= Duration::from_secs(20), "it waited while the holder lived: {:?}", io.elapsed());
        assert!(io.terminated.borrow().is_empty(), "a server with a pairing is waited for, not stopped");
    }

    #[test]
    fn s4_a_holder_that_appears_after_the_check_gives_exit_3_and_the_start_waits_and_launches_again() {
        let io = Fake::new(Existing::Unknown);
        io.listening.set(true);
        *io.exits.borrow_mut() = VecDeque::from([Some(3), None]);
        io.alive.borrow_mut().insert(900, Some(io.start + Duration::from_secs(20)));
        io.on_launch.borrow_mut().push(("/data/instance.lock".into(), "900\n".into()));
        let started = start_server(&plain(true), &io);
        assert!(matches!(started, Started::Running { started_here: true, .. }), "{started:?}");
        assert_eq!(io.launched.borrow().len(), 2);
        assert!(io.elapsed() >= Duration::from_secs(20), "it waited while the holder lived: {:?}", io.elapsed());
    }

    #[test]
    fn s4_the_wait_for_the_holder_gives_up_after_60_seconds_naming_the_log() {
        let io = Fake::new(Existing::Nothing);
        io.exit.set(Some(3));
        io.alive.borrow_mut().insert(900, None);
        io.on_launch.borrow_mut().push(("/data/instance.lock".into(), "900\n".into()));
        let started = start_server(&plain(true), &io);
        let Started::Screen(Screen::StartFailed { log, .. }) = started else { panic!("{started:?}") };
        assert!(log.ends_with("host.log"));
        assert!(io.elapsed() >= HOLDER_WAIT && io.elapsed() < HOLDER_WAIT + Duration::from_secs(2));
        assert_eq!(io.launched.borrow().len(), 1);
    }

    #[test]
    fn s5_exit_3_with_a_lock_pid_that_is_not_the_bundled_server_shows_close_the_old_app_at_once() {
        let io = Fake::new(Existing::Nothing);
        io.exit.set(Some(3));
        // The Swift app's pid: alive, but not an IronPetHost.
        io.put("/data/instance.lock", "123\n");
        assert_eq!(start_server(&plain(false), &io), Started::Screen(Screen::CloseOldApp));
        // An unreadable lock.
        io.put("/data/instance.lock", "not a pid");
        assert_eq!(start_server(&plain(false), &io), Started::Screen(Screen::CloseOldApp));
        assert_eq!(io.elapsed(), Duration::ZERO, "no waiting");
    }

    #[test]
    fn s6_a_launch_that_exits_1_every_time_is_launched_3_times_then_says_it_keeps_stopping() {
        let io = Fake::new(Existing::Nothing);
        io.exit.set(Some(1));
        *io.err.borrow_mut() = "boom: cannot open the database\n".into();
        let started = start_server(&plain(false), &io);
        let Started::Screen(Screen::KeepsStopping { log, starts, detail }) = started else { panic!("{started:?}") };
        assert!(log.ends_with("host.log"));
        assert_eq!((starts, detail.as_str()), (3, "boom: cannot open the database"));
        assert_eq!(io.launched.borrow().len(), 3);
    }

    #[test]
    fn the_supervisors_restart_launches_once_and_keeps_the_plain_failure_window() {
        let io = Fake::new(Existing::Nothing);
        io.exit.set(Some(1));
        let started = start_server(&Plain { attempts: 1, ..plain(true) }, &io);
        assert!(matches!(started, Started::Screen(Screen::StartFailed { .. })), "{started:?}");
        assert_eq!(io.launched.borrow().len(), 1);
    }

    #[test]
    fn a_launch_that_fails_once_and_then_runs_ends_running() {
        let io = Fake::new(Existing::Nothing);
        io.listening.set(true);
        *io.exits.borrow_mut() = VecDeque::from([Some(1), None]);
        assert!(matches!(start_server(&plain(true), &io), Started::Running { started_here: true, .. }));
        assert_eq!(io.launched.borrow().len(), 2);
    }

    #[test]
    fn the_server_file_round_trips_and_the_lock_gives_its_first_number() {
        let file = ServerFile { pid: 12, started: 34, log_offset: 56 };
        assert_eq!(ServerFile::parse(&file.render()), Some(file));
        assert_eq!(ServerFile::parse("12\nx\n3\n"), None);
        assert_eq!(lock_holder("4711\n"), Some(4711));
        assert_eq!(lock_holder(""), None);
        assert_eq!(lock_holder("abc"), None);
        assert_eq!(lock_holder("0"), None);
    }

    #[test]
    fn a_backup_line_is_returned_for_the_notice() {
        let io = Fake::new(Existing::Nothing);
        *io.log.borrow_mut() = "backup /b/one\nironpet host listening port=1\n".into();
        io.listening.set(true);
        assert!(matches!(start_server(&plain(true), &io), Started::Running { backup: Some(b), .. } if b == "/b/one"));
    }

    #[test]
    fn the_supervisor_restarts_after_3_seconds_down_and_gives_up_after_5_starts_in_5_minutes() {
        let t0 = Instant::now();
        let mut s = Supervisor::default();
        assert_eq!(s.observe(t0, true), Tick::Idle);
        assert_eq!(s.observe(t0 + Duration::from_secs(1), false), Tick::Idle);
        assert_eq!(s.observe(t0 + Duration::from_secs(3), false), Tick::Idle, "down for 2 s");
        assert_eq!(s.observe(t0 + Duration::from_secs(4), false), Tick::Restart);
        let mut now = t0 + Duration::from_secs(4);
        for _ in 0..4 {
            now += Duration::from_secs(1);
            assert_eq!(s.observe(now, false), Tick::Idle);
            now += Duration::from_secs(3);
            assert_eq!(s.observe(now, false), Tick::Restart);
        }
        now += Duration::from_secs(1);
        assert_eq!(s.observe(now, false), Tick::Idle);
        now += Duration::from_secs(3);
        assert_eq!(s.observe(now, false), Tick::GiveUp);
        assert_eq!(s.observe(now + Duration::from_secs(10), false), Tick::Idle, "it stays given up");
    }

    #[test]
    fn old_restarts_leave_the_window() {
        let t0 = Instant::now();
        let mut s = Supervisor::default();
        let mut now = t0;
        for _ in 0..5 {
            s.observe(now, false);
            now += Duration::from_secs(4);
            assert_eq!(s.observe(now, false), Tick::Restart);
            now += Duration::from_secs(1);
        }
        now += RESTART_WINDOW + Duration::from_secs(10);
        s.observe(now, false);
        assert_eq!(s.observe(now + Duration::from_secs(4), false), Tick::Restart);
    }

    #[test]
    fn the_front_listens_where_the_server_says_and_never_on_all_addresses_on_a_mac() {
        let phone = PhoneInfo { enabled: true, address: Some("192.168.1.20".into()), port: Some(47380) };
        let tls = PathBuf::from("/d/tls");
        let plan = front_plan(Some(&phone), false, true, None, 47380, 47382, tls.clone()).unwrap();
        assert_eq!(plan.listen, "192.168.1.20:47380".parse().unwrap());
        assert_eq!(plan.upstream, 47381);
        assert_eq!(
            front_args(&plan),
            ["serve", "--tls", "/d/tls", "--listen", "192.168.1.20:47380", "--upstream", "47381"]
        );
        let named = FrontPlan { name: Some("Studio PC".into()), node_id: Some("node_1".into()), ..plan.clone() };
        assert_eq!(
            front_args(&named)[7..],
            ["--name", "Studio PC", "--node-id", "node_1"],
            "the announcement carries the machine name and the node id"
        );
        let off = PhoneInfo { enabled: false, address: Some("192.168.1.20".into()), port: Some(47380) };
        assert_eq!(front_plan(Some(&off), false, true, None, 47380, 47382, tls.clone()), None);
        let all = PhoneInfo { enabled: true, address: Some("0.0.0.0".into()), port: Some(47380) };
        assert_eq!(front_plan(Some(&all), false, true, None, 47380, 47382, tls.clone()), None, "never 0.0.0.0 from the server's answer");
        // The app's own switch: all addresses on Linux and Windows, the found address on a Mac.
        let linux = front_plan(None, true, false, None, 47380, 47382, tls.clone()).unwrap();
        assert_eq!(linux.listen, "0.0.0.0:47382".parse().unwrap());
        let mac = front_plan(None, true, true, Some("10.0.0.2".parse().unwrap()), 47380, 47382, tls.clone()).unwrap();
        assert_eq!(mac.listen, "10.0.0.2:47382".parse().unwrap());
        assert_eq!(front_plan(None, true, true, None, 47380, 47382, tls.clone()), None);
        // No usable answer, a detected address and a remembered port: the front keeps that port. Without one it is the default.
        let remembered = front_plan(Some(&off), true, true, Some("10.0.0.2".parse().unwrap()), 47380, 47380, tls.clone()).unwrap();
        assert_eq!(remembered.listen, "10.0.0.2:47380".parse().unwrap());
        let none = front_plan(None, true, true, Some("10.0.0.2".parse().unwrap()), 47370, 47372, tls).unwrap();
        assert_eq!(none.listen, "10.0.0.2:47372".parse().unwrap());
    }

    fn info_with(phone: Option<PhoneInfo>) -> ServerInfo {
        ServerInfo {
            version: "1.0.0".into(),
            build: None,
            schema: None,
            pid: None,
            phone,
            machine_name: Some("Test".into()),
            node_id: Some("node-1".into()),
        }
    }

    fn api(status: u16) -> ClientError {
        ClientError::Api { status, code: String::new(), message: String::new(), retry_after: None }
    }

    fn tailscale() -> RememberedFront {
        RememberedFront { address: "100.64.0.9".into(), port: 47380, name: Some("Test".into()), node_id: Some("node-1".into()) }
    }

    fn unusable(u: Unusable) -> PhoneAnswer {
        PhoneAnswer::Unusable(u)
    }

    #[test]
    fn each_answer_of_the_server_is_usable_or_has_its_own_reason() {
        let phone = |enabled, address: Option<&str>, port| Some(PhoneInfo { enabled, address: address.map(str::to_string), port });
        assert_eq!(classify_phone_answer(Ok(info_with(phone(true, Some("100.64.0.9"), Some(47380))))), PhoneAnswer::Usable(tailscale()));
        assert_eq!(classify_phone_answer(Ok(info_with(None))), unusable(Unusable::PhoneMissing));
        assert_eq!(classify_phone_answer(Ok(info_with(phone(false, Some("100.64.0.9"), Some(47380))))), unusable(Unusable::PhoneDisabled));
        assert_eq!(classify_phone_answer(Ok(info_with(phone(true, None, Some(47380))))), unusable(Unusable::NoAddress));
        assert_eq!(classify_phone_answer(Ok(info_with(phone(true, Some("100.64.0.9"), None)))), unusable(Unusable::NoAddress));
        assert_eq!(classify_phone_answer(Ok(info_with(phone(true, Some("0.0.0.0"), Some(47380))))), unusable(Unusable::NoAddress));
        assert_eq!(classify_phone_answer(Ok(info_with(phone(true, Some("host.example"), Some(47380))))), unusable(Unusable::NoAddress));
        assert_eq!(classify_phone_answer(Err(ClientError::Transport("refused".into()))), unusable(Unusable::NoAnswer("refused".into())));
        assert_eq!(classify_phone_answer(Err(ClientError::Decode("x".into()))), unusable(Unusable::BadJson));
        assert_eq!(classify_phone_answer(Err(api(401))), unusable(Unusable::Unauthorized));
        assert_eq!(classify_phone_answer(Err(api(403))), unusable(Unusable::Forbidden));
        assert_eq!(classify_phone_answer(Err(api(503))), unusable(Unusable::Http(503)));
    }

    #[test]
    fn the_front_follows_a_usable_answer_and_stops_with_the_switch_off_and_no_usable_answer() {
        let tls = Path::new("/tls");
        let answer = PhoneAnswer::Usable(tailscale());
        let other = RememberedFront { address: "192.168.1.2".into(), port: 47382, name: None, node_id: None };
        let FrontAction::Start(plan, StartFrom::Answer) = front_decision(&answer, true, true, Some(&other), None, 47381, tls) else {
            panic!("a usable answer starts the front it names");
        };
        assert_eq!(plan.listen, "100.64.0.9:47380".parse().unwrap());
        assert_eq!((plan.name.as_deref(), plan.node_id.as_deref(), plan.upstream), (Some("Test"), Some("node-1"), 47381));
        for running in [false, true] {
            assert!(matches!(front_decision(&answer, false, running, None, None, 47381, tls), FrontAction::Start(_, StartFrom::Answer)));
            assert_eq!(front_decision(&unusable(Unusable::Unauthorized), false, running, Some(&other), None, 47381, tls), FrontAction::Stop);
        }
    }

    #[test]
    fn an_unusable_answer_leaves_a_running_front_alone_for_every_reason() {
        let tls = Path::new("/tls");
        let reasons = [
            Unusable::NoAnswer("x".into()),
            Unusable::Http(500),
            Unusable::Unauthorized,
            Unusable::Forbidden,
            Unusable::BadJson,
            Unusable::PhoneMissing,
            Unusable::PhoneDisabled,
            Unusable::NoAddress,
            Unusable::PairingStore("locked".into()),
        ];
        let remembered = tailscale();
        let fallback = FrontPlan { tls_folder: tls.into(), listen: "192.168.1.2:47382".parse().unwrap(), upstream: 47381, name: None, node_id: None };
        for reason in reasons {
            let answer = unusable(reason);
            assert_eq!(front_decision(&answer, true, true, Some(&remembered), Some(fallback.clone()), 47381, tls), FrontAction::Keep);
            assert_eq!(front_decision(&answer, true, true, None, None, 47381, tls), FrontAction::Keep);
        }
    }

    #[test]
    fn an_unusable_answer_with_no_front_starts_the_remembered_one_then_the_detected_one() {
        let tls = Path::new("/tls");
        let answer = unusable(Unusable::NoAnswer("x".into()));
        let fallback = FrontPlan { tls_folder: tls.into(), listen: "192.168.1.2:47382".parse().unwrap(), upstream: 47381, name: None, node_id: None };
        let remembered = tailscale();
        let FrontAction::Start(plan, StartFrom::Remembered) = front_decision(&answer, true, false, Some(&remembered), Some(fallback.clone()), 47381, tls) else {
            panic!("the remembered front comes first");
        };
        assert_eq!(front_args(&plan).join(" "), "serve --tls /tls --listen 100.64.0.9:47380 --upstream 47381 --name Test --node-id node-1");
        assert_eq!(front_decision(&answer, true, false, None, Some(fallback.clone()), 47381, tls), FrontAction::Start(fallback, StartFrom::Detected));
        assert_eq!(front_decision(&answer, true, false, None, None, 47381, tls), FrontAction::Stop);
        let unbound = RememberedFront { address: "0.0.0.0".into(), port: 1, name: None, node_id: None };
        assert_eq!(front_decision(&answer, true, false, Some(&unbound), None, 47381, tls), FrontAction::Stop, "a remembered wildcard is no front");
    }

    #[test]
    fn an_unusable_answer_then_a_usable_one_starts_the_front_from_the_answer() {
        let tls = Path::new("/tls");
        let first = unusable(Unusable::NoAnswer("loopback only".into()));
        assert_eq!(front_decision(&first, true, false, None, None, 47381, tls), FrontAction::Stop, "nothing to run while the server has no phone address");
        let FrontAction::Start(plan, StartFrom::Answer) = front_decision(&PhoneAnswer::Usable(tailscale()), true, false, None, None, 47381, tls) else {
            panic!("the next answer, once usable, starts the front");
        };
        assert_eq!(plan.listen, "100.64.0.9:47380".parse().unwrap());
    }

    #[test]
    fn the_listen_address_comes_out_of_the_running_arguments() {
        assert_eq!(listen_of_args("serve --tls /t --listen 100.64.0.9:47380 --upstream 7"), Some("100.64.0.9:47380".parse().unwrap()));
        assert_eq!(listen_of_args("serve --tls /t"), None);
        assert_eq!(listen_of_args(""), None);
    }

    #[test]
    fn the_front_is_looked_at_again_after_five_seconds_when_unsettled_and_sixty_when_settled() {
        let t0 = Instant::now();
        let mut retry = FrontRetry::default();
        assert!(retry.is_due(t0), "the first look is due at once");
        retry.applied(t0, false);
        assert!(!retry.is_due(t0 + Duration::from_secs(4)));
        assert!(retry.is_due(t0 + Duration::from_secs(5)));
        retry.applied(t0, true);
        assert!(!retry.is_due(t0 + Duration::from_secs(59)));
        assert!(retry.is_due(t0 + Duration::from_secs(60)));
        retry.reset();
        assert!(retry.is_due(t0));
    }

    #[test]
    fn a_log_line_is_new_only_when_it_differs_from_the_last() {
        let mut dedupe = LogDedupe::default();
        assert!(dedupe.is_new("kept: 401"));
        assert!(!dedupe.is_new("kept: 401"));
        assert!(dedupe.is_new("started: ok"));
        assert!(dedupe.is_new("kept: 401"));
    }

    #[test]
    fn the_take_over_starts_only_for_an_existing_database_without_the_marker() {
        let dir = tempfile::tempdir().unwrap();
        assert!(!is_first_open_of_existing_folder(dir.path()));
        std::fs::write(dir.path().join("ironpet.db"), "").unwrap();
        assert!(is_first_open_of_existing_folder(dir.path()));
        std::fs::write(dir.path().join("server-opened.json"), "{}").unwrap();
        assert!(!is_first_open_of_existing_folder(dir.path()));
    }

    struct Recording(RefCell<Vec<PathBuf>>);

    impl UninstallRunner for Recording {
        fn run(&self, exe: &Path) -> Result<Vec<String>, String> {
            self.0.borrow_mut().push(exe.to_path_buf());
            Ok(vec!["removed the login item".into(), "removed the agent hooks".into()])
        }
    }

    #[test]
    fn the_old_apps_uninstall_runs_once_and_only_when_asked() {
        let runner = Recording(RefCell::default());
        let exe = PathBuf::from("/fake/IronPet");
        let mut ran = false;
        assert_eq!(stop_old_login_item(false, &mut ran, Some(&exe), &runner), Ok(vec![]));
        assert!(runner.0.borrow().is_empty() && !ran);
        let lines = stop_old_login_item(true, &mut ran, Some(&exe), &runner).unwrap();
        assert_eq!(lines, ["removed the login item", "removed the agent hooks"]);
        assert!(ran);
        assert_eq!(stop_old_login_item(true, &mut ran, Some(&exe), &runner), Ok(vec![]));
        assert_eq!(runner.0.borrow().len(), 1, "never again");
    }

    #[test]
    fn the_old_apps_uninstall_never_runs_after_a_cancel_or_a_failed_backup_and_runs_once_after_the_backup() {
        let exe = PathBuf::from("/fake/IronPet");
        let imports = Cell::new(0);
        let import = || {
            imports.set(imports.get() + 1);
            vec!["keys imported".to_string()]
        };

        // Cancel at the confirm step: nothing starts, imports or uninstalls, even if finish is called.
        let runner = Recording(RefCell::default());
        let (mut flow, mut ran) = (Takeover::new(), false);
        flow.cancel();
        assert!(!flow.confirm(true), "a cancelled flow cannot be confirmed");
        assert!(flow.finish(import, Some(&exe), &runner, &mut ran).is_empty());
        assert_eq!((runner.0.borrow().len(), imports.get(), ran), (0, 0, false));

        // A failed backup: the start gives the screen, and finish does nothing.
        let runner = Recording(RefCell::default());
        let (mut flow, mut ran) = (Takeover::new(), false);
        assert!(flow.confirm(true));
        let refused = flow.started(Err(Screen::BackupFailed { reason: "disk full".into(), folder: "/f".into() }));
        assert!(matches!(refused, Err(Screen::BackupFailed { .. })));
        assert!(flow.finish(import, Some(&exe), &runner, &mut ran).is_empty());
        assert_eq!((runner.0.borrow().len(), imports.get(), ran), (0, 0, false));

        // Finish before the start settled does nothing either.
        let runner = Recording(RefCell::default());
        let (mut flow, mut ran) = (Takeover::new(), false);
        assert!(flow.confirm(true));
        assert!(flow.finish(import, Some(&exe), &runner, &mut ran).is_empty());
        assert_eq!(runner.0.borrow().len(), 0);

        // Success: the backup is made first, then the import, then the uninstall once, and never again.
        let runner = Recording(RefCell::default());
        let (mut flow, mut ran) = (Takeover::new(), false);
        assert!(flow.confirm(true));
        assert!(flow.started(Ok(Some("/b/one".into()))).is_ok());
        assert_eq!(flow.backup.as_deref(), Some("/b/one"));
        assert_eq!(runner.0.borrow().len(), 0, "not before the backup is known");
        let lines = flow.finish(import, Some(&exe), &runner, &mut ran);
        assert_eq!(lines, ["keys imported", "removed the login item", "removed the agent hooks"]);
        assert_eq!((runner.0.borrow().len(), imports.get(), ran), (1, 1, true));
        assert!(flow.finish(import, Some(&exe), &runner, &mut ran).is_empty());
        assert_eq!(runner.0.borrow().len(), 1);

        // Said no to the question: the keys come over and the old app is left alone.
        let runner = Recording(RefCell::default());
        let (mut flow, mut ran) = (Takeover::new(), false);
        assert!(flow.confirm(false));
        flow.started(Ok(None)).unwrap();
        flow.finish(import, Some(&exe), &runner, &mut ran);
        assert_eq!(runner.0.borrow().len(), 0);
    }

    #[cfg(unix)]
    #[test]
    fn the_system_runner_runs_a_fake_executable_and_reports_its_lines() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let exe = dir.path().join("IronPet");
        std::fs::write(&exe, "#!/bin/sh\n[ \"$1\" = --uninstall ] || exit 9\necho 'login item removed'\necho 'hooks removed'\n").unwrap();
        std::fs::set_permissions(&exe, std::fs::Permissions::from_mode(0o755)).unwrap();
        assert_eq!(SystemUninstall.run(&exe).unwrap(), ["login item removed", "hooks removed"]);
        assert_eq!(old_app_executable(&dir.path().join("none"), Some(exe.clone())), Some(exe));
    }

    #[test]
    fn the_keys_text_names_the_prompt_count() {
        assert!(keys_prompt_text(2).starts_with("You will see 2 Keychain prompts."));
        assert!(keys_prompt_text(1).contains("1 Keychain prompt."));
        assert!(keys_prompt_text(1).ends_with("Click Allow."));
    }
}
