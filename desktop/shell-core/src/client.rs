//! A blocking client of the host's REST API (`docs/protocol.md`, "REST routes").

use std::time::Duration;

use serde::de::DeserializeOwned;
use serde_json::json;

use crate::models::*;

#[derive(Debug)]
pub enum ClientError {
    /// The host answered with a status of 400 or more.
    Api {
        status: u16,
        code: String,
        message: String,
    },
    /// No answer: the host is not running, the address is wrong or the connection dropped.
    Transport(String),
    /// The answer was not the JSON the shell expects.
    Decode(String),
}

impl ClientError {
    /// 401 means the host no longer knows this token, so the shell must pair again.
    pub fn is_unauthorized(&self) -> bool {
        matches!(self, Self::Api { status: 401, .. })
    }
}

impl std::fmt::Display for ClientError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Api {
                status, message, ..
            } => write!(f, "the host answered {status}: {message}"),
            Self::Transport(m) => write!(f, "cannot reach the host: {m}"),
            Self::Decode(m) => write!(f, "the host sent an unexpected answer: {m}"),
        }
    }
}

impl std::error::Error for ClientError {}

pub struct Client {
    base: String,
    token: Option<String>,
    agent: ureq::Agent,
}

impl Client {
    pub fn new(base_url: &str, token: Option<String>) -> Self {
        let agent = ureq::AgentBuilder::new()
            .timeout_connect(Duration::from_secs(5))
            .timeout(Duration::from_secs(30))
            .build();
        Self {
            base: base_url.trim_end_matches('/').to_string(),
            token,
            agent,
        }
    }

    pub fn base_url(&self) -> &str {
        &self.base
    }

    pub fn token(&self) -> Option<&str> {
        self.token.as_deref()
    }

    fn request(&self, method: &str, path: &str) -> ureq::Request {
        let request = self
            .agent
            .request(method, &format!("{}{}", self.base, path));
        match &self.token {
            Some(token) => request.set("Authorization", &format!("Bearer {token}")),
            None => request,
        }
    }

    fn finish(result: Result<ureq::Response, ureq::Error>) -> Result<ureq::Response, ClientError> {
        match result {
            Ok(response) => Ok(response),
            Err(ureq::Error::Status(status, response)) => {
                let text = response.into_string().unwrap_or_default();
                // `{"error":{"code","message"}}`
                let parsed: Option<serde_json::Value> = serde_json::from_str(&text).ok();
                let detail = parsed.as_ref().and_then(|v| v.get("error"));
                let field = |name: &str| {
                    detail
                        .and_then(|d| d.get(name))
                        .and_then(|v| v.as_str())
                        .map(str::to_string)
                };
                Err(ClientError::Api {
                    status,
                    code: field("code").unwrap_or_default(),
                    message: field("message").unwrap_or(text),
                })
            }
            Err(ureq::Error::Transport(t)) => Err(ClientError::Transport(t.to_string())),
        }
    }

    fn decode<T: DeserializeOwned>(response: ureq::Response) -> Result<T, ClientError> {
        let text = response
            .into_string()
            .map_err(|e| ClientError::Decode(e.to_string()))?;
        serde_json::from_str(&text).map_err(|e| ClientError::Decode(e.to_string()))
    }

    fn get<T: DeserializeOwned>(&self, path: &str) -> Result<T, ClientError> {
        Self::decode(Self::finish(self.request("GET", path).call())?)
    }

    fn post<T: DeserializeOwned>(
        &self,
        path: &str,
        body: serde_json::Value,
    ) -> Result<T, ClientError> {
        Self::decode(Self::finish(self.request("POST", path).send_json(body))?)
    }

    // Pairing

    pub fn pair(&self, body: &PairRequest) -> Result<PairAccepted, ClientError> {
        let value = serde_json::to_value(body).map_err(|e| ClientError::Decode(e.to_string()))?;
        self.post("/v1/pair", value)
    }

    pub fn poll_pairing(&self, id: &str, secret: &str) -> Result<PairPoll, ClientError> {
        let request = self
            .request("GET", &format!("/v1/pair/{id}"))
            .set("X-Pairing-Secret", secret);
        Self::decode(Self::finish(request.call())?)
    }

