//! The words and states of the first-run window that more than one step shares: the privacy line, the agent cards, the voice
//! download rows and the table on the last step. The Mac's wording, with "this Mac" turned into what applies on the platform.
//! No GUI code.

use crate::onboarding_steps::HOST_ANSWER;
use crate::setup::{AgentRow, AgentState, OnboardingModel, PetDraw, Platform, SettingsTab, Step};
use crate::speech_models::{size_text, ModelsState};

/// Where the server this app talks to keeps the data.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Place {
    /// The server runs on this computer, so its data folder is a folder here.
    ThisComputer,
    /// The server runs on another computer. The name is `None` when the pairing has none.
    Server(Option<String>),
}

impl Place {
    /// `same_computer` is `Pairing::is_same_computer()`. `host_name` is the pairing's name, which the app falls back to the
    /// server's address for when the pairing has none. An address is not a name, so it counts as unnamed.
    pub fn of(same_computer: bool, host_name: &str) -> Self {
        let name = host_name.trim();
        if same_computer {
            Place::ThisComputer
        } else if name.is_empty() || name.contains("://") {
            Place::Server(None)
        } else {
            Place::Server(Some(name.to_string()))
        }
    }
}

/// The line in the footer of every step. On this computer it names the folder the bundled server keeps (`DataFolder.resolve`:
/// `~/.ironpet`, and `%LOCALAPPDATA%\IronPet` on Windows). With a server on another computer the data is there, so it names no folder.
pub fn privacy_line(platform: Platform, place: &Place) -> String {
    match (place, platform) {
        (Place::Server(Some(name)), _) => format!("Your chats and notes are kept on {name}, the computer this app is connected to."),
        (Place::Server(None), _) => "Your chats and notes are kept on the server you connected to.".into(),
        (Place::ThisComputer, Platform::Windows) => "Your chats and notes stay on this PC in %LOCALAPPDATA%\\IronPet.".into(),
        (Place::ThisComputer, Platform::Mac) => "Your chats and notes stay on this Mac in ~/.ironpet.".into(),
        (Place::ThisComputer, Platform::Linux) => "Your chats and notes stay on this PC in ~/.ironpet.".into(),
    }
}

/// "this PC" or "this Mac", for the lines that name the computer.
pub fn computer(platform: Platform) -> &'static str {
    match platform {
        Platform::Mac => "this Mac",
        _ => "this PC",
    }
}

// Welcome

pub const WELCOME_LIVES: &str = "I live on your desktop and help with your day: I read your mail and calendar when you let me, remember what you're working on, and nudge you before things slip.";
pub const WELCOME_SETUP: &str = "Setup takes about 3 minutes, and you can skip anything.";

// Agent

/// The agents the cards list in the order the Mac lists them, with the glyph colour of each card.
pub const AGENT_ORDER: [&str; 4] = ["claude", "codex", "gemini", "cursor"];

pub const AGENT_NOTE: &str = "You can switch agents any time in Settings, and add more for background work.";
pub const AGENT_NONE_NOTE: &str = "Install one later and I'll offer to switch.";
pub const AGENT_ACP: &str = "+ Another ACP agent";
pub const BUILTIN_TITLE: &str = "Built-in agent";
pub const BUILTIN_BADGE: &str = "Only if you have nothing else";
pub const BUILTIN_DETAIL: &str = "I download a small agent and you add an API key for the AI model.";
pub const BUILTIN_UNAVAILABLE: &str = "Not on this PC yet";

pub const BUILTIN_ALONE_TITLE: &str = "Built-in agent, no setup needed";
pub const BUILTIN_ALONE_BADGE: &str = "Selected for you";
pub const BUILTIN_ALONE_DETAIL: &str = "I download a small agent and you add an API key for the AI model. Nothing else to install.";
pub const BUILTIN_BUBBLE: &str = "Built-in it is. I'm fetching it now, you can keep going while it downloads.";
pub const BUILTIN_WAITING: &str = "Waiting to start.";
pub const BUILTIN_KEY_BUBBLE: &str = "Which AI model should I use? You bring the key, and you pay the provider for what I use.";
pub const BUILTIN_KEY_NOTE: &str = "I keep the key in the host's secret store, not in a file. Only the model provider ever sees it.";
pub const BUILTIN_KEY_PLACEHOLDER: &str = "Paste a key";
pub const MODELS_CHAT: (&str, &str) = ("Chat", "The model for our conversations. Faster models reply sooner; stronger ones handle bigger tasks.");
pub const MODELS_SUMMARY: (&str, &str) =
    ("Meeting summaries", "Summarises meeting transcripts. Runs after each meeting; a smaller model is usually enough.");
