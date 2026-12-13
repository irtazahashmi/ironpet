//! The first-run steps after sign-in: Apps, Voice, Screen and About you. Each reads and changes the host through the same calls as the
//! matching Settings tab (`PagesHost`), with the Mac's wording. The order and numbering of the steps are in `setup.rs`. No GUI code.

use std::collections::BTreeMap;

use serde_json::json;

use crate::connections::{Account, Status};
use crate::pages::PagesHost;
use crate::settings_form::SettingsForm;
use crate::setup::{OnboardingModel, Step};

// Apps

/// An app the Apps step offers. Each slug is one Composio reports.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Tile {
    pub slug: &'static str,
    pub name: &'static str,
}

pub const TILES: [Tile; 6] = [
    Tile { slug: "gmail", name: "Gmail" },
    Tile { slug: "googlecalendar", name: "Google Calendar" },
    Tile { slug: "slack", name: "Slack" },
    Tile { slug: "notion", name: "Notion" },
    Tile { slug: "outlook", name: "Outlook" },
    Tile { slug: "github", name: "GitHub" },
];

pub const APPS_BUBBLE: &str = "Connect your apps so I can help with mail, calendar and chats.";
pub const APPS_ABOUT: &str = "I use Composio for this. It handles the sign-in with each app, so I can read and act only where you allow it.";
pub const APPS_PRIVACY: &str = "Composio stores the connections. ironpet never sees your passwords, and you can disconnect any app from Composio or from Settings.";

/// Whether Composio reports the app as connected.
pub fn tile_connected(status: &Status, slug: &str) -> bool {
    status.apps.iter().any(|a| a.slug == slug && a.connected)
}

/// The names of the offered apps that are connected, in the order of the tiles.
pub fn connected_names(status: &Status) -> Vec<&'static str> {
    TILES.iter().filter(|t| tile_connected(status, t.slug)).map(|t| t.name).collect()
}

/// What the pet says once the person is signed in.
pub fn apps_summary(status: &Status) -> String {
    let names = connected_names(status);
    match names.as_slice() {
        [] => "You're in. Pick the apps you want me to use.".into(),
        [one] => format!("You're in. {one} is connected, so I can start there."),
        [init @ .., last] => format!("You're in. {} and {last} are connected.", init.join(", ")),
    }
}

/// The line the ready screen shows. None while the person is not signed in, which leaves the step unanswered.
pub fn apps_answer(status: &Status) -> Option<String> {
    if status.state != "signed_in" {
        return None;
    }
    let names = connected_names(status);
    Some(if names.is_empty() { "Signed in to Composio".into() } else { names.join(", ") })
}

// Voice

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VoiceChoice {
    Host,
    Server,
}

pub const VOICE_BUBBLE: &str = "Want to talk to me? I can listen when you hold a shortcut and answer out loud.";
pub const HOST_ANSWER: &str = "On the host";
pub const SERVER_ANSWER: &str = "Speech API";

/// The base address as the server settings take it: no spaces, no trailing slash.
pub fn clean_url(text: &str) -> String {
    text.trim().trim_end_matches('/').to_string()
}

/// "Speech API · api.openai.com", as the Mac words the answer.
pub fn server_answer(url: &str) -> String {
    let host = url::Url::parse(url).ok().and_then(|u| u.host_str().map(str::to_string));
    format!("{SERVER_ANSWER} \u{b7} {}", host.unwrap_or_else(|| url.to_string()))
}

// Screen

pub const SCREEN_BUBBLE: &str = "Want me to remember what's on your screen? Then I can find things you saw, even when you forgot where.";
pub const SCREEN_DOES: &str = "I read the text of the window you're using, through Accessibility. Later you or your agents can ask \"what was that error I saw this morning?\"";
pub const SCREEN_NEEDS: &str = "Capture runs on the host computer, so a permission it needs is asked for there, not here. A Mac host needs Accessibility, and Screen Recording for reading images. A Windows or Linux host captures through its own adapter and has no such prompt.";
pub const REMEMBER_HELP: &str = "Off until you turn it on. On a Mac host it needs the Accessibility permission.";
pub const IMAGES_HELP: &str = "When a window has no text, the host takes a screenshot and reads it. The image is never saved. On a Mac host it needs Screen Recording.";

pub fn screen_private(days: i64) -> String {
    format!("Kept redacted in ironpet's database on the host, never uploaded. Deleted after {days} days. Password managers are never read.")
}

pub const RETENTION_OPTIONS: [i64; 5] = [7, 14, 30, 90, 365];

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScreenChoices {
    pub remember: bool,
    pub read_images: bool,
    pub retention_days: i64,
}

impl Default for ScreenChoices {
    fn default() -> Self {
        Self { remember: false, read_images: false, retention_days: 30 }
    }
}

impl ScreenChoices {
    pub fn from_form(form: &SettingsForm) -> Self {
        Self {
            remember: form.bool("screenCapture.enabled"),
            read_images: form.bool("screenCapture.ocr"),
            retention_days: form.int("screenCapture.retentionDays").unwrap_or(30),
        }
    }

