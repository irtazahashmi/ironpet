//! The picture behind every view: a built-in gradient with tiled doodles, or an image the person picked. The table is the Mac's
//! (`ChatBackgrounds` in IronPetKit), so the two apps draw the same colours. The choice is the host's `chat.background` setting. No GUI
//! code, so a test can drive it.

use crate::theme::Mode;

/// The id the host stores for the plain window colour.
pub const DEFAULT_ID: &str = "default";
/// The id of an image the person picked.
pub const CUSTOM_ID: &str = "custom";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Doodle {
    Paw,
    Ghost,
    Star,
    Bubble,
    Leaf,
}

/// One built-in background. Colours are `0xRRGGBB`.
#[derive(Debug, Clone, Copy)]
pub struct BuiltIn {
    pub id: &'static str,
    pub name: &'static str,
    /// Top and bottom colours of the gradient.
    pub light: (u32, u32),
    pub dark: (u32, u32),
    /// Line colour of the doodles, drawn at `ink_opacity` (120% of it in dark mode).
    pub light_ink: u32,
    pub dark_ink: u32,
    pub ink_opacity: f32,
    /// Empty for a plain gradient.
    pub doodles: &'static [Doodle],
}

pub const BUILT_INS: [BuiltIn; 5] = [
    BuiltIn { id: "dusk", name: "Dusk", light: (0xF6F8FD, 0xEEF2FB), dark: (0x1F2233, 0x181D2B), light_ink: 0x000000, dark_ink: 0xFFFFFF, ink_opacity: 0.0, doodles: &[] },
    BuiltIn { id: "paws", name: "Paws", light: (0xF2FAF5, 0xE9F6EF), dark: (0x1A2A24, 0x15221D), light_ink: 0x2F6B4F, dark_ink: 0xA8E0C6, ink_opacity: 0.08, doodles: &[Doodle::Paw, Doodle::Star] },
    BuiltIn { id: "ghosts", name: "Ghosts", light: (0xF8F4FD, 0xF1ECFB), dark: (0x25203A, 0x1C1830), light_ink: 0x5B4A8C, dark_ink: 0xC9BDF2, ink_opacity: 0.07, doodles: &[Doodle::Ghost, Doodle::Star, Doodle::Bubble] },
    BuiltIn { id: "chatter", name: "Chatter", light: (0xFEF7EF, 0xFBEFE2), dark: (0x2E2420, 0x241C19), light_ink: 0x9A5B2E, dark_ink: 0xF0C7A0, ink_opacity: 0.08, doodles: &[Doodle::Bubble, Doodle::Star, Doodle::Paw] },
    BuiltIn { id: "leaves", name: "Leaves", light: (0xF4F9EF, 0xEBF4E1), dark: (0x1E2818, 0x182012), light_ink: 0x4B7A2E, dark_ink: 0xBEE3A0, ink_opacity: 0.08, doodles: &[Doodle::Leaf, Doodle::Star] },
];

/// The background the app uses until the host says otherwise. The Mac's own captures show Paws.
pub const FALLBACK_ID: &str = "paws";

pub fn built_in(id: &str) -> Option<&'static BuiltIn> {
    BUILT_INS.iter().find(|b| b.id == id)
}

impl BuiltIn {
    pub fn colors(&self, mode: Mode) -> (u32, u32) {
        match mode {
            Mode::Light => self.light,
            Mode::Dark => self.dark,
        }
    }

    pub fn ink(&self, mode: Mode) -> (u32, f32) {
        match mode {
            Mode::Light => (self.light_ink, self.ink_opacity),
            Mode::Dark => (self.dark_ink, self.ink_opacity * 1.2),
        }
    }
}

/// What a picker row says and what choosing it stores: Default, every built-in, and Custom image once one is set.
pub fn choices(current: &str) -> Vec<(String, String)> {
    let mut rows = vec![(DEFAULT_ID.to_string(), "Default".to_string())];
    rows.extend(BUILT_INS.iter().map(|b| (b.id.to_string(), b.name.to_string())));
    if current == CUSTOM_ID {
        rows.push((CUSTOM_ID.to_string(), "Custom image".to_string()));
    }
    rows
}

/// The background id in the host's settings, or Paws when the host sent none.
pub fn id_from_settings(settings: &serde_json::Value) -> String {
    settings
        .pointer("/chat/background")
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(FALLBACK_ID)
        .to_string()
}

