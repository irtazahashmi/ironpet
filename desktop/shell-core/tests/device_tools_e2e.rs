//! The tool channel against a real `IronPetHost`: the desktop client's channel module opens `GET /v1/phone-tools` through
//! `ironpet-front` (pinned TLS on this computer's LAN address), and the host's agent calls its tools through an MCP `tools/call`
//! posted to the agent listener with the token from the throwaway root. No model runs. It needs the Swift products, so it is ignored
//! in a plain `cargo test`. Set `IRONPET_HOST_EXE` and `IRONPET_STUB_EXE` to `IronPetHost` and `IronPetStubAgent`. Run it with `--test-threads=1`: two hosts started at once
//! fight over the front's listener and some tests then fail to pair.
//!
//! - S1, S2: a command and the file tools run on the client, and `files_edit` after a change on disk fails.
//! - S3: two clients on one host, and the agent names one.
//! - S4: a closed channel fails the call at once and nothing runs after the channel opens again.
//! - S5: with the switch off the host lists no tool of the client.
//! - Notifications: with a fake `Notify`, the agent's `notify` call shows a notification with the From line, follows its own switch
//!   and is logged with the title only.
//! - Screen: with a fake `ScreenSource`, the agent's `screen_capture` call gets a text block and an image block that is the one the
//!   client sent, byte for byte, and follows its own switch.
//! - Desktop control: with a fake `DesktopSource`, the agent lists the nine tools only while the switch is on, reads a window, presses an
//!   element by its ref on the client, and the client's log never holds a typed text.
//! - Calendar and Reminders: with a fake `CalendarSource`, the agent lists the five tools only while the switch is on, reads tomorrow's
//!   events, adds a reminder with an alarm, and the client's log never holds a title.
//! - S7: the connection drops during a call, the command keeps running, and `shell_output` reads it after the reconnect.
//! - Connections on this computer: a local-command MCP server (the fixture in `tests/fixtures/`) is listed as `<device>__<slug>_<tool>`
//!   with "Runs on <device>.", its tools run with the arguments unchanged and its image and `isError` come back, a closed channel
//!   fails a call at once and runs nothing after it reopens, and with the switch off nothing is listed and no process is left.

use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{channel, Receiver};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use ironpet_front::{lan_address, phone_link, Front, FrontConfig, Identity};
use ironpet_shell_core::device_tools::calendar::{Access, CalendarApp, CalendarSource, CalendarSupport, Event, EventDraft, Reminder, ReminderDraft};
use ironpet_shell_core::device_tools::channel::Status;
use ironpet_shell_core::device_tools::desktop::{Budget, DesktopSource, DesktopSupport, DesktopWindow, MouseKind, Node, Point, Rect, Root, SourceError, TypeMethod, Typed};
use ironpet_shell_core::device_tools::groups::Group;
use ironpet_shell_core::device_tools::notify::{Notify, NotifyOutcome};
use ironpet_shell_core::device_tools::screen::{self, DisplayInfo, ScreenPermission, ScreenSource, Support, WindowInfo};
use ironpet_shell_core::device_tools::service::{Availability, ToolService};
use ironpet_shell_core::secret::MemoryStore;
use ironpet_shell_core::pairing::{pair, Pairing, PairingLink, PairingStore};
use serde_json::{json, Value};

struct Host {
    child: Child,
    lines: Mutex<Receiver<String>>,
}

impl Drop for Host {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn env_path(name: &str) -> PathBuf {
    PathBuf::from(std::env::var_os(name).unwrap_or_else(|| panic!("{name} is not set")))
}

fn wait_for_line(host: &Host, prefix: &str) -> String {
    let deadline = Instant::now() + Duration::from_secs(60);
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        match host.lines.lock().unwrap().recv_timeout(left) {
            Ok(line) => {
                if let Some(rest) = line.strip_prefix(prefix) {
                    return rest.trim().to_string();
                }
            }
            Err(_) => panic!("the host did not print a line starting with {prefix:?}"),
        }
    }
}

