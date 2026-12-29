//! The app's start-up of its server, against a real `IronPetHost` and against a fake server process. Every test is ignored in a plain
//! `cargo test`. Run them with `--test-threads=1 --ignored`: they share this process's environment.
//!
//! - `IRONPET_HOST_EXE` and `IRONPET_STUB_EXE`: `IronPetHost` and `IronPetStubAgent` (S1, S4).
//! - `IRONPET_FRONT_EXE`: `ironpet-front` (S5).
//! - The fake server is this test binary run again (see `fake_server_process`). It stands in for the routes `GET /v1/server` and
//!   `POST /v1/server/quit` and the exit status 3 of the lock, which the real host gets in another branch.
//!
//! - S1: no pairing, the server runs detached, the app pairs on loopback, a chat with the stub agent works, and the server still
//!   answers after the app's handles are gone.
//! - S2: a server of the same version is used, one of another version is replaced.
//! - S3: a held `instance.lock` gives the "Close the old app first" screen and starts nothing, and Try again starts it once free.
//! - S4: a killed server runs again within 10 s and the same pairing works.
//! - S5: "Quit and stop the server" leaves no server, front or agent process of the test.
//! - S6: a pairing with another computer starts no local server.
//!
//! The recovery of the start (issue 1298), with the fake server:
//! - Slow start: a server that needs 60 seconds ends paired (`fake-delay` in the data folder).
//! - Interrupted first start: the result is dropped before pairing, the next start with no pairing file finds that server by
//!   `server.pid`, launches nothing and returns its link.
//! - Slow stop: a server that closed its port and keeps the lock for 20 seconds is waited for, then a new one starts and the same
//!   pairing answers (`POST /v1/test/vanish` on the fake).
//! - The lock held by the test process, which writes no pid, still gives "Close the old app first" (S3 above).
#![cfg(unix)]

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use ironpet_shell_core::bundled_server::{self as bs, FrontFile, Plain, Screen, Started, Supervisor, SystemIo, Tick};
use ironpet_shell_core::client::Client;
use ironpet_shell_core::local_server::{local, Boot};
use ironpet_shell_core::pairing::{request_pairing, Pairing, PairingLink};

fn env_path(name: &str) -> PathBuf {
    PathBuf::from(std::env::var_os(name).unwrap_or_else(|| panic!("{name} is not set")))
}

fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port()
}

