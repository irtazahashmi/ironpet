//! Settings, Desktop agent: the rows of the Mac's page for the agent that works on the screen, with the Mac's labels, footers and order,
//! and the Helper log. Every value comes from `GET /v1/settings` through `SettingsForm`, and every change is one `PATCH`, so the next task
//! uses it. The page is the Mac's own, with Windows lines for what Windows needs. On Linux it holds one line that says the feature is not
//! available there. No GUI code.

use serde::Deserialize;
use serde_json::{json, Value};

use crate::client::{Client, ClientError};
pub use crate::device_tools::service::Ask;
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
pub const SPEAK_HELP: &str = "The helper's messages always show as text by the flame. Turn this on to also hear them, and to hear replies to requests it hands to the chat.";
pub const TALKING_TITLE: &str = "Talking to the helper";
pub const TALKING_HELP: &str = "While a task runs, a sentence that starts with a stop word stops it, and one that starts with a wait word pauses it. Separate words with commas; a phrase can have up to four words. An empty list turns that interrupt off. Esc, the shortcut and the x on the helper always work.";
pub const STOP_WORDS_LABEL: &str = "Stop words";
pub const WAIT_WORDS_LABEL: &str = "Wait words";
pub const RESET_WORDS: &str = "Reset to defaults";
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

/// The text under the section on `platform`. Windows has the same text with its own system keys and its own microphone indicator.
pub fn footer_for(platform: Platform) -> String {
    match platform {
        Platform::Windows => crate::desktop_agent_voice::FOOTER
            .replace(
                "It can press the Mac's own keys too: volume, brightness, media, Spotlight and Mission Control.",
                "It can press Windows' own keys too: volume, media, Win+S for search and Win+Tab for task view.",
            )
            .replace("so the macOS microphone indicator is on", "so the Windows microphone indicator is on")
            .replace("the phrase is found on this Mac with", "the phrase is found on this computer with"),
        _ => crate::desktop_agent_voice::FOOTER.to_string(),
    }
}

pub const LOG_EMPTY: &str = "The helper has not run a request in the last hour.";
pub const LOG_FOOTER: &str = "The last hour, up to 20 requests and the sentences the voice gate dropped. ironpet keeps them in memory only, so they are gone when it quits.";
pub const MAC_APP_LINE: &str = "The IronPet Mac app runs the desktop agent on this Mac. Change it in the Mac app's Settings, Desktop agent.";

/// The whole page on Linux. There are no switches and no buttons, and nothing listens or captures.
pub const LINUX_LINE: &str = "The desktop agent is not available on Linux.";

/// The first Windows build with `WDA_EXCLUDEFROMCAPTURE`, which keeps the helper's windows out of every picture: Windows 10 version 2004.
pub const MIN_WINDOWS_BUILD: u32 = 19041;
pub const WINDOWS_TOO_OLD: &str = "The desktop agent needs Windows 10 version 2004 (build 19041) or later.";
pub const MICROPHONE_WINDOWS_URL: &str = "ms-settings:privacy-microphone";
pub const OPEN_SETTINGS: &str = "Open Settings";
pub const OPEN_SYSTEM_SETTINGS: &str = "Open System Settings";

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

/// The line of a server that is on another computer. Its model, voice and words are set on the server, so the page has no controls for
/// them. The voice agent itself can use this computer: the group "On this computer" below the line has its switch.
pub fn other_computer_line(place: &str) -> String {
    format!("The server is on {place}, so the model, the voice and the words of the desktop agent are set there. To use the voice agent on this computer, turn it on below.")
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

/// The tab the Screen page's link opens. It is there on macOS only (Windows follows with the voice agent), and only while Desktop control is on.
pub fn screen_link(platform: Platform, desktop_control_on: bool) -> Option<SettingsTab> {
    (desktop_control_on && platform == Platform::Mac).then_some(SettingsTab::DesktopAgent)
}

// MARK: Notices

/// A permission the agent needs and the system has not given, with the button the Permissions page has for it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PermissionLine {
    /// "Accessibility: not allowed".
    pub text: String,
    /// The button that opens the system's page for it. None where the system has no page to open (a Windows build that is too old).
    pub button: Option<&'static str>,
    pub url: &'static str,
    /// The permission the button can ask macOS for before it opens the page. None where the system has no prompt to show.
    pub ask: Option<Ask>,
}

