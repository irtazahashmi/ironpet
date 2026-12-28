//! The terminal of a dashboard's `terminal` node: the WebSocket of `GET /v1/terminal`, the messages on it, and the keys a terminal
//! sends. The protocol is `TerminalWire` in `Sources/IronPetKit/TerminalWire.swift`. One socket carries one pseudo-terminal: the app
//! sends `terminal.open`, the host starts the command and answers `terminal.opened`, then binary frames are the process's output
//! and, the other way, the typed bytes. Closing the socket makes the host hang the process up.

use std::io::ErrorKind;
use std::sync::mpsc::{channel, Receiver, Sender, TryRecvError};
use std::thread;
use std::time::Duration;

use serde_json::{json, Value};
use tungstenite::client::IntoClientRequest;
use tungstenite::Message;

use crate::events::{open_socket, socket_url, OpenError};
use crate::tls::{ServerTrust, Stream};

/// The smallest and largest terminal the host makes. The host clamps to this too.
pub const SIZE_RANGE: std::ops::RangeInclusive<usize> = 1..=500;
/// The largest binary frame the app sends.
pub const MAX_FRAME: usize = 16 << 10;
const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const POLL: Duration = Duration::from_millis(30);

/// Why the terminal cannot start on this computer, or None. The host has no pseudo-terminal spawner on Windows yet.
pub fn unavailable_here() -> Option<&'static str> {
    unavailable_on(cfg!(windows))
}

pub fn unavailable_on(windows: bool) -> Option<&'static str> {
    windows.then_some("Not available on Windows")
}

pub fn clamp(value: usize) -> usize {
    value.clamp(*SIZE_RANGE.start(), *SIZE_RANGE.end())
}

pub fn open_message(dashboard: &str, command: &[String], cols: usize, rows: usize) -> String {
    json!({"type": "terminal.open", "dashboard": dashboard, "command": command, "cols": clamp(cols), "rows": clamp(rows)}).to_string()
}

pub fn resize_message(cols: usize, rows: usize) -> String {
    json!({"type": "terminal.resize", "cols": clamp(cols), "rows": clamp(rows)}).to_string()
}

pub fn close_message() -> String {
    json!({"type": "terminal.close"}).to_string()
}

/// A text frame of the host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ServerMessage {
    Opened,
    Refused(String),
    Exited(Option<i32>),
}

pub fn parse_server_message(text: &str) -> Option<ServerMessage> {
    let value: Value = serde_json::from_str(text).ok()?;
    match value.get("type")?.as_str()? {
        "terminal.opened" => Some(ServerMessage::Opened),
        "terminal.refused" => Some(ServerMessage::Refused(value.get("reason").and_then(Value::as_str).unwrap_or("invalid").to_string())),
        "terminal.exit" => Some(ServerMessage::Exited(value.get("status").and_then(Value::as_i64).map(|s| s as i32))),
        _ => None,
    }
}

/// What the person reads when the host refused.
pub fn refused_text(reason: &str) -> &'static str {
    match reason {
        "needs_approval" => "This dashboard needs approval to open this terminal.",
        "unavailable" => "The host could not start the command.",
        _ => "The host refused to open the terminal.",
    }
}

/// Where a terminal is in its life, as the card shows it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Phase {
    /// The socket is opening, or `terminal.open` is sent and the host has not answered.
    Connecting,
    Running,
    /// The process ended. The status is None when a signal ended it.
    Exited(Option<i32>),
    /// Nothing runs, and the text says why.
    Stopped(String),
}

/// The frame handling of one terminal, without the socket and the screen: the app feeds it what `TerminalLink` reports and draws
/// what it returns.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Session {
    pub phase: Phase,
}

/// What a frame asks the app to do.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    /// Bytes for the screen.
    Output(Vec<u8>),
    /// The phase changed.
    Changed,
    None,
}

impl Session {
    pub fn new() -> Self {
        Self { phase: if let Some(why) = unavailable_here() { Phase::Stopped(why.into()) } else { Phase::Connecting } }
    }