fn wait_until(what: &str, seconds: u64, mut done: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(seconds);
    while Instant::now() < deadline {
        if done() {
            return;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    panic!("timed out waiting for {what}");
}

struct Rig {
    _host: Host,
    work: tempfile::TempDir,
    data: PathBuf,
    front_port: u16,
    fingerprint: String,
    lan: std::net::IpAddr,
    loopback_link: String,
    port: u16,
    front: Mutex<Option<Front>>,
    /// A device paired over loopback, which asks the host for the next single-use pairing code.
    helper: Mutex<Option<Pairing>>,
}

impl Rig {
    fn start() -> Self {
        let work = tempfile::tempdir().unwrap();
        let data = work.path().join("data");
        let bin = work.path().join("bin");
        std::fs::create_dir_all(&bin).unwrap();
        std::fs::copy(env_path("IRONPET_STUB_EXE"), bin.join("cursor-agent")).unwrap();
        let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
        let mut path = vec![bin.clone()];
        path.extend(std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default()));
        let path = std::env::join_paths(path).unwrap();
        let mut child = Command::new(env_path("IRONPET_HOST_EXE"))
            .args(["--port", &port.to_string(), "--auto-allow", "--name", "Test host"])
            .env("IRONPET_ROOT", &data)
            .env("IRONPET_LOGIN_PATH", &path)
            .env("PATH", &path)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .expect("cannot start IronPetHost");
        let stdout = child.stdout.take().unwrap();
        let (tx, lines) = channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                let _ = tx.send(line);
            }
        });
        let host = Host { child, lines: Mutex::new(lines) };
        wait_for_line(&host, "ironpet host listening");
        let loopback_link = wait_for_line(&host, "pairing loopback ");
        let identity = Identity::load(&data.join("tls")).unwrap();
        let fingerprint = identity.fingerprint();
        let lan = lan_address().expect("this computer has a LAN address");
        // A fixed port, so the front can be stopped and started again at the same address.
        let front_port = std::net::TcpListener::bind((lan, 0)).unwrap().local_addr().unwrap().port();
        let front = Front::start(FrontConfig { listen: (lan, front_port).into(), upstream: ([127, 0, 0, 1], port + 1).into(), identity }).unwrap();
        Self { _host: host, work, data, front_port, fingerprint, lan, loopback_link, port, front: Mutex::new(Some(front)), helper: Mutex::new(None) }
    }

    fn drop_front(&self) {
        if let Some(front) = self.front.lock().unwrap().take() {
            front.stop();
        }
    }

    fn start_front(&self) {
        wait_until("the front's port", 10, || {
            let identity = Identity::load(&self.data.join("tls")).unwrap();
            match Front::start(FrontConfig { listen: (self.lan, self.front_port).into(), upstream: ([127, 0, 0, 1], self.port + 1).into(), identity }) {
                Ok(front) => {
                    *self.front.lock().unwrap() = Some(front);
                    true
                }
                Err(_) => false,
            }
        });
    }

    /// A new single-use loopback link. The first is the one the host printed. The next ones come from a device paired over loopback.
    fn next_loopback_link(&self) -> String {
        let mut helper = self.helper.lock().unwrap();
        let Some(helper_pairing) = helper.as_ref() else {
            // The printed link goes to the helper, so the clients under test always get a link the helper asked for.
            let link = PairingLink::parse(&self.loopback_link).unwrap();
            let store = PairingStore::with_store(self.work.path().join("helper/desktop-pairing.json"), Box::new(MemoryStore::new()));
            *helper = Some(pair(&link, "Helper", &store, Duration::from_millis(200), || {}).expect("the helper pairs over loopback"));
            drop(helper);
            return self.next_loopback_link();
        };
        let answer: Value = ureq::post(&format!("{}/v1/devices/pairing", helper_pairing.base_url))
            .set("Authorization", &format!("Bearer {}", helper_pairing.token))
            .send_json(json!({}))
            .expect("the helper asks for a pairing code")
            .into_json()
            .unwrap();
        answer["link"].as_str().unwrap().to_string()
    }

    /// Pairs a client named `name` with its own config folder, and opens its channel.
    fn client(&self, name: &str) -> Client {
        self.client_with(name, ironpet_shell_core::device_tools::local_servers::LocalStore::new)
    }

    /// A client whose local servers keep their values in the store `local` makes for the client's config folder.
    fn client_with(&self, name: &str, local: impl FnOnce(&Path) -> ironpet_shell_core::device_tools::local_servers::LocalStore) -> Client {
        let loopback = self.next_loopback_link();
        let link = phone_link(&loopback, &self.lan.to_string(), self.front_port, &self.fingerprint).unwrap();
        let link = PairingLink::parse(&link).unwrap();
        let config = self.work.path().join(format!("config-{}", name.replace(' ', "-")));
        let store = PairingStore::with_store(config.join("desktop-pairing.json"), Box::new(MemoryStore::new()));
        let pairing = pair(&link, name, &store, Duration::from_millis(200), || {}).expect("pairing over pinned TLS");
        let service = ToolService::with_local(&config, local(&config));
        let shown = Arc::new(Recorder::default());
        service.set_notifier(shown.clone());
        service.set_screen_source(Arc::new(FakeScreen));
        let desktop = Arc::new(FakeDesktop::default());
        service.set_desktop_source(desktop.clone());
        let calendar = Arc::new(FakeCalendar::default());
        service.set_calendar_source(calendar.clone());
        Client { service, pairing, config, shown, desktop, calendar }
    }

    /// What `ironpet mcp` does: one JSON-RPC message to the host's agent listener with the local token.
    fn mcp(&self, method: &str, params: Value) -> Value {
        let port = std::fs::read_to_string(self.data.join("port")).unwrap().trim().to_string();
        let token = std::fs::read_to_string(self.data.join("token")).unwrap().trim().to_string();
        let body = json!({"jsonrpc": "2.0", "id": 1, "method": method, "params": params});
        let answer = ureq::post(&format!("http://127.0.0.1:{port}/mcp"))
            .set("x-ironpet-token", &token)
            .set("x-ironpet-agent", "claude")
            .timeout(Duration::from_secs(90))
            .send_json(body)
            .expect("the agent listener answers");
        answer.into_json().unwrap()
    }

    /// The `result` of an MCP `tools/call` as the host's agent gets it.
    fn call_raw(&self, name: &str, arguments: Value) -> Value {
        self.mcp("tools/call", json!({"name": name, "arguments": arguments}))["result"].clone()
    }

    fn tools(&self) -> Vec<Value> {
        self.mcp("tools/list", json!({}))["result"]["tools"]
            .as_array()
            .unwrap()
            .clone()
    }

    fn tool_names(&self) -> Vec<String> {
        self.mcp("tools/list", json!({}))["result"]["tools"].as_array().unwrap().iter().map(|t| t["name"].as_str().unwrap().to_string()).collect()
    }

    /// Calls `<prefix>__<tool>` and returns the whole `result` of the agent's answer.
    fn call_result(&self, prefix: &str, tool: &str, arguments: Value) -> Value {
        self.mcp("tools/call", json!({"name": format!("{prefix}__{tool}"), "arguments": arguments}))["result"].clone()
    }

    /// Calls `<prefix>__<tool>` and returns its text and whether it is an error.
    fn call(&self, prefix: &str, tool: &str, arguments: Value) -> (String, bool) {
        let answer = self.mcp("tools/call", json!({"name": format!("{prefix}__{tool}"), "arguments": arguments}));
        let result = &answer["result"];
        let text = result["content"][0]["text"].as_str().unwrap_or_else(|| panic!("no text in {answer}")).to_string();
        (text, result["isError"].as_bool().unwrap_or(false))
    }
}

/// A `Notify` that shows nothing and keeps what it was asked to show.
#[derive(Default)]
struct Recorder(Mutex<Vec<(String, String)>>);