/// What the window reads from the host's settings to dress itself: the background, the pet's name and whether the journal is on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Chrome {
    pub background: String,
    pub pet_name: String,
    pub journal_on: bool,
    /// Whether ironpet tracks coding agents (`integrations.trackAgents`, on by default). Off hides the Agents item.
    pub agents_on: bool,
}

/// What a text calls the pet before the host has told its name and when none was saved. The pet's own name replaces it as soon as it
/// is known.
pub const NEUTRAL_PET_NAME: &str = "your pet";

/// `name` for the start of a sentence: "your pet" becomes "Your pet" and a name such as "Mochi" stays.
pub fn sentence_name(name: &str) -> String {
    let mut chars = name.chars();
    chars.next().map_or_else(String::new, |c| c.to_uppercase().chain(chars).collect())
}

impl Default for Chrome {
    fn default() -> Self {
        Self { background: FALLBACK_ID.into(), pet_name: NEUTRAL_PET_NAME.into(), journal_on: false, agents_on: true }
    }
}

impl Chrome {
    /// What the sidebar's list depends on: whether the journal is on and whether ironpet tracks coding agents.
    pub fn nav_flags(&self) -> (bool, bool) {
        (self.journal_on, self.agents_on)
    }

    pub fn from_settings(settings: &serde_json::Value) -> Self {
        Self {
            background: id_from_settings(settings),
            pet_name: settings
                .pointer("/pet/name")
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
                .unwrap_or(NEUTRAL_PET_NAME)
                .to_string(),
            journal_on: settings.pointer("/journal/enabled").and_then(|v| v.as_bool()).unwrap_or(false),
            agents_on: settings.pointer("/agents/trackAgents").and_then(|v| v.as_bool()).unwrap_or(true),
        }
    }

    /// The pet's name and the background this computer last saw, for the first frames of a start before the host answers. The journal
    /// switch is not kept, so a page that depends on it waits for the host.
    pub fn from_saved(saved: &crate::desktop_settings::DesktopSettings) -> Self {
        let mut chrome = Self::default();
        if let Some(name) = saved.last_pet_name.as_deref().filter(|n| !n.trim().is_empty()) {
            chrome.pet_name = name.to_string();
        }
        if let Some(id) = saved.last_background.as_deref().filter(|b| !b.is_empty()) {
            chrome.background = id.to_string();
        }
        chrome
    }

    /// Keeps the name and the background for the next start. Returns whether the file changed.
    pub fn remember(&self, store: &crate::desktop_settings::SettingsStore) -> bool {
        let saved = store.load();
        if saved.last_pet_name.as_deref() == Some(self.pet_name.as_str()) && saved.last_background.as_deref() == Some(self.background.as_str()) {
            return false;
        }
        store.update(|s| {
            s.last_pet_name = Some(self.pet_name.clone());
            s.last_background = Some(self.background.clone());
        });
        true
    }
}

/// Where the doodle of grid cell (`row`, `col`) goes and how it looks, as the Mac places them: a staggered grid of 78 pt cells with a
/// fixed nudge and tilt per cell, so the pattern tiles. Returns (x, y, tilt in degrees, kind).
pub fn doodle_cell(doodles: &[Doodle], row: i32, col: i32, scale: f32) -> Option<(f32, f32, f32, Doodle)> {
    if doodles.is_empty() {
        return None;
    }
    let cell = 78.0 * scale;
    let seed = (row.wrapping_mul(7).wrapping_add(col.wrapping_mul(13))) & 0xFF;
    let n = doodles.len() as i32;
    let kind = doodles[(((row * 3 + col * 5) % n + n) % n) as usize];
    let stagger = if row & 1 == 0 { 0.25 } else { 0.75 };
    let x = (col as f32 + stagger) * cell + ((seed % 7) - 3) as f32 * scale;
    let y = (row as f32 + 0.5) * cell + ((seed % 5) - 2) as f32 * scale;
    let tilt = ((seed % 9) - 4) as f32 * 5.0;
    Some((x, y, tilt, kind))
}

#[cfg(test)]
mod tests {
    #[test]
    fn no_name_known_means_the_neutral_text_and_never_ghost() {
        assert_eq!(Chrome::default().pet_name, NEUTRAL_PET_NAME);
        assert_eq!(Chrome::from_settings(&serde_json::json!({})).pet_name, NEUTRAL_PET_NAME);
        assert_eq!(Chrome::from_settings(&serde_json::json!({"pet": {"name": "  "}})).pet_name, NEUTRAL_PET_NAME);
        assert_eq!(Chrome::from_settings(&serde_json::json!({"pet": {"name": "Mochi"}})).pet_name, "Mochi");
        assert_eq!(sentence_name("your pet"), "Your pet");
        assert_eq!(sentence_name("Mochi"), "Mochi");
        assert_eq!(sentence_name(""), "");
    }

