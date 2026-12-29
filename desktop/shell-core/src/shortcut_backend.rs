//! How global shortcuts are registered on Linux. X11 grabs the key combination. Wayland has no grab, so the shortcuts go through the
//! XDG GlobalShortcuts portal, and where the portal is missing there is no shortcut. This module decides which of the three applies,
//! writes a combination the way the portal reads it, reads the trigger the portal bound back as text, and says what Settings shows
//! when there is no shortcut. No GUI code and no D-Bus: the app passes in what it found.

use crate::hotkey::Hotkey;
use crate::shortcuts::Shortcut;

/// The kind of desktop session the app runs in.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Session {
    X11,
    Wayland,
    /// No display variable names a session, as over SSH or in a container.
    Unknown,
}

impl Session {
    /// Reads the session from `XDG_SESSION_TYPE`, `WAYLAND_DISPLAY` and `DISPLAY`. An explicit session type wins. Without one,
    /// a Wayland display means Wayland, because XWayland sets `DISPLAY` inside a Wayland session too.
    pub fn from_env(session_type: Option<&str>, wayland_display: Option<&str>, x11_display: Option<&str>) -> Self {
        let set = |v: Option<&str>| v.is_some_and(|v| !v.trim().is_empty());
        match session_type.map(|t| t.trim().to_ascii_lowercase()).as_deref() {
            Some("wayland") => return Session::Wayland,
            Some("x11") => return Session::X11,
            _ => {}
        }
        if set(wayland_display) {
            Session::Wayland
        } else if set(x11_display) {
            Session::X11
        } else {
            Session::Unknown
        }
    }

    /// The session of this process.
    pub fn current() -> Self {
        let get = |name: &str| std::env::var(name).ok();
        Self::from_env(get("XDG_SESSION_TYPE").as_deref(), get("WAYLAND_DISPLAY").as_deref(), get("DISPLAY").as_deref())
    }
}

/// What registers the shortcuts.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Backend {
    /// `global-hotkey` grabs the keys on the X server.
    X11Grab,
    /// The XDG GlobalShortcuts portal binds them.
    Portal,
    /// Nothing can register them on this desktop.
    Unavailable,
}

/// Picks the backend. `portal_offers_shortcuts` is whether the portal answered with the GlobalShortcuts interface. A Wayland session never
/// uses the X11 grab, because it would see keys only while an XWayland window has the focus.
pub fn choose(session: Session, portal_offers_shortcuts: bool) -> Backend {
    match session {
        Session::X11 => Backend::X11Grab,
        Session::Wayland if portal_offers_shortcuts => Backend::Portal,
        Session::Wayland | Session::Unknown => Backend::Unavailable,
    }
}

/// Whether the portal is worth asking about at all: only a Wayland session needs it.
pub fn needs_portal(session: Session) -> bool {
    session == Session::Wayland
}

/// The line Settings shows next to a shortcut that cannot register.
pub const UNAVAILABLE_NOTE: &str = "This shortcut is not available on this desktop.";

/// The line Settings shows next to a shortcut whose combination another app already holds, so the grab was refused.
pub const IN_USE_NOTE: &str = "In use by another app; pick another.";

/// The line for a shortcut under `backend`, or `None` when it works. `bound` is whether the portal accepted this shortcut.
pub fn unavailable_note(backend: Backend, bound: bool) -> Option<&'static str> {
    match backend {
        Backend::X11Grab => None,
        Backend::Portal if bound => None,
        Backend::Portal | Backend::Unavailable => Some(UNAVAILABLE_NOTE),
    }
}

/// The id the portal knows a shortcut by. These ids stay as they are, or binds the desktop already holds would be lost.
pub fn portal_id(shortcut: Shortcut) -> &'static str {
    match shortcut {
        Shortcut::OpenChat => "chat",
        Shortcut::Voice => "voice",
        Shortcut::Dictation => "dictation",
        Shortcut::Spoken => "spoken",
        Shortcut::CaptureWindow => "capture-window",
        Shortcut::CaptureRegion => "capture-region",
        Shortcut::CopyVersion => "copy-version",
        Shortcut::ReplyDraft => "reply-draft",
        Shortcut::Meeting => "meeting",
        Shortcut::DesktopAgent => "desktop-agent",
    }
}

/// The shortcut a portal id names, or `None` for an id this app did not register.
pub fn from_portal_id(id: &str) -> Option<Shortcut> {
    Shortcut::ALL.into_iter().find(|s| portal_id(*s) == id)
}

/// The combination as the portal's preferred trigger: modifiers in capitals, then the XKB name of the key, joined with `+`
/// (`CTRL+ALT+space`). `None` for a key without a name here.
pub fn portal_trigger(hotkey: &Hotkey) -> Option<String> {
    let mut parts = Vec::new();
    if hotkey.ctrl {
        parts.push("CTRL".to_string());
    }
    if hotkey.alt {
        parts.push("ALT".to_string());
    }
    if hotkey.shift {
        parts.push("SHIFT".to_string());
    }
    if hotkey.meta {
        parts.push("LOGO".to_string());
    }
    parts.push(keysym(&hotkey.code)?);
    Some(parts.join("+"))
}

