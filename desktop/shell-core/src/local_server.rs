//! The server this app started, as the app holds it while it runs: the start-up, the supervisor, the phone front, the quit and the
//! switch to another computer. The decisions are in `bundled_server`. No GUI code.

use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use crate::bundled_server::{
    self as bs, Binaries, FrontAction, FrontFile, FrontRetry, LogDedupe, PhoneAnswer, Plain, Screen, StartFrom, Started, Supervisor, SystemIo, Tick,
    Unusable,
};
use crate::desktop_settings::SettingsStore;
use crate::pairing::{Pairing, PairingStore};

/// What the start-up found.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Boot {
    /// The pairing names another computer, or the app has no server program. Nothing started.
    NotLocal,
    /// The server answers. `link` pairs on the first start. `backup` is the folder of the backup it made.
    Running { link: Option<String>, backup: Option<String> },
    Screen(Screen),
}

/// Something the supervisor tells the app.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    /// A restart stopped with a status that has a window.
    Screen(Screen),
    /// Five starts in five minutes did not keep the server up.
    GaveUp { log: PathBuf },
    /// The supervisor looked at the phone front and its status changed.
    Front(FrontStatus),
}

/// What the phone front does now.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FrontStatus {
    Off,
    Listening { address: String, port: u16 },
    Failed(String),
}

/// What `with_patience` found: the work finished in time, or it still runs.
pub enum Patient<T> {
    Done(T),
    Pending(Pending<T>),
}

/// Work that runs on its own thread after the caller stopped waiting.
pub struct Pending<T>(std::sync::mpsc::Receiver<T>);

impl<T> Pending<T> {
    /// Blocks until the work ends. `None` when its thread died without a result.
    pub fn wait(self) -> Option<T> {
        self.0.recv().ok()
    }
}

/// Runs `work` on a thread and waits at most `patience` for its result. The work goes on after that, and `Pending::wait` takes
/// its result.
pub fn with_patience<T: Send + 'static>(patience: Duration, work: impl FnOnce() -> T + Send + 'static) -> Patient<T> {
    let (tx, rx) = std::sync::mpsc::channel();
    let spawned = std::thread::Builder::new().name("ironpet.boot".into()).spawn(move || {
        let _ = tx.send(work());
    });
    if spawned.is_err() {
        // No thread, no result: `Pending::wait` answers `None` at once.
        return Patient::Pending(Pending(std::sync::mpsc::channel().1));
    }
    match rx.recv_timeout(patience) {
        Ok(result) => Patient::Done(result),
        Err(_) => Patient::Pending(Pending(rx)),
    }
}

pub struct Local {
    /// False while the pairing names another computer: nothing starts and the supervisor idles.
    enabled: AtomicBool,
    started_supervisor: AtomicBool,
    tls_folder: Mutex<Option<PathBuf>>,
    binaries: Binaries,
    /// The pairing's token after the first good read, so the retry loop does not open the Keychain every few seconds.
    token: Mutex<TokenCache>,
    /// One apply at a time: the Settings page and the supervisor both apply the front.
    front_lock: Mutex<()>,
    front_log: Mutex<LogDedupe>,
    /// The remembered front did not bind (its address is gone, Tailscale is not up yet). The next try uses the detected address.
    remembered_failed: AtomicBool,
}

#[derive(Default)]
struct TokenCache {
    token: Option<String>,
    /// The token got an answer from the server once. Only then is a 401 a reason to read the Keychain again.
    worked: bool,
}

static LOCAL: OnceLock<Arc<Local>> = OnceLock::new();

pub fn local() -> &'static Arc<Local> {
    LOCAL.get_or_init(|| {
        let var = |name: &str| std::env::var_os(name).filter(|v| !v.is_empty());
        let binaries = bs::locate(&var, std::env::current_exe().ok().as_deref());
        Arc::new(Local {
            enabled: AtomicBool::new(true),
            started_supervisor: AtomicBool::new(false),
            tls_folder: Mutex::new(None),
            binaries,
            token: Mutex::new(TokenCache::default()),
            front_lock: Mutex::new(()),
            front_log: Mutex::new(LogDedupe::default()),
            remembered_failed: AtomicBool::new(false),
        })
    })
}

