//! Settings, Permissions: what the system lets ironpet do, and the button that opens the system page where the person changes it. The
//! page model, the Windows registry parser and the rule for the Microphone line on Voice are pure, so they are tested on every system.
//! `SystemStatus` reads the real state: the registry on Windows, `AXIsProcessTrusted` in the app on a Mac (`StatusSource` is its seam).
//!
//! - Windows: Microphone (ConsentStore) and Notifications (no status, the toast API does not report one).
//! - Linux: nothing is asked of ironpet. On Wayland the page adds that dictated text cannot be pasted into other apps.
//! - macOS (a dev build of the shell): Accessibility, which pasting dictated text needs.

use crate::setup::Platform;

pub const MICROPHONE_URL: &str = "ms-settings:privacy-microphone";
pub const NOTIFICATIONS_URL: &str = "ms-settings:notifications";
pub const ACCESSIBILITY_URL: &str = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility";
pub const OPEN_WINDOWS_SETTINGS: &str = "Open Windows Settings";
/// The registry key that holds the microphone consent of the signed-in person. `Value` is the switch for packaged apps and
/// `NonPackaged\Value` the one for desktop apps such as ironpet.
pub const CONSENT_KEY: &str = r"Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone";
pub const CONSENT_NON_PACKAGED_KEY: &str = r"Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore\microphone\NonPackaged";

/// The system ironpet runs on, as far as permissions go. Linux splits by display server.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Windows,
    LinuxX11,
    LinuxWayland,
    Mac,
}

impl Kind {
    pub fn new(platform: Platform, wayland: bool) -> Self {
        match platform {
            Platform::Windows => Self::Windows,
            Platform::Mac => Self::Mac,
            Platform::Linux if wayland => Self::LinuxWayland,
            Platform::Linux => Self::LinuxX11,
        }
    }

