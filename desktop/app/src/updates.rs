//! Updates of the desktop app. On macOS Sparkle downloads, checks and installs from the app's own feed (`appcast-desktop.xml`, see
//! `ironpet_shell_core::updates`), and the menu has "Check for Updates...". On Windows and Linux, when the app cannot update itself, it installs nothing: once at start
//! and then once a day it reads the latest release and, when it is newer than this build, shows "A new version is available" with the
//! link to the release page, as a notification and as a row under Settings, General, Updates.
//!
//! On Linux, when the app is the installed `.deb`, has a release version and an update key, and `pkexec` is there, it updates itself: it
//! downloads a signed release in the background and offers "Restart to update" (`self_update.rs`). On Windows it does the same when the
//! app runs from the folder of the release zip: the button swaps the files in that folder. Without these it keeps the notice.
//!
//! This file only reaches the system. What is accepted, what counts as newer and when to ask are in shell-core, with their tests.

use ironpet_shell_core::desktop_settings::DesktopSettings;
use ironpet_shell_core::updates::Release;

/// What Settings, General shows under Updates. Each platform builds one of the two variants.
#[allow(dead_code)]
pub enum View {
    /// macOS, with Sparkle. `off` is why updates are off for this build, when they are. `ready` is the version of an update that is
    /// downloaded and waits for a restart.
    Sparkle { version: String, off: Option<String>, ready: Option<String> },
    /// Windows and Linux. `version` is None for a developer build, and `available` the newer release when one was found.
    Notice { version: Option<String>, available: Option<Release>, reason: Option<String> },
    /// Linux and Windows, with the updater running. `line` says what happens, `button` is the text of the button and whether it can be pressed, and
    /// `page` the release page to link.
    SelfUpdate { version: String, line: String, button: Option<(String, bool)>, page: Option<String> },
}

#[cfg(target_os = "macos")]
mod mac;
#[cfg(target_os = "macos")]
pub use mac::{apply, check_now, install_now, start, view};
#[cfg(all(target_os = "macos", feature = "e2e-hooks"))]
pub use mac::check_in_background;

// The notice code also compiles in a test build on a Mac, so a change to it fails here and not only on a Windows or Linux build. So does
// the updater of Linux, which uses only Unix calls.
#[cfg(any(not(target_os = "macos"), test))]
#[cfg_attr(target_os = "macos", allow(dead_code))]
mod notice;
#[cfg(any(target_os = "linux", windows, all(target_os = "macos", test)))]
#[cfg_attr(target_os = "macos", allow(dead_code))]
mod self_update;

#[cfg(any(target_os = "linux", windows))]
fn updater_runs() -> bool {
    self_update::runs()
}
#[cfg(not(any(target_os = "linux", windows, target_os = "macos")))]
fn updater_runs() -> bool {
    false
}

/// Windows, at the start and before the server boots: finishes or undoes an update that was cut off, and deletes the old files.
pub fn recover_at_start() {
    #[cfg(windows)]
    self_update::recover_at_start();
}

/// Starts the updater, or the daily notice when this copy cannot update itself.
#[cfg(not(target_os = "macos"))]
pub fn start(notifier: crate::notifier::Notifier) {
    #[cfg(any(target_os = "linux", windows))]
    {
        if updater_runs() {
            return self_update::start();
        }
    }
    notice::start(notifier)
}

#[cfg(not(target_os = "macos"))]
pub fn view() -> View {
    #[cfg(any(target_os = "linux", windows))]
    {
        if updater_runs() {
            return self_update::view();
        }
    }
    #[allow(unused_mut)]
    let mut view = notice::view();
    #[cfg(any(target_os = "linux", windows))]
    {
        if let View::Notice { version: Some(_), reason, .. } = &mut view {
            *reason = self_update::off_reason();
        }
    }
    view
}

#[cfg(not(target_os = "macos"))]
pub fn apply(settings: &DesktopSettings) {
    #[cfg(any(target_os = "linux", windows))]
    {
        if updater_runs() {
            return self_update::apply(settings);
        }
    }
    notice::apply(settings)
}

/// "Check for Updates...": checks at once, whatever the timer says. The notice build has no such menu item.
#[cfg(not(target_os = "macos"))]
pub fn check_now() {
    #[cfg(any(target_os = "linux", windows))]
    {
        if updater_runs() {
            self_update::check_now();
        }
    }
}

/// "Restart to update". The notice build has nothing to install.
#[cfg(not(target_os = "macos"))]
pub fn install_now() {
    #[cfg(any(target_os = "linux", windows))]
    {
        if updater_runs() {
            self_update::install_now();
        }
    }
}

/// Called on every turn of the main loop. It tells the updater what is running and restarts the app after an install.
#[cfg(any(target_os = "linux", windows))]
pub fn tick(cx: &mut gpui::App, state: &gpui::Entity<crate::state::AppState>, windows: &std::rc::Rc<std::cell::RefCell<crate::windows::Windows>>) {
    if updater_runs() {
        self_update::tick(cx, state, windows);
    }
}
#[cfg(not(any(target_os = "linux", windows)))]
pub fn tick(_: &mut gpui::App, _: &gpui::Entity<crate::state::AppState>, _: &std::rc::Rc<std::cell::RefCell<crate::windows::Windows>>) {}

/// Whether Settings shows "Restart and update": an update is downloaded, and the build and the person have updates on.
pub fn restart_shown(ready: Option<&str>, off: Option<&str>, updates_off: bool) -> bool {
    ready.is_some() && off.is_none() && !updates_off
}

/// The footer of the Updates group while an update waits.
pub fn ready_note(version: &str) -> String {
    format!("ironpet {version} is downloaded and installs when you quit, or when you press Restart and update.")
}

/// Whether the menu offers "Check for Updates...": when Sparkle runs, or the updater of Linux and Windows.
pub fn can_check_now() -> bool {
    matches!(view(), View::Sparkle { off: None, .. } | View::SelfUpdate { .. })
}

#[allow(dead_code)]
fn settings_now() -> DesktopSettings {
    ironpet_shell_core::desktop_settings::SettingsStore::new(
        ironpet_shell_core::desktop_settings::SettingsStore::default_path().unwrap_or_else(|| "desktop-settings.json".into()),
    )
    .load()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_restart_button_needs_a_downloaded_update_and_updates_on() {
        assert!(!restart_shown(None, None, false), "no update is ready");
        assert!(restart_shown(Some("1.3.0"), None, false));
        assert!(!restart_shown(Some("1.3.0"), Some("a build that does not update"), false));
        assert!(!restart_shown(Some("1.3.0"), None, true), "updates are off");
        assert!(ready_note("1.3.0").starts_with("ironpet 1.3.0 is downloaded"));
    }
}
