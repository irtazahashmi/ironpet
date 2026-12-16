//! The automation editor: the form behind "New automation", the JSON editor behind Edit, the request box that asks the agent to build one,
//! Delete, and what "Open automations.json" does. The host checks every definition and answers a 400 with one problem per line. The local
//! checks here only save a round trip for the mistakes a form can make, and the host's text is what the screen shows.

use serde::Deserialize;
use serde_json::{json, Map, Value};

use crate::client::{host_message, Client};

/// `GET /v1/automations/file`.
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct AutomationFile {
    pub path: String,
    #[serde(default)]
    pub exists: bool,
}

/// The longest request the host takes for the agent.
pub const REQUEST_LIMIT: usize = 4000;

/// What the editor asks of the host. Every error is the text to show: for a 400 it is the host's own message.
pub trait EditorHost {
    fn create(&self, body: &Value) -> Result<(), String>;
    fn update(&self, id: &str, patch: &Value) -> Result<(), String>;
    fn delete(&self, id: &str) -> Result<(), String>;
    fn ask(&self, text: &str) -> Result<(), String>;
    fn definition(&self, id: &str) -> Result<String, String>;
    fn file(&self) -> Result<AutomationFile, String>;
    fn list_json(&self) -> Result<Value, String>;
}

impl EditorHost for Client {
    fn create(&self, body: &Value) -> Result<(), String> {
        self.create_automation(body).map_err(|e| host_message(&e))
    }
    fn update(&self, id: &str, patch: &Value) -> Result<(), String> {
        self.update_automation(id, patch).map_err(|e| host_message(&e))
    }
    fn delete(&self, id: &str) -> Result<(), String> {
        self.delete_automation(id).map_err(|e| host_message(&e))
    }
    fn ask(&self, text: &str) -> Result<(), String> {
        self.request_automation(text).map_err(|e| host_message(&e))
    }
    fn definition(&self, id: &str) -> Result<String, String> {
        self.automation_definition(id).map_err(|e| host_message(&e))
    }
    fn file(&self) -> Result<AutomationFile, String> {
        self.automations_file().map_err(|e| host_message(&e))
    }
    fn list_json(&self) -> Result<Value, String> {
        self.automations_raw().map_err(|e| host_message(&e))
    }
}

/// What the automation does when it fires.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    /// A bubble from the pet.
    Reminder,
    /// A shell command on the host.
    Command,
    /// A prompt the agent answers.
    Prompt,
}

impl Kind {
    pub const ALL: [Kind; 3] = [Kind::Reminder, Kind::Command, Kind::Prompt];

    pub fn label(self) -> &'static str {
        match self {
            Kind::Reminder => "Reminder",
            Kind::Command => "Shell command",
            Kind::Prompt => "Agent prompt",
        }
    }

    /// The label of the text field of this kind.
    pub fn field_label(self) -> &'static str {
        match self {
            Kind::Reminder => "Message",
            Kind::Command => "Command",
            Kind::Prompt => "Prompt",
        }
    }

    /// The host asks for Approve before it runs a command or a prompt that a paired device wrote.
    pub fn needs_approval(self) -> bool {
        !matches!(self, Kind::Reminder)
    }
}

/// When the automation fires.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Schedule {
    /// Every so many minutes.
    Every,
    /// At times of day, on some days.
    Daily,
    /// Once, at a date and time.
    Once,
}

impl Schedule {
    pub const ALL: [Schedule; 3] = [Schedule::Every, Schedule::Daily, Schedule::Once];

    pub fn label(self) -> &'static str {
        match self {
            Schedule::Every => "Every few minutes",
            Schedule::Daily => "Daily",
            Schedule::Once => "Once",
        }
    }
}

pub const WEEKDAYS: [(&str, &str); 7] = [
    ("mon", "Mon"),
    ("tue", "Tue"),
    ("wed", "Wed"),
    ("thu", "Thu"),
    ("fri", "Fri"),
    ("sat", "Sat"),
    ("sun", "Sun"),
];

