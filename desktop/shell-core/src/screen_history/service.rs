//! The thread that runs screen history for the current pairing. The app calls `start` when a pairing is ready and `close` when it goes
//! away, as for the tool service. The switch is read from its file on every pass, so turning it off stops reading within a second and
//! drops what waited to be sent.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use super::server::{read_settings, ServerHost, ServerScreen};
use super::{decide, switch_is_on, switch_store, Capture, Decision, Host, Privacy, Runner, ScreenSource, SendError, Stats};
use crate::client::Client;
use crate::device_tools::switch::pairing_key;
use crate::pairing::Pairing;

impl ScreenSource for Arc<dyn ScreenSource + Send + Sync> {
    fn trusted(&self) -> bool {
        (**self).trusted()
    }
    fn locked(&self) -> bool {
        (**self).locked()
    }
    fn frontmost(&self) -> Option<super::FrontApp> {
        (**self).frontmost()
    }
    fn front_title(&self) -> Option<String> {
        (**self).front_title()
    }
    fn input_ages(&self) -> super::InputAges {
        (**self).input_ages()
    }
    fn read_focused_window(&self, app: &super::FrontApp) -> Option<super::WindowRead> {
        (**self).read_focused_window(app)
    }
}

impl Host for Box<dyn Host + Send> {
    fn send(&self, batch: &[Capture]) -> Result<(), SendError> {
        (**self).send(batch)
    }
}

/// What the Screen page shows.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Snapshot {
    /// The server's name as the page words it, empty without a pairing.
    pub server: String,
    /// There is a pairing and the server is on another computer: the switch row is drawn.
    pub offered: bool,
    pub on: bool,
    pub decision_label: String,
    pub stats: Stats,
}

#[derive(Default)]
struct Shared {
    snapshot: Snapshot,
    key: Option<String>,
    server: String,
    same_computer: bool,
}

struct Running {
    stop: Arc<AtomicBool>,
}

pub struct ScreenHistoryService {
    config_dir: PathBuf,
    shared: Arc<Mutex<Shared>>,
    source: Mutex<Option<Arc<dyn ScreenSource + Send + Sync>>>,
    power: Mutex<Option<Arc<dyn Fn() -> (bool, bool) + Send + Sync>>>,
    running: Mutex<Option<Running>>,
}

pub fn global() -> &'static Arc<ScreenHistoryService> {
    static GLOBAL: OnceLock<Arc<ScreenHistoryService>> = OnceLock::new();
    GLOBAL.get_or_init(|| {
        let dir = crate::pairing::PairingStore::default_path().and_then(|p| p.parent().map(Path::to_path_buf)).unwrap_or_else(|| PathBuf::from("."));
        Arc::new(ScreenHistoryService::new(&dir))
    })
}

impl ScreenHistoryService {
    pub fn new(config_dir: &Path) -> Self {
        Self { config_dir: config_dir.to_path_buf(), shared: Arc::default(), source: Mutex::new(None), power: Mutex::new(None), running: Mutex::new(None) }
    }

    /// The system's reader. Without one (Windows, Linux) the switch is never offered.
    pub fn set_source(&self, source: Arc<dyn ScreenSource + Send + Sync>) {
        *self.source.lock().unwrap_or_else(|e| e.into_inner()) = Some(source);
    }

    /// Answers `(on battery, Low Power Mode)`.
    pub fn set_power(&self, power: Arc<dyn Fn() -> (bool, bool) + Send + Sync>) {
        *self.power.lock().unwrap_or_else(|e| e.into_inner()) = Some(power);
    }

    pub fn supported(&self) -> bool {
        self.source.lock().unwrap_or_else(|e| e.into_inner()).is_some()
    }

    pub fn snapshot(&self) -> Snapshot {
        self.shared.lock().unwrap_or_else(|e| e.into_inner()).snapshot.clone()
    }

    /// The switch of the Screen page. Only this and a test write the file.
    pub fn set_switch(&self, on: bool) -> std::io::Result<()> {
        let key = self.shared.lock().unwrap_or_else(|e| e.into_inner()).key.clone();
        let Some(key) = key else { return Err(std::io::Error::other("there is no pairing to turn this on for")) };
        let written = switch_store(&self.config_dir).set(&key, on);
        let mut shared = self.shared.lock().unwrap_or_else(|e| e.into_inner());
        shared.snapshot.on = on && written.is_ok();
        written
    }

    pub fn close(&self) {
        if let Some(running) = self.running.lock().unwrap_or_else(|e| e.into_inner()).take() {
            running.stop.store(true, Ordering::SeqCst);
        }
        *self.shared.lock().unwrap_or_else(|e| e.into_inner()) = Shared::default();
    }

    pub fn start(&self, pairing: &Pairing) {
        self.close();
        let same = pairing.is_same_computer();
        let server = crate::device_tools::service::server_label(pairing);
        let key = pairing_key(pairing);
        let supported = self.supported();
        {
            let mut shared = self.shared.lock().unwrap_or_else(|e| e.into_inner());
            shared.key = key;
            shared.server = server.clone();
            shared.same_computer = same;
            shared.snapshot = Snapshot { server, offered: supported && !same, on: switch_is_on(&switch_store(&self.config_dir), pairing), ..Snapshot::default() };
        }
        let Some(source) = self.source.lock().unwrap_or_else(|e| e.into_inner()).clone() else { return };
        if same {
            return;
        }
        let stop = Arc::new(AtomicBool::new(false));
        *self.running.lock().unwrap_or_else(|e| e.into_inner()) = Some(Running { stop: stop.clone() });
        let (pairing, shared, dir) = (pairing.clone(), self.shared.clone(), self.config_dir.clone());
        let power = self.power.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let _ = std::thread::Builder::new().name("screen-history".into()).spawn(move || run(&pairing, &dir, source, power, &stop, &shared));
    }
}

