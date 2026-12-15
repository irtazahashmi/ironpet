//! What the host can do. `GET /v1/settings` carries `host: {memory, journal, screen, meeting_recording, desktop_control}`: the Windows and Linux host has
//! no screen capture or meeting recording, and a route that needs one answers 503 "... is not available on this host". This module says
//! which control of Settings can be used and, for one that cannot, the line that takes its place. No GUI code.

use serde_json::Value;

/// The part of every 503 message that says the host lacks something.
pub const UNAVAILABLE_PHRASE: &str = "not available on this host";

/// Whether a message of the host is the 503 "... is not available on this host".
pub fn is_unavailable(message: &str) -> bool {
    message.to_lowercase().contains(UNAVAILABLE_PHRASE)
}

/// A control, or a status line, whose part may be missing on the host.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Control {
    MemoryExport,
    MemoryForget,
    JournalDelete,
    /// The screen capture status, pause and permission lines the Mac shows.
    ScreenStatus,
    ScreenDeleteCaptures,
    /// The meeting recording status, the speaker list and the kept recordings the Mac shows.
    MeetingStatus,
    /// The list of actions agents took in other apps, under Desktop control.
    DesktopLog,
}

/// Which parts the host has. A host that does not say (an older one) is taken to have all of them.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HostParts {
    pub memory: bool,
    pub journal: bool,
    pub screen: bool,
    pub meeting_recording: bool,
    pub desktop_control: bool,
}

impl Default for HostParts {
    fn default() -> Self {
        Self { memory: true, journal: true, screen: true, meeting_recording: true, desktop_control: true }
    }
}

impl HostParts {
    /// Reads the `host` object of the settings answer. A part it does not name counts as there.
    pub fn from_settings(settings: &Value) -> Self {
        let flag = |name: &str| {
            settings.get("host").and_then(|h| h.get(name)).and_then(Value::as_bool).unwrap_or(true)
        };
        Self {
            memory: flag("memory"),
            journal: flag("journal"),
            screen: flag("screen"),
            meeting_recording: flag("meeting_recording"),
            desktop_control: flag("desktop_control"),
        }
    }

    /// Whether the control can be used on this host. A switch that only saves a setting is always usable and is not here.
    pub fn enabled(&self, control: Control) -> bool {
        match control {
            Control::MemoryExport | Control::MemoryForget => self.memory,
            Control::JournalDelete => self.journal,
            Control::ScreenStatus | Control::ScreenDeleteCaptures => self.screen,
            Control::MeetingStatus => self.meeting_recording,
            Control::DesktopLog => self.desktop_control,
        }
    }

    /// The line that takes the control's place when it cannot be used.
    pub fn reason(&self, control: Control) -> Option<&'static str> {
        if self.enabled(control) {
            return None;
        }
        Some(match control {
            Control::MemoryExport | Control::MemoryForget => "Memory is not available on this host.",
            Control::JournalDelete => "The journal is not available on this host.",
            Control::ScreenStatus | Control::ScreenDeleteCaptures => "Screen capture is not available on this host.",
            Control::MeetingStatus => "Meeting recording is not available on this host.",
            Control::DesktopLog => "Desktop control is not available on this host.",
        })
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    #[test]
    fn a_host_that_says_nothing_has_every_part() {
        assert_eq!(HostParts::from_settings(&json!({})), HostParts::default());
        assert_eq!(HostParts::from_settings(&Value::Null), HostParts::default());
        assert!(HostParts::default().reason(Control::ScreenStatus).is_none());
    }

    #[test]
    fn a_host_without_capture_disables_the_screen_and_meeting_controls_only() {
        let parts = HostParts::from_settings(&json!({
            "host": {"memory": true, "journal": true, "screen": false, "meeting_recording": false}
        }));
        for control in [Control::ScreenStatus, Control::ScreenDeleteCaptures, Control::MeetingStatus] {
            assert!(!parts.enabled(control), "{control:?}");
            assert!(is_unavailable(parts.reason(control).unwrap()));
        }
        for control in [Control::MemoryExport, Control::MemoryForget, Control::JournalDelete] {
            assert!(parts.enabled(control), "{control:?}");
            assert_eq!(parts.reason(control), None);
        }
        assert_eq!(parts.reason(Control::MeetingStatus), Some("Meeting recording is not available on this host."));
    }

    #[test]
    fn desktop_control_is_read_on_its_own_and_a_host_that_does_not_say_has_it() {
        let parts = HostParts::from_settings(&json!({"host": {"screen": true, "desktop_control": false}}));
        assert_eq!(parts.reason(Control::DesktopLog), Some("Desktop control is not available on this host."));
        assert!(parts.enabled(Control::ScreenStatus));
        assert!(HostParts::from_settings(&json!({"host": {"screen": true}})).enabled(Control::DesktopLog));
    }

    #[test]
    fn memory_and_the_journal_are_read_on_their_own() {
        let parts = HostParts::from_settings(&json!({"host": {"memory": false, "journal": false}}));
        assert!(!parts.enabled(Control::MemoryForget));
        assert!(!parts.enabled(Control::MemoryExport));
        assert!(!parts.enabled(Control::JournalDelete));
        assert!(parts.enabled(Control::ScreenStatus), "a part the host does not name counts as there");
    }

    #[test]
    fn the_hosts_503_message_is_recognised_in_any_case() {
        assert!(is_unavailable("Screen capture is not available on this host"));
        assert!(is_unavailable("the inbox review is Not Available On This Host."));
        assert!(!is_unavailable("The host is away."));
    }
}
