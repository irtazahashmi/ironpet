//! A blocking client of the host's REST API (`docs/protocol.md`, "REST routes").

use std::time::Duration;

use serde::de::DeserializeOwned;
use serde_json::json;

use crate::models::*;
use crate::pairing::Pairing;
use crate::tls::ServerTrust;

#[derive(Debug)]
pub enum ClientError {
    /// The host answered with a status of 400 or more.
    Api {
        status: u16,
        code: String,
        message: String,
        /// Seconds the host asked the shell to wait (the `Retry-After` header of a 429).
        retry_after: Option<u64>,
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

    /// 429: the host is up and answering, but it wants fewer requests.
    pub fn is_rate_limited(&self) -> bool {
        matches!(self, Self::Api { status: 429, .. })
    }

    /// 503 `unavailable`: the part of the host that serves the call is off, such as the chat of a pet that is not running.
    pub fn is_unavailable(&self) -> bool {
        matches!(self, Self::Api { code, .. } if code == "unavailable")
    }

    /// How long to wait before the next request after a 429. At least one second, at most `MAX_RETRY_AFTER`.
    pub fn retry_after(&self) -> Option<Duration> {
        match self {
            Self::Api {
                status: 429,
                retry_after,
                ..
            } => Some(clamp_retry_after(*retry_after)),
            _ => None,
        }
    }
}

/// The longest the shell waits on one `Retry-After`. The host's lockout is 300 s, but the person should see the chat recover.
pub const MAX_RETRY_AFTER: Duration = Duration::from_secs(60);

/// The shortest secret `hide` replaces in an error text.
const MIN_HIDDEN: usize = 6;

/// The longest wait after a 429 that a read sits out by itself.
const SHORT_WAIT: Duration = Duration::from_secs(2);

/// Turns a `Retry-After` header value into a wait between one second and `MAX_RETRY_AFTER`. A missing value waits 5 s.
pub fn clamp_retry_after(seconds: Option<u64>) -> Duration {
    Duration::from_secs(seconds.unwrap_or(5).max(1)).min(MAX_RETRY_AFTER)
}

impl std::fmt::Display for ClientError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Api {
                status: 429,
                retry_after,
                ..
            } => write!(
                f,
                "the host is limiting requests. Try again in {} s",
                clamp_retry_after(*retry_after).as_secs()
            ),
            Self::Api {
                status, message, ..
            } => write!(f, "the host answered {status}: {message}"),
            Self::Transport(m) if looks_blocked(m) => write!(
                f,
                "the host's computer answers the connection but not the secure handshake. A firewall on that computer may be blocking ironpet. ({m})"
            ),
            Self::Transport(m) => write!(f, "cannot reach the host: {m}"),
            Self::Decode(m) => write!(f, "the host sent an unexpected answer: {m}"),
        }
    }
}

/// A TCP connection that opens while the TLS handshake gets no answer (os error 35 on macOS, 11 on Linux, a timeout on Windows)
/// is what a firewall that has not allowed the program looks like from the other side.
fn looks_blocked(message: &str) -> bool {
    let m = message.to_ascii_lowercase();
    // A pin that does not match fails the same step with "invalid peer certificate". That is not a firewall.
    if m.contains("certificate") {
        return false;
    }
    m.contains("tls connection init failed") || (m.contains("handshake") && (m.contains("timed out") || m.contains("temporarily unavailable")))
}

impl std::error::Error for ClientError {}

pub struct Client {
    base: String,
    token: Option<String>,
    trust: ServerTrust,
    agent: ureq::Agent,
}

impl Client {
    /// A client for a server on this computer, or for an `https` address with the normal certificate checks. Code that talks to a
    /// paired server uses `for_pairing`, which pins the certificate.
    pub fn new(base_url: &str, token: Option<String>) -> Self {
        Self::with_trust(base_url, token, ServerTrust::for_base(base_url, None))
    }

    /// A client for the server of a stored pairing, with the pinned certificate of that pairing.
    pub fn for_pairing(pairing: &Pairing) -> Self {
        Self::with_trust(&pairing.base_url, Some(pairing.token.clone()), pairing.trust())
    }

    pub fn with_trust(base_url: &str, token: Option<String>, trust: ServerTrust) -> Self {
        let mut builder = ureq::AgentBuilder::new()
            .timeout_connect(Duration::from_secs(5))
            .timeout(Duration::from_secs(30));
        // The config comes from the ring provider with its default protocol versions, so building it cannot fail. A failure must not
        // leave the agent on its own WebPKI check, which would accept a public certificate in place of the pin.
        if let Some(config) = crate::tls::client_config(&trust).expect("the TLS config of the ring provider builds") {
            builder = builder.tls_config(config);
        }
        Self {
            base: base_url.trim_end_matches('/').to_string(),
            token,
            trust,
            agent: builder.build(),
        }
    }

    pub fn base_url(&self) -> &str {
        &self.base
    }