    /// `GET /v1/devices/me`: the cheapest call that needs the token. It tells the shell whether a stored pairing still works.
    pub fn check_token(&self) -> Result<(), ClientError> {
        Self::finish(self.request("GET", "/v1/devices/me").call()).map(|_| ())
    }

    // Pet

    pub fn pet(&self) -> Result<Pet, ClientError> {
        self.get("/v1/pet")
    }

    pub fn pets(&self) -> Result<Vec<PetChoice>, ClientError> {
        Ok(self.get::<PetChoiceList>("/v1/settings/pets")?.pets)
    }

    pub fn asset_manifest(&self) -> Result<Vec<Asset>, ClientError> {
        Ok(self.get::<AssetManifest>("/v1/assets/manifest")?.assets)
    }

    pub fn download_asset(&self, sha256: &str) -> Result<Vec<u8>, ClientError> {
        let response = Self::finish(self.request("GET", &format!("/v1/assets/{sha256}")).call())?;
        let mut bytes = Vec::new();
        std::io::Read::read_to_end(&mut response.into_reader(), &mut bytes)
            .map_err(|e| ClientError::Transport(e.to_string()))?;
        Ok(bytes)
    }

    pub fn perform_trick(&self, name: &str) -> Result<(), ClientError> {
        self.post::<serde_json::Value>(&format!("/v1/pet/tricks/{name}"), json!({}))
            .map(|_| ())
    }

    // Chat

    /// The chat the host has open. With a cursor from an earlier read, only the messages that changed since.
    pub fn chat(&self, after: Option<(i64, &str)>) -> Result<ChatSnapshot, ClientError> {
        let path = match after {
            Some((seq, epoch)) => format!("/v1/chat/current?after={seq}&epoch={epoch}"),
            None => "/v1/chat/current".to_string(),
        };
        self.get(&path)
    }

    /// `client_id` is a UUID made for this message, so a resend after a lost answer creates one message.
    pub fn send_message(&self, text: &str, client_id: &str) -> Result<SendResult, ClientError> {
        self.post(
            "/v1/chat/current/messages",
            json!({ "text": text, "client_id": client_id }),
        )
    }

    pub fn stop_chat(&self) -> Result<(), ClientError> {
        self.post::<serde_json::Value>("/v1/chat/current/stop", json!({}))
            .map(|_| ())
    }
}

#[cfg(test)]
pub(crate) mod fake {
    //! A one-connection-at-a-time HTTP server that answers from a script and records what it was asked.

    use std::io::{BufRead, BufReader, Read, Write};
    use std::net::TcpListener;
    use std::sync::{Arc, Mutex};
    use std::thread;

    #[derive(Debug, Clone, Default)]
    pub struct Seen {
        pub line: String,
        pub headers: Vec<(String, String)>,
        pub body: String,
    }

    impl Seen {
        pub fn header(&self, name: &str) -> Option<&str> {
            self.headers
                .iter()
                .find(|(k, _)| k.eq_ignore_ascii_case(name))
                .map(|(_, v)| v.as_str())
        }
    }

    pub struct Fake {
        pub url: String,
        pub seen: Arc<Mutex<Vec<Seen>>>,
    }