impl Notify for Recorder {
    fn show(&self, title: &str, body: &str) -> NotifyOutcome {
        self.0.lock().unwrap().push((title.into(), body.into()));
        NotifyOutcome::Shown
    }
}

/// Two made-up displays. The first one is a 5120x2880 picture with a pattern, so the encoder has to scale it.
/// One made-up window of a made-up app, and a record of what the client was asked to do.
#[derive(Default)]
struct FakeDesktop {
    calls: Mutex<Vec<String>>,
}

impl DesktopSource for FakeDesktop {
    fn support(&self) -> DesktopSupport {
        DesktopSupport::Available
    }
    fn permission(&self) -> ScreenPermission {
        ScreenPermission::Unknown
    }
    fn request(&self) {}
    fn own_pid(&self) -> u32 {
        1
    }
    fn windows(&self) -> Result<Vec<DesktopWindow>, SourceError> {
        Ok(vec![DesktopWindow { app: "Notes".into(), title: "Shopping list".into(), id: 7, pid: 50, focused: true, frame: Rect::new(0.0, 0.0, 800.0, 600.0), bundle_id: String::new() }])
    }
    fn frontmost_pid(&self) -> Option<u32> {
        Some(50)
    }
    fn window_at(&self, _: Point) -> Option<u32> {
        Some(50)
    }
    fn tree(&self, _: &Root, _: usize, _: &Budget) -> Result<Node, SourceError> {
        let button = Node { handle: 12, role: "AXButton".into(), name: Some("Add".into()), enabled: true, ..Node::default() };
        Ok(Node { handle: 11, role: "AXWindow".into(), name: Some("Shopping list".into()), enabled: true, children: vec![button], child_count: 1, ..Node::default() })
    }
    fn frame(&self, _: u64) -> Result<Rect, SourceError> {
        Ok(Rect::new(10.0, 10.0, 20.0, 20.0))
    }
    fn press(&self, handle: u64, _: &ironpet_shell_core::device_tools::desktop::Cancel) -> Result<String, SourceError> {
        self.calls.lock().unwrap().push(format!("press {handle}"));
        Ok("AXPress".into())
    }
    fn set_value(&self, handle: u64, text: &str, _: &ironpet_shell_core::device_tools::desktop::Cancel) -> Result<(), SourceError> {
        self.calls.lock().unwrap().push(format!("set_value {handle} {text}"));
        Ok(())
    }
    fn type_text(&self, handle: u64, text: &str, _: &ironpet_shell_core::device_tools::desktop::Cancel) -> Result<Typed, SourceError> {
        self.calls.lock().unwrap().push(format!("type {handle} {text}"));
        Ok(Typed { method: TypeMethod::Caret, before: Some(String::new()), after: Some(text.to_string()) })
    }
    fn focus(&self, _: u64, _: &ironpet_shell_core::device_tools::desktop::Cancel) -> Result<String, SourceError> {
        Ok("Focused".into())
    }
    fn bring_to_front(&self, _: &DesktopWindow) -> Result<(), SourceError> {
        Ok(())
    }
    fn send_key(&self, _: &ironpet_shell_core::device_tools::desktop::keys::KeyStroke, _: &ironpet_shell_core::device_tools::desktop::Cancel) -> Result<String, SourceError> {
        Ok(String::new())
    }
    fn send_mouse(&self, _: Point, _: &MouseKind, _: &ironpet_shell_core::device_tools::desktop::Cancel) -> Result<String, SourceError> {
        Ok(String::new())
    }
    fn release(&self, _: &[u64]) {}
}

struct FakeScreen;

fn made_up_display() -> image::RgbaImage {
    image::RgbaImage::from_fn(5120, 2880, |x, y| image::Rgba([(x / 20) as u8, (y / 12) as u8, ((x ^ y) / 7) as u8, 255]))
}

impl ScreenSource for FakeScreen {
    fn support(&self) -> Support {
        Support::Full
    }
    fn permission(&self) -> ScreenPermission {
        ScreenPermission::Unknown
    }
    fn request(&self) {}
    fn displays(&self) -> Result<Vec<DisplayInfo>, String> {
        Ok(vec![DisplayInfo { width: 5120, height: 2880 }, DisplayInfo { width: 1280, height: 720 }])
    }
    fn windows(&self) -> Result<Vec<WindowInfo>, String> {
        Ok(vec![WindowInfo { app: "Notes".into(), title: "Shopping list".into(), id: 1 }])
    }
    fn capture_display(&self, index: usize) -> Result<image::RgbaImage, String> {
        Ok(if index == 0 { made_up_display() } else { image::RgbaImage::from_pixel(1280, 720, image::Rgba([9, 9, 9, 255])) })
    }
    fn capture_window(&self, _: &WindowInfo) -> Result<image::RgbaImage, String> {
        Ok(image::RgbaImage::from_pixel(800, 600, image::Rgba([200, 100, 50, 255])))
    }
}

/// A Calendar and Reminders source with one event, that notes what it was asked.
#[derive(Default)]
struct FakeCalendar {
    calls: Mutex<Vec<String>>,
}

impl CalendarSource for FakeCalendar {
    fn support(&self) -> CalendarSupport {
        CalendarSupport::Available
    }
    fn permission(&self, _: CalendarApp) -> Access {
        Access::Allowed
    }
    fn request(&self, _: CalendarApp) {}
    fn time_zone_name(&self) -> String {
        "UTC".into()
    }
    fn events(&self, from: i64, to: i64) -> Result<Vec<Event>, String> {
        self.calls.lock().unwrap().push(format!("events {}", to - from));
        Ok(vec![Event { id: "e1".into(), title: "Dentist-4711".into(), start: from + 3600, end: from + 7200, all_day: false, location: None, notes: None, calendar: "Home".into() }])
    }
    fn calendars(&self) -> Result<Vec<String>, String> {
        Ok(vec!["Home".into()])
    }
    fn add_event(&self, _: &EventDraft) -> Result<Event, String> {
        Err("not used".into())
    }
    fn reminder_lists(&self) -> Result<Vec<String>, String> {
        Ok(vec!["Reminders".into()])
    }
    fn reminders(&self, _: bool, _: Option<&str>) -> Result<Vec<Reminder>, String> {
        Ok(Vec::new())
    }
    fn add_reminder(&self, draft: &ReminderDraft) -> Result<Reminder, String> {
        self.calls.lock().unwrap().push(format!("add_reminder alarm={:?}", draft.alarm.is_some()));
        Ok(Reminder { id: "r1".into(), title: draft.title.clone(), due: draft.due.clone(), completed: false, list: "Reminders".into(), notes: None })
    }
    fn complete_reminder(&self, _: &str) -> Result<Reminder, String> {
        Err("not used".into())
    }
}