/// The fields of the form, as typed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Draft {
    pub name: String,
    pub kind: Kind,
    /// The message, command or prompt, by `kind`.
    pub text: String,
    pub schedule: Schedule,
    /// `Every`: minutes between runs.
    pub minutes: String,
    /// `Every`: count only the time the person is at the keyboard, as the Mac does by default.
    pub keyboard_time: bool,
    /// `Daily`: times of day as `HH:mm`, separated by commas.
    pub times: String,
    /// `Daily`: the days it runs. None or all seven mean every day.
    pub weekdays: [bool; 7],
    /// `Once`: `2026-12-20 15:30`.
    pub at: String,
    pub enabled: bool,
}

impl Default for Draft {
    fn default() -> Self {
        Self {
            name: String::new(),
            kind: Kind::Reminder,
            text: String::new(),
            schedule: Schedule::Daily,
            minutes: "45".into(),
            keyboard_time: false,
            times: "09:00".into(),
            weekdays: [false; 7],
            at: String::new(),
            enabled: true,
        }
    }
}

impl Draft {
    /// The body of `POST /v1/automations`, or every mistake found in the form. The host names the id.
    pub fn body(&self) -> Result<Value, Vec<String>> {
        let mut errors = Vec::new();
        let name = self.name.trim();
        if name.is_empty() {
            errors.push("Give the automation a name.".to_string());
        }
        let trigger = match self.schedule {
            Schedule::Every => match parse_minutes(&self.minutes) {
                Some(minutes) => Some(json!({
                    "type": "interval",
                    "minutes": minutes,
                    "clock": if self.keyboard_time { "active" } else { "wall" },
                })),
                None => {
                    errors.push("Minutes must be a number from 1 to 525600.".into());
                    None
                }
            },
            Schedule::Daily => match parse_times(&self.times) {
                Ok(times) => {
                    let mut trigger = json!({ "type": "daily", "times": times });
                    let days: Vec<&str> = WEEKDAYS
                        .iter()
                        .zip(self.weekdays)
                        .filter(|(_, on)| *on)
                        .map(|((key, _), _)| *key)
                        .collect();
                    if !days.is_empty() && days.len() < WEEKDAYS.len() {
                        trigger["weekdays"] = json!(days);
                    }
                    Some(trigger)
                }
                Err(e) => {
                    errors.push(e);
                    None
                }
            },
            Schedule::Once => match parse_moment(&self.at) {
                Some(at) => Some(json!({ "type": "once", "at": at })),
                None => {
                    errors.push("Write the date and time as 2026-12-20 15:30.".into());
                    None
                }
            },
        };
        let text = self.text.trim();
        if text.is_empty() && self.kind != Kind::Reminder {
            errors.push(format!("Write the {}.", self.kind.field_label().to_lowercase()));
        }
        let action = match self.kind {
            Kind::Reminder => {
                let mut action = json!({ "type": "bubble", "title": name });
                if !text.is_empty() {
                    action["body"] = json!(text);
                }
                action
            }
            Kind::Command => json!({ "type": "shell", "command": text }),
            Kind::Prompt => json!({ "type": "prompt", "prompt": text }),
        };
        if !errors.is_empty() {
            return Err(errors);
        }
        Ok(json!({
            "name": name,
            "enabled": self.enabled,
            "trigger": trigger,
            "action": action,
        }))
    }
}

/// A number of minutes from 1 to 525600, as a JSON number.
fn parse_minutes(text: &str) -> Option<Value> {
    let minutes: f64 = text.trim().parse().ok()?;
    if !(1.0..=525_600.0).contains(&minutes) {
        return None;
    }
    if minutes.fract() == 0.0 {
        Some(json!(minutes as u64))
    } else {
        Some(json!(minutes))
    }
}

