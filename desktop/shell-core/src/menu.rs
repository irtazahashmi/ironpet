//! The tray menu as data, so a test can check it without a tray.

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum MenuAction {
    Chat,
    TogglePet,
    Quit,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MenuEntry {
    Item {
        action: MenuAction,
        label: &'static str,
    },
    Separator,
}

/// What the tray menu shows. "Show pet" and "Hide pet" are one entry whose label follows the pet window.
pub fn tray_menu(pet_visible: bool) -> Vec<MenuEntry> {
    vec![
        MenuEntry::Item {
            action: MenuAction::Chat,
            label: "Chat",
        },
        MenuEntry::Item {
            action: MenuAction::TogglePet,
            label: if pet_visible { "Hide pet" } else { "Show pet" },
        },
        MenuEntry::Separator,
        MenuEntry::Item {
            action: MenuAction::Quit,
            label: "Quit",
        },
    ]
}

/// The action behind a menu label, for a toolkit that reports the label it was clicked on.
pub fn action_for_label(label: &str) -> Option<MenuAction> {
    tray_menu(true)
        .into_iter()
        .chain(tray_menu(false))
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
                MenuEntry::Separator => None,
            })
            .collect()
    }

    #[test]
    fn offers_chat_toggle_and_quit() {
        assert_eq!(labels(true), ["Chat", "Hide pet", "Quit"]);
        assert_eq!(labels(false), ["Chat", "Show pet", "Quit"]);
    }

    #[test]
    fn quit_is_last_after_a_separator() {
        let menu = tray_menu(true);
        assert_eq!(menu[menu.len() - 2], MenuEntry::Separator);
        assert_eq!(
            menu.last(),
            Some(&MenuEntry::Item {
                action: MenuAction::Quit,
                label: "Quit"
            })
        );
    }

    #[test]
    fn labels_map_to_actions() {
        assert_eq!(action_for_label("Chat"), Some(MenuAction::Chat));
        assert_eq!(action_for_label("Show pet"), Some(MenuAction::TogglePet));
        assert_eq!(action_for_label("Hide pet"), Some(MenuAction::TogglePet));
        assert_eq!(action_for_label("Quit"), Some(MenuAction::Quit));
        assert_eq!(action_for_label("Nope"), None);
    }
}
