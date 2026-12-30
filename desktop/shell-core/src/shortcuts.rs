//! The shortcuts of the Keyboard shortcuts page. Ten are global on a Mac build, six elsewhere: open the chat, the two screen pictures, the reply draft,
//! copy version, the voice note, dictation into any app, the spoken message, the meeting's Start or stop and the desktop agent. Each is a combination the person types, kept in the desktop app's own settings because a
//! shortcut belongs to the computer that registers it. The rest are fixed keys of the shell's own windows, listed read-only. This module
//! decides the defaults, which settings field holds which shortcut, the groups of the page, and refuses a combination another
//! shortcut already uses in an overlapping place, as the Mac does.

use crate::desktop_settings::DesktopSettings;
use crate::hotkey::{Hotkey, DEFAULT_HOTKEY};

/// The global shortcuts, one row each on the Keyboard shortcuts page.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Shortcut {
    /// Opens the chat window from any app.
    OpenChat,
    /// Starts and stops a voice note in the chat (held, or pressed twice, as Hold to talk says).
    Voice,
    /// Types what you say into the app that has the cursor.
    Dictation,
    /// Records one spoken message and sends it to the chat.
    Spoken,
    /// Attaches a picture of the front window to the chat. macOS only.
    CaptureWindow,
    /// Attaches a picture of an area the person selects. macOS only.
    CaptureRegion,
    /// Copies the app's version text to the clipboard.
    CopyVersion,
    /// Drafts a reply for the field in focus in another app, as the Mac's reply draft shortcut does. macOS only.
    ReplyDraft,
    /// The Meetings page's Start or stop. Off until the person sets one.
    Meeting,
    /// Records a request and lets the voice agent carry it out on this computer. Offered on a Mac and on Windows, not on Linux.
    DesktopAgent,
}

/// Where a shortcut works. The page groups its rows by scope.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Scope {
    /// Any app, because the operating system holds the keys.
    Anywhere,
    /// While a voice note or spoken message is recording.
    Listening,
    /// In the chat window.
    Chat,
    /// In every text field of the shell.
    TextFields,
}

impl Scope {
    pub const ALL: [Scope; 4] = [Scope::Anywhere, Scope::Listening, Scope::Chat, Scope::TextFields];

    pub fn title(self) -> &'static str {
        match self {
            Scope::Anywhere => "Anywhere",
            Scope::Listening => "While listening",
            Scope::Chat => "Chat",
            Scope::TextFields => "Text fields",
        }
    }

    /// Whether a key in one scope can collide with a key in the other. Anywhere overlaps every scope, as on the Mac.
    pub fn overlaps(self, other: Scope) -> bool {
        self == Scope::Anywhere || other == Scope::Anywhere || self == other
    }
}

impl Shortcut {
    /// Every global shortcut of a Mac, in the order of the page.
    const MAC: [Shortcut; 10] = [
        Shortcut::OpenChat,
        Shortcut::CaptureWindow,
        Shortcut::CaptureRegion,
        Shortcut::ReplyDraft,
        Shortcut::CopyVersion,
        Shortcut::Voice,
        Shortcut::Dictation,
        Shortcut::Spoken,
        Shortcut::Meeting,
        Shortcut::DesktopAgent,
    ];
    /// Windows has reply drafts (UI Automation reads the field and the window around it) and the voice agent. The screen pictures are
    /// the Mac's.
    const WINDOWS: [Shortcut; 8] = [
        Shortcut::OpenChat,
        Shortcut::ReplyDraft,
        Shortcut::CopyVersion,
        Shortcut::Voice,
        Shortcut::Dictation,
        Shortcut::Spoken,
        Shortcut::Meeting,
        Shortcut::DesktopAgent,
    ];
    /// Linux has no reply drafts: no way to read another app's field or to write into it that works on both X11 and Wayland.
    const LINUX: [Shortcut; 6] =
        [Shortcut::OpenChat, Shortcut::CopyVersion, Shortcut::Voice, Shortcut::Dictation, Shortcut::Spoken, Shortcut::Meeting];

