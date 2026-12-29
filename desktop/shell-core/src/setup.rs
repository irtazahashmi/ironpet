//! The first-run screens (choose an agent, sign in, apps, voice, screen, about you, choose a pet) and the Settings screen. Both read and change the host through the
//! `HostSetup` calls, so a test drives them against a fake host.

use std::collections::{BTreeMap, BTreeSet};

use crate::client::Client;
use crate::connections::ConnectionsModel;
use crate::desktop_settings::SettingsStore;
use crate::hotkey::DEFAULT_HOTKEY;
use crate::models::{AgentChoice, AgentOptions, PetChoice, RuntimeOffer};
use crate::onboarding_agent::{AgentModels, BuiltinState, ModelChoice};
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
    /// Starts drawing a pet from a description, as a background job on the chat's agent. The answer is the state at once.
    fn create_pet(&self, _description: &str) -> Result<PetDraw, String> {
        Err(NO_ONBOARDING.into())
    }
    /// How the pet that was asked for is coming along.
    fn pet_draw(&self) -> Result<PetDraw, String> {
        Err(NO_ONBOARDING.into())
    }
    /// The models an agent offers.
    fn agent_models(&self, _agent: &str) -> Result<AgentModels, String> {
        Err(NO_ONBOARDING.into())
    }
    /// Makes `id` the chat's model.
    fn set_chat_model(&self, _id: &str) -> Result<(), String> {
        Err(NO_ONBOARDING.into())
    }
    fn builtin_agent(&self) -> Result<BuiltinState, String> {
        Err(NO_ONBOARDING.into())
    }
    fn install_builtin_agent(&self) -> Result<BuiltinState, String> {
        Err(NO_ONBOARDING.into())
    }
    fn save_builtin_key(&self, _provider: &str, _key: &str) -> Result<BuiltinState, String> {
        Err(NO_ONBOARDING.into())
    }
    fn set_builtin_provider(&self, _provider: &str) -> Result<BuiltinState, String> {
        Err(NO_ONBOARDING.into())
    }
}

/// What a host that has no first-run helpers answers.
pub const NO_ONBOARDING: &str = "The first-run setup is not available on this host";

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
    fn create_pet(&self, description: &str) -> Result<PetDraw, String> {
        Client::start_pet(self, description).map_err(|e| e.to_string())
    }
    fn pet_draw(&self) -> Result<PetDraw, String> {
        Client::onboarding_pet(self).map_err(|e| e.to_string())
    }
    fn agent_models(&self, agent: &str) -> Result<AgentModels, String> {
        Client::agent_models(self, agent).map_err(|e| e.to_string())
    }
    fn set_chat_model(&self, id: &str) -> Result<(), String> {
        self.patch_chat_options(&serde_json::json!({ "model": id }), None).map_err(|e| e.to_string())
    }
    fn builtin_agent(&self) -> Result<BuiltinState, String> {
        Client::builtin_agent(self).map_err(|e| e.to_string())
    }
    fn install_builtin_agent(&self) -> Result<BuiltinState, String> {
        Client::install_builtin_agent(self).map_err(|e| e.to_string())
    }
    fn save_builtin_key(&self, provider: &str, key: &str) -> Result<BuiltinState, String> {
        Client::save_builtin_key(self, provider, key).map_err(|e| e.to_string())
    }
    fn set_builtin_provider(&self, provider: &str) -> Result<BuiltinState, String> {
        Client::set_builtin_provider(self, provider).map_err(|e| e.to_string())
    }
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
    Apps,
    Voice,
    Screen,
    AboutYou,
    Pet,
    Login,
    Ready,
}

