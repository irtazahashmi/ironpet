//! The key that ends a spoken conversation or a reply draft from any app. The Mac app stores it as a shortcut row
//! (`listening.cancelSpokenMessage`, `listening.cancelReplyDraft`, default Esc) in the `shortcuts` map of the settings, and writes it as
//! `"cmd+opt+g"`. The desktop app reads the same rows and asks the system whether the keys are held, so it can end the conversation while
//! another app has the keyboard. This module only parses and maps names. It asks the system nothing.
//!
//! Supported key names: `a` to `z`, `0` to `9`, `f1` to `f12`, `escape`, `return`, `tab`, `space`, `up`, `down`, `left` and `right`.
//! Modifiers: `ctrl`, `opt` (or `alt`), `shift` and `cmd`. A stored key outside this list (punctuation, `section`, `yen`) cannot be
//! watched, and Esc is used instead.

use serde_json::Value;

/// The row of the spoken conversation.
pub const SPOKEN_ID: &str = "listening.cancelSpokenMessage";
/// The row of the reply draft.
pub const REPLY_DRAFT_ID: &str = "listening.cancelReplyDraft";
/// The row that stops the voice agent's task and clears its drawing.
pub const STOP_DESKTOP_AGENT_ID: &str = "listening.stopDesktopAgent";
/// What the rows hold when the settings do not name them.
pub const DEFAULT: &str = "escape";

/// A key and the modifiers that must be held with it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WatchedKey {
    pub ctrl: bool,
    pub opt: bool,
    pub shift: bool,
    pub cmd: bool,
    pub key: &'static str,
}

/// What the row asks for.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Choice {
    /// The row is empty: the shortcut is off, and only the chat window's own Esc ends a conversation.
    Off,
    Key(WatchedKey),
}

impl Default for Choice {
    fn default() -> Self {
        Choice::Key(parse(DEFAULT).expect("the default key parses"))
    }
}

const KEYS: [&str; 52] = [
    "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p", "q", "r", "s", "t", "u", "v", "w", "x", "y", "z", "0", "1",
    "2", "3", "4", "5", "6", "7", "8", "9", "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12", "escape", "return", "tab",
    "space",
];
const ARROWS: [&str; 4] = ["up", "down", "left", "right"];

fn supported(name: &str) -> Option<&'static str> {
    KEYS.iter().chain(ARROWS.iter()).find(|k| **k == name).copied()
}

/// `"cmd+opt+g"` as a watched key. None for text that names no supported key or modifier.
pub fn parse(text: &str) -> Option<WatchedKey> {
    let lower = text.to_lowercase();
    let parts: Vec<&str> = lower.split('+').map(str::trim).collect();
    let (last, mods) = parts.split_last()?;
    let key = supported(last)?;
    let mut watched = WatchedKey { ctrl: false, opt: false, shift: false, cmd: false, key };
    for m in mods {
        match *m {
            "ctrl" | "control" | "\u{2303}" => watched.ctrl = true,
            "opt" | "option" | "alt" | "\u{2325}" => watched.opt = true,
            "shift" | "\u{21e7}" => watched.shift = true,
            "cmd" | "command" | "\u{2318}" => watched.cmd = true,
            _ => return None,
        }
    }
    Some(watched)
}

/// The row `id` of the settings: Esc when unset or when the stored text names a key that cannot be watched, off when it is empty.
pub fn from_settings(settings: &Value, id: &str) -> Choice {
    let stored = settings.get("shortcuts").and_then(|s| s.get(id)).and_then(Value::as_str);
    match stored {
        None => Choice::default(),
        Some(text) if text.trim().is_empty() => Choice::Off,
        Some(text) => parse(text).map(Choice::Key).unwrap_or_default(),
    }
}

