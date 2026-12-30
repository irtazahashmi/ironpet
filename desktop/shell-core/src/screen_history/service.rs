//! The thread that runs screen history for the current pairing. The app calls `start` when a pairing is ready and `close` when it goes
//! away, as for the tool service. The switch is read from its file on every pass, so turning it off stops reading within a second and
//! drops what waited to be sent.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use super::server::{read_settings, ServerHost, ServerScreen};
use super::{decide, switch_is_on, switch_store, ActiveSpan, Capture, Decision, Host, Privacy, Runner, ScreenSource, SendError, Stats, SAME_COMPUTER_SERVER_CAPTURES};
use crate::client::Client;
use crate::device_tools::switch::pairing_key;
use crate::pairing::Pairing;

impl ScreenSource for Arc<dyn ScreenSource + Send + Sync> {
    fn trusted(&self) -> bool {
        (**self).trusted()
    }
    fn unavailable_reason(&self) -> Option<String> {
        (**self).unavailable_reason()
    }
    fn set_options(&self, ocr: bool) {
        (**self).set_options(ocr)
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
    fn send(&self, batch: &[Capture], spans: &[ActiveSpan]) -> Result<(), SendError> {
        (**self).send(batch, spans)
    }
}

/// What the Screen page shows.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Snapshot {
    /// The server's name as the page words it, empty without a pairing.
    pub server: String,
    /// There is a pairing and the server is on another computer: the switch row is drawn.
    pub offered: bool,
    /// The server is on this Windows or Linux computer, which cannot read windows. The app reads for it, and the server's own Screen
    /// capture switch is the switch, so the page draws no switch row but still shows what could not be read.
    pub same_computer_reads: bool,
    pub on: bool,
    pub decision_label: String,
    pub stats: Stats,
}

/// The words of the "On this computer" group on the Screen page.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GroupText {
    /// The row that stands in for the switch when the server is on this computer. `None` when the switch row is drawn.
    pub status: Option<String>,
    pub note: String,
    /// The apps that could not be read in the last hour.
    pub unreadable: Option<String>,
}

impl Snapshot {
    /// What the group says, or `None` when it is not drawn (a server on a Mac that captures for itself, or a system with no reader).
    /// The words name no Mac permission, so they fit Windows and Linux.
    pub fn group_text(&self, now: u64) -> Option<GroupText> {
        if !self.offered && !self.same_computer_reads {
            return None;
        }
        let reading = self.decision_label == "On";
        if self.offered {
            let mut note = format!("Screen history goes to {}.", self.server);
            if self.on {
                note.push(' ');
                note.push_str(&self.stats.summary(now));
            }
            let unreadable = if self.on { self.stats.unreadable_text(now) } else { None };
            return Some(GroupText { status: None, note, unreadable });
        }
        let status = if reading {
            format!("Reading the windows of this computer for {}.", self.server)
        } else {
            "Not reading. The Screen capture switch above is the switch for the windows of this computer.".to_string()
        };
        let note = if reading { self.stats.summary(now) } else { String::new() };
        Some(GroupText { status: Some(status), note, unreadable: if reading { self.stats.unreadable_text(now) } else { None } })
    }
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