/// `9:00, 17:30` to `["09:00", "17:30"]`.
fn parse_times(text: &str) -> Result<Vec<String>, String> {
    let mut times = Vec::new();
    for part in text.split(|c: char| c == ',' || c == ';' || c.is_whitespace()) {
        if part.is_empty() {
            continue;
        }
        let bad = || format!("\"{part}\" is not a time. Write it as HH:mm, such as 09:00.");
        let (h, m) = part.split_once(':').ok_or_else(bad)?;
        let (h, m): (u32, u32) = (h.parse().map_err(|_| bad())?, m.parse().map_err(|_| bad())?);
        if h > 23 || m > 59 || part.len() > 5 {
            return Err(bad());
        }
        let time = format!("{h:02}:{m:02}");
        if !times.contains(&time) {
            times.push(time);
        }
    }
    if times.is_empty() {
        return Err("Add at least one time of day, such as 09:00.".into());
    }
    Ok(times)
}

/// `2026-12-20 15:30` to `2026-12-20T15:30:00`. A time zone suffix (`Z`, `+01:00`) stays.
fn parse_moment(text: &str) -> Option<String> {
    let text = text.trim();
    let (date, rest) = text.split_once(['T', ' '])?;
    let mut d = date.split('-');
    let (y, m, day): (u32, u32, u32) = (d.next()?.parse().ok()?, d.next()?.parse().ok()?, d.next()?.parse().ok()?);
    if d.next().is_some() || date.len() != 10 || !(1..=12).contains(&m) || !(1..=31).contains(&day) || y < 2000 {
        return None;
    }
    let rest = rest.trim();
    let split = rest.find(['Z', '+', '-']).unwrap_or(rest.len());
    let (clock, zone) = rest.split_at(split);
    let mut t = clock.split(':');
    let (h, min): (u32, u32) = (t.next()?.parse().ok()?, t.next()?.parse().ok()?);
    let sec: u32 = match t.next() {
        Some(s) => s.parse().ok()?,
        None => 0,
    };
    if t.next().is_some() || h > 23 || min > 59 || sec > 59 {
        return None;
    }
    Some(format!("{date}T{h:02}:{min:02}:{sec:02}{zone}"))
}

/// The host's message as lines: its validator writes one problem per line.
pub fn host_errors(message: &str) -> Vec<String> {
    let lines: Vec<String> = message
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .map(str::to_string)
        .collect();
    if lines.is_empty() {
        vec!["The host refused the automation.".into()]
    } else {
        lines
    }
}

/// Creates the automation from the form. The errors are the form's own, or the host's.
pub fn create(host: &dyn EditorHost, draft: &Draft) -> Result<(), Vec<String>> {
    let body = draft.body()?;
    host.create(&body).map_err(|e| host_errors(&e))
}

/// What the New automation sheet starts with: a reminder that pops a bubble every 45 minutes of keyboard time. The fields are the ones
/// `automations.schema.json` describes.
pub const NEW_TEMPLATE: &str = r#"{
  "name": "Stretch break",
  "enabled": true,
  "trigger": {
    "type": "interval",
    "minutes": 45,
    "clock": "active"
  },
  "action": {
    "type": "bubble",
    "title": "Stretch break",
    "body": "Stand up and stretch"
  }
}"#;

/// Creates an automation from the JSON the person wrote in the New automation sheet.
pub fn create_json(host: &dyn EditorHost, text: &str) -> Result<(), Vec<String>> {
    let value: Value = serde_json::from_str(text).map_err(|e| vec![format!("The text is not valid JSON: {e}")])?;
    let Some(object) = value.as_object() else {
        return Err(vec!["The text must be a JSON object.".into()]);
    };
    if object.get("name").and_then(|n| n.as_str()).is_none_or(|n| n.trim().is_empty()) {
        return Err(vec!["Give the automation a \"name\".".into()]);
    }
    host.create(&value).map_err(|e| host_errors(&e))
}