    /// The retention choices, with the saved value always among them.
    pub fn retention_options(&self) -> Vec<i64> {
        let mut options = RETENTION_OPTIONS.to_vec();
        if !options.contains(&self.retention_days) {
            options.push(self.retention_days);
            options.sort_unstable();
        }
        options
    }

    /// The line the ready screen shows.
    pub fn summary(&self) -> String {
        if !self.remember {
            return "Off".into();
        }
        let mut line = format!("On \u{b7} kept {} days", self.retention_days);
        if self.read_images {
            line.push_str(" \u{b7} reads images");
        }
        line
    }
}

// About you

pub const ABOUT_INTRO: &str = "Now a few questions so I know how to help. Short answers are fine.";
pub const ABOUT_THANKS: &str = "Thanks. Here's what I'll do for you:";
pub const ABOUT_CHANGE_PROMPT: &str = "Which answer do you want to change?";
pub const ABOUT_CHANGING: &str = "Sure, what would you like to say now?";
/// The desktop host has no route that stores the answers, so the screen says they stay in this window.
pub const ABOUT_PRIVACY: &str = "Your answers stay in this window for now. Saving them to the host's memory needs a host route that does not exist yet.";

/// The longest free-text answer, so it fits one memory fact.
pub const MAX_OTHER: usize = 80;

const WEEKDAYS_9_TO_6: &str = "Weekdays, 9 to 6";
const ANY_TIME: &str = "Any time";
const QUIETLY: &str = "Quietly, only when it matters";

/// The five questions, in the order the pet asks them.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Question {
    Days,
    Hours,
    Nudging,
    Offload,
    Forgetting,
}

impl Question {
    pub const ALL: [Question; 5] = [Self::Days, Self::Hours, Self::Nudging, Self::Offload, Self::Forgetting];

    pub fn prompt(self) -> &'static str {
        match self {
            Self::Days => "What fills most of your days?",
            Self::Hours => "When do you usually work?",
            Self::Nudging => "How should I nudge you?",
            Self::Offload => "Got it. What would you love to take off your plate? Pick as many as you like.",
            Self::Forgetting => "What do you keep forgetting or dropping?",
        }
    }

    pub fn multiple(self) -> bool {
        matches!(self, Self::Offload | Self::Forgetting)
    }

    pub fn chips(self) -> &'static [&'static str] {
        match self {
            Self::Days => &["Meetings and email", "Focused work, like coding or writing", "Calls and talking to people", "A bit of everything"],
            Self::Hours => &[WEEKDAYS_9_TO_6, "Weekdays, 8 to 4", "Weekdays, 10 to 7", ANY_TIME],
            Self::Nudging => &[QUIETLY, "Proactively, when I could use a nudge"],
            Self::Offload => &[
                "Staying on top of email",
                "Remembering follow-ups",
                "Prepping for meetings",
                "Tracking tasks across tools",
                "Writing and replies",
            ],
            Self::Forgetting => &["Replying to people", "Follow-ups after meetings", "Small promises I make", "Deadlines"],
        }
    }

    /// How the answer reads in memory, ahead of the person's words.
    pub fn memory_lead(self) -> &'static str {
        match self {
            Self::Days => "Spends most days on",
            Self::Hours => "Usually works",
            Self::Nudging => "Prefers to be nudged",
            Self::Offload => "Would like help with",
            Self::Forgetting => "Often forgets or drops",
        }
    }

    /// The chip that picks this question in "Change something".
    pub fn change_label(self) -> &'static str {
        match self {
            Self::Days => "My days",
            Self::Hours => "Working hours",
            Self::Nudging => "How you nudge me",
            Self::Offload => "What to take off my plate",
            Self::Forgetting => "What I forget",
        }
    }
}

/// One answer: the chips picked and the person's own words, kept as typed up to `MAX_OTHER` characters.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Answer {
    pub picks: Vec<String>,
    pub other: String,
}

impl Answer {
    pub fn new(picks: Vec<String>, other: &str) -> Self {
        Self { picks, other: other.trim().chars().take(MAX_OTHER).collect() }
    }

    /// Picks first, then the free text.
    pub fn values(&self) -> Vec<String> {
        let mut values = self.picks.clone();
        if !self.other.is_empty() {
            values.push(self.other.clone());
        }
        values
    }

    pub fn is_empty(&self) -> bool {
        self.picks.is_empty() && self.other.is_empty()
    }

    pub fn text(&self) -> String {
        self.values().join(", ")
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Phase {
    Asking(Question),
    Summary,
}

/// The About you chat: which question is up, what was answered and the summary the pet gives back. It holds no UI.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AboutYou {
    answers: BTreeMap<Question, Answer>,
    phase: Phase,
    /// Set by "Change something": after the one answer changes, the chat goes straight back to the summary.
    returns_to_summary: bool,
}

impl Default for AboutYou {
    fn default() -> Self {
        Self { answers: BTreeMap::new(), phase: Phase::Asking(Question::Days), returns_to_summary: false }
    }
}

impl AboutYou {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn phase(&self) -> Phase {
        self.phase
    }

