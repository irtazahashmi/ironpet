//! Key names and modifiers of `desktop_key` and `desktop_click`. The names are the Mac's (`DesktopKeys.swift`), the modifiers follow the
//! system: `cmd`, `shift`, `opt`, `ctrl` on a Mac, `ctrl`, `shift`, `alt`, `win` on Windows. This module turns a name into a key code
//! for each system. It sends nothing.

use crate::setup::Platform;

/// The modifiers held with a key or a click. `cmd` is the Command key and `win` the Windows key.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Modifiers {
    pub cmd: bool,
    pub shift: bool,
    /// Option on a Mac, Alt on Windows.
    pub alt: bool,
    pub ctrl: bool,
    pub win: bool,
}

impl Modifiers {
    pub fn is_empty(&self) -> bool {
        *self == Self::default()
    }

    /// The names in the order a label lists them on `platform`.
    pub fn names(&self, platform: Platform) -> Vec<&'static str> {
        let mut out = Vec::new();
        let mut add = |on: bool, name: &'static str| {
            if on {
                out.push(name);
            }
        };
        match platform {
            Platform::Mac => {
                add(self.cmd, "cmd");
                add(self.shift, "shift");
                add(self.alt, "opt");
                add(self.ctrl, "ctrl");
            }
            _ => {
                add(self.ctrl, "ctrl");
                add(self.shift, "shift");
                add(self.alt, "alt");
                add(self.win, if platform == Platform::Linux { "super" } else { "win" });
            }
        }
        out
    }
}

/// The key itself: a named key, or one character.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Key {
    /// The canonical name: `return`, `tab`, `space`, `delete`, `escape`, `forwarddelete`, `home`, `end`, `pageup`, `pagedown`,
    /// `left`, `right`, `down`, `up`, `f1` to `f12`.
    Named(&'static str),
    /// A letter, a digit or a punctuation mark, lowercase.
    Char(char),
}

/// One key press: the key and the modifiers held with it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KeyStroke {
    pub key: Key,
    pub modifiers: Modifiers,
    /// The name as the log and the result write it: modifiers first, then the key ("cmd+shift+t").
    pub label: String,
}

/// The named keys with their Mac key codes and Windows virtual keys. Aliases map to the first name of their code.
const NAMED: &[(&str, &str, u16, u16)] = &[
    // (name as written, canonical name, macOS key code, Windows virtual key)
    ("return", "return", 36, 0x0D),
    ("enter", "return", 36, 0x0D),
    ("tab", "tab", 48, 0x09),
    ("space", "space", 49, 0x20),
    ("delete", "delete", 51, 0x08),
    ("backspace", "delete", 51, 0x08),
    ("escape", "escape", 53, 0x1B),
    ("esc", "escape", 53, 0x1B),
    ("forwarddelete", "forwarddelete", 117, 0x2E),
    ("home", "home", 115, 0x24),
    ("end", "end", 119, 0x23),
    ("pageup", "pageup", 116, 0x21),
    ("pagedown", "pagedown", 121, 0x22),
    ("left", "left", 123, 0x25),
    ("right", "right", 124, 0x27),
    ("down", "down", 125, 0x28),
    ("up", "up", 126, 0x26),
    ("f1", "f1", 122, 0x70),
    ("f2", "f2", 120, 0x71),
    ("f3", "f3", 99, 0x72),
    ("f4", "f4", 118, 0x73),
    ("f5", "f5", 96, 0x74),
    ("f6", "f6", 97, 0x75),
    ("f7", "f7", 98, 0x76),
    ("f8", "f8", 100, 0x77),
    ("f9", "f9", 101, 0x78),
    ("f10", "f10", 109, 0x79),
    ("f11", "f11", 103, 0x7A),
    ("f12", "f12", 111, 0x7B),
];

