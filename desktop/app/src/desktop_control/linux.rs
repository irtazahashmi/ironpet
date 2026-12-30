//! The Linux reader of screen history: the accessibility bus (AT-SPI), X11, logind and `/sys`, behind the `Platform` of shell-core's
//! `screen_history::atspi`, which holds the rules and the tests.
//!
//! - The bus address comes from `org.a11y.Bus` on the session bus. Without it the source says there is no accessibility bus, tries
//!   again every 30 s, and reads nothing. The app never writes `org.a11y.Status` or any other accessibility setting.
//! - The window in front: on X11 `_NET_ACTIVE_WINDOW` (pid, title, class), on Wayland the last `window:activate` event of the bus.
//!   Neither walks the desktop. One window is walked only when the scheduler asks for a capture, within a node and time budget.
//! - A password field (`PasswordText`) is listed with no text, and its content is never asked for.
//! - Idle time comes from the X11 screen saver extension. Wayland has none, so the runner counts changed text as activity there.
//! - The lock comes from logind's `LockedHint` (or the screen saver service), the power state from `/sys/class/power_supply` and the
//!   power profiles service.

use std::collections::HashMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use atspi_proxies::accessible::AccessibleProxy;
use atspi_proxies::bus::BusProxy;
use atspi_proxies::common::{Interface, ObjectRef, State};
use atspi_proxies::document::DocumentProxy;
use atspi_proxies::registry::RegistryProxy;
use atspi_proxies::text::TextProxy;
use futures_lite::future::block_on;
use futures_lite::StreamExt;
use ironpet_shell_core::screen_history::atspi::{reads_text_interface, AtNode, AtspiSource, Front, Platform};
use ironpet_shell_core::screen_history::ScreenSource;
use x11rb::connection::Connection as _;
use x11rb::protocol::screensaver::ConnectionExt as _;
use x11rb::protocol::xproto::{AtomEnum, ConnectionExt as _};
use x11rb::rust_connection::RustConnection;
use zbus5 as zbus;

const NO_BUS: &str = "This session has no accessibility bus, so no window text can be read.";

pub fn screen_history_source() -> Arc<dyn ScreenSource + Send + Sync> {
    Arc::new(AtspiSource::new(System::new()))
}

/// `(on battery, battery saver)`.
pub fn power_state() -> (bool, bool) {
    system_power()
}

/// The text of one object is read up to this many characters.
const TEXT_LIMIT: i32 = 20_000;
/// How deep one window is walked.
const DEPTH: usize = 40;

/// The window the bus said is active (Wayland), by the bus name and path of its accessible object.
#[derive(Debug, Clone, PartialEq)]
struct Activated {
    bus: String,
    path: String,
}

enum BusState {
    Unknown,
    Connected(zbus::Connection),
    Failed(Instant),
}

struct System {
    wayland: bool,
    bus: Mutex<BusState>,
    activated: Arc<Mutex<Option<Activated>>>,
    x11: Mutex<Option<RustConnection>>,
    /// Bus name to process id, and process id to (app id, name), so a second asks nothing twice.
    pids: Mutex<HashMap<String, u32>>,
    apps: Mutex<HashMap<u32, (String, String)>>,
    lock: Mutex<Option<(Instant, bool)>>,
}

impl System {
    fn new() -> Self {
        let wayland = std::env::var_os("WAYLAND_DISPLAY").is_some_and(|v| !v.is_empty());
        Self {
            wayland,
            bus: Mutex::new(BusState::Unknown),
            activated: Arc::default(),
            x11: Mutex::new(None),
            pids: Mutex::new(HashMap::new()),
            apps: Mutex::new(HashMap::new()),
            lock: Mutex::new(None),
        }
    }

