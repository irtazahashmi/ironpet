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