struct Paths {
    pairing_file: PathBuf,
    config_dir: PathBuf,
    data_folder: PathBuf,
}

fn paths() -> Option<Paths> {
    let pairing_file = PairingStore::default_path()?;
    let config_dir = pairing_file.parent()?.to_path_buf();
    Some(Paths { pairing_file, config_dir, data_folder: bs::data_folder()? })
}

/// Where the server's output goes. Before the first open of an existing folder that is the app's own folder.
fn log_file(paths: &Paths) -> PathBuf {
    if bs::is_first_open_of_existing_folder(&paths.data_folder) { paths.config_dir.join("host.log") } else { paths.data_folder.join("host.log") }
}

fn stored_pairing(file: &std::path::Path) -> Option<Pairing> {
    PairingStore::system(file).load().ok().flatten()
}

impl Local {
    /// Whether this computer holds a server program the app can start.
    pub fn has_server(&self) -> bool {
        self.binaries.server.is_some()
    }

    fn port(&self, paths: &Paths) -> u16 {
        let env = std::env::var("IRONPET_PORT").ok();
        bs::api_port(env.as_deref(), bs::pairing_base_url(&paths.pairing_file).as_deref())
    }

    /// The server's `host.log`, for the window that says the server is still starting.
    pub fn log_path(&self) -> Option<PathBuf> {
        paths().map(|p| log_file(&p))
    }

    /// Whether the macOS take-over screen comes first: the Swift app's folder holds data the server has not opened yet.
    pub fn needs_takeover(&self) -> bool {
        cfg!(target_os = "macos")
            && paths().is_some_and(|p| {
                bs::wants_local_server(bs::pairing_base_url(&p.pairing_file).as_deref()) && bs::is_first_open_of_existing_folder(&p.data_folder)
            })
    }

    /// Starts or finds the server when the pairing allows it. With `takeover_confirmed` false, a first open of the Swift app's folder
    /// returns the take-over screen and starts nothing.
    pub fn boot(&self, takeover_confirmed: bool) -> Boot {
        self.boot_with(takeover_confirmed, bs::START_ATTEMPTS)
    }

    /// `boot` with the number of times a server that stops at its start is launched. The supervisor passes 1: it counts its own
    /// starts (five in five minutes).
    pub fn boot_with(&self, takeover_confirmed: bool, attempts: u32) -> Boot {
        *self.token.lock().unwrap_or_else(|e| e.into_inner()) = TokenCache::default();
        let Some(paths) = paths() else { return Boot::NotLocal };
        let base = bs::pairing_base_url(&paths.pairing_file);
        if !bs::wants_local_server(base.as_deref()) {
            self.enabled.store(false, Ordering::SeqCst);
            return Boot::NotLocal;
        }
        let Some(server_exe) = self.binaries.server.clone() else {
            self.enabled.store(false, Ordering::SeqCst);
            return Boot::NotLocal;
        };
        self.enabled.store(true, Ordering::SeqCst);
        if !takeover_confirmed && self.needs_takeover() {
            return Boot::Screen(Screen::TakeOver);
        }
        let first_open = bs::is_first_open_of_existing_folder(&paths.data_folder);
        let pairing_file_exists = paths.pairing_file.exists();
        let token = stored_pairing(&paths.pairing_file).map(|p| p.token);
        let plain = Plain {
            server_exe,
            port: self.port(&paths),
            pairing_file_exists,
            // A first open of an existing folder writes nothing in it before the backup is made, not even a log.
            log_dir: if first_open { paths.config_dir.clone() } else { paths.data_folder.clone() },
            data_folder: paths.data_folder.clone(),
            config_dir: paths.config_dir.clone(),
            attempts,
            app_version: bs::APP_VERSION.to_string(),
            app_build: bs::APP_BUILD.map(str::to_string),
            bundled_schema: bs::BUNDLED_SCHEMA.and_then(|s| s.parse().ok()),
        };
        match bs::start_server(&plain, &SystemIo { token }) {
            Started::Running { link, backup, tls_folder, .. } => {
                *self.tls_folder.lock().unwrap_or_else(|e| e.into_inner()) = tls_folder;
                Boot::Running { link, backup }
            }
            Started::Screen(screen) => Boot::Screen(screen),
        }
    }

