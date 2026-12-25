//! The global hotkey that opens the chat: its default, and parsing the text a person writes to change it.

/// Pressed anywhere, this opens the chat window. Written as the setting reads it.
pub const DEFAULT_HOTKEY: &str = "Ctrl+Alt+Space";

/// A key combination, with the key named as a W3C `KeyboardEvent.code` (`KeyA`, `Digit1`, `F5`, `Space`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Hotkey {
    pub ctrl: bool,
    pub alt: bool,
    pub shift: bool,
    /// The Windows key, or Command on a Mac.
    pub meta: bool,
    pub code: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HotkeyError {
    Empty,
    /// A combination needs one key besides the modifiers.
    NoKey,
    TwoKeys(String, String),
    UnknownKey(String),
    /// A bare key would stop that key working in every other app.
    NoModifier,
}

impl std::fmt::Display for HotkeyError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Empty => write!(f, "the hotkey is empty"),
            Self::NoKey => write!(f, "the hotkey names no key, only modifiers"),
            Self::TwoKeys(a, b) => write!(f, "the hotkey names two keys, {a} and {b}"),
            Self::UnknownKey(k) => write!(f, "the hotkey names an unknown key, {k}"),
            Self::NoModifier => write!(
                f,
                "the hotkey needs Ctrl, Alt, Shift or Win with the key, or it would take that key from every app"
            ),
        }
    }
}

impl std::error::Error for HotkeyError {}

impl Hotkey {
    /// Parses `Ctrl+Alt+Space`. Case and spaces around `+` do not matter. Modifiers are `Ctrl`/`Control`, `Alt`/`Option`,
    /// `Shift`, and `Win`/`Super`/`Meta`/`Cmd`/`Command`. Keys are letters, digits, `F1` to `F24` and a few named keys.
    pub fn parse(text: &str) -> Result<Self, HotkeyError> {
        let text = text.trim();
        if text.is_empty() {
            return Err(HotkeyError::Empty);
        }
        let mut hotkey = Hotkey {
            ctrl: false,
            alt: false,
            shift: false,
            meta: false,
            code: String::new(),
        };
        for part in text.split('+').map(str::trim) {
            match part.to_ascii_lowercase().as_str() {
                "ctrl" | "control" => hotkey.ctrl = true,
                "alt" | "option" => hotkey.alt = true,
                "shift" => hotkey.shift = true,
                "win" | "super" | "meta" | "cmd" | "command" => hotkey.meta = true,
                _ => {
                    let code =
                        key_code(part).ok_or_else(|| HotkeyError::UnknownKey(part.into()))?;
                    if !hotkey.code.is_empty() {
                        return Err(HotkeyError::TwoKeys(hotkey.code, code));
                    }
                    hotkey.code = code;
                }
            }
        }
        if hotkey.code.is_empty() {
            return Err(HotkeyError::NoKey);
        }
        if !(hotkey.ctrl || hotkey.alt || hotkey.shift || hotkey.meta) {
            return Err(HotkeyError::NoModifier);
        }
        Ok(hotkey)
    }

    pub fn default_hotkey() -> Self {
        Self::parse(DEFAULT_HOTKEY).expect("the default hotkey parses")
    }
}

/// The hotkey from a setting: the default when there is none, no hotkey when the text is empty (off), and the default with a message
/// when the text does not parse.
pub fn hotkey_from_setting(setting: Option<&str>) -> (Option<Hotkey>, Option<String>) {
    match setting {
        None => (Some(Hotkey::default_hotkey()), None),
        Some(text) if text.trim().is_empty() => (None, None),
        Some(text) => match Hotkey::parse(text) {
            Ok(hotkey) => (Some(hotkey), None),
            Err(e) => (
                Some(Hotkey::default_hotkey()),
                Some(format!("{e}. Using {DEFAULT_HOTKEY}.")),
            ),
        },
    }
}

