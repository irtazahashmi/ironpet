//! Settings, Permissions: what the system lets ironpet do, and the button that opens the system page where the person changes it. The
//! page model, the Windows registry parser and the rule for the Microphone line on Voice are pure, so they are tested on every system.
//! `SystemStatus` reads the real state: the registry on Windows, `AXIsProcessTrusted` in the app on a Mac (`StatusSource` is its seam).
//!
//! - Windows: Microphone (ConsentStore) and Notifications (no status, the toast API does not report one).
//! - Linux: nothing is asked of ironpet. On Wayland the page adds that dictated text cannot be pasted into other apps.
//! - macOS (a dev build of the shell): Accessibility, which pasting dictated text needs, and Screen Recording, which the screen tool needs.

use crate::setup::Platform;

pub const MICROPHONE_URL: &str = "ms-settings:privacy-microphone";
pub const NOTIFICATIONS_URL: &str = "ms-settings:notifications";
pub const ACCESSIBILITY_URL: &str = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility";
pub const SCREEN_RECORDING_URL: &str = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture";
pub const CALENDARS_URL: &str = "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars";
pub const REMINDERS_URL: &str = "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders";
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

    /// The platform this system is.
    pub fn platform(self) -> Platform {
        match self {
            Self::Windows => Platform::Windows,
            Self::Mac => Platform::Mac,
            Self::LinuxX11 | Self::LinuxWayland => Platform::Linux,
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
    /// Whether the system lets ironpet record the screen (macOS).
    fn screen_recording(&self) -> Status;
    /// Whether the system lets ironpet read and change Calendar events (macOS).
    fn calendars(&self) -> Status {
        Status::Unknown
    }
    /// Whether the system lets ironpet read and change Reminders (macOS).
    fn reminders(&self) -> Status {
        Status::Unknown
    }
    /// The Windows build number (19045 for Windows 10 22H2), or none off Windows or when it cannot be read.
    fn windows_build(&self) -> Option<u32> {
        None
    }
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
pub const DESKTOP_NOTE: &str = "Desktop control for a server's agents needs ironpet under Privacy & Security, Accessibility too.";
pub const SCREEN_NOTE: &str = "The Screen tool for a server's agents needs ironpet under Privacy & Security, Screen Recording. After you allow it, restart ironpet.";
pub const CALENDAR_NOTE: &str = "Calendar and Reminders for a server's agents needs ironpet under Privacy & Security, Calendars and Reminders.";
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
            rows: vec![
                Row {
                    label: "Accessibility",
                    status: Some(source.accessibility()),
                    button: Some(Button { label: "Open System Settings", url: ACCESSIBILITY_URL }),
                },
                Row {
                    label: "Screen Recording",
                    status: Some(source.screen_recording()),
                    button: Some(Button { label: "Open System Settings", url: SCREEN_RECORDING_URL }),
                },
                Row {
                    label: "Calendars",
                    status: Some(source.calendars()),
                    button: Some(Button { label: "Open System Settings", url: CALENDARS_URL }),
                },
                Row {
                    label: "Reminders",
                    status: Some(source.reminders()),
                    button: Some(Button { label: "Open System Settings", url: REMINDERS_URL }),
                },
            ],
            notes: vec![MAC_NOTE, DESKTOP_NOTE, SCREEN_NOTE, CALENDAR_NOTE],
        },
    }
}

// MARK: Calendar and Reminders elsewhere

pub const CALENDAR_ELSEWHERE_TITLE: &str = "Calendar and Reminders";
pub const CALENDAR_ELSEWHERE_HELP: &str = "On Windows and Linux, agents read and add events through a calendar you connect in Settings, Connect apps, such as Google Calendar or Outlook. For a reminder, ask the agent: it sets an automation that shows a notification.";
pub const CALENDAR_ELSEWHERE_BUTTON: &str = "Open Connect apps";

/// The block that stands where macOS has Calendar and Reminders: Windows and Linux have no such switch, so it points to Connect apps.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ElsewhereBlock {
    pub title: &'static str,
    pub help: &'static str,
    pub button_label: &'static str,
    pub target: crate::setup::SettingsTab,
}

/// The Calendar and Reminders block of the Permissions page on Windows and Linux. None on a Mac, where `tools_section` has the block.
pub fn calendar_elsewhere(kind: Kind) -> Option<ElsewhereBlock> {
    match kind {
        Kind::Mac => None,
        Kind::Windows | Kind::LinuxX11 | Kind::LinuxWayland => Some(ElsewhereBlock {
            title: CALENDAR_ELSEWHERE_TITLE,
            help: CALENDAR_ELSEWHERE_HELP,
            button_label: CALENDAR_ELSEWHERE_BUTTON,
            target: crate::setup::SettingsTab::Connections,
        }),
    }
}

// MARK: Server on this computer

use crate::models::ServerPermission;

pub const SERVER_GROUP_TITLE: &str = "Server on this computer";
pub const SERVER_GROUP_NOTE: &str = "The server runs as its own program, so macOS keeps its folder permissions apart from the ones above. Agents and automations that run on the server need these.";
pub const FULL_DISK_URL: &str = "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles";
pub const FILES_AND_FOLDERS_URL: &str = "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders";

/// One folder permission of the server as the page draws it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServerRow {
    pub label: String,
    pub status: Status,
    /// What the server says about it beyond the state: for `not_asked`, that macOS asks the first time it is needed.
    pub detail: String,
    pub button: Button,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServerGroup {
    pub title: &'static str,
    pub rows: Vec<ServerRow>,
    pub note: &'static str,
}

