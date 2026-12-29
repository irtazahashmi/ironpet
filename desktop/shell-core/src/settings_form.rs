//! The switches, steppers and fields of the Memory, Inbox, Meetings, Screen and Voice tabs of Settings. One table lists every key the
//! desktop app may change with `PATCH /v1/settings`, with its label, its help text and the range the host checks (the Mac's own
//! ranges). `SettingsForm` holds the host's answer, builds each patch and shows the host's message when it refuses one. No GUI code.

use serde_json::{json, Map, Value};

use crate::pages::PagesHost;

/// What a value may be. The host checks the same rules, so a value that passes here is accepted there.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Rule {
    Bool,
    /// A whole number in the range.
    Int { min: i64, max: i64 },
    /// A number in the range, whole or not.
    Float { min: f64, max: f64 },
    /// Text of 1 to `max` characters.
    Text { max: usize },
    /// Text of up to `max` characters. Empty clears the setting (null).
    OptionalText { max: usize },
    /// Text of up to `max` characters that may be empty. Empty is a value (the provider's default, or off), never null.
    FreeText { max: usize },
    Choice(&'static [&'static str]),
    /// An http or https address of up to 500 characters.
    Url,
    /// A list of up to `max` texts of 1 to 200 characters.
    TextList { max: usize },
}

impl Rule {
    /// Whether `value` is acceptable, with a message that names the setting when it is not.
    pub fn check(&self, label: &str, value: &Value) -> Result<(), String> {
        let bad = |what: String| Err(format!("{label} must be {what}."));
        match *self {
            Rule::Bool => match value {
                Value::Bool(_) => Ok(()),
                _ => bad("on or off".into()),
            },
            Rule::Int { min, max } => match value.as_i64() {
                Some(n) if (min..=max).contains(&n) => Ok(()),
                _ => bad(format!("a whole number from {min} to {max}")),
            },
            Rule::Float { min, max } => match value.as_f64() {
                Some(n) if n >= min && n <= max => Ok(()),
                _ => bad(format!("a number from {min} to {max}")),
            },
            Rule::Text { max } => match value.as_str() {
                Some(s) if !s.trim().is_empty() && s.chars().count() <= max => Ok(()),
                _ => bad(format!("text of 1 to {max} characters")),
            },
            Rule::OptionalText { max } => match value {
                Value::Null => Ok(()),
                Value::String(s) if s.chars().count() <= max => Ok(()),
                _ => bad(format!("text of up to {max} characters")),
            },
            Rule::FreeText { max } => match value {
                Value::String(s) if s.chars().count() <= max => Ok(()),
                _ => bad(format!("text of up to {max} characters")),
            },
            Rule::Choice(options) => match value.as_str() {
                Some(s) if options.contains(&s) => Ok(()),
                _ => bad(format!("one of {}", options.join(", "))),
            },
            Rule::Url => {
                let ok = value.as_str().is_some_and(|s| {
                    s.chars().count() <= 500
                        && url::Url::parse(s)
                            .is_ok_and(|u| matches!(u.scheme(), "http" | "https") && u.host().is_some())
                });
                if ok {
                    Ok(())
                } else {
                    bad("an http or https address".into())
                }
            }
            Rule::TextList { max } => {
                let ok = value.as_array().is_some_and(|list| {
                    list.len() <= max
                        && list.iter().all(|v| {
                            v.as_str()
                                .is_some_and(|s| !s.is_empty() && s.chars().count() <= 200)
                        })
                });
                if ok {
                    Ok(())
                } else {
                    bad(format!("a list of up to {max} texts"))
                }
            }
        }
    }
}

/// One setting: its key in the settings object (`section.name`), the Mac's label and help text, and the rule for its value.
#[derive(Debug, Clone, Copy)]
pub struct Field {
    pub key: &'static str,
    pub label: &'static str,
    pub help: &'static str,
    pub rule: Rule,
}

/// A help text this short is drawn under its label. The longer ones are the Mac's tooltips, and the page's note covers them.
pub const INLINE_HELP_MAX: usize = 150;

impl Field {
    /// The help text, when it is short enough to sit under the label.
    pub fn inline_help(&self) -> Option<&'static str> {
        (!self.help.is_empty() && self.help.chars().count() <= INLINE_HELP_MAX).then_some(self.help)
    }
}

const fn field(key: &'static str, label: &'static str, help: &'static str, rule: Rule) -> Field {
    Field {
        key,
        label,
        help,
        rule,
    }
}

pub const MEMORY_DIGEST_MINUTES: Rule = Rule::Int { min: 15, max: 1440 };
pub const INBOX_SCAN_MINUTES: Rule = Rule::Int { min: 5, max: 1440 };
pub const INBOX_REVIEW_MINUTES: Rule = Rule::Int { min: 15, max: 1440 };
pub const SCREEN_RETENTION_DAYS: Rule = Rule::Int { min: 1, max: 365 };
pub const JOURNAL_RETENTION_DAYS: Rule = Rule::Int { min: 7, max: 3650 };