    /// The question that waits for an answer.
    pub fn question(&self) -> Option<Question> {
        match self.phase {
            Phase::Asking(q) => Some(q),
            Phase::Summary => None,
        }
    }

    pub fn is_changing(&self) -> bool {
        self.returns_to_summary
    }

    pub fn answer_of(&self, question: Question) -> Option<&Answer> {
        self.answers.get(&question)
    }

    pub fn answer_count(&self) -> usize {
        self.answers.len()
    }

    /// The questions already answered, in order, for the chat to replay above the one that is up.
    pub fn history(&self) -> Vec<(Question, &Answer)> {
        Question::ALL.iter().filter_map(|q| self.answers.get(q).map(|a| (*q, a))).collect()
    }

    /// Records the answer to the current question and moves on. An empty answer is ignored.
    pub fn answer(&mut self, picks: Vec<String>, other: &str) {
        let Phase::Asking(question) = self.phase else {
            return;
        };
        let answer = Answer::new(picks, other);
        if answer.is_empty() {
            return;
        }
        self.answers.insert(question, answer);
        let next = Question::ALL.iter().position(|q| *q == question).map(|i| i + 1).and_then(|i| Question::ALL.get(i));
        self.phase = match next {
            Some(next) if !self.returns_to_summary => Phase::Asking(*next),
            _ => Phase::Summary,
        };
        self.returns_to_summary = false;
    }

    /// "Change something": asks `question` again. The old answer stays until a new one replaces it.
    pub fn change(&mut self, question: Question) {
        if self.phase == Phase::Summary {
            self.returns_to_summary = true;
            self.phase = Phase::Asking(question);
        }
    }

    /// One fact per answered question, with the person's words as typed. This is what memory would hold.
    pub fn facts(&self) -> Vec<String> {
        self.history().into_iter().map(|(q, a)| format!("{}: {}", q.memory_lead(), a.text())).collect()
    }

    /// Three or four sentences on what the pet will do, built from the answers. Always ends on how it will nudge.
    pub fn summary(&self) -> Vec<String> {
        let mut lines: Vec<String> = Vec::new();
        if let Some(offload) = self.answers.get(&Question::Offload) {
            lines.extend(offload.values().iter().take(2).map(|item| offload_line(item)));
        }
        if let Some(forgetting) = self.answers.get(&Question::Forgetting) {
            lines.push(format!("I'll remind you before these slip: {}.", forgetting.values().join("; ")));
        }
        if lines.len() < 2 {
            if let Some(days) = self.answers.get(&Question::Days) {
                lines.push(format!(
                    "I'll keep your days in mind ({}) when I decide what is worth a mention.",
                    lowercase_first(&days.text())
                ));
            }
        }
        lines.push(self.nudge_line());
        let skip = lines.len().saturating_sub(4);
        lines.split_off(skip)
    }

    fn nudge_line(&self) -> String {
        let quiet = self.answers.get(&Question::Nudging).is_some_and(|a| a.picks.iter().any(|p| p == QUIETLY));
        let hours = self.silent_hours().map(|h| format!(" I stay silent outside {h}.")).unwrap_or_default();
        let how = if quiet {
            "I stay quiet and only speak up when something is due or slipping."
        } else {
            "I speak up when something could use a nudge."
        };
        format!("{how}{hours}")
    }

    /// "weekdays 9 to 6" for the hours the picked chip names. Free text and "Any time" name none.
    fn silent_hours(&self) -> Option<String> {
        let answer = self.answers.get(&Question::Hours)?;
        let (start, end) = [(WEEKDAYS_9_TO_6, (9, 18)), ("Weekdays, 8 to 4", (8, 16)), ("Weekdays, 10 to 7", (10, 19))]
            .iter()
            .find(|(chip, _)| answer.picks.iter().any(|p| p == chip))
            .map(|(_, hours)| *hours)?;
        Some(format!("weekdays {} to {}", clock(start), clock(end)))
    }
}

fn clock(hour: u32) -> u32 {
    if hour.is_multiple_of(12) {
        12
    } else {
        hour % 12
    }
}

fn offload_line(item: &str) -> String {
    match item {
        "Staying on top of email" => "I'll help you keep up with email, starting with threads that need a reply.".into(),
        "Remembering follow-ups" => "After each meeting, I'll list the follow-ups you promised.".into(),
        "Prepping for meetings" => "Before a meeting, I'll gather what you need to know.".into(),
        "Tracking tasks across tools" => "I'll keep one task list, so nothing lives only in your head.".into(),
        "Writing and replies" => "I'll draft replies and writing for you to edit.".into(),
        other => format!("I'll help with \"{other}\"."),
    }
}

fn lowercase_first(text: &str) -> String {
    let mut chars = text.chars();
    match chars.next() {
        Some(first) => first.to_lowercase().chain(chars).collect(),
        None => String::new(),
    }
}

/// The line the ready screen shows for About you.
pub fn about_answer(count: usize) -> String {
    format!("{count} {} (not saved to memory yet)", if count == 1 { "answer" } else { "answers" })
}

// The model's calls for these steps

impl OnboardingModel {
    /// Whether the person may skip this step. Welcome, Agent and Ready cannot be skipped, and neither can Sign in or Pet, which
    /// have their own way on.
    pub fn can_skip(&self) -> bool {
        matches!(self.step(), Step::Apps | Step::Voice | Step::Screen | Step::AboutYou)
    }

