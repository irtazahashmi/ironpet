//! The privacy rules of a screen that leaves this computer for a server's agent. Every desktop call that reads or acts checks the window
//! it aims at here first, with the rules of screen history (`screen_history::privacy`): password managers and system security apps,
//! the server's Never capture list, private browser windows and blocked addresses. The lists are not copied. A refused window is read
//! and operated by nothing, and the answer names no app, title or rule.

use std::sync::Mutex;

use crate::screen_history::privacy::{Privacy, BROWSERS};

/// What the agent reads for a refused window. It says nothing about which app or why.
pub const REFUSAL: &str = "That window is private, so ironpet reads and operates nothing in it.";

/// The last Never capture list the screen history client fetched from the server. Empty before the first answer: then the hard floor
/// alone applies. The list only adds refusals.
static NEVER_CAPTURE: Mutex<Vec<String>> = Mutex::new(Vec::new());

pub fn remember_never_capture(list: &[String]) {
    *NEVER_CAPTURE.lock().unwrap_or_else(|e| e.into_inner()) = list.to_vec();
}

pub fn never_capture() -> Vec<String> {
    NEVER_CAPTURE.lock().unwrap_or_else(|e| e.into_inner()).clone()
}

/// Whether the address of this app's window has to be read to decide: only a browser has one.
pub fn is_browser(bundle_id: &str) -> bool {
    BROWSERS.contains(&bundle_id.to_lowercase().as_str())
}

/// Whether the window is refused. An empty bundle id is matched by the app's name.
pub fn refused(excluded: &[String], bundle_id: &str, app: &str, title: &str, url: Option<&str>) -> bool {
    let id = if bundle_id.is_empty() { app } else { bundle_id };
    let privacy = Privacy::new(excluded);
    // A browser whose address cannot be read is refused too, as `check_window` does for a local run.
    privacy.check_window(id, app, Some(title), url).is_some()
}

/// Whether the app alone is refused (the floor and the Never capture list), for a menu that has no window or title to read.
pub fn refused_app(excluded: &[String], bundle_id: &str, app: &str) -> bool {
    let id = if bundle_id.is_empty() { app } else { bundle_id };
    Privacy::new(excluded).check_app(id, app).is_some()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_floor_the_never_capture_list_private_windows_and_blocked_hosts_refuse() {
        assert!(refused(&[], "com.1password.1password", "1Password", "Vault", None));
        assert!(refused(&[], "", "Bitwarden", "Vault", None), "an empty id is matched by name");
        assert!(refused(&[], "com.apple.systempreferences", "System Settings", "Privacy", None));
        assert!(refused(&["com.example.secret".into()], "com.example.secret", "Secret", "x", None));
        assert!(refused(&["Vault".into()], "com.example.v", "Vault", "x", None));
        assert!(refused(&[], "com.apple.Safari", "Safari", "Shop - Private Browsing", None));
        assert!(refused(&[], "com.google.Chrome", "Chrome", "Bank", Some("https://vault.bitwarden.com/")));
        assert!(!refused(&[], "com.google.Chrome", "Chrome", "Shop", Some("https://example.com/")));
        assert!(!refused(&[], "com.apple.Notes", "Notes", "Shopping", None));
        assert!(!refused(&["Other".into()], "com.apple.Notes", "Notes", "Shopping", None));
    }

    #[test]
    fn the_refusal_names_no_app_title_or_rule() {
        let lower = REFUSAL.to_lowercase();
        for word in ["password", "1password", "private browsing", "never capture", "bitwarden"] {
            assert!(!lower.contains(word), "{word}");
        }
    }

    #[test]
    fn the_server_never_capture_list_is_remembered_and_replaced() {
        remember_never_capture(&["a".into(), "b".into()]);
        assert_eq!(never_capture(), vec!["a".to_string(), "b".to_string()]);
        remember_never_capture(&[]);
        assert!(never_capture().is_empty());
    }
}
