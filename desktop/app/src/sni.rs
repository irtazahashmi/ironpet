//! The Linux tray: a StatusNotifierItem (the AppIndicator protocol) through the `ksni` crate. The menu comes from
//! `ironpet_shell_core::menu::tray_menu`, the same list Windows and macOS show. The mapping and the start-failure handling are plain
//! functions, so tests run them on any system. Only `linux` touches D-Bus.
#![cfg_attr(not(target_os = "linux"), allow(dead_code))]

use ironpet_shell_core::menu::{tray_menu, tray_menu_with, MenuAction, MenuEntry};
use std::fmt::Display;

/// One row of the menu, free of any D-Bus type.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SniItem {
    Item {
        action: MenuAction,
        label: &'static str,
    },
    /// A disabled row that shows text, such as the version.
    Info(String),
    Separator,
}

/// The rows the tray shows, in the order of `tray_menu`.
pub fn sni_items(pet_visible: bool) -> Vec<SniItem> {
    sni_items_with(pet_visible, false)
}

/// The rows with "Check for Updates..." when the app updates itself.
pub fn sni_items_with(pet_visible: bool, check_for_updates: bool) -> Vec<SniItem> {
    tray_menu_with(pet_visible, check_for_updates)
        .into_iter()
        .map(|entry| match entry {
            MenuEntry::Item { action, label } => SniItem::Item { action, label },
            MenuEntry::Info(text) => SniItem::Info(text),
            MenuEntry::Separator => SniItem::Separator,
        })
        .collect()
}

/// The action a click on row `index` yields, or nothing for a separator or an index past the end.
pub fn activation(pet_visible: bool, index: usize) -> Option<MenuAction> {
    match sni_items(pet_visible).get(index)? {
        SniItem::Item { action, .. } => Some(*action),
        SniItem::Info(_) | SniItem::Separator => None,
    }
}

/// What the app does when the tray cannot start: it keeps running without a tray and says so once on stderr.
pub fn started_or_say<T, E: Display>(
    result: Result<T, E>,
    say: &mut impl FnMut(String),
) -> Option<T> {
    match result {
        Ok(tray) => Some(tray),
        Err(e) => {
            say(format!(
                "ironpet: no tray icon ({e}). The app keeps running without one."
            ));
            None
        }
    }
}

/// The ARGB32 bytes (network byte order) that StatusNotifierItem expects, and the side of the square image.
pub fn icon_argb(sheet: Option<&crate::backend::Sheet>, state: &ironpet_shell_core::menu_bar::MenuBarState) -> (i32, Vec<u8>) {
    let image = crate::tray_look::coloured(sheet, state);
    (image.size as i32, image.argb())
}

#[cfg(target_os = "linux")]
pub use linux::Tray;

#[cfg(target_os = "linux")]
mod linux {
    use super::*;
    use ksni::blocking::{Handle, TrayMethods};
    use crate::signal::{wake_channel, Tx};
    use std::sync::mpsc::Receiver;

    #[derive(Debug)]
    struct Model {
        pet_visible: bool,
        waiting: usize,
        look: ironpet_shell_core::menu_bar::MenuBarState,
        icon: (i32, Vec<u8>),
        tx: Tx<MenuAction>,
    }

    impl ksni::Tray for Model {
        fn id(&self) -> String {
            "ironpet".into()
        }
        fn title(&self) -> String {
            "ironpet".into()
        }
        fn icon_pixmap(&self) -> Vec<ksni::Icon> {
            let (size, data) = self.icon.clone();
            vec![ksni::Icon {
                width: size,
                height: size,
                data,
            }]
        }
        fn tool_tip(&self) -> ksni::ToolTip {
            ksni::ToolTip { title: self.look.accessibility_label(), ..Default::default() }
        }
        fn menu(&self) -> Vec<ksni::MenuItem<Self>> {
            sni_items_with(self.pet_visible, crate::updates::can_check_now())
                .into_iter()
                .map(|item| match item {
                    SniItem::Item { action, label } => ksni::menu::StandardItem {
                        label: if action == MenuAction::Waiting { ironpet_shell_core::waiting::tray_label(self.waiting) } else { label.into() },
                        activate: Box::new(move |model: &mut Self| {
                            let _ = model.tx.send(action);
                        }),
                        ..Default::default()
                    }
                    .into(),
                    SniItem::Info(text) => ksni::menu::StandardItem { label: text, enabled: false, ..Default::default() }.into(),
                    SniItem::Separator => ksni::MenuItem::Separator,
                })
                .collect()
        }
    }

    /// The tray icon. When no StatusNotifierItem host or no session bus exists, it is empty and `poll` yields nothing.
    pub struct Tray {
        handle: Option<Handle<Model>>,
        waiting: usize,
        look: Option<(ironpet_shell_core::menu_bar::MenuBarState, u64)>,
        rx: Receiver<MenuAction>,
    }

