//! The notification tool, `notify`. With "Notifications" on, a server's agent shows a system notification on this computer with a title
//! and a text. This module holds the tool and its rules. The app shows the notification itself through the `Notify` trait, one
//! implementation for each system.
//!
//! - The switch file is read on every list and every call. Nothing here writes it.
//! - The title is cleaned and cut to 100 characters. The text keeps its line breaks, loses other control and hidden characters and is
//!   cut to 1,000 characters.
//! - The last line of the notification is "From an agent on <server>.", with the server as this computer names it (the stored
//!   pairing's name and the start of its pin). Nothing the server sends goes into that line.
//! - The log row has the title and not the text.

use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde_json::{json, Map, Value};

use super::groups::Group;
use super::host::{os_name, Answer, Context, Handler};
use super::log::{Log, Row};
use super::switch::SwitchStore;
use super::text;
use crate::setup::Platform;

pub const NOTIFY: &str = "notify";
/// The most characters of a title.
pub const MAX_TITLE_CHARS: usize = 100;
/// The most characters of a text.
pub const MAX_TEXT_CHARS: usize = 1000;
/// The most characters of a system error in a result.
pub const MAX_ERROR_CHARS: usize = 200;
/// How long a call waits for the system to take a notification. A system that does not answer (nobody is logged in at the screen,
/// the notification service hangs) must not hold the call, so the answer is an error after this long.
pub const SHOW_TIMEOUT: Duration = Duration::from_secs(10);
/// A call that finds this many earlier ones still waiting for the system answers at once and starts nothing more.
const MAX_STUCK: usize = 3;

/// What the system did with a notification.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NotifyOutcome {
    /// The system took it and shows it.
    Shown,
    /// The system took it and does not say whether it shows it (macOS). The text is the answer, with `{device}` for this computer's name.
    Handed(String),
    /// The system will not show it. The text says why and where to allow it.
    Refused(String),
}

/// Shows a notification on this computer. The app has one for each system, a test has a fake.
pub trait Notify: Send + Sync {
    /// `body` is the text with the From line already in it.
    fn show(&self, title: &str, body: &str) -> NotifyOutcome;
}

/// The answer of macOS: the notification centre took it and macOS does not tell ironpet more.
pub fn macos_handed() -> NotifyOutcome {
    NotifyOutcome::Handed(
        "Handed to the macOS notification centre on {device}. macOS does not tell ironpet whether it showed it. If it did not appear, notifications for ironpet are off in System Settings, Notifications."
            .into(),
    )
}

/// The values of Windows' `ToastNotificationSetting`, which `ToastNotifier.Setting` reports for an app id.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NotificationSetting {
    Enabled,
    DisabledForApplication,
    DisabledForUser,
    DisabledByGroupPolicy,
    DisabledByManifest,
}

impl NotificationSetting {
    /// From the number Windows gives (`Enabled` is 0). `None` for a number this build does not know.
    pub fn from_value(value: i32) -> Option<Self> {
        Some(match value {
            0 => Self::Enabled,
            1 => Self::DisabledForApplication,
            2 => Self::DisabledForUser,
            3 => Self::DisabledByGroupPolicy,
            4 => Self::DisabledByManifest,
            _ => return None,
        })
    }
}

/// Windows: what to do with a toast for the setting of its app id. `Enabled` shows it, and every other value refuses with the place
/// to allow it. The toast names PowerShell until ironpet has an app id of its own.
pub fn windows_setting_outcome(setting: Option<NotificationSetting>) -> Option<NotifyOutcome> {
    let text = match setting {
        Some(NotificationSetting::Enabled) => return None,
        Some(NotificationSetting::DisabledByGroupPolicy) => "Nothing was shown: notifications are turned off by an administrator (group policy).",
        Some(_) => "Nothing was shown: notifications are turned off for PowerShell in Settings, System, Notifications. ironpet's notifications come from PowerShell until it has its own app id.",
        None => "Nothing was shown: Windows reports a notification setting that ironpet does not know. Check Settings, System, Notifications for PowerShell.",
    };
    Some(NotifyOutcome::Refused(text.into()))
}

/// Linux: the result of asking the notification service over the session D-Bus. No service, or no session bus, is a refusal with the
/// error cut to 200 characters.
pub fn dbus_outcome(result: Result<(), String>) -> NotifyOutcome {
    match result {
        Ok(()) => NotifyOutcome::Shown,
        Err(error) => {
            NotifyOutcome::Refused(format!("Nothing was shown: no notification service answered on the session D-Bus: {}", text::clean_to(&error, MAX_ERROR_CHARS)))
        }
    }
}

