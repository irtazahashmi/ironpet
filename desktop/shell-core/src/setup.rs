//! The first-run screens (choose an agent, sign in, apps, voice, screen, about you, choose a pet) and the Settings screen. Both read and change the host through the
//! `HostSetup` calls, so a test drives them against a fake host.

use std::collections::{BTreeMap, BTreeSet};

use crate::client::Client;
use crate::connections::ConnectionsModel;
use crate::desktop_settings::SettingsStore;
use crate::hotkey::{Hotkey, DEFAULT_HOTKEY};
use crate::models::{AgentChoice, AgentOptions, PetChoice, RuntimeOffer};
use crate::onboarding_steps::{AboutYou, ScreenChoices, VoiceChoice};
use crate::pairing::PairingStore;
use crate::settings_form::SettingsForm;

/// What the setup screens ask of the host. `Client` is the real one.
pub trait HostSetup {
    fn agent_options(&self) -> Result<AgentOptions, String>;
    fn set_agent(&self, id: &str) -> Result<(), String>;
    fn pets(&self) -> Result<Vec<PetChoice>, String>;
    fn select_pet(&self, id: &str) -> Result<(), String>;
    fn unpair(&self) -> Result<(), String>;
    fn install_runtime(&self) -> Result<(), String>;
    /// Asks the chat's agent to draw a new pet from a description. The agent works in the background.
    fn create_pet(&self, _description: &str) -> Result<(), String> {
        Err("This host cannot draw a pet from here.".into())
    }
}

impl HostSetup for Client {
    fn agent_options(&self) -> Result<AgentOptions, String> {
        Client::agent_options(self).map_err(|e| e.to_string())
    }
    fn set_agent(&self, id: &str) -> Result<(), String> {
        Client::set_agent(self, id).map_err(|e| e.to_string())
    }
    fn pets(&self) -> Result<Vec<PetChoice>, String> {
        Client::pets(self).map_err(|e| e.to_string())
    }
    fn select_pet(&self, id: &str) -> Result<(), String> {
        Client::select_pet(self, id).map_err(|e| e.to_string())
    }
    fn unpair(&self) -> Result<(), String> {
        Client::unpair(self).map_err(|e| e.to_string())
    }
    fn install_runtime(&self) -> Result<(), String> {
        Client::install_runtime(self).map_err(|e| e.to_string())
    }
    fn create_pet(&self, description: &str) -> Result<(), String> {
        let text = format!("Create a new ironpet pet with your ironpet-pets skill: {description}");
        Client::send_message(self, &text, &fresh_message_id(), &[])
            .map(|_| ())
            .map_err(|e| e.to_string())
    }
}

/// A random id in the shape of a UUID, for a message the first-run screen sends.
fn fresh_message_id() -> String {
    use std::hash::{BuildHasher, Hasher};
    let mut bytes = [0u8; 16];
    for chunk in bytes.chunks_mut(8) {
        let mut hasher = std::collections::hash_map::RandomState::new().build_hasher();
        hasher.write_u128(std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_nanos()));
        chunk.copy_from_slice(&hasher.finish().to_le_bytes());
    }
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    let hex: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
    format!("{}-{}-{}-{}-{}", &hex[0..8], &hex[8..12], &hex[12..16], &hex[16..20], &hex[20..32])
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Platform {
    Windows,
    Mac,
    Linux,
}

impl Platform {
    pub fn current() -> Self {
        if cfg!(windows) {
            Self::Windows
        } else if cfg!(target_os = "macos") {
            Self::Mac
        } else {
            Self::Linux
        }
    }

    fn terminal(self) -> &'static str {
        match self {
            Self::Windows => "PowerShell",
            Self::Mac => "Terminal",
            Self::Linux => "a terminal",
        }
    }
}

/// How far the host's agent is along.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AgentState {
    /// The CLI is on the host's PATH. Whether it is signed in is not known until it answers a message.
    Found,
    /// The host reported that the agent asked for a sign-in.
    NeedsSignIn,
    /// The agent answered a message in this chat.
    SignedIn,
}

