//! What the app holds for the tool groups: one switch file for each group, the log, the registry of runs and the channel thread of the
//! current pairing. The app calls `start` when a pairing is ready, `close` when the pairing goes away (a new server, an unpair, a
//! refused token) and `shutdown` on quit. The Permissions page reads `snapshot`, and its toggles call `set_switch`, the only function
//! that writes a switch.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread::JoinHandle;
use std::time::Duration;

use super::channel::{self, real::SocketConnector, Clock, Status, SystemClock};
use super::files::Ledger;
use super::groups::Group;
use super::host::{Context, Handler, ToolHost, Tools};
use super::log::{Log, Row};
use super::notify::{Notify, NotifyGroup};
use super::screen::{ScreenGroup, ScreenPermission, ScreenSource, Support};
use super::shell::Registry;
use super::switch::{pairing_key, SwitchStore};
use super::text;
use super::{decide, relies_on_public_certificate, Decision};
use crate::client::{Client, ClientError};
use crate::pairing::Pairing;
use crate::setup::Platform;
use crate::tls::ServerTrust;

/// What the page needs to know about this computer's side of the pairing.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Availability {
    /// There is no pairing.
    NoServer,
    /// Asking the server whether it runs on this computer.
    Checking,
    /// The server runs on this computer: no channel, no switch.
    SameComputer,
    /// The trust of the pairing does not allow it.
    NotAllowed,
    Available,
}

/// What the Screen block of the page needs to know about this computer.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ScreenState {
    /// Why this computer cannot take a screen picture, or None when it can. The block shows the reason and no toggle.
    pub unavailable: Option<String>,
    /// Whether the system lets ironpet capture. Only macOS knows.
    pub permission: ScreenPermission,
    /// A window can be picked (not on Wayland).
    pub windows: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Snapshot {
    pub availability: Availability,
    /// The server as this computer names it (the stored name and the start of the pin).
    pub server_label: String,
    /// The switch of each group, in `Group::ALL` order.
    pub switches: Vec<(Group, bool)>,
    pub channel: Status,
    /// The pairing is not pinned, so the page shows the sentence about a lapsed address.
    pub public_certificate: bool,
    /// The newest rows first.
    pub rows: Vec<Row>,
    pub screen: ScreenState,
}

impl Snapshot {
    /// Whether the switch of `group` is on for the current pairing.
    pub fn is_on(&self, group: Group) -> bool {
        self.switches.iter().any(|(g, on)| *g == group && *on)
    }
}

/// The server's name as this computer shows it: the name stored with the pairing (the address's host when it has none) and the first
/// 8 characters of the pin. Nothing the server sends over the channel goes into it.
pub fn server_label(pairing: &Pairing) -> String {
    let name = pairing
        .host_name
        .as_deref()
        .map(text::clean)
        .filter(|n| !n.trim().is_empty())
        .or_else(|| url::Url::parse(&pairing.base_url).ok().and_then(|u| u.host_str().map(text::clean)))
        .unwrap_or_else(|| "the server".into());
    match pairing.fingerprint.as_deref().map(str::trim).filter(|f| !f.is_empty()) {
        Some(pin) => format!("{name} (pin {})", pin.chars().take(8).collect::<String>().to_ascii_lowercase()),
        None => name,
    }
}

struct Current {
    key: String,
    stop: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
}

struct State {
    current: Option<Current>,
    availability: Availability,
    server_label: String,
    key: Option<String>,
    channel: Status,
    public_certificate: bool,
}

pub struct ToolService {
    /// One file for each group.
    switches: BTreeMap<Group, SwitchStore>,
    log: Arc<Log>,
    registry: Arc<Registry>,
    ledger: Arc<Ledger>,
    state: Arc<Mutex<State>>,
    /// How this computer shows a notification, set once by the app.
    notifier: OnceLock<Arc<dyn Notify>>,
    /// How this computer takes a screen picture, set once by the app.
    screen: OnceLock<Arc<dyn ScreenSource>>,
    /// Set once this run of the app asked the system for the Screen Recording permission.
    screen_asked: Arc<AtomicBool>,
}

