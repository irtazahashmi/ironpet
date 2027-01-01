//! `LinuxDesktop`: the source of the nine desktop tools on Linux.
//!
//! - Reading and acting on elements go through AT-SPI, the accessibility bus. Each call to an app is bounded by `CALL_TIMEOUT`.
//! - The window list: X11 reads the window manager's `_NET_CLIENT_LIST_STACKING`. Wayland has no such list, so it lists the frames the
//!   bus shows, the active one first, with frames only where the app reports them.
//! - Keys and the pointer: `input` (XTest on X11, the RemoteDesktop portal for keys on Wayland).
//! - Safety as on the other systems: a password field (`PasswordText`) is listed with no value and never read, `focused_secure` says
//!   whether the focus is in one, and ironpet's own windows are left to shell-core to refuse.

use std::cell::RefCell;
use std::collections::HashMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use atspi_proxies::accessible::AccessibleProxy;
use atspi_proxies::action::ActionProxy;
use atspi_proxies::common::{CoordType, Interface, State};
use atspi_proxies::component::ComponentProxy;
use atspi_proxies::document::DocumentProxy;
use atspi_proxies::editable_text::EditableTextProxy;
use atspi_proxies::text::TextProxy;
use atspi_proxies::value::ValueProxy;
use futures_lite::future::block_on;
use ironpet_shell_core::device_tools::desktop::keys::KeyStroke;
use ironpet_shell_core::device_tools::desktop::{
    Budget, Cancel, DesktopSource, DesktopSupport, DesktopWindow, MouseKind, Node, Point, Rect, Root, SourceError, TypeMethod, Typed,
};
use ironpet_shell_core::device_tools::screen::ScreenPermission;
use x11rb::connection::Connection as _;
use x11rb::protocol::xproto::{AtomEnum, ClientMessageEvent, ConnectionExt as _, EventMask};
use x11rb::rust_connection::RustConnection;
use zbus5 as zbus;

use super::input::{self, Backend, PortalKeyboard, Session, XInput};
use super::{shared, x11_active_window, x11_window, Shared};

pub const NO_BUS: &str = "This session has no accessibility bus, so ironpet cannot read or operate other apps.";
/// How deep and how long a read for a browser's address or for the focused element may go.
const SEARCH_NODES: usize = 1500;
const SEARCH_TIME: Duration = Duration::from_millis(2500);
/// The text of one element is read up to this many characters.
const TEXT_LIMIT: i32 = 4_000;
/// How long `bring_to_front` waits for the window manager.
const FRONT_WAIT: Duration = Duration::from_millis(1_000);

/// What `support` answers for the state of the accessibility bus.
pub fn support_for(bus_reachable: bool) -> DesktopSupport {
    if bus_reachable {
        DesktopSupport::Available
    } else {
        DesktopSupport::Unavailable(NO_BUS.to_string())
    }
}

type Target = (String, String);

#[derive(Default)]
struct Handles {
    next: u64,
    elements: HashMap<u64, Target>,
    /// The frames of the last `windows` call on Wayland, by the id that call gave.
    frames: HashMap<u64, Target>,
}

pub struct LinuxDesktop {
    shared: Arc<Shared>,
    portal: Arc<PortalKeyboard>,
    handles: Mutex<Handles>,
}

impl Default for LinuxDesktop {
    fn default() -> Self {
        Self::new()
    }
}

impl LinuxDesktop {
    pub fn new() -> Self {
        Self { shared: shared(), portal: PortalKeyboard::new(), handles: Mutex::new(Handles { next: 1, ..Handles::default() }) }
    }

    fn session(&self) -> Session {
        if self.shared.wayland {
            Session::Wayland { portal: self.portal.present() }
        } else {
            Session::X11
        }
    }

    fn connection(&self) -> Result<zbus::Connection, SourceError> {
        self.shared.connection().map_err(|()| SourceError::failed(NO_BUS))
    }

    fn target(&self, handle: u64) -> Result<Target, SourceError> {
        self.handles.lock().unwrap_or_else(|e| e.into_inner()).elements.get(&handle).cloned().ok_or(SourceError::Gone)
    }

    fn remember(&self, found: Vec<(u64, Target)>) {
        let mut handles = self.handles.lock().unwrap_or_else(|e| e.into_inner());
        for (id, target) in found {
            handles.elements.insert(id, target);
        }
    }

    fn next_id(&self) -> u64 {
        let mut handles = self.handles.lock().unwrap_or_else(|e| e.into_inner());
        handles.next += 1;
        handles.next
    }

    /// The frame of an X11 window or a Wayland frame, for a read.
    fn frame_target(&self, conn: &zbus::Connection, window: &DesktopWindow) -> Result<Target, SourceError> {
        if self.shared.wayland {
            return self.handles.lock().unwrap_or_else(|e| e.into_inner()).frames.get(&window.id).cloned().ok_or(SourceError::Gone);
        }
        self.shared.find_frame(conn, window.pid, &window.title).ok_or(SourceError::Gone)
    }