/// The macOS virtual key code of a supported key name.
pub fn mac_code(key: &str) -> Option<u16> {
    Some(match key {
        "a" => 0, "s" => 1, "d" => 2, "f" => 3, "h" => 4, "g" => 5, "z" => 6, "x" => 7, "c" => 8, "v" => 9, "b" => 11, "q" => 12, "w" => 13,
        "e" => 14, "r" => 15, "y" => 16, "t" => 17, "1" => 18, "2" => 19, "3" => 20, "4" => 21, "6" => 22, "5" => 23, "9" => 25, "7" => 26,
        "8" => 28, "0" => 29, "o" => 31, "u" => 32, "i" => 34, "p" => 35, "return" => 36, "l" => 37, "j" => 38, "k" => 40, "n" => 45,
        "m" => 46, "tab" => 48, "space" => 49, "escape" => 53, "left" => 123, "right" => 124, "down" => 125, "up" => 126, "f1" => 122,
        "f2" => 120, "f3" => 99, "f4" => 118, "f5" => 96, "f6" => 97, "f7" => 98, "f8" => 100, "f9" => 101, "f10" => 109, "f11" => 103,
        "f12" => 111,
        _ => return None,
    })
}

/// The Windows virtual key code of a supported key name.
pub fn windows_code(key: &str) -> Option<u16> {
    let mut chars = key.chars();
    let first = chars.next()?;
    if chars.next().is_none() {
        return match first {
            'a'..='z' => Some(first.to_ascii_uppercase() as u16),
            '0'..='9' => Some(first as u16),
            _ => None,
        };
    }
    Some(match key {
        "escape" => 0x1B,
        "return" => 0x0D,
        "tab" => 0x09,
        "space" => 0x20,
        "left" => 0x25,
        "up" => 0x26,
        "right" => 0x27,
        "down" => 0x28,
        _ => {
            let n: u16 = key.strip_prefix('f')?.parse().ok()?;
            if !(1..=12).contains(&n) {
                return None;
            }
            0x6F + n
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn key(settings: Value, id: &str) -> Choice {
        from_settings(&settings, id)
    }

    #[test]
    fn a_row_the_settings_do_not_name_is_esc() {
        assert_eq!(key(json!({}), SPOKEN_ID), Choice::Key(parse("escape").unwrap()));
        assert_eq!(key(json!({"shortcuts": {"app.settings": "cmd+,"}}), SPOKEN_ID), Choice::default());
    }

    #[test]
    fn a_stored_non_default_key_is_the_one_watched() {
        let settings = json!({"shortcuts": {"listening.cancelSpokenMessage": "ctrl+opt+g"}});
        let Choice::Key(watched) = key(settings, SPOKEN_ID) else { panic!("a key") };
        assert_eq!(watched, WatchedKey { ctrl: true, opt: true, shift: false, cmd: false, key: "g" });
        assert_eq!(mac_code("g"), Some(5));
        assert_eq!(windows_code("g"), Some(0x47));
    }

    #[test]
    fn rows_are_read_by_their_own_id() {
        let settings = json!({"shortcuts": {"listening.cancelReplyDraft": "f9"}});
        assert_eq!(key(settings.clone(), SPOKEN_ID), Choice::default());
        let Choice::Key(draft) = key(settings, REPLY_DRAFT_ID) else { panic!("a key") };
        assert_eq!(draft.key, "f9");
        assert_eq!(mac_code("f9"), Some(101));
        assert_eq!(windows_code("f9"), Some(0x78));
    }

    #[test]
    fn an_empty_row_turns_the_watch_off() {
        assert_eq!(key(json!({"shortcuts": {"listening.cancelSpokenMessage": ""}}), SPOKEN_ID), Choice::Off);
    }

    #[test]
    fn a_key_that_cannot_be_watched_falls_back_to_esc() {
        for text in ["cmd+section", "cmd+,", "nonsense", "hyper+g"] {
            let settings = json!({"shortcuts": {"listening.cancelSpokenMessage": text}});
            assert_eq!(key(settings, SPOKEN_ID), Choice::default(), "{text}");
        }
    }

    #[test]
    fn every_supported_name_has_a_code_on_both_systems() {
        for name in KEYS.iter().chain(ARROWS.iter()) {
            assert!(mac_code(name).is_some(), "mac {name}");
            assert!(windows_code(name).is_some(), "windows {name}");
        }
    }
}