pub const MODELS_NOTE: &str = "Change either one later in Settings.";
pub const MODELS_DEFAULTS: &str = "Use the agent's default for both";

/// What the pet says over the two model pop-ups.
pub fn models_line(agent: &str, list: &crate::setup::ModelList) -> String {
    use crate::setup::ModelList;
    match list {
        ModelList::Loading => format!("Let me ask {agent} which models it offers."),
        ModelList::Unavailable => format!("Which models should I use? I'll use {agent}'s default for now."),
        ModelList::Loaded(models) => {
            let names: Vec<&str> = models.iter().take(3).map(|m| m.name.as_str()).collect();
            let end = if models.len() > 3 { " and more." } else { "." };
            format!("Which models should I use? {agent} offers {}{end}", names.join(", "))
        }
    }
}

/// The note under the pop-ups.
pub fn models_note(agent: &str, list: &crate::setup::ModelList) -> String {
    match list {
        crate::setup::ModelList::Unavailable => format!("I couldn't read {agent}'s model list. The list fills in after your first chat."),
        _ => MODELS_NOTE.to_string(),
    }
}

pub const LOGIN_BUBBLE: &str = "Want me back after a restart? I can open when you log in, so I'm already here.";
pub const LOGIN_SWITCH: &str = "Open IronPet when I log in";

/// What the pet says over the cards. `rows` are the agents the host found.
pub fn agent_intro(rows: &[AgentRow], platform: Platform) -> String {
    let names: Vec<&str> = rows.iter().map(|r| r.name.as_str()).collect();
    let computer = computer(platform);
    let pick = rows.iter().find(|r| r.current).or_else(|| rows.first());
    match (names.as_slice(), pick) {
        ([], _) | (_, None) => format!("I didn't find an AI agent on {computer}. Install Claude Code, Codex or Cursor and I'll use it."),
        ([one], Some(_)) => format!("You already have {one}. I'll use it unless you pick another."),
        ([init @ .., last], Some(pick)) => format!(
            "You already have {} and {last}. I'll use {} unless you pick another.",
            init.join(", "),
            pick.name
        ),
    }
}

/// The line under an agent's name on its card.
pub fn agent_detail(row: &AgentRow) -> String {
    match row.state {
        AgentState::NeedsSignIn => format!("Needs you to sign in to {}. I show how after you continue.", row.name),
        _ => format!("Uses your existing {} sign-in.", row.name),
    }
}

/// The word on the badge beside the name, and whether it is a good state.
pub fn agent_badge(row: &AgentRow) -> (&'static str, bool) {
    match row.state {
        AgentState::Found => ("Detected", true),
        AgentState::NeedsSignIn => ("Needs sign-in", false),
        AgentState::SignedIn => ("Signed in", true),
    }
}

/// The label on the pill at the right of a card.
pub fn agent_pill(row: &AgentRow) -> &'static str {
    if row.current {
        "Selected"
    } else {
        "Use this"
    }
}

// Voice

pub const VOICE_HOST_TITLE: &str = "On the host";
pub const VOICE_HOST_DETAIL: &str = "Works offline. Nothing you say leaves the host.";
pub const VOICE_API_TITLE: &str = "Use an API";
pub const VOICE_API_DETAIL: &str = "Any OpenAI-compatible speech API. Faster to set up, but audio goes to that provider.";
pub const VOICE_API_KEY_NOTE: &str = "The host keeps the key and never sends it back. A local server needs none.";
pub const VOICE_USER_BUBBLE: &str = "On the host (private, works offline)";
pub const VOICE_DOWNLOADING_BUBBLE: &str = "Downloading my ears and my voice. This runs in the background, so feel free to continue.";