    /// The X11 windows, the top of the stack first, with their frames in screen coordinates.
    fn x11_windows(&self) -> Result<Vec<(DesktopWindow, bool)>, SourceError> {
        self.shared
            .with_x11(|conn| Some(read_x11_windows(conn, &self.shared)))
            .ok_or_else(|| SourceError::failed("ironpet cannot reach the X server, so it cannot list windows."))
    }

    fn wayland_windows(&self) -> Result<Vec<DesktopWindow>, SourceError> {
        let conn = self.connection()?;
        let active = self.shared.activated.lock().unwrap_or_else(|e| e.into_inner()).clone();
        let apps = block_on(async {
            let registry = accessible(&conn, &("org.a11y.atspi.Registry".into(), "/org/a11y/atspi/accessible/root".into())).await?;
            registry.get_children().await.ok()
        })
        .ok_or_else(|| SourceError::failed(NO_BUS))?;
        let mut out: Vec<(DesktopWindow, bool)> = Vec::new();
        let mut frames = HashMap::new();
        for app in apps.into_iter().take(100) {
            let (Some(bus), path) = (app.name_as_str().map(str::to_string), app.path_as_str().to_string()) else { continue };
            let Some(pid) = self.shared.pid_of(&conn, &bus) else { continue };
            let found = block_on(async {
                let root = accessible(&conn, &(bus.clone(), path.clone())).await?;
                let shown = root.name().await.ok();
                let mut list = Vec::new();
                for child in root.get_children().await.ok()?.into_iter().take(20) {
                    let (Some(frame_bus), frame_path) = (child.name_as_str().map(str::to_string), child.path_as_str().to_string()) else { continue };
                    let target = (frame_bus, frame_path);
                    let Some(frame) = accessible(&conn, &target).await else { continue };
                    let Ok(state) = frame.get_state().await else { continue };
                    if !state.contains(State::Showing) {
                        continue;
                    }
                    let title = frame.name().await.unwrap_or_default();
                    let rect = extents(&conn, &target).await.unwrap_or_default();
                    list.push((target, title, rect));
                }
                Some((shown, list))
            });
            let Some((shown, list)) = found else { continue };
            let (bundle, name) = self.shared.app_of(pid, shown);
            for (target, title, rect) in list {
                let id = self.next_id();
                let is_active = active.as_ref().is_some_and(|a| a.bus == target.0 && a.path == target.1);
                frames.insert(id, target);
                out.push((DesktopWindow { app: name.clone(), title, id, pid, focused: is_active, frame: rect, bundle_id: bundle.clone() }, is_active));
            }
        }
        out.sort_by_key(|(_, active)| !*active);
        self.handles.lock().unwrap_or_else(|e| e.into_inner()).frames = frames;
        Ok(out.into_iter().map(|(w, _)| w).collect())
    }

    /// The frame that holds the keyboard focus now, for `focused_secure`.
    fn active_frame(&self, conn: &zbus::Connection) -> Option<Target> {
        if self.shared.wayland {
            let active = self.shared.activated.lock().unwrap_or_else(|e| e.into_inner()).clone()?;
            return Some((active.bus, active.path));
        }
        let window = self.shared.with_x11(x11_active_window)?;
        self.shared.find_frame(conn, window.pid, &window.title)
    }

    fn x11_active_id(&self) -> Option<u32> {
        self.shared.with_x11(x11_active_window).map(|w| w.id)
    }

    fn send_keys(&self, plan: &[(u32, bool)], cancel: &Cancel) -> Result<(), SourceError> {
        match self.session().keyboard() {
            Ok(Backend::XTest) => XInput::connect()?.send_keys(plan, cancel),
            Ok(Backend::Portal) => self.portal.send_keys(plan, cancel),
            Err(reason) => Err(SourceError::failed(reason)),
        }
    }
}

// MARK: AT-SPI helpers

/// A proxy of `$ty` for an object on the bus. The strings are owned, so the proxy does not borrow from the caller.
macro_rules! proxy {
    ($ty:ty, $conn:expr, $target:expr) => {{
        let target: &Target = $target;
        match <$ty>::builder($conn).destination(target.0.clone()) {
            Ok(builder) => match builder.path(target.1.clone()) {
                Ok(builder) => builder.build().await.ok(),
                Err(_) => None,
            },
            Err(_) => None,
        }
    }};
}

async fn accessible(conn: &zbus::Connection, target: &Target) -> Option<AccessibleProxy<'static>> {
    proxy!(AccessibleProxy, conn, target)
}

/// The extents of an element in screen coordinates, or None when it has none or they are empty.
async fn extents(conn: &zbus::Connection, target: &Target) -> Option<Rect> {
    let component = proxy!(ComponentProxy, conn, target)?;
    let (x, y, width, height) = component.get_extents(CoordType::Screen).await.ok()?;
    (width > 0 && height > 0).then(|| Rect::new(f64::from(x), f64::from(y), f64::from(width), f64::from(height)))
}

fn checkable(role: &str) -> bool {
    matches!(role, "CheckBox" | "RadioButton" | "ToggleButton" | "CheckMenuItem" | "RadioMenuItem" | "Switch")
}

