//! Settings, Desktop agent: the rows of the Mac's page for the agent that works on the screen, with the Mac's labels, footers and order,
//! and the Helper log. Every value comes from `GET /v1/settings` through `SettingsForm`, and every change is one `PATCH`, so the next task
//! uses it. The page is the Mac's own: on Windows and Linux there is no such tab. No GUI code.

use serde::Deserialize;
use serde_json::{json, Value};

use crate::client::{Client, ClientError};
use crate::pages::PagesHost;
use crate::permissions::{Status, StatusSource};
use crate::settings_form::SettingsForm;
use crate::setup::{Platform, SettingsTab};

pub const TITLE: &str = "Desktop agent";

pub const DESKTOP_OFF: &str = "Desktop control is off, so the agent cannot act.";
pub const TURN_ON_DESKTOP: &str = "Turn on Desktop control";
pub const VOICE_OFF: &str = "Voice notes are off, so the agent cannot hear you.";
pub const TURN_ON_VOICE: &str = "Turn on Voice notes";

pub const ELEMENT_LIST_HELP: &str = "Each step sends the model a list of the front window's buttons, fields and texts with the picture. Turn it off to compare how the helper does with the picture alone.";
pub const STATUS_LABEL_HELP: &str = "A few words under the flame say what the helper is doing, including the button it is about to click. Turn it off to hide them. Notices and cards show either way.";
pub const TASK_TIME_HELP: &str =
    "Show how long the running task has taken on the task card by the flame.";
pub const FRAMES_HELP: &str = "Saves each picture the helper sends to its model, with its facts, for troubleshooting. The pictures show your screen as the model saw it, with private windows and password fields already hidden. Turn it off when you are done.";
pub const FLAME_RESET_HELP: &str =
    "You moved the flame to its own resting spot. Reset puts it back beside the pet.";
pub const EFFORT_HELP: &str = "The helper can raise its effort for planning, such as a game or a target, up to the highest level, and lower it for plain clicking.";
pub const LIMIT_HELP: &str = "A task stops when its estimated cost reaches this amount. You get a notice at every dollar before that. The cost is an estimate from the price list.";
pub const LOG_HELP: &str = "Every request the helper heard or got from the chat, the steps it took and how each ended, including a request it handed over.";
pub const LOG_ROW: &str = "What the helper did in the last hour";
pub const LOG_BUTTON: &str = "Helper log\u{2026}";
/// The Screen page's link to this page, with the Mac's footer without the sentence about speech to text, which is not on this page yet.
pub const LINK_LABEL: &str = "Open Desktop agent settings";
pub const LINK_FOOTER: &str =
    "The shortcut, the model and the other agent settings are on the Desktop agent page.";
pub const SUGGESTED_FOLDER: &str = "~/.ironpet/helper-frames";

/// The text under the section. The Mac's, without the sentences about the phrase "Hey <companion>" and the open microphone, which this
/// app does not have yet.
pub const FOOTER: &str = "Press the shortcut and say what to do on screen. The agent does it in the front window. The model is an Anthropic or OpenAI key from the API key list (with none selected it uses the built-in agent's key), or the ChatGPT plan through the Codex CLI. Leave the model name blank for the default. It asks in a pill before anything that sends, deletes, pays or types a password: say yes or click Yes, and anything else cancels. It never speaks; answers and questions show beside the pet. The companion beside the pet is a flame, star or heart, and flies to where the agent clicks and types. Drag the flame, when no task runs, to give it its own resting spot. Moving the mouse or pressing a key pauses it, the shortcut resumes it, and the shortcut, Esc or the x on the helper stops it. It can press the Mac's own keys too: volume, brightness, media, Spotlight and Mission Control.";

pub const LOG_EMPTY: &str = "The helper has not run a request in the last hour.";
pub const LOG_FOOTER: &str = "The last hour, up to 20 requests and the sentences the voice gate dropped. ironpet keeps them in memory only, so they are gone when it quits.";
pub const MAC_APP_LINE: &str = "The IronPet Mac app runs the desktop agent on this Mac. Change it in the Mac app's Settings, Desktop agent.";

pub const MICROPHONE_MAC_URL: &str =
    "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone";

pub const PROVIDERS: [(&str, &str); 3] = [
    ("anthropic", "Anthropic API key"),
    ("openai", "OpenAI API key"),
    ("chatgpt", "ChatGPT plan"),
];
pub const COMPANIONS: [(&str, &str); 3] =
    [("flame", "Flame"), ("star", "Star"), ("heart", "Heart")];
pub const LEVELS: [(&str, &str); 3] = [("low", "Low"), ("medium", "Medium"), ("high", "High")];

pub const MAX_DOLLARS: f64 = 1000.0;
pub const DEFAULT_DOLLARS: f64 = 10.0;
pub const DEFAULT_PAUSE: f64 = 1.1;
pub const PAUSE_MIN: f64 = 0.3;
pub const PAUSE_MAX: f64 = 5.0;

/// The line of a server that is on another computer. The agent runs only beside the app that records, so there are no controls.
pub fn other_computer_line(place: &str) -> String {
    format!("The desktop agent works only when the IronPet server runs on this Mac. The server is on {place}.")
}

/// The line of a server that does not publish the desktop agent's settings.
pub fn too_old_line(place: &str) -> String {
    format!("The server on {place} is too old to change the desktop agent from here. Update it, then open this page again.")
}

/// Why the Helper log has no rows, in its own group.
pub fn log_reason(error: &LogError, place: &str) -> String {
    match error {
        LogError::Status(404) => format!("The server on {place} is too old to show the helper log. Update it, then open this page again."),
        LogError::Status(503) => "The helper log is not available on this server.".into(),
        LogError::Status(_) => "The helper log is not available on this server.".into(),
        LogError::Failed(text) => text.clone(),
    }
}

/// The effort a request starts at, and the highest the helper may set for itself. The start never goes above the highest level.
fn level_rank(level: &str) -> i32 {
    LEVELS
        .iter()
        .position(|(id, _)| *id == level)
        .map_or(0, |n| n as i32)
}

/// A new start level, held to the highest level (`DesktopEffortPickers.choosingStart`).
pub fn choosing_start(level: &str, max: &str) -> (String, String) {
    let held = if level_rank(level) <= level_rank(max) {
        level
    } else {
        max
    };
    (held.to_string(), max.to_string())
}

/// A new highest level. A start above it comes down with it (`DesktopEffortPickers.choosingMax`).
pub fn choosing_max(level: &str, start: &str) -> (String, String) {
    let held = if level_rank(start) <= level_rank(level) {
        start
    } else {
        level
    };
    (held.to_string(), level.to_string())
}

