//! The global shortcuts of the Voice and Meetings pages: the voice note, dictation into any app, the spoken message and the meeting's
//! Start or stop. Each is a combination the
//! person types, kept in the desktop app's own settings because a shortcut belongs to the computer that registers it. This module
//! decides the defaults, which settings field holds which shortcut, and refuses a combination another action already uses, as the
//! Mac does.

use crate::desktop_settings::DesktopSettings;
use crate::hotkey::{Hotkey, DEFAULT_HOTKEY};

/// The shortcuts of the Voice page.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Shortcut {
    /// Starts and stops a voice note in the chat (held, or pressed twice, as Hold to talk says).
    Voice,
    /// Types what you say into the app that has the cursor.
    Dictation,
    /// Records one spoken message and sends it to the chat.
    Spoken,
    /// The Meetings page's Start or stop. Off until the person sets one.
    Meeting,
}

impl Shortcut {
    pub const ALL: [Shortcut; 4] = [Shortcut::Voice, Shortcut::Dictation, Shortcut::Spoken, Shortcut::Meeting];

    pub fn title(self) -> &'static str {
        match self {
            Shortcut::Voice => "Voice shortcut",
            Shortcut::Dictation => "Dictation shortcut",
            Shortcut::Spoken => "Spoken message shortcut",
            Shortcut::Meeting => "Start or stop",
        }
    }

    /// The combination until the person picks another. The Mac's defaults with Command written as Ctrl.
    pub fn default_text(self) -> &'static str {
        match self {
            Shortcut::Voice => "Ctrl+Alt+V",
            Shortcut::Dictation => "Ctrl+Shift+Space",
            Shortcut::Spoken => "Ctrl+Alt+M",
            // The Mac sets none, so a combination is never taken from another app until the person picks one.
            Shortcut::Meeting => "",
        }
    }

    /// The saved text: `None` is the default and an empty text is off.
    pub fn saved(self, settings: &DesktopSettings) -> Option<&str> {
        match self {
            Shortcut::Voice => settings.voice_hotkey.as_deref(),
            Shortcut::Dictation => settings.dictation_hotkey.as_deref(),
            Shortcut::Spoken => settings.spoken_hotkey.as_deref(),
            Shortcut::Meeting => settings.meeting_hotkey.as_deref(),
        }
    }

    fn slot(self, settings: &mut DesktopSettings) -> &mut Option<String> {
        match self {
            Shortcut::Voice => &mut settings.voice_hotkey,
            Shortcut::Dictation => &mut settings.dictation_hotkey,
            Shortcut::Spoken => &mut settings.spoken_hotkey,
            Shortcut::Meeting => &mut settings.meeting_hotkey,
        }
    }

    /// What the field shows: the saved text, or the default.
    pub fn text(self, settings: &DesktopSettings) -> String {
        self.saved(settings).unwrap_or(self.default_text()).to_string()
    }

    /// The combination to register, or `None` when the shortcut is off or its text does not parse.
    pub fn hotkey(self, settings: &DesktopSettings) -> Option<Hotkey> {
        let text = self.text(settings);
        if text.trim().is_empty() {
            None
        } else {
            Hotkey::parse(&text).ok()
        }
    }
}

/// The shortcut that is already on `hotkey`, for the message "X is already used for another action".
fn used_by(settings: &DesktopSettings, skip: Option<Shortcut>, hotkey: &Hotkey) -> Option<&'static str> {
    let chat = Hotkey::parse(settings.hotkey.as_deref().unwrap_or(DEFAULT_HOTKEY)).ok();
    if chat.as_ref() == Some(hotkey) {
        return Some("Open chat");
    }
    Shortcut::ALL.into_iter().filter(|s| Some(*s) != skip).find(|s| s.hotkey(settings).as_ref() == Some(hotkey)).map(Shortcut::title)
}

/// Checks and saves the text the person typed for a shortcut. Empty turns it off. A combination that does not parse, or that another
/// action uses, is refused with the line to show, and nothing changes.
pub fn set(settings: &mut DesktopSettings, shortcut: Shortcut, typed: &str) -> Result<(), String> {
    let text = typed.trim();
    if !text.is_empty() {
        let hotkey = Hotkey::parse(text).map_err(|e| format!("{e}."))?;
        if let Some(other) = used_by(settings, Some(shortcut), &hotkey) {
            return Err(format!("{text} is already used for {other}."));
        }
    }
    *shortcut.slot(settings) = Some(text.to_string());
    Ok(())
}