/// The value of an element, never for a password field: its text, a number, or whether it is checked.
async fn value_of(conn: &zbus::Connection, target: &Target, role: &str, state: &atspi_proxies::common::StateSet, interfaces: &atspi_proxies::common::InterfaceSet) -> Option<String> {
    if role == "PasswordText" {
        return None;
    }
    if checkable(role) {
        return Some(if state.contains(State::Checked) { "checked" } else { "unchecked" }.to_string());
    }
    if interfaces.contains(Interface::Text) && (state.contains(State::Editable) || matches!(role, "Entry" | "Text" | "SpinButton")) {
        let text = proxy!(TextProxy, conn, target)?;
        let count = text.character_count().await.unwrap_or(0).min(TEXT_LIMIT);
        return Some(if count > 0 { text.get_text(0, count).await.ok()? } else { String::new() });
    }
    if interfaces.contains(Interface::Value) {
        let value = proxy!(ValueProxy, conn, target)?;
        return value.current_value().await.ok().map(|v| if v.fract() == 0.0 { format!("{v:.0}") } else { v.to_string() });
    }
    None
}

type Walk<'a> = Pin<Box<dyn Future<Output = Option<Node>> + 'a>>;

/// Reads `target` down `depth` levels. Each element kept gets a handle, which `found` collects. An element that is not showing, and
/// what is under it, is left out, except the root.
fn walk<'a>(conn: &'a zbus::Connection, target: Target, depth: usize, budget: &'a Budget, ids: &'a dyn Fn() -> u64, found: &'a RefCell<Vec<(u64, Target)>>, root: bool) -> Walk<'a> {
    Box::pin(async move {
        if !budget.take() {
            return None;
        }
        let proxy = accessible(conn, &target).await?;
        let role = format!("{:?}", proxy.get_role().await.ok()?);
        let state = proxy.get_state().await.ok()?;
        if !root && !state.contains(State::Showing) {
            return None;
        }
        let secure = role == "PasswordText";
        let interfaces = proxy.get_interfaces().await.ok()?;
        let handle = ids();
        found.borrow_mut().push((handle, target.clone()));
        let mut node = Node {
            handle,
            role: role.clone(),
            name: proxy.name().await.ok().filter(|n| !n.trim().is_empty()),
            value: value_of(conn, &target, &role, &state, &interfaces).await,
            secure,
            enabled: state.contains(State::Enabled) || state.contains(State::Sensitive),
            focused: state.contains(State::Focused),
            frame: if interfaces.contains(Interface::Component) { extents(conn, &target).await } else { None },
            ..Node::default()
        };
        // A password field's children are never read.
        if depth > 1 && !secure {
            let children = proxy.get_children().await.unwrap_or_default();
            node.child_count = children.len();
            for child in children {
                let (Some(bus), path) = (child.name_as_str(), child.path_as_str()) else { continue };
                if let Some(read) = walk(conn, (bus.to_string(), path.to_string()), depth - 1, budget, ids, found, false).await {
                    node.children.push(read);
                }
            }
        } else if !secure {
            node.child_count = proxy.child_count().await.unwrap_or(0).max(0) as usize;
        }
        Some(node)
    })
}

/// Walks down from `target` looking for the element with the focus, and for a password field that shows. Bounded by nodes and time.
/// Returns (the role of the focused element, whether a password field was seen showing).
fn find_focus<'a>(conn: &'a zbus::Connection, target: Target, depth: usize, left: &'a std::cell::Cell<usize>, deadline: Instant, seen_password: &'a std::cell::Cell<bool>) -> Pin<Box<dyn Future<Output = Option<String>> + 'a>> {
    Box::pin(async move {
        if left.get() == 0 || Instant::now() >= deadline {
            return None;
        }
        left.set(left.get() - 1);
        let proxy = accessible(conn, &target).await?;
        let state = proxy.get_state().await.ok()?;
        if !state.contains(State::Showing) && depth < 40 {
            return None;
        }
        let role = format!("{:?}", proxy.get_role().await.ok()?);
        if role == "PasswordText" {
            seen_password.set(true);
        }
        if state.contains(State::Focused) && !matches!(role.as_str(), "Frame" | "Window" | "Dialog" | "Panel" | "Filler") {
            return Some(role);
        }
        if depth > 1 && role != "PasswordText" {
            for child in proxy.get_children().await.unwrap_or_default() {
                let (Some(bus), path) = (child.name_as_str(), child.path_as_str()) else { continue };
                if let Some(found) = find_focus(conn, (bus.to_string(), path.to_string()), depth - 1, left, deadline, seen_password).await {
                    return Some(found);
                }
            }
        }
        None
    })
}

