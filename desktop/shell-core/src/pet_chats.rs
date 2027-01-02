//! The pets in the main window's sidebar and the chat of each. With two or more pets on, the sidebar lists one row per pet where the
//! Chat row is, and picking a row shows that pet's chat in the same window. Each pet has its own chat, draft and cursor, and a chat
//! event names its pet with `agentId`. No GUI code.

use std::collections::HashMap;

use crate::chat::{Attachments, ChatModel};
use crate::models::ChatSnapshot;
use crate::pet_records::PetRecord;

/// The pets the sidebar lists: the enabled ones, in the order of their number.
pub fn sidebar_pets(records: &[PetRecord]) -> Vec<PetRecord> {
    let mut pets: Vec<PetRecord> = records.iter().filter(|r| r.enabled).cloned().collect();
    pets.sort_by_key(|r| r.number);
    pets
}

/// One row of the sidebar in place of Chat.
#[derive(Debug, Clone, PartialEq)]
pub struct PetRow {
    pub id: String,
    pub name: String,
    /// The sprite of the gallery, or none for the bundled Ghost. `pet_records::sheet_asset` finds the face.
    pub pet: Option<String>,
}

impl PetRow {
    /// The tooltip of the row. The collapsed sidebar shows the face only, and a long name is cut in the expanded one.
    pub fn tooltip(&self) -> &str {
        &self.name
    }
}

/// The rows of the pets: one per pet when two or more are on, and none otherwise, so the one Chat row stays.
pub fn pet_rows(pets: &[PetRecord]) -> Vec<PetRow> {
    if pets.len() < 2 {
        return Vec::new();
    }
    pets.iter()
        .map(|r| PetRow { id: r.id.clone(), name: r.name.clone(), pet: r.pet.clone() })
        .collect()
}

/// What a row shows on its right.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum RowState {
    #[default]
    None,
    /// The pet is answering: three dots.
    Working,
    /// An approval or a question waits, or a reply finished while another pet was on screen: the accent dot.
    Attention,
}

/// The chat of one pet and what the window keeps for it.
#[derive(Debug, Default)]
pub struct ChatSlot {
    pub chat: ChatModel,
    /// What the person typed and has not sent.
    pub draft: String,
    pub attachments: Attachments,
    /// A turn ended while the pet was not on screen, and the person has not looked yet.
    unseen: bool,
}

impl ChatSlot {
    /// The state of the row. A selected pet on screen needs no dot for its own reply, but an approval still shows.
    pub fn row_state(&self, selected: bool) -> RowState {
        if self.chat.approvals().is_empty() && self.chat.forms_waiting() == 0 {
            if self.chat.running() {
                return RowState::Working;
            }
            if self.unseen && !selected {
                return RowState::Attention;
            }
            RowState::None
        } else {
            RowState::Attention
        }
    }
}

/// Which chat a request or an event is for. With two or more pets it is the pet's id. With fewer it is none, and the requests carry no
/// `agentId`, as before pets had rows.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ChatRouting {
    ids: Vec<String>,
}

pub type ChatKey = Option<String>;

impl ChatRouting {
    pub fn new(pets: &[PetRecord]) -> Self {
        Self { ids: pets.iter().map(|p| p.id.clone()).collect() }
    }

    /// Whether a pet's chat is one of those read.
    pub fn contains(&self, id: &str) -> bool {
        self.ids.iter().any(|i| i == id)
    }

    pub fn multi(&self) -> bool {
        self.ids.len() >= 2
    }

    /// The chat of a pet's id: its own with several pets, the one chat otherwise.
    pub fn key(&self, pet: Option<&str>) -> ChatKey {
        if !self.multi() {
            return None;
        }
        pet.filter(|p| self.ids.iter().any(|i| i == p))
            .or(self.ids.first().map(String::as_str))
            .map(str::to_string)
    }

    /// Every chat to read.
    pub fn keys(&self) -> Vec<ChatKey> {
        if self.multi() {
            self.ids.iter().cloned().map(Some).collect()
        } else {
            vec![None]
        }
    }

    /// The chat an event is about. A missing `agentId` is the first pet's, not every pet's. An id of a pet that is not listed is `None`.
    pub fn event_key(&self, agent_id: Option<&str>) -> Option<ChatKey> {
        match agent_id.filter(|a| !a.is_empty()) {
            None => Some(self.ids.first().filter(|_| self.multi()).cloned()),
            Some(id) if self.ids.iter().any(|i| i == id) => Some(self.multi().then(|| id.to_string())),
            Some(_) => None,
        }
    }

