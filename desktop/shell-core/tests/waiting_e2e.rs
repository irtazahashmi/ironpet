//! A phone's pairing request against a real `IronPetHost`: the desktop client on the host's own computer reads it as a waiting
//! bubble with Allow and Deny, Allow pairs the phone once, and the list is empty after it. It needs the Swift product, so it is ignored
//! in a plain `cargo test`. Set `IRONPET_HOST_EXE` to `IronPetHost`. The host runs on a free port with a temporary data folder.
//!
//! The first run uses `--auto-allow` to pair the desktop client. The second run, on the same folder and port, has no auto-allow, so
//! the phone's request waits for an Allow.

use std::io::{BufRead, BufReader};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{channel, Receiver};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use ironpet_shell_core::client::Client;
use ironpet_shell_core::pairing::{pair, PairingLink, PairingStore};
use ironpet_shell_core::secret::MemoryStore;
use ironpet_shell_core::waiting::{self, Kind};

struct Host {
    child: Child,
    lines: Mutex<Receiver<String>>,
}

impl Drop for Host {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn start(data: &std::path::Path, port: u16, auto_allow: bool) -> Host {
    let exe = PathBuf::from(std::env::var_os("IRONPET_HOST_EXE").expect("IRONPET_HOST_EXE is not set"));
    let mut args = vec!["--port".to_string(), port.to_string(), "--name".into(), "Test host".into()];
    if auto_allow {
        args.push("--auto-allow".into());
    }
    let mut child = Command::new(exe)
        .args(&args)
        .env("IRONPET_ROOT", data)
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
    Host { child, lines: Mutex::new(lines) }
}

fn wait_for_line(host: &Host, prefix: &str) -> String {
    let deadline = Instant::now() + Duration::from_secs(60);
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        match host.lines.lock().unwrap().recv_timeout(left) {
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
#[ignore = "needs IronPetHost, see the file comment"]
fn a_phones_pairing_request_is_answered_from_the_waiting_list() {
    let work = tempfile::tempdir().unwrap();
    let data = work.path().join("data");
    let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();

    // First run: pair this app on the host's own computer.
    let first = start(&data, port, true);
    wait_for_line(&first, "ironpet host listening");
    let link = PairingLink::parse(&wait_for_line(&first, "pairing loopback ")).expect("the loopback link parses");
    let store = PairingStore::with_store(work.path().join("config/desktop-pairing.json"), Box::new(MemoryStore::new()));
    let me = pair(&link, "Test PC", &store, Duration::from_millis(200), || {}).expect("this app pairs");
    drop(first);

    // Second run, same folder and port, no auto-allow.
    let second = start(&data, port, false);
    wait_for_line(&second, "ironpet host listening");
    let phone_link = PairingLink::parse(&wait_for_line(&second, "pairing loopback ")).expect("a new link parses");
    let client = Client::for_pairing(&me);
    assert!(waiting::read(&client).unwrap().is_empty(), "nothing waits before the phone asks");

    // The phone asks. `pair` blocks until someone allows it, so it runs on its own thread.
    let phone_store = PairingStore::with_store(work.path().join("config/phone-pairing.json"), Box::new(MemoryStore::new()));
    let phone = std::thread::spawn(move || pair(&phone_link, "Ann's phone", &phone_store, Duration::from_millis(200), || {}));

    let started = Instant::now();
    let banner = loop {
        if let Some(banner) = waiting::read(&client).unwrap().banner() {
            break banner;
        }
        assert!(started.elapsed() < Duration::from_secs(20), "the pairing request never showed in the waiting list: bubbles {:?}, phone finished {}", client.bubbles(), phone.is_finished());
        std::thread::sleep(Duration::from_millis(100));
    };
    assert_eq!(banner.item.kind, Kind::Bubble);
    assert!(banner.item.title.contains("Ann's phone"), "{}", banner.item.title);
    let labels: Vec<_> = banner.item.buttons.iter().map(|b| b.label.as_str()).collect();
    assert_eq!(labels, ["Allow", "Deny"]);

    let (sent, after) = waiting::press_and_read(&client, &banner.item.buttons[0].press);
    sent.expect("Allow is accepted");
    assert!(after.unwrap().is_empty(), "the banner goes after Allow");
    let paired = phone.join().unwrap().expect("the phone is paired once");
    assert!(!paired.token.is_empty());
}