/// What the dollar field means: "25", "25.50" and "$7" give that amount with two decimals. Empty text, words, zero, a negative number and
/// anything over the largest amount give `previous` back (`DesktopTaskLimit.accept`).
pub fn accept_dollars(text: &str, previous: f64) -> f64 {
    let mut trimmed = text.trim();
    if let Some(rest) = trimmed.strip_prefix('$') {
        trimmed = rest;
    }
    match trimmed.trim().parse::<f64>() {
        Ok(value) if value.is_finite() => {
            let rounded = (value * 100.0).round() / 100.0;
            if rounded > 0.0 && rounded <= MAX_DOLLARS {
                rounded
            } else {
                previous
            }
        }
        _ => previous,
    }
}

/// "10.00", as the field shows an amount.
pub fn dollars_text(amount: f64) -> String {
    format!("{amount:.2}")
}

/// A whole amount goes as a whole number (`2`, not `2.0`), as the Mac writes it into config.json.
fn dollars_value(amount: f64) -> Value {
    if amount.fract() == 0.0 {
        json!(amount as i64)
    } else {
        json!(amount)
    }
}

/// "1.1 s", the end of message pause.
pub fn pause_text(seconds: f64) -> String {
    format!("End of message pause: {seconds:.1} s")
}

/// The pause one step up or down, in tenths of a second and inside the range.
pub fn stepped_pause(seconds: f64, up: bool) -> f64 {
    let tenths = (seconds * 10.0).round() as i64 + if up { 1 } else { -1 };
    (tenths as f64 / 10.0).clamp(PAUSE_MIN, PAUSE_MAX)
}

// MARK: Links

/// The tab the Screen page's link opens. It is there on macOS only, and only while Desktop control is on.
pub fn screen_link(platform: Platform, desktop_control_on: bool) -> Option<SettingsTab> {
    (desktop_control_on && SettingsTab::for_platform(platform).contains(&SettingsTab::DesktopAgent))
        .then_some(SettingsTab::DesktopAgent)
}

// MARK: Notices

/// A permission the agent needs and the system has not given, with the button the Permissions page has for it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PermissionLine {
    /// "Accessibility: not allowed".
    pub text: String,
    pub button: &'static str,
    pub url: &'static str,
}

/// The lines for Accessibility, Microphone and Screen Recording that the system has not allowed, in the Mac's order. A state the system
/// does not tell shows nothing.
pub fn permission_lines(source: &dyn StatusSource) -> Vec<PermissionLine> {
    let wanted: [(&str, Status, &'static str); 3] = [
        (
            "Accessibility",
            source.accessibility(),
            crate::permissions::ACCESSIBILITY_URL,
        ),
        ("Microphone", source.microphone(), MICROPHONE_MAC_URL),
        (
            "Screen Recording",
            source.screen_recording(),
            crate::permissions::SCREEN_RECORDING_URL,
        ),
    ];
    wanted
        .into_iter()
        .filter(|(_, status, _)| *status == Status::NotAllowed)
        .map(|(label, status, url)| PermissionLine {
            text: format!("{label}: {}", status.text().to_lowercase()),
            button: "Open System Settings",
            url,
        })
        .collect()
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Notice {
    Permission(PermissionLine),
    DesktopControlOff,
    VoiceOff,
}

impl Notice {
    pub fn text(&self) -> &str {
        match self {
            Self::Permission(line) => &line.text,
            Self::DesktopControlOff => DESKTOP_OFF,
            Self::VoiceOff => VOICE_OFF,
        }
    }

    pub fn button(&self) -> &'static str {
        match self {
            Self::Permission(line) => line.button,
            Self::DesktopControlOff => TURN_ON_DESKTOP,
            Self::VoiceOff => TURN_ON_VOICE,
        }
    }
}

/// The notice lines the page starts with: the missing permissions while Desktop control is on, then what is off.
pub fn notices(form: &SettingsForm, permissions: &[PermissionLine]) -> Vec<Notice> {
    let control = form.bool("desktopControl.enabled");
    let mut list = Vec::new();
    if control {
        list.extend(permissions.iter().cloned().map(Notice::Permission));
    }
    if !control {
        list.push(Notice::DesktopControlOff);
    }
    if !form.bool("voice.enabled") {
        list.push(Notice::VoiceOff);
    }
    list
}

/// The button of "Desktop control is off": it turns the switch on. The caller then asks macOS for Accessibility, as the Screen page does.
pub fn turn_on_desktop_control(form: &mut SettingsForm, host: &dyn PagesHost) -> bool {
    form.set(host, "desktopControl.enabled", json!(true))
}

pub fn turn_on_voice(form: &mut SettingsForm, host: &dyn PagesHost) -> bool {
    form.set(host, "voice.enabled", json!(true))
}

// MARK: Rows

/// One row of the page, with the value the server has. The page draws them in this order.
#[derive(Debug, Clone, PartialEq)]
pub enum Row {
    /// The "Desktop agent shortcut" link.
    Shortcut,
    /// "Model": `anthropic`, `openai` or `chatgpt`.
    Provider {
        chosen: String,
    },
    /// The saved keys, as the picker of the `desktopAgent` feature. Not for the ChatGPT plan, which signs in through Codex.
    ApiKey,
    /// "Model name", with the provider's default as the placeholder.
    ModelName {
        text: String,
        placeholder: String,
    },
    Companion {
        chosen: String,
    },
    ElementList {
        on: bool,
    },
    StatusLabel {
        on: bool,
    },
    TaskTime {
        on: bool,
    },
    /// "Save the helper's pictures", with the folder field while it is on.
    FrameSaving {
        folder: String,
    },
    /// "Reset flame position", only while a resting spot is saved.
    FlameReset,
    EffortStart {
        chosen: String,
    },
    EffortMax {
        chosen: String,
    },
    /// "Money limit per task", with the amount in the field.
    TaskLimit {
        enabled: bool,
        dollars: String,
    },
    EndPause {
        seconds: f64,
    },
    /// "What the helper did in the last hour", with the summary under it and the button.
    HelperLog {
        summary: String,
    },
}

impl Row {
    pub fn label(&self) -> &'static str {
        match self {
            Self::Shortcut => crate::shortcuts::Shortcut::DesktopAgent.title(),
            Self::Provider { .. } => "Model",
            Self::ApiKey => "API key",
            Self::ModelName { .. } => "Model name",
            Self::Companion { .. } => "Companion",
            Self::ElementList { .. } => "Element list with the screen",
            Self::StatusLabel { .. } => "Show status under the flame",
            Self::TaskTime { .. } => "Show task time",
            Self::FrameSaving { .. } => "Save the helper's pictures",
            Self::FlameReset => "Reset flame position",
            Self::EffortStart { .. } => "Effort at start",
            Self::EffortMax { .. } => "Highest effort",
            Self::TaskLimit { .. } => "Money limit per task",
            Self::EndPause { .. } => "End of message pause",
            Self::HelperLog { .. } => LOG_ROW,
        }
    }

    /// The muted text under the row.
    pub fn help(&self) -> Option<&'static str> {
        match self {
            Self::ElementList { .. } => Some(ELEMENT_LIST_HELP),
            Self::StatusLabel { .. } => Some(STATUS_LABEL_HELP),
            Self::TaskTime { .. } => Some(TASK_TIME_HELP),
            Self::FrameSaving { .. } => Some(FRAMES_HELP),
            Self::FlameReset => Some(FLAME_RESET_HELP),
            Self::EffortMax { .. } => Some(EFFORT_HELP),
            Self::TaskLimit { .. } => Some(LIMIT_HELP),
            Self::HelperLog { .. } => Some(LOG_HELP),
            _ => None,
        }
    }
}

