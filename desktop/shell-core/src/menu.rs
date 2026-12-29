//! The tray menu as data, so a test can check it without a tray.

use crate::bundled_server::version_label;
use crate::notify::Target;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum MenuAction {
    Chat,
    Tasks,
    Automations,
    /// The Notifications screen, which starts with what waits for the person. The label carries the count (`waiting::tray_label`).
    Waiting,
    TogglePet,
    /// Puts the version text on the clipboard.
    CopyVersion,
    /// Checks for an update at once. Only the Linux tray offers it, when the app updates itself.
    CheckForUpdates,
    Quit,
    /// Quits the app, the server it started and the phone front.
    QuitAndStop,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MenuEntry {
    Item {
        action: MenuAction,
        label: &'static str,
    },
    /// A line that shows text and cannot be clicked, such as the version.
    Info(String),
    Separator,
}

/// The text of the waiting entry with nothing waiting. `waiting::tray_label` adds the count.
pub const WAITING_LABEL: &str = "Waiting for you";

/// What the tray menu shows. "Show pet" and "Hide pet" are one entry whose label follows the pet window.
pub fn tray_menu(pet_visible: bool) -> Vec<MenuEntry> {
    tray_menu_with(pet_visible, false)
}

/// The tray menu, with "Check for Updates..." after "Copy version" when the app updates itself.
pub fn tray_menu_with(pet_visible: bool, check_for_updates: bool) -> Vec<MenuEntry> {
    let mut menu = vec![
        MenuEntry::Item {
            action: MenuAction::Chat,
            label: "Chat",
        },
        MenuEntry::Item {
            action: MenuAction::Tasks,
            label: "Tasks",
        },
        MenuEntry::Item {
            action: MenuAction::Automations,
            label: "Automations",
        },
        MenuEntry::Item {
            action: MenuAction::Waiting,
            label: WAITING_LABEL,
        },
        MenuEntry::Item {
            action: MenuAction::TogglePet,
            label: if pet_visible { "Hide pet" } else { "Show pet" },
        },
        MenuEntry::Separator,
        MenuEntry::Info(version_label()),
        MenuEntry::Item {
            action: MenuAction::CopyVersion,
            label: "Copy version",
        },
        MenuEntry::Separator,
        MenuEntry::Item {
            action: MenuAction::Quit,
            label: "Quit",
        },
        MenuEntry::Item {
            action: MenuAction::QuitAndStop,
            label: "Quit and stop the server",
        },
    ];
    if check_for_updates {
        let at = menu.iter().position(|e| matches!(e, MenuEntry::Item { action: MenuAction::CopyVersion, .. })).map_or(menu.len(), |i| i + 1);
        menu.insert(at, MenuEntry::Item { action: MenuAction::CheckForUpdates, label: CHECK_FOR_UPDATES_LABEL });
    }
    menu
}

pub const CHECK_FOR_UPDATES_LABEL: &str = "Check for Updates\u{2026}";

impl MenuAction {
    /// The window this action opens, for the actions that open one.
    pub fn target(self) -> Option<Target> {
        match self {
            Self::Chat => Some(Target::Chat),
            Self::Tasks => Some(Target::Tasks),
            Self::Automations => Some(Target::Automations),
            Self::Waiting => Some(Target::Notifications),
            Self::TogglePet | Self::CopyVersion | Self::CheckForUpdates | Self::Quit | Self::QuitAndStop => None,
        }
    }
}

/// The action behind a menu label, for a toolkit that reports the label it was clicked on.
pub fn action_for_label(label: &str) -> Option<MenuAction> {
    tray_menu_with(true, true)
        .into_iter()
        .chain(tray_menu_with(false, true))
        .find_map(|entry| match entry {
            MenuEntry::Item { action, label: l } if l == label => Some(action),
            _ => None,
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn labels(visible: bool) -> Vec<&'static str> {
        tray_menu(visible)
            .into_iter()
            .filter_map(|e| match e {
                MenuEntry::Item { label, .. } => Some(label),
                MenuEntry::Separator | MenuEntry::Info(_) => None,
            })
            .collect()
    }

    #[test]
    fn offers_the_windows_the_pet_toggle_and_quit() {
        assert_eq!(
            labels(true),
            ["Chat", "Tasks", "Automations", "Waiting for you", "Hide pet", "Copy version", "Quit", "Quit and stop the server"]
        );
        assert_eq!(
            labels(false),
            ["Chat", "Tasks", "Automations", "Waiting for you", "Show pet", "Copy version", "Quit", "Quit and stop the server"]
        );
    }

    #[test]
    fn the_version_line_and_copy_version_follow_the_pet_toggle() {
        let menu = tray_menu(true);
        let toggle = menu.iter().position(|e| matches!(e, MenuEntry::Item { action: MenuAction::TogglePet, .. })).unwrap();
        assert_eq!(menu[toggle + 1], MenuEntry::Separator);
        assert_eq!(menu[toggle + 2], MenuEntry::Info(version_label()));
        assert_eq!(menu[toggle + 3], MenuEntry::Item { action: MenuAction::CopyVersion, label: "Copy version" });
        assert!(version_label().starts_with("IronPet "));
    }

    #[test]
    fn quit_and_stop_follow_a_separator() {
        let menu = tray_menu(true);
        assert_eq!(menu[menu.len() - 3], MenuEntry::Separator);
        assert_eq!(menu[menu.len() - 2], MenuEntry::Item { action: MenuAction::Quit, label: "Quit" });
        assert_eq!(
            menu.last(),
            Some(&MenuEntry::Item {
                action: MenuAction::QuitAndStop,
                label: "Quit and stop the server"
            })
        );
    }

    #[test]
    fn labels_map_to_actions() {
        assert_eq!(action_for_label("Chat"), Some(MenuAction::Chat));
        assert_eq!(action_for_label("Tasks"), Some(MenuAction::Tasks));
        assert_eq!(
            action_for_label("Automations"),
            Some(MenuAction::Automations)
        );
        assert_eq!(action_for_label("Waiting for you"), Some(MenuAction::Waiting));
        assert_eq!(action_for_label("Show pet"), Some(MenuAction::TogglePet));
        assert_eq!(action_for_label("Hide pet"), Some(MenuAction::TogglePet));
        assert_eq!(action_for_label("Copy version"), Some(MenuAction::CopyVersion));
        assert_eq!(action_for_label(&version_label()), None);
        assert_eq!(action_for_label("Quit"), Some(MenuAction::Quit));
        assert_eq!(action_for_label("Quit and stop the server"), Some(MenuAction::QuitAndStop));
        assert_eq!(action_for_label("Nope"), None);
    }

    #[test]
    fn check_for_updates_is_offered_only_when_asked_and_follows_copy_version() {
        assert!(!tray_menu(true).iter().any(|e| matches!(e, MenuEntry::Item { action: MenuAction::CheckForUpdates, .. })));
        let menu = tray_menu_with(true, true);
        let copy = menu.iter().position(|e| matches!(e, MenuEntry::Item { action: MenuAction::CopyVersion, .. })).unwrap();
        assert_eq!(menu[copy + 1], MenuEntry::Item { action: MenuAction::CheckForUpdates, label: "Check for Updates\u{2026}" });
        assert_eq!(menu.len(), tray_menu(true).len() + 1);
        assert_eq!(action_for_label("Check for Updates\u{2026}"), Some(MenuAction::CheckForUpdates));
        assert_eq!(MenuAction::CheckForUpdates.target(), None);
    }

    #[test]
    fn window_actions_name_their_window() {
        assert_eq!(MenuAction::Chat.target(), Some(Target::Chat));
        assert_eq!(MenuAction::Tasks.target(), Some(Target::Tasks));
        assert_eq!(MenuAction::Automations.target(), Some(Target::Automations));
        assert_eq!(MenuAction::Waiting.target(), Some(Target::Notifications));
        assert_eq!(MenuAction::TogglePet.target(), None);
        assert_eq!(MenuAction::CopyVersion.target(), None);
        assert_eq!(MenuAction::Quit.target(), None);
        assert_eq!(MenuAction::QuitAndStop.target(), None);
    }
}