impl AgentState {
    pub fn label(self) -> &'static str {
        match self {
            Self::Found => "Found",
            Self::NeedsSignIn => "Needs sign-in",
            Self::SignedIn => "Signed in",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AgentRow {
    pub id: String,
    pub name: String,
    pub state: AgentState,
    pub current: bool,
}

/// The rows for the agents the host found, with the state of each as far as the host reports it.
pub fn agent_rows(options: &AgentOptions) -> Vec<AgentRow> {
    options
        .installed
        .iter()
        .map(|agent| {
            let current = options.current.as_ref().is_some_and(|c| c.id == agent.id);
            let state = match (current, options.needs_sign_in(), options.has_answered) {
                (true, true, _) => AgentState::NeedsSignIn,
                (true, false, true) => AgentState::SignedIn,
                _ => AgentState::Found,
            };
            AgentRow {
                id: agent.id.clone(),
                name: agent.name.clone(),
                state,
                current,
            }
        })
        .collect()
}

/// The steps that sign an agent in on this machine. The sign-in is the agent's own, so the steps send the user to its CLI.
pub fn sign_in_steps(agent: &AgentChoice, platform: Platform) -> Vec<String> {
    let terminal = platform.terminal();
    let open = format!("Open {terminal} on this computer.");
    let finish = "Finish in the browser window it opens, then come back here.".to_string();
    match agent.id.as_str() {
        "claude" => vec![
            open,
            "Run `claude`.".into(),
            "Type `/login` and pick how you want to sign in.".into(),
            finish,
        ],
        "codex" => vec![open, "Run `codex login`.".into(), finish],
        "cursor" => vec![open, "Run `cursor-agent login`.".into(), finish],
        "gemini" => vec![
            open,
            "Run `gemini` and choose to sign in with Google.".into(),
            finish,
        ],
        _ => vec![
            open,
            format!("Start {} once and follow its sign-in prompt.", agent.name),
            finish,
        ],
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Step {
    Welcome,
    Agent,
    SignIn,
    Apps,
    Voice,
    Screen,
    AboutYou,
    Pet,
    Ready,
}

impl Step {
    /// The steps in the order the person sees them: the Mac's order (welcome, agent, apps, voice, screen, about you, pet, ready) with
    /// the agent's sign-in as its own step after the agent. The Mac's "open at login" step is not here, since this app starts with the
    /// system through its installer.
    pub const ALL: [Step; 9] = [
        Self::Welcome,
        Self::Agent,
        Self::SignIn,
        Self::Apps,
        Self::Voice,
        Self::Screen,
        Self::AboutYou,
        Self::Pet,
        Self::Ready,
    ];

    /// 1 for the first step.
    pub fn number(self) -> usize {
        Self::ALL.iter().position(|s| *s == self).map_or(1, |i| i + 1)
    }

    pub fn total() -> usize {
        Self::ALL.len()
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Welcome => "Welcome",
            Self::Agent => "Agent",
            Self::SignIn => "Sign in",
            Self::Apps => "Apps",
            Self::Voice => "Voice",
            Self::Screen => "Screen",
            Self::AboutYou => "About you",
            Self::Pet => "Pet",
            Self::Ready => "Ready",
        }
    }

    /// "Agent \u{b7} 2 of 9", the line under the dots of the pager.
    pub fn indicator(self) -> String {
        format!("{} \u{b7} {} of {}", self.label(), self.number(), Self::total())
    }

    /// "Agent, 2 of 9", as the Mac words the line over its progress bar.
    pub fn progress_label(self) -> String {
        format!("{}, {} of {}", self.label(), self.number(), Self::total())
    }

    /// How far the progress bar is filled, from a little to all of it.
    pub fn fraction(self) -> f32 {
        self.number() as f32 / Self::total() as f32
    }
}

/// The agent CLIs the desktop app knows. The ones the host did not find are listed as not installed.
pub const KNOWN_AGENTS: [(&str, &str); 4] = [
    ("claude", "Claude Code"),
    ("codex", "Codex"),
    ("gemini", "Gemini CLI"),
    ("cursor", "Cursor"),
];

/// The ids and names of the known agents that the host did not list.
pub fn missing_agents(rows: &[AgentRow]) -> Vec<(&'static str, &'static str)> {
    KNOWN_AGENTS
        .iter()
        .filter(|(id, _)| !rows.iter().any(|r| r.id == *id))
        .copied()
        .collect()
}

/// What the "Create your own" card of the Pet step shows.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub enum PetDraw {
    #[default]
    Idle,
    /// The description was sent. The agent draws in the background.
    Drawing(String),
    /// The host refused the request.
    Failed { description: String, reason: String },
}

#[derive(Clone)]
pub struct OnboardingModel {
    step: Step,
    platform: Platform,
    options: AgentOptions,
    rows: Vec<AgentRow>,
    pets: Vec<PetChoice>,
    chosen: Option<AgentChoice>,
    pub(crate) error: Option<String>,
    loaded: bool,
    finished: bool,
    /// One short line per step that was answered, for the ready screen.
    pub(crate) answers: BTreeMap<Step, String>,
    pub(crate) skipped: BTreeSet<Step>,
    pub(crate) connections: ConnectionsModel,
    pub(crate) form: SettingsForm,
    pub(crate) screen: ScreenChoices,
    /// The pet the person asked the agent to draw, as far as the screen knows.
    pub(crate) pet_draw: PetDraw,
    /// The host's speech models, as the Voice step and the last step last read them.
    pub(crate) speech: Option<crate::speech_models::ModelsState>,
    pub(crate) voice_choice: Option<VoiceChoice>,
    pub(crate) about: AboutYou,
    /// The facts About you saved to the host, by question, so a changed answer replaces its fact instead of adding a second one.
    pub(crate) saved_facts: BTreeMap<crate::onboarding_steps::Question, (String, String)>,
    /// The chips ticked on the About you question that is up.
    pub(crate) picks: Vec<String>,
    pub(crate) choosing_change: bool,
    /// An address the screen opens in the browser.
    pub(crate) open_url: Option<String>,
}

impl OnboardingModel {
    pub fn new(platform: Platform) -> Self {
        Self {
            step: Step::Welcome,
            platform,
            options: AgentOptions::default(),
            rows: Vec::new(),
            pets: Vec::new(),
            chosen: None,
            error: None,
            loaded: false,
            finished: false,
            answers: BTreeMap::new(),
            skipped: BTreeSet::new(),
            connections: ConnectionsModel::new(),
            form: SettingsForm::new(),
            screen: ScreenChoices::default(),
            pet_draw: PetDraw::Idle,
            speech: None,
            voice_choice: None,
            about: AboutYou::new(),
            saved_facts: BTreeMap::new(),
            picks: Vec::new(),
            choosing_change: false,
            open_url: None,
        }
    }

    /// Fills the Composio account and the settings, for previews.
    pub fn with_pages(mut self, connections: ConnectionsModel, form: SettingsForm) -> Self {
        self.screen = ScreenChoices::from_form(&form);
        self.connections = connections;
        self.form = form;
        self
    }

    /// Notes the answer of a step, for previews of the ready screen.
    pub fn with_answer(mut self, step: Step, answer: &str) -> Self {
        self.answers.insert(step, answer.to_string());
        self
    }

    /// Moves a preview to `step` without the host calls that reach it.
    pub fn show_step(&mut self, step: Step) {
        self.step = step;
    }

    /// Puts the host's speech models in, for previews.
    pub fn with_speech(mut self, speech: crate::speech_models::ModelsState) -> Self {
        self.speech = Some(speech);
        self
    }

    /// Shows a refusal, for previews.
    pub fn with_error(mut self, message: &str) -> Self {
        self.error = Some(message.to_string());
        self
    }

    pub fn speech(&self) -> Option<&crate::speech_models::ModelsState> {
        self.speech.as_ref()
    }

    pub fn pet_draw(&self) -> &PetDraw {
        &self.pet_draw
    }

    /// Shows a draw state, for previews.
    pub fn with_pet_draw(mut self, draw: PetDraw) -> Self {
        self.pet_draw = draw;
        self
    }

    /// Sends the description to the agent. The pet the person picked stays until the agent is done.
    pub fn create_pet(&mut self, host: &dyn HostSetup, description: &str) {
        let description = description.trim();
        if description.is_empty() || matches!(self.pet_draw, PetDraw::Drawing(_)) {
            return;
        }
        self.pet_draw = match host.create_pet(description) {
            Ok(()) => PetDraw::Drawing(description.to_string()),
            Err(reason) => PetDraw::Failed { description: description.to_string(), reason },
        };
    }

    /// The name of the pet that is picked now, for the lines that promise to keep it.
    pub fn picked_pet_name(&self) -> String {
        self.pets.iter().find(|p| p.selected).map_or_else(|| "Ghost".to_string(), |p| p.name.clone())
    }

    pub fn platform(&self) -> Platform {
        self.platform
    }

    pub fn step(&self) -> Step {
        self.step
    }
    pub fn agents(&self) -> &[AgentRow] {
        &self.rows
    }
    pub fn pets(&self) -> &[PetChoice] {
        &self.pets
    }
    /// The last refusal. The steps that call the host's settings and Composio show the refusal of that call.
    pub fn error(&self) -> Option<&str> {
        self.error.as_deref().or_else(|| match self.step {
            Step::Apps => self.connections.problem(),
            Step::Voice | Step::Screen => self.form.error(),
            _ => None,
        })
    }
    pub fn loaded(&self) -> bool {
        self.loaded
    }
    pub fn finished(&self) -> bool {
        self.finished
    }
    pub fn chosen(&self) -> Option<&AgentChoice> {
        self.chosen.as_ref()
    }
    /// The runtime download the chosen agent waits for.
    pub fn runtime(&self) -> Option<&RuntimeOffer> {
        self.options.runtime.as_ref()
    }

    /// Starts the runtime download on the host, then reads the host again so the button shows "Installing".
    pub fn install_runtime(&mut self, host: &dyn HostSetup) {
        match host.install_runtime() {
            Ok(()) => {
                self.load(host);
            }
            Err(e) => self.error = Some(e),
        }
    }

    /// Reads the agents and the pets from the host.
    pub fn load(&mut self, host: &dyn HostSetup) {
        self.error = None;
        match host.agent_options() {
            Ok(options) => {
                self.rows = agent_rows(&options);
                self.options = options;
            }
            Err(e) => self.error = Some(e),
        }
        match host.pets() {
            Ok(pets) => self.pets = pets,
            Err(e) => self.error = self.error.take().or(Some(e)),
        }
        self.loaded = true;
    }

    /// Makes the agent the chat's agent and stays on the step, so the person can still pick another. Returns whether the host took it.
    pub fn select_agent(&mut self, host: &dyn HostSetup, id: &str) -> bool {
        let Some(agent) = self.options.installed.iter().find(|a| a.id == id).cloned() else {
            self.error = Some("The host does not list that agent.".into());
            return false;
        };
        match host.set_agent(id) {
            Ok(()) => {
                self.error = None;
                self.options.current = Some(agent.clone());
                self.rows = agent_rows(&self.options);
                self.chosen = Some(agent);
                true
            }
            Err(e) => {
                self.error = Some(e);
                false
            }
        }
    }

    /// Makes the agent the chat's agent and moves on to its sign-in steps.
    pub fn choose_agent(&mut self, host: &dyn HostSetup, id: &str) {
        if self.select_agent(host, id) {
            self.step = Step::SignIn;
        }
    }

    /// Whether Continue works on the Agent step: the host has an agent the chat uses.
    pub fn agent_ready(&self) -> bool {
        self.chosen.is_some() || self.options.current.is_some()
    }

    /// Continue on the Agent step: goes on with the agent that is picked, or the one the host already uses.
    pub fn continue_agent(&mut self) {
        if self.step != Step::Agent {
            return;
        }
        if self.chosen.is_none() {
            self.chosen = self.options.current.clone();
        }
        if self.chosen.is_some() {
            self.step = Step::SignIn;
        }
    }

    pub fn sign_in_steps(&self) -> Vec<String> {
        self.chosen
            .as_ref()
            .map(|a| sign_in_steps(a, self.platform))
            .unwrap_or_default()
    }

    /// Leaves the welcome screen.
    pub fn begin(&mut self) {
        if self.step == Step::Welcome {
            self.step = Step::Agent;
        }
    }

    /// Moves on from a step that has no choice of its own to make: Sign in, Apps, Voice, Screen and About you. Leaving Apps notes the
    /// apps that are connected.
    pub fn next(&mut self) {
        if !matches!(
            self.step,
            Step::SignIn | Step::Apps | Step::Voice | Step::Screen | Step::AboutYou
        ) {
            return;
        }
        if self.step == Step::Apps {
            if let Some(answer) = crate::onboarding_steps::apps_answer(self.connections.status()) {
                self.record(answer);
            }
        }
        self.advance();
    }

    pub(crate) fn advance(&mut self) {
        self.error = None;
        if let Some(next) = Step::ALL.get(self.step.number()) {
            self.step = *next;
        }
    }

    pub fn back(&mut self) {
        self.error = None;
        self.form.clear_error();
        self.connections.clear_problem();
        self.step = match Step::ALL.iter().position(|s| *s == self.step) {
            Some(i) if i > 0 => Step::ALL[i - 1],
            _ => Step::Welcome,
        };
    }

    /// Ends the first-run screens, from the last step.
    pub fn finish(&mut self) {
        if self.step == Step::Ready {
            self.finished = true;
        }
    }

    /// Makes the pet the host's pet and stays on the step, so the person can still pick another. Returns whether the host took it.
    pub fn select_pet(&mut self, host: &dyn HostSetup, id: &str) -> bool {
        match host.select_pet(id) {
            Ok(()) => {
                self.error = None;
                for pet in &mut self.pets {
                    pet.selected = pet.id == id;
                }
                true
            }
            Err(e) => {
                self.error = Some(e);
                false
            }
        }
    }

    /// Makes the pet the host's pet and shows the last step.
    pub fn choose_pet(&mut self, host: &dyn HostSetup, id: &str) {
        if self.select_pet(host, id) {
            self.step = Step::Ready;
        }
    }

    /// Continue and Not now on the Pet step: the pet that is picked stays, and the last step shows.
    pub fn continue_pet(&mut self) {
        if self.step == Step::Pet {
            self.error = None;
            self.step = Step::Ready;
        }
    }

    /// "Not now" on the first screen: leaves the first run without answering anything else.
    pub fn leave(&mut self) {
        self.finished = true;
    }
}

/// The pages of Settings, in the Mac's order: the list down the left of the window. The chat's agent and its options are on General,
/// where the Mac has them.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum SettingsTab {
    #[default]
    General,
    Memory,
    Inbox,
    Prompts,
    WritingStyle,
    Automations,
    Integrations,
    Connections,
    Voice,
    Meetings,
    Usage,
    Screen,
    Devices,
}

impl SettingsTab {
    pub const ALL: [SettingsTab; 13] = [
        Self::General,
        Self::Memory,
        Self::Inbox,
        Self::Prompts,
        Self::WritingStyle,
        Self::Automations,
        Self::Integrations,
        Self::Connections,
        Self::Voice,
        Self::Meetings,
        Self::Usage,
        Self::Screen,
        Self::Devices,
    ];

