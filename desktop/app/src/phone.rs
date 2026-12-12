//! Phone pairing on Windows. The host serves plain HTTP on 127.0.0.1, so an iPhone cannot reach it. While the app runs, the
//! TLS front (`ironpet-front`) listens on the LAN port and forwards to the host. When the app quits, nothing listens.

use ironpet_front::{
    default_tls_folder, lan_address, phone_link, upstream_of, Front, FrontConfig, Identity,
    DEFAULT_FRONT_PORT,
};

/// The LAN port: `IRONPET_FRONT_PORT`, else 47381.
fn front_port() -> u16 {
    std::env::var("IRONPET_FRONT_PORT")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(DEFAULT_FRONT_PORT)
}

fn identity() -> Result<Identity, String> {
    let folder = default_tls_folder().ok_or("cannot find the data folder")?;
    Identity::load(&folder).map_err(|e| e.to_string())
}

/// Starts the front for the host the app paired with. Returns `None`, with the reason on stderr, when it cannot: the host has not
/// written its certificate yet, the host is not on this machine, or the LAN port is taken. The app works without it.
pub fn start_front(host_base_url: &str) -> Option<Front> {
    let Some(upstream) = upstream_of(host_base_url) else {
        eprintln!("ironpet: phone pairing is off, the host is not on this machine");
        return None;
    };
    let identity = match identity() {
        Ok(identity) => identity,
        Err(e) => {
            eprintln!("ironpet: phone pairing is off. {e}");
            return None;
        }
    };
    let listen = ([0, 0, 0, 0], front_port()).into();
    match Front::start(FrontConfig {
        listen,
        upstream,
        identity,
    }) {
        Ok(front) => {
            eprintln!(
                "ironpet: phones can pair on port {} while this app runs. Certificate SHA-256 {}. \
                 Run `ironpet --phone-link <link the host printed>` for the link to scan.",
                front.local_addr().port(),
                front.fingerprint()
            );
            Some(front)
        }
        Err(e) => {
            eprintln!(
                "ironpet: phone pairing is off. Cannot listen on port {}: {e}",
                front_port()
            );
            None
        }
    }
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
    let Some(host) = std::env::var("IRONPET_LAN_HOST")
        .ok()
        .or_else(|| lan_address().map(|ip| ip.to_string()))
    else {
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