    pub fn current() -> Self {
        let wayland = std::env::var("XDG_SESSION_TYPE").is_ok_and(|t| t == "wayland")
            || std::env::var_os("WAYLAND_DISPLAY").is_some_and(|d| !d.is_empty());
        Self::new(Platform::current(), wayland)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Status {
    Allowed,
    NotAllowed,
    Unknown,
}

impl Status {
    pub fn text(self) -> &'static str {
        match self {
            Self::Allowed => "Allowed",
            Self::NotAllowed => "Not allowed",
            Self::Unknown => "Unknown",
        }
    }
}

/// One `Value` string of the ConsentStore: "Allow", "Deny", or missing.
pub fn parse_consent(value: Option<&str>) -> Status {
    match value.map(str::trim) {
        Some(v) if v.eq_ignore_ascii_case("Allow") => Status::Allowed,
        Some(v) if v.eq_ignore_ascii_case("Deny") => Status::NotAllowed,
        _ => Status::Unknown,
    }
}

/// The microphone for a desktop app: "Deny" in either `Value` is not allowed, "Allow" in both is allowed, anything else is unknown.
pub fn microphone_from_registry(general: Option<&str>, non_packaged: Option<&str>) -> Status {
    match (parse_consent(general), parse_consent(non_packaged)) {
        (Status::NotAllowed, _) | (_, Status::NotAllowed) => Status::NotAllowed,
        (Status::Allowed, Status::Allowed) => Status::Allowed,
        _ => Status::Unknown,
    }
}

/// Where the states come from. The app gives the real one, tests a fake.
pub trait StatusSource {
    fn microphone(&self) -> Status;
    fn accessibility(&self) -> Status;
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Button {
    pub label: &'static str,
    pub url: &'static str,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Row {
    pub label: &'static str,
    /// None where the system does not tell: the row shows only its button.
    pub status: Option<Status>,
    pub button: Option<Button>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Page {
    pub rows: Vec<Row>,
    /// Plain lines under the rows.
    pub notes: Vec<&'static str>,
}

pub const LINUX_NOTE: &str = "Linux asks ironpet for no permissions.";
pub const WAYLAND_NOTE: &str = "On Wayland no program can type into another, so dictated text cannot be pasted into other apps. It stays on the clipboard for you to paste.";
pub const MAC_NOTE: &str = "Pasting dictated text sends Command+V, which needs ironpet under Privacy & Security, Accessibility. Without it the text stays on the clipboard.";
pub const NOTIFICATIONS_NOTE: &str = "Windows shows ironpet's notifications as coming from PowerShell until the installer registers the app.";

/// What the Permissions page draws on `kind`, with the states read from `source`.
pub fn page(kind: Kind, source: &dyn StatusSource) -> Page {
    match kind {
        Kind::Windows => Page {
            rows: vec![
                Row {
                    label: "Microphone",
                    status: Some(source.microphone()),
                    button: Some(Button { label: OPEN_WINDOWS_SETTINGS, url: MICROPHONE_URL }),
                },
                Row {
                    label: "Notifications",
                    status: None,
                    button: Some(Button { label: OPEN_WINDOWS_SETTINGS, url: NOTIFICATIONS_URL }),
                },
            ],
            notes: vec![NOTIFICATIONS_NOTE],
        },
        Kind::LinuxX11 => Page { rows: Vec::new(), notes: vec![LINUX_NOTE] },
        Kind::LinuxWayland => Page { rows: Vec::new(), notes: vec![LINUX_NOTE, WAYLAND_NOTE] },
        Kind::Mac => Page {
            rows: vec![Row {
                label: "Accessibility",
                status: Some(source.accessibility()),
                button: Some(Button { label: "Open System Settings", url: ACCESSIBILITY_URL }),
            }],
            notes: vec![MAC_NOTE],
        },
    }
}

// MARK: Commands and files

use crate::device_tools::channel::Status as ChannelStatus;
use crate::device_tools::service::{Availability, Snapshot};
use crate::device_tools::text;

pub const COMMANDS_TITLE: &str = "Commands and files";
/// The help under the toggle.
pub const COMMANDS_HELP: &str = "Off until you turn it on here. With it on, agents on the server can run any command and read or change any file this user account can, with no approval for each one and no limits from ironpet. Anyone who can make those agents act (chat, automations, Telegram) can use it. They can also change the log below, so it records what ran but cannot prove it.";
/// Shown next to the toggle for a pairing that is not pinned.
pub const PUBLIC_CERTIFICATE_SENTENCE: &str = "This computer reaches the server by its web address, so someone who later gets a valid certificate for that address could run commands here while this switch is on.";
pub const SAME_COMPUTER_NOTE: &str = "The server is on this computer, so its agents already reach it. ironpet opens no separate channel and there is nothing to turn on here.";
pub const NO_SERVER_NOTE: &str = "Connect to a server to let its agents use this computer.";
pub const CHECKING_NOTE: &str = "Checking whether the server runs on this computer\u{2026}";
pub const NOT_ALLOWED_NOTE: &str = "This connection to the server cannot offer commands and files.";
pub const TAKEN_OVER_NOTE: &str = "Another connection took this computer's tool channel. ironpet tries again in a minute.";
pub const UNAUTHORIZED_NOTE: &str = "The server no longer accepts this computer. Connect again in Settings, Devices.";
pub const LOG_EMPTY: &str = "Nothing has run on this computer yet.";
/// The rows the page shows.
pub const LOG_ROWS: usize = 20;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Toggle {
    pub label: String,
    pub on: bool,
}

/// One row of the log as the page draws it. The texts are cleaned and cut to 200 characters each.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LogLine {
    /// Unix time in seconds.
    pub at: i64,
    pub summary: String,
    /// Who asked: the agent as the server reported it, and the server as this computer names it.
    pub source: String,
    pub ok: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CommandsGroup {
    pub title: &'static str,
    /// None while there is nothing to turn on: no server, the server on this computer, or a connection that cannot offer it.
    pub toggle: Option<Toggle>,
    /// Plain lines under the toggle: the help, the state of the channel.
    pub notes: Vec<String>,
    pub public_certificate: Option<&'static str>,
    pub log: Vec<LogLine>,
}

fn summary_of(row: &crate::device_tools::log::Row) -> String {
    let what = match (row.tool.as_str(), &row.command, &row.path) {
        ("shell_run", Some(command), _) => {
            let folder = row.cwd.as_deref().filter(|c| !c.is_empty()).map(|c| format!(" in {c}")).unwrap_or_default();
            format!("ran {command}{folder}")
        }
        (tool, _, Some(path)) => format!("{tool} {path}"),
        (tool, _, None) => match &row.run_id {
            Some(id) => format!("{tool} {id}"),
            None => tool.to_string(),
        },
    };
    let end = match (row.ok, row.exit_code) {
        (false, _) => " (refused or failed)".to_string(),
        (true, Some(code)) => format!(" (exit {code})"),
        (true, None) if row.tool == "shell_run" => " (running)".to_string(),
        (true, None) => String::new(),
    };
    text::clean(&format!("{what}{end}"))
}

/// What the group on the Permissions page shows. Everything from the server went through `text::clean` once when it was logged and
/// goes through it again here.
pub fn commands_group(snapshot: &Snapshot) -> CommandsGroup {
    let mut group = CommandsGroup { title: COMMANDS_TITLE, toggle: None, notes: Vec::new(), public_certificate: None, log: Vec::new() };
    match snapshot.availability {
        Availability::NoServer => group.notes.push(NO_SERVER_NOTE.into()),
        Availability::SameComputer => group.notes.push(SAME_COMPUTER_NOTE.into()),
        Availability::NotAllowed => group.notes.push(NOT_ALLOWED_NOTE.into()),
        Availability::Checking | Availability::Available => {
            group.toggle = Some(Toggle {
                label: format!("Let agents on {} run commands and change files on this computer", text::clean(&snapshot.server_label)),
                on: snapshot.switch_on,
            });
            group.notes.push(COMMANDS_HELP.into());
            if snapshot.public_certificate {
                group.public_certificate = Some(PUBLIC_CERTIFICATE_SENTENCE);
            }
            match (&snapshot.availability, &snapshot.channel) {
                (Availability::Checking, _) => group.notes.push(CHECKING_NOTE.into()),
                (_, ChannelStatus::Connected) => group.notes.push(format!("Connected to {}.", text::clean(&snapshot.server_label))),
                (_, ChannelStatus::Replaced) => group.notes.push(TAKEN_OVER_NOTE.into()),
                (_, ChannelStatus::Unauthorized) => group.notes.push(UNAUTHORIZED_NOTE.into()),
                (_, ChannelStatus::Down(reason)) => group.notes.push(format!("Not connected: {}", text::clean(reason))),
                (_, ChannelStatus::Connecting | ChannelStatus::Stopped) => group.notes.push("Connecting\u{2026}".into()),
            }
        }
    }
    for row in snapshot.rows.iter().take(LOG_ROWS) {
        let agent = if row.agent.trim().is_empty() { "agent".to_string() } else { text::clean(&row.agent) };
        group.log.push(LogLine {
            at: row.at,
            summary: summary_of(row),
            source: text::clean(&format!("{agent} (reported by the server), {}", row.server)),
            ok: row.ok,
        });
    }
    group
}

/// The Microphone line on Voice: shown on Windows while the microphone is not allowed, and nowhere else. The click opens the
/// Permissions page.
pub fn voice_line(kind: Kind, microphone: Status) -> Option<&'static str> {
    (kind == Kind::Windows && microphone == Status::NotAllowed).then_some("Microphone: not allowed")
}

/// The states as the page last read them. `refresh` reads them again: on opening a page and when the window gets focus.
pub struct Permissions<S: StatusSource> {
    source: S,
    kind: Kind,
    microphone: Status,
    accessibility: Status,
}

impl<S: StatusSource> Permissions<S> {
    pub fn new(kind: Kind, source: S) -> Self {
        let mut me = Self { source, kind, microphone: Status::Unknown, accessibility: Status::Unknown };
        me.refresh();
        me
    }

