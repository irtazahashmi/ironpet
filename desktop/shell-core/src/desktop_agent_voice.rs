//! Settings, Desktop agent: the three groups that follow the Mac's page for how the agent is started and how it hears you. "Start by
//! saying Hey <companion>" with its status, Try again and the name warning, the agent's own Speech to text choice, and the voice
//! Triggers with a switch and Remove each. The texts are the Mac's (`DesktopAgentSettings.swift`, `DesktopTriggerSettings.swift`,
//! `DesktopSTT`). The page file draws what this file decides.

use serde::Deserialize;
use serde_json::{json, Value};

use crate::client::{host_message, Client, ClientError};
use crate::pages::PagesHost;
use crate::settings_form::SettingsForm;
use crate::wake_phrase;
use crate::wake_word::Status;

/// The Mac's footer of the Desktop agent group. It adds the sentences about the start phrase and the open microphone to the shortcut text.
pub const FOOTER: &str = "Press the shortcut, or say \"Hey\" and the companion's name if that is on, and say what to do on screen. Words right after the phrase are the first request. The agent does it in the front window. While the phrase is on the microphone stays open waiting for it, so the macOS microphone indicator is on, and the phrase is found on this Mac with the on-device speech model, which is downloaded on the Voice page. The microphone stays open until the shortcut, Esc twice or the x. ironpet transcribes as you speak, and sends each finished sentence to the agent after the end of message pause, which applies to every request. The model is an Anthropic or OpenAI key from the API key list (with none selected it uses the built-in agent's key), or the ChatGPT plan through the Codex CLI. Leave the model name blank for the default. It asks in a pill before anything that sends, deletes, pays or types a password: say yes or click Yes, and anything else cancels. It never speaks; answers and questions show beside the pet. The companion beside the pet is a flame, star or heart, and flies to where the agent clicks and types. Drag the flame, when no task runs, to give it its own resting spot. Moving the mouse or pressing a key pauses it, the shortcut resumes it, and the shortcut, Esc twice or the x on the helper stops it. It can press the Mac's own keys too: volume, brightness, media, Spotlight and Mission Control.";

pub const TRY_AGAIN: &str = "Try again";
pub const NEEDS_MODEL: &str = "Needs the speech model before it can listen. Download it on the Voice page.";

pub const TRIGGERS_TITLE: &str = "Triggers";
pub const TRIGGERS_EMPTY: &str = "No triggers yet.";
pub const TRIGGERS_FOOTER: &str = "In desktop mode, say \"from now on, when I say ship it, press Send\" to make one, and \"forget ship it\" to remove it.";
pub const TRIGGER_SWITCH: &str = "Use this trigger";
pub const TRIGGER_REMOVE: &str = "Remove";

pub const SPEECH_TITLE: &str = "Speech to text";
pub const SPEECH_ROW: &str = "Speech to text runs on";
pub const SPEECH_SERVER: &str = "A speech server";
pub const SERVER_ADDRESS: &str = "Server address";
pub const SERVER_ADDRESS_PLACEHOLDER: &str = "https://api.openai.com/v1";
pub const SERVER_MODEL: &str = "Model";
pub const SERVER_MODEL_PLACEHOLDER: &str = "whisper-1";
pub const KEY_HELP: &str = "With no key picked here, it uses the Voice key.";
pub const SPEECH_FOOTER: &str = "This choice is for the desktop agent only. Voice notes, dictation and meetings keep their own setting under Voice. With a speech server, ironpet finds the end of each sentence on this computer and sends that sentence once. Silence and background noise are never sent. A missing key, a wrong address or a failed request shows in the pill, and ironpet does not switch to another engine on its own.";

/// The line of a server that has none of these settings.
pub fn too_old_line(place: &str) -> String {
    format!("The server on {place} is too old to change this from here. Update it, then open this page again.")
}

/// Whether the server publishes the three groups: it says so in `voiceSettings`. An older one has no `speech` and no trigger routes.
pub fn supported(form: &SettingsForm) -> bool {
    form.bool("desktopControl.voiceSettings")
}

// MARK: Start phrase

/// What the page needs to know about the listener, which lives in the app.
#[derive(Debug, Clone)]
pub struct WakeInfo {
    pub status: Status,
    /// The pet's name, and whether its own phrase ("Hey <pet>" for voice mode) is on.
    pub pet_name: String,
    pub pet_phrase_on: bool,
}

