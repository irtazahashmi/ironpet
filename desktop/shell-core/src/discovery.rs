//! IronPet servers on the local network, for the first-start screen. A server whose remote access is on announces `_ironpet._tcp` on
//! its TLS front (see `ironpet-front`). Being found gives no access: the app sends no token and no code to a found server.
//!
//! The decisions are pure functions over what the browse returned, so a test needs no network. The real browse is `MdnsBrowser`. The
//! screen starts it when it opens and drops it when it closes.

use std::collections::HashSet;
use std::net::IpAddr;

use mdns_sd::{ResolvedService, ServiceDaemon, ServiceEvent, ServiceInfo};

/// The service type the front announces.
pub const SERVICE_TYPE: &str = "_ironpet._tcp.local.";

/// A server found on the network.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FoundServer {
    /// The key of the announcement (its full service name). A removal names it.
    pub key: String,
    /// The announced name, as the server's computer calls itself.
    pub name: String,
    /// The server's node id from the TXT key `node`, when the announcement has one.
    pub node_id: Option<String>,
    /// `https://<address>:<port>` of its TLS front.
    pub base_url: String,
}

impl FoundServer {
    /// The address a row shows: `host:port` without the scheme.
    pub fn address(&self) -> &str {
        self.base_url.strip_prefix("https://").unwrap_or(&self.base_url)
    }
}

/// What a browse reports.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BrowseEvent {
    Found(FoundServer),
    /// The announcement with this key went away.
    Gone(String),
}

/// Something that reports servers as the network announces them.
pub trait Browser: Send {
    /// What arrived since the last call. Never blocks.
    fn poll(&mut self) -> Vec<BrowseEvent>;
}

/// The instance name of a full service name: `Studio._ironpet._tcp.local.` is `Studio`. A dot inside the name is escaped as `\.`.
pub fn instance_name(fullname: &str) -> String {
    mdns_sd::instance_name_unescaped(fullname)
}

/// The address to use out of the announced ones: an IPv4 address first (a private one before a link-local one), else an IPv6 address.
/// Loopback and unspecified addresses are never used. `None` when nothing is usable.
pub fn pick_address(addresses: &[IpAddr]) -> Option<IpAddr> {
    let usable: Vec<IpAddr> = addresses.iter().copied().filter(|a| !a.is_loopback() && !a.is_unspecified()).collect();
    let rank = |a: &IpAddr| match a {
        IpAddr::V4(v4) if !v4.is_link_local() => 0,
        IpAddr::V4(_) => 1,
        IpAddr::V6(v6) if (v6.segments()[0] & 0xffc0) != 0xfe80 => 2,
        // A link-local IPv6 address needs a zone, which a URL here does not carry.
        IpAddr::V6(_) => 3,
    };
    usable.into_iter().filter(|a| rank(a) < 3).min_by_key(|a| (rank(a), *a))
}

/// A found server from the parts of an announcement. `None` when it has no port, no usable address or no `v` key in its TXT record.
pub fn found_from_parts(fullname: &str, addresses: &[IpAddr], port: u16, txt: &dyn Fn(&str) -> Option<String>) -> Option<FoundServer> {
    txt("v")?;
    if port == 0 {
        return None;
    }
    let address = pick_address(addresses)?;
    let host = match address {
        IpAddr::V4(v4) => v4.to_string(),
        IpAddr::V6(v6) => format!("[{v6}]"),
    };
    let name = instance_name(fullname);
    let name = if name.trim().is_empty() { host.clone() } else { name };
    Some(FoundServer {
        key: fullname.to_string(),
        name,
        node_id: txt("node").filter(|n| !n.trim().is_empty()),
        base_url: format!("https://{host}:{port}"),
    })
}

/// A found server from a registered `ServiceInfo` (name, addresses, port, TXT `v` and `node`).
pub fn found_from_info(info: &ServiceInfo) -> Option<FoundServer> {
    let addresses: Vec<IpAddr> = info.get_addresses().iter().copied().collect();
    found_from_parts(info.get_fullname(), &addresses, info.get_port(), &|key| info.get_property_val_str(key).map(str::to_string))
}

/// A found server from what the browse resolved.
pub fn found_from_resolved(service: &ResolvedService) -> Option<FoundServer> {
    let addresses: Vec<IpAddr> = service.get_addresses().iter().map(|a| a.to_ip_addr()).collect();
    found_from_parts(service.get_fullname(), &addresses, service.get_port(), &|key| service.get_property_val_str(key).map(str::to_string))
}

/// The list the screen shows. A server found again replaces its entry, and two announcements with the same node id are one server
/// (the same computer on two networks). The first one stays.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct FoundList {
    servers: Vec<FoundServer>,
}

impl FoundList {
    pub fn servers(&self) -> &[FoundServer] {
        &self.servers
    }

    pub fn is_empty(&self) -> bool {
        self.servers.is_empty()
    }

    pub fn apply(&mut self, event: BrowseEvent) {
        match event {
            BrowseEvent::Gone(key) => self.servers.retain(|s| s.key != key),
            BrowseEvent::Found(found) => {
                if let Some(same) = self.servers.iter_mut().find(|s| s.key == found.key) {
                    *same = found;
                    return;
                }
                if let Some(node) = found.node_id.as_deref() {
                    if self.servers.iter().any(|s| s.node_id.as_deref() == Some(node)) {
                        return;
                    }
                }
                self.servers.push(found);
            }
        }
    }