/// The lines for Accessibility, Microphone and Screen Recording that the system has not allowed, in the Mac's order. A state the system
/// does not tell shows nothing.
pub fn permission_lines(source: &dyn StatusSource) -> Vec<PermissionLine> {
    let wanted: [(&str, Status, &'static str, Option<Ask>); 3] = [
        (
            "Accessibility",
            source.accessibility(),
            crate::permissions::ACCESSIBILITY_URL,
            Some(Ask::Accessibility),
        ),
        ("Microphone", source.microphone(), MICROPHONE_MAC_URL, None),
        (
            "Screen Recording",
            source.screen_recording(),
            crate::permissions::SCREEN_RECORDING_URL,
            Some(Ask::ScreenRecording),
        ),
    ];
    wanted
        .into_iter()
        .filter(|(_, status, _, _)| *status == Status::NotAllowed)
        .map(|(label, status, url, ask)| PermissionLine {
            text: format!("{label}: {}", status.text().to_lowercase()),
            button: Some(OPEN_SYSTEM_SETTINGS),
            url,
            ask,
        })
        .collect()
}

/// The lines for what `platform` needs and does not have. The Mac's are above. Windows has no Accessibility or Screen Recording
/// permission, so it lists the microphone (a button to Windows' privacy page) and a build that is too old (no button). Linux lists none.
pub fn permission_lines_for(platform: Platform, source: &dyn StatusSource) -> Vec<PermissionLine> {
    match platform {
        Platform::Mac => permission_lines(source),
        Platform::Linux => Vec::new(),
        Platform::Windows => {
            let mut lines = Vec::new();
            if source.microphone() == Status::NotAllowed {
                lines.push(PermissionLine {
                    text: "Microphone: not allowed".into(),
                    button: Some(OPEN_SETTINGS),
                    url: MICROPHONE_WINDOWS_URL,
                    ask: None,
                });
            }
            if source.windows_build().is_some_and(|build| build < MIN_WINDOWS_BUILD) {
                lines.push(PermissionLine { text: WINDOWS_TOO_OLD.into(), button: None, url: "", ask: None });
            }
            lines
        }
    }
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

    /// The button of the line, or none for a line that only tells.
    pub fn button(&self) -> Option<&'static str> {
        match self {
            Self::Permission(line) => line.button,
            Self::DesktopControlOff => Some(TURN_ON_DESKTOP),
            Self::VoiceOff => Some(TURN_ON_VOICE),
        }
    }
}

/// The permissions macOS is asked for when the switch `key` is turned on, in the order they are asked. Turning a switch off, or any
/// other key, asks nothing. The Mac app asks the same way (#1106): its Desktop control switch and button ask for Accessibility only
/// (DesktopAgentSettings.swift, ScreenSettings.swift). Screen Recording is asked only by its own line button and the screenshot fallback, so its prompt cannot take the place of the Accessibility prompt (#1408).
pub fn permission_asks(key: &str, turning_on: bool) -> &'static [Ask] {
    if !turning_on {
        return &[];
    }
    match key {
        "screenCapture.enabled" => &[Ask::Accessibility],
        "screenCapture.ocr" => &[Ask::ScreenRecording],
        "desktopControl.enabled" => &[Ask::Accessibility],
        _ => &[],
    }
}

impl Notice {
    /// What pressing the line's button asks macOS for first. "Desktop control is off" turns the switch on, so it asks as the switch does.
    /// The page opens System Settings for a permission line only when this asked nothing.
    pub fn asks(&self) -> &'static [Ask] {
        match self {
            Self::Permission(line) => match line.ask {
                Some(Ask::Accessibility) => &[Ask::Accessibility],
                Some(Ask::ScreenRecording) => &[Ask::ScreenRecording],
                None => &[],
            },
            Self::DesktopControlOff => permission_asks("desktopControl.enabled", true),
            Self::VoiceOff => &[],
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
    /// "Speak replies". `supported` is false for a server that cannot take the setting: the row shows the too-old line and no switch.
    SpeakReplies {
        on: bool,
        supported: bool,
    },
    /// "Talking to the helper": the two word lists, with the Mac's defaults to reset to. Unsupported as above.
    Words {
        stop: Vec<String>,
        wait: Vec<String>,
        supported: bool,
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
    /// The only row of the page on Linux: `LINUX_LINE`.
    NotAvailable,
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
            Self::SpeakReplies { .. } => "Speak replies",
            Self::Words { .. } => TALKING_TITLE,
            Self::FrameSaving { .. } => "Save the helper's pictures",
            Self::FlameReset => "Reset flame position",
            Self::EffortStart { .. } => "Effort at start",
            Self::EffortMax { .. } => "Highest effort",
            Self::TaskLimit { .. } => "Money limit per task",
            Self::EndPause { .. } => "End of message pause",
            Self::HelperLog { .. } => LOG_ROW,
            Self::NotAvailable => LINUX_LINE,
        }
    }