    /// Continue needs the Composio sign-in on the Apps step. Skip is the way past it.
    pub fn can_continue(&self) -> bool {
        self.step() != Step::Apps || self.connections.account() == Account::SignedIn
    }

    /// Reads what the step that was just reached shows.
    pub fn enter(&mut self, host: &dyn PagesHost) {
        match self.step() {
            Step::Apps => self.connections.load(host, false),
            Step::Voice => self.form.load(host),
            Step::Screen => {
                self.form.load(host);
                if self.form.loaded() {
                    self.screen = ScreenChoices::from_form(&self.form);
                }
            }
            _ => {}
        }
    }

    /// Marks the step skipped and moves on. A no-op on a step that cannot be skipped.
    pub fn skip(&mut self) {
        if !self.can_skip() {
            return;
        }
        let step = self.step();
        self.answers.remove(&step);
        self.skipped.insert(step);
        if step == Step::AboutYou {
            self.about = AboutYou::new();
            self.reset_draft();
        }
        self.advance();
    }

    pub(crate) fn record(&mut self, answer: String) {
        let step = self.step();
        self.skipped.remove(&step);
        self.answers.insert(step, answer);
    }

    /// The rows of the ready screen for these steps: the answer, or None for a step that was skipped or not answered.
    pub fn summary(&self) -> Vec<(&'static str, Option<&str>)> {
        [Step::Apps, Step::Voice, Step::Screen, Step::AboutYou]
            .into_iter()
            .map(|s| (s.label(), self.answers.get(&s).map(String::as_str)))
            .collect()
    }

    // Apps

    pub fn connections(&self) -> &crate::connections::ConnectionsModel {
        &self.connections
    }

    /// Signs in to Composio with an API key. The key is not kept.
    pub fn sign_in_composio(&mut self, host: &dyn PagesHost, key: &str) -> bool {
        self.connections.save_key(host, key)
    }

    /// Reads which apps are connected from Composio again, for a person who came back from the browser.
    pub fn refresh_apps(&mut self, host: &dyn PagesHost) {
        self.connections.load(host, true);
    }

    /// Asks Composio for the address where the person approves the app. The view opens it.
    pub fn connect_app(&mut self, host: &dyn PagesHost, slug: &str) {
        if let Some(url) = self.connections.connect(host, slug) {
            self.open_url = Some(url);
        }
    }

    /// The address to open in the browser, once.
    pub fn take_open(&mut self) -> Option<String> {
        self.open_url.take()
    }

    // Voice

    pub fn voice_choice(&self) -> Option<VoiceChoice> {
        self.voice_choice
    }

    pub fn select_voice(&mut self, choice: VoiceChoice) {
        self.voice_choice = Some(choice);
    }

    /// The server address and model the host holds, to fill the fields.
    pub fn voice_url(&self) -> &str {
        self.form.text("voice.baseUrl").unwrap_or("")
    }

    pub fn voice_model(&self) -> &str {
        self.form.text("voice.model").unwrap_or("")
    }

    pub fn voice_key_set(&self) -> bool {
        self.form.voice_key_set()
    }

    pub fn form(&self) -> &SettingsForm {
        &self.form
    }

    /// Saves the choice on the host and moves on. A blank model keeps the host's, a blank key leaves the stored key alone.
    pub fn confirm_voice(&mut self, host: &dyn PagesHost, url: &str, model: &str, key: &str) -> bool {
        let answer = match self.voice_choice {
            Some(VoiceChoice::Host) => {
                let changes = vec![("voice.provider", json!("onDevice")), ("voice.enabled", json!(true))];
                if !self.form.set_many(host, changes) {
                    return false;
                }
                HOST_ANSWER.to_string()
            }
            Some(VoiceChoice::Server) => {
                let url = clean_url(url);
                let mut changes = vec![
                    ("voice.baseUrl", json!(url)),
                    ("voice.provider", json!("server")),
                    ("voice.enabled", json!(true)),
                ];
                if !model.trim().is_empty() {
                    changes.push(("voice.model", json!(model.trim())));
                }
                if !self.form.set_many(host, changes) {
                    return false;
                }
                if !key.trim().is_empty() && !self.form.save_voice_key(host, key) {
                    return false;
                }
                server_answer(&url)
            }
            None => return false,
        };
        if self.step() == Step::Voice {
            self.record(answer);
            self.advance();
        }
        true
    }

    // Screen

    pub fn screen(&self) -> &ScreenChoices {
        &self.screen
    }

    pub fn set_remember(&mut self, on: bool) {
        self.screen.remember = on;
        if !on {
            self.screen.read_images = false;
        }
    }

