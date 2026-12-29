//! This computer's side of the server's tool channel. The server's agents list and call tools over one WebSocket that this app opens
//! (`GET /v1/phone-tools`, the iPhone's route). The tools come in groups, each with its own switch ("Commands and files", then
//! "Notifications" and "Screen"). With a group's switch on, the agents use its tools here. Each switch lives in this app's config folder and
//! nowhere else. No GUI code.
//!
//! - `wire`: the frames and the cut of long tool text.
//! - `channel`: the socket, the keepalive and the reconnects, behind a transport trait.
//! - `groups`: the tool groups, with their switch files and titles.
//! - `host`: the handler of the commands and files, and `Tools`, which routes a call to the group that owns the tool's name.
//! - `shell`, `files`, `paths`: the tools of Commands and files.
//! - `notify`: the notification tool.
//! - `screen`: the screen capture tool, with its picture encoder and the trait the app implements to take the picture.
//! - `desktop`: the tools that read and operate the apps on this computer, and the trait the app implements to reach them.
//! - `calendar`: the tools that read and add to Calendar and Reminders (macOS), and the trait the app implements to reach the two apps.
//! - `bounded`: runs a call of the system on its own thread with a time limit.
//! - `switch`, `log`, `text`: the switch files, the log file and the cleaning of server text.
//! - `service`: what the app holds. It starts and stops the channel and gives the Permissions page its model.

pub mod bounded;
pub mod calendar;
pub mod channel;
pub mod connections_group;
pub mod desktop;
pub mod files;
pub mod groups;
pub mod host;
pub mod local_servers;
pub mod log;
pub mod mcp_stdio;
pub mod notify;
pub mod paths;
pub mod screen;
pub mod service;
pub mod shell;
pub mod switch;
pub mod text;
pub mod wire;

use std::path::Path;

use crate::tls::ServerTrust;

/// A tool call that failed: the text the agent gets as an error result.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Failure(pub String);

/// Whether a pairing with this trust may open the channel. The one place that decides. Both a pinned server and one reached by an
/// `https` address with public certificates may. A plain connection exists only to this computer, which never gets a channel.
pub fn trust_allows_tools(trust: &ServerTrust) -> bool {
    match trust {
        ServerTrust::Pinned(_) | ServerTrust::WebPki => true,
        // The trust of an ask checks nothing, so no channel ever opens on it.
        ServerTrust::PlainLocal | ServerTrust::AcceptAny(_) => false,
    }
}

/// Whether the pairing's server is certified by its public certificate only, so the Permissions page shows the sentence about a
/// lapsed address next to the switch.
pub fn relies_on_public_certificate(trust: &ServerTrust) -> bool {
    matches!(trust, ServerTrust::WebPki)
}

/// What the app does with the channel of a pairing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Decision {
    /// Open the channel and offer the switch.
    Open,
    /// The server runs on this computer. Its own tools already reach it, so no channel opens and the page says so.
    SameComputer,
    /// The trust of the pairing does not allow tools.
    NotAllowed,
}

/// `loopback` is whether the pairing's address is on this computer. `same_machine` is what the server answered to
/// `GET /v1/devices/me`.
pub fn decide(trust: &ServerTrust, loopback: bool, same_machine: bool) -> Decision {
    if loopback || same_machine {
        Decision::SameComputer
    } else if !trust_allows_tools(trust) {
        Decision::NotAllowed
    } else {
        Decision::Open
    }
}

/// Writes `data` to `path` through a temporary file, so a reader never sees half of it. The file has mode 0600 on macOS and Linux.
pub fn write_private(path: &Path, data: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    // A name nobody can guess, so a command cannot plant a folder or link there to make the write fail or follow.
    let nonce = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
    let temp = path.with_extension(format!("{}-{nonce:x}.tmp", std::process::id()));
    let mut options = std::fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options.open(&temp)?;
    let written = file.write_all(data);
    drop(file);
    let result = written.and_then(|()| std::fs::rename(&temp, path));
    if result.is_err() {
        let _ = std::fs::remove_file(&temp);
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn trust_allows_tools_for_both_trust_kinds_and_not_for_a_plain_connection() {
        assert!(trust_allows_tools(&ServerTrust::Pinned("ab".repeat(32))));
        assert!(trust_allows_tools(&ServerTrust::WebPki));
        assert!(!trust_allows_tools(&ServerTrust::PlainLocal));
        assert!(relies_on_public_certificate(&ServerTrust::WebPki));
        assert!(!relies_on_public_certificate(&ServerTrust::Pinned("ab".repeat(32))));
        assert!(!relies_on_public_certificate(&ServerTrust::PlainLocal));
    }

    #[test]
    fn a_server_on_this_computer_gets_no_channel() {
        let pinned = ServerTrust::Pinned("ab".repeat(32));
        assert_eq!(decide(&pinned, true, false), Decision::SameComputer, "a loopback address");
        assert_eq!(decide(&pinned, false, true), Decision::SameComputer, "the server says it is the same machine");
        assert_eq!(decide(&ServerTrust::WebPki, true, true), Decision::SameComputer);
        assert_eq!(decide(&pinned, false, false), Decision::Open);
        assert_eq!(decide(&ServerTrust::WebPki, false, false), Decision::Open);
        assert_eq!(decide(&ServerTrust::PlainLocal, false, false), Decision::NotAllowed);
    }
}

/// Whether a process still runs. A killed process whose parent never reaps it stays a zombie, and in a container without an init
/// it still answers signal 0, so a zombie counts as gone.
#[cfg(all(test, unix))]
pub(crate) fn pid_alive(pid: i32) -> bool {
    // SAFETY: signal 0 only checks that the process exists.
    if unsafe { libc::kill(pid, 0) } != 0 {
        return false;
    }
    match std::fs::read_to_string(format!("/proc/{pid}/stat")) {
        // The state letter follows the last ")" (the name can hold one).
        Ok(stat) => !stat.rsplit(')').next().is_some_and(|rest| rest.trim_start().starts_with('Z')),
        Err(_) => true,
    }
}
