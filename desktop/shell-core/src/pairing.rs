//! Pairing with the host and keeping the result, so the next start reconnects without asking again.

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use url::Url;

use crate::client::{Client, ClientError};
use crate::models::{PairRequest, PairStatus};
use crate::tls::{is_loopback_host, ServerTrust};
use crate::secret::{from_hex, platform_protector, to_hex, Protector};
use crate::CLIENT_KIND;

/// `ironpet://pair?u=<base URL>&c=<code>&f=<fingerprint>`, as the QR code and the copyable link on the host carry it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PairingLink {
    pub base_url: String,
    pub code: String,
    pub fingerprint: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LinkError {
    NotALink,
    MissingAddress,
    MissingCode,
    BadAddress,
    BadFingerprint,
    /// A plain `http` address that is not on this computer. Another computer needs `https`.
    PlainHttpNotLocal,
}

impl std::fmt::Display for LinkError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::NotALink => "this is not an ironpet pairing link",
            Self::MissingAddress => "the pairing link has no server address",
            Self::MissingCode => "the pairing link has no code",
            Self::BadAddress => "the server address in the pairing link is not valid",
            Self::BadFingerprint => "the certificate fingerprint in the pairing link is not valid",
            Self::PlainHttpNotLocal => "a link to another computer must use https. Plain http works only on this computer",
        })
    }
}

/// Whether `address` is an `http` URL of this machine: `127.0.0.1`, `[::1]` or `localhost`.
pub fn is_loopback_url(address: &str) -> bool {
    let Ok(url) = Url::parse(address) else {
        return false;
    };
    url.scheme() == "http"
        && match url.host() {
            Some(url::Host::Domain(d)) => d.eq_ignore_ascii_case("localhost"),
            Some(url::Host::Ipv4(ip)) => ip.is_loopback(),
            Some(url::Host::Ipv6(ip)) => ip.is_loopback(),
            None => false,
        }
}

impl PairingLink {
    /// How the shell checks the server this link points to: the pinned certificate, WebPKI for an `https` link without `f`, or no
    /// TLS for this computer.
    pub fn trust(&self) -> ServerTrust {
        ServerTrust::for_base(&self.base_url, self.fingerprint.as_deref())
    }

    pub fn parse(text: &str) -> Result<Self, LinkError> {
        let url = Url::parse(text.trim()).map_err(|_| LinkError::NotALink)?;
        if url.scheme() != "ironpet"
            || url.host_str().map(str::to_lowercase).as_deref() != Some("pair")
        {
            return Err(LinkError::NotALink);
        }
        let value = |name: &str| {
            url.query_pairs()
                .find(|(k, _)| k == name)
                .map(|(_, v)| v.into_owned())
        };
        let address = value("u")
            .filter(|v| !v.is_empty())
            .ok_or(LinkError::MissingAddress)?;
        let code = value("c")
            .filter(|v| !v.is_empty())
            .ok_or(LinkError::MissingCode)?;
        let parsed = Url::parse(&address).map_err(|_| LinkError::BadAddress)?;
        if !matches!(parsed.scheme(), "http" | "https")
            || parsed.host_str().is_none_or(str::is_empty)
        {
            return Err(LinkError::BadAddress);
        }
        if parsed.scheme() == "http" && !is_loopback_url(&address) {
            return Err(LinkError::PlainHttpNotLocal);
        }
        let fingerprint = match value("f").filter(|v| !v.is_empty()) {
            Some(raw) => Some(normalize_fingerprint(&raw).ok_or(LinkError::BadFingerprint)?),
            None => None,
        };
        Ok(Self {
            base_url: address.trim_end_matches('/').to_string(),
            code,
            fingerprint,
        })
    }
}

/// Lowercase hex without colons or spaces. `None` unless the text is a SHA-256 (64 hex digits).
pub fn normalize_fingerprint(text: &str) -> Option<String> {
    let clean: String = text
        .to_lowercase()
        .chars()
        .filter(|c| *c != ':' && *c != ' ')
        .collect();
    (clean.len() == 64 && clean.chars().all(|c| c.is_ascii_hexdigit())).then_some(clean)
}

