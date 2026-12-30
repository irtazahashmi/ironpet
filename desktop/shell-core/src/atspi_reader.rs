//! Reads the windows of a call app over AT-SPI, the accessibility bus of Linux, into `CallNode` trees for the roster parsers. Pure Rust
//! over D-Bus, so it needs no system library and works on X11 and Wayland alike.
//!
//! It needs an accessibility bus (`org.a11y.Bus` on the session bus) and an app that publishes its tree. Chromium publishes the page of a
//! browser only when it detects an assistive technology or is started with `--force-renderer-accessibility`. Teams for Linux is an
//! Electron app and has the same rule. Without the tree, the read gives nothing and the call is named by voice only.
//!
//! It keeps names and times only: `call_window::keep_*` decide what of an element is kept, so chat text and other titles never leave
//! this module. It reads when a recording asks, once a second, and never in the background.

use atspi::proxy::accessible::AccessibleProxy;
use atspi::proxy::bus::BusProxy;
use atspi::proxy::component::ComponentProxy;
use atspi::{CoordType, Role};
use zbus::{names::BusName, proxy::CacheProperties};
use futures_lite::future::block_on;

use crate::call_apps::{program_name, CallApp};
use crate::call_roster::CallNode;
use crate::call_window::{keep_classes, keep_title, keep_value, opens_tile, MAX_ELEMENTS, READ_BUDGET_MS};

const REGISTRY_NAME: &str = "org.a11y.atspi.Registry";
const REGISTRY_ROOT: &str = "/org/a11y/atspi/accessible/root";

pub struct Reader {
    conn: zbus::Connection,
    /// The program names of a process, to tell which app a bus name is. The default reads `/proc`; tests give their own.
    programs_of: Box<dyn Fn(u32) -> Vec<String> + Send + Sync>,
}

/// The names `/proc/<pid>` gives for a process: its executable's file name and its `comm`.
fn proc_programs(pid: u32) -> Vec<String> {
    let exe = std::fs::read_link(format!("/proc/{pid}/exe")).ok().map(|p| program_name(&p.to_string_lossy()));
    let comm = std::fs::read_to_string(format!("/proc/{pid}/comm")).ok().map(|c| program_name(c.trim()));
    [exe, comm].into_iter().flatten().collect()
}

impl Reader {
    /// Connects to the accessibility bus the session bus points to.
    pub fn connect() -> Result<Reader, String> {
        block_on(async {
            let session = zbus::Connection::session().await.map_err(|e| format!("no session bus: {e}"))?;
            let address = BusProxy::new(&session).await.map_err(|e| format!("no accessibility bus: {e}"))?.get_address().await.map_err(|e| format!("no accessibility bus: {e}"))?;
            Self::connect_to_async(&address).await
        })
    }

    /// Connects to a bus by its address. Tests use it with a private bus.
    pub fn connect_to(address: &str) -> Result<Reader, String> {
        block_on(Self::connect_to_async(address))
    }

    async fn connect_to_async(address: &str) -> Result<Reader, String> {
        let builder = zbus::connection::Builder::address(address).map_err(|e| format!("bad bus address: {e}"))?;
        Ok(Reader { conn: builder.build().await.map_err(|e| format!("cannot connect: {e}"))?, programs_of: Box::new(proc_programs) })
    }

    /// Replaces how a process is matched to a program. For tests, whose mock apps are the test process itself.
    pub fn with_program_lookup(mut self, lookup: impl Fn(u32) -> Vec<String> + Send + Sync + 'static) -> Reader {
        self.programs_of = Box::new(lookup);
        self
    }

    /// The top-level windows of every running app whose program belongs to `app`, as trees.
    pub fn windows_of(&self, app: &CallApp) -> Vec<CallNode> {
        block_on(self.windows_of_async(app))
    }