/// The status line under the switch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StatusLine {
    pub text: String,
    /// The listener cannot work until something changes: orange, with Try again.
    pub unavailable: bool,
}

/// The switch and what hangs under it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StartPhrase {
    pub label: String,
    pub on: bool,
    /// The switch needs Voice notes, as on the Mac.
    pub enabled: bool,
    pub status: Option<StatusLine>,
    pub warning: Option<String>,
}

/// "Flame" for "flame": the companion as the phrase says it.
pub fn companion_name(form: &SettingsForm) -> String {
    let raw = form.text("desktopControl.companion").unwrap_or("flame");
    let mut chars = raw.chars();
    chars.next().map_or_else(String::new, |first| first.to_uppercase().chain(chars).collect())
}

pub fn start_label(companion: &str) -> String {
    format!("Start by saying \"Hey {companion}\"")
}

/// The warning of a companion that sounds like the pet. It shows only while both phrases are on.
pub fn collision_warning(companion: &str, pet: &str) -> String {
    format!("{companion} sounds like {pet}, so \"Hey {companion}\" starts voice mode, not the desktop agent. Rename the pet to change that.")
}

pub fn start_phrase(form: &SettingsForm, wake: &WakeInfo) -> StartPhrase {
    let companion = companion_name(form);
    let on = form.bool("desktopControl.wakeWord");
    let pet = wake.pet_phrase_on.then_some(wake.pet_name.as_str());
    let desktop = on.then_some(companion.as_str());
    let status = if on {
        match &wake.status {
            Status::NeedsModel => Some(StatusLine { text: NEEDS_MODEL.into(), unavailable: false }),
            other => other.summary_for(pet, desktop).map(|text| StatusLine { text, unavailable: matches!(other, Status::Unavailable(_)) }),
        }
    } else {
        None
    };
    let warning = (on && wake_phrase::collides(pet, desktop)).then(|| collision_warning(&companion, &wake.pet_name));
    StartPhrase {
        label: start_label(&companion),
        on,
        enabled: form.bool("voice.enabled"),
        status,
        warning,
    }
}

/// The switch. One patch of `desktopControl.wakeWord`; the listener opens or closes in the app when the setting reaches it.
pub fn set_start_phrase(form: &mut SettingsForm, host: &dyn PagesHost, on: bool) -> bool {
    patch(form, host, json!({ "desktopControl": { "wakeWord": on } }))
}

fn patch(form: &mut SettingsForm, host: &dyn PagesHost, body: Value) -> bool {
    form.adopt(host.patch_settings(&body))
}

// MARK: Speech to text

/// The agent's speech to text choice as the server holds it. `onDevice` is the default.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Speech {
    pub provider: String,
    pub base_url: String,
    pub model: String,
}

pub fn speech(form: &SettingsForm) -> Speech {
    Speech {
        provider: form.text("desktopControl.speech.provider").unwrap_or("onDevice").to_string(),
        base_url: form.text("desktopControl.speech.baseUrl").unwrap_or("").to_string(),
        model: form.text("desktopControl.speech.model").unwrap_or("").to_string(),
    }
}

impl Speech {
    pub fn is_server(&self) -> bool {
        self.provider == "server"
    }

    /// What the group says about the choice. With a server the speech leaves this computer (`DesktopSTT.privacyNote`).
    pub fn privacy_note(&self, place: &str) -> String {
        if self.is_server() {
            let url = self.base_url.trim();
            let url = if url.is_empty() { "the address below" } else { url };
            format!("Your speech is sent to the server at {url}. Only finished sentences are sent, never silence or background noise.")
        } else {
            format!("Your speech is transcribed on {place} and never sent anywhere.")
        }
    }

    /// What is wrong with a speech server choice, as one plain sentence (`DesktopSTT.problem` for a server).
    pub fn problem(&self) -> Option<String> {
        if !self.is_server() {
            return None;
        }
        let url = self.base_url.trim();
        if url.is_empty() {
            return Some("Set the speech server address in Settings, Desktop agent.".into());
        }
        let lower = url.to_ascii_lowercase();
        let host = lower.strip_prefix("http://").or_else(|| lower.strip_prefix("https://")).map_or("", |rest| rest.split('/').next().unwrap_or(""));
        if host.is_empty() {
            return Some(format!("The speech server address needs http:// or https:// at the start: {url}"));
        }
        None
    }
}