/// Puts the default back.
pub fn reset(settings: &mut DesktopSettings, shortcut: Shortcut) {
    *shortcut.slot(settings) = None;
}

/// Whether this computer reports the Fn key to apps. Windows and Linux keyboards send no event for it, so Use Fn is not offered there.
pub fn has_fn_key_event() -> bool {
    false
}

/// What the dictation row says about Fn.
pub const FN_NOTE: &str = "Use Fn is not available on this computer: Windows and Linux do not report the Fn key to apps.";

/// A press of a registered shortcut, for the window that acts on it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Press {
    pub shortcut: Shortcut,
    /// True when the keys went down, false when they were let go.
    pub down: bool,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_defaults_parse_and_differ_from_each_other_and_from_the_chat_hotkey() {
        let settings = DesktopSettings::default();
        let mut seen = vec![Hotkey::parse(DEFAULT_HOTKEY).unwrap()];
        for shortcut in Shortcut::ALL.into_iter().filter(|s| *s != Shortcut::Meeting) {
            let hotkey = shortcut.hotkey(&settings).expect("a default that parses");
            assert!(!seen.contains(&hotkey), "{shortcut:?} repeats a combination");
            seen.push(hotkey);
        }
    }

    #[test]
    fn typing_saves_empty_turns_off_and_reset_brings_the_default_back() {
        let mut settings = DesktopSettings::default();
        set(&mut settings, Shortcut::Voice, " Ctrl+Shift+F9 ").unwrap();
        assert_eq!(Shortcut::Voice.text(&settings), "Ctrl+Shift+F9");
        set(&mut settings, Shortcut::Voice, "").unwrap();
        assert_eq!(Shortcut::Voice.hotkey(&settings), None);
        reset(&mut settings, Shortcut::Voice);
        assert_eq!(Shortcut::Voice.text(&settings), "Ctrl+Alt+V");
    }

    #[test]
    fn a_combination_in_use_or_without_a_modifier_is_refused_and_changes_nothing() {
        let mut settings = DesktopSettings::default();
        assert_eq!(set(&mut settings, Shortcut::Voice, "ctrl+alt+space"), Err("ctrl+alt+space is already used for Open chat.".into()));
        assert_eq!(set(&mut settings, Shortcut::Voice, "Ctrl+Shift+Space"), Err("Ctrl+Shift+Space is already used for Dictation shortcut.".into()));
        assert!(set(&mut settings, Shortcut::Voice, "V").is_err());
        assert_eq!(settings.voice_hotkey, None);
        // The shortcut's own combination is not a conflict with itself.
        assert!(set(&mut settings, Shortcut::Voice, "Ctrl+Alt+V").is_ok());
    }

    #[test]
    fn start_or_stop_is_off_until_set_and_then_refuses_a_combination_in_use() {
        let mut settings = DesktopSettings::default();
        assert_eq!(Shortcut::Meeting.hotkey(&settings), None);
        assert_eq!(Shortcut::Meeting.text(&settings), "");
        assert_eq!(set(&mut settings, Shortcut::Meeting, "Ctrl+Alt+V"), Err("Ctrl+Alt+V is already used for Voice shortcut.".into()));
        set(&mut settings, Shortcut::Meeting, "Ctrl+Alt+R").unwrap();
        assert_eq!(settings.meeting_hotkey.as_deref(), Some("Ctrl+Alt+R"));
        assert!(Shortcut::Meeting.hotkey(&settings).is_some());
        assert_eq!(set(&mut settings, Shortcut::Voice, "Ctrl+Alt+R"), Err("Ctrl+Alt+R is already used for Start or stop.".into()));
        reset(&mut settings, Shortcut::Meeting);
        assert_eq!(Shortcut::Meeting.hotkey(&settings), None);
    }

    #[test]
    fn this_build_offers_no_fn_key() {
        assert!(!has_fn_key_event());
        assert!(FN_NOTE.contains("Fn"));
    }
}
