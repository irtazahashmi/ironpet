//! Settings, Connect apps: the Composio account, a grid of picked apps by category, a search over the whole catalogue and the list of
//! connected apps. The host holds the account (`GET /v1/composio`) and the catalogue (`GET /v1/composio/catalog` and `/search`). The
//! desktop app signs in through the browser, which the host drives, or with the person's own API key. No GUI code.
//!
//! The Mac's `ConnectAppsModel` (Sources/IronPetCore/Composio/ConnectAppsModel.swift) works the same way, and `sign_in_mark` words the
//! marks as `ComposioCatalog.SignIn.mark` does.

use std::collections::HashSet;

use serde::Deserialize;

use crate::pages::PagesHost;

/// Where Composio removes a connected app when the host cannot do it, as the Mac opens it.
pub const MANAGE_URL: &str = "https://platform.composio.dev";

/// One active account of a connected app. An app can have several.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct AppAccount {
    #[serde(default)]
    pub id: String,
    pub label: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct App {
    pub slug: String,
    pub name: String,
    #[serde(default)]
    pub connected: bool,
    pub account: Option<String>,
    #[serde(default)]
    pub accounts: Vec<AppAccount>,
    /// `browser`, `none`, `dcr_oauth`, `own_app` or `api_key`.
    #[serde(default)]
    pub sign_in: String,
}

/// An app of the catalogue, as `GET /v1/composio/catalog` and `/search` answer it.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct CatalogApp {
    pub slug: String,
    pub name: String,
    pub description: Option<String>,
    pub category: Option<String>,
    #[serde(default)]
    pub sign_in: String,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct CatalogCategory {
    pub name: String,
    #[serde(default)]
    pub apps: Vec<CatalogApp>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct Catalog {
    #[serde(default)]
    pub categories: Vec<CatalogCategory>,
    /// How many apps the whole catalogue has.
    #[serde(default)]
    pub total: usize,
}

/// What pressing Connect asked the host, as `POST /v1/composio/apps/:slug/connect` answers it.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct ConnectAnswer {
    /// The page where the person approves the connection.
    pub url: Option<String>,
    /// Composio already has an active account for the app, so nothing needs opening.
    #[serde(default)]
    pub connected: bool,
}

/// What the app should do after Connect.
#[derive(Debug, Clone, PartialEq)]
pub enum Connect {
    /// Open this page in the browser. The status is checked again when the window gets focus back.
    Open(String),
    /// Already connected. The status was reloaded.
    Connected,
    /// Signed out: show the sign-in prompt. Nothing was sent.
    SignInPrompt,
    Failed,
}

/// The most tiles a category shows before View all.
pub const TILES_PER_SECTION: usize = 6;

/// The mark shown under an app before Connect, or none when a plain browser sign-in is all it takes.
pub fn sign_in_mark(sign_in: &str) -> Option<&'static str> {
    match sign_in {
        "api_key" => Some("Needs an API key"),
        "own_app" => Some("Needs your own OAuth app"),
        "dcr_oauth" => Some("Sign-in may need extra steps"),
        _ => None,
    }
}