    async fn windows_of_async(&self, app: &CallApp) -> Vec<CallNode> {
        let mut windows = Vec::new();
        let Ok(root) = self.proxy(REGISTRY_NAME, REGISTRY_ROOT).await else { return windows };
        let Ok(apps) = root.get_children().await else { return windows };
        let started = std::time::Instant::now();
        let mut budget = MAX_ELEMENTS;
        for candidate in apps {
            let (Some(name), path) = (candidate.name_as_str(), candidate.path_as_str()) else { continue };
            if !self.belongs_to(name, app).await {
                continue;
            }
            let Ok(application) = self.proxy(name, path).await else { continue };
            let Ok(frames) = application.get_children().await else { continue };
            for frame in frames {
                let Some(frame_name) = frame.name_as_str() else { continue };
                if let Some(node) = self.read(frame_name, frame.path_as_str(), 60, false, &mut budget, started).await {
                    windows.push(node);
                }
            }
        }
        windows
    }

    /// Whether the process behind a bus name runs one of the app's programs.
    async fn belongs_to(&self, bus_name: &str, app: &CallApp) -> bool {
        let Ok(dbus) = zbus::fdo::DBusProxy::new(&self.conn).await else { return false };
        let Ok(name) = BusName::try_from(bus_name) else { return false };
        let Ok(pid) = dbus.get_connection_unix_process_id(name).await else { return false };
        (self.programs_of)(pid).iter().any(|p| app.programs.contains(&p.as_str()))
    }

    async fn proxy(&self, name: &str, path: &str) -> zbus::Result<AccessibleProxy<'static>> {
        AccessibleProxy::builder(&self.conn).destination(name.to_string())?.path(path.to_string())?.cache_properties(CacheProperties::No).build().await
    }

    fn read<'a>(
        &'a self,
        name: &'a str,
        path: &'a str,
        depth: usize,
        in_tile: bool,
        budget: &'a mut usize,
        started: std::time::Instant,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = Option<CallNode>> + 'a>> {
        Box::pin(async move {
            if *budget == 0 || depth == 0 || started.elapsed().as_millis() as u64 > READ_BUDGET_MS * 4 {
                return None;
            }
            *budget -= 1;
            let proxy = self.proxy(name, path).await.ok()?;
            let role = role_name(proxy.get_role().await.unwrap_or(Role::Invalid));
            let mut node = CallNode::new(role);
            let label = AccessibleProxy::name(&proxy).await.unwrap_or_default();
            if let Ok(attributes) = proxy.get_attributes().await {
                if let Some(class) = attributes.get("class") {
                    node.dom_classes = keep_classes(class);
                }
            }
            let title = keep_title(&label).then(|| label.clone());
            let in_tile = in_tile || opens_tile(title.as_deref(), &node.dom_classes);
            if in_tile {
                node.value = keep_value(role, &label);
            }
            node.title = title;
            if let Ok(component) = ComponentProxy::builder(&self.conn).destination(name.to_string()).ok()?.path(path.to_string()).ok()?.cache_properties(CacheProperties::No).build().await {
                if let Ok((x, y, w, h)) = component.get_extents(CoordType::Screen).await {
                    (node.x, node.y, node.width, node.height) = (x as f64, y as f64, w as f64, h as f64);
                }
            }
            if let Ok(children) = proxy.get_children().await {
                for child in children {
                    let Some(child_name) = child.name_as_str() else { continue };
                    if let Some(read) = self.read(child_name, child.path_as_str(), depth - 1, in_tile, budget, started).await {
                        node.children.push(read);
                    }
                }
            }
            Some(node)
        })
    }
}

/// The role names the roster parsers use.
fn role_name(role: Role) -> &'static str {
    match role {
        Role::Frame | Role::Window | Role::Dialog => "Window",
        Role::DocumentWeb => "WebArea",
        Role::MenuItem => "MenuItem",
        Role::Label | Role::Static | Role::Text | Role::Paragraph => "StaticText",
        Role::Image => "Image",
        _ => "Group",
    }
}