/// Every key the desktop app changes, with the Mac's wording. The host's list of keys it accepts is `RemoteDesktopHost.desktopKeys`.
pub const FIELDS: &[Field] = &[
    // Memory
    field("memory.reflect", "Learn from chats",
        "Reads your chats with the pet and the answers of automations. A chat goes to its own pet and an automation's answer to the pet that ran it. It only answers: no tools, a scratch folder, every permission refused. Automation answers can only add notes about people and the things discussed, never about you. Notes with keys or passwords are never saved.",
        Rule::Bool),
    field("memory.learnFromMeetings", "Learn from meetings",
        "Reads each meeting summary, with the harness that wrote it. Summaries can only add notes about people and the things discussed, never about you. A summary written while this is off is never read.",
        Rule::Bool),
    field("memory.reflectAgent", "Harness", "", Rule::OptionalText { max: 64 }),
    field("memory.reflectModel", "Model", "", Rule::OptionalText { max: 128 }),
    field("memory.digestMinutes", "Learn every", "", MEMORY_DIGEST_MINUTES),
    field("memory.learnFromScreen", "Learn from the screen", "", Rule::Bool),
    // Inbox
    field("tasks.inboxScan", "Add from chats",
        "Sends the chat messages that are new to the agent of that chat.", Rule::Bool),
    field("tasks.meetingSuggestions", "Add from meetings",
        "When a meeting summary is written, sends the action items it marks as yours to the summary agent.",
        Rule::Bool),
    field("tasks.inboxScanMinutes", "Scan every",
        "Chats and the screen are read on this schedule. A meeting is read when its summary is written.",
        INBOX_SCAN_MINUTES),
    field("tasks.inboxScanScreen", "Add from the screen",
        "Also reads the text of the screen captures that screen capture saves. Needs screen capture to be on.",
        Rule::Bool),
    field("tasks.inboxScanBubbles", "Show bubbles", "", Rule::Bool),
    field("tasks.inboxReview", "Check open items at their source", "", Rule::Bool),
    field("tasks.inboxReviewMinutes", "Review every", "", INBOX_REVIEW_MINUTES),
    // Screen
    field("screenCapture.enabled", "Screen capture", "", Rule::Bool),
    field("screenCapture.ocr", "Read windows that have no text from a screenshot", "", Rule::Bool),
    field("screenCapture.retentionDays", "Keep captures for", "", SCREEN_RETENTION_DAYS),
    field("screenCapture.excludedApps", "Never capture", "", Rule::TextList { max: 200 }),
    field("journal.enabled", "Daily journal", "", Rule::Bool),
    field("review.enabled", "Weekly review", "", Rule::Bool),
    field("review.weekday", "Day", "", Rule::Int { min: 1, max: 7 }),
    field("review.hour", "Hour", "", Rule::Int { min: 0, max: 23 }),
    field("review.minute", "Minute", "", Rule::Int { min: 0, max: 59 }),
    field("voiceMode.silenceSeconds", "Stop listening after", "", Rule::Int { min: 5, max: 120 }),
    field("voiceMode.endPauseSeconds", "Send the message after", "", Rule::Float { min: 1.0, max: 10.0 }),
    field("voiceMode.speakJobUpdates", "Speak job updates", "", Rule::Bool),
    field("journal.retentionDays", "Keep journal entries for", "", JOURNAL_RETENTION_DAYS),
    field("desktopControl.enabled", "Desktop control", "", Rule::Bool),
    // Meetings
    field("meetings.enabled", "Meeting transcripts", "", Rule::Bool),
    field("meetings.offerToRecordCalls", "Offer to record calls", "", Rule::Bool),
    field("meetings.suggestRoomRecordings", "Suggest recording room meetings", "", Rule::Bool),
    field("meetings.ignoredMicApps", "Never treat as a call", "", Rule::TextList { max: 200 }),
    field("tasks.meetingSuggestionBubbles", "Show bubbles for meeting action items", "", Rule::Bool),
    field("meetings.recogniseSpeakers", "Recognise speakers in meetings", "", Rule::Bool),
    field("meetings.autoSummary", "Summarize automatically when a meeting ends", "", Rule::Bool),
    field("meetings.summaryAgent", "Summary harness", "", Rule::Text { max: 64 }),
    field("meetings.summaryModel", "Summary model", "", Rule::OptionalText { max: 128 }),
    // Voice
    field("voice.enabled", "Voice notes", "", Rule::Bool),
    field("voice.holdToTalk", "Hold to talk", "", Rule::Bool),
    field("voice.provider", "Voice runs on", "", Rule::Choice(&["server", "onDevice"])),
    field("voice.baseUrl", "Base URL", "", Rule::Url),
    field("voice.model", "Transcription model", "", Rule::Text { max: 200 }),
    field("voice.removeFillerWords", "Remove filler words", "", Rule::Bool),
    field("voice.transcriptionModel", "Speech to text engine", "", Rule::Text { max: 32 }),
    field("speech.voice", "Voice", "", Rule::Text { max: 64 }),
    field("speech.model", "Speech model", "", Rule::Text { max: 200 }),
    field("speech.speed", "Speed", "", Rule::Float { min: 0.5, max: 2.0 }),
    // General
    field("chat.pasteAttachmentChars", "Over this many characters", "", Rule::Int { min: 500, max: 100_000 }),
    field("chat.pasteAttachmentLines", "Over this many lines", "", Rule::Int { min: 10, max: 2_000 }),
    field("pet.name", "Name", "", Rule::Text { max: 80 }),
    field("chat.background", "Chat background", "", Rule::Text { max: 64 }),
    field("welcomeBack.enabled", "Welcome back summary", "", Rule::Bool),
    field("remote.machineName", "Name", "", Rule::OptionalText { max: 80 }),
    field("replyDraft.agent", "Reply draft agent", "", Rule::OptionalText { max: 64 }),
    field("replyDraft.model", "Reply draft model", "", Rule::OptionalText { max: 128 }),
    field("replyDraft.myNames", "Names in chat apps", "", Rule::TextList { max: 50 }),
    // Integrations
    field("integrations.shareMCPSignIns", "MCP sign-ins", "", Rule::Bool),
    field("telegram.enabled", "Telegram", "", Rule::Bool),
    // Automations
    field("automations.autoApprove", "Auto-approve automation changes", "", Rule::Bool),
    field("automations.autoApproveBubbles", "Show bubbles", "", Rule::Bool),
    field("automations.autoFix", "Ask the pet to fix automations that fail", "", Rule::Bool),
    field("automations.logRetentionDays", "Keep logs for", "", Rule::Int { min: 1, max: 365 }),
    field("reminders.idleResetMinutes", "Reset after being away", "", Rule::Int { min: 1, max: 60 }),
    field("reminders.snoozeMinutes", "Snooze for", "", Rule::Int { min: 1, max: 120 }),
    field("nudges.mode", "Speak up", "", Rule::Choice(&["quiet", "proactive"])),
    field("nudges.workHours.enabled", "Only nudge during work hours", "", Rule::Bool),
    field("nudges.workHours.start", "From", "", Rule::Text { max: 5 }),
    field("nudges.workHours.end", "Until", "", Rule::Text { max: 5 }),
    field("nudges.workHours.weekdays", "On", "", Rule::TextList { max: 7 }),
    // Desktop agent. The host's `desktopAgentKeys` has the same ranges.
    field("desktopControl.agentProvider", "Model", "", Rule::Choice(&["anthropic", "openai", "chatgpt"])),
    field("desktopControl.agentModel", "Model name", "", Rule::FreeText { max: 128 }),
    field("desktopControl.companion", "Companion", "", Rule::Choice(&["flame", "star", "heart"])),
    field("desktopControl.elementList", "Element list with the screen", "", Rule::Bool),
    field("desktopControl.showStatusLabel", "Show status under the flame", "", Rule::Bool),
    field("desktopControl.showTaskTime", "Show task time", "", Rule::Bool),
    field("desktopControl.saveFramesFolder", "Folder", "", Rule::FreeText { max: 1024 }),
    field("desktopControl.agentEffort", "Effort at start", "", Rule::Choice(&["low", "medium", "high"])),
    field("desktopControl.agentEffortMax", "Highest effort", "", Rule::Choice(&["low", "medium", "high"])),
    field("desktopControl.taskLimit.enabled", "Money limit per task", "", Rule::Bool),
    field("desktopControl.taskLimit.dollars", "Money limit per task in dollars", "", Rule::Float { min: 0.01, max: 1000.0 }),
    field("desktopControl.agentEndPauseSeconds", "End of message pause", "", Rule::Float { min: 0.3, max: 5.0 }),
    field("desktopControl.speakReplies", "Speak replies", "", Rule::Bool),
    field("desktopControl.stopWords", "Stop words", "", Rule::TextList { max: 20 }),
    field("desktopControl.waitWords", "Wait words", "", Rule::TextList { max: 20 }),
];