/// The `DocURI` of the first `DocumentWeb` under `target`.
fn find_document<'a>(conn: &'a zbus::Connection, target: Target, depth: usize, left: &'a std::cell::Cell<usize>, deadline: Instant) -> Pin<Box<dyn Future<Output = Option<String>> + 'a>> {
    Box::pin(async move {
        if left.get() == 0 || Instant::now() >= deadline {
            return None;
        }
        left.set(left.get() - 1);
        let proxy = accessible(conn, &target).await?;
        let role = format!("{:?}", proxy.get_role().await.ok()?);
        if role == "DocumentWeb" {
            let document = proxy!(DocumentProxy, conn, &target)?;
            return document.get_attribute_value("DocURI").await.ok().filter(|u| !u.is_empty());
        }
        if depth > 1 && role != "PasswordText" {
            for child in proxy.get_children().await.unwrap_or_default() {
                let (Some(bus), path) = (child.name_as_str(), child.path_as_str()) else { continue };
                if let Some(found) = find_document(conn, (bus.to_string(), path.to_string()), depth - 1, left, deadline).await {
                    return Some(found);
                }
            }
        }
        None
    })
}

// MARK: X11 windows

fn read_x11_windows(conn: &RustConnection, shared: &Shared) -> Vec<(DesktopWindow, bool)> {
    let Some(root) = conn.setup().roots.first().map(|r| r.root) else { return Vec::new() };
    let atom = |name: &str| conn.intern_atom(false, name.as_bytes()).ok().and_then(|c| c.reply().ok()).map(|r| r.atom);
    let (Some(stacking), Some(state_atom), Some(hidden), Some(kind)) =
        (atom("_NET_CLIENT_LIST_STACKING"), atom("_NET_WM_STATE"), atom("_NET_WM_STATE_HIDDEN"), atom("_NET_WM_WINDOW_TYPE"))
    else {
        return Vec::new();
    };
    let skipped: Vec<u32> = ["_NET_WM_WINDOW_TYPE_DESKTOP", "_NET_WM_WINDOW_TYPE_DOCK"].iter().filter_map(|n| atom(n)).collect();
    let ids: Vec<u32> = conn
        .get_property(false, root, stacking, AtomEnum::WINDOW, 0, 4096)
        .ok()
        .and_then(|c| c.reply().ok())
        .and_then(|r| r.value32().map(|v| v.collect()))
        .unwrap_or_default();
    let active = conn
        .get_property(false, root, atom("_NET_ACTIVE_WINDOW").unwrap_or(0), AtomEnum::WINDOW, 0, 1)
        .ok()
        .and_then(|c| c.reply().ok())
        .and_then(|r| r.value32().and_then(|mut v| v.next()))
        .unwrap_or(0);
    let mut out = Vec::new();
    for id in ids.into_iter().rev() {
        let flag = |property: u32, wanted: &[u32]| {
            conn.get_property(false, id, property, AtomEnum::ATOM, 0, 64)
                .ok()
                .and_then(|c| c.reply().ok())
                .and_then(|r| r.value32().map(|mut v| v.any(|a| wanted.contains(&a))))
                .unwrap_or(false)
        };
        if flag(state_atom, &[hidden]) || flag(kind, &skipped) {
            continue;
        }
        let Some(window) = x11_window(conn, id) else { continue };
        let frame = (|| {
            let geometry = conn.get_geometry(id).ok()?.reply().ok()?;
            let origin = conn.translate_coordinates(id, root, 0, 0).ok()?.reply().ok()?;
            Some(Rect::new(f64::from(origin.dst_x), f64::from(origin.dst_y), f64::from(geometry.width), f64::from(geometry.height)))
        })()
        .unwrap_or_default();
        let (bundle, name) = shared.app_of(window.pid, window.class.clone());
        out.push((DesktopWindow { app: name, title: window.title, id: u64::from(id), pid: window.pid, focused: id == active, frame, bundle_id: bundle }, id == active));
    }
    out
}

/// Asks the window manager to make `window` active, as a pager does (source 2).
fn request_activation(conn: &RustConnection, window: u32) -> bool {
    let Some(root) = conn.setup().roots.first().map(|r| r.root) else { return false };
    let Some(active) = conn.intern_atom(false, b"_NET_ACTIVE_WINDOW").ok().and_then(|c| c.reply().ok()).map(|r| r.atom) else { return false };
    let event = ClientMessageEvent::new(32, window, active, [2u32, 0, 0, 0, 0]);
    let sent = conn.send_event(false, root, EventMask::SUBSTRUCTURE_REDIRECT | EventMask::SUBSTRUCTURE_NOTIFY, event).is_ok();
    let _ = conn.flush();
    sent
}

/// The text of a key or a character as key events: the keysym of each character, with the unicode range above Latin 1.
fn typed_plan(text: &str) -> Vec<(u32, bool)> {
    let mut plan = Vec::new();
    for c in text.chars() {
        let sym = match c {
            '\n' => 0xff0d,
            '\t' => 0xff09,
            c if (c as u32) < 0x100 => c as u32,
            c => 0x0100_0000 + c as u32,
        };
        plan.push((sym, true));
        plan.push((sym, false));
    }
    plan
}

const PRESS_ACTIONS: [&str; 5] = ["click", "press", "activate", "jump", "open"];

impl DesktopSource for LinuxDesktop {
    fn support(&self) -> DesktopSupport {
        support_for(self.shared.connection().is_ok())
    }