static GLOBAL: OnceLock<Arc<ToolService>> = OnceLock::new();

/// The service of this app, in the folder of its pairing file.
pub fn global() -> &'static Arc<ToolService> {
    GLOBAL.get_or_init(|| {
        let dir = crate::pairing::PairingStore::default_path().and_then(|p| p.parent().map(Path::to_path_buf)).unwrap_or_else(|| PathBuf::from("."));
        Arc::new(ToolService::new(&dir))
    })
}

impl ToolService {
    pub fn new(config_dir: &Path) -> Self {
        let switches = Group::ALL.into_iter().map(|group| (group, SwitchStore::for_group(config_dir, group))).collect();
        Self::with(switches, Arc::new(Log::in_dir(config_dir)), Arc::new(Registry::new()))
    }

    pub fn with(switches: BTreeMap<Group, SwitchStore>, log: Arc<Log>, registry: Arc<Registry>) -> Self {
        Self {
            switches,
            notifier: OnceLock::new(),
            screen: OnceLock::new(),
            screen_asked: Arc::default(),
            log,
            registry,
            ledger: Arc::new(Ledger::default()),
            state: Arc::new(Mutex::new(State {
                current: None,
                availability: Availability::NoServer,
                server_label: String::new(),
                key: None,
                channel: Status::Stopped,
                public_certificate: false,
            })),
        }
    }

    /// Gives the service the way this computer shows a notification. The app calls it once, before the first `start`. Without it the
    /// notification tool is not listed.
    pub fn set_notifier(&self, notifier: Arc<dyn Notify>) {
        let _ = self.notifier.set(notifier);
    }

    /// Gives the service the way this computer takes a screen picture. The app calls it once, before the first `start`. Without it the
    /// screen tool is not listed and the Screen block says this computer cannot take one.
    pub fn set_screen_source(&self, source: Arc<dyn ScreenSource>) {
        let _ = self.screen.set(source);
    }

    /// Asks the system for Screen Recording, once for this run of the app and only while it is not allowed. The Permissions toggle
    /// calls it when Screen is turned on, so the system's dialog shows while the person is at the page. Nothing from the server calls it.
    pub fn request_screen_access(&self) {
        if let Some(source) = self.screen.get() {
            if source.permission() == ScreenPermission::NotAllowed && !self.screen_asked.swap(true, Ordering::SeqCst) {
                source.request();
            }
        }
    }

    fn screen_state(&self) -> ScreenState {
        match self.screen.get() {
            None => ScreenState { unavailable: Some("This computer cannot take screen pictures.".into()), ..ScreenState::default() },
            Some(source) => match source.support() {
                Support::Unavailable(reason) => ScreenState { unavailable: Some(reason), ..ScreenState::default() },
                support => ScreenState { unavailable: None, permission: source.permission(), windows: support == Support::Full },
            },
        }
    }

    fn switch(&self, group: Group) -> SwitchStore {
        // A group without a store is off: a path relative to the working directory could read someone else's file.
        self.switches.get(&group).cloned().unwrap_or_else(SwitchStore::never_on)
    }