    /// Reads the system again. True when something changed, so the caller redraws.
    pub fn refresh(&mut self) -> bool {
        let (microphone, accessibility) = (self.source.microphone(), self.source.accessibility());
        let changed = (microphone, accessibility) != (self.microphone, self.accessibility);
        self.microphone = microphone;
        self.accessibility = accessibility;
        changed
    }

    pub fn page(&self) -> Page {
        page(self.kind, &Held { microphone: self.microphone, accessibility: self.accessibility })
    }

    pub fn voice_line(&self) -> Option<&'static str> {
        voice_line(self.kind, self.microphone)
    }
}

impl StatusSource for Box<dyn StatusSource> {
    fn microphone(&self) -> Status {
        (**self).microphone()
    }
    fn accessibility(&self) -> Status {
        (**self).accessibility()
    }
}

struct Held {
    microphone: Status,
    accessibility: Status,
}

impl StatusSource for Held {
    fn microphone(&self) -> Status {
        self.microphone
    }
    fn accessibility(&self) -> Status {
        self.accessibility
    }
}

/// The real states of this computer. Linux reports nothing to read. On a Mac, Accessibility is read by the app and given to
/// the `accessibility_probe` field, since it is an AppKit-side call; shell-core stays Foundation-only.
#[derive(Debug, Default, Clone, Copy)]
pub struct SystemStatus {
    /// Set by the app on a Mac, from `AXIsProcessTrusted`.
    pub accessibility_probe: Option<fn() -> bool>,
}

impl StatusSource for SystemStatus {
    fn microphone(&self) -> Status {
        #[cfg(windows)]
        {
            registry::microphone()
        }
        #[cfg(not(windows))]
        {
            Status::Unknown
        }
    }