/// What a finished pairing leaves on disk.
#[derive(Clone, PartialEq, Eq)]
pub struct Pairing {
    pub base_url: String,
    pub token: String,
    pub device_id: String,
    pub node_id: Option<String>,
    pub host_name: Option<String>,
    pub fingerprint: Option<String>,
    /// 128 random bits the app made when it saved this pairing. The switch "Commands and files" is keyed to it, so every new
    /// pairing starts with the switch off. `None` for a file saved before it existed (see `PairingStore::ensure_pairing_id`).
    pub pairing_id: Option<String>,
}

// Written by hand so a `{:?}` of a pairing never prints the token.
impl std::fmt::Debug for Pairing {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Pairing")
            .field("base_url", &self.base_url)
            .field("token", &"<hidden>")
            .field("device_id", &self.device_id)
            .field("node_id", &self.node_id)
            .field("host_name", &self.host_name)
            .field("fingerprint", &self.fingerprint)
            .field("pairing_id", &self.pairing_id)
            .finish()
    }
}

impl Pairing {
    /// How the shell checks this server on every request and socket.
    pub fn trust(&self) -> ServerTrust {
        ServerTrust::for_base(&self.base_url, self.fingerprint.as_deref())
    }

    /// Whether the server is on this computer (a loopback address), so paths, pickers and the phone front refer to this machine.
    pub fn is_same_computer(&self) -> bool {
        base_is_same_computer(&self.base_url)
    }
}

/// `Pairing::is_same_computer` for an address, for code that holds a client and not the pairing.
pub fn base_is_same_computer(base_url: &str) -> bool {
    Url::parse(base_url).is_ok_and(|u| is_loopback_host(&u))
}

/// The file's shape. The token is in `token` as text, or in `token_protected` as hex of what the platform protector made of it.
#[derive(Serialize, Deserialize)]
struct StoredPairing {
    base_url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    token: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    token_protected: Option<String>,
    device_id: String,
    node_id: Option<String>,
    host_name: Option<String>,
    fingerprint: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pairing_id: Option<String>,
}