struct Client {
    shown: Arc<Recorder>,
    desktop: Arc<FakeDesktop>,
    calendar: Arc<FakeCalendar>,
    service: ToolService,
    pairing: Pairing,
    config: PathBuf,
}

impl Client {
    fn open(&self) {
        self.service.start(&self.pairing);
        wait_until("the channel to connect", 30, || {
            let snapshot = self.service.snapshot(1);
            snapshot.availability == Availability::Available && snapshot.channel == Status::Connected
        });
    }
}

fn text_of(path: &Path) -> String {
    std::fs::read_to_string(path).unwrap_or_default()
}

fn shell(unix: &str, windows: &str) -> String {
    (if cfg!(windows) { windows } else { unix }).to_string()
}

#[test]
#[ignore = "needs IronPetHost and IronPetStubAgent, see the file comment"]
fn commands_and_files_run_on_the_client_and_follow_the_switch_and_the_channel() {
    let rig = Rig::start();
    let client = rig.client("Test PC");
    client.open();
    let work = tempfile::tempdir().unwrap();
    let file = work.path().join("note.txt");
    let file_text = file.to_str().unwrap();

    // S5: with the switch off the host lists no tool of the client.
    assert!(rig.tool_names().iter().all(|n| !n.starts_with("test_pc__")), "{:?}", rig.tool_names());
    assert!(client.service.snapshot(10).rows.is_empty());

    // S1: with it on, a command runs on the client and its exit code and output come back.
    client.service.set_switch(Group::Commands, true).unwrap();
    assert!(rig.tool_names().iter().any(|n| n == "test_pc__shell_run"), "{:?}", rig.tool_names());
    let (text, is_error) = rig.call("test_pc", "shell_run", json!({"command": shell("echo hello && echo oops >&2 && exit 3", "Write-Output hello; [Console]::Error.WriteLine('oops'); exit 3"), "cwd": work.path()}));
    assert!(!is_error, "{text}");
    assert!(text.starts_with("Exit code 3.") && text.contains("stdout:\nhello") && text.contains("stderr:\noops"), "{text}");
    let rows = client.service.snapshot(10).rows;
    assert_eq!((rows[0].tool.as_str(), rows[0].exit_code, rows[0].ok), ("shell_run", Some(3), true));
    assert_eq!(rows[0].server, format!("Test host (pin {})", &rig.fingerprint[..8]));

    // S2: write, read and edit a file on the client. An edit after the file changed on disk fails and leaves it as it was.
    let (text, is_error) = rig.call("test_pc", "files_write", json!({"path": file_text, "content": "one\ntwo\n"}));
    assert!(!is_error && text.starts_with("Wrote 8 bytes"), "{text}");
    let (text, _) = rig.call("test_pc", "files_read", json!({"path": file_text}));
    assert_eq!(text, "lines 1-2 of 2\none\ntwo");
    let (text, is_error) = rig.call("test_pc", "files_edit", json!({"path": file_text, "old_text": "two", "new_text": "three"}));
    assert!(!is_error && text.starts_with("Edited "), "{text}");
    assert_eq!(text_of(&file), "one\nthree\n");
    std::fs::write(&file, "changed behind the agent\n").unwrap();
    let (text, is_error) = rig.call("test_pc", "files_edit", json!({"path": file_text, "old_text": "changed", "new_text": "x"}));
    assert!(is_error && text.contains("changed since you read it"), "{text}");
    assert_eq!(text_of(&file), "changed behind the agent\n");
    assert!(!rig.data.join("note.txt").exists());

    // S4: with the channel closed the call fails at once, and nothing runs after the channel opens again.
    let late = work.path().join("late.txt");
    client.service.close();
    wait_until("the host to see the channel close", 20, || rig.tool_names().iter().all(|n| !n.starts_with("test_pc__")));
    let started = Instant::now();
    let (text, is_error) = rig.call("test_pc", "files_write", json!({"path": late.to_str().unwrap(), "content": "never"}));
    assert!(is_error && text.contains("not reachable"), "{text}");
    assert!(started.elapsed() < Duration::from_secs(10));
    let before = client.service.snapshot(100).rows.len();
    client.open();
    std::thread::sleep(Duration::from_secs(2));
    assert!(!late.exists());
    assert_eq!(client.service.snapshot(100).rows.len(), before, "the log has no row for the call that failed");

    // S7: the connection drops during a call. The result is unknown and carries the run id, the command keeps running, and after the
    // reconnect `shell_output` reads its output. The call is not sent again.
    let counter = work.path().join("runs.txt");
    let command = shell(
        &format!("echo started >> '{}'; sleep 6; echo finished", counter.display()),
        &format!("Add-Content '{}' started; Start-Sleep 6; Write-Output finished", counter.display()),
    );
    let asker = std::thread::scope(|scope| {
        let call = scope.spawn(|| rig.call("test_pc", "shell_run", json!({"command": command, "cwd": work.path(), "wait_seconds": 10})));
        wait_until("the command to start", 20, || counter.exists());
        rig.drop_front();
        call.join().unwrap()
    });
    let (text, is_error) = asker;
    assert!(is_error && text.contains("dropped"), "{text}");
    let run_id = text.split(|c: char| !(c.is_ascii_hexdigit() || c == '-')).find(|w| w.len() == 36).unwrap_or_else(|| panic!("no run id in {text}")).to_string();
    rig.start_front();
    wait_until("the channel to reconnect", 60, || client.service.snapshot(1).channel == Status::Connected);
    let (text, is_error) = rig.call("test_pc", "shell_output", json!({"id": run_id, "wait_seconds": 10, "from_start": true}));
    assert!(!is_error && text.starts_with("Exit code 0.") && text.contains("finished"), "{text}");
    assert_eq!(text_of(&counter).lines().count(), 1, "the command ran once");
    drop(client.config);
}

