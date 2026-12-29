//! Settings, General: where a session's Open button goes, whether ironpet tracks coding agents, and which agents it watches. The
//! server answers `GET /v1/settings/sessions`; the texts follow the Swift Mac app's General section, with the server's computer named.
//! No GUI here.

use serde::Deserialize;
use serde_json::json;

use crate::pages::PagesHost;

/// What the model asks of the server. Every `PagesHost` answers it, and a test can answer it alone.
pub trait SessionsHost {
    fn session_settings(&self) -> Result<Option<SessionSettings>, String>;
    fn put_session_settings(&self, body: &serde_json::Value) -> Result<SessionSettings, String>;
}

impl<T: PagesHost + ?Sized> SessionsHost for T {
    fn session_settings(&self) -> Result<Option<SessionSettings>, String> {
        PagesHost::session_settings(self)
    }
    fn put_session_settings(&self, body: &serde_json::Value) -> Result<SessionSettings, String> {
        PagesHost::put_session_settings(self, body)
    }
}

/// The value of "Open sessions in" that opens the app that started the session.
pub const AUTO: &str = "auto";
const AUTO_LABEL: &str = "Auto (the app that started the session)";

#[derive(Debug, Clone, PartialEq, Deserialize, Default)]
pub struct OpenChoice {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub name: String,
}

/// One coding agent of the "Watch sessions" group.
#[derive(Debug, Clone, PartialEq, Deserialize, Default)]
pub struct AgentRow {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub name: String,
    /// Found on the server's computer. A watched agent that is gone keeps its switch.
    #[serde(default)]
    pub present: bool,
    #[serde(default)]
    pub watched: bool,
    #[serde(default)]
    pub note: Option<String>,
    #[serde(default)]
    pub config_file: String,
}