    /// The muted text under the row.
    pub fn help(&self) -> Option<&'static str> {
        match self {
            Self::ElementList { .. } => Some(ELEMENT_LIST_HELP),
            Self::StatusLabel { .. } => Some(STATUS_LABEL_HELP),
            Self::TaskTime { .. } => Some(TASK_TIME_HELP),
            Self::SpeakReplies { supported: true, .. } => Some(SPEAK_HELP),
            Self::Words { supported: true, .. } => Some(TALKING_HELP),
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

/// The rows of the page on `platform`: the Mac's and Windows' are `rows`, Linux has the one line and nothing else.
pub fn rows_for(platform: Platform, form: &SettingsForm, summary: &str) -> Vec<Row> {
    match platform {
        Platform::Linux => vec![Row::NotAvailable],
        Platform::Mac | Platform::Windows => rows(form, summary),
    }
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
    let talk = talk_supported(form);
    list.push(Row::SpeakReplies {
        on: form.bool("desktopControl.speakReplies"),
        supported: talk,
    });
    list.push(Row::TaskTime {
        on: form.bool("desktopControl.showTaskTime"),
    });
    list.push(Row::FrameSaving { folder });
    if has_flame_home(form) {
        list.push(Row::FlameReset);
    }
    list.push(Row::Words {
        stop: form.list("desktopControl.stopWords"),
        wait: form.list("desktopControl.waitWords"),
        supported: talk,
    });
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

/// Whether the server takes the speak and word settings and the sentences heard during a task: it says so in `talkDuringTask`. An older
/// server publishes the three keys read only, so the two rows show the too-old line and no controls.
pub fn talk_supported(form: &SettingsForm) -> bool {
    form.bool("desktopControl.talkDuringTask")
}

// MARK: Stop and wait words

/// The words that stop and pause a task before the user changes them: the Mac's `DesktopInterruptWords.defaults`.
pub const DEFAULT_STOP_WORDS: [&str; 7] = ["stop", "cancel", "abort", "halt", "nevermind", "never mind", "forget it"];
pub const DEFAULT_WAIT_WORDS: [&str; 7] = ["wait", "pause", "hold on", "hang on", "hold up", "one second", "one sec"];
/// The Mac's `DesktopInterruptWords.maxWords`, `maxCharacters` and `maxEntries`.
pub const MAX_WORDS: usize = 4;
pub const MAX_CHARACTERS: usize = 30;
pub const MAX_ENTRIES: usize = 20;
/// Words after a stop word that only point at what to stop, and words that join phrases. The Mac's `DesktopInterrupt.pointers` and `connectors`.
const POINTERS: [&str; 6] = ["that", "it", "this", "everything", "please", "now"];
const CONNECTORS: [&str; 6] = ["and", "then", "okay", "ok", "so", "please"];

pub fn default_stop_words() -> Vec<String> {
    DEFAULT_STOP_WORDS.iter().map(|w| w.to_string()).collect()
}

pub fn default_wait_words() -> Vec<String> {
    DEFAULT_WAIT_WORDS.iter().map(|w| w.to_string()).collect()
}

/// The Mac's `DesktopFastPath.normalize`: lower case, letters, digits, dots and plus signs only, no politeness words.
fn normalize_word(text: &str) -> String {
    let kept: String = text
        .to_lowercase()
        .chars()
        .map(|c| if c.is_alphanumeric() || c == '.' || c == '+' { c } else { ' ' })
        .collect();
    let mut out = kept.split(' ').filter(|w| !w.is_empty()).collect::<Vec<_>>().join(" ");
    while out.ends_with('.') {
        out.pop();
    }
    for filler in ["please ", "can you ", "could you ", "hey ironpet ", "ironpet "] {
        if let Some(rest) = out.strip_prefix(filler) {
            out = rest.to_string();
        }
    }
    if let Some(rest) = out.strip_suffix(" please") {
        out = rest.to_string();
    }
    out.trim().to_string()
}

fn only_points(word: &str) -> bool {
    word.split(' ').all(|w| POINTERS.contains(&w) || CONNECTORS.contains(&w))
}

/// One field's words and what was refused. The Mac's `DesktopInterruptWords.parse`: entries split on commas and new lines, normalised,
/// deduplicated (the first stays) and checked.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct ParsedWords {
    pub words: Vec<String>,
    pub notes: Vec<String>,
}

pub fn parse_words(text: &str) -> ParsedWords {
    let mut words: Vec<String> = Vec::new();
    let mut notes = Vec::new();
    let mut dropped = 0;
    for entry in text.split([',', '\n', '\r']) {
        let shown = entry.trim();
        if shown.is_empty() {
            continue;
        }
        let word = normalize_word(shown);
        let count = word.split(' ').count();
        if word.is_empty() || only_points(&word) {
            notes.push(format!("\u{2018}{shown}\u{2019} only points at something, so it is left out."));
        } else if word.chars().count() > MAX_CHARACTERS || shown.chars().count() > MAX_CHARACTERS * 2 {
            let head: String = shown.chars().take(12).collect();
            notes.push(format!("\u{2018}{head}\u{2026}\u{2019} is longer than {MAX_CHARACTERS} characters, so it is left out."));
        } else if count > MAX_WORDS {
            notes.push(format!("\u{2018}{shown}\u{2019} is longer than {MAX_WORDS} words, so it is left out."));
        } else if !words.contains(&word) {
            if words.len() < MAX_ENTRIES {
                words.push(word);
            } else {
                dropped += 1;
            }
        }
    }
    if dropped > 0 {
        let was = if dropped == 1 { "was" } else { "were" };
        notes.push(format!("A list keeps {MAX_ENTRIES} entries; {dropped} {was} left out."));
    }
    ParsedWords { words, notes }
}

/// Both fields at once. The Mac's `DesktopInterruptWords.resolve`: a word in both lists counts as a stop word, and a note says so.
#[derive(Debug, Clone, PartialEq)]
pub struct ResolvedWords {
    pub stop: Vec<String>,
    pub wait: Vec<String>,
    pub notes: Vec<String>,
}

pub fn resolve_words(stop_text: &str, wait_text: &str) -> ResolvedWords {
    let stop = parse_words(stop_text);
    let wait = parse_words(wait_text);
    let mut notes = stop.notes.clone();
    notes.extend(wait.notes);
    let mut waits = Vec::new();
    for word in wait.words {
        if stop.words.contains(&word) {
            notes.push(format!("\u{2018}{word}\u{2019} is in both lists; it counts as a stop word."));
        } else {
            waits.push(word);
        }
    }
    ResolvedWords { stop: stop.words, wait: waits, notes }
}

/// What the two fields hold and say after a commit.
#[derive(Debug, Clone, PartialEq)]
pub struct Committed {
    pub stop_text: String,
    pub wait_text: String,
    pub notes: Vec<String>,
}

fn joined(words: &[String]) -> String {
    words.join(", ")
}

/// The text a list shows in its field.
pub fn words_text(words: &[String]) -> String {
    joined(words)
}

/// Commits the two fields on Return or when one loses focus. The text is cleaned the way the Mac cleans it and shown again as cleaned;
/// the lists go to the server in one patch only when they differ from the saved ones.
pub fn commit_words(form: &mut SettingsForm, host: &dyn PagesHost, stop_text: &str, wait_text: &str) -> Committed {
    let resolved = resolve_words(stop_text, wait_text);
    let saved = (form.list("desktopControl.stopWords"), form.list("desktopControl.waitWords"));
    if (resolved.stop.clone(), resolved.wait.clone()) != saved {
        form.set_many(
            host,
            vec![
                ("desktopControl.stopWords", json!(resolved.stop)),
                ("desktopControl.waitWords", json!(resolved.wait)),
            ],
        );
    }
    Committed { stop_text: joined(&resolved.stop), wait_text: joined(&resolved.wait), notes: resolved.notes }
}

/// "Reset to defaults": the Mac's default words go to the server, and the fields show them.
pub fn reset_words(form: &mut SettingsForm, host: &dyn PagesHost) -> Committed {
    let (stop, wait) = (default_stop_words(), default_wait_words());
    form.set_many(
        host,
        vec![("desktopControl.stopWords", json!(stop)), ("desktopControl.waitWords", json!(wait))],
    );
    Committed { stop_text: joined(&stop), wait_text: joined(&wait), notes: Vec::new() }
}

/// Whether the lists are the defaults, so the reset button has nothing to do.
pub fn words_are_default(stop: &[String], wait: &[String]) -> bool {
    stop == default_stop_words() && wait == default_wait_words()
}

pub fn toggle_speak_replies(form: &mut SettingsForm, host: &dyn PagesHost) -> bool {
    form.toggle(host, "desktopControl.speakReplies")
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
    /// Linux: the feature does not exist there, so the page is one line and nothing is read.
    NotAvailable,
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
    /// The start phrase's, speech's and triggers' own state (`desktop_agent_voice`).
    voice: crate::desktop_agent_voice::DesktopVoice,
}

impl Default for DesktopAgentModel {
    fn default() -> Self {
        Self {
            place_name: String::new(),
            place: Place::Loading,
            log: LogState::Loading,
            log_open: false,
            voice: Default::default(),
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
            voice: Default::default(),
        }
    }

    pub fn with_place(place: Place, place_name: &str) -> Self {
        Self {
            place_name: place_name.into(),
            place,
            log: LogState::Loading,
            log_open: false,
            voice: Default::default(),
        }
    }

    pub fn voice(&self) -> &crate::desktop_agent_voice::DesktopVoice {
        &self.voice
    }

    pub fn voice_mut(&mut self) -> &mut crate::desktop_agent_voice::DesktopVoice {
        &mut self.voice
    }

    /// The server's name as the page words it ("this computer" or its name).
    pub fn place_name(&self) -> &str {
        &self.place_name
    }

    /// The start phrase's, speech's and triggers' state, for previews.
    pub fn with_voice(mut self, voice: crate::desktop_agent_voice::DesktopVoice) -> Self {
        self.voice = voice;
        self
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
        self.load_for(Platform::Mac, form, host, agent, place, same_computer);
    }

    /// `load` on `platform`. Linux reads nothing and calls no route: the page is its one line.
    pub fn load_for(
        &mut self,
        platform: Platform,
        form: &mut SettingsForm,
        host: &dyn PagesHost,
        agent: &dyn AgentHost,
        place: &str,
        same_computer: bool,
    ) {
        self.place_name = place.to_string();
        if platform == Platform::Linux {
            self.place = Place::NotAvailable;
            return;
        }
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
            Place::NotAvailable => Some(LINUX_LINE.into()),
            Place::Failed(text) => Some(text.clone()),
            Place::Loading | Place::Ready => None,
        }
    }

    /// The line under the two rows of a server that cannot take the talking settings: task 1's too-old line.
    pub fn talk_too_old_line(&self) -> String {
        too_old_line(&self.place_name)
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
                "taskLimit": {"enabled": true, "dollars": 10.0}, "agentEndPauseSeconds": 1.1, "saveFramesFolder": "", "flameHome": null,
                "talkDuringTask": true, "speakReplies": false,
                "stopWords": ["stop", "cancel", "abort", "halt", "nevermind", "never mind", "forget it"],
                "waitWords": ["wait", "pause", "hold on", "hang on", "hold up", "one second", "one sec"]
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
                "flameHome": {"displayId": "D1", "x": 0.5, "y": 0.5},
                "talkDuringTask": true, "speakReplies": true, "stopWords": ["end it"], "waitWords": ["hold on"]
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
                "Speak replies",
                "Show task time",
                "Save the helper's pictures",
                "Talking to the helper",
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
        assert_eq!(rows[7], Row::SpeakReplies { on: false, supported: true });
        assert_eq!(rows[8], Row::TaskTime { on: false });
        assert_eq!(
            rows[9],
            Row::FrameSaving {
                folder: String::new()
            }
        );
        assert_eq!(
            rows[11],
            Row::EffortStart {
                chosen: "low".into()
            }
        );
        assert_eq!(
            rows[12],
            Row::EffortMax {
                chosen: "high".into()
            }
        );
        assert_eq!(
            rows[13],
            Row::TaskLimit {
                enabled: true,
                dollars: "10.00".into()
            }
        );
        assert_eq!(
            rows[10],
            Row::Words { stop: default_stop_words(), wait: default_wait_words(), supported: true }
        );
        assert_eq!(rows[14], Row::EndPause { seconds: 1.1 });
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
                "Speak replies",
                "Show task time",
                "Save the helper's pictures",
                "Reset flame position",
                "Talking to the helper",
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
        assert_eq!(rows[7], Row::SpeakReplies { on: true, supported: true });
        assert_eq!(rows[8], Row::TaskTime { on: true });
        assert_eq!(
            rows[11],
            Row::Words { stop: vec!["end it".into()], wait: vec!["hold on".into()], supported: true }
        );
        assert_eq!(
            rows[9],
            Row::FrameSaving {
                folder: "~/pics".into()
            }
        );
        assert_eq!(
            rows[12],
            Row::EffortStart {
                chosen: "medium".into()
            }
        );
        assert_eq!(
            rows[13],
            Row::EffortMax {
                chosen: "medium".into()
            }
        );
        assert_eq!(
            rows[14],
            Row::TaskLimit {
                enabled: false,
                dollars: "2.50".into()
            }
        );
        assert_eq!(rows[15], Row::EndPause { seconds: 2.0 });
        assert!(
            matches!(&rows[16], Row::HelperLog { summary } if summary.starts_with("2 requests"))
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
        assert_eq!(missing[0].button, Some("Open System Settings"));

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
            Some("Turn on Desktop control")
        );
        assert_eq!(Notice::VoiceOff.button(), Some("Turn on Voice notes"));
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

    // MARK: Talking to the helper (feat 1325)

    #[test]
    fn the_defaults_are_the_macs_words() {
        assert_eq!(
            default_stop_words(),
            ["stop", "cancel", "abort", "halt", "nevermind", "never mind", "forget it"]
        );
        assert_eq!(
            default_wait_words(),
            ["wait", "pause", "hold on", "hang on", "hold up", "one second", "one sec"]
        );
    }

    #[test]
    fn reset_to_defaults_sends_the_macs_words_in_one_patch_and_shows_them() {
        let (host, mut f) = fake(non_default());
        let shown = reset_words(&mut f, &host);
        assert_eq!(shown.stop_text, "stop, cancel, abort, halt, nevermind, never mind, forget it");
        assert_eq!(shown.wait_text, "wait, pause, hold on, hang on, hold up, one second, one sec");
        assert!(shown.notes.is_empty());
        assert_eq!(
            host.patches.borrow().clone(),
            [json!({"desktopControl": {
                "stopWords": ["stop", "cancel", "abort", "halt", "nevermind", "never mind", "forget it"],
                "waitWords": ["wait", "pause", "hold on", "hang on", "hold up", "one second", "one sec"]
            }})]
        );
        assert!(words_are_default(&f.list("desktopControl.stopWords"), &f.list("desktopControl.waitWords")));
    }

    #[test]
    fn a_word_added_to_the_stop_field_is_cleaned_and_sent_once() {
        let (host, mut f) = fake(defaults());
        let shown = commit_words(&mut f, &host, "Stop, Cancel, abort, HALT!, nevermind, never mind, forget it, End it!", &words_text(&default_wait_words()));
        assert_eq!(shown.stop_text, "stop, cancel, abort, halt, nevermind, never mind, forget it, end it");
        assert_eq!(host.patches.borrow().len(), 1);
        assert_eq!(host.patches.borrow()[0]["desktopControl"]["stopWords"][7], "end it");
        // The same words again change nothing, so nothing is sent.
        commit_words(&mut f, &host, &shown.stop_text, &shown.wait_text);
        assert_eq!(host.patches.borrow().len(), 1);
    }

    #[test]
    fn the_fields_go_through_the_macs_checks_and_say_what_they_left_out() {
        let parsed = parse_words("Stop, stop., it, please and, a b c d e, hold on please");
        assert_eq!(parsed.words, ["stop", "hold on"], "a repeat and a bare pointer are left out, politeness is dropped");
        assert_eq!(
            parsed.notes,
            [
                "\u{2018}it\u{2019} only points at something, so it is left out.",
                "\u{2018}please and\u{2019} only points at something, so it is left out.",
                "\u{2018}a b c d e\u{2019} is longer than 4 words, so it is left out.",
            ]
        );
        let long = "x".repeat(31);
        assert_eq!(parse_words(&long).notes, ["\u{2018}xxxxxxxxxxxx\u{2026}\u{2019} is longer than 30 characters, so it is left out."]);
        let many = (1..=22).map(|n| format!("word{n}")).collect::<Vec<_>>().join(", ");
        let kept = parse_words(&many);
        assert_eq!(kept.words.len(), 20);
        assert_eq!(kept.notes, ["A list keeps 20 entries; 2 were left out."]);
        assert_eq!(parse_words(&(1..=21).map(|n| format!("w{n}")).collect::<Vec<_>>().join(",")).notes, ["A list keeps 20 entries; 1 was left out."]);
        let both = resolve_words("stop, halt", "wait, halt");
        assert_eq!((both.stop, both.wait), (vec!["stop".to_string(), "halt".to_string()], vec!["wait".to_string()]));
        assert_eq!(both.notes, ["\u{2018}halt\u{2019} is in both lists; it counts as a stop word."]);
        assert!(resolve_words("", "").stop.is_empty(), "an empty list turns that interrupt off");
    }

    #[test]
    fn an_empty_field_is_sent_as_an_empty_list() {
        let (host, mut f) = fake(defaults());
        let shown = commit_words(&mut f, &host, "", &words_text(&default_wait_words()));
        assert_eq!(shown.stop_text, "");
        assert_eq!(host.patches.borrow()[0]["desktopControl"]["stopWords"], json!([]));
    }

    #[test]
    fn speak_replies_is_off_by_default_and_the_switch_sends_the_key() {
        let (host, mut f) = fake(defaults());
        assert!(!f.bool("desktopControl.speakReplies"));
        assert!(toggle_speak_replies(&mut f, &host));
        assert_eq!(host.patches.borrow().clone(), [json!({"desktopControl": {"speakReplies": true}})]);
    }

    #[test]
    fn a_server_without_the_talking_settings_shows_the_too_old_line_and_no_controls() {
        let mut values = defaults();
        for key in ["talkDuringTask", "speakReplies", "stopWords", "waitWords"] {
            values["desktopControl"].as_object_mut().unwrap().remove(key);
        }
        let found = rows(&form(values.clone()), "");
        let speak = found.iter().find(|r| matches!(r, Row::SpeakReplies { .. })).unwrap();
        let words = found.iter().find(|r| matches!(r, Row::Words { .. })).unwrap();
        assert!(matches!(speak, Row::SpeakReplies { supported: false, .. }));
        assert!(matches!(words, Row::Words { supported: false, .. }));
        assert_eq!((speak.help(), words.help()), (None, None), "no footer under a row with no controls");
        assert_eq!((speak.label(), words.label()), ("Speak replies", "Talking to the helper"));
        let agent = Agent::new(Ok(()), Ok(Vec::new()));
        let model = load(values, &agent, "this computer", true);
        assert_eq!(*model.place(), Place::Ready, "the rest of the page still works");
        assert_eq!(
            model.talk_too_old_line(),
            "The server on this computer is too old to change the desktop agent from here. Update it, then open this page again."
        );
        assert!(talk_supported(&form(defaults())));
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
        assert_eq!(model.line().unwrap(), "The server is on Studio Mini, so the model, the voice and the words of the desktop agent are set there. To use the voice agent on this computer, turn it on below.");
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
        assert_eq!(crate::nav::NavItem::for_target(Target::DesktopAgent), None);
    }

    // MARK: Linux and Windows

    struct Windows(Status, Option<u32>);
    impl StatusSource for Windows {
        fn microphone(&self) -> Status {
            self.0
        }
        fn accessibility(&self) -> Status {
            Status::NotAllowed
        }
        fn screen_recording(&self) -> Status {
            Status::NotAllowed
        }
        fn windows_build(&self) -> Option<u32> {
            self.1
        }
    }

    #[test]
    fn the_linux_page_is_one_line_and_nothing_else() {
        assert_eq!(LINUX_LINE, "The desktop agent is not available on Linux.");
        let f = form(defaults());
        assert_eq!(rows_for(Platform::Linux, &f, ""), vec![Row::NotAvailable]);
        assert_eq!(Row::NotAvailable.label(), LINUX_LINE);
        assert_eq!(Row::NotAvailable.help(), None);
        assert!(permission_lines_for(Platform::Linux, &Windows(Status::NotAllowed, Some(100))).is_empty());
        assert!(rows_for(Platform::Windows, &f, "").len() > 1);
        assert!(SettingsTab::for_platform(Platform::Linux).contains(&SettingsTab::DesktopAgent));
    }

    #[test]
    fn linux_reads_no_setting_and_calls_no_route() {
        let host = FakePages::new();
        let agent = Agent::new(Ok(()), Ok(Vec::new()));
        let mut f = SettingsForm::new();
        let mut model = DesktopAgentModel::default();
        model.load_for(Platform::Linux, &mut f, &host, &agent, "this computer", true);
        assert_eq!(*model.place(), Place::NotAvailable);
        assert_eq!(model.line().as_deref(), Some(LINUX_LINE));
        assert_eq!(*agent.calls.borrow(), 0);
        assert!(!f.loaded(), "the settings were not read");
    }

    #[test]
    fn turning_a_switch_on_asks_macos_for_its_permissions_and_turning_it_off_asks_nothing() {
        assert_eq!(permission_asks("screenCapture.enabled", true), [Ask::Accessibility]);
        assert_eq!(permission_asks("screenCapture.ocr", true), [Ask::ScreenRecording]);
        assert_eq!(permission_asks("desktopControl.enabled", true), [Ask::Accessibility]);
        for key in ["screenCapture.enabled", "screenCapture.ocr", "desktopControl.enabled", "voice.enabled"] {
            assert!(permission_asks(key, false).is_empty());
        }
        assert!(permission_asks("voice.enabled", true).is_empty());
        assert_eq!(Notice::DesktopControlOff.asks(), permission_asks("desktopControl.enabled", true));
        assert!(Notice::VoiceOff.asks().is_empty());
    }

    #[test]
    fn a_permission_line_asks_for_its_own_permission_and_the_windows_lines_ask_for_none() {
        let mac = permission_lines(&Source(Status::NotAllowed, Status::NotAllowed, Status::NotAllowed));
        assert!(!mac.is_empty());
        for line in mac {
            let asks = Notice::Permission(line.clone()).asks();
            match line.text.split(':').next().unwrap() {
                "Accessibility" => assert_eq!(asks, [Ask::Accessibility]),
                "Screen Recording" => assert_eq!(asks, [Ask::ScreenRecording]),
                _ => assert!(asks.is_empty()),
            }
        }
        for line in permission_lines_for(Platform::Windows, &Windows(Status::NotAllowed, Some(18363))) {
            assert!(Notice::Permission(line).asks().is_empty());
        }
    }

    #[test]
    fn the_windows_lines_are_the_microphone_with_a_button_and_an_old_build_without_one() {
        let lines = permission_lines_for(Platform::Windows, &Windows(Status::NotAllowed, Some(19045)));
        assert_eq!(lines.len(), 1, "Accessibility and Screen Recording are never listed on Windows");
        assert_eq!(lines[0].text, "Microphone: not allowed");
        assert_eq!(lines[0].button, Some("Open Settings"));
        assert_eq!(lines[0].url, "ms-settings:privacy-microphone");

        let old = permission_lines_for(Platform::Windows, &Windows(Status::Allowed, Some(18363)));
        assert_eq!(old.len(), 1);
        assert_eq!(old[0].text, "The desktop agent needs Windows 10 version 2004 (build 19041) or later.");
        assert_eq!(old[0].button, None);
        assert_eq!(Notice::Permission(old[0].clone()).button(), None);

        assert!(permission_lines_for(Platform::Windows, &Windows(Status::Allowed, Some(19041))).is_empty());
        assert!(permission_lines_for(Platform::Windows, &Windows(Status::Unknown, None)).is_empty());
    }

    #[test]
    fn on_windows_desktop_control_off_and_the_voice_switch_off_keep_their_turn_on_buttons() {
        let mut values = defaults();
        values["desktopControl"]["enabled"] = json!(false);
        values["voice"]["enabled"] = json!(false);
        let list = notices(&form(values), &permission_lines_for(Platform::Windows, &Windows(Status::NotAllowed, Some(19045))));
        assert_eq!(list, [Notice::DesktopControlOff, Notice::VoiceOff]);
        assert_eq!(list[0].button(), Some(TURN_ON_DESKTOP));
        assert_eq!(list[1].button(), Some(TURN_ON_VOICE));
    }

    #[test]
    fn the_windows_footer_names_windows_keys_and_keeps_the_rest() {
        let windows = footer_for(Platform::Windows);
        assert!(!windows.contains("Mac's own keys") && !windows.contains("Spotlight"));
        assert!(!windows.contains("macOS") && !windows.contains("this Mac"), "no Mac wording on Windows: {windows}");
        assert!(windows.contains("so the Windows microphone indicator is on") && windows.contains("found on this computer with"));
        assert!(windows.ends_with("Win+S for search and Win+Tab for task view."));
        // Everything after the wake word sentence is the Mac's text but for the keys.
        assert_eq!(
            windows.split("which is downloaded").nth(1).and_then(|t| t.split("It can press").next()),
            crate::desktop_agent_voice::FOOTER.split("which is downloaded").nth(1).and_then(|t| t.split("It can press").next())
        );
        assert_eq!(footer_for(Platform::Mac), crate::desktop_agent_voice::FOOTER);
    }
}