    /// How this client checks the server. Sockets opened for the same server use it too.
    pub fn trust(&self) -> &ServerTrust {
        &self.trust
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

    /// Replaces every secret in `text` with `***`. A server that echoes a request must not put the token into an error the app prints.
    fn hide(&self, text: String, extra: &[&str]) -> String {
        let mut text = text;
        for secret in self.token.iter().map(String::as_str).chain(extra.iter().copied()) {
            // Real tokens, pairing secrets and codes have six characters or more. A shorter one is a test value, and replacing it would
            // garble every word that holds the letter.
            if secret.len() >= MIN_HIDDEN {
                text = text.replace(secret, "***");
            }
        }
        text
    }

    fn finish(&self, result: Result<ureq::Response, ureq::Error>) -> Result<ureq::Response, ClientError> {
        self.finish_hiding(result, &[])
    }

    /// Like `finish`, and also hides `secrets` (a pairing code or secret that went out in the request).
    fn finish_hiding(&self, result: Result<ureq::Response, ureq::Error>, secrets: &[&str]) -> Result<ureq::Response, ClientError> {
        match result {
            Ok(response) => Ok(response),
            Err(ureq::Error::Status(status, response)) => {
                let retry_after = response
                    .header("Retry-After")
                    .and_then(|v| v.trim().parse::<u64>().ok());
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
                    // A route may answer `{"error":"text"}` as well as `{"error":{"code","message"}}`.
                    message: self.hide(
                        field("message").or_else(|| detail.and_then(|d| d.as_str()).map(str::to_string)).unwrap_or(text),
                        secrets,
                    ),
                    retry_after,
                })
            }
            Err(ureq::Error::Transport(t)) => Err(ClientError::Transport(self.hide(t.to_string(), secrets))),
        }
    }

    fn decode<T: DeserializeOwned>(response: ureq::Response) -> Result<T, ClientError> {
        let text = response
            .into_string()
            .map_err(|e| ClientError::Decode(e.to_string()))?;
        serde_json::from_str(&text).map_err(|e| ClientError::Decode(e.to_string()))
    }

    pub(crate) fn get<T: DeserializeOwned>(&self, path: &str) -> Result<T, ClientError> {
        Self::decode(self.read(path)?)
    }

    /// Sends a `GET`. When the host refuses it for a moment because other requests came just before, it waits and asks again, so a
    /// short burst does not show as an error. A longer wait goes back to the caller.
    fn read(&self, path: &str) -> Result<ureq::Response, ClientError> {
        let mut tries = 0;
        loop {
            let result = self.finish(self.request("GET", path).call());
            let wait = result.as_ref().err().and_then(ClientError::retry_after);
            match wait {
                Some(wait) if wait <= SHORT_WAIT && tries < 4 => {
                    tries += 1;
                    std::thread::sleep(wait);
                }
                _ => return result,
            }
        }
    }

    pub(crate) fn post<T: DeserializeOwned>(
        &self,
        path: &str,
        body: serde_json::Value,
    ) -> Result<T, ClientError> {
        Self::decode(self.finish(self.request("POST", path).send_json(body))?)
    }

    /// A `POST` with an empty body whose answer is thrown away. A non-2xx answer comes back as the error `post` returns.
    pub(crate) fn action(&self, path: &str) -> Result<(), ClientError> {
        self.post::<serde_json::Value>(path, json!({})).map(|_| ())
    }

    /// `action` on `<prefix>/<id>/<suffix>`, with the id escaped as one path segment.
    pub(crate) fn action_id(&self, prefix: &str, id: &str, suffix: &str) -> Result<(), ClientError> {
        self.action(&format!("{prefix}/{}/{suffix}", path_segment(id)))
    }

    /// A `POST` that may wait longer than the 30 s of the other calls, for a route that waits on the person (a macOS Keychain prompt).
    pub(crate) fn post_waiting<T: DeserializeOwned>(&self, path: &str, body: serde_json::Value, wait: Duration) -> Result<T, ClientError> {
        Self::decode(self.finish(self.request("POST", path).timeout(wait).send_json(body))?)
    }

    /// A `POST` whose body is raw bytes, such as a recording.
    pub(crate) fn post_bytes<T: DeserializeOwned>(&self, path: &str, content_type: &str, bytes: &[u8]) -> Result<T, ClientError> {
        let request = self.request("POST", path).set("Content-Type", content_type).timeout(Duration::from_secs(60));
        Self::decode(self.finish(request.send_bytes(bytes))?)
    }

    pub(crate) fn patch<T: DeserializeOwned>(
        &self,
        path: &str,
        body: serde_json::Value,
    ) -> Result<T, ClientError> {
        Self::decode(self.finish(self.request("PATCH", path).send_json(body))?)
    }

    pub(crate) fn put<T: DeserializeOwned>(
        &self,
        path: &str,
        body: serde_json::Value,
    ) -> Result<T, ClientError> {
        Self::decode(self.finish(self.request("PUT", path).send_json(body))?)
    }

    pub(crate) fn delete<T: DeserializeOwned>(&self, path: &str) -> Result<T, ClientError> {
        Self::decode(self.finish(self.request("DELETE", path).call())?)
    }

    // Pairing

    pub fn pair(&self, body: &PairRequest) -> Result<PairAccepted, ClientError> {
        let value = serde_json::to_value(body).map_err(|e| ClientError::Decode(e.to_string()))?;
        let request = self.request("POST", "/v1/pair");
        Self::decode(self.finish_hiding(request.send_json(value), &[body.code.as_str()])?)
    }

    pub fn poll_pairing(&self, id: &str, secret: &str) -> Result<PairPoll, ClientError> {
        let request = self
            .request("GET", &format!("/v1/pair/{id}"))
            .set("X-Pairing-Secret", secret);
        Self::decode(self.finish_hiding(request.call(), &[secret])?)
    }

    /// `POST /v1/pair/ask`: asks the server to show an Allow request for this computer. Sends no token and no code.
    pub fn pair_ask(&self, body: &crate::ask_pairing::AskRequest) -> Result<crate::ask_pairing::AskAccepted, ClientError> {
        let value = serde_json::to_value(body).map_err(|e| ClientError::Decode(e.to_string()))?;
        self.post("/v1/pair/ask", value)
    }

    /// `POST /v1/pair/:id/reveal`: the value the ask committed to, so the server can show the same six digits.
    pub fn pair_reveal(&self, id: &str, secret: &str, nonce: &str) -> Result<(), ClientError> {
        let request = self.request("POST", &format!("/v1/pair/{}/reveal", path_segment(id))).set("X-Pairing-Secret", secret);
        self.finish_hiding(request.send_json(json!({ "nonce": nonce })), &[secret]).map(|_| ())
    }

    /// `GET /v1/devices/me`: the cheapest call that needs the token. It tells the shell whether a stored pairing still works.
    pub fn check_token(&self) -> Result<(), ClientError> {
        self.finish(self.request("GET", "/v1/devices/me").call()).map(|_| ())
    }

    /// `GET /v1/devices/me`: this device's own row, with what it may do on that server.
    pub fn device_me(&self) -> Result<crate::server::DeviceMe, ClientError> {
        self.get("/v1/devices/me")
    }

    /// `DELETE /v1/devices/me`: the host forgets this device and its token.
    pub fn unpair(&self) -> Result<(), ClientError> {
        self.finish(self.request("DELETE", "/v1/devices/me").call()).map(|_| ())
    }

    // Pet

    pub fn pet(&self) -> Result<Pet, ClientError> {
        self.get("/v1/pet")
    }

    pub fn pets(&self) -> Result<Vec<PetChoice>, ClientError> {
        Ok(self.get::<PetChoiceList>("/v1/settings/pets")?.pets)
    }

    /// `GET /v1/settings/pets?agent=`: the gallery as one pet sees it. `agent` is `None` for the first pet.
    pub fn pets_for(&self, agent: Option<&str>) -> Result<crate::models::PetChoiceList, ClientError> {
        self.get(&with_pet_agent("/v1/settings/pets".to_string(), agent))
    }

    /// `POST /v1/settings/pet {"id","agent"}`: makes the sheet the image of that pet.
    pub fn select_pet_for(&self, id: &str, agent: Option<&str>) -> Result<(), ClientError> {
        self.post::<serde_json::Value>("/v1/settings/pet", pet_body(json!({ "id": id }), agent)).map(|_| ())
    }

    /// `POST /v1/settings/pet {"reset":true,"agent"}`: puts the pet back on its default image.
    pub fn reset_pet(&self, agent: Option<&str>) -> Result<(), ClientError> {
        self.post::<serde_json::Value>("/v1/settings/pet", pet_body(json!({ "reset": true }), agent)).map(|_| ())
    }

    /// `POST /v1/settings/pets?agent=`: one PNG or WebP sheet as the raw body. The host copies it into its pets folder and makes it
    /// the pet's image. Only the bytes and the file's name go, never a path.
    pub fn upload_pet(&self, name: &str, bytes: &[u8], agent: Option<&str>) -> Result<(), ClientError> {
        let request = self
            .request("POST", &with_pet_agent("/v1/settings/pets".to_string(), agent))
            .set("Content-Type", "application/octet-stream")
            .set("X-File-Name", &crate::chat::upload_header_name(name.rsplit(['/', '\\']).next().unwrap_or(name)))
            .timeout(Duration::from_secs(120));
        Self::decode::<serde_json::Value>(self.finish(request.send_bytes(bytes))?).map(|_| ())
    }

    /// `POST /v1/settings/pets/build`: the message that asks the chat to draw a pet, with the skill installed on the host.
    pub fn pet_build_prompt(&self, description: &str) -> Result<String, ClientError> {
        let answer: serde_json::Value = self.post("/v1/settings/pets/build", json!({ "description": description }))?;
        answer
            .get("prompt")
            .and_then(|p| p.as_str())
            .map(str::to_string)
            .ok_or_else(|| ClientError::Decode("the answer has no prompt".into()))
    }

    /// `POST /v1/settings/pet`: makes the pet of this id the host's pet.
    pub fn select_pet(&self, id: &str) -> Result<(), ClientError> {
        self.post::<serde_json::Value>("/v1/settings/pet", json!({ "id": id }))
            .map(|_| ())
    }

    pub fn asset_manifest(&self) -> Result<Vec<Asset>, ClientError> {
        Ok(self.get::<AssetManifest>("/v1/assets/manifest")?.assets)
    }

    pub fn download_asset(&self, sha256: &str) -> Result<Vec<u8>, ClientError> {
        let response = self.finish(self.request("GET", &format!("/v1/assets/{sha256}")).call())?;
        let mut bytes = Vec::new();
        std::io::Read::read_to_end(&mut response.into_reader(), &mut bytes)
            .map_err(|e| ClientError::Transport(e.to_string()))?;
        Ok(bytes)
    }

    pub fn perform_trick(&self, name: &str) -> Result<(), ClientError> {
        self.action(&format!("/v1/pet/tricks/{}", path_segment(name)))
    }

    /// `POST /v1/pet/shown`: tells the host whether this app shows the pet. A host with no pet window plays a trick only on an app that
    /// does, and forgets the answer when the event socket closes, so the app says it again after every connect.
    pub fn report_pet_shown(&self, shown: bool) -> Result<(), ClientError> {
        self.post::<serde_json::Value>("/v1/pet/shown", json!({ "shown": shown })).map(|_| ())
    }

    // Tasks. The host calls them inbox items and keeps the route name `suggestions`.

    pub fn tasks(&self) -> Result<Vec<Task>, ClientError> {
        Ok(self.get::<TaskList>("/v1/suggestions")?.suggestions)
    }

    /// `POST /v1/suggestions/manual`: an item the user typed. It is the user's own, so it needs no approval. The due date is
    /// `yyyy-MM-dd` and is left out when there is none.
    pub fn add_task(&self, new: &crate::tasks::NewTask) -> Result<(), ClientError> {
        let mut body = json!({ "title": new.title.trim(), "notes": new.notes, "labels": new.labels });
        if let Some(due) = new.due.as_deref().filter(|d| !d.is_empty()) {
            body["due"] = json!(due);
        }
        self.post::<serde_json::Value>("/v1/suggestions/manual", body).map(|_| ())
    }

    /// `POST /v1/suggestions/:id/reopen`: makes a done item open again. The answer is the new item, which has a new id. A host
    /// without the route answers 404.
    pub fn reopen_task(&self, id: &str) -> Result<Task, ClientError> {
        self.post::<Task>(&format!("/v1/suggestions/{}/reopen", path_segment(id)), json!({}))
    }

    /// `GET /v1/suggestions/resolved`: what was done today, newest first. A host without the route answers 404.
    pub fn resolved_today(&self) -> Result<Vec<crate::models::ResolvedItem>, ClientError> {
        Ok(self.get::<crate::models::ResolvedList>("/v1/suggestions/resolved")?.resolved)
    }

    /// `GET /v1/needs-you`: the terminals, agent questions and pull requests that wait for the person. A host without the route
    /// answers 404.
    pub fn needs_you(&self) -> Result<Vec<crate::models::NeedsYouEntry>, ClientError> {
        Ok(self.get::<crate::models::NeedsYouList>("/v1/needs-you")?.entries)
    }

    /// `POST /v1/needs-you/:id/focus`: brings the terminal forward on the host's computer.
    pub fn focus_needs_you(&self, id: &str) -> Result<(), ClientError> {
        self.action_id("/v1/needs-you", id, "focus")
    }

    /// Marks the item done. The host calls the route `accept`.
    pub fn complete_task(&self, id: &str) -> Result<(), ClientError> {
        self.action_id("/v1/suggestions", id, "accept")
    }

    /// Removes the item. The host calls the route `reject`.
    pub fn delete_task(&self, id: &str) -> Result<(), ClientError> {
        self.action_id("/v1/suggestions", id, "reject")
    }

    /// `POST /v1/suggestions/:id/edit`: replaces the title, notes, due date and labels. A blank due date clears the date.
    pub fn edit_task(&self, id: &str, edit: &crate::tasks::TaskEdit) -> Result<(), ClientError> {
        self.post::<serde_json::Value>(
            &format!("/v1/suggestions/{}/edit", path_segment(id)),
            json!({ "title": edit.title.trim(), "notes": edit.notes, "due": edit.due.trim(), "labels": edit.labels }),
        )
        .map(|_| ())
    }

    // The read-only views. Each is one GET route, and the host decides what it holds.

    pub fn alerts(&self) -> Result<Vec<crate::browse::Alert>, ClientError> {
        Ok(self.get::<crate::browse::AlertList>("/v1/alerts")?.alerts)
    }

    /// `POST /v1/alerts/:id/dismiss`.
    pub fn dismiss_alert(&self, id: &str) -> Result<(), ClientError> {
        self.action_id("/v1/alerts", id, "dismiss")
    }

    /// `POST /v1/alerts/dismiss-all`.
    pub fn dismiss_all_alerts(&self) -> Result<(), ClientError> {
        self.action("/v1/alerts/dismiss-all")
    }

    /// `POST /v1/alerts/:id/ask`: the pet takes the question the alert carries.
    pub fn ask_about_alert(&self, id: &str) -> Result<(), ClientError> {
        self.action_id("/v1/alerts", id, "ask")
    }

    /// `POST /v1/agents/:id/acknowledge`: takes a finished session off the list.
    pub fn acknowledge_agent(&self, id: &str) -> Result<(), ClientError> {
        self.action_id("/v1/agents", id, "acknowledge")
    }

    /// `GET /v1/reply-draft`: what the overlay of a reply draft shows.
    pub fn reply_draft(&self) -> Result<crate::reply_draft::Status, ClientError> {
        self.get("/v1/reply-draft")
    }

    /// `POST /v1/reply-draft/press`: the shortcut went down. The server starts a draft, or cancels the one that runs.
    pub fn reply_draft_press(&self) -> Result<crate::reply_draft::Status, ClientError> {
        self.post("/v1/reply-draft/press", json!({}))
    }

    /// `POST /v1/reply-draft/cancel`: Esc while the draft is made.
    pub fn reply_draft_cancel(&self) -> Result<crate::reply_draft::Status, ClientError> {
        self.post("/v1/reply-draft/cancel", json!({}))
    }

    /// `POST /v1/reply-draft/compose`: the window and field a Windows desktop app read, for a draft. Waits for the agent, up to 90 seconds.
    pub fn reply_compose(&self, body: &serde_json::Value) -> Result<serde_json::Value, ClientError> {
        let request = self.request("POST", "/v1/reply-draft/compose").timeout(Duration::from_secs(90));
        Self::decode(self.finish(request.send_json(body.clone()))?)
    }

    /// `POST /v1/reply-draft/compose/:id/cancel`: Esc while the draft is made.
    pub fn reply_compose_cancel(&self, id: &str) -> Result<(), ClientError> {
        let request = self.request("POST", &format!("/v1/reply-draft/compose/{}/cancel", path_segment(id))).timeout(Duration::from_secs(10));
        self.finish(request.send_json(json!({}))).map(|_| ())
    }

    /// `POST /v1/reply-draft/compose/:id/result`: what the app did with the draft (`written`, `copied` or `skipped`).
    pub fn reply_compose_result(&self, id: &str, state: &str, detail: Option<&str>) -> Result<(), ClientError> {
        let mut body = json!({"state": state});
        if let Some(detail) = detail {
            body["detail"] = detail.into();
        }
        let request = self.request("POST", &format!("/v1/reply-draft/compose/{}/result", path_segment(id))).timeout(Duration::from_secs(10));
        self.finish(request.send_json(body)).map(|_| ())
    }

    /// `GET /v1/wispr`: the dictations Wispr Flow addressed to `app` since `after`. Without `after` the answer is the newest row and no text.
    pub fn wispr(&self, app: &str, after: Option<i64>) -> Result<crate::wispr::Answer, ClientError> {
        let mut path = format!("/v1/wispr?app={app}");
        if let Some(after) = after {
            path.push_str(&format!("&after={after}"));
        }
        self.get(&path)
    }

    /// `POST /v1/agents/:id/focus`: the server brings the session's terminal or editor to the front. Only the app on the server's own
    /// computer may ask, and a server that cannot open windows (Linux) answers 503.
    pub fn focus_agent(&self, id: &str) -> Result<(), ClientError> {
        self.action_id("/v1/agents", id, "focus")
    }

    pub fn agent_sessions(&self) -> Result<Vec<crate::browse::AgentSession>, ClientError> {
        Ok(self.get::<crate::browse::AgentList>("/v1/agents")?.agents)
    }

    pub fn memory(&self) -> Result<Vec<crate::browse::MemoryPage>, ClientError> {
        Ok(self.get::<crate::browse::MemoryList>("/v1/memory")?.pages)
    }

    pub fn meetings(&self) -> Result<Vec<crate::browse::Meeting>, ClientError> {
        Ok(self.get::<crate::browse::MeetingList>("/v1/meetings")?.meetings)
    }

    /// The Markdown of one meeting's transcript.
    pub fn meeting_transcript(&self, id: &str) -> Result<String, ClientError> {
        Ok(self
            .get::<crate::browse::MeetingText>(&format!("/v1/meetings/{}/transcript", path_segment(id)))?
            .text)
    }

    // Transcripts

    /// `GET /v1/meetings/details`: the meetings with their device, audio state and suggestions.
    pub fn meeting_library(&self) -> Result<crate::transcripts::Library, ClientError> {
        self.get("/v1/meetings/details")
    }

    /// `GET /v1/meetings/:id/summary` or `/transcript`: Markdown. A meeting without that file answers 404, which is no text.
    pub fn meeting_text(&self, id: &str, summary: bool) -> Result<Option<String>, ClientError> {
        let kind = if summary { "summary" } else { "transcript" };
        match self.get::<crate::browse::MeetingText>(&format!("/v1/meetings/{}/{kind}", path_segment(id))) {
            Ok(t) => Ok(Some(t.text)),
            Err(ClientError::Api { status: 404, .. }) => Ok(None),
            Err(e) => Err(e),
        }
    }

    /// `POST /v1/meetings/:id/regenerate?mode=`: starts a new transcript and summary (`full`) or only a new summary.
    pub fn regenerate_meeting(&self, id: &str, full: bool) -> Result<(), ClientError> {
        let mode = if full { "full" } else { "summary" };
        self.action(&format!("/v1/meetings/{}/regenerate?mode={mode}", path_segment(id)))
    }

    /// `DELETE /v1/meetings/:id`: the host moves the meeting's folder to the Trash.
    pub fn delete_meeting(&self, id: &str) -> Result<(), ClientError> {
        self.delete::<serde_json::Value>(&format!("/v1/meetings/{}", path_segment(id))).map(|_| ())
    }

    /// `GET /v1/meetings/:id/audio`: the compressed audio. A meeting is at most a few tens of MiB, so the cap is 512 MiB.
    pub fn meeting_audio(&self, id: &str) -> Result<Vec<u8>, ClientError> {
        let response = self.finish(self.request("GET", &format!("/v1/meetings/{}/audio", path_segment(id))).timeout(Duration::from_secs(300)).call())?;
        let mut bytes = Vec::new();
        std::io::Read::read_to_end(&mut std::io::Read::take(response.into_reader(), 512 * 1024 * 1024), &mut bytes)
            .map_err(|e| ClientError::Transport(e.to_string()))?;
        Ok(bytes)
    }

    /// `POST /v1/meetings/:id/title`, `/speaker` or `/suggestions/dismiss`.
    pub fn meeting_suggestion(&self, id: &str, action: &str, body: serde_json::Value) -> Result<(), ClientError> {
        self.post::<serde_json::Value>(&format!("/v1/meetings/{}/{action}", path_segment(id)), body).map(|_| ())
    }

    /// Imports an audio file as a meeting through the upload routes: begin, the file in parts of 4 MiB, complete. `progress` gets the
    /// share sent so far, from 0 to 1.
    pub fn import_meeting_audio(&self, id: &str, name: &str, bytes: &[u8], mut progress: impl FnMut(f64)) -> Result<(), ClientError> {
        const PART: usize = 4 * 1024 * 1024;
        let started: serde_json::Value = self.post("/v1/meeting-uploads", json!({ "id": id, "fileName": name, "size": bytes.len() }))?;
        let mut offset = started["received"].as_u64().unwrap_or(0) as usize;
        while offset < bytes.len() {
            let end = (offset + PART).min(bytes.len());
            let request = self
                .request("PUT", &format!("/v1/meeting-uploads/{}?offset={offset}", path_segment(id)))
                .set("Content-Type", "application/octet-stream")
                .timeout(Duration::from_secs(120));
            self.finish(request.send_bytes(&bytes[offset..end]))?;
            offset = end;
            progress(offset as f64 / bytes.len().max(1) as f64);
        }
        self.action_id("/v1/meeting-uploads", id, "complete")
    }

    // Automations

    pub fn automations(&self) -> Result<Vec<Automation>, ClientError> {
        Ok(self.get::<AutomationList>("/v1/automations")?.automations)
    }

    pub fn automation(&self, id: &str) -> Result<Automation, ClientError> {
        self.get(&format!("/v1/automations/{}", path_segment(id)))
    }

    /// `GET /v1/automations/:id/log`: the newest runs first, as the host keeps them.
    pub fn automation_log(&self, id: &str) -> Result<Vec<crate::models::AutomationLog>, ClientError> {
        Ok(self
            .get::<crate::models::AutomationLogList>(&format!("/v1/automations/{}/log", path_segment(id)))?
            .log)
    }

    /// `POST /v1/automations/:id/run-now`.
    pub fn run_automation_now(&self, id: &str) -> Result<(), ClientError> {
        self.action_id("/v1/automations", id, "run-now")
    }

    /// `POST /v1/automations/:id/pause` or `/resume`. An automation that waits for approval answers 409.
    pub fn set_automation_enabled(&self, id: &str, enabled: bool) -> Result<(), ClientError> {
        let action = if enabled { "resume" } else { "pause" };
        self.action(&format!("/v1/automations/{}/{action}", path_segment(id)))
    }

    /// `POST /v1/automations`: the host validates the definition and answers 400 with every problem, one per line.
    pub fn create_automation(&self, body: &serde_json::Value) -> Result<(), ClientError> {
        self.post::<serde_json::Value>("/v1/automations", body.clone())
            .map(|_| ())
    }

    /// `PATCH /v1/automations/:id`: the body is merged into the automation, and a `null` removes a key.
    pub fn update_automation(&self, id: &str, patch: &serde_json::Value) -> Result<(), ClientError> {
        self.patch::<serde_json::Value>(&format!("/v1/automations/{}", path_segment(id)), patch.clone())
            .map(|_| ())
    }

    /// `DELETE /v1/automations/:id`.
    pub fn delete_automation(&self, id: &str) -> Result<(), ClientError> {
        self.delete::<serde_json::Value>(&format!("/v1/automations/{}", path_segment(id)))
            .map(|_| ())
    }

    /// `DELETE /v1/automations/logs`, with `?id=` for one automation's lines. Desktop only.
    pub fn clear_automation_logs(&self, id: Option<&str>) -> Result<(), ClientError> {
        let path = match id {
            Some(id) => format!("/v1/automations/logs?id={}", path_segment(id)),
            None => "/v1/automations/logs".to_string(),
        };
        self.delete::<serde_json::Value>(&path).map(|_| ())
    }

    /// `POST /v1/automations/request`: the text goes to the chat and the agent builds the automation.
    pub fn request_automation(&self, text: &str) -> Result<(), ClientError> {
        self.post::<serde_json::Value>("/v1/automations/request", json!({ "text": text }))
            .map(|_| ())
    }

    /// The definition of one automation as the JSON text the host stores, from `GET /v1/automations/:id`.
    pub fn automation_definition(&self, id: &str) -> Result<String, ClientError> {
        let detail: serde_json::Value = self.get(&format!("/v1/automations/{}", path_segment(id)))?;
        detail
            .get("definition")
            .and_then(|d| d.as_str())
            .map(str::to_string)
            .ok_or_else(|| ClientError::Decode("the automation has no definition".into()))
    }

    /// `GET /v1/agent-records`: the pets of the host.
    pub fn pet_records(&self) -> Result<Vec<crate::pet_records::PetRecord>, ClientError> {
        Ok(self.get::<crate::pet_records::PetRecordList>("/v1/agent-records")?.agents)
    }

    /// `POST /v1/agent-records`: a new pet that runs `harness`.
    pub fn create_pet_record(&self, name: &str, harness: &str) -> Result<crate::pet_records::PetRecord, ClientError> {
        self.post("/v1/agent-records", json!({ "name": name, "agentCli": harness }))
    }

    /// `PATCH /v1/agent-records/:id` with any of `name`, `agentCli`, `pet`, `model`, `instructions` and `enabled`.
    pub fn update_pet_record(&self, id: &str, patch: &serde_json::Value) -> Result<crate::pet_records::PetRecord, ClientError> {
        self.patch(&format!("/v1/agent-records/{}", path_segment(id)), patch.clone())
    }

    /// `DELETE /v1/agent-records/:id`.
    pub fn delete_pet_record(&self, id: &str) -> Result<(), ClientError> {
        self.delete::<serde_json::Value>(&format!("/v1/agent-records/{}", path_segment(id))).map(|_| ())
    }

    /// `POST /v1/settings/background`: one JPEG, PNG or HEIC image as the raw body. The answer is the host's settings.
    pub fn upload_background(&self, bytes: &[u8]) -> Result<serde_json::Value, ClientError> {
        let request = self
            .request("POST", "/v1/settings/background")
            .set("Content-Type", "application/octet-stream")
            .timeout(Duration::from_secs(120));
        Self::decode(self.finish(request.send_bytes(bytes))?)
    }

    /// `POST /v1/devices/pairing`: a new single-use code as an `ironpet://pair` link over the host's loopback address.
    pub fn devices_pairing(&self) -> Result<String, ClientError> {
        let answer: serde_json::Value = self.post("/v1/devices/pairing", json!({}))?;
        answer.get("link").and_then(|l| l.as_str()).map(str::to_string).ok_or_else(|| ClientError::Decode("the answer has no link".into()))
    }

    /// `DELETE /v1/devices/:id`.
    pub fn device_revoke(&self, id: &str) -> Result<(), ClientError> {
        self.delete::<serde_json::Value>(&format!("/v1/devices/{}", path_segment(id))).map(|_| ())
    }

    /// `POST /v1/devices/revoke-others`: every device but this app's own, and a new certificate.
    pub fn devices_revoke_others(&self) -> Result<(), ClientError> {
        self.post::<serde_json::Value>("/v1/devices/revoke-others", json!({ "confirm": true })).map(|_| ())
    }

    /// `PUT /v1/settings/project-rules`. Answers the rules the host kept.
    pub fn set_project_rules(&self, rules: &[(String, String)]) -> Result<Vec<(String, String)>, ClientError> {
        let list: Vec<serde_json::Value> = rules.iter().map(|(p, j)| json!({ "pattern": p, "project": j })).collect();
        let answer: serde_json::Value = self.put("/v1/settings/project-rules", json!({ "rules": list }))?;
        Ok(answer
            .get("rules")
            .and_then(|r| r.as_array())
            .map(|rules| rules.iter().filter_map(|r| Some((r.get("pattern")?.as_str()?.to_string(), r.get("project")?.as_str()?.to_string()))).collect())
            .unwrap_or_default())
    }

    /// `POST /v1/devices/short-code`: the six digits a waiting phone shows. Answers whether a phone matched, with the line to show.
    pub fn devices_short_code(&self, code: &str) -> Result<(bool, String), ClientError> {
        let answer: serde_json::Value = self.post("/v1/devices/short-code", json!({ "code": code }))?;
        Ok((
            answer.get("matched").and_then(|m| m.as_bool()).unwrap_or(false),
            answer.get("message").and_then(|m| m.as_str()).unwrap_or_default().to_string(),
        ))
    }

    /// `GET /v1/settings/job-host`.
    pub fn job_host(&self) -> Result<crate::devices::JobHosts, ClientError> {
        self.get("/v1/settings/job-host")
    }

    /// `GET /v1/settings/skills`. A server without the route answers 404, which is `None`.
    pub fn skills(&self) -> Result<Option<crate::skills::SkillsList>, ClientError> {
        match self.get("/v1/settings/skills") {
            Ok(list) => Ok(Some(list)),
            Err(ClientError::Api { status: 404, .. }) => Ok(None),
            Err(e) => Err(e),
        }
    }

    /// `POST /v1/settings/skills/:name/install`: installs or updates one skill for the agents on the server's computer.
    pub fn install_skill(&self, name: &str) -> Result<crate::skills::SkillAnswer, ClientError> {
        self.post(&format!("/v1/settings/skills/{}/install", path_segment(name)), json!({}))
    }

    /// `DELETE /v1/settings/skills/:name`.
    pub fn remove_skill(&self, name: &str) -> Result<crate::skills::SkillAnswer, ClientError> {
        self.delete(&format!("/v1/settings/skills/{}", path_segment(name)))
    }

    /// `PUT /v1/settings/skills/auto-update`: the switch. Turning it on installs the missing skills.
    pub fn set_skills_auto_update(&self, on: bool) -> Result<crate::skills::SkillsList, ClientError> {
        self.put("/v1/settings/skills/auto-update", json!({ "on": on }))
    }

    /// `GET /v1/settings/sessions`. A server that does not know the route answers 404, which is `None`.
    pub fn session_settings(&self) -> Result<Option<crate::watch_sessions::SessionSettings>, ClientError> {
        match self.get("/v1/settings/sessions") {
            Ok(settings) => Ok(Some(settings)),
            Err(ClientError::Api { status: 404, .. }) => Ok(None),
            Err(e) => Err(e),
        }
    }

    /// `PUT /v1/settings/sessions` with one of `open_in`, `track_agents` and `watch`.
    pub fn put_session_settings(&self, body: &serde_json::Value) -> Result<crate::watch_sessions::SessionSettings, ClientError> {
        self.put("/v1/settings/sessions", body.clone())
    }

    /// `GET /v1/settings/meetings`: the speakers to name, the stored voices and Keep recordings.
    pub fn meeting_state(&self) -> Result<crate::meeting_page::MeetingState, ClientError> {
        self.get("/v1/settings/meetings")
    }

    /// One write of the Meetings page. Every route answers the new state.
    pub fn meeting_action(&self, action: &crate::meeting_page::MeetingAction) -> Result<crate::meeting_page::MeetingState, ClientError> {
        use crate::meeting_page::MeetingAction as A;
        match action {
            A::KeepRecordings(value) => self.put("/v1/settings/meetings/keep-recordings", json!({ "value": value })),
            A::Name { speaker, name } => self.post(&format!("/v1/settings/meetings/speakers/{speaker}"), json!({ "name": name })),
            A::Dismiss { speaker, mixed } => {
                self.post(&format!("/v1/settings/meetings/speakers/{speaker}"), json!({ "dismiss": true, "mixed": mixed }))
            }
            A::RegenerateSummary => self.post("/v1/settings/meetings/regenerate-summary", json!({})),
            A::RenameVoice { id, name } => self.patch(&format!("/v1/settings/meetings/voices/{}", path_segment(id)), json!({ "name": name })),
            A::ForgetVoice(id) => self.delete(&format!("/v1/settings/meetings/voices/{}", path_segment(id))),
            A::ForgetAllVoices => self.post("/v1/settings/meetings/voices/forget-all", json!({ "confirm": true })),
            A::EnterVoiceKey(key) => self.put("/v1/settings/meetings/voice-key", json!({ "key": key })),
        }
    }

    /// `GET /v1/settings/meetings/voice-key`: the key that seals the stored voices, for "Copy voice key". Never logged.
    pub fn meeting_voice_key(&self) -> Result<String, ClientError> {
        let answer: serde_json::Value = self.get("/v1/settings/meetings/voice-key")?;
        answer.get("key").and_then(|k| k.as_str()).map(str::to_string).ok_or_else(|| ClientError::Decode("the host sent no voice key".into()))
    }

    /// `GET /v1/settings/meetings/speakers/:id/clip`: the WAV of a few seconds of the voice.
    pub fn meeting_clip(&self, speaker: i64) -> Result<Vec<u8>, ClientError> {
        use base64::Engine;
        let answer: serde_json::Value = self.get(&format!("/v1/settings/meetings/speakers/{speaker}/clip"))?;
        let text = answer.get("wav").and_then(|w| w.as_str()).unwrap_or_default();
        base64::engine::general_purpose::STANDARD.decode(text).map_err(|e| ClientError::Decode(format!("the clip is not valid audio: {e}")))
    }

    /// Whether a meeting is recording, from `GET /v1/meetings/state`.
    pub fn meeting_recording(&self) -> Result<bool, ClientError> {
        let state: serde_json::Value = self.get("/v1/meetings/state")?;
        Ok(state.get("phase").and_then(|p| p.as_str()) == Some("recording"))
    }

    /// `GET /v1/meetings/state` as the recording pill reads it.
    pub fn meeting_live(&self) -> Result<crate::meeting_live::LiveState, ClientError> {
        self.get("/v1/meetings/state")
    }

    /// `POST /v1/meetings/start`: starts a recording, of one app's audio when `app` names it.
    pub fn start_meeting(&self, app: Option<&str>) -> Result<(), ClientError> {
        let body = match app {
            Some(app) => json!({ "app": app }),
            None => json!({}),
        };
        self.post::<serde_json::Value>("/v1/meetings/start", body).map(|_| ())
    }

    /// `PUT /v1/meeting-recordings/:id/chunks/:index?track=`: one 30 second WAV chunk of a recording made on this computer. The server
    /// keeps a chunk it holds and answers 200 again, so a chunk sent twice is held once.
    pub fn put_meeting_chunk(&self, id: &str, track: &str, index: u32, wav: &[u8]) -> Result<(), ClientError> {
        let request = self
            .request("PUT", &format!("/v1/meeting-recordings/{id}/chunks/{index}?track={track}"))
            .set("Content-Type", "audio/wav")
            .timeout(Duration::from_secs(120));
        self.finish(request.send_bytes(wav)).map(|_| ())
    }

    /// `POST /v1/meeting-recordings/:id/complete` with the chunk count of each track. The answer `{accepted}` means the server holds
    /// every chunk and has started the meeting, which is when this computer may delete its copy.
    pub fn complete_meeting_recording(
        &self,
        id: &str,
        counts: &std::collections::BTreeMap<String, u32>,
        started_at: i64,
        app: Option<&str>,
        timeline: &[(f64, String)],
    ) -> Result<(), ClientError> {
        let mut body = json!({ "counts": counts, "startedAt": started_at });
        if let Some(app) = app {
            body["app"] = json!(app);
        }
        if !timeline.is_empty() {
            body["speaker_timeline"] = json!(timeline.iter().map(|(t, name)| json!({ "t": t, "name": name })).collect::<Vec<_>>());
        }
        let answer: serde_json::Value = self.post(&format!("/v1/meeting-recordings/{id}/complete"), body)?;
        match answer.get("accepted").and_then(|a| a.as_str()) {
            Some(accepted) if accepted.eq_ignore_ascii_case(id) => Ok(()),
            _ => Err(ClientError::Decode("the server did not answer accepted".into())),
        }
    }

    /// `POST /v1/meetings/stop`.
    pub fn stop_meeting(&self) -> Result<(), ClientError> {
        self.action("/v1/meetings/stop")
    }

    /// `GET /v1/settings/speech-models`.
    pub fn speech_models(&self) -> Result<crate::speech_models::ModelsState, ClientError> {
        self.get("/v1/settings/speech-models")
    }

    /// `POST /v1/settings/speech-models/<verb>`. `with_body` is false for a call with no id, which sends an empty object.
    pub fn speech_models_post(&self, verb: &str, body: serde_json::Value, with_body: bool) -> Result<crate::speech_models::ModelsState, ClientError> {
        let body = if with_body {
            body
        } else {
            // No id means every model, and the host reads a missing id that way, not a null.
            let mut object = body.as_object().cloned().unwrap_or_default();
            object.remove("id");
            serde_json::Value::Object(object)
        };
        self.post(&format!("/v1/settings/speech-models/{verb}"), body)
    }

    /// `GET /v1/settings/models`: every on-device model grouped by use, as the Mac's Settings > Models lists them.
    pub fn models_page(&self) -> Result<crate::models_page::PageState, ClientError> {
        self.get("/v1/settings/models")
    }

    /// `POST /v1/settings/models/<verb>` with the id of one model. `delete` carries the confirmation the person gave.
    pub fn models_post(&self, verb: &str, id: &str) -> Result<crate::models_page::PageState, ClientError> {
        let body = if verb == "delete" { json!({ "id": id, "confirm": true }) } else { json!({ "id": id }) };
        self.post(&format!("/v1/settings/models/{verb}"), body)
    }

    /// `GET /v1/settings/voices`.
    pub fn voice_voices(&self) -> Result<Vec<crate::voice_page::Voice>, ClientError> {
        #[derive(serde::Deserialize)]
        struct List {
            #[serde(default)]
            voices: Vec<crate::voice_page::Voice>,
        }
        Ok(self.get::<List>("/v1/settings/voices")?.voices)
    }

    /// `POST /v1/settings/voice-preview`: the saved voice speaks one line on the host's server, and the audio comes back to play here.
    pub fn voice_preview(&self) -> Result<crate::voice_page::Preview, ClientError> {
        use base64::Engine;
        let answer: serde_json::Value = self.post("/v1/settings/voice-preview", json!({}))?;
        let wavs = answer
            .get("chunks")
            .and_then(|c| c.as_array())
            .map(|list| {
                list.iter()
                    .filter_map(|c| c.as_str())
                    .filter_map(|c| base64::engine::general_purpose::STANDARD.decode(c).ok())
                    .collect()
            })
            .unwrap_or_default();
        Ok(crate::voice_page::Preview {
            ok: answer.get("ok").and_then(|v| v.as_bool()).unwrap_or(false),
            message: answer.get("message").and_then(|v| v.as_str()).unwrap_or_default().to_string(),
            wavs,
        })
    }

    fn words(answer: serde_json::Value) -> Vec<crate::voice_page::Word> {
        answer.get("words").and_then(|w| serde_json::from_value(w.clone()).ok()).unwrap_or_default()
    }

    /// `GET /v1/voice/words`.
    pub fn word_list(&self) -> Result<Vec<crate::voice_page::Word>, ClientError> {
        Ok(Self::words(self.get("/v1/voice/words")?))
    }

    /// `POST /v1/voice/words`.
    pub fn word_add(&self, term: &str, misheard: &[String]) -> Result<Vec<crate::voice_page::Word>, ClientError> {
        Ok(Self::words(self.post("/v1/voice/words", json!({ "term": term, "misheard": misheard }))?))
    }

    /// `PATCH /v1/voice/words/:id`.
    pub fn word_update(&self, id: &str, term: &str, misheard: &[String]) -> Result<Vec<crate::voice_page::Word>, ClientError> {
        Ok(Self::words(self.patch(&format!("/v1/voice/words/{}", path_segment(id)), json!({ "term": term, "misheard": misheard }))?))
    }

    /// `DELETE /v1/voice/words/:id`.
    pub fn word_remove(&self, id: &str) -> Result<Vec<crate::voice_page::Word>, ClientError> {
        Ok(Self::words(self.delete(&format!("/v1/voice/words/{}", path_segment(id)))?))
    }

    /// `GET /v1/settings/telegram`: the bot's state. The token is never in it.
    pub fn telegram_state(&self) -> Result<crate::telegram::TelegramState, ClientError> {
        self.get("/v1/settings/telegram")
    }

    /// `PUT /v1/settings/telegram/token`. An empty token removes it.
    pub fn telegram_token(&self, token: &str) -> Result<crate::telegram::TelegramState, ClientError> {
        self.put("/v1/settings/telegram/token", json!({ "token": token }))
    }

    /// `POST /v1/settings/telegram/test`: whether the saved token reaches a bot, and the words to show.
    pub fn telegram_test(&self) -> Result<(bool, String), ClientError> {
        let answer: serde_json::Value = self.post("/v1/settings/telegram/test", json!({}))?;
        Ok((
            answer.get("ok").and_then(|v| v.as_bool()).unwrap_or(false),
            answer.get("message").and_then(|v| v.as_str()).unwrap_or_default().to_string(),
        ))
    }

    /// `POST /v1/settings/telegram/pending/:id/allow` or `/deny`.
    pub fn telegram_decide(&self, id: i64, allow: bool) -> Result<crate::telegram::TelegramState, ClientError> {
        let verb = if allow { "allow" } else { "deny" };
        self.post(&format!("/v1/settings/telegram/pending/{id}/{verb}"), json!({}))
    }

    /// `POST /v1/settings/telegram/users`.
    pub fn telegram_add_user(&self, id: i64) -> Result<crate::telegram::TelegramState, ClientError> {
        self.post("/v1/settings/telegram/users", json!({ "id": id }))
    }

    /// `DELETE /v1/settings/telegram/users/:id`.
    pub fn telegram_remove_user(&self, id: i64) -> Result<crate::telegram::TelegramState, ClientError> {
        self.delete(&format!("/v1/settings/telegram/users/{id}"))
    }

    /// `GET /v1/settings/file`: where `config.json` is on the host's computer.
    pub fn settings_file(&self) -> Result<String, ClientError> {
        let answer: serde_json::Value = self.get("/v1/settings/file")?;
        answer
            .get("path")
            .and_then(|p| p.as_str())
            .map(str::to_string)
            .ok_or_else(|| ClientError::Decode("the answer has no path".into()))
    }

    /// `GET /v1/automations/file`: where `automations.json` is on the host's machine.
    pub fn automations_file(&self) -> Result<crate::automation_editor::AutomationFile, ClientError> {
        self.get("/v1/automations/file")
    }

    /// `GET /v1/automations` as the host sent it, for the read-only JSON view.
    pub fn automations_raw(&self) -> Result<serde_json::Value, ClientError> {
        self.get("/v1/automations")
    }

    /// `POST /v1/automations/:id/approve`. Only the app on the server's own computer may call it.
    pub fn approve_automation(&self, id: &str) -> Result<(), ClientError> {
        self.action_id("/v1/automations", id, "approve")
    }

    /// `POST /v1/automations/:id/reject`. Only the app on the server's own computer may call it.
    pub fn reject_automation(&self, id: &str) -> Result<(), ClientError> {
        self.action_id("/v1/automations", id, "reject")
    }

    /// `GET /v1/settings/permissions`: the server process's own folder permissions. Only the app on the server's own computer may call it.
    /// A server that has none (Linux, Windows) answers an empty list.
    pub fn server_permissions(&self) -> Result<Vec<crate::models::ServerPermission>, ClientError> {
        Ok(self.get::<crate::models::ServerPermissionList>("/v1/settings/permissions")?.permissions)
    }

    // Bubbles

    /// `POST /v1/bubbles/:id/actions/:action`: presses one button of a bubble. The host runs it once.
    pub fn press_bubble(&self, bubble: &str, action: &str) -> Result<(), ClientError> {
        self.action(&format!("/v1/bubbles/{}/actions/{}", path_segment(bubble), path_segment(action)))
    }

    pub fn bubbles(&self) -> Result<Vec<Bubble>, ClientError> {
        Ok(self.get::<BubbleList>("/v1/bubbles")?.bubbles)
    }

    // Chat

    /// The chat the host has open. With a cursor from an earlier read, only the messages that changed since. `agent` names a pet's
    /// chat with `agentId`, and `None` asks for agent 1's as before.
    pub fn chat(&self, after: Option<(i64, &str)>, agent: Option<&str>) -> Result<ChatSnapshot, ClientError> {
        let path = match after {
            Some((seq, epoch)) => format!("/v1/chat/current?after={seq}&epoch={epoch}"),
            None => "/v1/chat/current".to_string(),
        };
        self.get(&with_agent(path, agent))
    }

    /// The agent the chat uses and the agents the host found installed, read from the chat the host has open.
    pub fn agent_options(&self) -> Result<AgentOptions, ClientError> {
        let value: serde_json::Value = self.get("/v1/chat/current")?;
        Ok(AgentOptions::from_chat(&value))
    }

    /// `POST /v1/chat/runtime` with `install`: the host downloads the runtime once, then sends the waiting message again. Only a desktop app
    /// paired with the host may ask for it.
    pub fn install_runtime(&self) -> Result<(), ClientError> {
        self.post::<serde_json::Value>("/v1/chat/runtime", json!({ "action": "install" }))
            .map(|_| ())
    }

    /// `POST /v1/chat/runtime` with `decline`: the chat stops waiting for the download.
    pub fn decline_runtime(&self) -> Result<(), ClientError> {
        self.post::<serde_json::Value>("/v1/chat/runtime", json!({ "action": "decline" }))
            .map(|_| ())
    }

    /// `PATCH /v1/chat/options`: the chat runs with this agent from now on. The host refuses while a turn runs.
    pub fn set_agent(&self, id: &str) -> Result<(), ClientError> {
        self.patch::<serde_json::Value>("/v1/chat/options", json!({ "agent": id }))
            .map(|_| ())
    }

    /// `client_id` is a UUID made for this message, so a resend after a lost answer creates one message. `upload_ids` are files
    /// `upload` stored on the host for it.
    pub fn send_message(
        &self,
        text: &str,
        client_id: &str,
        upload_ids: &[String],
        agent: Option<&str>,
    ) -> Result<SendResult, ClientError> {
        self.send_reply(text, client_id, upload_ids, agent, None)
    }

    /// As `send_message`, with the message it answers.
    pub fn send_reply(
        &self,
        text: &str,
        client_id: &str,
        upload_ids: &[String],
        agent: Option<&str>,
        reply: Option<&crate::chat::ReplyTo>,
    ) -> Result<SendResult, ClientError> {
        let outgoing = crate::chat::Outgoing {
            client_id: client_id.to_string(),
            text: text.to_string(),
            upload_ids: upload_ids.to_vec(),
            reply: reply.cloned(),
            spoken: false,
        };
        self.send_outgoing(&outgoing, agent)
    }

    /// `POST /v1/chat/current/messages` with what `ChatModel` made, including `spoken` for a message said aloud.
    pub fn send_outgoing(&self, outgoing: &crate::chat::Outgoing, agent: Option<&str>) -> Result<SendResult, ClientError> {
        let mut body = outgoing.body();
        if let Some(agent) = agent {
            body["agentId"] = json!(agent);
        }
        self.post(&with_agent("/v1/chat/current/messages".to_string(), agent), body)
    }

    /// `POST /v1/uploads`: one file as the raw body, up to 20 MiB. The answer's id goes into `send_message`.
    pub fn upload(&self, name: &str, bytes: &[u8]) -> Result<String, ClientError> {
        let request = self
            .request("POST", "/v1/uploads")
            .set("Content-Type", "application/octet-stream")
            .set("X-File-Name", &crate::chat::upload_header_name(name))
            .timeout(Duration::from_secs(120));
        let answer: serde_json::Value = Self::decode(self.finish(request.send_bytes(bytes))?)?;
        answer
            .get("id")
            .and_then(|id| id.as_str())
            .map(str::to_string)
            .ok_or_else(|| ClientError::Decode("the upload has no id".into()))
    }

    /// `GET /v1/chat/current` as the host sent it, for the options popover. `agent` is the pet whose chat is on screen, `None` for the first.
    pub fn chat_state(&self, agent: Option<&str>) -> Result<serde_json::Value, ClientError> {
        self.get(&with_agent("/v1/chat/current".to_string(), agent))
    }

    /// `PATCH /v1/chat/options` with one choice: `{agent}`, `{model}`, `{folder}`, `{no_project}` or `{mode}`.
    pub fn patch_chat_options(&self, change: &serde_json::Value, agent: Option<&str>) -> Result<(), ClientError> {
        self.patch::<serde_json::Value>(&with_agent("/v1/chat/options".to_string(), agent), change.clone())
            .map(|_| ())
    }

    /// `POST /v1/chat/approvals/:id`: allows or denies a tool call that waits.
    pub fn decide_approval(&self, id: &str, allow: bool, agent: Option<&str>) -> Result<(), ClientError> {
        let mut body = json!({ "allow": allow });
        if let Some(agent) = agent {
            body["agentId"] = json!(agent);
        }
        self.post::<serde_json::Value>(&with_agent(format!("/v1/chat/approvals/{}", path_segment(id)), agent), body)
            .map(|_| ())
    }

    /// `POST /v1/chat/forms/:id`: sets the answers of a question that waits. A `None` value clears the answer.
    pub fn answer_form(&self, id: &str, answers: &[(String, Option<FormAnswer>)], agent: Option<&str>) -> Result<(), ClientError> {
        self.post::<serde_json::Value>(&with_agent(format!("/v1/chat/forms/{}", path_segment(id)), agent), crate::forms::answers_body(answers))
            .map(|_| ())
    }

    /// `POST /v1/chat/forms/:id/submit`: sets the answers, then sends the form to the agent.
    pub fn submit_form(&self, id: &str, answers: &[(String, Option<FormAnswer>)], agent: Option<&str>) -> Result<(), ClientError> {
        self.post::<serde_json::Value>(&with_agent(format!("/v1/chat/forms/{}/submit", path_segment(id)), agent), crate::forms::answers_body(answers))
            .map(|_| ())
    }

    /// `POST /v1/chat/forms/:id/skip`: dismisses a question without an answer.
    pub fn skip_form(&self, id: &str, agent: Option<&str>) -> Result<(), ClientError> {
        self.post::<serde_json::Value>(&with_agent(format!("/v1/chat/forms/{}/skip", path_segment(id)), agent), json!({}))
            .map(|_| ())
    }

    pub fn stop_chat(&self, agent: Option<&str>) -> Result<(), ClientError> {
        let body = match agent {
            Some(agent) => json!({ "agentId": agent }),
            None => json!({}),
        };
        self.post::<serde_json::Value>(&with_agent("/v1/chat/current/stop".to_string(), agent), body)
            .map(|_| ())
    }

    /// `POST /v1/chat/background/:id/stop`: stops one agent, shell, monitor, workflow or job of the chat. The new list arrives with the
    /// next chat read.
    pub fn stop_background(&self, agent: Option<&str>, id: &str) -> Result<(), ClientError> {
        self.post::<serde_json::Value>(
            &with_agent(format!("/v1/chat/background/{}/stop", path_segment(id)), agent),
            Self::agent_body(agent),
        )
        .map(|_| ())
    }

    /// `POST /v1/chat/background/clear`: removes the finished items from the list.
    pub fn clear_finished_background(&self, agent: Option<&str>) -> Result<(), ClientError> {
        self.post::<serde_json::Value>(&with_agent("/v1/chat/background/clear".to_string(), agent), Self::agent_body(agent))
            .map(|_| ())
    }

    fn agent_body(agent: Option<&str>) -> serde_json::Value {
        match agent {
            Some(agent) => json!({ "agentId": agent }),
            None => json!({}),
        }
    }

    // Settings pages (docs/protocol.md, "Routes for the desktop app")

    /// `GET /v1/settings`: the phone's keys and the sections the Mac's Settings pages edit.
    pub fn settings(&self) -> Result<serde_json::Value, ClientError> {
        self.get("/v1/settings")
    }

    /// `PATCH /v1/settings` with a merge patch. The answer is the whole settings object after the change.
    pub fn patch_settings(
        &self,
        patch: &serde_json::Value,
    ) -> Result<serde_json::Value, ClientError> {
        self.patch("/v1/settings", patch.clone())
    }

    /// `PUT /v1/settings/voice-key`. An empty key removes the stored one. The answer says whether a key is stored.
    pub fn put_voice_key(&self, key: &str) -> Result<bool, ClientError> {
        let answer: serde_json::Value = self.put("/v1/settings/voice-key", json!({ "key": key }))?;
        Ok(answer
            .get("key_set")
            .and_then(|v| v.as_bool())
            .unwrap_or(false))
    }

    /// `GET /v1/api-keys`: the saved keys (ids and titles, never a value) and each feature's choice. Desktop only.
    pub fn api_keys(&self) -> Result<crate::api_keys::KeyList, ClientError> {
        self.get("/v1/api-keys")
    }

    /// `POST /v1/api-keys`: saves a key in the server's secret store and, with `feature`, selects it for that feature.
    pub fn add_api_key(&self, title: &str, value: &str, feature: Option<&str>) -> Result<crate::api_keys::KeyList, ClientError> {
        let mut body = json!({ "title": title, "value": value });
        if let Some(feature) = feature {
            body["use"] = json!(feature);
        }
        self.post("/v1/api-keys", body)
    }

    /// `PATCH /v1/api-keys/:id`.
    pub fn rename_api_key(&self, id: &str, title: &str) -> Result<crate::api_keys::KeyList, ClientError> {
        self.patch(&format!("/v1/api-keys/{}", path_segment(id)), json!({ "title": title }))
    }

    /// `PUT /v1/api-keys/:id/value`: every feature that uses the key takes the new value at its next request.
    pub fn replace_api_key(&self, id: &str, value: &str) -> Result<crate::api_keys::KeyList, ClientError> {
        self.put(&format!("/v1/api-keys/{}/value", path_segment(id)), json!({ "value": value }))
    }

    /// `DELETE /v1/api-keys/:id`: the answer lists the features that lost the key in `affected`.
    pub fn remove_api_key(&self, id: &str) -> Result<crate::api_keys::KeyList, ClientError> {
        self.delete(&format!("/v1/api-keys/{}", path_segment(id)))
    }

    /// `PUT /v1/api-keys/selected/:use`: picks the key for a feature, or none.
    pub fn select_api_key(&self, feature: &str, id: Option<&str>) -> Result<crate::api_keys::KeyList, ClientError> {
        self.put(&format!("/v1/api-keys/selected/{}", path_segment(feature)), json!({ "id": id }))
    }

    /// `GET /v1/settings/agent-setup`: Claude Code, the built-in agent and the agent programs of the server's computer. Desktop only.
    pub fn agent_setup(&self) -> Result<crate::agent_setup::AgentSetup, ClientError> {
        self.get("/v1/settings/agent-setup")
    }

    /// A button of those groups. The routes of the agent setup answer the state themselves. The built-in agent's download and
    /// provider, the OpenAI method and the programs answer something smaller, so the state is read again.
    pub fn agent_setup_action(&self, action: &crate::agent_setup::SetupAction) -> Result<crate::agent_setup::AgentSetup, ClientError> {
        use crate::agent_setup::SetupAction as A;
        const BASE: &str = "/v1/settings/agent-setup";
        let other = |answer: Result<serde_json::Value, ClientError>| answer.and_then(|_| self.agent_setup());
        match action {
            A::ClaudeDownload => self.post(&format!("{BASE}/claude/download"), json!({})),
            A::ClaudeCancelDownload => self.delete(&format!("{BASE}/claude/download")),
            A::ClaudeSignIn => self.claude_sign_in_with(self.relays()),
            A::ClaudeCancelSignIn => {
                crate::sign_in_relay::stop_active(crate::sign_in_relay::Kind::Claude);
                self.delete(&format!("{BASE}/claude/sign-in"))
            }
            A::ClaudeSignOut => self.post(&format!("{BASE}/claude/sign-out"), json!({})),
            A::ChatGptSignIn => self.chatgpt_sign_in_with(self.relays()),
            A::ChatGptCancelSignIn => {
                crate::sign_in_relay::stop_active(crate::sign_in_relay::Kind::ChatGpt);
                self.delete(&format!("{BASE}/chatgpt/sign-in"))
            }
            A::ChatGptSignOut => self.post(&format!("{BASE}/chatgpt/sign-out"), json!({})),
            A::BuiltinDownload => other(self.post("/v1/onboarding/builtin-agent/install", json!({}))),
            A::Provider(provider) => other(self.put("/v1/onboarding/builtin-agent/key", json!({ "provider": provider }))),
            A::OpenAiAuth(method) => other(self.patch("/v1/settings", json!({ "chat": { "builtinOpenAIAuth": method } }))),
            A::Program { id, program } => other(self.put("/v1/settings/agent-programs", json!({ "id": id, "program": program }))),
        }
    }

    /// The ChatGPT sign-in. With the server on another computer the app listens on `localhost:1455`, the one address OpenAI accepts,
    /// sends it as `redirect`, opens the address the host answers and posts the browser's return to `POST /v1/redirects/:id`. The host
    /// exchanges the code, so the credential stays on the server.
    pub(crate) fn chatgpt_sign_in_with(&self, relay: bool) -> Result<crate::agent_setup::AgentSetup, ClientError> {
        use crate::sign_in_relay::{Kind, Relay, CHATGPT_PATH, CHATGPT_PORT};
        let relay = if relay {
            Some(Self::bind_fixed(Kind::ChatGpt, CHATGPT_PORT, CHATGPT_PATH, "OpenAI's sign-in")?)
        } else {
            None
        };
        let body = match &relay {
            Some(relay) => json!({ "redirect": relay.redirect() }),
            None => json!({}),
        };
        let answer: crate::agent_setup::AgentSetup = self.post("/v1/settings/agent-setup/chatgpt/sign-in", body)?;
        // A host that did not take the address (an older one) sent no id, and the listener closes.
        let relay: Option<Relay> = relay;
        self.hand_over_as(Kind::ChatGpt, relay, answer.redirect_id.clone(), answer.url.as_deref());
        Ok(answer)
    }

    /// The Claude sign-in. The server runs Claude Code and reads the address it prints. With the server on another computer the app
    /// asks for a relay (`relay: true`), and when the host names the `port` and `path` Claude Code listens on, the app listens on that
    /// port too and opens the address. When no address can be relayed the host has ended the sign-in and says why
    /// (`relay_unavailable`). A port that is busy here ends it the same way.
    pub(crate) fn claude_sign_in_with(&self, relay: bool) -> Result<crate::agent_setup::AgentSetup, ClientError> {
        use crate::sign_in_relay::{Kind, Relay};
        const PATH: &str = "/v1/settings/agent-setup/claude/sign-in";
        if !relay {
            return self.post(PATH, json!({}));
        }
        crate::sign_in_relay::stop_active(Kind::Claude);
        let request = self.request("POST", PATH).timeout(Duration::from_secs(60));
        let mut answer: crate::agent_setup::AgentSetup = Self::decode(self.finish(request.send_json(json!({ "relay": true })))?)?;
        let (Some(id), Some(port), Some(path)) = (answer.redirect_id.clone(), answer.port, answer.path.clone()) else {
            return Ok(answer);
        };
        match Self::bind_fixed(Kind::Claude, port, &path, "Claude's sign-in") {
            Ok(relay) => {
                let relay: Relay = relay;
                self.hand_over_as(Kind::Claude, Some(relay), Some(id), answer.url.as_deref());
                Ok(answer)
            }
            Err(_) => {
                // The sign-in cannot finish here, so it is ended on the server and the row says why.
                let mut ended: crate::agent_setup::AgentSetup = self.delete("/v1/settings/agent-setup/claude/sign-in")?;
                ended.relay_unavailable = Some(format!("this computer could not listen on port {port}"));
                answer = ended;
                Ok(answer)
            }
        }
    }

    /// Listens on `port` of this computer for a sign-in whose return address is fixed. The earlier relay of the same sign-in is stopped
    /// first, and a port it still holds is waited for a moment. A busy port is a sentence that names this computer.
    fn bind_fixed(kind: crate::sign_in_relay::Kind, port: u16, path: &str, who: &str) -> Result<crate::sign_in_relay::Relay, ClientError> {
        crate::sign_in_relay::stop_active(kind);
        let mut last = None;
        for _ in 0..10 {
            match crate::sign_in_relay::Relay::bind_on(port, path, "localhost") {
                Ok(relay) => return Ok(relay),
                Err(e) if e.kind() == std::io::ErrorKind::AddrInUse => {
                    last = Some(e);
                    std::thread::sleep(Duration::from_millis(50));
                }
                Err(e) => {
                    last = Some(e);
                    break;
                }
            }
        }
        let why = last.map(|e| e.to_string()).unwrap_or_default();
        Err(ClientError::Transport(format!(
            "This computer could not listen on port {port}, where {who} returns to. Close the program that uses it and try again. ({why})"
        )))
    }

    /// `hand_over` for a sign-in of Settings, General: the relay is the current one of its kind, so Cancel or the next try stops it.
    fn hand_over_as(&self, kind: crate::sign_in_relay::Kind, relay: Option<crate::sign_in_relay::Relay>, redirect_id: Option<String>, authorize_url: Option<&str>) {
        let (Some(relay), Some(id), Some(url)) = (relay, redirect_id, authorize_url) else {
            return;
        };
        let client = Client::with_trust(&self.base, self.token.clone(), self.trust.clone());
        let path = format!("/v1/redirects/{}", path_segment(&id));
        crate::sign_in_relay::replace_active(kind, &relay.stopper());
        relay.spawn(url, crate::sign_in_relay::WAIT, move |callback| {
            let _ = client.post::<serde_json::Value>(&path, json!({ "url": callback }));
        });
    }

    /// `GET /v1/devices`: the paired devices and the state of each one's Screen text switch. Desktop only.
    pub fn devices(&self) -> Result<Vec<crate::devices::Device>, ClientError> {
        Ok(self.get::<crate::devices::DeviceList>("/v1/devices")?.devices)
    }

    /// `PUT /v1/devices/:id/screen`: turns Screen text on or off for one device. The answer is the state the host now holds.
    pub fn set_device_screen(&self, id: &str, enabled: bool) -> Result<bool, ClientError> {
        let answer: serde_json::Value = self.put(
            &format!("/v1/devices/{}/screen", path_segment(id)),
            json!({ "enabled": enabled }),
        )?;
        Ok(answer
            .get("screen")
            .and_then(|v| v.as_bool())
            .unwrap_or(enabled))
    }

    pub fn prompts(&self) -> Result<Vec<crate::prompts::Prompt>, ClientError> {
        Ok(self
            .get::<crate::prompts::PromptList>("/v1/prompts")?
            .prompts)
    }

    /// `PUT /v1/prompts/:id`.
    pub fn save_prompt(&self, id: &str, text: &str) -> Result<crate::prompts::Prompt, ClientError> {
        self.put(&format!("/v1/prompts/{}", path_segment(id)), json!({ "text": text }))
    }

    /// `POST /v1/prompts/:id/reset`: back to the default text.
    pub fn reset_prompt(&self, id: &str) -> Result<crate::prompts::Prompt, ClientError> {
        self.post(&format!("/v1/prompts/{}/reset", path_segment(id)), json!({}))
    }

    /// `POST /v1/prompts/:id/keep`: keep the person's text and drop the newer default.
    pub fn keep_prompt(&self, id: &str) -> Result<crate::prompts::Prompt, ClientError> {
        self.post(&format!("/v1/prompts/{}/keep", path_segment(id)), json!({}))
    }

    pub fn writing_rules(&self) -> Result<Vec<crate::writing_style::Rule>, ClientError> {
        Ok(self
            .get::<crate::writing_style::RuleList>("/v1/writing-style")?
            .rules)
    }

    /// `GET /v1/writing-style/drafts`: the latest runs of the reply shortcut.
    pub fn writing_drafts(&self) -> Result<crate::writing_style::DraftList, ClientError> {
        self.get("/v1/writing-style/drafts")
    }

    /// `GET /v1/settings/screen`: why the last capture was skipped and the latest desktop actions.
    pub fn screen_extras(&self) -> Result<crate::screen::Extras, ClientError> {
        self.get("/v1/settings/screen")
    }

    /// `GET /v1/screen/apps`: the apps capture has stored text of.
    pub fn screen_apps(&self) -> Result<Vec<crate::screen::SeenApp>, ClientError> {
        #[derive(serde::Deserialize)]
        struct Apps {
            #[serde(default)]
            apps: Vec<crate::screen::SeenApp>,
        }
        Ok(self.get::<Apps>("/v1/screen/apps")?.apps)
    }

    /// `POST /v1/writing-style`.
    pub fn add_writing_rule(
        &self,
        text: &str,
        scope: &str,
        scope_name: Option<&str>,
    ) -> Result<crate::writing_style::Rule, ClientError> {
        let mut body = json!({ "text": text, "scope": scope });
        if let Some(name) = scope_name {
            body["scope_name"] = json!(name);
        }
        self.post("/v1/writing-style", body)
    }

    /// `PATCH /v1/writing-style/:id` with the text, the switch or both.
    pub fn edit_writing_rule(
        &self,
        id: &str,
        text: Option<&str>,
        enabled: Option<bool>,
    ) -> Result<crate::writing_style::Rule, ClientError> {
        let mut body = json!({});
        if let Some(text) = text {
            body["text"] = json!(text);
        }
        if let Some(enabled) = enabled {
            body["enabled"] = json!(enabled);
        }
        self.patch(&format!("/v1/writing-style/{}", path_segment(id)), body)
    }

    pub fn delete_writing_rule(&self, id: &str) -> Result<(), ClientError> {
        self.delete::<serde_json::Value>(&format!("/v1/writing-style/{}", path_segment(id)))
            .map(|_| ())
    }

    /// `GET /v1/composio`. `refresh` reads the apps from Composio again.
    pub fn composio(&self, refresh: bool) -> Result<crate::connections::Status, ClientError> {
        self.get(if refresh {
            "/v1/composio?refresh=1"
        } else {
            "/v1/composio"
        })
    }

    /// `PUT /v1/composio/key`: signs in with a Composio API key.
    pub fn composio_key(&self, key: &str) -> Result<crate::connections::Status, ClientError> {
        self.put("/v1/composio/key", json!({ "key": key }))
    }

    /// `DELETE /v1/composio`.
    pub fn composio_sign_out(&self) -> Result<crate::connections::Status, ClientError> {
        self.delete("/v1/composio")
    }

    /// Whether a sign-in needs the relay: the server is not on this computer, so the browser's return must be caught here.
    fn relays(&self) -> bool {
        crate::sign_in_relay::should_relay(&self.base)
    }

    /// The listener of one relayed sign-in, bound before the request so that the request can carry its address as `redirect`.
    fn bind_relay(relay: bool) -> Result<Option<crate::sign_in_relay::Relay>, ClientError> {
        if !relay {
            return Ok(None);
        }
        crate::sign_in_relay::Relay::bind()
            .map(Some)
            .map_err(|e| ClientError::Transport(format!("This computer could not listen for the browser: {e}")))
    }

    /// Starts waiting for the browser's return when the host answered with a `redirect_id`. The callback goes to
    /// `POST /v1/redirects/:id` with the same server, token and pinned certificate. The address holds the one-time code, so nothing here
    /// logs it or keeps an error that names it. A host that sent no id gets no listener, and the one bound for it closes.
    fn hand_over(&self, relay: Option<crate::sign_in_relay::Relay>, redirect_id: Option<String>, authorize_url: Option<&str>) {
        let (Some(relay), Some(id), Some(url)) = (relay, redirect_id, authorize_url) else {
            return;
        };
        let client = Client::with_trust(&self.base, self.token.clone(), self.trust.clone());
        let path = format!("/v1/redirects/{}", path_segment(&id));
        relay.spawn(url, crate::sign_in_relay::WAIT, move |callback| {
            let _ = client.post::<serde_json::Value>(&path, json!({ "url": callback }));
        });
    }

    /// `POST /v1/composio/sign-in`: starts the browser sign-in on the host and answers the Composio page to open. The host finishes the
    /// sign-in when Composio sends the browser back, and `GET /v1/composio` then says `signed_in`. With the server on another computer
    /// this app catches the browser's return itself and passes it to the host (`sign_in_relay`).
    pub fn composio_sign_in(&self) -> Result<String, ClientError> {
        self.composio_sign_in_with(self.relays())
    }

    pub(crate) fn composio_sign_in_with(&self, relay: bool) -> Result<String, ClientError> {
        #[derive(serde::Deserialize)]
        struct Started {
            url: Option<String>,
            redirect_id: Option<String>,
        }
        let relay = Self::bind_relay(relay)?;
        let body = match &relay {
            Some(relay) => json!({ "redirect": relay.redirect() }),
            None => json!({}),
        };
        let request = self.request("POST", "/v1/composio/sign-in").timeout(Duration::from_secs(60));
        let started: Started = Self::decode(self.finish(request.send_json(body))?)?;
        let url = started.url.ok_or_else(|| ClientError::Decode("the host sent no address".into()))?;
        self.hand_over(relay, started.redirect_id, Some(&url));
        Ok(url)
    }

    /// `DELETE /v1/composio/sign-in`: ends the sign-in that waits for the browser, so Connect can be pressed again.
    pub fn composio_cancel_sign_in(&self) -> Result<(), ClientError> {
        self.delete::<serde_json::Value>("/v1/composio/sign-in").map(|_| ())
    }

    /// `POST /v1/composio/apps/:slug/connect`: the address where the person approves the connection, or `connected` when Composio already
    /// has an active account for the app.
    pub fn composio_connect(&self, slug: &str) -> Result<crate::connections::ConnectAnswer, ClientError> {
        let answer: crate::connections::ConnectAnswer = self.post(
            &format!("/v1/composio/apps/{}/connect", path_segment(slug)),
            json!({}),
        )?;
        if answer.url.is_none() && !answer.connected {
            return Err(ClientError::Decode("the host sent no address".into()));
        }
        Ok(answer)
    }

    /// `GET /v1/composio/catalog`: the picked apps by category.
    pub fn composio_catalog(&self) -> Result<crate::connections::Catalog, ClientError> {
        self.get("/v1/composio/catalog")
    }

    /// `GET /v1/composio/search?q=`: up to 50 apps of the whole catalogue that match, best first.
    pub fn composio_search(&self, query: &str) -> Result<Vec<crate::connections::CatalogApp>, ClientError> {
        #[derive(serde::Deserialize)]
        struct Found {
            #[serde(default)]
            apps: Vec<crate::connections::CatalogApp>,
        }
        let found: Found = self.get(&format!("/v1/composio/search?q={}", path_segment(query)))?;
        Ok(found.apps)
    }

    pub fn composio_disconnect(
        &self,
        slug: &str,
    ) -> Result<crate::connections::Status, ClientError> {
        self.post(
            &format!("/v1/composio/apps/{}/disconnect", path_segment(slug)),
            json!({}),
        )
    }

    /// `GET /v1/connections`: the connections made straight to a server, direct apps and custom servers, with no secret in them. With
    /// `check`, the host also tries each custom server and lists why one cannot be reached.
    pub fn connections(&self, check: bool) -> Result<crate::connections::ConnectionList, ClientError> {
        self.get(if check { "/v1/connections?check=1" } else { "/v1/connections" })
    }

    /// `POST /v1/connections/apps/:slug/connect`: starts a direct app's browser sign-in. The host listens for the redirect and finishes
    /// the sign-in itself. The answer is the page to open and the sign-in's id, or `connected` when the app already is.
    pub fn connections_connect(&self, slug: &str) -> Result<crate::connections::ConnectAnswer, ClientError> {
        self.connections_connect_with(slug, self.relays())
    }

    pub(crate) fn connections_connect_with(&self, slug: &str, relay: bool) -> Result<crate::connections::ConnectAnswer, ClientError> {
        #[derive(serde::Deserialize)]
        struct Started {
            #[serde(flatten)]
            answer: crate::connections::ConnectAnswer,
            redirect_id: Option<String>,
        }
        let relay = Self::bind_relay(relay)?;
        let body = match &relay {
            Some(relay) => json!({ "redirect": relay.redirect() }),
            None => json!({}),
        };
        let request = self.request("POST", &format!("/v1/connections/apps/{}/connect", path_segment(slug))).timeout(Duration::from_secs(60));
        let started: Started = Self::decode(self.finish(request.send_json(body))?)?;
        let answer = started.answer;
        if !answer.connected && (answer.url.is_none() || answer.sign_in.is_none()) {
            return Err(ClientError::Decode("the host sent no address".into()));
        }
        self.hand_over(relay, started.redirect_id, answer.url.as_deref());
        Ok(answer)
    }

    /// `GET /v1/connections/sign-ins/:id`: how a sign-in the host drives is going.
    pub fn connections_sign_in(&self, id: &str) -> Result<crate::connections::SignInState, ClientError> {
        self.get(&format!("/v1/connections/sign-ins/{}", path_segment(id)))
    }

    /// `DELETE /v1/connections/sign-ins/:id`: stops waiting for the browser.
    pub fn connections_cancel_sign_in(&self, id: &str) -> Result<(), ClientError> {
        self.delete::<serde_json::Value>(&format!("/v1/connections/sign-ins/{}", path_segment(id))).map(|_| ())
    }

    /// `DELETE /v1/connections/:id`: the host revokes the sign-in, deletes its secret and removes the record.
    pub fn connections_remove(&self, id: &str) -> Result<crate::connections::ConnectionList, ClientError> {
        self.delete(&format!("/v1/connections/{}", path_segment(id)))
    }

    /// `PATCH /v1/connections/:id`: turns a connection on or off.
    pub fn connections_enable(&self, id: &str, enabled: bool) -> Result<crate::connections::ConnectionList, ClientError> {
        self.patch(&format!("/v1/connections/{}", path_segment(id)), json!({ "enabled": enabled }))
    }

    /// `POST /v1/connections/custom/test`: connects to a custom server that is not saved yet and lists its tools. A local command runs
    /// only when the draft says `confirmed`.
    pub fn connections_test(&self, draft: &serde_json::Value) -> Result<Vec<crate::connections::Tool>, ClientError> {
        #[derive(serde::Deserialize)]
        struct Found {
            #[serde(default)]
            tools: Vec<crate::connections::Tool>,
        }
        let request = self.request("POST", "/v1/connections/custom/test").timeout(Duration::from_secs(60));
        let found: Found = Self::decode(self.finish(request.send_json(draft.clone()))?)?;
        Ok(found.tools)
    }

    /// `POST /v1/connections/custom`: saves a custom server. Secret values go to the host's secret store.
    pub fn connections_add(&self, draft: &serde_json::Value) -> Result<crate::connections::AddAnswer, ClientError> {
        self.connections_add_with(draft, self.relays())
    }

    pub(crate) fn connections_add_with(&self, draft: &serde_json::Value, relay: bool) -> Result<crate::connections::AddAnswer, ClientError> {
        #[derive(serde::Deserialize)]
        struct Added {
            #[serde(flatten)]
            answer: crate::connections::AddAnswer,
            redirect_id: Option<String>,
        }
        // Only a server with a browser sign-in needs the listener. A token, a header or a command never returns to this computer.
        let browser = draft.get("auth").and_then(|v| v.as_str()) == Some("oauth") && draft.get("url").and_then(|v| v.as_str()).is_some_and(|v| !v.trim().is_empty());
        let relay = Self::bind_relay(relay && browser)?;
        let mut body = draft.clone();
        if let (Some(relay), Some(object)) = (&relay, body.as_object_mut()) {
            object.insert("redirect".into(), json!(relay.redirect()));
        }
        let request = self.request("POST", "/v1/connections/custom").timeout(Duration::from_secs(60));
        let added: Added = Self::decode(self.finish(request.send_json(body))?)?;
        self.hand_over(relay, added.redirect_id, added.answer.url.as_deref());
        Ok(added.answer)
    }

    /// `PUT /v1/connections/custom/:id`: changes a custom server. A blank secret keeps the saved one.
    pub fn connections_update(&self, id: &str, draft: &serde_json::Value) -> Result<crate::connections::Connection, ClientError> {
        #[derive(serde::Deserialize)]
        struct Saved {
            connection: crate::connections::Connection,
        }
        let saved: Saved = self.put(&format!("/v1/connections/custom/{}", path_segment(id)), draft.clone())?;
        Ok(saved.connection)
    }

    /// `GET /v1/memory/pages/:ref`: one page with its facts and links.
    pub fn memory_page(&self, id: &str) -> Result<crate::memory::Page, ClientError> {
        self.get(&format!("/v1/memory/pages/{}", path_segment(id)))
    }

    /// `POST /v1/memory/facts/:ref/pin`.
    pub fn pin_fact(&self, fact_ref: &str, pinned: bool) -> Result<(), ClientError> {
        self.post::<serde_json::Value>(&format!("/v1/memory/facts/{}/pin", path_segment(fact_ref)), json!({ "pinned": pinned })).map(|_| ())
    }

    /// `DELETE /v1/memory/pages/:ref`: forgets the page with its facts and links.
    pub fn forget_memory_page(&self, id: &str) -> Result<(), ClientError> {
        self.delete::<serde_json::Value>(&format!("/v1/memory/pages/{}", path_segment(id))).map(|_| ())
    }

    /// `GET /v1/memory/pages/:ref/details`: the Markdown, the relation, the user's name and the possible duplicates of a page.
    pub fn memory_details(&self, id: &str) -> Result<crate::memory::Details, ClientError> {
        self.get(&format!("/v1/memory/pages/{}/details", path_segment(id)))
    }

    /// `POST /v1/memory/pages/:ref/rename`. On the About me page the name is the user's own.
    pub fn rename_memory_page(&self, id: &str, name: &str) -> Result<(), ClientError> {
        self.post::<serde_json::Value>(&format!("/v1/memory/pages/{}/rename", path_segment(id)), json!({ "name": name })).map(|_| ())
    }

    /// `POST /v1/memory/pages/:ref/merge`: merges the pages into this one.
    pub fn merge_memory_pages(&self, id: &str, pages: &[String]) -> Result<(), ClientError> {
        self.post::<serde_json::Value>(&format!("/v1/memory/pages/{}/merge", path_segment(id)), json!({ "pages": pages })).map(|_| ())
    }

    /// `POST /v1/memory/facts/:ref/edit`.
    pub fn edit_fact(&self, fact_ref: &str, text: &str) -> Result<(), ClientError> {
        self.post::<serde_json::Value>(&format!("/v1/memory/facts/{}/edit", path_segment(fact_ref)), json!({ "text": text })).map(|_| ())
    }

    /// `POST /v1/memory/user/remove`: drops a wrong alias or address from the About me page.
    pub fn remove_from_user(&self, value: &str) -> Result<(), ClientError> {
        self.post::<serde_json::Value>("/v1/memory/user/remove", json!({ "value": value })).map(|_| ())
    }

    /// `POST /v1/memory/cleanup`: what the Mac's "Clean up" would change. Nothing changes until a proposal is approved.
    pub fn memory_cleanup(&self) -> Result<crate::memory::CleanupRun, ClientError> {
        self.post("/v1/memory/cleanup", json!({}))
    }

    /// `POST /v1/memory/cleanup/apply` or `/skip` with the proposal's id. Answers the host's message for an approval.
    pub fn memory_cleanup_answer(&self, id: &str, apply: bool) -> Result<String, ClientError> {
        let path = if apply { "/v1/memory/cleanup/apply" } else { "/v1/memory/cleanup/skip" };
        let v: serde_json::Value = self.post(path, json!({ "id": id }))?;
        Ok(v["message"].as_str().unwrap_or_default().to_string())
    }

    /// `POST /v1/memory/facts`: adds a fact to a memory page (`me` is the person's own). Returns the fact's ref.
    pub fn add_fact(&self, page: &str, text: &str) -> Result<String, ClientError> {
        let answer: serde_json::Value =
            self.post("/v1/memory/facts", json!({ "page": page, "text": text }))?;
        answer
            .get("ref")
            .and_then(|v| v.as_str())
            .map(str::to_string)
            .ok_or_else(|| ClientError::Decode("the host sent no fact ref".into()))
    }

    /// `DELETE /v1/memory/facts/:ref`.
    pub fn forget_fact(&self, fact_ref: &str) -> Result<(), ClientError> {
        self.delete::<serde_json::Value>(&format!("/v1/memory/facts/{}", path_segment(fact_ref)))
            .map(|_| ())
    }

    /// `GET /v1/memory/export`: the Markdown of each page. The screen saves them where the person chooses.
    pub fn export_memory(&self) -> Result<Vec<crate::data_actions::ExportFile>, ClientError> {
        #[derive(serde::Deserialize)]
        struct Files {
            #[serde(default)]
            files: Vec<crate::data_actions::ExportFile>,
        }
        Ok(self.get::<Files>("/v1/memory/export")?.files)
    }

    /// `POST /v1/memory/forget-all`. The host does nothing without `confirm`.
    pub fn forget_all_memory(&self) -> Result<(), ClientError> {
        self.post::<serde_json::Value>("/v1/memory/forget-all", json!({ "confirm": true }))
            .map(|_| ())
    }

    /// `GET /v1/chat/messages/:id/file`: the bytes of a file that was sent with a message.
    pub fn chat_file(&self, message_id: &str) -> Result<Vec<u8>, ClientError> {
        let path = format!("/v1/chat/messages/{}/file", path_segment(message_id));
        let response = self.read(&path)?;
        const CAP: u64 = 64 * 1024 * 1024;
        let mut bytes = Vec::new();
        std::io::Read::read_to_end(&mut std::io::Read::take(response.into_reader(), CAP + 1), &mut bytes)
            .map_err(|e| ClientError::Transport(e.to_string()))?;
        if bytes.len() as u64 > CAP {
            return Err(ClientError::Transport("the file is larger than 64 MiB".to_string()));
        }
        Ok(bytes)
    }

    /// `GET /v1/files/preview?path=`: a file of the server's computer, as the phone reads one. The host refuses keys, `.env` files, files
    /// in `.ironpet`, folders and pictures over `max` bytes, and says why. An image the host cut short is an error too.
    pub fn file_preview(&self, path: &str, max: u64) -> Result<Vec<u8>, ClientError> {
        let response = self.read(&crate::where_is::preview_route(path))?;
        let mut bytes = Vec::new();
        std::io::Read::read_to_end(&mut std::io::Read::take(response.into_reader(), max + 1), &mut bytes)
            .map_err(|e| ClientError::Transport(e.to_string()))?;
        if bytes.len() as u64 > max {
            return Err(ClientError::Api {
                status: 413,
                code: "too_large".to_string(),
                message: format!("The file is larger than {} MB.", max / (1024 * 1024)),
                retry_after: None,
            });
        }
        Ok(bytes)
    }

    /// `GET /v1/journal/apps/icon?id=`: the PNG of an app a journal entry names. An error (404) when the host has no icon for it.
    pub fn journal_app_icon(&self, bundle_id: &str) -> Result<Vec<u8>, ClientError> {
        let path = format!("/v1/journal/apps/icon?id={}", path_segment(bundle_id));
        let response = self.read(&path)?;
        let mut bytes = Vec::new();
        std::io::Read::read_to_end(&mut std::io::Read::take(response.into_reader(), 1024 * 1024), &mut bytes)
            .map_err(|e| ClientError::Transport(e.to_string()))?;
        Ok(bytes)
    }

    /// `POST /v1/journal/:day/regenerate`: writes the day's entry again now. Answers the outcome and the host's reason, if any.
    pub fn regenerate_journal_day(&self, day: &str) -> Result<(String, Option<String>), ClientError> {
        let v: serde_json::Value = self.post(&format!("/v1/journal/{}/regenerate", path_segment(day)), json!({}))?;
        Ok((
            v["outcome"].as_str().unwrap_or_default().to_string(),
            v["message"].as_str().map(str::to_string),
        ))
    }

    /// `POST /v1/journal/clear`.
    pub fn clear_journal(&self) -> Result<(), ClientError> {
        self.post::<serde_json::Value>("/v1/journal/clear", json!({ "confirm": true }))
            .map(|_| ())
    }

    /// `POST /v1/screen/captures/delete`.
    pub fn delete_captures(&self) -> Result<(), ClientError> {
        self.post::<serde_json::Value>("/v1/screen/captures/delete", json!({ "confirm": true }))
            .map(|_| ())
    }

    /// `POST /v1/inbox/review`: "Review all now".
    pub fn review_inbox(&self) -> Result<(), ClientError> {
        self.action("/v1/inbox/review")
    }

    /// `POST /v1/settings/voice-test`: the host sends a quiet clip to the saved voice server.
    pub fn voice_test(&self) -> Result<crate::data_actions::VoiceTest, ClientError> {
        self.post("/v1/settings/voice-test", json!({}))
    }

    /// `GET /v1/journal/days`: every day with an entry, newest first, with no text.
    pub fn journal_days(&self) -> Result<crate::timeline::DayList, ClientError> {
        self.get("/v1/journal/days")
    }

    /// `GET /v1/journal/:day` (`yyyy-MM-dd`): the entry with its Markdown body.
    pub fn journal_day(&self, day: &str) -> Result<crate::timeline::Day, ClientError> {
        self.get(&format!("/v1/journal/{}", path_segment(day)))
    }

    /// `GET /v1/usage?range=<days>d`. One day is asked for by the hour, as the Mac's Today range is charted.
    pub fn usage(&self, days: u32) -> Result<crate::usage::Usage, ClientError> {
        self.get(&format!("/v1/usage?range={days}d{}", if days == 1 { "&hourly=true" } else { "" }))
    }
}