impl Step {
    /// The steps in the order the person sees them, the Mac's: welcome, agent (its models and the agent's sign-in are inside it), apps,
    /// voice, screen, about you, pet, open at login and ready.
    pub const ALL: [Step; 9] = [
        Self::Welcome,
        Self::Agent,
        Self::Apps,
        Self::Voice,
        Self::Screen,
        Self::AboutYou,
        Self::Pet,
        Self::Login,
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
            Self::Apps => "Apps",
            Self::Voice => "Voice",
            Self::Screen => "Screen",
            Self::AboutYou => "About you",
            Self::Pet => "Pet",
            Self::Login => "Open at login",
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

/// The three screens inside the Agent step.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum AgentScreen {
    /// The list of agents.
    #[default]
    Pick,
    /// The built-in agent's download, provider and key.
    Builtin,
    /// The Chat and Meeting summaries model pop-ups.
    Models,
}

/// The models of the chosen agent, as the model screen sees them.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub enum ModelList {
    #[default]
    Loading,
    Loaded(Vec<ModelChoice>),
    /// The agent could not start, needs a sign-in or listed none. The screen offers "Default" and says the list fills in later.
    Unavailable,
}

impl ModelList {
    pub fn models(&self) -> &[ModelChoice] {
        match self {
            Self::Loaded(models) => models,
            _ => &[],
        }
    }
}

/// The Open at login switch. It is on by default, and Continue applies it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LoginChoice {
    pub enabled: bool,
    /// The system refused. A second Continue moves on, so a person who cannot register is not stuck.
    pub error: Option<String>,
}

impl Default for LoginChoice {
    fn default() -> Self {
        Self { enabled: true, error: None }
    }
}