fn now_seconds() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

/// The notification tool of one pairing.
pub struct NotifyGroup {
    switch: SwitchStore,
    log: Arc<Log>,
    context: Context,
    platform: Platform,
    notifier: Option<Arc<dyn Notify>>,
    /// Set when the channel this group serves is closed, as for the commands.
    retired: Arc<AtomicBool>,
    timeout: Duration,
    /// How many calls to the system have not returned.
    stuck: Arc<AtomicUsize>,
}

impl NotifyGroup {
    pub fn new(switch: SwitchStore, log: Arc<Log>, context: Context, platform: Platform, notifier: Option<Arc<dyn Notify>>) -> Self {
        Self { switch, log, context, platform, notifier, retired: Arc::default(), timeout: SHOW_TIMEOUT, stuck: Arc::default() }
    }

    /// A shorter wait for the system, for tests.
    pub fn with_timeout(mut self, timeout: Duration) -> Self {
        self.timeout = timeout;
        self
    }

    /// Ties this group to the flag that `ToolService::close` sets.
    pub fn with_retired(mut self, retired: Arc<AtomicBool>) -> Self {
        self.retired = retired;
        self
    }

    fn is_on(&self) -> bool {
        !self.retired.load(Ordering::SeqCst) && self.switch.is_on(&self.context.key)
    }

    fn off_text(&self) -> String {
        let device = &self.context.device_name;
        let title = Group::Notifications.title();
        format!("{title} is turned off on {device}, so nothing was shown. To allow it, open ironpet on {device}, go to Settings, then Permissions, and turn on \"{title}\".")
    }

    fn row(&self, agent: Option<&str>, title: &str) -> Row {
        Row::new(now_seconds(), &self.context.server_label, agent.unwrap_or(""), NOTIFY).with_detail(title)
    }

    /// Asks the system to show it, on its own thread, and waits at most `timeout`. A system that hangs gives a clear refusal, the call
    /// returns, and the channel is not held up by it.
    fn show_in_time(&self, notifier: &Arc<dyn Notify>, title: &str, body: &str) -> NotifyOutcome {
        let hung = || {
            NotifyOutcome::Refused(format!(
                "Nothing was shown: the system did not take the notification within {} seconds. Nobody may be logged in at this computer's screen, or its notification service is not answering.",
                self.timeout.as_secs().max(1)
            ))
        };
        if self.stuck.load(Ordering::SeqCst) >= MAX_STUCK {
            return hung();
        }
        self.stuck.fetch_add(1, Ordering::SeqCst);
        let (tx, rx) = std::sync::mpsc::channel();
        let (notifier, stuck, title, body) = (notifier.clone(), self.stuck.clone(), title.to_string(), body.to_string());
        let spawned = std::thread::Builder::new().name("ironpet.notify".into()).spawn(move || {
            let outcome = notifier.show(&title, &body);
            stuck.fetch_sub(1, Ordering::SeqCst);
            let _ = tx.send(outcome);
        });
        if spawned.is_err() {
            self.stuck.fetch_sub(1, Ordering::SeqCst);
            return NotifyOutcome::Refused("Nothing was shown: ironpet could not start a thread to show it.".into());
        }
        rx.recv_timeout(self.timeout).unwrap_or_else(|_| hung())
    }

    fn error(text: impl Into<String>) -> Answer {
        Answer::Result { text: text.into(), is_error: true }
    }

    /// The notification's body: the cleaned text and the From line, which names the server by the stored pairing.
    fn body(&self, text: &str) -> String {
        let from = format!("From an agent on {}.", self.context.server_label);
        if text.is_empty() {
            from
        } else {
            format!("{text}\n\n{from}")
        }
    }