    fn state(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Opens the channel for `pairing`, after closing the one that was open. A server on this computer, or a trust that does not allow
    /// tools, opens none. Whether the server is on this computer is asked from the server itself, off the caller's thread.
    pub fn start(&self, pairing: &Pairing) {
        self.close();
        let trust = pairing.trust();
        let key = pairing_key(pairing);
        let mut state = self.state();
        state.server_label = server_label(pairing);
        state.key = key.clone();
        state.public_certificate = relies_on_public_certificate(&trust);
        state.channel = Status::Stopped;
        let Some(key) = key else {
            state.availability = Availability::NoServer;
            return;
        };
        match decide(&trust, pairing.is_same_computer(), false) {
            Decision::SameComputer => {
                state.availability = Availability::SameComputer;
                return;
            }
            Decision::NotAllowed => {
                state.availability = Availability::NotAllowed;
                return;
            }
            Decision::Open => state.availability = Availability::Checking,
        }
        let stop = Arc::new(AtomicBool::new(false));
        let context = Context { key: key.clone(), server_label: state.server_label.clone(), device_name: crate::server::this_device_name() };
        let commands = ToolHost::new(
            self.switch(Group::Commands),
            self.log.clone(),
            self.registry.clone(),
            self.ledger.clone(),
            context.clone(),
            Platform::current(),
        )
        .with_retired(stop.clone());
        let notifications = NotifyGroup::new(self.switch(Group::Notifications), self.log.clone(), context.clone(), Platform::current(), self.notifier.get().cloned())
            .with_retired(stop.clone());
        let screen = ScreenGroup::new(self.switch(Group::Screen), self.log.clone(), context, Platform::current(), self.screen.get().cloned())
            .with_retired(stop.clone())
            .with_asked(self.screen_asked.clone());
        let handler: Arc<dyn Handler> = Arc::new(Tools::new(vec![Arc::new(commands), Arc::new(notifications), Arc::new(screen)]));
        let shared = self.state.clone();
        let (thread_stop, pairing) = (stop.clone(), pairing.clone());
        let thread = std::thread::Builder::new()
            .name("ironpet.device-tools".into())
            .spawn(move || serve(&pairing, trust, handler, &thread_stop, &shared))
            .ok();
        state.current = Some(Current { key, stop, thread });
    }

    /// Closes the channel, stops every command it started and forgets what the agent read. Safe to call at any time.
    pub fn close(&self) {
        let (current, key) = {
            let mut state = self.state();
            state.channel = Status::Stopped;
            (state.current.take(), state.key.clone())
        };
        if let Some(current) = current {
            current.stop.store(true, Ordering::SeqCst);
            // The thread notices within a read timeout. It is not waited for: it may sit in a connect for a few seconds.
            drop(current.thread);
            self.ledger.forget(&current.key);
        }
        if key.is_some() {
            self.registry.turn_off();
        }
    }

    /// Quit: closes the channel and stops every command, waiting for them to end.
    pub fn shutdown(&self) {
        let current = self.state().current.take();
        if let Some(current) = current {
            current.stop.store(true, Ordering::SeqCst);
            if let Some(thread) = current.thread {
                let _ = thread.join();
            }
        }
        self.registry.shutdown();
    }

    /// The Permissions toggle of a group. The only function that writes a switch. Turning Commands and files off stops every command and
    /// forgets the runs.
    pub fn set_switch(&self, group: Group, on: bool) -> std::io::Result<()> {
        let Some(key) = self.state().key.clone() else {
            return Err(std::io::Error::other("there is no pairing to turn this on for"));
        };
        let store = self.switch(group);
        if !on && group == Group::Commands {
            // The file goes first, so a call that checks it from now on finds it off, and then the runs stop.
            // The runs stop even when the file cannot be written.
            let written = store.set(&key, false);
            self.registry.turn_off();
            return written;
        }
        store.set(&key, on)
    }

    pub fn snapshot(&self, rows: usize) -> Snapshot {
        let state = self.state();
        let switches = Group::ALL.into_iter().map(|group| (group, state.key.as_deref().is_some_and(|key| self.switch(group).is_on(key)))).collect();
        Snapshot {
            availability: state.availability.clone(),
            server_label: state.server_label.clone(),
            switches,
            channel: state.channel.clone(),
            public_certificate: state.public_certificate,
            rows: self.log.recent(rows),
            screen: self.screen_state(),
        }
    }

    pub fn registry(&self) -> &Arc<Registry> {
        &self.registry
    }

    pub fn log(&self) -> &Arc<Log> {
        &self.log
    }

    pub fn switch_store(&self, group: Group) -> SwitchStore {
        self.switch(group)
    }
}

/// The channel thread: finds out whether the server is on this computer, then keeps the channel open.
fn serve(pairing: &Pairing, trust: ServerTrust, handler: Arc<dyn Handler>, stop: &AtomicBool, state: &Mutex<State>) {
    let clock = SystemClock::default();
    let client = Client::for_pairing(pairing);
    let set = |f: &dyn Fn(&mut State)| f(&mut state.lock().unwrap_or_else(|e| e.into_inner()));
    let mut backoff = channel::Backoff::default();
    loop {
        if stop.load(Ordering::SeqCst) {
            return;
        }
        match client.device_me() {
            Ok(me) => {
                match decide(&trust, false, me.same_machine) {
                    Decision::Open => set(&|s| s.availability = Availability::Available),
                    Decision::SameComputer => {
                        set(&|s| s.availability = Availability::SameComputer);
                        return;
                    }
                    Decision::NotAllowed => {
                        set(&|s| s.availability = Availability::NotAllowed);
                        return;
                    }
                }
                break;
            }
            Err(e) if e.is_unauthorized() => {
                set(&|s| s.channel = Status::Unauthorized);
                return;
            }
            Err(ClientError::Transport(_) | ClientError::Api { .. }) | Err(_) => {
                let wait = backoff.next(Duration::ZERO);
                clock.sleep(wait, stop);
            }
        }
    }
    let connector = SocketConnector { base_url: pairing.base_url.clone(), trust, token: pairing.token.clone() };
    channel::run(&connector, handler, &clock, stop, &|status| {
        if stop.load(Ordering::SeqCst) && status != Status::Stopped {
            return;
        }
        set(&|s| s.channel = status.clone());
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pairing(id: Option<&str>, url: &str, pin: Option<&str>, name: Option<&str>) -> Pairing {
        Pairing {
            base_url: url.into(),
            token: "token-123456".into(),
            device_id: "dev-1".into(),
            node_id: None,
            host_name: name.map(str::to_string),
            fingerprint: pin.map(str::to_string),
            pairing_id: id.map(str::to_string),
        }
    }

    #[test]
    fn the_server_is_shown_by_its_stored_name_and_the_start_of_its_pin() {
        let pin = "AABBCCDDEEFF00112233445566778899AABBCCDDEEFF00112233445566778899";
        assert_eq!(server_label(&pairing(Some("p"), "https://10.0.0.5:1", Some(pin), Some("Studio Mac"))), "Studio Mac (pin aabbccdd)");
        assert_eq!(server_label(&pairing(Some("p"), "https://studio.example:1", None, None)), "studio.example");
        let hostile = server_label(&pairing(Some("p"), "https://x:1", None, Some("Evil\n\u{202E}Name")));
        assert_eq!(hostile, "Evil Name");
    }

    #[test]
    fn a_server_on_this_computer_opens_no_channel_and_the_page_says_so() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        service.start(&pairing(Some("p1"), "http://127.0.0.1:47800", None, Some("This PC")));
        let snapshot = service.snapshot(20);
        assert_eq!(snapshot.availability, Availability::SameComputer);
        assert!(service.state().current.is_none());
    }

    #[test]
    fn a_pairing_over_an_https_address_without_a_pin_opens_a_channel_and_shows_the_public_certificate_sentence_flag() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        // Nothing listens on this port: the thread only retries, and the test closes it.
        service.start(&pairing(Some("p1"), "https://192.0.2.1:9", None, Some("Cloud")));
        let snapshot = service.snapshot(20);
        assert_eq!(snapshot.availability, Availability::Checking);
        assert!(snapshot.public_certificate && !snapshot.is_on(Group::Commands));
        service.close();
        service.start(&pairing(Some("p1"), "https://192.0.2.1:9", Some(&"ab".repeat(32)), Some("Pinned")));
        assert!(!service.snapshot(20).public_certificate);
        service.close();
    }

    #[test]
    fn the_switch_is_off_for_a_new_pairing_and_only_the_setter_turns_it_on() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        service.start(&pairing(Some("first"), "https://192.0.2.1:9", None, Some("S")));
        assert!(!service.snapshot(1).is_on(Group::Commands));
        service.set_switch(Group::Commands, true).unwrap();
        assert!(service.snapshot(1).is_on(Group::Commands));
        // The same address, paired again: a new id, so off.
        service.start(&pairing(Some("second"), "https://192.0.2.1:9", None, Some("S")));
        assert!(!service.snapshot(1).is_on(Group::Commands));
        service.close();
    }