fn text_of(form: &SettingsForm, key: &str, default: &str) -> String {
    form.text(key).unwrap_or(default).to_string()
}

fn has_flame_home(form: &SettingsForm) -> bool {
    form.text("desktopControl.flameHome.displayId").is_some()
}

/// The model's name for the Mac's default model: the server publishes it, so it follows the server's version.
fn placeholder(form: &SettingsForm) -> String {
    text_of(form, "desktopControl.defaultModel", "")
}

/// The effort the page shows at start: never above the highest level.
pub fn shown_start(form: &SettingsForm) -> String {
    let start = text_of(form, "desktopControl.agentEffort", "low");
    let max = text_of(form, "desktopControl.agentEffortMax", "high");
    choosing_start(&start, &max).0
}

/// The rows in the Mac's order. `summary` is the Helper log's line.
pub fn rows(form: &SettingsForm, summary: &str) -> Vec<Row> {
    let provider = text_of(form, "desktopControl.agentProvider", "anthropic");
    let folder = text_of(form, "desktopControl.saveFramesFolder", "");
    let mut list = vec![
        Row::Shortcut,
        Row::Provider {
            chosen: provider.clone(),
        },
    ];
    if provider != "chatgpt" {
        list.push(Row::ApiKey);
    }
    list.push(Row::ModelName {
        text: text_of(form, "desktopControl.agentModel", ""),
        placeholder: placeholder(form),
    });
    list.push(Row::Companion {
        chosen: text_of(form, "desktopControl.companion", "flame"),
    });
    list.push(Row::ElementList {
        on: form.bool_or("desktopControl.elementList", true),
    });
    list.push(Row::StatusLabel {
        on: form.bool_or("desktopControl.showStatusLabel", true),
    });
    list.push(Row::TaskTime {
        on: form.bool("desktopControl.showTaskTime"),
    });
    list.push(Row::FrameSaving { folder });
    if has_flame_home(form) {
        list.push(Row::FlameReset);
    }
    list.push(Row::EffortStart {
        chosen: shown_start(form),
    });
    list.push(Row::EffortMax {
        chosen: text_of(form, "desktopControl.agentEffortMax", "high"),
    });
    list.push(Row::TaskLimit {
        enabled: form.bool_or("desktopControl.taskLimit.enabled", true),
        dollars: dollars_text(
            form.float("desktopControl.taskLimit.dollars")
                .unwrap_or(DEFAULT_DOLLARS),
        ),
    });
    list.push(Row::EndPause {
        seconds: form
            .float("desktopControl.agentEndPauseSeconds")
            .unwrap_or(DEFAULT_PAUSE),
    });
    list.push(Row::HelperLog {
        summary: summary.to_string(),
    });
    list
}

/// Whether the server publishes the desktop agent's settings. An older one has no `agentProvider`.
pub fn server_has_settings(form: &SettingsForm) -> bool {
    form.text("desktopControl.agentProvider").is_some()
}

// MARK: Changes

/// Picks the model's provider. The model name goes blank in the same patch, as on the Mac, because a name belongs to one provider.
pub fn choose_provider(form: &mut SettingsForm, host: &dyn PagesHost, provider: &str) -> bool {
    form.set_many(
        host,
        vec![
            ("desktopControl.agentProvider", json!(provider)),
            ("desktopControl.agentModel", json!("")),
        ],
    )
}

/// Saves the model name on Return or when the field loses focus. Sends nothing when it is the saved name.
pub fn set_model_name(form: &mut SettingsForm, host: &dyn PagesHost, text: &str) -> bool {
    let text = text.trim();
    if form.text("desktopControl.agentModel").unwrap_or("") == text {
        return false;
    }
    form.set(host, "desktopControl.agentModel", json!(text))
}

pub fn choose_companion(form: &mut SettingsForm, host: &dyn PagesHost, companion: &str) -> bool {
    form.set(host, "desktopControl.companion", json!(companion))
}

pub fn choose_start_effort(form: &mut SettingsForm, host: &dyn PagesHost, level: &str) -> bool {
    let max = text_of(form, "desktopControl.agentEffortMax", "high");
    let (start, max) = choosing_start(level, &max);
    set_effort(form, host, &start, &max)
}

pub fn choose_max_effort(form: &mut SettingsForm, host: &dyn PagesHost, level: &str) -> bool {
    let start = shown_start(form);
    let (start, max) = choosing_max(level, &start);
    set_effort(form, host, &start, &max)
}

/// One patch carries both levels, so the host never holds a start above the highest level.
fn set_effort(form: &mut SettingsForm, host: &dyn PagesHost, start: &str, max: &str) -> bool {
    form.set_many(
        host,
        vec![
            ("desktopControl.agentEffort", json!(start)),
            ("desktopControl.agentEffortMax", json!(max)),
        ],
    )
}

/// Turns "Save the helper's pictures" on or off. On with an empty field fills in the suggested folder. Off clears the folder, and the
/// saved files stay. `typed` is what the field holds.
pub fn set_frame_saving(
    form: &mut SettingsForm,
    host: &dyn PagesHost,
    on: bool,
    typed: &str,
) -> bool {
    let typed = typed.trim();
    let next = if !on {
        String::new()
    } else if typed.is_empty() {
        SUGGESTED_FOLDER.to_string()
    } else {
        typed.to_string()
    };
    form.set(host, "desktopControl.saveFramesFolder", json!(next))
}