/// The setting with this key.
pub fn find(key: &str) -> Option<&'static Field> {
    FIELDS.iter().find(|f| f.key == key)
}

/// The patch that sets one value: `memory.reflect` and `true` give `{"memory":{"reflect":true}}`.
pub fn patch_for(key: &str, value: Value) -> Value {
    let mut patch = Value::Null;
    merge_into(&mut patch, nested(key, value));
    patch
}

fn nested(key: &str, value: Value) -> Value {
    key.rsplit('.').fold(value, |inner, part| {
        let mut object = Map::new();
        object.insert(part.to_string(), inner);
        Value::Object(object)
    })
}

/// Merges `from` into `into`, key by key. A value that is not an object replaces the old one.
pub(crate) fn merge_into(into: &mut Value, from: Value) {
    match (into, from) {
        (Value::Object(old), Value::Object(new)) => {
            for (key, value) in new {
                match old.get_mut(&key) {
                    Some(existing) => merge_into(existing, value),
                    None => {
                        old.insert(key, value);
                    }
                }
            }
        }
        (slot, value) => *slot = value,
    }
}

/// The next value of a stepper. The minute settings step by 15 up to an hour and by an hour after it, as the Mac's do. The journal keeps
/// 30 days at a time and screen captures one. The result stays in the field's range.
pub fn stepped(key: &str, current: i64, up: bool) -> i64 {
    let Some(Field {
        rule: Rule::Int { min, max },
        ..
    }) = find(key)
    else {
        return current;
    };
    let step = match key {
        "memory.digestMinutes" | "tasks.inboxScanMinutes" | "tasks.inboxReviewMinutes" => {
            if up {
                if current < 60 { 15 } else { 60 }
            } else if current > 60 {
                60
            } else {
                15
            }
        }
        "journal.retentionDays" => 30,
        "voiceMode.silenceSeconds" => 5,
        "reminders.idleResetMinutes" | "reminders.snoozeMinutes" => 5,
        _ => 1,
    };
    let next = if up { current + step } else { current - step };
    next.clamp(*min, *max)
}

/// "5 min", "hour", "2 hours": how the Inbox page writes an interval.
pub fn interval(minutes: i64) -> String {
    if minutes >= 60 && minutes % 60 == 0 {
        if minutes == 60 {
            "hour".into()
        } else {
            format!("{} hours", minutes / 60)
        }
    } else {
        format!("{minutes} min")
    }
}

/// The label of a stepper with its value, as the Mac words it.
pub fn stepper_label(key: &str, value: i64) -> String {
    match key {
        "memory.digestMinutes" => format!("Learn every {value} min"),
        "tasks.inboxScanMinutes" => format!("Scan every {}", interval(value)),
        "tasks.inboxReviewMinutes" => format!("Review every {}", interval(value)),
        "journal.retentionDays" => format!("Keep journal entries for {value} days"),
        "screenCapture.retentionDays" => format!("Keep captures for {value} days"),
        _ => format!("{value}"),
    }
}

/// The values the host sent, and the last refusal. Every change is one `PATCH`. The form keeps the host's answer, so what it shows is
/// what the host has, and a refused change leaves the old value in place.
#[derive(Debug, Clone, Default)]
pub struct SettingsForm {
    values: Value,
    loaded: bool,
    error: Option<String>,
}

impl SettingsForm {
    pub fn new() -> Self {
        Self::default()
    }

    /// A form filled with settings, for previews and tests.
    pub fn with_values(values: Value) -> Self {
        Self {
            values,
            loaded: true,
            error: None,
        }
    }

    /// A form filled from the JSON text of a settings answer, for previews.
    pub fn with_json(text: &str) -> Self {
        Self::with_values(serde_json::from_str(text).unwrap_or(Value::Null))
    }

    pub fn loaded(&self) -> bool {
        self.loaded
    }

    pub fn error(&self) -> Option<&str> {
        self.error.as_deref()
    }

    /// Shows a refusal of a call that did not go through the form (the flame's reset).
    pub fn set_error(&mut self, text: String) {
        self.error = Some(text);
    }

    pub fn clear_error(&mut self) {
        self.error = None;
    }

    pub fn load(&mut self, host: &dyn PagesHost) {
        match host.settings() {
            Ok(values) => {
                self.values = values;
                self.loaded = true;
                self.error = None;
            }
            Err(e) => self.error = Some(e),
        }
    }

    fn value(&self, key: &str) -> Option<&Value> {
        key.split('.')
            .try_fold(&self.values, |value, part| value.get(part))
    }

    pub fn bool(&self, key: &str) -> bool {
        self.value(key).and_then(Value::as_bool).unwrap_or(false)
    }