    /// Linux has no setting to read, and `NotAllowed` would block reading, so it is `Unknown`.
    fn permission(&self) -> ScreenPermission {
        ScreenPermission::Unknown
    }

    /// Turning Desktop control on starts the RemoteDesktop session on Wayland, which asks the person once. X11 needs no permission.
    fn request(&self) {
        if self.shared.wayland && self.portal.present() {
            self.portal.start();
        }
    }

    fn own_pid(&self) -> u32 {
        std::process::id()
    }

    fn windows(&self) -> Result<Vec<DesktopWindow>, SourceError> {
        if self.shared.wayland {
            self.wayland_windows()
        } else {
            Ok(self.x11_windows()?.into_iter().map(|(w, _)| w).collect())
        }
    }

    fn frontmost_pid(&self) -> Option<u32> {
        if self.shared.wayland {
            let conn = self.shared.connection().ok()?;
            let active = self.shared.activated.lock().unwrap_or_else(|e| e.into_inner()).clone()?;
            self.shared.pid_of(&conn, &active.bus)
        } else {
            self.shared.with_x11(x11_active_window).map(|w| w.pid)
        }
    }

    fn window_at(&self, point: Point) -> Option<u32> {
        if self.shared.wayland {
            return None;
        }
        self.x11_windows().ok()?.into_iter().find(|(w, _)| w.frame.contains(point)).map(|(w, _)| w.pid)
    }

    fn tree(&self, root: &Root, depth: usize, budget: &Budget) -> Result<Node, SourceError> {
        let conn = self.connection()?;
        let target = match root {
            Root::Window(window) => self.frame_target(&conn, window)?,
            Root::Handle(handle) => self.target(*handle)?,
        };
        let found = RefCell::new(Vec::new());
        let ids = || self.next_id();
        let node = block_on(walk(&conn, target, depth.max(1), budget, &ids, &found, true));
        let found = found.into_inner();
        // Only the elements that were kept (the root and what the read reached) get a handle that lives until `release`.
        self.remember(found);
        node.ok_or(SourceError::Gone)
    }

    fn frame(&self, handle: u64) -> Result<Rect, SourceError> {
        let conn = self.connection()?;
        let target = self.target(handle)?;
        block_on(extents(&conn, &target)).ok_or(SourceError::Gone)
    }

    fn press(&self, handle: u64, cancel: &Cancel) -> Result<String, SourceError> {
        cancel.check()?;
        let conn = self.connection()?;
        let target = self.target(handle)?;
        block_on(async {
            let action = proxy!(ActionProxy, &conn, &target).ok_or(SourceError::Gone)?;
            let actions = action.get_actions().await.map_err(|e| SourceError::failed(format!("The element has no actions: {e}.")))?;
            for (index, found) in actions.iter().enumerate() {
                let name = found.name.to_lowercase();
                let index = index as i32;
                if PRESS_ACTIONS.contains(&name.as_str()) {
                    cancel.check()?;
                    return match action.do_action(index).await {
                        Ok(true) => Ok(format!("{name} action")),
                        _ => Err(SourceError::failed("The app did not run the action.")),
                    };
                }
            }
            Err(SourceError::failed("This element has no press action (click, press, activate or jump). Try desktop_focus and desktop_key, or desktop_click."))
        })
    }

    fn set_value(&self, handle: u64, text: &str, cancel: &Cancel) -> Result<(), SourceError> {
        cancel.check()?;
        let conn = self.connection()?;
        let target = self.target(handle)?;
        block_on(async {
            let accessible = accessible(&conn, &target).await.ok_or(SourceError::Gone)?;
            let interfaces = accessible.get_interfaces().await.map_err(|_| SourceError::Gone)?;
            if interfaces.contains(Interface::EditableText) {
                let editable = proxy!(EditableTextProxy, &conn, &target).ok_or(SourceError::Gone)?;
                return match editable.set_text_contents(text).await {
                    Ok(true) => Ok(()),
                    _ => Err(SourceError::failed("The field did not accept the text.")),
                };
            }
            if interfaces.contains(Interface::Value) {
                let number: f64 = text.trim().parse().map_err(|_| SourceError::failed("This element takes a number."))?;
                let value = proxy!(ValueProxy, &conn, &target).ok_or(SourceError::Gone)?;
                return value.set_current_value(number).await.map_err(|_| SourceError::failed("The element did not accept the number."));
            }
            Err(SourceError::failed("This element takes no text or number."))
        })
    }

