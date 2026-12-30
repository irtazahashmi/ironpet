//! The menu bar on macOS, and the app-wide keys that go with it.

use gpui::{actions, App, KeyBinding, Menu, MenuItem, OsAction, SystemMenuType};

use crate::text_input::{Copy, Cut, Paste, Redo, SelectAll, Undo};

actions!(app_menu, [Quit, QuitAndStop, HideApp, HideOthers, OpenSettings, ToggleSidebar, CloseWindow, Minimize, CheckForUpdates]);

pub fn install(cx: &mut App) {
    if !cfg!(target_os = "macos") {
        // Windows and Linux have no menu bar. Settings has Ctrl+, there, as on the Mac it has Cmd+,.
        cx.bind_keys([KeyBinding::new("ctrl-,", OpenSettings, None)]);
        return;
    }
    cx.bind_keys([
        KeyBinding::new("cmd-q", Quit, None),
        KeyBinding::new("cmd-h", HideApp, None),
        KeyBinding::new("alt-cmd-h", HideOthers, None),
        KeyBinding::new("cmd-,", OpenSettings, None),
        KeyBinding::new("ctrl-cmd-s", ToggleSidebar, None),
        KeyBinding::new("cmd-w", CloseWindow, None),
        KeyBinding::new("cmd-m", Minimize, None),
    ]);
    cx.on_action(|_: &Quit, cx| cx.quit());
    cx.on_action(|_: &QuitAndStop, cx| crate::server_boot::quit_and_stop(cx));
    cx.on_action(|_: &HideApp, cx| cx.hide());
    cx.on_action(|_: &HideOthers, cx| cx.hide_other_apps());
    cx.on_action(|_: &CheckForUpdates, _| crate::updates::check_now());
    // Only a build whose Sparkle runs offers the check. A copy without a signing key shows why under Settings, General.
    let mut app_items = vec![MenuItem::action("Settings\u{2026}", OpenSettings)];
    if crate::updates::can_check_now() {
        app_items.insert(0, MenuItem::action("Check for Updates\u{2026}", CheckForUpdates));
    }
    app_items.extend([
        MenuItem::separator(),
        MenuItem::os_submenu("Services", SystemMenuType::Services),
        MenuItem::separator(),
        MenuItem::action("Hide ironpet", HideApp),
        MenuItem::action("Hide Others", HideOthers),
        MenuItem::separator(),
        MenuItem::action("Quit ironpet", Quit),
        MenuItem::action("Quit and stop the server", QuitAndStop),
    ]);
    cx.set_menus([
        Menu::new("ironpet").items(app_items),
        Menu::new("Edit").items([
            MenuItem::os_action("Undo", Undo, OsAction::Undo),
            MenuItem::os_action("Redo", Redo, OsAction::Redo),
            MenuItem::separator(),
            MenuItem::os_action("Cut", Cut, OsAction::Cut),
            MenuItem::os_action("Copy", Copy, OsAction::Copy),
            MenuItem::os_action("Paste", Paste, OsAction::Paste),
            MenuItem::os_action("Select All", SelectAll, OsAction::SelectAll),
        ]),
        Menu::new("View").items([MenuItem::action("Toggle Sidebar", ToggleSidebar)]),
        Menu::new("Window").items([
            MenuItem::action("Close", CloseWindow),
            MenuItem::action("Minimize", Minimize),
        ]),
    ]);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[gpui::test]
    fn settings_has_a_shortcut_on_every_platform(cx: &mut gpui::TestAppContext) {
        cx.update(|cx| {
            install(cx);
            let keymap = cx.key_bindings();
            let keymap = keymap.borrow();
            let bindings: Vec<_> = keymap.bindings_for_action(&OpenSettings).collect();
            assert!(!bindings.is_empty(), "OpenSettings has no key");
            let stroke = &bindings[0].keystrokes()[0];
            assert_eq!(stroke.key(), ",");
            let modifiers = stroke.modifiers();
            assert_eq!((modifiers.platform, modifiers.control), (cfg!(target_os = "macos"), !cfg!(target_os = "macos")));
        });
    }

    #[gpui::test]
    fn only_the_mac_binds_the_mac_keys(cx: &mut gpui::TestAppContext) {
        cx.update(|cx| {
            install(cx);
            let keymap = cx.key_bindings();
            let bound = |action: &dyn gpui::Action| keymap.borrow().bindings_for_action(action).next().is_some();
            assert_eq!(bound(&CloseWindow), cfg!(target_os = "macos"));
            assert_eq!(bound(&Minimize), cfg!(target_os = "macos"));
            assert_eq!(bound(&ToggleSidebar), cfg!(target_os = "macos"));
        });
    }
}
