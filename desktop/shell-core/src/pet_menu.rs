//! The menu that opens when the person right-clicks the pet, as data. It lists what the Mac's `PetController.makeMenu()` lists, in
//! the Mac's order: Chat with the pet, the two screen questions, Show agents, the Actions submenu with the tricks, a separator, the
//! extra items of the Mac's `hookMenuItems()` (the meeting rows, the screen capture submenu, a new desktop conversation, Hide pet,
//! Settings, Edit automations, Integrations, system notifications and Launch at login, then the version rows), a separator and Quit.
//! An item whose feature this system or this app lacks is left out.

use crate::menu::MenuAction;
use crate::notify::Target;
use crate::screen::Pause;
use crate::tricks::TRICKS;

/// What picking an item does.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PetMenuAction {
    /// Opens the main window on a screen or on Settings.
    Open(Target),
    /// Asks about the window in front (`false`) or about a region the person draws (`true`).
    Ask { region: bool },
    /// Asks the host to run the trick with this name, so the pet plays it.
    Trick(&'static str),
    /// Starts the meeting transcript, or stops it while one runs.
    Meeting,
    /// Starts the recording of a meeting in the room, through the start Settings, Meetings uses.
    RoomMeeting,
    /// One item of the screen capture submenu.
    Capture(CaptureAction),
    /// The desktop agent forgets its earlier requests.
    NewDesktopConversation,
    /// Flips "Share MCP sign-ins across folders" (`integrations.shareMCPSignIns`).
    ShareMcpSignIns,
    /// Turns "Launch at login" on or off.
    LaunchAtLogin,
    /// A tray action: hide or show the pet, copy the version, check for updates, quit.
    Tray(MenuAction),
    /// Turns "Show system notifications" on or off.
    SystemNotifications,
}

/// What an item of the screen capture submenu does.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CaptureAction {
    Pause(Pause),
    Resume,
    /// Opens the Screen page.
    ShowCaptures,
    /// Opens Settings on its Screen page.
    ScreenSettings,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PetMenuEntry {
    Item {
        action: PetMenuAction,
        label: String,
        /// The shortcut as the system writes it, shown after the label.
        shortcut: Option<String>,
        /// A check mark, for the items that are a switch.
        checked: Option<bool>,
    },
    /// A line of text that cannot be picked, such as the version.
    Info(String),
    Submenu { label: String, items: Vec<PetMenuEntry> },
    Separator,
}

/// What the menu depends on.
#[derive(Debug, Clone, Default)]
pub struct PetMenuFeatures {
    pub pet_name: String,
    /// The shortcut text of Open chat, Ask about front window and Ask about a region, as the system writes them. None when off.
    pub chat_shortcut: Option<String>,
    pub window_shortcut: Option<String>,
    pub region_shortcut: Option<String>,
    /// This system can ask about the window in front and about a region (`Shortcut::CaptureWindow` is offered).
    pub can_ask_about_screen: bool,
    /// ironpet tracks coding agents, so there is an Agents list.
    pub agents_tracked: bool,
    /// A meeting transcript is recording on this computer.
    pub meeting_recording: bool,
    /// Meeting transcripts are on in the host's settings (`meetings.enabled`). Off leaves out the meeting rows.
    pub meetings_enabled: bool,
    /// Screen capture is on in the host's settings and this app has its Screen page: `Some(true)` while it is paused. None leaves the
    /// submenu out.
    pub capture: Option<bool>,
    /// How many earlier requests the desktop agent carries into the next one. None, for a server that does not say, and 0 leave the
    /// item out.
    pub earlier_requests: Option<i64>,
    /// `integrations.shareMCPSignIns`.
    pub share_mcp_sign_ins: bool,
    /// This computer starts ironpet at login.
    pub launch_at_login: bool,
    pub pet_shown: bool,
    pub system_notifications_on: bool,
    /// The version line, `ironpet 0.7.2`.
    pub version_label: String,
    pub copy_version_shortcut: Option<String>,
    pub can_check_for_updates: bool,
}

