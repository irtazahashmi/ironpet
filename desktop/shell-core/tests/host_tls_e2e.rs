//! S1 and S2: the desktop client pairs with a real `IronPetHost` over TLS through `ironpet-front` on this computer's LAN address,
//! with the certificate pinned to the link's `f`. It then loads the lists, sends a chat message, and reads the stub agent's reply from
//! the events socket (`wss`). It needs the Swift products, so it is ignored in a plain `cargo test`. Set `IRONPET_HOST_EXE` and
//! `IRONPET_STUB_EXE` to `IronPetHost` and `IronPetStubAgent`.

use std::io::{BufRead, BufReader};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{channel, Receiver};
use std::time::{Duration, Instant};

use ironpet_front::{lan_address, phone_link, Front, FrontConfig, Identity};
use ironpet_shell_core::client::Client;
use ironpet_shell_core::events::{Event, EventStream};
use ironpet_shell_core::pairing::{pair, reconnect, PairingLink, PairingStore, Reconnect};
use ironpet_shell_core::secret::MemoryStore;

struct Host {
    child: Child,
    lines: Receiver<String>,
}

impl Drop for Host {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn env_path(name: &str) -> PathBuf {
    PathBuf::from(std::env::var_os(name).unwrap_or_else(|| panic!("{name} is not set")))
}

fn wait_for_line(host: &Host, prefix: &str) -> String {
    let deadline = Instant::now() + Duration::from_secs(60);
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        match host.lines.recv_timeout(left) {
            Ok(line) => {
                if let Some(rest) = line.strip_prefix(prefix) {
                    return rest.trim().to_string();
                }
            }
            Err(_) => panic!("the host did not print a line starting with {prefix:?}"),
        }
    }
}

#[test]
#[ignore = "needs IronPetHost and IronPetStubAgent, see the file comment"]
fn the_desktop_client_pairs_over_pinned_tls_and_chats_through_the_front() {
    let work = tempfile::tempdir().unwrap();
    let data = work.path().join("data");
    let bin = work.path().join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    std::fs::copy(env_path("IRONPET_STUB_EXE"), bin.join("cursor-agent")).unwrap();
    // The host also needs the next port for its front listener, so `IRONPET_E2E_PORT` can pin both.
    let port = std::env::var("IRONPET_E2E_PORT").ok().and_then(|p| p.parse().ok()).unwrap_or_else(|| std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port());
    let mut path = vec![bin.clone()];
    path.extend(std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default()));
    let path = std::env::join_paths(path).unwrap();
    let mut child = Command::new(env_path("IRONPET_HOST_EXE"))
        .args(["--port", &port.to_string(), "--auto-allow", "--name", "Test host"])
        .env("IRONPET_ROOT", &data)
        .env("IRONPET_LOGIN_PATH", &path)
        .env("PATH", &path)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .spawn()
        .expect("cannot start IronPetHost");
    let stdout = child.stdout.take().unwrap();
    let (tx, lines) = channel();
    std::thread::spawn(move || {
        for line in BufReader::new(stdout).lines().map_while(Result::ok) {
            let _ = tx.send(line);
        }
    });
    let host = Host { child, lines };
    wait_for_line(&host, "ironpet host listening");
    let loopback_link = wait_for_line(&host, "pairing loopback ");

    let identity = Identity::load(&data.join("tls")).unwrap();
    let fingerprint = identity.fingerprint();
    let lan = lan_address().expect("this computer has a LAN address");
    let front = Front::start(FrontConfig { listen: (lan, 0).into(), upstream: ([127, 0, 0, 1], port + 1).into(), identity }).unwrap();
    let link = phone_link(&loopback_link, &lan.to_string(), front.local_addr().port(), &fingerprint).unwrap();
    let link = PairingLink::parse(&link).expect("the desktop app parses the LAN link");
    assert!(link.base_url.starts_with(&format!("https://{lan}")), "{}", link.base_url);

    // Pair, and read the file the app would keep.
    let store = PairingStore::with_store(work.path().join("config/desktop-pairing.json"), Box::new(MemoryStore::new()));
    let pairing = pair(&link, "Test PC", &store, Duration::from_millis(200), || {}).expect("pairing over pinned TLS");
    let stored = std::fs::read_to_string(store.path()).unwrap();
    assert!(stored.contains(&format!("\"base_url\": \"https://{lan}")) && stored.contains(&fingerprint), "pairing file holds the https URL and the pin");
    eprintln!("pairing file base_url and fingerprint: ok ({})", pairing.base_url);

    // The next start reconnects from the file.
    let Reconnect::Connected(pairing) = reconnect(&store) else { panic!("reconnect did not connect") };

    // The lists load over the pinned connection.
    let client = Client::for_pairing(&pairing);
    client.pet().expect("pet");
    client.tasks().expect("tasks");
    client.automations().expect("automations");
    client.chat(None, None).expect("chat");

    // The reply streams over wss.
    let mut events = EventStream::connect(&pairing.base_url, &pairing.trust(), &pairing.token, None).expect("wss events socket");
    client.send_message("hello over tls", "6f1d2a40-5b0c-4a53-9c55-0d6a1f7e2b11", &[], None).expect("send");
    let deadline = Instant::now() + Duration::from_secs(60);
    let mut changed = false;
    while Instant::now() < deadline && !changed {
        if let Ok(Some(Event::Changed { kind, .. })) = events.next(Duration::from_secs(5)) {
            changed = kind.starts_with("chat.");
        }
    }
    assert!(changed, "no chat event arrived over the events socket");
    let mut reply = false;
    for _ in 0..50 {
        let snapshot = client.chat(None, None).unwrap();
        reply = snapshot.items.iter().any(|i| i.text.as_deref().is_some_and(|t| t.starts_with("stub reply to: ") && t.contains("hello over tls")));
        if reply {
            break;
        }
        std::thread::sleep(Duration::from_millis(200));
    }
    assert!(reply, "the chat holds no reply from the stub agent");
    eprintln!("stub agent replied over wss");
}
