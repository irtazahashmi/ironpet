//! Which server this app uses: its name and address, whether it answers, whether this app has Full control there, how a refusal of a
//! desktop-only route reads, and how the app switches to another server. No GUI code.

use std::time::Duration;

use serde::Deserialize;

use crate::client::{Client, ClientError};
use crate::pairing::{request_pairing, revoke_unsaved, LinkError, PairError, Pairing, PairingLink, PairingStore, SaveError};

/// `GET /v1/devices/me`: this device's own row and what it may do on the server.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct DeviceMe {
    #[serde(default)]
    pub name: String,
    /// This device holds Full control on the server.
    #[serde(default)]
    pub full_control: bool,
    /// This app is on the server's own computer, so it needs no grant.
    #[serde(default)]
    pub same_machine: bool,
}

impl DeviceMe {
    /// This app may do what the desktop app on the server's own computer does: it is on that computer, or it holds Full control.
    pub fn may_act(&self) -> bool {
        self.same_machine || self.full_control
    }
}

/// The line a page shows for a `403 desktop_only` or `403 server_computer_only`, or `None` for any other error. The server's own
/// message names the device and the server. The fallback covers a server that sent no message.
pub fn refusal_text(error: &ClientError) -> Option<String> {
    let ClientError::Api { status: 403, code, message, .. } = error else {
        return None;
    };
    let message = message.trim();
    match code.as_str() {
        "desktop_only" if !message.is_empty() => Some(message.to_string()),
        "desktop_only" => Some("Turn on Full control for this device in ironpet Settings \u{2192} Devices on the server to do this.".into()),
        "server_computer_only" if !message.is_empty() => Some(message.to_string()),
        "server_computer_only" => Some("This can only be done on the computer that runs the ironpet server.".into()),
        _ => None,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Tone {
    Plain,
    Good,
    Warn,
}

/// One line of the Server section: a label, its value and how to colour it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StatusRow {
    pub label: &'static str,
    pub value: String,
    pub tone: Tone,
}

/// What Settings shows about the paired server. `reachable` and the Full control state stay unknown until the first answer, and an
/// unreachable server keeps the last Full control state it gave.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServerStatus {
    pub name: String,
    pub address: String,
    /// The server is on this computer, so the app never needs a grant.
    pub same_computer: bool,
    pub reachable: Option<bool>,
    /// Why the server did not answer.
    pub detail: Option<String>,
    pub full_control: Option<bool>,
    pub same_machine: Option<bool>,
}

impl ServerStatus {
    pub fn new(pairing: &Pairing) -> Self {
        Self::from_parts(pairing.host_name.as_deref(), &pairing.base_url)
    }

    /// The status of the server at `address`, called `name` when it has a name.
    pub fn from_parts(name: Option<&str>, address: &str) -> Self {
        Self {
            name: name.map(str::trim).filter(|n| !n.is_empty()).unwrap_or(address).to_string(),
            address: address.to_string(),
            same_computer: crate::pairing::is_loopback_url(address),
            reachable: None,
            detail: None,
            full_control: None,
            same_machine: None,
        }
    }

    /// Reads `GET /v1/devices/me` from the server of `client` and builds the status from the answer.
    pub fn load(name: Option<&str>, client: &Client) -> Self {
        let mut status = Self::from_parts(name, client.base_url());
        status.apply(client.device_me());
        status
    }

    /// Takes the answer of `GET /v1/devices/me`.
    pub fn apply(&mut self, answer: Result<DeviceMe, ClientError>) {
        match answer {
            Ok(me) => {
                self.reachable = Some(true);
                self.detail = None;
                self.full_control = Some(me.full_control);
                self.same_machine = Some(me.same_machine);
            }
            // The server answered, so it is up. It no longer knows this app.
            Err(e) if e.is_unauthorized() => {
                self.reachable = Some(true);
                self.detail = Some("The server no longer knows this app. Connect again.".into());
            }
            Err(e) => {
                self.reachable = Some(false);
                self.detail = Some(e.to_string());
            }
        }
    }

    /// The line under the rows when Full control is off: where to turn it on.
    pub fn full_control_hint(&self) -> Option<String> {
        let needed = !self.same_computer && self.same_machine != Some(true);
        (needed && self.full_control == Some(false))
            .then(|| format!("Turn on Full control for this device in ironpet Settings \u{2192} Devices on {}, or from a desktop app that has it.", self.name))
    }

