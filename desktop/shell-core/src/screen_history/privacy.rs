//! What never leaves this computer: the hard floor of `CapturePrivacy.swift` (password managers, system security apps, their sites,
//! local and browser-internal addresses, private browser windows), the apps the server's Never capture list names, and secure fields
//! (`text.rs` never reads those). The lists are the same as the server's. `Tests/IronPetCoreTests/Fixtures/screen-privacy.json` holds
//! them once, and a test here and one in Swift compare against it, so the two cannot drift. The server runs the same checks again.

use std::collections::HashSet;

/// Why a window was not sent.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Skip {
    Paused,
    Locked,
    DeniedApp(String),
    DeniedHost(String),
    PrivateWindow,
    UnsafeUrl,
    NoWindow,
    /// The window has no text Accessibility can read.
    NoText,
}

pub const APP_FRAGMENTS: &[&str] = &[
    "1password", "onepassword", "bitwarden", "lastpass", "dashlane", "keepersecurity", "keepassxc", "enpass", "me.proton.pass",
    "com.apple.keychainaccess", "com.apple.passwords", "com.apple.loginwindow", "com.apple.securityagent",
    "com.apple.accessibility.universalaccessauthwarn", "com.apple.usernotificationcenter", "com.apple.systempreferences",
    "com.okta.mobile", "authy", "com.proxyman", "com.xk72.charles",
];

pub const HOST_PATTERNS: &[&str] = &["*.1password.com", "*.bitwarden.com", "*.lastpass.com", "*.dashlane.com", "*.keepersecurity.com", "pass.proton.me"];

pub const BLOCKED_SCHEMES: &[&str] = &[
    "file", "data", "javascript", "blob", "about", "view-source", "chrome", "chrome-extension", "chrome-untrusted", "devtools", "edge",
    "brave", "vivaldi", "opera", "arc", "moz-extension", "resource", "safari-web-extension", "webkit-extension",
];

pub const BROWSERS: &[&str] = &[
    "com.apple.safari", "com.apple.safaritechnologypreview", "com.google.chrome", "com.google.chrome.beta", "com.google.chrome.dev",
    "com.google.chrome.canary", "org.chromium.chromium", "com.microsoft.edgemac", "com.microsoft.edgemac.beta", "com.microsoft.edgemac.dev",
    "com.brave.browser", "com.brave.browser.beta", "com.brave.browser.nightly", "company.thebrowser.browser", "company.thebrowser.dia",
    "com.vivaldi.vivaldi", "com.operasoftware.opera", "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly",
    "app.zen-browser.zen", "com.kagi.kagimacos", "com.duckduckgo.macos.browser",
    // Process names of the browsers on Windows (the file name without `.exe`).
    "chrome", "msedge", "firefox", "brave", "opera", "vivaldi",
];

pub const PRIVATE_WINDOW_MARKERS: &[&str] = &["private browsing", "incognito", "inprivate", "(private)", "\u{2014} private", "- private", "private window"];

fn is_browser(bundle_id: &str) -> bool {
    BROWSERS.contains(&bundle_id.to_lowercase().as_str())
}

fn denies_app(bundle_id: &str) -> bool {
    let lower = bundle_id.to_lowercase();
    APP_FRAGMENTS.iter().any(|f| lower.contains(f))
}

/// "example.com" matches itself, "*.example.com" matches the host and everything below it.
fn host_matches(host: &str, pattern: &str) -> bool {
    let host = host.to_lowercase();
    match pattern.strip_prefix("*.") {
        Some(base) => host == base || host.ends_with(&format!(".{base}")),
        None => host == pattern,
    }
}

/// A page address needs a host. In a browser it must be http(s). Other apps may use their own scheme, but never a local, inline or
/// browser-internal one. Fails closed.
pub fn check_url(bundle_id: &str, raw: &str) -> Option<Skip> {
    let Ok(url) = url::Url::parse(raw) else { return Some(Skip::UnsafeUrl) };
    let scheme = url.scheme().to_lowercase();
    let web = scheme == "http" || scheme == "https";
    if !web && (is_browser(bundle_id) || BLOCKED_SCHEMES.contains(&scheme.as_str())) {
        return Some(Skip::UnsafeUrl);
    }
    let Some(host) = url.host_str().filter(|h| !h.is_empty()) else { return Some(Skip::UnsafeUrl) };
    if HOST_PATTERNS.iter().any(|p| host_matches(host, p)) {
        return Some(Skip::DeniedHost(host.to_lowercase()));
    }
    None
}

/// The checks of one capture. `excluded` is the server's Never capture list, bundle ids or app names.
#[derive(Debug, Clone, Default)]
pub struct Privacy {
    excluded: HashSet<String>,
}