/// The Mac key codes of the characters, the keys of an ANSI keyboard (copied from `DesktopKeys.swift`).
const MAC_CHARACTERS: &[(char, u16)] = &[
    ('a', 0), ('s', 1), ('d', 2), ('f', 3), ('h', 4), ('g', 5), ('z', 6), ('x', 7), ('c', 8), ('v', 9), ('b', 11), ('q', 12), ('w', 13), ('e', 14),
    ('r', 15), ('y', 16), ('t', 17), ('1', 18), ('2', 19), ('3', 20), ('4', 21), ('6', 22), ('5', 23), ('=', 24), ('9', 25), ('7', 26), ('-', 27),
    ('8', 28), ('0', 29), (']', 30), ('o', 31), ('u', 32), ('[', 33), ('i', 34), ('p', 35), ('l', 37), ('j', 38), ('\'', 39), ('k', 40), (';', 41),
    ('\\', 42), (',', 43), ('/', 44), ('n', 45), ('m', 46), ('.', 47), ('`', 50),
];

/// The names `desktop_key` lists in its error, without the aliases.
pub fn known_names() -> String {
    let mut names: Vec<&str> = NAMED.iter().filter(|(name, canonical, _, _)| name == canonical).map(|(name, ..)| *name).collect();
    names.sort_unstable();
    format!("letters, digits, punctuation, {}", names.join(", "))
}

/// The modifier names a platform accepts, as the sentence of an error.
fn modifier_help(platform: Platform) -> &'static str {
    match platform {
        Platform::Mac => "Use cmd, shift, opt or ctrl.",
        Platform::Linux => "Use ctrl, shift, alt or super.",
        Platform::Windows => "Use ctrl, shift, alt or win.",
    }
}

/// One modifier name on `platform`, or the error text.
fn modifier(name: &str, platform: Platform) -> Result<&'static str, String> {
    let part = name.trim().to_lowercase();
    let known = match platform {
        Platform::Mac => match part.as_str() {
            "cmd" | "command" | "meta" => Some("cmd"),
            "shift" => Some("shift"),
            "opt" | "option" | "alt" => Some("opt"),
            "ctrl" | "control" => Some("ctrl"),
            _ => None,
        },
        _ => match part.as_str() {
            "ctrl" | "control" => Some("ctrl"),
            "shift" => Some("shift"),
            "alt" | "opt" | "option" => Some("alt"),
            "win" | "windows" | "super" => Some("win"),
            "cmd" | "command" => {
                let system = if platform == Platform::Linux { "Linux" } else { "Windows" };
                return Err(format!("\"cmd\" is a Mac key. This computer runs {system}, so use ctrl."));
            }
            _ => None,
        },
    };
    known.ok_or_else(|| format!("\"{}\" is not a modifier. {}", name.trim(), modifier_help(platform)))
}

/// Modifier names such as `["cmd", "shift"]`. A name twice is an error.
pub fn parse_modifiers(names: &[String], platform: Platform) -> Result<Modifiers, String> {
    let mut flags = Modifiers::default();
    let mut seen: Vec<&'static str> = Vec::new();
    for raw in names {
        let name = modifier(raw, platform)?;
        if seen.contains(&name) {
            return Err(format!("\"{name}\" appears twice."));
        }
        seen.push(name);
        set(&mut flags, name);
    }
    Ok(flags)
}

fn set(flags: &mut Modifiers, name: &str) {
    match name {
        "cmd" => flags.cmd = true,
        "shift" => flags.shift = true,
        "opt" | "alt" => flags.alt = true,
        "ctrl" => flags.ctrl = true,
        _ => flags.win = true,
    }
}