    /// Every global shortcut of this system, in the order of the page. Reply drafts, the voice agent and the screen pictures need
    /// Accessibility, the microphone or Screen Recording on a Mac, so the other systems list only what they have.
    #[cfg(target_os = "macos")]
    pub const ALL: [Shortcut; 10] = Self::MAC;
    #[cfg(windows)]
    pub const ALL: [Shortcut; 8] = Self::WINDOWS;
    #[cfg(not(any(target_os = "macos", windows)))]
    pub const ALL: [Shortcut; 6] = Self::LINUX;

    /// The shortcuts `platform` offers. The platform is an argument so a test on one system can check another.
    pub fn all_for(platform: crate::reply_draft_settings::Platform) -> &'static [Shortcut] {
        use crate::reply_draft_settings::Platform;
        match platform {
            Platform::Macos => &Self::MAC,
            Platform::Windows => &Self::WINDOWS,
            Platform::Linux => &Self::LINUX,
        }
    }

    /// Whether this system has the shortcut.
    pub fn offered(self) -> bool {
        Self::ALL.contains(&self)
    }

    /// The shortcuts this system offers, in the order of the page.
    pub fn offered_all() -> impl Iterator<Item = Shortcut> {
        Self::ALL.into_iter()
    }

    pub fn title(self) -> &'static str {
        match self {
            Shortcut::OpenChat => "Open chat",
            Shortcut::Voice => "Voice note",
            Shortcut::Dictation => "Dictation",
            Shortcut::Spoken => "Spoken message",
            Shortcut::CaptureWindow => "Ask about front window",
            Shortcut::CaptureRegion => "Ask about a region",
            Shortcut::CopyVersion => "Copy version",
            Shortcut::ReplyDraft => "Reply draft",
            Shortcut::Meeting => "Start or stop a meeting",
            Shortcut::DesktopAgent => "Desktop agent",
        }
    }

    /// The one line under the title.
    pub fn detail(self) -> &'static str {
        match self {
            Shortcut::OpenChat => "Opens the chat window from any app.",
            Shortcut::Voice => "Starts and stops a voice note.",
            Shortcut::Dictation => "Types what you say into the focused field of any app.",
            Shortcut::Spoken => "Records one spoken message and sends it to the chat.",
            Shortcut::CaptureWindow => "Attaches a picture of the front window to the chat.",
            Shortcut::CaptureRegion => "Attaches a picture of the area you select to the chat.",
            Shortcut::CopyVersion => "Copies the version of IronPet to the clipboard.",
            Shortcut::ReplyDraft => "Writes a reply into the focused field of another app.",
            Shortcut::Meeting => "Stops the meeting that is recording.",
            Shortcut::DesktopAgent => "Records a request and lets the desktop agent carry it out.",
        }
    }

    pub fn scope(self) -> Scope {
        Scope::Anywhere
    }

    /// The combination until the person picks another. The Mac's defaults with Command written as Ctrl.
    pub fn default_text(self) -> &'static str {
        match self {
            Shortcut::OpenChat => DEFAULT_HOTKEY,
            Shortcut::Voice => "Ctrl+Alt+V",
            Shortcut::Dictation => "Ctrl+Shift+Space",
            Shortcut::Spoken => "Ctrl+Alt+M",
            // The Mac's default, Ctrl+Option+R, with Option written as Alt. Systems without reply drafts leave it off.
            Shortcut::ReplyDraft if cfg!(any(target_os = "macos", windows)) => "Ctrl+Alt+R",
            Shortcut::ReplyDraft => "",
            // The Mac sets none, so a combination is never taken from another app until the person picks one.
            Shortcut::Meeting => "",
            Shortcut::DesktopAgent => "Ctrl+Alt+D",
            // The Mac's ⌥⇧⌘G and ⌃⌥⌘G, written in the order the chip shows the modifiers. Offered only on a Mac build.
            Shortcut::CaptureWindow if cfg!(target_os = "macos") => "Alt+Shift+Cmd+G",
            Shortcut::CaptureRegion if cfg!(target_os = "macos") => "Ctrl+Alt+Cmd+G",
            Shortcut::CaptureWindow | Shortcut::CaptureRegion => "",
            // The Mac sets none.
            Shortcut::CopyVersion => "",
        }
    }

    /// The saved text: `None` is the default and an empty text is off.
    pub fn saved(self, settings: &DesktopSettings) -> Option<&str> {
        match self {
            Shortcut::OpenChat => settings.hotkey.as_deref(),
            Shortcut::Voice => settings.voice_hotkey.as_deref(),
            Shortcut::Dictation => settings.dictation_hotkey.as_deref(),
            Shortcut::Spoken => settings.spoken_hotkey.as_deref(),
            Shortcut::CaptureWindow => settings.capture_window_hotkey.as_deref(),
            Shortcut::CaptureRegion => settings.capture_region_hotkey.as_deref(),
            Shortcut::CopyVersion => settings.copy_version_hotkey.as_deref(),
            Shortcut::ReplyDraft => settings.reply_draft_hotkey.as_deref(),
            Shortcut::Meeting => settings.meeting_hotkey.as_deref(),
            Shortcut::DesktopAgent => settings.desktop_agent_hotkey.as_deref(),
        }
    }

    fn slot(self, settings: &mut DesktopSettings) -> &mut Option<String> {
        match self {
            Shortcut::OpenChat => &mut settings.hotkey,
            Shortcut::Voice => &mut settings.voice_hotkey,
            Shortcut::Dictation => &mut settings.dictation_hotkey,
            Shortcut::Spoken => &mut settings.spoken_hotkey,
            Shortcut::CaptureWindow => &mut settings.capture_window_hotkey,
            Shortcut::CaptureRegion => &mut settings.capture_region_hotkey,
            Shortcut::CopyVersion => &mut settings.copy_version_hotkey,
            Shortcut::ReplyDraft => &mut settings.reply_draft_hotkey,
            Shortcut::Meeting => &mut settings.meeting_hotkey,
            Shortcut::DesktopAgent => &mut settings.desktop_agent_hotkey,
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

/// A key the shell handles inside its own windows. The page lists it and cannot change it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FixedKey {
    pub title: &'static str,
    pub detail: &'static str,
    pub scope: Scope,
    /// The keys as shown.
    pub keys: String,
}

impl FixedKey {
    /// The keys as a combination, for the conflict check. `None` for a key without a modifier, such as Esc, which no global
    /// shortcut can use.
    pub fn hotkey(&self) -> Option<Hotkey> {
        Hotkey::parse(&self.keys).ok()
    }
}

/// The fixed keys, in the order of the page. The text-field keys use Cmd on a Mac build, as the text input binds them.
pub fn fixed_keys() -> Vec<FixedKey> {
    let modifier = if cfg!(target_os = "macos") { "Cmd" } else { "Ctrl" };
    let key = |title, detail, scope, keys: &str| FixedKey { title, detail, scope, keys: keys.to_string() };
    vec![
        key("Cancel a voice note or spoken message", "Discards the recording.", Scope::Listening, "Esc"),
        key("Send", "Sends the message.", Scope::Chat, "Enter"),
        key("Stop the reply", "Stops a running reply, or ends a spoken conversation.", Scope::Chat, "Esc"),
        key("Select all", "Selects all the text in the field.", Scope::TextFields, &format!("{modifier}+A")),
        key("Copy", "Copies the selected text.", Scope::TextFields, &format!("{modifier}+C")),
        key("Cut", "Cuts the selected text.", Scope::TextFields, &format!("{modifier}+X")),
        key("Paste", "Pastes the clipboard.", Scope::TextFields, &format!("{modifier}+V")),
    ]
}

/// One row of the page.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Row {
    Global(Shortcut),
    Fixed(FixedKey),
}