/// A new pairing id: 128 random bits as 32 hex digits.
pub fn new_pairing_id() -> String {
    let mut bytes = [0u8; 16];
    // Without the system's random source the id is made from the clock and the process, which is still different for each pairing.
    if getrandom::getrandom(&mut bytes).is_err() {
        let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
        bytes = (nanos ^ ((std::process::id() as u128) << 96)).to_le_bytes();
    }
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// One JSON file in the user's own app-data folder. On Windows the token in it is encrypted with DPAPI. On other platforms the file
/// has mode 0600.
pub struct PairingStore {
    path: PathBuf,
    protector: Box<dyn Protector>,
}

impl PairingStore {
    pub fn new(path: impl Into<PathBuf>) -> Self {
        Self::with_protector(path, platform_protector())
    }

    pub fn with_protector(path: impl Into<PathBuf>, protector: Box<dyn Protector>) -> Self {
        Self {
            path: path.into(),
            protector,
        }
    }

    /// `IRONPET_DESKTOP_CONFIG` (a folder) when it is set, else `%APPDATA%\IronPet\desktop-pairing.json` on Windows, `$XDG_CONFIG_HOME` or `~/.config` elsewhere, `~/Library/Application Support`
    /// on macOS.
    pub fn default_path() -> Option<PathBuf> {
        if let Some(dir) = crate::desktop_settings::config_dir_override() {
            return Some(dir.join("desktop-pairing.json"));
        }
        let dir = if cfg!(windows) {
            PathBuf::from(std::env::var_os("APPDATA")?)
        } else if cfg!(target_os = "macos") {
            PathBuf::from(std::env::var_os("HOME")?).join("Library/Application Support")
        } else {
            match std::env::var_os("XDG_CONFIG_HOME") {
                Some(x) if !x.is_empty() => PathBuf::from(x),
                _ => PathBuf::from(std::env::var_os("HOME")?).join(".config"),
            }
        };
        Some(dir.join("IronPet").join("desktop-pairing.json"))
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// `None` when there is no file, it is not a pairing, or its token cannot be unprotected (another user or PC wrote it).
    pub fn load(&self) -> Option<Pairing> {
        let stored: StoredPairing =
            serde_json::from_slice(&std::fs::read(&self.path).ok()?).ok()?;
        let token = match (stored.token_protected, stored.token) {
            (Some(hex), _) => {
                let sealed = from_hex(&hex)?;
                String::from_utf8(self.protector.unprotect(&sealed).ok()?).ok()?
            }
            (None, Some(plain)) => plain,
            (None, None) => return None,
        };
        Some(Pairing {
            base_url: stored.base_url,
            token,
            device_id: stored.device_id,
            node_id: stored.node_id,
            host_name: stored.host_name,
            fingerprint: stored.fingerprint,
            pairing_id: stored.pairing_id,
        })
    }

    pub fn save(&self, pairing: &Pairing) -> std::io::Result<()> {
        if let Some(dir) = self.path.parent() {
            std::fs::create_dir_all(dir)?;
        }
        let (token, token_protected) = if self.protector.encrypts() {
            (
                None,
                Some(to_hex(&self.protector.protect(pairing.token.as_bytes())?)),
            )
        } else {
            (Some(pairing.token.clone()), None)
        };
        let stored = StoredPairing {
            base_url: pairing.base_url.clone(),
            token,
            token_protected,
            device_id: pairing.device_id.clone(),
            node_id: pairing.node_id.clone(),
            host_name: pairing.host_name.clone(),
            fingerprint: pairing.fingerprint.clone(),
            pairing_id: pairing.pairing_id.clone(),
        };
        let data = serde_json::to_vec_pretty(&stored).map_err(std::io::Error::other)?;
        let temp = self.path.with_extension("tmp");
        // The file is created with its final mode, so the token is never readable by others, not even for a moment.
        #[cfg(unix)]
        {
            use std::io::Write;
            use std::os::unix::fs::OpenOptionsExt;
            let _ = std::fs::remove_file(&temp);
            let mut file = std::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&temp)?;
            file.write_all(&data)?;
        }
        #[cfg(not(unix))]
        std::fs::write(&temp, data)?;
        std::fs::rename(&temp, &self.path)
    }

    pub fn clear(&self) {
        let _ = std::fs::remove_file(&self.path);
    }

    /// The stored pairing. One saved before pairing ids existed gets its id now and is saved again, so the switch "Commands and
    /// files" has a key to be off for.
    pub fn ensure_pairing_id(&self) -> Option<Pairing> {
        let mut pairing = self.load()?;
        if pairing.pairing_id.is_none() {
            pairing.pairing_id = Some(new_pairing_id());
            // A pairing that cannot be saved keeps no id on disk, and the next start makes another one: the switch stays off.
            let _ = self.save(&pairing);
        }
        Some(pairing)
    }
}

#[derive(Debug)]
pub enum PairError {
    Client(ClientError),
    Denied,
    Expired,
    /// The host said `allowed` without a token or device id.
    Incomplete,
    Store(std::io::Error),
}

impl std::fmt::Display for PairError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Client(e) => e.fmt(f),
            Self::Denied => write!(f, "the pairing was denied on the host"),
            Self::Expired => write!(f, "the pairing request expired before it was allowed"),
            Self::Incomplete => write!(f, "the host allowed the pairing but sent no token"),
            Self::Store(e) => write!(f, "cannot save the pairing: {e}"),
        }
    }
}

impl std::error::Error for PairError {}

impl From<ClientError> for PairError {
    fn from(e: ClientError) -> Self {
        Self::Client(e)
    }
}

/// Asks the host to pair, polls until the person allows it on the host, and stores the result.
/// `on_waiting` runs once, when the host has the request and shows its Allow bubble.
pub fn pair(
    link: &PairingLink,
    device_name: &str,
    store: &PairingStore,
    poll_interval: Duration,
    on_waiting: impl FnOnce(),
) -> Result<Pairing, PairError> {
    let pairing = request_pairing(link, device_name, poll_interval, on_waiting)?;
    store.save(&pairing).map_err(PairError::Store)?;
    Ok(pairing)
}

