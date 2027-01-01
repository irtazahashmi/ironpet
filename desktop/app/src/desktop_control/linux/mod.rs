//! Linux: what the desktop tools and screen history share, and the two readers built on it.
//!
//! - `history`: the source of screen history (`Platform` of shell-core's `screen_history::atspi`).
//! - `desktop`: `LinuxDesktop`, the source of the nine desktop tools.
//! - `input`: keys and the pointer, through XTest on X11 and the RemoteDesktop portal on Wayland.
//!
//! Both readers use one `Shared`: one connection to the accessibility bus (AT-SPI) with its 30 s retry, one listener for the window
//! the bus says is active, the process id of a bus name, and the app of a process. The app never writes `org.a11y.Status` or any other
//! accessibility setting.

pub(crate) mod desktop;
mod history;
pub(crate) mod input;

use std::collections::HashMap;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use atspi_proxies::accessible::AccessibleProxy;
use atspi_proxies::bus::BusProxy;
use atspi_proxies::common::{ObjectRef, State};
use atspi_proxies::registry::RegistryProxy;
use futures_lite::future::block_on;
use futures_lite::StreamExt;
use x11rb::connection::Connection as _;
use x11rb::protocol::xproto::{AtomEnum, ConnectionExt as _, Window};
use x11rb::rust_connection::RustConnection;
use zbus5 as zbus;

pub use history::{power_state, screen_history_source};
pub use desktop::LinuxDesktop;

/// How long one call to the accessibility bus may take before the app gives up on it.
const CALL_TIMEOUT: Duration = Duration::from_secs(2);
/// How long a failed connection to the bus waits before trying again.
const RETRY: Duration = Duration::from_secs(30);

/// The window the bus said is active (Wayland), by the bus name and path of its accessible object.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Activated {
    pub bus: String,
    pub path: String,
}

enum BusState {
    Unknown,
    Connected(zbus::Connection),
    Failed(Instant),
}

/// One X11 window of the window manager's list.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct X11Window {
    pub id: Window,
    pub pid: u32,
    /// The class of `WM_CLASS`, the name to show.
    pub class: Option<String>,
    pub title: String,
}

pub(crate) struct Shared {
    pub wayland: bool,
    bus: Mutex<BusState>,
    pub activated: Arc<Mutex<Option<Activated>>>,
    x11: Mutex<Option<RustConnection>>,
    /// Bus name to process id, and process id to (app id, name), so a second asks nothing twice.
    pids: Mutex<HashMap<String, u32>>,
    apps: Mutex<HashMap<u32, (String, String)>>,
}

/// The one `Shared` of this process.
pub(crate) fn shared() -> Arc<Shared> {
    static SHARED: OnceLock<Arc<Shared>> = OnceLock::new();
    SHARED.get_or_init(|| Arc::new(Shared::new())).clone()
}

impl Shared {
    fn new() -> Self {
        let wayland = std::env::var_os("WAYLAND_DISPLAY").is_some_and(|v| !v.is_empty());
        Self {
            wayland,
            bus: Mutex::new(BusState::Unknown),
            activated: Arc::default(),
            x11: Mutex::new(None),
            pids: Mutex::new(HashMap::new()),
            apps: Mutex::new(HashMap::new()),
        }
    }

    /// The connection to the accessibility bus, made on first use and again 30 s after a failure. The error is the reason of the
    /// reader that asks, so this only says it failed.
    pub fn connection(&self) -> Result<zbus::Connection, ()> {
        self.connection_with(|| block_on(connect_bus()))
    }