    pub fn first(&self) -> Option<&str> {
        self.ids.first().map(String::as_str)
    }
}

/// The chats of every pet in the window, and which one the chat view draws.
#[derive(Debug, Default)]
pub struct PetChats {
    pets: Vec<PetRecord>,
    routing: ChatRouting,
    slots: HashMap<ChatKey, ChatSlot>,
    /// The pet the chat view draws, by id.
    selected: Option<String>,
    /// Whether the chat is on screen, so a reply that ends for the selected pet is seen.
    watching: bool,
}

impl PetChats {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn pets(&self) -> &[PetRecord] {
        &self.pets
    }

    pub fn rows(&self) -> Vec<PetRow> {
        pet_rows(&self.pets)
    }

    pub fn routing(&self) -> &ChatRouting {
        &self.routing
    }

    /// A new list of the host's pets. Chats move to their new key when the number of pets passes one, and the selected pet that is gone
    /// falls back to the first.
    pub fn set_pets(&mut self, pets: Vec<PetRecord>) {
        let old = std::mem::replace(&mut self.routing, ChatRouting::new(&pets));
        self.pets = pets;
        if old.multi() != self.routing.multi() {
            let first = self.routing.first().map(str::to_string);
            let mut moved = HashMap::new();
            for (key, slot) in self.slots.drain() {
                let new_key = match (&key, self.routing.multi()) {
                    (None, true) => first.clone(),
                    (Some(id), false) if Some(id.as_str()) == first.as_deref() => None,
                    (Some(_), false) => continue,
                    (key, _) => key.clone(),
                };
                moved.insert(new_key, slot);
            }
            self.slots = moved;
        } else if self.routing.multi() {
            let ids: Vec<_> = self.routing.keys();
            self.slots.retain(|k, _| ids.contains(k));
        }
        if !self.selected.as_ref().is_some_and(|s| self.pets.iter().any(|p| &p.id == s)) {
            self.selected = self.routing.first().map(str::to_string);
        }
    }

    pub fn selected(&self) -> Option<&str> {
        self.selected.as_deref()
    }

    /// The chat key of the selected pet, for a request.
    pub fn selected_key(&self) -> ChatKey {
        self.routing.key(self.selected.as_deref())
    }

    /// The agent id a request for the selected pet carries: none unless two or more pets are on.
    pub fn selected_agent(&self) -> Option<String> {
        self.selected_key()
    }

    pub fn selected_name(&self) -> Option<&str> {
        let id = self.selected.as_deref()?;
        self.pets.iter().find(|p| p.id == id).map(|p| p.name.as_str())
    }

    /// Picks the pet the chat view draws. The first read of its reply is seen from now on.
    pub fn select(&mut self, id: &str) {
        if self.pets.iter().any(|p| p.id == id) {
            self.selected = Some(id.to_string());
        }
        self.seen();
    }

    /// The chat is on screen or not.
    pub fn set_watching(&mut self, watching: bool) {
        self.watching = watching;
        self.seen();
    }

    fn seen(&mut self) {
        if self.watching {
            let key = self.selected_key();
            if let Some(slot) = self.slots.get_mut(&key) {
                slot.unseen = false;
            }
        }
    }

    pub fn slot(&mut self, key: &ChatKey) -> &mut ChatSlot {
        self.slots.entry(key.clone()).or_default()
    }

    pub fn slot_ref(&self, key: &ChatKey) -> Option<&ChatSlot> {
        self.slots.get(key)
    }

    /// The chat the chat view draws.
    pub fn selected_chat(&self) -> &ChatModel {
        static EMPTY: std::sync::OnceLock<ChatModel> = std::sync::OnceLock::new();
        self.slots
            .get(&self.selected_key())
            .map(|s| &s.chat)
            .unwrap_or_else(|| EMPTY.get_or_init(ChatModel::new))
    }

    /// A read of one pet's chat. A turn that ends in a chat that is not on screen leaves the dot.
    pub fn apply_snapshot(&mut self, key: &ChatKey, snapshot: ChatSnapshot) {
        let on_screen = self.watching && *key == self.selected_key();
        let slot = self.slots.entry(key.clone()).or_default();
        let was_running = slot.chat.running();
        let running = snapshot.running;
        slot.chat.apply_snapshot(snapshot);
        if was_running && !running && !on_screen {
            slot.unseen = true;
        }
        if on_screen {
            slot.unseen = false;
        }
    }