fn keysym(code: &str) -> Option<String> {
    if let Some(letter) = code.strip_prefix("Key").filter(|l| l.len() == 1) {
        return Some(letter.to_ascii_lowercase());
    }
    if let Some(digit) = code.strip_prefix("Digit").filter(|d| d.len() == 1) {
        return Some(digit.to_string());
    }
    if code.strip_prefix('F').and_then(|n| n.parse::<u8>().ok()).is_some_and(|n| (1..=24).contains(&n)) {
        return Some(code.to_string());
    }
    let name = match code {
        "Space" => "space",
        "Enter" => "Return",
        "Tab" => "Tab",
        "Escape" => "Escape",
        "Backspace" => "BackSpace",
        "Insert" => "Insert",
        "Delete" => "Delete",
        "Home" => "Home",
        "End" => "End",
        "PageUp" => "Prior",
        "PageDown" => "Next",
        "ArrowUp" => "Up",
        "ArrowDown" => "Down",
        "ArrowLeft" => "Left",
        "ArrowRight" => "Right",
        _ => return None,
    };
    Some(name.to_string())
}

/// The trigger the portal reports for a bound shortcut, as the chip shows it. Desktops word it as "Press Ctrl+Alt+Space", "Ctrl+Alt+Space"
/// or "CTRL+ALT+space". The text is kept as the desktop wrote it, without a leading "Press ". An empty text means the shortcut has no
/// trigger and gives `None`.
pub fn bound_display(trigger_description: &str) -> Option<String> {
    let text = trigger_description.trim();
    let text = text.strip_prefix("Press ").unwrap_or(text).trim();
    if text.is_empty() {
        None
    } else {
        Some(text.to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_x11_session_grabs_the_keys() {
        let session = Session::from_env(Some("x11"), None, Some(":0"));
        assert_eq!(session, Session::X11);
        assert_eq!(choose(session, false), Backend::X11Grab);
        assert_eq!(choose(session, true), Backend::X11Grab);
    }

    #[test]
    fn a_wayland_session_with_the_portal_uses_the_portal() {
        // XWayland sets DISPLAY inside a Wayland session, and that must not turn it into X11.
        let session = Session::from_env(Some("wayland"), Some("wayland-0"), Some(":0"));
        assert_eq!(session, Session::Wayland);
        assert_eq!(choose(session, true), Backend::Portal);
        assert!(needs_portal(session));
    }

    #[test]
    fn a_wayland_session_never_uses_the_x11_grab() {
        for (type_, wayland, x11) in [(Some("wayland"), Some("wayland-0"), Some(":0")), (None, Some("wayland-0"), Some(":0")), (Some("wayland"), None, Some(":0"))] {
            let session = Session::from_env(type_, wayland, x11);
            assert_eq!(session, Session::Wayland);
            for portal in [false, true] {
                assert_ne!(choose(session, portal), Backend::X11Grab);
            }
        }
        assert_eq!(choose(Session::Wayland, false), Backend::Unavailable);
    }

    #[test]
    fn the_session_is_read_from_the_display_variables_when_no_type_is_set() {
        assert_eq!(Session::from_env(None, None, Some(":0")), Session::X11);
        assert_eq!(Session::from_env(None, Some(""), Some(":0")), Session::X11);
        assert_eq!(Session::from_env(Some("tty"), None, None), Session::Unknown);
        assert_eq!(choose(Session::Unknown, true), Backend::Unavailable);
        assert!(!needs_portal(Session::X11));
    }

    #[test]
    fn a_combination_becomes_a_portal_trigger() {
        let trigger = |text: &str| portal_trigger(&Hotkey::parse(text).unwrap());
        assert_eq!(trigger("Ctrl+Alt+Space").as_deref(), Some("CTRL+ALT+space"));
        assert_eq!(trigger("Ctrl+Shift+V").as_deref(), Some("CTRL+SHIFT+v"));
        assert_eq!(trigger("Win+1").as_deref(), Some("LOGO+1"));
        assert_eq!(trigger("Alt+F12").as_deref(), Some("ALT+F12"));
        assert_eq!(trigger("Ctrl+PageDown").as_deref(), Some("CTRL+Next"));
        assert_eq!(trigger("Ctrl+Left").as_deref(), Some("CTRL+Left"));
    }

    #[test]
    fn a_key_without_a_name_gives_no_trigger() {
        let hotkey = Hotkey { ctrl: true, alt: false, shift: false, meta: false, code: "IntlBackslash".into() };
        assert_eq!(portal_trigger(&hotkey), None);
    }

    #[test]
    fn the_bound_trigger_is_shown_as_the_desktop_wrote_it() {
        assert_eq!(bound_display("Press Ctrl+Alt+Space").as_deref(), Some("Ctrl+Alt+Space"));
        assert_eq!(bound_display("  CTRL+ALT+space ").as_deref(), Some("CTRL+ALT+space"));
        assert_eq!(bound_display("Super+K").as_deref(), Some("Super+K"));
        assert_eq!(bound_display(""), None);
        assert_eq!(bound_display("  "), None);
    }

    #[test]
    fn portal_ids_round_trip_for_every_shortcut() {
        assert_eq!(portal_id(Shortcut::OpenChat), "chat");
        for shortcut in Shortcut::ALL {
            assert_eq!(from_portal_id(portal_id(shortcut)), Some(shortcut));
        }
        assert_eq!(from_portal_id("other"), None);
    }

    #[test]
    fn settings_says_the_shortcut_is_unavailable_unless_something_registered_it() {
        assert_eq!(unavailable_note(Backend::X11Grab, false), None);
        assert_eq!(unavailable_note(Backend::Portal, true), None);
        assert_eq!(unavailable_note(Backend::Portal, false), Some(UNAVAILABLE_NOTE));
        assert_eq!(unavailable_note(Backend::Unavailable, false), Some(UNAVAILABLE_NOTE));
        assert!(UNAVAILABLE_NOTE.contains("not available on this desktop"));
    }
}
