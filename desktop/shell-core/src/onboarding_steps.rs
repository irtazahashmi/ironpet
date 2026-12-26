//! The first-run steps after sign-in: Apps, Voice, Screen and About you. Each reads and changes the host through the same calls as the
//! matching Settings tab (`PagesHost`), with the Mac's wording. The order and numbering of the steps are in `setup.rs`. No GUI code.

use std::collections::BTreeMap;

use serde_json::json;

use crate::connections::{list_names, ConnectionsModel};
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
pub const APPS_ABOUT: &str = "Each app signs in with your own account. Some connect straight to the app. Others go through Composio, which asks you to sign in to it once first.";
pub const APPS_PRIVACY: &str = "ironpet keeps each sign-in on the host. You can disconnect any app in Settings.";

/// Whether the app is connected, directly or through Composio.
pub fn tile_connected(connections: &ConnectionsModel, slug: &str) -> bool {
    connections.is_connected(slug)
}

/// The names of the offered apps that are connected, in the order of the tiles.
pub fn connected_names(connections: &ConnectionsModel) -> Vec<&'static str> {
    TILES.iter().filter(|t| tile_connected(connections, t.slug)).map(|t| t.name).collect()
}

/// What the pet says once an app is connected. None before the first one, when the step explains how connecting works.
pub fn apps_summary(connections: &ConnectionsModel) -> Option<String> {
    let names: Vec<String> = connected_names(connections).into_iter().map(str::to_string).collect();
    match names.as_slice() {
        [] => None,
        [one] => Some(format!("{one} is connected, so I can start there.")),
        _ => Some(format!("{} are connected.", list_names(&names))),
    }
}

/// The line the ready screen shows. None while no offered app is connected, which leaves the step unanswered.
pub fn apps_answer(connections: &ConnectionsModel) -> Option<String> {
    let names = connected_names(connections);
    (!names.is_empty()).then(|| names.join(", "))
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
/// Under a question.
pub const ABOUT_PRIVACY: &str = "Your answers go to the host's memory. Forget Everything in Settings, Memory deletes them.";
/// Under the summary.
pub const ABOUT_SUMMARY_NOTE: &str = "Goes to the host's memory when you continue. Forget Everything in Settings, Memory deletes it.";

/// The longest free-text answer, so it fits one memory fact.
pub const MAX_OTHER: usize = 80;

const WEEKDAYS_9_TO_6: &str = "Weekdays, 9 to 6";
const ANY_TIME: &str = "Any time";
const QUIETLY: &str = "Quietly, only when it matters";
const PROACTIVELY: &str = "Proactively, when I could use a nudge";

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

    /// The nudging mode the answer picks, as the host spells it. Free text names none.
    pub fn nudge_mode(&self) -> Option<&'static str> {
        let picks = &self.answers.get(&Question::Nudging)?.picks;
        if picks.iter().any(|p| p == QUIETLY) {
            Some("quiet")
        } else if picks.iter().any(|p| p == PROACTIVELY) {
            Some("proactive")
        } else {
            None
        }
    }

    /// The work hours the hours answer sets. None when it sets none (no answer, or words that name no time).
    pub fn work_hours(&self) -> Option<WorkHours> {
        let answer = self.answers.get(&Question::Hours)?;
        if answer.picks.iter().any(|p| p == ANY_TIME) {
            return Some(WorkHours { enabled: false, ..WorkHours::default() });
        }
        for (chip, start, end) in [(WEEKDAYS_9_TO_6, "09:00", "18:00"), ("Weekdays, 8 to 4", "08:00", "16:00"), ("Weekdays, 10 to 7", "10:00", "19:00")] {
            if answer.picks.iter().any(|p| p == chip) {
                return Some(WorkHours { enabled: true, start: start.into(), end: end.into(), ..WorkHours::default() });
            }
        }
        parse_hours(&answer.other)
    }

    /// The merge patch for `PATCH /v1/settings` that the nudging and hours answers make, or None when they set nothing. The hours
    /// replace the whole work hours setting, as the Mac does.
    pub fn nudges_patch(&self) -> Option<serde_json::Value> {
        let mut nudges = serde_json::Map::new();
        if let Some(mode) = self.nudge_mode() {
            nudges.insert("mode".into(), json!(mode));
        }
        if let Some(hours) = self.work_hours() {
            nudges.insert("workHours".into(), hours.to_json());
        }
        (!nudges.is_empty()).then(|| json!({ "nudges": nudges }))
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

/// The days and hours the pet may nudge, as `nudges.workHours` holds them.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorkHours {
    pub enabled: bool,
    /// 24-hour `HH:mm`.
    pub start: String,
    pub end: String,
    /// `mon` to `sun`.
    pub weekdays: Vec<String>,
}