/// The name of the first choice: "This Mac", or the server's name when the server is on another computer.
pub fn device_label(place: &str) -> String {
    if place == "this computer" {
        "This Mac".into()
    } else {
        place.to_string()
    }
}

/// Saves the whole choice in one patch, which touches no `voice.*` key.
pub fn save_speech(form: &mut SettingsForm, host: &dyn PagesHost, next: &Speech) -> bool {
    patch(
        form,
        host,
        json!({ "desktopControl": { "speech": { "provider": next.provider, "baseUrl": next.base_url.trim(), "model": next.model.trim() } } }),
    )
}

pub fn choose_speech_provider(form: &mut SettingsForm, host: &dyn PagesHost, provider: &str) -> bool {
    let mut next = speech(form);
    if next.provider == provider {
        return false;
    }
    next.provider = provider.to_string();
    save_speech(form, host, &next)
}

/// Saves the address and model on Return or when a field loses focus. Sends nothing when both are as saved.
pub fn commit_speech_fields(form: &mut SettingsForm, host: &dyn PagesHost, base_url: &str, model: &str) -> bool {
    let mut next = speech(form);
    if next.base_url == base_url.trim() && next.model == model.trim() {
        return false;
    }
    next.base_url = base_url.to_string();
    next.model = model.to_string();
    save_speech(form, host, &next)
}

// MARK: Triggers

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct TriggerRow {
    pub id: String,
    pub line: String,
    pub enabled: bool,
}

#[derive(Debug, Clone, Default, Deserialize)]
struct TriggersAnswer {
    #[serde(default)]
    triggers: Vec<TriggerRow>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TriggerError {
    /// The server has no such route (404) or no desktop engine (503).
    Status(u16),
    Failed(String),
}

/// The routes the Triggers group calls. `Client` is the real one.
pub trait TriggerHost {
    fn triggers(&self) -> Result<Vec<TriggerRow>, TriggerError>;
    fn set_trigger_enabled(&self, id: &str, on: bool) -> Result<Vec<TriggerRow>, TriggerError>;
    fn remove_trigger(&self, id: &str) -> Result<Vec<TriggerRow>, TriggerError>;
}

fn trigger_error(e: ClientError) -> TriggerError {
    match e {
        ClientError::Api { status: status @ (404 | 503), .. } => TriggerError::Status(status),
        other => TriggerError::Failed(host_message(&other)),
    }
}

impl Client {
    /// `GET /v1/desktop-agent/triggers`: the voice triggers, in the order they were made.
    pub fn desktop_agent_triggers(&self) -> Result<Vec<TriggerRow>, ClientError> {
        self.get::<TriggersAnswer>("/v1/desktop-agent/triggers").map(|a| a.triggers)
    }

    /// `POST /v1/desktop-agent/triggers/:id` with `enabled`. The answer is the list.
    pub fn desktop_agent_set_trigger(&self, id: &str, enabled: bool) -> Result<Vec<TriggerRow>, ClientError> {
        self.post::<TriggersAnswer>(&format!("/v1/desktop-agent/triggers/{id}"), json!({ "enabled": enabled })).map(|a| a.triggers)
    }

