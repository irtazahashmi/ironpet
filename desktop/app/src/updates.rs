//! Updates of the desktop app. On macOS Sparkle downloads, checks and installs from the app's own feed (`appcast-desktop.xml`, see
//! `ironpet_shell_core::updates`), and the menu has "Check for Updates...". On Windows and Linux the app installs nothing: once at start
//! and then once a day it reads the latest release and, when it is newer than this build, shows "A new version is available" with the
//! link to the release page, as a notification and as a row under Settings, General, Updates.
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
    Notice { version: Option<String>, available: Option<Release> },
}

#[cfg(target_os = "macos")]
mod mac;
#[cfg(target_os = "macos")]
pub use mac::{apply, check_now, install_now, start, view};

// The notice code also compiles in a test build on a Mac, so a change to it fails here and not only on a Windows or Linux build.
#[cfg(any(not(target_os = "macos"), test))]
#[cfg_attr(target_os = "macos", allow(dead_code))]
mod notice;
#[cfg(not(target_os = "macos"))]
pub use notice::{apply, check_now, start, view};

/// Only Sparkle has a downloaded update to install; the notice build never calls this.
#[cfg(not(target_os = "macos"))]
pub fn install_now() {}

/// Whether Settings shows "Restart and update": an update is downloaded, and the build and the person have updates on.
pub fn restart_shown(ready: Option<&str>, off: Option<&str>, updates_off: bool) -> bool {
    ready.is_some() && off.is_none() && !updates_off
}

/// The footer of the Updates group while an update waits.
pub fn ready_note(version: &str) -> String {
    format!("ironpet {version} is downloaded and installs when you quit, or when you press Restart and update.")
}

/// Whether the menu offers "Check for Updates...": only when Sparkle runs.
pub fn can_check_now() -> bool {
    matches!(view(), View::Sparkle { off: None, .. })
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