    /// The rows of the Server section.
    pub fn rows(&self) -> Vec<StatusRow> {
        let row = |label, value: String, tone| StatusRow { label, value, tone };
        let status = match (self.reachable, &self.detail) {
            (None, _) => row("Status", "Checking\u{2026}".into(), Tone::Plain),
            (Some(true), None) => row("Status", "Reachable".into(), Tone::Good),
            (Some(true), Some(detail)) => row("Status", detail.clone(), Tone::Warn),
            (Some(false), Some(detail)) => row("Status", format!("Not reachable. {detail}"), Tone::Warn),
            (Some(false), None) => row("Status", "Not reachable".into(), Tone::Warn),
        };
        let full_control = if self.same_computer || self.same_machine == Some(true) {
            row("Full control", "Not needed, this app is on the server's computer".into(), Tone::Plain)
        } else {
            match self.full_control {
                Some(true) => row("Full control", "On".into(), Tone::Good),
                Some(false) => row("Full control", "Off".into(), Tone::Warn),
                None => row("Full control", "Unknown".into(), Tone::Plain),
            }
        };
        vec![
            row("Server", self.name.clone(), Tone::Plain),
            row("Address", self.address.clone(), Tone::Plain),
            status,
            full_control,
        ]
    }
}

/// The name this computer gives the server when it pairs.
pub fn this_device_name() -> String {
    std::env::var("COMPUTERNAME")
        .or_else(|_| std::env::var("HOSTNAME"))
        .unwrap_or_else(|_| "Desktop".to_string())
}

#[derive(Debug)]
pub enum SwitchError {
    BadLink(LinkError),
    Pair(PairError),
    /// The new server gave a token that it does not accept.
    Check(ClientError),
    Store(SaveError),
}

impl std::fmt::Display for SwitchError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::BadLink(e) => write!(f, "That is not a pairing link: {e}"),
            Self::Pair(PairError::Denied) => write!(f, "The other server refused this app. Press Allow on that server next time."),
            Self::Pair(PairError::Expired) => write!(f, "The pairing link expired. Make a new one on the other server."),
            // The server answers 401 to a code it does not hold: one already used, or one that ran out.
            Self::Pair(PairError::Client(e)) if e.is_unauthorized() => {
                write!(f, "The pairing link was already used or has expired. Make a new one on the other server.")
            }
            Self::Pair(e) => write!(f, "Could not connect: {e}"),
            Self::Check(e) => write!(f, "The other server did not accept the new pairing: {e}"),
            Self::Store(e) => write!(f, "Could not save the new pairing. {e}"),
        }
    }
}

impl std::error::Error for SwitchError {}

/// What a switch leaves behind: the new pairing, and a line when the old token could not be deleted from the store.
#[derive(Debug)]
pub struct Switched {
    pub pairing: Pairing,
    /// The old server's token item is still in the store. The line names the store and the reason, never the token.
    pub leftover: Option<String>,
}

/// Pairs with the server of `link`, checks the new token with `GET /v1/devices/me`, and only then replaces the stored pairing. Any
/// failure leaves the file as it was, so the app never has no working pairing. A new pairing that cannot be saved is revoked on the
/// new server. Once the new pairing is saved, the old token item is deleted. `on_waiting` runs when the server shows its Allow.
/// `before_save` runs after the new token works and before the file is written: the app closes the old tool channel and stops the
/// old commands there, so nothing of the old pairing runs once the new one is saved.
pub fn switch_server(
    link: &str,
    device_name: &str,
    store: &PairingStore,
    poll_interval: Duration,
    on_waiting: impl FnOnce(),
    before_save: impl FnOnce(),
) -> Result<Switched, SwitchError> {
    let link = PairingLink::parse(link.trim()).map_err(SwitchError::BadLink)?;
    let pairing = request_pairing(&link, device_name, poll_interval, on_waiting).map_err(SwitchError::Pair)?;
    Client::for_pairing(&pairing).check_token().map_err(SwitchError::Check)?;
    before_save();
    let old_account = store.stored_account();
    if let Err(e) = store.save(&pairing) {
        revoke_unsaved(&pairing);
        return Err(SwitchError::Store(e));
    }
    let leftover = old_account
        .filter(|old| *old != pairing.device_id)
        .and_then(|old| store.delete_item(&old).err())
        .map(|e| format!("The token of the old server is still in the {}: {e}", store.store_name()));
    if let Some(line) = &leftover {
        crate::pairing::record_leftover(line.clone());
    }
    Ok(Switched { pairing, leftover })
}