impl AgentRow {
    /// The tooltip of the switch.
    pub fn help(&self) -> String {
        match &self.note {
            Some(note) => note.clone(),
            None => format!("Adds ironpet's hooks to {}", self.config_file),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct SessionSettings {
    #[serde(default = "auto")]
    pub open_in: String,
    #[serde(default)]
    pub can_open: bool,
    #[serde(default)]
    pub open_choices: Vec<OpenChoice>,
    #[serde(default = "yes")]
    pub track_agents: bool,
    #[serde(default)]
    pub can_watch: bool,
    #[serde(default)]
    pub agents: Vec<AgentRow>,
}

fn auto() -> String {
    AUTO.into()
}

fn yes() -> bool {
    true
}

impl Default for SessionSettings {
    fn default() -> Self {
        serde_json::from_value(json!({})).expect("every field has a default")
    }
}

/// "this computer", or the server's name.
pub fn place(server: &str, same_computer: bool) -> String {
    if same_computer || server.trim().is_empty() {
        "this computer".into()
    } else {
        server.into()
    }
}

fn capitalised(text: &str) -> String {
    let mut chars = text.chars();
    chars.next().map(|first| first.to_uppercase().chain(chars).collect()).unwrap_or_default()
}

/// The note under "Open sessions in".
pub fn open_note(server: &str, same_computer: bool) -> String {
    let place = place(server, same_computer);
    let mut text = format!(
        "Where the Open button on a session takes you. Lists the apps installed on {place}. Add more apps under \"editors\" in config.json."
    );
    if !same_computer {
        text.push_str(&format!(" Open works only in the ironpet app on {place}."));
    }
    text
}

/// The note under "Watch sessions".
pub fn footer(server: &str, same_computer: bool, pet_name: &str) -> String {
    let place = place(server, same_computer);
    format!(
        "Tracking off removes ironpet's hooks from every agent and hides the Agents section on every connected device; your choices below return when you turn it on. Lists the agents found on {place}. Watching adds ironpet's hooks to the agent's own config so {pet_name} sees sessions you start yourself. Turning one off removes only ironpet's hooks; an existing file is backed up as *.ironpet-backup the first time. Codex asks you to trust new hooks in its /hooks screen."
    )
}

pub fn too_old_text(place: &str) -> String {
    format!("The server on {place} is too old to set where sessions open and which agents are watched. Update ironpet there.")
}

pub fn cannot_open_text(place: &str) -> String {
    format!("{} cannot open session windows, so Open is not available there.", capitalised(place))
}

pub fn cannot_watch_text(place: &str) -> String {
    format!("Watching coding agents is not available on {place} yet.")
}

/// The one line the Agents view shows when the server refuses to open a session's window: 403 when the app is not on the server's
/// computer, 503 when the server cannot open windows. Other answers are no notice.
pub fn focus_notice(status: u16, place: &str) -> Option<String> {
    match status {
        403 => Some(format!("Open works only in the ironpet app on {place}, where the session runs.")),
        503 => Some(format!("{} cannot open session windows.", capitalised(place))),
        _ => None,
    }
}

/// What the Agents view does with a failed Open: show a line above the list, or replace the list with the error.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FocusOutcome {
    Notice(String),
    Error(String),
}

pub fn focus_outcome(error: &crate::client::ClientError, place: &str) -> FocusOutcome {
    if let crate::client::ClientError::Api { status, .. } = error {
        if let Some(text) = focus_notice(*status, place) {
            return FocusOutcome::Notice(text);
        }
    }
    FocusOutcome::Error(error.to_string())
}

#[derive(Debug, Clone, Default)]
pub struct SessionsModel {
    /// `None` is not read yet, `Ok(None)` a server that does not know the route, `Err` the text of a refusal.
    pub state: Option<Result<Option<SessionSettings>, String>>,
    /// A write is on its way, so the controls wait for its answer.
    pub busy: bool,
    /// The refusal of the last write. The settings shown stay as they were.
    pub error: Option<String>,
}

impl SessionsModel {
    pub fn load(&mut self, host: &(impl SessionsHost + ?Sized)) {
        self.state = Some(host.session_settings());
        self.error = None;
    }

    /// What the server answered, when it supports the settings.
    pub fn settings(&self) -> Option<&SessionSettings> {
        match self.state.as_ref()? {
            Ok(Some(settings)) => Some(settings),
            _ => None,
        }
    }

    /// Whether the server answered that it does not know the route.
    pub fn too_old(&self) -> bool {
        matches!(self.state, Some(Ok(None)))
    }

    /// Whether the Agents item is on offer. A server that does not say keeps it.
    pub fn tracking(&self) -> bool {
        self.settings().map(|s| s.track_agents).unwrap_or(true)
    }

    /// `("auto", label)` first, then the apps of the server's computer.
    pub fn open_options(&self) -> Vec<(String, String)> {
        let mut options = vec![(AUTO.to_string(), AUTO_LABEL.to_string())];
        if let Some(settings) = self.settings() {
            options.extend(settings.open_choices.iter().map(|c| (c.id.clone(), c.name.clone())));
        }
        options
    }

    /// The name of the chosen app, also when it is not installed any more.
    pub fn chosen_label(&self) -> String {
        let Some(settings) = self.settings() else { return AUTO_LABEL.into() };
        if settings.open_in == AUTO {
            return AUTO_LABEL.into();
        }
        settings
            .open_choices
            .iter()
            .find(|c| c.id == settings.open_in)
            .map(|c| c.name.clone())
            .unwrap_or_else(|| settings.open_in.clone())
    }

    pub fn set_open_in(&mut self, host: &(impl SessionsHost + ?Sized), id: &str) {
        self.write(host, json!({ "open_in": id }));
    }

    pub fn set_tracking(&mut self, host: &(impl SessionsHost + ?Sized), on: bool) {
        self.write(host, json!({ "track_agents": on }));
    }

    pub fn set_watch(&mut self, host: &(impl SessionsHost + ?Sized), agent: &str, on: bool) {
        self.write(host, json!({ "watch": { "id": agent, "on": on } }));
    }

    fn write(&mut self, host: &(impl SessionsHost + ?Sized), body: serde_json::Value) {
        match host.put_session_settings(&body) {
            Ok(settings) => {
                self.state = Some(Ok(Some(settings)));
                self.error = None;
            }
            Err(message) => self.error = Some(message),
        }
        self.busy = false;
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;

    use super::*;

    struct Host {
        answer: RefCell<Result<Option<SessionSettings>, String>>,
        puts: RefCell<Vec<serde_json::Value>>,
    }

    impl Host {
        fn new(answer: Result<Option<SessionSettings>, String>) -> Self {
            Self { answer: RefCell::new(answer), puts: RefCell::new(Vec::new()) }
        }
    }

    impl SessionsHost for Host {
        fn session_settings(&self) -> Result<Option<SessionSettings>, String> {
            self.answer.borrow().clone()
        }
        fn put_session_settings(&self, body: &serde_json::Value) -> Result<SessionSettings, String> {
            self.puts.borrow_mut().push(body.clone());
            match self.answer.borrow().clone() {
                Ok(Some(mut s)) => {
                    if let Some(id) = body.get("open_in").and_then(|v| v.as_str()) {
                        s.open_in = id.into();
                    }
                    if let Some(on) = body.get("track_agents").and_then(|v| v.as_bool()) {
                        s.track_agents = on;
                    }
                    Ok(s)
                }
                other => other.map(|_| SessionSettings::default()),
            }
        }
    }

    fn settings() -> SessionSettings {
        SessionSettings {
            open_in: "dev.zed.Zed".into(),
            can_open: true,
            open_choices: vec![OpenChoice { id: "dev.zed.Zed".into(), name: "Zed".into() }],
            can_watch: true,
            agents: vec![AgentRow {
                id: "codex".into(),
                name: "Codex".into(),
                present: false,
                watched: true,
                note: None,
                config_file: "~/.codex/hooks.json".into(),
            }],
            ..SessionSettings::default()
        }
    }

    #[test]
    fn the_options_start_with_auto_and_the_chosen_app_keeps_its_name_when_it_is_gone() {
        let mut model = SessionsModel::default();
        model.load(&Host::new(Ok(Some(settings()))));
        assert_eq!(model.open_options()[0], ("auto".to_string(), AUTO_LABEL.to_string()));
        assert_eq!(model.open_options()[1], ("dev.zed.Zed".to_string(), "Zed".to_string()));
        assert_eq!(model.chosen_label(), "Zed");
    }

    #[test]
    fn choosing_an_app_sends_its_id_and_a_refusal_keeps_the_settings() {
        let host = Host::new(Ok(Some(settings())));
        let mut model = SessionsModel::default();
        model.load(&host);
        model.set_open_in(&host, "auto");
        assert_eq!(host.puts.borrow()[0], json!({ "open_in": "auto" }));
        assert_eq!(model.settings().unwrap().open_in, "auto");
        *host.answer.borrow_mut() = Err("no".into());
        model.set_open_in(&host, "dev.zed.Zed");
        assert_eq!(model.error.as_deref(), Some("no"));
        assert_eq!(model.settings().unwrap().open_in, "auto", "the settings shown stay as they were");
    }

    #[test]
    fn tracking_and_one_watch_send_their_own_bodies() {
        let host = Host::new(Ok(Some(settings())));
        let mut model = SessionsModel::default();
        model.load(&host);
        model.set_tracking(&host, false);
        assert!(!model.tracking());
        model.set_watch(&host, "codex", false);
        assert_eq!(host.puts.borrow()[0], json!({ "track_agents": false }));
        assert_eq!(host.puts.borrow()[1], json!({ "watch": { "id": "codex", "on": false } }));
    }

    #[test]
    fn an_older_server_has_no_settings_and_a_too_old_line() {
        let mut model = SessionsModel::default();
        model.load(&Host::new(Ok(None)));
        assert!(model.too_old());
        assert!(model.settings().is_none());
        assert!(model.tracking(), "a server that does not say keeps the Agents item");
        assert_eq!(
            too_old_text("Office Mac"),
            "The server on Office Mac is too old to set where sessions open and which agents are watched. Update ironpet there."
        );
    }

    #[test]
    fn the_texts_name_the_servers_computer() {
        let other = open_note("Office Mac", false);
        assert!(other.contains("installed on Office Mac."));
        assert!(other.ends_with("Open works only in the ironpet app on Office Mac."));
        let own = open_note("Office Mac", true);
        assert!(own.contains("installed on this computer."));
        assert!(!own.contains("Open works only"));
        assert!(footer("Office Mac", false, "Ghost").contains("agents found on Office Mac. Watching adds ironpet's hooks to the agent's own config so Ghost sees"));
        assert!(footer("Office Mac", true, "Ghost").contains("found on this computer."));
        assert_eq!(cannot_open_text(&place("Office Mac", true)), "This computer cannot open session windows, so Open is not available there.");
        assert_eq!(cannot_watch_text("Office Mac"), "Watching coding agents is not available on Office Mac yet.");
    }

    #[test]
    fn a_refused_open_gives_a_one_line_notice() {
        assert_eq!(focus_notice(403, "Office Mac").unwrap(), "Open works only in the ironpet app on Office Mac, where the session runs.");
        assert_eq!(focus_notice(503, "Office Mac").unwrap(), "Office Mac cannot open session windows.");
        assert!(focus_notice(500, "Office Mac").is_none());
    }

    #[test]
    fn a_403_or_503_is_a_notice_and_other_failures_stay_errors() {
        use crate::client::ClientError;
        let api = |status| ClientError::Api { status, code: "x".into(), message: "m".into(), retry_after: None };
        assert_eq!(focus_outcome(&api(403), "Office Mac"), FocusOutcome::Notice(focus_notice(403, "Office Mac").unwrap()));
        assert_eq!(focus_outcome(&api(503), "Office Mac"), FocusOutcome::Notice("Office Mac cannot open session windows.".into()));
        assert!(matches!(focus_outcome(&api(500), "Office Mac"), FocusOutcome::Error(_)));
        assert!(matches!(focus_outcome(&ClientError::Transport("down".into()), "x"), FocusOutcome::Error(_)));
    }

    #[test]
    fn the_switch_help_is_the_note_or_the_config_file() {
        let mut row = settings().agents.remove(0);
        assert_eq!(row.help(), "Adds ironpet's hooks to ~/.codex/hooks.json");
        row.note = Some("Restart it.".into());
        assert_eq!(row.help(), "Restart it.");
    }
}