    /// Looks at the server once a second while the app runs and starts it again when it did not answer for 3 seconds.
    pub fn supervise(self: &Arc<Self>, on_event: impl Fn(Event) + Send + 'static) {
        if self.started_supervisor.swap(true, Ordering::SeqCst) {
            return;
        }
        let this = self.clone();
        let _ = std::thread::Builder::new().name("ironpet.supervisor".into()).spawn(move || {
            let mut supervisor = Supervisor::default();
            let mut retry = FrontRetry::default();
            let mut last_front: Option<FrontStatus> = None;
            let mut was_enabled = true;
            loop {
                std::thread::sleep(Duration::from_secs(1));
                let enabled = this.enabled.load(Ordering::SeqCst);
                if enabled && !was_enabled {
                    supervisor.reset();
                    retry.reset();
                }
                was_enabled = enabled;
                let Some(paths) = paths().filter(|_| enabled) else { continue };
                let alive = bs::port_is_open(this.port(&paths));
                match supervisor.observe(Instant::now(), alive) {
                    Tick::Idle => {}
                    Tick::Restart => match this.boot_with(true, 1) {
                        Boot::Screen(screen) => {
                            on_event(Event::Screen(screen));
                            this.started_supervisor.store(false, Ordering::SeqCst);
                            return;
                        }
                        // The front is looked at below, at once.
                        Boot::Running { .. } | Boot::NotLocal => retry.reset(),
                    },
                    Tick::GiveUp => {
                        on_event(Event::GaveUp { log: log_file(&paths) });
                    }
                }
                let now = Instant::now();
                if retry.is_due(now) {
                    let switch = SettingsStore::new(paths.config_dir.join("desktop-settings.json")).load().remote_enabled;
                    let (status, settled) = this.apply_front_settled(switch);
                    retry.applied(Instant::now(), settled);
                    if last_front.as_ref() != Some(&status) {
                        last_front = Some(status.clone());
                        on_event(Event::Front(status));
                    }
                }
            }
        });
    }

    /// Starts, restarts or stops the phone front to match the server's `phone` answer and this app's switch. The front is its own
    /// detached process: it keeps running when the app quits. A front that listens is never replaced by a worse one when the answer
    /// is unusable; see `bundled_server::front_decision`.
    pub fn apply_front(&self, switch: bool) -> FrontStatus {
        self.apply_front_settled(switch).0
    }