/// What the "Create your own" card of the Pet step shows.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub enum PetDraw {
    #[default]
    Idle,
    /// The description was sent. The agent draws in the background.
    Drawing(String),
    /// The new pet is the host's pet now.
    Ready { description: String, name: String },
    /// The agent or the host could not draw it.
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
    agent_screen: AgentScreen,
    builtin_selected: bool,
    builtin: Option<BuiltinState>,
    model_list: ModelList,
    chat_model: Option<String>,
    summary_model: Option<String>,
    /// How the Open at login step stands.
    pub(crate) login: LoginChoice,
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
            agent_screen: AgentScreen::Pick,
            builtin_selected: false,
            builtin: None,
            model_list: ModelList::Loading,
            chat_model: None,
            summary_model: None,
            login: LoginChoice::default(),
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

    /// Puts the Agent step on one of its screens, for previews.
    pub fn with_agent_screen(mut self, screen: AgentScreen) -> Self {
        self.agent_screen = screen;
        self
    }

    /// Fills the model screen, for previews.
    pub fn with_model_list(mut self, list: ModelList, chat: Option<&str>, summary: Option<&str>) -> Self {
        self.model_list = list;
        self.chat_model = chat.map(str::to_string);
        self.summary_model = summary.map(str::to_string);
        self
    }

    /// Puts the built-in agent's state in, for previews.
    pub fn with_builtin(mut self, state: BuiltinState) -> Self {
        self.builtin = Some(state);
        self.builtin_selected = true;
        self
    }

    /// Sets the Open at login switch and the system's refusal, for previews.
    pub fn with_login(mut self, enabled: bool, error: Option<&str>) -> Self {
        self.login = LoginChoice { enabled, error: error.map(str::to_string) };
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
            Ok(draw) => draw,
            Err(reason) => PetDraw::Failed { description: description.to_string(), reason },
        };
    }

    /// Reads how the pet that is being drawn is coming along. A pet that is ready is the host's pet now, so the grid is read again.
    pub fn refresh_pet(&mut self, host: &dyn HostSetup) {
        if let Ok(draw) = host.pet_draw() {
            let done = matches!(draw, PetDraw::Ready { .. }) && !matches!(self.pet_draw, PetDraw::Ready { .. });
            self.pet_draw = draw;
            if done {
                if let Ok(pets) = host.pets() {
                    self.pets = pets;
                }
            }
        }
    }

    /// Whether something the host does in the background is on screen, so the view reads the host again soon.
    pub fn needs_poll(&self) -> bool {
        let builtin = self.step == Step::Agent
            && self.agent_screen == AgentScreen::Builtin
            && self.builtin.as_ref().is_some_and(BuiltinState::installing);
        let voice = matches!(self.step, Step::Voice | Step::Ready) && self.speech.as_ref().is_some_and(|s| s.downloading);
        let pet = matches!(self.pet_draw, PetDraw::Drawing(_));
        // A browser sign-in of the Apps step waits for the host.
        let apps = self.step == Step::Apps && self.connections.waiting();
        builtin || voice || pet || apps
    }

    /// Reads what runs in the background on the host.
    pub fn refresh_live(&mut self, setup: &dyn HostSetup, pages: &dyn crate::pages::PagesHost) {
        if self.step == Step::Agent && self.agent_screen == AgentScreen::Builtin {
            self.refresh_builtin(setup);
        }
        if matches!(self.step, Step::Voice | Step::Ready) {
            if let Ok(state) = pages.speech_models() {
                self.speech = Some(state);
            }
        }
        if matches!(self.pet_draw, PetDraw::Drawing(_)) {
            self.refresh_pet(setup);
        }
        if self.step == Step::Apps && self.connections.waiting() {
            self.poll_apps(pages);
        }
    }

    /// The name of the pet that is picked now, for the lines that promise to keep it.
    pub fn picked_pet_name(&self) -> String {
        self.pets.iter().find(|p| p.selected).map_or_else(|| crate::background::NEUTRAL_PET_NAME.to_string(), |p| p.name.clone())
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
                self.builtin_selected = false;
                true
            }
            Err(e) => {
                self.error = Some(e);
                false
            }
        }
    }

    /// Picks the built-in agent. The host takes it when the person leaves the model screen, as the Mac does.
    pub fn select_builtin(&mut self) {
        self.builtin_selected = true;
        self.error = None;
    }

    /// Same as `select_agent`, for previews and tests.
    pub fn choose_agent(&mut self, host: &dyn HostSetup, id: &str) {
        self.select_agent(host, id);
    }

    /// Whether the built-in agent is the picked card: the person picked it, or the host found no other agent, as on the Mac.
    pub fn builtin_selected(&self) -> bool {
        self.builtin_selected || (self.loaded && self.options.installed.is_empty())
    }

    pub fn agent_screen(&self) -> AgentScreen {
        self.agent_screen
    }

    pub fn builtin(&self) -> Option<&BuiltinState> {
        self.builtin.as_ref()
    }

    pub fn model_list(&self) -> &ModelList {
        &self.model_list
    }

    pub fn chat_model(&self) -> Option<&str> {
        self.chat_model.as_deref()
    }

    pub fn summary_model(&self) -> Option<&str> {
        self.summary_model.as_deref()
    }

    /// Whether Continue works on the Agent step: an agent is picked, or the host already uses one.
    pub fn agent_ready(&self) -> bool {
        self.builtin_selected() || self.chosen.is_some() || self.options.current.is_some()
    }

    /// The agent the model screen is about: the built-in agent, the one that is picked, or the one the host uses.
    pub fn agent_in_use(&self) -> Option<AgentChoice> {
        if self.builtin_selected() {
            return Some(AgentChoice { id: "builtin".into(), name: "Built-in agent".into() });
        }
        self.chosen.clone().or_else(|| self.options.current.clone())
    }

    /// Continue on the list: the built-in agent has a download to do first, any other agent goes straight to its models.
    pub fn continue_agent(&mut self) {
        if self.step != Step::Agent || self.agent_screen != AgentScreen::Pick || !self.agent_ready() {
            return;
        }
        self.error = None;
        if self.builtin_selected() {
            self.agent_screen = AgentScreen::Builtin;
        } else {
            self.show_models();
        }
    }

    /// Continue on the built-in agent's screen: its models are next. The download goes on in the background.
    pub fn continue_builtin(&mut self) {
        if self.step == Step::Agent && self.agent_screen == AgentScreen::Builtin {
            self.error = None;
            self.show_models();
        }
    }

    fn show_models(&mut self) {
        if self.chosen.is_none() && !self.builtin_selected() {
            self.chosen = self.options.current.clone();
        }
        self.agent_screen = AgentScreen::Models;
        self.model_list = ModelList::Loading;
        self.chat_model = None;
        self.summary_model = None;
    }

    /// Back inside the Agent step. False when the list shows and Back leaves the step.
    pub fn back_in_agent(&mut self) -> bool {
        if self.step != Step::Agent {
            return false;
        }
        match self.agent_screen {
            AgentScreen::Pick => false,
            AgentScreen::Builtin => {
                self.agent_screen = AgentScreen::Pick;
                true
            }
            AgentScreen::Models => {
                self.agent_screen = if self.builtin_selected() { AgentScreen::Builtin } else { AgentScreen::Pick };
                true
            }
        }
    }

    /// Reads what the Agent step's current screen shows: the built-in agent's download, or the models of the agent.
    pub fn enter_agent(&mut self, host: &dyn HostSetup) {
        if self.step != Step::Agent {
            return;
        }
        match self.agent_screen {
            AgentScreen::Pick => {}
            AgentScreen::Builtin => {
                self.refresh_builtin(host);
                // The download starts at once and goes on while the person picks a provider and pastes a key, as on the Mac.
                if self.error.is_none() && self.builtin.as_ref().is_some_and(|b| b.state == "not_installed") {
                    self.install_builtin(host);
                }
            }
            AgentScreen::Models if self.model_list == ModelList::Loading => {
                let Some(agent) = self.agent_in_use() else { return };
                let list = match host.agent_models(&agent.id) {
                    Ok(answer) => {
                        let models: Vec<ModelChoice> = answer.models.into_iter().filter(|m| m.id.to_lowercase() != "default").collect();
                        if answer.available && !models.is_empty() {
                            ModelList::Loaded(models)
                        } else {
                            ModelList::Unavailable
                        }
                    }
                    Err(_) => ModelList::Unavailable,
                };
                self.model_list = list;
            }
            AgentScreen::Models => {}
        }
    }

    pub fn refresh_builtin(&mut self, host: &dyn HostSetup) {
        match host.builtin_agent() {
            Ok(state) => self.builtin = Some(state),
            Err(e) => self.error = Some(e),
        }
    }

    /// Starts the built-in agent's download on the host.
    pub fn install_builtin(&mut self, host: &dyn HostSetup) {
        match host.install_builtin_agent() {
            Ok(state) => {
                self.error = None;
                self.builtin = Some(state);
            }
            Err(e) => self.error = Some(e),
        }
    }

    /// Picks the provider tab. The host keeps it, so a later run starts with it.
    pub fn pick_provider(&mut self, host: &dyn HostSetup, id: &str) {
        match host.set_builtin_provider(id) {
            Ok(state) => {
                self.error = None;
                self.builtin = Some(state);
            }
            Err(e) => self.error = Some(e),
        }
    }

    /// Saves the API key for a provider on the host, which keeps it in its secret store. The key is not kept here.
    pub fn save_builtin_key(&mut self, host: &dyn HostSetup, provider: &str, key: &str) -> bool {
        match host.save_builtin_key(provider, key.trim()) {
            Ok(state) => {
                self.error = None;
                self.builtin = Some(state);
                true
            }
            Err(e) => {
                self.error = Some(e);
                false
            }
        }
    }

    pub fn set_chat_model(&mut self, id: Option<String>) {
        self.chat_model = id;
    }

    pub fn set_summary_model(&mut self, id: Option<String>) {
        self.summary_model = id;
    }

    /// "Use the agent's default for both".
    pub fn use_default_models(&mut self) {
        self.chat_model = None;
        self.summary_model = None;
    }

    /// The line the last step shows for the agent: "Claude Code · Sonnet 4.5, summaries on Haiku 4.5".
    pub fn agent_answer(&self) -> String {
        let name = self.agent_in_use().map_or_else(|| "Your agent".to_string(), |a| a.name);
        let label = |id: &Option<String>| {
            id.as_ref().map(|id| self.model_list.models().iter().find(|m| &m.id == id).map_or_else(|| id.clone(), |m| m.name.clone()))
        };
        match (label(&self.chat_model), label(&self.summary_model)) {
            (None, None) => format!("{name} \u{b7} default models"),
            (Some(chat), Some(summary)) if chat == summary => format!("{name} \u{b7} {chat}"),
            (Some(chat), Some(summary)) => format!("{name} \u{b7} {chat}, summaries on {summary}"),
            (Some(chat), None) => format!("{name} \u{b7} {chat}"),
            (None, Some(summary)) => format!("{name} \u{b7} summaries on {summary}"),
        }
    }

    /// Continue on the model screen: the host takes the agent and the models, and the Apps step shows. A refusal stays on the screen.
    pub fn finish_agent(&mut self, setup: &dyn HostSetup, pages: &dyn crate::pages::PagesHost) -> bool {
        if self.step != Step::Agent || self.agent_screen != AgentScreen::Models {
            return false;
        }
        let Some(agent) = self.agent_in_use() else { return false };
        if let Err(e) = setup.set_agent(&agent.id) {
            self.error = Some(e);
            return false;
        }
        if let Some(model) = self.chat_model.clone() {
            if let Err(e) = setup.set_chat_model(&model) {
                self.error = Some(e);
                return false;
            }
        }
        let summary = self.summary_model.clone().map_or(serde_json::Value::Null, serde_json::Value::String);
        let changes = vec![("meetings.summaryAgent", serde_json::json!(agent.id)), ("meetings.summaryModel", summary)];
        if !self.form.set_many(pages, changes) {
            self.error = self.form.error().map(str::to_string);
            return false;
        }
        self.chosen = Some(agent);
        let answer = self.agent_answer();
        self.answers.insert(Step::Agent, answer);
        self.advance();
        true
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

    /// Moves on from a step that has no choice of its own to make: Apps, Voice, Screen and About you. Leaving Apps notes the
    /// apps that are connected.
    pub fn next(&mut self) {
        if !matches!(
            self.step,
            Step::Apps | Step::Voice | Step::Screen | Step::AboutYou
        ) {
            return;
        }
        if self.step == Step::Apps {
            if let Some(answer) = crate::onboarding_steps::apps_answer(&self.connections) {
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
        if self.back_in_agent() {
            return;
        }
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

    /// Makes the pet the host's pet and shows the Open at login step.
    pub fn choose_pet(&mut self, host: &dyn HostSetup, id: &str) {
        if self.select_pet(host, id) {
            self.step = Step::Login;
        }
    }

    /// Continue and Not now on the Pet step: the pet that is picked stays, and Open at login shows.
    pub fn continue_pet(&mut self) {
        if self.step == Step::Pet {
            self.error = None;
            self.step = Step::Login;
        }
    }

    pub fn login(&self) -> &LoginChoice {
        &self.login
    }

    pub fn set_login(&mut self, on: bool) {
        self.login.enabled = on;
        self.login.error = None;
    }

    /// Continue on Open at login: applies the switch and moves on. A refusal stays with the system's words, and a second Continue moves
    /// on, so a person who cannot register is not stuck. Switching off undoes an entry that an earlier Continue made.
    pub fn confirm_login(&mut self, service: &dyn crate::login_item::LoginService) -> bool {
        if self.step != Step::Login {
            return false;
        }
        if !self.login.enabled {
            if service.is_enabled() {
                let _ = service.set_enabled(false);
            }
            self.record("Off".into());
            self.advance();
            return true;
        }
        if self.login.error.is_some() {
            self.record(format!("Off, {} did not allow it", crate::login_item::system_name(self.platform)));
            self.advance();
            return true;
        }
        match service.set_enabled(true) {
            Ok(()) => {
                self.record("On".into());
                self.advance();
                true
            }
            Err(e) => {
                self.login.error = Some(format!("{} did not allow it: {e}", crate::login_item::system_name(self.platform)));
                false
            }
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
    Shortcuts,
    Permissions,
    Memory,
    Inbox,
    Prompts,
    WritingStyle,
    Automations,
    Integrations,
    Connections,
    ApiKeys,
    Voice,
    Models,
    Meetings,
    Usage,
    Screen,
    DesktopAgent,
    Devices,
}

impl SettingsTab {
    pub const ALL: [SettingsTab; 18] = [
        Self::General,
        Self::Shortcuts,
        Self::Permissions,
        Self::Memory,
        Self::Inbox,
        Self::Prompts,
        Self::WritingStyle,
        Self::Automations,
        Self::Integrations,
        Self::Connections,
        Self::ApiKeys,
        Self::Voice,
        Self::Models,
        Self::Meetings,
        Self::Usage,
        Self::Screen,
        Self::DesktopAgent,
        Self::Devices,
    ];

    /// The tabs the sidebar lists on `platform`. The Desktop agent page is the Mac's, so Windows and Linux do not list it.
    pub fn for_platform(platform: Platform) -> Vec<SettingsTab> {
        Self::ALL
            .into_iter()
            .filter(|tab| *tab != Self::DesktopAgent || platform == Platform::Mac)
            .collect()
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::General => "General",
            Self::Shortcuts => "Keyboard shortcuts",
            Self::Permissions => "Permissions",
            Self::Memory => "Memory",
            Self::Inbox => "Inbox",
            Self::Prompts => "Prompts",
            Self::WritingStyle => "Writing style",
            Self::Automations => "Automations",
            Self::Integrations => "Integrations",
            Self::Connections => "Connect apps",
            Self::ApiKeys => "API keys",
            Self::Voice => "Voice",
            Self::Models => "Models",
            Self::Meetings => "Meetings",
            Self::Usage => "Usage",
            Self::Screen => "Screen",
            Self::DesktopAgent => "Desktop agent",
            Self::Devices => "Devices",
        }
    }

    /// The icon beside the label, the Mac's symbol for the page.
    pub fn icon(self) -> &'static str {
        match self {
            Self::General => "icons/settings.svg",
            Self::Shortcuts => "icons/keyboard.svg",
            Self::Permissions => "icons/shield-check.svg",
            Self::Memory => "icons/memory.svg",
            Self::Inbox => "icons/tray.svg",
            Self::Prompts => "icons/bubble.svg",
            Self::WritingStyle => "icons/pencil.svg",
            Self::Automations => "icons/automations.svg",
            Self::Integrations => "icons/puzzle.svg",
            Self::Connections => "icons/link.svg",
            Self::ApiKeys => "icons/key.svg",
            Self::Voice => "icons/microphone.svg",
            Self::Models => "icons/dash-box.svg",
            Self::Meetings => "icons/dash-people.svg",
            Self::Usage => "icons/dash-chart-bar.svg",
            Self::Screen => "icons/screen.svg",
            Self::DesktopAgent => "icons/window.svg",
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

    /// The app connected to another server.
    pub fn set_host(&mut self, host: impl Into<String>) {
        self.host = host.into();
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

    /// Saves the Open chat hotkey the person typed, through the same check as the Keyboard shortcuts page: text that does not parse,
    /// or that another shortcut uses, is refused and the old hotkey stays. Empty turns it off.
    pub fn set_hotkey(&mut self, text: &str, store: &SettingsStore) -> Result<(), String> {
        let mut settings = store.load();
        match crate::shortcuts::set(&mut settings, crate::shortcuts::Shortcut::OpenChat, text) {
            Ok(()) => {
                let saved = settings.hotkey.clone();
                store.update(|s| s.hotkey = saved);
                self.hotkey = text.trim().to_string();
                self.error = None;
                self.notice = Some("Hotkey saved.".into());
                Ok(())
            }
            Err(message) => {
                self.error = Some(message.clone());
                Err(message)
            }
        }
    }

    /// Tells the host to forget this device, then deletes the stored pairing and its token item. The pairing file stays when the host
    /// cannot be reached, so the person can try again.
    pub fn unpair(&mut self, host: &dyn HostSetup, pairing: &PairingStore) -> Result<(), String> {
        match host.unpair() {
            Ok(()) => {
                // The pairing file goes either way. When the store keeps the token item, Settings says so.
                self.error = pairing
                    .clear()
                    .err()
                    .map(|e| format!("This device is removed on the server, but its token is still in the {}: {e}", pairing.store_name()));
                // The Settings window then shows the unpaired Server page, which reads the same line from `pairing::leftover`.
                if let Some(line) = &self.error {
                    crate::pairing::record_leftover(line.clone());
                }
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
            sha256: None,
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
    fn choosing_an_agent_sets_it_on_the_host_and_keeps_the_step_with_its_sign_in_steps() {
        let host = FakeHost::new();
        let mut model = OnboardingModel::new(Platform::Windows);
        model.load(&host);
        model.begin();
        model.choose_agent(&host, "claude");
        assert_eq!(*host.calls.borrow(), ["set_agent claude"]);
        assert_eq!(model.step(), Step::Agent, "the person can still pick another");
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
    fn the_steps_run_to_ready_and_ready_finishes_them() {
        struct Login(std::cell::Cell<bool>);
        impl crate::login_item::LoginService for Login {
            fn is_enabled(&self) -> bool {
                self.0.get()
            }
            fn set_enabled(&self, on: bool) -> Result<(), String> {
                self.0.set(on);
                Ok(())
            }
        }
        let host = FakeHost::new();
        let mut model = OnboardingModel::new(Platform::Windows);
        model.load(&host);
        assert_eq!(model.step(), Step::Welcome);
        model.begin();
        assert_eq!(model.step(), Step::Agent);
        model.choose_agent(&host, "codex");
        model.continue_agent();
        assert_eq!(model.agent_screen(), AgentScreen::Models);
        model.show_step(Step::Apps);
        for expected in [Step::Voice, Step::Screen, Step::AboutYou, Step::Pet] {
            model.next();
            assert_eq!(model.step(), expected);
        }
        model.next();
        assert_eq!(model.step(), Step::Pet, "the pet is chosen, not skipped");
        assert!(!model.finished());
        model.choose_pet(&host, "p2");
        assert_eq!(model.step(), Step::Login);
        let login = Login(std::cell::Cell::new(false));
        assert!(model.confirm_login(&login));
        assert!(login.0.get(), "the switch is on by default and Continue applies it");
        assert_eq!(model.step(), Step::Ready);
        assert!(!model.finished(), "choosing the pet is not the end");
        model.finish();
        assert!(model.finished());
        assert_eq!(*host.calls.borrow(), ["set_agent codex", "select_pet p2"]);
        assert!(model.pets().iter().any(|p| p.id == "p2" && p.selected));
    }

    #[test]
    fn open_at_login_stays_on_a_refusal_and_a_second_continue_moves_on() {
        struct Refusing;
        impl crate::login_item::LoginService for Refusing {
            fn is_enabled(&self) -> bool {
                false
            }
            fn set_enabled(&self, _: bool) -> Result<(), String> {
                Err("the Run key refused the change".into())
            }
        }
        let mut model = OnboardingModel::new(Platform::Windows);
        model.show_step(Step::Login);
        assert!(!model.confirm_login(&Refusing));
        assert_eq!(model.login().error.as_deref(), Some("Windows did not allow it: the Run key refused the change"));
        assert_eq!(model.step(), Step::Login);
        assert!(model.confirm_login(&Refusing));
        assert_eq!(model.step(), Step::Ready);
        let rows = model.ready_rows();
        let row = rows.iter().find(|r| r.label == "Open at login").unwrap();
        assert_eq!(row.detail, "Off, Windows did not allow it");
    }

    #[test]
    fn back_returns_to_the_step_before() {
        let host = FakeHost::new();
        let mut model = OnboardingModel::new(Platform::Windows);
        model.load(&host);
        model.begin();
        model.show_step(Step::Ready);
        for expected in [
            Step::Login,
            Step::Pet,
            Step::AboutYou,
            Step::Screen,
            Step::Voice,
            Step::Apps,
            Step::Agent,
            Step::Welcome,
            Step::Welcome,
        ] {
            model.back();
            assert_eq!(model.step(), expected);
        }
    }

    #[test]
    fn back_inside_the_agent_step_leaves_its_screens_first() {
        let host = FakeHost::new();
        let mut model = OnboardingModel::new(Platform::Windows);
        model.load(&host);
        model.begin();
        model.select_builtin();
        model.continue_agent();
        assert_eq!(model.agent_screen(), AgentScreen::Builtin);
        model.continue_builtin();
        assert_eq!(model.agent_screen(), AgentScreen::Models);
        model.back();
        assert_eq!((model.step(), model.agent_screen()), (Step::Agent, AgentScreen::Builtin));
        model.back();
        assert_eq!((model.step(), model.agent_screen()), (Step::Agent, AgentScreen::Pick));
        model.back();
        assert_eq!(model.step(), Step::Welcome);
    }

    #[test]
    fn the_progress_line_counts_the_steps() {
        assert_eq!(Step::Welcome.progress_label(), "Welcome, 1 of 9");
        assert_eq!(Step::Agent.progress_label(), "Agent, 2 of 9");
        assert_eq!(Step::Agent.indicator(), "Agent \u{b7} 2 of 9");
        assert_eq!(Step::Apps.progress_label(), "Apps, 3 of 9");
        assert_eq!(Step::Voice.progress_label(), "Voice, 4 of 9");
        assert_eq!(Step::Screen.progress_label(), "Screen, 5 of 9");
        assert_eq!(Step::AboutYou.progress_label(), "About you, 6 of 9");
        assert_eq!(Step::Pet.progress_label(), "Pet, 7 of 9");
        assert_eq!(Step::Login.indicator(), "Open at login \u{b7} 8 of 9");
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
        // Another shortcut's combination is refused with its name, as on the Keyboard shortcuts page.
        assert_eq!(model.set_hotkey("Ctrl+Alt+V", &store), Err("Ctrl+Alt+V is already used by Voice note.".into()));
        assert_eq!(store.load().hotkey.as_deref(), Some("Ctrl+Shift+P"));
    }

    #[test]
    fn unpair_tells_the_host_then_forgets_the_pairing() {
        let dir = tempfile::tempdir().unwrap();
        let pairing_path = dir.path().join("p.json");
        std::fs::write(&pairing_path, "{}").unwrap();
        let pairing = PairingStore::with_store(&pairing_path, Box::new(crate::secret::MemoryStore::new()));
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
    fn unpair_says_so_when_the_token_item_stays_in_the_store() {
        use crate::secret::{MemoryStore, SecretStore, StoreError};
        let dir = tempfile::tempdir().unwrap();
        let memory = std::sync::Arc::new(MemoryStore::new());
        struct Shared(std::sync::Arc<MemoryStore>);
        impl SecretStore for Shared {
            fn kind(&self) -> crate::secret::TokenKeeping {
                self.0.kind()
            }
            fn put(&self, a: &str, s: &str) -> Result<(), StoreError> {
                self.0.put(a, s)
            }
            fn get(&self, a: &str) -> Result<Option<String>, StoreError> {
                self.0.get(a)
            }
            fn delete(&self, a: &str) -> Result<(), StoreError> {
                self.0.delete(a)
            }
        }
        let pairing = PairingStore::with_store(dir.path().join("p.json"), Box::new(Shared(memory.clone())));
        pairing
            .save(&crate::pairing::Pairing {
                base_url: "http://127.0.0.1:1".into(),
                token: "tok-unpair-1".into(),
                device_id: "dev_1".into(),
                node_id: None,
                host_name: None,
                fingerprint: None,
                pairing_id: None,
            })
            .unwrap();
        memory.fail_delete_with(Some(StoreError::Locked("the keychain is locked".into())));
        let mut model = SettingsModel::new("PC", None);
        assert!(model.unpair(&FakeHost::new(), &pairing).is_ok());
        let error = model.error().unwrap();
        assert!(error.contains("still in the Keychain") && error.contains("locked"), "{error}");
        assert!(!error.contains("tok-unpair-1"));
        assert!(!dir.path().join("p.json").exists());
    }

    #[test]
    fn settings_open_on_general_and_list_the_tabs_in_the_macs_order() {
        assert_eq!(SettingsTab::default(), SettingsTab::General);
        let labels: Vec<_> = SettingsTab::ALL.iter().map(|t| t.label()).collect();
        assert_eq!(
            labels,
            [
                "General", "Keyboard shortcuts", "Permissions", "Memory", "Inbox", "Prompts", "Writing style", "Automations", "Integrations", "Connect apps",
                "API keys", "Voice", "Models", "Meetings", "Usage", "Screen", "Desktop agent", "Devices"
            ]
        );
    }

    #[test]
    fn only_the_mac_lists_the_desktop_agent_and_it_follows_screen() {
        let mac = SettingsTab::for_platform(Platform::Mac);
        let screen = mac.iter().position(|t| *t == SettingsTab::Screen).unwrap();
        assert_eq!(mac[screen + 1], SettingsTab::DesktopAgent);
        assert_eq!(mac.len(), SettingsTab::ALL.len());
        for platform in [Platform::Windows, Platform::Linux] {
            let tabs = SettingsTab::for_platform(platform);
            assert!(!tabs.contains(&SettingsTab::DesktopAgent), "{platform:?}");
            assert_eq!(tabs.len(), SettingsTab::ALL.len() - 1);
        }
    }
}
