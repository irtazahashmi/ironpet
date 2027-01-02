//! Runs the built `ironpet-hook` against a local TCP listener. One test per acceptance scenario of the hook: S4 (the request),
//! S5 (a server that is not there) and S7 (an ACP chat).

use std::io::{Read, Write};
use std::net::TcpListener;
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::time::{Duration, Instant};

struct Run {
    code: i32,
    stdout: String,
    stderr: String,
    elapsed: Duration,
}

fn hook(root: &Path, args: &[&str], stdin: &str, env: &[(&str, &str)]) -> Run {
    let mut command = Command::new(env!("CARGO_BIN_EXE_ironpet-hook"));
    command.args(args).env("IRONPET_ROOT", root);
    for name in ["CURSOR_VERSION", "IRONPET_ACP_RUN", "CURSOR_PROJECT_DIR", "TERM_PROGRAM", "ITERM_SESSION_ID", "CMUX_WORKSPACE_ID",
                 "CMUX_SURFACE_ID", "T3CODE_THREAD_ID", "HC_TERMINAL_ID", "ORCA_TERMINAL_HANDLE"] {
        command.env_remove(name);
    }
    for (name, value) in env {
        command.env(name, value);
    }
    let started = Instant::now();
    let mut child = command.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().unwrap();
    child.stdin.take().unwrap().write_all(stdin.as_bytes()).unwrap();
    let output = child.wait_with_output().unwrap();
    Run {
        code: output.status.code().unwrap_or(-1),
        stdout: String::from_utf8_lossy(&output.stdout).into_owned(),
        stderr: String::from_utf8_lossy(&output.stderr).into_owned(),
        elapsed: started.elapsed(),
    }
}

/// Answers one request with `204` and hands the raw request to the test.
fn listener() -> (u16, mpsc::Receiver<String>) {
    let server = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = server.local_addr().unwrap().port();
    let (send, receive) = mpsc::channel();
    std::thread::spawn(move || {
        let Ok((mut stream, _)) = server.accept() else { return };
        stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let mut raw = Vec::new();
        let mut chunk = [0u8; 1024];
        loop {
            let Ok(count) = stream.read(&mut chunk) else { break };
            if count == 0 {
                break;
            }
            raw.extend_from_slice(&chunk[..count]);
            let text = String::from_utf8_lossy(&raw);
            if let Some((head, body)) = text.split_once("\r\n\r\n") {
                let length = head.lines().find_map(|line| line.strip_prefix("Content-Length: ")).and_then(|v| v.trim().parse::<usize>().ok()).unwrap_or(0);
                if body.len() >= length {
                    break;
                }
            }
        }
        let _ = stream.write_all(b"HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n");
        let _ = send.send(String::from_utf8_lossy(&raw).into_owned());
    });
    (port, receive)
}

fn folder(port: Option<u16>) -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    if let Some(port) = port {
        std::fs::write(dir.path().join("port"), format!("{port}\n")).unwrap();
    }
    std::fs::write(dir.path().join("token"), "secret-token\n").unwrap();
    dir
}

fn header<'a>(request: &'a str, name: &str) -> Option<&'a str> {
    request.split("\r\n\r\n").next()?.lines().find_map(|line| line.strip_prefix(&format!("{name}: ")))
}

