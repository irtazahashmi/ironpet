//! The Skills group of Settings, General, against a host that answers its routes (S1, S7, S8).

use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpListener;
use std::sync::mpsc::channel;
use std::sync::{Arc, Mutex};
use std::thread;

use gpui::TestAppContext;
use ironpet_shell_core::client::Client;
use ironpet_shell_core::desktop_settings::SettingsStore;

use super::*;
use crate::state::Setup;

const LIST: &str = r#"{"skills":[{"name":"ironpet-pets","summary":"Draw a pet","state":"not_installed","installed_for":[]},{"name":"ironpet-automations","summary":"Automations","state":"outdated","installed_for":[]}],"auto_update":true}"#;
const INSTALLED: &str = r#"{"skill":{"name":"ironpet-pets","summary":"Draw a pet","state":"installed","installed_for":["Claude Code","Codex and others"]},"problems":["Cursor: is a different skill with the same name"]}"#;

/// A host that answers the skills routes, or 404 for them when `old`, and records each request line.
fn host(old: bool) -> (String, Arc<Mutex<Vec<String>>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let seen = Arc::new(Mutex::new(Vec::new()));
    let log = seen.clone();
    thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(stream) = stream else { return };
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut line = String::new();
            reader.read_line(&mut line).unwrap();
            let mut length = 0usize;
            loop {
                let mut h = String::new();
                reader.read_line(&mut h).unwrap();
                if h.trim().is_empty() {
                    break;
                }
                if let Some((k, v)) = h.split_once(':') {
                    if k.eq_ignore_ascii_case("content-length") {
                        length = v.trim().parse().unwrap_or(0);
                    }
                }
            }
            let mut body = vec![0u8; length];
            reader.read_exact(&mut body).unwrap();
            let line = line.trim_end().to_string();
            let (status, answer) = if line.starts_with("GET /v1/settings/skills") {
                if old {
                    ("404 Not Found", r#"{"error":{"code":"not_found","message":"not found"}}"#)
                } else {
                    ("200 OK", LIST)
                }
            } else if line.starts_with("POST /v1/settings/skills/ironpet-pets/install") {
                ("200 OK", INSTALLED)
            } else {
                ("200 OK", "{}")
            };
            log.lock().unwrap().push(line);
            let reply = format!(
                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{answer}",
                answer.len()
            );
            let mut out = stream;
            out.write_all(reply.as_bytes()).unwrap();
        }
    });
    (url, seen)
}

fn view(cx: &mut TestAppContext, old: bool) -> (gpui::WindowHandle<SettingsView>, Arc<Mutex<Vec<String>>>, tempfile::TempDir) {
    let (url, seen) = host(old);
    let dir = tempfile::tempdir().unwrap();
    let (commands, _unused) = channel();
    let state = cx.new(|_| {
        let mut state = AppState::new(commands);
        state.setup = Some(Setup {
            client: Arc::new(Client::new(&url, Some("t".into()))),
            settings: Arc::new(SettingsStore::new(dir.path().join("s.json"))),
            host_name: "Studio".into(),
        });
        state
    });
    let window = cx.add_window(|_, cx| SettingsView::new(state.clone(), cx));
    (window, seen, dir)
}

fn wait(cx: &mut TestAppContext, mut done: impl FnMut(&mut TestAppContext) -> bool) {
    for _ in 0..50 {
        cx.run_until_parked();
        if done(cx) {
            return;
        }
        thread::sleep(std::time::Duration::from_millis(40));
    }
    panic!("the host did not answer in time");
}

#[gpui::test]
fn pressing_install_sends_the_post_and_the_row_changes(cx: &mut TestAppContext) {
    let (window, seen, _dir) = view(cx, false);
    wait(cx, |cx| window.read_with(cx, |v, _| v.pages.skills.rows().len()).unwrap() == 2);
    let before = window.read_with(cx, |v, _| ironpet_shell_core::skills::status_text(&v.pages.skills.rows()[0])).unwrap();
    assert_eq!(before, "Not installed");
    window
        .update(cx, |v, _, cx| {
            v.run_pages(cx, |pages, client| {
                pages.skills.install(client, "ironpet-pets");
                Effect::None
            })
        })
        .unwrap();
    wait(cx, |_| seen.lock().unwrap().iter().any(|l| l.starts_with("POST /v1/settings/skills/ironpet-pets/install")));
    wait(cx, |cx| window.read_with(cx, |v, _| v.pages.skills.rows()[0].state == "installed").unwrap());
    let (text, problem) = window
        .read_with(cx, |v, _| {
            (
                ironpet_shell_core::skills::status_text(&v.pages.skills.rows()[0]),
                v.pages.skills.problems.get("ironpet-pets").cloned(),
            )
        })
        .unwrap();
    assert_eq!(text, "Installed for Claude Code, Codex and others");
    assert_eq!(problem.as_deref(), Some("Cursor: is a different skill with the same name"));
}

#[gpui::test]
fn a_server_without_the_routes_shows_only_the_too_old_note(cx: &mut TestAppContext) {
    let (window, _seen, _dir) = view(cx, true);
    wait(cx, |cx| window.read_with(cx, |v, _| v.pages.skills.too_old()).unwrap());
    let rows = window.read_with(cx, |v, _| v.pages.skills.rows().len()).unwrap();
    assert_eq!(rows, 0);
    assert_eq!(
        ironpet_shell_core::skills::too_old_text("Studio"),
        "This server's ironpet is too old to manage skills from here. Update ironpet on Studio."
    );
}
