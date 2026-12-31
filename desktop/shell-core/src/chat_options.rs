//! The chat's options popover: the project folder, agent, model and mode the host offers, and the change each choice makes. The Mac's
//! chat settings popover is the reference. `GET /v1/chat/current` carries the choices in `options` and `PATCH /v1/chat/options` takes one
//! change at a time.

use serde_json::{json, Value};

use crate::client::{host_message, Client};

/// The help text of the "Send voice notes automatically" switch, as the Mac words it (`ChatView.swift`).
pub const SEND_AFTER_DICTATION_HELP: &str =
    "Send a voice note recorded in ironpet as soon as it is transcribed. Pasted, typed and Wispr Flow text is never sent automatically";

/// What the popover asks of the host. Every error is the text to show: for a 400 or 409 it is the host's own message.
pub trait OptionsHost {
    fn chat_state(&self) -> Result<Value, String>;
    fn change(&self, body: &Value) -> Result<(), String>;
}

/// The host seen for one pet: every read and change names its agent id, `None` for the first pet.
pub struct PetOptions<'a> {
    pub client: &'a Client,
    pub agent: Option<String>,
}

impl OptionsHost for PetOptions<'_> {
    fn chat_state(&self) -> Result<Value, String> {
        self.client.chat_state(self.agent.as_deref()).map_err(|e| host_message(&e))
    }
    fn change(&self, body: &Value) -> Result<(), String> {
        self.client
            .patch_chat_options(body, self.agent.as_deref())
            .map_err(|e| host_message(&e))
    }
}

/// Whether an answer for pet `asked` still belongs on screen, where pet `shown` is.
pub fn answer_is_for(asked: &Option<String>, shown: &Option<String>) -> bool {
    asked == shown
}

/// One thing the host offers: an agent, a model, a folder or a mode.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Choice {
    pub id: String,
    pub name: String,
    /// The line under a mode's name, when the agent sends one.
    pub detail: String,
}

/// What a choice sets.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Change {
    Agent(String),
    /// None goes back to the agent's default model.
    Model(Option<String>),
    Folder(String),
    NoProject,
    Mode(String),
}

impl Change {
    /// The body of `PATCH /v1/chat/options`.
    pub fn body(&self) -> Value {
        match self {
            Change::Agent(id) => json!({ "agent": id }),
            Change::Model(Some(id)) => json!({ "model": id }),
            Change::Model(None) => json!({ "model": null }),
            Change::Folder(path) => json!({ "folder": path }),
            Change::NoProject => json!({ "no_project": true }),
            Change::Mode(id) => json!({ "mode": id }),
        }
    }
}

/// The groups of the popover, in the order the Mac lists them.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Group {
    Project,
    Agent,
    Model,
    Mode,
}

/// One row of the popover: a label and the choices under it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Section {
    pub group: Group,
    pub label: &'static str,
    pub choices: Vec<Pick>,
    /// The host refuses the change while a turn runs.
    pub locked: bool,
}

/// A button in a section.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Pick {
    pub label: String,
    pub detail: String,
    pub chosen: bool,
    pub change: Change,
}

/// The choices and the current state, as `GET /v1/chat/current` carries them.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ChatOptions {
    pub agents: Vec<Choice>,
    pub models: Vec<Choice>,
    pub folders: Vec<Choice>,
    pub modes: Vec<Choice>,
    pub agent: Option<String>,
    pub model: Option<String>,
    pub mode: Option<String>,
    pub folder: Option<String>,
    pub folder_label: String,
    pub running: bool,
}

fn choices(value: Option<&Value>) -> Vec<Choice> {
    value
        .and_then(|v| v.as_array())
        .map(|list| {
            list.iter()
                .filter_map(|c| {
                    let id = c.get("id")?.as_str()?.to_string();
                    let name = c.get("name").and_then(|n| n.as_str()).unwrap_or(&id).to_string();
                    let detail = c.get("detail").and_then(|d| d.as_str()).unwrap_or("").to_string();
                    Some(Choice { id, name, detail })
                })
                .collect()
        })
        .unwrap_or_default()
}