    /// The connection to the accessibility bus, made on first use and again 30 s after a failure.
    fn connection(&self) -> Result<zbus::Connection, String> {
        let mut state = self.bus.lock().unwrap_or_else(|e| e.into_inner());
        match &*state {
            BusState::Connected(conn) => return Ok(conn.clone()),
            BusState::Failed(at) if at.elapsed() < Duration::from_secs(30) => return Err(NO_BUS.to_string()),
            _ => {}
        }
        match block_on(connect_bus()) {
            Ok(conn) => {
                if self.wayland {
                    listen_for_active_window(conn.clone(), self.activated.clone());
                }
                *state = BusState::Connected(conn.clone());
                Ok(conn)
            }
            Err(_) => {
                *state = BusState::Failed(Instant::now());
                Err(NO_BUS.to_string())
            }
        }
    }

    fn pid_of(&self, conn: &zbus::Connection, bus: &str) -> Option<u32> {
        if let Some(pid) = self.pids.lock().unwrap_or_else(|e| e.into_inner()).get(bus) {
            return Some(*pid);
        }
        let pid = block_on(async {
            let dbus = zbus::fdo::DBusProxy::new(conn).await.ok()?;
            dbus.get_connection_unix_process_id(zbus::names::BusName::try_from(bus).ok()?).await.ok()
        })?;
        self.pids.lock().unwrap_or_else(|e| e.into_inner()).insert(bus.to_string(), pid);
        Some(pid)
    }

    /// The app of a process: the lowercase name of its executable, and a name to show.
    fn app_of(&self, pid: u32, shown: Option<String>) -> (String, String) {
        let exe = std::fs::read_link(format!("/proc/{pid}/exe")).ok().and_then(|p| p.file_name().map(|n| n.to_string_lossy().to_string()));
        // A process id can be reused by another program, and the app id decides which privacy lists apply, so a cached
        // entry counts only while the executable is still the one it was made for.
        if let Some(app) = self.apps.lock().unwrap_or_else(|e| e.into_inner()).get(&pid) {
            if exe.as_ref().map(|e| e.to_lowercase()) == Some(app.0.clone()) || exe.is_none() && app.0.starts_with("pid-") {
                return app.clone();
            }
        }
        let comm = std::fs::read_to_string(format!("/proc/{pid}/comm")).ok().map(|c| c.trim().to_string());
        let id = exe.or(comm).unwrap_or_else(|| format!("pid-{pid}")).to_lowercase();
        let name = shown.filter(|n| !n.trim().is_empty()).unwrap_or_else(|| id.clone());
        let app = (id, name);
        self.apps.lock().unwrap_or_else(|e| e.into_inner()).insert(pid, app.clone());
        app
    }

    fn x11_front(&self) -> Option<Front> {
        let mut guard = self.x11.lock().unwrap_or_else(|e| e.into_inner());
        if guard.is_none() {
            *guard = RustConnection::connect(None).ok().map(|(conn, _)| conn);
        }
        let conn = guard.as_ref()?;
        let front = x11_active_window(conn);
        if front.is_none() {
            // A connection that fails is made again on the next pass.
            if conn.get_input_focus().ok().and_then(|c| c.reply().ok()).is_none() {
                *guard = None;
            }
        }
        let (pid, class, title) = front?;
        drop(guard);
        let (id, name) = self.app_of(pid, class);
        Some(Front { app_id: id, app_name: name, title, handle: pid.to_string() })
    }

    fn wayland_front(&self) -> Option<Front> {
        let conn = self.connection().ok()?;
        let active = self.activated.lock().unwrap_or_else(|e| e.into_inner()).clone()?;
        let pid = self.pid_of(&conn, &active.bus)?;
        if pid == std::process::id() {
            return None;
        }
        let (title, shown) = block_on(async {
            let frame = AccessibleProxy::builder(&conn).destination(active.bus.as_str()).ok()?.path(active.path.as_str()).ok()?.build().await.ok()?;
            let title = frame.name().await.ok()?;
            let app = frame.get_application().await.ok().and_then(|app| app.name_as_str().map(str::to_string));
            Some((title, app))
        })?;
        let shown = match shown {
            Some(bus) => block_on(async {
                let root = AccessibleProxy::builder(&conn).destination(bus.as_str()).ok()?.path("/org/a11y/atspi/accessible/root").ok()?.build().await.ok()?;
                root.name().await.ok()
            }),
            None => None,
        };
        let (id, name) = self.app_of(pid, shown);
        Some(Front { app_id: id, app_name: name, title, handle: format!("{}|{}", active.bus, active.path) })
    }
}