/// Saves the folder field on Return or when it loses focus. A blank field changes nothing.
pub fn set_frames_folder(form: &mut SettingsForm, host: &dyn PagesHost, text: &str) -> bool {
    let text = text.trim();
    if text.is_empty() || form.text("desktopControl.saveFramesFolder").unwrap_or("") == text {
        return false;
    }
    form.set(host, "desktopControl.saveFramesFolder", json!(text))
}

pub fn toggle_money_limit(form: &mut SettingsForm, host: &dyn PagesHost) -> bool {
    form.toggle(host, "desktopControl.taskLimit.enabled")
}

/// Saves the dollar field on Return. Text that is not an amount puts the last amount back. Returns the text the field then holds.
pub fn commit_dollars(form: &mut SettingsForm, host: &dyn PagesHost, text: &str) -> String {
    let previous = form
        .float("desktopControl.taskLimit.dollars")
        .unwrap_or(DEFAULT_DOLLARS);
    let next = accept_dollars(text, previous);
    if (next - previous).abs() > f64::EPSILON {
        form.set(
            host,
            "desktopControl.taskLimit.dollars",
            dollars_value(next),
        );
    }
    dollars_text(next)
}

pub fn step_pause(form: &mut SettingsForm, host: &dyn PagesHost, up: bool) -> bool {
    let current = form
        .float("desktopControl.agentEndPauseSeconds")
        .unwrap_or(DEFAULT_PAUSE);
    let next = stepped_pause(current, up);
    if (next - current).abs() < 1e-9 {
        return false;
    }
    form.set(host, "desktopControl.agentEndPauseSeconds", json!(next))
}

// MARK: Helper log

/// One request of the Helper log, as `GET /v1/desktop-agent/log` answers it.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct LogRow {
    pub id: String,
    /// "Spoken" or "Sent by the main agent".
    #[serde(default)]
    pub source: String,
    /// The clock time the request began.
    #[serde(default)]
    pub time: String,
    /// "just now" or "12 min ago".
    #[serde(default)]
    pub ago: String,
    pub words: String,
    #[serde(default)]
    pub actions: Vec<String>,
    #[serde(default)]
    pub steps: Vec<String>,
    #[serde(default)]
    pub cost: Option<String>,
    pub ending: String,
    #[serde(default)]
    pub answer: Option<String>,
}

impl LogRow {
    /// A request, not a sentence the voice gate dropped.
    pub fn is_request(&self) -> bool {
        !self.ending.starts_with("Dropped")
    }
}

#[derive(Debug, Clone, Default, Deserialize)]
struct LogAnswer {
    #[serde(default)]
    rows: Vec<LogRow>,
}

/// Why the log has no rows.
#[derive(Debug, Clone, PartialEq)]
pub enum LogError {
    /// The server answered 404 (an older server) or 503 (no helper there).
    Status(u16),
    Failed(String),
}

/// The routes the page needs besides the settings. `Client` is the real one.
pub trait AgentHost {
    /// `GET /v1/desktop-agent`. Ok when the server runs the agent, or the status that says it does not (503: the Mac app runs it).
    fn probe(&self) -> Result<(), ProbeError>;
    fn log(&self) -> Result<Vec<LogRow>, LogError>;
}

#[derive(Debug, Clone, PartialEq)]
pub enum ProbeError {
    Status(u16),
    Failed(String),
}

impl AgentHost for Client {
    fn probe(&self) -> Result<(), ProbeError> {
        self.desktop_agent().map(|_| ()).map_err(|e| match e {
            ClientError::Api { status, .. } if status == 503 || status == 404 => {
                ProbeError::Status(status)
            }
            other => ProbeError::Failed(crate::client::host_message(&other)),
        })
    }

    fn log(&self) -> Result<Vec<LogRow>, LogError> {
        self.desktop_agent_log().map_err(|e| match e {
            ClientError::Api { status, .. } if status == 404 || status == 503 => {
                LogError::Status(status)
            }
            other => LogError::Failed(crate::client::host_message(&other)),
        })
    }
}

impl Client {
    /// `GET /v1/desktop-agent/log`: the requests of the last hour, newest first, whether or not they ended. The desktop app on the
    /// server's own computer only.
    pub fn desktop_agent_log(&self) -> Result<Vec<LogRow>, ClientError> {
        self.get::<LogAnswer>("/v1/desktop-agent/log")
            .map(|answer| answer.rows)
    }
}

/// The line under "What the helper did in the last hour": "Nothing in the last hour." or "2 requests in the last hour. The last one:
/// Stopped, just now."
pub fn summary(rows: &[LogRow]) -> String {
    let requests: Vec<&LogRow> = rows.iter().filter(|r| r.is_request()).collect();
    let Some(last) = requests.first() else {
        return "Nothing in the last hour.".into();
    };
    let count = if requests.len() == 1 {
        "1 request".to_string()
    } else {
        format!("{} requests", requests.len())
    };
    format!(
        "{count} in the last hour. The last one: {}, {}.",
        last.ending, last.ago
    )
}

// MARK: The page

/// What the page shows instead of its rows.
#[derive(Debug, Clone, PartialEq)]
pub enum Place {
    Loading,
    /// The server is on another computer: one line, no controls.
    OtherComputer,
    /// The server does not publish the settings.
    TooOld,
    /// The Swift Mac app serves the desktop app and runs the agent itself.
    MacApp,
    /// The settings could not be read.
    Failed(String),
    Ready,
}

#[derive(Debug, Clone, PartialEq)]
pub enum LogState {
    Loading,
    Rows(Vec<LogRow>),
    Unavailable(String),
}

/// The state of the page: where the server is, what the log holds and whether the log view is open.
#[derive(Debug, Clone)]
pub struct DesktopAgentModel {
    place_name: String,
    place: Place,
    log: LogState,
    log_open: bool,
}

impl Default for DesktopAgentModel {
    fn default() -> Self {
        Self {
            place_name: String::new(),
            place: Place::Loading,
            log: LogState::Loading,
            log_open: false,
        }
    }
}

impl DesktopAgentModel {
    /// A model of a page that is ready, for previews and tests.
    pub fn ready(rows: Vec<LogRow>) -> Self {
        Self {
            place_name: "this computer".into(),
            place: Place::Ready,
            log: LogState::Rows(rows),
            log_open: false,
        }
    }

