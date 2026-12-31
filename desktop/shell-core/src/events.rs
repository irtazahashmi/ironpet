//! `GET /v1/events`: the WebSocket that tells the shell the chat or the pet changed.

use std::time::Duration;

use serde::Deserialize;
use tungstenite::client::IntoClientRequest;
use tungstenite::{Message, WebSocket};

use crate::tls::{connect_stream, ServerTrust, Stream};

/// Why a socket did not open.
#[derive(Debug)]
pub enum OpenError {
    /// No connection: the address, the TCP connect or the TLS handshake and pin check failed. Nothing was written to the server.
    Connect(std::io::Error),
    /// The connection came up and the WebSocket upgrade failed.
    Upgrade(tungstenite::Error),
}

/// Opens a WebSocket through the one transport of the shell: the TLS stream of `trust` (checked before the upgrade request is
/// written) or a plain stream to this computer. `request` carries the `ws` or `wss` address and the token.
pub fn open_socket(
    request: tungstenite::handshake::client::Request,
    trust: &ServerTrust,
    timeout: Duration,
) -> Result<WebSocket<Stream>, OpenError> {
    open_socket_with_config(request, trust, timeout, None)
}

/// `open_socket` with the WebSocket limits set by the caller (the tool channel takes messages of 1 MiB, not tungstenite's 64 MiB).
pub fn open_socket_with_config(
    request: tungstenite::handshake::client::Request,
    trust: &ServerTrust,
    timeout: Duration,
    config: Option<tungstenite::protocol::WebSocketConfig>,
) -> Result<WebSocket<Stream>, OpenError> {
    let stream = connect_stream(&request.uri().to_string(), trust, timeout).map_err(OpenError::Connect)?;
    let _ = stream.set_read_timeout(Some(timeout));
    let _ = stream.set_write_timeout(Some(timeout));
    match tungstenite::client::client_with_config(request, stream, config) {
        Ok((socket, _)) => Ok(socket),
        Err(tungstenite::HandshakeError::Failure(e)) => Err(OpenError::Upgrade(e)),
        Err(tungstenite::HandshakeError::Interrupted(_)) => {
            Err(OpenError::Connect(std::io::Error::new(std::io::ErrorKind::TimedOut, "the server did not answer the upgrade")))
        }
    }
}

/// One text frame, read into the part the shell acts on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    /// The host's first frame. `resume` is true when it can replay what the shell missed.
    Hello {
        seq: i64,
        epoch: Option<String>,
        resume: bool,
    },
    /// The replay after a reconnect is finished.
    Resumed { seq: i64 },
    /// The host cannot replay. Read every area again.
    Resync { seq: i64 },
    /// An event of the bus. `id` names the message or area that changed.
    Changed {
        seq: i64,
        kind: String,
        id: Option<String>,
        /// The agent a `chat.*` event is about. Left out for agent 1.
        agent_id: Option<String>,
        /// Which part of the area changed, for an area read in parts (`desktop_agent.changed`: `state`, `ink` or `chip`).
        part: Option<String>,
        /// When the host published it (ISO 8601). A `pet.trick` older than ten seconds does not play.
        at: Option<String>,
    },
    /// Any other frame, such as `chat.ack`. The shell ignores it.
    Other,
}

#[derive(Deserialize)]
struct Frame {
    kind: Option<String>,
    seq: Option<i64>,
    epoch: Option<String>,
    id: Option<String>,
    #[serde(rename = "agentId")]
    agent_id: Option<String>,
    #[serde(default)]
    part: Option<String>,
    #[serde(default)]
    at: Option<String>,
    #[serde(default)]
    capabilities: Vec<String>,
}

pub fn parse_frame(text: &str) -> Option<Event> {
    let frame: Frame = serde_json::from_str(text).ok()?;
    let kind = frame.kind?;
    let seq = frame.seq.unwrap_or(0);
    Some(match kind.as_str() {
        "hello" => Event::Hello {
            seq,
            epoch: frame.epoch,
            resume: frame.capabilities.iter().any(|c| c == "events.resume"),
        },
        "resumed" => Event::Resumed { seq },
        "resync" => Event::Resync { seq },
        "chat.ack" | "chat.nack" => Event::Other,
        _ if frame.seq.is_some() => Event::Changed {
            seq,
            kind,
            id: frame.id,
            agent_id: frame.agent_id,
            part: frame.part,
            at: frame.at,
        },
        _ => Event::Other,
    })
}

/// `http://h:p` becomes `ws://h:p/v1/events`, with the resume cursor when there is one.
pub fn socket_url(base: &str, resume: Option<(i64, &str)>) -> String {
    let base = base.trim_end_matches('/');
    let ws = if let Some(rest) = base.strip_prefix("https://") {
        format!("wss://{rest}")
    } else if let Some(rest) = base.strip_prefix("http://") {
        format!("ws://{rest}")
    } else {
        base.to_string()
    };
    match resume {
        Some((seq, epoch)) => format!("{ws}/v1/events?since={seq}&epoch={epoch}"),
        None => format!("{ws}/v1/events"),
    }
}

