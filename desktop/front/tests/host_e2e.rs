//! S3: the real `IronPetHost` behind the front, on the host's front port (`remote.port + 1`). A client that speaks the iPhone's protocol pairs over TLS with the link the front
//! makes for a phone, sends a chat message and reads the stub agent's reply from the event socket.
//!
//! It needs the Swift products, so it is ignored in a plain `cargo test`. The Windows workflow builds them and runs
//! `cargo test -p ironpet-front --test host_e2e -- --ignored` with `IRONPET_HOST_EXE` and `IRONPET_STUB_EXE` set to their paths.

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{channel, Receiver};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use ironpet_front::{lan_address, phone_link, pinned_client_config, pinned_server_name, Front, FrontConfig, Identity};
use rustls::{ClientConnection, StreamOwned};
use serde_json::{json, Value};
use tungstenite::client::IntoClientRequest;
use tungstenite::Message;

struct Host {
    child: Child,
    lines: Receiver<String>,
}

impl Drop for Host {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn env_path(name: &str) -> PathBuf {
    PathBuf::from(std::env::var_os(name).unwrap_or_else(|| panic!("{name} is not set. Build IronPetHost and IronPetStubAgent and set it to the executable")))
}

/// Both tests pick ports from the same pool of free ports. Run side by side, one test's host can take the pair the other just picked,
/// so each test holds this lock for its whole run.
static ONE_AT_A_TIME: Mutex<()> = Mutex::new(());

/// A port whose next port is free too. The host listens on this one and puts its front on the one after it, and the test forwards to that.
fn free_port() -> u16 {
    for _ in 0..100 {
        let first = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = first.local_addr().unwrap().port();
        if port < u16::MAX && std::net::TcpListener::bind(("127.0.0.1", port + 1)).is_ok() {
            return port;
        }
    }
    panic!("no two free ports in a row");
}

/// Waits until something accepts connections on `port`. The host prints its listening line after its front port is bound, but the
/// front answers 502 for as long as it cannot reach its upstream.
fn wait_for_port(port: u16) {
    let deadline = Instant::now() + Duration::from_secs(60);
    while std::net::TcpStream::connect(("127.0.0.1", port)).is_err() {
        assert!(Instant::now() < deadline, "nothing listened on port {port} within 60 s");
        std::thread::sleep(Duration::from_millis(100));
    }
}

fn start_host(data: &std::path::Path, bin: &std::path::Path, port: u16) -> Host {
    let mut path = vec![bin.to_path_buf()];
    path.extend(std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default()));
    let path = std::env::join_paths(path).unwrap();
    let mut child = Command::new(env_path("IRONPET_HOST_EXE"))
        .args(["--port", &port.to_string(), "--auto-allow", "--name", "E2E host"])
        .env("IRONPET_ROOT", data)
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
            if tx.send(line).is_err() {
                break;
            }
        }
    });
    Host { child, lines }
}

/// Waits for a line that starts with `prefix` and returns the rest of it.
fn wait_for_line(host: &Host, prefix: &str) -> String {
    wait_for_line_after(host, prefix).1
}

/// Like `wait_for_line`, and also returns the lines that came before it.
fn wait_for_line_after(host: &Host, prefix: &str) -> (Vec<String>, String) {
    let mut before = Vec::new();
    let deadline = Instant::now() + Duration::from_secs(60);
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        match host.lines.recv_timeout(left) {
            Ok(line) => {
                if let Some(rest) = line.strip_prefix(prefix) {
                    return (before, rest.trim().to_string());
                }
                before.push(line);
            }
            Err(_) => panic!("the host did not print a line starting with {prefix:?}, it printed: {}", before.join(" / ")),
        }
    }
}

/// How often the host is started again with another pair of ports when its front cannot bind.
const START_ATTEMPTS: usize = 5;