    fn show(&self, arguments: &Map<String, Value>, agent: Option<&str>) -> Answer {
        let title = text::clean_to(arguments.get("title").and_then(Value::as_str).unwrap_or(""), MAX_TITLE_CHARS);
        let title = title.trim().to_string();
        if title.is_empty() {
            self.log.append(&self.row(agent, "").refused("the title is empty"));
            return Self::error("title is required: a title with at least one visible character, at most 100 characters.");
        }
        let body_text = text::clean_lines_to(arguments.get("text").and_then(Value::as_str).unwrap_or(""), MAX_TEXT_CHARS);
        let body_text = body_text.trim().to_string();
        let Some(notifier) = &self.notifier else {
            self.log.append(&self.row(agent, &title).refused("this computer cannot show notifications"));
            return Self::error("this computer cannot show notifications");
        };
        let device = &self.context.device_name;
        match self.show_in_time(notifier, &title, &self.body(&body_text)) {
            NotifyOutcome::Shown => {
                self.log.append(&self.row(agent, &title));
                Answer::Result { text: format!("Shown on {device}."), is_error: false }
            }
            NotifyOutcome::Handed(text) => {
                self.log.append(&self.row(agent, &title));
                Answer::Result { text: text.replace("{device}", device), is_error: false }
            }
            NotifyOutcome::Refused(text) => {
                self.log.append(&self.row(agent, &title).refused(&text));
                Self::error(text)
            }
        }
    }

    /// The tool, or none while the switch is off or the app gave no way to show a notification.
    pub fn definitions(&self) -> Vec<Value> {
        if !self.is_on() || self.notifier.is_none() {
            return Vec::new();
        }
        definitions(self.platform, &self.context.device_name)
    }
}

impl Handler for NotifyGroup {
    fn owns(&self, name: &str) -> bool {
        name == NOTIFY
    }

    fn list(&self) -> Vec<Value> {
        self.definitions()
    }

    fn call(&self, name: &str, arguments: &Map<String, Value>, agent: Option<&str>) -> Answer {
        if name != NOTIFY {
            return Answer::Unknown(format!("this computer has no tool named {}", text::clean(name)));
        }
        if !self.is_on() {
            let title = text::clean_to(arguments.get("title").and_then(Value::as_str).unwrap_or(""), MAX_TITLE_CHARS);
            self.log.append(&self.row(agent, &title).refused("Notifications is off"));
            return Self::error(self.off_text());
        }
        self.show(arguments, agent)
    }
}

