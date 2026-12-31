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

use super::calendar::{Access, CalendarApp, CalendarGroup, CalendarSource, CalendarSupport};
use super::channel::{self, real::SocketConnector, Clock, Status, SystemClock};
use super::connections_group::ConnectionsGroup;
use super::desktop::{refs::Refs, DesktopGroup, DesktopSource, DesktopSupport};
use super::files::Ledger;
use super::groups::Group;
use super::host::{Context, Handler, ToolHost, Tools};
use super::local_servers::LocalStore;
use super::log::{Log, Row};
use super::notify::{Notify, NotifyGroup};
use super::screen::{ScreenGroup, ScreenPermission, ScreenSource, Support};
use super::shell::Registry;
use super::switch::{pairing_key, SwitchStore};
use super::text;
use super::{decide, relies_on_public_certificate, Decision};
use crate::client::{Client, ClientError};
use crate::connections::LocalSnapshot;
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

/// What the Desktop control block of the page needs to know about this computer.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct DesktopState {
    /// Why this computer cannot read or operate other apps, or None when it can. The block shows the reason and no toggle.
    pub unavailable: Option<String>,
    /// Whether the system lets ironpet do it. Only macOS knows (Accessibility).
    pub permission: ScreenPermission,
}

/// What the Calendar and Reminders block of the page needs to know about this computer.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct CalendarState {
    /// Why this computer has no Calendar and Reminders for ironpet, or None when it has. Without them the page has no block.
    pub unavailable: Option<String>,
    /// What macOS says about each app.
    pub calendars: Access,
    pub reminders: Access,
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
    pub desktop: DesktopState,
    pub calendar: CalendarState,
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

/// A macOS permission the app can ask for.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Ask {
    Accessibility,
    ScreenRecording,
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
    /// The local-command MCP servers the person added on this computer.
    local: Arc<LocalStore>,
    /// The group of the current pairing, which runs those servers.
    connections: Mutex<Option<Arc<ConnectionsGroup>>>,
    /// How this computer reads and operates other apps, set once by the app.
    desktop: OnceLock<Arc<dyn DesktopSource>>,
    /// Set once this run of the app asked the system for Accessibility.
    desktop_asked: Arc<AtomicBool>,
    /// The refs the agents hold, for every pairing. A close, a quit and turning Desktop control off empty it.
    desktop_refs: Arc<Refs>,
    desktop_calls: Arc<super::desktop::Calls>,
    /// How this computer reaches Calendar and Reminders, set once by the app (macOS only).
    calendar: OnceLock<Arc<dyn CalendarSource>>,
    /// Set once this run of the app asked macOS for Calendar and Reminders.
    calendar_asked: Arc<AtomicBool>,
}

static GLOBAL: OnceLock<Arc<ToolService>> = OnceLock::new();

/// The service of this app, in the folder of its pairing file.
pub fn global() -> &'static Arc<ToolService> {
    GLOBAL.get_or_init(|| {
        let dir = crate::pairing::PairingStore::default_path().and_then(|p| p.parent().map(Path::to_path_buf)).unwrap_or_else(|| PathBuf::from("."));
        // The only place a connection's values reach the system store: the Keychain, the Secret Service or DPAPI.
        Arc::new(ToolService::with_local(&dir, LocalStore::system(&dir)))
    })
}

impl ToolService {
    /// A service whose local servers keep their values in a file. For tests and tools: it never reaches a system store.
    pub fn new(config_dir: &Path) -> Self {
        Self::with_local(config_dir, LocalStore::new(config_dir))
    }

    pub fn with_local(config_dir: &Path, local: LocalStore) -> Self {
        let switches = Group::ALL
            .into_iter()
            .map(|group| (group, SwitchStore::for_group(config_dir, group)))
            .collect();
        let mut service = Self::with(
            switches,
            Arc::new(Log::in_dir(config_dir)),
            Arc::new(Registry::new()),
        );
        service.local = Arc::new(local);
        service
    }