impl Privacy {
    pub fn new(excluded: &[String]) -> Self {
        Self { excluded: excluded.iter().map(|e| e.to_lowercase()).collect() }
    }

    pub fn set_excluded(&mut self, excluded: &[String]) {
        self.excluded = excluded.iter().map(|e| e.to_lowercase()).collect();
    }

    /// The deny lists and exclusions. Needs only the app, so a denied app is never read through Accessibility.
    pub fn check_app(&self, bundle_id: &str, name: &str) -> Option<Skip> {
        if denies_app(bundle_id) {
            return Some(Skip::DeniedApp(bundle_id.to_string()));
        }
        if self.excluded.contains(&bundle_id.to_lowercase()) || self.excluded.contains(&name.to_lowercase()) {
            return Some(Skip::DeniedApp(bundle_id.to_string()));
        }
        None
    }

    pub fn is_private_window(bundle_id: &str, title: Option<&str>) -> bool {
        let lower_id = bundle_id.to_lowercase();
        if !(is_browser(bundle_id) || lower_id.contains("browser")) {
            return false;
        }
        let lower = title.unwrap_or("").to_lowercase();
        PRIVATE_WINDOW_MARKERS.iter().any(|m| lower.contains(m))
    }

    /// The checks that need the window: a private browser window, and the address.
    pub fn check_window(&self, bundle_id: &str, name: &str, title: Option<&str>, url: Option<&str>) -> Option<Skip> {
        if let Some(skip) = self.check_app(bundle_id, name) {
            return Some(skip);
        }
        if Self::is_private_window(bundle_id, title) {
            return Some(Skip::PrivateWindow);
        }
        if let Some(url) = url.filter(|u| !u.is_empty()) {
            return check_url(bundle_id, url);
        }
        // A browser window whose address could not be read might be on a denied host.
        is_browser(bundle_id).then_some(Skip::UnsafeUrl)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    fn fixture() -> Value {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../Tests/IronPetCoreTests/Fixtures/screen-privacy.json");
        serde_json::from_str(&std::fs::read_to_string(path).expect("the shared fixture is in the repo")).unwrap()
    }

    fn list(value: &Value, key: &str) -> Vec<String> {
        value[key].as_array().unwrap().iter().map(|v| v.as_str().unwrap().to_string()).collect()
    }

    fn sorted(items: &[&str]) -> Vec<String> {
        let mut v: Vec<String> = items.iter().map(|s| s.to_string()).collect();
        v.sort();
        v
    }

    #[test]
    fn the_deny_lists_are_the_ones_the_server_reads() {
        let f = fixture();
        assert_eq!(list(&f, "appFragments"), APP_FRAGMENTS.iter().map(|s| s.to_string()).collect::<Vec<_>>());
        assert_eq!(list(&f, "hostPatterns"), HOST_PATTERNS.iter().map(|s| s.to_string()).collect::<Vec<_>>());
        assert_eq!(list(&f, "blockedSchemes"), sorted(BLOCKED_SCHEMES));
        assert_eq!(list(&f, "browsers"), sorted(BROWSERS));
        assert_eq!(list(&f, "privateWindowMarkers"), PRIVATE_WINDOW_MARKERS.iter().map(|s| s.to_string()).collect::<Vec<_>>());
    }

    #[test]
    fn the_shared_cases_get_the_shared_answers() {
        let privacy = Privacy::default();
        for case in fixture()["cases"].as_array().unwrap() {
            let app = case["app"].as_str().unwrap();
            let title = case["title"].as_str();
            let url = case["url"].as_str();
            let got = privacy.check_window(app, app, title, url);
            let want = case["skip"].as_str();
            let ok = match (want, &got) {
                (None, None) => true,
                (Some("deniedApp"), Some(Skip::DeniedApp(_))) => true,
                (Some("deniedHost"), Some(Skip::DeniedHost(_))) => true,
                (Some("unsafeURL"), Some(Skip::UnsafeUrl)) => true,
                (Some("privateWindow"), Some(Skip::PrivateWindow)) => true,
                _ => false,
            };
            assert!(ok, "{app} {title:?} {url:?}: wanted {want:?}, got {got:?}");
        }
    }

    #[test]
    fn the_servers_never_capture_list_matches_a_bundle_id_or_a_name_without_regard_to_case() {
        let privacy = Privacy::new(&["com.example.Secret".to_string(), "Vault Notes".to_string()]);
        assert!(privacy.check_app("com.example.secret", "Secret").is_some());
        assert!(privacy.check_app("com.example.other", "vault notes").is_some());
        assert!(privacy.check_app("com.example.notes", "Notes").is_none());
    }
}