    pub fn with_place(place: Place, place_name: &str) -> Self {
        Self {
            place_name: place_name.into(),
            place,
            log: LogState::Loading,
            log_open: false,
        }
    }

    pub fn with_log(mut self, log: LogState) -> Self {
        self.log = log;
        self
    }

    pub fn with_log_open(mut self, open: bool) -> Self {
        self.log_open = open;
        self
    }

    /// Reads the page. `place` is the server's name as the page words it ("this computer" or its name) and `same_computer` whether the
    /// server is on this computer. A server on another computer is decided before any desktop-agent route is called, because those
    /// routes answer 403 to it.
    pub fn load(
        &mut self,
        form: &mut SettingsForm,
        host: &dyn PagesHost,
        agent: &dyn AgentHost,
        place: &str,
        same_computer: bool,
    ) {
        self.place_name = place.to_string();
        if !same_computer {
            self.place = Place::OtherComputer;
            return;
        }
        form.load(host);
        if !form.loaded() {
            self.place = Place::Failed(
                form.error()
                    .unwrap_or("The settings could not be read.")
                    .to_string(),
            );
            return;
        }
        if !server_has_settings(form) {
            self.place = Place::TooOld;
            return;
        }
        match agent.probe() {
            Err(ProbeError::Status(503)) => {
                self.place = Place::MacApp;
                return;
            }
            Err(ProbeError::Status(404)) => {
                self.place = Place::TooOld;
                return;
            }
            Err(ProbeError::Failed(text)) => {
                self.place = Place::Failed(text);
                return;
            }
            _ => {}
        }
        self.place = Place::Ready;
        self.reload_log(agent);
    }

    /// Reads the log again. The open log view calls it once a second.
    pub fn reload_log(&mut self, agent: &dyn AgentHost) {
        self.log = match agent.log() {
            Ok(rows) => LogState::Rows(rows),
            Err(error) => LogState::Unavailable(log_reason(&error, &self.place_name)),
        };
    }

    pub fn place(&self) -> &Place {
        &self.place
    }

    /// The one line that replaces the page, or none while it shows its rows.
    pub fn line(&self) -> Option<String> {
        match &self.place {
            Place::OtherComputer => Some(other_computer_line(&self.place_name)),
            Place::TooOld => Some(too_old_line(&self.place_name)),
            Place::MacApp => Some(MAC_APP_LINE.into()),
            Place::Failed(text) => Some(text.clone()),
            Place::Loading | Place::Ready => None,
        }
    }

    pub fn log(&self) -> &LogState {
        &self.log
    }

    pub fn log_rows(&self) -> &[LogRow] {
        match &self.log {
            LogState::Rows(rows) => rows,
            _ => &[],
        }
    }

    /// The line under the Helper log row. A log that cannot be read says why.
    pub fn log_summary(&self) -> String {
        match &self.log {
            LogState::Rows(rows) => summary(rows),
            LogState::Unavailable(reason) => reason.clone(),
            LogState::Loading => String::new(),
        }
    }

    pub fn log_open(&self) -> bool {
        self.log_open
    }

    pub fn open_log(&mut self) {
        self.log_open = true;
    }

    pub fn close_log(&mut self) {
        self.log_open = false;
    }

    /// Whether the log view should reload now: only while it shows.
    pub fn wants_reload(&self) -> bool {
        self.log_open && self.place == Place::Ready
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;

    use super::*;
    use crate::pages::fake::FakePages;

    fn form(values: Value) -> SettingsForm {
        SettingsForm::with_values(values)
    }

    fn defaults() -> Value {
        json!({
            "voice": {"enabled": true},
            "desktopControl": {
                "enabled": true, "agentProvider": "anthropic", "agentModel": "", "defaultModel": "claude-sonnet-5-5", "companion": "flame",
                "elementList": true, "showStatusLabel": true, "showTaskTime": false, "agentEffort": "low", "agentEffortMax": "high",
                "taskLimit": {"enabled": true, "dollars": 10.0}, "agentEndPauseSeconds": 1.1, "saveFramesFolder": "", "flameHome": null
            }
        })
    }

    fn non_default() -> Value {
        json!({
            "voice": {"enabled": true},
            "desktopControl": {
                "enabled": true, "agentProvider": "openai", "agentModel": "made-up-model", "defaultModel": "gpt-6.1-terra", "companion": "star",
                "elementList": false, "showStatusLabel": false, "showTaskTime": true, "agentEffort": "medium", "agentEffortMax": "medium",
                "taskLimit": {"enabled": false, "dollars": 2.5}, "agentEndPauseSeconds": 2.0, "saveFramesFolder": "~/pics",
                "flameHome": {"displayId": "D1", "x": 0.5, "y": 0.5}
            }
        })
    }

    fn labels(rows: &[Row]) -> Vec<&'static str> {
        rows.iter().map(Row::label).collect()
    }

    #[test]
    fn the_defaults_are_the_macs_in_the_macs_order() {
        let rows = rows(&form(defaults()), "Nothing in the last hour.");
        assert_eq!(
            labels(&rows),
            [
                "Desktop agent",
                "Model",
                "API key",
                "Model name",
                "Companion",
                "Element list with the screen",
                "Show status under the flame",
                "Show task time",
                "Save the helper's pictures",
                "Effort at start",
                "Highest effort",
                "Money limit per task",
                "End of message pause",
                LOG_ROW
            ]
        );
        assert_eq!(
            rows[1],
            Row::Provider {
                chosen: "anthropic".into()
            }
        );
        assert_eq!(
            rows[3],
            Row::ModelName {
                text: String::new(),
                placeholder: "claude-sonnet-5-5".into()
            }
        );
        assert_eq!(
            rows[4],
            Row::Companion {
                chosen: "flame".into()
            }
        );
        assert_eq!(rows[5], Row::ElementList { on: true });
        assert_eq!(rows[6], Row::StatusLabel { on: true });
        assert_eq!(rows[7], Row::TaskTime { on: false });
        assert_eq!(
            rows[8],
            Row::FrameSaving {
                folder: String::new()
            }
        );
        assert_eq!(
            rows[9],
            Row::EffortStart {
                chosen: "low".into()
            }
        );
        assert_eq!(
            rows[10],
            Row::EffortMax {
                chosen: "high".into()
            }
        );
        assert_eq!(
            rows[11],
            Row::TaskLimit {
                enabled: true,
                dollars: "10.00".into()
            }
        );
        assert_eq!(rows[12], Row::EndPause { seconds: 1.1 });
    }

