//! The WebSocket of `GET /v1/voice`. One thread owns the socket: it writes what the app queues, reads with a short timeout so the
//! queue is never starved, and hands each frame of the host back as an `Incoming`. It connects the way `events.rs` does, with the
//! device token in an `Authorization` header, and tells a refused upgrade apart so the app can show the host's own words.

use std::io::ErrorKind;
use std::net::{TcpStream, ToSocketAddrs};
use std::sync::mpsc::{channel, Receiver, Sender, TryRecvError};
use std::thread;
use std::time::Duration;

use tungstenite::client::IntoClientRequest;
use tungstenite::stream::MaybeTlsStream;
use tungstenite::Message;

use crate::events::socket_url;
use crate::voice::{connect_failure_message, parse_server_message, ServerMessage};

/// How long the socket may take to open, connecting and upgrading.
const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
/// How long one read waits before the thread looks at its queue again.
const POLL: Duration = Duration::from_millis(30);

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
    /// The upgrade went through.
    Connected,
    /// The socket did not open. The text is for the person.
    Failed(String),
    Message(ServerMessage),
    Binary(Vec<u8>),
    /// The socket ended. The text is set when it broke instead of closing.
    Closed(Option<String>),
}

/// The two ends the app keeps. Dropping `outgoing` closes the socket.
pub struct VoiceLink {
    pub outgoing: Sender<Outgoing>,
    pub incoming: Receiver<Incoming>,
}

impl VoiceLink {
    /// Starts the thread, which connects at once. `Connected` or `Failed` is the first thing to come back.
    pub fn open(base: &str, token: Option<&str>) -> Self {
        let (out_tx, out_rx) = channel();
        let (in_tx, in_rx) = channel();
        let url = voice_url(base);
        let token = token.map(str::to_string);
        thread::spawn(move || run(&url, token.as_deref(), out_rx, in_tx));
        Self { outgoing: out_tx, incoming: in_rx }
    }
}

/// `http://h:p` becomes `ws://h:p/v1/voice`.
pub fn voice_url(base: &str) -> String {
    socket_url(base, None).replace("/v1/events", "/v1/voice")
}

fn run(url: &str, token: Option<&str>, queue: Receiver<Outgoing>, events: Sender<Incoming>) {
    let mut socket = match connect(url, token) {
        Ok(socket) => socket,
        Err(message) => {
            let _ = events.send(Incoming::Failed(message));
            return;
        }
    };
    if events.send(Incoming::Connected).is_err() {
        return;
    }
    loop {
        loop {
            match queue.try_recv() {
                Ok(Outgoing::Text(text)) => {
                    if socket.send(Message::text(text)).is_err() {
                        let _ = events.send(Incoming::Closed(Some("The connection to the host broke.".into())));
                        return;
                    }
                }
                Ok(Outgoing::Binary(bytes)) => {
                    if socket.send(Message::binary(bytes)).is_err() {
                        let _ = events.send(Incoming::Closed(Some("The connection to the host broke.".into())));
                        return;
                    }
                }
                Ok(Outgoing::Close) | Err(TryRecvError::Disconnected) => {
                    let _ = socket.close(None);
                    let _ = socket.flush();
                    return;
                }
                Err(TryRecvError::Empty) => break,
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
                let _ = events.send(Incoming::Closed(Some("The connection to the host broke.".into())));
                return;
            }
        }
    }
}

type Socket = tungstenite::WebSocket<MaybeTlsStream<TcpStream>>;