    pub fn label(self) -> &'static str {
        match self {
            Self::General => "General",
            Self::Memory => "Memory",
            Self::Inbox => "Inbox",
            Self::Prompts => "Prompts",
            Self::WritingStyle => "Writing style",
            Self::Automations => "Automations",
            Self::Integrations => "Integrations",
            Self::Connections => "Connections",
            Self::Voice => "Voice",
            Self::Meetings => "Meetings",
            Self::Usage => "Usage",
            Self::Screen => "Screen",
            Self::Devices => "Devices",
        }
    }

    /// The icon beside the label, the Mac's symbol for the page.
    pub fn icon(self) -> &'static str {
        match self {
            Self::General => "icons/settings.svg",
            Self::Memory => "icons/memory.svg",
            Self::Inbox => "icons/tray.svg",
            Self::Prompts => "icons/bubble.svg",
            Self::WritingStyle => "icons/pencil.svg",
            Self::Automations => "icons/automations.svg",
            Self::Integrations => "icons/puzzle.svg",
            Self::Connections => "icons/link.svg",
            Self::Voice => "icons/microphone.svg",
            Self::Meetings => "icons/dash-people.svg",
            Self::Usage => "icons/dash-chart-bar.svg",
            Self::Screen => "icons/screen.svg",
            Self::Devices => "icons/phone.svg",
        }
    }
}

