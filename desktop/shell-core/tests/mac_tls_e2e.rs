//! Pairs the desktop client with the Mac app's own TLS listener (Network.framework), to catch a certificate or TLS setting that rustls
//! refuses. It needs the Swift side, so it is ignored in a plain `cargo test`.
//!
//! Run both together, from the repository root:
//!
//! ```text
//! LINK=$(mktemp -d)/link.txt
//! IRONPET_MAC_TLS_E2E=1 IRONPET_MAC_TLS_LINK=$LINK swift test --filter RemoteMacTLSLinkE2E &
//! (cd desktop && IRONPET_MAC_TLS_LINK=$LINK cargo test -p ironpet-shell-core --test mac_tls_e2e -- --ignored)
//! ```
//!
//! The Swift test writes the link, allows the one pairing and waits for `<link>.done`, which this test writes at the end.

use std::time::{Duration, Instant};

use ironpet_shell_core::client::Client;
use ironpet_shell_core::events::{Event, EventStream};
use ironpet_shell_core::pairing::{pair, PairingLink, PairingStore};
use ironpet_shell_core::secret::MemoryStore;

#[test]
#[ignore = "needs the Swift test RemoteMacTLSLinkE2E, see the file comment"]
fn the_mac_tls_listener_passes_the_pin_check_and_serves_rest_and_events() {
    let path = std::env::var("IRONPET_MAC_TLS_LINK").expect("IRONPET_MAC_TLS_LINK names the link file");
    let started = Instant::now();
    let text = loop {
        match std::fs::read_to_string(&path) {
            Ok(t) if !t.trim().is_empty() => break t,
            _ => {
                assert!(started.elapsed() < Duration::from_secs(120), "the Swift test never wrote the link");
                std::thread::sleep(Duration::from_millis(200));
            }
        }
    };
    let link = PairingLink::parse(&text).expect("the Mac's link parses");
    assert!(link.base_url.starts_with("https://"), "{}", link.base_url);
    assert!(link.fingerprint.is_some(), "the Mac's https link carries f");
    let dir = tempfile::tempdir().unwrap();
    let store = PairingStore::with_store(dir.path().join("pairing.json"), Box::new(MemoryStore::new()));
    let pairing = pair(&link, "Test PC", &store, Duration::from_millis(200), || {}).expect("pairing over the pinned TLS");
    let client = Client::for_pairing(&pairing);
    client.check_token().expect("GET /v1/devices/me");
    let mut stream = EventStream::connect(&pairing.base_url, &pairing.trust(), &pairing.token, None).expect("the events socket opens over wss");
    let first = stream.next(Duration::from_secs(5)).expect("a frame");
    assert!(matches!(first, Some(Event::Hello { .. })), "{first:?}");
    std::fs::write(format!("{path}.done"), "ok").unwrap();
}