    /// `apply_front` and whether the next look can wait: true after a usable answer with a front that listens.
    fn apply_front_settled(&self, switch: bool) -> (FrontStatus, bool) {
        let _one_at_a_time = self.front_lock.lock().unwrap_or_else(|e| e.into_inner());
        let Some(paths) = paths() else { return (FrontStatus::Off, true) };
        let front = FrontFile::new(&paths.config_dir);
        let log = paths.config_dir.join("front.log");
        // The pairing file names the computer without opening the token store, so a Keychain error never reads as "no pairing".
        let same_computer = bs::pairing_base_url(&paths.pairing_file).is_some_and(|base| crate::pairing::base_is_same_computer(&base));
        if !same_computer {
            front.stop();
            self.log_front(&log, "front stopped: the pairing is not with this computer");
            return (FrontStatus::Off, true);
        }
        let port = self.port(&paths);
        let Some(upstream) = port.checked_add(1) else { return (FrontStatus::Off, true) };
        let answer = self.ask_server(&paths, port);
        let reason = match &answer {
            PhoneAnswer::Usable(_) => None,
            PhoneAnswer::Unusable(why) => Some(why.reason()),
        };
        let usable = reason.is_none();
        let settings_store = SettingsStore::new(paths.config_dir.join("desktop-settings.json"));
        let settings = settings_store.load();
        if usable {
            self.remembered_failed.store(false, Ordering::SeqCst);
        }
        let remembered = settings.remembered_front().filter(|_| !self.remembered_failed.load(Ordering::SeqCst));
        let tls = self.tls_folder.lock().unwrap_or_else(|e| e.into_inner()).clone().unwrap_or_else(|| paths.data_folder.join("tls"));
        let detected = lan_address();
        let front_port = pick_front_port(std::env::var("IRONPET_FRONT_PORT").ok().as_deref(), settings.front_port, port);
        let fallback = bs::front_plan(None, switch, cfg!(target_os = "macos"), detected, port, front_port, tls.clone());
        let running = front.running();
        let why = reason.map(|r| format!("; {r}")).unwrap_or_default();
        match bs::front_decision(&answer, switch, running.is_some(), remembered.as_ref(), fallback, upstream, &tls) {
            FrontAction::Stop => {
                front.stop();
                self.log_front(&log, &format!("front stopped: nothing to listen on{why}"));
                (FrontStatus::Off, usable)
            }
            FrontAction::Keep => {
                let args = running.map(|(_, args)| args).unwrap_or_default();
                let status = match bs::listen_of_args(&args) {
                    Some(listen) if wait_listening(listen) => {
                        self.log_front(&log, &format!("kept the running front on {listen}{why}"));
                        listening(listen, detected)
                    }
                    other => {
                        let shown = other.map(|l| l.to_string()).unwrap_or_else(|| "an unknown address".into());
                        self.log_front(&log, &format!("the running front does not listen on {shown}{why}"));
                        FrontStatus::Failed(format!("The phone front did not listen on {shown}. See front.log in {}.", paths.config_dir.display()))
                    }
                };
                let settled = usable && matches!(status, FrontStatus::Listening { .. });
                (status, settled)
            }
            FrontAction::Start(plan, from) => {
                let Some(exe) = self.binaries.front.clone() else {
                    return (FrontStatus::Failed("This app has no ironpet-front next to it.".into()), false);
                };
                if let Err(e) = front.ensure(&exe, &plan, &log) {
                    self.log_front(&log, &format!("cannot start the front on {}: {e}", plan.listen));
                    return (FrontStatus::Failed(format!("Cannot start the phone front: {e}")), false);
                }
                let source = match from {
                    StartFrom::Answer => "the server's answer",
                    StartFrom::Remembered => "the remembered answer",
                    StartFrom::Detected => "the address found on this computer",
                };
                if wait_listening(plan.listen) {
                    self.log_front(&log, &format!("front on {} from {source}{why}", plan.listen));
                    if let PhoneAnswer::Usable(answered) = &answer {
                        if settings.remembered_front().as_ref() != Some(answered) {
                            settings_store.update(|s| s.remember_front(answered));
                        }
                    }
                    (listening(plan.listen, detected), from == StartFrom::Answer)
                } else {
                    if from == StartFrom::Remembered {
                        self.remembered_failed.store(true, Ordering::SeqCst);
                    }
                    self.log_front(&log, &format!("the front on {} from {source} did not listen{why}", plan.listen));
                    (FrontStatus::Failed(format!("The phone front did not listen on {}. See front.log in {}.", plan.listen, paths.config_dir.display())), false)
                }
            }
        }
    }

    /// `GET /v1/server` with the cached token. A 401 reads the Keychain again only when the token worked before.
    fn ask_server(&self, paths: &Paths, port: u16) -> PhoneAnswer {
        let token = match self.cached_token(paths) {
            Ok(token) => token,
            Err(why) => return PhoneAnswer::Unusable(why),
        };
        let mut answer = bs::phone_answer(port, &token);
        if matches!(answer, PhoneAnswer::Unusable(Unusable::Unauthorized)) {
            let worked = {
                let mut cache = self.token.lock().unwrap_or_else(|e| e.into_inner());
                std::mem::take(&mut *cache).worked
            };
            if worked {
                if let Ok(fresh) = self.cached_token(paths) {
                    answer = bs::phone_answer(port, &fresh);
                }
            }
        }
        if matches!(answer, PhoneAnswer::Usable(_) | PhoneAnswer::Unusable(Unusable::PhoneMissing | Unusable::PhoneDisabled | Unusable::NoAddress)) {
            self.token.lock().unwrap_or_else(|e| e.into_inner()).worked = true;
        }
        answer
    }

