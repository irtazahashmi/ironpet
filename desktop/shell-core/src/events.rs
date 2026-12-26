//! `GET /v1/events`: the WebSocket that tells the shell the chat or the pet changed.

use std::net::TcpStream;
use std::time::Duration;

use serde::Deserialize;
use tungstenite::client::IntoClientRequest;
use tungstenite::stream::MaybeTlsStream;
use tungstenite::{Message, WebSocket};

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
    socket: WebSocket<MaybeTlsStream<TcpStream>>,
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
        let (socket, _) = tungstenite::connect(request).map_err(|e| match e {
            tungstenite::Error::Http(r) if r.status().as_u16() == 401 => EventError::Unauthorized,
            tungstenite::Error::Http(r) if r.status().as_u16() == 429 => EventError::RateLimited(
                r.headers()
                    .get("retry-after")
                    .and_then(|v| v.to_str().ok())
                    .and_then(|v| v.trim().parse().ok()),
            ),
            other => EventError::Connect(other.to_string()),
        })?;
        Ok(Self { socket })
    }

    /// Waits for the next frame the shell cares about. `Ok(None)` is a read timeout, so the caller can check whether to stop.
    pub fn next(&mut self, timeout: Duration) -> Result<Option<Event>, EventError> {
        if let MaybeTlsStream::Plain(stream) = self.socket.get_mut() {
            let _ = stream.set_read_timeout(Some(timeout));
        }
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
            })
        );
        assert_eq!(
            parse_frame(r#"{"seq":14,"kind":"chat.state","agentId":"agent-2"}"#),
            Some(Event::Changed {
                seq: 14,
                kind: "chat.state".into(),
                id: None,
                agent_id: Some("agent-2".into()),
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
        let mut stream = EventStream::connect(&base, "tok", None).unwrap();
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
            })
        );
        assert!(matches!(stream.next(t), Err(EventError::Closed)));
        assert_eq!(server.join().unwrap().as_deref(), Some("Bearer tok"));
    }
}