fn wait_until(what: &str, seconds: u64, mut done: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(seconds);
    while Instant::now() < deadline {
        if done() {
            return;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    panic!("timed out waiting for {what}");
}

/// The pids of every process whose command line contains `needle`, this test's own excluded.
fn pgrep(needle: &str) -> Vec<u32> {
    let out = std::process::Command::new("pgrep").args(["-f", "--", needle]).output().unwrap();
    String::from_utf8_lossy(&out.stdout).lines().filter_map(|l| l.trim().parse().ok()).filter(|p| *p != std::process::id()).collect()
}

fn kill_all(needle: &str, signal: &str) {
    for pid in pgrep(needle) {
        let _ = std::process::Command::new("kill").args([signal, &pid.to_string()]).status();
    }
}

/// A test folder that stops every process started under it, even when the test fails.
struct Rig {
    dir: tempfile::TempDir,
}

impl Rig {
    fn new() -> Self {
        let dir = tempfile::tempdir().unwrap();
        std::fs::create_dir_all(dir.path().join("data")).unwrap();
        std::fs::create_dir_all(dir.path().join("config")).unwrap();
        // Every process of the test carries this folder in its command line or environment-free arguments.
        std::env::set_var("IRONPET_ROOT", dir.path().join("data"));
        std::env::set_var("IRONPET_DESKTOP_CONFIG", dir.path().join("config"));
        Self { dir }
    }

    fn data(&self) -> PathBuf {
        self.dir.path().join("data")
    }

    fn plain(&self, exe: &Path, port: u16, pairing_file_exists: bool) -> Plain {
        self.plain_as(exe, port, pairing_file_exists, bs::APP_VERSION)
    }

    /// The app as the release `version` (build 1, which the fake server reports too).
    fn plain_as(&self, exe: &Path, port: u16, pairing_file_exists: bool, version: &str) -> Plain {
        Plain {
            server_exe: exe.to_path_buf(),
            port,
            pairing_file_exists,
            log_dir: self.data(),
            data_folder: self.data(),
            config_dir: self.dir.path().join("config"),
            attempts: bs::START_ATTEMPTS,
            app_version: version.to_string(),
            app_build: Some("1".to_string()),
            bundled_schema: Some(5),
        }
    }
}

impl Drop for Rig {
    fn drop(&mut self) {
        let root = self.dir.path().display().to_string();
        kill_all(&root, "-9");
        // The fake agent is `sleep 3612` in its own group. Only these tests use that number.
        kill_all("sleep 3612", "-9");
    }
}

/// Pairs with the loopback link the way the app does and returns the pairing.
fn pair(link: &str) -> Pairing {
    let link = PairingLink::parse(link).expect("a pairing link");
    request_pairing(&link, "test app", Duration::from_millis(100), || {}).expect("the server allowed the pairing")
}

fn base_port(pairing: &Pairing) -> u16 {
    url::Url::parse(&pairing.base_url).unwrap().port().unwrap()
}

// MARK: S1, S4: the real host

fn real_host_rig() -> (Rig, PathBuf) {
    let rig = Rig::new();
    let bin = rig.dir.path().join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    std::fs::copy(env_path("IRONPET_STUB_EXE"), bin.join("cursor-agent")).unwrap();
    let mut path = vec![bin];
    path.extend(std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default()));
    let path = std::env::join_paths(path).unwrap();
    std::env::set_var("IRONPET_LOGIN_PATH", &path);
    std::env::set_var("PATH", &path);
    let exe = env_path("IRONPET_HOST_EXE");
    (rig, exe)
}

#[test]
#[ignore = "needs IronPetHost and IronPetStubAgent, see the file comment"]
fn s1_a_first_start_runs_the_server_detached_pairs_on_loopback_and_chats_with_the_stub_agent() {
    let (rig, exe) = real_host_rig();
    let port = free_port();
    let started = bs::start_server(&rig.plain(&exe, port, false), &SystemIo { token: None });
    let Started::Running { link: Some(link), started_here: true, .. } = started else { panic!("not running: {started:?}") };
    let pairing = pair(&link);
    assert_eq!(base_port(&pairing), port);
    assert!(pairing.is_same_computer());
    let client = Client::for_pairing(&pairing);
    client.check_token().expect("the token works");
    // The announcement of the phone front takes its name and node id from this answer.
    let info = version_of(port, &pairing.token);
    assert!(info.machine_name.as_deref().is_some_and(|n| !n.is_empty()), "GET /v1/server answers machineName: {info:?}");
    assert!(info.node_id.as_deref().is_some_and(|n| !n.is_empty()), "GET /v1/server answers nodeId: {info:?}");
    // A chat with the stub agent.
    client.send_message("hello", "6f1d2a40-5b0c-4a53-9c55-0d6a1f7e2b11", &[], None).expect("the message was sent");
    wait_until("the stub agent's reply", 60, || format!("{:?}", client.chat(None, None)).contains("stub reply"));
    // The app's side is gone. The server was started detached, so it still answers.
    drop(client);
    std::thread::sleep(Duration::from_millis(500));
    assert!(bs::port_is_open(port), "the server keeps running");
    Client::for_pairing(&pairing).check_token().expect("it still answers with the same token");
    let log = std::fs::read_to_string(rig.data().join("host.log")).unwrap();
    assert!(log.contains("ironpet host listening"), "host.log has the server's output");
}

#[test]
#[ignore = "needs IronPetHost and IronPetStubAgent, see the file comment"]
fn s4_a_killed_server_runs_again_within_ten_seconds_and_the_same_pairing_works() {
    let (rig, exe) = real_host_rig();
    let port = free_port();
    let Started::Running { link: Some(link), .. } = bs::start_server(&rig.plain(&exe, port, false), &SystemIo { token: None }) else { panic!("did not start") };
    let pairing = pair(&link);
    let root = rig.dir.path().display().to_string();
    // The host's command line has no folder, so it is found by its port argument.
    kill_all(&format!("--port {port}"), "-9");
    wait_until("the port to close", 10, || !bs::port_is_open(port));
    let killed = Instant::now();
    let mut supervisor = Supervisor::default();
    loop {
        match supervisor.observe(Instant::now(), bs::port_is_open(port)) {
            Tick::Restart => {
                let again = bs::start_server(&rig.plain(&exe, port, true), &SystemIo { token: Some(pairing.token.clone()) });
                assert!(matches!(again, Started::Running { .. }), "{again:?}");
                break;
            }
            Tick::GiveUp => panic!("gave up"),
            Tick::Idle => std::thread::sleep(Duration::from_millis(200)),
        }
        assert!(killed.elapsed() < Duration::from_secs(10), "no restart within 10 s");
    }
    assert!(killed.elapsed() < Duration::from_secs(10), "the server runs again within 10 s");
    Client::for_pairing(&pairing).check_token().expect("no new pairing is needed");
    let _ = root;
    // The restarted host has no folder in its command line, so it is stopped by its port.
    kill_all(&format!("--port {port}"), "-9");
}

// MARK: The fake server

/// The server the other tests start: this test binary again, through a script. It speaks the few routes the app uses.
#[test]
#[ignore = "this is the fake server process, started by the other tests"]
fn fake_server_process() {
    let Ok(args) = std::env::var("FAKE_ARGS") else { return };
    let words: Vec<&str> = args.split_whitespace().collect();
    let port: u16 = words.iter().position(|w| *w == "--port").and_then(|i| words.get(i + 1)).and_then(|p| p.parse().ok()).unwrap();
    let auto_allow = words.contains(&"--auto-allow");
    let root = PathBuf::from(std::env::var("IRONPET_ROOT").unwrap());
    // The lock the Swift app takes: a held flock gives status 3 before anything opens.
    let lock = std::fs::OpenOptions::new().create(true).truncate(false).write(true).open(root.join("instance.lock")).unwrap();
    {
        use std::os::unix::io::AsRawFd;
        // SAFETY: flock on a file this process owns.
        if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
            eprintln!("ironpet host: another ironpet holds {} (pid 1)", root.display());
            std::process::exit(3);
        }
    }
    // The real host writes its pid into the lock file, which is how the app tells its own server from the Swift app.
    lock.set_len(0).unwrap();
    (&lock).write_all(format!("{}\n", std::process::id()).as_bytes()).unwrap();
    // A slow start: the lock is held, nothing listens yet.
    if let Some(seconds) = std::fs::read_to_string(root.join("fake-delay")).ok().and_then(|t| t.trim().parse::<u64>().ok()) {
        std::thread::sleep(Duration::from_secs(seconds));
    }
    let version = std::fs::read_to_string(root.join("fake-version")).unwrap_or_else(|_| "dev".to_string());
    let listener = TcpListener::bind(("127.0.0.1", port)).unwrap();
    // An agent in its own process group, with the test folder in its command line.
    let agent = {
        use std::os::unix::process::CommandExt;
        std::process::Command::new("sh").args(["-c", "sleep 3612", &format!("agent-{}", root.display())]).process_group(0).spawn().unwrap()
    };
    println!("ironpet host listening port={port} secure=none kind=fake front=none");
    println!("tls folder {}", root.join("tls").display());
    if auto_allow {
        println!("pairing loopback ironpet://pair?u=http%3A%2F%2F127.0.0.1%3A{port}&c=fake-code");
    }
    let _ = std::io::stdout().flush();
    let mut vanish_for = None;
    while let Ok((stream, _)) = listener.accept() {
        let mut reader = BufReader::new(stream.try_clone().unwrap());
        let mut first = String::new();
        if reader.read_line(&mut first).is_err() {
            continue;
        }
        let mut length = 0usize;
        let mut authorized = false;
        loop {
            let mut line = String::new();
            if reader.read_line(&mut line).unwrap_or(0) == 0 || line.trim().is_empty() {
                break;
            }
            if let Some(v) = line.to_ascii_lowercase().strip_prefix("content-length:") {
                length = v.trim().parse().unwrap_or(0);
            }
            authorized |= line.to_ascii_lowercase().starts_with("authorization:");
        }
        let mut body = vec![0u8; length];
        let _ = reader.read_exact(&mut body);
        let mut parts = first.split_whitespace();
        let (method, path) = (parts.next().unwrap_or(""), parts.next().unwrap_or(""));
        let (status, text) = match (method, path) {
            ("POST", "/v1/pair") => ("202 Accepted", r#"{"pairing_id":"p1","secret":"s3cr3t-value","expires_in":60}"#.to_string()),
            ("GET", "/v1/pair/p1") => ("200 OK", r#"{"status":"allowed","token":"fake-token-123456","device_id":"dev1","name":"Fake"}"#.to_string()),
            ("GET", "/v1/devices/me") => ("200 OK", r#"{"name":"test app","same_machine":true}"#.to_string()),
            // Like the real host, `GET /v1/server` needs the token.
            ("GET", "/v1/server") if !authorized => ("401 Unauthorized", "{}".to_string()),
            ("POST", "/v1/test/vanish") => {
                vanish_for = String::from_utf8_lossy(&body).trim().parse::<u64>().ok();
                ("202 Accepted", "{}".to_string())
            }
            ("GET", "/v1/server") => ("200 OK", format!(r#"{{"version":"{}","build":"1","schema":5,"pid":{},"phone":{{"enabled":false}}}}"#, version.trim(), std::process::id())),
            ("POST", "/v1/server/quit") => ("202 Accepted", "{}".to_string()),
            _ => ("404 Not Found", "{}".to_string()),
        };
        let mut stream = stream;
        let _ = write!(stream, "HTTP/1.1 {status}\r\nContent-Length: {}\r\nContent-Type: application/json\r\nConnection: close\r\n\r\n{text}", text.len());
        let _ = stream.flush();
        if path == "/v1/server/quit" {
            // The server stops every agent process group, then exits 0.
            // SAFETY: a signal to the group this process started.
            unsafe { libc::killpg(agent.id() as i32, libc::SIGTERM) };
            std::process::exit(0);
        }
        if vanish_for.is_some() {
            break;
        }
    }
    // A server that stopped answering and still holds its data: the port closes, the lock stays for a while, then it exits.
    drop(listener);
    std::thread::sleep(Duration::from_secs(vanish_for.unwrap_or(0)));
    std::process::exit(0);
}

/// A script that starts the fake server with the arguments the app gives it.
fn fake_exe(rig: &Rig) -> PathBuf {
    let script = rig.dir.path().join("IronPetHost");
    let me = std::env::current_exe().unwrap();
    std::fs::write(&script, format!("#!/bin/sh\nFAKE_ARGS=\"$*\" exec \"{}\" --ignored --exact fake_server_process IronPetHost-fake --nocapture\n", me.display())).unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
    script
}

fn version_of(port: u16, token: &str) -> bs::ServerInfo {
    match bs::server_info(port, Some(token)) {
        bs::Existing::Server(info) => info,
        other => panic!("no server answered: {other:?}"),
    }
}

#[test]
#[ignore = "starts the fake server, see the file comment"]
fn s2_a_server_of_the_same_version_is_used_and_one_of_another_version_is_replaced() {
    let rig = Rig::new();
    let exe = fake_exe(&rig);
    let port = free_port();
    // The server has the app's release version, from a version file.
    std::fs::write(rig.data().join("fake-version"), "0.1.16").unwrap();
    let first = bs::start_server(&rig.plain_as(&exe, port, false, "0.1.16"), &SystemIo { token: None });
    let Started::Running { link: Some(link), .. } = first else { panic!("{first:?}") };
    let pairing = pair(&link);
    let io = SystemIo { token: Some(pairing.token.clone()) };
    let pid = version_of(port, &pairing.token).pid.unwrap();
    // The stub agent is `sleep 3612`, a number only these tests use.
    let agent_of = |_: &str| pgrep("sleep 3612");
    let agents = agent_of("");
    assert!(!agents.is_empty(), "the stub agent turn runs");
    // S1: the app closes and starts again with the same version. No second server, and the turn goes on.
    let again = bs::start_server(&rig.plain_as(&exe, port, true, "0.1.16"), &io);
    assert!(matches!(again, Started::Running { started_here: false, .. }), "{again:?}");
    assert_eq!(version_of(port, &pairing.token).pid, Some(pid), "the same process still answers");
    assert_eq!(agent_of(""), agents, "the agent turn still runs");
    // A local build ("dev") does not replace it either.
    let dev = bs::start_server(&rig.plain_as(&exe, port, true, "dev"), &io);
    assert!(matches!(dev, Started::Running { started_here: false, .. }), "{dev:?}");
    assert_eq!(version_of(port, &pairing.token).pid, Some(pid));
    // S2: a newer app. The app asks the server of 0.1.16 to quit and starts its own.
    let replaced = bs::start_server(&rig.plain_as(&exe, port, true, "0.1.17"), &io);
    assert!(matches!(replaced, Started::Running { started_here: true, .. }), "{replaced:?}");
    assert_ne!(version_of(port, &pairing.token).pid, Some(pid), "a new process answers");
}

#[test]
#[ignore = "starts the fake server, see the file comment"]
fn s3_a_held_lock_shows_close_the_old_app_and_try_again_starts_the_server_once_it_is_free() {
    use std::os::unix::io::AsRawFd;
    let rig = Rig::new();
    let exe = fake_exe(&rig);
    let port = free_port();
    let held = std::fs::OpenOptions::new().create(true).truncate(false).write(true).open(rig.data().join("instance.lock")).unwrap();
    // SAFETY: flock on a file this test owns.
    assert_eq!(unsafe { libc::flock(held.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) }, 0);
    let refused = bs::start_server(&rig.plain(&exe, port, false), &SystemIo { token: None });
    assert_eq!(refused, Started::Screen(Screen::CloseOldApp));
    assert!(!bs::port_is_open(port), "nothing started");
    drop(held);
    let again = bs::start_server(&rig.plain(&exe, port, false), &SystemIo { token: None });
    assert!(matches!(again, Started::Running { link: Some(_), .. }), "{again:?}");
}

#[test]
#[ignore = "needs ironpet-front and starts the fake server, see the file comment"]
fn s5_quit_and_stop_leaves_no_server_front_or_agent_process() {
    let rig = Rig::new();
    let exe = fake_exe(&rig);
    let port = free_port();
    let Started::Running { link: Some(link), .. } = bs::start_server(&rig.plain(&exe, port, false), &SystemIo { token: None }) else { panic!("did not start") };
    let pairing = pair(&link);
    // The front, with the throwaway certificate of the front's own tests.
    let tls = rig.data().join("tls");
    std::fs::create_dir_all(&tls).unwrap();
    let fixtures = Path::new(env!("CARGO_MANIFEST_DIR")).join("../front/tests/fixtures");
    for name in ["cert.der", "key.pem"] {
        std::fs::copy(fixtures.join(name), tls.join(name)).unwrap();
    }
    let listen = ([127, 0, 0, 1], free_port()).into();
    let plan = bs::FrontPlan { tls_folder: tls, listen, upstream: port + 1, name: None, node_id: None };
    let front = FrontFile::new(&rig.dir.path().join("config"));
    front.ensure(&env_path("IRONPET_FRONT_EXE"), &plan, &rig.dir.path().join("config").join("front.log")).unwrap();
    wait_until("the front to listen", 10, || TcpStream::connect(listen).is_ok());
    let root = rig.dir.path().display().to_string();
    assert!(!pgrep(&root).is_empty(), "the test's processes run");
    bs::quit_and_stop(Some(&pairing), port, &front);
    wait_until("every process of the test to end", 10, || pgrep(&root).is_empty());
    assert!(!bs::port_is_open(port));
}

#[test]
#[ignore = "starts the fake server, see the file comment"]
fn s6_a_pairing_with_another_computer_starts_no_local_server() {
    let rig = Rig::new();
    let exe = fake_exe(&rig);
    std::env::set_var("IRONPET_SERVER_EXE", &exe);
    std::env::set_var("IRONPET_PORT", free_port().to_string());
    std::fs::write(
        rig.dir.path().join("config").join("desktop-pairing.json"),
        r#"{"base_url":"https://192.0.2.10:47380","token":"x","device_id":"d","node_id":null,"host_name":"Other","fingerprint":null}"#,
    )
    .unwrap();
    assert_eq!(local().boot(true), Boot::NotLocal);
    assert!(!rig.data().join("host.log").exists(), "no server was launched");
    assert!(pgrep(&format!("agent-{}", rig.data().display())).is_empty());
}

// MARK: Recovery of the start

#[test]
#[ignore = "starts the fake server and takes about a minute, see the file comment"]
fn a_first_start_that_needs_60_seconds_ends_paired() {
    let rig = Rig::new();
    let exe = fake_exe(&rig);
    let port = free_port();
    std::fs::write(rig.data().join("fake-delay"), "60").unwrap();
    let began = Instant::now();
    let started = bs::start_server(&rig.plain(&exe, port, false), &SystemIo { token: None });
    let Started::Running { link: Some(link), started_here: true, .. } = started else { panic!("not running: {started:?}") };
    assert!(began.elapsed() >= Duration::from_secs(60), "the server was slow");
    let pairing = pair(&link);
    Client::for_pairing(&pairing).check_token().expect("the token works");
}

#[test]
#[ignore = "starts the fake server, see the file comment"]
fn an_interrupted_first_start_is_picked_up_by_the_next_start_with_no_second_server() {
    let rig = Rig::new();
    let exe = fake_exe(&rig);
    let port = free_port();
    let first = bs::start_server(&rig.plain(&exe, port, false), &SystemIo { token: None });
    let Started::Running { link: Some(first_link), started_here: true, .. } = first else { panic!("{first:?}") };
    // The app was closed before it paired. The server runs on, with no token in the app's hands.
    let file = bs::ServerFile::parse(&std::fs::read_to_string(rig.dir.path().join("config").join(bs::SERVER_FILE)).unwrap()).expect("server.pid");
    let again = bs::start_server(&rig.plain(&exe, port, false), &SystemIo { token: None });
    let Started::Running { link: Some(link), started_here: false, .. } = again else { panic!("{again:?}") };
    assert_eq!(link, first_link, "the link comes from the log of the first start");
    let after = bs::ServerFile::parse(&std::fs::read_to_string(rig.dir.path().join("config").join(bs::SERVER_FILE)).unwrap()).unwrap();
    assert_eq!(after.pid, file.pid, "no second server was launched");
    let pairing = pair(&link);
    Client::for_pairing(&pairing).check_token().expect("the pairing works");
}

#[test]
#[ignore = "starts the fake server and takes about 20 seconds, see the file comment"]
fn a_server_that_stopped_answering_and_holds_the_data_for_20_seconds_is_replaced_with_no_click() {
    let rig = Rig::new();
    let exe = fake_exe(&rig);
    let port = free_port();
    let Started::Running { link: Some(link), .. } = bs::start_server(&rig.plain(&exe, port, false), &SystemIo { token: None }) else { panic!("did not start") };
    let pairing = pair(&link);
    let old_pid = version_of(port, &pairing.token).pid.unwrap();
    // The server closes its port and keeps the lock for 20 seconds.
    let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
    write!(stream, "POST /v1/test/vanish HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n\r\n20").unwrap();
    let mut reply = String::new();
    let _ = stream.read_to_string(&mut reply);
    wait_until("the port to close", 10, || !bs::port_is_open(port));
    let closed = Instant::now();
    let again = bs::start_server(&rig.plain(&exe, port, true), &SystemIo { token: Some(pairing.token.clone()) });
    assert!(matches!(again, Started::Running { started_here: true, .. }), "{again:?}");
    assert!(closed.elapsed() >= Duration::from_secs(15), "it waited for the old server: {:?}", closed.elapsed());
    assert_ne!(version_of(port, &pairing.token).pid, Some(old_pid), "a new process answers");
    Client::for_pairing(&pairing).check_token().expect("the same pairing answers GET /v1/devices/me");
}
