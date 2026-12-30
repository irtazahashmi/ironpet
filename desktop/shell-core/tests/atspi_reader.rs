//! The AT-SPI reader against a made-up accessibility bus: a private D-Bus whose "Teams" and "browser" apps publish the window
//! structures of the roster fixtures. No real app and no real call: the trees are the hand-written ones the parsers are tested with.
#![cfg(target_os = "linux")]

mod common;

use std::collections::HashMap;
use std::io::{BufRead, BufReader};
use std::process::{Child, Command, Stdio};

use common::{fixture, windows};
use futures_lite::future::block_on;
use ironpet_shell_core::atspi_reader::Reader;
use ironpet_shell_core::call_apps::app_by_id;
use ironpet_shell_core::call_roster::CallNode;
use ironpet_shell_core::call_window;
use zbus::zvariant::OwnedObjectPath;

struct Acc {
    name: String,
    role: u32,
    class: Option<String>,
    children: Vec<(String, OwnedObjectPath)>,
}

#[zbus::interface(name = "org.a11y.atspi.Accessible")]
impl Acc {
    #[zbus(property)]
    fn name(&self) -> String {
        self.name.clone()
    }
    #[zbus(property)]
    fn child_count(&self) -> i32 {
        self.children.len() as i32
    }
    fn get_children(&self) -> Vec<(String, OwnedObjectPath)> {
        self.children.clone()
    }
    fn get_role(&self) -> u32 {
        self.role
    }
    fn get_attributes(&self) -> HashMap<String, String> {
        self.class.iter().map(|c| ("class".to_string(), c.clone())).collect()
    }
}

struct Comp((i32, i32, i32, i32));

#[zbus::interface(name = "org.a11y.atspi.Component")]
impl Comp {
    fn get_extents(&self, _coord: u32) -> (i32, i32, i32, i32) {
        self.0
    }
}

struct Daemon(Child);

impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// A private session bus, or None when the machine has no `dbus-daemon`.
fn bus() -> Option<(Daemon, String)> {
    let mut child = Command::new("dbus-daemon").args(["--session", "--nofork", "--nopidfile", "--print-address=1"]).stdout(Stdio::piped()).stderr(Stdio::null()).spawn().ok()?;
    let mut line = String::new();
    BufReader::new(child.stdout.take()?).read_line(&mut line).ok()?;
    Some((Daemon(child), line.trim().to_string()))
}

fn role_of(node: &CallNode) -> u32 {
    (match node.role.as_str() {
        "Window" => atspi::Role::Frame,
        "WebArea" => atspi::Role::DocumentWeb,
        "MenuItem" => atspi::Role::MenuItem,
        "StaticText" => atspi::Role::Label,
        "Image" => atspi::Role::Image,
        _ => atspi::Role::Filler,
    }) as u32
}

/// Publishes `node` and what is below it at `path`, returning its reference.
async fn publish(conn: &zbus::Connection, bus: &str, path: &str, node: &CallNode, chat: bool) -> (String, OwnedObjectPath) {
    let mut children = Vec::new();
    for (i, child) in node.children.iter().enumerate() {
        children.push(Box::pin(publish(conn, bus, &format!("{path}/{i}"), child, chat)).await);
    }
    // What a real app publishes: the name of a text is its text, and every element has its HTML classes.
    let name = if node.role == "StaticText" { node.value.clone() } else { node.title.clone() }.unwrap_or_default();
    let acc = Acc { name, role: role_of(node), class: (!node.dom_classes.is_empty()).then(|| node.dom_classes.join(" ")), children };
    conn.object_server().at(path, acc).await.unwrap();
    conn.object_server().at(path, Comp((node.x as i32, node.y as i32, node.width as i32, node.height as i32))).await.unwrap();
    (bus.to_string(), OwnedObjectPath::try_from(path.to_string()).unwrap())
}

struct Mock {
    _daemon: Daemon,
    _conn: zbus::Connection,
    address: String,
}