    pub fn on(&mut self, incoming: Incoming) -> Step {
        match incoming {
            Incoming::Connected => Step::None,
            Incoming::Failed(text) => self.stop(text),
            Incoming::Message(ServerMessage::Opened) => self.set(Phase::Running),
            Incoming::Message(ServerMessage::Refused(reason)) => self.stop(refused_text(&reason).into()),
            Incoming::Message(ServerMessage::Exited(status)) => self.set(Phase::Exited(status)),
            // Bytes sent before `terminal.opened` are not output. The host sends none.
            Incoming::Binary(bytes) if self.phase == Phase::Running => Step::Output(bytes),
            Incoming::Binary(_) => Step::None,
            Incoming::Closed(why) => match self.phase {
                Phase::Exited(_) | Phase::Stopped(_) => Step::None,
                _ => self.stop(why.unwrap_or_else(|| "The connection to the host closed.".into())),
            },
        }
    }

    fn set(&mut self, phase: Phase) -> Step {
        self.phase = phase;
        Step::Changed
    }

    fn stop(&mut self, text: String) -> Step {
        self.set(Phase::Stopped(text))
    }
}

impl Default for Session {
    fn default() -> Self {
        Self::new()
    }
}

// Keys.

/// A key press, without the toolkit's types.
#[derive(Debug, Clone, Default)]
pub struct Key<'a> {
    /// The key's name: `a`, `enter`, `up`, `f5`.
    pub name: &'a str,
    /// The text the key types, when it types any.
    pub text: Option<&'a str>,
    pub control: bool,
    pub alt: bool,
    pub shift: bool,
}

/// The bytes a terminal sends for a key. `app_cursor` is the cursor-keys application mode the program asked for. None for a key a
/// terminal has no bytes for.
pub fn encode_key(key: &Key, app_cursor: bool) -> Option<Vec<u8>> {
    let modifier = 1 + u8::from(key.shift) + 2 * u8::from(key.alt) + 4 * u8::from(key.control);
    let with = |code: &str, final_byte: char| -> Vec<u8> {
        if modifier > 1 {
            format!("\x1b[1;{modifier}{final_byte}").into_bytes()
        } else if app_cursor && matches!(final_byte, 'A' | 'B' | 'C' | 'D' | 'H' | 'F') {
            format!("\x1bO{final_byte}").into_bytes()
        } else {
            let _ = code;
            format!("\x1b[{final_byte}").into_bytes()
        }
    };
    let tilde = |number: u8| -> Vec<u8> {
        if modifier > 1 { format!("\x1b[{number};{modifier}~").into_bytes() } else { format!("\x1b[{number}~").into_bytes() }
    };
    let bytes = match key.name {
        "enter" => b"\r".to_vec(),
        "tab" if key.shift => b"\x1b[Z".to_vec(),
        "tab" => b"\t".to_vec(),
        "escape" => b"\x1b".to_vec(),
        "backspace" => if key.alt { b"\x1b\x7f".to_vec() } else { b"\x7f".to_vec() },
        "delete" => tilde(3),
        "up" => with("1", 'A'),
        "down" => with("1", 'B'),
        "right" => with("1", 'C'),
        "left" => with("1", 'D'),
        "home" => with("1", 'H'),
        "end" => with("1", 'F'),
        "pageup" => tilde(5),
        "pagedown" => tilde(6),
        "insert" => tilde(2),
        "f1" => ss3_or_csi('P', modifier),
        "f2" => ss3_or_csi('Q', modifier),
        "f3" => ss3_or_csi('R', modifier),
        "f4" => ss3_or_csi('S', modifier),
        "f5" => tilde(15),
        "f6" => tilde(17),
        "f7" => tilde(18),
        "f8" => tilde(19),
        "f9" => tilde(20),
        "f10" => tilde(21),
        "f11" => tilde(23),
        "f12" => tilde(24),
        name => {
            if key.control {
                // Ctrl with a letter or one of `@ [ \ ] ^ _` is the control character.
                let c = name.chars().next().filter(|_| name.chars().count() == 1)?;
                let byte = match c.to_ascii_lowercase() {
                    c @ 'a'..='z' => c as u8 - b'a' + 1,
                    ' ' | '@' | '2' => 0,
                    '[' | '3' => 0x1b,
                    '\\' | '4' => 0x1c,
                    ']' | '5' => 0x1d,
                    '^' | '6' => 0x1e,
                    '_' | '7' | '-' => 0x1f,
                    '8' => 0x7f,
                    _ => return None,
                };
                let mut out = Vec::new();
                if key.alt {
                    out.push(0x1b);
                }
                out.push(byte);
                return Some(out);
            }
            let text = key.text.filter(|t| !t.is_empty() && !t.chars().any(char::is_control))?;
            let mut out = Vec::new();
            if key.alt {
                out.push(0x1b);
            }
            out.extend_from_slice(text.as_bytes());
            return Some(out);
        }
    };
    Some(bytes)
}

