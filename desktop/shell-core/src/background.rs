//! The picture behind every view: a built-in gradient with the doodle tile, or an image the person picked. The table is the Mac's
//! (`ChatBackgrounds` in IronPetKit), so the two apps draw the same colours. The choice is the host's `chat.background` setting. No GUI
//! code, so a test can drive it.

use crate::theme::Mode;

/// The id the host stores for the plain window colour.
pub const DEFAULT_ID: &str = "default";
/// The id of an image the person picked.
pub const CUSTOM_ID: &str = "custom";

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
    /// False for a plain gradient. Every other background draws the one doodle tile (`doodle_tile`), in its own colours.
    pub has_doodles: bool,
}

pub const BUILT_INS: [BuiltIn; 5] = [
    BuiltIn { id: "dusk", name: "Dusk", light: (0xF6F8FD, 0xEEF2FB), dark: (0x1F2233, 0x181D2B), light_ink: 0x000000, dark_ink: 0xFFFFFF, ink_opacity: 0.0, has_doodles: false },
    BuiltIn { id: "paws", name: "Paws", light: (0xF2FAF5, 0xE9F6EF), dark: (0x1A2A24, 0x15221D), light_ink: 0x2F6B4F, dark_ink: 0xA8E0C6, ink_opacity: 0.08, has_doodles: true },
    BuiltIn { id: "ghosts", name: "Ghosts", light: (0xF8F4FD, 0xF1ECFB), dark: (0x25203A, 0x1C1830), light_ink: 0x5B4A8C, dark_ink: 0xC9BDF2, ink_opacity: 0.07, has_doodles: true },
    BuiltIn { id: "chatter", name: "Chatter", light: (0xFEF7EF, 0xFBEFE2), dark: (0x2E2420, 0x241C19), light_ink: 0x9A5B2E, dark_ink: 0xF0C7A0, ink_opacity: 0.08, has_doodles: true },
    BuiltIn { id: "leaves", name: "Leaves", light: (0xF4F9EF, 0xEBF4E1), dark: (0x1E2818, 0x182012), light_ink: 0x4B7A2E, dark_ink: 0xBEE3A0, ink_opacity: 0.08, has_doodles: true },
];

/// The background the app uses until the host says otherwise. The Mac's own captures show Paws.
pub const FALLBACK_ID: &str = "paws";

pub fn built_in(id: &str) -> Option<&'static BuiltIn> {
    BUILT_INS.iter().find(|b| b.id == id)
}

/// The desktop app draws the doodles at this share of the table's opacity, which mirrors the Mac's `ChatBackgrounds`. At the table's
/// value the doodles showed through the translucent chat surfaces and made text hard to read.
pub const DOODLE_FACTOR: f32 = 0.55;

/// Dark mode draws the ink this much stronger than light mode.
pub const DARK_INK_FACTOR: f32 = 1.2;

impl BuiltIn {
    pub fn colors(&self, mode: Mode) -> (u32, u32) {
        match mode {
            Mode::Light => self.light,
            Mode::Dark => self.dark,
        }
    }

