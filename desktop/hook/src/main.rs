//! `ironpet-hook <source> <event>`: the status hook of the coding agents, as a program that starts fast. It is the Windows form
//! of `HookScript.contents` (Sources/IronPetCore/Hooks/HookScript.swift), and the two do the same, line by line:
//!
//! - the event's JSON arrives on stdin and goes to `POST http://127.0.0.1:<port>/event` with the `X-Ironpet-*` headers;
//! - Cursor also runs the Claude Code hooks, so `claude` does nothing when `CURSOR_VERSION` is set;
//! - a chat that ironpet runs over ACP (`IRONPET_ACP_RUN`) reports nothing;
//! - every agent except Claude Code parses stdout, so the hook prints a JSON object even when it did nothing;
//! - it never blocks or fails the agent: 0.3 s to connect, 1 s in all, exit code 0 whatever happens, nothing on stderr.

use std::env;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::PathBuf;
use std::time::{Duration, Instant};

const CONNECT_LIMIT: Duration = Duration::from_millis(300);
const TOTAL_LIMIT: Duration = Duration::from_secs(1);

fn main() {
    // A panic must not fail the agent either.
    std::panic::set_hook(Box::new(|_| {}));
    let _ = std::panic::catch_unwind(run);
    std::process::exit(0);
}

fn run() {
    let mut args = env::args().skip(1);
    let source = args.next().unwrap_or_default();
    let event = args.next().unwrap_or_default();
    let started = Instant::now();

    let mut payload = Vec::new();
    let _ = std::io::stdin().lock().read_to_end(&mut payload);

    if source == "claude" && var("CURSOR_VERSION").is_some() {
        return;
    }
    if var("IRONPET_ACP_RUN").is_some() {
        reply(&source, &event);
        return;
    }
    if let Some(dir) = data_folder() {
        let (port, token) = (std::fs::read_to_string(dir.join("port")), std::fs::read_to_string(dir.join("token")));
        if let (Ok(port), Ok(token)) = (port, token) {
            let _ = post(port.trim(), token.trim(), &source, &event, &payload, started);
        }
    }
    reply(&source, &event);
}

/// The value of a variable when it is set and not empty, as bash's `${NAME:-}` sees it.
fn var(name: &str) -> Option<String> {
    env::var(name).ok().filter(|value| !value.is_empty())
}

/// `IRONPET_ROOT`, else `%LOCALAPPDATA%\IronPet` on Windows (`<home>\AppData\Local\IronPet` without it), else `~/.ironpet`.
/// The same rule as `DataFolder.resolve` in the Swift code.
fn data_folder() -> Option<PathBuf> {
    if let Some(root) = var("IRONPET_ROOT") {
        return Some(PathBuf::from(root));
    }
    if cfg!(windows) {
        if let Some(local) = var("LOCALAPPDATA") {
            return Some(PathBuf::from(local).join("IronPet"));
        }
        return var("USERPROFILE").map(|home| PathBuf::from(home).join("AppData").join("Local").join("IronPet"));
    }
    var("HOME").map(|home| PathBuf::from(home).join(".ironpet"))
}

fn reply(source: &str, event: &str) {
    let text = if source == "cursor" && event == "beforeSubmitPrompt" {
        "{\"continue\":true}\n"
    } else if source != "claude" {
        "{}\n"
    } else {
        return;
    };
    let mut out = std::io::stdout().lock();
    let _ = out.write_all(text.as_bytes());
    let _ = out.flush();
}

/// A header value with a line break could start a second header, so such a value is dropped. An empty value is left out, as curl
/// leaves out `-H "Name: "`.
fn header(name: &str, value: &str) -> Option<String> {
    if value.is_empty() || value.contains('\r') || value.contains('\n') {
        None
    } else {
        Some(format!("{name}: {value}\r\n"))
    }
}