fn key_code(name: &str) -> Option<String> {
    let lower = name.to_ascii_lowercase();
    let mut chars = lower.chars();
    if let (Some(c), None) = (chars.next(), chars.next()) {
        if c.is_ascii_lowercase() {
            return Some(format!("Key{}", c.to_ascii_uppercase()));
        }
        if c.is_ascii_digit() {
            return Some(format!("Digit{c}"));
        }
    }
    if let Some(n) = lower.strip_prefix('f').and_then(|n| n.parse::<u8>().ok()) {
        if (1..=24).contains(&n) {
            return Some(format!("F{n}"));
        }
    }
    let named = match lower.as_str() {
        "space" => "Space",
        "enter" | "return" => "Enter",
        "tab" => "Tab",
        "esc" | "escape" => "Escape",
        "backspace" => "Backspace",
        "insert" => "Insert",
        "delete" | "del" => "Delete",
        "home" => "Home",
        "end" => "End",
        "pageup" => "PageUp",
        "pagedown" => "PageDown",
        "up" => "ArrowUp",
        "down" => "ArrowDown",
        "left" => "ArrowLeft",
        "right" => "ArrowRight",
        _ => return None,
    };
    Some(named.into())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parsed(text: &str) -> Hotkey {
        Hotkey::parse(text).unwrap()
    }

    #[test]
    fn the_default_is_ctrl_alt_space() {
        assert_eq!(
            Hotkey::default_hotkey(),
            Hotkey {
                ctrl: true,
                alt: true,
                shift: false,
                meta: false,
                code: "Space".into()
            }
        );
    }

    #[test]
    fn parses_modifiers_and_keys_in_any_case() {
        let h = parsed(" ctrl + SHIFT + k ");
        assert!(h.ctrl && h.shift && !h.alt && !h.meta);
        assert_eq!(h.code, "KeyK");
        assert_eq!(parsed("Win+1").code, "Digit1");
        assert!(parsed("Super+F12").meta);
        assert_eq!(parsed("Alt+F12").code, "F12");
        assert_eq!(parsed("Ctrl+Option+Cmd+Escape").code, "Escape");
        assert_eq!(parsed("Ctrl+Left").code, "ArrowLeft");
    }

    #[test]
    fn rejects_what_cannot_be_registered() {
        assert_eq!(Hotkey::parse(""), Err(HotkeyError::Empty));
        assert_eq!(Hotkey::parse("Ctrl+Alt"), Err(HotkeyError::NoKey));
        assert_eq!(Hotkey::parse("K"), Err(HotkeyError::NoModifier));
        assert_eq!(Hotkey::parse("F5"), Err(HotkeyError::NoModifier));
        assert_eq!(
            Hotkey::parse("Ctrl+A+B"),
            Err(HotkeyError::TwoKeys("KeyA".into(), "KeyB".into()))
        );
        assert_eq!(
            Hotkey::parse("Ctrl+Banana"),
            Err(HotkeyError::UnknownKey("Banana".into()))
        );
        assert_eq!(
            Hotkey::parse("Ctrl+F25"),
            Err(HotkeyError::UnknownKey("F25".into()))
        );
    }

    #[test]
    fn a_bad_setting_falls_back_to_the_default_with_a_message() {
        let (h, note) = hotkey_from_setting(None);
        assert_eq!(h, Some(Hotkey::default_hotkey()));
        assert_eq!(note, None);

        let (h, note) = hotkey_from_setting(Some("Ctrl+Shift+J"));
        assert_eq!(h.unwrap().code, "KeyJ");
        assert_eq!(note, None);

        // An empty setting is off, with no message.
        assert_eq!(hotkey_from_setting(Some("")), (None, None));
        assert_eq!(hotkey_from_setting(Some("  ")), (None, None));

        let (h, note) = hotkey_from_setting(Some("nonsense"));
        assert_eq!(h, Some(Hotkey::default_hotkey()));
        assert_eq!(
            note.as_deref(),
            Some("the hotkey names an unknown key, nonsense. Using Ctrl+Alt+Space.")
        );
    }
}