/// What the Settings screen shows and changes.
#[derive(Clone)]
pub struct SettingsModel {
    options: AgentOptions,
    rows: Vec<AgentRow>,
    pets: Vec<PetChoice>,
    host: String,
    hotkey: String,
    error: Option<String>,
    notice: Option<String>,
}

impl SettingsModel {
    /// `host` is the name of the paired host, or its address. `hotkey` is the saved setting.
    pub fn new(host: impl Into<String>, hotkey: Option<&str>) -> Self {
        Self {
            options: AgentOptions::default(),
            rows: Vec::new(),
            pets: Vec::new(),
            host: host.into(),
            hotkey: hotkey.unwrap_or(DEFAULT_HOTKEY).to_string(),
            error: None,
            notice: None,
        }
    }

    pub fn host(&self) -> &str {
        &self.host
    }
    pub fn hotkey(&self) -> &str {
        &self.hotkey
    }
    pub fn agents(&self) -> &[AgentRow] {
        &self.rows
    }
    pub fn pets(&self) -> &[PetChoice] {
        &self.pets
    }
    pub fn error(&self) -> Option<&str> {
        self.error.as_deref()
    }
    pub fn notice(&self) -> Option<&str> {
        self.notice.as_deref()
    }
    pub fn runtime(&self) -> Option<&RuntimeOffer> {
        self.options.runtime.as_ref()
    }

