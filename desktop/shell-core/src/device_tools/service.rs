//! What the app holds for "Commands and files": the switch file, the log, the registry of runs and the channel thread of the current
//! pairing. The app calls `start` when a pairing is ready, `close` when the pairing goes away (a new server, an unpair, a refused
//! token) and `shutdown` on quit. The Permissions page reads `snapshot`, and its toggle calls `set_switch`, the only function that
//! writes the switch.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread::JoinHandle;
use std::time::Duration;

use super::channel::{self, real::SocketConnector, Clock, Status, SystemClock};
use super::files::Ledger;
use super::host::{Context, ToolHost};
use super::log::{Log, Row};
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

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Snapshot {
    pub availability: Availability,
    /// The server as this computer names it (the stored name and the start of the pin).
    pub server_label: String,
    pub switch_on: bool,
    pub channel: Status,
    /// The pairing is not pinned, so the page shows the sentence about a lapsed address.
    pub public_certificate: bool,
    /// The newest rows first.
    pub rows: Vec<Row>,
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
    switch: SwitchStore,
    log: Arc<Log>,
    registry: Arc<Registry>,
    ledger: Arc<Ledger>,
    state: Arc<Mutex<State>>,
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
        Self::with(SwitchStore::in_dir(config_dir), Arc::new(Log::in_dir(config_dir)), Arc::new(Registry::new()))
    }

    pub fn with(switch: SwitchStore, log: Arc<Log>, registry: Arc<Registry>) -> Self {
        Self {
            switch,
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
        let handler: Arc<ToolHost> = Arc::new(ToolHost::new(
            self.switch.clone(),
            self.log.clone(),
            self.registry.clone(),
            self.ledger.clone(),
            Context { key: key.clone(), server_label: state.server_label.clone(), device_name: crate::server::this_device_name() },
            Platform::current(),
        ).with_retired(stop.clone()));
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

    /// The Permissions toggle. The only function that writes the switch. Turning it off stops every command and forgets the runs.
    pub fn set_switch(&self, on: bool) -> std::io::Result<()> {
        let Some(key) = self.state().key.clone() else {
            return Err(std::io::Error::other("there is no pairing to turn this on for"));
        };
        if !on {
            // The file goes first, so a call that checks it from now on finds it off, and then the runs stop.
            // The runs stop even when the file cannot be written.
            let written = self.switch.set(&key, false);
            self.registry.turn_off();
            return written;
        }
        self.switch.set(&key, true)
    }

    pub fn snapshot(&self, rows: usize) -> Snapshot {
        let state = self.state();
        let switch_on = state.key.as_deref().is_some_and(|key| self.switch.is_on(key));
        Snapshot {
            availability: state.availability.clone(),
            server_label: state.server_label.clone(),
            switch_on,
            channel: state.channel.clone(),
            public_certificate: state.public_certificate,
            rows: self.log.recent(rows),
        }
    }

    pub fn registry(&self) -> &Arc<Registry> {
        &self.registry
    }

    pub fn log(&self) -> &Arc<Log> {
        &self.log
    }

    pub fn switch_store(&self) -> &SwitchStore {
        &self.switch
    }
}

/// The channel thread: finds out whether the server is on this computer, then keeps the channel open.
fn serve(pairing: &Pairing, trust: ServerTrust, handler: Arc<ToolHost>, stop: &AtomicBool, state: &Mutex<State>) {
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
        assert!(snapshot.public_certificate && !snapshot.switch_on);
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
        assert!(!service.snapshot(1).switch_on);
        service.set_switch(true).unwrap();
        assert!(service.snapshot(1).switch_on);
        // The same address, paired again: a new id, so off.
        service.start(&pairing(Some("second"), "https://192.0.2.1:9", None, Some("S")));
        assert!(!service.snapshot(1).switch_on);
        service.close();
    }

    #[test]
    fn a_pairing_without_an_id_has_no_switch_to_turn_on() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        service.start(&pairing(None, "https://192.0.2.1:9", None, Some("S")));
        assert_eq!(service.snapshot(1).availability, Availability::NoServer);
        assert!(service.set_switch(true).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn turning_the_switch_off_stops_a_running_command() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        service.start(&pairing(Some("p1"), "https://192.0.2.1:9", None, Some("S")));
        service.set_switch(true).unwrap();
        let key = service.state().key.clone().unwrap();
        let switch = service.switch.clone();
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
        service.set_switch(false).unwrap();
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
}