    /// `DELETE /v1/desktop-agent/triggers/:id`. The answer is the list.
    pub fn desktop_agent_remove_trigger(&self, id: &str) -> Result<Vec<TriggerRow>, ClientError> {
        self.delete::<TriggersAnswer>(&format!("/v1/desktop-agent/triggers/{id}")).map(|a| a.triggers)
    }
}

impl TriggerHost for Client {
    fn triggers(&self) -> Result<Vec<TriggerRow>, TriggerError> {
        self.desktop_agent_triggers().map_err(trigger_error)
    }
    fn set_trigger_enabled(&self, id: &str, on: bool) -> Result<Vec<TriggerRow>, TriggerError> {
        self.desktop_agent_set_trigger(id, on).map_err(trigger_error)
    }
    fn remove_trigger(&self, id: &str) -> Result<Vec<TriggerRow>, TriggerError> {
        self.desktop_agent_remove_trigger(id).map_err(trigger_error)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub enum Triggers {
    #[default]
    Loading,
    Rows(Vec<TriggerRow>),
    /// The list could not be read, with the line that says why.
    Unavailable(String),
}

/// The state of the three groups that is not in the settings: the trigger list.
#[derive(Debug, Clone, Default)]
pub struct DesktopVoice {
    triggers: Triggers,
}

impl DesktopVoice {
    /// A model with these triggers, for previews and tests.
    pub fn with_triggers(rows: Vec<TriggerRow>) -> Self {
        Self { triggers: Triggers::Rows(rows) }
    }

    pub fn with_state(triggers: Triggers) -> Self {
        Self { triggers }
    }

    pub fn triggers(&self) -> &Triggers {
        &self.triggers
    }

    /// Reads the list. A server without the route says it is too old; the page then shows that line in place of the list.
    pub fn load(&mut self, host: &dyn TriggerHost, place: &str) {
        self.take(host.triggers(), place);
    }

    pub fn set_enabled(&mut self, host: &dyn TriggerHost, id: &str, on: bool, place: &str) {
        let answer = host.set_trigger_enabled(id, on);
        self.take_change(answer, host, place);
    }

    pub fn remove(&mut self, host: &dyn TriggerHost, id: &str, place: &str) {
        let answer = host.remove_trigger(id);
        self.take_change(answer, host, place);
    }

    /// A 404 on a change means the rule is gone (removed on the Mac), not that the server is old: read the list again.
    fn take_change(&mut self, answer: Result<Vec<TriggerRow>, TriggerError>, host: &dyn TriggerHost, place: &str) {
        match answer {
            Err(TriggerError::Status(404)) if matches!(self.triggers, Triggers::Rows(_)) => self.load(host, place),
            other => self.take(other, place),
        }
    }

    fn take(&mut self, answer: Result<Vec<TriggerRow>, TriggerError>, place: &str) {
        self.triggers = match answer {
            Ok(rows) => Triggers::Rows(rows),
            Err(TriggerError::Status(404)) => Triggers::Unavailable(too_old_line(place)),
            Err(TriggerError::Status(_)) => Triggers::Unavailable("The triggers are not available on this server.".into()),
            Err(TriggerError::Failed(text)) => Triggers::Unavailable(text),
        };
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

    fn settings(wake: bool, voice: bool) -> Value {
        json!({
            "voice": {"enabled": voice},
            "desktopControl": {"enabled": true, "companion": "flame", "wakeWord": wake, "voiceSettings": true,
                "speech": {"provider": "onDevice", "baseUrl": "", "model": ""}}
        })
    }

    fn wake(status: Status, pet_on: bool) -> WakeInfo {
        WakeInfo { status, pet_name: "Ghost".into(), pet_phrase_on: pet_on }
    }

    #[test]
    fn the_start_phrase_names_the_companion_and_needs_voice_notes() {
        let f = form(settings(false, true));
        let phrase = start_phrase(&f, &wake(Status::Off, false));
        assert_eq!(phrase.label, "Start by saying \"Hey Flame\"");
        assert!(!phrase.on);
        assert!(phrase.enabled);
        assert_eq!(phrase.status, None, "no status line while the phrase is off");
        assert!(!start_phrase(&form(settings(true, false)), &wake(Status::Off, false)).enabled);
    }

    #[test]
    fn the_status_line_names_the_phrases_that_are_on() {
        let f = form(settings(true, true));
        let both = start_phrase(&f, &wake(Status::Waiting, true));
        assert_eq!(both.status, Some(StatusLine { text: "Listening for \"Hey Ghost\" or \"Hey Flame\".".into(), unavailable: false }));
        let only = start_phrase(&f, &wake(Status::Waiting, false));
        assert_eq!(only.status.unwrap().text, "Listening for \"Hey Flame\".");
        let model = start_phrase(&f, &wake(Status::NeedsModel, false));
        assert_eq!(model.status.unwrap().text, NEEDS_MODEL);
    }

    #[test]
    fn a_failed_listener_shows_its_reason_in_orange_with_try_again() {
        let f = form(settings(true, true));
        let failed = start_phrase(&f, &wake(Status::Unavailable("The microphone could not open.".into()), false));
        assert_eq!(failed.status, Some(StatusLine { text: "The microphone could not open.".into(), unavailable: true }));
    }

    #[test]
    fn a_companion_that_sounds_like_the_pet_shows_the_warning_only_while_both_phrases_are_on() {
        let mut values = settings(true, true);
        values["desktopControl"]["companion"] = json!("flame");
        let f = form(values);
        let same = WakeInfo { status: Status::Waiting, pet_name: "Flame".into(), pet_phrase_on: true };
        assert_eq!(
            start_phrase(&f, &same).warning.as_deref(),
            Some("Flame sounds like Flame, so \"Hey Flame\" starts voice mode, not the desktop agent. Rename the pet to change that.")
        );
        let near = WakeInfo { pet_name: "Blame".into(), ..same.clone() };
        assert!(start_phrase(&f, &near).warning.is_some());
        let pet_off = WakeInfo { pet_phrase_on: false, ..same.clone() };
        assert_eq!(start_phrase(&f, &pet_off).warning, None);
        let other = WakeInfo { pet_name: "Ghost".into(), ..same };
        assert_eq!(start_phrase(&f, &other).warning, None);
        assert_eq!(start_phrase(&form(settings(false, true)), &near).warning, None, "start phrase off");
    }

    #[test]
    fn the_switch_sends_one_patch_of_the_start_phrase() {
        let host = FakePages::new();
        *host.settings.borrow_mut() = settings(false, true);
        let mut f = SettingsForm::new();
        f.load(&host);
        assert!(set_start_phrase(&mut f, &host, true));
        assert_eq!(*host.patches.borrow(), vec![json!({"desktopControl": {"wakeWord": true}})]);
        assert!(f.bool("desktopControl.wakeWord"));
    }

    #[test]
    fn the_speech_choice_is_one_patch_of_the_agents_own_setting_and_touches_no_voice_key() {
        let host = FakePages::new();
        let mut values = settings(false, true);
        values["voice"]["provider"] = json!("onDevice");
        *host.settings.borrow_mut() = values;
        let mut f = SettingsForm::new();
        f.load(&host);
        assert!(choose_speech_provider(&mut f, &host, "server"));
        assert!(commit_speech_fields(&mut f, &host, " https://speech.example.com/v1 ", "made-up-model"));
        let patches = host.patches.borrow().clone();
        assert_eq!(patches.len(), 2);
        assert_eq!(
            patches[1],
            json!({"desktopControl": {"speech": {"provider": "server", "baseUrl": "https://speech.example.com/v1", "model": "made-up-model"}}})
        );
        for patch in &patches {
            assert!(patch.get("voice").is_none(), "Voice keeps its own choice");
            assert_eq!(patch.as_object().unwrap().len(), 1);
        }
        assert_eq!(speech(&f).base_url, "https://speech.example.com/v1");
        // The same values again send nothing.
        assert!(!commit_speech_fields(&mut f, &host, "https://speech.example.com/v1", "made-up-model"));
        assert!(!choose_speech_provider(&mut f, &host, "server"));
        assert_eq!(host.patches.borrow().len(), 2);
    }

    #[test]
    fn a_wrong_server_address_shows_the_problem_under_the_fields() {
        let s = |url: &str| Speech { provider: "server".into(), base_url: url.into(), model: "m".into() };
        assert_eq!(s("").problem().as_deref(), Some("Set the speech server address in Settings, Desktop agent."));
        assert_eq!(
            s("speech.example.com/v1").problem().as_deref(),
            Some("The speech server address needs http:// or https:// at the start: speech.example.com/v1")
        );
        assert_eq!(s("http://").problem().as_deref(), Some("The speech server address needs http:// or https:// at the start: http://"));
        assert_eq!(s("https://speech.example.com/v1").problem(), None);
        assert_eq!(Speech { provider: "onDevice".into(), ..s("nonsense") }.problem(), None, "on this Mac there is nothing to check");
    }

    #[test]
    fn the_privacy_note_says_where_the_speech_goes() {
        let device = Speech { provider: "onDevice".into(), base_url: String::new(), model: String::new() };
        assert_eq!(device.privacy_note("this computer"), "Your speech is transcribed on this computer and never sent anywhere.");
        let server = Speech { provider: "server".into(), base_url: "https://speech.example.com/v1".into(), model: "m".into() };
        assert_eq!(
            server.privacy_note("this computer"),
            "Your speech is sent to the server at https://speech.example.com/v1. Only finished sentences are sent, never silence or background noise."
        );
        assert_eq!(device_label("this computer"), "This Mac");
        assert_eq!(device_label("Studio"), "Studio");
    }

    struct FakeTriggers {
        rows: RefCell<Vec<TriggerRow>>,
        calls: RefCell<Vec<String>>,
        answer: RefCell<Option<TriggerError>>,
    }

    impl FakeTriggers {
        fn new(rows: Vec<TriggerRow>) -> Self {
            Self { rows: RefCell::new(rows), calls: RefCell::new(Vec::new()), answer: RefCell::new(None) }
        }
        fn fails(&self) -> Result<(), TriggerError> {
            self.answer.borrow().clone().map_or(Ok(()), Err)
        }
    }

    impl TriggerHost for FakeTriggers {
        fn triggers(&self) -> Result<Vec<TriggerRow>, TriggerError> {
            self.fails()?;
            self.calls.borrow_mut().push("list".into());
            Ok(self.rows.borrow().clone())
        }
        fn set_trigger_enabled(&self, id: &str, on: bool) -> Result<Vec<TriggerRow>, TriggerError> {
            self.fails()?;
            if !self.rows.borrow().iter().any(|r| r.id == id) {
                return Err(TriggerError::Status(404));
            }
            self.calls.borrow_mut().push(format!("set {id} {on}"));
            self.rows.borrow_mut().iter_mut().filter(|r| r.id == id).for_each(|r| r.enabled = on);
            Ok(self.rows.borrow().clone())
        }
        fn remove_trigger(&self, id: &str) -> Result<Vec<TriggerRow>, TriggerError> {
            self.fails()?;
            if !self.rows.borrow().iter().any(|r| r.id == id) {
                return Err(TriggerError::Status(404));
            }
            self.calls.borrow_mut().push(format!("remove {id}"));
            self.rows.borrow_mut().retain(|r| r.id != id);
            Ok(self.rows.borrow().clone())
        }
    }

    fn row(id: &str, line: &str) -> TriggerRow {
        TriggerRow { id: id.into(), line: line.into(), enabled: true }
    }

    #[test]
    fn the_switch_and_remove_call_the_routes_and_the_list_is_read_again() {
        let host = FakeTriggers::new(vec![row("a", "Say \"ship it\" in Mail: press Send. Kept until you remove it."), row("b", "Clap in Notes: press cmd+s.")]);
        let mut voice = DesktopVoice::default();
        voice.load(&host, "this computer");
        voice.set_enabled(&host, "a", false, "this computer");
        match voice.triggers() {
            Triggers::Rows(rows) => assert!(!rows[0].enabled && rows[1].enabled),
            other => panic!("{other:?}"),
        }
        voice.remove(&host, "b", "this computer");
        match voice.triggers() {
            Triggers::Rows(rows) => assert_eq!(rows.iter().map(|r| r.id.as_str()).collect::<Vec<_>>(), ["a"]),
            other => panic!("{other:?}"),
        }
        assert_eq!(*host.calls.borrow(), ["list", "set a false", "remove b"]);
    }

    #[test]
    fn a_rule_removed_elsewhere_reads_the_list_again_instead_of_saying_the_server_is_old() {
        let host = FakeTriggers::new(vec![row("a", "Clap in Notes: press cmd+s.")]);
        let mut voice = DesktopVoice::default();
        voice.load(&host, "this computer");
        voice.set_enabled(&host, "gone", false, "this computer");
        voice.remove(&host, "gone", "this computer");
        match voice.triggers() {
            Triggers::Rows(rows) => assert_eq!(rows.len(), 1),
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn no_triggers_is_an_empty_list_and_an_older_server_gets_the_too_old_line() {
        let host = FakeTriggers::new(Vec::new());
        let mut voice = DesktopVoice::default();
        voice.load(&host, "Studio");
        assert_eq!(*voice.triggers(), Triggers::Rows(Vec::new()));
        *host.answer.borrow_mut() = Some(TriggerError::Status(404));
        voice.load(&host, "Studio");
        assert_eq!(
            *voice.triggers(),
            Triggers::Unavailable("The server on Studio is too old to change this from here. Update it, then open this page again.".into())
        );
    }

    #[test]
    fn a_server_without_the_flag_is_not_supported() {
        assert!(supported(&form(settings(false, true))));
        let mut old = settings(false, true);
        old["desktopControl"].as_object_mut().unwrap().remove("voiceSettings");
        assert!(!supported(&form(old)));
    }
}
