//! Phone pairing on Windows. The host serves plain HTTP on 127.0.0.1, so an iPhone cannot reach it. While the app runs, the
//! TLS front (`ironpet-front`) listens on the LAN port and forwards to the host's front port, the one after the host's own port. When the app quits, nothing listens.

use ironpet_front::{
    default_tls_folder, lan_address, phone_link, front_upstream_of, Front, FrontConfig, Identity, DEFAULT_FRONT_PORT,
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
    front: Option<Front>,
    upstream: Option<std::net::SocketAddr>,
    status: Status,
}

static STATE: std::sync::Mutex<State> = std::sync::Mutex::new(State { front: None, upstream: None, status: Status::Off });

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

/// Starts or stops the front to match the switch. Stopping closes every phone connection. A start that cannot happen says why in the
/// status, and the app works without it.
pub fn apply(enabled: bool) -> Status {
    let mut state = state();
    state.front = None;
    state.status = Status::Off;
    if !enabled {
        return state.status.clone();
    }
    let Some(upstream) = state.upstream else {
        state.status = Status::Failed("The host is not on this computer, so phones pair with the host directly.".into());
        return state.status.clone();
    };
    let identity = match identity() {
        Ok(identity) => identity,
        Err(e) => {
            state.status = Status::Failed(format!("The host has not made its certificate yet. {e}"));
            return state.status.clone();
        }
    };
    let listen = ([0, 0, 0, 0], front_port()).into();
    match Front::start(FrontConfig { listen, upstream, identity }) {
        Ok(mut front) => {
            // Lists this computer under "Pair a computer" on a phone. A network without multicast still has the pairing link.
            let _ = front.advertise(&ironpet_front::Advertisement { name: ironpet_front::computer_name(), node_id: None });
            let address = detected_address().unwrap_or_else(|| "127.0.0.1".into());
            state.status = Status::Listening { address, port: front.local_addr().port() };
            state.front = Some(front);
        }
        Err(e) => state.status = Status::Failed(format!("Cannot listen on port {}: {e}", front_port())),
    }
    state.status.clone()
}

/// The link a phone scans: the host's pairing link with the address phones use, the front's port and its certificate.
pub fn phone_link_for(loopback_link: &str, address: Option<&str>) -> Result<String, String> {
    let host = address
        .map(str::to_string)
        .or_else(detected_address)
        .ok_or("No network address found. Connect to Wi-Fi or add a custom address.")?;
    let fingerprint = identity()?.fingerprint();
    phone_link(loopback_link, &host, front_port(), &fingerprint).map_err(|_| "The host's pairing link is not valid.".to_string())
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