    /// A switch the host may leave out: `default` when the key is missing.
    pub fn bool_or(&self, key: &str, default: bool) -> bool {
        self.value(key).and_then(Value::as_bool).unwrap_or(default)
    }

    pub fn float(&self, key: &str) -> Option<f64> {
        self.value(key).and_then(Value::as_f64)
    }

    pub fn int(&self, key: &str) -> Option<i64> {
        self.value(key).and_then(Value::as_i64)
    }

    /// The text of a setting. A null or a missing value is `None`.
    pub fn text(&self, key: &str) -> Option<&str> {
        self.value(key).and_then(Value::as_str)
    }

    /// The rules that file time under a project, as (pattern, project).
    pub fn project_rules(&self) -> Vec<(String, String)> {
        self.value("review.projectRules")
            .and_then(Value::as_array)
            .map(|rules| {
                rules
                    .iter()
                    .filter_map(|r| Some((r.get("pattern")?.as_str()?.to_string(), r.get("project")?.as_str()?.to_string())))
                    .collect()
            })
            .unwrap_or_default()
    }

    /// Saves the rules. The host drops blank and repeated patterns, and its answer is what the form then shows.
    pub fn set_project_rules(&mut self, host: &dyn PagesHost, rules: &[(String, String)]) -> bool {
        match host.set_project_rules(rules) {
            Ok(saved) => {
                let list: Vec<Value> = saved.iter().map(|(p, j)| serde_json::json!({ "pattern": p, "project": j })).collect();
                merge_into(&mut self.values, serde_json::json!({ "review": { "projectRules": list } }));
                self.error = None;
                true
            }
            Err(e) => {
                self.error = Some(e);
                false
            }
        }
    }

    pub fn list(&self, key: &str) -> Vec<String> {
        self.value(key)
            .and_then(Value::as_array)
            .map(|list| {
                list.iter()
                    .filter_map(|v| v.as_str().map(str::to_string))
                    .collect()
            })
            .unwrap_or_default()
    }

    /// The parts the host has (the `host` object of the settings answer). All of them until the host says otherwise.
    pub fn host_parts(&self) -> crate::host_parts::HostParts {
        crate::host_parts::HostParts::from_settings(&self.values)
    }

    /// Whether the host stores a key for the voice server. The key itself is never here.
    pub fn voice_key_set(&self) -> bool {
        self.bool("voice.key_set")
    }

    /// Memory learns from at least one source, so its harness, model and interval apply.
    pub fn learns(&self) -> bool {
        self.bool("memory.reflect")
            || self.bool("memory.learnFromMeetings")
            || self.bool("memory.learnFromScreen")
    }

    /// The line under Learning when the last memory pass failed. None when it worked or none ran, and while no source is on.
    pub fn memory_failure(&self) -> Option<String> {
        let reason = self.text("memory.lastError").filter(|r| !r.is_empty())?;
        self.learns().then(|| format!("The last pass failed: {reason}"))
    }

    /// Whether the control of `key` can be used now. The Mac greys out the same ones: a setting that does nothing while its switch is off.
    pub fn is_enabled(&self, key: &str) -> bool {
        let capture = self.bool("screenCapture.enabled");
        let scans = self.bool("tasks.inboxScan") || self.bool("tasks.inboxScanScreen");
        match key {
            "memory.reflectAgent" | "memory.reflectModel" | "memory.digestMinutes" => self.learns(),
            "memory.learnFromScreen" => capture || self.bool(key),
            "tasks.inboxScanMinutes" | "tasks.inboxScanBubbles" => scans,
            "tasks.inboxScanScreen" => capture || self.bool(key),
            "tasks.inboxReviewMinutes" => self.bool("tasks.inboxReview"),
            "meetings.offerToRecordCalls" | "meetings.suggestRoomRecordings" => {
                self.bool("meetings.enabled")
            }
            "tasks.meetingSuggestionBubbles" => self.bool("tasks.meetingSuggestions"),
            "voice.holdToTalk" => self.bool("voice.enabled"),
            "automations.autoApproveBubbles" => self.bool("automations.autoApprove"),
            "nudges.workHours.start" | "nudges.workHours.end" | "nudges.workHours.weekdays" => {
                self.bool("nudges.workHours.enabled")
            }
            _ => true,
        }
    }

    /// Sends one value. Returns whether the host took it.
    pub fn set(&mut self, host: &dyn PagesHost, key: &str, value: Value) -> bool {
        self.set_many(host, vec![(key, value)])
    }

    /// Sends several values in one patch, so the host never holds half of a change (a new harness clears the model of the old one).
    pub fn set_many(&mut self, host: &dyn PagesHost, changes: Vec<(&str, Value)>) -> bool {
        let mut patch = Value::Null;
        for (key, value) in changes {
            let Some(field) = find(key) else {
                self.error = Some(format!("{key} is not a setting of this app."));
                return false;
            };
            if let Err(e) = field.rule.check(field.label, &value) {
                self.error = Some(e);
                return false;
            }
            merge_into(&mut patch, nested(key, value));
        }
        match host.patch_settings(&patch) {
            Ok(answer) => {
                // The answer is the whole object. A host that answers less keeps what the form had.
                merge_into(&mut self.values, answer);
                self.loaded = true;
                self.error = None;
                true
            }
            Err(e) => {
                self.error = Some(e);
                false
            }
        }
    }

    pub fn toggle(&mut self, host: &dyn PagesHost, key: &str) -> bool {
        let next = !self.bool(key);
        self.set(host, key, Value::Bool(next))
    }

    /// Takes the settings a call answered with (a new chat background), or shows the host's refusal.
    pub fn adopt(&mut self, answer: Result<Value, String>) -> bool {
        match answer {
            Ok(values) => {
                merge_into(&mut self.values, values);
                self.loaded = true;
                self.error = None;
                true
            }
            Err(e) => {
                self.error = Some(e);
                false
            }
        }
    }

    /// Saves a number typed into a field. Text that is not a whole number is refused with the setting's own message.
    pub fn set_number(&mut self, host: &dyn PagesHost, key: &str, text: &str) -> bool {
        match text.trim().replace(['.', ','], "").parse::<i64>() {
            Ok(n) if self.int(key) != Some(n) => self.set(host, key, json!(n)),
            Ok(_) => false,
            Err(_) => {
                let label = find(key).map_or(key, |f| f.label);
                self.error = Some(format!("{label} must be a whole number."));
                false
            }
        }
    }