impl Platform for System {
    fn bus_problem(&self) -> Option<String> {
        self.connection().err()
    }

    fn front(&self) -> Option<Front> {
        let front = if self.wayland { self.wayland_front() } else { self.x11_front() }?;
        // ironpet's own windows are never read.
        (front.handle.parse::<u32>().ok() != Some(std::process::id())).then_some(front)
    }

    fn read(&self, front: &Front, elements: usize, time: Duration) -> Option<AtNode> {
        let conn = self.connection().ok()?;
        let deadline = Instant::now() + time;
        let target = if self.wayland {
            let (bus, path) = front.handle.split_once('|')?;
            (bus.to_string(), path.to_string())
        } else {
            self.find_frame(&conn, front.handle.parse().ok()?, &front.title)?
        };
        let budget = Budget { left: std::cell::Cell::new(elements), deadline };
        block_on(read_node(&conn, target.0, target.1, DEPTH, &budget))
    }

    fn locked(&self) -> bool {
        let mut cache = self.lock.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((at, value)) = *cache {
            if at.elapsed() < Duration::from_secs(2) {
                return value;
            }
        }
        let value = session_locked();
        *cache = Some((Instant::now(), value));
        value
    }

    fn idle_seconds(&self) -> Option<f64> {
        if self.wayland {
            return None;
        }
        let guard = self.x11.lock().unwrap_or_else(|e| e.into_inner());
        let conn = guard.as_ref()?;
        let root = conn.setup().roots.first()?.root;
        let info = conn.screensaver_query_info(root).ok()?.reply().ok()?;
        Some(f64::from(info.ms_since_user_input) / 1000.0)
    }

    fn power(&self) -> (bool, bool) {
        system_power()
    }
}

impl System {
    /// The accessible frame of the X11 window of process `pid`: the app on the bus with that process id, and in it the active frame, or
    /// the one with the window's title.
    fn find_frame(&self, conn: &zbus::Connection, pid: u32, title: &str) -> Option<(String, String)> {
        let apps = block_on(async {
            let registry = AccessibleProxy::builder(conn).destination("org.a11y.atspi.Registry").ok()?.path("/org/a11y/atspi/accessible/root").ok()?.build().await.ok()?;
            registry.get_children().await.ok()
        })?;
        for app in apps {
            let (Some(bus), path) = (app.name_as_str(), app.path_as_str()) else { continue };
            if self.pid_of(conn, bus) != Some(pid) {
                continue;
            }
            let found = block_on(async {
                let root = AccessibleProxy::builder(conn).destination(bus).ok()?.path(path).ok()?.build().await.ok()?;
                let mut first = None;
                for frame in root.get_children().await.ok()? {
                    let (frame_bus, frame_path) = (frame.name_as_str()?.to_string(), frame.path_as_str().to_string());
                    let proxy = AccessibleProxy::builder(conn).destination(frame_bus.as_str()).ok()?.path(frame_path.as_str()).ok()?.build().await.ok()?;
                    if proxy.get_state().await.ok().is_some_and(|s| s.contains(State::Active)) || proxy.name().await.ok().as_deref() == Some(title) {
                        return Some((frame_bus, frame_path));
                    }
                    first.get_or_insert((frame_bus, frame_path));
                }
                first
            });
            if found.is_some() {
                return found;
            }
        }
        None
    }
}

async fn connect_bus() -> Result<zbus::Connection, String> {
    let session = zbus::Connection::session().await.map_err(|e| e.to_string())?;
    let address = BusProxy::new(&session).await.map_err(|e| e.to_string())?.get_address().await.map_err(|e| e.to_string())?;
    zbus::connection::Builder::address(address.as_str()).map_err(|e| e.to_string())?.build().await.map_err(|e| e.to_string())
}