    fn type_text(&self, handle: u64, text: &str, cancel: &Cancel) -> Result<Typed, SourceError> {
        cancel.check()?;
        let conn = self.connection()?;
        let target = self.target(handle)?;
        let (before, caret_ready, secure_before) = block_on(async {
            let element = accessible(&conn, &target).await.ok_or(SourceError::Gone)?;
            let role = format!("{:?}", element.get_role().await.map_err(|_| SourceError::Gone)?);
            let state = element.get_state().await.map_err(|_| SourceError::Gone)?;
            let interfaces = element.get_interfaces().await.map_err(|_| SourceError::Gone)?;
            let before = value_of(&conn, &target, &role, &state, &interfaces).await;
            if let Some(component) = proxy!(ComponentProxy, &conn, &target) {
                let _ = component.grab_focus().await;
            }
            let secure = role == "PasswordText";
            Ok::<_, SourceError>((before, !secure && interfaces.contains(Interface::EditableText) && interfaces.contains(Interface::Text), secure))
        })?;
        if caret_ready {
            cancel.check()?;
            let inserted = block_on(async {
                let caret = proxy!(TextProxy, &conn, &target)?.caret_offset().await.ok()?;
                let editable = proxy!(EditableTextProxy, &conn, &target)?;
                let length = i32::try_from(text.len()).ok()?;
                editable.insert_text(caret.max(0), text, length).await.ok()
            });
            if inserted == Some(true) {
                let after = block_on(async {
                    let element = accessible(&conn, &target).await?;
                    let role = format!("{:?}", element.get_role().await.ok()?);
                    let state = element.get_state().await.ok()?;
                    let interfaces = element.get_interfaces().await.ok()?;
                    value_of(&conn, &target, &role, &state, &interfaces).await
                });
                return Ok(Typed { method: TypeMethod::Caret, before, after });
            }
        }
        // No text interface or the insert failed: the key events of the session go to the focused element.
        cancel.check()?;
        self.send_keys(&typed_plan(text), cancel)?;
        std::thread::sleep(Duration::from_millis(80));
        let after = if secure_before {
            None
        } else {
            block_on(async {
                let element = accessible(&conn, &target).await?;
                let role = format!("{:?}", element.get_role().await.ok()?);
                let state = element.get_state().await.ok()?;
                let interfaces = element.get_interfaces().await.ok()?;
                value_of(&conn, &target, &role, &state, &interfaces).await
            })
        };
        Ok(Typed { method: TypeMethod::KeyEvents, before, after })
    }

    fn focus(&self, handle: u64, cancel: &Cancel) -> Result<String, SourceError> {
        cancel.check()?;
        let conn = self.connection()?;
        let target = self.target(handle)?;
        block_on(async {
            let component = proxy!(ComponentProxy, &conn, &target).ok_or(SourceError::Gone)?;
            match component.grab_focus().await {
                Ok(true) => Ok("Focused".to_string()),
                _ => Err(SourceError::failed("The app did not give the element the focus.")),
            }
        })
    }

    fn bring_to_front(&self, window: &DesktopWindow) -> Result<(), SourceError> {
        if !self.shared.wayland {
            let id = u32::try_from(window.id).map_err(|_| SourceError::Gone)?;
            if self.x11_active_id() == Some(id) {
                return Ok(());
            }
            let asked = self.shared.with_x11(|conn| request_activation(conn, id).then_some(())).is_some();
            if !asked {
                return Err(SourceError::NotInFront);
            }
            let deadline = Instant::now() + FRONT_WAIT;
            while Instant::now() < deadline {
                if self.x11_active_id() == Some(id) {
                    return Ok(());
                }
                std::thread::sleep(Duration::from_millis(50));
            }
            return Err(SourceError::NotInFront);
        }
        // Wayland: an app cannot be raised from outside. It passes when it is in front already, or takes the focus when asked.
        let target = self.handles.lock().unwrap_or_else(|e| e.into_inner()).frames.get(&window.id).cloned().ok_or(SourceError::Gone)?;
        let is_active = |shared: &Shared| shared.activated.lock().unwrap_or_else(|e| e.into_inner()).as_ref().is_some_and(|a| a.bus == target.0 && a.path == target.1);
        if is_active(&self.shared) {
            return Ok(());
        }
        if let Ok(conn) = self.connection() {
            let _ = block_on(async { proxy!(ComponentProxy, &conn, &target)?.grab_focus().await.ok() });
            let deadline = Instant::now() + FRONT_WAIT;
            while Instant::now() < deadline {
                if is_active(&self.shared) {
                    return Ok(());
                }
                std::thread::sleep(Duration::from_millis(50));
            }
        }
        Err(SourceError::failed(format!("Wayland does not let ironpet bring {} to the front. Bring it to the front on that computer and try again.", window.app)))
    }

    fn send_key(&self, stroke: &KeyStroke, cancel: &Cancel) -> Result<String, SourceError> {
        cancel.check()?;
        let plan = input::key_plan(stroke)?;
        self.send_keys(&plan, cancel)?;
        Ok("sent".into())
    }

    fn send_mouse(&self, point: Point, kind: &MouseKind, cancel: &Cancel) -> Result<String, SourceError> {
        cancel.check()?;
        match self.session().pointer() {
            Ok(_) => XInput::connect()?.send_mouse(point, kind, cancel),
            Err(reason) => Err(SourceError::failed(reason)),
        }
    }

    fn release(&self, handles: &[u64]) {
        let mut state = self.handles.lock().unwrap_or_else(|e| e.into_inner());
        for handle in handles {
            state.elements.remove(handle);
        }
    }

    fn bundle_id(&self, pid: u32) -> String {
        self.shared.app_of(pid, None).0
    }