    pub fn find(&self, key: &str) -> Option<&FoundServer> {
        self.servers.iter().find(|s| s.key == key)
    }
}

/// The real browse over multicast DNS. Dropping it stops the browse and the responder thread.
pub struct MdnsBrowser {
    daemon: ServiceDaemon,
    events: mdns_sd::Receiver<ServiceEvent>,
    seen: HashSet<String>,
}

impl MdnsBrowser {
    /// Starts browsing. The first browse on macOS makes the system ask once for Local Network access.
    pub fn start() -> std::io::Result<Self> {
        let other = |e: mdns_sd::Error| std::io::Error::other(e.to_string());
        let daemon = ServiceDaemon::new().map_err(other)?;
        let events = daemon.browse(SERVICE_TYPE).map_err(other)?;
        Ok(Self { daemon, events, seen: HashSet::new() })
    }
}

impl Browser for MdnsBrowser {
    fn poll(&mut self) -> Vec<BrowseEvent> {
        let mut out = Vec::new();
        while let Ok(event) = self.events.try_recv() {
            match event {
                ServiceEvent::ServiceResolved(service) => {
                    if let Some(found) = found_from_resolved(&service) {
                        self.seen.insert(found.key.clone());
                        out.push(BrowseEvent::Found(found));
                    }
                }
                ServiceEvent::ServiceRemoved(_, fullname) => {
                    if self.seen.remove(&fullname) {
                        out.push(BrowseEvent::Gone(fullname));
                    }
                }
                _ => {}
            }
        }
        out
    }
}

impl Drop for MdnsBrowser {
    fn drop(&mut self) {
        let _ = self.daemon.stop_browse(SERVICE_TYPE);
        if let Ok(done) = self.daemon.shutdown() {
            let _ = done.recv_timeout(std::time::Duration::from_millis(500));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ip(text: &str) -> IpAddr {
        text.parse().unwrap()
    }

    fn info(name: &str, addresses: &[&str], port: u16, txt: &[(&str, &str)]) -> ServiceInfo {
        let txt: Vec<(String, String)> = txt.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
        let addresses: Vec<IpAddr> = addresses.iter().map(|a| ip(a)).collect();
        ServiceInfo::new(SERVICE_TYPE, name, "studio.local.", &addresses[..], port, &txt[..]).unwrap()
    }

    #[test]
    fn a_service_info_becomes_a_found_server_with_its_name_address_and_node() {
        let found = found_from_info(&info("Studio", &["192.0.2.10"], 47382, &[("v", "1"), ("node", "n-1")])).unwrap();
        assert_eq!(found.name, "Studio");
        assert_eq!(found.node_id.as_deref(), Some("n-1"));
        assert_eq!(found.base_url, "https://192.0.2.10:47382");
        assert_eq!(found.address(), "192.0.2.10:47382");
        assert_eq!(found.key, "Studio._ironpet._tcp.local.");
    }

    #[test]
    fn an_ipv4_address_comes_before_an_ipv6_one_and_a_private_one_before_a_link_local_one() {
        let found = found_from_info(&info("Studio", &["fd00::5", "169.254.3.4", "192.0.2.10"], 47382, &[("v", "1")])).unwrap();
        assert_eq!(found.base_url, "https://192.0.2.10:47382");
        let v6_only = found_from_info(&info("Studio", &["fd00::5"], 47382, &[("v", "1")])).unwrap();
        assert_eq!(v6_only.base_url, "https://[fd00::5]:47382");
        assert_eq!(pick_address(&[ip("127.0.0.1"), ip("fe80::1"), ip("0.0.0.0")]), None);
        assert_eq!(pick_address(&[ip("169.254.3.4"), ip("fd00::5")]), Some(ip("169.254.3.4")));
    }

    #[test]
    fn an_announcement_without_the_v_key_a_port_or_an_address_is_not_a_server() {
        assert_eq!(found_from_info(&info("Studio", &["192.0.2.10"], 47382, &[("node", "n")])), None);
        assert_eq!(found_from_info(&info("Studio", &["192.0.2.10"], 0, &[("v", "1")])), None);
        assert_eq!(found_from_info(&info("Studio", &["127.0.0.1"], 47382, &[("v", "1")])), None);
    }

    #[test]
    fn two_announcements_of_one_node_are_one_server_and_a_removal_drops_it() {
        let a = found_from_info(&info("Studio", &["192.0.2.10"], 47382, &[("v", "1"), ("node", "n-1")])).unwrap();
        let b = found_from_info(&info("Studio (2)", &["198.51.100.4"], 47382, &[("v", "1"), ("node", "n-1")])).unwrap();
        let other = found_from_info(&info("Office", &["192.0.2.20"], 47382, &[("v", "1"), ("node", "n-2")])).unwrap();
        let mut list = FoundList::default();
        for found in [a.clone(), b, other.clone(), a.clone()] {
            list.apply(BrowseEvent::Found(found));
        }
        assert_eq!(list.servers(), [a.clone(), other]);
        list.apply(BrowseEvent::Gone(a.key.clone()));
        assert_eq!(list.servers().len(), 1);
        assert!(list.find(&a.key).is_none());
    }

    #[test]
    fn a_name_with_a_dot_reads_back_as_announced() {
        let found = found_from_info(&info("Dr. Who's Mac", &["192.0.2.10"], 47382, &[("v", "1")])).unwrap();
        assert_eq!(found.name, "Dr. Who's Mac");
    }
}