/// Follows `window:activate` and `window:deactivate` on the bus, so the app knows the active window with no walk of the desktop.
fn listen_for_active_window(conn: zbus::Connection, activated: Arc<Mutex<Option<Activated>>>) {
    let _ = std::thread::Builder::new().name("screen-history-atspi".into()).spawn(move || {
        block_on(async move {
            let Ok(registry) = RegistryProxy::new(&conn).await else { return };
            for event in ["window:activate", "window:deactivate"] {
                let _ = registry.register_event(event).await;
            }
            let Ok(rule) = zbus::MatchRule::builder().msg_type(zbus::message::Type::Signal).interface("org.a11y.atspi.Event.Window").map(|b| b.build()) else { return };
            let Ok(mut stream) = zbus::MessageStream::for_match_rule(rule, &conn, None).await else { return };
            while let Some(Ok(message)) = stream.next().await {
                let header = message.header();
                let Some(member) = header.member().map(|m| m.as_str().to_string()) else { continue };
                let Ok(object) = ObjectRef::try_from(&header) else { continue };
                let Some(bus) = object.name_as_str().map(str::to_string) else { continue };
                let here = Activated { bus, path: object.path_as_str().to_string() };
                let mut slot = activated.lock().unwrap_or_else(|e| e.into_inner());
                match member.as_str() {
                    "Activate" => *slot = Some(here),
                    "Deactivate" if slot.as_ref() == Some(&here) => *slot = None,
                    _ => {}
                }
            }
        });
    });
}

struct Budget {
    left: std::cell::Cell<usize>,
    deadline: Instant,
}

impl Budget {
    fn take(&self) -> bool {
        let left = self.left.get();
        if left == 0 || Instant::now() >= self.deadline {
            return false;
        }
        self.left.set(left - 1);
        true
    }
}

type Walk<'a> = Pin<Box<dyn Future<Output = Option<AtNode>> + 'a>>;

fn read_node<'a>(conn: &'a zbus::Connection, bus: String, path: String, depth: usize, budget: &'a Budget) -> Walk<'a> {
    Box::pin(async move {
        if !budget.take() {
            return None;
        }
        let proxy = AccessibleProxy::builder(conn).destination(bus.as_str()).ok()?.path(path.as_str()).ok()?.build().await.ok()?;
        let role = format!("{:?}", proxy.get_role().await.ok()?);
        let state = proxy.get_state().await.ok()?;
        let hidden = !state.contains(State::Showing);
        let mut node = AtNode { role: role.clone(), hidden, ..AtNode::default() };
        if hidden {
            // What is not showing is not read, and neither is what is under it.
            return Some(node);
        }
        node.name = proxy.name().await.ok().filter(|n| !n.trim().is_empty());
        // A password field is never asked for its content.
        if role != "PasswordText" {
            if reads_text_interface(&role) {
                if let Ok(interfaces) = proxy.get_interfaces().await {
                    if interfaces.contains(Interface::Text) {
                        if let Ok(text) = TextProxy::builder(conn).destination(bus.as_str()).ok()?.path(path.as_str()).ok()?.build().await {
                            let count = text.character_count().await.unwrap_or(0).min(TEXT_LIMIT);
                            if count > 0 {
                                node.text = text.get_text(0, count).await.ok().filter(|t| !t.trim().is_empty());
                            }
                        }
                    }
                }
            }
            if role == "DocumentWeb" {
                if let Ok(document) = DocumentProxy::builder(conn).destination(bus.as_str()).ok()?.path(path.as_str()).ok()?.build().await {
                    node.url = document.get_attribute_value("DocURI").await.ok().filter(|u| !u.is_empty());
                }
            }
        }
        if depth > 1 && role != "PasswordText" {
            for child in proxy.get_children().await.unwrap_or_default() {
                let (Some(child_bus), child_path) = (child.name_as_str(), child.path_as_str()) else { continue };
                if let Some(read) = read_node(conn, child_bus.to_string(), child_path.to_string(), depth - 1, budget).await {
                    node.children.push(read);
                }
            }
        }
        Some(node)
    })
}