fn ss3_or_csi(final_byte: char, modifier: u8) -> Vec<u8> {
    if modifier > 1 { format!("\x1b[1;{modifier}{final_byte}").into_bytes() } else { format!("\x1bO{final_byte}").into_bytes() }
}

/// Pasted text. With bracketed paste on, the program can tell it from typing. Line breaks become carriage returns, as a terminal sends Enter.
pub fn paste_bytes(text: &str, bracketed: bool) -> Vec<u8> {
    let body = text.replace("\r\n", "\r").replace('\n', "\r");
    if bracketed {
        let body = body.replace("\x1b[201~", "");
        let mut out = b"\x1b[200~".to_vec();
        out.extend_from_slice(body.as_bytes());
        out.extend_from_slice(b"\x1b[201~");
        out
    } else {
        body.into_bytes()
    }
}

// The socket.

/// What the app queues for the host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Outgoing {
    Text(String),
    Binary(Vec<u8>),
    /// Closes the socket and ends the thread.
    Close,
}

/// What the host sent, or what happened to the socket.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Incoming {
    Connected,
    /// The socket did not open. The text is for the person.
    Failed(String),
    Message(ServerMessage),
    Binary(Vec<u8>),
    /// The socket ended. The text is set when it broke instead of closing.
    Closed(Option<String>),
}

/// The two ends the app keeps. Dropping `outgoing` closes the socket, and the host hangs the process up.
pub struct TerminalLink {
    pub outgoing: Sender<Outgoing>,
    pub incoming: Receiver<Incoming>,
}

impl TerminalLink {
    /// Starts the thread, which connects at once and sends `open` as its first frame.
    pub fn open(base: &str, trust: &ServerTrust, token: Option<&str>, open: String) -> Self {
        let (out_tx, out_rx) = channel();
        let (in_tx, in_rx) = channel();
        let url = terminal_url(base);
        let token = token.map(str::to_string);
        let trust = trust.clone();
        thread::spawn(move || run(&url, &trust, token.as_deref(), open, out_rx, in_tx));
        Self { outgoing: out_tx, incoming: in_rx }
    }

    pub fn send_text(&self, text: String) {
        let _ = self.outgoing.send(Outgoing::Text(text));
    }

    /// Typed bytes, in frames the host accepts.
    pub fn send_input(&self, bytes: &[u8]) {
        for chunk in bytes.chunks(MAX_FRAME) {
            let _ = self.outgoing.send(Outgoing::Binary(chunk.to_vec()));
        }
    }
}

impl Drop for TerminalLink {
    fn drop(&mut self) {
        // The close message first, so the host hangs the process up even when the socket's close is slow to arrive.
        let _ = self.outgoing.send(Outgoing::Text(close_message()));
        let _ = self.outgoing.send(Outgoing::Close);
    }
}

/// `http://h:p` becomes `ws://h:p/v1/terminal`.
pub fn terminal_url(base: &str) -> String {
    socket_url(base, None).replace("/v1/events", "/v1/terminal")
}