/// The name of a server as a person reads it: its host name, or its address when it has none.
pub fn server_label(pairing: &Pairing) -> String {
    pairing.host_name.clone().filter(|n| !n.trim().is_empty()).unwrap_or_else(|| pairing.base_url.clone())
}

/// What a link given at start did.
#[derive(Debug)]
pub enum StartLink {
    /// No link was given, or it was empty. Nothing changed.
    NoLink,
    /// The new server accepted the app and its pairing is saved.
    Switched(Pairing),
    /// The link did not work, and the stored pairing is as it was. `kept` names that server, or is `None` when nothing was stored.
    Refused { reason: String, kept: Option<String> },
}

/// Uses a link the app was started with (`--pair <link>` or `IRONPET_PAIR_LINK`) before anything reads the stored pairing, so the
/// link wins over a saved pairing. It runs before the bundled server starts: a link to this computer means that server already
/// runs, and a link to another computer must not wait for the local one. It goes through `switch_server`, so the stored pairing is
/// replaced only after the new server accepted the app, and a link that fails keeps it. It does not call `pairing::reconnect`, which
/// clears the store when the saved server answers 401. `before_save` runs as in `switch_server`.
pub fn use_start_link(
    store: &PairingStore,
    link: Option<&str>,
    device_name: &str,
    poll_interval: Duration,
    on_waiting: impl FnOnce(),
    before_save: impl FnOnce(),
) -> StartLink {
    let Some(link) = link.map(str::trim).filter(|l| !l.is_empty()) else {
        return StartLink::NoLink;
    };
    let old = store.load().ok().flatten();
    match switch_server(link, device_name, store, poll_interval, on_waiting, before_save) {
        Ok(switched) => StartLink::Switched(switched.pairing),
        Err(e) => StartLink::Refused { reason: e.to_string(), kept: old.as_ref().map(server_label) },
    }
}

/// What the app does first on a start.
#[derive(Debug)]
pub enum Start {
    /// The stored pairing, or one made from the link the app was started with. The server may still be starting, and the windows say
    /// so until it answers.
    Paired(Pairing),
    /// There is no pairing to use. The app opens its Connect window. `note` says why a link it was started with did not work.
    NeedsLink { note: Option<String> },
    /// A pairing is stored, but the store that holds its token is locked or refused access. The file is kept. The app says so, with
    /// a way to try again, and does not ask to pair.
    TokenUnavailable { message: String },
}