/// How often the server's settings and this device's rights are read again.
const REFRESH: Duration = Duration::from_secs(60);

fn run(
    pairing: &Pairing,
    dir: &Path,
    source: Arc<dyn ScreenSource + Send + Sync>,
    power: Option<Arc<dyn Fn() -> (bool, bool) + Send + Sync>>,
    stop: &AtomicBool,
    shared: &Mutex<Shared>,
) {
    let client = Client::for_pairing(pairing);
    let store = switch_store(dir);
    let mut runner: Option<Runner<Arc<dyn ScreenSource + Send + Sync>, Box<dyn Host + Send>>> = None;
    let mut allows = false;
    let mut server = ServerScreen::default();
    let mut refreshed: Option<Instant> = None;
    let start = Instant::now();
    while !stop.load(Ordering::SeqCst) {
        let on = switch_is_on(&store, pairing);
        if on && refreshed.is_none_or(|at| at.elapsed() >= REFRESH) {
            refreshed = Some(Instant::now());
            // A server that does not answer keeps the last answer. Before the first one the app reads nothing.
            if let Ok(settings) = read_settings(&client) {
                server = settings;
            }
            if let Ok(me) = client.device_me() {
                allows = me.may_act();
            }
            if let Some(runner) = runner.as_mut() {
                runner.privacy.set_excluded(&server.excluded_apps);
            }
        }
        let decision = decide(false, on, true, allows && server.enabled);
        match decision {
            Decision::Capture => {
                let runner = runner.get_or_insert_with(|| {
                    let mut r = Runner::new(source.clone(), Box::new(ServerHost::new(Client::for_pairing(pairing))) as Box<dyn Host + Send>, Privacy::new(&server.excluded_apps));
                    if let Some(power) = &power {
                        let (battery, low) = power();
                        r.set_power(battery, low);
                    }
                    r
                });
                let wall = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs());
                runner.tick(start.elapsed().as_secs_f64(), wall, &iso(wall));
                let stats = runner.stats();
                publish(shared, on, "On", stats);
            }
            _ => {
                // Off: what waited is dropped, and nothing is read.
                runner = None;
                refreshed = if on { refreshed } else { None };
                let label = if on { "Waiting for the server to allow it" } else { "Off" };
                publish(shared, on, label, Stats::default());
            }
        }
        std::thread::sleep(Duration::from_secs(1));
    }
}

fn publish(shared: &Mutex<Shared>, on: bool, label: &str, stats: Stats) {
    let mut shared = shared.lock().unwrap_or_else(|e| e.into_inner());
    shared.snapshot.on = on;
    shared.snapshot.decision_label = label.to_string();
    shared.snapshot.stats = stats;
}

/// `2027-01-15T08:00:00Z` for seconds since 1970.
pub fn iso(seconds: u64) -> String {
    use chrono::TimeZone;
    chrono::Utc.timestamp_opt(seconds as i64, 0).single().map_or_else(String::new, |t| t.format("%Y-%m-%dT%H:%M:%SZ").to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn seconds_since_1970_read_as_iso() {
        assert_eq!(iso(1_800_000_000), "2027-01-15T08:00:00Z");
    }

    fn pairing(url: &str) -> Pairing {
        Pairing { base_url: url.into(), token: "tok-123456".into(), device_id: "dev".into(), node_id: None, host_name: Some("Studio".into()), fingerprint: None, pairing_id: Some("p1".into()) }
    }

    #[test]
    fn the_switch_row_is_offered_only_for_a_server_on_another_computer_and_starts_off() {
        let dir = tempfile::tempdir().unwrap();
        let service = ScreenHistoryService::new(dir.path());
        struct Nothing;
        impl ScreenSource for Nothing {
            fn trusted(&self) -> bool { false }
            fn locked(&self) -> bool { false }
            fn frontmost(&self) -> Option<super::super::FrontApp> { None }
            fn front_title(&self) -> Option<String> { None }
            fn input_ages(&self) -> super::super::InputAges { Default::default() }
            fn read_focused_window(&self, _: &super::super::FrontApp) -> Option<super::super::WindowRead> { None }
        }
        service.set_source(Arc::new(Nothing));
        service.start(&pairing("http://127.0.0.1:47800"));
        let near = service.snapshot();
        assert!(!near.offered, "a server on this computer captures for itself");
        service.start(&pairing("https://192.0.2.10:47900"));
        let far = service.snapshot();
        assert!(far.offered && !far.on);
        service.set_switch(true).unwrap();
        assert!(service.snapshot().on);
        service.close();
        // The same pairing starts again and finds the switch on, and a new pairing finds it off.
        service.start(&pairing("https://192.0.2.10:47900"));
        assert!(service.snapshot().on);
        let mut other = pairing("https://192.0.2.10:47900");
        other.pairing_id = Some("p2".into());
        service.start(&other);
        assert!(!service.snapshot().on);
        service.close();
    }
}