/// A scope and its rows.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Group {
    pub scope: Scope,
    pub rows: Vec<Row>,
}

/// The page: every scope in order with its rows.
pub fn groups() -> Vec<Group> {
    let fixed = fixed_keys();
    Scope::ALL
        .into_iter()
        .map(|scope| {
            let mut rows: Vec<Row> = Shortcut::offered_all().filter(|s| s.scope() == scope).map(Row::Global).collect();
            rows.extend(fixed.iter().filter(|k| k.scope == scope).cloned().map(Row::Fixed));
            Group { scope, rows }
        })
        .collect()
}

/// The title of the shortcut or fixed key that is already on `hotkey` in a place that overlaps `scope`, skipping the row being set.
fn used_by(settings: &DesktopSettings, skip: Option<Shortcut>, scope: Scope, hotkey: &Hotkey) -> Option<&'static str> {
    let global = Shortcut::offered_all()
        .filter(|s| Some(*s) != skip && scope.overlaps(s.scope()))
        .find(|s| s.hotkey(settings).as_ref() == Some(hotkey))
        .map(Shortcut::title);
    global.or_else(|| fixed_keys().into_iter().find(|k| scope.overlaps(k.scope) && k.hotkey().as_ref() == Some(hotkey)).map(|k| k.title))
}