    #[test]
    fn the_last_name_and_background_come_back_at_the_next_start() {
        let dir = tempfile::tempdir().unwrap();
        let store = crate::desktop_settings::SettingsStore::new(dir.path().join("desktop-settings.json"));
        // Nothing saved yet: the neutral defaults.
        assert_eq!(Chrome::from_saved(&store.load()), Chrome::default());
        let seen = Chrome { background: "ghosts".into(), pet_name: "Mochi".into(), journal_on: true, agents_on: true };
        assert!(seen.remember(&store));
        assert!(!seen.remember(&store), "an unchanged value writes nothing");
        let start = Chrome::from_saved(&store.load());
        assert_eq!((start.pet_name.as_str(), start.background.as_str(), start.journal_on), ("Mochi", "ghosts", false));
        // A file written before these fields existed still loads.
        std::fs::write(store.path(), r#"{"sidebar_collapsed":true}"#).unwrap();
        assert_eq!(Chrome::from_saved(&store.load()), Chrome::default());
    }

    use super::*;

    #[test]
    fn the_table_is_the_macs() {
        let ids: Vec<_> = BUILT_INS.iter().map(|b| b.id).collect();
        assert_eq!(ids, ["dusk", "paws", "ghosts", "chatter", "leaves"]);
        assert_eq!(built_in("paws").unwrap().colors(Mode::Dark), (0x1A2A24, 0x15221D));
        assert_eq!(built_in("paws").unwrap().colors(Mode::Light), (0xF2FAF5, 0xE9F6EF));
    }

    #[test]
    fn dark_ink_is_a_fifth_stronger() {
        let paws = built_in("paws").unwrap();
        assert_eq!(paws.ink(Mode::Light).1, 0.08);
        assert!((paws.ink(Mode::Dark).1 - 0.096).abs() < 1e-6);
    }

    #[test]
    fn the_picker_lists_default_first_and_custom_only_when_set() {
        let plain: Vec<_> = choices("paws").into_iter().map(|c| c.1).collect();
        assert_eq!(plain, ["Default", "Dusk", "Paws", "Ghosts", "Chatter", "Leaves"]);
        assert_eq!(choices("custom").last().unwrap().1, "Custom image");
    }

    #[test]
    fn the_host_setting_picks_the_background_and_paws_is_the_fallback() {
        let set = serde_json::json!({ "chat": { "background": "leaves" } });
        assert_eq!(id_from_settings(&set), "leaves");
        assert_eq!(id_from_settings(&serde_json::json!({})), "paws");
        assert_eq!(id_from_settings(&serde_json::json!({ "chat": { "background": "" } })), "paws");
    }

    #[test]
    fn the_chrome_reads_the_pet_name_and_the_journal_switch() {
        let c = Chrome::from_settings(&serde_json::json!({
            "chat": { "background": "ghosts" }, "pet": { "name": "Rex" }, "journal": { "enabled": true }
        }));
        assert_eq!((c.background.as_str(), c.pet_name.as_str(), c.journal_on), ("ghosts", "Rex", true));
        assert_eq!(Chrome::from_settings(&serde_json::json!({})), Chrome::default());
        assert!(Chrome::default().agents_on, "tracking is on unless the host says it is off");
        assert!(!Chrome::from_settings(&serde_json::json!({"agents": {"trackAgents": false}})).agents_on);
        assert!(Chrome::from_settings(&serde_json::json!({"agents": {"trackAgents": true}})).agents_on);
    }

    #[test]
    fn a_plain_gradient_has_no_doodles_and_a_cell_is_deterministic() {
        assert!(doodle_cell(&[], 0, 0, 1.0).is_none());
        let paws = built_in("paws").unwrap();
        let a = doodle_cell(paws.doodles, 2, 3, 1.0).unwrap();
        assert_eq!(a, doodle_cell(paws.doodles, 2, 3, 1.0).unwrap());
        // Row 0 sits a quarter cell in, row 1 three quarters in.
        let (x0, ..) = doodle_cell(paws.doodles, 0, 0, 1.0).unwrap();
        let (x1, ..) = doodle_cell(paws.doodles, 1, 0, 1.0).unwrap();
        assert!(x0 < 78.0 * 0.5 && x1 > 78.0 * 0.5);
    }
}