    pub fn set_read_images(&mut self, on: bool) {
        if self.screen.remember {
            self.screen.read_images = on;
        }
    }

    pub fn set_retention(&mut self, days: i64) {
        self.screen.retention_days = days;
    }

    /// "Turn on" writes the choices to the host. With the switch off, a capture the host had on is turned off, and nothing else is sent.
    pub fn confirm_screen(&mut self, host: &dyn PagesHost) -> bool {
        let choices = self.screen.clone();
        let sent = if choices.remember {
            self.form.set_many(
                host,
                vec![
                    ("screenCapture.enabled", json!(true)),
                    ("screenCapture.ocr", json!(choices.read_images)),
                    ("screenCapture.retentionDays", json!(choices.retention_days)),
                ],
            )
        } else if self.form.bool("screenCapture.enabled") {
            self.form.set(host, "screenCapture.enabled", json!(false))
        } else {
            true
        };
        if sent && self.step() == Step::Screen {
            self.record(choices.summary());
            self.advance();
        }
        sent
    }

    // About you

    pub fn about(&self) -> &AboutYou {
        &self.about
    }

    /// The chips ticked on a question that takes several.
    pub fn picks(&self) -> &[String] {
        &self.picks
    }

    pub fn choosing_change(&self) -> bool {
        self.choosing_change
    }

    pub fn set_choosing_change(&mut self, on: bool) {
        self.choosing_change = on;
    }

    /// Picks and typed words in the draft, counting "Something else" once when it has text.
    pub fn draft_count(&self, other: &str) -> usize {
        self.picks.len() + usize::from(!other.trim().is_empty())
    }

    /// A chip. A single-choice question answers at once, a multiple one toggles the chip and waits for Continue.
    pub fn choose_chip(&mut self, chip: &str) {
        let Some(question) = self.about.question() else {
            return;
        };
        if question.multiple() {
            match self.picks.iter().position(|p| p == chip) {
                Some(at) => {
                    self.picks.remove(at);
                }
                None => self.picks.push(chip.to_string()),
            }
        } else {
            self.about.answer(vec![chip.to_string()], "");
            self.reset_draft();
        }
    }

    /// Sends the draft as the answer. Does nothing while it is empty.
    pub fn submit_draft(&mut self, other: &str) {
        let Some(question) = self.about.question() else {
            return;
        };
        if self.draft_count(other) == 0 {
            return;
        }
        let order = question.chips();
        let mut picks = std::mem::take(&mut self.picks);
        picks.sort_by_key(|p| order.iter().position(|c| c == p).unwrap_or(0));
        self.about.answer(picks, other);
        self.reset_draft();
    }

    /// Asks `question` again. Returns the words typed before, for the "Something else" field.
    pub fn start_change(&mut self, question: Question) -> String {
        self.about.change(question);
        self.choosing_change = false;
        let old = self.about.answer_of(question).cloned().unwrap_or_default();
        self.picks = if question.multiple() { old.picks } else { Vec::new() };
        old.other
    }

    /// "Sounds good" and Continue on the summary: moves on with the answers noted.
    pub fn confirm_about(&mut self) {
        if self.step() != Step::AboutYou || self.about.question().is_some() {
            return;
        }
        self.record(about_answer(self.about.answer_count()));
        self.advance();
    }