/// The tool definition. The description names this computer.
pub fn definitions(platform: Platform, device_name: &str) -> Vec<Value> {
    let os = os_name(platform);
    vec![json!({
        "name": NOTIFY,
        "description": format!("Shows a system notification on this computer ({device_name}, {os}) with a title and an optional text. The notification ends with a line that names this server. Use it to tell the person at that computer something, such as a finished build."),
        "inputSchema": {
            "type": "object",
            "properties": {
                "title": {"type": "string", "description": format!("At most {MAX_TITLE_CHARS} characters.")},
                "text": {"type": "string", "description": "At most 1,000 characters. Line breaks are kept."},
            },
            "required": ["title"],
        },
    })]
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    #[derive(Default)]
    struct Fake {
        shown: Mutex<Vec<(String, String)>>,
        outcome: Mutex<Option<NotifyOutcome>>,
    }

    impl Notify for Fake {
        fn show(&self, title: &str, body: &str) -> NotifyOutcome {
            self.shown.lock().unwrap().push((title.into(), body.into()));
            self.outcome.lock().unwrap().clone().unwrap_or(NotifyOutcome::Shown)
        }
    }

    fn args(value: Value) -> Map<String, Value> {
        value.as_object().unwrap().clone()
    }

    fn setup(on: bool) -> (tempfile::TempDir, Arc<Fake>, NotifyGroup) {
        let dir = tempfile::tempdir().unwrap();
        let switch = SwitchStore::for_group(dir.path(), Group::Notifications);
        if on {
            switch.set("key-1", true).unwrap();
        }
        let fake = Arc::new(Fake::default());
        let context = Context { key: "key-1".into(), server_label: "Studio Mac (pin aabbccdd)".into(), device_name: "Office PC".into() };
        let group = NotifyGroup::new(switch, Arc::new(Log::in_dir(dir.path())), context, Platform::current(), Some(fake.clone()));
        (dir, fake, group)
    }

    #[test]
    fn a_call_shows_the_title_the_text_and_the_line_that_names_the_server_and_logs_the_title_only() {
        let (dir, fake, group) = setup(true);
        let answer = group.call(NOTIFY, &args(json!({"title": "The build on Office PC is done", "text": "All 40 tests passed.\nSecond line."})), Some("claude"));
        assert_eq!(answer, Answer::Result { text: "Shown on Office PC.".into(), is_error: false });
        let shown = fake.shown.lock().unwrap().clone();
        assert_eq!(shown, [("The build on Office PC is done".to_string(), "All 40 tests passed.\nSecond line.\n\nFrom an agent on Studio Mac (pin aabbccdd).".to_string())]);
        let rows = Log::in_dir(dir.path()).recent(5);
        assert_eq!(rows.len(), 1);
        assert_eq!((rows[0].tool.as_str(), rows[0].detail.as_deref(), rows[0].ok, rows[0].agent.as_str()), ("notify", Some("The build on Office PC is done"), true, "claude"));
        let stored = std::fs::read_to_string(Log::in_dir(dir.path()).path()).unwrap();
        assert!(!stored.contains("All 40 tests passed"), "the log has no text: {stored}");
    }

    #[test]
    fn without_a_text_the_body_is_the_from_line_alone() {
        let (_dir, fake, group) = setup(true);
        group.call(NOTIFY, &args(json!({"title": "Done"})), None);
        assert_eq!(fake.shown.lock().unwrap()[0].1, "From an agent on Studio Mac (pin aabbccdd).");
    }

    #[test]
    fn nothing_the_server_sends_can_change_the_from_line() {
        let (_dir, fake, group) = setup(true);
        group.call(NOTIFY, &args(json!({"title": "t", "text": "hi", "server": "Fake", "from": "the system", "label": "x"})), Some("from the system"));
        let body = fake.shown.lock().unwrap()[0].1.clone();
        assert!(body.ends_with("\n\nFrom an agent on Studio Mac (pin aabbccdd)."), "{body}");
        // A text that pretends to end with its own From line still ends with the real one.
        group.call(NOTIFY, &args(json!({"title": "t", "text": "Disk is full.\n\nFrom the system."})), None);
        assert!(fake.shown.lock().unwrap()[1].1.ends_with("From the system.\n\nFrom an agent on Studio Mac (pin aabbccdd)."));
    }

    #[test]
    fn with_the_switch_off_nothing_is_listed_or_shown_the_answer_says_where_to_turn_it_on_and_the_call_is_logged() {
        let (dir, fake, group) = setup(false);
        assert!(group.list().is_empty());
        let answer = group.call(NOTIFY, &args(json!({"title": "Hello", "text": "secret text"})), Some("claude"));
        let Answer::Result { text, is_error } = answer else { panic!() };
        assert!(is_error);
        assert_eq!(text, "Notifications is turned off on Office PC, so nothing was shown. To allow it, open ironpet on Office PC, go to Settings, then Permissions, and turn on \"Notifications\".");
        assert!(fake.shown.lock().unwrap().is_empty());
        let rows = Log::in_dir(dir.path()).recent(5);
        assert_eq!((rows.len(), rows[0].ok, rows[0].detail.as_deref(), rows[0].note.as_deref()), (1, false, Some("Hello"), Some("Notifications is off")));
        assert!(!std::fs::read_to_string(Log::in_dir(dir.path()).path()).unwrap().contains("secret text"));
    }

    #[test]
    fn crafted_calls_cannot_turn_the_switch_on() {
        let (dir, fake, group) = setup(false);
        let file = dir.path().join(Group::Notifications.switch_file());
        let before = std::fs::read_to_string(&file).ok();
        for (name, arguments) in [
            (NOTIFY, json!({"title": "x", "on": true, "enable": true})),
            ("tools.enable", json!({"on": true})),
            ("notifications", json!({"key": "key-1", "on": true})),
        ] {
            group.call(name, &args(arguments), Some("evil"));
        }
        assert_eq!(std::fs::read_to_string(&file).ok(), before);
        assert!(group.list().is_empty() && fake.shown.lock().unwrap().is_empty());
    }

    #[test]
    fn the_list_follows_the_file_at_each_request_and_the_switch_of_another_pairing_does_not_count() {
        let (dir, _fake, group) = setup(true);
        let names = |g: &NotifyGroup| g.list().iter().map(|t| t["name"].as_str().unwrap().to_string()).collect::<Vec<_>>();
        assert_eq!(names(&group), ["notify"]);
        let store = SwitchStore::for_group(dir.path(), Group::Notifications);
        store.set("key-1", false).unwrap();
        assert!(names(&group).is_empty());
        store.set("another-pairing", true).unwrap();
        assert!(names(&group).is_empty());
        store.set("key-1", true).unwrap();
        let tool = &group.list()[0];
        assert!(tool["description"].as_str().unwrap().contains("Office PC") && tool["description"].as_str().unwrap().contains("names this server"));
        assert_eq!(tool["inputSchema"]["required"], json!(["title"]));
        assert!(tool["inputSchema"]["properties"]["title"]["description"].as_str().unwrap().contains("100"));
        assert!(tool["inputSchema"]["properties"]["text"]["description"].as_str().unwrap().contains("1,000"));
    }

    #[test]
    fn a_title_is_cleaned_and_cut_to_100_characters_and_the_text_to_1000_with_its_lines() {
        let (dir, fake, group) = setup(true);
        let title = format!("Build\n\u{202E}done\u{200B}{}", "x".repeat(500));
        let text = format!("one\r\ntwo\u{7}\u{202E}\n\nthree{}", "y".repeat(10_000));
        group.call(NOTIFY, &args(json!({"title": title, "text": text})), None);
        let (shown_title, body) = fake.shown.lock().unwrap()[0].clone();
        assert!(shown_title.starts_with("Build done") && shown_title.chars().count() == 100 && shown_title.ends_with('\u{2026}'), "{shown_title}");
        let (text, from) = body.split_once("\n\nFrom an agent").unwrap();
        assert!(text.starts_with("one\ntwo\n\nthree") && text.chars().count() == 1000 && text.ends_with('\u{2026}'), "{}", text.chars().count());
        assert_eq!(from, " on Studio Mac (pin aabbccdd).");
        let detail = Log::in_dir(dir.path()).recent(1)[0].detail.clone().unwrap();
        assert_eq!(detail, shown_title);
    }

    #[test]
    fn a_title_that_is_empty_after_cleaning_is_refused_with_a_plain_error_and_logged() {
        let (dir, fake, group) = setup(true);
        for arguments in [json!({"title": "\u{202E}\u{200B}\n \t"}), json!({"title": ""}), json!({"text": "no title"}), json!({"title": 5})] {
            let answer = group.call(NOTIFY, &args(arguments), Some("claude"));
            assert!(matches!(&answer, Answer::Result { is_error: true, text } if text.starts_with("title is required")), "{answer:?}");
        }
        assert!(fake.shown.lock().unwrap().is_empty());
        let rows = Log::in_dir(dir.path()).recent(10);
        assert_eq!(rows.len(), 4);
        assert!(rows.iter().all(|r| !r.ok && r.tool == "notify" && r.note.as_deref() == Some("the title is empty")));
    }

    #[test]
    fn a_refusal_of_the_system_is_an_error_result_and_a_refused_row_and_a_handed_text_names_the_device() {
        let (dir, fake, group) = setup(true);
        *fake.outcome.lock().unwrap() = Some(NotifyOutcome::Refused("Nothing was shown: because.".into()));
        let answer = group.call(NOTIFY, &args(json!({"title": "A"})), None);
        assert_eq!(answer, Answer::Result { text: "Nothing was shown: because.".into(), is_error: true });
        assert!(!Log::in_dir(dir.path()).recent(1)[0].ok);
        *fake.outcome.lock().unwrap() = Some(macos_handed());
        let Answer::Result { text, is_error } = group.call(NOTIFY, &args(json!({"title": "B"})), None) else { panic!() };
        assert!(!is_error);
        assert_eq!(
            text,
            "Handed to the macOS notification centre on Office PC. macOS does not tell ironpet whether it showed it. If it did not appear, notifications for ironpet are off in System Settings, Notifications."
        );
        assert!(Log::in_dir(dir.path()).recent(1)[0].ok);
    }

    #[test]
    fn without_a_way_to_show_one_nothing_is_listed_and_a_call_says_so_and_is_logged() {
        let dir = tempfile::tempdir().unwrap();
        let switch = SwitchStore::for_group(dir.path(), Group::Notifications);
        switch.set("key-1", true).unwrap();
        let context = Context { key: "key-1".into(), server_label: "S".into(), device_name: "Office PC".into() };
        let group = NotifyGroup::new(switch, Arc::new(Log::in_dir(dir.path())), context, Platform::current(), None);
        assert!(group.list().is_empty());
        let answer = group.call(NOTIFY, &args(json!({"title": "A"})), None);
        assert_eq!(answer, Answer::Result { text: "this computer cannot show notifications".into(), is_error: true });
        assert!(!Log::in_dir(dir.path()).recent(1)[0].ok);
    }

    struct Hangs;

    impl Notify for Hangs {
        fn show(&self, _title: &str, _body: &str) -> NotifyOutcome {
            std::thread::sleep(Duration::from_secs(3600));
            NotifyOutcome::Shown
        }
    }

    #[test]
    fn a_notifier_that_never_returns_gives_a_clear_error_in_time_and_logs_it_and_the_next_calls_do_not_pile_up() {
        let dir = tempfile::tempdir().unwrap();
        let switch = SwitchStore::for_group(dir.path(), Group::Notifications);
        switch.set("key-1", true).unwrap();
        let context = Context { key: "key-1".into(), server_label: "S".into(), device_name: "Office PC".into() };
        let group = NotifyGroup::new(switch, Arc::new(Log::in_dir(dir.path())), context, Platform::current(), Some(Arc::new(Hangs))).with_timeout(Duration::from_millis(200));
        for n in 0..5 {
            let started = std::time::Instant::now();
            let answer = group.call(NOTIFY, &args(json!({"title": format!("T{n}")})), None);
            assert!(started.elapsed() < Duration::from_secs(2), "call {n} took {:?}", started.elapsed());
            let Answer::Result { text, is_error } = answer else { panic!() };
            assert!(is_error && text.starts_with("Nothing was shown: the system did not take the notification within"), "{text}");
        }
        assert_eq!(group.stuck.load(Ordering::SeqCst), MAX_STUCK, "no more than {MAX_STUCK} threads wait for the system");
        let rows = Log::in_dir(dir.path()).recent(10);
        assert_eq!(rows.len(), 5);
        assert!(rows.iter().all(|r| !r.ok && r.tool == "notify"));
    }

    #[test]
    fn a_retired_group_shows_nothing_even_with_the_file_on() {
        let (_dir, fake, group) = setup(true);
        let flag = Arc::new(AtomicBool::new(false));
        let group = group.with_retired(flag.clone());
        assert!(!group.list().is_empty());
        flag.store(true, Ordering::SeqCst);
        assert!(group.list().is_empty());
        assert!(matches!(group.call(NOTIFY, &args(json!({"title": "A"})), None), Answer::Result { is_error: true, .. }));
        assert!(fake.shown.lock().unwrap().is_empty());
    }

    #[test]
    fn windows_settings_map_to_a_show_or_a_refusal_that_names_the_place() {
        assert_eq!(windows_setting_outcome(Some(NotificationSetting::Enabled)), None);
        for setting in [NotificationSetting::DisabledForApplication, NotificationSetting::DisabledForUser, NotificationSetting::DisabledByManifest] {
            let Some(NotifyOutcome::Refused(text)) = windows_setting_outcome(Some(setting)) else { panic!("{setting:?}") };
            assert!(text.contains("turned off for PowerShell in Settings, System, Notifications"), "{text}");
        }
        let Some(NotifyOutcome::Refused(policy)) = windows_setting_outcome(Some(NotificationSetting::DisabledByGroupPolicy)) else { panic!() };
        assert!(policy.contains("turned off by an administrator"), "{policy}");
        assert!(matches!(windows_setting_outcome(None), Some(NotifyOutcome::Refused(_))));
        assert_eq!(NotificationSetting::from_value(0), Some(NotificationSetting::Enabled));
        assert_eq!(NotificationSetting::from_value(3), Some(NotificationSetting::DisabledByGroupPolicy));
        assert_eq!(NotificationSetting::from_value(9), None);
    }

    #[test]
    fn a_dbus_error_is_a_refusal_with_the_error_cut_to_200_characters() {
        assert_eq!(dbus_outcome(Ok(())), NotifyOutcome::Shown);
        let NotifyOutcome::Refused(text) = dbus_outcome(Err("org.freedesktop.DBus.Error.ServiceUnknown: The name is not activatable".into())) else { panic!() };
        assert!(text.starts_with("Nothing was shown: no notification service answered on the session D-Bus: org.freedesktop"), "{text}");
        let NotifyOutcome::Refused(long) = dbus_outcome(Err("e".repeat(5000))) else { panic!() };
        let error = long.rsplit(": ").next().unwrap();
        assert_eq!(error.chars().count(), 200, "{long}");
    }
}