/// "return", "cmd+l", "shift+tab", "ctrl+shift+t". Names are case-insensitive and joined by "+". The error is a message the agent can
/// act on.
pub fn parse(raw: &str, platform: Platform) -> Result<KeyStroke, String> {
    let text = raw.trim().to_lowercase();
    if text.is_empty() {
        return Err("key is required, such as \"return\" or \"ctrl+l\".".into());
    }
    let mut parts: Vec<&str> = text.split('+').collect();
    if parts.iter().any(|p| p.is_empty()) {
        return Err(format!("\"{}\" is not a key. Join modifiers and a key with \"+\", such as \"{}\".", raw.trim(), match platform {
            Platform::Mac => "cmd+shift+t",
            _ => "ctrl+shift+t",
        }));
    }
    let key = parts.pop().unwrap_or_default();
    let mut flags = Modifiers::default();
    let mut seen: Vec<&'static str> = Vec::new();
    for part in parts {
        let name = modifier(part, platform)?;
        if seen.contains(&name) {
            return Err(format!("\"{name}\" appears twice in \"{}\".", raw.trim()));
        }
        seen.push(name);
        set(&mut flags, name);
    }
    let key = if let Some((_, canonical, _, _)) = NAMED.iter().find(|(name, ..)| *name == key) {
        Key::Named(canonical)
    } else if key.chars().count() == 1 && is_key_character(key.chars().next().unwrap_or(' ')) {
        Key::Char(key.chars().next().unwrap_or(' '))
    } else {
        return Err(format!("\"{key}\" is not a key ironpet knows. Known keys: {}. For text use desktop_type.", known_names()));
    };
    let shown = match &key {
        Key::Named(name) => (*name).to_string(),
        Key::Char(c) => c.to_string(),
    };
    let mut label: Vec<String> = flags.names(platform).into_iter().map(String::from).collect();
    label.push(shown);
    Ok(KeyStroke { key, modifiers: flags, label: label.join("+") })
}

fn is_key_character(c: char) -> bool {
    c.is_ascii_lowercase() || c.is_ascii_digit() || "=-][';\\,/.`".contains(c)
}

/// The macOS key code of a key.
pub fn mac_code(key: &Key) -> Option<u16> {
    match key {
        Key::Named(name) => NAMED.iter().find(|(n, ..)| n == name).map(|(_, _, code, _)| *code),
        Key::Char(c) => MAC_CHARACTERS.iter().find(|(ch, _)| ch == c).map(|(_, code)| *code),
    }
}

/// The Windows virtual key of a key, for named keys, letters and digits. Punctuation depends on the keyboard layout, so it is None
/// here and the Windows source asks `VkKeyScanW`.
pub fn windows_vk(key: &Key) -> Option<u16> {
    match key {
        Key::Named(name) => NAMED.iter().find(|(n, ..)| n == name).map(|(_, _, _, vk)| *vk),
        Key::Char(c) if c.is_ascii_lowercase() => Some(c.to_ascii_uppercase() as u16),
        Key::Char(c) if c.is_ascii_digit() => Some(*c as u16),
        Key::Char(_) => None,
    }
}