    pub(crate) fn reset_draft(&mut self) {
        self.picks.clear();
        self.choosing_change = false;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::connections::App;
    use crate::pages::fake::FakePages;
    use crate::setup::fake::FakeHost;
    use crate::setup::Platform;

    fn status(state: &str, connected: &[&str]) -> Status {
        Status {
            state: state.into(),
            apps: TILES
                .iter()
                .map(|t| App { slug: t.slug.into(), name: t.name.into(), connected: connected.contains(&t.slug), account: None })
                .collect(),
            ..Default::default()
        }
    }

    /// A model at the first step after sign-in, as a person reaches it.
    fn at_apps() -> OnboardingModel {
        let host = FakeHost::new();
        let mut model = OnboardingModel::new(Platform::Windows);
        model.load(&host);
        model.begin();
        model.choose_agent(&host, "codex");
        model.next();
        assert_eq!(model.step(), Step::Apps);
        model
    }

    #[test]
    fn the_apps_line_names_what_is_connected() {
        assert_eq!(apps_answer(&status("signed_out", &["gmail"])), None);
        assert_eq!(apps_answer(&status("signed_in", &[])).as_deref(), Some("Signed in to Composio"));
        assert_eq!(apps_answer(&status("signed_in", &["slack", "gmail"])).as_deref(), Some("Gmail, Slack"));
        assert_eq!(apps_summary(&status("signed_in", &[])), "You're in. Pick the apps you want me to use.");
        assert_eq!(apps_summary(&status("signed_in", &["gmail"])), "You're in. Gmail is connected, so I can start there.");
        assert_eq!(
            apps_summary(&status("signed_in", &["gmail", "googlecalendar", "slack"])),
            "You're in. Gmail, Google Calendar and Slack are connected."
        );
    }

    #[test]
    fn continue_on_apps_needs_the_sign_in_and_skip_does_not() {
        let pages = FakePages::new();
        let mut model = at_apps();
        model.enter(&pages);
        assert!(!model.can_continue());
        assert!(model.can_skip());
        assert!(model.sign_in_composio(&pages, " ck_1 "));
        assert!(model.can_continue());
        assert_eq!(*pages.calls.borrow(), ["composio refresh=false", "composio_key ck_1"]);
    }

    #[test]
    fn connect_hands_the_address_to_the_view_once() {
        let pages = FakePages::new();
        *pages.composio.borrow_mut() = status("signed_in", &[]);
        let mut model = at_apps();
        model.enter(&pages);
        model.connect_app(&pages, "slack");
        assert_eq!(model.take_open().as_deref(), Some("https://connect.example.com/slack"));
        assert_eq!(model.take_open(), None);
        model.refresh_apps(&pages);
        assert_eq!(pages.calls.borrow().last().map(String::as_str), Some("composio refresh=true"));
    }

    #[test]
    fn leaving_apps_records_the_connected_names_and_skipping_records_nothing() {
        let pages = FakePages::new();
        *pages.composio.borrow_mut() = status("signed_in", &["gmail", "github"]);
        let mut model = at_apps();
        model.enter(&pages);
        model.next();
        assert_eq!(model.step(), Step::Voice);
        assert_eq!(model.summary()[0], ("Apps", Some("Gmail, GitHub")));
        model.back();
        model.skip();
        assert_eq!(model.step(), Step::Voice);
        assert_eq!(model.summary()[0], ("Apps", None));
    }

    #[test]
    fn welcome_agent_sign_in_and_ready_cannot_be_skipped() {
        let host = FakeHost::new();
        let mut model = OnboardingModel::new(Platform::Windows);
        model.load(&host);
        assert!(!model.can_skip());
        model.begin();
        model.skip();
        assert_eq!(model.step(), Step::Agent);
        model.choose_agent(&host, "codex");
        assert!(!model.can_skip());
        model.skip();
        assert_eq!(model.step(), Step::SignIn);
    }

    fn voice_pages() -> FakePages {
        let pages = FakePages::new();
        *pages.settings.borrow_mut() =
            json!({"voice": {"enabled": false, "baseUrl": "http://localhost:8000/v1", "model": "whisper-1", "provider": "onDevice", "key_set": false}});
        pages
    }

    fn at_voice(pages: &FakePages) -> OnboardingModel {
        let mut model = at_apps();
        model.skip();
        assert_eq!(model.step(), Step::Voice);
        model.enter(pages);
        model
    }

    #[test]
    fn the_voice_fields_start_from_the_hosts_values() {
        let pages = voice_pages();
        let mut model = at_voice(&pages);
        assert_eq!(model.voice_url(), "http://localhost:8000/v1");
        assert_eq!(model.voice_model(), "whisper-1");
        assert_eq!(model.voice_choice(), None);
        assert!(!model.confirm_voice(&pages, "", "", ""), "nothing is chosen yet");
    }

    #[test]
    fn a_speech_server_is_saved_with_its_model_and_key() {
        let pages = voice_pages();
        let mut model = at_voice(&pages);
        model.select_voice(VoiceChoice::Server);
        assert!(model.confirm_voice(&pages, " https://api.openai.com/v1/ ", "whisper-1", " sk-1 "));
        assert_eq!(
            pages.patches.borrow()[0],
            json!({"voice": {"baseUrl": "https://api.openai.com/v1", "provider": "server", "enabled": true, "model": "whisper-1"}})
        );
        assert_eq!(*pages.voice_keys.borrow(), ["sk-1"]);
        assert_eq!(model.step(), Step::Screen);
        assert_eq!(model.summary()[1], ("Voice", Some("Speech API \u{b7} api.openai.com")));
    }

    #[test]
    fn a_blank_key_and_model_leave_the_hosts_alone() {
        let pages = voice_pages();
        let mut model = at_voice(&pages);
        model.select_voice(VoiceChoice::Server);
        assert!(model.confirm_voice(&pages, "http://localhost:8000/v1", " ", ""));
        assert!(pages.voice_keys.borrow().is_empty());
        let patch = pages.patches.borrow()[0].clone();
        assert!(patch["voice"].get("model").is_none());
    }

    #[test]
    fn a_bad_address_is_refused_and_the_step_stays() {
        let pages = voice_pages();
        let mut model = at_voice(&pages);
        model.select_voice(VoiceChoice::Server);
        assert!(!model.confirm_voice(&pages, "not a url", "", "sk-1"));
        assert_eq!(model.step(), Step::Voice);
        assert!(model.error().unwrap().contains("Base URL"));
        assert!(pages.patches.borrow().is_empty());
        assert!(pages.voice_keys.borrow().is_empty(), "the key is sent only after the settings were accepted");
    }

    #[test]
    fn a_refusal_by_the_host_stays_on_the_step_with_its_message() {
        let pages = voice_pages();
        let mut model = at_voice(&pages);
        model.select_voice(VoiceChoice::Host);
        *pages.fail.borrow_mut() = Some("The host said no.".into());
        assert!(!model.confirm_voice(&pages, "", "", ""));
        assert_eq!(model.error(), Some("The host said no."));
        assert_eq!(model.step(), Step::Voice);
    }

    #[test]
    fn the_host_choice_switches_voice_on_with_the_host_models() {
        let pages = voice_pages();
        let mut model = at_voice(&pages);
        model.select_voice(VoiceChoice::Host);
        assert!(model.confirm_voice(&pages, "", "", ""));
        assert_eq!(pages.patches.borrow()[0], json!({"voice": {"provider": "onDevice", "enabled": true}}));
        assert_eq!(model.summary()[1], ("Voice", Some("On the host")));
    }

    fn at_screen(pages: &FakePages) -> OnboardingModel {
        let mut model = at_voice(pages);
        model.skip();
        assert_eq!(model.step(), Step::Screen);
        model.enter(pages);
        model
    }

    #[test]
    fn the_screen_step_starts_from_the_hosts_capture_settings() {
        let pages = FakePages::new();
        *pages.settings.borrow_mut() = json!({"screenCapture": {"enabled": true, "ocr": true, "retentionDays": 45}});
        let model = at_screen(&pages);
        assert_eq!(model.screen(), &ScreenChoices { remember: true, read_images: true, retention_days: 45 });
        assert_eq!(model.screen().retention_options(), [7, 14, 30, 45, 90, 365]);
    }

    #[test]
    fn turning_screen_memory_on_patches_the_three_settings_together() {
        let pages = FakePages::new();
        *pages.settings.borrow_mut() = json!({"screenCapture": {"enabled": false, "ocr": false, "retentionDays": 30}});
        let mut model = at_screen(&pages);
        model.set_read_images(true);
        assert!(!model.screen().read_images, "images need the switch on first");
        model.set_remember(true);
        model.set_read_images(true);
        model.set_retention(90);
        assert!(model.confirm_screen(&pages));
        assert_eq!(
            pages.patches.borrow()[0],
            json!({"screenCapture": {"enabled": true, "ocr": true, "retentionDays": 90}})
        );
        assert_eq!(model.step(), Step::AboutYou);
        assert_eq!(model.summary()[2], ("Screen", Some("On \u{b7} kept 90 days \u{b7} reads images")));
    }

    #[test]
    fn continuing_with_the_switch_off_sends_nothing_unless_the_host_had_it_on() {
        let pages = FakePages::new();
        *pages.settings.borrow_mut() = json!({"screenCapture": {"enabled": false, "ocr": false, "retentionDays": 30}});
        let mut model = at_screen(&pages);
        assert!(model.confirm_screen(&pages));
        assert!(pages.patches.borrow().is_empty());
        assert_eq!(model.summary()[2], ("Screen", Some("Off")));

        let pages = FakePages::new();
        *pages.settings.borrow_mut() = json!({"screenCapture": {"enabled": true, "ocr": false, "retentionDays": 30}});
        let mut model = at_screen(&pages);
        model.set_remember(false);
        assert!(model.confirm_screen(&pages));
        assert_eq!(pages.patches.borrow()[0], json!({"screenCapture": {"enabled": false}}));
    }

    #[test]
    fn a_refused_screen_change_stays_on_the_step() {
        let pages = FakePages::new();
        *pages.settings.borrow_mut() = json!({"screenCapture": {"enabled": false}});
        let mut model = at_screen(&pages);
        model.set_remember(true);
        *pages.fail.borrow_mut() = Some("Only the desktop app can do that.".into());
        assert!(!model.confirm_screen(&pages));
        assert_eq!(model.step(), Step::Screen);
        assert_eq!(model.error(), Some("Only the desktop app can do that."));
    }

    fn pick(model: &mut OnboardingModel, chips: &[&str], other: &str) {
        for chip in chips {
            model.choose_chip(chip);
        }
        model.submit_draft(other);
    }

    fn at_about() -> OnboardingModel {
        let pages = FakePages::new();
        let mut model = at_screen(&pages);
        model.skip();
        assert_eq!(model.step(), Step::AboutYou);
        model
    }

    #[test]
    fn a_single_choice_answers_at_once_and_a_multiple_one_waits_for_continue() {
        let mut model = at_about();
        assert_eq!(model.about().question(), Some(Question::Days));
        model.choose_chip("Meetings and email");
        assert_eq!(model.about().question(), Some(Question::Hours));
        model.choose_chip(ANY_TIME);
        model.choose_chip(QUIETLY);
        assert_eq!(model.about().question(), Some(Question::Offload));
        model.choose_chip("Writing and replies");
        model.choose_chip("Staying on top of email");
        assert_eq!(model.about().question(), Some(Question::Offload), "still asking");
        assert_eq!(model.draft_count(""), 2);
        assert_eq!(model.draft_count("  "), 2);
        assert_eq!(model.draft_count("my own"), 3);
        model.choose_chip("Writing and replies");
        assert_eq!(model.draft_count(""), 1, "a second press unticks the chip");
        model.choose_chip("Writing and replies");
        model.submit_draft("");
        let offload = model.about().answer_of(Question::Offload).unwrap();
        assert_eq!(offload.picks, ["Staying on top of email", "Writing and replies"], "picks keep the order of the chips");
        assert_eq!(model.about().question(), Some(Question::Forgetting));
        assert!(model.picks().is_empty());
    }

    #[test]
    fn an_empty_draft_is_not_an_answer_and_free_text_is_cut_to_the_limit() {
        let mut model = at_about();
        model.choose_chip("A bit of everything");
        model.choose_chip(ANY_TIME);
        model.choose_chip(QUIETLY);
        model.submit_draft("   ");
        assert_eq!(model.about().question(), Some(Question::Offload));
        let long = "x".repeat(200);
        model.submit_draft(&long);
        let answer = model.about().answer_of(Question::Offload).unwrap();
        assert_eq!(answer.other.chars().count(), MAX_OTHER);
        assert_eq!(answer.text().chars().count(), MAX_OTHER);
    }

    fn answered() -> OnboardingModel {
        let mut model = at_about();
        model.choose_chip("Meetings and email");
        model.choose_chip(WEEKDAYS_9_TO_6);
        model.choose_chip(QUIETLY);
        pick(&mut model, &["Remembering follow-ups", "Prepping for meetings", "Writing and replies"], "");
        pick(&mut model, &["Deadlines"], "my taxes");
        model
    }

    #[test]
    fn the_summary_follows_the_answers_and_ends_on_the_nudge_line() {
        let model = answered();
        assert_eq!(model.about().phase(), Phase::Summary);
        let lines = model.about().summary();
        assert_eq!(
            lines,
            [
                "After each meeting, I'll list the follow-ups you promised.",
                "Before a meeting, I'll gather what you need to know.",
                "I'll remind you before these slip: Deadlines; my taxes.",
                "I stay quiet and only speak up when something is due or slipping. I stay silent outside weekdays 9 to 6.",
            ]
        );
    }

    #[test]
    fn a_short_summary_keeps_the_free_text_and_the_facts_follow_the_answers() {
        let mut model = at_about();
        model.choose_chip("A bit of everything");
        model.choose_chip(ANY_TIME);
        model.choose_chip("Proactively, when I could use a nudge");
        pick(&mut model, &["Prepping for meetings"], "");
        pick(&mut model, &[], "my kids' school mail");
        let lines = model.about().summary();
        assert_eq!(lines[1], "I'll remind you before these slip: my kids' school mail.");
        assert_eq!(lines.last().unwrap(), "I speak up when something could use a nudge.");
        let facts = model.about().facts();
        assert_eq!(facts[0], "Spends most days on: A bit of everything");
        assert_eq!(facts[1], "Usually works: Any time");
        assert_eq!(facts.len(), 5);
    }

    #[test]
    fn change_something_asks_one_question_again_and_returns_to_the_summary() {
        let mut model = answered();
        model.set_choosing_change(true);
        let other = model.start_change(Question::Forgetting);
        assert_eq!(other, "my taxes");
        assert_eq!(model.picks(), ["Deadlines"]);
        assert!(!model.choosing_change());
        assert!(model.about().is_changing());
        assert_eq!(model.about().question(), Some(Question::Forgetting));
        model.choose_chip("Deadlines");
        model.choose_chip("Replying to people");
        model.submit_draft("my taxes");
        assert_eq!(model.about().phase(), Phase::Summary, "no other question is asked again");
        let answer = model.about().answer_of(Question::Forgetting).unwrap();
        assert_eq!(answer.picks, ["Replying to people"]);
        assert_eq!(answer.other, "my taxes");
    }

    #[test]
    fn confirming_the_summary_moves_to_the_pet_with_a_count_and_skipping_forgets_the_answers() {
        let mut model = answered();
        model.confirm_about();
        assert_eq!(model.step(), Step::Pet);
        assert_eq!(model.summary()[3], ("About you", Some("5 answers (not saved to memory yet)")));

        let mut model = answered();
        model.skip();
        assert_eq!(model.step(), Step::Pet);
        assert_eq!(model.summary()[3], ("About you", None));
        assert_eq!(model.about().answer_count(), 0);
        assert_eq!(model.about().question(), Some(Question::Days));
    }

    #[test]
    fn confirm_does_nothing_while_a_question_is_up() {
        let mut model = at_about();
        model.confirm_about();
        assert_eq!(model.step(), Step::AboutYou);
        assert_eq!(about_answer(1), "1 answer (not saved to memory yet)");
    }

    #[test]
    fn the_pages_error_shows_where_the_step_is() {
        let pages = FakePages::new();
        *pages.fail.borrow_mut() = Some("The host is away.".into());
        let mut model = at_apps();
        model.enter(&pages);
        assert_eq!(model.error(), Some("The host is away."));
        model.back();
        assert_eq!(model.error(), None, "Back clears it");
    }
}