/// Starts the host on a port from `pick`, waits for its listening line and checks that the front listens on the port after it.
/// The line ends in `front=<port>`, or `front=none` after a line that names the port and the system error. Another process can take
/// the port after `pick` between the pick and the bind, so a failed front starts the host again with a new pick, at most
/// `START_ATTEMPTS` times, and the failure then lists every line the hosts printed. Returns the host, its port and its front port.
fn start_host_with_front(data: &std::path::Path, bin: &std::path::Path, mut pick: impl FnMut() -> u16) -> (Host, u16, u16) {
    let mut failures = Vec::new();
    for attempt in 1..=START_ATTEMPTS {
        let port = pick();
        let host = start_host(data, bin, port);
        let (before, listening) = wait_for_line_after(&host, "ironpet host listening");
        let front = listening.split_whitespace().find_map(|word| word.strip_prefix("front=")).unwrap_or("missing");
        if front.parse::<u16>().ok() == port.checked_add(1) {
            wait_for_port(port + 1);
            return (host, port, port + 1);
        }
        failures.push(format!("attempt {attempt}, port {port}: {} / {listening}", before.join(" / ")));
        // Dropping the host kills it and frees its port before the next attempt.
        drop(host);
    }
    panic!("the host's front never bound the port after its own in {START_ATTEMPTS} attempts:\n{}", failures.join("\n"));
}

type Tls = StreamOwned<ClientConnection, TcpStream>;

fn connect(front: SocketAddr, fingerprint: &str) -> Tls {
    let config = pinned_client_config(fingerprint).unwrap();
    let connection = ClientConnection::new(Arc::new(config), pinned_server_name()).unwrap();
    StreamOwned::new(connection, TcpStream::connect(front).unwrap())
}

/// One request on a new connection. Returns the status and the JSON body.
fn call(front: SocketAddr, fingerprint: &str, method: &str, path: &str, token: Option<&str>, extra: &[(&str, &str)], body: Option<Value>) -> (u16, Value) {
    let mut tls = connect(front, fingerprint);
    let body = body.map(|b| b.to_string()).unwrap_or_default();
    let mut head = format!("{method} {path} HTTP/1.1\r\nHost: {front}\r\nConnection: close\r\nContent-Length: {}\r\n", body.len());
    if !body.is_empty() {
        head.push_str("Content-Type: application/json\r\n");
    }
    if let Some(token) = token {
        head.push_str(&format!("Authorization: Bearer {token}\r\n"));
    }
    for (name, value) in extra {
        head.push_str(&format!("{name}: {value}\r\n"));
    }
    tls.write_all(format!("{head}\r\n{body}").as_bytes()).unwrap();
    let mut raw = Vec::new();
    let _ = tls.read_to_end(&mut raw);
    let text = String::from_utf8_lossy(&raw).into_owned();
    let status = text.split_whitespace().nth(1).and_then(|s| s.parse().ok()).unwrap_or(0);
    let body = text.split("\r\n\r\n").nth(1).unwrap_or("");
    (status, serde_json::from_str(body).unwrap_or(Value::Null))
}