/// `(pid, class, title)` of the window `_NET_ACTIVE_WINDOW` names.
fn x11_active_window(conn: &RustConnection) -> Option<(u32, Option<String>, String)> {
    let atom = |name: &str| conn.intern_atom(false, name.as_bytes()).ok()?.reply().ok().map(|r| r.atom);
    let root = conn.setup().roots.first()?.root;
    let active = conn.get_property(false, root, atom("_NET_ACTIVE_WINDOW")?, AtomEnum::WINDOW, 0, 1).ok()?.reply().ok()?;
    let window = active.value32()?.next().filter(|w| *w != 0)?;
    let pid = conn.get_property(false, window, atom("_NET_WM_PID")?, AtomEnum::CARDINAL, 0, 1).ok()?.reply().ok()?.value32()?.next()?;
    let utf8 = atom("UTF8_STRING")?;
    let title = conn
        .get_property(false, window, atom("_NET_WM_NAME")?, utf8, 0, 1024)
        .ok()
        .and_then(|c| c.reply().ok())
        .map(|r| String::from_utf8_lossy(&r.value).to_string())
        .filter(|t| !t.is_empty())
        .or_else(|| {
            conn.get_property(false, window, AtomEnum::WM_NAME, AtomEnum::STRING, 0, 1024).ok().and_then(|c| c.reply().ok()).map(|r| String::from_utf8_lossy(&r.value).to_string())
        })
        .unwrap_or_default();
    // WM_CLASS is "instance\0Class\0". The class is the name to show.
    let class = conn
        .get_property(false, window, AtomEnum::WM_CLASS, AtomEnum::STRING, 0, 256)
        .ok()
        .and_then(|c| c.reply().ok())
        .and_then(|r| r.value.split(|b| *b == 0).filter(|p| !p.is_empty()).nth(1).map(|p| String::from_utf8_lossy(p).to_string()));
    Some((pid, class, title))
}

/// Whether the session is locked: logind's `LockedHint`, or else the screen saver service.
fn session_locked() -> bool {
    block_on(async {
        if let Ok(system) = zbus::Connection::system().await {
            if let Ok(session) = zbus::Proxy::new(&system, "org.freedesktop.login1", "/org/freedesktop/login1/session/auto", "org.freedesktop.login1.Session").await {
                if let Ok(locked) = session.get_property::<bool>("LockedHint").await {
                    return locked;
                }
            }
        }
        if let Ok(session) = zbus::Connection::session().await {
            for (name, path) in [("org.freedesktop.ScreenSaver", "/org/freedesktop/ScreenSaver"), ("org.gnome.ScreenSaver", "/org/gnome/ScreenSaver")] {
                if let Ok(proxy) = zbus::Proxy::new(&session, name, path, name).await {
                    if let Ok(active) = proxy.call::<_, _, bool>("GetActive", &()).await {
                        return active;
                    }
                }
            }
        }
        false
    })
}

/// `(on battery, battery saver)` from the power supplies and the power profile.
fn system_power() -> (bool, bool) {
    let mut on_battery = false;
    let mut mains_online = false;
    if let Ok(entries) = std::fs::read_dir("/sys/class/power_supply") {
        for entry in entries.flatten() {
            let read = |file: &str| std::fs::read_to_string(entry.path().join(file)).ok().map(|s| s.trim().to_string());
            match read("type").as_deref() {
                Some("Mains" | "USB") => mains_online |= read("online").as_deref() == Some("1"),
                Some("Battery") => on_battery |= read("status").as_deref() == Some("Discharging"),
                _ => {}
            }
        }
    }
    let saver = block_on(async {
        let system = zbus::Connection::system().await.ok()?;
        let proxy = zbus::Proxy::new(&system, "net.hadess.PowerProfiles", "/net/hadess/PowerProfiles", "net.hadess.PowerProfiles").await.ok()?;
        proxy.get_property::<String>("ActiveProfile").await.ok()
    })
    .is_some_and(|profile| profile == "power-saver");
    (on_battery && !mains_online, saver)
}