    /// The system's reader. Without one the switch is never offered.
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
            shared.snapshot = Snapshot {
                server,
                offered: supported && !same,
                same_computer_reads: supported && same && !SAME_COMPUTER_SERVER_CAPTURES,
                on: !same && switch_is_on(&switch_store(&self.config_dir), pairing),
                ..Snapshot::default()
            };
        }
        let Some(source) = self.source.lock().unwrap_or_else(|e| e.into_inner()).clone() else { return };
        if same && SAME_COMPUTER_SERVER_CAPTURES {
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
    // A server on this computer is read for when its own Screen capture setting is on. That setting is the switch.
    let same = pairing.is_same_computer();
    let mut runner: Option<Runner<Arc<dyn ScreenSource + Send + Sync>, Box<dyn Host + Send>>> = None;
    let mut allows = same;
    let mut paused = false;
    let mut server = ServerScreen::default();
    let mut refreshed: Option<Instant> = None;
    let start = Instant::now();
    while !stop.load(Ordering::SeqCst) {
        let on = same || switch_is_on(&store, pairing);
        if on && refreshed.is_none_or(|at| at.elapsed() >= REFRESH) {
            refreshed = Some(Instant::now());
            // A server that does not answer keeps the last answer. Before the first one the app reads nothing.
            if let Ok(settings) = read_settings(&client) {
                // The voice agent's desktop tools apply the same list to what they read.
                crate::device_tools::desktop::privacy::remember_never_capture(&settings.excluded_apps);
                server = settings;
                source.set_options(server.ocr);
            }
            if !same {
                if let Ok(me) = client.device_me() {
                    allows = me.may_act();
                }
            }
            if let Ok(status) = client.screen_status() {
                paused = status.paused;
            }
            if let Some(runner) = runner.as_mut() {
                runner.privacy.set_excluded(&server.excluded_apps);
                runner.set_paused(paused);
            }
        }
        let decision = decide(same, on, true, allows && server.enabled);
        match decision {
            Decision::Capture => {
                let runner = runner.get_or_insert_with(|| {
                    let mut r = Runner::new(source.clone(), Box::new(ServerHost::new(Client::for_pairing(pairing))) as Box<dyn Host + Send>, Privacy::new(&server.excluded_apps));
                    r.set_paused(paused);
                    if let Some(power) = &power {
                        let (battery, low) = power();
                        r.set_power(battery, low);
                    }
                    r
                });
                let wall = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs());
                runner.tick(start.elapsed().as_secs_f64(), wall, &iso(wall));
                let stats = runner.stats();
                publish(shared, !same, "On", stats);
            }
            _ => {
                // Off: what waited is dropped, and nothing is read.
                runner = None;
                refreshed = if on { refreshed } else { None };
                let label = if same || !on { "Off" } else { "Waiting for the server to allow it" };
                publish(shared, on && !same, label, Stats::default());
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

    fn snapshot(offered: bool, same: bool, label: &str, on: bool) -> Snapshot {
        Snapshot {
            server: "Studio".into(),
            offered,
            same_computer_reads: same,
            on,
            decision_label: label.into(),
            stats: Stats {
                unreadable: vec![super::super::Unreadable { app_id: "paint.exe".into(), name: "Paint".into(), at: 1_800_000_000 }],
                ..Stats::default()
            },
        }
    }

    // S4, S7
    #[test]
    fn the_group_says_what_it_does_without_naming_a_mac_permission() {
        let now = 1_800_000_100;
        let another = snapshot(true, false, "On", true).group_text(now).unwrap();
        assert!(another.status.is_none());
        assert!(another.note.starts_with("Screen history goes to Studio."));
        assert_eq!(another.unreadable.as_deref(), Some("No text could be read from Paint in the last hour."));
        let here = snapshot(false, true, "On", false).group_text(now).unwrap();
        assert_eq!(here.status.as_deref(), Some("Reading the windows of this computer for Studio."));
        assert_eq!(here.unreadable.as_deref(), Some("No text could be read from Paint in the last hour."));
        let off = snapshot(false, true, "Off", false).group_text(now).unwrap();
        assert!(off.status.unwrap().contains("Screen capture switch above"));
        assert!(off.unreadable.is_none());
        assert!(snapshot(false, false, "Off", false).group_text(now).is_none(), "a Mac server captures for itself, so there is no group");
        for text in [another.note, here.status.unwrap_or_default(), another.unreadable.unwrap_or_default()] {
            assert!(!text.contains("Accessibility") && !text.contains("macOS"), "{text}");
        }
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
        assert!(!near.offered, "no per-pairing switch is offered for a server on this computer");
        // S7: a server on this Mac captures for itself. A server on this Windows or Linux computer is read for, with its own switch.
        assert_eq!(near.same_computer_reads, !SAME_COMPUTER_SERVER_CAPTURES);
        assert!(!near.on);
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

    /// A source that counts every call, so a test can say the app asked it nothing.
    #[derive(Default)]
    struct Counting(std::sync::atomic::AtomicUsize);

    impl ScreenSource for Counting {
        fn trusted(&self) -> bool {
            self.0.fetch_add(1, Ordering::SeqCst);
            true
        }
        fn locked(&self) -> bool {
            self.0.fetch_add(1, Ordering::SeqCst);
            false
        }
        fn frontmost(&self) -> Option<super::super::FrontApp> {
            self.0.fetch_add(1, Ordering::SeqCst);
            None
        }
        fn front_title(&self) -> Option<String> {
            self.0.fetch_add(1, Ordering::SeqCst);
            None
        }
        fn input_ages(&self) -> super::super::InputAges {
            self.0.fetch_add(1, Ordering::SeqCst);
            Default::default()
        }
        fn read_focused_window(&self, _: &super::super::FrontApp) -> Option<super::super::WindowRead> {
            self.0.fetch_add(1, Ordering::SeqCst);
            None
        }
    }

    impl ScreenSource for Arc<Counting> {
        fn trusted(&self) -> bool {
            (**self).trusted()
        }
        fn locked(&self) -> bool {
            (**self).locked()
        }
        fn frontmost(&self) -> Option<super::super::FrontApp> {
            (**self).frontmost()
        }
        fn front_title(&self) -> Option<String> {
            (**self).front_title()
        }
        fn input_ages(&self) -> super::super::InputAges {
            (**self).input_ages()
        }
        fn read_focused_window(&self, app: &super::super::FrontApp) -> Option<super::super::WindowRead> {
            (**self).read_focused_window(app)
        }
    }

    // S2
    #[test]
    fn a_feature_that_was_never_turned_on_reads_nothing() {
        let dir = tempfile::tempdir().unwrap();
        let service = ScreenHistoryService::new(dir.path());
        let counting = Arc::new(Counting::default());
        service.set_source(Arc::new(counting.clone()));
        // Another computer with the per-pairing switch off, and a server on this computer whose Screen capture setting cannot be read.
        for url in ["https://192.0.2.10:47900", "http://127.0.0.1:1"] {
            service.start(&pairing(url));
            std::thread::sleep(Duration::from_millis(2500));
            assert_eq!(counting.0.load(Ordering::SeqCst), 0, "{url}: the source was not asked for a window");
            assert!(!service.snapshot().stats.running);
        }
        service.close();
    }
}