/// Checks and saves the text the person typed for a shortcut. Empty turns it off. A combination that does not parse, or that another
/// shortcut or fixed key uses, is refused with the line to show, and nothing changes.
pub fn set(settings: &mut DesktopSettings, shortcut: Shortcut, typed: &str) -> Result<(), String> {
    let text = typed.trim();
    if !text.is_empty() {
        let hotkey = Hotkey::parse(text).map_err(|e| format!("{e}."))?;
        if let Some(other) = used_by(settings, Some(shortcut), shortcut.scope(), &hotkey) {
            return Err(format!("{text} is already used by {other}."));
        }
    }
    *shortcut.slot(settings) = Some(text.to_string());
    Ok(())
}

/// Puts the default back.
pub fn reset(settings: &mut DesktopSettings, shortcut: Shortcut) {
    *shortcut.slot(settings) = None;
}

/// Puts every default back.
pub fn reset_all(settings: &mut DesktopSettings) {
    for shortcut in Shortcut::ALL {
        reset(settings, shortcut);
    }
}

/// Combinations Windows or a common Linux desktop already uses.
const SYSTEM_SHORTCUTS: [&str; 14] = [
    "Win+L",
    "Win+D",
    "Win+E",
    "Win+R",
    "Win+Tab",
    "Win+Space",
    "Alt+Tab",
    "Alt+F4",
    "Alt+F2",
    "Ctrl+Alt+Delete",
    "Ctrl+Shift+Escape",
    "Ctrl+Escape",
    "Ctrl+Alt+T",
    "Ctrl+Alt+L",
];