/// Splits typed text into runs of at most `size` UTF-16 units for key events that carry text. A run never ends between the two halves of a
/// surrogate pair, so no event carries half of a character.
pub fn utf16_chunks(text: &str, size: usize) -> Vec<Vec<u16>> {
    let units: Vec<u16> = text.encode_utf16().collect();
    let size = size.max(2);
    let mut chunks = Vec::new();
    let mut start = 0;
    while start < units.len() {
        let mut end = (start + size).min(units.len());
        if end < units.len() && (0xD800..=0xDBFF).contains(&units[end - 1]) {
            end -= 1;
        }
        chunks.push(units[start..end].to_vec());
        start = end;
    }
    chunks
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mac(raw: &str) -> KeyStroke {
        parse(raw, Platform::Mac).unwrap()
    }

    fn win(raw: &str) -> KeyStroke {
        parse(raw, Platform::Windows).unwrap()
    }

    #[test]
    fn the_mac_key_codes_match_the_macs_table() {
        // Copied from DesktopKeys.swift: if that table changes, this one has to follow.
        let named = [
            ("return", 36), ("enter", 36), ("tab", 48), ("space", 49), ("delete", 51), ("backspace", 51), ("escape", 53), ("esc", 53),
            ("forwarddelete", 117), ("home", 115), ("end", 119), ("pageup", 116), ("pagedown", 121), ("left", 123), ("right", 124), ("down", 125),
            ("up", 126), ("f1", 122), ("f2", 120), ("f3", 99), ("f4", 118), ("f5", 96), ("f6", 97), ("f7", 98), ("f8", 100), ("f9", 101),
            ("f10", 109), ("f11", 103), ("f12", 111),
        ];
        for (name, code) in named {
            assert_eq!(mac_code(&mac(name).key), Some(code), "{name}");
        }
        let characters = "a0 s1 d2 f3 h4 g5 z6 x7 c8 v9 b11 q12 w13 e14 r15 y16 t17 118 219 320 421 622 523 =24 925 726 -27 828 029 ]30 o31 u32 [33 i34 p35 l37 j38 '39 k40 ;41 \\42 ,43 /44 n45 m46 .47 `50";
        let mut count = 0;
        for item in characters.split(' ') {
            let mut chars = item.chars();
            let character = chars.next().unwrap();
            let code: u16 = chars.as_str().parse().unwrap();
            assert_eq!(mac_code(&Key::Char(character)), Some(code), "{item}");
            count += 1;
        }
        assert_eq!(count, 47);
        assert_eq!(MAC_CHARACTERS.len(), 47);
    }

    #[test]
    fn linux_names_ctrl_alt_shift_and_super_and_points_a_mac_key_to_ctrl() {
        let stroke = parse("Ctrl+Super+l", Platform::Linux).unwrap();
        assert_eq!((stroke.modifiers.ctrl, stroke.modifiers.win, stroke.label.as_str()), (true, true, "ctrl+super+l"));
        assert!(parse("alt+shift+tab", Platform::Linux).unwrap().modifiers.alt);
        assert!(parse("win+d", Platform::Linux).unwrap().modifiers.win);
        assert_eq!(parse("cmd+l", Platform::Linux).unwrap_err(), "\"cmd\" is a Mac key. This computer runs Linux, so use ctrl.");
        assert_eq!(parse("meta+l", Platform::Linux).unwrap_err(), "\"meta\" is not a modifier. Use ctrl, shift, alt or super.");
    }

    #[test]
    fn the_windows_virtual_keys_of_named_keys_letters_and_digits() {
        let named = [
            ("return", 0x0D), ("enter", 0x0D), ("tab", 0x09), ("space", 0x20), ("delete", 0x08), ("backspace", 0x08), ("escape", 0x1B), ("esc", 0x1B),
            ("forwarddelete", 0x2E), ("home", 0x24), ("end", 0x23), ("pageup", 0x21), ("pagedown", 0x22), ("left", 0x25), ("up", 0x26),
            ("right", 0x27), ("down", 0x28), ("f1", 0x70), ("f5", 0x74), ("f12", 0x7B),
        ];
        for (name, vk) in named {
            assert_eq!(windows_vk(&win(name).key), Some(vk), "{name}");
        }
        assert_eq!(windows_vk(&Key::Char('a')), Some(0x41));
        assert_eq!(windows_vk(&Key::Char('z')), Some(0x5A));
        assert_eq!(windows_vk(&Key::Char('0')), Some(0x30));
        assert_eq!(windows_vk(&Key::Char('9')), Some(0x39));
        assert_eq!(windows_vk(&Key::Char(';')), None, "punctuation is the layout's: VkKeyScanW");
    }

    #[test]
    fn a_name_and_its_alias_give_the_same_key_and_label() {
        assert_eq!(mac("Esc"), mac("escape"));
        assert_eq!(mac("backspace").label, "delete");
        assert_eq!(mac("enter").label, "return");
        assert_eq!(mac("  Return ").label, "return");
    }

    #[test]
    fn mac_modifiers_are_cmd_shift_opt_ctrl_in_that_order() {
        let stroke = mac("ctrl+opt+shift+cmd+t");
        assert_eq!(stroke.label, "cmd+shift+opt+ctrl+t");
        assert_eq!(stroke.modifiers, Modifiers { cmd: true, shift: true, alt: true, ctrl: true, win: false });
        for alias in ["command", "meta"] {
            assert!(mac(&format!("{alias}+l")).modifiers.cmd, "{alias}");
        }
        for alias in ["option", "alt"] {
            assert!(mac(&format!("{alias}+l")).modifiers.alt, "{alias}");
        }
        assert!(mac("control+l").modifiers.ctrl);
        assert_eq!(parse("win+l", Platform::Mac).unwrap_err(), "\"win\" is not a modifier. Use cmd, shift, opt or ctrl.");
    }

    #[test]
    fn windows_modifiers_are_ctrl_shift_alt_win_and_cmd_is_an_error_that_says_ctrl() {
        let stroke = win("win+alt+shift+ctrl+t");
        assert_eq!(stroke.label, "ctrl+shift+alt+win+t");
        assert_eq!(stroke.modifiers, Modifiers { cmd: false, shift: true, alt: true, ctrl: true, win: true });
        assert!(win("opt+f4").modifiers.alt, "opt is accepted for alt");
        assert_eq!(win("opt+f4").label, "alt+f4");
        assert!(win("windows+d").modifiers.win);
        let error = parse("cmd+l", Platform::Windows).unwrap_err();
        assert!(error.contains("\"cmd\" is a Mac key") && error.contains("use ctrl"), "{error}");
        assert_eq!(parse("meta+l", Platform::Windows).unwrap_err(), "\"meta\" is not a modifier. Use ctrl, shift, alt or win.");
        assert_eq!(parse_modifiers(&["cmd".into()], Platform::Windows).unwrap_err(), "\"cmd\" is a Mac key. This computer runs Windows, so use ctrl.");
    }

    #[test]
    fn bad_keys_say_what_is_wrong() {
        assert_eq!(parse("", Platform::Mac).unwrap_err(), "key is required, such as \"return\" or \"ctrl+l\".");
        assert!(parse("cmd++", Platform::Mac).unwrap_err().contains("Join modifiers and a key with \"+\""));
        assert!(parse("cmd+cmd+l", Platform::Mac).unwrap_err().contains("\"cmd\" appears twice"));
        let unknown = parse("cmd+hello", Platform::Mac).unwrap_err();
        assert!(unknown.starts_with("\"hello\" is not a key ironpet knows. Known keys: letters, digits, punctuation, ") && unknown.contains("pagedown") && unknown.ends_with("For text use desktop_type."), "{unknown}");
        assert!(!unknown.contains("backspace"), "aliases stay out of the list: {unknown}");
        assert!(parse("A", Platform::Mac).is_ok(), "letters are lowercased");
        assert!(parse("é", Platform::Mac).is_err());
    }

    #[test]
    fn modifier_lists_for_the_mouse_tools() {
        let flags = parse_modifiers(&["Shift".into(), "cmd".into()], Platform::Mac).unwrap();
        assert_eq!(flags.names(Platform::Mac), ["cmd", "shift"]);
        assert!(parse_modifiers(&["shift".into(), "shift".into()], Platform::Mac).unwrap_err().contains("twice"));
        assert!(parse_modifiers(&[], Platform::Windows).unwrap().is_empty());
        assert_eq!(parse_modifiers(&["opt".into()], Platform::Windows).unwrap().names(Platform::Windows), ["alt"]);
    }

    #[test]
    fn typed_text_is_chunked_without_splitting_a_surrogate_pair() {
        // 15 units, then a pair that would straddle the boundary of 16.
        let text = format!("{}{}b", "a".repeat(15), "\u{1F600}");
        let chunks = utf16_chunks(&text, 16);
        assert_eq!(chunks.len(), 2);
        assert_eq!(chunks[0].len(), 15, "the pair moves to the next chunk whole");
        assert_eq!(chunks[1].len(), 3);
        for chunk in &chunks {
            assert!(String::from_utf16(chunk).is_ok(), "every chunk decodes by itself");
        }
        let joined: Vec<u16> = chunks.concat();
        assert_eq!(String::from_utf16(&joined).unwrap(), text);
        assert!(utf16_chunks("", 16).is_empty());
        assert_eq!(utf16_chunks(&"x".repeat(33), 16).iter().map(Vec::len).collect::<Vec<_>>(), vec![16, 16, 1]);
    }
}
