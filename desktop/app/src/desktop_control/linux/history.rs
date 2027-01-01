//! The Linux reader of screen history: the accessibility bus (AT-SPI), X11, logind and `/sys`, behind the `Platform` of shell-core's
//! `screen_history::atspi`, which holds the rules and the tests.
//!
//! - The bus connection is the shared one of `super`. Without a bus the source says so, tries again every 30 s, and reads nothing.
//! - The window in front: on X11 `_NET_ACTIVE_WINDOW` (pid, title, class), on Wayland the last `window:activate` event of the bus.
//!   Neither walks the desktop. One window is walked only when the scheduler asks for a capture, within a node and time budget.
//! - A password field (`PasswordText`) is listed with no text, and its content is never asked for.
//! - Idle time comes from the X11 screen saver extension. Wayland has none, so the runner counts changed text as activity there.
//! - The lock comes from logind's `LockedHint` (or the screen saver service), the power state from `/sys/class/power_supply` and the
//!   power profiles service.

use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use atspi_proxies::accessible::AccessibleProxy;
use atspi_proxies::common::{Interface, State};
use atspi_proxies::document::DocumentProxy;
use atspi_proxies::text::TextProxy;
use futures_lite::future::block_on;
use ironpet_shell_core::screen_history::atspi::{reads_text_interface, AtNode, AtspiSource, Front, Platform};
use ironpet_shell_core::screen_history::ScreenSource;
use x11rb::connection::Connection as _;
use x11rb::protocol::screensaver::ConnectionExt as _;
use zbus5 as zbus;

use super::{shared, x11_active_window, Shared};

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

struct System {
    shared: Arc<Shared>,
    wayland: bool,
    lock: Mutex<Option<(Instant, bool)>>,
}

impl System {
    fn new() -> Self {
        let shared = shared();
        Self { wayland: shared.wayland, shared, lock: Mutex::new(None) }
    }

    fn connection(&self) -> Result<zbus::Connection, String> {
        self.shared.connection().map_err(|()| NO_BUS.to_string())
    }

    fn x11_front(&self) -> Option<Front> {
        let window = self.shared.with_x11(x11_active_window)?;
        let (id, name) = self.shared.app_of(window.pid, window.class);
        Some(Front { app_id: id, app_name: name, title: window.title, handle: window.pid.to_string() })
    }

    fn wayland_front(&self) -> Option<Front> {
        let conn = self.connection().ok()?;
        let active = self.shared.activated.lock().unwrap_or_else(|e| e.into_inner()).clone()?;
        let pid = self.shared.pid_of(&conn, &active.bus)?;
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
        let (id, name) = self.shared.app_of(pid, shown);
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
            self.shared.find_frame(&conn, front.handle.parse().ok()?, &front.title)?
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
        self.shared.with_x11(|conn| {
            let root = conn.setup().roots.first()?.root;
            let info = conn.screensaver_query_info(root).ok()?.reply().ok()?;
            Some(f64::from(info.ms_since_user_input) / 1000.0)
        })
    }

    fn power(&self) -> (bool, bool) {
        system_power()
    }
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