#[test]
#[ignore = "needs IronPetHost and IronPetStubAgent, see the file comment"]
fn the_agent_names_one_of_two_clients_and_only_that_one_runs_the_call() {
    let rig = Rig::start();
    let alpha = rig.client("Alpha PC");
    let beta = rig.client("Beta PC");
    alpha.open();
    beta.open();
    alpha.service.set_switch(Group::Commands, true).unwrap();
    beta.service.set_switch(Group::Commands, true).unwrap();
    let work = tempfile::tempdir().unwrap();
    let for_beta = work.path().join("for-beta.txt");
    let (text, is_error) = rig.call("beta_pc", "files_write", json!({"path": for_beta.to_str().unwrap(), "content": "beta only"}));
    assert!(!is_error, "{text}");
    assert_eq!(text_of(&for_beta), "beta only");
    assert_eq!(beta.service.snapshot(10).rows.len(), 1);
    assert!(alpha.service.snapshot(10).rows.is_empty(), "the other client ran nothing");
    let (text, _) = rig.call("alpha_pc", "files_list", json!({"path": work.path().to_str().unwrap()}));
    assert!(text.contains("for-beta.txt"), "{text}");
    assert_eq!(alpha.service.snapshot(10).rows.len(), 1);
    assert_eq!(beta.service.snapshot(10).rows.len(), 1);
}

#[test]
#[ignore = "needs IronPetHost and IronPetStubAgent, see the file comment"]
fn a_notification_shows_on_the_client_with_the_from_line_and_follows_its_own_switch() {
    let rig = Rig::start();
    let client = rig.client("Test PC");
    client.open();
    let label = format!("Test host (pin {})", &rig.fingerprint[..8]);

    // Both switches off: the host lists no tool of the client, and a call by name shows nothing and is logged as refused.
    assert!(rig.tool_names().iter().all(|n| !n.starts_with("test_pc__")), "{:?}", rig.tool_names());
    // The host does not list it, so it refuses a call by that name itself and nothing reaches the client. The refusal by the client
    // (a crafted frame past the host) is covered by the unit tests of the group.
    let (text, is_error) = rig.call("test_pc", "notify", json!({"title": "Nope", "text": "hidden"}));
    assert!(is_error && text.contains("no tool"), "{text}");
    assert!(client.shown.0.lock().unwrap().is_empty());
    assert!(client.service.snapshot(10).rows.is_empty());

    // Notifications on, Commands and files off: only notify is listed, and a command is refused.
    client.service.set_switch(Group::Notifications, true).unwrap();
    let names: Vec<_> = rig.tool_names().into_iter().filter(|n| n.starts_with("test_pc__")).collect();
    assert_eq!(names, ["test_pc__notify"]);
    let (text, is_error) = rig.call("test_pc", "notify", json!({"title": "The build on Test PC is done", "text": "All green.\nSecond line."}));
    assert!(!is_error && text.starts_with("Shown on "), "{text}");
    assert_eq!(
        client.shown.0.lock().unwrap().clone(),
        [("The build on Test PC is done".to_string(), format!("All green.\nSecond line.\n\nFrom an agent on {label}."))]
    );
    let rows = client.service.snapshot(10).rows;
    assert_eq!((rows[0].tool.as_str(), rows[0].ok, rows[0].detail.as_deref()), ("notify", true, Some("The build on Test PC is done")));
    assert!(!std::fs::read_to_string(client.service.log().path()).unwrap().contains("All green"), "the log has no text");
    let (text, is_error) = rig.call("test_pc", "shell_run", json!({"command": "echo no", "cwd": "~"}));
    assert!(is_error && text.contains("no tool"), "the host lists no command tool: {text}");

    // Turning it off again lists nothing, and the next call shows nothing.
    client.service.set_switch(Group::Notifications, false).unwrap();
    assert!(rig.tool_names().iter().all(|n| !n.starts_with("test_pc__")));
    let (_, is_error) = rig.call("test_pc", "notify", json!({"title": "Again"}));
    assert!(is_error);
    assert_eq!(client.shown.0.lock().unwrap().len(), 1);
    drop(client.config);
}