    /// Serves `answers` in order, one per request: (status, body).
    pub fn serve(answers: Vec<(u16, &'static str)>) -> Fake {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let seen = Arc::new(Mutex::new(Vec::new()));
        let log = Arc::clone(&seen);
        thread::spawn(move || {
            for (status, body) in answers {
                let Ok((stream, _)) = listener.accept() else {
                    return;
                };
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                let mut headers = Vec::new();
                let mut length = 0usize;
                loop {
                    let mut h = String::new();
                    reader.read_line(&mut h).unwrap();
                    let h = h.trim_end().to_string();
                    if h.is_empty() {
                        break;
                    }
                    if let Some((k, v)) = h.split_once(':') {
                        if k.eq_ignore_ascii_case("content-length") {
                            length = v.trim().parse().unwrap_or(0);
                        }
                        headers.push((k.to_string(), v.trim().to_string()));
                    }
                }
                let mut buf = vec![0u8; length];
                reader.read_exact(&mut buf).unwrap();
                log.lock().unwrap().push(Seen {
                    line: line.trim_end().to_string(),
                    headers,
                    body: String::from_utf8_lossy(&buf).into_owned(),
                });
                let mut out = stream;
                let reply = format!(
                    "HTTP/1.1 {status} X\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                out.write_all(reply.as_bytes()).unwrap();
            }
        });
        Fake { url, seen }
    }
}

#[cfg(test)]
mod tests {
    use super::fake::serve;
    use super::*;

    #[test]
    fn pair_sends_the_windows_kind_and_reads_the_answer() {
        let fake = serve(vec![(
            202,
            r#"{"pairing_id":"p1","secret":"s1","expires_in":120}"#,
        )]);
        let client = Client::new(&fake.url, None);
        let accepted = client
            .pair(&PairRequest {
                code: "123456".into(),
                device_name: "PC".into(),
                node_id: None,
                device_kind: crate::CLIENT_KIND.into(),
            })
            .unwrap();
        assert_eq!(
            accepted,
            PairAccepted {
                pairing_id: "p1".into(),
                secret: "s1".into(),
                expires_in: 120
            }
        );
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "POST /v1/pair HTTP/1.1");
        let body: serde_json::Value = serde_json::from_str(&seen[0].body).unwrap();
        assert_eq!(
            body,
            json!({"code":"123456","device_name":"PC","device_kind":"windows"})
        );
        assert!(seen[0].header("authorization").is_none());
    }

    #[test]
    fn poll_sends_the_secret_and_reads_the_token() {
        let fake = serve(vec![(
            200,
            r#"{"status":"allowed","token":"tok","device_id":"dev_1","node_id":"node_ab","name":"Mac"}"#,
        )]);
        let poll = Client::new(&fake.url, None)
            .poll_pairing("p1", "s1")
            .unwrap();
        assert_eq!(poll.status, PairStatus::Allowed);
        assert_eq!(poll.token.as_deref(), Some("tok"));
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "GET /v1/pair/p1 HTTP/1.1");
        assert_eq!(seen[0].header("x-pairing-secret"), Some("s1"));
    }

    #[test]
    fn calls_carry_the_bearer_token() {
        let fake = serve(vec![(200, r#"{"outcome":"started","item_id":"i1"}"#)]);
        let client = Client::new(&fake.url, Some("tok".into()));
        let result = client.send_message("hi", "c1").unwrap();
        assert_eq!(result.outcome, "started");
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "POST /v1/chat/current/messages HTTP/1.1");
        assert_eq!(seen[0].header("authorization"), Some("Bearer tok"));
        let body: serde_json::Value = serde_json::from_str(&seen[0].body).unwrap();
        assert_eq!(body, json!({"text":"hi","client_id":"c1"}));
    }

    #[test]
    fn an_error_body_becomes_an_api_error() {
        let fake = serve(vec![(
            401,
            r#"{"error":{"code":"unauthorized","message":"unknown token"}}"#,
        )]);
        let err = Client::new(&fake.url, Some("old".into()))
            .check_token()
            .unwrap_err();
        assert!(err.is_unauthorized());
        assert!(
            matches!(err, ClientError::Api { ref code, ref message, .. } if code == "unauthorized" && message == "unknown token")
        );
    }

    #[test]
    fn a_closed_port_is_a_transport_error() {
        let err = Client::new("http://127.0.0.1:1", None).pet().unwrap_err();
        assert!(matches!(err, ClientError::Transport(_)));
    }

    #[test]
    fn chat_cursor_goes_in_the_query() {
        let fake = serve(vec![(200, r#"{"items":[],"running":false}"#)]);
        Client::new(&fake.url, Some("t".into()))
            .chat(Some((7, "e1")))
            .unwrap();
        assert_eq!(
            fake.seen.lock().unwrap()[0].line,
            "GET /v1/chat/current?after=7&epoch=e1 HTTP/1.1"
        );
    }
}
