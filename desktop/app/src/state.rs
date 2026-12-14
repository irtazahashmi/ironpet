//! The state both windows draw from. One entity, so the pet and the chat stay in step.

use std::sync::mpsc::Sender;
use std::sync::Arc;

use gpui::Context;
use ironpet_shell_core::automations::{AutomationCommand, AutomationsModel};
use ironpet_shell_core::background::Chrome;
use ironpet_shell_core::nav::Badges;
use ironpet_shell_core::chat::{new_client_id, Attached, ChatModel};
use ironpet_shell_core::client::Client;
use ironpet_shell_core::desktop_settings::SettingsStore;
use ironpet_shell_core::models::Pet;
use ironpet_shell_core::tasks::{TaskCommand, TaskEdit, TasksModel};
use ironpet_shell_core::theme::ThemeChoice;

use crate::backend::{Command, Sheet, Update};

/// What the setup screens need to reach the host and the files of this app. Previews and tests leave it unset.
#[derive(Clone)]
pub struct Setup {
    pub client: Arc<Client>,
    pub settings: Arc<SettingsStore>,
    /// The name of the paired host, or its address.
    pub host_name: String,
}

pub struct AppState {
    pub chat: ChatModel,
    pub tasks: TasksModel,
    pub automations: AutomationsModel,
    pub pet: Option<Pet>,
    pub sheet: Option<Arc<Sheet>>,
    pub online: bool,
    pub offline_detail: Option<String>,
    /// Seconds the host asked for quiet after a 429. Cleared by the next answer.
    pub throttled_for: Option<u64>,
    /// Why the runtime download could not start. Cleared when the person tries again.
    pub runtime_error: Option<String>,
    pub unpaired: bool,
    pub setup: Option<Setup>,
    /// A hotkey the person saved in Settings. The loop that owns the OS registration takes it and registers it.
    pub pending_hotkey: Option<String>,
    /// The Voice page changed a shortcut. The loop that owns the OS registrations registers them all again.
    pub shortcuts_changed: bool,
    /// Presses of the voice note and spoken message shortcuts that the chat window has not handled yet.
    pub voice_presses: Vec<ironpet_shell_core::shortcuts::Press>,
    /// The notification a toast click asked to open. The Notifications screen takes it when it is shown.
    pub pending_notification: Option<String>,
    /// What the person chose in Settings. The main window resolves it against the system appearance.
    pub theme: ThemeChoice,
    /// The background, the pet's name and the journal switch, read from the host's settings.
    pub chrome: Chrome,
    /// The counts the sidebar shows beside Agents and Alerts. Inbox is counted from the task list.
    pub counts: Badges,
    commands: Sender<Command>,
}

impl AppState {
    pub fn new(commands: Sender<Command>) -> Self {
        Self {
            chat: ChatModel::new(),
            tasks: TasksModel::new(),
            automations: AutomationsModel::new(),
            pet: None,
            sheet: None,
            online: true,
            offline_detail: None,
            throttled_for: None,
            runtime_error: None,
            unpaired: false,
            setup: None,
            pending_hotkey: None,
            shortcuts_changed: false,
            voice_presses: Vec::new(),
            pending_notification: None,
            theme: ThemeChoice::System,
            chrome: Chrome::default(),
            counts: Badges::default(),
            commands,
        }
    }

    pub fn apply(&mut self, update: Update, cx: &mut Context<Self>) {
        match update {
            Update::Throttled { seconds } => self.throttled_for = Some(seconds),
            Update::Pet { pet, sheet } => {
                self.throttled_for = None;
                self.pet = Some(pet);
                if sheet.is_some() {
                    self.sheet = sheet;
                }
            }
            Update::Chat(snapshot) => {
                self.throttled_for = None;
                self.chat.apply_snapshot(snapshot)
            }
            Update::SendDone { client_id, result } => {
                self.chat.send_finished(&client_id, result);
            }
            Update::Connection { online, detail } => {
                self.online = online;
                self.offline_detail = detail;
            }
            Update::RuntimeFailed(e) => self.runtime_error = Some(e),
            Update::Unpaired => self.unpaired = true,
            Update::Tasks(outcome) => self.tasks.apply(outcome),
            Update::Automations(outcome) => self.automations.apply(outcome),
        }
        cx.notify();
    }

    /// Sends the text with the files the host already holds. False when there is nothing to send, so the window keeps the draft.
    pub fn send(&mut self, text: &str, files: Vec<Attached>, cx: &mut Context<Self>) -> bool {
        let Some(outgoing) = self.chat.begin_send_with(text, new_client_id(), files) else {
            return false;
        };
        let _ = self.commands.send(Command::Send {
            text: outgoing.text,
            client_id: outgoing.client_id,
            upload_ids: outgoing.upload_ids,
        });
        cx.notify();
        true
    }

    #[allow(dead_code)]
    pub fn retry(&mut self, client_id: &str, cx: &mut Context<Self>) {
        if let Some(outgoing) = self.chat.retry(client_id) {
            let _ = self.commands.send(Command::Send {
                text: outgoing.text,
                client_id: outgoing.client_id,
                upload_ids: outgoing.upload_ids,
            });
            cx.notify();
        }
    }