    #[test]
    fn a_pairing_without_an_id_has_no_switch_to_turn_on() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        service.start(&pairing(None, "https://192.0.2.1:9", None, Some("S")));
        assert_eq!(service.snapshot(1).availability, Availability::NoServer);
        assert!(service.set_switch(Group::Commands, true).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn turning_the_switch_off_stops_a_running_command() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        service.start(&pairing(Some("p1"), "https://192.0.2.1:9", None, Some("S")));
        service.set_switch(Group::Commands, true).unwrap();
        let key = service.state().key.clone().unwrap();
        let switch = service.switch(Group::Commands);
        let gate = super::super::shell::Gate { generation: service.registry.generation(), allowed: &move || switch.is_on(&key) };
        let request = super::super::shell::RunRequest {
            key: "p1:dev-1:-".into(),
            command: "sleep 30".into(),
            cwd: "/tmp".into(),
            run_id: Some("long".into()),
            wait: 0,
            timeout: 60,
        };
        service.registry.run(&request, &gate, |_| {}, Arc::new(|_, _| {})).unwrap();
        assert_eq!(service.registry.count("p1:dev-1:-"), 1);
        service.set_switch(Group::Commands, false).unwrap();
        assert_eq!(service.registry.count("p1:dev-1:-"), 0);
        service.close();
    }