/// The group "Server on this computer" of the Permissions page. It shows on a Mac, for a server on this computer, when the server
/// listed at least one permission. Paired with a server on another computer there is nothing to show, because these are the permissions
/// of a program on this one.
pub fn server_group(kind: Kind, on_server_computer: bool, permissions: &[ServerPermission]) -> Option<ServerGroup> {
    if kind != Kind::Mac || !on_server_computer || permissions.is_empty() {
        return None;
    }
    let rows = permissions
        .iter()
        .map(|p| ServerRow {
            label: p.name.clone(),
            status: match p.state.as_str() {
                "granted" => Status::Allowed,
                "denied" => Status::NotAllowed,
                _ => Status::Unknown,
            },
            detail: if p.state == "not_asked" { "macOS asks the first time the server needs it.".into() } else { p.detail.clone() },
            button: Button {
                label: "Open System Settings",
                url: if p.id == "full_disk_access" { FULL_DISK_URL } else { FILES_AND_FOLDERS_URL },
            },
        })
        .collect();
    Some(ServerGroup { title: SERVER_GROUP_TITLE, rows, note: SERVER_GROUP_NOTE })
}

// MARK: Tool groups

use crate::device_tools::calendar::Access;
use crate::device_tools::channel::Status as ChannelStatus;
use crate::device_tools::groups::Group;
use crate::device_tools::screen::ScreenPermission;
use crate::device_tools::service::{Availability, Snapshot};
use crate::device_tools::text;

pub const COMMANDS_TITLE: &str = "Commands and files";
/// The help under the toggle of Commands and files.
pub const COMMANDS_HELP: &str = "Off until you turn it on here. With it on, agents on the server can run any command and read or change any file this user account can, with no approval for each one and no limits from ironpet. Anyone who can make those agents act (chat, automations, Telegram) can use it. They can also change the log below, so it records what ran but cannot prove it.";
pub const SCREEN_HELP: &str = "With this on, agents on this server can take a picture of this computer's screen at any time, with no approval. The picture shows whatever is open, including passwords and messages. It is off until you turn it on here.";
pub const SCREEN_NOT_ALLOWED_HELP: &str = "macOS has not allowed ironpet to record the screen yet. Turning this on asks macOS. Allow it in System Settings, Privacy & Security, Screen Recording, then restart ironpet.";
pub const CONNECTIONS_TITLE: &str = "Connections on this computer";
/// The help under the toggle of Connections on this computer.
pub const CONNECTIONS_HELP: &str = "With this on, agents on this server can use the tools of the connections under Settings, Connections, On this computer, with any arguments and no approval. Those programs run here as you. It is off until you turn it on here.";
pub const DESKTOP_HELP: &str = "With this on, agents on this server can read the windows of the apps on this computer and click, type and press keys in them, at any time and with no approval. They act as you in any app, including mail, messages and the browser, and can open a terminal and type commands. ironpet's own windows are left out. It is off until you turn it on here.";
/// What works in a Linux session, shown under the Desktop control help on Linux.
pub const DESKTOP_LINUX_X11_HELP: &str = "On this X11 session agents read and operate apps through the accessibility bus and send keys, clicks and scrolling through X11. Apps that publish no accessibility tree, such as some Chromium and Electron apps, show an empty outline.";
pub const DESKTOP_LINUX_WAYLAND_HELP: &str = "On this Wayland session agents read and operate apps through the accessibility bus. Keys go through the desktop's Remote Desktop permission, which asks once when you turn this on, and desktops without it (Sway, Hyprland) refuse keys. Clicks and scrolling are not available.";
pub const DESKTOP_NOT_ALLOWED_HELP: &str = "macOS has not allowed ironpet to control other apps yet. Turning this on asks macOS. Allow it in System Settings, Privacy & Security, Accessibility.";
pub const CALENDAR_HELP: &str = "With this on, agents on this server can list and add events in Calendar, and list, add and mark done reminders in Reminders, on this computer, at any time and with no approval. They cannot edit or delete events or delete reminders. Event and reminder text is written by other people and reaches the agents as data. It is off until you turn it on here.";
pub const CALENDAR_NOT_ALLOWED_HELP: &str = "macOS has not allowed ironpet to use Calendar or Reminders yet. Turning this on asks macOS. Allow each in System Settings, Privacy & Security, Calendars and Reminders. When ironpet is started from a terminal, macOS asks for that terminal app instead, and every program started from it gets the same access.";
pub const NOTIFICATIONS_TITLE: &str = "Notifications";
/// The help under the toggle of Notifications.
pub const NOTIFICATIONS_HELP: &str = "With this on, agents on this server can show a notification here with any title and text, with no approval. Each one ends with a line that names the server. It is off until you turn it on here.";
/// Shown under the groups for a pairing that is not pinned.
pub const PUBLIC_CERTIFICATE_SENTENCE: &str = "This computer reaches the server by its web address, so someone who later gets a valid certificate for that address could use every group turned on above, including running commands here.";
pub const SAME_COMPUTER_NOTE: &str = "The server is on this computer, so it runs commands and files itself. ironpet gives its agents only what this app does: desktop control, the screen and notifications.";
pub const NO_SERVER_NOTE: &str = "Connect to a server to let its agents use this computer.";
pub const CHECKING_NOTE: &str = "Checking whether the server runs on this computer\u{2026}";
pub const NOT_ALLOWED_NOTE: &str = "This connection to the server cannot offer commands, files or notifications.";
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

/// The block of one tool group: its title, its toggle and what the toggle allows.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GroupBlock {
    pub group: Group,
    pub title: &'static str,
    /// None while there is nothing to turn on: no server, the server on this computer, or a connection that cannot offer it.
    pub toggle: Option<Toggle>,
    /// Plain lines under the toggle. Empty while there is no toggle.
    pub help: Vec<String>,
}

/// The block of the tool channel, below the groups.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChannelBlock {
    /// Plain lines: why there is nothing to turn on, or the state of the channel.
    pub notes: Vec<String>,
    /// The sentence about a lapsed address, for a pairing that is not pinned.
    pub public_certificate: Option<&'static str>,
    /// The calls of every group, newest first.
    pub log: Vec<LogLine>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ToolsSection {
    pub groups: Vec<GroupBlock>,
    pub channel: ChannelBlock,
}