/// Pairs the way the iPhone does: POST the code, then poll with the secret until the host allows the device. Returns its token.
fn pair(front: SocketAddr, fingerprint: &str, code: &str, name: &str, kind: &str) -> String {
    let (status, accepted) = call(front, fingerprint, "POST", "/v1/pair", None, &[], Some(json!({ "code": code, "device_name": name, "device_kind": kind })));
    assert_eq!(status, 202, "pair answered {accepted}");
    let id = accepted["pairing_id"].as_str().expect("pairing_id").to_string();
    let secret = accepted["secret"].as_str().expect("secret").to_string();
    for _ in 0..100 {
        let (status, polled) = call(front, fingerprint, "GET", &format!("/v1/pair/{id}"), None, &[("X-Pairing-Secret", &secret)], None);
        assert_eq!(status, 200, "poll answered {polled}");
        if polled["status"] == "allowed" {
            return polled["token"].as_str().expect("token").to_string();
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    panic!("the host never allowed the device");
}

#[test]
#[ignore = "needs IronPetHost and IronPetStubAgent, see the file comment"]
fn a_phone_pairs_over_tls_through_the_front_and_chats_with_the_stub_agent() {
    let _one = ONE_AT_A_TIME.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    let work = tempfile::tempdir().unwrap();
    let data = work.path().join("data");
    let bin = work.path().join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let agent = if cfg!(windows) { "cursor-agent.exe" } else { "cursor-agent" };
    std::fs::copy(env_path("IRONPET_STUB_EXE"), bin.join(agent)).unwrap();

    let (host, port, _) = start_host_with_front(&data, &bin, free_port);
    let loopback_link = wait_for_line(&host, "pairing loopback ");

    // The front reads the certificate the host wrote and listens on a port of its own. It forwards to the host's front port, the one
    // after `port`. The host counts every connection there as forwarded, so a device paired through it is never the local desktop.
    let identity = Identity::load(&data.join("tls")).unwrap();
    let fingerprint = identity.fingerprint();
    let front = Front::start(FrontConfig { listen: "127.0.0.1:0".parse().unwrap(), upstream: ([127, 0, 0, 1], port + 1).into(), identity }).unwrap();
    let front_addr = front.local_addr();

    // The link a phone scans: the host's code, the front's address and the fingerprint.
    let link = phone_link(&loopback_link, &lan_address().map(|a| a.to_string()).unwrap_or_else(|| "127.0.0.1".into()), front_addr.port(), &fingerprint).unwrap();
    let link = url::Url::parse(&link).unwrap();
    let param = |name: &str| link.query_pairs().find(|(k, _)| k == name).unwrap().1.into_owned();
    assert!(param("u").starts_with("https://"));
    assert_eq!(param("f"), fingerprint);

    // Pair the way the iPhone does: POST the code, poll with the secret until the host allows it.
    let token = pair(front_addr, &fingerprint, &param("c"), "E2E phone", "windows");
    let (status, me) = call(front_addr, &fingerprint, "GET", "/v1/devices/me", Some(&token), &[], None);
    assert_eq!(status, 200, "devices/me answered {me}");

    // A desktop app (kind windows) that pairs with a valid code holds Full control, even through the front, so a desktop-only route
    // answers it. The prompt write is what the desktop app on the server's computer may do.
    let windows = token.clone();
    let (status, written) = call(front_addr, &fingerprint, "PUT", "/v1/prompts/memory-instructions", Some(&windows), &[], Some(json!({ "text": "x" })));
    assert_eq!(status, 200, "a desktop app with Full control writes the prompt, it answered {written}");
    let (status, me) = call(front_addr, &fingerprint, "GET", "/v1/devices/me", Some(&windows), &[], None);
    assert_eq!(status, 200, "devices/me answered {me}");
    assert_eq!(me["full_control"], true, "devices/me answered {me}");

    // A phone that pairs with a valid code is connected at once and holds no scope, so the same route refuses it. The code works once, so
    // the host starts again on the same data and port and prints a new one. The windows device keeps its token and its Full control.
    drop(host);
    let (host, _, _) = start_host_with_front(&data, &bin, || port);
    let second_link = phone_link(&wait_for_line(&host, "pairing loopback "), "127.0.0.1", front_addr.port(), &fingerprint).unwrap();
    let second_link = url::Url::parse(&second_link).unwrap();
    let second_code = second_link.query_pairs().find(|(k, _)| k == "c").unwrap().1.into_owned();
    let phone = pair(front_addr, &fingerprint, &second_code, "E2E phone without scope", "phone");
    let (status, refused) = call(front_addr, &fingerprint, "PUT", "/v1/prompts/memory-instructions", Some(&phone), &[], Some(json!({ "text": "y" })));
    assert_eq!(status, 403, "the prompt write answered {refused}");
    assert_eq!(refused["error"]["code"], "desktop_only", "the prompt write answered {refused}");
    let (status, written) = call(front_addr, &fingerprint, "PUT", "/v1/prompts/memory-instructions", Some(&windows), &[], Some(json!({ "text": "z" })));
    assert_eq!(status, 200, "Full control survives a restart of the host, the write answered {written}");

    // A phone sends a photo as a stream of TLS records. On Windows the host reads it with one recv per readiness event, and this is
    // the check that 1 MiB written in 16 KiB pieces arrives whole.
    let size = 1024 * 1024;
    let mut tls = connect(front_addr, &fingerprint);
    tls.write_all(format!("POST /v1/uploads HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {token}\r\nX-File-Name: photo.png\r\nContent-Length: {size}\r\nConnection: close\r\n\r\n").as_bytes()).unwrap();
    for _ in 0..size / (16 * 1024) {
        tls.write_all(&[b'A'; 16 * 1024]).unwrap();
    }
    let mut raw = Vec::new();
    let _ = tls.read_to_end(&mut raw);
    let answer = String::from_utf8_lossy(&raw).into_owned();
    assert!(answer.starts_with("HTTP/1.1 201"), "upload answered {}", answer.chars().take(300).collect::<String>());
    assert!(answer.contains(&format!("\"bytes\":{size}")), "upload answered {answer}");

    // Open the event socket through the front, then send a message and wait for the stub's reply.
    let mut request = format!("ws://127.0.0.1:{}/v1/events", front_addr.port()).into_client_request().unwrap();
    request.headers_mut().insert("Authorization", format!("Bearer {token}").parse().unwrap());
    let (mut socket, _) = tungstenite::client(request, connect(front_addr, &fingerprint)).expect("the event socket did not open");
    let (status, sent) = call(front_addr, &fingerprint, "POST", "/v1/chat/current/messages", Some(&token), &[], Some(json!({ "text": "hello through the front", "client_id": "6f1d2a40-5b0c-4a53-9c55-0d6a1f7e2b11" })));
    assert_eq!(status, 200, "send answered {sent}");

    // The read blocks, so a stuck host would hang the test. A timeout on the socket turns that into a failure.
    socket.get_mut().sock.set_read_timeout(Some(Duration::from_secs(60))).unwrap();
    let deadline = Instant::now() + Duration::from_secs(60);
    let mut arrived = false;
    while Instant::now() < deadline && !arrived {
        match socket.read() {
            Ok(Message::Text(text)) => arrived = text.contains("stub reply"),
            Ok(_) => {}
            Err(e) => panic!("the event socket failed before the reply arrived: {e}"),
        }
    }
    assert!(arrived, "no event carried the stub agent's reply");

    let mut reply = false;
    for _ in 0..50 {
        let (_, chat) = call(front_addr, &fingerprint, "GET", "/v1/chat/current", Some(&token), &[], None);
        reply = chat["items"].as_array().is_some_and(|items| {
            items.iter().any(|i| i["text"].as_str().is_some_and(|t| t.starts_with("stub reply to: ") && t.contains("hello through the front")))
        });
        if reply {
            break;
        }
        std::thread::sleep(Duration::from_millis(200));
    }
    assert!(reply, "the chat holds no reply from the stub agent");
}

/// The first pick has a port after it that the test holds, so the front cannot bind it. The helper must start the host again.
#[test]
#[ignore = "needs IronPetHost and IronPetStubAgent, see the file comment"]
fn the_host_starts_again_with_another_pair_when_its_front_port_is_taken() {
    let _one = ONE_AT_A_TIME.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
    let work = tempfile::tempdir().unwrap();
    let data = work.path().join("data");
    let bin = work.path().join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let agent = if cfg!(windows) { "cursor-agent.exe" } else { "cursor-agent" };
    std::fs::copy(env_path("IRONPET_STUB_EXE"), bin.join(agent)).unwrap();

    let mut picks = 0;
    let mut held = None;
    let (host, port, front) = start_host_with_front(&data, &bin, || {
        picks += 1;
        if picks > 1 {
            return free_port();
        }
        // A free pair, then the second port of it is taken again and kept for the whole test.
        for _ in 0..100 {
            let port = free_port();
            if let Ok(listener) = std::net::TcpListener::bind(("127.0.0.1", port + 1)) {
                held = Some(listener);
                return port;
            }
        }
        panic!("no pair whose second port the test could hold");
    });
    assert_eq!(picks, 2, "the host should have started twice");
    assert!(held.is_some());
    assert_eq!(front, port + 1);
    drop(host);
}