    #[test]
    fn every_value_the_server_has_shows() {
        let rows = rows(
            &form(non_default()),
            "2 requests in the last hour. The last one: Stopped, just now.",
        );
        assert_eq!(
            labels(&rows),
            [
                "Desktop agent",
                "Model",
                "API key",
                "Model name",
                "Companion",
                "Element list with the screen",
                "Show status under the flame",
                "Show task time",
                "Save the helper's pictures",
                "Reset flame position",
                "Effort at start",
                "Highest effort",
                "Money limit per task",
                "End of message pause",
                LOG_ROW
            ]
        );
        assert_eq!(
            rows[1],
            Row::Provider {
                chosen: "openai".into()
            }
        );
        assert_eq!(
            rows[3],
            Row::ModelName {
                text: "made-up-model".into(),
                placeholder: "gpt-6.1-terra".into()
            }
        );
        assert_eq!(
            rows[4],
            Row::Companion {
                chosen: "star".into()
            }
        );
        assert_eq!(rows[5], Row::ElementList { on: false });
        assert_eq!(rows[6], Row::StatusLabel { on: false });
        assert_eq!(rows[7], Row::TaskTime { on: true });
        assert_eq!(
            rows[8],
            Row::FrameSaving {
                folder: "~/pics".into()
            }
        );
        assert_eq!(
            rows[10],
            Row::EffortStart {
                chosen: "medium".into()
            }
        );
        assert_eq!(
            rows[11],
            Row::EffortMax {
                chosen: "medium".into()
            }
        );
        assert_eq!(
            rows[12],
            Row::TaskLimit {
                enabled: false,
                dollars: "2.50".into()
            }
        );
        assert_eq!(rows[13], Row::EndPause { seconds: 2.0 });
        assert!(
            matches!(&rows[14], Row::HelperLog { summary } if summary.starts_with("2 requests"))
        );
    }

    #[test]
    fn the_chatgpt_plan_has_no_api_key_row() {
        let mut values = defaults();
        values["desktopControl"]["agentProvider"] = json!("chatgpt");
        assert!(!rows(&form(values), "").contains(&Row::ApiKey));
    }

    #[test]
    fn a_start_above_the_highest_level_shows_at_the_highest_level() {
        let mut values = defaults();
        values["desktopControl"]["agentEffort"] = json!("high");
        values["desktopControl"]["agentEffortMax"] = json!("low");
        assert_eq!(shown_start(&form(values)), "low");
    }

    fn lines(f: &SettingsForm, permissions: &[PermissionLine]) -> Vec<String> {
        notices(f, permissions)
            .iter()
            .map(|n| n.text().to_string())
            .collect()
    }

    struct Source(Status, Status, Status);
    impl StatusSource for Source {
        fn microphone(&self) -> Status {
            self.0
        }
        fn accessibility(&self) -> Status {
            self.1
        }
        fn screen_recording(&self) -> Status {
            self.2
        }
    }

    #[test]
    fn the_notices_appear_for_each_combination() {
        let missing = permission_lines(&Source(
            Status::NotAllowed,
            Status::NotAllowed,
            Status::Allowed,
        ));
        assert_eq!(
            missing.iter().map(|l| l.text.as_str()).collect::<Vec<_>>(),
            ["Accessibility: not allowed", "Microphone: not allowed"]
        );
        assert_eq!(missing[0].url, crate::permissions::ACCESSIBILITY_URL);
        assert_eq!(missing[0].button, "Open System Settings");

        let mut on = defaults();
        assert_eq!(
            lines(&form(on.clone()), &missing),
            ["Accessibility: not allowed", "Microphone: not allowed"]
        );
        assert!(lines(&form(on.clone()), &[]).is_empty());

        on["voice"]["enabled"] = json!(false);
        assert_eq!(lines(&form(on.clone()), &[]), [VOICE_OFF]);

        on["desktopControl"]["enabled"] = json!(false);
        assert_eq!(
            lines(&form(on.clone()), &missing),
            [DESKTOP_OFF, VOICE_OFF],
            "no permission line while Desktop control is off"
        );
        on["voice"]["enabled"] = json!(true);
        assert_eq!(lines(&form(on), &[]), [DESKTOP_OFF]);
        assert_eq!(
            Notice::DesktopControlOff.button(),
            "Turn on Desktop control"
        );
        assert_eq!(Notice::VoiceOff.button(), "Turn on Voice notes");
    }

    #[test]
    fn a_state_the_system_does_not_tell_shows_nothing() {
        assert!(
            permission_lines(&Source(Status::Unknown, Status::Unknown, Status::Unknown)).is_empty()
        );
    }

    fn fake(values: Value) -> (FakePages, SettingsForm) {
        let host = FakePages::new();
        *host.settings.borrow_mut() = values;
        let mut f = SettingsForm::new();
        f.load(&host);
        (host, f)
    }

    #[test]
    fn the_buttons_turn_the_switches_on_with_these_patches() {
        let mut values = defaults();
        values["desktopControl"]["enabled"] = json!(false);
        values["voice"]["enabled"] = json!(false);
        let (host, mut f) = fake(values);
        assert!(turn_on_desktop_control(&mut f, &host));
        assert!(turn_on_voice(&mut f, &host));
        let patches = host.patches.borrow().clone();
        assert_eq!(
            patches,
            [
                json!({"desktopControl": {"enabled": true}}),
                json!({"voice": {"enabled": true}})
            ]
        );
        assert!(lines(&f, &[]).is_empty());
    }

    #[test]
    fn a_new_provider_sends_a_blank_model_in_the_same_patch() {
        let (host, mut f) = fake(non_default());
        assert!(choose_provider(&mut f, &host, "chatgpt"));
        assert_eq!(
            host.patches.borrow().clone(),
            [json!({"desktopControl": {"agentProvider": "chatgpt", "agentModel": ""}})]
        );
    }

    #[test]
    fn picking_the_highest_effort_below_the_start_lowers_the_start_in_the_same_patch() {
        assert_eq!(choosing_max("low", "high"), ("low".into(), "low".into()));
        assert_eq!(choosing_max("high", "low"), ("low".into(), "high".into()));
        assert_eq!(
            choosing_start("high", "medium"),
            ("medium".into(), "medium".into())
        );
        assert_eq!(
            choosing_start("low", "medium"),
            ("low".into(), "medium".into())
        );
        let mut values = defaults();
        values["desktopControl"]["agentEffort"] = json!("high");
        let (host, mut f) = fake(values);
        assert!(choose_max_effort(&mut f, &host, "medium"));
        assert_eq!(
            host.patches.borrow().clone(),
            [json!({"desktopControl": {"agentEffort": "medium", "agentEffortMax": "medium"}})]
        );
        assert!(choose_start_effort(&mut f, &host, "high"));
        assert_eq!(
            host.patches.borrow()[1],
            json!({"desktopControl": {"agentEffort": "medium", "agentEffortMax": "medium"}})
        );
    }

