//! Settings, Connect apps: one catalogue of apps, each connected directly to its own server or through Composio, the connect flow
//! with its Composio step, the connected list with custom MCP servers and the Composio account row at its end. The host holds every
//! sign-in and every secret (`/v1/connections`, `/v1/composio`). This app drives the browser pages it opens and never sees a token.
//! No GUI code.
//!
//! The Mac works the same way, and these types mirror it so the two screens say the same things:
//! `ConnectAppsModel` (Sources/IronPetCore/Composio/ConnectAppsModel.swift) is `ConnectionsModel` here, `ConnectFlow`
//! (Sources/IronPetCore/Composio/ConnectFlow.swift) is the `FlowState` machine on it, and `CustomServerForm`
//! (Sources/IronPetCore/Connections/CustomServerForm.swift) is `CustomServerForm` below. `sign_in_mark` words the marks as
//! `ComposioCatalog.SignIn.mark` does.

use std::collections::{HashMap, HashSet};

use serde::Deserialize;
use serde_json::{json, Value};

pub use crate::device_tools::connections_group::ServerState as LocalState;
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
    /// `direct` for an app with its own server, `composio` for the rest.
    #[serde(default)]
    pub route: String,
    /// The app's own server, for a direct app. Jira and Confluence share one.
    pub url: Option<String>,
}

impl CatalogApp {
    /// The catalogue says `direct` only for an entry that names a server.
    pub fn is_direct(&self) -> bool {
        self.route == "direct" && self.url.is_some()
    }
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

/// What pressing Connect asked the host, as `POST /v1/composio/apps/:slug/connect` and `POST /v1/connections/apps/:slug/connect`
/// answer it.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct ConnectAnswer {
    /// The page where the person approves the connection.
    pub url: Option<String>,
    /// The app is connected already, so nothing needs opening.
    #[serde(default)]
    pub connected: bool,
    /// A direct sign-in the host finishes itself. `GET /v1/connections/sign-ins/:id` reports it.
    pub sign_in: Option<String>,
}

/// How an app is reached.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Route {
    Direct,
    Composio,
}

impl Route {
    /// The small text under an app's name.
    pub fn label(self) -> &'static str {
        match self {
            Route::Direct => "Direct",
            Route::Composio => "Through Composio",
        }
    }
}

/// The line under the connected list. It says what ironpet keeps and that no agent gets a credential.
pub const FOOTER: &str = "ironpet keeps each sign-in on the host and forwards your agents' calls to the app. No agent gets a credential. Anything that sends, posts, deletes or pays asks you first. Reading and drafting do not.";

/// The most tiles a category shows before View all.
pub const TILES_PER_SECTION: usize = 6;

/// How many two-second checks a Composio approval waits before it gives up, as the Mac's 180 seconds.
const APPROVAL_CHECKS: u32 = 90;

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
}

#[derive(Debug, Clone, PartialEq)]
pub struct Tile {
    pub slug: String,
    pub name: String,
    pub description: Option<String>,
    pub mark: Option<&'static str>,
    pub connected: bool,
    pub control: Control,
    pub route: Route,
}

impl Tile {
    pub fn route_label(&self) -> &'static str {
        self.route.label()
    }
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

/// A connected app in the connected list.
#[derive(Debug, Clone, PartialEq)]
pub struct ConnectedRow {
    pub slug: String,
    pub name: String,
    /// One label per active Composio account. A direct app lists none.
    pub accounts: Vec<String>,
    pub route: Route,
    /// The record of a direct connection, which Disconnect removes. None for a Composio app.
    pub connection_id: Option<String>,
}

impl ConnectedRow {
    pub fn route_label(&self) -> &'static str {
        self.route.label()
    }
}

/// A custom MCP server in the connected list.
#[derive(Debug, Clone, PartialEq)]
pub struct CustomRow {
    pub id: String,
    pub name: String,
    /// The address, or the full command line of a local command.
    pub detail: String,
    pub is_command: bool,
    pub enabled: bool,
    /// Why the server cannot be reached, when the last check failed.
    pub problem: Option<String>,
}

impl CustomRow {
    /// The text under the name: the problem, "Off", or the address.
    pub fn status(&self) -> String {
        if let Some(problem) = &self.problem {
            return format!("Cannot be reached: {problem}");
        }
        if self.enabled {
            self.detail.clone()
        } else {
            format!("Off. {}", self.detail)
        }
    }

    pub fn toggle_title(&self) -> &'static str {
        if self.enabled {
            "Turn off"
        } else {
            "Turn on"
        }
    }
}

/// A local-command MCP server in the "On this computer" group: one that runs on this computer when the app is paired with a server on
/// another computer, and that server's agents use once "Connections on this computer" is on under Permissions.
#[derive(Debug, Clone, PartialEq)]
pub struct LocalRow {
    pub id: String,
    pub name: String,
    /// The command and its arguments, and the whole line as it runs.
    pub command: String,
    pub arguments: Vec<String>,
    pub command_line: String,
    /// The variables the server gets. Their values are never shown.
    pub environment_names: Vec<String>,
    pub enabled: bool,
    pub state: LocalState,
    /// How many of its tools the server's agents can see.
    pub tools: usize,
    /// The state as the page words it.
    pub state_text: String,
}

impl LocalRow {
    pub fn toggle_title(&self) -> &'static str {
        if self.enabled {
            "Turn off"
        } else {
            "Turn on"
        }
    }
}

/// The "On this computer" group as the page draws it.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct LocalSnapshot {
    /// The group is shown: the app is paired with a server on another computer (or still asking).
    pub offered: bool,
    pub device_name: String,
    /// "Connections on this computer" under Permissions is on for this pairing.
    pub switch_on: bool,
    pub servers: Vec<LocalRow>,
    /// Tools left out because more than 100 are offered.
    pub omitted: usize,
    /// Where the environment values are kept (`TokenKeeping::values_description`), once the store is known.
    pub keeping: Option<String>,
}

pub const LOCAL_TITLE: &str = "On this computer";
pub const LOCAL_EMPTY: &str =
    "No local command is added. A server added here runs on this computer, never on the server.";
pub const LOCAL_SWITCH_OFF: &str = "Nothing here runs yet. Turn on \"Connections on this computer\" under Settings, Permissions to let this server's agents use these tools.";
pub const LOCAL_SWITCH_ON: &str = "These run on this computer as you. The server's agents use their tools with any arguments and no approval.";

impl LocalSnapshot {
    /// The rows for the stored `servers` and what the group reports of them.
    pub fn build(
        offered: bool,
        device_name: &str,
        switch_on: bool,
        servers: &[crate::device_tools::local_servers::LocalServer],
        status: &crate::device_tools::connections_group::GroupStatus,
    ) -> Self {
        let rows = servers
            .iter()
            .map(|server| {
                let found = status.servers.iter().find(|s| s.id == server.id);
                let state = found.map(|s| s.state.clone()).unwrap_or(LocalState::Waiting);
                let tools = found.map(|s| s.tools).unwrap_or(0);
                let state_text = match &state {
                    LocalState::Disabled => "Off".to_string(),
                    LocalState::Waiting if !switch_on => "Not running. \"Connections on this computer\" is off under Settings, Permissions.".to_string(),
                    LocalState::Waiting => "Waiting for the connection to the server".to_string(),
                    LocalState::Starting => "Starting\u{2026}".to_string(),
                    LocalState::Running => format!("Running, {tools} {}", if tools == 1 { "tool" } else { "tools" }),
                    LocalState::Stopped(reason) => {
                        let first = reason.lines().next().unwrap_or("");
                        format!("Stopped: {}", crate::device_tools::text::clean_to(first, 160))
                    }
                };
                LocalRow {
                    id: server.id.clone(),
                    name: server.name.clone(),
                    command: server.command.clone(),
                    arguments: server.arguments.clone(),
                    command_line: server.command_line(),
                    environment_names: server.environment_names.clone(),
                    enabled: server.enabled,
                    state,
                    tools,
                    state_text,
                }
            })
            .collect();
        Self {
            offered,
            device_name: device_name.to_string(),
            switch_on,
            servers: rows,
            omitted: status.omitted,
            keeping: None,
        }
    }

    /// The line under the group's title.
    pub fn note(&self) -> &'static str {
        if self.switch_on {
            LOCAL_SWITCH_ON
        } else {
            LOCAL_SWITCH_OFF
        }
    }

    /// The line that says how many tools the group leaves out, when it does.
    pub fn omitted_text(&self) -> Option<String> {
        (self.omitted > 0).then(|| {
            format!(
                "{} {} left out: the server's agents see at most 100 tools from this computer.",
                self.omitted,
                if self.omitted == 1 {
                    "tool is"
                } else {
                    "tools are"
                }
            )
        })
    }
}

/// The Composio row at the end of the connected list, shown while a Composio sign-in or API key is in use.
#[derive(Debug, Clone, PartialEq)]
pub struct ComposioRow {
    pub account: String,
    pub uses_api_key: bool,
    /// The connected apps that go through Composio and stop working when the person signs out.
    pub app_names: Vec<String>,
}

impl ComposioRow {
    pub fn sign_out_title(&self) -> &'static str {
        "Sign out of Composio?"
    }

    pub fn sign_out_message(&self) -> String {
        let apps = list_names(&self.app_names);
        if apps.is_empty() {
            "No connected app uses Composio. You can sign in again later.".into()
        } else {
            format!("{apps} will stop working until you sign in to Composio again.")
        }
    }
}

/// "Gmail", "Gmail and Slack", "Gmail, Slack and Notion".
pub fn list_names(names: &[String]) -> String {
    match names {
        [] => String::new(),
        [one] => one.clone(),
        [init @ .., last] => format!("{} and {last}", init.join(", ")),
    }
}

/// A command and its arguments as one line, quoting what has a space.
pub fn command_text(command: &str, arguments: &[String]) -> String {
    std::iter::once(command)
        .chain(arguments.iter().map(String::as_str))
        .map(|word| if word.is_empty() || word.chars().any(char::is_whitespace) { format!("\"{word}\"") } else { word.to_string() })
        .collect::<Vec<_>>()
        .join(" ")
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

/// A connection made straight to a server: a direct app or a custom server, as `GET /v1/connections` answers it. It holds no secret,
/// only `has_secret` for a saved token or header value.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct Connection {
    pub id: String,
    pub app: Option<String>,
    #[serde(default)]
    pub name: String,
    /// `direct` or `custom`.
    #[serde(default)]
    pub route: String,
    pub url: Option<String>,
    pub command: Option<String>,
    #[serde(default)]
    pub arguments: Vec<String>,
    #[serde(default)]
    pub environment_names: Vec<String>,
    /// `oauth`, `token`, `header` or `none`.
    #[serde(default)]
    pub auth: String,
    pub header_name: Option<String>,
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub has_secret: bool,
}

/// The answer of `GET /v1/connections`, and of the routes that change a connection.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct ConnectionList {
    #[serde(default)]
    pub connections: Vec<Connection>,
    /// Why a custom server cannot be reached, by connection id. Filled only when the host was asked to check.
    #[serde(default)]
    pub problems: HashMap<String, String>,
}

/// How a sign-in the host drives is going, as `GET /v1/connections/sign-ins/:id` answers it.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct SignInState {
    /// `waiting`, `done` or `failed`.
    #[serde(default)]
    pub state: String,
    pub error: Option<String>,
    pub connection_id: Option<String>,
}

/// A tool a custom server lists.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct Tool {
    pub name: String,
    pub description: Option<String>,
}

/// The answer of `POST /v1/connections/custom`: the saved connection, or a sign-in the host drives.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct AddAnswer {
    pub connection: Option<Connection>,
    pub sign_in: Option<String>,
    pub url: Option<String>,
}

/// What the Composio section says about itself, as the Mac words it.
pub const WAITING_TEXT: &str = "Finish signing in in your browser\u{2026}";

// MARK: Connect flow

/// Pressing Connect on an app. A direct app goes straight to its own sign-in. A Composio app asks for the Composio sign-in first, in a
/// short step, and then goes on to the app's own page without a second press. Settings, the first-run Apps step and a
/// `ironpet://connect/<slug>` link in a chat all drive this one machine.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub enum FlowState {
    #[default]
    Idle,
    /// The step that says what Composio is. Only a Composio app with no Composio sign-in gets here.
    ComposioStep(String),
    SigningInComposio(String),
    ConnectingApp(String),
    /// The app's own page is open in the browser and the host waits for the person to approve.
    WaitingForApproval(String),
    Connected(String),
    Failed(String, String),
}