fn summary_of(row: &crate::device_tools::log::Row) -> String {
    let what = match (row.tool.as_str(), &row.command, &row.path, &row.detail) {
        ("shell_run" | "shell_exec", Some(command), _, _) => {
            let folder = row.cwd.as_deref().filter(|c| !c.is_empty()).map(|c| format!(" in {c}")).unwrap_or_default();
            format!("ran {command}{folder}")
        }
        (tool, _, Some(path), _) => format!("{tool} {path}"),
        (tool, _, None, Some(detail)) => format!("{tool} {detail}"),
        (tool, _, None, None) => match &row.run_id {
            Some(id) => format!("{tool} {id}"),
            None => tool.to_string(),
        },
    };
    let end = match (row.ok, row.exit_code) {
        (false, _) => " (refused or failed)".to_string(),
        (true, Some(code)) => format!(" (exit {code})"),
        (true, None) if matches!(row.tool.as_str(), "shell_run" | "shell_exec") => " (running)".to_string(),
        (true, None) => String::new(),
    };
    text::clean(&format!("{what}{end}"))
}

fn toggle_label(group: Group, server: &str) -> String {
    match group {
        Group::Commands => format!("Let agents on {server} run commands and change files on this computer"),
        Group::Notifications => format!("Let agents on {server} show notifications on this computer"),
        Group::Screen => format!("Let agents on {server} see this computer's screen"),
        Group::Connections => format!("Let agents on {server} use the connections on this computer"),
        Group::Desktop => format!("Let agents on {server} read and operate the apps on this computer"),
        Group::Calendar => format!("Let agents on {server} read and add to Calendar and Reminders on this computer"),
    }
}

fn help_of(group: Group) -> &'static str {
    match group {
        Group::Commands => COMMANDS_HELP,
        Group::Notifications => NOTIFICATIONS_HELP,
        Group::Screen => SCREEN_HELP,
        Group::Connections => CONNECTIONS_HELP,
        Group::Desktop => DESKTOP_HELP,
        Group::Calendar => CALENDAR_HELP,
    }
}

/// What the tool groups on the Permissions page show. Everything from the server went through `text::clean` once when it was logged
/// and goes through it again here.
pub fn tools_section(snapshot: &Snapshot, kind: Kind) -> ToolsSection {
    let offered_to_server = matches!(snapshot.availability, Availability::Checking | Availability::Available);
    let same_computer = snapshot.availability == Availability::SameComputer;
    let server = text::clean(&snapshot.server_label);
    let groups = Group::ALL
        .into_iter()
        // A computer with no Calendar and Reminders for ironpet (Windows, Linux) has no block for them.
        .filter(|group| !(*group == Group::Calendar && snapshot.calendar.unavailable.is_some()))
        .map(|group| {
            // A server on this computer runs commands and local servers itself, so those two blocks have no switch.
            let offered = offered_to_server || (same_computer && group.runs_for_same_computer(crate::setup::Platform::current()));
            // A computer that cannot take a screen picture shows why, and no toggle that would turn on nothing.
            if let (Group::Screen, Some(reason)) = (group, &snapshot.screen.unavailable) {
                return GroupBlock { group, title: group.title(), toggle: None, help: if offered { vec![text::clean_to(reason, 400)] } else { Vec::new() } };
            }
            if let (Group::Desktop, Some(reason)) = (group, &snapshot.desktop.unavailable) {
                return GroupBlock { group, title: group.title(), toggle: None, help: if offered { vec![text::clean_to(reason, 400)] } else { Vec::new() } };
            }
            let mut help = if offered { vec![help_of(group).to_string()] } else { Vec::new() };
            if offered && group == Group::Desktop && snapshot.desktop.permission == ScreenPermission::NotAllowed {
                help.push(DESKTOP_NOT_ALLOWED_HELP.to_string());
            }
            if offered && group == Group::Desktop {
                match kind {
                    Kind::LinuxX11 => help.push(DESKTOP_LINUX_X11_HELP.to_string()),
                    Kind::LinuxWayland => help.push(DESKTOP_LINUX_WAYLAND_HELP.to_string()),
                    Kind::Windows | Kind::Mac => {}
                }
            }
            if offered && group == Group::Calendar && (snapshot.calendar.calendars != Access::Allowed || snapshot.calendar.reminders != Access::Allowed) {
                help.push(CALENDAR_NOT_ALLOWED_HELP.to_string());
            }
            if offered && group == Group::Screen && snapshot.screen.permission == ScreenPermission::NotAllowed {
                help.push(SCREEN_NOT_ALLOWED_HELP.to_string());
            }
            GroupBlock { group, title: group.title(), toggle: offered.then(|| Toggle { label: toggle_label(group, &server), on: snapshot.is_on(group) }), help }
        })
        .collect();
    let mut channel = ChannelBlock { notes: Vec::new(), public_certificate: None, log: Vec::new() };
    match snapshot.availability {
        Availability::NoServer => channel.notes.push(NO_SERVER_NOTE.into()),
        Availability::SameComputer => channel.notes.push(SAME_COMPUTER_NOTE.into()),
        Availability::NotAllowed => channel.notes.push(NOT_ALLOWED_NOTE.into()),
        Availability::Checking | Availability::Available => {
            if snapshot.public_certificate {
                channel.public_certificate = Some(PUBLIC_CERTIFICATE_SENTENCE);
            }
            match (&snapshot.availability, &snapshot.channel) {
                (Availability::Checking, _) => channel.notes.push(CHECKING_NOTE.into()),
                (_, ChannelStatus::Connected) => channel.notes.push(format!("Connected to {server}.")),
                (_, ChannelStatus::Replaced) => channel.notes.push(TAKEN_OVER_NOTE.into()),
                (_, ChannelStatus::Unauthorized) => channel.notes.push(UNAUTHORIZED_NOTE.into()),
                (_, ChannelStatus::Down(reason)) => channel.notes.push(format!("Not connected: {}", text::clean(reason))),
                (_, ChannelStatus::Connecting | ChannelStatus::Stopped) => channel.notes.push("Connecting\u{2026}".into()),
            }
        }
    }
    for row in snapshot.rows.iter().take(LOG_ROWS) {
        let agent = if row.agent.trim().is_empty() { "agent".to_string() } else { text::clean(&row.agent) };
        channel.log.push(LogLine {
            at: row.at,
            summary: summary_of(row),
            source: text::clean(&format!("{agent} (reported by the server), {}", row.server)),
            ok: row.ok,
        });
    }
    ToolsSection { groups, channel }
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
    screen_recording: Status,
    calendars: Status,
    reminders: Status,
}

