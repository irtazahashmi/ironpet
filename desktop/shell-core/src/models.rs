//! The REST bodies the shell reads and writes. Keys are the snake_case ones the host sends.

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct PairRequest {
    pub code: String,
    pub device_name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub node_id: Option<String>,
    pub device_kind: String,
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct PairAccepted {
    pub pairing_id: String,
    pub secret: String,
    #[serde(default = "default_expiry")]
    pub expires_in: u64,
}

fn default_expiry() -> u64 {
    300
}

#[derive(Debug, Clone, Copy, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum PairStatus {
    Pending,
    Denied,
    Expired,
    Allowed,
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct PairPoll {
    pub status: PairStatus,
    pub token: Option<String>,
    pub device_id: Option<String>,
    pub node_id: Option<String>,
    pub name: Option<String>,
}

/// `GET /v1/pet`.
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct Pet {
    pub name: String,
    #[serde(default)]
    pub mood: String,
    #[serde(default)]
    pub badge: i64,
    #[serde(default)]
    pub tricks: Vec<String>,
    /// The asset id of the sprite sheet in the manifest, `pet.sprite` when there is one.
    pub sprite: Option<String>,
}

impl Pet {
    /// The count the pet's badge shows: how many coding-agent sessions and alerts share the pet's mood, `9+` above nine. None when
    /// nothing needs the user, so a pet that is only working or idle shows no badge.
    pub fn badge_label(&self) -> Option<String> {
        let counts = matches!(self.mood.as_str(), "needsInput" | "waiting" | "attention" | "failed" | "done");
        match self.badge {
            n if n <= 0 || !counts => None,
            n if n > 9 => Some("9+".into()),
            n => Some(n.to_string()),
        }
    }
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct PetChoice {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub built_in: bool,
    #[serde(default)]
    pub selected: bool,
    /// The hash of the sheet's file, the key of `GET /v1/assets/:sha256`. An older host leaves it out.
    #[serde(default)]
    pub sha256: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct PetChoiceList {
    pub pets: Vec<PetChoice>,
    /// The sheet formats the host reads, as `["PNG", "WebP"]`. An older host leaves it out.
    #[serde(default)]
    pub formats: Vec<String>,
    /// Whether the pet has an image of its own that Reset can drop.
    #[serde(default)]
    pub has_image: bool,
}

#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct Asset {
    pub id: String,
    #[serde(default)]
    pub kind: String,
    #[serde(default)]
    pub name: String,
    pub sha256: String,
    #[serde(default)]
    pub bytes: u64,
    #[serde(default)]
    pub content_type: String,
    pub width: Option<u32>,
    pub height: Option<u32>,
}

#[derive(Debug, Clone, Deserialize)]
pub(crate) struct AssetManifest {
    pub assets: Vec<Asset>,
}

/// One message of the chat. The host may add kinds, so `kind` stays a string.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct ChatItem {
    pub id: String,
    /// `user`, `assistant`, `tool`, `error`, `screenshot` or `form` today.
    pub kind: String,
    pub order: Option<i64>,
    pub text: Option<String>,
    /// When the host made the message, as an ISO 8601 time.
    pub date: Option<String>,
    /// For a tool row: whether the call succeeded. Missing while it runs.
    pub ok: Option<bool>,
    /// For a tool row: which tool ran.
    pub run: Option<ToolRunInfo>,
    /// For a `screenshot` row: the file's name, and whether it is a picture. A host that does not say so sent a picture.
    pub file_name: Option<String>,
    pub is_image: Option<bool>,
    /// For a user message that answers another one: the quote the host made of it.
    #[serde(default)]
    pub reply: Option<ItemReply>,
    /// For an assistant message: the view a script made, drawn under the card's title. A value this app cannot read is `None` and the
    /// message shows its text.
    #[serde(default, deserialize_with = "crate::chat_widget::lenient")]
    pub widget: Option<crate::chat_widget::ChatWidget>,
    /// For a `form` row, the record of a question that was answered or skipped: what was asked and the answer to each.
    #[serde(default)]
    pub lines: Option<Vec<FormLine>>,
    /// For a `form` row: whether the person skipped the question.
    #[serde(default)]
    pub skipped: Option<bool>,
}

/// One question of an answered form and the answer given.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct FormLine {
    #[serde(default)]
    pub question: String,
    #[serde(default)]
    pub answer: String,
}

/// The `reply` object of a message: who said the quoted text, and the text, which is the selection when `selection` is set.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct ItemReply {
    #[serde(default)]
    pub item_id: Option<String>,
    #[serde(default)]
    pub sender: String,
    #[serde(default)]
    pub text: String,
    #[serde(default)]
    pub selection: Option<bool>,
    #[serde(default)]
    pub from_user: Option<bool>,
}