/// What the menu reads from the host's settings and from screen capture, as the Mac reads `config.config` and `capture.privacy`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct HostFlags {
    /// `meetings.enabled`.
    pub meetings_on: bool,
    /// `screenCapture.enabled`.
    pub capture_on: bool,
    /// Screen capture is paused now. Read from `GET /v1/screen/status` while capture is on.
    pub capture_paused: bool,
    /// `integrations.shareMCPSignIns`.
    pub share_mcp_sign_ins: bool,
}

impl HostFlags {
    /// The switches of `GET /v1/settings`. A missing key is off, as the host's defaults are. `capture_paused` keeps its last value until
    /// the status is read.
    pub fn from_settings(settings: &serde_json::Value, capture_paused: bool) -> Self {
        let on = |pointer: &str| settings.pointer(pointer).and_then(|v| v.as_bool()).unwrap_or(false);
        let capture_on = on("/screenCapture/enabled");
        Self {
            meetings_on: on("/meetings/enabled"),
            capture_on,
            capture_paused: capture_on && capture_paused,
            share_mcp_sign_ins: on("/integrations/shareMCPSignIns"),
        }
    }

    /// The submenu's state: None while capture is off.
    pub fn capture(&self) -> Option<bool> {
        self.capture_on.then_some(self.capture_paused)
    }
}

fn item(action: PetMenuAction, label: impl Into<String>) -> PetMenuEntry {
    PetMenuEntry::Item { action, label: label.into(), shortcut: None, checked: None }
}

fn with_shortcut(action: PetMenuAction, label: impl Into<String>, shortcut: &Option<String>) -> PetMenuEntry {
    PetMenuEntry::Item { action, label: label.into(), shortcut: shortcut.clone(), checked: None }
}

/// The items of the screen capture submenu, as the Mac's `captureMenuItem()` lists them: the pauses, or Resume while paused, a separator,
/// then Show captures and Screen settings.
fn capture_items(paused: bool) -> Vec<PetMenuEntry> {
    let capture = |action, label: &str| item(PetMenuAction::Capture(action), label);
    let mut items = if paused {
        vec![capture(CaptureAction::Resume, "Resume capture")]
    } else {
        vec![
            capture(CaptureAction::Pause(Pause::Minutes(15)), "Pause for 15 minutes"),
            capture(CaptureAction::Pause(Pause::Minutes(60)), "Pause for 1 hour"),
            capture(CaptureAction::Pause(Pause::UntilTomorrow), "Pause until tomorrow"),
        ]
    };
    items.push(PetMenuEntry::Separator);
    items.push(capture(CaptureAction::ShowCaptures, "Show captures\u{2026}"));
    items.push(capture(CaptureAction::ScreenSettings, "Screen settings\u{2026}"));
    items
}