pub struct EventStream {
    socket: WebSocket<Stream>,
}

#[derive(Debug)]
pub enum EventError {
    Connect(String),
    /// The upgrade answered 401: the token is gone.
    Unauthorized,
    /// The upgrade answered 429: too many sockets for this device, or too many requests. Carries `Retry-After` in seconds.
    RateLimited(Option<u64>),
    /// The socket closed or broke. The shell reconnects with back-off.
    Closed,
}

impl EventStream {
    pub fn connect(
        base: &str,
        trust: &ServerTrust,
        token: &str,
        resume: Option<(i64, &str)>,
    ) -> Result<Self, EventError> {
        let mut request = socket_url(base, resume)
            .into_client_request()
            .map_err(|e| EventError::Connect(e.to_string()))?;
        request.headers_mut().insert(
            "Authorization",
            format!("Bearer {token}")
                .parse()
                .map_err(|_| EventError::Connect("bad token".into()))?,
        );
        let socket = open_socket(request, trust, Duration::from_secs(10)).map_err(|e| match e {
            OpenError::Upgrade(tungstenite::Error::Http(r)) if r.status().as_u16() == 401 => EventError::Unauthorized,
            OpenError::Upgrade(tungstenite::Error::Http(r)) if r.status().as_u16() == 429 => EventError::RateLimited(
                r.headers()
                    .get("retry-after")
                    .and_then(|v| v.to_str().ok())
                    .and_then(|v| v.trim().parse().ok()),
            ),
            OpenError::Upgrade(other) => EventError::Connect(other.to_string()),
            OpenError::Connect(other) => EventError::Connect(other.to_string()),
        })?;
        Ok(Self { socket })
    }