// S4: method, path, every header and the body.
#[test]
fn the_event_is_posted_with_every_header_and_the_body() {
    let (port, received) = listener();
    let dir = folder(Some(port));
    let project = dir.path().join("project");
    let body = "{\"session_id\":\"abc\",\"text\":\"äöü ┌─┐\"}";
    let run = hook(dir.path(), &["claude", "PreToolUse"], body, &[
        ("CURSOR_PROJECT_DIR", project.to_str().unwrap()), ("TERM_PROGRAM", "WindowsTerminal"), ("ITERM_SESSION_ID", "w0t0p0:ABC"),
        ("CMUX_WORKSPACE_ID", "ws-1"), ("CMUX_SURFACE_ID", "sf-2"), ("T3CODE_THREAD_ID", "t3-3"), ("HC_TERMINAL_ID", "hc-4"),
        ("ORCA_TERMINAL_HANDLE", "orca-5"),
    ]);
    assert_eq!(run.code, 0);
    assert_eq!(run.stdout, "", "Claude Code gets no output");
    assert_eq!(run.stderr, "");
    let request = received.recv_timeout(Duration::from_secs(2)).expect("the listener got a request");
    assert!(request.starts_with("POST /event HTTP/1.1\r\n"), "{request}");
    assert_eq!(header(&request, "Host"), Some(format!("127.0.0.1:{port}").as_str()));
    assert_eq!(header(&request, "Content-Type"), Some("application/json"));
    assert_eq!(header(&request, "Content-Length"), Some(body.len().to_string().as_str()));
    assert_eq!(header(&request, "X-Ironpet-Token"), Some("secret-token"));
    assert_eq!(header(&request, "X-Ironpet-Source"), Some("claude"));
    assert_eq!(header(&request, "X-Ironpet-Event"), Some("PreToolUse"));
    assert_eq!(header(&request, "X-Ironpet-Cwd"), Some(project.to_str().unwrap()));
    assert_eq!(header(&request, "X-Ironpet-Term-Program"), Some("WindowsTerminal"));
    assert_eq!(header(&request, "X-Ironpet-Iterm-Session"), Some("w0t0p0:ABC"));
    assert_eq!(header(&request, "X-Ironpet-Cmux-Workspace"), Some("ws-1"));
    assert_eq!(header(&request, "X-Ironpet-Cmux-Surface"), Some("sf-2"));
    assert_eq!(header(&request, "X-Ironpet-T3-Thread"), Some("t3-3"));
    assert_eq!(header(&request, "X-Ironpet-Herdr-Terminal"), Some("hc-4"));
    assert_eq!(header(&request, "X-Ironpet-Orca-Terminal"), Some("orca-5"));
    // The parent of the hook is this test process.
    assert_eq!(header(&request, "X-Ironpet-Pid"), Some(std::process::id().to_string().as_str()));
    assert_eq!(request.split("\r\n\r\n").nth(1), Some(body));
}

#[test]
fn the_working_folder_is_the_default_cwd_and_empty_headers_are_left_out() {
    let (port, received) = listener();
    let dir = folder(Some(port));
    let run = hook(dir.path(), &["codex", "Stop"], "{}", &[]);
    assert_eq!((run.code, run.stdout.as_str()), (0, "{}\n"));
    let request = received.recv_timeout(Duration::from_secs(2)).unwrap();
    let here = std::env::current_dir().unwrap();
    assert_eq!(header(&request, "X-Ironpet-Cwd"), Some(here.to_str().unwrap()));
    assert_eq!(header(&request, "X-Ironpet-Term-Program"), None);
    assert_eq!(header(&request, "X-Ironpet-Source"), Some("codex"));
}

#[test]
fn a_header_value_with_a_line_break_is_dropped() {
    let (port, received) = listener();
    let dir = folder(Some(port));
    let run = hook(dir.path(), &["claude", "Stop"], "{}", &[("TERM_PROGRAM", "a\nX-Injected: 1")]);
    assert_eq!(run.code, 0);
    let request = received.recv_timeout(Duration::from_secs(2)).unwrap();
    assert_eq!(header(&request, "X-Ironpet-Term-Program"), None);
    assert_eq!(header(&request, "X-Injected"), None);
}

#[test]
fn claude_inside_cursor_reports_nothing_and_prints_nothing() {
    let (port, received) = listener();
    let dir = folder(Some(port));
    let run = hook(dir.path(), &["claude", "Stop"], "{}", &[("CURSOR_VERSION", "1.2.3")]);
    assert_eq!((run.code, run.stdout.as_str()), (0, ""));
    assert!(received.recv_timeout(Duration::from_millis(300)).is_err(), "the listener got no request");
    // Cursor's own hook still reports.
    let (port, received) = listener();
    let dir = folder(Some(port));
    let run = hook(dir.path(), &["cursor", "stop"], "{}", &[("CURSOR_VERSION", "1.2.3")]);
    assert_eq!((run.code, run.stdout.as_str()), (0, "{}\n"));
    assert!(received.recv_timeout(Duration::from_secs(2)).is_ok());
}

