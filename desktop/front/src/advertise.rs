//! Announces the front on the local network as `_ironpet._tcp`, so a phone lists this computer under "Pair a computer".
//! It matches the Swift app's `BonjourAdvertiser`: the service name is the computer's name, the port is the one the front listens on,
//! and the TXT record has `v=1`. The extra `node` key names the server's node id, which the current phone ignores.
//! The announcement holds nothing secret. A phone that finds it still needs the user to approve the pairing.

use std::io;

use mdns_sd::{ServiceDaemon, ServiceInfo};

pub const SERVICE_TYPE: &str = "_ironpet._tcp.local.";

/// What the front announces besides its port.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Advertisement {
    /// The service name a phone lists, normally the computer's name.
    pub name: String,
    /// The server's node id, sent as the TXT key `node` when known.
    pub node_id: Option<String>,
}

/// A running announcement. Dropping it sends the goodbye packet and stops the responder.
pub(crate) struct Announcement {
    daemon: ServiceDaemon,
    fullname: String,
}

impl Announcement {
    pub(crate) fn start(ad: &Advertisement, port: u16) -> io::Result<Self> {
        let other = |e: mdns_sd::Error| io::Error::other(e.to_string());
        let daemon = ServiceDaemon::new().map_err(other)?;
        let mut txt = vec![("v".to_string(), "1".to_string())];
        if let Some(node) = ad.node_id.as_deref().filter(|n| !n.is_empty()) {
            txt.push(("node".to_string(), node.to_string()));
        }
        let host = format!("{}.local.", host_label(&ad.name));
        // An empty address list with `enable_addr_auto` announces every address of the computer, and follows a change of address.
        let info = ServiceInfo::new(SERVICE_TYPE, &ad.name, &host, "", port, &txt[..])
            .map_err(other)?
            .enable_addr_auto();
        let fullname = info.get_fullname().to_string();
        daemon.register(info).map_err(other)?;
        Ok(Self { daemon, fullname })
    }
}

impl Drop for Announcement {
    fn drop(&mut self) {
        // Both calls answer on a channel. Waiting for them sends the goodbye before the process or the test goes on.
        if let Ok(done) = self.daemon.unregister(&self.fullname) {
            let _ = done.recv_timeout(std::time::Duration::from_secs(1));
        }
        if let Ok(done) = self.daemon.shutdown() {
            let _ = done.recv_timeout(std::time::Duration::from_secs(1));
        }
    }
}

/// A DNS host label from a computer name: letters, digits and hyphens only, since a name like "Aleks's Mac" is not valid in a host name.
fn host_label(name: &str) -> String {
    let label: String = name
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect::<String>()
        .trim_matches('-')
        .to_string();
    // A DNS label holds at most 63 bytes, and the label is ASCII here.
    let label = label.chars().take(63).collect::<String>().trim_end_matches('-').to_string();
    if label.is_empty() {
        "ironpet".to_string()
    } else {
        label
    }
}

/// Runs a command and returns its trimmed, non-empty output.
fn command_output(program: &str, args: &[&str]) -> Option<String> {
    let out = std::process::Command::new(program).args(args).output().ok()?;
    let text = String::from_utf8(out.stdout).ok()?.trim().to_string();
    (out.status.success() && !text.is_empty()).then_some(text)
}

/// The computer's name, for a front started without one. On a Mac it is the Computer Name from System Settings, as the Swift app
/// announces it. Elsewhere it is `COMPUTERNAME`, `HOSTNAME` or the `hostname` of the system.
pub fn computer_name() -> String {
    let mac = if cfg!(target_os = "macos") { command_output("scutil", &["--get", "ComputerName"]) } else { None };
    mac.or_else(|| {
        ["COMPUTERNAME", "HOSTNAME"].iter().find_map(|k| std::env::var(k).ok().filter(|v| !v.is_empty()))
    })
    .or_else(|| command_output("hostname", &[]))
    .unwrap_or_else(|| "IronPet".to_string())
}

#[cfg(test)]
mod tests {
    use super::host_label;

    #[test]
    fn host_label_keeps_letters_digits_and_hyphens() {
        assert_eq!(host_label("Aleks's Mac"), "Aleks-s-Mac");
        assert_eq!(host_label("''"), "ironpet");
        assert_eq!(host_label(&"a".repeat(100)).len(), 63);
    }
}