fn run(url: &str, trust: &ServerTrust, token: Option<&str>, open: String, queue: Receiver<Outgoing>, events: Sender<Incoming>) {
    let mut socket = match connect(url, trust, token) {
        Ok(socket) => socket,
        Err(message) => {
            let _ = events.send(Incoming::Failed(message));
            return;
        }
    };
    if events.send(Incoming::Connected).is_err() || socket.send(Message::text(open)).is_err() {
        return;
    }
    let broke = || Incoming::Closed(Some("The connection to the host broke.".into()));
    loop {
        loop {
            let sent = match queue.try_recv() {
                Ok(Outgoing::Text(text)) => socket.send(Message::text(text)),
                Ok(Outgoing::Binary(bytes)) => socket.send(Message::binary(bytes)),
                Ok(Outgoing::Close) | Err(TryRecvError::Disconnected) => {
                    let _ = socket.close(None);
                    let _ = socket.flush();
                    return;
                }
                Err(TryRecvError::Empty) => break,
            };
            if sent.is_err() {
                let _ = events.send(broke());
                return;
            }
        }
        match socket.read() {
            Ok(Message::Text(text)) => {
                if let Some(message) = parse_server_message(&text) {
                    if events.send(Incoming::Message(message)).is_err() {
                        return;
                    }
                }
            }
            Ok(Message::Binary(bytes)) => {
                if events.send(Incoming::Binary(bytes.to_vec())).is_err() {
                    return;
                }
            }
            Ok(Message::Close(_)) => {
                let _ = events.send(Incoming::Closed(None));
                return;
            }
            Ok(_) => {}
            Err(tungstenite::Error::Io(e)) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => {}
            Err(tungstenite::Error::ConnectionClosed | tungstenite::Error::AlreadyClosed) => {
                let _ = events.send(Incoming::Closed(None));
                return;
            }
            Err(_) => {
                let _ = events.send(broke());
                return;
            }
        }
    }
}

type Socket = tungstenite::WebSocket<Stream>;