/// The menu, in the Mac's order.
pub fn pet_menu(f: &PetMenuFeatures) -> Vec<PetMenuEntry> {
    let name = if f.pet_name.is_empty() { "ironpet" } else { f.pet_name.as_str() };
    let mut menu = vec![with_shortcut(PetMenuAction::Open(Target::Chat), format!("Chat with {name}"), &f.chat_shortcut)];
    if f.can_ask_about_screen {
        menu.push(with_shortcut(PetMenuAction::Ask { region: false }, "Ask about front window", &f.window_shortcut));
        menu.push(with_shortcut(PetMenuAction::Ask { region: true }, "Ask about a region", &f.region_shortcut));
    }
    if f.agents_tracked {
        menu.push(item(PetMenuAction::Open(Target::Agents), "Show agents"));
    }
    // The Mac puts a separator before Stretch and before Say something.
    let mut tricks = Vec::new();
    for (ix, (trick, _)) in TRICKS.iter().enumerate() {
        if matches!(*trick, "Stretch" | "Say something") && ix > 0 {
            tricks.push(PetMenuEntry::Separator);
        }
        tricks.push(item(PetMenuAction::Trick(trick), *trick));
    }
    menu.push(PetMenuEntry::Submenu { label: "Actions".into(), items: tricks });
    menu.push(PetMenuEntry::Separator);
    // The Mac's hook items this app has. Its other items belong to features only the Mac has.
    if f.meetings_enabled {
        menu.push(item(
            PetMenuAction::Meeting,
            if f.meeting_recording { "Stop meeting transcript" } else { "Start meeting transcript\u{2026}" },
        ));
        if !f.meeting_recording {
            menu.push(item(PetMenuAction::RoomMeeting, "Record meeting in the room"));
        }
    }
    if let Some(paused) = f.capture {
        menu.push(PetMenuEntry::Submenu { label: format!("Screen capture ({})", if paused { "paused" } else { "on" }), items: capture_items(paused) });
    }
    if let Some(earlier) = f.earlier_requests.filter(|n| *n > 0) {
        let plural = if earlier == 1 { "" } else { "s" };
        menu.push(item(PetMenuAction::NewDesktopConversation, format!("New desktop conversation (remembers {earlier} request{plural})")));
    }
    menu.push(item(PetMenuAction::Tray(MenuAction::TogglePet), if f.pet_shown { "Hide pet" } else { "Show pet" }));
    menu.push(item(PetMenuAction::Open(Target::Settings), "Settings\u{2026}"));
    menu.push(item(PetMenuAction::Open(Target::Automations), "Edit automations\u{2026}"));
    menu.push(PetMenuEntry::Submenu {
        label: "Integrations".into(),
        items: vec![PetMenuEntry::Item {
            action: PetMenuAction::ShareMcpSignIns,
            label: "Share MCP sign-ins across folders\u{2026}".into(),
            shortcut: None,
            checked: Some(f.share_mcp_sign_ins),
        }],
    });
    menu.push(PetMenuEntry::Item {
        action: PetMenuAction::SystemNotifications,
        label: "Show system notifications".into(),
        shortcut: None,
        checked: Some(f.system_notifications_on),
    });
    menu.push(PetMenuEntry::Item { action: PetMenuAction::LaunchAtLogin, label: "Launch at login".into(), shortcut: None, checked: Some(f.launch_at_login) });
    if !f.version_label.is_empty() {
        menu.push(PetMenuEntry::Info(f.version_label.clone()));
    }
    menu.push(with_shortcut(PetMenuAction::Tray(MenuAction::CopyVersion), "Copy version", &f.copy_version_shortcut));
    if f.can_check_for_updates {
        menu.push(item(PetMenuAction::Tray(MenuAction::CheckForUpdates), "Check for updates\u{2026}"));
    }
    menu.push(PetMenuEntry::Separator);
    menu.push(item(PetMenuAction::Tray(MenuAction::Quit), "Quit ironpet"));
    menu
}

#[cfg(test)]
mod tests {
    use super::*;

    fn labels(menu: &[PetMenuEntry]) -> Vec<String> {
        menu.iter()
            .map(|e| match e {
                PetMenuEntry::Item { label, shortcut: Some(s), .. } => format!("{label}  {s}"),
                PetMenuEntry::Item { label, .. } => label.clone(),
                PetMenuEntry::Info(t) => format!("({t})"),
                PetMenuEntry::Submenu { label, .. } => format!("{label} >"),
                PetMenuEntry::Separator => "-".into(),
            })
            .collect()
    }

    fn features() -> PetMenuFeatures {
        PetMenuFeatures {
            pet_name: "Ghost".into(),
            chat_shortcut: Some("Ctrl+Alt+Space".into()),
            window_shortcut: Some("Ctrl+Alt+W".into()),
            region_shortcut: None,
            can_ask_about_screen: true,
            agents_tracked: true,
            pet_shown: true,
            system_notifications_on: true,
            version_label: "ironpet 1.2.3".into(),
            can_check_for_updates: true,
            meetings_enabled: true,
            capture: Some(false),
            earlier_requests: Some(2),
            ..Default::default()
        }
    }

