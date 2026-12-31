//! The menu that opens when the person right-clicks the pet, as data. It lists what the Mac's `PetController.makeMenu()` lists, in
//! the Mac's order: Chat with the pet, the two screen questions, Show agents, the Actions submenu with the tricks, a separator, the
//! extra items of the Mac's `hookMenuItems()`, a separator and Quit. An item whose feature this system or this app lacks is left out.

use crate::menu::MenuAction;
use crate::notify::Target;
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
    /// A tray action: hide or show the pet, copy the version, check for updates, quit.
    Tray(MenuAction),
    /// Turns "Show system notifications" on or off.
    SystemNotifications,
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
    Submenu { label: &'static str, items: Vec<PetMenuEntry> },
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
    pub pet_shown: bool,
    pub system_notifications_on: bool,
    /// The version line, `ironpet 0.7.2`.
    pub version_label: String,
    pub copy_version_shortcut: Option<String>,
    pub can_check_for_updates: bool,
}

fn item(action: PetMenuAction, label: impl Into<String>) -> PetMenuEntry {
    PetMenuEntry::Item { action, label: label.into(), shortcut: None, checked: None }
}

fn with_shortcut(action: PetMenuAction, label: impl Into<String>, shortcut: &Option<String>) -> PetMenuEntry {
    PetMenuEntry::Item { action, label: label.into(), shortcut: shortcut.clone(), checked: None }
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
    menu.push(PetMenuEntry::Submenu { label: "Actions", items: tricks });
    menu.push(PetMenuEntry::Separator);
    // The Mac's hook items this app has. Its other items belong to features only the Mac has.
    menu.push(item(
        PetMenuAction::Meeting,
        if f.meeting_recording { "Stop meeting transcript" } else { "Start meeting transcript\u{2026}" },
    ));
    menu.push(item(PetMenuAction::Tray(MenuAction::TogglePet), if f.pet_shown { "Hide pet" } else { "Show pet" }));
    menu.push(item(PetMenuAction::Open(Target::Settings), "Settings\u{2026}"));
    menu.push(item(PetMenuAction::Open(Target::Automations), "Edit automations\u{2026}"));
    menu.push(PetMenuEntry::Item {
        action: PetMenuAction::SystemNotifications,
        label: "Show system notifications".into(),
        shortcut: None,
        checked: Some(f.system_notifications_on),
    });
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
                "Hide pet",
                "Settings\u{2026}",
                "Edit automations\u{2026}",
                "Show system notifications",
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
}