/// The part of a tool row's `run` the desktop reads.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct ToolRunInfo {
    /// The agent's own name for the tool, such as `Bash`.
    pub name: Option<String>,
    /// The node id of the device that ran the tool. Missing for a step saved before steps recorded their device.
    #[serde(default)]
    pub ran_node: Option<String>,
    /// The name of that device as the host knew it, for a device the chat has no name for, such as a desktop client with no node id.
    #[serde(default)]
    pub ran_name: Option<String>,
}

/// A tool call that waits for the person to allow or deny it.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct Approval {
    pub id: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub detail: String,
}

/// A question of the agent that waits for an answer, with what has been answered so far.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct Form {
    pub id: String,
    #[serde(default)]
    pub message: String,
    #[serde(default)]
    pub fields: Vec<FormField>,
    /// The answers the host holds, by field id.
    #[serde(default)]
    pub answers: std::collections::BTreeMap<String, FormAnswer>,
    /// Whether every required field has an answer.
    #[serde(default)]
    pub can_submit: bool,
    #[serde(default)]
    pub agent_id: Option<String>,
    #[serde(default)]
    pub agent_name: Option<String>,
}

/// One field of a form.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct FormField {
    pub id: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub detail: String,
    #[serde(default)]
    pub required: bool,
    /// `single`, `multi`, `text`, `number` or `boolean`. A type this app does not know is drawn as text.
    #[serde(default, rename = "type")]
    pub kind: String,
    #[serde(default)]
    pub integer: Option<bool>,
    #[serde(default)]
    pub options: Option<Vec<FormOption>>,
}

/// One choice of a `single` or `multi` field.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct FormOption {
    pub value: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub detail: String,
}

/// What is entered for a field: a choice, text or a number as a string, several choices as a list, a yes or no as a bool.
#[derive(Debug, Clone, Deserialize, serde::Serialize, PartialEq, Eq)]
#[serde(untagged)]
pub enum FormAnswer {
    Flag(bool),
    List(Vec<String>),
    Text(String),
}

/// `GET /v1/chat/current`.
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct ChatSnapshot {
    /// The saved session the chat is, which a click on a widget names.
    #[serde(default)]
    pub thread_id: Option<String>,
    #[serde(default)]
    pub title: String,
    /// `idle`, `running`, `done` or `failed`.
    #[serde(default)]
    pub state: String,
    #[serde(default)]
    pub running: bool,
    pub activity: Option<String>,
    pub notice: Option<String>,
    #[serde(default)]
    pub items: Vec<ChatItem>,
    pub epoch: Option<String>,
    pub seq: Option<i64>,
    /// True when `items` holds only the messages that changed after the cursor sent.
    #[serde(default)]
    pub delta: bool,
    /// True when the host could not honour the cursor and `items` is a fresh page.
    #[serde(default)]
    pub reset: bool,
    /// Set while the chat waits for the runtime that runs the agent's adapter.
    #[serde(default)]
    pub runtime: Option<RuntimeOffer>,
    /// The agent the chat uses.
    #[serde(default)]
    pub agent: Option<AgentChoice>,
    /// Tool calls that wait for an answer.
    #[serde(default)]
    pub approvals: Vec<Approval>,
    /// Questions the agent asked that wait for an answer. An entry that does not decode is dropped.
    #[serde(default, deserialize_with = "crate::forms::lossy")]
    pub forms: Vec<Form>,
    /// The agents, shells, monitors, workflows and jobs that run for the chat. The host leaves it out when there are none. An entry
    /// that does not decode is dropped.
    #[serde(default, deserialize_with = "crate::background_work::lossy")]
    pub background: Vec<crate::background_work::BackgroundItem>,
}

/// The one-time download of the runtime that runs the agent's adapter when the machine has no Node new enough: Node.js on a
/// Windows host, Bun on a Mac. The host names it and gives the real download size.
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct RuntimeOffer {
    /// The agent that waits for it, such as "Claude Code".
    pub agent: String,
    /// The runtime, "Node.js" or "Bun".
    pub name: String,
    /// The download, such as "38 MB, 94 MB once unpacked".
    pub size: String,
    #[serde(default)]
    pub installing: bool,
    /// Why Node was not used, such as "No Node 22 or newer was found: there is no node on this PC's PATH."
    #[serde(default)]
    pub reason: String,
}

impl RuntimeOffer {
    /// The line above the Install button. It names the runtime, not the agent, as the thing that is missing.
    pub fn prompt(&self) -> String {
        let reason = if self.reason.is_empty() {
            "No Node was found.".to_string()
        } else {
            self.reason.clone()
        };
        format!(
            "{reason} {} can run on {} instead. The download is {}.",
            self.agent, self.name, self.size
        )
    }

