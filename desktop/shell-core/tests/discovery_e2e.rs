//! S2: a front that announces `_ironpet._tcp` on this computer's network is found by the browse of the first-start screen within 5 s.
//! It needs multicast, which a CI runner may block, so it is ignored in a plain `cargo test`. Run it with `--ignored` on a computer
//! with a network. The name is a sample, never a real computer's.

use std::time::{Duration, Instant};

use ironpet_front::{lan_address, Advertisement, Front, FrontConfig, Identity};
use ironpet_shell_core::discovery::{Browser, FoundList, MdnsBrowser};

#[test]
#[ignore = "needs multicast on this computer's network, see the file comment"]
fn a_front_announcing_studio_is_found_by_the_browse() {
    // The throwaway certificate of the front's own tests. It guards nothing.
    let identity = Identity::load(&std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../front/tests/fixtures")).unwrap();
    let lan = lan_address().expect("this computer has a LAN address");
    let mut front = Front::start(FrontConfig { listen: (lan, 0).into(), upstream: ([127, 0, 0, 1], 9).into(), identity }).unwrap();
    let node = format!("test-node-{}", std::process::id());
    front.advertise(&Advertisement { name: "Studio".into(), node_id: Some(node.clone()) }).unwrap();

    let mut browser = MdnsBrowser::start().expect("the browse starts");
    let mut list = FoundList::default();
    let started = Instant::now();
    while started.elapsed() < Duration::from_secs(5) && !list.servers().iter().any(|s| s.node_id.as_deref() == Some(node.as_str())) {
        for event in browser.poll() {
            list.apply(event);
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    let found = list.servers().iter().find(|s| s.node_id.as_deref() == Some(node.as_str())).cloned();
    // The evidence line names the sample, not the computer.
    eprintln!("found within {:?}: name={:?} port={}", started.elapsed(), found.as_ref().map(|f| f.name.clone()), front.local_addr().port());
    let found = found.expect("the announced front is found within 5 s");
    assert_eq!(found.name, "Studio");
    assert!(found.base_url.starts_with("https://"), "{}", found.base_url);
    assert!(found.base_url.ends_with(&format!(":{}", front.local_addr().port())), "{}", found.base_url);
    drop(browser);
}