/// Starts a bus with one app that shows `windows`, and the registry that lists it.
fn mock(windows: Vec<CallNode>, extra_text: Option<&str>) -> Option<Mock> {
    let (daemon, address) = bus()?;
    let conn = block_on(async {
        let conn = zbus::connection::Builder::address(address.as_str()).unwrap().build().await.unwrap();
        let unique = conn.unique_name().unwrap().to_string();
        let mut frames = Vec::new();
        for (i, window) in windows.iter().enumerate() {
            frames.push(publish(&conn, &unique, &format!("/app/w{i}"), window, false).await);
        }
        if let Some(text) = extra_text {
            // Chat text next to the tiles. The reader must not keep it.
            let mut chat = CallNode::new("StaticText");
            chat.value = Some(text.into());
            frames.push(publish(&conn, &unique, "/app/chat", &chat, true).await);
        }
        conn.object_server().at("/app", Acc { name: "app".into(), role: atspi::Role::Application as u32, class: None, children: frames }).await.unwrap();
        conn.object_server()
            .at("/org/a11y/atspi/accessible/root", Acc { name: "main".into(), role: atspi::Role::Application as u32, class: None, children: vec![(unique, OwnedObjectPath::try_from("/app").unwrap())] })
            .await
            .unwrap();
        conn.request_name("org.a11y.atspi.Registry").await.unwrap();
        conn
    });
    Some(Mock { _daemon: daemon, _conn: conn, address })
}

fn reader(mock: &Mock, program: &'static str) -> Reader {
    Reader::connect_to(&mock.address).unwrap().with_program_lookup(move |_| vec![program.to_string()])
}

#[test]
fn teams_names_come_through_the_accessibility_bus() {
    let Some(mock) = mock(windows(&fixture("teams_gallery_tomas")), Some("Quarterly numbers, message from Sam")) else {
        eprintln!("no dbus-daemon on this computer: the AT-SPI reader is not tested here");
        return;
    };
    let teams = app_by_id("teams").unwrap();
    let read = reader(&mock, "ms-teams").windows_of(teams);
    assert!(!read.is_empty());
    let roster = call_window::roster(teams, &read).expect("the window is understood");
    assert_eq!(roster.local_name.as_deref(), Some("Mara Lindqvist"));
    assert_eq!(roster.active_speaker().as_deref(), Some("Tomas Berg"));
    // Only names and the classes of the parsers are kept: the chat text and the other classes are not in the tree.
    let mut texts = Vec::new();
    let mut classes = Vec::new();
    for window in &read {
        window.visit(&mut |n| {
            texts.extend(n.title.clone());
            texts.extend(n.value.clone());
            classes.extend(n.dom_classes.clone());
        });
    }
    assert!(texts.iter().all(|t| !t.contains("Quarterly")), "{texts:?}");
    assert!(classes.iter().all(|c| c == "vdi-frame-occlusion"), "{classes:?}");
}

#[test]
fn meet_names_come_through_the_accessibility_bus() {
    let mut window = CallNode::new("Window");
    window.children = windows(&fixture("meet_grid_ines_marked"));
    let Some(mock) = mock(vec![window], None) else { return };
    let chrome = app_by_id("chrome").unwrap();
    let roster = call_window::roster(chrome, &reader(&mock, "chrome").windows_of(chrome)).expect("the page is understood");
    assert_eq!(roster.active_speaker().as_deref(), Some("Ines Duarte"));
}

#[test]
fn an_app_that_is_not_the_one_asked_for_is_not_read() {
    let Some(mock) = mock(windows(&fixture("teams_gallery_tomas")), None) else { return };
    assert!(reader(&mock, "notepad").windows_of(app_by_id("teams").unwrap()).is_empty());
}

#[test]
fn a_missing_bus_is_an_error_and_not_a_hang() {
    assert!(Reader::connect_to("unix:path=/nonexistent/bus").is_err());
}