    fn accessibility(&self) -> Status {
        match self.accessibility_probe {
            Some(probe) if probe() => Status::Allowed,
            Some(_) => Status::NotAllowed,
            None => Status::Unknown,
        }
    }
}

#[cfg(windows)]
mod registry {
    use windows_sys::Win32::Foundation::ERROR_SUCCESS;
    use windows_sys::Win32::System::Registry::{RegCloseKey, RegOpenKeyExW, RegQueryValueExW, HKEY, HKEY_CURRENT_USER, KEY_QUERY_VALUE};

    fn wide(text: &str) -> Vec<u16> {
        text.encode_utf16().chain(std::iter::once(0)).collect()
    }

    /// The `Value` string of `key` under the current user, or None when the key or value is missing.
    fn value(key_path: &str) -> Option<String> {
        let mut key: HKEY = std::ptr::null_mut();
        let path = wide(key_path);
        // SAFETY: `path` is a NUL-terminated UTF-16 string and `key` is a valid out pointer.
        if unsafe { RegOpenKeyExW(HKEY_CURRENT_USER, path.as_ptr(), 0, KEY_QUERY_VALUE, &mut key) } != ERROR_SUCCESS {
            return None;
        }
        let name = wide("Value");
        let mut buffer = [0u16; 32];
        let mut bytes = std::mem::size_of_val(&buffer) as u32;
        // SAFETY: `buffer` holds `bytes` bytes and the call writes at most that many.
        let status = unsafe {
            RegQueryValueExW(key, name.as_ptr(), std::ptr::null(), std::ptr::null_mut(), buffer.as_mut_ptr().cast(), &mut bytes)
        };
        // SAFETY: `key` was opened above.
        unsafe { RegCloseKey(key) };
        if status != ERROR_SUCCESS {
            return None;
        }
        let units = (bytes as usize / 2).min(buffer.len());
        Some(String::from_utf16_lossy(&buffer[..units]).trim_end_matches('\0').to_string())
    }