    /// The row state of a pet by id.
    pub fn row_state(&self, id: &str) -> RowState {
        let key = self.routing.key(Some(id));
        let selected = self.watching && self.selected.as_deref() == Some(id);
        self.slots.get(&key).map(|s| s.row_state(selected)).unwrap_or_default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn record(id: &str, number: i64, name: &str, enabled: bool) -> PetRecord {
        PetRecord {
            id: id.into(),
            number,
            name: name.into(),
            pet: None,
            agent_cli: "claude".into(),
            model: None,
            instructions: String::new(),
            enabled,
        }
    }

    fn two() -> Vec<PetRecord> {
        // The host's order is not the number order.
        vec![record("agent-2", 2, "Bunny", true), record("agent-1", 1, "Ghost", true), record("agent-3", 3, "Off", false)]
    }

    fn snapshot(running: bool, approvals: usize) -> ChatSnapshot {
        serde_json::from_value(serde_json::json!({
            "items": [],
            "running": running,
            "approvals": (0..approvals).map(|i| serde_json::json!({"id": format!("a{i}")})).collect::<Vec<_>>(),
        }))
        .unwrap()
    }

    fn chats() -> PetChats {
        let mut chats = PetChats::new();
        chats.set_pets(sidebar_pets(&two()));
        chats.set_watching(true);
        chats
    }

    #[test]
    fn each_pets_chat_holds_its_own_background_work_and_seen_failures() {
        use crate::background_work::Capsule;
        let mut chats = chats();
        let ghost = Some("agent-1".to_string());
        let bunny = Some("agent-2".to_string());
        let with = |body: serde_json::Value| -> ChatSnapshot {
            serde_json::from_value(serde_json::json!({ "items": [], "background": body })).unwrap()
        };
        chats.apply_snapshot(&ghost, with(serde_json::json!([{"id":"a","state":"running"}])));
        chats.apply_snapshot(&bunny, with(serde_json::json!([{"id":"f","state":"failed"},{"id":"b","state":"running"}])));
        let capsule = |chats: &PetChats, key: &ChatKey| chats.slot_ref(key).unwrap().chat.background().capsule();
        assert_eq!(capsule(&chats, &ghost), Capsule::Running(1));
        assert_eq!(capsule(&chats, &bunny), Capsule::Failed(1));
        chats.slot(&bunny).chat.mark_background_seen();
        assert_eq!(capsule(&chats, &bunny), Capsule::Running(1));
        assert_eq!(capsule(&chats, &ghost), Capsule::Running(1));
        chats.select("agent-2");
        assert_eq!(chats.selected_chat().background().items()[0].id, "f");
        chats.select("agent-1");
        assert_eq!(chats.selected_chat().background().items()[0].id, "a");
    }

    #[test]
    fn two_pets_have_one_row_each_in_number_order_with_the_name_as_tooltip() {
        let pets = sidebar_pets(&two());
        let rows = pet_rows(&pets);
        let names: Vec<_> = rows.iter().map(|r| r.name.as_str()).collect();
        assert_eq!(names, ["Ghost", "Bunny"]);
        assert_eq!(rows[1].tooltip(), "Bunny");
        assert_eq!(rows[0].id, "agent-1");
    }

    #[test]
    fn one_pet_keeps_the_chat_row_and_sends_no_agent_id() {
        let one = vec![record("agent-1", 1, "Ghost", true), record("agent-2", 2, "Bunny", false)];
        let pets = sidebar_pets(&one);
        assert!(pet_rows(&pets).is_empty());
        let mut chats = PetChats::new();
        chats.set_pets(pets);
        assert_eq!(chats.selected(), Some("agent-1"));
        assert_eq!(chats.selected_agent(), None);
        assert!(pet_rows(&sidebar_pets(&[])).is_empty());
    }

    #[test]
    fn each_pet_keeps_its_own_draft_and_attachments() {
        let mut chats = chats();
        let ghost = chats.routing().key(Some("agent-1"));
        let bunny = chats.routing().key(Some("agent-2"));
        chats.slot(&ghost).draft = "half a message".into();
        chats.slot(&ghost).attachments.begin("a.pdf", 10).unwrap();
        chats.select("agent-2");
        assert_eq!(chats.slot(&bunny).draft, "");
        assert!(chats.slot(&bunny).attachments.chips().is_empty());
        chats.slot(&bunny).draft = "for bunny".into();
        chats.select("agent-1");
        assert_eq!(chats.slot(&ghost).draft, "half a message");
        assert_eq!(chats.slot(&ghost).attachments.chips().len(), 1);
        assert_eq!(chats.slot(&bunny).draft, "for bunny");
    }

    #[test]
    fn an_event_with_bunnys_agent_id_names_bunnys_chat_and_one_without_names_the_first() {
        let chats = chats();
        let r = chats.routing();
        assert_eq!(r.event_key(Some("agent-2")), Some(Some("agent-2".to_string())));
        assert_eq!(r.event_key(None), Some(Some("agent-1".to_string())));
        assert_eq!(r.event_key(Some("agent-9")), None);
        assert_eq!(ChatRouting::new(&sidebar_pets(&two()[..2])).keys(), [Some("agent-1".to_string()), Some("agent-2".to_string())]);
    }

    #[test]
    fn a_reply_for_bunny_changes_bunnys_chat_and_not_ghosts() {
        let mut chats = chats();
        chats.apply_snapshot(&Some("agent-2".into()), snapshot(true, 0));
        assert_eq!(chats.row_state("agent-2"), RowState::Working);
        assert_eq!(chats.row_state("agent-1"), RowState::None);
        assert!(!chats.selected_chat().running());
        chats.select("agent-2");
        assert!(chats.selected_chat().running());
    }

    #[test]
    fn an_approval_or_an_unseen_finished_reply_shows_the_dot() {
        let mut chats = chats();
        let bunny = Some("agent-2".to_string());
        chats.apply_snapshot(&bunny, snapshot(false, 1));
        assert_eq!(chats.row_state("agent-2"), RowState::Attention);
        chats.apply_snapshot(&bunny, snapshot(true, 0));
        chats.apply_snapshot(&bunny, snapshot(false, 0));
        assert_eq!(chats.row_state("agent-2"), RowState::Attention, "the turn ended while Ghost was on screen");
        chats.select("agent-2");
        assert_eq!(chats.row_state("agent-2"), RowState::None, "looking at it clears the dot");
        // A reply that ends in the chat on screen leaves no dot.
        chats.apply_snapshot(&bunny, snapshot(true, 0));
        chats.apply_snapshot(&bunny, snapshot(false, 0));
        assert_eq!(chats.row_state("agent-2"), RowState::None);
        // A question waits in the snapshot's forms.
        let with_form: ChatSnapshot = serde_json::from_value(serde_json::json!({"items": [], "forms": [{"id": "f1"}]})).unwrap();
        chats.apply_snapshot(&Some("agent-1".into()), with_form);
        assert_eq!(chats.row_state("agent-1"), RowState::Attention);
    }

    #[test]
    fn a_reply_that_ends_while_the_chat_screen_is_hidden_leaves_the_dot_on_the_selected_pet() {
        let mut chats = chats();
        chats.set_watching(false);
        let ghost = Some("agent-1".to_string());
        chats.apply_snapshot(&ghost, snapshot(true, 0));
        chats.apply_snapshot(&ghost, snapshot(false, 0));
        assert_eq!(chats.row_state("agent-1"), RowState::Attention);
        chats.set_watching(true);
        assert_eq!(chats.row_state("agent-1"), RowState::None);
    }

    #[test]
    fn the_chats_follow_the_pets_when_a_second_one_turns_on_and_off() {
        let mut chats = PetChats::new();
        chats.set_pets(sidebar_pets(&two()[..1]));
        chats.apply_snapshot(&None, snapshot(true, 0));
        chats.set_pets(sidebar_pets(&two()));
        assert_eq!(chats.slot_ref(&Some("agent-1".into())).map(|s| s.chat.running()), Some(true));
        assert!(chats.slot_ref(&None).is_none());
        chats.set_pets(sidebar_pets(&two()[1..2]));
        assert_eq!(chats.selected(), Some("agent-1"));
        assert!(chats.slot_ref(&None).is_some_and(|s| s.chat.running()));
    }

    #[test]
    fn a_selected_pet_that_is_turned_off_falls_back_to_the_first() {
        let mut chats = chats();
        chats.select("agent-2");
        assert_eq!(chats.selected_name(), Some("Bunny"));
        chats.set_pets(sidebar_pets(&[record("agent-1", 1, "Ghost", true), record("agent-2", 2, "Bunny", false)]));
        assert_eq!(chats.selected(), Some("agent-1"));
    }
}