/// The words of the Composio step.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Step {
    pub title: String,
    pub body: String,
    pub continue_title: &'static str,
    pub api_key_title: &'static str,
}

/// The settings page a connect link opens.
pub const CONNECT_PAGE: &str = "connections";

/// The catalogue slug a `ironpet://connect/<slug>` link names. None for any other link. The flow checks that the catalogue lists the
/// app, so a slug that names nothing ends in "does not know an app".
pub fn connect_link_slug(link: &str) -> Option<String> {
    let link = link.trim();
    let (scheme, rest) = link.split_once("://")?;
    if !scheme.eq_ignore_ascii_case("ironpet") {
        return None;
    }
    let (host, path) = rest.split_once('/')?;
    if !host.eq_ignore_ascii_case("connect") || path.contains(['?', '#', '/']) {
        return None;
    }
    let slug = path.to_lowercase();
    let valid = (1..=64).contains(&slug.len()) && slug.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '_' || c == '-');
    valid.then_some(slug)
}

/// The link a chat shows to connect an app.
pub fn connect_link(slug: &str) -> String {
    format!("ironpet://connect/{}", slug.to_lowercase())
}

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
    connections: Vec<Connection>,
    problems: HashMap<String, String>,
    flow: FlowState,
    /// The host's id for the direct sign-in the flow waits on.
    flow_sign_in: Option<String>,
    flow_checks: u32,
    /// A custom server's browser sign-in the host drives: its id and the server's name.
    custom_sign_in: Option<(String, String)>,
    confirming_sign_out: bool,
    /// The custom server whose Remove asks first.
    removing: Option<String>,
    form: Option<CustomServerForm>,
    /// The "On this computer" group.
    local: LocalSnapshot,
    /// The local server whose Remove asks first.
    local_removing: Option<String>,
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

    /// A model with the search text and its matches, or the connected list open, for previews.
    pub fn with_view(mut self, query: &str, results: Vec<CatalogApp>, show_connected: bool) -> Self {
        self.query = query.to_string();
        self.results = results;
        self.show_connected = show_connected;
        self
    }

    /// A model with the catalogue, for previews.
    pub fn with_catalog(mut self, catalog: Catalog) -> Self {
        self.catalog = catalog;
        self
    }

    /// A model with the connections made straight to a server, and why some cannot be reached, for previews.
    pub fn with_connections(mut self, connections: Vec<Connection>, problems: HashMap<String, String>) -> Self {
        self.connections = connections;
        self.problems = problems;
        self.loaded = true;
        self
    }

    /// A model in a step of the connect flow, for previews.
    pub fn with_flow(mut self, flow: FlowState) -> Self {
        self.flow = flow;
        self
    }

    /// A model with Sign out asking first, for previews.
    pub fn with_confirming_sign_out(mut self) -> Self {
        self.confirming_sign_out = true;
        self
    }

    /// A model with the custom server form open, for previews.
    /// A model with the group "On this computer" filled in, for previews.
    pub fn with_local(mut self, local: LocalSnapshot) -> Self {
        self.local = local;
        self
    }

    pub fn with_form(mut self, form: CustomServerForm) -> Self {
        self.form = Some(form);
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

    fn signed_in(&self) -> bool {
        self.account() == Account::SignedIn
    }

    pub fn apps(&self) -> &[App] {
        &self.status.apps
    }

    pub fn connections(&self) -> &[Connection] {
        &self.connections
    }

    /// The line under the connected list: the host's error or the last refusal.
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

    /// Reads the Composio account and the connections made straight to a server. With `refresh`, the host reads the apps from Composio
    /// again and checks that each custom server answers. A host with no Composio account still lists its direct connections.
    pub fn load(&mut self, host: &dyn PagesHost, refresh: bool) {
        let mut notice = None;
        match host.composio(refresh) {
            Ok(status) => {
                self.status = status;
                self.loaded = true;
            }
            Err(e) => notice = Some(e),
        }
        match host.connections(refresh) {
            Ok(list) => {
                self.take_list(list, refresh);
                self.loaded = true;
            }
            Err(e) => notice = notice.or(Some(e)),
        }
        self.refresh_local(host);
        self.notice = notice;
    }

    // MARK: On this computer

    /// Reads the "On this computer" group again: the servers, their states and the switch.
    pub fn refresh_local(&mut self, host: &dyn PagesHost) {
        self.local = host.local_connections();
        if self
            .local_removing
            .as_ref()
            .is_some_and(|id| !self.local.servers.iter().any(|s| &s.id == id))
        {
            self.local_removing = None;
        }
    }

    /// The group, or none while the server is on this computer (a local command added then goes to the server).
    pub fn local(&self) -> Option<&LocalSnapshot> {
        self.local.offered.then_some(&self.local)
    }

    pub fn local_removing(&self) -> Option<&str> {
        self.local_removing.as_deref()
    }

    pub fn ask_remove_local(&mut self, id: Option<&str>) {
        self.local_removing = id.map(str::to_string);
    }

    pub fn set_local_enabled(&mut self, host: &dyn PagesHost, id: &str, enabled: bool) {
        match host.local_set_enabled(id, enabled) {
            Ok(()) => self.notice = None,
            Err(e) => self.notice = Some(e),
        }
        self.refresh_local(host);
    }

    pub fn remove_local(&mut self, host: &dyn PagesHost, id: &str) {
        self.local_removing = None;
        match host.local_remove(id) {
            Ok(()) => self.notice = None,
            Err(e) => self.notice = Some(e),
        }
        self.refresh_local(host);
    }

    fn take_list(&mut self, list: ConnectionList, checked: bool) {
        self.connections = list.connections;
        if checked {
            self.problems = list.problems;
        } else {
            let ids: HashSet<&str> = self.connections.iter().map(|c| c.id.as_str()).collect();
            self.problems.retain(|id, _| ids.contains(id.as_str()));
        }
        if self.removing.as_ref().is_some_and(|id| !self.connections.iter().any(|c| &c.id == id)) {
            self.removing = None;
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
        self.confirming_sign_out = false;
        let answer = host.composio_sign_out();
        self.take(answer)
    }

    /// Whether Sign out is asking first.
    pub fn confirming_sign_out(&self) -> bool {
        self.confirming_sign_out
    }

    pub fn set_confirming_sign_out(&mut self, on: bool) {
        self.confirming_sign_out = on;
    }

    /// Removes an app. A direct app is revoked and removed on the host. A Composio app's accounts are removed there too, and Composio's
    /// page is the answer only when the host fails to remove them (or is an older one that cannot).
    pub fn disconnect(&mut self, host: &dyn PagesHost, slug: &str, route: Route) -> Option<&'static str> {
        if route == Route::Direct {
            let Some(id) = self.direct_connection_of(slug).map(|c| c.id.clone()) else { return None };
            match host.connections_remove(&id) {
                Ok(list) => {
                    self.take_list(list, false);
                    self.notice = None;
                }
                Err(e) => self.notice = Some(e),
            }
            return None;
        }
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
        self.show_connected = on;
    }

    fn find_app(&self, slug: &str) -> Option<&CatalogApp> {
        self.catalog.categories.iter().flat_map(|c| &c.apps).chain(&self.results).find(|a| a.slug == slug)
    }

    fn name_of(&self, slug: &str) -> String {
        self.find_app(slug).map(|a| a.name.clone()).unwrap_or_else(|| slug.to_string())
    }

    /// The direct connection that serves `app`. Jira and Confluence name the same server, so one connection serves both.
    fn direct_connection(&self, app: &CatalogApp) -> Option<&Connection> {
        self.connections
            .iter()
            .find(|c| c.route == "direct" && (c.app.as_deref() == Some(app.slug.as_str()) || (app.url.is_some() && c.url == app.url)))
    }

    fn direct_connection_of(&self, slug: &str) -> Option<&Connection> {
        match self.find_app(slug) {
            Some(app) => self.direct_connection(app),
            None => self.connections.iter().find(|c| c.route == "direct" && c.app.as_deref() == Some(slug)),
        }
    }

    fn composio_connected(&self, slug: &str) -> bool {
        self.signed_in() && self.status.apps.iter().any(|a| a.slug == slug && a.connected)
    }

    /// How an app is reached now. A catalogue entry is direct only when it names a server. An app Composio already reports as
    /// connected stays on Composio unless it was also connected directly, so an update never drops a working connection.
    pub fn route_of(&self, app: &CatalogApp) -> Route {
        if !app.is_direct() {
            return Route::Composio;
        }
        if self.direct_connection(app).is_some() {
            Route::Direct
        } else if self.composio_connected(&app.slug) {
            Route::Composio
        } else {
            Route::Direct
        }
    }

    fn tile(&self, app: &CatalogApp) -> Tile {
        let route = self.route_of(app);
        let connected = match route {
            Route::Direct => self.direct_connection(app).is_some(),
            Route::Composio => self.composio_connected(&app.slug),
        };
        Tile {
            slug: app.slug.clone(),
            name: app.name.clone(),
            description: app.description.clone(),
            // The marks describe Composio's apps. A direct app signs in with its own page.
            mark: if route == Route::Composio { sign_in_mark(&app.sign_in) } else { None },
            connected,
            control: if connected { Control::Connected } else { Control::Connect },
            route,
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

    /// The tile of one app of the catalogue, picked or found by search.
    pub fn tile_of(&self, slug: &str) -> Option<Tile> {
        self.find_app(slug).map(|a| self.tile(a))
    }

    /// The connected apps: each direct connection, then each app Composio reports as connected (picked or not). A signed-out Composio
    /// has no apps of its own.
    pub fn connected_rows(&self) -> Vec<ConnectedRow> {
        let mut rows = Vec::new();
        for connection in self.connections.iter().filter(|c| c.route == "direct") {
            let slug = connection.app.clone().unwrap_or_else(|| connection.id.clone());
            let name = self.find_app(&slug).map(|a| a.name.clone()).unwrap_or_else(|| connection.name.clone());
            rows.push(ConnectedRow { slug, name, accounts: Vec::new(), route: Route::Direct, connection_id: Some(connection.id.clone()) });
        }
        if !self.signed_in() {
            return rows;
        }
        for app in self.status.apps.iter().filter(|a| a.connected) {
            let accounts = if app.accounts.is_empty() {
                vec![app.account.clone().unwrap_or_else(|| "Connected account".into())]
            } else {
                app.accounts.iter().map(|x| x.label.clone().unwrap_or_else(|| "Connected account".into())).collect()
            };
            rows.push(ConnectedRow { slug: app.slug.clone(), name: app.name.clone(), accounts, route: Route::Composio, connection_id: None });
        }
        rows
    }

    /// The custom servers, in the order they were added.
    pub fn custom_rows(&self) -> Vec<CustomRow> {
        self.connections
            .iter()
            .filter(|c| c.route == "custom")
            .map(|c| CustomRow {
                id: c.id.clone(),
                name: c.name.clone(),
                detail: c.command.as_ref().map(|command| command_text(command, &c.arguments)).or_else(|| c.url.clone()).unwrap_or_default(),
                is_command: c.command.is_some(),
                enabled: c.enabled,
                problem: self.problems.get(&c.id).cloned(),
            })
            .collect()
    }

    /// The Composio row, or none with neither a sign-in nor a selected key.
    pub fn composio_row(&self) -> Option<ComposioRow> {
        if !self.signed_in() {
            return None;
        }
        let app_names = self.connected_rows().into_iter().filter(|r| r.route == Route::Composio).map(|r| r.name).collect();
        let account = match self.status.account.as_deref().filter(|a| !a.is_empty()) {
            Some(account) => account.to_string(),
            None if self.status.uses_api_key => "your API key".to_string(),
            None => "your Composio account".to_string(),
        };
        Some(ComposioRow { account, uses_api_key: self.status.uses_api_key, app_names })
    }

    /// The slugs of every connected app, whichever way it connects.
    pub fn connected_slugs(&self) -> HashSet<String> {
        self.connected_rows().into_iter().map(|r| r.slug).collect()
    }

    pub fn is_connected(&self, slug: &str) -> bool {
        self.connected_rows().iter().any(|r| r.slug == slug)
    }

    pub fn connected_count(&self) -> usize {
        self.connected_rows().len() + self.custom_rows().len()
    }

    /// The button for the connected count, such as "3 connected".
    pub fn connected_title(&self) -> String {
        format!("{} connected", self.connected_count())
    }

    // MARK: The connect flow

    pub fn flow(&self) -> &FlowState {
        &self.flow
    }

    /// The app the flow is about, or none while idle.
    pub fn flow_slug(&self) -> Option<&str> {
        match &self.flow {
            FlowState::Idle => None,
            FlowState::ComposioStep(s)
            | FlowState::SigningInComposio(s)
            | FlowState::ConnectingApp(s)
            | FlowState::WaitingForApproval(s)
            | FlowState::Connected(s)
            | FlowState::Failed(s, _) => Some(s),
        }
    }

    pub fn flow_app_name(&self) -> String {
        self.flow_slug().map(|s| self.name_of(s)).unwrap_or_default()
    }

    /// True while the Composio step is on screen, including the wait for the Composio sign-in.
    pub fn flow_shows_step(&self) -> bool {
        matches!(self.flow, FlowState::ComposioStep(_) | FlowState::SigningInComposio(_))
    }

    /// True from the first press until the flow ends, so a second Connect waits.
    pub fn flow_busy(&self) -> bool {
        !matches!(self.flow, FlowState::Idle | FlowState::Connected(_) | FlowState::Failed(..))
    }

    /// True while a check of the host is due: a Composio sign-in, an approval, or a custom server's sign-in.
    pub fn waiting(&self) -> bool {
        matches!(self.flow, FlowState::SigningInComposio(_) | FlowState::WaitingForApproval(_)) || self.custom_sign_in.is_some()
    }

    /// The step's title, body and button names. None outside the step.
    pub fn flow_step(&self) -> Option<Step> {
        if !self.flow_shows_step() {
            return None;
        }
        let name = self.flow_app_name();
        Some(Step {
            title: format!("Connect {name} with Composio"),
            body: format!("Composio is a service that connects apps like {name} to your agents. Composio holds the access to {name}, not ironpet. Sign in to Composio once, then {name} opens its own sign-in page."),
            continue_title: "Continue with Composio",
            api_key_title: "Use an API key",
        })
    }

    /// One line for the screen. It names Composio only on the Composio route.
    pub fn flow_message(&self) -> Option<String> {
        let name = self.flow_app_name();
        match &self.flow {
            FlowState::Idle | FlowState::ComposioStep(_) => None,
            FlowState::SigningInComposio(_) => Some("Finish signing in to Composio in your browser\u{2026}".into()),
            FlowState::ConnectingApp(_) => Some(format!("Opening {name}\u{2026}")),
            FlowState::WaitingForApproval(_) => Some(format!("Approve {name} in your browser\u{2026}")),
            FlowState::Connected(_) => Some(format!("{name} is connected.")),
            FlowState::Failed(_, reason) => Some(reason.clone()),
        }
    }

    /// The line under the connected list while a custom server signs in.
    pub fn custom_sign_in_message(&self) -> Option<String> {
        self.custom_sign_in.as_ref().map(|(_, name)| format!("Approve {name} in your browser\u{2026}"))
    }

    fn fail(&mut self, slug: &str, reason: impl Into<String>) {
        self.flow = FlowState::Failed(slug.to_string(), reason.into());
    }

    /// Starts connecting `slug`. The answer is the page to open in the browser, when there is one. The flow ends in `Connected`, in
    /// `Failed`, in the Composio step, or waits for the person to approve in the browser.
    pub fn start_connect(&mut self, host: &dyn PagesHost, slug: &str) -> Option<String> {
        let slug = slug.to_lowercase();
        if self.flow_busy() {
            return None;
        }
        self.notice = None;
        if self.catalog.categories.is_empty() {
            self.load_catalog(host);
        }
        if self.connections.is_empty() && !self.loaded {
            self.load(host, false);
        }
        let app = match self.find_app(&slug).cloned() {
            Some(app) => Some(app),
            None => host.composio_search(&slug).ok().and_then(|found| found.into_iter().find(|a| a.slug == slug)),
        };
        let Some(app) = app else {
            self.fail(&slug, format!("ironpet does not know an app called {slug}."));
            return None;
        };
        // A found app is kept, so its name and route are known while the flow runs.
        if self.find_app(&slug).is_none() {
            self.results.push(app.clone());
        }
        match self.route_of(&app) {
            Route::Direct => {
                if self.direct_connection(&app).is_some() {
                    self.flow = FlowState::Connected(slug);
                    return None;
                }
                self.connect_direct(host, &slug)
            }
            Route::Composio => {
                if self.composio_connected(&slug) {
                    self.flow = FlowState::Connected(slug);
                    None
                } else if self.signed_in() {
                    self.connect_composio_app(host, &slug)
                } else {
                    self.flow = FlowState::ComposioStep(slug);
                    None
                }
            }
        }
    }

    fn connect_direct(&mut self, host: &dyn PagesHost, slug: &str) -> Option<String> {
        self.flow = FlowState::ConnectingApp(slug.to_string());
        match host.connections_connect(slug) {
            Ok(answer) => match (answer.connected, answer.url, answer.sign_in) {
                (false, Some(url), Some(id)) => {
                    self.flow = FlowState::WaitingForApproval(slug.to_string());
                    self.flow_sign_in = Some(id);
                    self.flow_checks = 0;
                    Some(url)
                }
                (false, ..) => {
                    self.fail(slug, "The host sent no sign-in page.");
                    None
                }
                _ => {
                    self.reload_connections(host);
                    self.flow = FlowState::Connected(slug.to_string());
                    None
                }
            },
            Err(e) => {
                self.fail(slug, e);
                None
            }
        }
    }

    fn connect_composio_app(&mut self, host: &dyn PagesHost, slug: &str) -> Option<String> {
        self.flow = FlowState::ConnectingApp(slug.to_string());
        match host.composio_connect(slug) {
            Ok(ConnectAnswer { url: Some(url), connected: false, .. }) => {
                self.flow = FlowState::WaitingForApproval(slug.to_string());
                self.flow_sign_in = None;
                self.flow_checks = 0;
                Some(url)
            }
            Ok(_) => {
                self.refresh_composio(host, true);
                self.flow = FlowState::Connected(slug.to_string());
                None
            }
            Err(e) => {
                self.fail(slug, e);
                None
            }
        }
    }

    fn refresh_composio(&mut self, host: &dyn PagesHost, refresh: bool) {
        if let Ok(status) = host.composio(refresh) {
            self.status = status;
            self.loaded = true;
        }
    }

    fn reload_connections(&mut self, host: &dyn PagesHost) {
        if let Ok(list) = host.connections(false) {
            self.take_list(list, false);
        }
    }

    /// "Continue with Composio": the browser sign-in on the host. The answer is the Composio page to open. The flow goes on to the
    /// app's own page when a check finds the account signed in.
    pub fn continue_with_composio(&mut self, host: &dyn PagesHost) -> Option<String> {
        let FlowState::ComposioStep(slug) = self.flow.clone() else { return None };
        match host.composio_sign_in() {
            Ok(url) => {
                self.status.state = "signing_in".into();
                self.status.error = None;
                self.flow = FlowState::SigningInComposio(slug);
                Some(url)
            }
            Err(e) => {
                self.fail(&slug, e);
                None
            }
        }
    }

    /// "Use an API key": the person's own Composio key instead of the sign-in. The answer is the app's own page to open.
    pub fn use_api_key(&mut self, host: &dyn PagesHost, key: &str) -> Option<String> {
        let FlowState::ComposioStep(slug) = self.flow.clone() else { return None };
        if !self.save_key(host, key) {
            let reason = self.notice.take().unwrap_or_else(|| "ironpet could not use that API key.".into());
            self.fail(&slug, reason);
            return None;
        }
        self.connect_composio_app(host, &slug)
    }

    /// Closes the step or stops waiting. Nothing already connected is undone.
    pub fn cancel_flow(&mut self, host: &dyn PagesHost) {
        // The Composio sign-in has no id of its own. The host ends the one that waits, local or relayed, so Connect works again.
        if matches!(self.flow, FlowState::SigningInComposio(_)) {
            let _ = host.composio_cancel_sign_in();
        }
        if let Some(id) = self.flow_sign_in.take() {
            let _ = host.connections_cancel_sign_in(&id);
        }
        if let Some((id, _)) = self.custom_sign_in.take() {
            let _ = host.connections_cancel_sign_in(&id);
        }
        self.flow = FlowState::Idle;
    }

    /// Clears a finished or failed flow.
    pub fn dismiss_flow(&mut self) {
        if !self.flow_busy() {
            self.flow = FlowState::Idle;
        }
    }

    /// One check of what the browser is doing, every two seconds while `waiting`. The answer is the page to open next, which only the
    /// step from the Composio sign-in to the app's own page has.
    pub fn poll(&mut self, host: &dyn PagesHost) -> Option<String> {
        self.poll_custom(host);
        match self.flow.clone() {
            FlowState::SigningInComposio(slug) => {
                self.refresh_composio(host, false);
                if self.signed_in() {
                    self.connect_composio_app(host, &slug)
                } else if let Some(error) = self.status.error.clone() {
                    self.fail(&slug, error);
                    None
                } else if self.account() == Account::SignedOut {
                    self.flow = FlowState::ComposioStep(slug);
                    None
                } else {
                    None
                }
            }
            FlowState::WaitingForApproval(slug) => {
                self.flow_checks += 1;
                match self.flow_sign_in.clone() {
                    Some(id) => match host.connections_sign_in(&id) {
                        Ok(state) if state.state == "done" => {
                            self.flow_sign_in = None;
                            self.reload_connections(host);
                            self.flow = FlowState::Connected(slug);
                        }
                        Ok(state) if state.state == "failed" => {
                            self.flow_sign_in = None;
                            self.fail(&slug, state.error.unwrap_or_else(|| "The sign-in did not finish.".into()));
                        }
                        _ => {}
                    },
                    None => {
                        self.refresh_composio(host, true);
                        if self.composio_connected(&slug) {
                            self.flow = FlowState::Connected(slug);
                        } else if self.flow_checks >= APPROVAL_CHECKS {
                            let name = self.name_of(&slug);
                            self.fail(&slug, format!("{name} was not approved in time. Press Connect to try again."));
                        }
                    }
                }
                None
            }
            _ => None,
        }
    }

    fn poll_custom(&mut self, host: &dyn PagesHost) {
        let Some((id, name)) = self.custom_sign_in.clone() else { return };
        match host.connections_sign_in(&id) {
            Ok(state) if state.state == "done" => {
                self.custom_sign_in = None;
                self.reload_connections(host);
                self.notice = None;
            }
            Ok(state) if state.state == "failed" => {
                self.custom_sign_in = None;
                self.notice = Some(state.error.unwrap_or_else(|| format!("{name} did not finish signing in.")));
            }
            _ => {}
        }
    }

    // MARK: Custom servers

    pub fn removing(&self) -> Option<&str> {
        self.removing.as_deref()
    }

    /// Remove asks first, naming what is deleted.
    pub fn ask_remove(&mut self, id: Option<&str>) {
        self.removing = id.map(str::to_string);
    }

    pub fn set_enabled(&mut self, host: &dyn PagesHost, id: &str, enabled: bool) {
        match host.connections_enable(id, enabled) {
            Ok(list) => {
                self.take_list(list, false);
                self.notice = None;
            }
            Err(e) => self.notice = Some(e),
        }
    }

    pub fn remove_custom(&mut self, host: &dyn PagesHost, id: &str) {
        self.removing = None;
        match host.connections_remove(id) {
            Ok(list) => {
                self.take_list(list, false);
                self.notice = None;
            }
            Err(e) => self.notice = Some(e),
        }
    }

    pub fn form(&self) -> Option<&CustomServerForm> {
        self.form.as_ref()
    }

    pub fn form_mut(&mut self) -> Option<&mut CustomServerForm> {
        self.form.as_mut()
    }

    /// Opens the form to add a server, or to edit the custom server `editing`.
    pub fn open_form(&mut self, editing: Option<&str>) {
        let mut form = match editing {
            Some(id) => self
                .connections
                .iter()
                .find(|c| c.id == id && c.route == "custom")
                .map(CustomServerForm::editing),
            None => Some(CustomServerForm::new()),
        };
        if let Some(form) = form.as_mut() {
            form.local_offered = self.local.offered && editing.is_none();
        }
        self.form = form;
    }

    /// Opens the form to change a server of the "On this computer" group.
    pub fn open_local_form(&mut self, id: &str) {
        self.form = self
            .local
            .servers
            .iter()
            .find(|s| s.id == id)
            .map(CustomServerForm::editing_local);
    }

    pub fn close_form(&mut self) {
        self.form = None;
    }

    /// Saves the form. An address with a browser sign-in answers the page to open, and the host finishes the sign-in. The form closes
    /// when the server was saved or its sign-in started, and stays open with its error otherwise.
    pub fn save_form(&mut self, host: &dyn PagesHost) -> Option<String> {
        let form = self.form.as_mut()?;
        match form.save(host) {
            SaveResult::Failed => None,
            SaveResult::Saved => {
                self.form = None;
                self.reload_connections(host);
                self.refresh_local(host);
                None
            }
            SaveResult::SignIn { id, url } => {
                let name = form.name.trim().to_string();
                self.custom_sign_in = Some((id, name));
                self.form = None;
                Some(url)
            }
        }
    }
}

// MARK: Custom server form

/// The "Add custom server" form: a name and either an address with a way to sign in or a local command, a Test that shows the tools
/// the server has or the error, and a Save that stays off until the fields as they stand now passed that test. A local command shows
/// its full command line and asks before its first run. Secret values are masked inputs. They go to the host, which keeps them in
/// its secret store, and the host never sends one back: a saved secret shows as "saved" and a blank field keeps it.
#[derive(Clone, PartialEq)]
pub struct CustomServerForm {
    /// The connection being edited, or none when adding.
    pub editing: Option<String>,
    pub name: String,
    pub kind: FormKind,
    pub auth: FormAuth,
    pub address: String,
    pub token: String,
    pub header_name: String,
    pub header_value: String,
    pub command: String,
    /// The arguments as one line. Quotes group words that contain a space.
    pub arguments: String,
    pub environment: Vec<EnvRow>,
    outcome: Outcome,
    saving: bool,
    save_error: Option<String>,
    /// The command line the person agreed to run. Changing the command or the arguments takes the agreement back.
    confirmed_command_line: Option<String>,
    /// The fields the last finished test ran with.
    tested_fields: Option<String>,
    /// A token or header value is saved on the host, so a blank field keeps it.
    saved_secret: bool,
    /// The environment names that have a saved value on the host.
    saved_environment: Vec<String>,
    /// The app is paired with a server on another computer, so a local command goes to this computer's own store.
    pub local_offered: bool,
    /// The form changes a server of the "On this computer" group.
    editing_local: bool,
    /// The sign-in and address of the connection as saved, to know when a saved secret no longer applies.
    saved_auth: Option<(String, FormAuth)>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FormKind {
    Remote,
    Command,
}

impl FormKind {
    pub fn title(self) -> &'static str {
        match self {
            FormKind::Remote => "Server address",
            FormKind::Command => "Local command",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FormAuth {
    OAuth,
    Token,
    Header,
    None,
}

impl FormAuth {
    /// The ways to sign in to a server with an address.
    pub const CHOICES: [FormAuth; 4] = [FormAuth::OAuth, FormAuth::Token, FormAuth::Header, FormAuth::None];

    pub fn title(self) -> &'static str {
        match self {
            FormAuth::OAuth => "Browser sign-in",
            FormAuth::Token => "Token",
            FormAuth::Header => "Header",
            FormAuth::None => "No sign-in",
        }
    }

    fn wire(self) -> &'static str {
        match self {
            FormAuth::OAuth => "oauth",
            FormAuth::Token => "token",
            FormAuth::Header => "header",
            FormAuth::None => "none",
        }
    }

    fn parse(text: &str) -> Self {
        match text {
            "token" => FormAuth::Token,
            "header" => FormAuth::Header,
            "none" => FormAuth::None,
            _ => FormAuth::OAuth,
        }
    }
}

#[derive(Clone, Default, PartialEq, Eq)]
pub struct EnvRow {
    pub name: String,
    pub value: String,
}

/// `{:?}` shows the name and hides the value, so a log line cannot carry a secret.
impl std::fmt::Debug for EnvRow {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("EnvRow").field("name", &self.name).field("value", &"<hidden>").finish()
    }
}

/// `{:?}` leaves out the token and the header value, so a log line cannot carry a secret.
impl std::fmt::Debug for CustomServerForm {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("CustomServerForm")
            .field("editing", &self.editing)
            .field("name", &self.name)
            .field("kind", &self.kind)
            .field("auth", &self.auth)
            .field("address", &self.address)
            .field("environment", &self.environment)
            .finish_non_exhaustive()
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum Outcome {
    Untested,
    Testing,
    Tools(Vec<Tool>),
    Failed(String),
}

/// What Save did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SaveResult {
    Saved,
    /// The server's own sign-in page is to open. The host finishes the sign-in.
    SignIn { id: String, url: String },
    Failed,
}

impl Default for CustomServerForm {
    fn default() -> Self {
        Self::new()
    }
}

impl CustomServerForm {
    pub fn new() -> Self {
        Self {
            editing: None,
            name: String::new(),
            kind: FormKind::Remote,
            auth: FormAuth::OAuth,
            address: String::new(),
            token: String::new(),
            header_name: String::new(),
            header_value: String::new(),
            command: String::new(),
            arguments: String::new(),
            environment: Vec::new(),
            outcome: Outcome::Untested,
            saving: false,
            save_error: None,
            confirmed_command_line: None,
            tested_fields: None,
            saved_secret: false,
            saved_environment: Vec::new(),
            local_offered: false,
            editing_local: false,
            saved_auth: None,
        }
    }

    /// The form of a server of the "On this computer" group. Its values are not in the row: a saved one shows as saved and a blank
    /// field keeps it.
    pub fn editing_local(row: &LocalRow) -> Self {
        let mut form = Self::new();
        form.editing = Some(row.id.clone());
        form.name = row.name.clone();
        form.kind = FormKind::Command;
        form.auth = FormAuth::None;
        form.command = row.command.clone();
        form.arguments = row
            .arguments
            .iter()
            .map(|a| {
                if a.chars().any(char::is_whitespace) {
                    format!("\"{a}\"")
                } else {
                    a.clone()
                }
            })
            .collect::<Vec<_>>()
            .join(" ");
        form.saved_environment = row.environment_names.clone();
        form.environment = row
            .environment_names
            .iter()
            .map(|n| EnvRow {
                name: n.clone(),
                value: String::new(),
            })
            .collect();
        form.local_offered = true;
        form.editing_local = true;
        form
    }

    /// True when Test and Save go to this computer's own store and client: a local command, with the app paired with a server on
    /// another computer, that is new or already local.
    pub fn is_local(&self) -> bool {
        self.local_offered
            && self.kind == FormKind::Command
            && (self.editing.is_none() || self.editing_local)
    }

    /// The form changes a server of the "On this computer" group.
    pub fn is_editing_local(&self) -> bool {
        self.editing_local
    }

    /// The question before the first run of the command.
    pub fn confirm_title(&self) -> &'static str {
        if self.is_local() {
            "Run this command on this computer?"
        } else {
            "Run this command on the host?"
        }
    }

    /// Where the saved values go, in the words under the fields.
    pub fn environment_note(&self) -> &'static str {
        if self.is_local() {
            "Environment values stay on this computer, protected the way the pairing token is. Only you can add a command: no agent can."
        } else {
            "Environment values go to the host's secret store. Only you can add a command: no agent can."
        }
    }

    /// The form of a saved custom server. Its secret values are not sent to this app: a saved one is listed as saved and kept while
    /// its field stays blank.
    pub fn editing(connection: &Connection) -> Self {
        let mut form = Self::new();
        form.editing = Some(connection.id.clone());
        form.name = connection.name.clone();
        form.kind = if connection.command.is_some() { FormKind::Command } else { FormKind::Remote };
        form.auth = FormAuth::parse(&connection.auth);
        form.address = connection.url.clone().unwrap_or_default();
        form.command = connection.command.clone().unwrap_or_default();
        form.arguments = connection.arguments.iter().map(|a| if a.chars().any(char::is_whitespace) { format!("\"{a}\"") } else { a.clone() }).collect::<Vec<_>>().join(" ");
        form.header_name = connection.header_name.clone().unwrap_or_default();
        form.saved_secret = connection.has_secret;
        form.saved_environment = connection.environment_names.clone();
        form.environment = connection.environment_names.iter().map(|n| EnvRow { name: n.clone(), value: String::new() }).collect();
        form.saved_auth = Some((form.address.clone(), form.auth));
        form
    }

    pub fn title(&self) -> &'static str {
        if self.editing.is_none() {
            "Add custom server"
        } else {
            "Edit custom server"
        }
    }

    /// The whole command, as it will run. None for a server with an address.
    pub fn command_line(&self) -> Option<String> {
        (self.kind == FormKind::Command).then(|| command_text(self.command.trim(), &split_words(&self.arguments)))
    }

    /// A saved token or header value still applies: the address and sign-in are as they were saved.
    fn keeps_saved_secret(&self) -> bool {
        self.saved_secret && self.saved_auth.as_ref().is_some_and(|(address, auth)| address.trim() == self.address.trim() && *auth == self.auth)
    }

    /// The hint of a secret field that has a saved value.
    pub fn keeps_secret(&self) -> bool {
        self.kind == FormKind::Remote && matches!(self.auth, FormAuth::Token | FormAuth::Header) && self.keeps_saved_secret()
    }

    /// Whether the environment value of `name` is saved on the host, so a blank field keeps it.
    pub fn keeps_environment(&self, name: &str) -> bool {
        self.editing.is_some() && self.saved_environment.iter().any(|n| n == name.trim())
    }

    /// What is wrong with the fields now, in the words of the host's checks. None when they are complete.
    pub fn validation_error(&self) -> Option<String> {
        if self.name.trim().is_empty() {
            return Some("Give the server a name.".into());
        }
        if self.kind == FormKind::Command {
            return self.command.trim().is_empty().then(|| "Enter the command to run.".into());
        }
        let address = self.address.trim();
        let bad_address = "Enter the server's address, such as https://example.com/mcp.";
        let Ok(url) = url::Url::parse(address) else { return Some(bad_address.into()) };
        let Some(host) = url.host_str().filter(|h| !h.is_empty()) else { return Some(bad_address.into()) };
        let loopback = ["localhost", "127.0.0.1", "[::1]"].contains(&host);
        if !(url.scheme() == "https" || (url.scheme() == "http" && loopback)) {
            return Some("The address must start with https://.".into());
        }
        if self.auth == FormAuth::Token && self.token.is_empty() && !self.keeps_saved_secret() {
            return Some("Enter the token.".into());
        }
        if [&self.token, &self.header_value].iter().any(|v| v.contains(['\r', '\n'])) {
            return Some("The token and header value must be on one line.".into());
        }
        if self.auth == FormAuth::Header {
            let name = self.header_name.trim();
            if name.is_empty() || !name.chars().all(|c| c.is_ascii() && (c as u32) > 32 && c != ':' && (c as u32) != 127) {
                return Some("Enter a header name such as X-Api-Key.".into());
            }
            if self.header_value.is_empty() && !self.keeps_saved_secret() {
                return Some("Enter the header value.".into());
            }
        }
        None
    }

    /// Which values are secrets: they show as dots and go to the host's secret store, never to its settings files.
    pub fn secret_fields(&self) -> Vec<String> {
        match (self.kind, self.auth) {
            (FormKind::Command, _) => self.environment.iter().filter(|r| !r.name.trim().is_empty()).map(|r| format!("environment.{}", r.name.trim())).collect(),
            (FormKind::Remote, FormAuth::Token) => vec!["token".into()],
            (FormKind::Remote, FormAuth::Header) => vec!["headerValue".into()],
            _ => Vec::new(),
        }
    }

    /// A browser sign-in cannot be tested before it happens. Signing in is the test, and it runs when the person presses Save.
    pub fn tests_before_saving(&self) -> bool {
        self.kind == FormKind::Command || self.auth != FormAuth::OAuth
    }

    /// True when Test would first ask the person to agree to run the command.
    pub fn needs_confirmation(&self) -> bool {
        self.kind == FormKind::Command && self.confirmed_command_line != self.command_line()
    }

    pub fn can_test(&self) -> bool {
        self.validation_error().is_none() && self.tests_before_saving() && self.outcome != Outcome::Testing && !self.saving
    }

    pub fn can_save(&self) -> bool {
        if self.validation_error().is_some() || self.outcome == Outcome::Testing || self.saving {
            return false;
        }
        !self.tests_before_saving() || self.passed()
    }

    /// A form with a test result for its fields as they are now, for previews.
    pub fn with_outcome(mut self, outcome: Outcome) -> Self {
        self.tested_fields = Some(self.fingerprint());
        self.outcome = outcome;
        self
    }

    /// True when the last test found tools for the fields as they stand now.
    fn passed(&self) -> bool {
        self.tested_fields.as_deref() == Some(self.fingerprint().as_str()) && matches!(self.outcome, Outcome::Tools(_))
    }

    /// The result to show. A result for fields that have changed since is not shown.
    pub fn visible_outcome(&self) -> Outcome {
        match &self.outcome {
            Outcome::Untested | Outcome::Testing => self.outcome.clone(),
            other if self.tested_fields.as_deref() == Some(self.fingerprint().as_str()) => other.clone(),
            _ => Outcome::Untested,
        }
    }

    pub fn save_title(&self) -> &'static str {
        if self.tests_before_saving() {
            "Save"
        } else {
            "Sign in and save"
        }
    }

    pub fn save_error(&self) -> Option<&str> {
        self.save_error.as_deref()
    }

    /// The person agreed to run the command line shown.
    pub fn confirm_command(&mut self) {
        self.confirmed_command_line = self.command_line();
    }

    fn fingerprint(&self) -> String {
        let environment = self.environment.iter().filter(|r| !r.name.trim().is_empty()).map(|r| format!("{}={}", r.name.trim(), r.value)).collect::<Vec<_>>().join("\u{1f}");
        [
            self.name.trim(),
            self.kind.title(),
            self.auth.wire(),
            self.address.trim(),
            &self.token,
            self.header_name.trim(),
            &self.header_value,
            self.command.trim(),
            &self.arguments,
            &environment,
        ]
        .join("\u{1e}")
    }

    /// The body the host takes for Test, Save and Update. A secret that is blank stays out of it, and the host keeps the saved one.
    pub fn draft(&self, confirmed: bool) -> Value {
        let mut draft = json!({ "name": self.name.trim(), "confirmed": confirmed });
        if let Some(id) = &self.editing {
            draft["id"] = json!(id);
        }
        if self.kind == FormKind::Command {
            let environment: serde_json::Map<String, Value> =
                self.environment.iter().filter(|r| !r.name.trim().is_empty()).map(|r| (r.name.trim().to_string(), json!(r.value))).collect();
            draft["command"] = json!(self.command.trim());
            draft["arguments"] = json!(split_words(&self.arguments));
            draft["auth"] = json!("none");
            draft["environment"] = Value::Object(environment);
        } else {
            draft["url"] = json!(self.address.trim());
            draft["arguments"] = json!([]);
            draft["auth"] = json!(self.auth.wire());
            if self.auth == FormAuth::Token && !self.token.is_empty() {
                draft["token"] = json!(self.token);
            }
            if self.auth == FormAuth::Header {
                draft["header_name"] = json!(self.header_name.trim());
                if !self.header_value.is_empty() {
                    draft["header_value"] = json!(self.header_value);
                }
            }
        }
        draft
    }

    /// Runs the test. A command that was not agreed to is not run: `needs_confirmation` is true and the screen asks first.
    pub fn test(&mut self, host: &dyn PagesHost) {
        if !self.can_test() || self.needs_confirmation() {
            return;
        }
        let fields = self.fingerprint();
        self.outcome = Outcome::Testing;
        let draft = self.draft(self.kind == FormKind::Command);
        let answer = if self.is_local() {
            host.local_test(&draft)
        } else {
            host.connections_test(&draft)
        };
        self.outcome = match answer {
            Ok(tools) => Outcome::Tools(tools),
            Err(e) => Outcome::Failed(e),
        };
        self.tested_fields = Some(fields);
    }

    /// Saves the connection. A failure stays in `save_error`.
    pub fn save(&mut self, host: &dyn PagesHost) -> SaveResult {
        if !self.can_save() {
            return SaveResult::Failed;
        }
        self.saving = true;
        self.save_error = None;
        let draft = self.draft(false);
        let answer = if self.is_local() {
            host.local_save(&draft).map(|()| AddAnswer::default())
        } else {
            match &self.editing {
                Some(id) => host
                    .connections_update(id, &draft)
                    .map(|_| AddAnswer::default()),
                None => host.connections_add(&draft),
            }
        };
        self.saving = false;
        match answer {
            Ok(AddAnswer { sign_in: Some(id), url: Some(url), .. }) => SaveResult::SignIn { id, url },
            Ok(_) => SaveResult::Saved,
            Err(e) => {
                self.save_error = Some(e);
                SaveResult::Failed
            }
        }
    }
}