    /// Moves a stepper one step.
    pub fn step(&mut self, host: &dyn PagesHost, key: &str, up: bool) -> bool {
        let Some(current) = self.int(key) else {
            return false;
        };
        let next = stepped(key, current, up);
        if next == current {
            return false;
        }
        self.set(host, key, json!(next))
    }

    /// Saves typed text. Text of a setting that may be empty becomes null when it is blank.
    pub fn set_text(&mut self, host: &dyn PagesHost, key: &str, text: &str) -> bool {
        let text = text.trim();
        let value = match find(key).map(|f| f.rule) {
            Some(Rule::OptionalText { .. }) if text.is_empty() => Value::Null,
            _ => Value::String(text.to_string()),
        };
        self.set(host, key, value)
    }

    /// Saves the names typed as "Al, Aleks, A. M.". Blank entries are dropped. Sends nothing when the list is the saved one.
    pub fn set_names(&mut self, host: &dyn PagesHost, text: &str) -> bool {
        let names: Vec<String> = text.split(',').map(str::trim).filter(|n| !n.is_empty()).map(str::to_string).collect();
        if names == self.list("replyDraft.myNames") {
            return false;
        }
        self.set(host, "replyDraft.myNames", json!(names))
    }

    /// The saved names as the field shows them.
    pub fn names_text(&self) -> String {
        self.list("replyDraft.myNames").join(", ")
    }

    /// Whether the host's answer has the reply draft settings. An older server's answer has none, and refuses their keys.
    pub fn has_reply_draft(&self) -> bool {
        self.value("replyDraft").is_some_and(Value::is_object)
    }

    /// Chooses the harness of Memory (`memory.reflectAgent`) or Meetings (`meetings.summaryAgent`). A model id of one harness means
    /// nothing to another, so a change clears the model in the same patch.
    pub fn set_agent(&mut self, host: &dyn PagesHost, key: &str, agent: Option<&str>) -> bool {
        let model_key = match key {
            "memory.reflectAgent" => "memory.reflectModel",
            "replyDraft.agent" => "replyDraft.model",
            _ => "meetings.summaryModel",
        };
        let agent = agent.map_or(Value::Null, |a| json!(a));
        if self.value(key).unwrap_or(&Value::Null) == &agent {
            return false;
        }
        self.set_many(host, vec![(key, agent), (model_key, Value::Null)])
    }

    /// Adds an app to the list of apps that screen capture never reads. A bundle id or a name, as the Mac takes it.
    pub fn exclude_app(&mut self, host: &dyn PagesHost, entry: &str) -> bool {
        let entry = entry.trim();
        let mut list = self.list("screenCapture.excludedApps");
        if entry.is_empty() || list.iter().any(|e| e == entry) {
            return false;
        }
        list.push(entry.to_string());
        self.set(host, "screenCapture.excludedApps", json!(list))
    }

    /// Adds an app that never counts as a call, by bundle id or name.
    pub fn ignore_mic_app(&mut self, host: &dyn PagesHost, entry: &str) -> bool {
        let entry = entry.trim();
        let mut list = self.list("meetings.ignoredMicApps");
        if entry.is_empty() || list.iter().any(|e| e == entry) {
            return false;
        }
        list.push(entry.to_string());
        self.set(host, "meetings.ignoredMicApps", json!(list))
    }

    /// Counts the app as a call again.
    pub fn unignore_mic_app(&mut self, host: &dyn PagesHost, entry: &str) -> bool {
        let mut list = self.list("meetings.ignoredMicApps");
        list.retain(|e| e != entry);
        self.set(host, "meetings.ignoredMicApps", json!(list))
    }

    /// Captures the app again.
    pub fn include_app(&mut self, host: &dyn PagesHost, entry: &str) -> bool {
        let mut list = self.list("screenCapture.excludedApps");
        list.retain(|e| e != entry);
        self.set(host, "screenCapture.excludedApps", json!(list))
    }