/// A line to show under a shortcut whose combination the system probably uses. It is a warning, the combination is still saved.
pub fn system_warning(hotkey: &Hotkey) -> Option<String> {
    SYSTEM_SHORTCUTS
        .into_iter()
        .find(|text| Hotkey::parse(text).as_ref() == Ok(hotkey))
        .map(|text| format!("Windows or your desktop may already use {text}."))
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

    fn titles(group: &Group) -> Vec<String> {
        group
            .rows
            .iter()
            .map(|row| match row {
                Row::Global(s) => s.title().to_string(),
                Row::Fixed(k) => k.title.to_string(),
            })
            .collect()
    }

    /// The desktop agent's shortcut is in the registration list on a Mac only for now, and never on Linux: nothing listens for it there.
    #[test]
    fn the_desktop_agent_shortcut_is_never_offered_on_linux() {
        if cfg!(target_os = "linux") {
            assert!(!Shortcut::DesktopAgent.offered());
            assert!(!Shortcut::offered_all().any(|s| s == Shortcut::DesktopAgent));
        }
    }

    fn titles_offered() -> Vec<&'static str> {
        if cfg!(windows) {
            vec!["Open chat", "Reply draft", "Copy version", "Voice note", "Dictation", "Spoken message", "Start or stop a meeting", "Desktop agent"]
        } else if cfg!(target_os = "macos") {
            vec![
                "Open chat",
                "Ask about front window",
                "Ask about a region",
                "Reply draft",
                "Copy version",
                "Voice note",
                "Dictation",
                "Spoken message",
                "Start or stop a meeting",
                "Desktop agent",
            ]
        } else {
            vec!["Open chat", "Copy version", "Voice note", "Dictation", "Spoken message", "Start or stop a meeting"]
        }
    }

    #[test]
    fn the_defaults_parse_and_differ_from_each_other() {
        let settings = DesktopSettings::default();
        let mut seen = Vec::new();
        for shortcut in Shortcut::offered_all().filter(|s| *s != Shortcut::Meeting && *s != Shortcut::CopyVersion) {
            let hotkey = shortcut.hotkey(&settings).expect("a default that parses");
            assert!(!seen.contains(&hotkey), "{shortcut:?} repeats a combination");
            seen.push(hotkey);
        }
        assert_eq!(Shortcut::OpenChat.text(&settings), DEFAULT_HOTKEY);
    }

    #[test]
    fn the_page_lists_the_groups_rows_and_default_keys_in_order() {
        let groups = groups();
        let scopes: Vec<_> = groups.iter().map(|g| g.scope.title()).collect();
        assert_eq!(scopes, ["Anywhere", "While listening", "Chat", "Text fields"]);
        assert_eq!(titles(&groups[0]), titles_offered());
        assert_eq!(titles(&groups[1]), ["Cancel a voice note or spoken message"]);
        assert_eq!(titles(&groups[2]), ["Send", "Stop the reply"]);
        assert_eq!(titles(&groups[3]), ["Select all", "Copy", "Cut", "Paste"]);

        let settings = DesktopSettings::default();
        let shown: Vec<String> = Shortcut::ALL.iter().map(|s| s.text(&settings)).collect();
        let defaults: Vec<&str> = if cfg!(target_os = "macos") {
            // Open chat, the two screen pictures, reply draft, copy version (off), voice, dictation, spoken, meeting (off), desktop agent.
            vec![
                "Ctrl+Alt+Space",
                "Alt+Shift+Cmd+G",
                "Ctrl+Alt+Cmd+G",
                "Ctrl+Alt+R",
                "",
                "Ctrl+Alt+V",
                "Ctrl+Shift+Space",
                "Ctrl+Alt+M",
                "",
                "Ctrl+Alt+D",
            ]
        } else if cfg!(windows) {
            vec!["Ctrl+Alt+Space", "Ctrl+Alt+R", "", "Ctrl+Alt+V", "Ctrl+Shift+Space", "Ctrl+Alt+M", "", "Ctrl+Alt+D"]
        } else {
            vec!["Ctrl+Alt+Space", "", "Ctrl+Alt+V", "Ctrl+Shift+Space", "Ctrl+Alt+M", ""]
        };
        assert_eq!(shown, defaults);
        let keys: Vec<String> = fixed_keys().into_iter().map(|k| k.keys).collect();
        let modifier = if cfg!(target_os = "macos") { "Cmd" } else { "Ctrl" };
        let text_keys: Vec<String> = ["A", "C", "X", "V"].iter().map(|k| format!("{modifier}+{k}")).collect();
        assert_eq!(keys[..3], ["Esc", "Enter", "Esc"]);
        assert_eq!(keys[3..], text_keys[..]);
        for k in fixed_keys() {
            assert!(!k.detail.is_empty(), "{} has a detail", k.title);
        }
    }

    #[test]
    fn the_desktop_agent_shortcut_is_saved_in_its_own_field() {
        let mut settings = DesktopSettings::default();
        assert_eq!(Shortcut::DesktopAgent.title(), "Desktop agent");
        assert_eq!(Shortcut::DesktopAgent.detail(), "Records a request and lets the desktop agent carry it out.");
        assert_eq!(Shortcut::DesktopAgent.text(&settings), "Ctrl+Alt+D");
        set(&mut settings, Shortcut::DesktopAgent, "Ctrl+Alt+J").unwrap();
        assert_eq!(settings.desktop_agent_hotkey.as_deref(), Some("Ctrl+Alt+J"));
        assert!(settings.hotkey.is_none() && settings.meeting_hotkey.is_none());
        reset(&mut settings, Shortcut::DesktopAgent);
        assert_eq!(settings.desktop_agent_hotkey, None);
    }

    #[test]
    fn the_screen_and_version_shortcuts_are_saved_in_their_own_fields() {
        let mut settings = DesktopSettings::default();
        assert_eq!(Shortcut::CaptureWindow.title(), "Ask about front window");
        assert_eq!(Shortcut::CaptureRegion.title(), "Ask about a region");
        assert_eq!(Shortcut::CopyVersion.title(), "Copy version");
        assert_eq!(Shortcut::CopyVersion.text(&settings), "");
        assert_eq!(Shortcut::CopyVersion.hotkey(&settings), None);
        set(&mut settings, Shortcut::CaptureWindow, "Ctrl+Alt+J").unwrap();
        set(&mut settings, Shortcut::CaptureRegion, "Ctrl+Alt+K").unwrap();
        set(&mut settings, Shortcut::CopyVersion, "Ctrl+Alt+U").unwrap();
        assert_eq!(settings.capture_window_hotkey.as_deref(), Some("Ctrl+Alt+J"));
        assert_eq!(settings.capture_region_hotkey.as_deref(), Some("Ctrl+Alt+K"));
        assert_eq!(settings.copy_version_hotkey.as_deref(), Some("Ctrl+Alt+U"));
        assert!(settings.hotkey.is_none() && settings.meeting_hotkey.is_none() && settings.desktop_agent_hotkey.is_none());
        // Off, then back to the default.
        set(&mut settings, Shortcut::CaptureWindow, "").unwrap();
        assert_eq!(Shortcut::CaptureWindow.hotkey(&settings), None);
        for shortcut in [Shortcut::CaptureWindow, Shortcut::CaptureRegion, Shortcut::CopyVersion] {
            reset(&mut settings, shortcut);
            assert_eq!(shortcut.saved(&settings), None);
        }
        // Two shortcuts cannot share a combination.
        set(&mut settings, Shortcut::CopyVersion, "Ctrl+Alt+U").unwrap();
        assert_eq!(set(&mut settings, Shortcut::Voice, "Ctrl+Alt+U"), Err("Ctrl+Alt+U is already used by Copy version.".into()));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn the_mac_defaults_of_the_screen_shortcuts_are_the_same_as_the_swift_apps() {
        let settings = DesktopSettings::default();
        assert_eq!(Shortcut::CaptureWindow.text(&settings), "Alt+Shift+Cmd+G");
        assert_eq!(Shortcut::CaptureRegion.text(&settings), "Ctrl+Alt+Cmd+G");
        assert!(Shortcut::CaptureWindow.hotkey(&settings).is_some());
        assert!(Shortcut::CaptureRegion.hotkey(&settings).is_some());
    }

    #[test]
    fn typing_saves_empty_turns_off_and_reset_brings_the_default_back() {
        let mut settings = DesktopSettings::default();
        set(&mut settings, Shortcut::Voice, " Ctrl+Shift+F9 ").unwrap();
        assert_eq!(Shortcut::Voice.text(&settings), "Ctrl+Shift+F9");
        set(&mut settings, Shortcut::Voice, "").unwrap();
        assert_eq!(Shortcut::Voice.hotkey(&settings), None);
        assert_eq!(settings.voice_hotkey.as_deref(), Some(""));
        reset(&mut settings, Shortcut::Voice);
        assert_eq!(settings.voice_hotkey, None);
        assert_eq!(Shortcut::Voice.text(&settings), "Ctrl+Alt+V");
    }

    #[test]
    fn open_chat_can_be_off() {
        let mut settings = DesktopSettings::default();
        set(&mut settings, Shortcut::OpenChat, "").unwrap();
        assert_eq!(settings.hotkey.as_deref(), Some(""));
        assert_eq!(Shortcut::OpenChat.hotkey(&settings), None);
        assert_eq!(Shortcut::OpenChat.text(&settings), "");
    }

    #[test]
    fn a_combination_in_use_names_its_shortcut_and_changes_nothing() {
        let mut settings = DesktopSettings::default();
        assert_eq!(set(&mut settings, Shortcut::Dictation, "Ctrl+Alt+Space"), Err("Ctrl+Alt+Space is already used by Open chat.".into()));
        assert_eq!(set(&mut settings, Shortcut::Voice, "Ctrl+Shift+Space"), Err("Ctrl+Shift+Space is already used by Dictation.".into()));
        assert!(set(&mut settings, Shortcut::Voice, "V").is_err());
        assert_eq!(settings.voice_hotkey, None);
        assert_eq!(settings.dictation_hotkey, None);
        // The shortcut's own combination is not a conflict with itself.
        assert!(set(&mut settings, Shortcut::Voice, "Ctrl+Alt+V").is_ok());
    }

    #[test]
    fn open_chat_goes_through_the_same_check() {
        let mut settings = DesktopSettings::default();
        assert_eq!(set(&mut settings, Shortcut::OpenChat, "Ctrl+Alt+V"), Err("Ctrl+Alt+V is already used by Voice note.".into()));
        assert_eq!(settings.hotkey, None);
        set(&mut settings, Shortcut::OpenChat, "Ctrl+Alt+K").unwrap();
        assert_eq!(settings.hotkey.as_deref(), Some("Ctrl+Alt+K"));
    }

    #[test]
    fn anywhere_overlaps_every_scope_and_the_others_only_themselves() {
        for scope in Scope::ALL {
            assert!(Scope::Anywhere.overlaps(scope));
            assert!(scope.overlaps(Scope::Anywhere));
            assert!(scope.overlaps(scope));
        }
        assert!(!Scope::Chat.overlaps(Scope::TextFields));
        assert!(!Scope::Listening.overlaps(Scope::Chat));
    }

    #[test]
    fn a_global_row_cannot_take_a_text_field_key() {
        let mut settings = DesktopSettings::default();
        let modifier = if cfg!(target_os = "macos") { "Cmd" } else { "Ctrl" };
        let typed = format!("{modifier}+C");
        for shortcut in Shortcut::ALL {
            assert_eq!(set(&mut settings, shortcut, &typed), Err(format!("{typed} is already used by Copy.")));
        }
        assert_eq!(settings, DesktopSettings::default());
    }

    #[test]
    fn start_or_stop_is_off_until_set_and_then_refuses_a_combination_in_use() {
        let mut settings = DesktopSettings::default();
        assert_eq!(Shortcut::Meeting.hotkey(&settings), None);
        assert_eq!(Shortcut::Meeting.text(&settings), "");
        assert_eq!(set(&mut settings, Shortcut::Meeting, "Ctrl+Alt+V"), Err("Ctrl+Alt+V is already used by Voice note.".into()));
        set(&mut settings, Shortcut::Meeting, "Ctrl+Alt+N").unwrap();
        assert_eq!(settings.meeting_hotkey.as_deref(), Some("Ctrl+Alt+N"));
        assert!(Shortcut::Meeting.hotkey(&settings).is_some());
        assert_eq!(set(&mut settings, Shortcut::Voice, "Ctrl+Alt+N"), Err("Ctrl+Alt+N is already used by Start or stop a meeting.".into()));
        reset(&mut settings, Shortcut::Meeting);
        assert_eq!(Shortcut::Meeting.hotkey(&settings), None);
    }

    #[test]
    fn reset_all_puts_every_default_back() {
        let mut settings = DesktopSettings::default();
        set(&mut settings, Shortcut::OpenChat, "Ctrl+Alt+K").unwrap();
        set(&mut settings, Shortcut::Voice, "").unwrap();
        set(&mut settings, Shortcut::Dictation, "Ctrl+Alt+J").unwrap();
        set(&mut settings, Shortcut::Spoken, "Ctrl+Alt+H").unwrap();
        set(&mut settings, Shortcut::Meeting, "Ctrl+Alt+N").unwrap();
        set(&mut settings, Shortcut::ReplyDraft, "Ctrl+Alt+G").unwrap();
        set(&mut settings, Shortcut::CaptureWindow, "Ctrl+Alt+1").unwrap();
        set(&mut settings, Shortcut::CaptureRegion, "Ctrl+Alt+2").unwrap();
        set(&mut settings, Shortcut::CopyVersion, "Ctrl+Alt+3").unwrap();
        reset_all(&mut settings);
        for shortcut in Shortcut::ALL {
            assert_eq!(shortcut.saved(&settings), None, "{shortcut:?}");
        }
    }

    #[test]
    fn a_known_system_combination_gets_a_warning_and_a_free_one_does_not() {
        for text in SYSTEM_SHORTCUTS {
            let hotkey = Hotkey::parse(text).expect("the list parses");
            assert_eq!(system_warning(&hotkey), Some(format!("Windows or your desktop may already use {text}.")));
        }
        assert_eq!(system_warning(&Hotkey::parse("win+l").unwrap()).as_deref(), Some("Windows or your desktop may already use Win+L."));
        assert_eq!(system_warning(&Hotkey::parse("Ctrl+Alt+K").unwrap()), None);
        // A warning does not stop it being saved.
        let mut settings = DesktopSettings::default();
        assert!(set(&mut settings, Shortcut::Voice, "Alt+F4").is_ok());
    }

    #[test]
    fn this_build_offers_no_fn_key() {
        assert!(!has_fn_key_event());
        assert!(FN_NOTE.contains("Fn"));
    }
}
