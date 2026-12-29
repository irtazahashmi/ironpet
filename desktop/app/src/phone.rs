//! Phone pairing. The host serves plain HTTP on 127.0.0.1, so an iPhone cannot reach it. While the app runs, the
//! TLS front (`ironpet-front`, its own process) listens on the LAN address and forwards to the host's front port, the one after the host's own port. It keeps running when the app quits and stops with the server.

use ironpet_front::{
    default_tls_folder, lan_address, phone_link, front_upstream_of, Identity, DEFAULT_FRONT_PORT,
};

/// The LAN port: `IRONPET_FRONT_PORT`, else 47382.
fn front_port() -> u16 {
    std::env::var("IRONPET_FRONT_PORT").ok().and_then(|v| v.parse().ok()).unwrap_or(DEFAULT_FRONT_PORT)
}

fn identity() -> Result<Identity, String> {
    let folder = default_tls_folder().ok_or("cannot find the data folder")?;
    Identity::load(&folder).map_err(|e| e.to_string())
}

/// What the front does now, for the Remote API row of Settings.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Status {
    Off,
    Listening { address: String, port: u16 },
    Failed(String),
}

struct State {
    upstream: Option<std::net::SocketAddr>,
    status: Status,
}

static STATE: std::sync::Mutex<State> = std::sync::Mutex::new(State { upstream: None, status: Status::Off });

fn state() -> std::sync::MutexGuard<'static, State> {
    STATE.lock().unwrap_or_else(|e| e.into_inner())
}

/// The host the app paired with. A host that is not on this computer has no front: phones pair with that host directly.
pub fn remember_host(host_base_url: &str) {
    state().upstream = front_upstream_of(host_base_url);
}

/// Whether the host is on this computer, so a front can forward to it.
pub fn available() -> bool {
    state().upstream.is_some()
}

/// Previews only: a host on this computer with the front listening, so the Devices page draws the Remote API and the QR.
#[cfg(feature = "previews")]
pub fn preview_listening(address: &str, port: u16) {
    let mut s = state();
    s.upstream = Some(([127, 0, 0, 1], 7733).into());
    s.status = Status::Listening { address: address.to_string(), port };
}

pub fn status() -> Status {
    state().status.clone()
}

/// The address phones are told to use: the one the person picked, else the one found on this computer.
pub fn detected_address() -> Option<String> {
    std::env::var("IRONPET_LAN_HOST").ok().or_else(|| lan_address().map(|ip| ip.to_string()))
}

/// Starts, restarts or stops the phone front to match the switch and the server's answer. The front is its own process
/// (`ironpet-front serve`): it keeps running when the app quits, and it stops with the server. A start that cannot happen says why in
/// the status, and the app works without it.
pub fn apply(enabled: bool) -> Status {
    use ironpet_shell_core::local_server::{local, FrontStatus};
    let mut state = state();
    state.status = Status::Off;
    if enabled && state.upstream.is_none() {
        state.status = Status::Failed("The host is not on this computer, so phones pair with the host directly.".into());
        return state.status.clone();
    }
    if state.upstream.is_none() {
        return state.status.clone();
    }
    // The start is a few calls on this computer. The state lock is not held for the front's start in the Settings page.
    drop(state);
    let result = match local().apply_front(enabled) {
        FrontStatus::Off => Status::Off,
        FrontStatus::Listening { address, port } => Status::Listening { address, port },
        FrontStatus::Failed(message) => Status::Failed(message),
    };
    let mut state = self::state();
    state.status = result;
    state.status.clone()
}

/// The supervisor looked at the front and its status changed. The status shows in Settings. Nothing changes without a host on this
/// computer.
pub fn set_status(status: ironpet_shell_core::local_server::FrontStatus) {
    use ironpet_shell_core::local_server::FrontStatus;
    let mut state = state();
    if state.upstream.is_none() {
        return;
    }
    state.status = match status {
        FrontStatus::Off => Status::Off,
        FrontStatus::Listening { address, port } => Status::Listening { address, port },
        FrontStatus::Failed(message) => Status::Failed(message),
    };
}

/// After a start gave this app a pairing with the server on this computer (the take-over, a pending start, Try again): remembers
/// the host and applies the front again, because the first apply at launch ran before the server answered. Call it off the main
/// thread, since `apply` makes an HTTP call and waits for the front's port.
pub fn after_start(pairing: &ironpet_shell_core::pairing::Pairing) {
    if !pairing.is_same_computer() {
        return;
    }
    remember_host(&pairing.base_url);
    let enabled = ironpet_shell_core::desktop_settings::SettingsStore::default_path()
        .map(|p| ironpet_shell_core::desktop_settings::SettingsStore::new(p).load().remote_enabled)
        .unwrap_or(false);
    apply(enabled);
}

/// The link a phone scans: the host's pairing link with the address phones use, the front's port and its certificate.
pub fn phone_link_for(loopback_link: &str, address: Option<&str>) -> Result<String, String> {
    let host = address
        .map(str::to_string)
        .or_else(detected_address)
        .ok_or("No network address found. Connect to Wi-Fi or add a custom address.")?;
    let fingerprint = identity()?.fingerprint();
    // The front listens on the port the server named on a Mac, so the link carries that one.
    let port = match status() {
        Status::Listening { port, .. } => port,
        _ => front_port(),
    };
    phone_link(loopback_link, &host, port, &fingerprint).map_err(|_| "The host's pairing link is not valid.".to_string())
}

/// `ironpet --phone-link <loopback link>`: prints the link a phone scans, with this machine's LAN address and the front's port,
/// and returns the exit code.
pub fn print_phone_link(loopback_link: &str) -> i32 {
    let identity = match identity() {
        Ok(identity) => identity,
        Err(e) => {
            eprintln!("ironpet: {e}");
            return 2;
        }
    };
    let Some(host) = std::env::var("IRONPET_LAN_HOST").ok().or_else(|| lan_address().map(|ip| ip.to_string())) else {
        eprintln!("ironpet: cannot find this machine's LAN address. Set IRONPET_LAN_HOST.");
        return 2;
    };
    match phone_link(loopback_link, &host, front_port(), &identity.fingerprint()) {
        Ok(link) => {
            println!("{link}");
            0
        }
        Err(_) => {
            eprintln!("ironpet: that is not a pairing link from the host");
            2
        }
    }
}