    #[test]
    fn the_menu_lists_the_macs_items_in_the_macs_order() {
        let menu = pet_menu(&features());
        assert_eq!(
            labels(&menu),
            [
                "Chat with Ghost  Ctrl+Alt+Space",
                "Ask about front window  Ctrl+Alt+W",
                "Ask about a region",
                "Show agents",
                "Actions >",
                "-",
                "Start meeting transcript\u{2026}",
                "Record meeting in the room",
                "Screen capture (on) >",
                "New desktop conversation (remembers 2 requests)",
                "Hide pet",
                "Settings\u{2026}",
                "Edit automations\u{2026}",
                "Integrations >",
                "Show system notifications",
                "Launch at login",
                "(ironpet 1.2.3)",
                "Copy version",
                "Check for updates\u{2026}",
                "-",
                "Quit ironpet",
            ]
        );
    }

    #[test]
    fn the_actions_submenu_has_every_trick_in_the_macs_order_with_its_two_separators() {
        let menu = pet_menu(&features());
        let PetMenuEntry::Submenu { items, .. } = menu.iter().find(|e| matches!(e, PetMenuEntry::Submenu { .. })).unwrap() else { unreachable!() };
        assert_eq!(
            labels(items),
            [
                "Wave", "Jump", "Dance", "Zoomies", "-", "Stretch", "Drink water", "Write some code", "Look curious", "Sulk", "Take a nap", "-",
                "Say something"
            ]
        );
        assert!(items.iter().any(|e| matches!(e, PetMenuEntry::Item { action: PetMenuAction::Trick("Dance"), .. })));
    }

    #[test]
    fn a_feature_this_system_lacks_is_left_out_and_not_greyed() {
        let mut f = features();
        f.can_ask_about_screen = false;
        f.agents_tracked = false;
        f.can_check_for_updates = false;
        f.chat_shortcut = None;
        f.version_label = String::new();
        let shown = labels(&pet_menu(&f));
        assert_eq!(shown[0], "Chat with Ghost", "no shortcut text when the shortcut is off");
        for gone in ["Ask about front window", "Ask about a region", "Show agents", "Check for updates\u{2026}"] {
            assert!(!shown.iter().any(|l| l.starts_with(gone)), "{gone} is left out");
        }
        assert!(!shown.iter().any(|l| l.starts_with('(')), "no empty version line");
        assert_eq!(shown[1], "Actions >");
        assert_eq!(shown.last().map(String::as_str), Some("Quit ironpet"));
    }

    #[test]
    fn the_labels_follow_the_state() {
        let mut f = features();
        f.pet_shown = false;
        f.meeting_recording = true;
        f.system_notifications_on = false;
        f.pet_name = String::new();
        let menu = pet_menu(&f);
        let shown = labels(&menu);
        assert_eq!(shown[0], "Chat with ironpet  Ctrl+Alt+Space");
        assert!(shown.contains(&"Show pet".to_string()) && shown.contains(&"Stop meeting transcript".to_string()));
        assert!(menu.iter().any(|e| matches!(e, PetMenuEntry::Item { action: PetMenuAction::SystemNotifications, checked: Some(false), .. })));
    }

    #[test]
    fn the_host_flags_come_from_the_settings_and_a_missing_key_is_off() {
        let settings = serde_json::json!({
            "meetings": {"enabled": true}, "screenCapture": {"enabled": true}, "integrations": {"shareMCPSignIns": true}
        });
        let flags = HostFlags::from_settings(&settings, true);
        assert_eq!((flags.meetings_on, flags.capture_on, flags.share_mcp_sign_ins), (true, true, true));
        assert_eq!(flags.capture(), Some(true), "paused while capture is on");
        let none = HostFlags::from_settings(&serde_json::json!({}), true);
        assert_eq!(none, HostFlags::default());
        assert_eq!(none.capture(), None, "capture off leaves the submenu out, whatever the last status said");
    }