/// Sends the text to the chat for the agent to build the automation, as the Mac's "Ask the pet" does.
pub fn ask(host: &dyn EditorHost, text: &str) -> Result<(), Vec<String>> {
    let text = text.trim();
    if text.is_empty() {
        return Err(vec!["Say what the automation should do.".into()]);
    }
    if text.chars().count() > REQUEST_LIMIT {
        return Err(vec![format!("Keep it under {REQUEST_LIMIT} characters.")]);
    }
    host.ask(text).map_err(|e| host_errors(&e))
}

/// The merge patch that turns `old` into `new`, as `PATCH /v1/automations/:id` reads it: changed keys, and `null` for a removed key. The
/// host merges objects key by key, except `headers` and `match`, which it replaces, and a trigger of another type, which it replaces too.
pub fn merge_patch(old: &Value, new: &Value) -> Value {
    let (Value::Object(o), Value::Object(n)) = (old, new) else {
        return new.clone();
    };
    let mut out = Map::new();
    for (key, value) in n {
        match o.get(key) {
            Some(before) if before == value => {}
            Some(before) if before.is_object() && value.is_object() && key != "headers" && key != "match" => {
                out.insert(key.clone(), merge_patch(before, value));
            }
            _ => {
                out.insert(key.clone(), value.clone());
            }
        }
    }
    for key in o.keys() {
        if !n.contains_key(key) {
            out.insert(key.clone(), Value::Null);
        }
    }
    if let (Some(a), Some(b)) = (o.get("trigger"), n.get("trigger")) {
        if a.get("type") != b.get("type") {
            out.insert("trigger".into(), b.clone());
        }
    }
    Value::Object(out)
}

/// The keys the host owns: an edit neither sets nor clears them.
const HOST_KEYS: [&str; 2] = ["id", "createdBy"];

/// The patch for an edited definition, or the reason it cannot be sent.
pub fn edit_patch(original: &str, edited: &str) -> Result<Value, String> {
    let strip = |text: &str, what: &str| -> Result<Value, String> {
        let mut value: Value = serde_json::from_str(text).map_err(|e| format!("{what} is not valid JSON: {e}"))?;
        let object = value
            .as_object_mut()
            .ok_or_else(|| format!("{what} must be a JSON object."))?;
        for key in HOST_KEYS {
            object.remove(key);
        }
        Ok(value)
    };
    let old = strip(original, "The saved definition")?;
    let new = strip(edited, "The text")?;
    let patch = merge_patch(&old, &new);
    if patch.as_object().is_some_and(|o| o.is_empty()) {
        return Err("Nothing changed.".into());
    }
    Ok(patch)
}

/// Saves an edited definition. The errors are the text's own, or the host's lines.
pub fn save_edit(host: &dyn EditorHost, id: &str, original: &str, edited: &str) -> Result<(), Vec<String>> {
    let patch = edit_patch(original, edited).map_err(|e| vec![e])?;
    host.update(id, &patch).map_err(|e| host_errors(&e))
}

/// The definition as the editor shows it: indented, with the host's own keys out of the way.
pub fn definition_text(definition: &str) -> String {
    match serde_json::from_str::<Value>(definition) {
        Ok(Value::Object(mut object)) => {
            for key in HOST_KEYS {
                object.remove(key);
            }
            serde_json::to_string_pretty(&Value::Object(object)).unwrap_or_else(|_| definition.to_string())
        }
        _ => definition.to_string(),
    }
}

/// Indented JSON for the read-only view.
pub fn pretty_json(value: &Value) -> String {
    serde_json::to_string_pretty(value).unwrap_or_default()
}

/// Whether the host runs on this machine: the paired address is a loopback address or `localhost`, or the host's name is this machine's.
pub fn host_is_local(base_url: &str, host_name: &str, machine: &str) -> bool {
    let machine = normal_name(machine);
    if let Ok(url) = url::Url::parse(base_url) {
        match url.host() {
            Some(url::Host::Ipv4(ip)) if ip.is_loopback() => return true,
            Some(url::Host::Ipv6(ip)) if ip.is_loopback() => return true,
            Some(url::Host::Domain(domain)) => {
                let domain = normal_name(domain);
                if domain == "localhost" || domain.ends_with(".localhost") {
                    return true;
                }
                if !machine.is_empty() && domain == machine {
                    return true;
                }
            }
            _ => {}
        }
    }
    !machine.is_empty() && normal_name(host_name) == machine
}