    pub fn install_runtime(&mut self, host: &dyn HostSetup) {
        match host.install_runtime() {
            Ok(()) => self.load(host),
            Err(e) => self.error = Some(e),
        }
    }

    pub fn load(&mut self, host: &dyn HostSetup) {
        self.error = None;
        match host.agent_options() {
            Ok(options) => {
                self.rows = agent_rows(&options);
                self.options = options;
            }
            Err(e) => self.error = Some(e),
        }
        match host.pets() {
            Ok(pets) => self.pets = pets,
            Err(e) => self.error = self.error.take().or(Some(e)),
        }
    }

    pub fn choose_agent(&mut self, host: &dyn HostSetup, id: &str) {
        self.notice = None;
        match host.set_agent(id) {
            Ok(()) => self.load(host),
            Err(e) => self.error = Some(e),
        }
    }

    pub fn choose_pet(&mut self, host: &dyn HostSetup, id: &str) {
        self.notice = None;
        match host.select_pet(id) {
            Ok(()) => self.load(host),
            Err(e) => self.error = Some(e),
        }
    }

    /// Saves a hotkey the person typed. Text that does not parse is refused and the old hotkey stays.
    pub fn set_hotkey(&mut self, text: &str, store: &SettingsStore) -> Result<(), String> {
        match Hotkey::parse(text) {
            Ok(_) => {
                let text = text.trim().to_string();
                store.update(|s| s.hotkey = Some(text.clone()));
                self.hotkey = text;
                self.error = None;
                self.notice = Some("Hotkey saved.".into());
                Ok(())
            }
            Err(e) => {
                let message = e.to_string();
                self.error = Some(message.clone());
                Err(message)
            }
        }
    }

