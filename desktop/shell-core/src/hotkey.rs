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

    /// The combination a key press makes, for a field that records keys. `key` is the pressed key's name as the window system gives
    /// it (`a`, `1`, `space`, `f5`, `up`, `backspace`), unaffected by Shift or Option. A press of a modifier alone names no key
    /// (`NoKey`), a key with no modifier would take that key from every app (`NoModifier`), and a key this app cannot register is
    /// `UnknownKey`. The caller keeps recording on every error.
    pub fn from_press(key: &str, ctrl: bool, alt: bool, shift: bool, meta: bool) -> Result<Self, HotkeyError> {
        let modifier_names = ["shift", "control", "ctrl", "alt", "option", "platform", "meta", "super", "cmd", "win", "function", "fn"];
        if modifier_names.contains(&key.to_ascii_lowercase().as_str()) {
            return Err(HotkeyError::NoKey);
        }
        let code = key_code(key).ok_or_else(|| HotkeyError::UnknownKey(key.into()))?;
        if !(ctrl || alt || shift || meta) {
            return Err(HotkeyError::NoModifier);
        }
        Ok(Hotkey { ctrl, alt, shift, meta, code })
    }

    /// The text that is saved, which `parse` reads back: `Ctrl+Alt+Space`. The Windows key is `Win`, Command is `Cmd`.
    pub fn text(&self, names: KeyNames) -> String {
        let mut parts: Vec<&str> = Vec::new();
        if self.ctrl {
            parts.push("Ctrl");
        }
        if self.alt {
            parts.push("Alt");
        }
        if self.shift {
            parts.push("Shift");
        }
        if self.meta {
            parts.push(if names == KeyNames::Mac { "Cmd" } else { "Win" });
        }
        let key = self.key_text();
        parts.push(&key);
        parts.join("+")
    }

    /// The name `parse` reads for the key: `K`, `1`, `F5`, `Space`, `Up`.
    fn key_text(&self) -> String {
        match self.code.as_str() {
            "ArrowUp" => "Up".into(),
            "ArrowDown" => "Down".into(),
            "ArrowLeft" => "Left".into(),
            "ArrowRight" => "Right".into(),
            code => code.strip_prefix("Key").or_else(|| code.strip_prefix("Digit")).unwrap_or(code).to_string(),
        }
    }

    /// How the system writes the combination. On a Mac that is the Mac app's `Shortcut.display`: the modifier symbols in the order
    /// control, option, shift, command, then the key (the symbol for option and "Space"). Elsewhere it is the names joined with `+`
    /// (`Alt+Space`).
    pub fn display(&self, names: KeyNames) -> String {
        if names == KeyNames::Mac {
            let key = match self.code.as_str() {
                "Enter" => "\u{21A9}".to_string(),
                "Tab" => "\u{21E5}".to_string(),
                "Escape" => "Esc".to_string(),
                "ArrowUp" => "\u{2191}".to_string(),
                "ArrowDown" => "\u{2193}".to_string(),
                "ArrowLeft" => "\u{2190}".to_string(),
                "ArrowRight" => "\u{2192}".to_string(),
                _ => self.key_text(),
            };
            let mut out = String::new();
            for (on, symbol) in [(self.ctrl, '\u{2303}'), (self.alt, '\u{2325}'), (self.shift, '\u{21E7}'), (self.meta, '\u{2318}')] {
                if on {
                    out.push(symbol);
                }
            }
            out.push_str(&key);
            return out;
        }
        let mut parts: Vec<String> = Vec::new();
        for (on, name) in [(self.ctrl, "Ctrl"), (self.alt, "Alt"), (self.shift, "Shift"), (self.meta, if names == KeyNames::Windows { "Win" } else { "Super" })] {
            if on {
                parts.push(name.into());
            }
        }
        parts.push(self.key_text());
        parts.join("+")
    }
}

/// Which system's key names a combination is written with.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyNames {
    Mac,
    Windows,
    Linux,
}