    /// The line that says the host is out of reach or the app is not paired, for the windows that list the host's data.
    pub fn connection_notice(&self) -> Option<String> {
        if self.unpaired {
            Some("Not paired. Start ironpet with a pairing link.".into())
        } else if let Some(seconds) = self.throttled_for {
            Some(throttle_notice(seconds))
        } else if !self.online {
            Some(format!(
                "Cannot reach the host. {}",
                self.offline_detail.clone().unwrap_or_default()
            ))
        } else {
            None
        }
    }

    /// The count the Tasks badge shows.
    pub fn open_tasks(&self) -> usize {
        self.tasks.tasks().len()
    }

    /// The numbers beside Agents, Alerts and Inbox.
    pub fn badges(&self) -> Badges {
        Badges { inbox: self.open_tasks(), ..self.counts }
    }

    /// The person pressed Install on the runtime card. The host downloads it and sends the waiting message again.
    pub fn install_runtime(&mut self, cx: &mut Context<Self>) {
        self.runtime_error = None;
        let _ = self.commands.send(Command::Runtime { install: true });
        cx.notify();
    }

    /// Allow or Deny on a tool call that waits.
    pub fn decide(&self, id: &str, allow: bool) {
        let _ = self.commands.send(Command::Decide {
            id: id.to_string(),
            allow,
        });
    }

    pub fn stop(&self) {
        let _ = self.commands.send(Command::Stop);
    }

    /// Adds a task from the typed draft. False when the draft is blank, so the window keeps it.
    pub fn add_task(&self, draft: &str) -> bool {
        let Some(title) = TasksModel::title_to_add(draft) else {
            return false;
        };
        let _ = self.commands.send(Command::Tasks(TaskCommand::Add(title)));
        true
    }

    pub fn complete_task(&self, id: &str) {
        let _ = self
            .commands
            .send(Command::Tasks(TaskCommand::Complete(id.to_string())));
    }

    pub fn delete_task(&self, id: &str) {
        let _ = self
            .commands
            .send(Command::Tasks(TaskCommand::Delete(id.to_string())));
    }

    pub fn edit_task(&self, id: &str, edit: TaskEdit) {
        let _ = self
            .commands
            .send(Command::Tasks(TaskCommand::Edit(id.to_string(), edit)));
    }

    pub fn set_automation_enabled(&self, id: &str, enabled: bool) {
        let _ = self
            .commands
            .send(Command::Automations(AutomationCommand::SetEnabled {
                id: id.to_string(),
                enabled,
            }));
    }

    pub fn run_automation_now(&self, id: &str) {
        let _ = self
            .commands
            .send(Command::Automations(AutomationCommand::RunNow(id.to_string())));
    }

    pub fn load_automation_log(&self, id: &str) {
        let _ = self
            .commands
            .send(Command::Automations(AutomationCommand::Logs(id.to_string())));
    }

    /// The windows ask for a fresh list when they open, in case an event was missed.
    pub fn refresh_lists(&self) {
        let _ = self.commands.send(Command::Tasks(TaskCommand::Refresh));
        let _ = self
            .commands
            .send(Command::Automations(AutomationCommand::Refresh));
    }
}

/// The host is up but asked for fewer requests (HTTP 429), which is not the same as being out of reach.
pub fn throttle_notice(seconds: u64) -> String {
    format!("The host is limiting requests. Retrying in {seconds} s.")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::backend::{coalesce, Command, Update};
    use gpui::AppContext as _;
    use std::sync::mpsc::channel;

    #[test]
    fn a_429_is_worded_as_a_limit_not_as_unreachable() {
        let (tx, _rx) = channel();
        let mut state = AppState::new(tx);
        state.throttled_for = Some(7);
        let notice = state.connection_notice().unwrap();
        assert!(
            notice.contains("limiting requests") && notice.contains("7 s"),
            "{notice}"
        );
        assert!(!notice.contains("Cannot reach"));
    }

    #[gpui::test]
    fn pressing_install_asks_the_host_for_bun_and_clears_the_last_failure(
        cx: &mut gpui::TestAppContext,
    ) {
        let (tx, rx) = channel();
        let state = cx.new(|_| AppState::new(tx));
        state.update(cx, |state, cx| {
            state.apply(Update::RuntimeFailed("no network".into()), cx);
            assert_eq!(state.runtime_error.as_deref(), Some("no network"));
            state.install_runtime(cx);
            assert!(state.runtime_error.is_none());
        });
        assert!(matches!(
            rx.try_recv(),
            Ok(Command::Runtime { install: true })
        ));
    }

    #[test]
    fn a_burst_of_refreshes_becomes_one_request_each() {
        let batch = vec![
            Command::RefreshChat,
            Command::RefreshChat,
            Command::RefreshPet,
            Command::Send {
                text: "a".into(),
                client_id: "1".into(),
                upload_ids: vec![],
            },
            Command::RefreshChat,
            Command::Send {
                text: "b".into(),
                client_id: "2".into(),
                upload_ids: vec![],
            },
            Command::RefreshPet,
        ];
        let kept = coalesce(batch);
        let names: Vec<_> = kept
            .iter()
            .map(|c| match c {
                Command::RefreshChat => "chat",
                Command::RefreshPet => "pet",
                Command::Send { .. } => "send",
                _ => "other",
            })
            .collect();
        assert_eq!(names, ["chat", "pet", "send", "send"]);
    }
}
