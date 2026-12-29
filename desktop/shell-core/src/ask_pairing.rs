//! Pairing by asking: the first-start screen asks a server it found on the network to show an Allow request. A person who sits at a
//! computer already connected to that server presses Allow. The same six digits show on both screens, so a device in between, with a
//! certificate of its own, makes the two screens differ. This mirrors `AskPairingFlow` and `PairingComparison` in
//! `Sources/IronPetKit/PhoneStartedPairing.swift`.
//!
//! The ask goes over TLS that accepts any certificate and records its SHA-256 (`ServerTrust::AcceptAny`). It carries no token and no
//! code. The reveal, every poll and every later call pin that certificate.

use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::client::{Client, ClientError};
use crate::discovery::FoundServer;
use crate::models::PairStatus;
use crate::pairing::{new_pairing_id, revoke_unsaved, Pairing, PairingStore};
use crate::tls::{SeenCertificate, ServerTrust};
use crate::CLIENT_KIND;

/// The most and the fewest characters of a nonce the server accepts.
const NONCE_LENGTH: std::ops::RangeInclusive<usize> = 16..=64;

/// Six digits from `SHA-256("ironpet-pair|" + fingerprint + "|" + client nonce + "|" + server nonce)`. The server shows the same.
pub fn code(fingerprint: &str, client_nonce: &str, server_nonce: &str) -> String {
    let text = format!("ironpet-pair|{}|{client_nonce}|{server_nonce}", fingerprint.to_lowercase());
    let digest = Sha256::digest(text.as_bytes());
    let value = digest.iter().take(4).fold(0u32, |acc, byte| (acc << 8) | u32::from(*byte));
    format!("{:06}", value % 1_000_000)
}

/// The commitment sent before the server's nonce is known: the SHA-256 of the nonce text, as lowercase hex.
pub fn commit(nonce: &str) -> String {
    Sha256::digest(nonce.as_bytes()).iter().map(|b| format!("{b:02x}")).collect()
}

/// 16 random bytes as 32 lowercase hex digits.
pub fn new_nonce() -> String {
    // The pairing id is 128 random bits as hex, the same shape.
    new_pairing_id()
}

/// `POST /v1/pair/ask`.
#[derive(Debug, Clone, Serialize)]
pub struct AskRequest {
    pub device_name: String,
    pub nonce_commit: String,
    pub device_kind: String,
}

/// The server's `202` answer to the ask.
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct AskAccepted {
    pub pairing_id: String,
    pub secret: String,
    #[serde(default = "default_expiry")]
    pub expires_in: u64,
    #[serde(default)]
    pub mac_nonce: String,
    /// The kind the server recorded for the request. A server that does not know this kind of ask leaves it out.
    #[serde(default)]
    pub device_kind: Option<String>,
}

fn default_expiry() -> u64 {
    120
}

/// Why asking did not give a pairing.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AskError {
    /// The person pressed Deny on the connected computer.
    Denied,
    /// Nobody answered in time.
    Expired,
    /// The server already holds another request (answer 429).
    Busy,
    /// The server does not know this kind of ask, so it cannot show the request to anyone.
    OldServer,
    /// The person pressed Cancel.
    Cancelled,
    /// The server did not answer, or answered something unusable. The text says what.
    Unreachable(String),
}

impl std::fmt::Display for AskError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Denied => f.write_str("the request was denied"),
            Self::Expired => f.write_str("nobody allowed the request in time"),
            Self::Busy => f.write_str("the server is waiting for another approval"),
            Self::OldServer => f.write_str("the server runs an older IronPet that cannot approve a computer this way"),
            Self::Cancelled => f.write_str("cancelled"),
            Self::Unreachable(text) => f.write_str(text),
        }
    }
}

impl std::error::Error for AskError {}

fn unreachable(error: ClientError) -> AskError {
    AskError::Unreachable(error.to_string())
}