impl KeyNames {
    pub fn current() -> Self {
        if cfg!(target_os = "macos") {
            Self::Mac
        } else if cfg!(windows) {
            Self::Windows
        } else {
            Self::Linux
        }
    }
}

/// The text of a saved combination as this system writes it. A text that is not a combination shows as it is.
pub fn display_text(saved: &str, names: KeyNames) -> String {
    Hotkey::parse(saved).map_or_else(|_| saved.to_string(), |h| h.display(names))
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

    fn press(key: &str, mods: &str) -> Result<Hotkey, HotkeyError> {
        Hotkey::from_press(key, mods.contains('c'), mods.contains('a'), mods.contains('s'), mods.contains('m'))
    }

    #[test]
    fn a_key_press_with_a_modifier_is_a_combination_and_the_saved_text_parses_back() {
        let h = press("space", "a").unwrap();
        assert_eq!(h, Hotkey { ctrl: false, alt: true, shift: false, meta: false, code: "Space".into() });
        for (key, mods) in [("a", "ca"), ("1", "s"), ("f5", "c"), ("up", "cm"), ("backspace", "a"), ("enter", "s"), ("pagedown", "ca")] {
            let h = press(key, mods).unwrap();
            for names in [KeyNames::Mac, KeyNames::Windows, KeyNames::Linux] {
                assert_eq!(Hotkey::parse(&h.text(names)).unwrap(), h, "{key} {mods} as {names:?}: {}", h.text(names));
            }
        }
        assert_eq!(press("k", "cas").unwrap().text(KeyNames::Windows), "Ctrl+Alt+Shift+K");
        assert_eq!(press("k", "m").unwrap().text(KeyNames::Mac), "Cmd+K");
        assert_eq!(press("k", "m").unwrap().text(KeyNames::Windows), "Win+K");
    }

    #[test]
    fn a_key_with_no_modifier_is_not_a_shortcut_and_a_modifier_alone_names_no_key() {
        assert_eq!(press("k", ""), Err(HotkeyError::NoModifier));
        assert_eq!(press("f5", ""), Err(HotkeyError::NoModifier));
        assert_eq!(press("space", ""), Err(HotkeyError::NoModifier));
        assert_eq!(press("shift", "s"), Err(HotkeyError::NoKey));
        assert_eq!(press("alt", "a"), Err(HotkeyError::NoKey));
        assert_eq!(press("platform", "m"), Err(HotkeyError::NoKey));
        assert_eq!(press("capslock", "c"), Err(HotkeyError::UnknownKey("capslock".into())));
    }

    #[test]
    fn the_display_text_is_the_macs_symbols_on_a_mac_and_names_elsewhere() {
        let alt_space = press("space", "a").unwrap();
        assert_eq!(alt_space.display(KeyNames::Mac), "\u{2325}Space");
        assert_eq!(alt_space.display(KeyNames::Windows), "Alt+Space");
        assert_eq!(alt_space.display(KeyNames::Linux), "Alt+Space");
        let all = press("g", "casm").unwrap();
        assert_eq!(all.display(KeyNames::Mac), "\u{2303}\u{2325}\u{21E7}\u{2318}G", "control, option, shift, command, as the Mac");
        assert_eq!(all.display(KeyNames::Windows), "Ctrl+Alt+Shift+Win+G");
        assert_eq!(all.display(KeyNames::Linux), "Ctrl+Alt+Shift+Super+G");
        assert_eq!(press("up", "c").unwrap().display(KeyNames::Mac), "\u{2303}\u{2191}");
        assert_eq!(press("f12", "m").unwrap().display(KeyNames::Mac), "\u{2318}F12");
        assert_eq!(display_text("Ctrl+Alt+Space", KeyNames::Mac), "\u{2303}\u{2325}Space");
        assert_eq!(display_text("Ctrl+Alt+Space", KeyNames::Windows), "Ctrl+Alt+Space");
        assert_eq!(display_text("not a key", KeyNames::Mac), "not a key");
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