impl<S: StatusSource> Permissions<S> {
    pub fn new(kind: Kind, source: S) -> Self {
        let mut me = Self { source, kind, microphone: Status::Unknown, accessibility: Status::Unknown, screen_recording: Status::Unknown, calendars: Status::Unknown, reminders: Status::Unknown };
        me.refresh();
        me
    }

    /// Reads the system again. True when something changed, so the caller redraws.
    pub fn refresh(&mut self) -> bool {
        let (microphone, accessibility, screen_recording) = (self.source.microphone(), self.source.accessibility(), self.source.screen_recording());
        let (calendars, reminders) = (self.source.calendars(), self.source.reminders());
        let changed = (microphone, accessibility, screen_recording, calendars, reminders)
            != (self.microphone, self.accessibility, self.screen_recording, self.calendars, self.reminders);
        self.microphone = microphone;
        self.accessibility = accessibility;
        self.screen_recording = screen_recording;
        self.calendars = calendars;
        self.reminders = reminders;
        changed
    }

    pub fn page(&self) -> Page {
        page(self.kind, &Held { microphone: self.microphone, accessibility: self.accessibility, screen_recording: self.screen_recording, calendars: self.calendars, reminders: self.reminders })
    }

    pub fn kind(&self) -> Kind {
        self.kind
    }

    pub fn voice_line(&self) -> Option<&'static str> {
        voice_line(self.kind, self.microphone)
    }
}

/// The states as the page last read them, for a page that lists some of them (Settings, Desktop agent).
impl<S: StatusSource> StatusSource for Permissions<S> {
    fn microphone(&self) -> Status {
        self.microphone
    }
    fn accessibility(&self) -> Status {
        self.accessibility
    }
    fn screen_recording(&self) -> Status {
        self.screen_recording
    }
    fn windows_build(&self) -> Option<u32> {
        self.source.windows_build()
    }
}

impl StatusSource for Box<dyn StatusSource> {
    fn microphone(&self) -> Status {
        (**self).microphone()
    }
    fn accessibility(&self) -> Status {
        (**self).accessibility()
    }
    fn screen_recording(&self) -> Status {
        (**self).screen_recording()
    }
    fn calendars(&self) -> Status {
        (**self).calendars()
    }
    fn reminders(&self) -> Status {
        (**self).reminders()
    }
    fn windows_build(&self) -> Option<u32> {
        (**self).windows_build()
    }
}

struct Held {
    microphone: Status,
    accessibility: Status,
    screen_recording: Status,
    calendars: Status,
    reminders: Status,
}

impl StatusSource for Held {
    fn microphone(&self) -> Status {
        self.microphone
    }
    fn accessibility(&self) -> Status {
        self.accessibility
    }
    fn screen_recording(&self) -> Status {
        self.screen_recording
    }
    fn calendars(&self) -> Status {
        self.calendars
    }
    fn reminders(&self) -> Status {
        self.reminders
    }
}

/// The real states of this computer. Linux reports nothing to read. On a Mac, Accessibility is read by the app and given to
/// the `accessibility_probe` field, since it is an AppKit-side call; shell-core stays Foundation-only.
#[derive(Debug, Default, Clone, Copy)]
pub struct SystemStatus {
    /// Set by the app on a Mac, from `AXIsProcessTrusted`.
    pub accessibility_probe: Option<fn() -> bool>,
    /// Set by the app on a Mac, from `CGPreflightScreenCaptureAccess`.
    pub screen_recording_probe: Option<fn() -> bool>,
    /// Set by the app on a Mac, from EventKit's status for events and for reminders.
    pub calendars_probe: Option<fn() -> Access>,
    pub reminders_probe: Option<fn() -> Access>,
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

    fn screen_recording(&self) -> Status {
        match self.screen_recording_probe {
            Some(probe) if probe() => Status::Allowed,
            Some(_) => Status::NotAllowed,
            None => Status::Unknown,
        }
    }

    fn calendars(&self) -> Status {
        access_status(self.calendars_probe)
    }

    fn reminders(&self) -> Status {
        access_status(self.reminders_probe)
    }

    fn windows_build(&self) -> Option<u32> {
        #[cfg(windows)]
        {
            registry::build_number()
        }
        #[cfg(not(windows))]
        {
            None
        }
    }
}

/// A probe of EventKit's status as a row of the page: only a granted one is allowed.
fn access_status(probe: Option<fn() -> Access>) -> Status {
    match probe.map(|read| read()) {
        Some(Access::Allowed) => Status::Allowed,
        Some(_) => Status::NotAllowed,
        None => Status::Unknown,
    }
}

#[cfg(windows)]
mod registry {
    use windows_sys::Win32::Foundation::ERROR_SUCCESS;
    use windows_sys::Win32::System::Registry::{RegCloseKey, RegOpenKeyExW, RegQueryValueExW, HKEY, HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, KEY_QUERY_VALUE};

    fn wide(text: &str) -> Vec<u16> {
        text.encode_utf16().chain(std::iter::once(0)).collect()
    }

    /// The `Value` string of `key` under the current user, or None when the key or value is missing.
    fn value(key_path: &str) -> Option<String> {
        string_value(HKEY_CURRENT_USER, key_path, "Value")
    }