/// The text of an error for a settings page. A refusal of the host (a 400 for a bad value, a 403 for a key the desktop app may not
/// change) shows the host's own message.
pub fn host_message(error: &ClientError) -> String {
    if let Some(text) = crate::server::refusal_text(error) {
        return text;
    }
    match error {
        ClientError::Api {
            status, message, ..
        } if *status != 429 && !message.is_empty() => message.clone(),
        other => other.to_string(),
    }
}

/// Adds `agent` to a path's query when a pet other than the first is meant.
/// The pet routes name the pet in `?agent=`, the chat routes in `?agentId=`. `None` is the first pet.
fn with_pet_agent(path: String, agent: Option<&str>) -> String {
    match agent {
        Some(id) => format!("{path}?agent={}", path_segment(id)),
        None => path,
    }
}

fn pet_body(mut body: serde_json::Value, agent: Option<&str>) -> serde_json::Value {
    if let (Some(id), Some(map)) = (agent, body.as_object_mut()) {
        map.insert("agent".into(), json!(id));
    }
    body
}

/// Adds `agentId` to a path's query when a pet's chat is meant.
fn with_agent(path: String, agent: Option<&str>) -> String {
    match agent {
        Some(id) => format!("{path}{}agentId={}", if path.contains('?') { '&' } else { '?' }, path_segment(id)),
        None => path,
    }
}