    /// `connection` with the connect step given, so a test can make it fail.
    pub(crate) fn connection_with(&self, connect: impl FnOnce() -> Result<zbus::Connection, String>) -> Result<zbus::Connection, ()> {
        let mut state = self.bus.lock().unwrap_or_else(|e| e.into_inner());
        match &*state {
            BusState::Connected(conn) => return Ok(conn.clone()),
            BusState::Failed(at) if at.elapsed() < RETRY => return Err(()),
            _ => {}
        }
        match connect() {
            Ok(conn) => {
                if self.wayland {
                    listen_for_active_window(conn.clone(), self.activated.clone());
                }
                *state = BusState::Connected(conn.clone());
                Ok(conn)
            }
            Err(_) => {
                *state = BusState::Failed(Instant::now());
                Err(())
            }
        }
    }

    pub fn pid_of(&self, conn: &zbus::Connection, bus: &str) -> Option<u32> {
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
    pub fn app_of(&self, pid: u32, shown: Option<String>) -> (String, String) {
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

    /// Runs `f` on the X11 connection, which is made on first use and again after one that stopped answering.
    pub fn with_x11<R>(&self, f: impl FnOnce(&RustConnection) -> Option<R>) -> Option<R> {
        let mut guard = self.x11.lock().unwrap_or_else(|e| e.into_inner());
        if guard.is_none() {
            *guard = RustConnection::connect(None).ok().map(|(conn, _)| conn);
        }
        let conn = guard.as_ref()?;
        let out = f(conn);
        if out.is_none() && conn.get_input_focus().ok().and_then(|c| c.reply().ok()).is_none() {
            *guard = None;
        }
        out
    }

    /// The accessible frame of the X11 window of process `pid`: the app on the bus with that process id, and in it the active frame, or
    /// the one with the window's title.
    pub fn find_frame(&self, conn: &zbus::Connection, pid: u32, title: &str) -> Option<(String, String)> {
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
                let frames = root.get_children().await.ok()?;
                let only_one = frames.len() == 1;
                for frame in frames {
                    let (frame_bus, frame_path) = (frame.name_as_str()?.to_string(), frame.path_as_str().to_string());
                    let proxy = AccessibleProxy::builder(conn).destination(frame_bus.clone()).ok()?.path(frame_path.clone()).ok()?.build().await.ok()?;
                    if proxy.get_state().await.ok().is_some_and(|s| s.contains(State::Active)) || proxy.name().await.ok().as_deref() == Some(title) {
                        return Some((frame_bus, frame_path));
                    }
                    first.get_or_insert((frame_bus, frame_path));
                }
                // With several frames and none matching, acting on the first could hit another window of the app.
                first.filter(|_| only_one)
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
    // A call to an app that hangs fails after `CALL_TIMEOUT` and leaves the rest of the read to go on.
    zbus::connection::Builder::address(address.as_str()).map_err(|e| e.to_string())?.method_timeout(CALL_TIMEOUT).build().await.map_err(|e| e.to_string())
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

fn atom(conn: &RustConnection, name: &str) -> Option<u32> {
    conn.intern_atom(false, name.as_bytes()).ok()?.reply().ok().map(|r| r.atom)
}

/// The pid, class and title of an X11 window, or None when it has no `_NET_WM_PID`.
pub(crate) fn x11_window(conn: &RustConnection, window: Window) -> Option<X11Window> {
    let pid = conn.get_property(false, window, atom(conn, "_NET_WM_PID")?, AtomEnum::CARDINAL, 0, 1).ok()?.reply().ok()?.value32()?.next()?;
    let utf8 = atom(conn, "UTF8_STRING")?;
    let title = conn
        .get_property(false, window, atom(conn, "_NET_WM_NAME")?, utf8, 0, 1024)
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
    Some(X11Window { id: window, pid, class, title })
}

/// The window `_NET_ACTIVE_WINDOW` names.
pub(crate) fn x11_active_window(conn: &RustConnection) -> Option<X11Window> {
    let root = conn.setup().roots.first()?.root;
    let active = conn.get_property(false, root, atom(conn, "_NET_ACTIVE_WINDOW")?, AtomEnum::WINDOW, 0, 1).ok()?.reply().ok()?;
    let window = active.value32()?.next().filter(|w| *w != 0)?;
    x11_window(conn, window)
}