#[test]
#[ignore = "needs IronPetHost and IronPetStubAgent, see the file comment"]
fn the_agent_gets_the_picture_the_client_sent_as_an_image_block_and_screen_follows_its_own_switch() {
    use base64::Engine;
    let rig = Rig::start();
    let client = rig.client("Test PC");
    client.open();

    // Off: not listed, and a call by name captures nothing.
    assert!(rig.tool_names().iter().all(|n| !n.starts_with("test_pc__")), "{:?}", rig.tool_names());
    let result = rig.call_result("test_pc", "screen_capture", json!({}));
    assert_eq!(result["isError"], true);
    assert!(client.service.snapshot(10).rows.is_empty());

    // On: listed alone, and the call returns a text block and the client's JPEG.
    client.service.set_switch(Group::Screen, true).unwrap();
    let names: Vec<_> = rig.tool_names().into_iter().filter(|n| n.starts_with("test_pc__")).collect();
    assert_eq!(names, ["test_pc__screen_capture"]);
    let expected = screen::encode(&made_up_display()).unwrap();
    let expected_data = base64::engine::general_purpose::STANDARD.encode(&expected.jpeg);
    let result = rig.call_result("test_pc", "screen_capture", json!({}));
    assert_eq!(result["isError"], false, "{result}");
    let content = result["content"].as_array().unwrap();
    assert_eq!(content.len(), 2, "{result}");
    let text = content[0]["text"].as_str().unwrap();
    assert!(text.starts_with("Display 1 of 2, 5120x2880, scaled to 1920x1080, JPEG ") && text.ends_with(" KB."), "{text}");
    assert_eq!((content[1]["type"].as_str(), content[1]["mimeType"].as_str()), (Some("image"), Some("image/jpeg")));
    assert_eq!(content[1]["data"].as_str().unwrap(), expected_data, "the agent's image is the client's, byte for byte");
    assert!(expected.jpeg.len() <= screen::MAX_JPEG_BYTES);

    // A window, and the log rows of the client: the tool and the detail, never the picture.
    let window = rig.call_result("test_pc", "screen_capture", json!({"app": "Notes"}));
    assert!(window["content"][0]["text"].as_str().unwrap().starts_with("Window \"Notes: Shopping list\", 800x600, JPEG "), "{window}");
    let rows = client.service.snapshot(10).rows;
    assert_eq!((rows[0].tool.as_str(), rows[0].detail.as_deref()), ("screen_capture", Some("window Notes: Shopping list")));
    assert_eq!(rows[1].detail.as_deref(), Some("display 1"));
    assert!(!std::fs::read_to_string(client.service.log().path()).unwrap().contains(&expected_data[..100]));

    // Off again.
    client.service.set_switch(Group::Screen, false).unwrap();
    assert!(rig.tool_names().iter().all(|n| !n.starts_with("test_pc__")));
    drop(client.config);
}

#[cfg(unix)]
fn process_alive(pid: i32) -> bool {
    extern "C" {
        fn kill(pid: i32, signal: i32) -> i32;
    }
    // SAFETY: signal 0 only checks that the process exists.
    unsafe { kill(pid, 0) == 0 }
}