impl Default for WorkHours {
    fn default() -> Self {
        Self {
            enabled: false,
            start: "09:00".into(),
            end: "18:00".into(),
            weekdays: ["mon", "tue", "wed", "thu", "fri"].map(String::from).to_vec(),
        }
    }
}

impl WorkHours {
    pub fn to_json(&self) -> serde_json::Value {
        json!({ "enabled": self.enabled, "start": self.start, "end": self.end, "weekdays": self.weekdays })
    }
}

/// One time of day in typed hours: hour, optional minutes, optional am or pm. Returns it and the index after it.
/// An hour, optional minutes and an optional "am" or "pm".
type Typed = (u32, Option<u32>, Option<&'static str>);

fn time_at(chars: &[char], mut at: usize, digits: usize) -> Option<(Typed, usize)> {
    let number = |from: usize, len: usize| -> Option<u32> {
        let part = chars.get(from..from + len)?;
        part.iter().all(char::is_ascii_digit).then(|| part.iter().collect::<String>().parse().ok()).flatten()
    };
    let hour = number(at, digits)?;
    at += digits;
    let mut minute = None;
    if chars.get(at) == Some(&':') {
        if let Some(m) = number(at + 1, 2) {
            minute = Some(m);
            at += 3;
        }
    }
    while chars.get(at).is_some_and(|c| c.is_whitespace()) {
        at += 1;
    }
    let mut meridiem = None;
    for word in ["am", "pm"] {
        if chars.get(at..at + 2).is_some_and(|w| w.iter().collect::<String>() == word) {
            meridiem = Some(word);
            at += 2;
            break;
        }
    }
    Some(((hour, minute, meridiem), at))
}

/// Reads "9 to 6", "weekends 10am-4pm" or "8:30 until 5:30 every day", as the Mac does. None when two times cannot be found. An end
/// with no am or pm that falls before the start is the afternoon ("9 to 6" is 09:00 to 18:00).
pub fn parse_hours(text: &str) -> Option<WorkHours> {
    let lower = text.to_lowercase();
    let chars: Vec<char> = lower.chars().collect();
    let skip_space = |mut at: usize| {
        while chars.get(at).is_some_and(|c| c.is_whitespace()) {
            at += 1;
        }
        at
    };
    let mut found = None;
    'start: for from in 0..chars.len() {
        for digits in [2, 1] {
            let Some((start, after)) = time_at(&chars, from, digits) else { continue };
            let at = skip_space(after);
            let separator = ["to", "until", "till", "-", "\u{2013}"]
                .into_iter()
                .find(|w| chars.get(at..at + w.chars().count()).is_some_and(|c| c.iter().collect::<String>() == *w));
            let Some(separator) = separator else { continue };
            let at = skip_space(at + separator.chars().count());
            if let Some((end, _)) = time_at(&chars, at, 2).or_else(|| time_at(&chars, at, 1)) {
                found = Some((start, end));
                break 'start;
            }
        }
    }
    let ((sh, sm, smer), (eh, em, emer)) = found?;
    let minutes = |hour: u32, minute: Option<u32>, meridiem: Option<&str>, after: Option<u32>| -> Option<u32> {
        if hour > 24 {
            return None;
        }
        let minute = minute.unwrap_or(0);
        if minute >= 60 {
            return None;
        }
        let mut h = hour;
        if meridiem == Some("pm") && h < 12 {
            h += 12;
        }
        if meridiem == Some("am") && h == 12 {
            h = 0;
        }
        let mut total = h * 60 + minute;
        if let (None, Some(start)) = (meridiem, after) {
            if total <= start && h < 12 {
                total += 12 * 60;
            }
        }
        (total < 24 * 60).then_some(total)
    };
    let start = minutes(sh, sm, smer, None)?;
    let end = minutes(eh, em, emer, Some(start))?;
    if start == end {
        return None;
    }
    let weekdays: Vec<&str> = if lower.contains("weekend") {
        vec!["sat", "sun"]
    } else if lower.contains("every day") || lower.contains("daily") || lower.contains("7 days") {
        vec!["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
    } else {
        vec!["mon", "tue", "wed", "thu", "fri"]
    };
    let clock = |m: u32| format!("{:02}:{:02}", m / 60 % 24, m % 60);
    Some(WorkHours { enabled: true, start: clock(start), end: clock(end), weekdays: weekdays.into_iter().map(String::from).collect() })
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

/// The line the ready screen shows for About you. `saved` counts the facts the host took.
pub fn about_answer(saved: usize) -> String {
    format!("{saved} {} saved to memory", if saved == 1 { "answer" } else { "answers" })
}

// The model's calls for these steps

impl OnboardingModel {
    /// Whether the person may skip this step. Welcome, Agent and Ready cannot be skipped, and neither can Pet, which has its own way on.
    pub fn can_skip(&self) -> bool {
        matches!(self.step(), Step::Apps | Step::Voice | Step::Screen | Step::AboutYou | Step::Login)
    }

    /// Continue needs one connected app on the Apps step. Skip is the way past it.
    pub fn can_continue(&self) -> bool {
        self.step() != Step::Apps || !connected_names(&self.connections).is_empty()
    }

    /// Reads what the step that was just reached shows.
    pub fn enter(&mut self, host: &dyn PagesHost) {
        match self.step() {
            Step::Apps => {
                self.connections.load(host, false);
                self.connections.load_catalog(host);
            }
            Step::Voice => {
                self.form.load(host);
                self.read_speech(host);
            }
            Step::Ready if self.answers.get(&Step::Voice).is_some_and(|a| a == HOST_ANSWER) => self.read_speech(host),
            Step::Screen => {
                self.form.load(host);
                if self.form.loaded() {
                    self.screen = ScreenChoices::from_form(&self.form);
                }
            }
            _ => {}
        }
    }

    /// Reads the host's speech models, for the download rows and the voice line of the last step. A host without them leaves the last read.
    fn read_speech(&mut self, host: &dyn PagesHost) {
        if let Ok(state) = host.speech_models() {
            self.speech = Some(state);
        }
    }

    /// "Retry download": asks the host to fetch the speech models again.
    pub fn download_speech(&mut self, host: &dyn PagesHost) {
        match host.speech_models_download(None) {
            Ok(state) => self.speech = Some(state),
            Err(e) => self.error = Some(e),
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

    /// Reads which apps are connected again, for a person who came back from the browser.
    pub fn refresh_apps(&mut self, host: &dyn PagesHost) {
        self.connections.load(host, true);
    }

    /// Presses Connect on a tile: the same flow as Settings. A direct app opens its own sign-in, and the first Composio app shows the
    /// Composio step. The view opens the address the flow asks for.
    pub fn connect_app(&mut self, host: &dyn PagesHost, slug: &str) {
        self.open_url = self.connections.start_connect(host, slug).or(self.open_url.take());
    }

    /// "Continue with Composio" in the step.
    pub fn continue_with_composio(&mut self, host: &dyn PagesHost) {
        self.open_url = self.connections.continue_with_composio(host).or(self.open_url.take());
    }

    /// "Use an API key" in the step. The key is not kept.
    pub fn use_api_key(&mut self, host: &dyn PagesHost, key: &str) {
        self.open_url = self.connections.use_api_key(host, key).or(self.open_url.take());
    }

    pub fn cancel_connect(&mut self, host: &dyn PagesHost) {
        self.connections.cancel_flow(host);
    }

    /// One check of the browser sign-in, while the flow waits.
    pub fn poll_apps(&mut self, host: &dyn PagesHost) {
        self.open_url = self.connections.poll(host).or(self.open_url.take());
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
                // The models download on the host while the person goes on. A refusal shows on the last step as a failed download.
                let needs_download = !self.speech.as_ref().is_some_and(|s| s.ready || s.downloading);
                if needs_download {
                    if let Ok(state) = host.speech_models_download(None) {
                        self.speech = Some(state);
                    }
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

    /// "Sounds good" and Continue on the summary: sets the nudge settings, saves each answer as a fact on the host's "me" page and moves
    /// on. A fact saved before whose answer changed is forgotten first, so it is replaced and not doubled, and a fact already saved is
    /// not sent again. When the host refuses a call, the step stays and shows the host's message, and Continue tries what is left.
    /// Returns whether the step moved on.
    pub fn confirm_about(&mut self, host: &dyn PagesHost) -> bool {
        if self.step() != Step::AboutYou || self.about.question().is_some() {
            return false;
        }
        let mut problem: Option<String> = None;
        if let Some(patch) = self.about.nudges_patch() {
            if let Err(e) = host.patch_settings(&patch) {
                problem = Some(e);
            }
        }
        let facts: Vec<(Question, String)> = self
            .about
            .history()
            .into_iter()
            .map(|(q, a)| (q, format!("{}: {}", q.memory_lead(), a.text())))
            .collect();
        for (question, fact) in facts {
            if self.saved_facts.get(&question).is_some_and(|(_, saved)| *saved == fact) {
                continue;
            }
            if let Some((old, _)) = self.saved_facts.remove(&question) {
                // A fact the person already deleted is not a reason to keep the new one out.
                let _ = host.forget_fact(&old);
            }
            match host.add_fact("me", &fact) {
                Ok(fact_ref) => {
                    self.saved_facts.insert(question, (fact_ref, fact));
                }
                Err(e) => {
                    problem.get_or_insert(e);
                }
            }
        }
        if let Some(e) = problem {
            self.error = Some(e);
            return false;
        }
        let saved = self.about.history().iter().filter(|(q, _)| self.saved_facts.contains_key(q)).count();
        self.record(about_answer(saved));
        self.advance();
        true
    }

    pub(crate) fn reset_draft(&mut self) {
        self.picks.clear();
        self.choosing_change = false;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::connections::{App, Catalog, CatalogApp, CatalogCategory, Connection, FlowState, Status};
    use crate::pages::fake::FakePages;
    use crate::setup::fake::FakeHost;
    use crate::setup::Platform;

    fn status(state: &str, connected: &[&str]) -> Status {
        Status {
            state: state.into(),
            apps: TILES
                .iter()
                .map(|t| App { slug: t.slug.into(), name: t.name.into(), connected: connected.contains(&t.slug), ..Default::default() })
                .collect(),
            ..Default::default()
        }
    }

    /// The six tiles as the catalogue lists them: Notion directly, the others through Composio.
    fn pages() -> FakePages {
        let pages = FakePages::new();
        *pages.catalog.borrow_mut() = Catalog {
            categories: vec![CatalogCategory {
                name: "Popular".into(),
                apps: TILES
                    .iter()
                    .map(|t| CatalogApp {
                        slug: t.slug.into(),
                        name: t.name.into(),
                        route: if t.slug == "notion" { "direct" } else { "composio" }.into(),
                        url: (t.slug == "notion").then(|| "https://mcp.notion.example/mcp".into()),
                        ..Default::default()
                    })
                    .collect(),
            }],
            total: 6,
        };
        pages
    }

    /// A model at the first step after sign-in, as a person reaches it.
    fn at_apps() -> OnboardingModel {
        let host = FakeHost::new();
        let mut model = OnboardingModel::new(Platform::Windows);
        model.load(&host);
        model.begin();
        model.choose_agent(&host, "codex");
        model.show_step(Step::Apps);
        model
    }

    fn connections(state: &str, connected: &[&str]) -> crate::connections::ConnectionsModel {
        crate::connections::ConnectionsModel::with_status(status(state, connected))
    }

    #[test]
    fn the_apps_line_names_what_is_connected_whichever_way_each_connects() {
        assert_eq!(apps_answer(&connections("signed_out", &["gmail"])), None, "Composio apps list only while signed in");
        assert_eq!(apps_answer(&connections("signed_in", &[])), None);
        assert_eq!(apps_answer(&connections("signed_in", &["slack", "gmail"])).as_deref(), Some("Gmail, Slack"));
        assert_eq!(apps_summary(&connections("signed_in", &[])), None);
        assert_eq!(apps_summary(&connections("signed_in", &["gmail"])).as_deref(), Some("Gmail is connected, so I can start there."));
        assert_eq!(
            apps_summary(&connections("signed_in", &["gmail", "googlecalendar", "slack"])).as_deref(),
            Some("Gmail, Google Calendar and Slack are connected.")
        );
        let direct = Connection { id: "c".into(), app: Some("notion".into()), name: "Notion".into(), route: "direct".into(), ..Default::default() };
        let notion = crate::connections::ConnectionsModel::new().with_connections(vec![direct], Default::default());
        assert_eq!(apps_answer(&notion).as_deref(), Some("Notion"), "a direct app counts with no Composio sign-in");
    }

    #[test]
    fn continue_on_apps_needs_one_connected_app_and_skip_does_not() {
        let pages = pages();
        let mut model = at_apps();
        model.enter(&pages);
        assert!(!model.can_continue(), "no app is connected yet");
        assert!(model.can_skip());
        *pages.composio.borrow_mut() = status("signed_in", &["slack"]);
        model.refresh_apps(&pages);
        assert!(model.can_continue());
    }

    #[test]
    fn a_direct_tile_connects_with_no_composio_sign_in_and_hands_the_address_to_the_view_once() {
        let pages = pages();
        let mut model = at_apps();
        model.enter(&pages);
        model.connect_app(&pages, "notion");
        assert_eq!(model.take_open().as_deref(), Some("https://auth.example.com/authorize/notion"));
        assert_eq!(model.take_open(), None);
        assert_eq!(model.connections().flow(), &FlowState::WaitingForApproval("notion".into()));
        assert!(!pages.calls.borrow().iter().any(|c| c.starts_with("composio_connect") || c.starts_with("composio_sign_in")));
    }

    #[test]
    fn the_first_composio_tile_shows_the_step_and_the_key_goes_on_to_the_apps_page() {
        let pages = pages();
        let mut model = at_apps();
        model.enter(&pages);
        model.connect_app(&pages, "slack");
        assert_eq!(model.take_open(), None);
        assert_eq!(model.connections().flow(), &FlowState::ComposioStep("slack".into()));
        *pages.composio.borrow_mut() = status("signed_in", &[]);
        model.use_api_key(&pages, " ck_1 ");
        assert_eq!(model.take_open().as_deref(), Some("https://connect.example.com/slack"));
        assert!(pages.calls.borrow().contains(&"composio_key ck_1".to_string()));
        model.refresh_apps(&pages);
        assert_eq!(pages.calls.borrow().last().map(String::as_str), Some("connections check=true"));
    }

    #[test]
    fn leaving_apps_records_the_connected_names_and_skipping_records_nothing() {
        let pages = pages();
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
    fn welcome_agent_and_ready_cannot_be_skipped() {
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
        assert_eq!(model.step(), Step::Agent);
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
        assert!(model.confirm_about(&FakePages::new()));
        assert_eq!(model.step(), Step::Pet);
        assert_eq!(model.summary()[3], ("About you", Some("5 answers saved to memory")));

        let mut model = answered();
        model.skip();
        assert_eq!(model.step(), Step::Pet);
        assert_eq!(model.summary()[3], ("About you", None));
        assert_eq!(model.about().answer_count(), 0);
        assert_eq!(model.about().question(), Some(Question::Days));
    }

    #[test]
    fn confirm_does_nothing_while_a_question_is_up() {
        let pages = FakePages::new();
        let mut model = at_about();
        assert!(!model.confirm_about(&pages));
        assert_eq!(model.step(), Step::AboutYou);
        assert!(pages.calls.borrow().is_empty());
        assert_eq!(about_answer(1), "1 answer saved to memory");
    }

    #[test]
    fn confirming_saves_one_fact_per_answer_on_the_me_page_and_sets_the_nudges() {
        let pages = FakePages::new();
        let mut model = answered();
        assert!(model.confirm_about(&pages));
        assert_eq!(
            *pages.calls.borrow(),
            [
                "add_fact me Spends most days on: Meetings and email",
                "add_fact me Usually works: Weekdays, 9 to 6",
                "add_fact me Prefers to be nudged: Quietly, only when it matters",
                "add_fact me Would like help with: Remembering follow-ups, Prepping for meetings, Writing and replies",
                "add_fact me Often forgets or drops: Deadlines, my taxes",
            ]
        );
        assert_eq!(
            *pages.patches.borrow(),
            [json!({"nudges": {"mode": "quiet", "workHours": {"enabled": true, "start": "09:00", "end": "18:00", "weekdays": ["mon", "tue", "wed", "thu", "fri"]}}})]
        );
        assert_eq!(model.summary()[3], ("About you", Some("5 answers saved to memory")));
    }

    #[test]
    fn going_back_and_changing_an_answer_replaces_its_fact_and_keeps_the_others() {
        let pages = FakePages::new();
        let mut model = answered();
        assert!(model.confirm_about(&pages));
        model.back();
        assert_eq!(model.step(), Step::AboutYou);
        model.set_choosing_change(true);
        model.start_change(Question::Nudging);
        model.choose_chip(PROACTIVELY);
        assert_eq!(model.about().phase(), Phase::Summary);
        pages.calls.borrow_mut().clear();
        assert!(model.confirm_about(&pages));
        assert_eq!(
            *pages.calls.borrow(),
            ["forget_fact fact_3", "add_fact me Prefers to be nudged: Proactively, when I could use a nudge"]
        );
        let facts = pages.facts.borrow();
        assert_eq!(facts.len(), 5, "one fact per question, none doubled");
        assert!(facts.iter().all(|(_, page, _)| page == "me"));
        assert!(facts.iter().any(|(_, _, t)| t == "Prefers to be nudged: Proactively, when I could use a nudge"));
        assert!(!facts.iter().any(|(_, _, t)| t.contains("Quietly")));
        assert_eq!(pages.patches.borrow().last().unwrap()["nudges"]["mode"], "proactive");
    }

    #[test]
    fn a_refused_fact_keeps_the_step_with_the_hosts_message_and_continue_sends_only_what_is_left() {
        let pages = FakePages::new();
        *pages.fail_call.borrow_mut() = Some(("add_fact me Usually works".into(), "Memory is not available on this host".into()));
        let mut model = answered();
        assert!(!model.confirm_about(&pages));
        assert_eq!(model.step(), Step::AboutYou);
        assert_eq!(model.error(), Some("Memory is not available on this host"));
        assert_eq!(pages.facts.borrow().len(), 4);
        *pages.fail_call.borrow_mut() = None;
        pages.calls.borrow_mut().clear();
        assert!(model.confirm_about(&pages));
        assert_eq!(*pages.calls.borrow(), ["add_fact me Usually works: Weekdays, 9 to 6"]);
        assert_eq!(pages.facts.borrow().len(), 5);
        assert_eq!(model.error(), None);
    }

    #[test]
    fn answers_that_name_no_mode_or_hours_send_no_settings() {
        let pages = FakePages::new();
        let mut model = at_about();
        model.choose_chip("A bit of everything");
        model.submit_draft("whenever");
        model.submit_draft("quiet please");
        pick(&mut model, &["Deadlines"], "");
        pick(&mut model, &["Deadlines"], "");
        assert_eq!(model.about().phase(), Phase::Summary);
        assert!(model.confirm_about(&pages));
        assert!(pages.patches.borrow().is_empty());
        assert_eq!(pages.facts.borrow().len(), 5);
    }

    #[test]
    fn hours_are_read_from_chips_and_from_typed_words() {
        let hours = |text: &str| parse_hours(text).map(|h| (h.start, h.end, h.weekdays.join(",")));
        let weekdays = "mon,tue,wed,thu,fri";
        assert_eq!(hours("9 to 6"), Some(("09:00".into(), "18:00".into(), weekdays.into())));
        assert_eq!(hours("weekends 10am-4pm"), Some(("10:00".into(), "16:00".into(), "sat,sun".into())));
        assert_eq!(hours("8:30 until 5:30 every day"), Some(("08:30".into(), "17:30".into(), "sun,mon,tue,wed,thu,fri,sat".into())));
        assert_eq!(hours("Mon-Fri 7 till 3"), Some(("07:00".into(), "15:00".into(), weekdays.into())));
        assert_eq!(hours("10 \u{2013} 7"), Some(("10:00".into(), "19:00".into(), weekdays.into())));
        assert_eq!(hours("12 am to 6 am"), Some(("00:00".into(), "06:00".into(), weekdays.into())));
        assert_eq!(hours("11pm to 7"), Some(("23:00".into(), "19:00".into(), weekdays.into())), "the Mac reads a bare end before the start as the afternoon");
        assert_eq!(hours("whenever"), None);
        assert_eq!(hours("9am to 9am"), None, "an empty window");
        assert_eq!(hours("25 to 6"), None);
        assert_eq!(hours("9:75 to 6"), None);
        assert_eq!(hours("only 9"), None);
        assert_eq!(hours(""), None);
    }

    #[test]
    fn the_chips_set_the_macs_hours_and_any_time_turns_them_off() {
        let mut about = AboutYou::new();
        about.answer(vec!["Meetings and email".into()], "");
        about.answer(vec!["Weekdays, 8 to 4".into()], "");
        assert_eq!(about.work_hours().unwrap().to_json(), json!({"enabled": true, "start": "08:00", "end": "16:00", "weekdays": ["mon", "tue", "wed", "thu", "fri"]}));
        let mut about = AboutYou::new();
        about.answer(vec!["Meetings and email".into()], "");
        about.answer(vec![ANY_TIME.into()], "");
        about.answer(vec![PROACTIVELY.into()], "");
        assert_eq!(about.work_hours().unwrap().enabled, false);
        assert_eq!(about.nudges_patch().unwrap()["nudges"]["mode"], "proactive");
        let mut about = AboutYou::new();
        about.answer(vec!["Meetings and email".into()], "");
        about.answer(vec![], "weekdays 9 to 5");
        assert_eq!(about.work_hours().unwrap().end, "17:00");
        assert_eq!(about.nudges_patch().unwrap()["nudges"].get("mode"), None);
        assert_eq!(AboutYou::new().nudges_patch(), None);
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