    pub fn button(&self) -> String {
        if self.installing {
            format!("Installing {}...", self.name)
        } else {
            format!("Install {}", self.name)
        }
    }
}

/// `POST /v1/chat/current/messages`.
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct SendResult {
    pub outcome: String,
    pub item_id: Option<String>,
}

/// One inbox item, the host's task. `GET /v1/suggestions` answers `{"suggestions": [...]}` with these.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct Task {
    pub id: String,
    pub title: String,
    /// Free text from a meeting ("Friday") or `yyyy-MM-dd`.
    pub due: Option<String>,
    #[serde(default)]
    pub notes: String,
    #[serde(default)]
    pub labels: Vec<String>,
    /// When the host added the item, as an ISO 8601 time.
    pub created: Option<String>,
    pub url: Option<String>,
    /// Every place the item came from, first the one that created it.
    #[serde(default)]
    pub sources: Vec<TaskSourceRef>,
}

/// One place an inbox item came from. `kind` is `user`, `automation`, `chat`, `meeting`, `capture`, `email`, `pr` and so on.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct TaskSourceRef {
    #[serde(default)]
    pub kind: String,
    #[serde(default, rename = "ref")]
    pub ref_: String,
    pub url: Option<String>,
    pub label: Option<String>,
}

/// One item of Resolved today, as `GET /v1/suggestions/resolved` lists it, newest first.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct ResolvedItem {
    pub id: String,
    pub title: String,
    /// Why the item is done, such as "PR #40 was merged, found by Inbox review". Empty when the host kept none.
    #[serde(default)]
    pub reason: String,
    /// When it was resolved, as an ISO 8601 time.
    pub resolved: Option<String>,
    /// `user` when the person ticked it, otherwise the name of what settled it.
    #[serde(default)]
    pub resolved_by: String,
    pub created: Option<String>,
    pub due: Option<String>,
    #[serde(default)]
    pub sources: Vec<TaskSourceRef>,
}

#[derive(Debug, Clone, Deserialize)]
pub(crate) struct ResolvedList {
    pub resolved: Vec<ResolvedItem>,
}

/// One row of Needs you, as `GET /v1/needs-you` lists it. `kind` is `terminal`, `agent_prompt`, `pull_request_to_merge` or
/// `pull_request_to_review`.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct NeedsYouEntry {
    pub id: String,
    #[serde(default)]
    pub kind: String,
    pub title: String,
    #[serde(default)]
    pub detail: String,
    pub url: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
pub(crate) struct NeedsYouList {
    pub entries: Vec<NeedsYouEntry>,
}

#[derive(Debug, Clone, Deserialize)]
pub(crate) struct TaskList {
    pub suggestions: Vec<Task>,
}

/// The last run of an automation.
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct AutomationRun {
    /// `fired`, `ok`, `failed`, `baseline`, `skipped` or `waiting`.
    pub outcome: String,
}

/// One automation, as `GET /v1/automations` lists it.
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct Automation {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub enabled: bool,
    /// One line about the trigger, such as "daily at 09:00".
    #[serde(default)]
    pub trigger: String,
    /// The next run as an ISO 8601 time. The shell shows it as the host wrote it.
    pub next_run: Option<String>,
    pub last_run: Option<AutomationRun>,
    /// `pending` or `rejected` while the host waits for the user to approve it.
    pub approval: Option<String>,
    /// What a run does: `bubble`, `chat`, `none` and so on. The detail page says "Runs bubble".
    #[serde(default)]
    pub action: String,
    /// `user`, or `agent:<name>`.
    #[serde(default)]
    pub created_by: String,
    /// The paired desktop app whose computer runs this automation's shell commands, and its name. Missing from a server that has
    /// no command devices, and when the commands run on the server.
    #[serde(default)]
    pub device: Option<String>,
    #[serde(default)]
    pub device_name: Option<String>,
}

/// One line of an automation's log, from `GET /v1/automations/:id/log`.
#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct AutomationLog {
    #[serde(default)]
    pub id: i64,
    /// ISO 8601.
    #[serde(default)]
    pub date: String,
    #[serde(default)]
    pub duration: f64,
    /// `fired`, `ok`, `failed`, `baseline`, `skipped` or `waiting`.
    #[serde(default)]
    pub outcome: String,
    #[serde(default)]
    pub summary: String,
    #[serde(default)]
    pub detail: String,
}

#[derive(Debug, Clone, Deserialize)]
pub(crate) struct AutomationLogList {
    pub log: Vec<AutomationLog>,
}