/// A computer name for comparing: lower case, without a trailing dot or the `.local` of mDNS, and spelled as a network name is, so the
/// Mac's "Ann's MacBook Pro" and its host name "Anns-MacBook-Pro" match.
fn normal_name(name: &str) -> String {
    let name = name.trim().trim_end_matches('.').to_lowercase();
    let name = name.strip_suffix(".local").unwrap_or(&name);
    name.chars()
        .filter(|c| !matches!(c, '\'' | '\u{2019}'))
        .map(|c| if c == ' ' || c == '_' { '-' } else { c })
        .collect()
}

/// A program and its arguments.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OpenCommand {
    pub program: &'static str,
    pub args: Vec<String>,
}

/// The command that opens `path` with the system's default app. `os` is `std::env::consts::OS`. The path is the host's word, so a
/// path that is not absolute, which a program could read as an option, or that does not name `automations.json`, gets no command.
pub fn open_command(os: &str, path: &str) -> Option<OpenCommand> {
    let absolute = path.starts_with('/')
        || path.starts_with("\\\\")
        || path.as_bytes().get(1..3).is_some_and(|b| b == b":\\" || b == b":/");
    let named = path.rsplit(['/', '\\']).next() == Some("automations.json");
    if !absolute || !named || path.contains(['\0', '\n', '\r']) {
        return None;
    }
    Some(match os {
        // Not `cmd /C start`: cmd would read `&` and `%VAR%` in the path as commands.
        "windows" => OpenCommand {
            program: "rundll32",
            args: vec!["url.dll,FileProtocolHandler".into(), path.into()],
        },
        "macos" => OpenCommand {
            program: "open",
            args: vec![path.into()],
        },
        _ => OpenCommand {
            program: "xdg-open",
            args: vec![path.into()],
        },
    })
}

/// What the "Open automations.json" button does.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FileAction {
    /// Run the command: the host's machine is this one.
    Open(OpenCommand),
    /// Show the list as JSON in the app: the file is on another machine.
    ShowJson,
    /// Say why nothing opens.
    Message(String),
}