// The time to start the program is part of what S5 measures. Windows takes longer to refuse a connection than Unix, so its limit is the
// 0.3 s connect limit plus the start of the process.
fn fast_enough(run: &Run) {
    let limit = if cfg!(windows) { Duration::from_millis(500) } else { Duration::from_millis(300) };
    assert!(run.elapsed < limit, "the hook took {:?}", run.elapsed);
}

// S5: no port file, and a port nobody listens on.
#[test]
fn without_a_port_file_the_hook_ends_at_once_with_the_reply() {
    let dir = folder(None);
    for (source, event, expected) in [("claude", "Stop", ""), ("cursor", "beforeSubmitPrompt", "{\"continue\":true}\n"), ("cursor", "stop", "{}\n"),
                                      ("codex", "Stop", "{}\n"), ("gemini", "AfterAgent", "{}\n")] {
        let run = hook(dir.path(), &[source, event], "{}", &[]);
        assert_eq!(run.code, 0);
        assert_eq!(run.stdout, expected, "{source} {event}");
        assert_eq!(run.stderr, "");
        fast_enough(&run);
    }
}

#[test]
fn with_a_dead_port_the_hook_ends_within_the_connect_limit_with_the_reply() {
    // A port that was free a moment ago and has no listener now.
    let port = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    let dir = folder(Some(port));
    for (source, event, expected) in [("claude", "Stop", ""), ("cursor", "beforeSubmitPrompt", "{\"continue\":true}\n"), ("copilot", "agentStop", "{}\n")] {
        let run = hook(dir.path(), &[source, event], "{}", &[]);
        assert_eq!(run.code, 0);
        assert_eq!(run.stdout, expected, "{source} {event}");
        assert_eq!(run.stderr, "");
        fast_enough(&run);
    }
}

#[test]
fn a_port_file_that_is_not_a_number_is_ignored() {
    let dir = folder(None);
    std::fs::write(dir.path().join("port"), "not a port").unwrap();
    let run = hook(dir.path(), &["pi", "tool"], "{}", &[]);
    assert_eq!((run.code, run.stdout.as_str()), (0, "{}\n"));
}

#[test]
fn a_server_that_never_answers_does_not_hold_the_agent_for_more_than_a_second() {
    let server = TcpListener::bind("127.0.0.1:0").unwrap();
    let dir = folder(Some(server.local_addr().unwrap().port()));
    let run = hook(dir.path(), &["codex", "Stop"], "{}", &[]);
    assert_eq!((run.code, run.stdout.as_str()), (0, "{}\n"));
    // The hook stops at 1 s. The rest is the time to start the process, which real-time scanning on Windows can stretch.
    let limit = if cfg!(windows) { 3000 } else { 1500 };
    assert!(run.elapsed < Duration::from_millis(limit), "the hook took {:?}", run.elapsed);
}

// S7: an ACP chat that ironpet runs itself.
#[test]
fn an_acp_run_reports_nothing_and_prints_the_reply() {
    let (port, received) = listener();
    let dir = folder(Some(port));
    let run = hook(dir.path(), &["cursor", "beforeSubmitPrompt"], "{}", &[("IRONPET_ACP_RUN", "1")]);
    assert_eq!((run.code, run.stdout.as_str()), (0, "{\"continue\":true}\n"));
    let run = hook(dir.path(), &["codex", "Stop"], "{}", &[("IRONPET_ACP_RUN", "1")]);
    assert_eq!((run.code, run.stdout.as_str()), (0, "{}\n"));
    let run = hook(dir.path(), &["claude", "Stop"], "{}", &[("IRONPET_ACP_RUN", "1")]);
    assert_eq!((run.code, run.stdout.as_str()), (0, ""));
    assert!(received.recv_timeout(Duration::from_millis(300)).is_err(), "the listener got no request");
}