impl ChatOptions {
    pub fn from_chat(chat: &Value) -> Self {
        let options = chat.get("options");
        let text = |v: Option<&Value>| v.and_then(|v| v.as_str()).map(str::to_string);
        Self {
            agents: choices(options.and_then(|o| o.get("agents"))),
            models: choices(options.and_then(|o| o.get("models"))),
            folders: choices(options.and_then(|o| o.get("folders"))),
            modes: choices(options.and_then(|o| o.get("modes"))),
            agent: text(chat.get("agent").and_then(|a| a.get("id"))),
            model: text(chat.get("model")),
            mode: text(options.and_then(|o| o.get("mode"))),
            folder: text(options.and_then(|o| o.get("folder"))),
            folder_label: text(chat.get("folder_label")).unwrap_or_default(),
            running: chat.get("running").and_then(|r| r.as_bool()).unwrap_or(false),
        }
    }

    /// The popover's sections. A group the host offers nothing in is left out, and a model list is left out for an agent with no models.
    pub fn sections(&self) -> Vec<Section> {
        let pick = |c: &Choice, chosen: bool, change: Change| Pick {
            label: c.name.clone(),
            detail: c.detail.clone(),
            chosen,
            change,
        };
        let mut project: Vec<Pick> = self
            .folders
            .iter()
            .map(|f| pick(f, self.folder.as_deref() == Some(f.id.as_str()), Change::Folder(f.id.clone())))
            .collect();
        // A folder the chat uses that is not among the recent ones still shows, as the current choice.
        if let Some(current) = &self.folder {
            if !self.folders.iter().any(|f| &f.id == current) {
                project.insert(
                    0,
                    Pick {
                        label: folder_name(current),
                        detail: String::new(),
                        chosen: true,
                        change: Change::Folder(current.clone()),
                    },
                );
            }
        }
        project.push(Pick {
            label: "No project".into(),
            detail: "General questions".into(),
            chosen: self.folder.is_none(),
            change: Change::NoProject,
        });
        let mut sections = vec![
            Section {
                group: Group::Project,
                label: "Project",
                choices: project,
                locked: self.running,
            },
            Section {
                group: Group::Agent,
                label: "Agent",
                choices: self
                    .agents
                    .iter()
                    .map(|a| pick(a, self.agent.as_deref() == Some(a.id.as_str()), Change::Agent(a.id.clone())))
                    .collect(),
                locked: self.running,
            },
        ];
        if !self.models.is_empty() {
            let mut models = vec![Pick {
                label: "Default".into(),
                detail: String::new(),
                chosen: self.model.is_none(),
                change: Change::Model(None),
            }];
            models.extend(
                self.models
                    .iter()
                    .map(|m| pick(m, self.model.as_deref() == Some(m.id.as_str()), Change::Model(Some(m.id.clone())))),
            );
            sections.push(Section {
                group: Group::Model,
                label: "Model",
                choices: models,
                locked: self.running,
            });
        }
        if !self.modes.is_empty() {
            sections.push(Section {
                group: Group::Mode,
                label: "Mode",
                choices: self
                    .modes
                    .iter()
                    .map(|m| pick(m, self.mode.as_deref() == Some(m.id.as_str()), Change::Mode(m.id.clone())))
                    .collect(),
                // The host lets the mode change during a turn.
                locked: false,
            });
        }
        sections
    }

    /// The line under the sections while the host would refuse a change.
    pub fn locked_note(&self) -> Option<&'static str> {
        self.running
            .then_some("The agent is working. Stop it, or wait, to change the project, agent or model.")
    }
}

/// The last part of a path, whichever separator it uses.
fn folder_name(path: &str) -> String {
    path.trim_end_matches(['/', '\\'])
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or(path)
        .to_string()
}