fn post(port: &str, token: &str, source: &str, event: &str, payload: &[u8], started: Instant) -> std::io::Result<()> {
    let port: u16 = port.parse().map_err(|_| std::io::ErrorKind::InvalidInput)?;
    let address = SocketAddr::from(([127, 0, 0, 1], port));
    let mut stream = TcpStream::connect_timeout(&address, CONNECT_LIMIT)?;
    let remaining = |started: Instant| TOTAL_LIMIT.saturating_sub(started.elapsed()).max(Duration::from_millis(1));
    stream.set_write_timeout(Some(remaining(started)))?;
    let _ = stream.set_nodelay(true);

    let cwd = var("CURSOR_PROJECT_DIR")
        .or_else(|| env::current_dir().ok().map(|dir| dir.to_string_lossy().into_owned()))
        .unwrap_or_default();
    let env_value = |name: &str| env::var(name).unwrap_or_default();
    let mut head = format!("POST /event HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n");
    head.push_str("Content-Type: application/json\r\n");
    head.push_str(&format!("Content-Length: {}\r\n", payload.len()));
    let headers = [
        ("X-Ironpet-Token", token.to_string()),
        ("X-Ironpet-Source", source.to_string()),
        ("X-Ironpet-Event", event.to_string()),
        ("X-Ironpet-Cwd", cwd),
        ("X-Ironpet-Term-Program", env_value("TERM_PROGRAM")),
        ("X-Ironpet-Iterm-Session", env_value("ITERM_SESSION_ID")),
        ("X-Ironpet-Cmux-Workspace", env_value("CMUX_WORKSPACE_ID")),
        ("X-Ironpet-Cmux-Surface", env_value("CMUX_SURFACE_ID")),
        ("X-Ironpet-T3-Thread", env_value("T3CODE_THREAD_ID")),
        ("X-Ironpet-Herdr-Terminal", env_value("HC_TERMINAL_ID")),
        ("X-Ironpet-Orca-Terminal", env_value("ORCA_TERMINAL_HANDLE")),
        ("X-Ironpet-Pid", parent_pid().map(|pid| pid.to_string()).unwrap_or_default()),
    ];
    for (name, value) in headers {
        if let Some(line) = header(name, &value) {
            head.push_str(&line);
        }
    }
    head.push_str("\r\n");
    let mut request = head.into_bytes();
    request.extend_from_slice(payload);
    stream.write_all(&request)?;

    // Read the status line and stop, so the server has the whole request before the socket closes, and the hook still ends in time.
    stream.set_read_timeout(Some(remaining(started)))?;
    let mut buffer = [0u8; 256];
    let _ = stream.read(&mut buffer);
    Ok(())
}

#[cfg(unix)]
fn parent_pid() -> Option<u32> {
    Some(std::os::unix::process::parent_id())
}

/// The parent's process id from a Toolhelp snapshot: Windows has no call that asks for it directly.
#[cfg(windows)]
fn parent_pid() -> Option<u32> {
    use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
    use windows_sys::Win32::System::Diagnostics::ToolHelp::{CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, PROCESSENTRY32W, TH32CS_SNAPPROCESS};
    use windows_sys::Win32::System::Threading::GetCurrentProcessId;
    unsafe {
        let snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if snapshot == INVALID_HANDLE_VALUE {
            return None;
        }
        let me = GetCurrentProcessId();
        let mut entry: PROCESSENTRY32W = std::mem::zeroed();
        entry.dwSize = std::mem::size_of::<PROCESSENTRY32W>() as u32;
        let mut parent = None;
        let mut more = Process32FirstW(snapshot, &mut entry) != 0;
        while more {
            if entry.th32ProcessID == me {
                parent = Some(entry.th32ParentProcessID);
                break;
            }
            more = Process32NextW(snapshot, &mut entry) != 0;
        }
        CloseHandle(snapshot);
        parent
    }
}

#[cfg(not(any(unix, windows)))]
fn parent_pid() -> Option<u32> {
    None
}

#[cfg(test)]
mod tests {
    use super::header;

    #[test]
    fn a_header_value_with_a_line_break_or_nothing_is_dropped() {
        assert_eq!(header("X-A", "one").as_deref(), Some("X-A: one\r\n"));
        assert_eq!(header("X-A", ""), None);
        assert_eq!(header("X-A", "a\r\nX-Evil: 1"), None);
        assert_eq!(header("X-A", "a\nb"), None);
    }
}
