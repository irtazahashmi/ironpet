//! The state both windows draw from. One entity, so the pet and the chat stay in step.

use std::sync::mpsc::Sender;
use std::sync::Arc;

use gpui::Context;
use ironpet_shell_core::chat::{new_client_id, ChatModel};
use ironpet_shell_core::models::Pet;

use crate::backend::{Command, Sheet, Update};

pub struct AppState {
    pub chat: ChatModel,
    pub pet: Option<Pet>,
    pub sheet: Option<Arc<Sheet>>,
    pub online: bool,
    pub offline_detail: Option<String>,
    pub unpaired: bool,
    commands: Sender<Command>,
}

impl AppState {
    pub fn new(commands: Sender<Command>) -> Self {
        Self {
            chat: ChatModel::new(),
            pet: None,
            sheet: None,
            online: true,
            offline_detail: None,
            unpaired: false,
            commands,
        }
    }

    pub fn apply(&mut self, update: Update, cx: &mut Context<Self>) {
        match update {
            Update::Pet { pet, sheet } => {
                self.pet = Some(pet);
                if sheet.is_some() {
                    self.sheet = sheet;
                }
            }
            Update::Chat(snapshot) => self.chat.apply_snapshot(snapshot),
            Update::SendDone { client_id, result } => {
                self.chat.send_finished(&client_id, result);
            }
            Update::Connection { online, detail } => {
                self.online = online;
                self.offline_detail = detail;
            }
            Update::Unpaired => self.unpaired = true,
        }
        cx.notify();
    }

    pub fn send(&mut self, text: &str, cx: &mut Context<Self>) -> bool {
        let Some(outgoing) = self.chat.begin_send(text, new_client_id()) else {
            return false;
        };
        let _ = self.commands.send(Command::Send {
            text: outgoing.text,
            client_id: outgoing.client_id,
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
            });
            cx.notify();
        }
    }

    pub fn stop(&self) {
        let _ = self.commands.send(Command::Stop);
    }
}