    fn cached_token(&self, paths: &Paths) -> Result<String, Unusable> {
        let mut cache = self.token.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(token) = &cache.token {
            return Ok(token.clone());
        }
        match PairingStore::system(&paths.pairing_file).load() {
            Ok(Some(pairing)) => {
                cache.token = Some(pairing.token.clone());
                Ok(pairing.token)
            }
            Ok(None) => Err(Unusable::PairingStore("the store holds no token".into())),
            Err(e) => Err(Unusable::PairingStore(e.to_string())),
        }
    }

    /// One timestamped line in `front.log`, only when it differs from the last one.
    fn log_front(&self, file: &std::path::Path, line: &str) {
        if !self.front_log.lock().unwrap_or_else(|e| e.into_inner()).is_new(line) {
            return;
        }
        use std::io::Write;
        if let Ok(mut out) = std::fs::OpenOptions::new().create(true).append(true).open(file) {
            let _ = writeln!(out, "ironpet: {} {line}", chrono::Local::now().format("%Y-%m-%d %H:%M:%S"));
        }
    }

    /// "Quit and stop the server": the server quits (its agent processes stop with it), then the front stops. The app quits after.
    pub fn quit_and_stop(&self) {
        // The supervisor must not start the server again while it quits.
        self.enabled.store(false, Ordering::SeqCst);
        let Some(paths) = paths() else { return };
        let pairing = stored_pairing(&paths.pairing_file);
        // A pairing with another computer starts nothing here, so its token never goes to the local port.
        if pairing.as_ref().is_some_and(|p| !p.is_same_computer()) {
            return;
        }
        let port = self.port(&paths);
        bs::quit_and_stop(pairing.as_ref(), port, &FrontFile::new(&paths.config_dir));
    }

    /// Before the pairing moves to another computer: the local server quits and is not started again. `old` is the pairing that still
    /// holds the local server's token.
    pub fn stop_for_switch(&self, old: Option<&Pairing>, new_base_url: &str) {
        if bs::wants_local_server(Some(new_base_url)) {
            return;
        }
        self.enabled.store(false, Ordering::SeqCst);
        let Some(paths) = paths() else { return };
        let port = self.port(&paths);
        if old.is_some_and(Pairing::is_same_computer) {
            bs::quit_and_stop(old, port, &FrontFile::new(&paths.config_dir));
        }
    }

    /// "Run IronPet on this computer" while the pairing names another computer: starts the bundled server as on a first start, pairs
    /// with the loopback link it prints and saves that pairing. The remote pairing stays until the new one is saved. When the start
    /// or the pairing fails, the server this call started is stopped again and the app keeps using the remote server. `before_save`
    /// runs when the new token works and before it is saved, as in `switch_server`.
    pub fn switch_to_local(&self, device_name: &str, before_save: impl FnOnce()) -> Result<Pairing, bs::LocalSwitchError> {
        let pair_error = |text: &str| bs::LocalSwitchError::Unavailable(text.to_string());
        let paths = paths().ok_or_else(|| pair_error("Cannot find the folder for the pairing file."))?;
        let server_exe = self.binaries.server.clone().ok_or_else(|| pair_error("This app has no server program next to it."))?;
        if bs::is_first_open_of_existing_folder(&paths.data_folder) {
            // Data of the Swift app that no backup protects yet: the take-over screen is the way in.
            return Err(bs::LocalSwitchError::Screen(Screen::TakeOver));
        }
        let port = self.port(&paths);
        let plain = Plain {
            server_exe,
            port,
            // The pairing file names another computer, so for this server it is a first start: it prints a fresh loopback link.
            pairing_file_exists: false,
            log_dir: paths.data_folder.clone(),
            data_folder: paths.data_folder.clone(),
            config_dir: paths.config_dir.clone(),
            attempts: bs::START_ATTEMPTS,
            app_version: bs::APP_VERSION.to_string(),
            app_build: bs::APP_BUILD.map(str::to_string),
            bundled_schema: bs::BUNDLED_SCHEMA.and_then(|s| s.parse().ok()),
        };
        let store = PairingStore::system(&paths.pairing_file);
        let front = FrontFile::new(&paths.config_dir);
        let result = bs::switch_to_local(
            &plain,
            // The token of the remote server never goes to the local port.
            &SystemIo { token: None },
            |link| {
                crate::server::switch_server(link, device_name, &store, Duration::from_secs(1), || {}, before_save)
                    .map(|switched| switched.pairing)
                    .map_err(|e| e.to_string())
            },
            || bs::quit_and_stop(None, port, &front),
        );
        self.enabled.store(result.is_ok(), Ordering::SeqCst);
        result
    }