#[test]
#[ignore = "needs IronPetHost and IronPetStubAgent, see the file comment"]
#[cfg(unix)]
fn a_local_mcp_server_is_offered_to_the_agent_as_a_tool_of_the_client_and_follows_the_channel_and_the_switch(
) {
    let rig = Rig::start();
    let client = rig.client("Test PC");
    let work = tempfile::tempdir().unwrap();
    let record = work.path().join("record.txt");
    let fixture = format!(
        "{}/tests/fixtures/mcp_fixture.py",
        env!("CARGO_MANIFEST_DIR")
    );
    client
        .service
        .local_save(&json!({
            "name": "Files",
            "command": "python3",
            "arguments": ["-I", fixture],
            "environment": {"FIXTURE_RECORD": record.to_str().unwrap(), "PATH": std::env::var("PATH").unwrap()},
        }))
        .unwrap();
    client.open();
    let mine = |rig: &Rig| {
        rig.tool_names()
            .into_iter()
            .filter(|n| n.starts_with("test_pc__"))
            .collect::<Vec<_>>()
    };
    let starts = || {
        text_of(&record)
            .lines()
            .filter(|l| l.starts_with("start "))
            .count()
    };
    let calls = || {
        text_of(&record)
            .lines()
            .filter(|l| l.starts_with("call "))
            .count()
    };

    // Switch off: nothing is listed, no server runs, and a call by name runs nothing.
    assert!(mine(&rig).is_empty(), "{:?}", mine(&rig));
    std::thread::sleep(Duration::from_secs(1));
    assert_eq!(starts(), 0, "no local server runs while the switch is off");
    let result = rig.call_raw("test_pc__files_echo", json!({"text": "x"}));
    assert_eq!(result["isError"], true);
    assert_eq!(calls(), 0);

    // S1: with it on, the tools are listed as `<device>__<slug>_<tool>` with "Runs on <device>." and the server's description.
    client.service.set_switch(Group::Connections, true).unwrap();
    wait_until("the local server's tools", 40, || {
        mine(&rig).iter().any(|n| n == "test_pc__files_echo")
    });
    let tools = rig.tools();
    let echo = tools
        .iter()
        .find(|t| t["name"] == "test_pc__files_echo")
        .unwrap();
    let description = echo["description"].as_str().unwrap();
    assert!(description.starts_with("Runs on Test PC"), "{description}");
    assert!(
        description.contains("Files on this computer: Fixture tool echo"),
        "{description}"
    );
    let arguments = json!({"text": "hello", "nested": {"list": [1, 2, 3]}});
    let result = rig.call_raw("test_pc__files_echo", arguments.clone());
    assert_ne!(result["isError"], true, "{result}");
    let echoed: Value =
        serde_json::from_str(result["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(
        echoed, arguments,
        "the server's own tool got the arguments unchanged"
    );
    assert!(text_of(&record).contains("call echo "));
    // The server passes the image block of the result on to the agent.
    let result = rig.call_raw("test_pc__files_image", json!({}));
    assert_eq!(result["content"][0]["text"], "a pixel", "{result}");
    assert_eq!(result["content"][1]["type"], "image", "{result}");
    assert_eq!(
        rig.call_raw("test_pc__files_fail", json!({}))["isError"],
        true
    );
    let log = std::fs::read_to_string(client.service.log().path()).unwrap();
    assert!(
        log.contains("\"tool\":\"files_echo\"") && log.contains("\"detail\":\"Files\""),
        "{log}"
    );
    assert!(
        !log.contains("hello"),
        "the log has no arguments or results"
    );

    // S2: with the channel closed the tools are gone and a call fails at once. Nothing runs after the channel opens again.
    client.service.close();
    wait_until("the host to see the channel close", 20, || {
        mine(&rig).is_empty()
    });
    let before = calls();
    let started = Instant::now();
    let result = rig.call_raw("test_pc__files_echo", json!({"text": "late"}));
    assert_eq!(result["isError"], true);
    assert!(
        result["content"][0]["text"]
            .as_str()
            .unwrap()
            .contains("not reachable"),
        "{result}"
    );
    assert!(started.elapsed() < Duration::from_secs(10));
    client.open();
    std::thread::sleep(Duration::from_secs(2));
    assert_eq!(
        calls(),
        before,
        "the call that failed did not run after the reconnect"
    );
    assert!(!text_of(&record).contains("late"));

    // S3: turning it off again stops every server with its processes and lists nothing.
    wait_until("the local server to start again", 40, || {
        mine(&rig).iter().any(|n| n == "test_pc__files_echo")
    });
    let pids: Vec<i32> = text_of(&record)
        .lines()
        .filter_map(|l| l.strip_prefix("start ").and_then(|p| p.trim().parse().ok()))
        .collect();
    assert!(pids.iter().any(|pid| process_alive(*pid)));
    client
        .service
        .set_switch(Group::Connections, false)
        .unwrap();
    assert!(mine(&rig).is_empty());
    wait_until("every local server to stop", 10, || {
        pids.iter().all(|pid| !process_alive(*pid))
    });
}

#[test]
#[ignore = "needs IronPetHost and IronPetStubAgent, see the file comment"]
fn the_agent_reads_a_window_and_presses_an_element_by_its_ref_and_desktop_control_follows_its_own_switch() {
    let rig = Rig::start();
    let client = rig.client("Test PC");
    client.open();

    // Off: no desktop tool is listed. The real host answers "has no tool" for an unlisted name, so the client's own refusal text is
    // checked in the group's unit tests.
    assert!(rig.tool_names().iter().all(|n| !n.starts_with("test_pc__")), "{:?}", rig.tool_names());
    let (text, is_error) = rig.call("test_pc", "desktop_snapshot", json!({"app": "Notes"}));
    assert!(is_error && text.contains("no tool"), "{text}");
    assert!(client.desktop.calls.lock().unwrap().is_empty());

    // On: the nine tools, with the device prefix.
    client.service.set_switch(Group::Desktop, true).unwrap();
    let names: Vec<_> = rig.tool_names().into_iter().filter(|n| n.starts_with("test_pc__")).collect();
    let wanted: Vec<String> = ironpet_shell_core::device_tools::desktop::TOOL_NAMES.iter().map(|n| format!("test_pc__{n}")).collect();
    assert_eq!(names, wanted);

    // A snapshot has the outline and refs, and a press by ref reaches the client's source.
    let (outline, is_error) = rig.call("test_pc", "desktop_snapshot", json!({"app": "Notes"}));
    assert!(!is_error, "{outline}");
    assert!(outline.contains("Notes has 1 window:") && outline.contains("window \"Shopping list\" #") && outline.contains("\n  button \"Add\" #"), "{outline}");
    let reference = outline.lines().find(|l| l.contains("button \"Add\"")).unwrap().rsplit(' ').next().unwrap().to_string();
    let (text, is_error) = rig.call("test_pc", "desktop_press", json!({"ref": reference}));
    assert!(!is_error && text == "Pressed button \"Add\" in Notes (AXPress).", "{text}");
    assert_eq!(*client.desktop.calls.lock().unwrap(), ["press 12"]);

    // A typed text reaches the source and never the log.
    let (text, is_error) = rig.call("test_pc", "desktop_type", json!({"ref": reference, "text": "needle-4711"}));
    assert!(!is_error && text.contains("Typed 11 characters"), "{text}");
    assert_eq!(client.desktop.calls.lock().unwrap()[1], "type 12 needle-4711");
    assert!(!text_of(client.service.log().path()).contains("needle-4711"));
    let rows = client.service.snapshot(10).rows;
    assert_eq!((rows[0].tool.as_str(), rows[0].detail.as_deref(), rows[0].ok), ("desktop_type", Some("button \"Add\" in Notes, 11 characters"), true));
    assert_eq!(rows[1].tool, "desktop_press");

    // Off again: nothing is listed, and the ref from before no longer works once it is on again.
    client.service.set_switch(Group::Desktop, false).unwrap();
    assert!(rig.tool_names().iter().all(|n| !n.starts_with("test_pc__")));
    let (_, is_error) = rig.call("test_pc", "desktop_press", json!({"ref": reference}));
    assert!(is_error);
    client.service.set_switch(Group::Desktop, true).unwrap();
    let (text, is_error) = rig.call("test_pc", "desktop_press", json!({"ref": reference}));
    assert!(is_error && text.contains("is stale"), "{text}");
    assert_eq!(client.desktop.calls.lock().unwrap().len(), 2, "nothing ran after the switch went off");
    drop(client.config);
}

#[test]
#[ignore = "needs IronPetHost and IronPetStubAgent, see the file comment"]
fn the_agent_lists_the_calendar_tools_only_while_their_switch_is_on_and_reads_events_and_adds_a_reminder() {
    let rig = Rig::start();
    let client = rig.client("Test PC");
    client.open();

    // Off, which is the default for a new pairing: no tool is listed, and a call that still arrives is refused and runs nothing.
    assert!(rig.tool_names().iter().all(|n| !n.starts_with("test_pc__")), "{:?}", rig.tool_names());
    let (text, is_error) = rig.call("test_pc", "calendar_events", json!({"from": "2030-01-02"}));
    assert!(is_error && text.contains("no tool"), "{text}");
    assert!(client.calendar.calls.lock().unwrap().is_empty());

    // On: the five tools, with the device prefix.
    client.service.set_switch(Group::Calendar, true).unwrap();
    let names: Vec<_> = rig.tool_names().into_iter().filter(|n| n.starts_with("test_pc__")).collect();
    let wanted: Vec<String> = ironpet_shell_core::device_tools::calendar::TOOL_NAMES.iter().map(|n| format!("test_pc__{n}")).collect();
    assert_eq!(names, wanted);

    let (text, is_error) = rig.call("test_pc", "calendar_events", json!({"from": "2030-01-02"}));
    assert!(!is_error, "{text}");
    let answer: Value = serde_json::from_str(&text).unwrap();
    assert_eq!((answer["count"].as_i64(), answer["events"][0]["title"].as_str()), (Some(1), Some("Dentist-4711")));
    let (text, is_error) = rig.call("test_pc", "reminder_add", json!({"title": "Water plants-9921", "due": "2030-01-02T09:00"}));
    assert!(!is_error, "{text}");
    let calls = client.calendar.calls.lock().unwrap().clone();
    assert!(calls[0] == "events 86400", "a day: {calls:?}");
    assert_eq!(calls[1], "add_reminder alarm=true");

    // The rows hold the tools and counts, and never a title.
    let rows = client.service.snapshot(10).rows;
    assert_eq!((rows[0].tool.as_str(), rows[0].detail.as_deref(), rows[0].ok), ("reminder_add", Some("title 17 characters"), true));
    assert_eq!(rows[1].tool, "calendar_events");
    let log = text_of(client.service.log().path());
    assert!(!log.contains("Dentist-4711") && !log.contains("Water plants-9921"), "{log}");

    // Off again: nothing is listed and nothing more runs.
    client.service.set_switch(Group::Calendar, false).unwrap();
    assert!(rig.tool_names().iter().all(|n| !n.starts_with("test_pc__")));
    let (_, is_error) = rig.call("test_pc", "reminder_add", json!({"title": "late"}));
    assert!(is_error);
    assert_eq!(client.calendar.calls.lock().unwrap().len(), 2, "nothing ran after the switch went off");
    drop(client.config);
}

/// Values an older build left in the secrets file move into a real keychain (a throwaway file), and the server still starts with them.
/// Run it on macOS with the keychain prompts off: the test makes the keychain itself and deletes it at the end.
#[test]
#[ignore = "needs IronPetHost and IronPetStubAgent, see the file comment"]
#[cfg(target_os = "macos")]
fn values_an_older_build_left_in_the_file_move_into_the_keychain_and_the_server_still_starts_with_them() {
    use ironpet_shell_core::device_tools::local_servers::LocalStore;
    use ironpet_shell_core::secret::keychain::Keychain;
    use ironpet_shell_core::secret::{connection_account, SecretStore};
    use security_framework::os::macos::keychain::{CreateOptions, SecKeychain};

    const VALUE: &str = "sk-test-connection-4821";
    SecKeychain::disable_user_interaction().map(std::mem::forget).unwrap();
    let seed = format!("{:?}{}", std::time::SystemTime::now(), std::process::id());
    let keychain_dir = std::env::temp_dir().join(format!("ironpet-e2e-kc-{}", &ironpet_shell_core::secret::sha256_hex(&seed)[..16]));
    std::fs::create_dir_all(&keychain_dir).unwrap();
    let keychain_path = keychain_dir.join("throwaway.keychain-db");
    let keychain = CreateOptions::new()
        .password(&ironpet_shell_core::secret::sha256_hex(&format!("pw{seed}")))
        .create(&keychain_path)
        .expect("create the throwaway keychain");
    struct Cleanup(PathBuf, PathBuf);
    impl Drop for Cleanup {
        fn drop(&mut self) {
            let _ = Command::new("security").arg("delete-keychain").arg(&self.0).status();
            let _ = std::fs::remove_dir_all(&self.1);
        }
    }
    let _cleanup = Cleanup(keychain_path.clone(), keychain_dir.clone());

    let rig = Rig::start();
    let work = tempfile::tempdir().unwrap();
    let record = work.path().join("record.txt");
    let fixture = format!("{}/tests/fixtures/mcp_fixture.py", env!("CARGO_MANIFEST_DIR"));
    let draft = json!({
        "name": "Files",
        "command": "python3",
        "arguments": ["-I", fixture],
        "environment": {"FIXTURE_RECORD": record.to_str().unwrap(), "PATH": std::env::var("PATH").unwrap(), "API_KEY": VALUE},
    });
    let client = rig.client_with("Test PC", |config| {
        // The old format: the value in the secrets file, no `values_in`.
        LocalStore::new(config).save(&draft).unwrap();
        assert!(std::fs::read_to_string(config.join("device-connections-secrets.json")).unwrap().contains(VALUE));
        LocalStore::with_store(config, Box::new(Keychain::with_keychain(keychain.clone())))
    });
    client.open();
    client.service.set_switch(Group::Connections, true).unwrap();
    wait_until("the local server's tools", 40, || {
        rig.tool_names().iter().any(|n| n == "test_pc__files_echo")
    });
    assert_eq!(text_of(&record).lines().filter(|l| l.starts_with("start ")).count(), 1, "the server started with its values");
    let id = client.service.local_store().list()[0].id.clone();
    let account = connection_account(&id);
    assert!(Keychain::with_keychain(keychain.clone()).get(&account).unwrap().unwrap().contains(VALUE), "the item is in the keychain");
    let found = Command::new("security")
        .args(["find-generic-password", "-s", "ironpet.desktop-pairing", "-a", &account])
        .arg(&keychain_path)
        .output()
        .unwrap();
    assert!(found.status.success(), "security finds the item");
    assert!(!String::from_utf8_lossy(&found.stdout).contains(VALUE), "without -w the value is not printed");
    for file in std::fs::read_dir(&client.config).unwrap() {
        let bytes = std::fs::read(file.unwrap().path()).unwrap();
        assert!(!bytes.windows(VALUE.len()).any(|w| w == VALUE.as_bytes()), "no file of the config folder holds the value");
    }
    let snapshot = client.service.local_snapshot();
    assert_eq!(snapshot.keeping.as_deref(), Some("Environment values are in the Keychain."));
    assert!(snapshot.servers[0].tools > 0);
    // Removing the server deletes the item.
    client.service.local_remove(&id).unwrap();
    assert_eq!(Keychain::with_keychain(keychain.clone()).get(&account).unwrap(), None);
}