    /// The `DocURI` of the window's `DocumentWeb` element. None when the window has none.
    fn window_url(&self, window: &DesktopWindow) -> Option<String> {
        let conn = self.shared.connection().ok()?;
        let target = self.frame_target(&conn, window).ok()?;
        let left = std::cell::Cell::new(SEARCH_NODES);
        block_on(find_document(&conn, target, 40, &left, Instant::now() + SEARCH_TIME))
    }

    /// Whether the element with the keyboard focus is a password field: the focused element of the active window. When the walk ends
    /// before it finds the focus and a password field shows in that window, the answer is true.
    fn focused_secure(&self) -> bool {
        let Ok(conn) = self.connection() else { return false };
        let Some(frame) = self.active_frame(&conn) else { return false };
        let left = std::cell::Cell::new(SEARCH_NODES);
        let seen = std::cell::Cell::new(false);
        match block_on(find_focus(&conn, frame, 40, &left, Instant::now() + SEARCH_TIME, &seen)) {
            Some(role) => role == "PasswordText",
            None => seen.get(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn with_no_accessibility_bus_the_source_is_unavailable_with_the_no_bus_text() {
        assert_eq!(support_for(false), DesktopSupport::Unavailable(NO_BUS.to_string()));
        assert_eq!(NO_BUS, "This session has no accessibility bus, so ironpet cannot read or operate other apps.");
        assert_eq!(support_for(true), DesktopSupport::Available);
    }

    #[test]
    fn a_failed_bus_connection_is_not_tried_again_for_30_seconds() {
        let shared = Shared::new();
        let mut tries = 0;
        assert!(shared.connection_with(|| { tries += 1; Err("no bus".into()) }).is_err());
        assert!(shared.connection_with(|| { tries += 1; Err("no bus".into()) }).is_err());
        assert_eq!(tries, 1);
        assert_eq!(support_for(shared.connection_with(|| Err("no bus".into())).is_ok()), DesktopSupport::Unavailable(NO_BUS.to_string()));
    }

    #[test]
    fn typed_text_becomes_a_keysym_down_and_up_for_each_character() {
        assert_eq!(typed_plan("a\n"), [(0x61, true), (0x61, false), (0xff0d, true), (0xff0d, false)]);
        assert_eq!(typed_plan("é")[0].0, 0xe9);
        assert_eq!(typed_plan("€")[0].0, 0x0100_20ac);
    }

    // MARK: The real source

    /// A GTK 3 window with a button, a text field and a password field, run by python3-gi. Needs a session bus with at-spi2-core, an X
    /// server and a window manager, so CI runs it under Xvfb and openbox (`linux-desktop.yml`) and it stays ignored everywhere else.
    const WINDOW: &str = r#"
import gi
gi.require_version('Gtk', '3.0')
from gi.repository import Gtk
count = [0]
win = Gtk.Window(title='ironpet-real-test')
box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=6)
button = Gtk.Button(label='Press me')
def clicked(b):
    count[0] += 1
    b.set_label('Pressed %d' % count[0])
button.connect('clicked', clicked)
name = Gtk.Entry()
name.get_accessible().set_name('Name')
secret = Gtk.Entry()
secret.set_visibility(False)
secret.set_text('hunter2')
secret.get_accessible().set_name('Secret')
for widget in (button, name, secret):
    box.add(widget)
win.add(box)
win.set_default_size(420, 260)
win.connect('destroy', Gtk.main_quit)
win.show_all()
Gtk.main()
"#;

    /// Closes the test window by its process id when the test ends, also when it fails.
    struct Window(std::process::Child);

    impl Drop for Window {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }

    fn find<'a>(node: &'a Node, role: &str, name: &str) -> Option<&'a Node> {
        if node.role == role && node.name.as_deref().is_some_and(|n| n.starts_with(name)) {
            return Some(node);
        }
        node.children.iter().find_map(|child| find(child, role, name))
    }

    fn dump(node: &Node, depth: usize, out: &mut String) {
        out.push_str(&format!("{}{} {:?} value={:?} secure={} focused={} frame={:?}\n", "  ".repeat(depth), node.role, node.name, node.value, node.secure, node.focused, node.frame));
        node.children.iter().for_each(|c| dump(c, depth + 1, out));
    }

    fn all_text(node: &Node, out: &mut String) {
        out.push_str(node.name.as_deref().unwrap_or(""));
        out.push_str(node.value.as_deref().unwrap_or(""));
        node.children.iter().for_each(|c| all_text(c, out));
    }

