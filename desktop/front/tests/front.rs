//! The front against a fake host on loopback and a rustls client that pins the certificate fingerprint, the way the iPhone does.
//! `tests/fixtures` holds a throwaway P-256 certificate and key made for these tests. They guard nothing.

use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::sync::Arc;
use std::thread;

use ironpet_front::{fingerprint, pinned_client_config, pinned_server_name, Front, FrontConfig, Identity};
use rustls::{ClientConnection, StreamOwned};
use sha2::{Digest, Sha256};
use tungstenite::Message;

type Tls = StreamOwned<ClientConnection, TcpStream>;

fn identity() -> Identity {
    let folder = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures");
    Identity::load(&folder).unwrap()
}

fn sha256_hex(bytes: &[u8]) -> String {
    Sha256::digest(bytes).iter().map(|b| format!("{b:02x}")).collect()
}

/// A host that answers `GET /hello`, takes `POST /upload` (201 and the SHA-256 of the body) and serves a WebSocket on `/v1/events`:
/// a hello frame, then every text frame back with `echo:` in front and every binary frame back as it came.
fn fake_host() -> SocketAddr {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            thread::spawn(move || {
                let _ = handle(stream);
            });
        }
    });
    addr
}

fn handle(mut stream: TcpStream) -> std::io::Result<()> {
    // The WebSocket handshake reads the request itself, so peek until the request line is in.
    let mut peek = [0u8; 16];
    let mut seen = 0;
    while seen < 14 {
        seen = stream.peek(&mut peek)?;
        if seen == 0 {
            return Ok(());
        }
    }
    if peek.starts_with(b"GET /v1/events") {
        let Ok(mut socket) = tungstenite::accept(stream) else { return Ok(()) };
        let _ = socket.send(Message::text(r#"{"kind":"hello","seq":0}"#));
        while let Ok(message) = socket.read() {
            match message {
                Message::Text(text) => {
                    let _ = socket.send(Message::text(format!("echo:{text}")));
                }
                Message::Binary(bytes) => {
                    let _ = socket.send(Message::Binary(bytes));
                }
                Message::Close(_) => break,
                _ => {}
            }
        }
        return Ok(());
    }
    let mut head = Vec::new();
    let mut byte = [0u8; 1];
    while !head.ends_with(b"\r\n\r\n") {
        if stream.read(&mut byte)? == 0 {
            return Ok(());
        }
        head.push(byte[0]);
    }
    let head = String::from_utf8_lossy(&head).into_owned();
    let line = head.lines().next().unwrap_or("").to_string();
    let length: usize = head
        .lines()
        .find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length:").map(|v| v.trim().parse().unwrap_or(0)))
        .unwrap_or(0);
    let mut body = vec![0u8; length];
    stream.read_exact(&mut body)?;
    let (status, reply) = if line.starts_with("POST /upload") {
        ("201 Created", sha256_hex(&body))
    } else {
        ("200 OK", "hello from the host".to_string())
    };
    write!(stream, "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{reply}", reply.len())?;
    Ok(())
}

fn start_front(upstream: SocketAddr) -> Front {
    Front::start(FrontConfig { listen: "127.0.0.1:0".parse().unwrap(), upstream, identity: identity() }).unwrap()
}

fn tls_client(front: SocketAddr, pin: &str) -> Tls {
    let config = pinned_client_config(pin).unwrap();
    let connection = ClientConnection::new(Arc::new(config), pinned_server_name()).unwrap();
    StreamOwned::new(connection, TcpStream::connect(front).unwrap())
}

/// Sends the request and returns the status code and the body. The host closes after its answer.
fn request(tls: &mut Tls, head: &str, body_pieces: &[&[u8]]) -> std::io::Result<(u16, String)> {
    tls.write_all(head.as_bytes())?;
    for piece in body_pieces {
        tls.write_all(piece)?;
    }
    tls.flush()?;
    let mut raw = Vec::new();
    match tls.read_to_end(&mut raw) {
        Ok(_) => {}
        // A host that closes without close_notify still gave its whole answer.
        Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => {}
        Err(e) => return Err(e),
    }
    let text = String::from_utf8_lossy(&raw).into_owned();
    let status = text.split_whitespace().nth(1).and_then(|s| s.parse().ok()).unwrap_or(0);
    let body = text.split("\r\n\r\n").nth(1).unwrap_or("").to_string();
    Ok((status, body))
}

/// S1: a request reaches the host and its answer comes back.
#[test]
fn an_http_request_reaches_the_host_and_the_answer_comes_back() {
    let front = start_front(fake_host());
    let mut tls = tls_client(front.local_addr(), front.fingerprint());
    let (status, body) = request(&mut tls, "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &[]).unwrap();
    assert_eq!((status, body.as_str()), (200, "hello from the host"));
}

/// S1, and the 1 MiB upload of the Windows host's notes: written in TLS-record pieces, it arrives whole and answers 201.
#[test]
fn a_one_mib_upload_in_record_sized_pieces_answers_201() {
    let front = start_front(fake_host());
    let upload: Vec<u8> = (0..1024 * 1024u32).map(|i| (i % 251) as u8).collect();
    let pieces: Vec<&[u8]> = upload.chunks(16 * 1024).collect();
    let head = format!("POST /upload HTTP/1.1\r\nHost: x\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", upload.len());
    let mut tls = tls_client(front.local_addr(), front.fingerprint());
    let (status, body) = request(&mut tls, &head, &pieces).unwrap();
    assert_eq!(status, 201);
    assert_eq!(body, sha256_hex(&upload), "the host got different bytes than the client sent");
}

/// S1: the event stream. Text and binary frames pass in both directions unchanged.
#[test]
fn a_websocket_reaches_the_host_and_its_frames_come_back_unchanged() {
    let front = start_front(fake_host());
    let tls = tls_client(front.local_addr(), front.fingerprint());
    let (mut socket, response) = tungstenite::client(format!("ws://127.0.0.1:{}/v1/events", front.local_addr().port()), tls).unwrap();
    assert_eq!(response.status().as_u16(), 101);
    assert_eq!(socket.read().unwrap(), Message::text(r#"{"kind":"hello","seq":0}"#));
    socket.send(Message::text("ping")).unwrap();
    assert_eq!(socket.read().unwrap(), Message::text("echo:ping"));
    let big: Vec<u8> = (0..100_000u32).map(|i| (i % 253) as u8).collect();
    socket.send(Message::Binary(big.clone().into())).unwrap();
    assert_eq!(socket.read().unwrap(), Message::Binary(big.into()));
}

/// S2: a client that pins another fingerprint stops in the handshake, so no request goes out.
#[test]
fn a_client_that_pins_another_fingerprint_fails_the_handshake() {
    let front = start_front(fake_host());
    let other = fingerprint(b"another certificate");
    assert_ne!(other, front.fingerprint());
    let mut tls = tls_client(front.local_addr(), &other);
    let error = request(&mut tls, "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &[]).unwrap_err();
    assert!(error.to_string().to_lowercase().contains("certificate"), "unexpected error: {error}");
}

#[test]
fn a_client_that_speaks_plain_http_gets_no_answer() {
    let front = start_front(fake_host());
    let mut tcp = TcpStream::connect(front.local_addr()).unwrap();
    tcp.write_all(b"GET /hello HTTP/1.1\r\nHost: x\r\n\r\n").unwrap();
    let mut raw = Vec::new();
    let _ = tcp.read_to_end(&mut raw);
    assert!(!String::from_utf8_lossy(&raw).contains("hello from the host"));
}

#[test]
fn a_host_that_is_down_answers_502() {
    // A port that was free a moment ago and has nothing on it.
    let closed = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap();
    let front = start_front(closed);
    let mut tls = tls_client(front.local_addr(), front.fingerprint());
    let (status, _) = request(&mut tls, "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n", &[]).unwrap();
    assert_eq!(status, 502);
}

/// S4: while the front runs the LAN port answers, and once it stops nothing listens.
#[test]
fn nothing_listens_on_the_lan_port_once_the_front_stops() {
    let front = start_front(fake_host());
    let addr = front.local_addr();
    assert!(TcpStream::connect(addr).is_ok());
    front.stop();
    assert_eq!(TcpStream::connect(addr).unwrap_err().kind(), std::io::ErrorKind::ConnectionRefused);
    // A new front takes the same port.
    let again = Front::start(FrontConfig { listen: addr, upstream: fake_host(), identity: identity() }).unwrap();
    assert!(TcpStream::connect(again.local_addr()).is_ok());
}

/// S4: stopping the front also closes the connections that are open.
#[test]
fn stopping_the_front_closes_open_connections() {
    let front = start_front(fake_host());
    let tls = tls_client(front.local_addr(), front.fingerprint());
    let (mut socket, _) = tungstenite::client(format!("ws://127.0.0.1:{}/v1/events", front.local_addr().port()), tls).unwrap();
    assert!(socket.read().unwrap().is_text());
    front.stop();
    assert!(socket.read().is_err(), "the socket stayed open after the front stopped");
}

#[test]
fn a_taken_port_and_a_wrong_key_are_errors_at_start() {
    let taken = TcpListener::bind("127.0.0.1:0").unwrap();
    let config = FrontConfig { listen: taken.local_addr().unwrap(), upstream: fake_host(), identity: identity() };
    assert!(Front::start(config).is_err());

    let mut broken = identity();
    broken.key_pem = b"not a key".to_vec();
    let config = FrontConfig { listen: "127.0.0.1:0".parse().unwrap(), upstream: fake_host(), identity: broken };
    assert!(Front::start(config).is_err());
}

/// Browses `_ironpet._tcp` with the crate's own browser until `done` accepts an event, or `limit` passes.
fn browse_until(daemon: &mdns_sd::ServiceDaemon, limit: std::time::Duration, mut done: impl FnMut(&mdns_sd::ServiceEvent) -> bool) -> bool {
    let events = daemon.browse(ironpet_front::SERVICE_TYPE).unwrap();
    let end = std::time::Instant::now() + limit;
    while let Some(left) = end.checked_duration_since(std::time::Instant::now()) {
        match events.recv_timeout(left) {
            Ok(event) if done(&event) => return true,
            Ok(_) => {}
            Err(_) => break,
        }
    }
    false
}

#[test]
fn the_front_is_listed_on_the_network_while_it_listens_and_gone_after_it_stops() {
    use mdns_sd::{ServiceDaemon, ServiceEvent};
    use std::time::Duration;
    let host = fake_host();
    let mut front =
        Front::start(FrontConfig { listen: "127.0.0.1:0".parse().unwrap(), upstream: host, identity: identity() }).unwrap();
    let port = front.local_addr().port();
    let name = format!("IronPet Test {port}");
    front
        .advertise(&ironpet_front::Advertisement { name: name.clone(), node_id: Some("node-abc".into()) })
        .unwrap();

    let browser = ServiceDaemon::new().unwrap();
    let mut seen = None;
    let found = browse_until(&browser, Duration::from_secs(10), |event| match event {
        ServiceEvent::ServiceResolved(info) if info.get_fullname().starts_with(&name) => {
            seen = Some((info.get_port(), info.get_property_val_str("v").map(String::from), info.get_property_val_str("node").map(String::from)));
            true
        }
        _ => false,
    });
    assert!(found, "the front was not listed within 10 s");
    assert_eq!(seen, Some((port, Some("1".into()), Some("node-abc".into()))));

    let started = std::time::Instant::now();
    front.stop();
    let removed = browse_until(&browser, Duration::from_secs(5), |event| {
        matches!(event, ServiceEvent::ServiceRemoved(_, full) if full.starts_with(&name))
    });
    assert!(removed, "the front was still listed 5 s after it stopped");
    assert!(started.elapsed() < Duration::from_secs(5));
    let _ = browser.shutdown();
}

/// S7: a front given one address binds only that address. With a LAN address it does not answer on 127.0.0.1 at that port, so the
/// server's own loopback port (the same number on a Mac) is never taken over.
#[test]
fn a_front_binds_only_the_address_it_is_given() {
    let Some(lan) = ironpet_front::lan_address() else { return };
    let port = TcpListener::bind((lan, 0)).unwrap().local_addr().unwrap().port();
    let front = Front::start(FrontConfig { listen: (lan, port).into(), upstream: fake_host(), identity: identity() }).unwrap();
    assert_eq!(front.local_addr(), SocketAddr::from((lan, port)));
    assert!(TcpStream::connect((lan, port)).is_ok());
    assert_eq!(TcpStream::connect(("127.0.0.1", port)).unwrap_err().kind(), std::io::ErrorKind::ConnectionRefused);
    // The server's loopback listener on the same port still binds.
    front.stop();
}