    pub fn microphone() -> super::Status {
        super::microphone_from_registry(value(super::CONSENT_KEY).as_deref(), value(super::CONSENT_NON_PACKAGED_KEY).as_deref())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    struct Fake {
        microphone: Cell<Status>,
        accessibility: Status,
    }

    impl StatusSource for Fake {
        fn microphone(&self) -> Status {
            self.microphone.get()
        }
        fn accessibility(&self) -> Status {
            self.accessibility
        }
    }

    fn fake(microphone: Status) -> Fake {
        Fake { microphone: Cell::new(microphone), accessibility: Status::NotAllowed }
    }

    #[test]
    fn consent_values_parse_to_allow_deny_or_unknown() {
        assert_eq!(parse_consent(Some("Allow")), Status::Allowed);
        assert_eq!(parse_consent(Some("Deny")), Status::NotAllowed);
        assert_eq!(parse_consent(Some("Prompt")), Status::Unknown);
        assert_eq!(parse_consent(None), Status::Unknown);
    }

    #[test]
    fn deny_in_either_key_is_not_allowed_and_allow_needs_both() {
        assert_eq!(microphone_from_registry(Some("Allow"), Some("Allow")), Status::Allowed);
        assert_eq!(microphone_from_registry(Some("Allow"), Some("Deny")), Status::NotAllowed);
        assert_eq!(microphone_from_registry(Some("Deny"), Some("Allow")), Status::NotAllowed);
        assert_eq!(microphone_from_registry(Some("Deny"), None), Status::NotAllowed);
        assert_eq!(microphone_from_registry(Some("Allow"), None), Status::Unknown);
        assert_eq!(microphone_from_registry(None, None), Status::Unknown);
    }

    #[test]
    fn windows_lists_microphone_with_its_state_and_notifications_with_only_a_button() {
        let page = page(Kind::Windows, &fake(Status::NotAllowed));
        assert_eq!(page.rows.len(), 2);
        assert_eq!(page.rows[0].label, "Microphone");
        assert_eq!(page.rows[0].status, Some(Status::NotAllowed));
        assert_eq!(page.rows[0].status.unwrap().text(), "Not allowed");
        let button = page.rows[0].button.as_ref().unwrap();
        assert_eq!((button.label, button.url), ("Open Windows Settings", "ms-settings:privacy-microphone"));
        assert_eq!(page.rows[1].label, "Notifications");
        assert_eq!(page.rows[1].status, None);
        assert_eq!(page.rows[1].button.as_ref().unwrap().url, "ms-settings:notifications");
    }

    #[test]
    fn linux_says_no_permissions_are_asked_and_wayland_adds_the_paste_limit() {
        let x11 = page(Kind::LinuxX11, &fake(Status::Unknown));
        assert!(x11.rows.is_empty());
        assert_eq!(x11.notes, [LINUX_NOTE]);
        let wayland = page(Kind::LinuxWayland, &fake(Status::Unknown));
        assert_eq!(wayland.notes, [LINUX_NOTE, WAYLAND_NOTE]);
        assert!(wayland.notes[1].contains("cannot be pasted into other apps"));
    }

    #[test]
    fn the_mac_dev_build_has_one_accessibility_row() {
        let page = page(Kind::Mac, &fake(Status::Unknown));
        assert_eq!(page.rows.len(), 1);
        assert_eq!(page.rows[0].label, "Accessibility");
        assert_eq!(page.rows[0].status, Some(Status::NotAllowed));
        assert_eq!(page.rows[0].button.as_ref().unwrap().url, ACCESSIBILITY_URL);
    }

    #[test]
    fn the_kind_follows_the_platform_and_the_display_server() {
        assert_eq!(Kind::new(Platform::Linux, true), Kind::LinuxWayland);
        assert_eq!(Kind::new(Platform::Linux, false), Kind::LinuxX11);
        assert_eq!(Kind::new(Platform::Windows, true), Kind::Windows);
    }

    #[test]
    fn voice_shows_a_line_only_while_the_windows_microphone_is_not_allowed() {
        assert_eq!(voice_line(Kind::Windows, Status::NotAllowed), Some("Microphone: not allowed"));
        assert_eq!(voice_line(Kind::Windows, Status::Allowed), None);
        assert_eq!(voice_line(Kind::Windows, Status::Unknown), None);
        assert_eq!(voice_line(Kind::LinuxX11, Status::NotAllowed), None);
        assert_eq!(voice_line(Kind::Mac, Status::NotAllowed), None);
    }

    #[test]
    fn refreshing_reads_the_status_again() {
        let mut permissions = Permissions::new(Kind::Windows, fake(Status::NotAllowed));
        assert_eq!(permissions.voice_line(), Some("Microphone: not allowed"));
        assert!(!permissions.refresh());
        permissions.source.microphone.set(Status::Allowed);
        assert_eq!(permissions.page().rows[0].status, Some(Status::NotAllowed), "the page keeps what it last read");
        assert!(permissions.refresh());
        assert_eq!(permissions.page().rows[0].status, Some(Status::Allowed));
        assert_eq!(permissions.voice_line(), None);
    }
}

#[cfg(test)]
mod commands_tests {
    use super::*;
    use crate::device_tools::log::Row;

    fn snapshot(availability: Availability) -> Snapshot {
        Snapshot { availability, server_label: "Studio Mac (pin aabbccdd)".into(), switch_on: false, channel: ChannelStatus::Connected, public_certificate: false, rows: Vec::new() }
    }