    fn item_of<'a>(menu: &'a [PetMenuEntry], label: &str) -> Option<&'a PetMenuEntry> {
        menu.iter().find(|e| matches!(e, PetMenuEntry::Item { label: l, .. } if l == label))
    }

    #[test]
    fn the_switch_items_show_their_state_as_a_check() {
        let mut f = features();
        f.share_mcp_sign_ins = true;
        f.launch_at_login = true;
        let menu = pet_menu(&f);
        assert!(matches!(item_of(&menu, "Launch at login"), Some(PetMenuEntry::Item { checked: Some(true), action: PetMenuAction::LaunchAtLogin, .. })));
        assert!(matches!(item_of(&menu, "Show system notifications"), Some(PetMenuEntry::Item { checked: Some(true), .. })));
        let PetMenuEntry::Submenu { items, .. } = menu.iter().find(|e| matches!(e, PetMenuEntry::Submenu { label, .. } if label == "Integrations")).unwrap() else {
            unreachable!()
        };
        assert_eq!(labels(items), ["Share MCP sign-ins across folders\u{2026}"]);
        assert!(matches!(&items[0], PetMenuEntry::Item { checked: Some(true), action: PetMenuAction::ShareMcpSignIns, .. }));
        f.share_mcp_sign_ins = false;
        f.launch_at_login = false;
        let menu = pet_menu(&f);
        assert!(matches!(item_of(&menu, "Launch at login"), Some(PetMenuEntry::Item { checked: Some(false), .. })));
    }

    #[test]
    fn meetings_off_or_a_recording_meeting_leave_out_the_room_item_and_off_leaves_out_the_meeting_row() {
        let mut f = features();
        f.meetings_enabled = false;
        let shown = labels(&pet_menu(&f));
        assert!(!shown.iter().any(|l| l.contains("meeting")), "meetings off: no meeting row and no room row: {shown:?}");
        f.meetings_enabled = true;
        f.meeting_recording = true;
        let shown = labels(&pet_menu(&f));
        assert!(shown.contains(&"Stop meeting transcript".to_string()), "{shown:?}");
        assert!(!shown.contains(&"Record meeting in the room".to_string()), "a meeting records: no room item");
    }

    #[test]
    fn the_capture_submenu_is_left_out_when_capture_is_off_and_the_desktop_conversation_when_nothing_is_remembered() {
        let mut f = features();
        f.capture = None;
        f.earlier_requests = Some(0);
        let shown = labels(&pet_menu(&f));
        assert!(!shown.iter().any(|l| l.starts_with("Screen capture") || l.starts_with("New desktop conversation")), "{shown:?}");
        f.earlier_requests = None;
        assert!(!labels(&pet_menu(&f)).iter().any(|l| l.starts_with("New desktop conversation")), "a server that sends no count");
        f.earlier_requests = Some(1);
        assert!(labels(&pet_menu(&f)).contains(&"New desktop conversation (remembers 1 request)".to_string()));
    }

    #[test]
    fn the_capture_submenu_offers_the_pauses_while_running_and_resume_alone_while_paused() {
        let submenu = |paused| {
            let mut f = features();
            f.capture = Some(paused);
            let menu = pet_menu(&f);
            let entry = menu.into_iter().find(|e| matches!(e, PetMenuEntry::Submenu { label, .. } if label.starts_with("Screen capture"))).unwrap();
            let PetMenuEntry::Submenu { label, items } = entry else { unreachable!() };
            (label, items)
        };
        let (title, items) = submenu(false);
        assert_eq!(title, "Screen capture (on)");
        assert_eq!(
            labels(&items),
            ["Pause for 15 minutes", "Pause for 1 hour", "Pause until tomorrow", "-", "Show captures\u{2026}", "Screen settings\u{2026}"]
        );
        assert!(matches!(&items[0], PetMenuEntry::Item { action: PetMenuAction::Capture(CaptureAction::Pause(Pause::Minutes(15))), .. }));
        assert!(matches!(&items[2], PetMenuEntry::Item { action: PetMenuAction::Capture(CaptureAction::Pause(Pause::UntilTomorrow)), .. }));
        let (title, items) = submenu(true);
        assert_eq!(title, "Screen capture (paused)");
        assert_eq!(labels(&items), ["Resume capture", "-", "Show captures\u{2026}", "Screen settings\u{2026}"]);
        assert!(matches!(&items[0], PetMenuEntry::Item { action: PetMenuAction::Capture(CaptureAction::Resume), .. }));
    }
}