    /// Waits for the next frame the shell cares about. `Ok(None)` is a read timeout, so the caller can check whether to stop.
    pub fn next(&mut self, timeout: Duration) -> Result<Option<Event>, EventError> {
        let _ = self.socket.get_mut().set_read_timeout(Some(timeout));
        loop {
            match self.socket.read() {
                Ok(Message::Text(text)) => match parse_frame(&text) {
                    Some(Event::Other) | None => continue,
                    Some(event) => return Ok(Some(event)),
                },
                Ok(Message::Close(_)) => return Err(EventError::Closed),
                Ok(_) => continue,
                Err(tungstenite::Error::Io(e))
                    if matches!(
                        e.kind(),
                        std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                    ) =>
                {
                    return Ok(None)
                }
                Err(_) => return Err(EventError::Closed),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_background_change_is_a_chat_state_event() {
        assert_eq!(
            parse_frame(r#"{"seq":5,"kind":"chat.state","id":"background"}"#),
            Some(Event::Changed {
                seq: 5,
                kind: "chat.state".into(),
                id: Some("background".into()),
                agent_id: None,
                part: None,
                at: None,
            })
        );
    }

    #[test]
    fn a_pet_trick_carries_its_name_pet_and_time() {
        assert_eq!(
            parse_frame(r#"{"seq":8,"at":"2026-12-31T10:00:00Z","kind":"pet.trick","id":"Take a nap","agentId":"agent-2"}"#),
            Some(Event::Changed {
                seq: 8,
                kind: "pet.trick".into(),
                id: Some("Take a nap".into()),
                agent_id: Some("agent-2".into()),
                part: None,
                at: Some("2026-12-31T10:00:00Z".into()),
            })
        );
    }

    #[test]
    fn parses_the_frames_of_the_protocol() {
        assert_eq!(
            parse_frame(
                r#"{"kind":"hello","seq":9,"epoch":"e","capabilities":["chat.send","events.resume"]}"#
            ),
            Some(Event::Hello {
                seq: 9,
                epoch: Some("e".into()),
                resume: true
            })
        );
        assert_eq!(
            parse_frame(r#"{"kind":"resumed","seq":12,"replayed":3}"#),
            Some(Event::Resumed { seq: 12 })
        );
        assert_eq!(
            parse_frame(r#"{"kind":"resync","seq":12}"#),
            Some(Event::Resync { seq: 12 })
        );
        assert_eq!(
            parse_frame(r#"{"seq":13,"at":"2026-11-06T21:20:00Z","kind":"chat.item","id":"7C0D"}"#),
            Some(Event::Changed {
                seq: 13,
                kind: "chat.item".into(),
                id: Some("7C0D".into()),
                agent_id: None,
                part: None,
                at: Some("2026-11-06T21:20:00Z".into()),
            })
        );
        assert_eq!(
            parse_frame(r#"{"seq":14,"kind":"chat.state","agentId":"agent-2"}"#),
            Some(Event::Changed {
                seq: 14,
                kind: "chat.state".into(),
                id: None,
                agent_id: Some("agent-2".into()),
                part: None,
                at: None,
            })
        );
        assert_eq!(
            parse_frame(r#"{"kind":"chat.ack","client_id":"c","outcome":"started","seq":1}"#),
            Some(Event::Other)
        );
        assert_eq!(parse_frame("not json"), None);
    }

    #[test]
    fn builds_the_socket_url() {
        assert_eq!(
            socket_url("http://127.0.0.1:7777/", None),
            "ws://127.0.0.1:7777/v1/events"
        );
        assert_eq!(
            socket_url("https://h:1", Some((4, "e1"))),
            "wss://h:1/v1/events?since=4&epoch=e1"
        );
    }

    #[test]
    fn reads_events_from_a_socket_with_the_bearer_token() {
        use std::net::TcpListener;
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let server = std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut seen_auth = None;
            let mut ws = tungstenite::accept_hdr(
                stream,
                |req: &tungstenite::handshake::server::Request, res| {
                    seen_auth = req
                        .headers()
                        .get("authorization")
                        .map(|v| v.to_str().unwrap().to_string());
                    Ok(res)
                },
            )
            .unwrap();
            ws.send(Message::text(
                r#"{"kind":"hello","seq":1,"capabilities":["chat.send"]}"#,
            ))
            .unwrap();
            ws.send(Message::text(
                r#"{"seq":2,"at":"x","kind":"chat.item","id":"m1"}"#,
            ))
            .unwrap();
            ws.close(None).ok();
            seen_auth
        });
        let mut stream = EventStream::connect(&base, &ServerTrust::PlainLocal, "tok", None).unwrap();
        let t = Duration::from_secs(5);
        assert_eq!(
            stream.next(t).unwrap(),
            Some(Event::Hello {
                seq: 1,
                epoch: None,
                resume: false
            })
        );
        assert_eq!(
            stream.next(t).unwrap(),
            Some(Event::Changed {
                seq: 2,
                kind: "chat.item".into(),
                id: Some("m1".into()),
                agent_id: None,
                part: None,
                at: Some("x".into()),
            })
        );
        assert!(matches!(stream.next(t), Err(EventError::Closed)));
        assert_eq!(server.join().unwrap().as_deref(), Some("Bearer tok"));
    }

    #[test]
    fn the_events_socket_connects_through_the_pinned_tls_stream() {
        use crate::tls::testing::serve;
        let server = serve(|stream, log| {
            let seen = std::sync::Mutex::new(None);
            let Ok(mut ws) = tungstenite::accept_hdr(stream, |req: &tungstenite::handshake::server::Request, res| {
                *seen.lock().unwrap() = Some((req.uri().path().to_string(), req.headers().get("authorization").map(|v| v.to_str().unwrap().to_string())));
                Ok(res)
            }) else {
                return;
            };
            log.lock().unwrap().extend_from_slice(format!("{:?}", seen.lock().unwrap()).as_bytes());
            let _ = ws.send(Message::text(r#"{"kind":"hello","seq":1,"capabilities":[]}"#));
            let _ = ws.send(Message::text(r#"{"seq":2,"at":"x","kind":"chat.item","id":"m1"}"#));
            let _ = ws.flush();
            let _ = ws.read();
        });
        let mut stream = EventStream::connect(&server.address, &ServerTrust::Pinned(server.fingerprint.clone()), "tok", None).unwrap();
        let t = Duration::from_secs(5);
        assert!(matches!(stream.next(t).unwrap(), Some(Event::Hello { seq: 1, .. })));
        assert!(matches!(stream.next(t).unwrap(), Some(Event::Changed { seq: 2, .. })));
        let seen = server.received_text();
        assert!(seen.contains("/v1/events") && seen.contains("Bearer tok"), "{seen}");
    }

    #[test]
    fn the_events_socket_with_a_wrong_pin_never_sends_the_upgrade() {
        use crate::tls::testing::serve;
        let server = serve(|mut stream, log| {
            let mut buf = [0u8; 1024];
            if let Ok(n) = std::io::Read::read(&mut stream, &mut buf) {
                log.lock().unwrap().extend_from_slice(&buf[..n]);
            }
        });
        let wrong = ServerTrust::Pinned("00".repeat(32));
        let err = EventStream::connect(&server.address, &wrong, "tok-secret", None).err().unwrap();
        assert!(matches!(&err, EventError::Connect(m) if !m.contains("tok-secret")), "{err:?}");
        std::thread::sleep(Duration::from_millis(200));
        assert!(server.received.lock().unwrap().is_empty());
    }
}