fn connect(url: &str, trust: &ServerTrust, token: Option<&str>) -> Result<Socket, String> {
    let mut request = url.into_client_request().map_err(|e| e.to_string())?;
    if let Some(token) = token {
        request.headers_mut().insert("Authorization", format!("Bearer {token}").parse().map_err(|_| "The pairing token is not valid.".to_string())?);
    }
    let socket = open_socket(request, trust, CONNECT_TIMEOUT).map_err(|e| match e {
        OpenError::Connect(e) => format!("Cannot reach the host: {e}"),
        OpenError::Upgrade(tungstenite::Error::Http(response)) => match response.status().as_u16() {
            401 => "The host does not know this computer. Pair it again.".to_string(),
            429 => "The host has too many terminals open.".to_string(),
            code => format!("The host refused the terminal ({code})."),
        },
        OpenError::Upgrade(other) => format!("Cannot open the terminal: {other}"),
    })?;
    let _ = socket.get_ref().set_read_timeout(Some(POLL));
    Ok(socket)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;

    fn key(name: &str) -> Key<'_> {
        Key { name, ..Key::default() }
    }

    #[test]
    fn windows_says_it_is_not_available_and_others_start() {
        assert_eq!(unavailable_on(true), Some("Not available on Windows"));
        assert_eq!(unavailable_on(false), None);
    }

    #[test]
    fn the_messages_match_the_hosts_wire() {
        let open: Value = serde_json::from_str(&open_message("work", &["sh".into(), "-c".into(), "ls".into()], 900, 0)).unwrap();
        assert_eq!(open, json!({"type": "terminal.open", "dashboard": "work", "command": ["sh", "-c", "ls"], "cols": 500, "rows": 1}));
        assert_eq!(serde_json::from_str::<Value>(&resize_message(120, 40)).unwrap(), json!({"type": "terminal.resize", "cols": 120, "rows": 40}));
        assert_eq!(serde_json::from_str::<Value>(&close_message()).unwrap(), json!({"type": "terminal.close"}));
    }

    #[test]
    fn the_hosts_text_frames_parse() {
        assert_eq!(parse_server_message(r#"{"type":"terminal.opened"}"#), Some(ServerMessage::Opened));
        assert_eq!(parse_server_message(r#"{"type":"terminal.refused","reason":"needs_approval"}"#), Some(ServerMessage::Refused("needs_approval".into())));
        assert_eq!(parse_server_message(r#"{"type":"terminal.exit","status":3}"#), Some(ServerMessage::Exited(Some(3))));
        assert_eq!(parse_server_message(r#"{"type":"terminal.exit"}"#), Some(ServerMessage::Exited(None)));
        assert_eq!(parse_server_message("nonsense"), None);
    }

    #[test]
    fn output_counts_only_after_the_host_opened_the_terminal() {
        if cfg!(windows) {
            return;
        }
        let mut session = Session::new();
        assert_eq!(session.on(Incoming::Connected), Step::None);
        assert_eq!(session.on(Incoming::Binary(b"early".to_vec())), Step::None);
        assert_eq!(session.on(Incoming::Message(ServerMessage::Opened)), Step::Changed);
        assert_eq!(session.on(Incoming::Binary(b"hello".to_vec())), Step::Output(b"hello".to_vec()));
        assert_eq!(session.on(Incoming::Message(ServerMessage::Exited(Some(0)))), Step::Changed);
        assert_eq!(session.phase, Phase::Exited(Some(0)));
        // A close after the exit says nothing new.
        assert_eq!(session.on(Incoming::Closed(None)), Step::None);
        assert_eq!(session.phase, Phase::Exited(Some(0)));
    }

    #[test]
    fn a_refusal_and_a_dropped_socket_stop_the_terminal_with_a_reason() {
        if cfg!(windows) {
            return;
        }
        let mut session = Session::new();
        session.on(Incoming::Message(ServerMessage::Refused("needs_approval".into())));
        assert_eq!(session.phase, Phase::Stopped("This dashboard needs approval to open this terminal.".into()));
        let mut session = Session::new();
        session.on(Incoming::Message(ServerMessage::Opened));
        session.on(Incoming::Closed(Some("The connection to the host broke.".into())));
        assert_eq!(session.phase, Phase::Stopped("The connection to the host broke.".into()));
    }

    #[test]
    fn keys_become_the_bytes_a_terminal_sends() {
        assert_eq!(encode_key(&key("enter"), false), Some(b"\r".to_vec()));
        assert_eq!(encode_key(&key("up"), false), Some(b"\x1b[A".to_vec()));
        assert_eq!(encode_key(&key("up"), true), Some(b"\x1bOA".to_vec()));
        assert_eq!(encode_key(&Key { name: "left", control: true, ..Key::default() }, false), Some(b"\x1b[1;5D".to_vec()));
        assert_eq!(encode_key(&Key { name: "c", control: true, ..Key::default() }, false), Some(vec![3]));
        assert_eq!(encode_key(&Key { name: "a", text: Some("a"), ..Key::default() }, false), Some(b"a".to_vec()));
        assert_eq!(encode_key(&Key { name: "a", text: Some("é"), alt: true, ..Key::default() }, false), Some(b"\x1b\xc3\xa9".to_vec()));
        assert_eq!(encode_key(&key("f5"), false), Some(b"\x1b[15~".to_vec()));
        assert_eq!(encode_key(&key("shift"), false), None);
    }

    #[test]
    fn pasted_text_uses_carriage_returns_and_brackets_when_asked() {
        assert_eq!(paste_bytes("a\nb", false), b"a\rb".to_vec());
        assert_eq!(paste_bytes("x\x1b[201~y", true), b"\x1b[200~xy\x1b[201~".to_vec());
    }

    #[test]
    fn the_url_is_the_terminal_route() {
        assert_eq!(terminal_url("http://127.0.0.1:7733/"), "ws://127.0.0.1:7733/v1/terminal");
    }

    #[test]
    fn the_link_opens_first_sends_input_and_closes_the_host_on_drop() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let host = thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut path = String::new();
            let mut ws = tungstenite::accept_hdr(stream, |req: &tungstenite::handshake::server::Request, res| {
                path = req.uri().path().to_string();
                Ok(res)
            })
            .unwrap();
            let first = ws.read().unwrap();
            ws.send(Message::text(r#"{"type":"terminal.opened"}"#)).unwrap();
            ws.send(Message::binary(b"hello".to_vec())).unwrap();
            let typed = ws.read().unwrap();
            let closing = ws.read().unwrap();
            (path, first, typed, closing)
        });
        let link = TerminalLink::open(&base, &ServerTrust::PlainLocal, None, open_message("work", &["cat".into()], 80, 24));
        let recv = |link: &TerminalLink| link.incoming.recv_timeout(Duration::from_secs(5)).expect("an event");
        assert_eq!(recv(&link), Incoming::Connected);
        assert_eq!(recv(&link), Incoming::Message(ServerMessage::Opened));
        assert_eq!(recv(&link), Incoming::Binary(b"hello".to_vec()));
        link.send_input(b"x\r");
        drop(link);
        let (path, first, typed, closing) = host.join().unwrap();
        assert_eq!(path, "/v1/terminal");
        assert_eq!(first, Message::text(open_message("work", &["cat".into()], 80, 24)));
        assert_eq!(typed, Message::binary(b"x\r".to_vec()));
        assert_eq!(closing, Message::text(close_message()));
    }
}