    /// After a switch back to this computer: the server starts again and the supervisor watches it.
    pub fn resume_after_switch(&self) -> Boot {
        self.boot(true)
    }
}

/// The port of the front's own switch: `IRONPET_FRONT_PORT` first, then the port remembered from the server's phone answer, else two
/// after the API port.
pub fn pick_front_port(env: Option<&str>, remembered: Option<u16>, api_port: u16) -> u16 {
    env.and_then(|v| v.parse().ok()).or(remembered).unwrap_or(api_port.saturating_add(2))
}

/// The address found on this computer, as `ironpet-front` finds it.
pub fn lan_address() -> Option<std::net::IpAddr> {
    let socket = std::net::UdpSocket::bind(("0.0.0.0", 0)).ok()?;
    socket.connect(("192.0.2.1", 9)).ok()?;
    let ip = socket.local_addr().ok()?.ip();
    (!ip.is_loopback() && !ip.is_unspecified()).then_some(ip)
}

fn listening(listen: SocketAddr, detected: Option<std::net::IpAddr>) -> FrontStatus {
    let address = if listen.ip().is_unspecified() { detected.map(|i| i.to_string()).unwrap_or_else(|| "127.0.0.1".into()) } else { listen.ip().to_string() };
    FrontStatus::Listening { address, port: listen.port() }
}

fn wait_listening(addr: SocketAddr) -> bool {
    let target: SocketAddr = if addr.ip().is_unspecified() { ([127, 0, 0, 1], addr.port()).into() } else { addr };
    let deadline = Instant::now() + Duration::from_secs(3);
    while Instant::now() < deadline {
        if std::net::TcpStream::connect_timeout(&target, Duration::from_millis(300)).is_ok() {
            return true;
        }
        std::thread::sleep(Duration::from_millis(150));
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_front_port_is_the_environment_then_the_remembered_one_then_two_after_the_api_port() {
        assert_eq!(pick_front_port(Some("5000"), Some(47380), 7733), 5000);
        assert_eq!(pick_front_port(None, Some(47380), 7733), 47380);
        assert_eq!(pick_front_port(Some("x"), Some(47380), 7733), 47380, "a bad value is ignored");
        assert_eq!(pick_front_port(None, None, 7733), 7735);
    }

    #[test]
    fn work_that_ends_within_the_patience_gives_its_result() {
        assert!(matches!(with_patience(Duration::from_secs(5), || 7), Patient::Done(7)));
    }

    #[test]
    fn work_that_takes_longer_is_pending_and_keeps_running_to_its_result() {
        let (release, gate) = std::sync::mpsc::channel::<()>();
        let patient = with_patience(Duration::from_millis(50), move || {
            let _ = gate.recv();
            "late"
        });
        let Patient::Pending(pending) = patient else { panic!("expected pending") };
        release.send(()).unwrap();
        assert_eq!(pending.wait(), Some("late"));
    }

    #[test]
    fn work_that_panics_gives_no_result() {
        let Patient::Pending(pending) = with_patience(Duration::from_millis(500), || -> u8 { panic!("no result") }) else {
            panic!("expected pending")
        };
        assert_eq!(pending.wait(), None);
    }
}