    impl Tray {
        pub fn new(pet_visible: bool) -> Self {
            let (tx, rx) = wake_channel();
            let look = ironpet_shell_core::menu_bar::MenuBarState::default();
            let icon = icon_argb(None, &look);
            let result = Model { pet_visible, waiting: 0, look, icon, tx }.spawn();
            let handle = started_or_say(result, &mut |line| eprintln!("{line}"));
            Self { handle, waiting: 0, look: None, rx }
        }

        pub fn poll(&mut self) -> Option<MenuAction> {
            self.rx.try_recv().ok()
        }

        /// Shows how many things wait for the person in the entry that opens them.
        pub fn set_waiting(&mut self, count: usize) {
            if self.waiting == count {
                return;
            }
            self.waiting = count;
            if let Some(handle) = &self.handle {
                let _ = handle.update(|model| model.waiting = count);
            }
        }

        /// Draws the pet and its tooltip, as the Mac's menu bar item does. Nothing changes while the state and the sprite stay the same.
        pub fn set_look(&mut self, state: &ironpet_shell_core::menu_bar::MenuBarState, sheet: Option<&crate::backend::Sheet>) {
            let key = crate::tray_look::key(state, sheet);
            if self.look.as_ref() == Some(&key) {
                return;
            }
            let icon = icon_argb(sheet, state);
            if let Some(handle) = &self.handle {
                let state = state.clone();
                let _ = handle.update(move |model| {
                    model.look = state;
                    model.icon = icon;
                });
            }
            self.look = Some(key);
        }

        pub fn set_pet_visible(&mut self, visible: bool) {
            if let Some(handle) = &self.handle {
                let _ = handle.update(|model| model.pet_visible = visible);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn items_follow_the_shared_menu() {
        for visible in [true, false] {
            let from_core: Vec<_> = tray_menu(visible);
            let items = sni_items(visible);
            assert_eq!(items.len(), from_core.len());
            for (item, entry) in items.iter().zip(&from_core) {
                match (item, entry) {
                    (
                        SniItem::Item { action, label },
                        MenuEntry::Item {
                            action: a,
                            label: l,
                        },
                    ) => {
                        assert_eq!((action, label), (a, l));
                    }
                    (SniItem::Info(a), MenuEntry::Info(b)) => assert_eq!(a, b),
                    (SniItem::Separator, MenuEntry::Separator) => {}
                    other => panic!("mismatch: {other:?}"),
                }
            }
        }
    }

    #[test]
    fn a_click_yields_the_action_windows_yields() {
        let actions: Vec<_> = (0..11).map(|i| activation(true, i)).collect();
        assert_eq!(
            actions,
            vec![
                Some(MenuAction::Chat),
                Some(MenuAction::Tasks),
                Some(MenuAction::Automations),
                Some(MenuAction::Waiting),
                Some(MenuAction::TogglePet),
                None,
                None,
                Some(MenuAction::CopyVersion),
                None,
                Some(MenuAction::Quit),
                Some(MenuAction::QuitAndStop),
            ]
        );
        assert_eq!(activation(true, 11), None);
    }

    #[test]
    fn the_toggle_label_follows_the_pet_window() {
        let label = |visible| {
            sni_items(visible).into_iter().find_map(|i| match i {
                SniItem::Item {
                    action: MenuAction::TogglePet,
                    label,
                } => Some(label),
                _ => None,
            })
        };
        assert_eq!(label(true), Some("Hide pet"));
        assert_eq!(label(false), Some("Show pet"));
    }

    #[test]
    fn a_failed_start_says_so_once_and_returns_no_tray() {
        let mut said = Vec::new();
        let tray =
            started_or_say::<(), _>(Err("no StatusNotifierHost exists"), &mut |l| said.push(l));
        assert!(tray.is_none());
        assert_eq!(said.len(), 1);
        assert!(said[0].contains("no StatusNotifierHost exists"));
        let ok = started_or_say::<_, &str>(Ok(1), &mut |l| said.push(l));
        assert_eq!(ok, Some(1));
        assert_eq!(said.len(), 1);
    }

    #[test]
    fn the_icon_is_36_by_36_argb_and_a_busy_pet_shows_the_dot_and_the_badge() {
        use ironpet_shell_core::menu_bar::MenuBarState;
        let idle = MenuBarState::default();
        let (size, data) = icon_argb(None, &idle);
        assert_eq!(size, 36);
        assert_eq!(data.len(), (size * size * 4) as usize);
        assert_eq!(&data[..4], &[0, 0, 0, 0], "the corner is clear");
        assert!(data.chunks_exact(4).any(|p| p[0] == 0xff), "the paw is opaque somewhere");
        let busy = MenuBarState::make("Ghost", "needsInput", 3, 0, false, false);
        let (_, with_badge) = icon_argb(None, &busy);
        assert_ne!(with_badge, data);
        // Alpha is the first byte, then red, green and blue: the badge's red disc at the top right.
        let at = (3 * 36 + 28) * 4;
        assert_eq!(&with_badge[at..at + 4], &[0xff, 0xE5, 0x48, 0x4D]);
    }
}