/// The button of a tile.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Control {
    Connect,
    Connected,
    /// Signed out, so Connect shows the sign-in prompt.
    SignIn,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Tile {
    pub slug: String,
    pub name: String,
    pub description: Option<String>,
    pub mark: Option<&'static str>,
    pub connected: bool,
    pub control: Control,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Section {
    pub category: String,
    pub tiles: Vec<Tile>,
    /// How many tiles to draw: six, or all of them once expanded or when a chip is on.
    pub shown: usize,
}

impl Section {
    pub fn has_more(&self) -> bool {
        self.tiles.len() > self.shown
    }
}

/// A connected app in the connected list, with one label per active account.
#[derive(Debug, Clone, PartialEq)]
pub struct ConnectedRow {
    pub slug: String,
    pub name: String,
    pub accounts: Vec<String>,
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
pub const ABOUT: &str = "Composio connects your agents to Gmail, Calendar, Slack and more than 2,500 other apps. Signing in opens Composio's page in your browser, where you can also create an account. Composio stores your app connections. ironpet keeps the sign-in on the host and gives it to every agent it runs. Anything that sends, posts, deletes or pays asks you first. Reading and drafting do not.";
pub const SIGN_IN_LABEL: &str = "Sign up or sign in with Composio";
pub const OWN_KEY_LABEL: &str = "Use my own API key";
pub const WAITING_TEXT: &str = "Finish signing in in your browser\u{2026}";

#[derive(Debug, Clone, Default)]
pub struct ConnectionsModel {
    status: Status,
    loaded: bool,
    /// A refusal or a failure of the last action, shown under the account.
    notice: Option<String>,
    catalog: Catalog,
    /// What the search field holds, and the host's answer for it.
    query: String,
    results: Vec<CatalogApp>,
    /// The category chip that is on, or none for All.
    category: Option<String>,
    expanded: HashSet<String>,
    show_connected: bool,
    prompt_sign_in: bool,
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
            ..Self::default()
        }
    }

    /// A model with the search text and its matches, the connected list open, or the sign-in prompt up, for previews.
    pub fn with_view(mut self, query: &str, results: Vec<CatalogApp>, show_connected: bool, prompt_sign_in: bool) -> Self {
        self.query = query.to_string();
        self.results = results;
        self.show_connected = show_connected;
        self.prompt_sign_in = prompt_sign_in;
        self
    }

    /// A model with the catalogue, for previews.
    pub fn with_catalog(mut self, catalog: Catalog) -> Self {
        self.catalog = catalog;
        self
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

    /// Starts the browser sign-in. The answer is the page to open, and the account reads as signing in until the host sees the redirect.
    pub fn sign_in(&mut self, host: &dyn PagesHost) -> Option<String> {
        match host.composio_sign_in() {
            Ok(url) => {
                self.status.state = "signing_in".into();
                self.status.error = None;
                self.notice = None;
                Some(url)
            }
            Err(e) => {
                self.notice = Some(e);
                None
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

    /// Presses Connect. Signed out it only raises the sign-in prompt. Signed in, the host lists the app first, and answers either the
    /// page to approve it on or that it is connected already.
    pub fn connect(&mut self, host: &dyn PagesHost, slug: &str) -> Connect {
        if self.account() != Account::SignedIn {
            self.prompt_sign_in = true;
            return Connect::SignInPrompt;
        }
        match host.composio_connect(slug) {
            Ok(answer) => {
                self.notice = None;
                match answer.url {
                    Some(url) if !answer.connected => Connect::Open(url),
                    _ => {
                        self.load(host, true);
                        Connect::Connected
                    }
                }
            }
            Err(e) => {
                self.notice = Some(e);
                Connect::Failed
            }
        }
    }

    /// Removes the app's accounts, for a browser sign-in and for an API key. Composio's page is the answer only when the host fails to
    /// remove them (or is an older one that cannot).
    pub fn disconnect(&mut self, host: &dyn PagesHost, slug: &str) -> Option<&'static str> {
        if !self.status.can_disconnect {
            return Some(MANAGE_URL);
        }
        match host.composio_disconnect(slug) {
            Ok(status) => {
                self.take(Ok(status));
                None
            }
            Err(e) => {
                self.notice = Some(e);
                Some(MANAGE_URL)
            }
        }
    }

    // MARK: Catalogue, search and the connected list

    pub fn catalog(&self) -> &Catalog {
        &self.catalog
    }

    /// Reads the picked apps by category. The host compiles the catalogue in, so this works signed out.
    pub fn load_catalog(&mut self, host: &dyn PagesHost) {
        match host.composio_catalog() {
            Ok(catalog) => self.catalog = catalog,
            Err(e) => self.notice = Some(e),
        }
    }

    pub fn query(&self) -> &str {
        &self.query
    }

    pub fn is_searching(&self) -> bool {
        !self.query.trim().is_empty()
    }

    /// Sets the search text and asks the host for matches, up to 50 of the whole catalogue.
    pub fn set_query(&mut self, host: &dyn PagesHost, query: &str) {
        self.query = query.to_string();
        self.show_connected = false;
        if !self.is_searching() {
            self.results.clear();
            return;
        }
        match host.composio_search(query.trim()) {
            Ok(apps) => self.results = apps,
            Err(e) => {
                self.results.clear();
                self.notice = Some(e);
            }
        }
    }

    pub fn category(&self) -> Option<&str> {
        self.category.as_deref()
    }

    /// The chips: All first, then one per category.
    pub fn chips(&self) -> Vec<Option<&str>> {
        std::iter::once(None).chain(self.catalog.categories.iter().map(|c| Some(c.name.as_str()))).collect()
    }

    pub fn set_category(&mut self, category: Option<&str>) {
        self.category = category.map(str::to_string);
    }

    pub fn expand(&mut self, category: &str) {
        self.expanded.insert(category.to_string());
    }

    pub fn show_connected(&self) -> bool {
        self.show_connected
    }

    pub fn set_show_connected(&mut self, on: bool) {
        self.show_connected = on && self.account() == Account::SignedIn;
    }

    /// True after Connect was pressed signed out, until the person signs in.
    pub fn prompt_sign_in(&self) -> bool {
        self.prompt_sign_in && self.account() != Account::SignedIn
    }

    fn tile(&self, app: &CatalogApp) -> Tile {
        let signed_in = self.account() == Account::SignedIn;
        let connected = signed_in && self.status.apps.iter().any(|a| a.slug == app.slug && a.connected);
        Tile {
            slug: app.slug.clone(),
            name: app.name.clone(),
            description: app.description.clone(),
            mark: sign_in_mark(&app.sign_in),
            connected,
            control: if !signed_in {
                Control::SignIn
            } else if connected {
                Control::Connected
            } else {
                Control::Connect
            },
        }
    }

    /// The category sections of the front page. With a chip on, only that category shows, with every tile.
    pub fn sections(&self) -> Vec<Section> {
        self.catalog
            .categories
            .iter()
            .filter(|c| self.category.as_deref().map_or(true, |on| on == c.name))
            .map(|c| {
                let tiles: Vec<Tile> = c.apps.iter().map(|a| self.tile(a)).collect();
                let all = self.category.is_some() || self.expanded.contains(&c.name);
                let shown = if all { tiles.len() } else { tiles.len().min(TILES_PER_SECTION) };
                Section { category: c.name.clone(), tiles, shown }
            })
            .collect()
    }

    /// The search results, as tiles.
    pub fn results(&self) -> Vec<Tile> {
        self.results.iter().map(|a| self.tile(a)).collect()
    }

    /// The apps Composio reports as connected, picked or not. A signed-out screen has none.
    pub fn connected_rows(&self) -> Vec<ConnectedRow> {
        if self.account() != Account::SignedIn {
            return Vec::new();
        }
        self.status
            .apps
            .iter()
            .filter(|a| a.connected)
            .map(|a| ConnectedRow {
                slug: a.slug.clone(),
                name: a.name.clone(),
                accounts: if a.accounts.is_empty() {
                    vec![a.account.clone().unwrap_or_else(|| "Connected account".into())]
                } else {
                    a.accounts.iter().map(|x| x.label.clone().unwrap_or_else(|| "Connected account".into())).collect()
                },
            })
            .collect()
    }

    pub fn connected_count(&self) -> usize {
        self.connected_rows().len()
    }

    /// The button for the connected count, such as "3 connected".
    pub fn connected_title(&self) -> String {
        format!("{} connected", self.connected_count())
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
                App { slug: "gmail".into(), name: "Gmail".into(), connected: true, account: Some("person@example.com".into()),
                      accounts: vec![AppAccount { id: "gmail_test1".into(), label: Some("person@example.com".into()) },
                                     AppAccount { id: "gmail_test2".into(), label: Some("other@example.com".into()) }],
                      sign_in: "browser".into() },
                App { slug: "slack".into(), name: "Slack".into(), connected: false, sign_in: "browser".into(), ..Default::default() },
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
    fn the_browser_sign_in_answers_the_page_and_waits_until_the_host_says_signed_in() {
        let host = FakePages::new();
        let mut model = ConnectionsModel::new();
        model.load(&host, false);
        assert_eq!(model.account(), Account::SignedOut);
        assert_eq!(model.sign_in(&host).as_deref(), Some("https://auth.composio.dev/authorize?client_id=c"));
        assert_eq!(model.account(), Account::SigningIn);
        // The host finished the sign-in when the browser came back.
        *host.composio.borrow_mut() = signed_in();
        model.load(&host, false);
        assert_eq!(model.account(), Account::SignedIn);
        // A host with no listener says so, and the account stays as it was.
        let mut other = ConnectionsModel::new();
        *host.fail.borrow_mut() = Some("Signing in with the browser is not available on this host".into());
        assert_eq!(other.sign_in(&host), None);
        assert_eq!(other.problem(), Some("Signing in with the browser is not available on this host"));
        assert_eq!(other.account(), Account::SignedOut);
    }

    #[test]
    fn connect_answers_the_address_to_open_and_a_failure_shows_its_text() {
        let host = FakePages::new();
        *host.composio.borrow_mut() = signed_in();
        let mut model = ConnectionsModel::new();
        model.load(&host, true);
        assert_eq!(model.connect(&host, "slack"), Connect::Open("https://connect.example.com/slack".into()));
        *host.fail.borrow_mut() = Some("Composio answered 500".into());
        assert_eq!(model.connect(&host, "slack"), Connect::Failed);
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
        // A host that says it cannot remove (an older one) sends the person to Composio's page.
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

    fn catalog() -> Catalog {
        let app = |slug: &str, name: &str, category: &str, sign_in: &str| CatalogApp {
            slug: slug.into(),
            name: name.into(),
            description: Some(format!("About {name}.")),
            category: Some(category.into()),
            sign_in: sign_in.into(),
        };
        Catalog {
            categories: vec![
                CatalogCategory {
                    name: "Chat and meetings".into(),
                    apps: ["slack", "discord", "zoom", "googlemeet", "microsoft_teams", "webex", "skype"]
                        .iter()
                        .map(|s| app(s, s, "Chat and meetings", "browser"))
                        .collect(),
                },
                CatalogCategory { name: "Design".into(), apps: vec![app("figma", "Figma", "Design", "browser"), app("canva", "Canva", "Design", "browser")] },
            ],
            total: 2580,
        }
    }

    fn search_pool() -> Vec<CatalogApp> {
        let app = |slug: &str, name: &str, sign_in: &str| CatalogApp { slug: slug.into(), name: name.into(), sign_in: sign_in.into(), ..Default::default() };
        vec![app("basecamp", "Basecamp", "browser"), app("acuity", "Acuity Scheduling", "own_app"), app("abstract", "Abstract", "api_key"), app("atlas_mcp", "Atlas MCP", "dcr_oauth")]
    }

    #[test]
    fn the_marks_word_each_sign_in_kind_as_the_mac_does() {
        assert_eq!(sign_in_mark("api_key"), Some("Needs an API key"));
        assert_eq!(sign_in_mark("own_app"), Some("Needs your own OAuth app"));
        assert_eq!(sign_in_mark("dcr_oauth"), Some("Sign-in may need extra steps"));
        assert_eq!(sign_in_mark("browser"), None);
        assert_eq!(sign_in_mark("none"), None);
        assert_eq!(sign_in_mark(""), None);
    }

    #[test]
    fn a_search_result_shows_its_mark_before_connect() {
        let host = FakePages::new();
        *host.composio.borrow_mut() = signed_in();
        *host.catalog_search.borrow_mut() = search_pool();
        let mut model = ConnectionsModel::new();
        model.load(&host, false);
        model.set_query(&host, "a");
        let marks: Vec<_> = model.results().iter().map(|t| (t.slug.clone(), t.mark)).collect();
        assert!(marks.contains(&("acuity".into(), Some("Needs your own OAuth app"))));
        assert!(marks.contains(&("abstract".into(), Some("Needs an API key"))));
        assert!(marks.contains(&("atlas_mcp".into(), Some("Sign-in may need extra steps"))));
        assert!(marks.contains(&("basecamp".into(), None)));
        assert!(model.results().iter().all(|t| t.control == Control::Connect));
    }

    #[test]
    fn a_blank_query_is_not_a_search_and_asks_the_host_nothing() {
        let host = FakePages::new();
        let mut model = ConnectionsModel::new();
        model.set_query(&host, "   ");
        assert!(!model.is_searching());
        assert!(model.results().is_empty());
        assert!(host.calls.borrow().is_empty());
        model.set_query(&host, " base ");
        assert!(model.is_searching());
        assert_eq!(*host.calls.borrow(), ["composio_search base"]);
    }

    #[test]
    fn signed_out_the_apps_still_list_and_connect_shows_the_sign_in_prompt_without_asking_the_host() {
        let host = FakePages::new();
        *host.catalog.borrow_mut() = catalog();
        let mut model = ConnectionsModel::new();
        model.load(&host, false);
        model.load_catalog(&host);
        let sections = model.sections();
        assert_eq!(sections.iter().map(|s| s.category.as_str()).collect::<Vec<_>>(), ["Chat and meetings", "Design"]);
        assert!(sections.iter().flat_map(|s| &s.tiles).all(|t| t.control == Control::SignIn && !t.connected));
        assert!(!model.prompt_sign_in());
        let before = host.calls.borrow().len();
        assert_eq!(model.connect(&host, "slack"), Connect::SignInPrompt);
        assert!(model.prompt_sign_in());
        assert_eq!(host.calls.borrow().len(), before, "nothing was sent");
        assert_eq!(model.connected_count(), 0);
        // Signing in puts the prompt away.
        *host.composio.borrow_mut() = signed_in();
        model.load(&host, false);
        assert!(!model.prompt_sign_in());
    }

    #[test]
    fn a_section_shows_six_tiles_until_view_all_and_a_chip_shows_a_whole_category() {
        let host = FakePages::new();
        *host.composio.borrow_mut() = signed_in();
        *host.catalog.borrow_mut() = catalog();
        let mut model = ConnectionsModel::new();
        model.load(&host, false);
        model.load_catalog(&host);
        let chat = model.sections().remove(0);
        assert_eq!((chat.tiles.len(), chat.shown, chat.has_more()), (7, 6, true));
        model.expand("Chat and meetings");
        assert!(!model.sections()[0].has_more());
        let mut other = ConnectionsModel::with_status(signed_in()).with_catalog(catalog());
        assert_eq!(other.chips(), [None, Some("Chat and meetings"), Some("Design")]);
        other.set_category(Some("Chat and meetings"));
        let sections = other.sections();
        assert_eq!(sections.len(), 1);
        assert_eq!(sections[0].shown, 7);
        other.set_category(None);
        assert_eq!(other.sections().len(), 2);
    }

    #[test]
    fn connect_on_an_app_that_is_connected_already_opens_nothing() {
        let host = FakePages::new();
        *host.composio.borrow_mut() = signed_in();
        let mut model = ConnectionsModel::new();
        model.load(&host, false);
        assert_eq!(model.connect(&host, "gmail"), Connect::Connected);
        assert_eq!(*host.calls.borrow(), ["composio refresh=false", "composio_connect gmail", "composio refresh=true"]);
    }

    #[test]
    fn the_connected_count_opens_a_list_with_each_account_label() {
        let host = FakePages::new();
        *host.composio.borrow_mut() = signed_in();
        let mut model = ConnectionsModel::new();
        model.load(&host, false);
        assert_eq!(model.connected_count(), 1);
        assert_eq!(model.connected_title(), "1 connected");
        let rows = model.connected_rows();
        assert_eq!(rows[0].name, "Gmail");
        assert_eq!(rows[0].accounts, ["person@example.com", "other@example.com"]);
        model.set_show_connected(true);
        assert!(model.show_connected());
        // Searching goes back to the results.
        model.set_query(&host, "x");
        assert!(!model.show_connected());
        // A signed-out screen has no list to open.
        let mut out = ConnectionsModel::with_status(Status::default());
        out.set_show_connected(true);
        assert!(!out.show_connected());
        assert!(out.connected_rows().is_empty());
    }

    #[test]
    fn a_failed_remove_opens_composios_manage_page_with_the_error() {
        let host = FakePages::new();
        *host.composio.borrow_mut() = signed_in();
        let mut model = ConnectionsModel::new();
        model.load(&host, false);
        *host.fail.borrow_mut() = Some("Composio could not remove the connection.".into());
        assert_eq!(model.disconnect(&host, "gmail"), Some(MANAGE_URL));
        assert_eq!(model.problem(), Some("Composio could not remove the connection."));
    }

    #[test]
    fn disconnect_removes_for_a_browser_sign_in_too() {
        let host = FakePages::new();
        let mut status = signed_in();
        status.uses_api_key = false;
        *host.composio.borrow_mut() = status;
        let mut model = ConnectionsModel::new();
        model.load(&host, false);
        assert_eq!(model.disconnect(&host, "gmail"), None);
        assert_eq!(model.connected_count(), 0);
    }
}
