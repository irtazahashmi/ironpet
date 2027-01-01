//! The desktop app's own settings: what the app remembers between starts and the host does not hold. The pet, the agent and the
//! pairing belong to the host or the pairing file, not here.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::pairing::PairingStore;
use crate::theme::{TextSize, ThemeChoice};

/// Where IronPet runs, as the person chose on the first start or in Settings, Devices, Server.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ServerChoice {
    /// This computer runs the server that comes with the app.
    Local,
    /// A server on another computer.
    Remote,
}

/// The Mac's Pet size setting (`Config.Window.PetSize`): how much of the 192 by 208 sprite cell the pet window covers. The stored names
/// are the Mac's, and a name this build does not know reads as Medium.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PetSize {
    Small,
    Large,
    // serde needs the catch-all variant last.
    #[default]
    #[serde(other)]
    Medium,
}

impl PetSize {
    pub const ALL: [PetSize; 3] = [Self::Small, Self::Medium, Self::Large];

    pub fn label(self) -> &'static str {
        match self {
            Self::Small => "Small",
            Self::Medium => "Medium",
            Self::Large => "Large",
        }
    }

    /// The share of the sprite cell the pet covers, the same three numbers as the Mac's.
    pub fn scale(self) -> f32 {
        match self {
            Self::Small => 0.48,
            Self::Medium => 0.6,
            Self::Large => 0.75,
        }
    }

    /// The pet window's width and height in logical pixels.
    pub fn window(self) -> (f32, f32) {
        (crate::atlas::CELL_WIDTH as f32 * self.scale(), crate::atlas::CELL_HEIGHT as f32 * self.scale())
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct DesktopSettings {
    /// Where IronPet runs. None until the person chose, and for an install from before the first-start question.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_choice: Option<ServerChoice>,
    /// The sidebar shows only icons.
    #[serde(default)]
    pub sidebar_collapsed: bool,
    /// The width of the open sidebar in pixels, once the person dragged it. None is the default width.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sidebar_width: Option<u16>,
    /// The width of the Inbox's details panel in pixels, once the person dragged its edge. None is the default width.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub inbox_panel_width: Option<u16>,
    /// The sidebar's sections in the person's order, hidden ones included. Empty is the default order.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub sidebar_order: Vec<String>,
    /// The sections the person hid with a right-click.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub sidebar_hidden: Vec<String>,
    /// The ids of the dashboards in the person's order.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub sidebar_dashboard_order: Vec<String>,
    /// The pet's name and the background the host last reported, shown at the next start until the host answers.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_pet_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_background: Option<String>,
    /// The first-run screens (agent, sign-in, pet) were finished once. They do not come back.
    #[serde(default)]
    pub onboarding_done: bool,
    /// The global hotkey as the person typed it, such as `Ctrl+Alt+Space`. None uses the default.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hotkey: Option<String>,
    /// System, Light or Dark. System follows the operating system.
    #[serde(default)]
    pub theme: ThemeChoice,
    /// The Mac's Text size. Kept on this computer, not on the host, so two computers on one server can differ.
    #[serde(default, skip_serializing_if = "is_medium")]
    pub text_size: TextSize,
    /// "Auto-hide chat when not in focus": the main window closes when another app takes the focus. Off until the person turns it on.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub auto_hide: bool,
    /// "Show pet on screen" is off. Stored as "off" so the default, shown, needs no field.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub pet_hidden: bool,
    /// The Pet size. Kept on this computer, because each computer has its own screen. Medium needs no field.
    #[serde(default, skip_serializing_if = "is_medium_pet")]
    pub pet_size: PetSize,
    /// Where the pet window's top-left corner was when the person last moved it, in the window system's logical points. Kept on this
    /// computer, because each computer has its own screens. None until the pet is first moved.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pet_origin: Option<(i32, i32)>,
    /// The display the origin is on, by its stable id. macOS reports a window's origin relative to its own display, so the origin
    /// alone does not say which display.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pet_display: Option<String>,
    /// "Keep pet always on top" is off, so other windows cover the pet. Stored as "off" so the default, on, needs no field.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub pet_below_others: bool,
    /// "Show system notifications" is off: bubbles and approvals wait in the app and no notification shows. Stored as "off".
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub system_notifications_off: bool,
    /// Phones may pair and connect through this app's TLS front. Off until the person turns it on, as on the Mac.
    #[serde(default)]
    pub remote_enabled: bool,
    /// "Hey <pet name>" listens with the microphone. Off until the person turns it on, as on the Mac. It is kept here and not on the
    /// host, because the microphone and the speech model belong to this computer.
    #[serde(default)]
    pub wake_word: bool,
    /// Voice shows the last text the start phrase listener heard. The text itself is never saved. Off until the person turns it on.
    #[serde(default)]
    pub wake_heard_shown: bool,
    /// The address phones are told to use, when the person picked one. None uses the address found on this computer.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remote_address: Option<String>,
    /// The Voice page's shortcuts as typed. None is the default and an empty text is off.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub voice_hotkey: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dictation_hotkey: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub spoken_hotkey: Option<String>,
    /// The reply draft shortcut (macOS). None is the default and an empty text is off.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply_draft_hotkey: Option<String>,
    /// The Keyboard shortcuts page's Ask about front window, on a Mac. None is the default and an empty text is off.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capture_window_hotkey: Option<String>,
    /// The Keyboard shortcuts page's Ask about a region, on a Mac. None is the default and an empty text is off.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capture_region_hotkey: Option<String>,
    /// The Keyboard shortcuts page's Copy version. None and an empty text are both off.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub copy_version_hotkey: Option<String>,
    /// The take-over screen's answer to "Stop the old IronPet app from opening at login". None until the person answered.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stop_old_login_item: Option<bool>,
    /// The old app's `--uninstall` ran once. It never runs again.
    #[serde(default)]
    pub old_app_uninstall_ran: bool,
    /// The Meetings page's Start or stop. None and an empty text are both off.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub meeting_hotkey: Option<String>,
    /// The Keyboard shortcuts page's Desktop agent, on a Mac. None is the default and an empty text is off.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub desktop_agent_hotkey: Option<String>,
    /// The one-time "Tell the people on the call" notice was confirmed on this computer, as the Mac's `meetingConsentShown`.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub meeting_consent_shown: bool,
    /// "Check for updates automatically" is off. On macOS Sparkle then asks the feed only when the person chooses Check for Updates. On
    /// Windows and Linux the app does not look for a newer release. Stored as "off" so the default, on, needs no field.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub updates_off: bool,
    /// macOS only: "Download and install updates automatically" is off, so Sparkle asks before it downloads.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub updates_install_off: bool,
    /// The port the server's phone answer named the last time the front started from it. The next start uses it when the answer is
    /// missing (the server is still starting), so phones keep finding the same port. None until a front started from an answer.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub front_port: Option<u16>,
    /// The address, name and node id of the same usable answer as `front_port`. A restarted app starts the front with them while the
    /// server does not answer yet, so a client on the Tailscale address finds the same front again.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub front_address: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub front_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub front_node_id: Option<String>,
    /// The Inbox's grouping the person picked: `source`, `date` or `none`. None until they pick, which shows By date.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub inbox_grouping: Option<String>,
    /// "Send voice notes automatically" is off: a finished voice note lands in the message field. Stored as "off" so the default, on
    /// (the Mac's `sendAfterDictation`), needs no field.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub send_after_dictation_off: bool,
}

impl DesktopSettings {
    /// A finished voice note is sent at once. On unless the person turned it off.
    pub fn send_after_dictation(&self) -> bool {
        !self.send_after_dictation_off
    }

    /// The front the last usable answer named, when there was one.
    pub fn remembered_front(&self) -> Option<crate::bundled_server::RememberedFront> {
        Some(crate::bundled_server::RememberedFront {
            address: self.front_address.clone()?,
            port: self.front_port?,
            name: self.front_name.clone(),
            node_id: self.front_node_id.clone(),
        })
    }

    /// Remembers the front of a usable answer. Nothing else writes these fields.
    pub fn remember_front(&mut self, front: &crate::bundled_server::RememberedFront) {
        self.front_address = Some(front.address.clone());
        self.front_port = Some(front.port);
        self.front_name = front.name.clone();
        self.front_node_id = front.node_id.clone();
    }
}

fn is_medium_pet(size: &PetSize) -> bool {
    *size == PetSize::Medium
}

fn is_medium(size: &TextSize) -> bool {
    *size == TextSize::Medium
}

/// `IRONPET_DESKTOP_CONFIG`, a folder that holds the pairing and settings files instead of the user's app-data folder. Tests and
/// throwaway runs set it so they never touch the real pairing.
pub fn config_dir_override() -> Option<PathBuf> {
    std::env::var_os("IRONPET_DESKTOP_CONFIG").filter(|v| !v.is_empty()).map(PathBuf::from)
}

/// One JSON file next to the pairing file.
pub struct SettingsStore {
    path: PathBuf,
}

impl SettingsStore {
    pub fn new(path: impl Into<PathBuf>) -> Self {
        Self { path: path.into() }
    }

    /// `desktop-settings.json` in the folder of the pairing file.
    pub fn default_path() -> Option<PathBuf> {
        Some(PairingStore::default_path()?.with_file_name("desktop-settings.json"))
    }

    /// Saves where IronPet runs. Does nothing when the config folder is unknown, so no file lands in the current folder.
    pub fn remember_server_choice(local: bool) {
        if let Some(path) = Self::default_path() {
            Self::new(path).update(|s| s.server_choice = Some(if local { ServerChoice::Local } else { ServerChoice::Remote }));
        }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    /// The saved settings, or the defaults when the file is missing or unreadable.
    pub fn load(&self) -> DesktopSettings {
        std::fs::read_to_string(&self.path)
            .ok()
            .and_then(|text| serde_json::from_str(&text).ok())
            .unwrap_or_default()
    }

    pub fn save(&self, settings: &DesktopSettings) -> std::io::Result<()> {
        if let Some(dir) = self.path.parent() {
            std::fs::create_dir_all(dir)?;
        }
        let text = serde_json::to_string_pretty(settings).map_err(std::io::Error::other)?;
        let temp = self.path.with_extension("json.tmp");
        std::fs::write(&temp, text)?;
        std::fs::rename(&temp, &self.path)
    }

    /// Loads, changes and saves in one step. The change is kept even when the file cannot be written, so the run goes on.
    pub fn update(&self, change: impl FnOnce(&mut DesktopSettings)) -> DesktopSettings {
        let mut settings = self.load();
        change(&mut settings);
        if let Err(e) = self.save(&settings) {
            eprintln!("ironpet: cannot save the settings: {e}");
        }
        settings
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_pet_sizes_are_the_macs_three_scales_of_the_sprite_cell() {
        assert_eq!(PetSize::ALL.map(PetSize::scale), [0.48, 0.6, 0.75]);
        assert_eq!(PetSize::ALL.map(PetSize::label), ["Small", "Medium", "Large"]);
        let (w, h) = PetSize::Medium.window();
        assert_eq!((w.round(), h.round()), (115.0, 125.0), "Medium is 0.6 of 192 by 208");
        assert!(PetSize::Small.window().0 < w && w < PetSize::Large.window().0);
        assert_eq!(PetSize::default(), PetSize::Medium);
    }

    #[test]
    fn the_pet_origin_round_trips_and_a_fresh_file_has_none() {
        let with = serde_json::to_string(&DesktopSettings { pet_origin: Some((-120, 340)), ..Default::default() }).unwrap();
        assert!(with.contains("\"pet_origin\":[-120,340]"), "{with}");
        assert_eq!(serde_json::from_str::<DesktopSettings>(&with).unwrap().pet_origin, Some((-120, 340)));
        assert_eq!(serde_json::from_str::<DesktopSettings>("{}").unwrap().pet_origin, None);
        assert!(!serde_json::to_string(&DesktopSettings::default()).unwrap().contains("pet_origin"));
    }

    #[test]
    fn pet_size_round_trips_with_the_macs_names_and_an_old_or_unknown_value_reads_as_medium() {
        for (size, name) in [(PetSize::Small, "small"), (PetSize::Large, "large")] {
            let text = serde_json::to_string(&DesktopSettings { pet_size: size, ..Default::default() }).unwrap();
            assert!(text.contains(&format!("\"pet_size\":\"{name}\"")), "{text}");
            assert_eq!(serde_json::from_str::<DesktopSettings>(&text).unwrap().pet_size, size);
        }
        let medium = serde_json::to_string(&DesktopSettings::default()).unwrap();
        assert!(!medium.contains("pet_size"), "Medium needs no field");
        assert_eq!(serde_json::from_str::<DesktopSettings>("{}").unwrap().pet_size, PetSize::Medium);
        assert_eq!(serde_json::from_str::<DesktopSettings>("{\"pet_size\":\"huge\"}").unwrap().pet_size, PetSize::Medium);
    }

    #[test]
    fn the_remembered_front_port_round_trips_and_an_old_file_without_it_loads() {
        let with = DesktopSettings { front_port: Some(47380), ..Default::default() };
        let text = serde_json::to_string(&with).unwrap();
        assert!(text.contains("\"front_port\":47380"));
        assert_eq!(serde_json::from_str::<DesktopSettings>(&text).unwrap().front_port, Some(47380));
        let without = serde_json::to_string(&DesktopSettings::default()).unwrap();
        assert!(!without.contains("front_port"), "no field when there is no port");
        assert_eq!(serde_json::from_str::<DesktopSettings>("{\"sidebar_collapsed\":true}").unwrap().front_port, None);
    }

    #[test]
    fn send_voice_notes_automatically_is_on_by_default_and_the_choice_is_kept() {
        assert!(DesktopSettings::default().send_after_dictation());
        assert!(serde_json::from_str::<DesktopSettings>("{\"sidebar_collapsed\":true}").unwrap().send_after_dictation());
        assert!(!serde_json::to_string(&DesktopSettings::default()).unwrap().contains("send_after"));
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("s.json");
        SettingsStore::new(&path).update(|s| s.send_after_dictation_off = true);
        assert!(!SettingsStore::new(&path).load().send_after_dictation());
        SettingsStore::new(&path).update(|s| s.send_after_dictation_off = false);
        assert!(SettingsStore::new(&path).load().send_after_dictation());
    }

    #[test]
    fn an_old_file_loads_and_the_front_is_written_only_after_a_usable_answer() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("s.json");
        std::fs::write(&path, r#"{"sidebar_collapsed": true, "front_port": 47380}"#).unwrap();
        let old = SettingsStore::new(&path).load();
        assert!(old.sidebar_collapsed);
        assert_eq!((old.front_address.clone(), old.front_name.clone(), old.front_node_id.clone()), (None, None, None));
        assert_eq!(old.remembered_front(), None, "a port alone is not a front");
        SettingsStore::new(&path).update(|s| s.sidebar_collapsed = false);
        let text = std::fs::read_to_string(&path).unwrap();
        assert!(!text.contains("front_address") && !text.contains("front_name") && !text.contains("front_node_id"));

        let front = crate::bundled_server::RememberedFront { address: "100.64.0.9".into(), port: 47380, name: Some("Test".into()), node_id: Some("n1".into()) };
        SettingsStore::new(&path).update(|s| s.remember_front(&front));
        assert_eq!(SettingsStore::new(&path).load().remembered_front(), Some(front));
    }

    #[test]
    fn the_inbox_grouping_is_by_date_until_picked_and_then_kept_after_a_restart() {
        use crate::inbox::GroupBy;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("s.json");
        assert_eq!(GroupBy::from_saved(SettingsStore::new(&path).load().inbox_grouping.as_deref()), GroupBy::Date);
        assert!(!std::fs::read_to_string(&path).unwrap_or_default().contains("inbox_grouping"));
        SettingsStore::new(&path).update(|s| s.inbox_grouping = Some(GroupBy::Source.key().into()));
        let again = SettingsStore::new(&path).load();
        assert_eq!(GroupBy::from_saved(again.inbox_grouping.as_deref()), GroupBy::Source);
    }

    #[test]
    fn the_inbox_panel_width_is_kept_after_a_restart_and_an_old_file_still_loads() {
        use crate::tasks::{saved_panel_width, PANEL_WIDTH};
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("s.json");
        assert_eq!(SettingsStore::new(&path).load().inbox_panel_width, None);
        assert_eq!(saved_panel_width(None, 1400.0), PANEL_WIDTH);
        assert!(!std::fs::read_to_string(&path).unwrap_or_default().contains("inbox_panel_width"));
        SettingsStore::new(&path).update(|s| s.inbox_panel_width = Some(420));
        let again = SettingsStore::new(&path).load();
        assert_eq!(again.inbox_panel_width, Some(420));
        assert_eq!(saved_panel_width(again.inbox_panel_width, 1400.0), 420.0);
        // A file written before the field existed loads with the default.
        std::fs::write(&path, r#"{"sidebar_collapsed":true}"#).unwrap();
        let old = SettingsStore::new(&path).load();
        assert!(old.sidebar_collapsed);
        assert_eq!(old.inbox_panel_width, None);
    }

    #[test]
    fn a_missing_file_gives_the_defaults() {
        let dir = tempfile::tempdir().unwrap();
        let store = SettingsStore::new(dir.path().join("s.json"));
        assert_eq!(store.load(), DesktopSettings::default());
        assert!(!store.load().sidebar_collapsed);
    }

    #[test]
    fn settings_survive_a_restart() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("nested").join("s.json");
        SettingsStore::new(&path).update(|s| {
            s.sidebar_collapsed = true;
            s.hotkey = Some("Ctrl+Shift+P".into());
            s.theme = ThemeChoice::Light;
        });
        let again = SettingsStore::new(&path).load();
        assert!(again.sidebar_collapsed);
        assert!(!again.onboarding_done);
        assert_eq!(again.hotkey.as_deref(), Some("Ctrl+Shift+P"));
        assert_eq!(again.theme, ThemeChoice::Light);
    }

    #[test]
    fn updates_are_on_unless_the_person_turned_them_off() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("s.json");
        assert!(!SettingsStore::new(&path).load().updates_off);
        std::fs::write(&path, r#"{"sidebar_collapsed": true}"#).unwrap();
        let old = SettingsStore::new(&path).load();
        assert!(!old.updates_off && !old.updates_install_off, "a file from before the setting keeps updates on");
        SettingsStore::new(&path).update(|s| s.updates_off = true);
        assert!(SettingsStore::new(&path).load().updates_off);
        SettingsStore::new(&path).update(|s| s.updates_off = false);
        assert!(!std::fs::read_to_string(&path).unwrap().contains("updates_off"));
    }

    #[test]
    fn the_window_and_pet_settings_stay_on_this_computer_and_an_old_file_loads_unchanged() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("s.json");
        std::fs::write(&path, r#"{"sidebar_collapsed": true}"#).unwrap();
        let old = SettingsStore::new(&path).load();
        assert_eq!(old.text_size, TextSize::Medium);
        assert!(!old.auto_hide && !old.pet_hidden && !old.pet_below_others && !old.system_notifications_off);
        assert!(!std::fs::read_to_string(&path).unwrap().contains("text_size"));

        SettingsStore::new(&path).update(|s| {
            s.text_size = TextSize::ExtraLarge;
            s.auto_hide = true;
            s.pet_hidden = true;
            s.pet_below_others = true;
            s.system_notifications_off = true;
        });
        let again = SettingsStore::new(&path).load();
        assert_eq!(again.text_size, TextSize::ExtraLarge);
        assert!(again.auto_hide && again.pet_hidden && again.pet_below_others && again.system_notifications_off);

        SettingsStore::new(&path).update(|s| *s = DesktopSettings::default());
        let text = std::fs::read_to_string(&path).unwrap();
        for key in ["text_size", "auto_hide", "pet_hidden", "pet_below_others", "system_notifications_off"] {
            assert!(!text.contains(key), "{key} is written only when it differs from the default");
        }
    }

    #[test]
    fn an_unreadable_file_gives_the_defaults() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("s.json");
        std::fs::write(&path, "not json").unwrap();
        assert_eq!(SettingsStore::new(path).load(), DesktopSettings::default());
    }
}