/// Reads the stored pairing and checks it, or pairs with `link` when there is none.
pub fn start(
    store: &PairingStore,
    link: Option<&str>,
    device_name: &str,
    poll_interval: Duration,
    on_waiting: impl FnOnce(),
) -> Start {
    match crate::pairing::reconnect(store) {
        crate::pairing::Reconnect::Connected(p) => return Start::Paired(p),
        // The host may still be starting. The pairing is kept, and the windows say the server cannot be reached.
        crate::pairing::Reconnect::Unreachable { pairing, .. } => return Start::Paired(pairing),
        crate::pairing::Reconnect::StoreUnavailable(message) => return Start::TokenUnavailable { message },
        crate::pairing::Reconnect::NeedsPairing => {}
    }
    let Some(link) = link.map(str::trim).filter(|l| !l.is_empty()) else {
        return Start::NeedsLink { note: None };
    };
    let link = match PairingLink::parse(link) {
        Ok(link) => link,
        Err(e) => return Start::NeedsLink { note: Some(SwitchError::BadLink(e).to_string()) },
    };
    match crate::pairing::pair(&link, device_name, store, poll_interval, on_waiting) {
        Ok(p) => Start::Paired(p),
        Err(e) => Start::NeedsLink { note: Some(SwitchError::Pair(e).to_string()) },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::fake::serve;
    use crate::secret::MemoryStore;

    fn mem(path: std::path::PathBuf) -> PairingStore {
        PairingStore::with_store(path, Box::new(MemoryStore::new()))
    }

    fn api(status: u16, code: &str, message: &str) -> ClientError {
        ClientError::Api { status, code: code.into(), message: message.into(), retry_after: None }
    }

    fn pairing(url: &str, name: Option<&str>) -> Pairing {
        Pairing {
            base_url: url.into(),
            token: "old-token-123".into(),
            device_id: "dev_old".into(),
            node_id: None,
            host_name: name.map(str::to_string),
            fingerprint: None,
            pairing_id: None,
        }
    }

    #[test]
    fn a_desktop_only_refusal_shows_the_servers_message() {
        let message = "Turn on Full control for Office PC in ironpet Settings \u{2192} Devices on Studio Mac to do this from another computer.";
        assert_eq!(refusal_text(&api(403, "desktop_only", message)).as_deref(), Some(message));
        assert!(crate::client::host_message(&api(403, "desktop_only", message)).contains("Turn on Full control for Office PC"));
    }

    #[test]
    fn a_used_or_expired_link_says_so_and_does_not_show_a_bare_unauthorized() {
        let error = SwitchError::Pair(PairError::Client(api(401, "unauthorized", "unauthorized")));
        let text = error.to_string();
        assert!(text.contains("already used or has expired") && text.contains("Make a new one"), "{text}");
        let other = SwitchError::Pair(PairError::Client(api(500, "internal", "boom"))).to_string();
        assert!(other.starts_with("Could not connect"), "{other}");
    }

    #[test]
    fn a_server_computer_only_refusal_shows_its_reason() {
        let message = "This can only be done on the computer that runs ironpet: it gives a device access to the server.";
        assert_eq!(refusal_text(&api(403, "server_computer_only", message)).as_deref(), Some(message));
    }

    #[test]
    fn a_refusal_without_a_message_still_says_where_to_turn_it_on() {
        let text = refusal_text(&api(403, "desktop_only", "")).unwrap();
        assert!(text.contains("Full control") && text.contains("Settings"), "{text}");
        let text = refusal_text(&api(403, "server_computer_only", " ")).unwrap();
        assert!(text.contains("computer that runs"), "{text}");
    }

    #[test]
    fn other_errors_are_not_mapped() {
        assert_eq!(refusal_text(&api(403, "forbidden", "no")), None);
        assert_eq!(refusal_text(&api(500, "desktop_only", "no")), None);
        assert_eq!(refusal_text(&ClientError::Transport("down".into())), None);
    }

    #[test]
    fn an_app_may_act_on_the_server_computer_or_with_full_control_and_otherwise_not() {
        let me = |full_control, same_machine| DeviceMe { name: "PC".into(), full_control, same_machine };
        assert!(me(false, true).may_act());
        assert!(me(true, false).may_act());
        assert!(!me(false, false).may_act());
    }

    #[test]
    fn settings_shows_name_address_reachability_and_full_control() {
        let mut status = ServerStatus::new(&pairing("https://192.168.1.20:47800", Some("Studio Mac")));
        assert_eq!(status.rows()[2].value, "Checking\u{2026}");
        status.apply(Ok(DeviceMe { name: "Office PC".into(), full_control: false, same_machine: false }));
        let rows = status.rows();
        assert_eq!(rows[0], StatusRow { label: "Server", value: "Studio Mac".into(), tone: Tone::Plain });
        assert_eq!(rows[1].value, "https://192.168.1.20:47800");
        assert_eq!(rows[2], StatusRow { label: "Status", value: "Reachable".into(), tone: Tone::Good });
        assert_eq!(rows[3].label, "Full control");
        assert_eq!(rows[3].value, "Off");
        let hint = status.full_control_hint().unwrap();
        assert!(hint.contains("Full control") && hint.contains("Devices on Studio Mac"), "{hint}");
        status.apply(Ok(DeviceMe { name: "Office PC".into(), full_control: true, same_machine: false }));
        assert_eq!(status.rows()[3].value, "On");
        assert_eq!(status.full_control_hint(), None);
    }

    #[test]
    fn an_unreachable_server_keeps_the_last_full_control_and_says_so() {
        let mut status = ServerStatus::new(&pairing("https://192.168.1.20:47800", None));
        assert_eq!(status.rows()[0].value, "https://192.168.1.20:47800");
        status.apply(Ok(DeviceMe { full_control: true, ..Default::default() }));
        status.apply(Err(ClientError::Transport("connection refused".into())));
        let rows = status.rows();
        assert!(rows[2].value.starts_with("Not reachable") && rows[2].tone == Tone::Warn, "{:?}", rows[2]);
        assert_eq!(rows[3].value, "On");
        status.apply(Ok(DeviceMe { full_control: true, ..Default::default() }));
        assert_eq!(status.rows()[2].value, "Reachable");
    }

    #[test]
    fn a_server_on_this_computer_needs_no_grant() {
        let mut status = ServerStatus::new(&pairing("http://127.0.0.1:47800", Some("This PC")));
        status.apply(Ok(DeviceMe::default()));
        assert!(status.rows()[3].value.starts_with("Not needed"));
    }

    #[test]
    fn a_refused_token_says_to_connect_again() {
        let mut status = ServerStatus::new(&pairing("https://192.168.1.20:47800", Some("Studio Mac")));
        status.apply(Err(api(401, "unauthorized", "unauthorized")));
        let rows = status.rows();
        assert!(rows[2].value.contains("Connect again"), "{:?}", rows[2]);
    }

    const ALLOWED: &str = r#"{"status":"allowed","token":"new-token-456","device_id":"dev_new","node_id":"n","name":"Laptop"}"#;
    const ACCEPTED: (u16, &str) = (202, r#"{"pairing_id":"p1","secret":"s1","expires_in":30}"#);

    fn stored_old(dir: &std::path::Path) -> PairingStore {
        let store = mem(dir.join("pairing.json"));
        store.save(&pairing("http://127.0.0.1:1", Some("Old"))).unwrap();
        store
    }

    fn link_to(fake: &crate::client::fake::Fake) -> String {
        format!("ironpet://pair?u={}&c=123456", fake.url)
    }

    fn old_base(store: &PairingStore) -> String {
        store.load().unwrap().unwrap().base_url
    }

    #[test]
    fn a_start_link_replaces_the_saved_pairing_and_the_next_start_keeps_it() {
        let a = serve(vec![(200, r#"{"id":"dev_old"}"#)]);
        let b = serve(vec![ACCEPTED, (200, ALLOWED), (200, r#"{"id":"dev_new"}"#)]);
        let dir = tempfile::tempdir().unwrap();
        let store = mem(dir.path().join("pairing.json"));
        store.save(&pairing(&a.url, Some("A"))).unwrap();
        let mut waited = false;
        let result = use_start_link(&store, Some(&link_to(&b)), "PC", Duration::from_millis(1), || waited = true, || {});
        let StartLink::Switched(p) = result else { panic!("{result:?}") };
        assert!(waited);
        assert_eq!(p.base_url, b.url);
        assert_eq!(old_base(&store), b.url);
        match start(&store, None, "PC", Duration::from_millis(1), || {}) {
            Start::Paired(p) => assert_eq!(p.base_url, b.url),
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn a_used_start_link_keeps_the_saved_server_and_names_it() {
        let a = serve(vec![]);
        let b = serve(vec![(401, r#"{"code":"unauthorized"}"#)]);
        let dir = tempfile::tempdir().unwrap();
        let store = mem(dir.path().join("pairing.json"));
        store.save(&pairing(&a.url, Some("Studio"))).unwrap();
        let mut ran = false;
        let result = use_start_link(&store, Some(&link_to(&b)), "PC", Duration::from_millis(1), || {}, || ran = true);
        let StartLink::Refused { reason, kept } = result else { panic!("{result:?}") };
        assert!(reason.contains("already used or has expired"), "{reason}");
        assert_eq!(kept.as_deref(), Some("Studio"));
        assert_eq!(old_base(&store), a.url);
        assert!(!ran);
    }

    #[test]
    fn an_expired_start_link_keeps_the_saved_server() {
        let a = serve(vec![]);
        let b = serve(vec![ACCEPTED, (200, r#"{"status":"expired"}"#)]);
        let dir = tempfile::tempdir().unwrap();
        let store = mem(dir.path().join("pairing.json"));
        store.save(&pairing(&a.url, None)).unwrap();
        let mut ran = false;
        let result = use_start_link(&store, Some(&link_to(&b)), "PC", Duration::from_millis(1), || {}, || ran = true);
        let StartLink::Refused { reason, kept } = result else { panic!("{result:?}") };
        assert!(reason.contains("expired"), "{reason}");
        assert_eq!(kept, Some(a.url.clone()), "a server with no name is shown by its address");
        assert_eq!(old_base(&store), a.url);
        assert!(!ran);
    }

    #[test]
    fn a_start_link_works_when_the_saved_server_is_not_reachable() {
        let b = serve(vec![ACCEPTED, (200, ALLOWED), (200, r#"{"id":"dev_new"}"#)]);
        let dir = tempfile::tempdir().unwrap();
        let store = stored_old(dir.path());
        let result = use_start_link(&store, Some(&link_to(&b)), "PC", Duration::from_millis(1), || {}, || {});
        assert!(matches!(result, StartLink::Switched(_)), "{result:?}");
        assert_eq!(old_base(&store), b.url);
    }

    #[test]
    fn no_start_link_leaves_the_saved_pairing_alone() {
        let a = serve(vec![(200, r#"{"id":"dev_old"}"#)]);
        let dir = tempfile::tempdir().unwrap();
        let store = mem(dir.path().join("pairing.json"));
        store.save(&pairing(&a.url, Some("A"))).unwrap();
        let before = store.load().unwrap();
        for link in [None, Some(""), Some("  ")] {
            let result = use_start_link(&store, link, "PC", Duration::from_millis(1), || panic!("no pairing"), || panic!("no switch"));
            assert!(matches!(result, StartLink::NoLink));
            assert_eq!(store.load().unwrap(), before);
        }
        match start(&store, None, "PC", Duration::from_millis(1), || {}) {
            Start::Paired(p) => assert_eq!(p.base_url, a.url),
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn a_start_link_whose_server_rejects_the_new_token_keeps_the_saved_pairing() {
        let a = serve(vec![]);
        let b = serve(vec![ACCEPTED, (200, ALLOWED), (401, r#"{"code":"unauthorized"}"#)]);
        let dir = tempfile::tempdir().unwrap();
        let store = mem(dir.path().join("pairing.json"));
        store.save(&pairing(&a.url, Some("A"))).unwrap();
        let mut ran = false;
        let result = use_start_link(&store, Some(&link_to(&b)), "PC", Duration::from_millis(1), || {}, || ran = true);
        assert!(matches!(result, StartLink::Refused { kept: Some(_), .. }), "{result:?}");
        assert_eq!(old_base(&store), a.url);
        assert!(!ran);
    }

    #[test]
    fn a_start_link_with_nothing_saved_pairs_and_a_bad_one_keeps_nothing() {
        let b = serve(vec![ACCEPTED, (200, ALLOWED), (200, r#"{"id":"dev_new"}"#)]);
        let dir = tempfile::tempdir().unwrap();
        let store = mem(dir.path().join("pairing.json"));
        let bad = use_start_link(&store, Some("hello"), "PC", Duration::from_millis(1), || {}, || {});
        assert!(matches!(bad, StartLink::Refused { kept: None, .. }), "{bad:?}");
        let ok = use_start_link(&store, Some(&link_to(&b)), "PC", Duration::from_millis(1), || {}, || {});
        assert!(matches!(ok, StartLink::Switched(_)), "{ok:?}");
    }

    #[test]
    fn a_new_link_replaces_the_stored_pairing_after_the_new_token_works() {
        let fake = serve(vec![ACCEPTED, (200, ALLOWED), (200, r#"{"id":"dev_new"}"#)]);
        let dir = tempfile::tempdir().unwrap();
        let store = stored_old(dir.path());
        let link = format!("ironpet://pair?u={}&c=123456", fake.url);
        let mut waited = false;
        let new = switch_server(&link, "My PC", &store, Duration::from_millis(1), || waited = true, || {}).unwrap();
        assert!(waited);
        assert_eq!(new.pairing.token, "new-token-456");
        assert_eq!(store.load().unwrap(), Some(new.pairing));
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[2].line, "GET /v1/devices/me HTTP/1.1");
        assert_eq!(seen[2].header("authorization"), Some("Bearer new-token-456"));
    }

    #[test]
    fn the_hook_runs_after_the_new_token_works_and_before_the_file_is_saved() {
        let fake = serve(vec![ACCEPTED, (200, ALLOWED), (200, r#"{"id":"dev_new"}"#)]);
        let dir = tempfile::tempdir().unwrap();
        let store = stored_old(dir.path());
        let old = store.load().unwrap();
        let link = format!("ironpet://pair?u={}&c=123456", fake.url);
        let mut stored_in_hook = None;
        let mut requests_in_hook = 0;
        let new = switch_server(&link, "My PC", &store, Duration::from_millis(1), || {}, || {
            stored_in_hook = store.load().unwrap();
            requests_in_hook = fake.seen.lock().unwrap().len();
        })
        .unwrap();
        assert_eq!(stored_in_hook, old, "the old pairing is still stored when the hook runs");
        assert_eq!(requests_in_hook, 3, "the new token was checked before the hook ran");
        assert_eq!(store.load().unwrap(), Some(new.pairing));
    }

    #[test]
    fn a_failed_check_does_not_run_the_hook() {
        let fake = serve(vec![ACCEPTED, (200, ALLOWED), (401, r#"{"code":"unauthorized"}"#)]);
        let dir = tempfile::tempdir().unwrap();
        let store = stored_old(dir.path());
        let mut ran = false;
        let link = format!("ironpet://pair?u={}&c=123456", fake.url);
        let result = switch_server(&link, "My PC", &store, Duration::from_millis(1), || {}, || ran = true);
        assert!(result.is_err());
        assert!(!ran, "the old channel stays open when the new server does not accept the token");
    }

    #[test]
    fn a_denied_link_keeps_the_old_pairing_and_says_why() {
        let fake = serve(vec![ACCEPTED, (200, r#"{"status":"denied"}"#)]);
        let dir = tempfile::tempdir().unwrap();
        let store = stored_old(dir.path());
        let before = store.load().unwrap();
        let err = switch_server(&format!("ironpet://pair?u={}&c=1", fake.url), "PC", &store, Duration::from_millis(1), || {}, || {}).unwrap_err();
        assert!(err.to_string().contains("refused"), "{err}");
        assert_eq!(store.load().unwrap(), before);
    }

    #[test]
    fn an_expired_link_keeps_the_old_pairing() {
        let fake = serve(vec![ACCEPTED, (200, r#"{"status":"expired"}"#)]);
        let dir = tempfile::tempdir().unwrap();
        let store = stored_old(dir.path());
        let before = store.load().unwrap();
        let err = switch_server(&format!("ironpet://pair?u={}&c=1", fake.url), "PC", &store, Duration::from_millis(1), || {}, || {}).unwrap_err();
        assert!(err.to_string().contains("expired"), "{err}");
        assert_eq!(store.load().unwrap(), before);
    }

    #[test]
    fn a_bad_link_keeps_the_old_pairing_and_contacts_nobody() {
        let dir = tempfile::tempdir().unwrap();
        let store = stored_old(dir.path());
        let before = store.load().unwrap();
        let err = switch_server("hello", "PC", &store, Duration::from_millis(1), || {}, || {}).unwrap_err();
        assert!(matches!(err, SwitchError::BadLink(_)), "{err}");
        assert!(err.to_string().starts_with("That is not a pairing link"));
        assert_eq!(store.load().unwrap(), before);
    }

    #[test]
    fn a_new_token_the_server_does_not_accept_keeps_the_old_pairing() {
        let fake = serve(vec![ACCEPTED, (200, ALLOWED), (401, r#"{"error":{"code":"unauthorized","message":"unauthorized"}}"#)]);
        let dir = tempfile::tempdir().unwrap();
        let store = stored_old(dir.path());
        let before = store.load().unwrap();
        let err = switch_server(&format!("ironpet://pair?u={}&c=1", fake.url), "PC", &store, Duration::from_millis(1), || {}, || {}).unwrap_err();
        assert!(matches!(err, SwitchError::Check(_)), "{err}");
        assert_eq!(store.load().unwrap(), before);
        assert!(!err.to_string().contains("new-token-456"));
    }

    #[test]
    fn no_pairing_and_no_link_needs_a_link_instead_of_exiting() {
        let dir = tempfile::tempdir().unwrap();
        let store = mem(dir.path().join("pairing.json"));
        let started = start(&store, None, "PC", Duration::from_millis(1), || {});
        assert!(matches!(started, Start::NeedsLink { note: None }), "{started:?}");
        let started = start(&store, Some("  "), "PC", Duration::from_millis(1), || {});
        assert!(matches!(started, Start::NeedsLink { note: None }), "{started:?}");
    }

    #[test]
    fn a_bad_start_link_needs_a_link_and_says_why() {
        let dir = tempfile::tempdir().unwrap();
        let store = mem(dir.path().join("pairing.json"));
        let started = start(&store, Some("nonsense"), "PC", Duration::from_millis(1), || {});
        let Start::NeedsLink { note: Some(note) } = started else { panic!("{started:?}") };
        assert!(note.starts_with("That is not a pairing link"), "{note}");
    }

    #[test]
    fn a_stored_pairing_of_an_unreachable_server_starts_the_app_and_is_kept() {
        let dir = tempfile::tempdir().unwrap();
        let store = stored_old(dir.path());
        let started = start(&store, None, "PC", Duration::from_millis(1), || {});
        assert!(matches!(started, Start::Paired(_)), "{started:?}");
        assert!(store.load().unwrap().is_some());
    }

    #[test]
    fn a_start_link_pairs_when_nothing_is_stored() {
        let fake = serve(vec![ACCEPTED, (200, ALLOWED)]);
        let dir = tempfile::tempdir().unwrap();
        let store = mem(dir.path().join("pairing.json"));
        let link = format!("ironpet://pair?u={}&c=123456", fake.url);
        let started = start(&store, Some(&link), "PC", Duration::from_millis(1), || {});
        assert!(matches!(started, Start::Paired(_)), "{started:?}");
        assert_eq!(store.load().unwrap().unwrap().token, "new-token-456");
    }

    fn shared_store(dir: &std::path::Path) -> (std::sync::Arc<MemoryStore>, PairingStore) {
        struct Shared(std::sync::Arc<MemoryStore>);
        impl crate::secret::SecretStore for Shared {
            fn kind(&self) -> crate::secret::TokenKeeping {
                self.0.kind()
            }
            fn put(&self, a: &str, s: &str) -> Result<(), crate::secret::StoreError> {
                self.0.put(a, s)
            }
            fn get(&self, a: &str) -> Result<Option<String>, crate::secret::StoreError> {
                self.0.get(a)
            }
            fn delete(&self, a: &str) -> Result<(), crate::secret::StoreError> {
                self.0.delete(a)
            }
        }
        let memory = std::sync::Arc::new(MemoryStore::new());
        let store = PairingStore::with_store(dir.join("pairing.json"), Box::new(Shared(memory.clone())));
        store.save(&pairing("http://127.0.0.1:1", Some("Old"))).unwrap();
        (memory, store)
    }

    #[test]
    fn a_switch_deletes_the_old_token_item_after_the_new_pairing_is_saved() {
        let fake = serve(vec![ACCEPTED, (200, ALLOWED), (200, r#"{"id":"dev_new"}"#)]);
        let dir = tempfile::tempdir().unwrap();
        let (memory, store) = shared_store(dir.path());
        assert_eq!(memory.accounts(), vec!["dev_old".to_string()]);
        let switched = switch_server(&format!("ironpet://pair?u={}&c=1", fake.url), "PC", &store, Duration::from_millis(1), || {}, || {}).unwrap();
        assert_eq!(switched.leftover, None);
        assert_eq!(memory.accounts(), vec!["dev_new".to_string()]);
        assert_eq!(memory.peek("dev_new").as_deref(), Some("new-token-456"));
    }

    #[test]
    fn a_switch_keeps_the_old_item_until_the_new_pairing_works() {
        let fake = serve(vec![ACCEPTED, (200, r#"{"status":"denied"}"#)]);
        let dir = tempfile::tempdir().unwrap();
        let (memory, store) = shared_store(dir.path());
        switch_server(&format!("ironpet://pair?u={}&c=1", fake.url), "PC", &store, Duration::from_millis(1), || {}, || {}).unwrap_err();
        assert_eq!(memory.accounts(), vec!["dev_old".to_string()]);
    }

    #[test]
    fn a_switch_whose_old_item_cannot_be_deleted_says_so() {
        let _serial = crate::pairing::LEFTOVER_TEST.lock().unwrap_or_else(|e| e.into_inner());
        let fake = serve(vec![ACCEPTED, (200, ALLOWED), (200, r#"{"id":"dev_new"}"#)]);
        let dir = tempfile::tempdir().unwrap();
        let (memory, store) = shared_store(dir.path());
        memory.fail_delete_with(Some(crate::secret::StoreError::Unavailable("busy".into())));
        let switched = switch_server(&format!("ironpet://pair?u={}&c=1", fake.url), "PC", &store, Duration::from_millis(1), || {}, || {}).unwrap();
        let leftover = switched.leftover.unwrap();
        assert!(leftover.contains("still in the Keychain") && leftover.contains("busy"), "{leftover}");
        assert!(!leftover.contains("new-token-456") && !leftover.contains("old-token-123"));
    }

    #[test]
    fn a_switch_the_store_refuses_keeps_the_old_pairing_and_revokes_the_new_device() {
        let fake = serve(vec![ACCEPTED, (200, ALLOWED), (200, r#"{"id":"dev_new"}"#), (200, "{}")]);
        let dir = tempfile::tempdir().unwrap();
        let (memory, store) = shared_store(dir.path());
        let before = store.load().unwrap();
        memory.fail_with(Some(crate::secret::StoreError::Locked("locked".into())));
        let err = switch_server(&format!("ironpet://pair?u={}&c=1", fake.url), "PC", &store, Duration::from_millis(1), || {}, || {}).unwrap_err();
        assert!(matches!(err, SwitchError::Store(_)), "{err}");
        assert!(!err.to_string().contains("new-token-456"));
        memory.fail_with(None);
        assert_eq!(store.load().unwrap(), before);
        assert_eq!(fake.seen.lock().unwrap()[3].line, "DELETE /v1/devices/me HTTP/1.1");
    }
}