/// Asks `server` to pair and waits for the answer. `on_code` runs once with the six digits when the server holds the request.
/// `cancelled` is looked at before each poll. The result carries the certificate seen when asking as its pin.
pub fn ask_pairing(
    server: &FoundServer,
    device_name: &str,
    on_code: &mut dyn FnMut(String),
    poll_interval: Duration,
    cancelled: &dyn Fn() -> bool,
) -> Result<Pairing, AskError> {
    // Plain http never carries an ask to another computer.
    if !server.base_url.starts_with("https://") {
        return Err(AskError::Unreachable("The server address must start with https.".into()));
    }
    let seen = SeenCertificate::new();
    let asker = Client::with_trust(&server.base_url, None, ServerTrust::AcceptAny(seen.clone()));
    let nonce = new_nonce();
    // Commit first and reveal after the server's nonce is in: a device in between cannot choose a nonce that makes the digits match.
    let accepted = match asker.pair_ask(&AskRequest {
        device_name: device_name.to_string(),
        nonce_commit: commit(&nonce),
        device_kind: CLIENT_KIND.to_string(),
    }) {
        Ok(accepted) => accepted,
        Err(ClientError::Api { status: 429, .. }) => return Err(AskError::Busy),
        // A server from before the ask has no such route.
        Err(ClientError::Api { status: 404 | 405, .. }) => return Err(AskError::OldServer),
        Err(e) => return Err(unreachable(e)),
    };
    // A server that answers without the kind it recorded does not show who asks. Its request is not revealed.
    if accepted.device_kind.as_deref() != Some(CLIENT_KIND) {
        return Err(AskError::OldServer);
    }
    let Some(fingerprint) = seen.fingerprint() else {
        return Err(AskError::Unreachable("The server did not show a certificate.".into()));
    };
    if !NONCE_LENGTH.contains(&accepted.mac_nonce.len()) {
        return Err(AskError::Unreachable("The server sent an answer this app does not understand.".into()));
    }
    // From here on only the certificate seen when asking is accepted, so a server swapped in is refused.
    let client = Client::with_trust(&server.base_url, None, ServerTrust::Pinned(fingerprint.clone()));
    client.pair_reveal(&accepted.pairing_id, &accepted.secret, &nonce).map_err(unreachable)?;
    on_code(code(&fingerprint, &nonce, &accepted.mac_nonce));
    let deadline = Instant::now() + Duration::from_secs(accepted.expires_in.clamp(1, 300));
    let mut failures = 0;
    while Instant::now() < deadline {
        if cancelled() {
            return Err(AskError::Cancelled);
        }
        match client.poll_pairing(&accepted.pairing_id, &accepted.secret) {
            Ok(poll) => {
                failures = 0;
                match poll.status {
                    PairStatus::Pending => std::thread::sleep(poll_interval),
                    PairStatus::Denied => return Err(AskError::Denied),
                    PairStatus::Expired => return Err(AskError::Expired),
                    PairStatus::Allowed => {
                        let (Some(token), Some(device_id)) = (poll.token, poll.device_id) else {
                            return Err(AskError::Unreachable("The server allowed this computer but sent no token.".into()));
                        };
                        return Ok(Pairing {
                            base_url: server.base_url.clone(),
                            token,
                            device_id,
                            node_id: poll.node_id.or_else(|| server.node_id.clone()),
                            host_name: poll.name.filter(|n| !n.trim().is_empty()).or_else(|| Some(server.name.clone())),
                            fingerprint: Some(fingerprint),
                            pairing_id: Some(new_pairing_id()),
                        });
                    }
                }
            }
            // A short loss of the network does not end the wait.
            Err(e) => {
                failures += 1;
                if failures >= 3 {
                    return Err(unreachable(e));
                }
                std::thread::sleep(poll_interval);
            }
        }
    }
    Err(AskError::Expired)
}