    pub fn ink(&self, mode: Mode) -> (u32, f32) {
        match mode {
            Mode::Light => (self.light_ink, self.ink_opacity * DOODLE_FACTOR),
            Mode::Dark => (self.dark_ink, self.ink_opacity * DARK_INK_FACTOR * DOODLE_FACTOR),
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

    /// This chrome with the background and pet name a Settings form shows now. A value that is missing or blank changes nothing.
    pub fn with_form(&self, background: Option<&str>, pet_name: Option<&str>) -> Self {
        let mut chrome = self.clone();
        if let Some(id) = background.filter(|b| !b.is_empty()) {
            chrome.background = id.to_string();
        }
        if let Some(name) = pet_name.filter(|n| !n.trim().is_empty()) {
            chrome.pet_name = name.to_string();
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
        assert!((paws.ink(Mode::Light).1 - 0.044).abs() < 1e-6);
        assert!((paws.ink(Mode::Dark).1 - 0.0528).abs() < 1e-6);
        for b in BUILT_INS {
            assert!((b.ink(Mode::Light).1 - b.ink_opacity * DOODLE_FACTOR).abs() < 1e-6, "{} light", b.id);
            assert!((b.ink(Mode::Dark).1 - b.ink(Mode::Light).1 * 1.2).abs() < 1e-6, "{} dark is 1.2 times light", b.id);
        }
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
    fn a_form_answer_changes_the_background_and_the_name_and_a_blank_one_changes_nothing() {
        let chrome = Chrome { background: "paws".into(), pet_name: "Rex".into(), ..Chrome::default() };
        let next = chrome.with_form(Some("dusk"), Some("Bo"));
        assert_eq!((next.background.as_str(), next.pet_name.as_str()), ("dusk", "Bo"));
        assert_eq!(chrome.with_form(None, Some("  ")), chrome);
        assert_eq!(chrome.with_form(Some(""), None), chrome);
    }

    #[test]
    fn only_dusk_is_a_plain_gradient() {
        let plain: Vec<_> = BUILT_INS.iter().filter(|b| !b.has_doodles).map(|b| b.id).collect();
        assert_eq!(plain, ["dusk"]);
    }

    /// A link on a stroke stays at 4.5:1 or better, in light and dark. The ink is faint, so the stroke is a slight tint of the fill.
    #[test]
    fn links_stay_readable_on_a_doodle_stroke() {
        fn lin(c: f64) -> f64 {
            if c <= 0.03928 { c / 12.92 } else { ((c + 0.055) / 1.055).powf(2.4) }
        }
        fn rgb(hex: u32) -> [f64; 3] {
            [((hex >> 16) & 0xFF) as f64, ((hex >> 8) & 0xFF) as f64, (hex & 0xFF) as f64]
        }
        fn luminance(c: [f64; 3]) -> f64 {
            0.2126 * lin(c[0] / 255.0) + 0.7152 * lin(c[1] / 255.0) + 0.0722 * lin(c[2] / 255.0)
        }
        fn ratio(a: [f64; 3], b: [f64; 3]) -> f64 {
            let (x, y) = (luminance(a), luminance(b));
            (x.max(y) + 0.05) / (x.min(y) + 0.05)
        }
        // The system link colour is about this in each appearance.
        let link_light = [0.0, 90.0, 200.0];
        let link_dark = [77.0, 163.0, 255.0];
        for b in BUILT_INS.iter().filter(|b| b.has_doodles) {
            assert!(b.ink_opacity >= 0.07, "{} doodles are visible", b.id);
            for (mode, link) in [(Mode::Light, link_light), (Mode::Dark, link_dark)] {
                let (ink, alpha) = b.ink(mode);
                let (top, bottom) = b.colors(mode);
                for fill in [top, bottom] {
                    let stroke: Vec<f64> = rgb(ink).iter().zip(rgb(fill)).map(|(i, f)| i * alpha as f64 + f * (1.0 - alpha as f64)).collect();
                    let r = ratio(link, [stroke[0], stroke[1], stroke[2]]);
                    assert!(r >= 4.5, "{} {:?} link on a stroke is {r:.2}:1", b.id, mode);
                }
            }
        }
    }
}

/// The doodle table is the JSON file `Resources/chat-doodles/tile.json`, which `scripts/gen_doodle_tile.py` also writes the Swift
/// table from. These tests read the file, so a hand edit of either side, or a new run of the script that was not committed, fails.
#[cfg(test)]
mod doodle_tile_tests {
    use crate::doodle_tile::{KINDS, LINE_WIDTH, PLACEMENTS, SIZE};
    use serde_json::Value;

    fn json() -> Value {
        serde_json::from_str(include_str!("../../../Resources/chat-doodles/tile.json")).expect("tile.json parses")
    }

    fn f(v: &Value) -> f32 {
        v.as_f64().expect("a number") as f32
    }

    #[test]
    fn the_rust_table_is_the_json_file() {
        let json = json();
        assert_eq!(SIZE, f(&json["size"]));
        assert_eq!(LINE_WIDTH, f(&json["lineWidth"]));
        let kinds = json["kinds"].as_array().unwrap();
        assert_eq!(KINDS.len(), kinds.len());
        let ops = ["M", "L", "C", "Z"];
        for (kind, source) in KINDS.iter().zip(kinds) {
            assert_eq!(kind.name, source["name"].as_str().unwrap());
            assert_eq!(kind.radius, f(&source["radius"]), "{}", kind.name);
            let path = source["path"].as_array().unwrap();
            assert_eq!(kind.path.len(), path.len(), "{}", kind.name);
            for (cmd, src) in kind.path.iter().zip(path) {
                let src = src.as_array().unwrap();
                assert_eq!(ops[cmd[0] as usize], src[0].as_str().unwrap(), "{}", kind.name);
                assert_eq!(cmd.len(), src.len(), "{}", kind.name);
                for (a, b) in cmd[1..].iter().zip(&src[1..]) {
                    assert!((a - f(b)).abs() < 1e-6, "{}", kind.name);
                }
            }
        }
        let placements = json["placements"].as_array().unwrap();
        assert_eq!(PLACEMENTS.len(), placements.len());
        for (p, src) in PLACEMENTS.iter().zip(placements) {
            assert_eq!(KINDS[p.kind].name, src["kind"].as_str().unwrap());
            for (a, key) in [(p.x, "x"), (p.y, "y"), (p.scale, "scale"), (p.rotation, "rotation")] {
                assert!((a - f(&src[key])).abs() < 1e-4, "{key}");
            }
            assert_eq!(p.wrap, src["wrap"].as_bool().unwrap());
        }
    }

    #[test]
    fn the_tile_has_many_mixed_doodles_and_uses_every_kind() {
        let originals: Vec<_> = PLACEMENTS.iter().filter(|p| !p.wrap).collect();
        assert!(originals.len() >= 60, "{} doodles", originals.len());
        for (i, kind) in KINDS.iter().enumerate() {
            assert!(originals.iter().any(|p| p.kind == i), "{} is never used", kind.name);
        }
        let scales = originals.iter().map(|p| p.scale);
        assert!(scales.clone().fold(f32::MAX, f32::min) < 16.0, "small fillers");
        assert!(scales.fold(0.0, f32::max) > 44.0, "large drawings");
        let mut rotations: Vec<i32> = originals.iter().map(|p| p.rotation as i32).collect();
        rotations.sort();
        rotations.dedup();
        assert!(rotations.len() > 20, "mixed rotation");
    }

    #[test]
    fn gaps_between_doodles_are_small_and_even() {
        let json = json();
        let (min_gap, max_gap) = (f(&json["minGap"]), f(&json["maxGap"]));
        let originals: Vec<_> = PLACEMENTS.iter().filter(|p| !p.wrap).collect();
        let bound = |p: &crate::doodle_tile::Placement| KINDS[p.kind].radius * p.scale;
        for (i, a) in originals.iter().enumerate() {
            let mut nearest = f32::MAX;
            for (j, b) in originals.iter().enumerate().filter(|(j, _)| *j != i) {
                let (dx, dy) = ((a.x - b.x).abs(), (a.y - b.y).abs());
                let gap = (dx.min(SIZE - dx)).hypot(dy.min(SIZE - dy)) - bound(a) - bound(b);
                assert!(gap >= min_gap - 0.2, "doodles {i} and {j} touch");
                nearest = nearest.min(gap);
            }
            assert!(nearest <= max_gap, "a hole in the pattern next to doodle {i}");
        }
    }

    #[test]
    fn every_doodle_over_an_edge_has_its_wrap_copy() {
        let mut copies = 0;
        for p in PLACEMENTS.iter().filter(|p| !p.wrap) {
            let r = KINDS[p.kind].radius * p.scale;
            for dx in [-SIZE, 0.0, SIZE] {
                for dy in [-SIZE, 0.0, SIZE] {
                    if dx == 0.0 && dy == 0.0 {
                        continue;
                    }
                    let (x, y) = (p.x + dx, p.y + dy);
                    if !(x > -r && x < SIZE + r && y > -r && y < SIZE + r) {
                        continue;
                    }
                    copies += 1;
                    assert!(
                        PLACEMENTS.iter().any(|q| q.wrap && q.kind == p.kind && (q.x - x).abs() < 0.05 && (q.y - y).abs() < 0.05),
                        "no wrap copy of the doodle at {}, {}",
                        p.x,
                        p.y
                    );
                }
            }
        }
        assert_eq!(PLACEMENTS.iter().filter(|p| p.wrap).count(), copies);
        assert!(copies > 0);
    }
}