    /// Tells the host to forget this device, then deletes the stored pairing. The pairing file stays when the host cannot be reached,
    /// so the person can try again.
    pub fn unpair(&mut self, host: &dyn HostSetup, pairing: &PairingStore) -> Result<(), String> {
        match host.unpair() {
            Ok(()) => {
                pairing.clear();
                self.error = None;
                Ok(())
            }
            Err(e) => {
                self.error = Some(e.clone());
                Err(e)
            }
        }
    }
}

#[cfg(test)]
pub(crate) mod fake {
    use super::*;
    use std::cell::RefCell;

    /// A host that answers from fields and records what it was asked.
    pub struct FakeHost {
        pub options: RefCell<AgentOptions>,
        pub pets: RefCell<Vec<PetChoice>>,
        pub calls: RefCell<Vec<String>>,
        pub fail: RefCell<Option<String>>,
    }

    pub fn agent(id: &str, name: &str) -> AgentChoice {
        AgentChoice {
            id: id.into(),
            name: name.into(),
        }
    }

    pub fn pet(id: &str, name: &str, selected: bool) -> PetChoice {
        PetChoice {
            id: id.into(),
            name: name.into(),
            built_in: true,
            selected,
        }
    }

    impl FakeHost {
        pub fn new() -> Self {
            Self {
                options: RefCell::new(AgentOptions {
                    current: Some(agent("cursor", "Cursor")),
                    installed: vec![
                        agent("claude", "Claude Code"),
                        agent("codex", "Codex"),
                        agent("cursor", "Cursor"),
                    ],
                    notice: Some("Cursor needs you to sign in. Do it on this PC.".into()),
                    has_answered: false,
                    runtime: None,
                }),
                pets: RefCell::new(vec![pet("p1", "Ghost", true), pet("p2", "Mochi", false)]),
                calls: RefCell::new(Vec::new()),
                fail: RefCell::new(None),
            }
        }

        fn check(&self, call: String) -> Result<(), String> {
            self.calls.borrow_mut().push(call);
            match self.fail.borrow().clone() {
                Some(e) => Err(e),
                None => Ok(()),
            }
        }
    }