/// `ask_pairing`, then the check of the new token with `GET /v1/devices/me`, then the save in `store`. A token that is refused or
/// cannot be saved is revoked on the server.
pub fn ask_and_save(
    server: &FoundServer,
    device_name: &str,
    store: &PairingStore,
    on_code: &mut dyn FnMut(String),
    poll_interval: Duration,
    cancelled: &dyn Fn() -> bool,
) -> Result<Pairing, AskError> {
    let pairing = ask_pairing(server, device_name, on_code, poll_interval, cancelled)?;
    // Cancel pressed while the last poll was in flight: the person left this screen, so the token is not kept.
    if cancelled() {
        revoke_unsaved(&pairing);
        return Err(AskError::Cancelled);
    }
    if let Err(e) = Client::for_pairing(&pairing).check_token() {
        revoke_unsaved(&pairing);
        return Err(unreachable(e));
    }
    if let Err(e) = store.save(&pairing) {
        revoke_unsaved(&pairing);
        return Err(AskError::Unreachable(format!("Could not save the pairing. {e}")));
    }
    Ok(pairing)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tls::testing::{read_request, serve};
    use std::io::Write;
    use std::sync::{Arc, Mutex};

    #[test]
    fn the_digits_and_the_commitment_equal_the_servers() {
        // The same vector the Swift side asserts.
        let fingerprint = "ab".repeat(32);
        assert_eq!(code(&fingerprint, "00112233445566778899aabbccddeeff", "ffeeddccbbaa99887766554433221100"), "506943");
        assert_eq!(commit("00112233445566778899aabbccddeeff"), "5947d7c33d783f94b3b4c1a96ebc8991ed28f1b069b71e03376cba8caa98a720");
        assert_eq!(code(&fingerprint.to_uppercase(), "00112233445566778899aabbccddeeff", "ffeeddccbbaa99887766554433221100"), "506943");
    }

    #[test]
    fn a_nonce_is_32_hex_digits_and_new_each_time() {
        let (a, b) = (new_nonce(), new_nonce());
        assert_eq!(a.len(), 32);
        assert!(a.chars().all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase()));
        assert_ne!(a, b);
    }

    /// A TLS server that answers the ask, the reveal and the polls from a script. Each request line and body is logged.
    struct Script {
        ask: (u16, String),
        polls: Vec<String>,
    }

    fn answer(stream: &mut crate::tls::testing::ServerStream, status: u16, body: &str) {
        let reason = if status == 202 { "Accepted" } else { "OK" };
        let _ = write!(stream, "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
        let _ = stream.flush();
    }

    fn run(script: Script) -> (crate::tls::testing::TlsServer, Arc<Mutex<Vec<String>>>) {
        let seen = Arc::new(Mutex::new(Vec::new()));
        let log = seen.clone();
        let polls = Arc::new(Mutex::new(script.polls.into_iter()));
        let ask = script.ask;
        let server = serve(move |mut stream, bytes| {
            let Some(request) = read_request(&mut stream, &bytes) else { return };
            log.lock().unwrap().push(request.clone());
            if request.starts_with("POST /v1/pair/ask") {
                answer(&mut stream, ask.0, &ask.1);
            } else if request.starts_with("POST /v1/pair/p1/reveal") {
                answer(&mut stream, 200, "{}");
            } else if request.starts_with("GET /v1/pair/p1") {
                let body = polls.lock().unwrap().next().unwrap_or_else(|| r#"{"status":"pending"}"#.into());
                answer(&mut stream, 200, &body);
            } else {
                answer(&mut stream, 404, r#"{"error":{"code":"not_found","message":"no"}}"#);
            }
        });
        (server, seen)
    }

    const ACCEPTED: &str = r#"{"pairing_id":"p1","secret":"s3cret-value","expires_in":120,"mac_nonce":"ffeeddccbbaa99887766554433221100","device_kind":"windows"}"#;

    fn found(address: &str) -> FoundServer {
        FoundServer { key: "Studio._ironpet._tcp.local.".into(), name: "Studio".into(), node_id: Some("n-1".into()), base_url: address.into() }
    }

    fn ask(server: &crate::tls::testing::TlsServer) -> (Result<Pairing, AskError>, Vec<String>) {
        let mut codes = Vec::new();
        let result = ask_pairing(&found(&server.address), "Office PC", &mut |c| codes.push(c), Duration::from_millis(10), &|| false);
        (result, codes)
    }

    #[test]
    fn an_allowed_ask_gives_a_pairing_pinned_to_the_certificate_seen_when_asking() {
        let allowed = r#"{"status":"allowed","token":"tok-abcdef-123","device_id":"dev_9","node_id":"n-1","name":"Studio Mac"}"#;
        let (server, seen) = run(Script { ask: (202, ACCEPTED.into()), polls: vec![r#"{"status":"pending"}"#.into(), allowed.into()] });
        let (result, codes) = ask(&server);
        let pairing = result.expect("allowed");
        assert_eq!(pairing.fingerprint.as_deref(), Some(server.fingerprint.as_str()));
        assert_eq!((pairing.token.as_str(), pairing.device_id.as_str()), ("tok-abcdef-123", "dev_9"));
        assert_eq!(pairing.host_name.as_deref(), Some("Studio Mac"));
        assert_eq!(pairing.base_url, server.address);
        assert_eq!(codes.len(), 1);
        assert_eq!(codes[0].len(), 6);
        // The ask names the kind and sends the commitment, and no token or code.
        let requests = seen.lock().unwrap().clone();
        let ask_request = &requests[0];
        assert!(ask_request.contains("\"device_kind\":\"windows\"") && ask_request.contains("\"nonce_commit\":\""), "{ask_request}");
        assert!(!ask_request.to_lowercase().contains("authorization"), "{ask_request}");
        let reveal = requests.iter().find(|r| r.starts_with("POST /v1/pair/p1/reveal")).expect("a reveal");
        assert!(reveal.to_lowercase().contains("x-pairing-secret: s3cret-value") && reveal.contains("\"nonce\":\""), "{reveal}");
    }

    #[test]
    fn the_digits_come_from_the_seen_certificate_and_the_two_nonces() {
        let (server, seen) = run(Script { ask: (202, ACCEPTED.into()), polls: vec![r#"{"status":"denied"}"#.into()] });
        let (_, codes) = ask(&server);
        let reveal = seen.lock().unwrap().iter().find(|r| r.contains("/reveal")).cloned().unwrap();
        let nonce = reveal.split("\"nonce\":\"").nth(1).unwrap().split('"').next().unwrap().to_string();
        let ask_request = seen.lock().unwrap()[0].clone();
        let sent_commit = ask_request.split("\"nonce_commit\":\"").nth(1).unwrap().split('"').next().unwrap().to_string();
        assert_eq!(sent_commit, commit(&nonce), "the reveal opens the commitment");
        assert_eq!(codes, [code(&server.fingerprint, &nonce, "ffeeddccbbaa99887766554433221100")]);
    }

    #[test]
    fn denied_and_expired_polls_end_the_ask_with_that_reason() {
        let (server, _) = run(Script { ask: (202, ACCEPTED.into()), polls: vec![r#"{"status":"denied"}"#.into()] });
        assert_eq!(ask(&server).0.unwrap_err(), AskError::Denied);
        let (server, _) = run(Script { ask: (202, ACCEPTED.into()), polls: vec![r#"{"status":"expired"}"#.into()] });
        assert_eq!(ask(&server).0.unwrap_err(), AskError::Expired);
    }

    #[test]
    fn the_server_running_out_of_time_without_an_answer_is_expired() {
        let short = r#"{"pairing_id":"p1","secret":"s3cret-value","expires_in":1,"mac_nonce":"ffeeddccbbaa99887766554433221100","device_kind":"windows"}"#;
        let (server, _) = run(Script { ask: (202, short.into()), polls: vec![] });
        assert_eq!(ask(&server).0.unwrap_err(), AskError::Expired);
    }

    #[test]
    fn a_429_is_busy() {
        let (server, _) = run(Script { ask: (429, r#"{"error":{"code":"busy","message":"another request waits"}}"#.into()), polls: vec![] });
        assert_eq!(ask(&server).0.unwrap_err(), AskError::Busy);
    }

    #[test]
    fn an_answer_without_the_device_kind_is_an_older_server_and_its_request_is_not_revealed() {
        let old = r#"{"pairing_id":"p1","secret":"s3cret-value","expires_in":120,"mac_nonce":"ffeeddccbbaa99887766554433221100"}"#;
        let (server, seen) = run(Script { ask: (202, old.into()), polls: vec![] });
        assert_eq!(ask(&server).0.unwrap_err(), AskError::OldServer);
        assert!(!seen.lock().unwrap().iter().any(|r| r.contains("/reveal")), "no reveal for an older server");
        // A server with no ask route at all is older too.
        let (server, _) = run(Script { ask: (404, r#"{"error":{"code":"not_found","message":"no"}}"#.into()), polls: vec![] });
        assert_eq!(ask(&server).0.unwrap_err(), AskError::OldServer);
    }

    #[test]
    fn a_server_that_is_not_there_is_unreachable_and_cancel_stops_the_wait() {
        let result = ask_pairing(&found("https://127.0.0.1:1"), "Office PC", &mut |_| {}, Duration::from_millis(10), &|| false);
        assert!(matches!(result, Err(AskError::Unreachable(_))), "{result:?}");
        let (server, _) = run(Script { ask: (202, ACCEPTED.into()), polls: vec![] });
        let result = ask_pairing(&found(&server.address), "Office PC", &mut |_| {}, Duration::from_millis(10), &|| true);
        assert_eq!(result.unwrap_err(), AskError::Cancelled);
    }

    #[test]
    fn plain_http_is_never_used_to_ask() {
        let result = ask_pairing(&found("http://192.0.2.10:47382"), "Office PC", &mut |_| {}, Duration::from_millis(10), &|| false);
        assert!(matches!(result, Err(AskError::Unreachable(text)) if text.contains("https")));
    }
}