    /// Stores the voice server's key on the host, or removes it when `key` is blank. The key is not kept here.
    pub fn save_voice_key(&mut self, host: &dyn PagesHost, key: &str) -> bool {
        let key = key.trim();
        if key.chars().count() > 512 {
            self.error = Some("The key can have up to 512 characters.".into());
            return false;
        }
        match host.put_voice_key(key) {
            Ok(set) => {
                merge_into(&mut self.values, nested("voice.key_set", Value::Bool(set)));
                self.error = None;
                true
            }
            Err(e) => {
                self.error = Some(e);
                false
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pages::fake::FakePages;

    /// The coding keys of `Config.Meetings` in `Sources/IronPetCore/Support/Config.swift`, and whether the Swift settings window shows
    /// the key. Copy this list again when the Swift struct changes.
    const SWIFT_MEETINGS_KEYS: &[(&str, bool)] = &[
        ("enabled", true),
        ("lastApp", false),
        ("summaryAgent", true),
        ("summaryModel", true),
        ("autoSummary", true),
        ("offerToRecordCalls", true),
        ("suggestRoomRecordings", true),
        ("ignoredMicApps", true),
        ("recogniseSpeakers", true),
        ("transcriptCharacters", false),
    ];

    #[test]
    fn every_meetings_key_the_swift_settings_show_is_a_field_and_no_field_is_unknown() {
        let fields: Vec<&str> = FIELDS.iter().map(|f| f.key).filter(|k| k.starts_with("meetings.")).collect();
        for (key, shown) in SWIFT_MEETINGS_KEYS {
            let full = format!("meetings.{key}");
            assert_eq!(fields.contains(&full.as_str()), *shown, "{full}");
        }
        for field in fields {
            let name = field.trim_start_matches("meetings.");
            assert!(SWIFT_MEETINGS_KEYS.iter().any(|(k, _)| *k == name), "{field} is not a key of Config.Meetings");
        }
    }

    fn sample() -> Value {
        json!({
            "memory": {"digestMinutes": 60, "learnFromMeetings": false, "learnFromScreen": false, "reflect": true,
                       "reflectAgent": null, "reflectModel": null},
            "tasks": {"inboxScan": false, "inboxScanMinutes": 30, "inboxScanScreen": false, "inboxScanBubbles": true,
                      "inboxReview": false, "inboxReviewMinutes": 120, "meetingSuggestions": true, "meetingSuggestionBubbles": true},
            "screenCapture": {"enabled": true, "ocr": false, "retentionDays": 30, "excludedApps": ["com.apple.Notes"]},
            "desktopControl": {"enabled": false, "agentProvider": "anthropic", "agentModel": "", "companion": "flame", "elementList": true,
                               "showStatusLabel": true, "showTaskTime": false, "agentEffort": "low", "agentEffortMax": "high",
                               "taskLimit": {"enabled": true, "dollars": 10.0}, "agentEndPauseSeconds": 1.1, "saveFramesFolder": "", "speakReplies": false,
                               "stopWords": ["stop"], "waitWords": ["wait"]},
            "journal": {"enabled": true, "retentionDays": 365},
            "review": {"enabled": true, "weekday": 6, "hour": 16, "minute": 0, "projectRules": []},
            "voiceMode": {"silenceSeconds": 20, "endPauseSeconds": 2.5, "speakJobUpdates": true, "wakeWord": false},
            "meetings": {"enabled": false, "autoSummary": true, "offerToRecordCalls": true, "suggestRoomRecordings": false,
                         "recogniseSpeakers": false, "summaryAgent": "claude", "summaryModel": null, "ignoredMicApps": []},
            "voice": {"transcriptionModel": "parakeet-ultra", "enabled": true, "baseUrl": "http://localhost:8000/v1", "model": "whisper-1", "holdToTalk": true,
                      "provider": "server", "key_set": false, "removeFillerWords": true},
            "speech": {"enabled": true, "voice": "am_puck", "model": "kokoro", "speed": 1.0},
            "chat": {"background": "paws", "pasteAttachmentChars": 4000, "pasteAttachmentLines": 60},
            "welcomeBack": {"enabled": true},
            "pet": {"name": "Ghost"},
            "reminders": {"idleResetMinutes": 5, "snoozeMinutes": 10},
            "replyDraft": {"agent": null, "model": null, "myNames": []},
            "remote": {"machineName": "Studio PC"}, "integrations": {"shareMCPSignIns": false}, "telegram": {"enabled": false},
            "automations": {"autoApprove": false, "autoApproveBubbles": true, "autoFix": true, "logRetentionDays": 14},
            "nudges": {"mode": "quiet", "workHours": {"enabled": false, "start": "09:00", "end": "17:00",
                                                       "weekdays": ["mon", "tue", "wed", "thu", "fri"]}},
        })
    }

    #[test]
    fn the_failed_memory_pass_is_worded_only_while_a_source_is_on() {
        let (mut form, host) = form();
        let set = |form: &mut SettingsForm, error: Option<Value>, reflect: bool| {
            let mut values = sample();
            values["memory"]["reflect"] = json!(reflect);
            if let Some(error) = error {
                values["memory"]["lastError"] = error;
            }
            *host.settings.borrow_mut() = values;
            form.load(&host);
        };
        set(&mut form, None, true);
        assert_eq!(form.memory_failure(), None, "missing");
        set(&mut form, Some(Value::Null), true);
        assert_eq!(form.memory_failure(), None, "null");
        set(&mut form, Some(json!("")), true);
        assert_eq!(form.memory_failure(), None, "empty");
        set(&mut form, Some(json!("agent missing")), true);
        assert_eq!(form.memory_failure().as_deref(), Some("The last pass failed: agent missing"));
        set(&mut form, Some(json!("agent missing")), false);
        assert_eq!(form.memory_failure(), None, "no source on");
    }

    fn form() -> (SettingsForm, FakePages) {
        let host = FakePages::new();
        *host.settings.borrow_mut() = sample();
        let mut form = SettingsForm::new();
        form.load(&host);
        (form, host)
    }

    /// A value that the rule must refuse, and one it must take, for every kind of rule.
    fn samples(rule: Rule) -> (Vec<Value>, Vec<Value>) {
        match rule {
            Rule::Bool => (vec![json!(true), json!(false)], vec![json!(1), json!("yes"), Value::Null]),
            Rule::Int { min, max } => (
                vec![json!(min), json!(max), json!((min + max) / 2)],
                vec![json!(min - 1), json!(max + 1), json!(1.5), json!("5"), json!(true)],
            ),
            Rule::Float { min, max } => (
                vec![json!(min), json!(max), json!((min + max) / 2.0)],
                vec![json!(min - 0.1), json!(max + 0.1), json!("1"), json!(true)],
            ),
            Rule::Text { max } => (
                vec![json!("x"), json!("y".repeat(max))],
                vec![json!(""), json!("   "), json!("y".repeat(max + 1)), Value::Null],
            ),
            Rule::OptionalText { max } => (
                vec![Value::Null, json!(""), json!("y".repeat(max))],
                vec![json!("y".repeat(max + 1)), json!(3)],
            ),
            Rule::FreeText { max } => (
                vec![json!(""), json!("y".repeat(max))],
                vec![json!("y".repeat(max + 1)), json!(3), Value::Null],
            ),
            Rule::Choice(options) => (
                options.iter().map(|o| json!(o)).collect(),
                vec![json!("elsewhere"), json!(1)],
            ),
            Rule::Url => (
                vec![json!("http://localhost:8000/v1"), json!("https://api.example.com")],
                vec![json!("ftp://example.com"), json!("localhost"), json!("")],
            ),
            Rule::TextList { max } => (
                vec![json!([]), json!(["a"]), json!(vec!["a"; max])],
                vec![json!(vec!["a"; max + 1]), json!([""]), json!([1]), json!("a")],
            ),
        }
    }

    #[test]
    fn every_key_takes_its_range_and_refuses_what_is_outside_it() {
        for field in FIELDS {
            let (good, bad) = samples(field.rule);
            for value in good {
                assert!(field.rule.check(field.label, &value).is_ok(), "{} refuses {value}", field.key);
            }
            for value in bad {
                let message = field.rule.check(field.label, &value).unwrap_err();
                assert!(message.starts_with(field.label), "{} says {message}", field.key);
            }
        }
    }

    #[test]
    fn the_ranges_are_the_macs() {
        let range = |key: &str| match find(key).unwrap().rule {
            Rule::Int { min, max } => (min, max),
            other => panic!("{key} is {other:?}"),
        };
        assert_eq!(range("memory.digestMinutes"), (15, 1440));
        assert_eq!(range("tasks.inboxScanMinutes"), (5, 1440));
        assert_eq!(range("tasks.inboxReviewMinutes"), (15, 1440));
        assert_eq!(range("screenCapture.retentionDays"), (1, 365));
        assert_eq!(range("journal.retentionDays"), (7, 3650));
    }

    #[test]
    fn every_key_is_listed_once_and_has_a_label() {
        let mut keys: Vec<_> = FIELDS.iter().map(|f| f.key).collect();
        keys.sort();
        let count = keys.len();
        keys.dedup();
        assert_eq!(keys.len(), count);
        assert!(FIELDS.iter().all(|f| !f.label.is_empty() && f.key.contains('.')));
    }

    #[test]
    fn a_patch_nests_the_key_under_its_section() {
        assert_eq!(patch_for("memory.reflect", json!(true)), json!({"memory": {"reflect": true}}));
        assert_eq!(
            patch_for("screenCapture.retentionDays", json!(7)),
            json!({"screenCapture": {"retentionDays": 7}})
        );
    }

    #[test]
    fn only_a_short_help_text_is_drawn_under_its_label() {
        assert!(find("memory.reflect").unwrap().inline_help().is_none());
        assert!(find("memory.digestMinutes").unwrap().inline_help().is_none(), "the Mac has no line under Learn every");
        assert!(find("tasks.inboxScan").unwrap().inline_help().is_some());
        assert!(find("journal.enabled").unwrap().inline_help().is_none());
    }

    #[test]
    fn the_sample_has_a_value_for_every_key() {
        let form = SettingsForm::with_values(sample());
        for field in FIELDS {
            assert!(
                form.value(field.key).is_some(),
                "the host's settings carry {}",
                field.key
            );
        }
    }

    #[test]
    fn a_change_sends_only_its_key_and_shows_the_hosts_answer() {
        let (mut form, host) = form();
        assert!(form.toggle(&host, "memory.learnFromMeetings"));
        assert_eq!(
            *host.patches.borrow(),
            [json!({"memory": {"learnFromMeetings": true}})]
        );
        assert!(form.bool("memory.learnFromMeetings"));
        // The host's answer wins over what was asked: it may have changed another key.
        host.settings.borrow_mut()["memory"]["digestMinutes"] = json!(45);
        assert!(form.toggle(&host, "memory.learnFromMeetings"));
        assert_eq!(form.int("memory.digestMinutes"), Some(45));
    }

    #[test]
    fn a_refused_change_keeps_the_old_value_and_shows_the_hosts_message() {
        let (mut form, host) = form();
        *host.fail.borrow_mut() = Some("\"journal.retentionDays\" must be a whole number from 7 to 3650".into());
        assert!(!form.set(&host, "journal.retentionDays", json!(30)));
        assert_eq!(form.int("journal.retentionDays"), Some(365));
        assert_eq!(
            form.error(),
            Some("\"journal.retentionDays\" must be a whole number from 7 to 3650")
        );
        *host.fail.borrow_mut() = None;
        assert!(form.set(&host, "journal.retentionDays", json!(30)));
        assert!(form.error().is_none());
    }

    #[test]
    fn a_value_outside_the_range_is_not_sent() {
        let (mut form, host) = form();
        assert!(!form.set(&host, "journal.retentionDays", json!(3)));
        assert!(host.patches.borrow().is_empty());
        assert!(form.error().unwrap().contains("7 to 3650"));
        assert!(!form.set(&host, "memory.nothing", json!(true)));
        assert!(host.patches.borrow().is_empty());
    }

    #[test]
    fn steppers_follow_the_macs_steps_and_stop_at_the_ends() {
        assert_eq!(stepped("memory.digestMinutes", 60, true), 120);
        assert_eq!(stepped("memory.digestMinutes", 60, false), 45);
        assert_eq!(stepped("memory.digestMinutes", 15, false), 15);
        assert_eq!(stepped("memory.digestMinutes", 1440, true), 1440);
        assert_eq!(stepped("memory.digestMinutes", 120, false), 60);
        assert_eq!(stepped("tasks.inboxScanMinutes", 5, true), 20);
        assert_eq!(stepped("journal.retentionDays", 365, true), 395);
        assert_eq!(stepped("journal.retentionDays", 7, false), 7);
        assert_eq!(stepped("screenCapture.retentionDays", 365, true), 365);
        assert_eq!(stepped("screenCapture.retentionDays", 30, false), 29);
    }

    #[test]
    fn a_stepper_never_leaves_its_range_from_any_start() {
        for field in FIELDS {
            let Rule::Int { min, max } = field.rule else {
                continue;
            };
            for start in [min, min + 1, 59, 60, 61, max - 1, max] {
                if !(min..=max).contains(&start) {
                    continue;
                }
                for up in [true, false] {
                    let next = stepped(field.key, start, up);
                    assert!((min..=max).contains(&next), "{} from {start}", field.key);
                    assert!(field.rule.check(field.label, &json!(next)).is_ok());
                }
            }
        }
    }

    #[test]
    fn stepping_sends_the_next_value() {
        let (mut form, host) = form();
        assert!(form.step(&host, "memory.digestMinutes", true));
        assert_eq!(
            *host.patches.borrow(),
            [json!({"memory": {"digestMinutes": 120}})]
        );
        assert_eq!(form.int("memory.digestMinutes"), Some(120));
        assert!(form.step(&host, "screenCapture.retentionDays", false));
        assert_eq!(form.int("screenCapture.retentionDays"), Some(29));
    }

    #[test]
    fn labels_are_the_macs() {
        assert_eq!(stepper_label("memory.digestMinutes", 60), "Learn every 60 min");
        assert_eq!(stepper_label("tasks.inboxScanMinutes", 30), "Scan every 30 min");
        assert_eq!(stepper_label("tasks.inboxReviewMinutes", 60), "Review every hour");
        assert_eq!(stepper_label("tasks.inboxReviewMinutes", 120), "Review every 2 hours");
        assert_eq!(stepper_label("journal.retentionDays", 365), "Keep journal entries for 365 days");
        assert_eq!(stepper_label("screenCapture.retentionDays", 30), "Keep captures for 30 days");
    }

    #[test]
    fn a_new_harness_clears_the_model_in_the_same_patch() {
        let (mut form, host) = form();
        assert!(form.set_agent(&host, "memory.reflectAgent", Some("codex")));
        assert_eq!(
            *host.patches.borrow(),
            [json!({"memory": {"reflectAgent": "codex", "reflectModel": null}})]
        );
        // The same harness again sends nothing.
        assert!(!form.set_agent(&host, "memory.reflectAgent", Some("codex")));
        assert_eq!(host.patches.borrow().len(), 1);
        assert!(form.set_agent(&host, "memory.reflectAgent", None));
        assert_eq!(form.text("memory.reflectAgent"), None);
    }

    #[test]
    fn a_reply_draft_agent_clears_only_the_reply_draft_model() {
        let (mut form, host) = form();
        assert!(form.set_agent(&host, "replyDraft.agent", Some("codex")));
        assert_eq!(*host.patches.borrow(), [json!({"replyDraft": {"agent": "codex", "model": null}})]);
        assert_eq!(form.text("meetings.summaryModel"), None);
        assert!(!form.set_agent(&host, "replyDraft.agent", Some("codex")));
        assert!(form.set_agent(&host, "replyDraft.agent", None));
        assert_eq!(host.patches.borrow()[1], json!({"replyDraft": {"agent": null, "model": null}}));
    }

    #[test]
    fn the_reply_draft_model_sends_null_default_or_the_id() {
        let (mut form, host) = form();
        assert!(form.set_text(&host, "replyDraft.model", "sonnet"));
        assert!(form.set_text(&host, "replyDraft.model", ""));
        assert!(form.set_text(&host, "replyDraft.model", "default"));
        assert_eq!(
            *host.patches.borrow(),
            [
                json!({"replyDraft": {"model": "sonnet"}}),
                json!({"replyDraft": {"model": null}}),
                json!({"replyDraft": {"model": "default"}}),
            ]
        );
    }

    #[test]
    fn names_are_split_trimmed_and_shown_joined() {
        let (mut form, host) = form();
        assert!(form.set_names(&host, "Al,  Aleks , ,A. M."));
        assert_eq!(*host.patches.borrow(), [json!({"replyDraft": {"myNames": ["Al", "Aleks", "A. M."]}})]);
        assert_eq!(form.names_text(), "Al, Aleks, A. M.");
        // The same list again, however it is typed, sends nothing.
        assert!(!form.set_names(&host, "Al,Aleks, A. M.,"));
        assert_eq!(host.patches.borrow().len(), 1);
        assert!(form.set_names(&host, " "));
        assert_eq!(host.patches.borrow()[1], json!({"replyDraft": {"myNames": []}}));
        assert_eq!(form.names_text(), "");
    }

    #[test]
    fn an_answer_without_a_reply_draft_object_is_an_older_server() {
        let (form, _) = form();
        assert!(form.has_reply_draft());
        let mut older = sample();
        older.as_object_mut().unwrap().remove("replyDraft");
        assert!(!SettingsForm::with_values(older).has_reply_draft());
    }

    #[test]
    fn a_blank_model_is_null_and_a_blank_required_text_is_refused() {
        let (mut form, host) = form();
        assert!(form.set_text(&host, "meetings.summaryModel", "  "));
        assert_eq!(host.patches.borrow()[0], json!({"meetings": {"summaryModel": null}}));
        assert!(form.set_text(&host, "meetings.summaryModel", " opus "));
        assert_eq!(host.patches.borrow()[1], json!({"meetings": {"summaryModel": "opus"}}));
        assert!(!form.set_text(&host, "voice.model", " "));
        assert!(!form.set_text(&host, "voice.baseUrl", "not an address"));
        assert_eq!(host.patches.borrow().len(), 2);
    }

    #[test]
    fn excluded_apps_are_added_once_and_removed_by_name() {
        let (mut form, host) = form();
        assert!(form.exclude_app(&host, " com.apple.Mail "));
        assert_eq!(
            form.list("screenCapture.excludedApps"),
            ["com.apple.Notes", "com.apple.Mail"]
        );
        assert!(!form.exclude_app(&host, "com.apple.Mail"));
        assert!(!form.exclude_app(&host, "   "));
        assert!(form.include_app(&host, "com.apple.Notes"));
        assert_eq!(form.list("screenCapture.excludedApps"), ["com.apple.Mail"]);
        assert_eq!(host.patches.borrow().len(), 2);
    }

    #[test]
    fn a_control_is_greyed_while_its_switch_is_off() {
        let (mut form, host) = form();
        assert!(form.is_enabled("memory.digestMinutes"));
        assert!(!form.is_enabled("tasks.inboxScanMinutes"));
        assert!(!form.is_enabled("tasks.inboxReviewMinutes"));
        assert!(!form.is_enabled("meetings.offerToRecordCalls"));
        assert!(form.is_enabled("voice.holdToTalk"));
        form.toggle(&host, "tasks.inboxScan");
        assert!(form.is_enabled("tasks.inboxScanMinutes"));
        form.toggle(&host, "memory.reflect");
        assert!(!form.is_enabled("memory.digestMinutes"));
        assert!(form.is_enabled("memory.learnFromScreen"));
        form.toggle(&host, "screenCapture.enabled");
        assert!(!form.is_enabled("memory.learnFromScreen"));
    }

    #[test]
    fn the_voice_key_goes_to_its_own_route_and_is_never_kept() {
        let (mut form, host) = form();
        assert!(!form.voice_key_set());
        assert!(form.save_voice_key(&host, " sk-secret "));
        assert_eq!(*host.voice_keys.borrow(), ["sk-secret"]);
        assert!(form.voice_key_set());
        assert!(host.patches.borrow().is_empty());
        assert!(!format!("{form:?}").contains("sk-secret"));
        assert!(form.save_voice_key(&host, ""));
        assert!(!form.voice_key_set());
        assert!(!form.save_voice_key(&host, &"k".repeat(513)));
        assert_eq!(host.voice_keys.borrow().len(), 2);
    }
}
