//! Settings, Connections: the Composio account and the apps connected through it. The host holds the account (`GET /v1/composio`). The
//! desktop app signs in with an API key, since the browser sign-in is only on the Mac. No GUI code.

use serde::Deserialize;

use crate::pages::PagesHost;

/// Where Composio removes a connected app when the host cannot do it, as the Mac opens it.
pub const MANAGE_URL: &str = "https://platform.composio.dev";

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct App {
    pub slug: String,
    pub name: String,
    #[serde(default)]
    pub connected: bool,
    pub account: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct Status {
    /// `signed_out`, `signing_in` or `signed_in`.
    #[serde(default)]
    pub state: String,
    pub account: Option<String>,
    #[serde(default)]
    pub uses_api_key: bool,
    #[serde(default)]
    pub can_disconnect: bool,
    #[serde(default)]
    pub loading: bool,
    pub error: Option<String>,
    #[serde(default)]
    pub apps: Vec<App>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Account {
    SignedOut,
    SigningIn,
    SignedIn,
}

/// What the Composio section says about itself, as the Mac words it.
pub const ABOUT: &str = "Composio connects your agents to Gmail, Calendar, Slack and more than 1,000 other apps. This app signs in with a Composio API key, because the browser sign-in is only on the Mac. Composio stores your app connections. ironpet keeps the key on the host and gives it to every agent it runs. Anything that sends, posts, deletes or pays asks you first. Reading and drafting do not.";

#[derive(Debug, Clone, Default)]
pub struct ConnectionsModel {
    status: Status,
    loaded: bool,
    /// A refusal or a failure of the last action, shown under the account.
    notice: Option<String>,
}

impl ConnectionsModel {
    pub fn new() -> Self {
        Self::default()
    }

    /// A model filled with an account, for previews.
    pub fn with_status(status: Status) -> Self {
        Self {
            status,
            loaded: true,
            notice: None,
        }
    }

    pub fn status(&self) -> &Status {
        &self.status
    }

    pub fn loaded(&self) -> bool {
        self.loaded
    }

    pub fn account(&self) -> Account {
        match self.status.state.as_str() {
            "signed_in" => Account::SignedIn,
            "signing_in" => Account::SigningIn,
            _ => Account::SignedOut,
        }
    }

    pub fn apps(&self) -> &[App] {
        &self.status.apps
    }

    /// The line under the account: the host's error or the last refusal.
    pub fn problem(&self) -> Option<&str> {
        self.status.error.as_deref().or(self.notice.as_deref())
    }

    /// Forgets the last refusal, for a screen that is left.
    pub fn clear_problem(&mut self) {
        self.notice = None;
    }

    /// What the list of apps says while it has no rows.
    pub fn empty_text(&self) -> &'static str {
        if self.status.loading {
            "Loading\u{2026}"
        } else if self.status.error.is_some() {
            "Could not load which apps are connected. Press Refresh to try again."
        } else {
            "Nothing to show yet. Press Refresh."
        }
    }

    /// Reads the account, and the apps again from Composio when `refresh` is set.
    pub fn load(&mut self, host: &dyn PagesHost, refresh: bool) {
        match host.composio(refresh) {
            Ok(status) => {
                self.status = status;
                self.loaded = true;
                self.notice = None;
            }
            Err(e) => self.notice = Some(e),
        }
    }

    fn take(&mut self, answer: Result<Status, String>) -> bool {
        match answer {
            Ok(status) => {
                self.status = status;
                self.loaded = true;
                self.notice = None;
                true
            }
            Err(e) => {
                self.notice = Some(e);
                false
            }
        }
    }

    /// Signs in with an API key. The key is not kept.
    pub fn save_key(&mut self, host: &dyn PagesHost, key: &str) -> bool {
        let key = key.trim();
        if key.is_empty() {
            self.notice = Some("Paste the Composio API key first.".into());
            return false;
        }
        let answer = host.composio_key(key);
        self.take(answer)
    }

    pub fn sign_out(&mut self, host: &dyn PagesHost) -> bool {
        let answer = host.composio_sign_out();
        self.take(answer)
    }

    /// The address where the person approves the connection, to open in the browser.
    pub fn connect(&mut self, host: &dyn PagesHost, slug: &str) -> Option<String> {
        match host.composio_connect(slug) {
            Ok(url) => {
                self.notice = None;
                Some(url)
            }
            Err(e) => {
                self.notice = Some(e);
                None
            }
        }
    }

    /// Removes the app's connection. Without a key sign-in the host cannot, so the answer is the page of Composio that can.
    pub fn disconnect(&mut self, host: &dyn PagesHost, slug: &str) -> Option<&'static str> {
        if !self.status.can_disconnect {
            return Some(MANAGE_URL);
        }
        let answer = host.composio_disconnect(slug);
        self.take(answer);
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pages::fake::FakePages;

    fn signed_in() -> Status {
        Status {
            state: "signed_in".into(),
            account: Some("me@example.com".into()),
            uses_api_key: true,
            can_disconnect: true,
            loading: false,
            error: None,
            apps: vec![
                App { slug: "gmail".into(), name: "Gmail".into(), connected: true, account: Some("me@example.com".into()) },
                App { slug: "slack".into(), name: "Slack".into(), connected: false, account: None },
            ],
        }
    }

    #[test]
    fn a_key_signs_in_and_the_apps_follow_the_hosts_answer() {
        let host = FakePages::new();
        *host.composio.borrow_mut() = signed_in();
        host.composio.borrow_mut().state = "signed_out".into();
        let mut model = ConnectionsModel::new();
        model.load(&host, false);
        assert_eq!(model.account(), Account::SignedOut);
        // A blank key is refused before it is sent.
        assert!(!model.save_key(&host, "  "));
        assert_eq!(model.problem(), Some("Paste the Composio API key first."));
        assert_eq!(host.calls.borrow().len(), 1);
        assert!(model.save_key(&host, " ck_123 "));
        assert_eq!(*host.calls.borrow(), ["composio refresh=false", "composio_key ck_123"]);
        assert_eq!(model.account(), Account::SignedIn);
        assert_eq!(model.apps().len(), 2);
        assert!(model.problem().is_none());
        assert!(model.sign_out(&host));
        assert_eq!(model.account(), Account::SignedOut);
    }

    #[test]
    fn connect_answers_the_address_to_open_and_a_failure_shows_its_text() {
        let host = FakePages::new();
        *host.composio.borrow_mut() = signed_in();
        let mut model = ConnectionsModel::new();
        model.load(&host, true);
        assert_eq!(model.connect(&host, "slack").as_deref(), Some("https://connect.example.com/slack"));
        *host.fail.borrow_mut() = Some("Composio answered 500".into());
        assert_eq!(model.connect(&host, "slack"), None);
        assert_eq!(model.problem(), Some("Composio answered 500"));
        assert_eq!(*host.calls.borrow(), ["composio refresh=true", "composio_connect slack", "composio_connect slack"]);
    }

    #[test]
    fn disconnect_asks_the_host_or_sends_the_person_to_composio() {
        let host = FakePages::new();
        *host.composio.borrow_mut() = signed_in();
        let mut model = ConnectionsModel::new();
        model.load(&host, false);
        assert_eq!(model.disconnect(&host, "gmail"), None);
        assert!(!host.composio.borrow().apps[0].connected);
        assert_eq!(*host.calls.borrow(), ["composio refresh=false", "composio_disconnect gmail"]);
        // A sign-in that is not a key cannot remove an app here.
        host.composio.borrow_mut().can_disconnect = false;
        model.load(&host, false);
        assert_eq!(model.disconnect(&host, "gmail"), Some(MANAGE_URL));
        assert_eq!(host.calls.borrow().len(), 3);
    }

    #[test]
    fn the_empty_list_says_why() {
        let mut model = ConnectionsModel::with_status(Status { state: "signed_in".into(), loading: true, ..Default::default() });
        assert_eq!(model.empty_text(), "Loading\u{2026}");
        model.status.loading = false;
        assert_eq!(model.empty_text(), "Nothing to show yet. Press Refresh.");
        model.status.error = Some("no network".into());
        assert!(model.empty_text().starts_with("Could not load"));
        assert_eq!(model.problem(), Some("no network"));
    }
}
