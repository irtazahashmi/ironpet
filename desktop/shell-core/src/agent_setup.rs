//! Settings, General: Claude Code, the built-in agent and the agent programs, as the Mac's General page has them, for a server on
//! this computer or another. `GET /v1/settings/agent-setup` answers one body for the three groups, and every button answers the same
//! body, so the page keeps one value and asks again once a second while a download or a sign-in runs. This module holds the body, the
//! words and the rule for polling. No GUI code.

use serde::Deserialize;

use crate::onboarding_shell::{computer, Place};
use crate::setup::Platform;

/// Why the groups are not shown.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AgentSetupError {
    /// 404 (a server older than this page) or 503 (a host that sets agents up in its own app).
    Unsupported(u16),
    Failed(String),
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct ClaudeInfo {
    /// `not_installed`, `installing`, `ready` or `failed`.
    #[serde(default)]
    pub state: String,
    #[serde(default)]
    pub phase: Option<String>,
    #[serde(default)]
    pub fraction: Option<f64>,
    #[serde(default)]
    pub detail: Option<String>,
    #[serde(default)]
    pub version: Option<String>,
    #[serde(default)]
    pub message: Option<String>,
    /// `managed`, `user` or `none`.
    #[serde(default)]
    pub source: String,
    #[serde(default)]
    pub path: Option<String>,
    /// The size of the download, as the server words it ("385 MB").
    #[serde(default)]
    pub size: Option<String>,
    /// `unknown`, `checking`, `signed_out`, `signing_in`, `signed_in` or `failed`.
    #[serde(default)]
    pub auth: String,
    #[serde(default)]
    pub account: Option<String>,
    #[serde(default)]
    pub auth_message: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct ProviderInfo {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub key_set: bool,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct ChatGptInfo {
    /// `signed_out`, `signing_in`, `signed_in` or `expired`.
    #[serde(default)]
    pub state: String,
    #[serde(default)]
    pub account: Option<String>,
    #[serde(default)]
    pub error: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct BuiltinInfo {
    #[serde(default)]
    pub state: String,
    #[serde(default)]
    pub phase: Option<String>,
    #[serde(default)]
    pub fraction: Option<f64>,
    #[serde(default)]
    pub detail: Option<String>,
    #[serde(default)]
    pub version: Option<String>,
    #[serde(default)]
    pub message: Option<String>,
    #[serde(default)]
    pub provider: String,
    #[serde(default)]
    pub providers: Vec<ProviderInfo>,
    /// `apiKey` or `chatgpt`.
    #[serde(default)]
    pub openai_auth: String,
    #[serde(default)]
    pub chatgpt: ChatGptInfo,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct ProgramRow {
    pub id: String,
    pub name: String,
    /// The command ironpet runs for an empty field, which the field shows as its placeholder.
    #[serde(default)]
    pub default: String,
    #[serde(default)]
    pub value: String,
    #[serde(default)]
    pub problem: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct AgentSetup {
    #[serde(default)]
    pub claude: ClaudeInfo,
    #[serde(default)]
    pub builtin: BuiltinInfo,
    #[serde(default)]
    pub programs: Vec<ProgramRow>,
    /// Only in the answer to a sign-in: the address to open in this computer's browser. Never kept.
    #[serde(default)]
    pub url: Option<String>,
    /// Only in the answer to a sign-in of a server on another computer: the relay the app posts the browser's return to.
    #[serde(default)]
    pub redirect_id: Option<String>,
    /// Only in the answer to the Claude sign-in of a server on another computer: the port and path Claude Code listens on, which
    /// the app listens on as well.
    #[serde(default)]
    pub port: Option<u16>,
    #[serde(default)]
    pub path: Option<String>,
    /// Only in the answer to the Claude sign-in: why the return cannot be relayed, and that the sign-in on the server was ended.
    #[serde(default)]
    pub relay_unavailable: Option<String>,
}

/// What a button asks the server to do.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SetupAction {
    ClaudeDownload,
    ClaudeCancelDownload,
    ClaudeSignIn,
    ClaudeCancelSignIn,
    ClaudeSignOut,
    ChatGptSignIn,
    ChatGptCancelSignIn,
    ChatGptSignOut,
    BuiltinDownload,
    /// `anthropic`, `openai` or `openrouter`.
    Provider(String),
    /// `apiKey` or `chatgpt`.
    OpenAiAuth(String),
    Program { id: String, program: String },
}

/// The calls the page makes. `PagesHost` has them, and a test answers them without a host.
pub trait AgentSetupApi {
    fn setup(&self) -> Result<AgentSetup, AgentSetupError>;
    fn act(&self, action: &SetupAction) -> Result<AgentSetup, AgentSetupError>;
}

/// The name of the server's computer in a sentence.
pub fn computer_name(platform: Platform, place: &Place) -> String {
    match place {
        Place::ThisComputer => computer(platform).into(),
        Place::Server(Some(name)) => name.clone(),
        Place::Server(None) => "the server you connected to".into(),
    }
}

/// Where the server keeps what it downloads.
fn folder(platform: Platform, place: &Place, leaf: &str) -> String {
    match (place, platform) {
        (Place::ThisComputer, Platform::Windows) => format!("%LOCALAPPDATA%\\IronPet\\agents\\{leaf}"),
        (Place::ThisComputer, _) => format!("~/.ironpet/agents/{leaf}"),
        (Place::Server(_), _) => format!("the data folder of {}", computer_name(platform, place)),
    }
}

/// The one line that stands in for the three groups on a server that cannot set agents up from here.
pub fn unsupported_text(status: u16, platform: Platform, place: &Place) -> String {
    let name = computer_name(platform, place);
    if status == 503 {
        format!("Agents are set up in the Settings of the ironpet Mac app on {name}.")
    } else {
        format!("{name} runs an older ironpet that cannot set up agents from here.")
    }
}

/// "Sign in on studio.", where a sign-in cannot be relayed to this computer's browser.
pub fn sign_in_elsewhere(platform: Platform, place: &Place) -> String {
    format!("Sign in on {}.", computer_name(platform, place))
}

/// A reason of the server or of this app as a sentence: "this computer could not listen on port 5000" becomes "This computer could
/// not listen on port 5000."
pub fn reason_text(reason: &str) -> String {
    let reason = reason.trim();
    let mut chars = reason.chars();
    let mut text: String = chars.next().map(|c| c.to_uppercase().chain(chars).collect()).unwrap_or_default();
    if !text.ends_with('.') {
        text.push('.');
    }
    text
}

pub fn percent(fraction: f64) -> i64 {
    (fraction.clamp(0.0, 1.0) * 100.0).round() as i64
}

/// What the status line of a download shows.
#[derive(Debug, Clone, PartialEq)]
pub enum Status {
    /// A progress bar, with `None` for a total that is not known yet, and the words under it.
    Progress { fraction: Option<f64>, text: String },
    Failed(String),
    Info(String),
}

fn progress_text(phase: &Option<String>, detail: &Option<String>) -> String {
    let phase = phase.clone().unwrap_or_default();
    match detail.as_deref().filter(|d| !d.is_empty()) {
        Some(detail) if phase.is_empty() => detail.to_string(),
        Some(detail) => format!("{phase}, {detail}"),
        None => phase,
    }
}

pub const CLAUDE_IDLE: &str = "Not downloaded. Use your Claude Pro, Max or Team subscription with no API key.";
pub const BUILTIN_IDLE: &str = "Not downloaded. Choose Built-in agent in the chat, or download it here.";

pub fn claude_status(c: &ClaudeInfo) -> Status {
    match c.state.as_str() {
        "installing" => Status::Progress { fraction: c.fraction, text: progress_text(&c.phase, &c.detail) },
        "failed" => Status::Failed(c.message.clone().unwrap_or_default()),
        "ready" => Status::Info(match c.source.as_str() {
            "user" => format!("Using your installed Claude Code ({}).", c.path.clone().unwrap_or_default()),
            _ => match c.version.as_deref().filter(|v| !v.is_empty()) {
                Some(version) => format!("Downloaded Claude Code {version}."),
                None => "Downloaded.".into(),
            },
        }),
        _ => Status::Info(CLAUDE_IDLE.into()),
    }
}

pub fn builtin_status(b: &BuiltinInfo) -> Status {
    match b.state.as_str() {
        "installing" => Status::Progress { fraction: b.fraction, text: progress_text(&b.phase, &b.detail) },
        "failed" => Status::Failed(b.message.clone().unwrap_or_default()),
        "ready" => Status::Info(match b.version.as_deref().filter(|v| !v.is_empty()) {
            Some(version) => format!("Downloaded, Pi {version}."),
            None => "Downloaded.".into(),
        }),
        _ => Status::Info(BUILTIN_IDLE.into()),
    }
}

/// The download button of a group.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DownloadButton {
    pub title: &'static str,
    pub enabled: bool,
    /// Cancel sits beside the button while a download of Claude Code runs. The built-in agent's download has none.
    pub cancel: bool,
}

/// Claude Code: Download Claude Code, Downloading… with Cancel, or Try again. Nothing once it is ready.
pub fn claude_button(c: &ClaudeInfo) -> Option<DownloadButton> {
    match c.state.as_str() {
        "ready" => None,
        "installing" => Some(DownloadButton { title: "Downloading\u{2026}", enabled: false, cancel: true }),
        "failed" => Some(DownloadButton { title: "Try again", enabled: true, cancel: false }),
        _ => Some(DownloadButton { title: "Download Claude Code", enabled: true, cancel: false }),
    }
}

/// The size of the download, shown beside the button before anything downloads.
pub fn claude_size(c: &ClaudeInfo) -> Option<String> {
    if c.state == "not_installed" { c.size.clone().filter(|s| !s.is_empty()) } else { None }
}

/// Built-in agent: Download, Downloading…, Try again, or a disabled Downloaded.
pub fn builtin_button(b: &BuiltinInfo) -> DownloadButton {
    match b.state.as_str() {
        "ready" => DownloadButton { title: "Downloaded", enabled: false, cancel: false },
        "installing" => DownloadButton { title: "Downloading\u{2026}", enabled: false, cancel: false },
        "failed" => DownloadButton { title: "Try again", enabled: true, cancel: false },
        _ => DownloadButton { title: "Download", enabled: true, cancel: false },
    }
}

/// What the "Claude account" line holds, as the Mac's sign-in controls have it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AuthRow {
    Checking(&'static str),
    /// The sign-in runs on the server's computer, which opens its own browser. Cancel stops it.
    SigningIn(&'static str),
    SignedIn { account: String },
    /// A failure or a signed-out account. `button` is the title of the sign-in button, or `None` where the sign-in has to be started
    /// on the server's computer (`elsewhere` holds the line that says so, and `message` the reason).
    SignedOut { message: Option<String>, button: Option<&'static str>, elsewhere: Option<String> },
}

/// The account line, once Claude Code is there. `unavailable` is the reason the last sign-in could not be relayed to this computer's
/// browser (the server ended it), which takes the button away: the row says where to sign in instead.
pub fn claude_auth(c: &ClaudeInfo, platform: Platform, place: &Place, unavailable: Option<&str>) -> AuthRow {
    match c.auth.as_str() {
        "checking" => AuthRow::Checking("Checking Claude sign-in\u{2026}"),
        "signing_in" => AuthRow::SigningIn("Finish signing in to Claude in your browser\u{2026}"),
        "signed_in" => AuthRow::SignedIn { account: c.account.clone().unwrap_or_else(|| "Signed in".into()) },
        _ if unavailable.is_some() => AuthRow::SignedOut {
            message: unavailable.map(reason_text),
            button: None,
            elsewhere: Some(sign_in_elsewhere(platform, place)),
        },
        "failed" => AuthRow::SignedOut { message: Some(c.auth_message.clone().unwrap_or_default()), button: Some("Try again"), elsewhere: None },
        _ => AuthRow::SignedOut { message: None, button: Some("Sign in with Claude"), elsewhere: None },
    }
}

/// What the ChatGPT account line holds.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ChatGptRow {
    SigningIn(&'static str),
    SignedIn { account: String },
    /// The sign-in expired: the text in red, and Sign in again beside Sign out.
    Expired { text: String, button: &'static str },
    SignedOut { error: Option<String>, button: &'static str },
}

pub fn chatgpt_row(g: &ChatGptInfo) -> ChatGptRow {
    match g.state.as_str() {
        "signing_in" => ChatGptRow::SigningIn("Finish signing in to ChatGPT in your browser\u{2026}"),
        "signed_in" => ChatGptRow::SignedIn { account: g.account.clone().unwrap_or_else(|| "your ChatGPT account".into()) },
        "expired" => {
            let detail = g.error.clone().filter(|e| !e.is_empty()).unwrap_or_else(|| "Your ChatGPT sign-in expired. Sign in again.".into());
            ChatGptRow::Expired {
                text: match g.account.as_deref().filter(|a| !a.is_empty()) {
                    Some(account) => format!("{account}: {detail}"),
                    None => detail,
                },
                button: "Sign in again",
            }
        }
        _ => ChatGptRow::SignedOut { error: g.error.clone().filter(|e| !e.is_empty()), button: "Sign in with ChatGPT" },
    }
}

/// The choice under "OpenAI authentication", as the Mac's segmented control.
pub const OPENAI_AUTH_CHOICES: [(&str, &str); 2] = [("apiKey", "Paste API key"), ("chatgpt", "Sign in with ChatGPT")];

/// The saved-key feature a provider reads its key from (`APIKeyUse`) and the label of its picker.
pub fn key_feature(provider: &str) -> Option<(&'static str, &'static str)> {
    match provider {
        "anthropic" => Some(("builtinAnthropic", "Anthropic API key")),
        "openai" => Some(("builtinOpenAI", "OpenAI API key")),
        "openrouter" => Some(("builtinOpenRouter", "OpenRouter API key")),
        _ => None,
    }
}

pub const ANTHROPIC_CREDITS_NOTE: &str = "Claude Max and Ultra plans include monthly API credits that pay for calls made with a Console API key.";
pub const ANTHROPIC_KEYS_URL: &str = "https://platform.claude.com/settings/keys";

/// Whether the ChatGPT account replaces the key picker.
pub fn uses_chatgpt(b: &BuiltinInfo) -> bool {
    b.provider == "openai" && b.openai_auth == "chatgpt"
}

pub fn claude_footer(platform: Platform, place: &Place) -> String {
    let name = computer_name(platform, place);
    let sign_in = match place {
        Place::ThisComputer => "Sign-in happens in your browser through claude.ai; ironpet never sees or stores your credentials.".to_string(),
        Place::Server(_) => format!("Sign-in goes through claude.ai and Claude Code on {name}; ironpet never sees or stores your credentials."),
    };
    format!(
        "Use a Claude Pro, Max or Team subscription (the same account as Claude Desktop) without an API key. If Claude Code is not installed on {name}, ironpet downloads Anthropic's official binary from downloads.claude.ai, verifies its SHA-256 checksum and keeps it in {}. {sign_in}",
        folder(platform, place, "claude")
    )
}

pub fn builtin_footer(platform: Platform, place: &Place) -> String {
    let name = computer_name(platform, place);
    format!(
        "For a computer with no coding agent. ironpet downloads Pi on {name} and runs it with its own settings and sessions, apart from any Pi you installed. API keys and ChatGPT OAuth tokens live only in the secret store of {name}, never in a file, and reach Pi through an environment variable when a chat starts."
    )
}

pub fn programs_footer(platform: Platform, place: &Place) -> String {
    format!(
        "The program ironpet runs for each agent. Leave a field empty to use the default, shown as the placeholder. Enter a command name on the login-shell PATH of {} or an absolute path. New chats use the change; running chats keep their program.",
        computer_name(platform, place)
    )
}

pub fn no_agents_text(platform: Platform, place: &Place) -> String {
    format!("No coding agents were found on {}.", computer_name(platform, place))
}

/// What the page holds: nothing yet, the one line of a server that cannot do this, or the body.
#[derive(Debug, Clone, Default, PartialEq)]
pub enum Phase {
    #[default]
    Loading,
    Unsupported(u16),
    Loaded(Box<AgentSetup>),
}

#[derive(Debug, Clone, Default)]
pub struct AgentSetupModel {
    pub phase: Phase,
    /// The last failure of a call, in the host's words. The state stays as it was.
    pub error: Option<String>,
    /// An address to open in this computer's browser. The page takes it once and does not keep it.
    open_url: Option<String>,
    /// Why the last Claude sign-in could not be relayed to this computer, until a sign-in starts or finishes. The row shows it.
    pub claude_unavailable: Option<String>,
}

impl AgentSetupModel {
    /// A model that shows `phase`, for previews and tests.
    pub fn with_phase(phase: Phase) -> Self {
        Self { phase, ..Self::default() }
    }

    pub fn loaded(&self) -> Option<&AgentSetup> {
        match &self.phase {
            Phase::Loaded(setup) => Some(setup),
            _ => None,
        }
    }

    fn take(&mut self, answer: Result<AgentSetup, AgentSetupError>) {
        match answer {
            Ok(mut setup) => {
                if let Some(url) = setup.url.take() {
                    self.open_url = Some(url);
                }
                if let Some(reason) = setup.relay_unavailable.take() {
                    self.claude_unavailable = Some(reason);
                } else if matches!(setup.claude.auth.as_str(), "signing_in" | "signed_in") {
                    self.claude_unavailable = None;
                }
                self.phase = Phase::Loaded(Box::new(setup));
                self.error = None;
            }
            Err(AgentSetupError::Unsupported(status)) => {
                self.phase = Phase::Unsupported(status);
                self.error = None;
            }
            Err(AgentSetupError::Failed(message)) => self.error = Some(message),
        }
    }

    /// Reads the state. Also the poll: a failed read keeps what the page shows.
    pub fn load(&mut self, host: &(impl AgentSetupApi + ?Sized)) {
        let answer = host.setup();
        self.take(answer);
    }

    pub fn run(&mut self, host: &(impl AgentSetupApi + ?Sized), action: &SetupAction) {
        let answer = host.act(action);
        self.take(answer);
    }

    /// The address a ChatGPT sign-in asked the page to open. It is handed out once.
    pub fn take_open_url(&mut self) -> Option<String> {
        self.open_url.take()
    }

    /// Whether something runs on the server that the page must watch: a download, or a sign-in that waits for a browser.
    pub fn busy(&self) -> bool {
        let Some(s) = self.loaded() else { return false };
        s.claude.state == "installing"
            || matches!(s.claude.auth.as_str(), "checking" | "signing_in")
            || s.builtin.state == "installing"
            || s.builtin.chatgpt.state == "signing_in"
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;

    use super::*;

    const BODY: &str = r#"{
        "claude": {"state": "installing", "phase": "Downloading Claude Code", "fraction": 0.25, "detail": "100 MB of 400 MB", "source": "none", "auth": "signed_out"},
        "builtin": {"state": "ready", "version": "0.5.1", "provider": "openai", "providers": [{"id":"anthropic","name":"Anthropic","key_set":false},{"id":"openai","name":"OpenAI","key_set":true}],
                    "openai_auth": "chatgpt", "chatgpt": {"state": "signed_in", "account": "ada@example.test"}},
        "programs": [{"id": "codex", "name": "Codex", "default": "codex", "value": "/nope/codex", "problem": "\"/nope/codex\" is not an executable. Chats with Codex will fail until you fix or clear it."}]
    }"#;

    fn parse(body: &str) -> AgentSetup {
        serde_json::from_str(body).unwrap()
    }

    fn claude(state: &str) -> ClaudeInfo {
        ClaudeInfo { state: state.into(), source: "none".into(), auth: "signed_out".into(), ..Default::default() }
    }

    /// Answers from a script: each `act` takes the next body, and the calls are kept.
    struct Fake {
        answers: RefCell<Vec<Result<AgentSetup, AgentSetupError>>>,
        calls: RefCell<Vec<String>>,
    }

    impl Fake {
        fn new(answers: Vec<Result<AgentSetup, AgentSetupError>>) -> Self {
            Self { answers: RefCell::new(answers), calls: RefCell::new(Vec::new()) }
        }
        fn next(&self) -> Result<AgentSetup, AgentSetupError> {
            let mut answers = self.answers.borrow_mut();
            if answers.len() > 1 { answers.remove(0) } else { answers[0].clone() }
        }
    }

    impl AgentSetupApi for Fake {
        fn setup(&self) -> Result<AgentSetup, AgentSetupError> {
            self.calls.borrow_mut().push("setup".into());
            self.next()
        }
        fn act(&self, action: &SetupAction) -> Result<AgentSetup, AgentSetupError> {
            self.calls.borrow_mut().push(format!("{action:?}"));
            self.next()
        }
    }

    #[test]
    fn the_body_of_the_route_parses_into_the_three_groups() {
        let setup = parse(BODY);
        assert_eq!(setup.claude.state, "installing");
        assert_eq!(setup.claude.fraction, Some(0.25));
        assert_eq!(setup.builtin.providers.len(), 2);
        assert!(setup.builtin.providers[1].key_set);
        assert_eq!(setup.builtin.chatgpt.account.as_deref(), Some("ada@example.test"));
        assert_eq!(setup.programs[0].default, "codex");
        assert!(setup.programs[0].problem.as_deref().unwrap().contains("is not an executable"));
        assert_eq!(setup.url, None);
        // A body with only some of the fields still parses, so a newer server may add and an older one may leave out.
        let bare: AgentSetup = serde_json::from_str("{}").unwrap();
        assert_eq!(bare, AgentSetup::default());
    }

    // S1
    #[test]
    fn a_poll_that_moves_from_installing_to_ready_changes_the_rows_without_a_reload() {
        let installing = parse(BODY);
        let mut ready = installing.clone();
        ready.claude = ClaudeInfo { state: "ready".into(), version: Some("2.1.400".into()), source: "managed".into(), auth: "signed_out".into(), ..Default::default() };
        let host = Fake::new(vec![Ok(installing), Ok(ready)]);
        let mut model = AgentSetupModel::default();
        model.load(&host);
        let c = &model.loaded().unwrap().claude;
        assert_eq!(claude_status(c), Status::Progress { fraction: Some(0.25), text: "Downloading Claude Code, 100 MB of 400 MB".into() });
        assert_eq!(claude_button(c), Some(DownloadButton { title: "Downloading\u{2026}", enabled: false, cancel: true }));
        assert!(model.busy(), "a download is watched");
        model.load(&host);
        let c = &model.loaded().unwrap().claude;
        assert_eq!(claude_status(c), Status::Info("Downloaded Claude Code 2.1.400.".into()));
        assert_eq!(claude_button(c), None, "nothing to download once it is ready");
        assert!(matches!(claude_auth(c, Platform::Mac, &Place::ThisComputer, None), AuthRow::SignedOut { button: Some("Sign in with Claude"), .. }));
        assert!(!model.busy(), "the poll stops");
    }

    // S2
    #[test]
    fn a_failed_download_shows_the_reason_and_try_again() {
        let mut c = claude("failed");
        c.message = Some("The download did not match its published checksum.".into());
        assert_eq!(claude_status(&c), Status::Failed("The download did not match its published checksum.".into()));
        assert_eq!(claude_button(&c), Some(DownloadButton { title: "Try again", enabled: true, cancel: false }));
        assert_eq!(claude_button(&claude("not_installed")), Some(DownloadButton { title: "Download Claude Code", enabled: true, cancel: false }));
        assert_eq!(claude_status(&claude("not_installed")), Status::Info(CLAUDE_IDLE.into()));
        let mut idle = claude("not_installed");
        idle.size = Some("385 MB".into());
        assert_eq!(claude_size(&idle).as_deref(), Some("385 MB"));
        assert_eq!(claude_size(&claude("installing")), None);
    }

    #[test]
    fn a_download_without_a_known_total_has_no_fraction_and_a_ready_user_install_names_its_path() {
        let mut c = claude("installing");
        c.phase = Some("Looking up Claude Code".into());
        assert_eq!(claude_status(&c), Status::Progress { fraction: None, text: "Looking up Claude Code".into() });
        let mut user = claude("ready");
        user.source = "user".into();
        user.path = Some("/usr/local/bin/claude".into());
        assert_eq!(claude_status(&user), Status::Info("Using your installed Claude Code (/usr/local/bin/claude).".into()));
    }

    // S3
    #[test]
    fn the_account_line_follows_the_sign_in_states_of_the_mac() {
        let mut c = claude("ready");
        let place = Place::ThisComputer;
        let row = |c: &ClaudeInfo| claude_auth(c, Platform::Mac, &place, None);
        c.auth = "checking".into();
        assert_eq!(row(&c), AuthRow::Checking("Checking Claude sign-in\u{2026}"));
        c.auth = "signing_in".into();
        assert_eq!(row(&c), AuthRow::SigningIn("Finish signing in to Claude in your browser\u{2026}"));
        c.auth = "signed_in".into();
        c.account = Some("Claude Pro (ada@example.test)".into());
        assert_eq!(row(&c), AuthRow::SignedIn { account: "Claude Pro (ada@example.test)".into() });
        c.auth = "failed".into();
        c.auth_message = Some("Sign-in was not finished.".into());
        assert_eq!(row(&c), AuthRow::SignedOut { message: Some("Sign-in was not finished.".into()), button: Some("Try again"), elsewhere: None });
        c.auth = "unknown".into();
        assert_eq!(row(&c), AuthRow::SignedOut { message: None, button: Some("Sign in with Claude"), elsewhere: None });
    }

    #[test]
    fn a_sign_in_started_here_is_busy_until_the_account_shows() {
        let mut signing = parse(BODY);
        signing.claude = ClaudeInfo { state: "ready".into(), source: "user".into(), auth: "signing_in".into(), ..Default::default() };
        signing.builtin.state = "ready".into();
        let mut done = signing.clone();
        done.claude.auth = "signed_in".into();
        done.claude.account = Some("Claude Pro".into());
        let host = Fake::new(vec![Ok(signing), Ok(done)]);
        let mut model = AgentSetupModel::default();
        model.run(&host, &SetupAction::ClaudeSignIn);
        assert!(model.busy());
        model.load(&host);
        assert!(!model.busy());
        assert_eq!(host.calls.borrow().as_slice(), ["ClaudeSignIn", "setup"]);
    }

    // S4
    #[test]
    fn the_key_picker_is_the_one_of_the_chosen_provider() {
        assert_eq!(key_feature("anthropic"), Some(("builtinAnthropic", "Anthropic API key")));
        assert_eq!(key_feature("openai"), Some(("builtinOpenAI", "OpenAI API key")));
        assert_eq!(key_feature("openrouter"), Some(("builtinOpenRouter", "OpenRouter API key")));
        assert_eq!(key_feature("nothing"), None);
    }

    // S5
    #[test]
    fn only_openai_offers_the_method_and_chatgpt_replaces_the_key_picker() {
        let mut b = parse(BODY).builtin;
        assert!(uses_chatgpt(&b));
        b.openai_auth = "apiKey".into();
        assert!(!uses_chatgpt(&b));
        // Another provider never shows the ChatGPT account, whatever method is saved.
        b.provider = "openrouter".into();
        b.openai_auth = "chatgpt".into();
        assert!(!uses_chatgpt(&b));
        assert_eq!(OPENAI_AUTH_CHOICES.map(|(_, title)| title), ["Paste API key", "Sign in with ChatGPT"]);
    }

    #[test]
    fn the_chatgpt_row_follows_the_states_of_the_mac() {
        let row = |state: &str, account: Option<&str>, error: Option<&str>| {
            chatgpt_row(&ChatGptInfo { state: state.into(), account: account.map(Into::into), error: error.map(Into::into) })
        };
        assert_eq!(row("signing_in", None, None), ChatGptRow::SigningIn("Finish signing in to ChatGPT in your browser\u{2026}"));
        assert_eq!(row("signed_in", Some("ada@example.test"), None), ChatGptRow::SignedIn { account: "ada@example.test".into() });
        assert_eq!(
            row("expired", Some("ada@example.test"), Some("Your ChatGPT sign-in expired or was rejected. Sign in again.")),
            ChatGptRow::Expired { text: "ada@example.test: Your ChatGPT sign-in expired or was rejected. Sign in again.".into(), button: "Sign in again" }
        );
        assert_eq!(row("signed_out", None, Some("Port 1455 is in use.")), ChatGptRow::SignedOut { error: Some("Port 1455 is in use.".into()), button: "Sign in with ChatGPT" });
    }

    #[test]
    fn the_address_of_a_chatgpt_sign_in_is_handed_out_once() {
        let mut answer = parse(BODY);
        answer.builtin.chatgpt.state = "signing_in".into();
        answer.url = Some("https://auth.openai.com/oauth/authorize?state=x".into());
        let host = Fake::new(vec![Ok(answer)]);
        let mut model = AgentSetupModel::default();
        model.run(&host, &SetupAction::ChatGptSignIn);
        assert_eq!(model.take_open_url().as_deref(), Some("https://auth.openai.com/oauth/authorize?state=x"));
        assert_eq!(model.take_open_url(), None, "the page does not keep it");
        assert_eq!(model.loaded().unwrap().url, None);
        assert!(model.busy());
    }

    // S6, S7
    #[test]
    fn a_program_shows_its_default_as_the_placeholder_and_its_warning() {
        let programs = parse(BODY).programs;
        assert_eq!(programs[0].default, "codex");
        assert_eq!(programs[0].value, "/nope/codex");
        let cleared = ProgramRow { value: String::new(), problem: None, ..programs[0].clone() };
        assert_eq!(cleared.value, "", "an emptied field shows the default, the placeholder");
        assert_eq!(cleared.default, "codex");
        assert!(programs_footer(Platform::Mac, &Place::ThisComputer).contains("running chats keep their program"));
    }

    #[test]
    fn saving_a_program_asks_the_server_and_takes_its_answer() {
        let mut answer = parse(BODY);
        answer.programs[0].value = String::new();
        answer.programs[0].problem = None;
        let host = Fake::new(vec![Ok(answer)]);
        let mut model = AgentSetupModel::default();
        model.run(&host, &SetupAction::Program { id: "codex".into(), program: String::new() });
        assert_eq!(host.calls.borrow().as_slice(), ["Program { id: \"codex\", program: \"\" }"]);
        assert_eq!(model.loaded().unwrap().programs[0].problem, None);
    }

    // S8
    #[test]
    fn the_texts_name_the_computer_of_the_server() {
        let studio = Place::of(false, "studio");
        let here = Place::of(true, "studio");
        assert_eq!(sign_in_elsewhere(Platform::Windows, &studio), "Sign in on studio.");
        assert!(claude_footer(Platform::Windows, &studio).contains("on studio"));
        assert!(claude_footer(Platform::Windows, &studio).contains("the data folder of studio"));
        assert!(builtin_footer(Platform::Windows, &studio).contains("the secret store of studio"));
        assert!(programs_footer(Platform::Windows, &studio).contains("PATH of studio"));
        assert!(claude_footer(Platform::Mac, &here).contains("~/.ironpet/agents/claude"));
        assert!(claude_footer(Platform::Windows, &here).contains("%LOCALAPPDATA%\\IronPet\\agents\\claude"));
        assert!(builtin_footer(Platform::Mac, &here).contains("the secret store of this Mac"));
        assert_eq!(no_agents_text(Platform::Linux, &here), "No coding agents were found on this PC.");
        // An address is not a name.
        assert_eq!(sign_in_elsewhere(Platform::Mac, &Place::of(false, "https://10.0.0.7:7345")), "Sign in on the server you connected to.");
    }

    #[test]
    fn a_server_elsewhere_shows_the_buttons_and_only_a_reason_takes_the_sign_in_button_away() {
        let studio = Place::of(false, "studio");
        let mut c = claude("ready");
        c.auth = "signed_out".into();
        assert_eq!(claude_auth(&c, Platform::Mac, &studio, None), AuthRow::SignedOut { message: None, button: Some("Sign in with Claude"), elsewhere: None });
        let reason = "Claude Code returns this sign-in to its own page, not to a loopback address that can be passed on";
        assert_eq!(
            claude_auth(&c, Platform::Mac, &studio, Some(reason)),
            AuthRow::SignedOut {
                message: Some("Claude Code returns this sign-in to its own page, not to a loopback address that can be passed on.".into()),
                button: None,
                elsewhere: Some("Sign in on studio.".into())
            }
        );
        // A sign-in that waits or finished shows its own state.
        c.auth = "signing_in".into();
        assert!(matches!(claude_auth(&c, Platform::Mac, &studio, Some(reason)), AuthRow::SigningIn(_)));
        c.auth = "signed_in".into();
        c.account = Some("Claude Pro".into());
        assert!(matches!(claude_auth(&c, Platform::Mac, &studio, Some(reason)), AuthRow::SignedIn { .. }));
        assert_eq!(reason_text("this computer could not listen on port 5000"), "This computer could not listen on port 5000.");
    }

    #[test]
    fn the_reason_of_a_sign_in_that_cannot_be_relayed_stays_until_a_sign_in_starts() {
        let mut ended = parse(BODY);
        ended.relay_unavailable = Some("Claude Code gave no sign-in address that can be passed on".into());
        let poll = parse(BODY);
        let mut signing = parse(BODY);
        signing.claude.auth = "signing_in".into();
        let host = Fake::new(vec![Ok(ended), Ok(poll), Ok(signing)]);
        let mut model = AgentSetupModel::default();
        model.run(&host, &SetupAction::ClaudeSignIn);
        assert_eq!(model.claude_unavailable.as_deref(), Some("Claude Code gave no sign-in address that can be passed on"));
        assert_eq!(model.loaded().unwrap().relay_unavailable, None, "the answer does not keep it");
        model.load(&host);
        assert!(model.claude_unavailable.is_some(), "a poll does not clear it");
        model.run(&host, &SetupAction::ClaudeSignIn);
        assert_eq!(model.claude_unavailable, None, "a sign-in that starts clears it");
    }

    // S10
    #[test]
    fn an_older_server_and_a_mac_app_give_one_line_and_no_buttons() {
        for (status, text) in [
            (404, "studio runs an older ironpet that cannot set up agents from here."),
            (503, "Agents are set up in the Settings of the ironpet Mac app on studio."),
        ] {
            let host = Fake::new(vec![Err(AgentSetupError::Unsupported(status))]);
            let mut model = AgentSetupModel::default();
            model.load(&host);
            assert_eq!(model.phase, Phase::Unsupported(status));
            assert_eq!(unsupported_text(status, Platform::Mac, &Place::of(false, "studio")), text);
            assert!(model.loaded().is_none(), "no group, so no button");
            assert!(!model.busy());
        }
    }

    #[test]
    fn a_failed_read_keeps_what_the_page_shows() {
        let host = Fake::new(vec![Ok(parse(BODY)), Err(AgentSetupError::Failed("The connection was refused.".into()))]);
        let mut model = AgentSetupModel::default();
        model.load(&host);
        model.load(&host);
        assert!(model.loaded().is_some());
        assert_eq!(model.error.as_deref(), Some("The connection was refused."));
        // A good answer clears it.
        let good = Fake::new(vec![Ok(parse(BODY))]);
        model.load(&good);
        assert_eq!(model.error, None);
    }

    #[test]
    fn the_built_in_agent_button_and_status_follow_the_mac() {
        let mut b = BuiltinInfo { state: "not_installed".into(), ..Default::default() };
        assert_eq!(builtin_status(&b), Status::Info(BUILTIN_IDLE.into()));
        assert_eq!(builtin_button(&b), DownloadButton { title: "Download", enabled: true, cancel: false });
        b.state = "installing".into();
        b.phase = Some("Downloading the built-in agent".into());
        b.fraction = Some(0.4);
        b.detail = Some("20 MB of 50 MB".into());
        assert_eq!(builtin_status(&b), Status::Progress { fraction: Some(0.4), text: "Downloading the built-in agent, 20 MB of 50 MB".into() });
        assert_eq!(builtin_button(&b), DownloadButton { title: "Downloading\u{2026}", enabled: false, cancel: false });
        b.state = "ready".into();
        b.version = Some("0.5.1".into());
        assert_eq!(builtin_status(&b), Status::Info("Downloaded, Pi 0.5.1.".into()));
        assert_eq!(builtin_button(&b), DownloadButton { title: "Downloaded", enabled: false, cancel: false });
        b.state = "failed".into();
        b.message = Some("GitHub did not answer.".into());
        assert_eq!(builtin_status(&b), Status::Failed("GitHub did not answer.".into()));
        assert_eq!(builtin_button(&b).title, "Try again");
    }
}