pub fn file_action(local: bool, file: &AutomationFile, os: &str) -> FileAction {
    if !local {
        return FileAction::ShowJson;
    }
    if !file.exists {
        return FileAction::Message("automations.json does not exist yet. Create an automation first.".into());
    }
    match open_command(os, &file.path) {
        Some(command) => FileAction::Open(command),
        None => FileAction::Message(format!("Cannot open \"{}\".", file.path)),
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;

    use super::*;

    #[derive(Default)]
    struct Fake {
        calls: RefCell<Vec<String>>,
        refuse: Option<String>,
    }

    impl Fake {
        fn answer(&self, call: String) -> Result<(), String> {
            self.calls.borrow_mut().push(call);
            match &self.refuse {
                Some(m) => Err(m.clone()),
                None => Ok(()),
            }
        }
    }

    impl EditorHost for Fake {
        fn create(&self, body: &Value) -> Result<(), String> {
            self.answer(format!("create {body}"))
        }
        fn update(&self, id: &str, patch: &Value) -> Result<(), String> {
            self.answer(format!("update {id} {patch}"))
        }
        fn delete(&self, id: &str) -> Result<(), String> {
            self.answer(format!("delete {id}"))
        }
        fn ask(&self, text: &str) -> Result<(), String> {
            self.answer(format!("ask {text}"))
        }
        fn definition(&self, _: &str) -> Result<String, String> {
            Ok("{}".into())
        }
        fn file(&self) -> Result<AutomationFile, String> {
            Ok(AutomationFile { path: "/x".into(), exists: true })
        }
        fn list_json(&self) -> Result<Value, String> {
            Ok(json!({}))
        }
    }

    fn draft() -> Draft {
        Draft {
            name: "Stretch".into(),
            text: "Stand up".into(),
            ..Draft::default()
        }
    }

    #[test]
    fn a_daily_reminder_is_a_bubble_with_the_name_as_title() {
        let body = draft().body().unwrap();
        assert_eq!(
            body,
            json!({
                "name": "Stretch",
                "enabled": true,
                "trigger": {"type": "daily", "times": ["09:00"]},
                "action": {"type": "bubble", "title": "Stretch", "body": "Stand up"},
            })
        );
    }

    #[test]
    fn times_are_normalised_and_every_day_is_left_out() {
        let mut d = draft();
        d.times = "9:05, 17:30 9:05".into();
        d.weekdays = [true; 7];
        let t = d.body().unwrap()["trigger"].clone();
        assert_eq!(t["times"], json!(["09:05", "17:30"]));
        assert!(t.get("weekdays").is_none());
        d.weekdays = [true, true, true, true, true, false, false];
        assert_eq!(d.body().unwrap()["trigger"]["weekdays"], json!(["mon", "tue", "wed", "thu", "fri"]));
    }

    #[test]
    fn an_interval_takes_whole_minutes_and_a_clock() {
        let mut d = draft();
        d.schedule = Schedule::Every;
        d.minutes = "45".into();
        assert_eq!(d.body().unwrap()["trigger"], json!({"type": "interval", "minutes": 45, "clock": "wall"}));
        d.keyboard_time = true;
        assert_eq!(d.body().unwrap()["trigger"]["clock"], "active");
        for bad in ["0", "abc", "525601", ""] {
            d.minutes = bad.into();
            assert!(d.body().is_err(), "{bad}");
        }
    }

    #[test]
    fn a_once_time_gets_seconds_and_keeps_its_zone() {
        let mut d = draft();
        d.schedule = Schedule::Once;
        d.at = "2026-12-20 15:30".into();
        assert_eq!(d.body().unwrap()["trigger"]["at"], "2026-12-20T15:30:00");
        d.at = "2026-12-20T15:30:10+01:00".into();
        assert_eq!(d.body().unwrap()["trigger"]["at"], "2026-12-20T15:30:10+01:00");
        for bad in ["", "tomorrow", "2026-13-01 10:00", "2026-12-20 25:00", "2026-12-20"] {
            d.at = bad.into();
            assert!(d.body().is_err(), "{bad}");
        }
    }

    #[test]
    fn commands_and_prompts_need_their_text_and_a_reminder_does_not() {
        let mut d = draft();
        d.text = "  ".into();
        assert!(d.body().is_ok(), "a reminder may have only a title");
        assert!(d.body().unwrap()["action"].get("body").is_none());
        d.kind = Kind::Command;
        assert_eq!(d.body().unwrap_err(), ["Write the command."]);
        d.text = "git fetch".into();
        assert_eq!(d.body().unwrap()["action"], json!({"type": "shell", "command": "git fetch"}));
        d.kind = Kind::Prompt;
        d.text = "Summarise my PRs".into();
        assert_eq!(d.body().unwrap()["action"], json!({"type": "prompt", "prompt": "Summarise my PRs"}));
        assert!(Kind::Command.needs_approval() && Kind::Prompt.needs_approval() && !Kind::Reminder.needs_approval());
    }

    #[test]
    fn every_mistake_is_listed_at_once() {
        let mut d = Draft::default();
        d.times = "noon".into();
        let errors = d.body().unwrap_err();
        assert_eq!(errors.len(), 2);
        assert_eq!(errors[0], "Give the automation a name.");
        assert!(errors[1].contains("\"noon\""));
    }

    #[test]
    fn a_400_shows_the_hosts_lines_and_a_good_form_reaches_the_host() {
        let refusing = Fake {
            refuse: Some("trigger.minutes must be a number from 1 to 525600\n\naction.prompt is empty\n".into()),
            ..Fake::default()
        };
        assert_eq!(
            create(&refusing, &draft()).unwrap_err(),
            ["trigger.minutes must be a number from 1 to 525600", "action.prompt is empty"]
        );
        let ok = Fake::default();
        create(&ok, &draft()).unwrap();
        assert!(ok.calls.borrow()[0].starts_with("create {"));
        let none = Fake::default();
        assert!(create(&none, &Draft::default()).is_err());
        assert!(none.calls.borrow().is_empty(), "a form with mistakes is not sent");
    }

    #[test]
    fn asking_the_pet_needs_text_within_the_limit() {
        let host = Fake::default();
        assert!(ask(&host, "  ").is_err());
        assert!(ask(&host, &"x".repeat(REQUEST_LIMIT + 1)).is_err());
        ask(&host, "  remind me to stretch  ").unwrap();
        assert_eq!(*host.calls.borrow(), ["ask remind me to stretch"]);
    }

    #[test]
    fn an_edit_sends_changed_keys_and_null_for_removed_ones() {
        let old = r#"{"id":"a","createdBy":"user","name":"Old","enabled":true,
            "trigger":{"type":"daily","times":["09:00"],"weekdays":["mon"]},"action":{"type":"bubble","title":"Hi","body":"x"}}"#;
        let new = r#"{"name":"New","enabled":true,
            "trigger":{"type":"daily","times":["10:00"]},"action":{"type":"bubble","title":"Hi"}}"#;
        let patch = edit_patch(old, new).unwrap();
        assert_eq!(
            patch,
            json!({"name": "New", "trigger": {"times": ["10:00"], "weekdays": null}, "action": {"body": null}})
        );
    }

    #[test]
    fn a_trigger_of_another_type_is_sent_whole() {
        let old = r#"{"name":"A","trigger":{"type":"daily","times":["09:00"],"weekdays":["mon"]},"action":{"type":"bubble","title":"A"}}"#;
        let new = r#"{"name":"A","trigger":{"type":"interval","minutes":30},"action":{"type":"bubble","title":"A"}}"#;
        assert_eq!(
            edit_patch(old, new).unwrap(),
            json!({"trigger": {"type": "interval", "minutes": 30}})
        );
    }

    #[test]
    fn headers_are_replaced_not_merged() {
        let old = r#"{"trigger":{"type":"poll","source":{"type":"http","headers":{"A":"${A}","B":"${B}"}}}}"#;
        let new = r#"{"trigger":{"type":"poll","source":{"type":"http","headers":{"A":"${A}"}}}}"#;
        assert_eq!(
            edit_patch(old, new).unwrap(),
            json!({"trigger": {"source": {"headers": {"A": "${A}"}}}})
        );
    }

    #[test]
    fn an_edit_that_changes_nothing_or_is_not_json_is_not_sent() {
        let old = r#"{"id":"a","name":"A"}"#;
        let host = Fake::default();
        assert_eq!(save_edit(&host, "a", old, r#"{"name":"A"}"#).unwrap_err(), ["Nothing changed."]);
        assert!(save_edit(&host, "a", old, "{oops").unwrap_err()[0].starts_with("The text is not valid JSON"));
        assert_eq!(save_edit(&host, "a", old, "[1]").unwrap_err(), ["The text must be a JSON object."]);
        assert!(host.calls.borrow().is_empty());
        save_edit(&host, "a", old, r#"{"name":"B"}"#).unwrap();
        assert_eq!(*host.calls.borrow(), [r#"update a {"name":"B"}"#]);
    }

    #[test]
    fn the_new_sheet_sends_its_template_and_refuses_text_that_is_not_an_automation() {
        let host = Fake::default();
        assert_eq!(create_json(&host, NEW_TEMPLATE), Ok(()));
        assert!(host.calls.borrow()[0].starts_with("create {"));
        assert!(create_json(&host, "{").unwrap_err()[0].starts_with("The text is not valid JSON"));
        assert_eq!(create_json(&host, "[]").unwrap_err(), vec!["The text must be a JSON object.".to_string()]);
        assert_eq!(create_json(&host, r#"{"name":" "}"#).unwrap_err().len(), 1);
        assert_eq!(host.calls.borrow().len(), 1);
    }

    #[test]
    fn the_editor_shows_the_definition_without_the_hosts_keys() {
        let text = definition_text(r#"{"id":"a","createdBy":"user","name":"A"}"#);
        assert!(text.contains("\"name\": \"A\"") && !text.contains("createdBy") && text.contains('\n'));
        assert_eq!(definition_text("not json"), "not json");
    }

    #[test]
    fn the_host_is_local_for_loopback_localhost_or_this_machines_name() {
        assert!(host_is_local("http://127.0.0.1:7777", "", "PC"));
        assert!(host_is_local("http://127.0.0.2:7777", "", "PC"));
        assert!(host_is_local("http://[::1]:7777", "", "PC"));
        assert!(host_is_local("http://localhost:7777", "", ""));
        assert!(host_is_local("https://Studio.local:7777", "", "studio"));
        assert!(host_is_local("http://192.168.1.5:7777", "MacBook Pro", "macbook pro"));
        assert!(host_is_local("http://192.168.1.5:7777", "Ann's MacBook Pro", "Anns-MacBook-Pro.local"));
        assert!(!host_is_local("http://192.168.1.5:7777", "Mac mini", "MacBook Pro"));
        assert!(!host_is_local("http://192.168.1.5:7777", "", ""), "an unknown machine name matches nothing");
        assert!(!host_is_local("http://mac.example.com:7777", "", "PC"));
        assert!(!host_is_local("not a url", "", ""));
    }

    #[test]
    fn each_os_has_its_own_open_command() {
        let win = open_command("windows", r"C:\Users\me\.ironpet\automations.json").unwrap();
        assert_eq!(win.program, "rundll32");
        assert_eq!(win.args, ["url.dll,FileProtocolHandler", r"C:\Users\me\.ironpet\automations.json"]);
        let mac = open_command("macos", "/Users/me/.ironpet/automations.json").unwrap();
        assert_eq!((mac.program, mac.args.len()), ("open", 1));
        let linux = open_command("linux", "/home/me/.ironpet/automations.json").unwrap();
        assert_eq!(linux.program, "xdg-open");
        assert_eq!(open_command("windows", r"\\pc\share\automations.json").unwrap().program, "rundll32");
    }

    #[test]
    fn a_path_that_could_be_an_option_gets_no_command() {
        for bad in ["", "-a", "automations.json", "--help", "/x\n/y", "/Applications/Calculator.app", r"C:\Windows\notepad.exe"] {
            assert_eq!(open_command("macos", bad), None, "{bad:?}");
        }
    }

    #[test]
    fn the_button_opens_the_file_here_and_shows_json_for_another_machine() {
        let file = AutomationFile { path: "/Users/me/.ironpet/automations.json".into(), exists: true };
        assert!(matches!(file_action(true, &file, "macos"), FileAction::Open(_)));
        assert_eq!(file_action(false, &file, "macos"), FileAction::ShowJson);
        let none = AutomationFile { path: file.path.clone(), exists: false };
        assert!(matches!(file_action(true, &none, "macos"), FileAction::Message(_)));
        assert_eq!(file_action(false, &none, "macos"), FileAction::ShowJson);
        let odd = AutomationFile { path: "relative.json".into(), exists: true };
        assert!(matches!(file_action(true, &odd, "linux"), FileAction::Message(_)));
    }

    #[test]
    fn the_file_answer_decodes() {
        let file: AutomationFile = serde_json::from_str(r#"{"path":"/a/automations.json","exists":false}"#).unwrap();
        assert_eq!(file, AutomationFile { path: "/a/automations.json".into(), exists: false });
        assert!(pretty_json(&json!({"a": 1})).contains("\n  \"a\": 1"));
    }
}