    /// The string `name` of `key_path` under `hive`, or None when the key or value is missing.
    fn string_value(hive: HKEY, key_path: &str, value_name: &str) -> Option<String> {
        let mut key: HKEY = std::ptr::null_mut();
        let path = wide(key_path);
        // SAFETY: `path` is a NUL-terminated UTF-16 string and `key` is a valid out pointer.
        if unsafe { RegOpenKeyExW(hive, path.as_ptr(), 0, KEY_QUERY_VALUE, &mut key) } != ERROR_SUCCESS {
            return None;
        }
        let name = wide(value_name);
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

    /// `CurrentBuildNumber` of the running Windows, such as "19045".
    pub fn build_number() -> Option<u32> {
        let text = string_value(HKEY_LOCAL_MACHINE, r"SOFTWARE\Microsoft\Windows NT\CurrentVersion", "CurrentBuildNumber")?;
        text.trim().parse().ok()
    }

    pub fn microphone() -> super::Status {
        super::microphone_from_registry(value(super::CONSENT_KEY).as_deref(), value(super::CONSENT_NON_PACKAGED_KEY).as_deref())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    fn perm(id: &str, name: &str, state: &str) -> ServerPermission {
        ServerPermission { id: id.into(), name: name.into(), state: state.into(), detail: format!("{name} detail") }
    }

    fn four() -> Vec<ServerPermission> {
        vec![
            perm("full_disk_access", "Full Disk Access", "granted"),
            perm("desktop", "Desktop folder", "denied"),
            perm("documents", "Documents folder", "not_asked"),
            perm("downloads", "Downloads folder", "unknown"),
        ]
    }

    #[test]
    fn the_server_group_lists_the_four_rows_with_their_states_on_a_mac_with_a_local_server() {
        let group = server_group(Kind::Mac, true, &four()).unwrap();
        assert_eq!(group.title, "Server on this computer");
        assert_eq!(group.rows.iter().map(|r| r.label.as_str()).collect::<Vec<_>>(), ["Full Disk Access", "Desktop folder", "Documents folder", "Downloads folder"]);
        assert_eq!(group.rows.iter().map(|r| r.status).collect::<Vec<_>>(), [Status::Allowed, Status::NotAllowed, Status::Unknown, Status::Unknown]);
        assert_eq!(group.rows[0].button.url, FULL_DISK_URL);
        assert_eq!(group.rows[1].button.url, FILES_AND_FOLDERS_URL);
        assert!(group.rows[2].detail.contains("asks the first time"));
    }

    #[test]
    fn there_is_no_server_group_for_another_computer_another_system_or_an_empty_list() {
        assert!(server_group(Kind::Mac, false, &four()).is_none());
        assert!(server_group(Kind::Windows, true, &four()).is_none());
        assert!(server_group(Kind::LinuxX11, true, &four()).is_none());
        assert!(server_group(Kind::Mac, true, &[]).is_none());
    }

    #[test]
    fn windows_and_linux_point_calendar_and_reminders_to_connect_apps_and_a_mac_has_no_such_block() {
        for kind in [Kind::Windows, Kind::LinuxX11, Kind::LinuxWayland] {
            let block = calendar_elsewhere(kind).unwrap();
            assert_eq!(block.title, "Calendar and Reminders");
            assert_eq!(block.button_label, "Open Connect apps");
            assert_eq!(block.target, crate::setup::SettingsTab::Connections);
            assert!(block.help.contains("Settings, Connect apps"));
            assert!(block.help.contains("Google Calendar or Outlook"));
            assert!(block.help.contains("automation"));
        }
        assert!(calendar_elsewhere(Kind::Mac).is_none());
    }

    struct Fake {
        microphone: Cell<Status>,
        accessibility: Status,
        screen_recording: Status,
        calendars: Status,
        reminders: Status,
    }

    impl StatusSource for Fake {
        fn microphone(&self) -> Status {
            self.microphone.get()
        }
        fn accessibility(&self) -> Status {
            self.accessibility
        }
        fn screen_recording(&self) -> Status {
            self.screen_recording
        }
        fn calendars(&self) -> Status {
            self.calendars
        }
        fn reminders(&self) -> Status {
            self.reminders
        }
    }

    fn fake(microphone: Status) -> Fake {
        Fake { microphone: Cell::new(microphone), accessibility: Status::NotAllowed, screen_recording: Status::NotAllowed, calendars: Status::NotAllowed, reminders: Status::Unknown }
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
    fn the_mac_has_an_accessibility_row_and_a_screen_recording_row_with_a_button() {
        let page = page(Kind::Mac, &fake(Status::Unknown));
        assert_eq!(page.rows.len(), 4);
        assert_eq!(page.rows[0].label, "Accessibility");
        assert_eq!(page.rows[0].status, Some(Status::NotAllowed));
        assert_eq!(page.rows[0].button.as_ref().unwrap().url, ACCESSIBILITY_URL);
        assert_eq!((page.rows[1].label, page.rows[1].status), ("Screen Recording", Some(Status::NotAllowed)));
        let button = page.rows[1].button.as_ref().unwrap();
        assert_eq!((button.label, button.url), ("Open System Settings", SCREEN_RECORDING_URL));
        assert_eq!(page.notes, [MAC_NOTE, DESKTOP_NOTE, SCREEN_NOTE, CALENDAR_NOTE]);
        let mut allowed = fake(Status::Unknown);
        allowed.screen_recording = Status::Allowed;
        assert_eq!(super::page(Kind::Mac, &allowed).rows[1].status, Some(Status::Allowed));
    }

    #[test]
    fn the_mac_has_a_calendars_row_and_a_reminders_row_with_their_state_and_a_button_to_their_pane() {
        let mut source = fake(Status::Unknown);
        let page = page(Kind::Mac, &source);
        assert_eq!((page.rows[2].label, page.rows[2].status), ("Calendars", Some(Status::NotAllowed)));
        assert_eq!((page.rows[3].label, page.rows[3].status), ("Reminders", Some(Status::Unknown)));
        let (calendars, reminders) = (page.rows[2].button.as_ref().unwrap(), page.rows[3].button.as_ref().unwrap());
        assert_eq!((calendars.label, calendars.url), ("Open System Settings", "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars"));
        assert_eq!((reminders.label, reminders.url), ("Open System Settings", "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders"));
        source.calendars = Status::Allowed;
        source.reminders = Status::Allowed;
        let page = super::page(Kind::Mac, &source);
        assert_eq!((page.rows[2].status, page.rows[3].status), (Some(Status::Allowed), Some(Status::Allowed)));
        for kind in [Kind::Windows, Kind::LinuxX11, Kind::LinuxWayland] {
            assert!(super::page(kind, &source).rows.iter().all(|r| r.label != "Calendars" && r.label != "Reminders"), "{kind:?}");
        }
    }

    #[test]
    fn a_probe_reads_only_a_granted_access_as_allowed() {
        fn granted() -> Access {
            Access::Allowed
        }
        fn asked_never() -> Access {
            Access::NotDetermined
        }
        fn blocked() -> Access {
            Access::Restricted
        }
        let source = SystemStatus { calendars_probe: Some(granted), reminders_probe: Some(asked_never), ..SystemStatus::default() };
        assert_eq!((source.calendars(), source.reminders()), (Status::Allowed, Status::NotAllowed));
        assert_eq!(SystemStatus { reminders_probe: Some(blocked), ..SystemStatus::default() }.reminders(), Status::NotAllowed);
        assert_eq!((SystemStatus::default().calendars(), SystemStatus::default().reminders()), (Status::Unknown, Status::Unknown));
    }

    #[test]
    fn only_the_mac_has_a_screen_recording_row() {
        for kind in [Kind::Windows, Kind::LinuxX11, Kind::LinuxWayland] {
            assert!(page(kind, &fake(Status::Unknown)).rows.iter().all(|r| r.label != "Screen Recording"), "{kind:?}");
        }
    }

    #[test]
    fn the_system_status_reads_the_screen_recording_probe() {
        fn yes() -> bool {
            true
        }
        fn no() -> bool {
            false
        }
        assert_eq!(SystemStatus::default().screen_recording(), Status::Unknown);
        assert_eq!(SystemStatus { screen_recording_probe: Some(yes), ..SystemStatus::default() }.screen_recording(), Status::Allowed);
        assert_eq!(SystemStatus { screen_recording_probe: Some(no), ..SystemStatus::default() }.screen_recording(), Status::NotAllowed);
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
    use crate::device_tools::service::{CalendarState, DesktopState, ScreenState};

    fn snapshot(availability: Availability) -> Snapshot {
        Snapshot {
            availability,
            server_label: "Studio Mac (pin aabbccdd)".into(),
            switches: vec![(Group::Commands, false), (Group::Notifications, false), (Group::Screen, false), (Group::Connections, false), (Group::Desktop, false), (Group::Calendar, false)],
            channel: ChannelStatus::Connected,
            public_certificate: false,
            rows: Vec::new(),
            screen: ScreenState { unavailable: None, permission: ScreenPermission::Unknown, windows: true },
            desktop: DesktopState { unavailable: None, permission: ScreenPermission::Unknown },
            calendar: CalendarState { unavailable: None, calendars: Access::Allowed, reminders: Access::Allowed },
        }
    }

    fn commands(section: &ToolsSection) -> &GroupBlock {
        &section.groups[0]
    }

    #[test]
    fn a_server_on_another_computer_shows_one_block_for_each_group_with_its_toggle_and_help() {
        let section = tools_section(&snapshot(Availability::Available), Kind::Mac);
        assert_eq!(section.groups.iter().map(|g| (g.group, g.title)).collect::<Vec<_>>(), [(Group::Commands, "Commands and files"), (Group::Notifications, "Notifications"), (Group::Screen, "Screen"), (Group::Connections, "Connections on this computer"), (Group::Desktop, "Desktop control"), (Group::Calendar, "Calendar and Reminders")]);
        let toggle = commands(&section).toggle.clone().unwrap();
        assert_eq!(toggle.label, "Let agents on Studio Mac (pin aabbccdd) run commands and change files on this computer");
        assert!(!toggle.on);
        let help = &commands(&section).help[0];
        assert!(help.contains("Off until you turn it on here") && help.contains("no approval for each one") && help.contains("Telegram"));
        let notifications = &section.groups[1];
        assert_eq!(notifications.toggle.clone().unwrap().label, "Let agents on Studio Mac (pin aabbccdd) show notifications on this computer");
        assert_eq!(notifications.help, ["With this on, agents on this server can show a notification here with any title and text, with no approval. Each one ends with a line that names the server. It is off until you turn it on here."]);
        let screen = &section.groups[2];
        assert_eq!(screen.toggle.clone().unwrap().label, "Let agents on Studio Mac (pin aabbccdd) see this computer's screen");
        assert_eq!(screen.help, [SCREEN_HELP]);
        assert!(SCREEN_HELP.contains("at any time, with no approval") && SCREEN_HELP.contains("passwords and messages") && SCREEN_HELP.contains("off until you turn it on here"));
        let connections = &section.groups[3];
        assert_eq!(connections.title, "Connections on this computer");
        assert_eq!(connections.toggle.clone().unwrap().label, "Let agents on Studio Mac (pin aabbccdd) use the connections on this computer");
        assert!(!connections.toggle.clone().unwrap().on);
        assert_eq!(connections.help.len(), 1);
        for phrase in ["Settings, Connections, On this computer", "any arguments", "no approval", "run here as you", "off until you turn it on here"] {
            assert!(connections.help[0].contains(phrase), "{phrase}");
        }
        assert_eq!(section.channel.public_certificate, None);
        assert_eq!(section.channel.notes, ["Connected to Studio Mac (pin aabbccdd)."]);
    }

    #[test]
    fn the_screen_block_says_when_macos_has_not_allowed_it_and_why_a_computer_cannot_take_a_picture() {
        let mut shown = snapshot(Availability::Available);
        shown.screen.permission = ScreenPermission::NotAllowed;
        let block = &tools_section(&shown, Kind::Mac).groups[2];
        assert!(block.toggle.is_some());
        assert_eq!(block.help, [SCREEN_HELP, SCREEN_NOT_ALLOWED_HELP]);
        // No portal: the block shows the reason and has no toggle.
        shown.screen = ScreenState { unavailable: Some("This computer runs Wayland and no desktop portal answered.\u{202E}".into()), permission: ScreenPermission::Unknown, windows: false };
        let block = &tools_section(&shown, Kind::Mac).groups[2];
        assert_eq!((block.toggle.clone(), block.help.clone()), (None, vec!["This computer runs Wayland and no desktop portal answered.".to_string()]));
        // The other blocks keep their toggles.
        assert!(tools_section(&shown, Kind::Mac).groups[0].toggle.is_some());
        // With the switch on offer, a Linux session adds a line about what works there. The other systems add none.
        shown.desktop = DesktopState { unavailable: None, permission: ScreenPermission::Unknown };
        assert_eq!(tools_section(&shown, Kind::LinuxX11).groups[4].help, [DESKTOP_HELP, DESKTOP_LINUX_X11_HELP]);
        assert_eq!(tools_section(&shown, Kind::LinuxWayland).groups[4].help, [DESKTOP_HELP, DESKTOP_LINUX_WAYLAND_HELP]);
        assert_eq!(tools_section(&shown, Kind::Windows).groups[4].help, [DESKTOP_HELP]);
        assert!(DESKTOP_LINUX_WAYLAND_HELP.contains("Remote Desktop") && DESKTOP_LINUX_WAYLAND_HELP.contains("Clicks and scrolling are not available"));
        assert!(DESKTOP_LINUX_X11_HELP.contains("X11"));
        // No server: no help at all.
        shown.availability = Availability::NoServer;
        assert!(tools_section(&shown, Kind::Mac).groups[2].help.is_empty());
    }

    #[test]
    fn the_desktop_control_block_has_its_toggle_help_and_the_macos_and_linux_variants() {
        let mut shown = snapshot(Availability::Available);
        let block = &tools_section(&shown, Kind::Mac).groups[4];
        assert_eq!((block.group, block.title), (Group::Desktop, "Desktop control"));
        assert_eq!(block.toggle.clone().unwrap().label, "Let agents on Studio Mac (pin aabbccdd) read and operate the apps on this computer");
        assert_eq!(block.help, [DESKTOP_HELP]);
        for phrase in ["at any time and with no approval", "act as you in any app", "open a terminal and type commands", "ironpet's own windows are left out", "off until you turn it on here"] {
            assert!(DESKTOP_HELP.to_lowercase().contains(&phrase.to_lowercase()), "{phrase}");
        }
        // macOS has not allowed it: a second help line.
        shown.desktop.permission = ScreenPermission::NotAllowed;
        let block = &tools_section(&shown, Kind::Mac).groups[4];
        assert!(block.toggle.is_some());
        assert_eq!(block.help, [DESKTOP_HELP, DESKTOP_NOT_ALLOWED_HELP]);
        assert!(DESKTOP_NOT_ALLOWED_HELP.contains("Turning this on asks macOS") && DESKTOP_NOT_ALLOWED_HELP.contains("Privacy & Security, Accessibility"));
        // Linux: the reason, and no toggle. The other blocks keep theirs.
        shown.desktop = DesktopState { unavailable: Some("This session has no accessibility bus, so ironpet cannot read or operate other apps.\u{202E}".into()), permission: ScreenPermission::Unknown };
        let section = tools_section(&shown, Kind::LinuxX11);
        assert_eq!((section.groups[4].toggle.clone(), section.groups[4].help.clone()), (None, vec!["This session has no accessibility bus, so ironpet cannot read or operate other apps.".to_string()]));
        assert!(section.groups[0].toggle.is_some());
        // No server: no help at all.
        shown.availability = Availability::NoServer;
        assert!(tools_section(&shown, Kind::Mac).groups[4].help.is_empty());
    }

    #[test]
    fn the_mac_page_says_that_desktop_control_needs_accessibility_too() {
        let page = page(Kind::Mac, &Held { microphone: Status::Unknown, accessibility: Status::NotAllowed, screen_recording: Status::Unknown, calendars: Status::Unknown, reminders: Status::Unknown });
        assert!(page.notes.contains(&DESKTOP_NOTE) && DESKTOP_NOTE.contains("Accessibility"));
        assert!(page.rows.iter().any(|r| r.label == "Accessibility" && r.status == Some(Status::NotAllowed)));
    }

    #[test]
    fn the_calendar_block_has_its_toggle_and_help_says_what_macos_has_not_allowed_and_is_left_out_where_there_is_none() {
        let mut shown = snapshot(Availability::Available);
        let block = tools_section(&shown, Kind::Mac).groups.pop().unwrap();
        assert_eq!((block.group, block.title), (Group::Calendar, "Calendar and Reminders"));
        assert_eq!(block.toggle.unwrap().label, "Let agents on Studio Mac (pin aabbccdd) read and add to Calendar and Reminders on this computer");
        assert_eq!(block.help, [CALENDAR_HELP]);
        assert!(CALENDAR_HELP.contains("no approval") && CALENDAR_HELP.contains("cannot edit or delete") && CALENDAR_HELP.contains("data"));
        // One app not allowed is enough to add the steps.
        shown.calendar.reminders = Access::Denied;
        assert_eq!(tools_section(&shown, Kind::Mac).groups.pop().unwrap().help, [CALENDAR_HELP, CALENDAR_NOT_ALLOWED_HELP]);
        assert!(CALENDAR_NOT_ALLOWED_HELP.contains("terminal app") && CALENDAR_NOT_ALLOWED_HELP.contains("Calendars and Reminders"));
        // Windows and Linux have no source: no block at all.
        shown.calendar = CalendarState { unavailable: Some("This computer has no Calendar and Reminders for ironpet to use.".into()), ..CalendarState::default() };
        let groups: Vec<Group> = tools_section(&shown, Kind::Mac).groups.iter().map(|g| g.group).collect();
        assert_eq!(groups, [Group::Commands, Group::Notifications, Group::Screen, Group::Connections, Group::Desktop]);
        // No server: no help.
        shown.calendar = CalendarState::default();
        shown.availability = Availability::NoServer;
        assert!(tools_section(&shown, Kind::Mac).groups.pop().unwrap().help.is_empty());
    }

    #[test]
    fn each_toggle_shows_its_own_switch() {
        let mut shown = snapshot(Availability::Available);
        let ons = |s: &ToolsSection| s.groups.iter().map(|g| g.toggle.clone().unwrap().on).collect::<Vec<_>>();
        shown.switches = vec![(Group::Commands, false), (Group::Notifications, true), (Group::Screen, false), (Group::Connections, false), (Group::Desktop, true), (Group::Calendar, false)];
        assert_eq!(ons(&tools_section(&shown, Kind::Mac)), [false, true, false, false, true, false]);
        shown.switches = vec![(Group::Commands, true), (Group::Notifications, false), (Group::Screen, true), (Group::Connections, false), (Group::Desktop, false), (Group::Calendar, true)];
        assert_eq!(ons(&tools_section(&shown, Kind::Mac)), [true, false, true, false, false, true]);
        shown.switches = vec![(Group::Commands, false), (Group::Notifications, false), (Group::Screen, false), (Group::Connections, true), (Group::Desktop, false), (Group::Calendar, false)];
        assert_eq!(ons(&tools_section(&shown, Kind::Mac)), [false, false, false, true, false, false]);
    }

    #[test]
    fn the_lapsed_address_sentence_shows_for_a_pairing_that_is_not_pinned_only() {
        let mut open = snapshot(Availability::Available);
        open.public_certificate = true;
        assert_eq!(tools_section(&open, Kind::Mac).channel.public_certificate, Some(PUBLIC_CERTIFICATE_SENTENCE));
        assert!(PUBLIC_CERTIFICATE_SENTENCE.contains("later gets a valid certificate for that address"));
        open.public_certificate = false;
        assert_eq!(tools_section(&open, Kind::Mac).channel.public_certificate, None);
    }

    #[test]
    fn without_a_channel_to_offer_no_toggle_shows_and_the_channel_block_says_why() {
        for (availability, note) in [
            (Availability::NoServer, NO_SERVER_NOTE),
            (Availability::NotAllowed, NOT_ALLOWED_NOTE),
        ] {
            let section = tools_section(&snapshot(availability), Kind::Mac);
            assert!(section.groups.iter().all(|g| g.toggle.is_none() && g.help.is_empty()));
            assert_eq!(section.groups.len(), Group::ALL.len(), "the blocks stay, with their titles");
            assert_eq!(section.channel.notes, [note]);
        }
        let checking = tools_section(&snapshot(Availability::Checking), Kind::Mac);
        assert!(checking.groups.iter().all(|g| g.toggle.is_some()));
        assert_eq!(checking.channel.notes, [CHECKING_NOTE]);
    }

    #[test]
    fn a_server_on_this_computer_shows_switches_for_the_groups_the_app_runs_only() {
        let section = tools_section(&snapshot(Availability::SameComputer), Kind::Mac);
        let shown: Vec<_> = section.groups.iter().filter(|g| g.toggle.is_some()).map(|g| g.group).collect();
        assert_eq!(shown, Group::same_computer(crate::setup::Platform::current()));
        assert!(section.groups.iter().filter(|g| g.toggle.is_none()).all(|g| g.help.is_empty()));
        assert_eq!(section.channel.notes, [SAME_COMPUTER_NOTE]);
    }

    #[test]
    fn a_takeover_with_4001_says_another_connection_took_the_channel() {
        let mut taken = snapshot(Availability::Available);
        taken.channel = ChannelStatus::Replaced;
        let section = tools_section(&taken, Kind::Mac);
        assert!(section.channel.notes.iter().any(|n| n.starts_with("Another connection took this computer's tool channel")), "{:?}", section.channel.notes);
        taken.channel = ChannelStatus::Down("The connection broke.".into());
        assert!(tools_section(&taken, Kind::Mac).channel.notes.contains(&"Not connected: The connection broke.".to_string()));
    }

    #[test]
    fn hostile_names_in_the_log_are_cleaned_and_cut_on_the_page() {
        let mut shown = snapshot(Availability::Available);
        let hostile = format!("evil\n\u{202E}agent{}", "x".repeat(10_000));
        // A row as another program could have written it into the file.
        let mut row = Row::new(5, "Studio Mac (pin aabbccdd)", "claude", "shell_run").with_command("ls", "/tmp").with_run_id("r");
        row.agent = hostile.clone();
        row.command = Some(hostile.clone());
        let mut notify = Row::new(6, "Studio Mac (pin aabbccdd)", "claude", "notify");
        notify.detail = Some(hostile);
        shown.rows = vec![notify, row];
        let log = tools_section(&shown, Kind::Mac).channel.log;
        for line in &log {
            assert!(!line.source.contains('\n') && !line.source.contains('\u{202E}') && line.source.chars().count() <= 200, "{}", line.source);
            assert!(!line.summary.contains('\u{202E}') && !line.summary.contains('\n') && line.summary.chars().count() <= 200);
        }
        assert!(log[0].summary.starts_with("notify evil"));
        assert!(log[1].source.contains("(reported by the server)") || log[1].source.ends_with('\u{2026}'));
    }

    #[test]
    fn the_log_shows_the_last_20_rows_of_all_groups_newest_first_with_exit_codes_titles_and_refusals() {
        let mut shown = snapshot(Availability::Available);
        let mut rows = Vec::new();
        for n in (0..25).rev() {
            let mut row = Row::new(n, "Studio", "claude", "shell_run").with_command("make", "/work").with_run_id("r");
            row.exit_code = Some(2);
            rows.push(row);
        }
        rows[1] = Row::new(23, "Studio", "claude", "files_write").with_path("/etc/x").refused("off");
        rows[2] = Row::new(22, "Studio", "claude", "notify").with_detail("Build done");
        rows[3] = Row::new(21, "Studio", "claude", "notify").with_detail("Hidden").refused("Notifications is off");
        shown.rows = rows;
        let log = tools_section(&shown, Kind::Mac).channel.log;
        assert_eq!(log.len(), 20);
        assert_eq!(log[0].at, 24);
        assert_eq!(log[0].summary, "ran make in /work (exit 2)");
        assert_eq!(log[1].summary, "files_write /etc/x (refused or failed)");
        assert!(!log[1].ok);
        assert_eq!(log[2].summary, "notify Build done");
        assert_eq!(log[3].summary, "notify Hidden (refused or failed)");
        assert_eq!(log[0].source, "claude (reported by the server), Studio");
    }
}