    fn window_of(source: &LinuxDesktop, pid: u32) -> DesktopWindow {
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            if let Some(found) = source.windows().ok().and_then(|all| all.into_iter().find(|w| w.pid == pid && w.title == "ironpet-real-test")) {
                // The accessibility tree shows a moment after the window does.
                if source.tree(&Root::Window(found.clone()), 3, &Budget::new(50, Duration::from_secs(3))).is_ok_and(|n| n.child_count > 0) {
                    return found;
                }
            }
            assert!(Instant::now() < deadline, "the GTK window never showed in the window list and the accessibility bus");
            std::thread::sleep(Duration::from_millis(250));
        }
    }

    fn read(source: &LinuxDesktop, window: &DesktopWindow) -> Node {
        source.tree(&Root::Window(window.clone()), 14, &Budget::new(3000, Duration::from_secs(10))).expect("the window reads")
    }

    #[test]
    #[ignore = "needs an X server, a window manager, a session bus with at-spi2-core and python3-gi (linux-desktop.yml)"]
    fn linux_real_gtk_window_is_read_operated_and_keyed() {
        let child = Window(std::process::Command::new("python3").args(["-c", WINDOW]).env_remove("GTK_MODULES").env_remove("NO_AT_BRIDGE").spawn().expect("python3 with gi starts"));
        let pid = child.0.id();
        let source = LinuxDesktop::new();
        assert_eq!(source.support(), DesktopSupport::Available);
        let window = window_of(&source, pid);
        let cancel = Cancel::new();

        // S2: the outline lists the button and both fields, and the password field shows no value and never its text.
        let tree = read(&source, &window);
        let mut shown = String::new();
        dump(&tree, 0, &mut shown);
        println!("{shown}");
        let button = find(&tree, "Button", "Press me").expect("the button is listed").clone();
        let field = find(&tree, "Text", "Name").expect("the text field is listed").clone();
        let secret = find(&tree, "PasswordText", "Secret").expect("the password field is listed").clone();
        assert!(secret.secure && secret.value.is_none(), "{secret:?}");
        let mut text = String::new();
        all_text(&tree, &mut text);
        assert!(!text.contains("hunter2"), "the password leaked into the outline");
        assert!(source.bundle_id(pid).starts_with("python"), "{}", source.bundle_id(pid));

        // S3: press changes the label, type_text and set_value fill the field, focus takes the focus.
        let pressed = source.press(button.handle, &cancel);
        assert!(pressed.is_ok(), "{pressed:?}");
        std::thread::sleep(Duration::from_millis(300));
        assert!(find(&read(&source, &window), "Button", "Pressed 1").is_some(), "the button's action did not run");
        source.focus(field.handle, &cancel).expect("focus");
        let typed = source.type_text(field.handle, "hello", &cancel).expect("type");
        assert_eq!((typed.method, typed.after.as_deref()), (TypeMethod::Caret, Some("hello")), "{typed:?}");
        source.set_value(field.handle, "world", &cancel).expect("set value");
        assert_eq!(find(&read(&source, &window), "Text", "Name").and_then(|n| n.value.clone()).as_deref(), Some("world"));

        // The password field is the focused secure element while it has the focus, and the text field is not.
        source.focus(secret.handle, &cancel).expect("focus secret");
        std::thread::sleep(Duration::from_millis(200));
        assert!(source.focused_secure(), "a focused password field is secure");
        source.focus(field.handle, &cancel).expect("focus name");
        std::thread::sleep(Duration::from_millis(200));
        assert!(!source.focused_secure());

        // S4: the window comes to the front, a key arrives in it, a click on the button's centre runs its action, and the pointer goes back.
        source.bring_to_front(&window).expect("in front");
        assert_eq!(source.frontmost_pid(), Some(pid));
        source.set_value(field.handle, "", &cancel).expect("clear");
        source.send_key(&ironpet_shell_core::device_tools::desktop::keys::parse("x", ironpet_shell_core::setup::Platform::Linux).unwrap(), &cancel).expect("key");
        std::thread::sleep(Duration::from_millis(300));
        assert_eq!(find(&read(&source, &window), "Text", "Name").and_then(|n| n.value.clone()).as_deref(), Some("x"), "the key did not arrive");
        let centre = source.frame(button.handle).expect("the button has a frame").center();
        assert_eq!(source.window_at(centre), Some(pid));
        let (conn, number) = x11rb::rust_connection::RustConnection::connect(None).unwrap();
        let root = conn.setup().roots[number].root;
        conn.warp_pointer(x11rb::NONE, root, 0, 0, 0, 0, 5, 5).unwrap();
        conn.flush().unwrap();
        source.send_mouse(centre, &MouseKind::Click { button: ironpet_shell_core::device_tools::desktop::MouseButton::Left, count: 1, modifiers: Default::default() }, &cancel).expect("click");
        std::thread::sleep(Duration::from_millis(300));
        assert!(find(&read(&source, &window), "Button", "Pressed 2").is_some(), "the click did not reach the button");
        let at = conn.query_pointer(root).unwrap().reply().unwrap();
        assert_eq!((at.root_x, at.root_y), (5, 5), "the pointer was not put back");

        // Cancel stops an input before it is sent.
        let stopped = Cancel::new();
        stopped.stop("test");
        assert_eq!(source.send_key(&ironpet_shell_core::device_tools::desktop::keys::parse("y", ironpet_shell_core::setup::Platform::Linux).unwrap(), &stopped), Err(SourceError::Cancelled));

        // The window is closed by its process id (`Window::drop`), and nothing else is touched.
        drop(child);
    }
}