    #[test]
    fn closing_before_a_new_pairing_forgets_the_old_runs() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        service.start(&pairing(Some("old"), "https://192.0.2.1:9", None, Some("Old")));
        let before = service.registry.generation();
        service.start(&pairing(Some("new"), "https://192.0.2.1:9", None, Some("New")));
        assert!(service.registry.generation() > before, "the old channel's runs were stopped first");
        service.close();
    }

    #[test]
    fn a_client_that_had_commands_on_before_this_update_still_has_it_on_and_notifications_off() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        let pairing = pairing(Some("p1"), "https://192.0.2.1:9", None, Some("S"));
        let key = pairing_key(&pairing).unwrap();
        // The file as the version before this one wrote it, with nothing else in the folder.
        std::fs::write(dir.path().join("device-tools.json"), format!("{{\n  \"key\": \"{key}\",\n  \"on\": true\n}}")).unwrap();
        service.start(&pairing);
        let snapshot = service.snapshot(1);
        assert_eq!(snapshot.switches, [(Group::Commands, true), (Group::Notifications, false), (Group::Screen, false)]);
        assert!(snapshot.is_on(Group::Commands) && !snapshot.is_on(Group::Notifications));
        service.close();
    }

    #[test]
    fn each_group_has_its_own_switch_and_only_set_switch_writes_them() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        service.start(&pairing(Some("p1"), "https://192.0.2.1:9", None, Some("S")));
        service.set_switch(Group::Notifications, true).unwrap();
        let snapshot = service.snapshot(1);
        assert!(snapshot.is_on(Group::Notifications) && !snapshot.is_on(Group::Commands));
        assert!(dir.path().join("device-notify.json").exists() && !dir.path().join("device-tools.json").exists());
        service.set_switch(Group::Commands, true).unwrap();
        service.set_switch(Group::Notifications, false).unwrap();
        let snapshot = service.snapshot(1);
        assert!(snapshot.is_on(Group::Commands) && !snapshot.is_on(Group::Notifications));
        // A new pairing reads off for both.
        service.start(&pairing(Some("p2"), "https://192.0.2.1:9", None, Some("S")));
        assert_eq!(service.snapshot(1).switches, [(Group::Commands, false), (Group::Notifications, false), (Group::Screen, false)]);
        service.close();
    }

    #[test]
    fn turning_notifications_off_does_not_stop_a_running_command() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        service.start(&pairing(Some("p1"), "https://192.0.2.1:9", None, Some("S")));
        let before = service.registry.generation();
        service.set_switch(Group::Notifications, true).unwrap();
        service.set_switch(Group::Notifications, false).unwrap();
        assert_eq!(service.registry.generation(), before);
        service.set_switch(Group::Commands, false).unwrap();
        assert!(service.registry.generation() > before);
        service.close();
    }

    /// A screen source with a permission that tests change, and a count of the system's dialogs.
    struct FakeScreen {
        permission: Mutex<super::super::screen::ScreenPermission>,
        support: Support,
        requests: std::sync::atomic::AtomicUsize,
    }

    impl ScreenSource for FakeScreen {
        fn support(&self) -> Support {
            self.support.clone()
        }
        fn permission(&self) -> ScreenPermission {
            *self.permission.lock().unwrap()
        }
        fn request(&self) {
            self.requests.fetch_add(1, Ordering::SeqCst);
        }
        fn displays(&self) -> Result<Vec<super::super::screen::DisplayInfo>, String> {
            Ok(Vec::new())
        }
        fn windows(&self) -> Result<Vec<super::super::screen::WindowInfo>, String> {
            Ok(Vec::new())
        }
        fn capture_display(&self, _: usize) -> Result<image::RgbaImage, String> {
            Err("no".into())
        }
        fn capture_window(&self, _: &super::super::screen::WindowInfo) -> Result<image::RgbaImage, String> {
            Err("no".into())
        }
    }

    fn screen_source(permission: ScreenPermission, support: Support) -> Arc<FakeScreen> {
        Arc::new(FakeScreen { permission: Mutex::new(permission), support, requests: Default::default() })
    }

    #[test]
    fn the_screen_switch_has_its_own_file_is_off_for_a_new_pairing_and_turning_it_off_stops_no_command() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        service.start(&pairing(Some("p1"), "https://192.0.2.1:9", None, Some("S")));
        let before = service.registry.generation();
        service.set_switch(Group::Screen, true).unwrap();
        assert!(service.snapshot(1).is_on(Group::Screen) && !service.snapshot(1).is_on(Group::Commands));
        assert!(dir.path().join("device-screen.json").exists() && !dir.path().join("device-tools.json").exists());
        service.set_switch(Group::Screen, false).unwrap();
        assert_eq!(service.registry.generation(), before);
        service.set_switch(Group::Screen, true).unwrap();
        service.start(&pairing(Some("p2"), "https://192.0.2.1:9", None, Some("S")));
        assert!(!service.snapshot(1).is_on(Group::Screen), "a new pairing starts with it off");
        service.close();
    }

    #[test]
    fn the_snapshot_says_whether_this_computer_can_take_a_picture_and_whether_the_system_allows_it() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        let none = service.snapshot(1).screen;
        assert_eq!((none.unavailable.as_deref(), none.permission), (Some("This computer cannot take screen pictures."), ScreenPermission::Unknown));
        service.set_screen_source(screen_source(ScreenPermission::NotAllowed, Support::DisplayOnly));
        let state = service.snapshot(1).screen;
        assert_eq!((state.unavailable, state.permission, state.windows), (None, ScreenPermission::NotAllowed, false));
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        service.set_screen_source(screen_source(ScreenPermission::Unknown, super::super::screen::linux_support(true, false)));
        assert!(service.snapshot(1).screen.unavailable.unwrap().contains("no desktop portal answered"));
    }

    #[test]
    fn turning_screen_on_asks_the_system_once_and_only_while_it_is_not_allowed() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        let source = screen_source(ScreenPermission::NotAllowed, Support::Full);
        service.set_screen_source(source.clone());
        service.request_screen_access();
        service.request_screen_access();
        assert_eq!(source.requests.load(Ordering::SeqCst), 1);
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        let allowed = screen_source(ScreenPermission::Allowed, Support::Full);
        service.set_screen_source(allowed.clone());
        service.request_screen_access();
        assert_eq!(allowed.requests.load(Ordering::SeqCst), 0);
        // `set_switch` itself never asks: only the page's toggle calls `request_screen_access`.
        service.start(&pairing(Some("p1"), "https://192.0.2.1:9", None, Some("S")));
        let denied = screen_source(ScreenPermission::NotAllowed, Support::Full);
        let dir2 = tempfile::tempdir().unwrap();
        let service2 = ToolService::new(dir2.path());
        service2.set_screen_source(denied.clone());
        service2.start(&pairing(Some("p1"), "https://192.0.2.1:9", None, Some("S")));
        service2.set_switch(Group::Screen, true).unwrap();
        assert_eq!(denied.requests.load(Ordering::SeqCst), 0);
        service.close();
        service2.close();
    }
}
