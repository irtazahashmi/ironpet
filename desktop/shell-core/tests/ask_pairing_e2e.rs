//! S3: the desktop client asks a real `IronPetHost` (with `--auto-allow`) through its TLS front on this computer's LAN address and is
//! paired with full access. The saved pairing pins the certificate the ask saw, which is the front's. It needs the Swift host with the
//! desktop ask (`POST /v1/pair/ask` for `device_kind: "windows"`), so it is ignored in a plain `cargo test`. Set `IRONPET_HOST_EXE`
//! to `IronPetHost`. The pairing goes to a throwaway file and an in-memory token store: no account, Keychain or `~/.ironpet` is used.

use std::io::{BufRead, BufReader};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{channel, Receiver};
use std::time::{Duration, Instant};

use ironpet_front::{lan_address, Front, FrontConfig, Identity};
use ironpet_shell_core::ask_pairing::ask_and_save;
use ironpet_shell_core::client::Client;
use ironpet_shell_core::discovery::FoundServer;
use ironpet_shell_core::pairing::{reconnect, PairingStore, Reconnect};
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
#[ignore = "needs IronPetHost with the desktop ask, see the file comment"]
fn an_allowed_ask_pairs_with_full_access_and_pins_the_front_certificate() {
    let work = tempfile::tempdir().unwrap();
    let data = work.path().join("data");
    let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    let exe = PathBuf::from(std::env::var_os("IRONPET_HOST_EXE").expect("IRONPET_HOST_EXE is not set"));
    let mut child = Command::new(exe)
        .args(["--port", &port.to_string(), "--auto-allow", "--name", "Test host"])
        .env("IRONPET_ROOT", &data)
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

    let identity = Identity::load(&data.join("tls")).unwrap();
    let fingerprint = identity.fingerprint();
    let lan = lan_address().expect("this computer has a LAN address");
    let front = Front::start(FrontConfig { listen: (lan, 0).into(), upstream: ([127, 0, 0, 1], port + 1).into(), identity }).unwrap();
    let server = FoundServer {
        key: "Studio._ironpet._tcp.local.".into(),
        name: "Studio".into(),
        node_id: None,
        base_url: format!("https://{lan}:{}", front.local_addr().port()),
    };

    let store = PairingStore::with_store(work.path().join("config/desktop-pairing.json"), Box::new(MemoryStore::new()));
    let mut digits = Vec::new();
    let pairing = ask_and_save(&server, "Test PC", &store, &mut |d| digits.push(d), Duration::from_millis(200), &|| false).expect("the ask is allowed");
    assert_eq!(digits.len(), 1, "the digits are shown once");
    assert_eq!(pairing.fingerprint.as_deref(), Some(fingerprint.as_str()), "the pairing pins the certificate seen when asking");

    // The file holds the same pin, and the next start reconnects through it.
    let Reconnect::Connected(saved) = reconnect(&store) else { panic!("the saved pairing does not reconnect") };
    assert_eq!(saved.fingerprint.as_deref(), Some(fingerprint.as_str()));
    let me = Client::for_pairing(&saved).device_me().expect("GET /v1/devices/me");
    assert!(me.full_control, "the server counts a desktop app that asked and was allowed as having full control");
    drop(front);
}