/// One row of the voice download list.
#[derive(Debug, Clone, PartialEq)]
pub struct VoiceRow {
    /// "Speech to text" or "Text to speech", and the model's name.
    pub title: String,
    pub model: String,
    /// "500 MB" before the download, then "335 MB of 500 MB", then the size on disk, then "Waiting" or the failure.
    pub status: String,
    /// 0 to 1, for the bar.
    pub fraction: f64,
    pub failed: bool,
}

fn row_title(id: &str, title: &str) -> String {
    if id.contains("tts") || title.to_lowercase().contains("text to speech") || title.to_lowercase().contains("speaking") {
        "Text to speech".into()
    } else {
        "Speech to text".into()
    }
}

/// The rows of the models the host needs for voice. Only the required ones.
pub fn voice_rows(state: &ModelsState) -> Vec<VoiceRow> {
    state
        .models
        .iter()
        .filter(|m| m.required)
        .map(|m| {
            let (status, fraction) = match m.state.as_str() {
                "downloading" => (
                    format!(
                        "{} of {}",
                        size_text((m.fraction * m.estimated_bytes as f64) as i64),
                        size_text(m.estimated_bytes)
                    ),
                    m.fraction,
                ),
                "ready" => (size_text(m.bytes_on_disk), 1.0),
                "failed" => ("Waiting".into(), 0.0),
                _ => ("Waiting".into(), 0.0),
            };
            VoiceRow {
                title: row_title(&m.id, &m.title),
                model: if m.model_name.is_empty() { m.title.clone() } else { m.model_name.clone() },
                status,
                fraction,
                failed: m.state == "failed",
            }
        })
        .collect()
}

/// One model the "On the host" card lists before the download: what it does, its name and its size.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlanRow {
    pub title: String,
    pub model: String,
    pub size: String,
}

/// The models the host would download, and the total line, such as "about 610 MB".
pub fn voice_plan(state: &ModelsState) -> (Vec<PlanRow>, String) {
    let rows: Vec<PlanRow> = state
        .models
        .iter()
        .filter(|m| m.required)
        .map(|m| PlanRow {
            title: row_title(&m.id, &m.title),
            model: if m.model_name.is_empty() { m.title.clone() } else { m.model_name.clone() },
            size: size_text(m.estimated_bytes),
        })
        .collect();
    let bytes: i64 = state.models.iter().filter(|m| m.required).map(|m| m.estimated_bytes).sum();
    let total = if state.total_bytes > 0 { state.total_bytes } else { bytes };
    (rows, format!("about {}", size_text(total)))
}

pub const PERMISSION_ACCESSIBILITY: (&str, &str) = (
    "Accessibility",
    "Needed to read the text of the window you're using. A Mac host asks for it on its own screen. A Windows or Linux host needs none.",
);
pub const PERMISSION_RECORDING: (&str, &str) = (
    "Screen Recording",
    "Only for reading text from images. A Mac host asks for it on its own screen. A Windows or Linux host needs none.",
);
pub const PERMISSION_WHERE: &str = "Asked on the host";

/// How far the required downloads are, from 0 to 1. None when there is nothing to download.
pub fn download_fraction(state: &ModelsState) -> Option<f64> {
    let required: Vec<_> = state.models.iter().filter(|m| m.required).collect();
    let total: f64 = required.iter().map(|m| m.estimated_bytes.max(1) as f64).sum();
    if required.is_empty() || total <= 0.0 {
        return None;
    }
    let done: f64 = required
        .iter()
        .map(|m| {
            let f = if m.state == "ready" { 1.0 } else { m.fraction.clamp(0.0, 1.0) };
            f * m.estimated_bytes.max(1) as f64
        })
        .sum();
    Some(done / total)
}