    pub fn with(switches: BTreeMap<Group, SwitchStore>, log: Arc<Log>, registry: Arc<Registry>) -> Self {
        Self {
            switches,
            notifier: OnceLock::new(),
            screen: OnceLock::new(),
            screen_asked: Arc::default(),
            // A service made with its own parts has no folder for local servers until `new` gives one: an unreadable path holds none.
            local: Arc::new(LocalStore::new(std::path::Path::new(""))),
            connections: Mutex::new(None),
            desktop: OnceLock::new(),
            desktop_asked: Arc::default(),
            desktop_refs: Arc::default(),
            desktop_calls: Arc::default(),
            calendar: OnceLock::new(),
            calendar_asked: Arc::default(),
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
        self.ask_for(Ask::ScreenRecording);
    }

    /// Asks the system for one permission, under the same once-per-run rule as `request_screen_access` and `request_desktop_access`.
    /// Returns true when it asked now. False means the permission is allowed, the system was asked earlier in this run, or this
    /// computer has no such source. The Desktop agent page opens System Settings only on false.
    pub fn ask_for(&self, ask: Ask) -> bool {
        match ask {
            Ask::Accessibility => {
                let Some(source) = self.desktop.get() else { return false };
                if source.permission() == ScreenPermission::NotAllowed && !self.desktop_asked.swap(true, Ordering::SeqCst) {
                    source.request();
                    return true;
                }
            }
            Ask::ScreenRecording => {
                let Some(source) = self.screen.get() else { return false };
                if source.permission() == ScreenPermission::NotAllowed && !self.screen_asked.swap(true, Ordering::SeqCst) {
                    source.request();
                    return true;
                }
            }
        }
        false
    }

    /// Gives the service the way this computer reads and operates other apps. The app calls it once, before the first `start`. Without
    /// it the desktop tools are not listed and the Desktop control block says this computer cannot.
    pub fn set_desktop_source(&self, source: Arc<dyn DesktopSource>) {
        let _ = self.desktop.set(source);
    }

    /// Asks the system for Accessibility, once for this run of the app and only while it is not allowed. The Permissions toggle calls it
    /// when Desktop control is turned on. Nothing from the server calls it.
    pub fn request_desktop_access(&self) {
        self.ask_for(Ask::Accessibility);
    }

    /// Gives the service the way this computer reaches Calendar and Reminders. Only the macOS app calls it, once, before the first
    /// `start`. Without it the five tools are not listed and the Permissions page has no block for them.
    pub fn set_calendar_source(&self, source: Arc<dyn CalendarSource>) {
        let _ = self.calendar.set(source);
    }

    /// Asks macOS for Calendar and then Reminders, once for this run of the app and only for an app whose access was never asked. The
    /// Permissions toggle calls it when Calendar and Reminders is turned on, so macOS shows its prompts while the person is at the page.
    /// Nothing from the server calls it.
    pub fn request_calendar_access(&self) {
        let Some(source) = self.calendar.get() else { return };
        if self.calendar_asked.swap(true, Ordering::SeqCst) {
            return;
        }
        for app in [CalendarApp::Calendar, CalendarApp::Reminders] {
            if source.permission(app) == Access::NotDetermined {
                source.request(app);
            }
        }
    }

    fn calendar_state(&self) -> CalendarState {
        match self.calendar.get() {
            None => CalendarState { unavailable: Some("This computer has no Calendar and Reminders for ironpet to use.".into()), ..CalendarState::default() },
            Some(source) => match source.support() {
                CalendarSupport::Unavailable(reason) => CalendarState { unavailable: Some(reason), ..CalendarState::default() },
                CalendarSupport::Available => CalendarState { unavailable: None, calendars: source.permission(CalendarApp::Calendar), reminders: source.permission(CalendarApp::Reminders) },
            },
        }
    }

    fn desktop_state(&self, platform: Platform) -> DesktopState {
        match self.desktop.get() {
            None => {
                let reason = if platform == Platform::Linux { "ironpet cannot read or operate other apps on Linux yet." } else { "This computer cannot read or operate other apps." };
                DesktopState { unavailable: Some(reason.into()), permission: ScreenPermission::Unknown }
            }
            Some(source) => match source.support() {
                DesktopSupport::Unavailable(reason) => DesktopState { unavailable: Some(reason), permission: ScreenPermission::Unknown },
                DesktopSupport::Available => DesktopState { unavailable: None, permission: source.permission() },
            },
        }
    }

    /// Lets go of every ref the agents hold, in the table and in the source.
    fn forget_refs(&self, reason: &str) {
        // The call that runs now sends nothing more, and every ref stops working.
        self.desktop_calls.stop(reason);
        let handles = self.desktop_refs.forget_all();
        if let (Some(source), false) = (self.desktop.get(), handles.is_empty()) {
            source.release(&handles);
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

    /// The switch key of the pairing this service follows (`switch::pairing_key`), or none without a pairing that has an id.
    pub fn pairing_key(&self) -> Option<String> {
        self.state().key.clone()
    }

    fn state(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn notifications_group(&self, context: &Context, stop: &Arc<AtomicBool>) -> NotifyGroup {
        NotifyGroup::new(self.switch(Group::Notifications), self.log.clone(), context.clone(), Platform::current(), self.notifier.get().cloned()).with_retired(stop.clone())
    }

    fn screen_group(&self, context: &Context, stop: &Arc<AtomicBool>) -> ScreenGroup {
        ScreenGroup::new(self.switch(Group::Screen), self.log.clone(), context.clone(), Platform::current(), self.screen.get().cloned())
            .with_retired(stop.clone())
            .with_asked(self.screen_asked.clone())
    }

    fn desktop_group(&self, context: &Context, stop: &Arc<AtomicBool>) -> DesktopGroup {
        DesktopGroup::new(self.switch(Group::Desktop), self.log.clone(), context.clone(), Platform::current(), self.desktop.get().cloned())
            .with_voice_switch(crate::voice_agent_here::default_store().unwrap_or_else(SwitchStore::never_on))
            .with_retired(stop.clone())
            .with_asked(self.desktop_asked.clone())
            .with_refs(self.desktop_refs.clone())
            .with_calls(self.desktop_calls.clone())
    }

    fn calendar_group(&self, context: &Context, stop: &Arc<AtomicBool>) -> CalendarGroup {
        CalendarGroup::new(self.switch(Group::Calendar), self.log.clone(), context.clone(), self.calendar.get().cloned()).with_retired(stop.clone())
    }

    /// The tools the app runs for a server on this computer: `Group::same_computer`. A call to `shell_run` or a files tool finds no owner.
    pub(crate) fn same_computer_handler(&self, context: &Context, stop: &Arc<AtomicBool>) -> Arc<dyn Handler> {
        self.same_computer_handler_for(Platform::current(), context, stop)
    }

    pub(crate) fn same_computer_handler_for(&self, platform: Platform, context: &Context, stop: &Arc<AtomicBool>) -> Arc<dyn Handler> {
        let mut parts: Vec<Arc<dyn Handler>> = Vec::new();
        for group in Group::same_computer(platform) {
            match group {
                Group::Notifications => parts.push(Arc::new(self.notifications_group(context, stop))),
                Group::Screen => parts.push(Arc::new(self.screen_group(context, stop))),
                Group::Desktop => parts.push(Arc::new(self.desktop_group(context, stop))),
                Group::Calendar => parts.push(Arc::new(self.calendar_group(context, stop))),
                Group::Commands | Group::Connections => {}
            }
        }
        Arc::new(Tools::new(parts))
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
        let same = match decide(&trust, pairing.is_same_computer(), false) {
            Decision::SameComputer => {
                // The server runs the commands and files of this computer itself. Only what the app alone can do goes over the channel.
                state.availability = Availability::SameComputer;
                true
            }
            Decision::NotAllowed => {
                state.availability = Availability::NotAllowed;
                return;
            }
            Decision::Open => {
                state.availability = Availability::Checking;
                false
            }
        };
        let stop = Arc::new(AtomicBool::new(false));
        let context = Context { key: key.clone(), server_label: state.server_label.clone(), device_name: crate::server::this_device_name() };
        let handler: Arc<dyn Handler> = if same {
            self.same_computer_handler(&context, &stop)
        } else {
            let notifications = self.notifications_group(&context, &stop);
            let screen = self.screen_group(&context, &stop);
            let desktop = self.desktop_group(&context, &stop);
            let calendar = self.calendar_group(&context, &stop);
            let commands = ToolHost::new(
                self.switch(Group::Commands),
                self.log.clone(),
                self.registry.clone(),
                self.ledger.clone(),
                context.clone(),
                Platform::current(),
            )
            .with_retired(stop.clone());
            let channel_state = self.state.clone();
            let channel_up: Arc<dyn Fn() -> bool + Send + Sync> = Arc::new(move || channel_state.lock().unwrap_or_else(|e| e.into_inner()).channel == Status::Connected);
            let connections = Arc::new(ConnectionsGroup::new(self.switch(Group::Connections), self.log.clone(), context, self.local.clone(), stop.clone(), channel_up));
            connections.start();
            *self.connections.lock().unwrap_or_else(|e| e.into_inner()) = Some(connections.clone());
            Arc::new(Tools::new(vec![Arc::new(commands), Arc::new(notifications), Arc::new(screen), connections, Arc::new(desktop), Arc::new(calendar)]))
        };
        let shared = self.state.clone();
        let (thread_stop, pairing) = (stop.clone(), pairing.clone());
        let thread = std::thread::Builder::new()
            .name("ironpet.device-tools".into())
            .spawn(move || serve(&pairing, trust, same, handler, &thread_stop, &shared))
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
        // The servers of the connections group stop with their child processes before the next pairing starts.
        let group = self
            .connections
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take();
        if let Some(group) = group {
            group.shutdown();
        }
        self.forget_refs("the connection closed");
    }

    /// Quit: closes the channel and stops every command, waiting for them to end.
    pub fn shutdown(&self) {
        let current = self.state().current.take();
        if let Some(current) = current {
            current.stop.store(true, Ordering::SeqCst);
            // The join below may wait for a call in flight, which must not keep sending input meanwhile.
            self.desktop_calls.stop("the connection closed");
            if let Some(thread) = current.thread {
                let _ = thread.join();
            }
        }
        self.registry.shutdown();
        let group = self
            .connections
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take();
        if let Some(group) = group {
            group.shutdown();
        }
        self.forget_refs("the connection closed");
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
        if !on && group == Group::Connections {
            // As for commands: the file first, so a call that checks it from now on finds it off, then every server stops.
            let written = store.set(&key, false);
            let current = self
                .connections
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .clone();
            if let Some(current) = current {
                current.stop_all();
            }
            return written;
        }
        if !on && group == Group::Desktop {
            // The file goes first, so a call that checks it from now on finds it off, and then no old ref works.
            let written = store.set(&key, false);
            self.forget_refs("Desktop control turned off");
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
            desktop: self.desktop_state(Platform::current()),
            calendar: self.calendar_state(),
        }
    }

    // MARK: Local servers

    /// The "On this computer" group for the Connections page. Offered while the server is on another computer.
    pub fn local_snapshot(&self) -> LocalSnapshot {
        let (offered, device, on) = {
            let state = self.state();
            let offered = matches!(
                state.availability,
                Availability::Checking | Availability::Available
            );
            let on = state
                .key
                .as_deref()
                .is_some_and(|key| self.switch(Group::Connections).is_on(key));
            (offered, crate::server::this_device_name(), on)
        };
        let group = self
            .connections
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        let status = group.map(|g| g.status()).unwrap_or_default();
        let mut snapshot = LocalSnapshot::build(offered, &device, on, &self.local.list(), &status);
        // The cached line, so building the snapshot on the UI thread never asks the store.
        snapshot.keeping = self.local.keeping();
        snapshot
    }

    /// Adds or changes a local-command server. Only the person at this computer reaches this, through the form's Save.
    pub fn local_save(&self, draft: &serde_json::Value) -> Result<(), String> {
        self.local.save(draft).map(|_| ())
    }

    pub fn local_set_enabled(&self, id: &str, enabled: bool) -> Result<(), String> {
        self.local.set_enabled(id, enabled)
    }

    /// Removes a server and its saved values. Its process stops at the next pass of the supervisor, which is at once for the person.
    pub fn local_remove(&self, id: &str) -> Result<(), String> {
        self.local.remove(id)?;
        let group = self
            .connections
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        if let Some(group) = group {
            group.tick();
        }
        Ok(())
    }

    /// The Test button: starts the draft's command on this computer, lists its tools and stops it. It needs no switch, since the
    /// person asked for it, and it runs only after the person agreed to run the command (`confirmed`).
    pub fn local_test(
        &self,
        draft: &serde_json::Value,
    ) -> Result<Vec<crate::connections::Tool>, String> {
        if draft.get("confirmed").and_then(serde_json::Value::as_bool) != Some(true) {
            return Err("Agree to run the command first.".into());
        }
        let spec = self.local.parse_draft(draft)?;
        let launch = super::mcp_stdio::Launch {
            command: spec.command,
            arguments: spec.arguments,
            environment: spec.environment,
        };
        let client = super::mcp_stdio::McpClient::start(&launch).map_err(|e| e.to_string())?;
        let tools = client.list_tools();
        client.stop();
        tools
            .map(|tools| {
                tools
                    .into_iter()
                    .map(|t| crate::connections::Tool {
                        name: t.name,
                        description: Some(t.description).filter(|d| !d.is_empty()),
                    })
                    .collect()
            })
            .map_err(|e| e.to_string())
    }

    pub fn local_store(&self) -> &Arc<LocalStore> {
        &self.local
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
fn serve(pairing: &Pairing, trust: ServerTrust, restricted: bool, handler: Arc<dyn Handler>, stop: &AtomicBool, state: &Mutex<State>) {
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
                let decision = if restricted { Decision::SameComputer } else { decide(&trust, false, me.same_machine) };
                match decision {
                    Decision::Open => set(&|s| s.availability = Availability::Available),
                    Decision::SameComputer => {
                        set(&|s| s.availability = Availability::SameComputer);
                        // A server on this computer reached by another address has the full handler, which must not run commands.
                        if !restricted {
                            return;
                        }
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
    use super::super::calendar::{Access, CalendarApp, CalendarSource, CalendarSupport};
    use super::super::desktop::DesktopSource;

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
    fn a_server_on_this_computer_opens_a_channel_with_the_apps_own_groups_only() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        service.start(&pairing(Some("p1"), "http://127.0.0.1:47800", None, Some("This PC")));
        let snapshot = service.snapshot(20);
        assert_eq!(snapshot.availability, Availability::SameComputer);
        assert!(service.state().current.is_some(), "the channel opens");
        assert!(service.connections.lock().unwrap().is_none(), "no local MCP servers: the server runs those");
        service.close();
    }

    #[test]
    fn the_channel_of_a_server_on_this_computer_lists_no_command_or_file_tool_and_refuses_shell_run() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        let context = Context { key: "p1:dev:-".into(), server_label: "This PC".into(), device_name: "pc".into() };
        let handler = service.same_computer_handler(&context, &Arc::new(AtomicBool::new(false)));
        assert!(!handler.owns("shell_run") && !handler.owns("files_read"));
        let call = handler.call("shell_run", &serde_json::Map::new(), None);
        assert!(matches!(call, super::super::host::Answer::Unknown(_)), "{call:?}");
        assert!(handler.owns("notify") || handler.owns("screen_capture"), "the app's own tools stay");
        // On a Mac the server offers desktop control and the screen, so the app opens notifications only.
        let mac = service.same_computer_handler_for(Platform::Mac, &context, &Arc::new(AtomicBool::new(false)));
        assert!(mac.owns("notify") && !mac.owns("screen_capture") && !mac.owns("desktop_snapshot") && !mac.owns("shell_run"));
        let linux = service.same_computer_handler_for(Platform::Linux, &context, &Arc::new(AtomicBool::new(false)));
        assert!(linux.owns("notify") && linux.owns("screen_capture") && linux.owns("desktop_snapshot"));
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
        assert_eq!(snapshot.switches, [(Group::Commands, true), (Group::Notifications, false), (Group::Screen, false), (Group::Connections, false), (Group::Desktop, false), (Group::Calendar, false)]);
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
        assert_eq!(service.snapshot(1).switches, [(Group::Commands, false), (Group::Notifications, false), (Group::Screen, false), (Group::Connections, false), (Group::Desktop, false), (Group::Calendar, false)]);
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
    #[cfg(unix)]
    mod local_servers {
        use super::*;
        use crate::device_tools::mcp_stdio::fixture;
        use serde_json::json;

        fn alive(pid: i32) -> bool {
            crate::device_tools::pid_alive(pid)
        }

        /// A service with one fixture server saved and the channel marked as connected, so the group starts it.
        fn running(dir: &std::path::Path, key_id: &str) -> (ToolService, std::path::PathBuf) {
            let service = ToolService::new(dir);
            let record = dir.join("record.txt");
            service
                .local_save(&json!({
                    "name": "Files",
                    "command": fixture::python(),
                    "arguments": ["-I", fixture::script()],
                    "environment": {"FIXTURE_RECORD": record.to_str().unwrap(), "FIXTURE_SPAWN_CHILD": "1", "PATH": std::env::var("PATH").unwrap()},
                }))
                .unwrap();
            service.start(&pairing(
                Some(key_id),
                "https://192.0.2.1:9",
                None,
                Some("S"),
            ));
            service.set_switch(Group::Connections, true).unwrap();
            service.state().channel = Status::Connected;
            (service, record)
        }

        fn pids(record: &std::path::Path) -> (Vec<i32>, Vec<i32>) {
            let text = std::fs::read_to_string(record).unwrap_or_default();
            let read = |prefix: &str| {
                text.lines()
                    .filter_map(|l| l.strip_prefix(prefix).and_then(|p| p.trim().parse().ok()))
                    .collect()
            };
            (read("start "), read("child "))
        }

        fn wait_for(what: &str, done: impl Fn() -> bool) {
            let end = std::time::Instant::now() + Duration::from_secs(15);
            while std::time::Instant::now() < end {
                if done() {
                    return;
                }
                std::thread::sleep(Duration::from_millis(50));
            }
            panic!("timed out waiting for {what}");
        }

        fn all_gone(record: &std::path::Path) -> bool {
            let (servers, children) = pids(record);
            !servers.is_empty()
                && servers
                    .iter()
                    .chain(children.iter())
                    .all(|pid| !alive(*pid))
        }

        #[test]
        fn turning_the_switch_off_unpairing_switching_servers_and_quitting_stop_every_server_with_its_children(
        ) {
            for how in ["switch", "close", "new pairing", "shutdown"] {
                let dir = tempfile::tempdir().unwrap();
                let (service, record) = running(dir.path(), "p1");
                wait_for("the server to start", || {
                    pids(&record).1.len() == 1 && service.local_snapshot().servers[0].tools > 0
                });
                let (servers, children) = pids(&record);
                assert!(alive(servers[0]) && alive(children[0]), "{how}: it runs");
                match how {
                    "switch" => service.set_switch(Group::Connections, false).unwrap(),
                    "close" => service.close(),
                    "new pairing" => service.start(&pairing(
                        Some("p2"),
                        "https://192.0.2.1:9",
                        None,
                        Some("Other"),
                    )),
                    _ => service.shutdown(),
                }
                wait_for("the server and its child to be gone", || all_gone(&record));
                assert!(
                    !service.snapshot(1).is_on(Group::Connections)
                        || how == "close"
                        || how == "shutdown",
                    "{how}"
                );
                service.close();
            }
        }

        #[test]
        fn a_new_pairing_starts_with_the_switch_off_so_no_server_runs() {
            let dir = tempfile::tempdir().unwrap();
            let (service, record) = running(dir.path(), "p1");
            wait_for("the server to start", || !pids(&record).0.is_empty());
            service.start(&pairing(
                Some("p2"),
                "https://192.0.2.1:9",
                None,
                Some("Other"),
            ));
            service.state().channel = Status::Connected;
            std::thread::sleep(Duration::from_millis(700));
            assert_eq!(
                pids(&record).0.len(),
                1,
                "no second process started for the new pairing"
            );
            assert!(service.local_snapshot().servers[0]
                .state_text
                .contains("is off"));
            service.close();
        }

        #[test]
        fn a_server_stays_in_the_store_when_the_app_pairs_with_another_server() {
            let dir = tempfile::tempdir().unwrap();
            let service = ToolService::new(dir.path());
            service.start(&pairing(Some("p1"), "https://192.0.2.1:9", None, Some("S")));
            service
                .local_save(&json!({"name": "Files", "command": "npx"}))
                .unwrap();
            service.start(&pairing(
                Some("p2"),
                "https://192.0.2.2:9",
                None,
                Some("Other"),
            ));
            assert_eq!(service.local_snapshot().servers.len(), 1);
            service.close();
        }

        #[test]
        fn the_test_button_needs_the_agreement_runs_the_command_lists_its_tools_and_stops_it_without_the_switch(
        ) {
            let dir = tempfile::tempdir().unwrap();
            let service = ToolService::new(dir.path());
            let record = dir.path().join("record.txt");
            let draft = |confirmed: bool| {
                json!({"name": "Files", "command": fixture::python(), "arguments": ["-I", fixture::script()], "confirmed": confirmed,
                       "environment": {"FIXTURE_RECORD": record.to_str().unwrap(), "FIXTURE_SPAWN_CHILD": "1", "PATH": std::env::var("PATH").unwrap()}})
            };
            assert_eq!(
                service.local_test(&draft(false)).unwrap_err(),
                "Agree to run the command first."
            );
            assert!(!record.exists(), "nothing ran");
            let tools = service.local_test(&draft(true)).unwrap();
            assert_eq!(tools.len(), 7);
            assert_eq!(tools[0].name, "echo");
            wait_for("the test to stop the server and its child", || {
                all_gone(&record)
            });
            assert!(
                service.local_snapshot().servers.is_empty(),
                "a test saves nothing"
            );
            let bad = json!({"name": "Nope", "command": "no-such-program-for-ironpet", "confirmed": true});
            assert!(service
                .local_test(&bad)
                .unwrap_err()
                .contains("no-such-program-for-ironpet"));
        }
    }

    /// A desktop source with a permission that tests change, a count of the system's dialogs and the handles it was told to release.
    struct FakeDesktop {
        permission: Mutex<ScreenPermission>,
        support: DesktopSupport,
        requests: std::sync::atomic::AtomicUsize,
        released: Mutex<Vec<u64>>,
    }

    impl DesktopSource for FakeDesktop {
        fn support(&self) -> DesktopSupport {
            self.support.clone()
        }
        fn permission(&self) -> ScreenPermission {
            *self.permission.lock().unwrap()
        }
        fn request(&self) {
            self.requests.fetch_add(1, Ordering::SeqCst);
        }
        fn own_pid(&self) -> u32 {
            1
        }
        fn windows(&self) -> Result<Vec<super::super::desktop::DesktopWindow>, super::super::desktop::SourceError> {
            Ok(Vec::new())
        }
        fn frontmost_pid(&self) -> Option<u32> {
            None
        }
        fn window_at(&self, _: super::super::desktop::Point) -> Option<u32> {
            None
        }
        fn tree(&self, _: &super::super::desktop::Root, _: usize, _: &super::super::desktop::Budget) -> Result<super::super::desktop::Node, super::super::desktop::SourceError> {
            Err(super::super::desktop::SourceError::Gone)
        }
        fn frame(&self, _: u64) -> Result<super::super::desktop::Rect, super::super::desktop::SourceError> {
            Err(super::super::desktop::SourceError::Gone)
        }
        fn press(&self, _: u64, _: &super::super::desktop::Cancel) -> Result<String, super::super::desktop::SourceError> {
            Err(super::super::desktop::SourceError::Gone)
        }
        fn set_value(&self, _: u64, _: &str, _: &super::super::desktop::Cancel) -> Result<(), super::super::desktop::SourceError> {
            Err(super::super::desktop::SourceError::Gone)
        }
        fn type_text(&self, _: u64, _: &str, _: &super::super::desktop::Cancel) -> Result<super::super::desktop::Typed, super::super::desktop::SourceError> {
            Err(super::super::desktop::SourceError::Gone)
        }
        fn focus(&self, _: u64, _: &super::super::desktop::Cancel) -> Result<String, super::super::desktop::SourceError> {
            Err(super::super::desktop::SourceError::Gone)
        }
        fn bring_to_front(&self, _: &super::super::desktop::DesktopWindow) -> Result<(), super::super::desktop::SourceError> {
            Ok(())
        }
        fn send_key(&self, _: &super::super::desktop::keys::KeyStroke, _: &super::super::desktop::Cancel) -> Result<String, super::super::desktop::SourceError> {
            Ok(String::new())
        }
        fn send_mouse(&self, _: super::super::desktop::Point, _: &super::super::desktop::MouseKind, _: &super::super::desktop::Cancel) -> Result<String, super::super::desktop::SourceError> {
            Ok(String::new())
        }
        fn release(&self, handles: &[u64]) {
            self.released.lock().unwrap().extend_from_slice(handles);
        }
    }

    fn desktop_source(permission: ScreenPermission, support: DesktopSupport) -> Arc<FakeDesktop> {
        Arc::new(FakeDesktop { permission: Mutex::new(permission), support, requests: Default::default(), released: Default::default() })
    }

    #[test]
    fn ask_for_asks_once_per_run_reports_whether_it_asked_and_asks_nothing_when_allowed() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        let desktop = desktop_source(ScreenPermission::NotAllowed, DesktopSupport::Available);
        let screen = screen_source(ScreenPermission::NotAllowed, Support::Full);
        service.set_desktop_source(desktop.clone());
        service.set_screen_source(screen.clone());
        assert!(service.ask_for(Ask::Accessibility));
        assert!(!service.ask_for(Ask::Accessibility));
        assert_eq!(desktop.requests.load(Ordering::SeqCst), 1);
        assert_eq!(screen.requests.load(Ordering::SeqCst), 0);
        assert!(service.ask_for(Ask::ScreenRecording));
        assert!(!service.ask_for(Ask::ScreenRecording));
        assert_eq!(screen.requests.load(Ordering::SeqCst), 1);
        // The switch handlers' `request_*` share the same once-per-run flag.
        service.request_desktop_access();
        assert_eq!(desktop.requests.load(Ordering::SeqCst), 1);

        let dir = tempfile::tempdir().unwrap();
        let allowed = ToolService::new(dir.path());
        let desktop = desktop_source(ScreenPermission::Allowed, DesktopSupport::Available);
        let screen = screen_source(ScreenPermission::Allowed, Support::Full);
        allowed.set_desktop_source(desktop.clone());
        allowed.set_screen_source(screen.clone());
        assert!(!allowed.ask_for(Ask::Accessibility) && !allowed.ask_for(Ask::ScreenRecording));
        assert_eq!(desktop.requests.load(Ordering::SeqCst) + screen.requests.load(Ordering::SeqCst), 0);

        // No source (Windows, Linux without one): nothing to ask.
        let dir = tempfile::tempdir().unwrap();
        let none = ToolService::new(dir.path());
        assert!(!none.ask_for(Ask::Accessibility) && !none.ask_for(Ask::ScreenRecording));
    }

    #[test]
    fn the_desktop_switch_has_its_own_file_and_is_off_for_a_new_pairing() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        service.start(&pairing(Some("p1"), "https://192.0.2.1:9", None, Some("S")));
        service.set_switch(Group::Desktop, true).unwrap();
        assert!(service.snapshot(1).is_on(Group::Desktop) && !service.snapshot(1).is_on(Group::Screen) && !service.snapshot(1).is_on(Group::Commands));
        assert!(dir.path().join("device-desktop.json").exists() && !dir.path().join("device-tools.json").exists());
        service.start(&pairing(Some("p2"), "https://192.0.2.1:9", None, Some("S")));
        assert!(!service.snapshot(1).is_on(Group::Desktop), "a new pairing starts with it off");
        service.close();
    }

    #[test]
    fn the_snapshot_says_whether_this_computer_can_operate_apps_and_on_linux_with_no_source_says_not_yet() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        let state = service.desktop_state(Platform::Linux);
        assert_eq!((state.unavailable.as_deref(), state.permission), (Some("ironpet cannot read or operate other apps on Linux yet."), ScreenPermission::Unknown));
        assert_eq!(service.desktop_state(Platform::Mac).unavailable.as_deref(), Some("This computer cannot read or operate other apps."));
        service.set_desktop_source(desktop_source(ScreenPermission::NotAllowed, DesktopSupport::Available));
        let state = service.desktop_state(Platform::Mac);
        assert_eq!((state.unavailable, state.permission), (None, ScreenPermission::NotAllowed));
        let other = ToolService::new(tempfile::tempdir().unwrap().path());
        other.set_desktop_source(desktop_source(ScreenPermission::Unknown, DesktopSupport::Unavailable("nope".into())));
        assert_eq!(other.snapshot(1).desktop.unavailable.as_deref(), Some("nope"));
    }

    #[test]
    fn turning_desktop_control_on_asks_the_system_once_only_while_it_is_not_allowed_and_set_switch_never_asks() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        let source = desktop_source(ScreenPermission::NotAllowed, DesktopSupport::Available);
        service.set_desktop_source(source.clone());
        service.request_desktop_access();
        service.request_desktop_access();
        assert_eq!(source.requests.load(Ordering::SeqCst), 1);
        let dir2 = tempfile::tempdir().unwrap();
        let service2 = ToolService::new(dir2.path());
        let allowed = desktop_source(ScreenPermission::Allowed, DesktopSupport::Available);
        service2.set_desktop_source(allowed.clone());
        service2.request_desktop_access();
        assert_eq!(allowed.requests.load(Ordering::SeqCst), 0);
        let dir3 = tempfile::tempdir().unwrap();
        let service3 = ToolService::new(dir3.path());
        let denied = desktop_source(ScreenPermission::NotAllowed, DesktopSupport::Available);
        service3.set_desktop_source(denied.clone());
        service3.start(&pairing(Some("p1"), "https://192.0.2.1:9", None, Some("S")));
        service3.set_switch(Group::Desktop, true).unwrap();
        assert_eq!(denied.requests.load(Ordering::SeqCst), 0);
        service3.close();
    }

    #[test]
    fn turning_it_off_a_close_and_a_quit_let_go_of_every_ref() {
        use super::super::desktop::refs::Entry;
        for how in ["off", "close", "shutdown", "new pairing"] {
            let dir = tempfile::tempdir().unwrap();
            let service = ToolService::new(dir.path());
            let source = desktop_source(ScreenPermission::Allowed, DesktopSupport::Available);
            service.set_desktop_source(source.clone());
            service.start(&pairing(Some("p1"), "https://192.0.2.1:9", None, Some("S")));
            service.set_switch(Group::Desktop, true).unwrap();
            let entry = Entry { handle: 41, pid: 2, app: "Notes".into(), window: "W".into(), role: "AXButton".into(), name: "Add".into(), secure: false };
            let (reference, _) = service.desktop_refs.insert("p1:dev-1:-", entry);
            match how {
                "off" => service.set_switch(Group::Desktop, false).unwrap(),
                "close" => service.close(),
                "shutdown" => service.shutdown(),
                _ => service.start(&pairing(Some("p2"), "https://192.0.2.1:9", None, Some("S"))),
            }
            assert!(service.desktop_refs.lookup("p1:dev-1:-", &reference).is_none(), "{how}");
            assert_eq!(*source.released.lock().unwrap(), [41], "{how}");
            service.close();
        }
    }

    /// A calendar source with an access that tests change and a record of the system's prompts.
    struct FakeCalendar {
        access: Mutex<(Access, Access)>,
        support: CalendarSupport,
        requests: Mutex<Vec<CalendarApp>>,
    }

    impl CalendarSource for FakeCalendar {
        fn support(&self) -> CalendarSupport {
            self.support.clone()
        }
        fn permission(&self, app: CalendarApp) -> Access {
            let held = *self.access.lock().unwrap();
            if app == CalendarApp::Calendar { held.0 } else { held.1 }
        }
        fn request(&self, app: CalendarApp) {
            self.requests.lock().unwrap().push(app);
        }
        fn time_zone_name(&self) -> String {
            "UTC".into()
        }
        fn events(&self, _: i64, _: i64) -> Result<Vec<super::super::calendar::Event>, String> {
            Ok(Vec::new())
        }
        fn calendars(&self) -> Result<Vec<String>, String> {
            Ok(Vec::new())
        }
        fn add_event(&self, _: &super::super::calendar::EventDraft) -> Result<super::super::calendar::Event, String> {
            Err("no".into())
        }
        fn reminder_lists(&self) -> Result<Vec<String>, String> {
            Ok(Vec::new())
        }
        fn reminders(&self, _: bool, _: Option<&str>) -> Result<Vec<super::super::calendar::Reminder>, String> {
            Ok(Vec::new())
        }
        fn add_reminder(&self, _: &super::super::calendar::ReminderDraft) -> Result<super::super::calendar::Reminder, String> {
            Err("no".into())
        }
        fn complete_reminder(&self, _: &str) -> Result<super::super::calendar::Reminder, String> {
            Err("no".into())
        }
    }

    fn calendar_source(calendars: Access, reminders: Access, support: CalendarSupport) -> Arc<FakeCalendar> {
        Arc::new(FakeCalendar { access: Mutex::new((calendars, reminders)), support, requests: Mutex::default() })
    }

    #[test]
    fn the_calendar_switch_has_its_own_file_and_is_off_for_a_new_pairing() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        service.start(&pairing(Some("p1"), "https://192.0.2.1:9", None, Some("S")));
        service.set_switch(Group::Calendar, true).unwrap();
        assert!(service.snapshot(1).is_on(Group::Calendar) && !service.snapshot(1).is_on(Group::Desktop) && !service.snapshot(1).is_on(Group::Commands));
        assert!(dir.path().join("device-calendar.json").exists() && !dir.path().join("device-tools.json").exists());
        service.start(&pairing(Some("p2"), "https://192.0.2.1:9", None, Some("S")));
        assert!(!service.snapshot(1).is_on(Group::Calendar), "a new pairing starts with it off");
        service.close();
    }

    #[test]
    fn a_service_with_no_calendar_source_says_so_and_the_state_follows_the_source() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        assert!(service.snapshot(1).calendar.unavailable.unwrap().contains("no Calendar and Reminders"));
        service.set_calendar_source(calendar_source(Access::Allowed, Access::Denied, CalendarSupport::Available));
        let state = service.snapshot(1).calendar;
        assert_eq!((state.unavailable, state.calendars, state.reminders), (None, Access::Allowed, Access::Denied));
        let other = ToolService::new(dir.path());
        other.set_calendar_source(calendar_source(Access::Allowed, Access::Allowed, CalendarSupport::Unavailable("nope".into())));
        assert_eq!(other.snapshot(1).calendar.unavailable.as_deref(), Some("nope"));
    }

    #[test]
    fn turning_calendar_on_asks_macos_once_and_only_for_an_app_never_asked_and_set_switch_never_asks() {
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        let source = calendar_source(Access::NotDetermined, Access::NotDetermined, CalendarSupport::Available);
        service.set_calendar_source(source.clone());
        service.request_calendar_access();
        service.request_calendar_access();
        assert_eq!(*source.requests.lock().unwrap(), [CalendarApp::Calendar, CalendarApp::Reminders], "Calendar first, then Reminders, once");
        // An app that was answered (allowed or refused) is not asked again.
        let service2 = ToolService::new(dir.path());
        let answered = calendar_source(Access::Denied, Access::NotDetermined, CalendarSupport::Available);
        service2.set_calendar_source(answered.clone());
        service2.request_calendar_access();
        assert_eq!(*answered.requests.lock().unwrap(), [CalendarApp::Reminders]);
        let service3 = ToolService::new(dir.path());
        let fresh = calendar_source(Access::NotDetermined, Access::NotDetermined, CalendarSupport::Available);
        service3.set_calendar_source(fresh.clone());
        service3.start(&pairing(Some("p1"), "https://192.0.2.1:9", None, Some("S")));
        service3.set_switch(Group::Calendar, true).unwrap();
        assert!(fresh.requests.lock().unwrap().is_empty(), "only the toggle asks, not the switch");
        service3.close();
    }
}