    impl HostSetup for FakeHost {
        fn agent_options(&self) -> Result<AgentOptions, String> {
            Ok(self.options.borrow().clone())
        }
        fn set_agent(&self, id: &str) -> Result<(), String> {
            self.check(format!("set_agent {id}"))?;
            let mut options = self.options.borrow_mut();
            options.current = options.installed.iter().find(|a| a.id == id).cloned();
            options.notice = None;
            Ok(())
        }
        fn pets(&self) -> Result<Vec<PetChoice>, String> {
            Ok(self.pets.borrow().clone())
        }
        fn select_pet(&self, id: &str) -> Result<(), String> {
            self.check(format!("select_pet {id}"))?;
            for pet in self.pets.borrow_mut().iter_mut() {
                pet.selected = pet.id == id;
            }
            Ok(())
        }
        fn unpair(&self) -> Result<(), String> {
            self.check("unpair".into())
        }
        fn install_runtime(&self) -> Result<(), String> {
            self.check("install_runtime".into())?;
            if let Some(runtime) = self.options.borrow_mut().runtime.as_mut() {
                runtime.installing = true;
            }
            Ok(())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::fake::*;
    use super::*;

    #[test]
    fn a_pet_request_the_host_refuses_shows_the_reason_and_keeps_the_pet() {
        let host = FakeHost::new();
        let mut model = OnboardingModel::new(Platform::Windows);
        model.load(&host);
        model.create_pet(&host, "  ");
        assert_eq!(model.pet_draw(), &PetDraw::Idle);
        model.create_pet(&host, "a red fox with a scarf");
        assert!(matches!(model.pet_draw(), PetDraw::Failed { description, .. } if description == "a red fox with a scarf"));
    }

    #[test]
    fn the_list_shows_what_the_host_found_with_each_state() {
        let host = FakeHost::new();
        let mut model = OnboardingModel::new(Platform::Windows);
        model.load(&host);
        let rows: Vec<_> = model
            .agents()
            .iter()
            .map(|r| (r.name.as_str(), r.state))
            .collect();
        assert_eq!(
            rows,
            [
                ("Claude Code", AgentState::Found),
                ("Codex", AgentState::Found),
                ("Cursor", AgentState::NeedsSignIn),
            ]
        );
        assert_eq!(AgentState::NeedsSignIn.label(), "Needs sign-in");
    }

    #[test]
    fn an_agent_that_needs_a_runtime_gets_an_install_that_the_host_runs() {
        let host = FakeHost::new();
        host.options.borrow_mut().runtime = Some(RuntimeOffer {
            agent: "Claude Code".into(),
            name: "Node.js".into(),
            size: "38 MB, 94 MB once unpacked".into(),
            installing: false,
            reason: String::new(),
        });
        let mut model = OnboardingModel::new(Platform::Windows);
        model.load(&host);
        model.choose_agent(&host, "claude");
        assert_eq!(model.runtime().unwrap().button(), "Install Node.js");
        model.install_runtime(&host);
        assert_eq!(
            *host.calls.borrow(),
            ["set_agent claude", "install_runtime"]
        );
        assert_eq!(model.runtime().unwrap().button(), "Installing Node.js...");
        assert!(model.error().is_none());
    }

    #[test]
    fn an_agent_that_answered_is_signed_in() {
        let host = FakeHost::new();
        {
            let mut options = host.options.borrow_mut();
            options.notice = None;
            options.has_answered = true;
        }
        let rows = agent_rows(&host.options.borrow());
        assert_eq!(rows[2].state, AgentState::SignedIn);
        assert_eq!(rows[0].state, AgentState::Found);
    }

    #[test]
    fn a_host_with_no_agents_gives_an_empty_list() {
        let host = FakeHost::new();
        host.options.borrow_mut().installed.clear();
        let mut model = OnboardingModel::new(Platform::Linux);
        model.load(&host);
        assert!(model.loaded());
        assert!(model.agents().is_empty());
    }

    #[test]
    fn choosing_an_agent_sets_it_on_the_host_and_shows_its_sign_in_steps() {
        let host = FakeHost::new();
        let mut model = OnboardingModel::new(Platform::Windows);
        model.load(&host);
        model.begin();
        model.choose_agent(&host, "claude");
        assert_eq!(*host.calls.borrow(), ["set_agent claude"]);
        assert_eq!(model.step(), Step::SignIn);
        let steps = model.sign_in_steps();
        assert_eq!(steps[0], "Open PowerShell on this computer.");
        assert!(steps.iter().any(|s| s.contains("`/login`")));
    }

    #[test]
    fn sign_in_steps_follow_the_platform() {
        let codex = agent("codex", "Codex");
        assert_eq!(
            sign_in_steps(&codex, Platform::Mac)[0],
            "Open Terminal on this computer."
        );
        assert_eq!(
            sign_in_steps(&codex, Platform::Linux)[0],
            "Open a terminal on this computer."
        );
        assert!(sign_in_steps(&codex, Platform::Windows)[1].contains("codex login"));
        let other = sign_in_steps(&agent("goose", "Goose"), Platform::Windows);
        assert!(other[1].contains("Goose"));
    }

    #[test]
    fn a_refused_choice_stays_on_the_agent_step_and_says_why() {
        let host = FakeHost::new();
        *host.fail.borrow_mut() = Some("The agent is working. Stop it first.".into());
        let mut model = OnboardingModel::new(Platform::Windows);
        model.load(&host);
        model.begin();
        model.choose_agent(&host, "codex");
        assert_eq!(model.step(), Step::Agent);
        assert_eq!(model.error(), Some("The agent is working. Stop it first."));
        model.choose_agent(&host, "not-listed");
        assert_eq!(model.error(), Some("The host does not list that agent."));
    }

    #[test]
    fn the_steps_run_through_the_new_ones_to_ready_and_ready_finishes_them() {
        let host = FakeHost::new();
        let mut model = OnboardingModel::new(Platform::Windows);
        model.load(&host);
        assert_eq!(model.step(), Step::Welcome);
        model.begin();
        assert_eq!(model.step(), Step::Agent);
        model.choose_agent(&host, "codex");
        for expected in [Step::Apps, Step::Voice, Step::Screen, Step::AboutYou, Step::Pet] {
            model.next();
            assert_eq!(model.step(), expected);
        }
        model.next();
        assert_eq!(model.step(), Step::Pet, "the pet is chosen, not skipped");
        assert!(!model.finished());
        model.choose_pet(&host, "p2");
        assert_eq!(model.step(), Step::Ready);
        assert!(!model.finished(), "choosing the pet is not the end");
        model.finish();
        assert!(model.finished());
        assert_eq!(*host.calls.borrow(), ["set_agent codex", "select_pet p2"]);
        assert!(model.pets().iter().any(|p| p.id == "p2" && p.selected));
    }

    #[test]
    fn back_returns_to_the_step_before() {
        let host = FakeHost::new();
        let mut model = OnboardingModel::new(Platform::Windows);
        model.load(&host);
        model.begin();
        model.choose_agent(&host, "codex");
        for _ in 0..5 {
            model.next();
        }
        model.choose_pet(&host, "p2");
        for expected in [
            Step::Pet,
            Step::AboutYou,
            Step::Screen,
            Step::Voice,
            Step::Apps,
            Step::SignIn,
            Step::Agent,
            Step::Welcome,
            Step::Welcome,
        ] {
            model.back();
            assert_eq!(model.step(), expected);
        }
    }

    #[test]
    fn the_progress_line_counts_the_steps() {
        assert_eq!(Step::Welcome.progress_label(), "Welcome, 1 of 9");
        assert_eq!(Step::Agent.progress_label(), "Agent, 2 of 9");
        assert_eq!(Step::SignIn.progress_label(), "Sign in, 3 of 9");
        assert_eq!(Step::Agent.indicator(), "Agent \u{b7} 2 of 9");
        assert_eq!(Step::Apps.progress_label(), "Apps, 4 of 9");
        assert_eq!(Step::Voice.progress_label(), "Voice, 5 of 9");
        assert_eq!(Step::Screen.progress_label(), "Screen, 6 of 9");
        assert_eq!(Step::AboutYou.progress_label(), "About you, 7 of 9");
        assert_eq!(Step::Pet.progress_label(), "Pet, 8 of 9");
        assert_eq!(Step::Ready.progress_label(), "Ready, 9 of 9");
        assert_eq!(Step::Ready.fraction(), 1.0);
        let numbers: Vec<_> = Step::ALL.iter().map(|s| s.number()).collect();
        assert_eq!(numbers, [1, 2, 3, 4, 5, 6, 7, 8, 9]);
    }

    #[test]
    fn agents_the_host_did_not_find_are_listed_as_not_installed() {
        let rows = vec![AgentRow { id: "codex".into(), name: "Codex".into(), state: AgentState::Found, current: false }];
        assert_eq!(missing_agents(&rows), [("claude", "Claude Code"), ("gemini", "Gemini CLI"), ("cursor", "Cursor")]);
        assert!(missing_agents(&[]).len() == 4);
    }

    #[test]
    fn finish_does_nothing_before_the_last_step() {
        let mut model = OnboardingModel::new(Platform::Windows);
        model.finish();
        assert!(!model.finished());
    }

    #[test]
    fn settings_change_the_agent_and_the_pet_and_reread_the_host() {
        let host = FakeHost::new();
        let mut model = SettingsModel::new("Office PC", None);
        model.load(&host);
        assert_eq!(model.host(), "Office PC");
        assert_eq!(model.hotkey(), DEFAULT_HOTKEY);
        model.choose_agent(&host, "claude");
        assert!(model.agents().iter().any(|a| a.id == "claude" && a.current));
        model.choose_pet(&host, "p2");
        assert!(model.pets().iter().any(|p| p.id == "p2" && p.selected));
        assert!(!model.pets().iter().any(|p| p.id == "p1" && p.selected));
    }

    #[test]
    fn a_hotkey_is_checked_and_saved() {
        let dir = tempfile::tempdir().unwrap();
        let store = SettingsStore::new(dir.path().join("s.json"));
        let mut model = SettingsModel::new("PC", None);
        assert!(model.set_hotkey("Ctrl+Shift+P", &store).is_ok());
        assert_eq!(model.hotkey(), "Ctrl+Shift+P");
        assert_eq!(store.load().hotkey.as_deref(), Some("Ctrl+Shift+P"));
        assert!(model.set_hotkey("P", &store).is_err());
        assert!(model.error().unwrap().contains("needs Ctrl"));
        assert_eq!(model.hotkey(), "Ctrl+Shift+P");
        assert_eq!(store.load().hotkey.as_deref(), Some("Ctrl+Shift+P"));
    }

    #[test]
    fn unpair_tells_the_host_then_forgets_the_pairing() {
        let dir = tempfile::tempdir().unwrap();
        let pairing_path = dir.path().join("p.json");
        std::fs::write(&pairing_path, "{}").unwrap();
        let pairing = PairingStore::new(&pairing_path);
        let host = FakeHost::new();
        let mut model = SettingsModel::new("PC", None);
        *host.fail.borrow_mut() = Some("cannot reach the host".into());
        assert!(model.unpair(&host, &pairing).is_err());
        assert!(
            pairing_path.exists(),
            "the pairing stays when the host did not answer"
        );
        *host.fail.borrow_mut() = None;
        assert!(model.unpair(&host, &pairing).is_ok());
        assert!(!pairing_path.exists());
    }

    #[test]
    fn settings_open_on_general_and_list_the_tabs_in_the_macs_order() {
        assert_eq!(SettingsTab::default(), SettingsTab::General);
        let labels: Vec<_> = SettingsTab::ALL.iter().map(|t| t.label()).collect();
        assert_eq!(
            labels,
            [
                "General", "Memory", "Inbox", "Prompts", "Writing style", "Automations", "Integrations", "Connections",
                "Voice", "Meetings", "Usage", "Screen", "Devices"
            ]
        );
    }
}