/// What the voice row of the last step says for the host's own models, with whether the choice is in place.
pub fn voice_detail(state: Option<&ModelsState>) -> (String, bool) {
    let Some(state) = state else {
        return (HOST_ANSWER.into(), true);
    };
    if state.ready {
        return (HOST_ANSWER.into(), true);
    }
    if state.models.iter().any(|m| m.required && m.state == "failed") {
        return (format!("{HOST_ANSWER} \u{b7} download failed, retry in Settings"), false);
    }
    if state.downloading {
        let percent = download_fraction(state).map_or(0, |f| (f * 100.0).floor() as i64);
        return (format!("{HOST_ANSWER} \u{b7} downloading {percent}%"), false);
    }
    (format!("{HOST_ANSWER} \u{b7} models not downloaded yet, download them in Settings"), false)
}

// Pet

pub const PET_FIELD: &str = "Describe it: a red fox with a scarf";
pub const PET_NOTE: &str = "The agent draws it in the background. I'll use the pet you picked until it's ready, then tell you.";

/// The line under the description field, and whether it is a warning.
pub fn pet_note(draw: &PetDraw, picked: &str) -> (String, bool) {
    match draw {
        PetDraw::Idle => (PET_NOTE.into(), false),
        PetDraw::Drawing(text) => (format!("Drawing \"{text}\" in the background. I'll keep {picked} until it's ready."), false),
        PetDraw::Ready { description, name } => (format!("Drew \"{description}\". {name} is your pet now."), false),
        PetDraw::Failed { reason, .. } => (format!("Could not draw it: {reason} I'll keep {picked}."), true),
    }
}

pub const PET_BUBBLE: &str = "Last fun part. Pick your companion. I'll look like this on your desktop and in chat.";

// Ready

pub const READY_BUBBLE: &str = "All set! Here's what we picked.";
pub const READY_BUBBLE_EMPTY: &str = "All set!";
pub const SHORTCUT_HINT: &str = "Open chat with me from anywhere";

/// The keys of a shortcut as chips: "Ctrl+Alt+Space" is Ctrl, Alt and Space.
pub fn shortcut_keys(hotkey: &str) -> Vec<String> {
    hotkey.split('+').map(str::trim).filter(|k| !k.is_empty()).map(str::to_string).collect()
}

/// How a row of the table ends.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mark {
    /// A check: the choice is in place.
    Done,
    /// A circled arrow: the choice is made but something is still running or failed.
    Pending,
    /// "Set up in Settings", a link to the page.
    Skipped(SettingsTab),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReadyRow {
    pub label: &'static str,
    pub detail: String,
    pub mark: Mark,
}