/// The same exchange as `pair`, without writing a file. The caller decides whether the result is kept.
pub fn request_pairing(
    link: &PairingLink,
    device_name: &str,
    poll_interval: Duration,
    on_waiting: impl FnOnce(),
) -> Result<Pairing, PairError> {
    let client = Client::with_trust(&link.base_url, None, link.trust());
    let accepted = client.pair(&PairRequest {
        code: link.code.clone(),
        device_name: device_name.to_string(),
        node_id: None,
        device_kind: CLIENT_KIND.to_string(),
    })?;
    on_waiting();
    let deadline = Instant::now() + Duration::from_secs(accepted.expires_in.max(1));
    while Instant::now() < deadline {
        let poll = client.poll_pairing(&accepted.pairing_id, &accepted.secret)?;
        match poll.status {
            PairStatus::Pending => std::thread::sleep(poll_interval),
            PairStatus::Denied => return Err(PairError::Denied),
            PairStatus::Expired => return Err(PairError::Expired),
            PairStatus::Allowed => {
                let (Some(token), Some(device_id)) = (poll.token, poll.device_id) else {
                    return Err(PairError::Incomplete);
                };
                return Ok(Pairing {
                    base_url: link.base_url.clone(),
                    token,
                    device_id,
                    node_id: poll.node_id,
                    host_name: poll.name,
                    fingerprint: link.fingerprint.clone(),
                    pairing_id: Some(new_pairing_id()),
                });
            }
        }
    }
    Err(PairError::Expired)
}

#[derive(Debug)]
pub enum Reconnect {
    /// The stored pairing works. Use this client.
    Connected(Pairing),
    /// Nothing stored, or the host refused the token and the stored pairing was removed. Pair again.
    NeedsPairing,
    /// The host is not reachable. The pairing is kept, so the next start tries again.
    Unreachable(ClientError),
}