/// Splits a line into words. A word in double or single quotes keeps its spaces. A backslash keeps the next character.
pub fn split_words(line: &str) -> Vec<String> {
    let mut words = Vec::new();
    let mut current = String::new();
    let mut quote: Option<char> = None;
    let mut started = false;
    let mut escaped = false;
    for c in line.chars() {
        if escaped {
            current.push(c);
            escaped = false;
            continue;
        }
        if c == '\\' && quote != Some('\'') {
            escaped = true;
            started = true;
            continue;
        }
        if let Some(open) = quote {
            if c == open {
                quote = None;
            } else {
                current.push(c);
            }
        } else if c == '"' || c == '\'' {
            quote = Some(c);
            started = true;
        } else if c.is_whitespace() {
            if started {
                words.push(std::mem::take(&mut current));
                started = false;
            }
        } else {
            current.push(c);
            started = true;
        }
    }
    if started {
        words.push(current);
    }
    words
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

    fn app(slug: &str, name: &str, route: &str, url: Option<&str>) -> CatalogApp {
        CatalogApp {
            slug: slug.into(),
            name: name.into(),
            description: Some(format!("About {name}.")),
            category: None,
            sign_in: "browser".into(),
            route: route.into(),
            url: url.map(str::to_string),
        }
    }

    /// Slack goes through Composio. Notion, Jira and Confluence name a server of their own.
    fn mixed_catalog() -> Catalog {
        Catalog {
            categories: vec![CatalogCategory {
                name: "Work".into(),
                apps: vec![
                    app("slack", "Slack", "composio", None),
                    app("gmail", "Gmail", "composio", None),
                    app("notion", "Notion", "direct", Some("https://mcp.notion.example/mcp")),
                    app("jira", "Jira", "direct", Some("https://mcp.atlassian.example/v1/mcp")),
                    app("confluence", "Confluence", "direct", Some("https://mcp.atlassian.example/v1/mcp")),
                ],
            }],
            total: 5,
        }
    }

    fn host_with_catalog() -> FakePages {
        let host = FakePages::new();
        *host.catalog.borrow_mut() = mixed_catalog();
        host
    }

    fn direct(app: &str, name: &str, url: &str) -> Connection {
        Connection { id: format!("id_{app}"), app: Some(app.into()), name: name.into(), route: "direct".into(), url: Some(url.into()), auth: "oauth".into(), enabled: true, has_secret: true, ..Default::default() }
    }

    fn custom(id: &str, name: &str) -> Connection {
        Connection { id: id.into(), name: name.into(), route: "custom".into(), url: Some("https://tools.example.com/mcp".into()), auth: "token".into(), enabled: true, has_secret: true, ..Default::default() }
    }

    fn model_with(host: &FakePages) -> ConnectionsModel {
        let mut model = ConnectionsModel::new();
        model.load(host, false);
        model.load_catalog(host);
        model
    }

    fn sent(host: &FakePages, prefix: &str) -> usize {
        host.calls.borrow().iter().filter(|c| c.starts_with(prefix)).count()
    }

    // MARK: Composio account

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
        assert_eq!(sent(&host, "composio_key"), 0);
        assert!(model.save_key(&host, " ck_123 "));
        assert_eq!(*host.calls.borrow(), ["composio refresh=false", "connections check=false", "composio_key ck_123"]);
        assert_eq!(model.account(), Account::SignedIn);
        assert_eq!(model.apps().len(), 2);
        assert!(model.problem().is_none());
        assert!(model.sign_out(&host));
        assert_eq!(model.account(), Account::SignedOut);
    }

    #[test]
    fn a_host_with_no_composio_account_still_lists_its_direct_connections() {
        let host = FakePages::new();
        host.connection_list.borrow_mut().connections = vec![direct("notion", "Notion", "https://mcp.notion.example/mcp")];
        *host.fail_call.borrow_mut() = Some(("composio refresh".into(), "this host has no Composio account".into()));
        let mut model = ConnectionsModel::new();
        model.load(&host, false);
        assert!(model.loaded());
        assert_eq!(model.problem(), Some("this host has no Composio account"));
        assert_eq!(model.connected_count(), 1);
    }

    #[test]
    fn the_composio_row_ends_the_connected_list_only_with_a_sign_in_or_key() {
        let host = FakePages::new();
        *host.composio.borrow_mut() = signed_in();
        host.connection_list.borrow_mut().connections = vec![direct("notion", "Notion", "https://mcp.notion.example/mcp")];
        let mut model = model_with(&host);
        let row = model.composio_row().expect("signed in");
        assert_eq!(row.account, "me@example.com");
        assert!(row.uses_api_key);
        assert_eq!(row.app_names, ["Gmail"], "a direct app does not stop working when Composio signs out");
        assert_eq!(row.sign_out_title(), "Sign out of Composio?");
        assert_eq!(row.sign_out_message(), "Gmail will stop working until you sign in to Composio again.");
        assert!(!model.confirming_sign_out());
        model.set_confirming_sign_out(true);
        assert!(model.sign_out(&host));
        assert!(!model.confirming_sign_out());
        assert!(model.composio_row().is_none(), "signed out: no row");
        // Several apps are listed in words, none says so.
        let many = ComposioRow { account: "a".into(), uses_api_key: false, app_names: vec!["Gmail".into(), "Slack".into(), "Notion".into()] };
        assert_eq!(many.sign_out_message(), "Gmail, Slack and Notion will stop working until you sign in to Composio again.");
        let none = ComposioRow { app_names: vec![], ..many };
        assert_eq!(none.sign_out_message(), "No connected app uses Composio. You can sign in again later.");
    }

    #[test]
    fn the_row_names_the_account_or_the_key_when_the_host_knows_no_email() {
        let mut status = signed_in();
        status.account = None;
        assert_eq!(ConnectionsModel::with_status(status.clone()).composio_row().unwrap().account, "your API key");
        status.uses_api_key = false;
        assert_eq!(ConnectionsModel::with_status(status).composio_row().unwrap().account, "your Composio account");
    }

    // MARK: The connect flow

    #[test]
    fn a_composio_app_with_no_sign_in_shows_the_step_and_sends_nothing_to_composio() {
        let host = host_with_catalog();
        let mut model = model_with(&host);
        assert_eq!(model.start_connect(&host, "slack"), None);
        assert_eq!(model.flow(), &FlowState::ComposioStep("slack".into()));
        let step = model.flow_step().expect("the step");
        assert_eq!(step.title, "Connect Slack with Composio");
        assert!(step.body.contains("Composio holds the access to Slack, not ironpet."));
        assert_eq!((step.continue_title, step.api_key_title), ("Continue with Composio", "Use an API key"));
        assert_eq!((sent(&host, "composio_sign_in"), sent(&host, "composio_connect")), (0, 0));
        assert!(model.flow_busy());
        // A second press waits.
        assert_eq!(model.start_connect(&host, "gmail"), None);
        assert_eq!(model.flow_slug(), Some("slack"));
    }

    #[test]
    fn after_the_composio_sign_in_the_apps_own_page_opens_without_a_second_press() {
        let host = host_with_catalog();
        let mut model = model_with(&host);
        model.start_connect(&host, "slack");
        let page = model.continue_with_composio(&host);
        assert_eq!(page.as_deref(), Some("https://auth.composio.dev/authorize?client_id=c"));
        assert_eq!(model.flow(), &FlowState::SigningInComposio("slack".into()));
        assert_eq!(model.flow_message().as_deref(), Some("Finish signing in to Composio in your browser\u{2026}"));
        assert!(model.waiting());
        // The browser has not come back yet.
        assert_eq!(model.poll(&host), None);
        assert_eq!(model.flow(), &FlowState::SigningInComposio("slack".into()));
        // The host finished the sign-in, so the same check goes on to Slack's page.
        *host.composio.borrow_mut() = signed_in();
        assert_eq!(model.poll(&host).as_deref(), Some("https://connect.example.com/slack"));
        assert_eq!(model.flow(), &FlowState::WaitingForApproval("slack".into()));
        assert_eq!(model.flow_message().as_deref(), Some("Approve Slack in your browser\u{2026}"));
        // The person approved in the browser.
        host.composio.borrow_mut().apps[1].connected = true;
        assert_eq!(model.poll(&host), None);
        assert_eq!(model.flow(), &FlowState::Connected("slack".into()));
        assert_eq!(model.flow_message().as_deref(), Some("Slack is connected."));
        assert!(!model.flow_busy() && !model.waiting());
        assert_eq!(sent(&host, "composio_sign_in"), 1);
    }

    #[test]
    fn an_api_key_in_the_step_signs_in_and_goes_on_to_the_apps_page() {
        let host = host_with_catalog();
        let mut model = model_with(&host);
        model.start_connect(&host, "slack");
        *host.composio.borrow_mut() = signed_in();
        host.composio.borrow_mut().state = "signed_out".into();
        // A blank key stays in the step with a failure.
        assert_eq!(model.use_api_key(&host, " "), None);
        assert!(matches!(model.flow(), FlowState::Failed(slug, reason) if slug == "slack" && reason == "Paste the Composio API key first."));
        model.dismiss_flow();
        model.start_connect(&host, "slack");
        assert_eq!(model.use_api_key(&host, "ck_1").as_deref(), Some("https://connect.example.com/slack"));
        assert_eq!(model.flow(), &FlowState::WaitingForApproval("slack".into()));
    }

    #[test]
    fn a_composio_sign_in_that_failed_or_was_not_finished_ends_the_wait() {
        let host = host_with_catalog();
        let mut model = model_with(&host);
        model.start_connect(&host, "slack");
        model.continue_with_composio(&host);
        *host.composio.borrow_mut() = Status { state: "signed_out".into(), error: Some("The Composio sign-in was not finished in time.".into()), ..Default::default() };
        model.poll(&host);
        assert_eq!(model.flow(), &FlowState::Failed("slack".into(), "The Composio sign-in was not finished in time.".into()));
        // Not signed in and no error: back to the step.
        model.dismiss_flow();
        *host.composio.borrow_mut() = Status::default();
        model.start_connect(&host, "slack");
        model.continue_with_composio(&host);
        *host.composio.borrow_mut() = Status::default();
        model.poll(&host);
        assert_eq!(model.flow(), &FlowState::ComposioStep("slack".into()));
        // Cancel while waiting leaves the flow idle.
        model.continue_with_composio(&host);
        model.cancel_flow(&host);
        assert_eq!(model.flow(), &FlowState::Idle);
    }

    #[test]
    fn cancelling_the_composio_sign_in_tells_the_host_and_connect_works_again() {
        let host = host_with_catalog();
        let mut model = model_with(&host);
        model.start_connect(&host, "slack");
        model.continue_with_composio(&host);
        assert_eq!(model.flow(), &FlowState::SigningInComposio("slack".into()));
        model.cancel_flow(&host);
        assert_eq!(model.flow(), &FlowState::Idle);
        assert_eq!(sent(&host, "composio_cancel_sign_in"), 1);
        // Cancelling anything else asks the host nothing about Composio.
        model.start_connect(&host, "slack");
        model.cancel_flow(&host);
        assert_eq!(sent(&host, "composio_cancel_sign_in"), 1);
        // The host ended the sign-in with a reason: the page shows it and Connect can be pressed again.
        model.start_connect(&host, "slack");
        model.continue_with_composio(&host);
        *host.composio.borrow_mut() = Status { state: "signed_out".into(), error: Some("The sign-in was not finished in time.".into()), ..Default::default() };
        model.poll(&host);
        assert_eq!(model.flow(), &FlowState::Failed("slack".into(), "The sign-in was not finished in time.".into()));
        model.dismiss_flow();
        assert!(!model.flow_busy());
        model.start_connect(&host, "slack");
        assert_eq!(model.flow(), &FlowState::ComposioStep("slack".into()));
    }

    #[test]
    fn a_composio_approval_that_is_never_given_fails_after_the_wait() {
        let host = host_with_catalog();
        *host.composio.borrow_mut() = signed_in();
        let mut model = model_with(&host);
        model.start_connect(&host, "slack");
        for _ in 0..APPROVAL_CHECKS {
            assert!(matches!(model.flow(), FlowState::WaitingForApproval(_)));
            model.poll(&host);
        }
        assert_eq!(model.flow(), &FlowState::Failed("slack".into(), "Slack was not approved in time. Press Connect to try again.".into()));
    }

    #[test]
    fn a_direct_app_signs_in_with_its_own_page_and_never_touches_composio() {
        let host = host_with_catalog();
        let mut model = model_with(&host);
        let tile = model.tile_of("notion").unwrap();
        assert_eq!((tile.route, tile.route_label()), (Route::Direct, "Direct"));
        assert_eq!(model.tile_of("slack").unwrap().route_label(), "Through Composio");
        let page = model.start_connect(&host, "notion");
        assert_eq!(page.as_deref(), Some("https://auth.example.com/authorize/notion"));
        assert_eq!(model.flow(), &FlowState::WaitingForApproval("notion".into()));
        assert_eq!(model.flow_message().as_deref(), Some("Approve Notion in your browser\u{2026}"));
        // The host is still signing in.
        model.poll(&host);
        assert_eq!(model.flow(), &FlowState::WaitingForApproval("notion".into()));
        // It finished: the connection is listed and the flow is done.
        host.connection_list.borrow_mut().connections.push(direct("notion", "Notion", "https://mcp.notion.example/mcp"));
        *host.sign_in_state.borrow_mut() = SignInState { state: "done".into(), error: None, connection_id: Some("id_notion".into()) };
        model.poll(&host);
        assert_eq!(model.flow(), &FlowState::Connected("notion".into()));
        assert!(model.tile_of("notion").unwrap().connected);
        assert_eq!(model.connected_rows()[0].route_label(), "Direct");
        // Nothing asked Composio to sign in, connect or list.
        assert_eq!((sent(&host, "composio_sign_in"), sent(&host, "composio_connect"), sent(&host, "composio_key")), (0, 0, 0));
        assert!(!host.calls.borrow().iter().any(|c| c.contains("Composio") || c.starts_with("composio_search")));
    }

    #[test]
    fn a_direct_sign_in_that_failed_shows_the_hosts_reason_and_cancel_tells_the_host() {
        let host = host_with_catalog();
        let mut model = model_with(&host);
        model.start_connect(&host, "notion");
        *host.sign_in_state.borrow_mut() = SignInState { state: "failed".into(), error: Some("Notion's sign-in was not finished in time.".into()), connection_id: None };
        model.poll(&host);
        assert_eq!(model.flow(), &FlowState::Failed("notion".into(), "Notion's sign-in was not finished in time.".into()));
        model.dismiss_flow();
        model.start_connect(&host, "notion");
        model.cancel_flow(&host);
        assert_eq!(model.flow(), &FlowState::Idle);
        assert_eq!(sent(&host, "connections_cancel_sign_in si_notion"), 1);
        // The host refusing to start says why.
        *host.fail_call.borrow_mut() = Some(("connections_connect".into(), "Notion's sign-in does not accept new apps.".into()));
        model.start_connect(&host, "notion");
        assert_eq!(model.flow_message().as_deref(), Some("Notion's sign-in does not accept new apps."));
    }

    #[test]
    fn a_sign_in_the_server_marks_server_computer_only_shows_its_reason_and_opens_no_page() {
        let host = host_with_catalog();
        let mut model = model_with(&host);
        let reason = "This sign-in returns to the server's own computer. Sign in on that computer.";
        *host.fail_call.borrow_mut() = Some(("connections_connect".into(), reason.into()));
        assert_eq!(model.start_connect(&host, "notion"), None, "no page for the browser here");
        assert_eq!(model.flow_message().as_deref(), Some(reason));
    }

    #[test]
    fn an_app_that_is_connected_already_is_not_connected_again() {
        let host = host_with_catalog();
        host.connection_list.borrow_mut().connections = vec![direct("notion", "Notion", "https://mcp.notion.example/mcp")];
        *host.composio.borrow_mut() = signed_in();
        let mut model = model_with(&host);
        model.start_connect(&host, "notion");
        assert_eq!(model.flow(), &FlowState::Connected("notion".into()));
        model.start_connect(&host, "gmail");
        assert_eq!(model.flow(), &FlowState::Connected("gmail".into()));
        assert_eq!((sent(&host, "connections_connect"), sent(&host, "composio_connect")), (0, 0));
    }

    #[test]
    fn an_unknown_app_is_found_by_the_host_or_named_as_unknown() {
        let host = host_with_catalog();
        *host.catalog_search.borrow_mut() = vec![app("basecamp", "Basecamp", "composio", None)];
        let mut model = model_with(&host);
        model.start_connect(&host, "Basecamp");
        assert_eq!(model.flow(), &FlowState::ComposioStep("basecamp".into()));
        assert_eq!(model.flow_app_name(), "Basecamp");
        model.cancel_flow(&host);
        model.start_connect(&host, "nothing");
        assert_eq!(model.flow(), &FlowState::Failed("nothing".into(), "ironpet does not know an app called nothing.".into()));
    }

    #[test]
    fn an_app_composio_already_connected_stays_on_composio_and_jira_and_confluence_share_one_connection() {
        let host = host_with_catalog();
        let mut status = signed_in();
        status.apps.push(App { slug: "notion".into(), name: "Notion".into(), connected: true, ..Default::default() });
        *host.composio.borrow_mut() = status;
        host.connection_list.borrow_mut().connections = vec![direct("jira", "Atlassian", "https://mcp.atlassian.example/v1/mcp")];
        let model = model_with(&host);
        assert_eq!(model.tile_of("notion").unwrap().route, Route::Composio, "an update never drops a working connection");
        assert!(model.tile_of("notion").unwrap().connected);
        let (jira, confluence) = (model.tile_of("jira").unwrap(), model.tile_of("confluence").unwrap());
        assert!(jira.connected && confluence.connected);
        assert_eq!((jira.route, confluence.route), (Route::Direct, Route::Direct));
        let rows = model.connected_rows();
        assert_eq!(rows.iter().map(|r| (r.name.as_str(), r.route_label())).collect::<Vec<_>>(), [("Jira", "Direct"), ("Gmail", "Through Composio"), ("Notion", "Through Composio")]);
        // Disconnecting the direct row removes the one record that serves both apps.
        let mut model = model;
        assert_eq!(model.disconnect(&host, "jira", Route::Direct), None);
        assert!(!model.tile_of("confluence").unwrap().connected);
        assert_eq!(sent(&host, "connections_remove id_jira"), 1);
    }

    #[test]
    fn a_direct_tile_has_no_composio_mark_and_a_composio_tile_keeps_it() {
        let mut catalog = mixed_catalog();
        catalog.categories[0].apps[0].sign_in = "api_key".into();
        catalog.categories[0].apps[2].sign_in = "api_key".into();
        let model = ConnectionsModel::with_status(Status::default()).with_catalog(catalog);
        assert_eq!(model.tile_of("slack").unwrap().mark, Some("Needs an API key"));
        assert_eq!(model.tile_of("notion").unwrap().mark, None);
    }

    // MARK: Chat link

    #[test]
    fn a_connect_link_names_the_app_and_nothing_else_opens_the_step() {
        assert_eq!(connect_link_slug("ironpet://connect/notion").as_deref(), Some("notion"));
        assert_eq!(connect_link_slug("IronPet://Connect/Google_Calendar").as_deref(), Some("google_calendar"));
        assert_eq!(connect_link_slug("  ironpet://connect/slack  ").as_deref(), Some("slack"));
        for other in [
            "ironpet://connect/",
            "ironpet://connect",
            "ironpet://connect/slack/extra",
            "ironpet://connect/slack?x=1",
            "ironpet://connect/slack#top",
            "ironpet://pair?c=1",
            "https://connect/slack",
            "ironpet://connect/../etc",
            "ironpet://connect/sl ack",
            "ironpet://settings/connections",
        ] {
            assert_eq!(connect_link_slug(other), None, "{other}");
        }
        assert_eq!(connect_link_slug(&format!("ironpet://connect/{}", "a".repeat(65))), None);
        assert_eq!(connect_link("Notion"), "ironpet://connect/notion");
        assert_eq!(CONNECT_PAGE, "connections");
    }

    // MARK: Custom servers

    #[test]
    fn custom_servers_list_with_their_status_and_turn_off_and_remove_asks_first() {
        let host = FakePages::new();
        let mut command = custom("c2", "Local tools");
        command.url = None;
        command.command = Some("npx".into());
        command.arguments = vec!["-y".into(), "my server".into()];
        command.auth = "none".into();
        host.connection_list.borrow_mut().connections = vec![custom("c1", "Team tools"), command];
        let mut model = model_with(&host);
        let rows = model.custom_rows();
        assert_eq!(rows[0].status(), "https://tools.example.com/mcp");
        assert_eq!(rows[1].detail, "npx -y \"my server\"");
        assert!(rows[1].is_command);
        assert_eq!(model.connected_count(), 2);
        model.set_enabled(&host, "c1", false);
        let off = &model.custom_rows()[0];
        assert_eq!((off.status().as_str(), off.toggle_title()), ("Off. https://tools.example.com/mcp", "Turn on"));
        // A refresh checks the servers, and a failure shows on the row.
        host.connection_list.borrow_mut().problems.insert("c1".into(), "401 Unauthorized".into());
        model.load(&host, true);
        assert_eq!(model.custom_rows()[0].status(), "Cannot be reached: 401 Unauthorized");
        // A plain read keeps the last check.
        model.load(&host, false);
        assert_eq!(model.custom_rows()[0].problem.as_deref(), Some("401 Unauthorized"));
        // Remove asks first, and the answer removes the record.
        model.ask_remove(Some("c1"));
        assert_eq!(model.removing(), Some("c1"));
        assert_eq!(sent(&host, "connections_remove"), 0);
        model.remove_custom(&host, "c1");
        assert_eq!((model.removing(), model.custom_rows().len()), (None, 1));
        assert!(model.custom_rows().iter().all(|r| r.problem.is_none()));
    }

    #[test]
    fn a_new_custom_server_with_a_token_is_tested_then_saved_and_the_token_goes_to_the_host_only() {
        let host = FakePages::new();
        *host.tools.borrow_mut() = vec![Tool { name: "search".into(), description: Some("Searches".into()) }];
        let mut model = ConnectionsModel::new();
        model.open_form(None);
        {
            let form = model.form_mut().unwrap();
            assert_eq!(form.title(), "Add custom server");
            assert_eq!(form.validation_error().as_deref(), Some("Give the server a name."));
            form.name = "Team tools".into();
            form.address = "http://tools.example.com/mcp".into();
            assert_eq!(form.validation_error().as_deref(), Some("The address must start with https://."));
            form.address = "https://tools.example.com/mcp".into();
            // Browser sign-in is the default and cannot be tested before it happens.
            assert!(!form.tests_before_saving());
            assert_eq!(form.save_title(), "Sign in and save");
            form.auth = FormAuth::Token;
            assert_eq!(form.secret_fields(), ["token"]);
            assert_eq!(form.validation_error().as_deref(), Some("Enter the token."));
            form.token = "tok_secret".into();
            assert_eq!(form.validation_error(), None);
            // Save stays off until the fields as they stand passed a test.
            assert!(form.can_test() && !form.can_save());
            form.test(&host);
            assert_eq!(form.visible_outcome(), Outcome::Tools(vec![Tool { name: "search".into(), description: Some("Searches".into()) }]));
            assert!(form.can_save());
            // Changing a field takes the result back.
            form.address = "https://other.example.com/mcp".into();
            assert_eq!(form.visible_outcome(), Outcome::Untested);
            assert!(!form.can_save());
            form.address = "https://tools.example.com/mcp".into();
            assert!(form.can_save());
        }
        assert_eq!(model.save_form(&host), None);
        assert!(model.form().is_none(), "saved, so the form closes");
        assert_eq!(model.custom_rows().len(), 1);
        let drafts = host.drafts.borrow();
        assert_eq!(drafts.len(), 2, "one test and one save, both to the host");
        assert_eq!(drafts[1]["token"], "tok_secret");
        assert_eq!(drafts[1]["auth"], "token");
        // The model keeps no secret: the listed connection has only a flag.
        assert!(model.connections()[0].has_secret);
        assert!(!format!("{:?}", model.connections()).contains("tok_secret"));
    }

    #[test]
    fn a_failed_test_shows_the_error_and_keeps_save_off() {
        let host = FakePages::new();
        *host.fail_call.borrow_mut() = Some(("connections_test".into(), "The server answered 401.".into()));
        let mut form = CustomServerForm::new();
        form.name = "Team tools".into();
        form.address = "https://tools.example.com/mcp".into();
        form.auth = FormAuth::None;
        form.test(&host);
        assert_eq!(form.visible_outcome(), Outcome::Failed("The server answered 401.".into()));
        assert!(!form.can_save());
    }

    #[test]
    fn a_header_form_masks_its_value_and_checks_the_name() {
        let mut form = CustomServerForm::new();
        form.name = "Team tools".into();
        form.address = "https://tools.example.com/mcp".into();
        form.auth = FormAuth::Header;
        assert_eq!(form.validation_error().as_deref(), Some("Enter a header name such as X-Api-Key."));
        form.header_name = "X Api".into();
        assert!(form.validation_error().is_some());
        form.header_name = "X-Api-Key".into();
        assert_eq!(form.validation_error().as_deref(), Some("Enter the header value."));
        form.header_value = "line\nbreak".into();
        assert_eq!(form.validation_error().as_deref(), Some("The token and header value must be on one line."));
        form.header_value = "v".into();
        assert_eq!(form.validation_error(), None);
        assert_eq!(form.secret_fields(), ["headerValue"]);
        let draft = form.draft(false);
        assert_eq!((draft["header_name"].as_str(), draft["header_value"].as_str()), (Some("X-Api-Key"), Some("v")));
    }

    #[test]
    fn a_local_command_shows_its_full_line_and_runs_only_after_the_person_agreed() {
        let host = FakePages::new();
        *host.tools.borrow_mut() = vec![Tool { name: "run".into(), description: None }];
        let mut form = CustomServerForm::new();
        form.name = "Local tools".into();
        form.kind = FormKind::Command;
        assert_eq!(form.validation_error().as_deref(), Some("Enter the command to run."));
        form.command = "npx".into();
        form.arguments = "-y \"@example/my server\" --flag".into();
        form.environment = vec![EnvRow { name: "API_TOKEN".into(), value: "env_secret".into() }, EnvRow::default()];
        assert_eq!(form.command_line().as_deref(), Some("npx -y \"@example/my server\" --flag"));
        assert_eq!(form.secret_fields(), ["environment.API_TOKEN"]);
        assert!(form.needs_confirmation());
        // Test without the agreement sends nothing.
        form.test(&host);
        assert!(host.drafts.borrow().is_empty());
        form.confirm_command();
        assert!(!form.needs_confirmation());
        form.test(&host);
        let sent = host.drafts.borrow()[0].clone();
        assert_eq!(sent["confirmed"], true);
        assert_eq!(sent["command"], "npx");
        assert_eq!(sent["arguments"], json!(["-y", "@example/my server", "--flag"]));
        assert_eq!(sent["environment"], json!({"API_TOKEN": "env_secret"}));
        assert!(form.can_save());
        // Changing the command takes the agreement back.
        form.arguments.push_str(" --other");
        assert!(form.needs_confirmation());
        assert!(!form.can_save());
        // A save never says confirmed: only a test runs a command.
        form.confirm_command();
        form.test(&host);
        assert_eq!(form.draft(false)["confirmed"], false);
    }

    #[test]
    fn editing_keeps_a_saved_secret_when_its_field_stays_blank_and_never_receives_it() {
        let host = FakePages::new();
        let mut saved = custom("c1", "Team tools");
        saved.environment_names = vec![];
        host.connection_list.borrow_mut().connections = vec![saved];
        let mut model = model_with(&host);
        model.open_form(Some("c1"));
        {
            let form = model.form_mut().unwrap();
            assert_eq!(form.title(), "Edit custom server");
            assert_eq!(form.name, "Team tools");
            assert!(form.token.is_empty(), "the host never sends a secret back");
            assert!(form.keeps_secret());
            assert_eq!(form.validation_error(), None, "a saved token needs no new one");
            form.name = "Team tools 2".into();
            form.test(&host);
            form.token = String::new();
            let draft = form.draft(false);
            assert_eq!(draft["id"], "c1");
            assert!(draft.get("token").is_none(), "a blank secret stays out of the body");
            // A new address is another server: the saved token does not carry over.
            form.address = "https://another.example.com/mcp".into();
            assert!(!form.keeps_secret());
            assert_eq!(form.validation_error().as_deref(), Some("Enter the token."));
        }
        model.form_mut().unwrap().address = "https://tools.example.com/mcp".into();
        assert_eq!(model.save_form(&host), None);
        assert_eq!(sent(&host, "connections_update c1"), 1);
        assert_eq!(model.custom_rows()[0].name, "Team tools 2");
    }

    #[test]
    fn editing_a_command_lists_its_environment_names_with_no_values() {
        let mut saved = custom("c1", "Local tools");
        saved.url = None;
        saved.command = Some("npx".into());
        saved.auth = "none".into();
        saved.has_secret = true;
        saved.environment_names = vec!["API_TOKEN".into()];
        let form = CustomServerForm::editing(&saved);
        assert_eq!(form.kind, FormKind::Command);
        assert_eq!(form.environment, vec![EnvRow { name: "API_TOKEN".into(), value: String::new() }]);
        assert!(form.keeps_environment("API_TOKEN") && !form.keeps_environment("OTHER"));
        assert_eq!(form.draft(false)["environment"], json!({"API_TOKEN": ""}));
    }

    #[test]
    fn a_custom_server_with_a_browser_sign_in_opens_its_page_and_the_host_finishes() {
        let host = FakePages::new();
        let mut model = ConnectionsModel::new();
        model.open_form(None);
        {
            let form = model.form_mut().unwrap();
            form.name = "Team tools".into();
            form.address = "https://tools.example.com/mcp".into();
            assert!(form.can_save());
        }
        assert_eq!(model.save_form(&host).as_deref(), Some("https://auth.example.com/authorize/custom"));
        assert!(model.form().is_none());
        assert!(model.waiting());
        assert_eq!(model.custom_sign_in_message().as_deref(), Some("Approve Team tools in your browser\u{2026}"));
        model.poll(&host);
        assert!(model.waiting());
        host.connection_list.borrow_mut().connections = vec![custom("c1", "Team tools")];
        *host.sign_in_state.borrow_mut() = SignInState { state: "done".into(), error: None, connection_id: Some("c1".into()) };
        model.poll(&host);
        assert!(!model.waiting());
        assert_eq!(model.custom_rows().len(), 1);
    }

    #[test]
    fn a_save_the_host_refuses_keeps_the_form_open_with_the_reason() {
        let host = FakePages::new();
        *host.fail_call.borrow_mut() = Some(("connections_add".into(), "IronPet could not save the connection's secret.".into()));
        let mut model = ConnectionsModel::new();
        model.open_form(None);
        {
            let form = model.form_mut().unwrap();
            form.name = "Team tools".into();
            form.address = "https://tools.example.com/mcp".into();
        }
        assert_eq!(model.save_form(&host), None);
        assert_eq!(model.form().unwrap().save_error(), Some("IronPet could not save the connection's secret."));
    }

    #[test]
    fn words_split_on_spaces_unless_quoted() {
        assert_eq!(split_words(r#"-y "a b" 'c d' e\ f"#), ["-y", "a b", "c d", "e f"]);
        assert_eq!(split_words("  "), Vec::<String>::new());
        assert_eq!(command_text("npx", &["-y".into(), "a b".into(), String::new()]), "npx -y \"a b\" \"\"");
    }

    // MARK: Catalogue and search

    #[test]
    fn disconnect_asks_the_host_or_sends_the_person_to_composio() {
        let host = FakePages::new();
        *host.composio.borrow_mut() = signed_in();
        let mut model = ConnectionsModel::new();
        model.load(&host, false);
        assert_eq!(model.disconnect(&host, "gmail", Route::Composio), None);
        assert!(!host.composio.borrow().apps[0].connected);
        assert_eq!(sent(&host, "composio_disconnect gmail"), 1);
        // A host that says it cannot remove (an older one) sends the person to Composio's page.
        host.composio.borrow_mut().can_disconnect = false;
        model.load(&host, false);
        assert_eq!(model.disconnect(&host, "gmail", Route::Composio), Some(MANAGE_URL));
        assert_eq!(sent(&host, "composio_disconnect"), 1);
    }

    #[test]
    fn a_failed_remove_opens_composios_manage_page_with_the_error() {
        let host = FakePages::new();
        *host.composio.borrow_mut() = signed_in();
        let mut model = ConnectionsModel::new();
        model.load(&host, false);
        *host.fail_call.borrow_mut() = Some(("composio_disconnect".into(), "Composio could not remove the connection.".into()));
        assert_eq!(model.disconnect(&host, "gmail", Route::Composio), Some(MANAGE_URL));
        assert_eq!(model.problem(), Some("Composio could not remove the connection."));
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
            route: "composio".into(),
            url: None,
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
        let app = |slug: &str, name: &str, sign_in: &str| CatalogApp { slug: slug.into(), name: name.into(), sign_in: sign_in.into(), route: "composio".into(), ..Default::default() };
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
    fn signed_out_the_apps_list_and_every_tile_can_be_pressed() {
        let host = FakePages::new();
        *host.catalog.borrow_mut() = catalog();
        let mut model = model_with(&host);
        let sections = model.sections();
        assert_eq!(sections.iter().map(|s| s.category.as_str()).collect::<Vec<_>>(), ["Chat and meetings", "Design"]);
        assert!(sections.iter().flat_map(|s| &s.tiles).all(|t| t.control == Control::Connect && !t.connected));
        assert_eq!(model.connected_count(), 0);
        assert!(model.composio_row().is_none());
        model.set_show_connected(true);
        assert!(model.show_connected(), "the list opens signed out too: direct apps and custom servers need no Composio");
    }

    #[test]
    fn a_section_shows_six_tiles_until_view_all_and_a_chip_shows_a_whole_category() {
        let host = FakePages::new();
        *host.composio.borrow_mut() = signed_in();
        *host.catalog.borrow_mut() = catalog();
        let mut model = model_with(&host);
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
        // A signed-out screen lists no Composio app.
        let out = ConnectionsModel::with_status(Status::default());
        assert!(out.connected_rows().is_empty());
    }

    #[test]
    fn disconnect_removes_for_a_browser_sign_in_too() {
        let host = FakePages::new();
        let mut status = signed_in();
        status.uses_api_key = false;
        *host.composio.borrow_mut() = status;
        let mut model = ConnectionsModel::new();
        model.load(&host, false);
        assert_eq!(model.disconnect(&host, "gmail", Route::Composio), None);
        assert_eq!(model.connected_count(), 0);
    }
    // MARK: On this computer

    fn local_server(
        id: &str,
        name: &str,
        enabled: bool,
    ) -> crate::device_tools::local_servers::LocalServer {
        crate::device_tools::local_servers::LocalServer {
            id: id.into(),
            name: name.into(),
            command: "npx".into(),
            arguments: vec![
                "-y".into(),
                "@example/files server".into(),
                "~/Projects".into(),
            ],
            environment_names: vec!["API_KEY".into()],
            enabled,
            created: 1,
            updated: 1,
            values_in: None,
        }
    }

    fn snapshot_of(
        offered: bool,
        switch_on: bool,
        states: Vec<(&str, LocalState, usize)>,
        omitted: usize,
    ) -> LocalSnapshot {
        use crate::device_tools::connections_group::{GroupStatus, ServerStatus};
        let servers: Vec<_> = states
            .iter()
            .map(|(id, _, _)| local_server(id, &format!("Server {id}"), true))
            .collect();
        let status = GroupStatus {
            servers: states
                .into_iter()
                .map(|(id, state, tools)| ServerStatus {
                    id: id.into(),
                    state,
                    tools,
                })
                .collect(),
            omitted,
        };
        LocalSnapshot::build(offered, "Test PC", switch_on, &servers, &status)
    }

    fn command_form(host: &FakePages, model: &mut ConnectionsModel) {
        model.open_form(None);
        let form = model.form_mut().unwrap();
        form.name = "Files".into();
        form.kind = FormKind::Command;
        form.command = "npx".into();
        form.arguments = "-y @example/server ~/Projects".into();
        form.environment = vec![EnvRow {
            name: "API_KEY".into(),
            value: "sk-secret-value".into(),
        }];
        let _ = host;
    }

    #[test]
    fn with_the_server_on_another_computer_the_group_is_shown_and_a_local_command_goes_to_this_computer(
    ) {
        let host = FakePages::new();
        *host.local.borrow_mut() = snapshot_of(true, true, vec![("a", LocalState::Running, 3)], 0);
        *host.tools.borrow_mut() = vec![Tool {
            name: "read".into(),
            description: None,
        }];
        let mut model = model_with(&host);
        let local = model.local().expect("the group is shown");
        assert_eq!(local.servers.len(), 1);
        command_form(&host, &mut model);
        let form = model.form_mut().unwrap();
        assert!(form.is_local());
        assert_eq!(
            form.command_line().as_deref(),
            Some("npx -y @example/server ~/Projects"),
            "the full command line shows"
        );
        assert_eq!(form.confirm_title(), "Run this command on this computer?");
        assert!(form.environment_note().contains("stay on this computer"));
        // Nothing runs before the person agrees, and then the test goes to this computer's client, not to the server.
        assert!(form.needs_confirmation());
        form.test(&host);
        assert!(host.local_drafts.borrow().is_empty());
        form.confirm_command();
        form.test(&host);
        assert_eq!(sent(&host, "local_test"), 1);
        assert_eq!(sent(&host, "connections_test"), 0);
        assert_eq!(host.local_drafts.borrow()[0]["confirmed"], true);
        assert!(model.form().unwrap().can_save());
        assert!(model.save_form(&host).is_none());
        assert_eq!(
            (sent(&host, "local_save"), sent(&host, "connections_add")),
            (1, 0),
            "it saved to On this computer"
        );
        let saved = host.local_drafts.borrow().last().unwrap().clone();
        assert_eq!(
            (saved["command"].as_str(), saved["confirmed"].clone()),
            (Some("npx"), json!(false))
        );
        assert!(model.form().is_none());
    }

    #[test]
    fn with_the_server_on_this_computer_there_is_no_group_and_a_local_command_goes_to_the_server() {
        let host = FakePages::new();
        // `Availability::SameComputer` makes the service report the group as not offered.
        *host.local.borrow_mut() = snapshot_of(false, false, vec![], 0);
        *host.tools.borrow_mut() = vec![Tool {
            name: "read".into(),
            description: None,
        }];
        let mut model = model_with(&host);
        assert!(model.local().is_none());
        command_form(&host, &mut model);
        let form = model.form_mut().unwrap();
        assert!(!form.is_local());
        assert_eq!(form.confirm_title(), "Run this command on the host?");
        form.confirm_command();
        form.test(&host);
        assert_eq!(
            (sent(&host, "connections_test"), sent(&host, "local_test")),
            (1, 0)
        );
        assert!(model.save_form(&host).is_none());
        assert_eq!(
            (sent(&host, "connections_add"), sent(&host, "local_save")),
            (1, 0),
            "it went to the server, as before"
        );
    }

    #[test]
    fn the_service_offers_the_group_only_while_the_server_is_on_another_computer() {
        use crate::device_tools::service::ToolService;
        use crate::pairing::Pairing;
        let pairing = |url: &str| Pairing {
            base_url: url.into(),
            token: "token-123456".into(),
            device_id: "dev-1".into(),
            node_id: None,
            host_name: Some("Studio".into()),
            fingerprint: None,
            pairing_id: Some("p1".into()),
        };
        let dir = tempfile::tempdir().unwrap();
        let service = ToolService::new(dir.path());
        assert!(!service.local_snapshot().offered, "no pairing");
        service.start(&pairing("http://127.0.0.1:47800"));
        assert!(
            !service.local_snapshot().offered,
            "a server on this computer (S8)"
        );
        service.start(&pairing("https://192.0.2.1:9"));
        assert!(
            service.local_snapshot().offered,
            "a server on another computer"
        );
        service.local_save(&json!({"name": "Files", "command": "npx", "arguments": ["-y"], "environment": {"API_KEY": "sk-1"}})).unwrap();
        let snapshot = service.local_snapshot();
        assert_eq!(snapshot.servers.len(), 1);
        assert!(!snapshot.switch_on);
        assert!(
            snapshot.servers[0]
                .state_text
                .contains("is off under Settings, Permissions"),
            "{}",
            snapshot.servers[0].state_text
        );
        service.close();
    }

    #[test]
    fn each_server_shows_its_name_command_line_state_and_tool_count_and_never_a_value() {
        let snapshot = snapshot_of(
            true,
            true,
            vec![
                ("a", LocalState::Running, 3),
                ("b", LocalState::Starting, 0),
                (
                    "c",
                    LocalState::Stopped(
                        "exited with code 1. Its last output on stderr:\nboom".into(),
                    ),
                    0,
                ),
                ("d", LocalState::Disabled, 0),
            ],
            0,
        );
        let texts: Vec<_> = snapshot
            .servers
            .iter()
            .map(|s| s.state_text.as_str())
            .collect();
        assert_eq!(
            texts,
            [
                "Running, 3 tools",
                "Starting\u{2026}",
                "Stopped: exited with code 1. Its last output on stderr:",
                "Off"
            ]
        );
        assert_eq!(
            snapshot.servers[0].command_line,
            "npx -y \"@example/files server\" ~/Projects"
        );
        assert_eq!(snapshot.servers[0].environment_names, ["API_KEY"]);
        assert!(
            !format!("{snapshot:?}").contains("sk-"),
            "no value is in the page model"
        );
        assert_eq!(snapshot.servers[0].toggle_title(), "Turn off");
        let one = snapshot_of(true, true, vec![("a", LocalState::Running, 1)], 0);
        assert_eq!(one.servers[0].state_text, "Running, 1 tool");
        let off = snapshot_of(true, false, vec![("a", LocalState::Waiting, 0)], 0);
        assert!(off.servers[0]
            .state_text
            .contains("\"Connections on this computer\" is off"));
        assert_eq!(off.note(), LOCAL_SWITCH_OFF);
        assert_eq!(snapshot.note(), LOCAL_SWITCH_ON);
        assert!(LOCAL_SWITCH_ON.contains("no approval") && LOCAL_SWITCH_ON.contains("as you"));
        let many = snapshot_of(true, true, vec![("a", LocalState::Running, 100)], 30);
        assert_eq!(many.omitted_text().as_deref(), Some("30 tools are left out: the server's agents see at most 100 tools from this computer."));
        assert_eq!(snapshot.omitted_text(), None);
    }

    #[test]
    fn enabling_removing_and_editing_a_local_server_go_to_this_computer() {
        let host = FakePages::new();
        *host.local.borrow_mut() = snapshot_of(true, true, vec![("a", LocalState::Running, 3)], 0);
        let mut model = model_with(&host);
        model.set_local_enabled(&host, "a", false);
        assert_eq!(sent(&host, "local_set_enabled a false"), 1);
        model.ask_remove_local(Some("a"));
        assert_eq!(model.local_removing(), Some("a"));
        model.remove_local(&host, "a");
        assert_eq!(
            (sent(&host, "local_remove a"), model.local_removing()),
            (1, None)
        );
        model.open_local_form("a");
        let form = model.form().unwrap();
        assert!(form.is_local() && form.is_editing_local());
        assert_eq!(
            (form.command.as_str(), form.arguments.as_str()),
            ("npx", "-y \"@example/files server\" ~/Projects")
        );
        assert!(
            form.keeps_environment("API_KEY"),
            "a saved value is kept while its field stays blank"
        );
        assert_eq!(
            form.environment[0].value, "",
            "the value is never in the form"
        );
        model.close_form();
        // A failure shows as the notice and does not hide the group.
        *host.fail_call.borrow_mut() = Some(("local_remove".into(), "could not save".into()));
        model.remove_local(&host, "a");
        assert_eq!(model.problem(), Some("could not save"));
    }
}