impl OnboardingModel {
    /// The table of the last step: what was chosen at each step, one row each.
    pub fn ready_rows(&self) -> Vec<ReadyRow> {
        let mut rows = Vec::new();
        let computer = computer(self.platform());
        if let Some(answer) = self.answers.get(&Step::Agent) {
            rows.push(ReadyRow { label: "Agent", detail: answer.clone(), mark: Mark::Done });
        } else if let Some(agent) = self.chosen() {
            let signed_in = self.agents().iter().any(|r| r.id == agent.id && r.state == AgentState::SignedIn);
            let detail = if signed_in {
                format!("{} \u{b7} signed in", agent.name)
            } else {
                format!("{} \u{b7} found on {computer}", agent.name)
            };
            rows.push(ReadyRow { label: "Agent", detail, mark: Mark::Done });
        }
        let page = |step: Step| match step {
            Step::Apps => SettingsTab::Connections,
            Step::Voice => SettingsTab::Voice,
            Step::Screen => SettingsTab::Screen,
            _ => SettingsTab::Memory,
        };
        for (label, step) in [("Apps", Step::Apps), ("Voice", Step::Voice), ("Screen", Step::Screen), ("About you", Step::AboutYou)] {
            let answer = self.answers.get(&step);
            let row = match answer {
                None => ReadyRow { label, detail: "Skipped".into(), mark: Mark::Skipped(page(step)) },
                Some(answer) if step == Step::Voice && answer == HOST_ANSWER => {
                    let (detail, done) = voice_detail(self.speech.as_ref());
                    ReadyRow { label, detail, mark: if done { Mark::Done } else { Mark::Pending } }
                }
                Some(answer) => ReadyRow { label, detail: answer.clone(), mark: Mark::Done },
            };
            rows.push(row);
        }
        if let Some(pet) = self.pets().iter().find(|p| p.selected) {
            rows.push(ReadyRow { label: "Pet", detail: pet.name.clone(), mark: Mark::Done });
        }
        let login = match self.answers.get(&Step::Login) {
            Some(answer) if answer == "On" => ReadyRow { label: "Open at login", detail: answer.clone(), mark: Mark::Done },
            Some(answer) => ReadyRow { label: "Open at login", detail: answer.clone(), mark: Mark::Skipped(SettingsTab::General) },
            None => ReadyRow { label: "Open at login", detail: "Skipped".into(), mark: Mark::Skipped(SettingsTab::General) },
        };
        rows.push(login);
        rows
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::speech_models::ModelRow;

    fn row(id: &str, name: &str, state: AgentState, current: bool) -> AgentRow {
        AgentRow { id: id.into(), name: name.into(), state, current }
    }

    fn model_row(id: &str, state: &str, fraction: f64, estimated: i64) -> ModelRow {
        ModelRow {
            id: id.into(),
            title: id.into(),
            model_name: String::new(),
            state: state.into(),
            fraction,
            message: None,
            bytes_on_disk: if state == "ready" { estimated } else { 0 },
            estimated_bytes: estimated,
            required: true,
        }
    }

    #[test]
    fn the_privacy_line_names_the_computer_and_its_folder() {
        let here = Place::ThisComputer;
        assert_eq!(privacy_line(Platform::Mac, &here), "Your chats and notes stay on this Mac in ~/.ironpet.");
        assert_eq!(privacy_line(Platform::Linux, &here), "Your chats and notes stay on this PC in ~/.ironpet.");
        assert_eq!(privacy_line(Platform::Windows, &here), "Your chats and notes stay on this PC in %LOCALAPPDATA%\\IronPet.");
    }

    #[test]
    fn the_privacy_line_names_the_server_when_it_is_on_another_computer() {
        let named = Place::of(false, "studio");
        let unnamed = Place::of(false, "");
        for platform in [Platform::Mac, Platform::Linux, Platform::Windows] {
            assert_eq!(
                privacy_line(platform, &named),
                "Your chats and notes are kept on studio, the computer this app is connected to."
            );
            assert_eq!(privacy_line(platform, &unnamed), "Your chats and notes are kept on the server you connected to.");
            for place in [&named, &unnamed] {
                let line = privacy_line(platform, place);
                assert!(!line.contains(".ironpet") && !line.contains("LOCALAPPDATA"), "{line}");
            }
        }
    }

    #[test]
    fn a_place_comes_from_the_pairing() {
        assert_eq!(Place::of(true, "studio"), Place::ThisComputer);
        assert_eq!(Place::of(false, " studio "), Place::Server(Some("studio".into())));
        // The app uses the address when the pairing has no name.
        assert_eq!(Place::of(false, "https://192.168.1.20:47382"), Place::Server(None));
    }

    #[test]
    fn the_agent_intro_counts_the_agents_found() {
        let both = [row("claude", "Claude Code", AgentState::Found, true), row("codex", "Codex", AgentState::Found, false)];
        assert_eq!(
            agent_intro(&both, Platform::Windows),
            "You already have Claude Code and Codex. I'll use Claude Code unless you pick another."
        );
        assert_eq!(
            agent_intro(&both[..1], Platform::Windows),
            "You already have Claude Code. I'll use it unless you pick another."
        );
        assert!(agent_intro(&[], Platform::Windows).starts_with("I didn't find an AI agent on this PC."));
    }

    #[test]
    fn a_card_says_selected_for_the_current_agent_only() {
        let rows = [row("claude", "Claude Code", AgentState::Found, true), row("codex", "Codex", AgentState::NeedsSignIn, false)];
        assert_eq!(agent_pill(&rows[0]), "Selected");
        assert_eq!(agent_pill(&rows[1]), "Use this");
        assert_eq!(agent_badge(&rows[0]), ("Detected", true));
        assert_eq!(agent_badge(&rows[1]), ("Needs sign-in", false));
        assert_eq!(agent_detail(&rows[0]), "Uses your existing Claude Code sign-in.");
    }

    #[test]
    fn the_voice_row_follows_the_downloads() {
        let mut state = ModelsState {
            models: vec![model_row("stt", "downloading", 0.67, 500_000_000), model_row("tts", "notDownloaded", 0.0, 110_000_000)],
            downloading: true,
            ..Default::default()
        };
        let rows = voice_rows(&state);
        assert_eq!(rows[0].status, "335 MB of 500 MB");
        assert_eq!(rows[1].status, "Waiting");
        assert_eq!(voice_detail(Some(&state)), ("On the host \u{b7} downloading 54%".to_string(), false));
        state.models[0].state = "failed".into();
        state.downloading = false;
        assert_eq!(voice_detail(Some(&state)).0, "On the host \u{b7} download failed, retry in Settings");
        state.ready = true;
        assert_eq!(voice_detail(Some(&state)), ("On the host".to_string(), true));
    }

    #[test]
    fn the_pet_note_follows_the_draw() {
        assert!(!pet_note(&PetDraw::Idle, "Ghost").1);
        assert_eq!(
            pet_note(&PetDraw::Drawing("a red fox".into()), "Ghost").0,
            "Drawing \"a red fox\" in the background. I'll keep Ghost until it's ready."
        );
        let failed = PetDraw::Failed { description: "x".into(), reason: "The agent stopped.".into() };
        assert_eq!(pet_note(&failed, "Ghost"), ("Could not draw it: The agent stopped. I'll keep Ghost.".to_string(), true));
    }

    #[test]
    fn the_plan_lists_each_required_model_with_its_size_and_the_total() {
        let state = ModelsState {
            models: vec![model_row("stt", "notDownloaded", 0.0, 500_000_000), model_row("tts", "notDownloaded", 0.0, 110_000_000)],
            total_bytes: 610_000_000,
            ..Default::default()
        };
        let (rows, total) = voice_plan(&state);
        assert_eq!(rows.iter().map(|r| r.size.as_str()).collect::<Vec<_>>(), ["500 MB", "110 MB"]);
        assert_eq!(total, "about 610 MB");
    }

    #[test]
    fn a_hotkey_becomes_one_chip_per_key() {
        assert_eq!(shortcut_keys("Ctrl+Alt+Space"), ["Ctrl", "Alt", "Space"]);
    }

    #[test]
    fn the_ready_table_marks_a_skipped_step_with_its_settings_page() {
        let model = OnboardingModel::new(Platform::Windows).with_answer(Step::Apps, "Gmail, Google Calendar");
        let rows = model.ready_rows();
        let apps = rows.iter().find(|r| r.label == "Apps").unwrap();
        assert_eq!((apps.detail.as_str(), apps.mark), ("Gmail, Google Calendar", Mark::Done));
        let about = rows.iter().find(|r| r.label == "About you").unwrap();
        assert_eq!((about.detail.as_str(), about.mark), ("Skipped", Mark::Skipped(SettingsTab::Memory)));
    }

    #[test]
    fn the_pet_names_up_to_three_models_and_says_when_it_cannot_read_them() {
        use crate::onboarding_agent::ModelChoice;
        use crate::setup::ModelList;
        let m = |name: &str| ModelChoice { id: name.to_lowercase(), name: name.into() };
        let three = ModelList::Loaded(vec![m("Opus 4.5"), m("Sonnet 4.5 (default)"), m("Haiku 4.5 (fast, cheaper)")]);
        assert_eq!(
            models_line("Claude Code", &three),
            "Which models should I use? Claude Code offers Opus 4.5, Sonnet 4.5 (default), Haiku 4.5 (fast, cheaper)."
        );
        let four = ModelList::Loaded(vec![m("A"), m("B"), m("C"), m("D")]);
        assert!(models_line("X", &four).ends_with("offers A, B, C and more."));
        assert_eq!(models_line("Codex", &ModelList::Unavailable), "Which models should I use? I'll use Codex's default for now.");
        assert_eq!(models_note("Codex", &ModelList::Unavailable), "I couldn't read Codex's model list. The list fills in after your first chat.");
        assert_eq!(models_note("Codex", &three), MODELS_NOTE);
    }
}