/// An id as one path segment. Host ids are plain, so this only guards a segment from `/`, `?` and `#`.
pub(crate) fn path_segment(id: &str) -> String {
    let mut out = String::with_capacity(id.len());
    for byte in id.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(byte as char)
            }
            _ => out.push_str(&format!("%{byte:02X}")),
        }
    }
    out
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

    #[test]
    fn an_action_posts_an_empty_body_and_a_failure_is_the_error_post_returns() {
        let fake = serve(vec![
            (200, r#"{"ok":true}"#),
            (200, "{}"),
            (500, r#"{"error":{"code":"boom","message":"no"}}"#),
            (500, r#"{"error":{"code":"boom","message":"no"}}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        client.action("/v1/alerts/dismiss-all").unwrap();
        client.action_id("/v1/alerts", "a/b c", "dismiss").unwrap();
        let by_action = client.action("/v1/alerts/dismiss-all").unwrap_err();
        let by_post = client.post::<serde_json::Value>("/v1/alerts/dismiss-all", serde_json::json!({})).unwrap_err();
        assert_eq!(format!("{by_action:?}"), format!("{by_post:?}"));
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "POST /v1/alerts/dismiss-all HTTP/1.1");
        assert_eq!(seen[1].line, "POST /v1/alerts/a%2Fb%20c/dismiss HTTP/1.1");
        for s in seen.iter() {
            assert_eq!(serde_json::from_str::<serde_json::Value>(&s.body).unwrap(), serde_json::json!({}));
        }
    }

    #[test]
    fn the_server_computer_calls_go_to_their_routes() {
        let fake = serve(vec![
            (200, "{}"),
            (200, "{}"),
            (200, "{}"),
            (200, r#"{"permissions":[{"id":"documents","name":"Documents folder","state":"denied","detail":"d"}]}"#),
            (403, r#"{"error":{"code":"desktop_only","message":"no"}}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        client.press_bubble("remote-pairing:p 1", "allow").unwrap();
        client.approve_automation("a1").unwrap();
        client.reject_automation("a1").unwrap();
        let rows = client.server_permissions().unwrap();
        assert_eq!((rows[0].id.as_str(), rows[0].state.as_str()), ("documents", "denied"));
        assert!(client.approve_automation("a1").is_err());
        let seen = fake.seen.lock().unwrap();
        let lines: Vec<_> = seen.iter().map(|s| s.line.as_str()).collect();
        assert_eq!(
            lines,
            [
                "POST /v1/bubbles/remote-pairing%3Ap%201/actions/allow HTTP/1.1",
                "POST /v1/automations/a1/approve HTTP/1.1",
                "POST /v1/automations/a1/reject HTTP/1.1",
                "GET /v1/settings/permissions HTTP/1.1",
                "POST /v1/automations/a1/approve HTTP/1.1",
            ]
        );
    }

    #[test]
    fn a_bubble_reads_its_actions() {
        let fake = serve(vec![(200, r#"{"bubbles":[{"id":"b","title":"t","actions":[{"id":"x","title":"Allow","style":"primary"},{"id":"y","title":"Deny"}],"mac_only":true}]}"#)]);
        let bubbles = Client::new(&fake.url, Some("t".into())).bubbles().unwrap();
        assert_eq!(bubbles[0].actions.iter().map(|a| a.title.as_str()).collect::<Vec<_>>(), ["Allow", "Deny"]);
    }
    use super::*;

    #[test]
    fn a_handshake_that_gets_no_answer_points_at_the_hosts_firewall() {
        let blocked = ClientError::Transport("tls connection init failed: Resource temporarily unavailable (os error 35)".into()).to_string();
        assert!(blocked.contains("firewall") && blocked.contains("os error 35"), "{blocked}");
        let wrong_pin = ClientError::Transport("Connection Failed: tls connection init failed: invalid peer certificate: ApplicationVerificationFailure".into()).to_string();
        assert!(wrong_pin.starts_with("cannot reach the host") && !wrong_pin.contains("firewall"), "{wrong_pin}");
        let refused = ClientError::Transport("Connection refused (os error 61)".into()).to_string();
        assert!(refused.starts_with("cannot reach the host") && !refused.contains("firewall"), "{refused}");
    }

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
        let result = client.send_message("hi", "c1", &[], None).unwrap();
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
    fn a_429_carries_retry_after_and_is_not_worded_as_unreachable() {
        use std::io::{Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut buf = [0u8; 2048];
            let _ = stream.read(&mut buf);
            let body = r#"{"error":{"code":"rate_limited","message":"too many requests"}}"#;
            let reply = format!(
                "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 7\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            stream.write_all(reply.as_bytes()).unwrap();
        });
        let err = Client::new(&url, Some("t".into())).pet().unwrap_err();
        assert!(err.is_rate_limited());
        assert_eq!(err.retry_after(), Some(Duration::from_secs(7)));
        let text = err.to_string();
        assert!(
            text.contains("limiting requests") && text.contains("7 s"),
            "{text}"
        );
        assert!(!text.to_lowercase().contains("cannot reach"));
    }

    #[test]
    fn a_read_the_host_refuses_for_a_second_is_asked_again() {
        use std::io::{Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let server = std::thread::spawn(move || {
            for (status, extra, body) in [("429 Too Many Requests", "Retry-After: 1\r\n", "{}"), ("200 OK", "", r#"{"days":[]}"#)] {
                let (mut stream, _) = listener.accept().unwrap();
                let mut buf = [0u8; 2048];
                let _ = stream.read(&mut buf);
                let reply = format!("HTTP/1.1 {status}\r\n{extra}Content-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
                stream.write_all(reply.as_bytes()).unwrap();
            }
        });
        let answer: serde_json::Value = Client::new(&url, Some("t".into())).get("/v1/journal/days").unwrap();
        assert_eq!(answer, serde_json::json!({ "days": [] }));
        server.join().unwrap();
    }

    #[test]
    fn retry_after_waits_at_least_one_second_and_at_most_a_minute() {
        assert_eq!(clamp_retry_after(None), Duration::from_secs(5));
        assert_eq!(clamp_retry_after(Some(0)), Duration::from_secs(1));
        assert_eq!(clamp_retry_after(Some(300)), MAX_RETRY_AFTER);
    }

    #[test]
    fn the_runtime_offer_is_read_and_the_install_goes_to_the_runtime_route() {
        let fake = serve(vec![
            (
                200,
                r#"{"items":[],"runtime":{"agent":"Claude Code","name":"Node.js","size":"38 MB, 94 MB once unpacked","installing":false,"reason":"No Node 22 or newer was found: there is no node on this PC's PATH."}}"#,
            ),
            (200, r#"{"accepted":true}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let snapshot = client.chat(None, None).unwrap();
        let offer = snapshot.runtime.unwrap();
        assert_eq!(offer.button(), "Install Node.js");
        assert!(offer.prompt().starts_with("No Node 22 or newer was found"));
        assert!(
            offer.prompt().contains("run on Node.js")
                && offer.prompt().contains("38 MB, 94 MB once unpacked")
        );
        assert!(!offer.prompt().contains("40 MB"));
        assert!(!offer.prompt().contains("Install it on the Mac"));
        client.install_runtime().unwrap();
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[1].line, "POST /v1/chat/runtime HTTP/1.1");
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(&seen[1].body).unwrap(),
            json!({"action":"install"})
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
            .chat(Some((7, "e1")), None)
            .unwrap();
        assert_eq!(
            fake.seen.lock().unwrap()[0].line,
            "GET /v1/chat/current?after=7&epoch=e1 HTTP/1.1"
        );
    }

    #[test]
    fn a_pets_chat_calls_carry_agent_id_and_the_first_pets_do_not() {
        let fake = serve(vec![
            (200, r#"{"items":[],"running":false}"#),
            (200, r#"{"items":[],"running":false}"#),
            (200, r#"{"outcome":"started"}"#),
            (200, "{}"),
            (200, "{}"),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        client.chat(None, Some("agent-2")).unwrap();
        client.chat(Some((7, "e1")), Some("agent-2")).unwrap();
        client.send_message("hi", "c1", &[], Some("agent-2")).unwrap();
        client.stop_chat(Some("agent-2")).unwrap();
        client.decide_approval("a1", true, Some("agent-2")).unwrap();
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "GET /v1/chat/current?agentId=agent-2 HTTP/1.1");
        assert_eq!(seen[1].line, "GET /v1/chat/current?after=7&epoch=e1&agentId=agent-2 HTTP/1.1");
        assert_eq!(seen[2].line, "POST /v1/chat/current/messages?agentId=agent-2 HTTP/1.1");
        let body: serde_json::Value = serde_json::from_str(&seen[2].body).unwrap();
        assert_eq!(body["agentId"], "agent-2");
        assert_eq!(seen[3].line, "POST /v1/chat/current/stop?agentId=agent-2 HTTP/1.1");
        assert_eq!(seen[4].line, "POST /v1/chat/approvals/a1?agentId=agent-2 HTTP/1.1");
    }

    #[test]
    fn a_question_is_answered_submitted_and_skipped_with_the_pets_agent_id() {
        let fake = serve(vec![(200, "{}"), (200, "{}"), (200, "{}"), (200, "{}"), (200, "{}"), (200, "{}")]);
        let client = Client::new(&fake.url, Some("t".into()));
        let pick = vec![("question_0".to_string(), Some(FormAnswer::Text("XCTest".into())))];
        let typed = vec![
            ("question_0_custom".to_string(), Some(FormAnswer::Text("use nextest".into()))),
            ("question_1".to_string(), Some(FormAnswer::List(vec!["lint".into(), "test".into()]))),
            ("flag".to_string(), Some(FormAnswer::Flag(true))),
            ("question_2".to_string(), None),
        ];
        client.answer_form("f1", &pick, None).unwrap();
        client.answer_form("f1", &pick, Some("agent-2")).unwrap();
        client.submit_form("f1", &typed, None).unwrap();
        client.submit_form("f1", &[], Some("agent-2")).unwrap();
        client.skip_form("f1", None).unwrap();
        client.skip_form("f1", Some("agent-2")).unwrap();
        let seen = fake.seen.lock().unwrap();
        let body = |i: usize| serde_json::from_str::<serde_json::Value>(&seen[i].body).unwrap();
        assert_eq!(seen[0].line, "POST /v1/chat/forms/f1 HTTP/1.1");
        assert_eq!(body(0), json!({"answers": {"question_0": "XCTest"}}));
        assert_eq!(seen[1].line, "POST /v1/chat/forms/f1?agentId=agent-2 HTTP/1.1");
        assert_eq!(body(1), json!({"answers": {"question_0": "XCTest"}}));
        assert_eq!(seen[2].line, "POST /v1/chat/forms/f1/submit HTTP/1.1");
        assert_eq!(
            body(2),
            json!({"answers": {"question_0_custom": "use nextest", "question_1": ["lint", "test"], "flag": true, "question_2": null}})
        );
        assert_eq!(seen[3].line, "POST /v1/chat/forms/f1/submit?agentId=agent-2 HTTP/1.1");
        assert_eq!(body(3), json!({"answers": {}}));
        assert_eq!(seen[4].line, "POST /v1/chat/forms/f1/skip HTTP/1.1");
        assert_eq!(seen[5].line, "POST /v1/chat/forms/f1/skip?agentId=agent-2 HTTP/1.1");
    }

    #[test]
    fn background_work_is_stopped_and_cleared_with_the_pets_agent_id() {
        let fake = serve(vec![
            (200, r#"{"stopped":true}"#),
            (200, r#"{"stopped":true}"#),
            (200, r#"{"stopped":true}"#),
            (200, r#"{"cleared":true}"#),
            (200, r#"{"cleared":true}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        client.stop_background(None, "sh-1").unwrap();
        client.stop_background(Some("agent-2"), "sh-1").unwrap();
        client.stop_background(Some("agent-2"), "job:abc").unwrap();
        client.clear_finished_background(None).unwrap();
        client.clear_finished_background(Some("agent-2")).unwrap();
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "POST /v1/chat/background/sh-1/stop HTTP/1.1");
        assert_eq!(serde_json::from_str::<serde_json::Value>(&seen[0].body).unwrap(), json!({}));
        assert_eq!(seen[1].line, "POST /v1/chat/background/sh-1/stop?agentId=agent-2 HTTP/1.1");
        assert_eq!(serde_json::from_str::<serde_json::Value>(&seen[1].body).unwrap(), json!({"agentId":"agent-2"}));
        assert_eq!(seen[2].line, "POST /v1/chat/background/job%3Aabc/stop?agentId=agent-2 HTTP/1.1");
        assert_eq!(seen[3].line, "POST /v1/chat/background/clear HTTP/1.1");
        assert_eq!(seen[4].line, "POST /v1/chat/background/clear?agentId=agent-2 HTTP/1.1");
        assert_eq!(serde_json::from_str::<serde_json::Value>(&seen[4].body).unwrap(), json!({"agentId":"agent-2"}));
    }

    #[test]
    fn tasks_are_read_from_the_inbox_route() {
        let fake = serve(vec![(
            200,
            r#"{"suggestions":[{"id":"s1","title":"Call Sam","created":"2026-12-12T09:00:00Z","origin":"meeting","due":"Friday","notes":"","labels":["work"],"sources":[]}]}"#,
        )]);
        let tasks = Client::new(&fake.url, Some("t".into())).tasks().unwrap();
        assert_eq!(tasks.len(), 1);
        assert_eq!(tasks[0].title, "Call Sam");
        assert_eq!(tasks[0].due.as_deref(), Some("Friday"));
        assert_eq!(
            fake.seen.lock().unwrap()[0].line,
            "GET /v1/suggestions HTTP/1.1"
        );
    }

    #[test]
    fn task_changes_use_the_manual_accept_and_reject_routes() {
        let fake = serve(vec![
            (200, r#"{"id":"s2","title":"Buy milk"}"#),
            (200, r#"{"done":"s2"}"#),
            (200, r#"{"rejected":"s3"}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        client.add_task(&crate::tasks::NewTask { title: "Buy milk".into(), ..Default::default() }).unwrap();
        client.complete_task("s2").unwrap();
        client.delete_task("s3").unwrap();
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "POST /v1/suggestions/manual HTTP/1.1");
        let body: serde_json::Value = serde_json::from_str(&seen[0].body).unwrap();
        assert_eq!(body, json!({"title":"Buy milk","notes":"","labels":[]}));
        assert_eq!(seen[1].line, "POST /v1/suggestions/s2/accept HTTP/1.1");
        assert_eq!(seen[2].line, "POST /v1/suggestions/s3/reject HTTP/1.1");
    }

    #[test]
    fn an_added_task_sends_its_notes_due_day_and_labels() {
        let fake = serve(vec![(200, r#"{"id":"s9","title":"Book a room"}"#)]);
        let new = crate::tasks::NewTask {
            title: " Book a room ".into(),
            notes: "for the team day".into(),
            due: Some("2026-12-15".into()),
            labels: vec!["team".into()],
        };
        Client::new(&fake.url, Some("t".into())).add_task(&new).unwrap();
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "POST /v1/suggestions/manual HTTP/1.1");
        let body: serde_json::Value = serde_json::from_str(&seen[0].body).unwrap();
        assert_eq!(body, json!({"title":"Book a room","notes":"for the team day","due":"2026-12-15","labels":["team"]}));
    }

    #[test]
    fn a_task_is_reopened_through_its_route_and_the_answer_is_the_new_item() {
        let fake = serve(vec![
            (200, r#"{"id":"inbox_0123456789ab","title":"Reply to Sam","due":"2026-12-14","labels":["work"],"sources":[]}"#),
            (404, r#"{"error":{"code":"not_found","message":"no such route"}}"#),
            (409, r#"{"error":"This task can't be reopened any more."}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let item = client.reopen_task("s 1").unwrap();
        assert_eq!((item.id.as_str(), item.title.as_str()), ("inbox_0123456789ab", "Reply to Sam"));
        assert!(matches!(client.reopen_task("s2"), Err(ClientError::Api { status: 404, .. })));
        match client.reopen_task("s3") {
            Err(ClientError::Api { status: 409, message, .. }) => assert_eq!(message, "This task can't be reopened any more."),
            other => panic!("expected a 409, got {other:?}"),
        }
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "POST /v1/suggestions/s%201/reopen HTTP/1.1");
        assert_eq!(serde_json::from_str::<serde_json::Value>(&seen[0].body).unwrap(), json!({}));
    }

    #[test]
    fn resolved_today_and_needs_you_are_read_and_focus_is_posted() {
        let fake = serve(vec![
            (
                200,
                r#"{"resolved":[{"id":"r1","title":"Merge the copy","reason":"PR #40 was merged","resolved":"2026-12-14T14:38:00Z","resolved_by":"review","created":"2026-12-13T09:00:00Z","due":null,"sources":[{"kind":"pr","ref":"40"}]}]}"#,
            ),
            (
                200,
                r#"{"entries":[{"id":"n1","kind":"terminal","title":"web-app","detail":"Waiting for a permission","url":null},{"id":"n2","kind":"pull_request_to_review","title":"Add rate limiting","detail":"Review requested","url":"https://example.com/pr/17"}]}"#,
            ),
            (200, "{}"),
            (404, r#"{"error":{"code":"not_found","message":"no such route"}}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let resolved = client.resolved_today().unwrap();
        assert_eq!((resolved[0].title.as_str(), resolved[0].reason.as_str()), ("Merge the copy", "PR #40 was merged"));
        let rows = client.needs_you().unwrap();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[1].url.as_deref(), Some("https://example.com/pr/17"));
        client.focus_needs_you("n1").unwrap();
        assert!(matches!(client.needs_you(), Err(ClientError::Api { status: 404, .. })));
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "GET /v1/suggestions/resolved HTTP/1.1");
        assert_eq!(seen[1].line, "GET /v1/needs-you HTTP/1.1");
        assert_eq!(seen[2].line, "POST /v1/needs-you/n1/focus HTTP/1.1");
    }

    #[test]
    fn automations_are_listed_and_paused_and_resumed() {
        let fake = serve(vec![
            (
                200,
                r#"{"automations":[{"id":"a1","name":"Morning","enabled":true,"trigger":"daily at 09:00","trigger_type":"daily","action":"bubble","created_by":"user","next_run":"2026-12-13T09:00:00Z","last_run":{"date":"2026-12-12T09:00:00Z","outcome":"ok","output":""}}]}"#,
            ),
            (200, r#"{"id":"a1","name":"Morning","enabled":false}"#),
            (200, r#"{"id":"a1","name":"Morning","enabled":true}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let list = client.automations().unwrap();
        assert_eq!(list[0].trigger, "daily at 09:00");
        assert_eq!(list[0].last_run.as_ref().unwrap().outcome, "ok");
        client.set_automation_enabled("a1", false).unwrap();
        client.set_automation_enabled("a1", true).unwrap();
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "GET /v1/automations HTTP/1.1");
        assert_eq!(seen[1].line, "POST /v1/automations/a1/pause HTTP/1.1");
        assert_eq!(seen[2].line, "POST /v1/automations/a1/resume HTTP/1.1");
    }

    #[test]
    fn automations_are_created_changed_deleted_and_their_file_is_found() {
        let fake = serve(vec![
            (200, r#"{"id":"stretch","name":"Stretch"}"#),
            (400, r#"{"error":{"code":"invalid","message":"trigger.at is in the past\naction.prompt is empty"}}"#),
            (200, r#"{"id":"stretch"}"#),
            (200, r#"{"deleted":"stretch"}"#),
            (200, r#"{"outcome":"sent"}"#),
            (200, r#"{"id":"stretch","definition":"{\"name\":\"Stretch\"}"}"#),
            (200, r#"{"path":"/Users/me/.ironpet/automations.json","exists":true}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        client.create_automation(&json!({"name": "Stretch"})).unwrap();
        let refused = client.update_automation("stretch", &json!({"name": "x"})).unwrap_err();
        assert_eq!(host_message(&refused), "trigger.at is in the past\naction.prompt is empty");
        client.update_automation("stretch", &json!({"name": "y"})).unwrap();
        client.delete_automation("stretch").unwrap();
        client.request_automation("remind me").unwrap();
        assert_eq!(client.automation_definition("stretch").unwrap(), r#"{"name":"Stretch"}"#);
        assert!(client.automations_file().unwrap().exists);
        let seen = fake.seen.lock().unwrap();
        let lines: Vec<&str> = seen.iter().map(|s| s.line.as_str()).collect();
        assert_eq!(
            lines,
            [
                "POST /v1/automations HTTP/1.1",
                "PATCH /v1/automations/stretch HTTP/1.1",
                "PATCH /v1/automations/stretch HTTP/1.1",
                "DELETE /v1/automations/stretch HTTP/1.1",
                "POST /v1/automations/request HTTP/1.1",
                "GET /v1/automations/stretch HTTP/1.1",
                "GET /v1/automations/file HTTP/1.1",
            ]
        );
    }

    #[test]
    fn the_reply_draft_routes_are_asked_in_order() {
        let ok = r#"{"seq":1,"state":"working","anchor":null}"#;
        let fake = serve(vec![(200, ok), (200, ok), (200, r#"{"seq":2,"state":"idle","anchor":null}"#)]);
        let client = Client::new(&fake.url, Some("t".into()));
        assert_eq!(client.reply_draft_press().unwrap().state, "working");
        assert_eq!(client.reply_draft().unwrap().state, "working");
        assert_eq!(client.reply_draft_cancel().unwrap().state, "idle");
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "POST /v1/reply-draft/press HTTP/1.1");
        assert_eq!(seen[1].line, "GET /v1/reply-draft HTTP/1.1");
        assert_eq!(seen[2].line, "POST /v1/reply-draft/cancel HTTP/1.1");
    }

    #[test]
    fn the_compose_routes_are_asked_with_the_draft_id_and_a_404_reads_as_an_older_server() {
        use crate::reply_compose::{ComposeHost, HostError};
        let fake = serve(vec![
            (200, r#"{"id":"a1","outcome":"draft","text":"Hi","mode":"reply"}"#),
            (200, r#"{"cancelled":true}"#),
            (200, r#"{"recorded":true}"#),
            (404, r#"{"error":{"code":"not_found","message":"Not Found"}}"#),
            (400, r#"{"error":{"code":"invalid","message":"id is required"}}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let answer = client.compose(&json!({"id": "a1"})).unwrap();
        assert_eq!(answer, crate::reply_compose::Answer::Draft { text: "Hi".into(), mode: crate::reply_compose::Mode::Reply });
        client.cancel("a1");
        client.result("a1", "copied", Some("Copied."));
        assert_eq!(client.available(), Err(HostError::Old), "a server that has no such route is an older one");
        assert_eq!(client.available(), Ok(()), "a server that has it refuses the empty body with 400");
        let seen = fake.seen.lock().unwrap();
        let lines: Vec<&str> = seen.iter().map(|s| s.line.as_str()).collect();
        assert_eq!(
            lines,
            [
                "POST /v1/reply-draft/compose HTTP/1.1",
                "POST /v1/reply-draft/compose/a1/cancel HTTP/1.1",
                "POST /v1/reply-draft/compose/a1/result HTTP/1.1",
                "POST /v1/reply-draft/compose HTTP/1.1",
                "POST /v1/reply-draft/compose HTTP/1.1",
            ]
        );
        assert!(seen[2].body.contains(r#""state":"copied""#), "{}", seen[2].body);
    }

    #[test]
    fn the_wispr_route_is_asked_for_the_app_and_the_cursor() {
        let fake = serve(vec![(200, r#"{"available":true,"cursor":3,"items":[]}"#), (200, r#"{"available":true,"cursor":5,"items":[{"text":"hi"}]}"#)]);
        let client = Client::new(&fake.url, Some("t".into()));
        assert_eq!(client.wispr("ai.ironpet.desktop", None).unwrap().cursor, 3);
        assert_eq!(client.wispr("ai.ironpet.desktop", Some(3)).unwrap().items[0].text, "hi");
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "GET /v1/wispr?app=ai.ironpet.desktop HTTP/1.1");
        assert_eq!(seen[1].line, "GET /v1/wispr?app=ai.ironpet.desktop&after=3 HTTP/1.1");
    }

    #[test]
    fn a_reply_goes_to_the_chat_route_with_the_message_id_and_the_selected_text() {
        let fake = serve(vec![(200, r#"{"outcome":"started"}"#), (200, r#"{"outcome":"started"}"#)]);
        let client = Client::new(&fake.url, Some("t".into()));
        let part = crate::chat::ReplyTo { item_id: "m1".into(), selection_text: Some("the part".into()) };
        client.send_reply("why", "c1", &[], None, Some(&part)).unwrap();
        let whole = crate::chat::ReplyTo { item_id: "m1".into(), selection_text: None };
        client.send_reply("and", "c2", &[], Some("agent-2"), Some(&whole)).unwrap();
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "POST /v1/chat/current/messages HTTP/1.1");
        let body: serde_json::Value = serde_json::from_str(&seen[0].body).unwrap();
        assert_eq!(body, json!({"text": "why", "client_id": "c1", "reply": {"item_id": "m1", "selection_text": "the part"}}));
        let body: serde_json::Value = serde_json::from_str(&seen[1].body).unwrap();
        assert_eq!(body["reply"], json!({"item_id": "m1"}));
        assert_eq!(body["agentId"], "agent-2");
    }

    #[test]
    fn a_file_is_uploaded_raw_and_its_id_goes_into_the_message() {
        let fake = serve(vec![
            (201, r#"{"id":"up-1","file_name":"my notes.txt","stored_name":"ab12-my notes.txt","bytes":5}"#),
            (200, r#"{"outcome":"started"}"#),
            (200, r#"{"state":"idle","items":[],"running":false,"agent":{"id":"claude","name":"Claude Code"},"options":{"agents":[]}}"#),
            (200, r#"{"changed":true}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let id = client.upload("my notes.txt", b"hello").unwrap();
        assert_eq!(id, "up-1");
        client.send_message("read it", "c1", &[id], None).unwrap();
        assert!(client.chat_state(None).unwrap().get("agent").is_some());
        client.patch_chat_options(&json!({"model": null}), None).unwrap();
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "POST /v1/uploads HTTP/1.1");
        assert_eq!(seen[0].header("x-file-name"), Some("my%20notes.txt"));
        assert_eq!(seen[0].body, "hello");
        let body: serde_json::Value = serde_json::from_str(&seen[1].body).unwrap();
        assert_eq!(body, json!({"text": "read it", "client_id": "c1", "upload_ids": ["up-1"]}));
        assert_eq!(seen[2].line, "GET /v1/chat/current HTTP/1.1");
        assert_eq!(seen[3].line, "PATCH /v1/chat/options HTTP/1.1");
        assert_eq!(seen[3].body, r#"{"model":null}"#);
    }

    #[test]
    fn the_options_popover_names_the_pet_whose_chat_is_on_screen() {
        let fake = serve(vec![(200, r#"{"state":"idle","items":[]}"#), (200, r#"{}"#)]);
        let client = Client::new(&fake.url, Some("t".into()));
        client.chat_state(Some("bunny")).unwrap();
        client.patch_chat_options(&json!({"mode": "plan"}), Some("bunny")).unwrap();
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "GET /v1/chat/current?agentId=bunny HTTP/1.1");
        assert_eq!(seen[1].line, "PATCH /v1/chat/options?agentId=bunny HTTP/1.1");
    }

    #[test]
    fn an_id_cannot_leave_its_path_segment() {
        assert_eq!(path_segment("a_1-b.c"), "a_1-b.c");
        assert_eq!(path_segment("../x?y#z"), "..%2Fx%3Fy%23z");
    }

    #[test]
    fn agent_options_read_the_current_agent_the_installed_ones_and_the_notice() {
        let fake = serve(vec![(
            200,
            r#"{"state":"idle","items":[],"agent":{"id":"cursor","name":"Cursor"},"notice":"Cursor needs you to sign in. Do it on this PC.","options":{"agents":[{"id":"claude","name":"Claude Code"},{"id":"cursor","name":"Cursor"}],"models":[]}}"#,
        )]);
        let options = Client::new(&fake.url, Some("t".into()))
            .agent_options()
            .unwrap();
        assert_eq!(options.current.as_ref().unwrap().id, "cursor");
        assert_eq!(options.installed.len(), 2);
        assert!(options.needs_sign_in());
        assert!(!options.has_answered);
        assert_eq!(
            fake.seen.lock().unwrap()[0].line,
            "GET /v1/chat/current HTTP/1.1"
        );
    }

    #[test]
    fn setup_calls_use_the_chat_options_pet_and_device_routes() {
        let fake = serve(vec![
            (200, r#"{"changed":true}"#),
            (200, r#"{"selected":"abc"}"#),
            (200, r#"{}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        client.set_agent("claude").unwrap();
        client.select_pet("abc").unwrap();
        client.unpair().unwrap();
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "PATCH /v1/chat/options HTTP/1.1");
        let body: serde_json::Value = serde_json::from_str(&seen[0].body).unwrap();
        assert_eq!(body, json!({"agent":"claude"}));
        assert_eq!(seen[1].line, "POST /v1/settings/pet HTTP/1.1");
        let body: serde_json::Value = serde_json::from_str(&seen[1].body).unwrap();
        assert_eq!(body, json!({"id":"abc"}));
        assert_eq!(seen[2].line, "DELETE /v1/devices/me HTTP/1.1");
        assert_eq!(seen[2].header("authorization"), Some("Bearer t"));
    }

    #[test]
    fn the_session_settings_are_read_written_and_an_older_server_is_none() {
        let fake = serve(vec![
            (200, r#"{"open_in":"dev.zed.Zed","can_open":true,"open_choices":[{"id":"dev.zed.Zed","name":"Zed"}],"track_agents":true,"can_watch":true,"agents":[]}"#),
            (200, r#"{"open_in":"auto","can_open":true,"open_choices":[],"track_agents":false,"can_watch":true,"agents":[]}"#),
            (404, r#"{"error":{"code":"not_found","message":"no such route"}}"#),
            (500, r#"{"error":{"code":"failed","message":"broken"}}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let read = client.session_settings().unwrap().unwrap();
        assert_eq!(read.open_in, "dev.zed.Zed");
        let written = client.put_session_settings(&json!({"track_agents": false})).unwrap();
        assert!(!written.track_agents);
        assert_eq!(client.session_settings().unwrap(), None, "a 404 is a server too old for the route");
        assert!(client.session_settings().is_err(), "another failure stays an error");
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[1].line, "PUT /v1/settings/sessions HTTP/1.1");
    }

    #[test]
    fn an_audio_file_is_imported_in_parts_and_the_transcript_routes_are_read() {
        let fake = serve(vec![
            (200, r#"{"id":"u1","size":6,"received":0}"#),
            (200, r#"{"id":"u1","size":6,"received":6}"#),
            (200, r#"{"accepted":"u1"}"#),
            (200, r#"{"id":"m","text":"Summary text"}"#),
            (404, r#"{"error":{"code":"not_found","message":"this meeting has no transcript yet"}}"#),
            (200, r#"{"started":"m"}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let mut shares = Vec::new();
        client.import_meeting_audio("u1", "call.m4a", b"abcdef", |p| shares.push(p)).unwrap();
        assert_eq!(shares, vec![1.0]);
        assert_eq!(client.meeting_text("m", true).unwrap().as_deref(), Some("Summary text"));
        assert_eq!(client.meeting_text("m", false).unwrap(), None);
        client.regenerate_meeting("m", false).unwrap();
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "POST /v1/meeting-uploads HTTP/1.1");
        assert_eq!(seen[1].line, "PUT /v1/meeting-uploads/u1?offset=0 HTTP/1.1");
        assert_eq!(seen[1].body, "abcdef");
        assert_eq!(seen[2].line, "POST /v1/meeting-uploads/u1/complete HTTP/1.1");
        assert_eq!(seen[5].line, "POST /v1/meetings/m/regenerate?mode=summary HTTP/1.1");
    }

    #[test]
    fn the_skills_routes_send_their_requests_and_a_404_is_a_server_without_them() {
        let fake = serve(vec![
            (200, r#"{"skills":[{"name":"a","summary":"S","state":"outdated","installed_for":[]}],"auto_update":true}"#),
            (200, r#"{"skill":{"name":"a","state":"installed","installed_for":["Claude Code"]},"problems":[]}"#),
            (200, r#"{"skill":{"name":"a","state":"not_installed"},"problems":[]}"#),
            (200, r#"{"skills":[],"auto_update":false,"problems":{}}"#),
            (404, r#"{"error":{"code":"not_found","message":"not found"}}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        assert_eq!(client.skills().unwrap().unwrap().skills[0].state, "outdated");
        assert_eq!(client.install_skill("a").unwrap().skill.installed_for, vec!["Claude Code"]);
        assert_eq!(client.remove_skill("a").unwrap().skill.state, "not_installed");
        assert!(!client.set_skills_auto_update(false).unwrap().auto_update);
        assert_eq!(client.skills().unwrap(), None);
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "GET /v1/settings/skills HTTP/1.1");
        assert_eq!(seen[1].line, "POST /v1/settings/skills/a/install HTTP/1.1");
        assert_eq!(seen[2].line, "DELETE /v1/settings/skills/a HTTP/1.1");
        assert_eq!(seen[3].line, "PUT /v1/settings/skills/auto-update HTTP/1.1");
        assert_eq!(seen[3].body, r#"{"on":false}"#);
    }

    #[test]
    fn the_api_keys_routes_send_each_action_to_its_route_and_never_a_value_back() {
        let list = r#"{"keys":[{"id":"k1","title":"Work","used_by":[{"use":"voice","name":"Voice transcription and spoken replies"}]}],"features":[{"use":"voice","name":"Voice transcription and spoken replies","selected":"k1","choices":["k1"]}]}"#;
        let fake = serve(vec![
            (200, list),
            (200, list),
            (200, list),
            (200, list),
            (200, r#"{"keys":[],"features":[],"affected":["Voice transcription and spoken replies"]}"#),
            (200, list),
            (404, r#"{"error":{"code":"not_found","message":"Not Found"}}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let got = client.api_keys().unwrap();
        assert_eq!(got.keys[0].title, "Work");
        assert_eq!(got.features[0].selected.as_deref(), Some("k1"));
        client.add_api_key("Work", "sk-secret", Some("voice")).unwrap();
        client.rename_api_key("k1", "Personal").unwrap();
        client.replace_api_key("k1", "sk-new").unwrap();
        let removed = client.remove_api_key("k1").unwrap();
        assert_eq!(removed.affected, vec!["Voice transcription and spoken replies"]);
        client.select_api_key("voice", None).unwrap();
        let older = client.api_keys().unwrap_err();
        assert!(matches!(older, ClientError::Api { status: 404, .. }));
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "GET /v1/api-keys HTTP/1.1");
        assert_eq!(seen[1].line, "POST /v1/api-keys HTTP/1.1");
        assert_eq!(serde_json::from_str::<serde_json::Value>(&seen[1].body).unwrap(), json!({"title":"Work","value":"sk-secret","use":"voice"}));
        assert_eq!(seen[2].line, "PATCH /v1/api-keys/k1 HTTP/1.1");
        assert_eq!(seen[3].line, "PUT /v1/api-keys/k1/value HTTP/1.1");
        assert_eq!(seen[4].line, "DELETE /v1/api-keys/k1 HTTP/1.1");
        assert_eq!(seen[5].line, "PUT /v1/api-keys/selected/voice HTTP/1.1");
        assert_eq!(serde_json::from_str::<serde_json::Value>(&seen[5].body).unwrap(), json!({"id":null}));
    }

    #[test]
    fn the_agent_setup_routes_send_each_button_to_its_route_and_parse_the_state() {
        use crate::agent_setup::SetupAction as A;
        let state = r#"{"claude":{"state":"installing","phase":"Downloading Claude Code","fraction":0.5,"detail":"1 MB of 2 MB","source":"none","auth":"signed_out"},"builtin":{"state":"not_installed","provider":"anthropic","providers":[{"id":"anthropic","name":"Anthropic","key_set":false}],"openai_auth":"apiKey","chatgpt":{"state":"signed_out"}},"programs":[]}"#;
        let with_url = r#"{"claude":{"state":"ready","source":"user","auth":"signed_out"},"builtin":{"chatgpt":{"state":"signing_in"}},"programs":[],"url":"https://auth.openai.com/oauth/authorize?x=1"}"#;
        let fake = serve(vec![
            (200, state),
            (200, state),
            (200, state),
            (200, state),
            (200, state),
            (200, state),
            (200, with_url),
            (200, state),
            (200, state),
            // The built-in download, the provider, the OpenAI method and a program answer something small, then the state is read.
            (200, r#"{"state":"installing"}"#),
            (200, state),
            (200, r#"{"provider":"openai"}"#),
            (200, state),
            (200, "{}"),
            (200, state),
            (200, r#"{"programs":[]}"#),
            (200, state),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let got = client.agent_setup().unwrap();
        assert_eq!(got.claude.fraction, Some(0.5));
        for action in [A::ClaudeDownload, A::ClaudeCancelDownload, A::ClaudeSignIn, A::ClaudeCancelSignIn, A::ClaudeSignOut] {
            client.agent_setup_action(&action).unwrap();
        }
        let answer = client.agent_setup_action(&A::ChatGptSignIn).unwrap();
        assert_eq!(answer.url.as_deref(), Some("https://auth.openai.com/oauth/authorize?x=1"));
        client.agent_setup_action(&A::ChatGptCancelSignIn).unwrap();
        client.agent_setup_action(&A::ChatGptSignOut).unwrap();
        client.agent_setup_action(&A::BuiltinDownload).unwrap();
        client.agent_setup_action(&A::Provider("openai".into())).unwrap();
        client.agent_setup_action(&A::OpenAiAuth("chatgpt".into())).unwrap();
        client.agent_setup_action(&A::Program { id: "codex".into(), program: "/opt/codex".into() }).unwrap();
        let seen = fake.seen.lock().unwrap();
        let lines: Vec<&str> = seen.iter().map(|s| s.line.as_str()).collect();
        assert_eq!(
            lines,
            [
                "GET /v1/settings/agent-setup HTTP/1.1",
                "POST /v1/settings/agent-setup/claude/download HTTP/1.1",
                "DELETE /v1/settings/agent-setup/claude/download HTTP/1.1",
                "POST /v1/settings/agent-setup/claude/sign-in HTTP/1.1",
                "DELETE /v1/settings/agent-setup/claude/sign-in HTTP/1.1",
                "POST /v1/settings/agent-setup/claude/sign-out HTTP/1.1",
                "POST /v1/settings/agent-setup/chatgpt/sign-in HTTP/1.1",
                "DELETE /v1/settings/agent-setup/chatgpt/sign-in HTTP/1.1",
                "POST /v1/settings/agent-setup/chatgpt/sign-out HTTP/1.1",
                "POST /v1/onboarding/builtin-agent/install HTTP/1.1",
                "GET /v1/settings/agent-setup HTTP/1.1",
                "PUT /v1/onboarding/builtin-agent/key HTTP/1.1",
                "GET /v1/settings/agent-setup HTTP/1.1",
                "PATCH /v1/settings HTTP/1.1",
                "GET /v1/settings/agent-setup HTTP/1.1",
                "PUT /v1/settings/agent-programs HTTP/1.1",
                "GET /v1/settings/agent-setup HTTP/1.1",
            ]
        );
        let body = |i: usize| serde_json::from_str::<serde_json::Value>(&seen[i].body).unwrap();
        assert_eq!(body(11), json!({"provider":"openai"}), "only the provider, so a saved key stays");
        assert_eq!(body(13), json!({"chat":{"builtinOpenAIAuth":"chatgpt"}}));
        assert_eq!(body(15), json!({"id":"codex","program":"/opt/codex"}));
    }

    #[test]
    fn an_older_server_and_the_mac_app_answer_the_agent_setup_with_404_and_503() {
        use crate::agent_setup::{AgentSetupError, AgentSetupModel, Phase};
        use crate::pages::PagesHost;
        for status in [404u16, 503] {
            let fake = serve(vec![(status, r#"{"error":{"code":"x","message":"no"}}"#)]);
            let client = Client::new(&fake.url, Some("t".into()));
            assert_eq!(PagesHost::agent_setup(&client), Err(AgentSetupError::Unsupported(status)));
            let fake = serve(vec![(status, r#"{"error":{"code":"x","message":"no"}}"#)]);
            let client = Client::new(&fake.url, Some("t".into()));
            let mut model = AgentSetupModel::default();
            model.load(&client);
            assert_eq!(model.phase, Phase::Unsupported(status));
        }
        // Any other failure keeps the host's words and is no reason to hide the groups.
        let fake = serve(vec![(403, r#"{"error":{"code":"desktop_only","message":"Only a phone or a desktop app paired with Studio can do this."}}"#)]);
        let client = Client::new(&fake.url, Some("t".into()));
        assert_eq!(PagesHost::agent_setup(&client), Err(AgentSetupError::Failed("Only a phone or a desktop app paired with Studio can do this.".into())));
    }

    #[test]
    fn the_composio_catalog_search_and_connect_routes_decode_the_hosts_answers() {
        let fake = serve(vec![
            (200, r#"{"categories":[{"name":"Design","apps":[{"slug":"figma","name":"Figma","description":"Read files.","category":"Design","sign_in":"browser","mark":null}]}],"total":2580}"#),
            (200, r#"{"apps":[{"slug":"acuity","name":"Acuity Scheduling","description":null,"category":null,"sign_in":"own_app","mark":"Needs your own OAuth app"}]}"#),
            (200, r#"{"connected":true}"#),
            (200, r#"{"url":"https://connect.example.com/x"}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let catalog = client.composio_catalog().unwrap();
        assert_eq!(catalog.total, 2580);
        assert_eq!(catalog.categories[0].apps[0].slug, "figma");
        let found = client.composio_search("acuity scheduling & more").unwrap();
        assert_eq!(found[0].sign_in, "own_app");
        let done = client.composio_connect("figma").unwrap();
        assert!(done.connected && done.url.is_none());
        assert_eq!(client.composio_connect("figma").unwrap().url.as_deref(), Some("https://connect.example.com/x"));
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "GET /v1/composio/catalog HTTP/1.1");
        assert_eq!(seen[1].line, "GET /v1/composio/search?q=acuity%20scheduling%20%26%20more HTTP/1.1");
    }

    #[test]
    fn the_connections_routes_send_each_action_to_its_route_and_decode_the_hosts_answers() {
        let fake = serve(vec![
            (200, r#"{"connections":[{"id":"c1","app":"notion","name":"Notion","route":"direct","url":"https://mcp.notion.com/mcp","enabled":true,"has_secret":true}],"problems":{"c2":"The server answered 502."}}"#),
            (200, r#"{"sign_in":"s1","url":"https://mcp.linear.app/authorize"}"#),
            (200, r#"{"state":"done","error":null,"connection_id":"c3"}"#),
            (200, r#"{}"#),
            (200, r#"{"connections":[]}"#),
            (200, r#"{"connections":[]}"#),
            (200, r#"{"tools":[{"name":"search","description":null}]}"#),
            (200, r#"{"connection":{"id":"c4","name":"Team","route":"custom","enabled":true,"has_secret":false}}"#),
            (200, r#"{"connection":{"id":"c4","name":"Team","route":"custom","enabled":true,"has_secret":false}}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let list = client.connections(true).unwrap();
        assert_eq!(list.connections[0].app.as_deref(), Some("notion"));
        assert_eq!(list.problems["c2"], "The server answered 502.");
        let started = client.connections_connect("linear").unwrap();
        assert_eq!((started.sign_in.as_deref(), started.connected), (Some("s1"), false));
        assert_eq!(client.connections_sign_in("s1").unwrap().connection_id.as_deref(), Some("c3"));
        client.connections_cancel_sign_in("s1").unwrap();
        assert!(client.connections_remove("c1").unwrap().connections.is_empty());
        assert!(client.connections_enable("c1", false).unwrap().connections.is_empty());
        assert_eq!(client.connections_test(&json!({"name": "Team"})).unwrap()[0].name, "search");
        assert_eq!(client.connections_add(&json!({"name": "Team"})).unwrap().connection.unwrap().id, "c4");
        assert_eq!(client.connections_update("c4", &json!({"name": "Team"})).unwrap().id, "c4");
        let seen = fake.seen.lock().unwrap();
        let lines: Vec<&str> = seen.iter().map(|r| r.line.as_str()).collect();
        assert_eq!(
            lines,
            [
                "GET /v1/connections?check=1 HTTP/1.1",
                "POST /v1/connections/apps/linear/connect HTTP/1.1",
                "GET /v1/connections/sign-ins/s1 HTTP/1.1",
                "DELETE /v1/connections/sign-ins/s1 HTTP/1.1",
                "DELETE /v1/connections/c1 HTTP/1.1",
                "PATCH /v1/connections/c1 HTTP/1.1",
                "POST /v1/connections/custom/test HTTP/1.1",
                "POST /v1/connections/custom HTTP/1.1",
                "PUT /v1/connections/custom/c4 HTTP/1.1",
            ]
        );
        assert_eq!(seen[5].body, r#"{"enabled":false}"#);
    }

    /// The port of the listener a relayed sign-in started, as the request told the host.
    fn relay_port(body: &str) -> u16 {
        let sent: serde_json::Value = serde_json::from_str(body).unwrap();
        let redirect = url::Url::parse(sent["redirect"].as_str().expect("the request carries a redirect")).unwrap();
        assert_eq!((redirect.scheme(), redirect.host_str(), redirect.path()), ("http", Some("127.0.0.1"), "/callback"));
        redirect.port().unwrap()
    }

    fn browser_returns(port: u16, target: &str) -> String {
        use std::io::{Read, Write};
        let mut stream = std::net::TcpStream::connect(("127.0.0.1", port)).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        stream.write_all(format!("GET {target} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n").as_bytes()).unwrap();
        let mut page = String::new();
        let _ = stream.read_to_string(&mut page);
        page
    }

    fn wait_for_requests(fake: &super::fake::Fake, count: usize) {
        for _ in 0..200 {
            if fake.seen.lock().unwrap().len() >= count {
                return;
            }
            std::thread::sleep(Duration::from_millis(25));
        }
        panic!("the host got {} requests, not {count}", fake.seen.lock().unwrap().len());
    }

    fn setup_answer(extra: &str) -> &'static str {
        Box::leak(
            format!(r#"{{"claude":{{"state":"ready","source":"user","auth":"signing_in"}},"builtin":{{"chatgpt":{{"state":"signing_in"}}}},"programs":[]{extra}}}"#)
                .into_boxed_str(),
        )
    }

    fn transport_message(error: ClientError) -> String {
        match error {
            ClientError::Transport(message) => message,
            other => panic!("not a transport error: {other:?}"),
        }
    }

    #[test]
    fn a_chatgpt_sign_in_for_a_server_on_another_computer_listens_on_1455_and_posts_the_callback() {
        let _turn = crate::sign_in_relay::TEST_TURN.lock().unwrap_or_else(|e| e.into_inner());
        // A busy port is a sentence, and the host is not asked.
        let holder = std::net::TcpListener::bind(("127.0.0.1", 1455)).expect("port 1455 must be free for this test");
        let fake = serve(vec![]);
        let busy = transport_message(Client::new(&fake.url, Some("t".into())).chatgpt_sign_in_with(true).unwrap_err());
        assert!(busy.starts_with("This computer could not listen on port 1455"), "{busy}");
        assert!(fake.seen.lock().unwrap().is_empty());
        drop(holder);

        let fake = serve(vec![
            (200, setup_answer(r#","url":"https://auth.openai.com/oauth/authorize?client_id=c&state=right","redirect_id":"r1""#)),
            (200, "{}"),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let answer = client.chatgpt_sign_in_with(true).unwrap();
        assert_eq!(answer.url.as_deref(), Some("https://auth.openai.com/oauth/authorize?client_id=c&state=right"));
        let sent: serde_json::Value = serde_json::from_str(&fake.seen.lock().unwrap()[0].body).unwrap();
        assert_eq!(sent, json!({ "redirect": "http://localhost:1455/auth/callback" }));
        let wrong = browser_returns(1455, "/auth/callback?code=the-code&state=wrong");
        assert!(wrong.starts_with("HTTP/1.1 400"), "{wrong}");
        assert_eq!(fake.seen.lock().unwrap().len(), 1, "a callback with another state is not posted");
        let right = browser_returns(1455, "/auth/callback?code=the-code&state=right");
        assert!(right.starts_with("HTTP/1.1 200"), "{right}");
        wait_for_requests(&fake, 2);
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[1].line, "POST /v1/redirects/r1 HTTP/1.1");
        let posted: serde_json::Value = serde_json::from_str(&seen[1].body).unwrap();
        assert_eq!(posted, json!({ "url": "http://localhost:1455/auth/callback?code=the-code&state=right" }));
    }

    #[test]
    fn a_claude_sign_in_listens_on_the_port_the_host_names_and_posts_the_return() {
        let _turn = crate::sign_in_relay::TEST_TURN.lock().unwrap_or_else(|e| e.into_inner());
        let port = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap().local_addr().unwrap().port();
        let fake = serve(vec![
            (200, setup_answer(&format!(r#","url":"https://claude.example.test/oauth/authorize?redirect_uri=x&state=right","redirect_id":"c1","port":{port},"path":"/callback""#))),
            (200, "{}"),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let answer = client.claude_sign_in_with(true).unwrap();
        assert_eq!(answer.url.as_deref(), Some("https://claude.example.test/oauth/authorize?redirect_uri=x&state=right"));
        assert_eq!(answer.relay_unavailable, None);
        let sent: serde_json::Value = serde_json::from_str(&fake.seen.lock().unwrap()[0].body).unwrap();
        assert_eq!(sent, json!({ "relay": true }), "the request names no address, the host does");
        browser_returns(port, "/callback?code=the-code&state=right");
        wait_for_requests(&fake, 2);
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[1].line, "POST /v1/redirects/c1 HTTP/1.1");
        let posted: serde_json::Value = serde_json::from_str(&seen[1].body).unwrap();
        assert_eq!(posted, json!({ "url": format!("http://localhost:{port}/callback?code=the-code&state=right") }));
    }

    #[test]
    fn a_claude_port_that_is_busy_here_ends_the_sign_in_on_the_host_and_says_so() {
        let _turn = crate::sign_in_relay::TEST_TURN.lock().unwrap_or_else(|e| e.into_inner());
        let holder = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = holder.local_addr().unwrap().port();
        let fake = serve(vec![
            (200, setup_answer(&format!(r#","url":"https://claude.example.test/oauth/authorize?state=right","redirect_id":"c1","port":{port},"path":"/callback""#))),
            (200, r#"{"claude":{"state":"ready","source":"user","auth":"signed_out"},"builtin":{},"programs":[]}"#),
        ]);
        let answer = Client::new(&fake.url, Some("t".into())).claude_sign_in_with(true).unwrap();
        assert_eq!(answer.relay_unavailable, Some(format!("this computer could not listen on port {port}")));
        assert_eq!(answer.url, None, "an address that cannot finish here is not opened");
        assert_eq!(answer.claude.auth, "signed_out");
        assert_eq!(fake.seen.lock().unwrap()[1].line, "DELETE /v1/settings/agent-setup/claude/sign-in HTTP/1.1");
    }

    #[test]
    fn a_host_that_cannot_relay_the_claude_sign_in_gives_its_reason_and_nothing_listens() {
        let _turn = crate::sign_in_relay::TEST_TURN.lock().unwrap_or_else(|e| e.into_inner());
        let fake = serve(vec![(
            200,
            r#"{"claude":{"state":"ready","source":"user","auth":"signed_out"},"builtin":{},"programs":[],"relay_unavailable":"Claude Code gave no sign-in address that can be passed on"}"#,
        )]);
        let answer = Client::new(&fake.url, Some("t".into())).claude_sign_in_with(true).unwrap();
        assert_eq!(answer.relay_unavailable.as_deref(), Some("Claude Code gave no sign-in address that can be passed on"));
        assert_eq!(fake.seen.lock().unwrap().len(), 1, "no listener, no second request");
    }

    #[test]
    fn cancel_stops_the_relay_of_a_claude_sign_in_and_frees_its_port() {
        let _turn = crate::sign_in_relay::TEST_TURN.lock().unwrap_or_else(|e| e.into_inner());
        use crate::agent_setup::SetupAction;
        let port = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap().local_addr().unwrap().port();
        let fake = serve(vec![
            (200, setup_answer(&format!(r#","url":"https://claude.example.test/oauth/authorize?state=right","redirect_id":"c1","port":{port},"path":"/callback""#))),
            (200, r#"{"claude":{"state":"ready","source":"user","auth":"signed_out"},"builtin":{},"programs":[]}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        client.claude_sign_in_with(true).unwrap();
        assert!(std::net::TcpListener::bind(("127.0.0.1", port)).is_err(), "the app listens while the sign-in waits");
        client.agent_setup_action(&SetupAction::ClaudeCancelSignIn).unwrap();
        let mut free = false;
        for _ in 0..100 {
            if std::net::TcpListener::bind(("127.0.0.1", port)).is_ok() {
                free = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(25));
        }
        assert!(free, "Cancel closes the listener");
    }

    #[test]
    fn a_server_on_this_computer_sends_no_redirect_and_no_relay_for_the_two_agent_sign_ins() {
        let fake = serve(vec![(200, setup_answer("")), (200, setup_answer(""))]);
        let client = Client::new(&fake.url, Some("t".into()));
        client.chatgpt_sign_in_with(false).unwrap();
        client.claude_sign_in_with(false).unwrap();
        for request in fake.seen.lock().unwrap().iter() {
            assert_eq!(serde_json::from_str::<serde_json::Value>(&request.body).unwrap(), json!({}), "{}", request.line);
        }
        // `A::ChatGptSignIn` and `A::ClaudeSignIn` ask `relays()`, which a loopback address answers false.
        assert!(!client.relays());
    }

    #[test]
    fn a_composio_sign_in_for_a_server_on_another_computer_listens_sends_redirect_and_posts_the_callback() {
        let fake = serve(vec![
            (200, r#"{"url":"https://auth.composio.dev/authorize?client_id=c&state=right","redirect_id":"r1"}"#),
            (200, r#"{}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let page = client.composio_sign_in_with(true).unwrap();
        assert_eq!(page, "https://auth.composio.dev/authorize?client_id=c&state=right");
        let port = relay_port(&fake.seen.lock().unwrap()[0].body);
        // A callback of another window is refused and not posted.
        let refused = browser_returns(port, "/callback?code=the-code&state=wrong");
        assert!(refused.starts_with("HTTP/1.1 400"), "{refused}");
        assert_eq!(fake.seen.lock().unwrap().len(), 1);
        let accepted = browser_returns(port, "/callback?code=the-code&state=right");
        assert!(accepted.contains("You can close this tab"), "{accepted}");
        wait_for_requests(&fake, 2);
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[1].line, "POST /v1/redirects/r1 HTTP/1.1");
        assert_eq!(seen[1].body, format!(r#"{{"url":"http://127.0.0.1:{port}/callback?code=the-code&state=right"}}"#));
    }

    #[test]
    fn a_direct_app_and_an_oauth_custom_server_relay_and_a_token_server_does_not() {
        let fake = serve(vec![
            (200, r#"{"sign_in":"s1","url":"https://auth.example.com/authorize?state=a","redirect_id":"r1"}"#),
            (200, r#"{}"#),
            (200, r#"{"sign_in":"s2","url":"https://mcp.example.com/authorize?state=b","redirect_id":"r2"}"#),
            (200, r#"{}"#),
            (200, r#"{"connection":{"id":"c4","name":"Team","route":"custom","enabled":true,"has_secret":true}}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let started = client.connections_connect_with("notion", true).unwrap();
        assert_eq!(started.sign_in.as_deref(), Some("s1"));
        browser_returns(relay_port(&fake.seen.lock().unwrap()[0].body), "/callback?code=c&state=a");
        wait_for_requests(&fake, 2);

        let oauth = json!({"name": "Mine", "url": "https://mcp.example.com/mcp", "auth": "oauth"});
        let added = client.connections_add_with(&oauth, true).unwrap();
        assert_eq!(added.sign_in.as_deref(), Some("s2"));
        browser_returns(relay_port(&fake.seen.lock().unwrap()[2].body), "/callback?code=c&state=b");
        wait_for_requests(&fake, 4);

        let token = json!({"name": "Team", "url": "https://mcp.example.com/mcp", "auth": "token", "token": "secret-token"});
        assert_eq!(client.connections_add_with(&token, true).unwrap().connection.unwrap().id, "c4");
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[1].line, "POST /v1/redirects/r1 HTTP/1.1");
        assert_eq!(seen[3].line, "POST /v1/redirects/r2 HTTP/1.1");
        assert!(!seen[4].body.contains("redirect"), "a token server never returns to this computer: {}", seen[4].body);
    }

    #[test]
    fn a_server_on_this_computer_sends_no_redirect_and_starts_no_listener() {
        let fake = serve(vec![
            (200, r#"{"url":"https://auth.composio.dev/authorize?state=s"}"#),
            (200, r#"{"sign_in":"s1","url":"https://auth.example.com/authorize"}"#),
            (200, r#"{"sign_in":"s2","url":"https://mcp.example.com/authorize"}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        assert!(!client.relays(), "a loopback address needs no relay");
        client.composio_sign_in().unwrap();
        client.connections_connect("notion").unwrap();
        client.connections_add(&json!({"name": "Mine", "url": "https://mcp.example.com/mcp", "auth": "oauth"})).unwrap();
        for request in fake.seen.lock().unwrap().iter() {
            assert!(!request.body.contains("redirect"), "{}", request.body);
        }
        assert!(Client::new("https://192.168.1.20:7777", None).relays());
    }

    #[test]
    fn the_composio_sign_in_is_cancelled_by_route_and_a_host_with_no_redirect_id_is_not_relayed() {
        let fake = serve(vec![
            (200, r#"{"url":"https://auth.composio.dev/authorize?state=s"}"#),
            (200, r#"{"state":"signed_out","error":"The sign-in was cancelled."}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        client.composio_sign_in_with(true).unwrap();
        assert!(fake.seen.lock().unwrap()[0].body.contains("redirect"), "the request still offered an address");
        client.composio_cancel_sign_in().unwrap();
        assert_eq!(fake.seen.lock().unwrap()[1].line, "DELETE /v1/composio/sign-in HTTP/1.1");
    }

    #[test]
    fn the_composio_sign_in_posts_and_answers_the_page_to_open() {
        let fake = serve(vec![
            (200, r#"{"url":"https://auth.composio.dev/authorize?state=s"}"#),
            (503, r#"{"error":{"code":"unavailable","message":"Signing in with the browser is not available on this host"}}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        assert_eq!(client.composio_sign_in().unwrap(), "https://auth.composio.dev/authorize?state=s");
        assert_eq!(host_message(&client.composio_sign_in().unwrap_err()), "Signing in with the browser is not available on this host");
        assert_eq!(fake.seen.lock().unwrap()[0].line, "POST /v1/composio/sign-in HTTP/1.1");
    }

    #[test]
    fn the_screen_extras_read_the_settings_screen_route() {
        let fake = serve(vec![(200, r#"{"last_skip":"Password field","actions":[]}"#)]);
        let client = Client::new(&fake.url, Some("t".into()));
        assert_eq!(client.screen_extras().unwrap().last_skip.as_deref(), Some("Password field"));
        assert_eq!(fake.seen.lock().unwrap()[0].line, "GET /v1/settings/screen HTTP/1.1");
    }

    #[test]
    fn the_meeting_page_routes_send_each_action_to_its_route_and_decode_the_clip() {
        use crate::meeting_page::MeetingAction as A;
        let state = r#"{"recording_supported":true,"keep_recordings":"7"}"#;
        let fake = serve(vec![
            (200, state),
            (200, state),
            (200, state),
            (200, state),
            (200, state),
            (200, state),
            (200, state),
            (200, state),
            (200, r#"{"key":"a2V5"}"#),
            (200, r#"{"wav":"AQID","seconds":1.0}"#),
            (503, r#"{"error":{"code":"unavailable","message":"Meeting recording is not available on this host"}}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        for action in [
            A::KeepRecordings("7".into()),
            A::Name { speaker: 2, name: "Sam".into() },
            A::Dismiss { speaker: 3, mixed: true },
            A::RegenerateSummary,
            A::RenameVoice { id: "v 1".into(), name: "Sam Lee".into() },
            A::ForgetVoice("v 1".into()),
            A::ForgetAllVoices,
            A::EnterVoiceKey("a2V5".into()),
        ] {
            assert_eq!(client.meeting_action(&action).unwrap().keep_recordings, "7");
        }
        assert_eq!(client.meeting_voice_key().unwrap(), "a2V5");
        assert_eq!(client.meeting_clip(2).unwrap(), vec![1, 2, 3]);
        assert_eq!(host_message(&client.meeting_state().unwrap_err()), "Meeting recording is not available on this host");
        let seen = fake.seen.lock().unwrap();
        let lines: Vec<_> = seen.iter().map(|s| s.line.as_str()).collect();
        assert_eq!(
            lines,
            [
                "PUT /v1/settings/meetings/keep-recordings HTTP/1.1",
                "POST /v1/settings/meetings/speakers/2 HTTP/1.1",
                "POST /v1/settings/meetings/speakers/3 HTTP/1.1",
                "POST /v1/settings/meetings/regenerate-summary HTTP/1.1",
                "PATCH /v1/settings/meetings/voices/v%201 HTTP/1.1",
                "DELETE /v1/settings/meetings/voices/v%201 HTTP/1.1",
                "POST /v1/settings/meetings/voices/forget-all HTTP/1.1",
                "PUT /v1/settings/meetings/voice-key HTTP/1.1",
                "GET /v1/settings/meetings/voice-key HTTP/1.1",
                "GET /v1/settings/meetings/speakers/2/clip HTTP/1.1",
                "GET /v1/settings/meetings HTTP/1.1",
            ]
        );
        assert_eq!(seen[0].body, r#"{"value":"7"}"#);
        assert_eq!(seen[2].body, r#"{"dismiss":true,"mixed":true}"#);
        assert_eq!(seen[6].body, r#"{"confirm":true}"#);
        assert_eq!(seen[7].body, r#"{"key":"a2V5"}"#);
    }

    #[test]
    fn the_recording_pill_routes_read_the_state_start_and_stop() {
        let fake = serve(vec![
            (200, r#"{"phase":"recording","app_name":"Zoom","elapsed_seconds":12.0,"current_speaker":"Sam","recording_supported":true}"#),
            (200, "{}"),
            (200, "{}"),
            (200, "{}"),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let live = client.meeting_live().unwrap();
        assert_eq!((live.app_name.as_str(), live.current_speaker.as_deref(), live.recording_supported), ("Zoom", Some("Sam"), true));
        client.start_meeting(Some("us.zoom.xos")).unwrap();
        client.start_meeting(None).unwrap();
        client.stop_meeting().unwrap();
        let seen = fake.seen.lock().unwrap();
        let lines: Vec<_> = seen.iter().map(|s| s.line.as_str()).collect();
        assert_eq!(
            lines,
            ["GET /v1/meetings/state HTTP/1.1", "POST /v1/meetings/start HTTP/1.1", "POST /v1/meetings/start HTTP/1.1", "POST /v1/meetings/stop HTTP/1.1"]
        );
        assert_eq!(seen[1].body, r#"{"app":"us.zoom.xos"}"#);
        assert_eq!(seen[2].body, "{}");
    }

    #[test]
    fn renaming_a_speaker_on_the_transcript_page_sends_the_label_and_the_name() {
        let fake = serve(vec![(200, "{}"), (200, "{}")]);
        let client = Client::new(&fake.url, Some("t".into()));
        client.meeting_suggestion("m 1", "speaker", json!({ "label": "Speaker 2", "name": "Sam Lee" })).unwrap();
        // The Swift app merges two voices by naming the second one with the first one's name, so that is a plain Name action.
        client.meeting_action(&crate::meeting_page::MeetingAction::Name { speaker: 3, name: "Sam Lee".into() }).unwrap();
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "POST /v1/meetings/m%201/speaker HTTP/1.1");
        assert_eq!(seen[0].body, r#"{"label":"Speaker 2","name":"Sam Lee"}"#);
        assert_eq!(seen[1].line, "POST /v1/settings/meetings/speakers/3 HTTP/1.1");
        assert_eq!(seen[1].body, r#"{"name":"Sam Lee"}"#);
    }

    #[test]
    fn bubbles_are_read_from_the_bubbles_route() {
        let fake = serve(vec![(
            200,
            r#"{"bubbles":[{"id":"b1","symbol":"x","title":"Done","body":"All green","lines":[],"actions":[],"mac_only":false}]}"#,
        )]);
        let bubbles = Client::new(&fake.url, Some("t".into())).bubbles().unwrap();
        assert_eq!(bubbles[0].title, "Done");
        assert_eq!(bubbles[0].body.as_deref(), Some("All green"));
    }

    #[test]
    fn the_settings_routes_send_their_bodies_and_a_refusal_carries_the_hosts_message() {
        let fake = serve(vec![
            (200, r#"{"memory":{"reflect":true}}"#),
            (400, r#"{"error":{"code":"invalid","message":"\"journal.retentionDays\" must be a whole number from 7 to 3650"}}"#),
            (200, r#"{"key_set":true}"#),
            (200, r#"{"url":"https://connect.example.com/slack"}"#),
            (200, r#"{"deleted":"r1"}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let answer = client
            .patch_settings(&json!({"memory": {"reflect": true}}))
            .unwrap();
        assert_eq!(answer["memory"]["reflect"], true);
        let refused = client
            .patch_settings(&json!({"journal": {"retentionDays": 3}}))
            .unwrap_err();
        assert_eq!(
            host_message(&refused),
            "\"journal.retentionDays\" must be a whole number from 7 to 3650"
        );
        assert!(client.put_voice_key("sk-1").unwrap());
        assert_eq!(
            client.composio_connect("slack").unwrap().url.as_deref(),
            Some("https://connect.example.com/slack")
        );
        client.delete_writing_rule("r1").unwrap();
        let seen = fake.seen.lock().unwrap();
        let lines: Vec<_> = seen.iter().map(|s| s.line.as_str()).collect();
        assert_eq!(
            lines,
            [
                "PATCH /v1/settings HTTP/1.1",
                "PATCH /v1/settings HTTP/1.1",
                "PUT /v1/settings/voice-key HTTP/1.1",
                "POST /v1/composio/apps/slack/connect HTTP/1.1",
                "DELETE /v1/writing-style/r1 HTTP/1.1",
            ]
        );
        assert_eq!(seen[0].body, r#"{"memory":{"reflect":true}}"#);
        assert_eq!(seen[2].body, r#"{"key":"sk-1"}"#);
        assert_eq!(seen[0].header("Authorization"), Some("Bearer t"));
    }

    #[test]
    fn the_device_routes_list_devices_and_put_the_switch() {
        let fake = serve(vec![
            (
                200,
                r#"{"devices":[{"id":"d1","name":"OFFICE-PC","kind":"windows","screen":false,"this_device":true,"last_seen":"2027-01-15T07:55:00Z"},{"id":"d 2","name":"Work iPhone","kind":"phone","screen":true,"this_device":false}]}"#,
            ),
            (200, r#"{"id":"d 2","screen":false}"#),
            (404, r#"{"error":{"code":"not_found","message":"no such device"}}"#),
            (403, r#"{"error":{"code":"desktop_only","message":"only the desktop app on the machine that runs ironpet may do this"}}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let devices = client.devices().unwrap();
        assert_eq!(devices.len(), 2);
        assert!(devices[0].this_device);
        assert_eq!(devices[0].last_seen.as_deref(), Some("2027-01-15T07:55:00Z"));
        assert!(devices[1].screen);
        assert_eq!(devices[1].last_seen, None);
        assert!(!client.set_device_screen("d 2", false).unwrap());
        let missing = client.set_device_screen("gone", true).unwrap_err();
        assert_eq!(host_message(&missing), "no such device");
        let refused = client.devices().unwrap_err();
        assert_eq!(
            host_message(&refused),
            "only the desktop app on the machine that runs ironpet may do this"
        );
        let seen = fake.seen.lock().unwrap();
        let lines: Vec<_> = seen.iter().map(|s| s.line.as_str()).collect();
        assert_eq!(
            lines,
            [
                "GET /v1/devices HTTP/1.1",
                "PUT /v1/devices/d%202/screen HTTP/1.1",
                "PUT /v1/devices/gone/screen HTTP/1.1",
                "GET /v1/devices HTTP/1.1",
            ]
        );
        assert_eq!(seen[1].body, r#"{"enabled":false}"#);
        assert_eq!(seen[2].body, r#"{"enabled":true}"#);
        assert_eq!(seen[1].header("authorization"), Some("Bearer t"));
    }

    #[test]
    fn the_data_routes_send_confirm_only_where_the_host_asks_for_it() {
        let fake = serve(vec![
            (200, r#"{"ref":"fact_9","page":"me","text":"Usually works: Any time"}"#),
            (200, r#"{"forgotten":"fact_9"}"#),
            (200, r##"{"files":[{"name":"me.md","content":"# Me"},{"name":"people/ada.md","content":"# Ada"}]}"##),
            (200, r#"{"forgotten":true}"#),
            (200, r#"{"cleared":true}"#),
            (200, r#"{"deleted":true}"#),
            (200, r#"{"started":true}"#),
            (200, r#"{"ok":false,"message":"The server answered 401."}"#),
            (503, r#"{"error":{"code":"unavailable","message":"Screen capture is not available on this host"}}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        assert_eq!(client.add_fact("me", "Usually works: Any time").unwrap(), "fact_9");
        client.forget_fact("fact_9").unwrap();
        let files = client.export_memory().unwrap();
        assert_eq!(files.len(), 2);
        assert_eq!(files[1].name, "people/ada.md");
        client.forget_all_memory().unwrap();
        client.clear_journal().unwrap();
        client.delete_captures().unwrap();
        client.review_inbox().unwrap();
        let test = client.voice_test().unwrap();
        assert!(!test.ok);
        assert_eq!(test.message, "The server answered 401.");
        let refused = client.delete_captures().unwrap_err();
        assert_eq!(host_message(&refused), "Screen capture is not available on this host");
        let seen = fake.seen.lock().unwrap();
        let lines: Vec<_> = seen.iter().map(|s| s.line.as_str()).collect();
        assert_eq!(
            lines,
            [
                "POST /v1/memory/facts HTTP/1.1",
                "DELETE /v1/memory/facts/fact_9 HTTP/1.1",
                "GET /v1/memory/export HTTP/1.1",
                "POST /v1/memory/forget-all HTTP/1.1",
                "POST /v1/journal/clear HTTP/1.1",
                "POST /v1/screen/captures/delete HTTP/1.1",
                "POST /v1/inbox/review HTTP/1.1",
                "POST /v1/settings/voice-test HTTP/1.1",
                "POST /v1/screen/captures/delete HTTP/1.1",
            ]
        );
        assert_eq!(seen[0].body, r#"{"page":"me","text":"Usually works: Any time"}"#);
        for confirmed in [3, 4, 5] {
            assert_eq!(seen[confirmed].body, r#"{"confirm":true}"#);
        }
    }
}