/// What a start does first: read the stored pairing and check the token, so a second start does not pair again.
pub fn reconnect(store: &PairingStore) -> Reconnect {
    let Some(pairing) = store.load() else {
        return Reconnect::NeedsPairing;
    };
    // An earlier build never stored plain `http` to another computer, so such a file is not ours. An `https` pairing stays.
    if !pairing.trust().is_tls() && !is_loopback_url(&pairing.base_url) {
        store.clear();
        return Reconnect::NeedsPairing;
    }
    match Client::for_pairing(&pairing).check_token() {
        Ok(()) => Reconnect::Connected(pairing),
        Err(e) if e.is_unauthorized() => {
            store.clear();
            Reconnect::NeedsPairing
        }
        Err(e) => Reconnect::Unreachable(e),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::fake::serve;

    const FP: &str = "aabbccddeeff00112233445566778899aabbccddeeff00112233445566778899";

    #[test]
    fn parses_a_pairing_link() {
        let link = PairingLink::parse(&format!(
            "ironpet://pair?u=http://127.0.0.1:7777&c=482913&f={FP}"
        ))
        .unwrap();
        assert_eq!(link.base_url, "http://127.0.0.1:7777");
        assert_eq!(link.code, "482913");
        assert_eq!(link.fingerprint.as_deref(), Some(FP));
    }

    #[test]
    fn rejects_bad_links() {
        assert_eq!(PairingLink::parse("https://pair"), Err(LinkError::NotALink));
        assert_eq!(
            PairingLink::parse("ironpet://pair?c=1"),
            Err(LinkError::MissingAddress)
        );
        assert_eq!(
            PairingLink::parse("ironpet://pair?u=http://localhost"),
            Err(LinkError::MissingCode)
        );
        assert_eq!(
            PairingLink::parse("ironpet://pair?u=ftp://h&c=1"),
            Err(LinkError::BadAddress)
        );
        assert_eq!(
            PairingLink::parse("ironpet://pair?u=http://192.168.1.5:7777&c=1"),
            Err(LinkError::PlainHttpNotLocal)
        );
        assert_eq!(
            PairingLink::parse("ironpet://pair?u=http://localhost&c=1&f=xyz"),
            Err(LinkError::BadFingerprint)
        );
    }

    #[test]
    fn only_this_machine_is_loopback() {
        assert!(is_loopback_url("http://127.0.0.1:1"));
        assert!(is_loopback_url("http://[::1]:1"));
        assert!(is_loopback_url("http://localhost:1"));
        assert!(!is_loopback_url("http://example.com"));
        assert!(!is_loopback_url("http://127.0.0.1.evil.com"));
    }

    #[test]
    fn store_round_trips_and_clears() {
        let dir = tempfile::tempdir().unwrap();
        let store = PairingStore::new(dir.path().join("nested/pairing.json"));
        assert_eq!(store.load(), None);
        let p = Pairing {
            base_url: "http://h".into(),
            token: "t".into(),
            device_id: "d".into(),
            node_id: Some("node_1".into()),
            host_name: None,
            fingerprint: None,
            pairing_id: None,
        };
        store.save(&p).unwrap();
        assert_eq!(store.load(), Some(p));
        store.clear();
        assert_eq!(store.load(), None);
    }

    /// Reverses the bytes. Stands in for DPAPI so the encrypted file format is tested on every platform.
    struct Reverse;
    impl Protector for Reverse {
        fn encrypts(&self) -> bool {
            true
        }
        fn protect(&self, plain: &[u8]) -> std::io::Result<Vec<u8>> {
            Ok(plain.iter().rev().copied().collect())
        }
        fn unprotect(&self, data: &[u8]) -> std::io::Result<Vec<u8>> {
            Ok(data.iter().rev().copied().collect())
        }
    }

    fn sample() -> Pairing {
        Pairing {
            base_url: "http://127.0.0.1:1".into(),
            token: "super-secret-token".into(),
            device_id: "d".into(),
            node_id: None,
            host_name: None,
            fingerprint: None,
            pairing_id: None,
        }
    }

    #[test]
    fn a_protecting_store_never_writes_the_token_as_text() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("p.json");
        let store = PairingStore::with_protector(&path, Box::new(Reverse));
        store.save(&sample()).unwrap();
        let on_disk = std::fs::read_to_string(&path).unwrap();
        assert!(!on_disk.contains("super-secret-token"));
        assert!(on_disk.contains("token_protected"));
        assert_eq!(store.load(), Some(sample()));
    }

    #[test]
    fn a_token_the_protector_cannot_open_loads_as_no_pairing() {
        struct Refuse;
        impl Protector for Refuse {
            fn encrypts(&self) -> bool {
                true
            }
            fn protect(&self, plain: &[u8]) -> std::io::Result<Vec<u8>> {
                Ok(plain.to_vec())
            }
            fn unprotect(&self, _: &[u8]) -> std::io::Result<Vec<u8>> {
                Err(std::io::Error::other("another user"))
            }
        }
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("p.json");
        PairingStore::with_protector(&path, Box::new(Reverse))
            .save(&sample())
            .unwrap();
        assert_eq!(
            PairingStore::with_protector(&path, Box::new(Refuse)).load(),
            None
        );
    }

    #[cfg(unix)]
    #[test]
    fn the_plain_store_writes_mode_0600() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("p.json");
        let store = PairingStore::new(&path);
        store.save(&sample()).unwrap();
        assert_eq!(
            std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        // A second save replaces the file and keeps the mode.
        store.save(&sample()).unwrap();
        assert_eq!(
            std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        assert_eq!(store.load(), Some(sample()));
    }

    #[test]
    fn pairing_polls_until_allowed_then_stores() {
        let fake = serve(vec![
            (202, r#"{"pairing_id":"p1","secret":"s1","expires_in":30}"#),
            (200, r#"{"status":"pending"}"#),
            (
                200,
                r#"{"status":"allowed","token":"tok","device_id":"dev_9","node_id":"node_ab","name":"Host"}"#,
            ),
        ]);
        let dir = tempfile::tempdir().unwrap();
        let store = PairingStore::new(dir.path().join("p.json"));
        let link = PairingLink {
            base_url: fake.url.clone(),
            code: "111111".into(),
            fingerprint: None,
        };
        let mut waited = false;
        let pairing = pair(&link, "My PC", &store, Duration::from_millis(1), || {
            waited = true
        })
        .unwrap();
        assert!(waited);
        assert_eq!(pairing.token, "tok");
        assert_eq!(store.load(), Some(pairing));
        let seen = fake.seen.lock().unwrap();
        assert!(seen[0].body.contains(r#""device_kind":"windows""#));
    }

    #[test]
    fn denied_pairing_stores_nothing() {
        let fake = serve(vec![
            (202, r#"{"pairing_id":"p1","secret":"s1","expires_in":30}"#),
            (200, r#"{"status":"denied"}"#),
        ]);
        let dir = tempfile::tempdir().unwrap();
        let store = PairingStore::new(dir.path().join("p.json"));
        let link = PairingLink {
            base_url: fake.url.clone(),
            code: "1".into(),
            fingerprint: None,
        };
        let err = pair(&link, "PC", &store, Duration::from_millis(1), || {}).unwrap_err();
        assert!(matches!(err, PairError::Denied));
        assert_eq!(store.load(), None);
    }

    #[test]
    fn second_start_reconnects_without_pairing() {
        let fake = serve(vec![(200, r#"{"id":"dev_9"}"#)]);
        let dir = tempfile::tempdir().unwrap();
        let store = PairingStore::new(dir.path().join("p.json"));
        let saved = Pairing {
            base_url: fake.url.clone(),
            token: "tok".into(),
            device_id: "dev_9".into(),
            node_id: None,
            host_name: None,
            fingerprint: None,
            pairing_id: None,
        };
        store.save(&saved).unwrap();
        assert!(matches!(reconnect(&store), Reconnect::Connected(p) if p == saved));
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen.len(), 1);
        assert_eq!(seen[0].line, "GET /v1/devices/me HTTP/1.1");
        assert_eq!(seen[0].header("authorization"), Some("Bearer tok"));
    }

    #[test]
    fn refused_token_clears_the_pairing() {
        let fake = serve(vec![(
            401,
            r#"{"error":{"code":"unauthorized","message":"no"}}"#,
        )]);
        let dir = tempfile::tempdir().unwrap();
        let store = PairingStore::new(dir.path().join("p.json"));
        store
            .save(&Pairing {
                base_url: fake.url.clone(),
                token: "t".into(),
                device_id: "d".into(),
                node_id: None,
                host_name: None,
                fingerprint: None,
                pairing_id: None,
            })
            .unwrap();
        assert!(matches!(reconnect(&store), Reconnect::NeedsPairing));
        assert_eq!(store.load(), None);
    }

    #[test]
    fn unreachable_host_keeps_the_pairing() {
        let dir = tempfile::tempdir().unwrap();
        let store = PairingStore::new(dir.path().join("p.json"));
        let p = Pairing {
            base_url: "http://127.0.0.1:1".into(),
            token: "t".into(),
            device_id: "d".into(),
            node_id: None,
            host_name: None,
            fingerprint: None,
            pairing_id: None,
        };
        store.save(&p).unwrap();
        assert!(matches!(reconnect(&store), Reconnect::Unreachable(_)));
        assert_eq!(store.load(), Some(p));
    }

    #[test]
    fn an_https_link_to_another_computer_parses_with_and_without_a_fingerprint() {
        let with = PairingLink::parse(&format!("ironpet://pair?u=https://192.168.1.20:47382&c=1&f={FP}")).unwrap();
        assert_eq!(with.base_url, "https://192.168.1.20:47382");
        assert_eq!(with.fingerprint.as_deref(), Some(FP));
        assert_eq!(with.trust(), ServerTrust::Pinned(FP.into()));
        let without = PairingLink::parse("ironpet://pair?u=https://pet.example.net&c=1").unwrap();
        assert_eq!(without.fingerprint, None);
        assert_eq!(without.trust(), ServerTrust::WebPki);
        let local = PairingLink::parse("ironpet://pair?u=http://127.0.0.1:7777&c=1").unwrap();
        assert_eq!(local.trust(), ServerTrust::PlainLocal);
    }

    #[test]
    fn plain_http_to_another_computer_is_refused() {
        for address in ["http://192.168.1.5:7777", "http://example.com", "http://127.0.0.1.evil.com", "http://10.0.0.2"] {
            assert_eq!(
                PairingLink::parse(&format!("ironpet://pair?u={address}&c=1&f={FP}")),
                Err(LinkError::PlainHttpNotLocal),
                "{address}"
            );
        }
    }

    fn stored(base_url: &str, fingerprint: Option<&str>) -> Pairing {
        Pairing {
            base_url: base_url.into(),
            token: "tok".into(),
            device_id: "dev_9".into(),
            node_id: None,
            host_name: None,
            fingerprint: fingerprint.map(str::to_string),
            pairing_id: None,
        }
    }

    #[test]
    fn a_pairing_knows_its_trust_and_whether_the_server_is_this_computer() {
        assert_eq!(stored("http://127.0.0.1:47380", None).trust(), ServerTrust::PlainLocal);
        assert!(stored("http://127.0.0.1:47380", None).is_same_computer());
        assert!(stored("http://localhost:1", None).is_same_computer());
        assert!(stored("https://[::1]:1", Some(FP)).is_same_computer());
        assert!(!stored("https://192.168.1.20:47382", Some(FP)).is_same_computer());
        assert_eq!(stored("https://192.168.1.20:47382", Some(FP)).trust(), ServerTrust::Pinned(FP.into()));
        assert!(!stored("https://pet.example.net", None).is_same_computer());
    }

    #[test]
    fn a_pairing_never_prints_its_token() {
        assert!(!format!("{:?}", stored("http://h", None)).contains("tok\""));
        assert!(format!("{:?}", stored("http://h", None)).contains("<hidden>"));
    }

    #[test]
    fn an_https_pairing_survives_a_server_that_is_down() {
        let dir = tempfile::tempdir().unwrap();
        let store = PairingStore::new(dir.path().join("p.json"));
        let p = stored("https://127.0.0.1:1", Some(FP));
        store.save(&p).unwrap();
        assert!(matches!(reconnect(&store), Reconnect::Unreachable(_)));
        assert_eq!(store.load(), Some(p));
    }

    #[test]
    fn an_https_pairing_with_a_wrong_pin_is_unreachable_and_kept() {
        let server = crate::tls::testing::serve_http(vec![(200, "{}")]);
        let dir = tempfile::tempdir().unwrap();
        let store = PairingStore::new(dir.path().join("p.json"));
        let p = Pairing { fingerprint: Some(FP.into()), ..stored(&server.address, None) };
        store.save(&p).unwrap();
        assert!(matches!(reconnect(&store), Reconnect::Unreachable(_)));
        assert_eq!(store.load(), Some(p));
        std::thread::sleep(Duration::from_millis(200));
        assert!(server.received.lock().unwrap().is_empty(), "a pin mismatch must send nothing");
    }

    #[test]
    fn an_https_pairing_reconnects_over_the_pinned_connection() {
        let server = crate::tls::testing::serve_http(vec![(200, r#"{"id":"dev_9"}"#)]);
        let dir = tempfile::tempdir().unwrap();
        let store = PairingStore::new(dir.path().join("p.json"));
        let saved = Pairing { fingerprint: Some(server.fingerprint.clone()), ..stored(&server.address, None) };
        store.save(&saved).unwrap();
        assert!(matches!(reconnect(&store), Reconnect::Connected(p) if p == saved));
        assert!(server.received_text().starts_with("GET /v1/devices/me HTTP/1.1"));
    }

    #[test]
    fn pairing_over_tls_checks_the_pin_before_it_sends_the_code() {
        let server = crate::tls::testing::serve_http(vec![(202, r#"{"pairing_id":"p1","secret":"s1","expires_in":30}"#)]);
        let dir = tempfile::tempdir().unwrap();
        let store = PairingStore::new(dir.path().join("p.json"));
        let wrong = PairingLink { base_url: server.address.clone(), code: "482913".into(), fingerprint: Some(FP.into()) };
        let err = pair(&wrong, "PC", &store, Duration::from_millis(1), || {}).unwrap_err();
        assert!(matches!(err, PairError::Client(ClientError::Transport(_))), "{err}");
        std::thread::sleep(Duration::from_millis(200));
        assert!(server.received.lock().unwrap().is_empty(), "the pairing code must not leave the app");
        assert_eq!(store.load(), None);
    }

    #[test]
    fn pairing_over_tls_with_the_right_pin_stores_an_https_pairing_with_the_pin() {
        let server = crate::tls::testing::serve_http(vec![
            (202, r#"{"pairing_id":"p1","secret":"s1","expires_in":30}"#),
            (200, r#"{"status":"allowed","token":"tok","device_id":"dev_9","name":"Host"}"#),
        ]);
        let dir = tempfile::tempdir().unwrap();
        let store = PairingStore::new(dir.path().join("p.json"));
        let link = PairingLink { base_url: server.address.clone(), code: "111111".into(), fingerprint: Some(server.fingerprint.clone()) };
        let pairing = pair(&link, "PC", &store, Duration::from_millis(1), || {}).unwrap();
        assert!(pairing.base_url.starts_with("https://"));
        let on_disk = std::fs::read_to_string(store.path()).unwrap();
        assert!(on_disk.contains("https://") && on_disk.contains(&server.fingerprint), "{on_disk}");
        assert_eq!(store.load(), Some(pairing));
    }

    #[test]
    fn plain_http_to_another_computer_in_a_stored_file_is_cleared() {
        let dir = tempfile::tempdir().unwrap();
        let store = PairingStore::new(dir.path().join("p.json"));
        store.save(&stored("http://192.168.1.5:47380", None)).unwrap();
        assert!(matches!(reconnect(&store), Reconnect::NeedsPairing));
        assert_eq!(store.load(), None);
    }

    #[test]
    fn a_pairing_file_of_an_earlier_build_reconnects_without_pairing_again() {
        let fake = serve(vec![(200, r#"{"id":"dev_9"}"#)]);
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("desktop-pairing.json");
        // The file as the first Windows build wrote it: no fingerprint value and none of the fields this task could add.
        std::fs::write(
            &path,
            format!(r#"{{"base_url":"{}","token":"tok","device_id":"dev_9","node_id":"node_1","host_name":"PC","fingerprint":null}}"#, fake.url),
        )
        .unwrap();
        let store = PairingStore::new(&path);
        assert!(matches!(reconnect(&store), Reconnect::Connected(p) if p.device_id == "dev_9" && p.trust() == ServerTrust::PlainLocal));
        assert!(store.load().is_some());
    }

    #[test]
    fn an_error_from_a_server_that_echoes_the_request_does_not_hold_the_token_or_the_code() {
        let url = echo_server();
        let link = PairingLink { base_url: url.clone(), code: "code-482913".into(), fingerprint: None };
        let dir = tempfile::tempdir().unwrap();
        let store = PairingStore::new(dir.path().join("p.json"));
        let err = pair(&link, "PC", &store, Duration::from_millis(1), || {}).unwrap_err();
        let text = format!("{err} {err:?}");
        assert!(!text.contains("code-482913"), "{text}");
        assert!(text.contains("***"), "the echo should show the hidden code: {text}");
        let client = Client::with_trust(&url, Some("token-xyz-777".into()), ServerTrust::PlainLocal);
        let err = client.check_token().unwrap_err();
        let text = format!("{err} {err:?}");
        assert!(!text.contains("token-xyz-777"), "{text}");
        assert!(text.contains("***"), "{text}");
        let err = client.poll_pairing("p1", "secret-abc-123").unwrap_err();
        let text = format!("{err} {err:?}");
        assert!(!text.contains("secret-abc-123") && !text.contains("token-xyz-777"), "{text}");
    }

    /// Answers every request with a 400 whose body is the request itself: the request line, the headers and the body.
    fn echo_server() -> String {
        use std::io::{Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let Ok(mut stream) = stream else { continue };
                std::thread::spawn(move || {
                    let mut data = Vec::new();
                    let mut buf = [0u8; 4096];
                    let _ = stream.set_read_timeout(Some(Duration::from_millis(300)));
                    while let Ok(n) = stream.read(&mut buf) {
                        if n == 0 {
                            break;
                        }
                        data.extend_from_slice(&buf[..n]);
                    }
                    let reply = format!("HTTP/1.1 400 Bad\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", data.len());
                    let _ = stream.write_all(&[reply.as_bytes(), &data].concat());
                });
            }
        });
        url
    }
}