/// What the popover shows: the options after the last read, and the last refusal.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct OptionsModel {
    options: Option<ChatOptions>,
    error: Option<String>,
}

impl OptionsModel {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn with_options(options: ChatOptions) -> Self {
        Self {
            options: Some(options),
            error: None,
        }
    }

    pub fn options(&self) -> Option<&ChatOptions> {
        self.options.as_ref()
    }

    pub fn error(&self) -> Option<&str> {
        self.error.as_deref()
    }

    pub fn loaded(&self) -> bool {
        self.options.is_some()
    }

    /// Reads the options. A failed read keeps the last ones and says why.
    pub fn load(&mut self, host: &dyn OptionsHost) {
        match host.chat_state() {
            Ok(chat) => {
                self.options = Some(ChatOptions::from_chat(&chat));
                self.error = None;
            }
            Err(e) => self.error = Some(e),
        }
    }

    /// Sends one choice and reads the options again. A refusal (the agent is working, a folder the host does not list) shows the host's text.
    pub fn choose(&mut self, host: &dyn OptionsHost, change: &Change) {
        let refused = host.change(&change.body()).err();
        self.load(host);
        if let Some(e) = refused {
            self.error = Some(e);
        }
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;

    use super::*;

    fn chat(running: bool) -> Value {
        json!({
            "running": running,
            "agent": {"id": "claude", "name": "Claude Code"},
            "model": "sonnet",
            "folder_label": "ironpet",
            "options": {
                "agents": [{"id": "claude", "name": "Claude Code"}, {"id": "cursor", "name": "Cursor"}],
                "models": [{"id": "sonnet", "name": "Sonnet"}, {"id": "opus", "name": "Opus"}],
                "folders": [{"id": "/Users/me/ironpet", "name": "ironpet"}, {"id": "/Users/me/web", "name": "web"}],
                "modes": [{"id": "plan", "name": "Plan", "detail": "Plan before editing"}, {"id": "edit", "name": "Edit"}],
                "mode": "plan",
                "folder": "/Users/me/ironpet",
            }
        })
    }

    #[derive(Default)]
    struct Fake {
        running: bool,
        calls: RefCell<Vec<String>>,
        refuse: Option<String>,
    }

    impl OptionsHost for Fake {
        fn chat_state(&self) -> Result<Value, String> {
            self.calls.borrow_mut().push("read".into());
            Ok(chat(self.running))
        }
        fn change(&self, body: &Value) -> Result<(), String> {
            self.calls.borrow_mut().push(format!("patch {body}"));
            self.refuse.clone().map_or(Ok(()), Err)
        }
    }

    #[test]
    fn the_sections_are_project_agent_model_and_mode_with_the_current_choice_marked() {
        let options = ChatOptions::from_chat(&chat(false));
        let sections = options.sections();
        let labels: Vec<_> = sections.iter().map(|s| s.label).collect();
        assert_eq!(labels, ["Project", "Agent", "Model", "Mode"]);
        let chosen = |s: &Section| -> Vec<String> { s.choices.iter().filter(|c| c.chosen).map(|c| c.label.clone()).collect() };
        assert_eq!(chosen(&sections[0]), ["ironpet"]);
        assert_eq!(chosen(&sections[1]), ["Claude Code"]);
        assert_eq!(chosen(&sections[2]), ["Sonnet"]);
        assert_eq!(chosen(&sections[3]), ["Plan"]);
        assert_eq!(sections[3].choices[0].detail, "Plan before editing");
        assert_eq!(sections[0].choices.last().unwrap().label, "No project");
    }

    #[test]
    fn no_folder_means_no_project_and_no_model_means_the_default() {
        let mut value = chat(false);
        value["options"].as_object_mut().unwrap().remove("folder");
        value.as_object_mut().unwrap().remove("model");
        let sections = ChatOptions::from_chat(&value).sections();
        assert!(sections[0].choices.last().unwrap().chosen);
        assert!(sections[2].choices[0].chosen && sections[2].choices[0].label == "Default");
    }

    #[test]
    fn a_host_that_offers_no_models_or_modes_gets_no_such_section() {
        let value = json!({"agent": {"id": "a", "name": "A"}, "options": {"agents": [{"id": "a", "name": "A"}]}});
        let labels: Vec<_> = ChatOptions::from_chat(&value).sections().iter().map(|s| s.label).collect();
        assert_eq!(labels, ["Project", "Agent"]);
    }

    #[test]
    fn a_folder_that_is_not_among_the_recent_ones_still_shows_as_chosen() {
        let mut value = chat(false);
        value["options"]["folder"] = json!("C:\\Users\\me\\scratch");
        let project = &ChatOptions::from_chat(&value).sections()[0];
        assert_eq!(project.choices[0].label, "scratch");
        assert!(project.choices[0].chosen);
        assert_eq!(project.choices.iter().filter(|c| c.chosen).count(), 1);
    }

    #[test]
    fn a_running_turn_locks_the_project_agent_and_model_but_not_the_mode() {
        let options = ChatOptions::from_chat(&chat(true));
        let locked: Vec<_> = options.sections().iter().map(|s| s.locked).collect();
        assert_eq!(locked, [true, true, true, false]);
        assert!(options.locked_note().is_some());
        assert!(ChatOptions::from_chat(&chat(false)).locked_note().is_none());
    }

    #[test]
    fn each_choice_has_the_body_the_host_reads() {
        assert_eq!(Change::Agent("cursor".into()).body(), json!({"agent": "cursor"}));
        assert_eq!(Change::Model(Some("opus".into())).body(), json!({"model": "opus"}));
        assert_eq!(Change::Model(None).body(), json!({"model": null}));
        assert_eq!(Change::Folder("/x".into()).body(), json!({"folder": "/x"}));
        assert_eq!(Change::NoProject.body(), json!({"no_project": true}));
        assert_eq!(Change::Mode("edit".into()).body(), json!({"mode": "edit"}));
    }

    #[test]
    fn a_choice_is_sent_and_the_options_are_read_again() {
        let host = Fake::default();
        let mut model = OptionsModel::new();
        model.load(&host);
        model.choose(&host, &Change::Agent("cursor".into()));
        assert_eq!(*host.calls.borrow(), ["read", r#"patch {"agent":"cursor"}"#, "read"]);
        assert_eq!(model.error(), None);
        assert!(model.loaded());
    }

    #[test]
    fn a_choice_for_bunny_goes_to_bunny_and_its_read_names_bunny_too() {
        let fake = crate::client::fake::serve(vec![
            (200, "{}"),
            (200, r#"{"state":"idle","items":[],"options":{}}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let host = PetOptions { client: &client, agent: Some("bunny".into()) };
        let mut model = OptionsModel::new();
        model.choose(&host, &Change::Model(None));
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "PATCH /v1/chat/options?agentId=bunny HTTP/1.1");
        assert_eq!(seen[1].line, "GET /v1/chat/current?agentId=bunny HTTP/1.1");
    }

    #[test]
    fn an_answer_for_another_pet_is_dropped() {
        let bunny = Some("bunny".to_string());
        assert!(answer_is_for(&bunny, &bunny));
        assert!(!answer_is_for(&bunny, &None));
        assert!(!answer_is_for(&bunny, &Some("ghost".to_string())));
        assert!(answer_is_for(&None, &None));
    }

    #[test]
    fn a_refused_choice_shows_the_hosts_text_and_the_real_options() {
        let host = Fake {
            refuse: Some("The agent is working. Stop it first, or wait for it to finish.".into()),
            ..Fake::default()
        };
        let mut model = OptionsModel::new();
        model.choose(&host, &Change::Model(None));
        assert_eq!(model.error(), Some("The agent is working. Stop it first, or wait for it to finish."));
        assert!(model.options().is_some(), "the options are read even after a refusal");
    }
}