fn connect(url: &str, token: Option<&str>) -> Result<Socket, String> {
    let mut request = url.into_client_request().map_err(|e| e.to_string())?;
    if let Some(token) = token {
        request.headers_mut().insert("Authorization", format!("Bearer {token}").parse().map_err(|_| "The pairing token is not valid.".to_string())?);
    }
    let uri = request.uri().clone();
    if uri.scheme_str() != Some("ws") {
        return Err("Voice needs a plain connection to the host.".into());
    }
    let host = uri.host().ok_or("The host address is not valid.")?.to_string();
    let port = uri.port_u16().unwrap_or(80);
    let address = (host.as_str(), port)
        .to_socket_addrs()
        .map_err(|e| format!("Cannot find the host: {e}"))?
        .next()
        .ok_or("Cannot find the host.")?;
    let stream = TcpStream::connect_timeout(&address, CONNECT_TIMEOUT).map_err(|e| format!("Cannot reach the host: {e}"))?;
    let _ = stream.set_nodelay(true);
    // The upgrade is read with a longer timeout than the polling that follows.
    let _ = stream.set_read_timeout(Some(CONNECT_TIMEOUT));
    let _ = stream.set_write_timeout(Some(CONNECT_TIMEOUT));
    let (mut socket, _) = tungstenite::client(request, MaybeTlsStream::Plain(stream)).map_err(|e| match e {
        tungstenite::HandshakeError::Failure(tungstenite::Error::Http(response)) => {
            connect_failure_message(response.status().as_u16(), response.body().as_deref().unwrap_or(&[]))
        }
        other => format!("Cannot open the voice connection: {other}"),
    })?;
    // The polling timeout goes on the socket the reader uses. A cloned handle does not carry it on Windows.
    if let MaybeTlsStream::Plain(stream) = socket.get_mut() {
        let _ = stream.set_read_timeout(Some(POLL));
    }
    Ok(socket)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;

    fn recv(link: &VoiceLink) -> Incoming {
        link.incoming.recv_timeout(Duration::from_secs(5)).expect("an event")
    }

    #[test]
    fn the_url_is_the_voice_route_on_the_same_host() {
        assert_eq!(voice_url("http://192.168.1.5:7733/"), "ws://192.168.1.5:7733/v1/voice");
    }

    #[test]
    fn frames_go_out_in_order_and_the_hosts_text_and_audio_come_back() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let host = thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut auth = None;
            let mut path = String::new();
            let mut ws = tungstenite::accept_hdr(stream, |req: &tungstenite::handshake::server::Request, res| {
                auth = req.headers().get("authorization").map(|v| v.to_str().unwrap().to_string());
                path = req.uri().path().to_string();
                Ok(res)
            })
            .unwrap();
            let mut got = Vec::new();
            for _ in 0..3 {
                got.push(ws.read().unwrap());
            }
            ws.send(Message::text(r#"{"type":"tts.chunk","reply":"r","index":0,"last":true}"#)).unwrap();
            ws.send(Message::binary(vec![2, 0, 0, 0, 0, 9])).unwrap();
            ws.send(Message::text(r#"{"type":"voice.transcript","id":"v1","text":"hi"}"#)).unwrap();
            let _ = ws.read();
            (auth, path, got)
        });
        let link = VoiceLink::open(&base, Some("tok"));
        assert_eq!(recv(&link), Incoming::Connected);
        link.outgoing.send(Outgoing::Text("start".into())).unwrap();
        link.outgoing.send(Outgoing::Binary(vec![1, 0, 0, 0, 0, 7, 7])).unwrap();
        link.outgoing.send(Outgoing::Text("end".into())).unwrap();
        assert_eq!(recv(&link), Incoming::Message(ServerMessage::TtsChunk { reply: "r".into(), index: 0, last: true }));
        assert_eq!(recv(&link), Incoming::Binary(vec![2, 0, 0, 0, 0, 9]));
        assert_eq!(recv(&link), Incoming::Message(ServerMessage::Transcript { id: "v1".into(), text: "hi".into() }));
        link.outgoing.send(Outgoing::Close).unwrap();
        let (auth, path, got) = host.join().unwrap();
        assert_eq!(auth.as_deref(), Some("Bearer tok"));
        assert_eq!(path, "/v1/voice");
        assert_eq!(got, vec![Message::text("start"), Message::binary(vec![1, 0, 0, 0, 0, 7, 7]), Message::text("end")]);
    }

    #[test]
    fn a_host_that_closes_ends_the_link() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut ws = tungstenite::accept(stream).unwrap();
            ws.close(None).ok();
            let _ = ws.flush();
        });
        let link = VoiceLink::open(&base, None);
        assert_eq!(recv(&link), Incoming::Connected);
        assert_eq!(recv(&link), Incoming::Closed(None));
    }

    #[test]
    fn a_refused_upgrade_shows_the_hosts_message() {
        use std::io::{Read, Write};
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut buf = [0u8; 2048];
            let _ = stream.read(&mut buf);
            let body = r#"{"error":{"code":"unavailable","message":"Voice is not available on this host"}}"#;
            // One write, so the head and the body reach the client together. `write!` sends each piece of the format string on its own.
            let reply = format!("HTTP/1.1 503 Service Unavailable\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
            let _ = stream.write_all(reply.as_bytes());
            let _ = stream.flush();
        });
        let link = VoiceLink::open(&base, Some("t"));
        assert_eq!(recv(&link), Incoming::Failed("Voice is not available on this host".into()));
    }

    #[test]
    fn a_host_that_is_not_there_fails_with_a_reason_and_an_https_base_is_refused() {
        let closed = TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", closed.local_addr().unwrap());
        drop(closed);
        let link = VoiceLink::open(&base, None);
        assert!(matches!(recv(&link), Incoming::Failed(m) if m.starts_with("Cannot reach the host")));
        let link = VoiceLink::open("https://example.com", None);
        assert_eq!(recv(&link), Incoming::Failed("Voice needs a plain connection to the host.".into()));
    }
}