    #[test]
    fn a_server_on_another_computer_shows_the_toggle_with_the_help_text() {
        let group = commands_group(&snapshot(Availability::Available));
        let toggle = group.toggle.unwrap();
        assert_eq!(toggle.label, "Let agents on Studio Mac (pin aabbccdd) run commands and change files on this computer");
        assert!(!toggle.on);
        assert!(group.notes[0].contains("Off until you turn it on here") && group.notes[0].contains("no approval for each one") && group.notes[0].contains("Telegram"));
        assert_eq!(group.public_certificate, None);
        assert_eq!(group.notes[1], "Connected to Studio Mac (pin aabbccdd).");
    }

    #[test]
    fn the_lapsed_address_sentence_shows_for_a_pairing_that_is_not_pinned_only() {
        let mut open = snapshot(Availability::Available);
        open.public_certificate = true;
        assert_eq!(commands_group(&open).public_certificate, Some(PUBLIC_CERTIFICATE_SENTENCE));
        assert!(PUBLIC_CERTIFICATE_SENTENCE.contains("later gets a valid certificate for that address"));
        open.public_certificate = false;
        assert_eq!(commands_group(&open).public_certificate, None);
    }

    #[test]
    fn a_server_on_this_computer_has_no_toggle_and_says_so() {
        let group = commands_group(&snapshot(Availability::SameComputer));
        assert!(group.toggle.is_none());
        assert_eq!(group.notes, [SAME_COMPUTER_NOTE]);
        assert!(commands_group(&snapshot(Availability::NoServer)).toggle.is_none());
        assert!(commands_group(&snapshot(Availability::NotAllowed)).toggle.is_none());
    }

    #[test]
    fn a_takeover_with_4001_says_another_connection_took_the_channel() {
        let mut taken = snapshot(Availability::Available);
        taken.channel = ChannelStatus::Replaced;
        let group = commands_group(&taken);
        assert!(group.notes.iter().any(|n| n.starts_with("Another connection took this computer's tool channel")), "{:?}", group.notes);
        taken.channel = ChannelStatus::Down("The connection broke.".into());
        assert!(commands_group(&taken).notes.contains(&"Not connected: The connection broke.".to_string()));
    }

    #[test]
    fn hostile_names_in_the_log_are_cleaned_and_cut_on_the_page() {
        let mut shown = snapshot(Availability::Available);
        let hostile = format!("evil\n\u{202E}agent{}", "x".repeat(10_000));
        // A row as another program could have written it into the file.
        let mut row = Row::new(5, "Studio Mac (pin aabbccdd)", "claude", "shell_run").with_command("ls", "/tmp").with_run_id("r");
        row.agent = hostile.clone();
        row.command = Some(hostile);
        shown.rows = vec![row];
        let line = &commands_group(&shown).log[0];
        assert!(!line.source.contains('\n') && !line.source.contains('\u{202E}') && line.source.chars().count() <= 200, "{}", line.source);
        assert!(!line.summary.contains('\u{202E}') && line.summary.chars().count() <= 200);
        assert!(line.source.contains("(reported by the server)") || line.source.ends_with('\u{2026}'));
    }

    #[test]
    fn the_log_shows_the_last_20_rows_newest_first_with_exit_codes_and_refusals() {
        let mut shown = snapshot(Availability::Available);
        let mut rows = Vec::new();
        for n in (0..25).rev() {
            let mut row = Row::new(n, "Studio", "claude", "shell_run").with_command("make", "/work").with_run_id("r");
            row.exit_code = Some(2);
            rows.push(row);
        }
        rows[1] = Row::new(23, "Studio", "claude", "files_write").with_path("/etc/x").refused("off");
        shown.rows = rows;
        let log = commands_group(&shown).log;
        assert_eq!(log.len(), 20);
        assert_eq!(log[0].at, 24);
        assert_eq!(log[0].summary, "ran make in /work (exit 2)");
        assert_eq!(log[1].summary, "files_write /etc/x (refused or failed)");
        assert!(!log[1].ok);
        assert_eq!(log[0].source, "claude (reported by the server), Studio");
    }
}