    #[test]
    fn the_money_field_takes_an_amount_and_puts_the_last_one_back_for_words() {
        assert_eq!(accept_dollars("2", 10.0), 2.0);
        assert_eq!(accept_dollars("2.00", 10.0), 2.0);
        assert_eq!(accept_dollars("$2", 10.0), 2.0);
        assert_eq!(accept_dollars(" $ 7 ", 10.0), 7.0);
        assert_eq!(accept_dollars("25.505", 10.0), 25.51);
        for bad in ["two", "", "0", "-4", "1000.01", "NaN", "inf", "$"] {
            assert_eq!(accept_dollars(bad, 3.0), 3.0, "{bad}");
        }
        assert_eq!(accept_dollars("1000", 3.0), 1000.0);
    }

    #[test]
    fn a_money_limit_of_two_dollars_is_sent_and_a_word_sends_nothing() {
        let (host, mut f) = fake(defaults());
        assert_eq!(commit_dollars(&mut f, &host, "$2"), "2.00");
        assert_eq!(
            host.patches.borrow().clone(),
            [json!({"desktopControl": {"taskLimit": {"dollars": 2}}})]
        );
        assert_eq!(
            commit_dollars(&mut f, &host, "two"),
            "2.00",
            "the last amount comes back"
        );
        assert_eq!(host.patches.borrow().len(), 1);
        assert_eq!(commit_dollars(&mut f, &host, "2.50"), "2.50");
        assert_eq!(
            host.patches.borrow()[1],
            json!({"desktopControl": {"taskLimit": {"dollars": 2.5}}})
        );
        assert!(toggle_money_limit(&mut f, &host));
        assert_eq!(
            host.patches.borrow()[2],
            json!({"desktopControl": {"taskLimit": {"enabled": false}}})
        );
    }

    #[test]
    fn the_status_switch_sends_its_key() {
        let (host, mut f) = fake(defaults());
        assert!(f.toggle(&host, "desktopControl.showStatusLabel"));
        assert_eq!(
            host.patches.borrow().clone(),
            [json!({"desktopControl": {"showStatusLabel": false}})]
        );
    }

    #[test]
    fn the_model_name_and_the_folder_commit_only_a_change() {
        let (host, mut f) = fake(defaults());
        assert!(
            !set_model_name(&mut f, &host, "  "),
            "blank over blank is no change"
        );
        assert!(set_model_name(&mut f, &host, " made-up-model "));
        assert!(!set_model_name(&mut f, &host, "made-up-model"));
        assert!(
            set_model_name(&mut f, &host, ""),
            "an empty name goes back to the default"
        );
        assert!(set_frame_saving(&mut f, &host, true, ""));
        assert!(!set_frames_folder(&mut f, &host, "   "));
        assert!(set_frames_folder(&mut f, &host, "~/my-frames"));
        assert!(set_frame_saving(&mut f, &host, false, "~/my-frames"));
        let sent: Vec<Value> = host
            .patches
            .borrow()
            .iter()
            .map(|p| p["desktopControl"].clone())
            .collect();
        assert_eq!(
            sent,
            [
                json!({"agentModel": "made-up-model"}),
                json!({"agentModel": ""}),
                json!({"saveFramesFolder": SUGGESTED_FOLDER}),
                json!({"saveFramesFolder": "~/my-frames"}),
                json!({"saveFramesFolder": ""}),
            ]
        );
    }

    #[test]
    fn the_pause_steps_in_tenths_inside_its_range() {
        assert_eq!(stepped_pause(1.1, true), 1.2);
        assert_eq!(stepped_pause(1.1, false), 1.0);
        assert_eq!(stepped_pause(0.3, false), 0.3);
        assert_eq!(stepped_pause(5.0, true), 5.0);
        assert_eq!(pause_text(1.1), "End of message pause: 1.1 s");
        let (host, mut f) = fake(defaults());
        assert!(step_pause(&mut f, &host, true));
        assert_eq!(
            host.patches.borrow().clone(),
            [json!({"desktopControl": {"agentEndPauseSeconds": 1.2}})]
        );
    }

    fn row(id: &str, ending: &str, ago: &str) -> LogRow {
        LogRow {
            id: id.into(),
            source: "Spoken".into(),
            time: "2:41 PM".into(),
            ago: ago.into(),
            words: "open the notes app".into(),
            actions: Vec::new(),
            steps: Vec::new(),
            cost: None,
            ending: ending.into(),
            answer: None,
        }
    }

    #[test]
    fn the_summary_counts_the_requests_of_the_last_hour() {
        assert_eq!(summary(&[]), "Nothing in the last hour.");
        assert_eq!(
            summary(&[
                row("a", "Stopped", "just now"),
                row("b", "Done", "10 min ago")
            ]),
            "2 requests in the last hour. The last one: Stopped, just now."
        );
        assert_eq!(
            summary(&[row("a", "Done", "3 min ago")]),
            "1 request in the last hour. The last one: Done, 3 min ago."
        );
        let only_dropped = [row("g", "Dropped by the voice gate", "just now")];
        assert_eq!(
            summary(&only_dropped),
            "Nothing in the last hour.",
            "a dropped sentence is not a request"
        );
    }

    #[test]
    fn the_log_answer_has_its_rows() {
        let answer: LogAnswer = serde_json::from_value(json!({"rows": [
            {"id": "1", "source": "Spoken", "time": "2:41 PM", "ago": "just now", "words": "rename the files", "actions": ["pressed Save"],
             "steps": ["step 1: 1.2 s"], "ending": "Stopped", "cost": "Cost about $0.08 (estimate)"},
            {"id": "2", "source": "Sent by the main agent", "time": "2:30 PM", "ago": "11 min ago", "words": "open notes", "actions": [], "steps": [],
             "ending": "Done", "answer": "Opened Notes."}
        ]})).unwrap();
        assert_eq!(answer.rows.len(), 2);
        assert_eq!(
            answer.rows[0].cost.as_deref(),
            Some("Cost about $0.08 (estimate)")
        );
        assert_eq!(answer.rows[1].answer.as_deref(), Some("Opened Notes."));
    }