#[derive(Debug, Clone, Deserialize)]
pub(crate) struct AutomationList {
    pub automations: Vec<Automation>,
}

/// One bubble the pet shows on the host. A new bubble is what the shell turns into an OS notification.
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct Bubble {
    pub id: String,
    pub title: String,
    pub subtitle: Option<String>,
    pub body: Option<String>,
    #[serde(default)]
    pub lines: Vec<String>,
    /// The stored notification the bubble announces. A click on its toast opens that entry.
    #[serde(default)]
    pub notification_id: Option<String>,
    /// The pet whose chat raised the bubble. Absent for the first pet's chat, for a bubble that belongs to no chat, and on an older host.
    #[serde(default)]
    pub agent_id: Option<String>,
    /// The buttons the host lists for this app. A bubble with a decision only the server's computer may answer has them only for the
    /// app on that computer, so a list that is not empty means this app may press them.
    #[serde(default)]
    pub actions: Vec<BubbleAction>,
}

/// One button of a bubble. `style` is `primary`, `destructive` or absent.
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct BubbleAction {
    pub id: String,
    pub title: String,
    #[serde(default)]
    pub style: Option<String>,
}

/// One folder permission of the server process, from `GET /v1/settings/permissions`. `state` is `granted`, `denied`, `not_asked` or `unknown`.
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct ServerPermission {
    pub id: String,
    pub name: String,
    pub state: String,
    #[serde(default)]
    pub detail: String,
}

#[derive(Debug, Clone, Deserialize)]
pub(crate) struct ServerPermissionList {
    pub permissions: Vec<ServerPermission>,
}

#[derive(Debug, Clone, Deserialize)]
pub(crate) struct BubbleList {
    pub bubbles: Vec<Bubble>,
}

/// One agent CLI the host can run.
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct AgentChoice {
    pub id: String,
    pub name: String,
}

/// The agent part of `GET /v1/chat/current`: the agent the chat uses, the agents the host found on its PATH, and the line the host
/// shows while the chat waits for the user (a sign-in, a folder).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AgentOptions {
    pub current: Option<AgentChoice>,
    pub installed: Vec<AgentChoice>,
    pub notice: Option<String>,
    /// The agent has answered a message in this chat, so it is signed in.
    pub has_answered: bool,
    /// The runtime download the chat waits for, if it does.
    pub runtime: Option<RuntimeOffer>,
}

impl AgentOptions {
    /// The host's notice names a sign-in the user has to do.
    pub fn needs_sign_in(&self) -> bool {
        self.notice
            .as_deref()
            .is_some_and(|n| n.contains("sign in"))
    }

    pub(crate) fn from_chat(value: &serde_json::Value) -> Self {
        let choice = |v: &serde_json::Value| -> Option<AgentChoice> {
            Some(AgentChoice {
                id: v.get("id")?.as_str()?.to_string(),
                name: v.get("name")?.as_str()?.to_string(),
            })
        };
        Self {
            current: value.get("agent").and_then(choice),
            installed: value
                .get("options")
                .and_then(|o| o.get("agents"))
                .and_then(|a| a.as_array())
                .map(|list| list.iter().filter_map(choice).collect())
                .unwrap_or_default(),
            notice: value
                .get("notice")
                .and_then(|n| n.as_str())
                .map(str::to_string),
            runtime: value
                .get("runtime")
                .and_then(|r| serde_json::from_value(r.clone()).ok()),
            has_answered: value
                .get("items")
                .and_then(|i| i.as_array())
                .is_some_and(|items| {
                    items
                        .iter()
                        .any(|i| i.get("kind").and_then(|k| k.as_str()) == Some("assistant"))
                }),
        }
    }
}

#[cfg(test)]
mod pet_badge_tests {
    use super::Pet;

    fn pet(mood: &str, badge: i64) -> Pet {
        serde_json::from_str(&format!(r#"{{"name":"Ghost","mood":"{mood}","badge":{badge}}}"#)).unwrap()
    }

    #[test]
    fn a_session_that_needs_input_shows_its_count_on_the_badge() {
        assert_eq!(pet("needsInput", 1).badge_label().as_deref(), Some("1"));
        assert_eq!(pet("needsInput", 3).badge_label().as_deref(), Some("3"));
        assert_eq!(pet("needsInput", 12).badge_label().as_deref(), Some("9+"));
    }

    #[test]
    fn a_running_or_idle_pet_has_no_badge() {
        assert_eq!(pet("working", 2).badge_label(), None);
        assert_eq!(pet("idle", 0).badge_label(), None);
        assert_eq!(pet("needsInput", 0).badge_label(), None);
    }
}