    struct Agent {
        probe: Result<(), ProbeError>,
        log: RefCell<Result<Vec<LogRow>, LogError>>,
        calls: RefCell<u32>,
    }

    impl Agent {
        fn new(probe: Result<(), ProbeError>, log: Result<Vec<LogRow>, LogError>) -> Self {
            Self {
                probe,
                log: RefCell::new(log),
                calls: RefCell::new(0),
            }
        }
    }

    impl AgentHost for Agent {
        fn probe(&self) -> Result<(), ProbeError> {
            *self.calls.borrow_mut() += 1;
            self.probe.clone()
        }
        fn log(&self) -> Result<Vec<LogRow>, LogError> {
            *self.calls.borrow_mut() += 1;
            self.log.borrow().clone()
        }
    }

    fn load(values: Value, agent: &Agent, place: &str, same: bool) -> DesktopAgentModel {
        let host = FakePages::new();
        *host.settings.borrow_mut() = values;
        let mut f = SettingsForm::new();
        let mut model = DesktopAgentModel::default();
        model.load(&mut f, &host, agent, place, same);
        model
    }

    #[test]
    fn a_server_on_another_computer_is_one_line_and_no_route_is_called() {
        let agent = Agent::new(Ok(()), Ok(Vec::new()));
        let model = load(defaults(), &agent, "Studio Mini", false);
        assert_eq!(model.line().unwrap(), "The desktop agent works only when the IronPet server runs on this Mac. The server is on Studio Mini.");
        assert_eq!(*agent.calls.borrow(), 0);
    }

    #[test]
    fn an_older_server_has_a_line_naming_its_computer_and_no_controls() {
        let mut values = defaults();
        values["desktopControl"] = json!({"enabled": true});
        let agent = Agent::new(Ok(()), Ok(Vec::new()));
        let model = load(values, &agent, "this computer", true);
        assert_eq!(model.line().unwrap(), "The server on this computer is too old to change the desktop agent from here. Update it, then open this page again.");
        assert_eq!(*model.place(), Place::TooOld);
        assert_eq!(*agent.calls.borrow(), 0);
    }

    #[test]
    fn the_mac_apps_own_server_answers_503_and_gets_the_macs_line() {
        let agent = Agent::new(Err(ProbeError::Status(503)), Ok(Vec::new()));
        let model = load(defaults(), &agent, "this computer", true);
        assert_eq!(model.line().unwrap(), MAC_APP_LINE);
    }

    #[test]
    fn a_log_route_that_answers_404_gives_its_reason_in_the_log_group_only() {
        let agent = Agent::new(Ok(()), Err(LogError::Status(404)));
        let model = load(defaults(), &agent, "this computer", true);
        assert_eq!(*model.place(), Place::Ready);
        assert!(model.line().is_none());
        assert_eq!(model.log_summary(), "The server on this computer is too old to show the helper log. Update it, then open this page again.");
        let failed = Agent::new(
            Ok(()),
            Err(LogError::Failed("The server did not answer.".into())),
        );
        assert_eq!(
            load(defaults(), &failed, "this computer", true).log_summary(),
            "The server did not answer."
        );
    }

    #[test]
    fn a_ready_page_reads_the_log_and_reloads_only_while_the_log_view_shows() {
        let agent = Agent::new(
            Ok(()),
            Ok(vec![
                row("a", "Stopped", "just now"),
                row("b", "Done", "10 min ago"),
            ]),
        );
        let mut model = load(defaults(), &agent, "this computer", true);
        assert_eq!(
            model.log_summary(),
            "2 requests in the last hour. The last one: Stopped, just now."
        );
        assert!(!model.wants_reload());
        model.open_log();
        assert!(model.wants_reload());
        *agent.log.borrow_mut() = Ok(Vec::new());
        model.reload_log(&agent);
        assert_eq!(model.log_summary(), "Nothing in the last hour.");
        model.close_log();
        assert!(!model.wants_reload());
    }

    #[test]
    fn a_settings_read_that_failed_shows_its_reason() {
        let host = FakePages::new();
        *host.fail.borrow_mut() = Some("The server did not answer.".into());
        let mut f = SettingsForm::new();
        let mut model = DesktopAgentModel::default();
        model.load(
            &mut f,
            &host,
            &Agent::new(Ok(()), Ok(Vec::new())),
            "this computer",
            true,
        );
        assert_eq!(model.line().unwrap(), "The server did not answer.");
    }

    #[test]
    fn the_notice_buttons_send_their_patch_to_the_server() {
        let fake = crate::client::fake::serve(vec![
            (200, r#"{"desktopControl":{"enabled":true}}"#),
            (200, r#"{"voice":{"enabled":true}}"#),
        ]);
        let client = crate::client::Client::new(&fake.url, Some("t".into()));
        let mut form =
            form(json!({"desktopControl": {"enabled": false}, "voice": {"enabled": false}}));
        assert!(turn_on_desktop_control(&mut form, &client));
        assert!(turn_on_voice(&mut form, &client));
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "PATCH /v1/settings HTTP/1.1");
        assert_eq!(
            serde_json::from_str::<Value>(&seen[0].body).unwrap(),
            json!({"desktopControl": {"enabled": true}})
        );
        assert_eq!(
            serde_json::from_str::<Value>(&seen[1].body).unwrap(),
            json!({"voice": {"enabled": true}})
        );
    }

    #[test]
    fn the_screen_page_links_to_this_page_on_a_mac_with_desktop_control_on() {
        assert_eq!(
            screen_link(Platform::Mac, true),
            Some(SettingsTab::DesktopAgent)
        );
        assert_eq!(screen_link(Platform::Mac, false), None);
        assert_eq!(screen_link(Platform::Windows, true), None);
        assert_eq!(screen_link(Platform::Linux, true), None);
        assert_eq!(LINK_LABEL, "Open Desktop agent settings");
        assert!(LINK_FOOTER.contains("Desktop agent page"));
    }

    #[test]
    fn the_failure_cards_open_settings_goes_to_this_tab() {
        use crate::notify::Target;
        assert_eq!(
            Target::DesktopAgent.settings_tab(),
            Some(SettingsTab::DesktopAgent)
        );
        assert_eq!(
            Target::Integrations.settings_tab(),
            Some(SettingsTab::Integrations)
        );
        assert_eq!(Target::Chat.settings_tab(), None);
        assert_eq!(
            crate::nav::NavItem::for_target(Target::DesktopAgent),
            crate::nav::NavItem::Settings
        );
    }
}
