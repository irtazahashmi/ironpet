//! Settings, General, Pets: the pets of the host, each with its own agent, chat and place on screen, like the Mac's Pets list. The host
//! keeps them as agent records (`/v1/agent-records`). The first pet always stays, and a pet that is off stops its chat and hides.
//! No GUI code.

use serde::Deserialize;
use serde_json::{json, Value};

use crate::models::Asset;
use crate::pages::PagesHost;

/// The help under the list, as the Mac words it.
pub const PETS_NOTE: &str = "Each pet that is on runs its own chat and shows on screen. Turning one off stops its chat and hides it; its chats and automations stay. The first pet always stays.";

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct PetRecord {
    pub id: String,
    #[serde(default)]
    pub number: i64,
    pub name: String,
    /// The sprite of the gallery, or none for the bundled Ghost.
    #[serde(default)]
    pub pet: Option<String>,
    #[serde(rename = "agentCli", default)]
    pub agent_cli: String,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub instructions: String,
    #[serde(default = "yes")]
    pub enabled: bool,
}

fn yes() -> bool {
    true
}

#[derive(Debug, Deserialize)]
pub struct PetRecordList {
    #[serde(default)]
    pub agents: Vec<PetRecord>,
}

impl PetRecord {
    /// The first pet. Its name and image are the settings' own, and it cannot be removed or turned off.
    pub fn is_first(&self) -> bool {
        self.number == 1
    }
}

/// The sheet in the host's asset manifest that draws a pet. A pet's `pet` is the path of its sheet on the host, or nothing for the
/// bundled Ghost, so the sheet is found by its file name, and Ghost by the name `ghost`. The host calls a sheet `spritesheet` in the
/// manifest (`RemoteResources.manifest`), and its id is `sprite:<file>`.
pub fn sheet_asset<'a>(pet: Option<&str>, assets: &'a [Asset]) -> Option<&'a Asset> {
    let sprites = || assets.iter().filter(|a| a.kind == "spritesheet" && a.id.starts_with("sprite:"));
    match pet.filter(|p| !p.is_empty()) {
        Some(path) => {
            let file = path.rsplit(['/', '\\']).next().unwrap_or(path);
            sprites().find(|a| a.name == file)
        }
        None => sprites().find(|a| a.name.split('.').next().is_some_and(|stem| stem.eq_ignore_ascii_case("ghost"))),
    }
}

#[derive(Debug, Clone, Default)]
pub struct PetRecordsModel {
    records: Vec<PetRecord>,
    loaded: bool,
    error: Option<String>,
}

impl PetRecordsModel {
    pub fn with_records(records: Vec<PetRecord>) -> Self {
        Self { records, loaded: true, error: None }
    }

    pub fn records(&self) -> &[PetRecord] {
        &self.records
    }

    pub fn loaded(&self) -> bool {
        self.loaded
    }

    pub fn error(&self) -> Option<&str> {
        self.error.as_deref()
    }

    pub fn get(&self, id: &str) -> Option<&PetRecord> {
        self.records.iter().find(|r| r.id == id)
    }

    /// Whether the Remove button works for this pet: not the first, and not the only one.
    pub fn can_remove(&self, id: &str) -> bool {
        self.records.len() > 1 && self.get(id).is_some_and(|r| !r.is_first())
    }

    pub fn load(&mut self, host: &dyn PagesHost) {
        match host.pet_records() {
            Ok(records) => {
                self.records = records;
                self.loaded = true;
                self.error = None;
            }
            Err(e) => self.error = Some(e),
        }
    }

    /// Adds "Pet N" that runs the same agent as the chat.
    pub fn add(&mut self, host: &dyn PagesHost, harness: &str) -> bool {
        let name = format!("Pet {}", self.records.len() + 1);
        match host.create_pet_record(&name, harness) {
            Ok(_) => {
                self.load(host);
                true
            }
            Err(e) => {
                self.error = Some(e);
                false
            }
        }
    }

    /// Sends the fields of `patch` (`name`, `agentCli`, `pet`, `model`, `instructions`, `enabled`). An empty `pet` or `model` clears it.
    pub fn update(&mut self, host: &dyn PagesHost, id: &str, patch: Value) -> bool {
        match host.update_pet_record(id, &patch) {
            Ok(record) => {
                if let Some(slot) = self.records.iter_mut().find(|r| r.id == id) {
                    *slot = record;
                }
                self.error = None;
                true
            }
            Err(e) => {
                self.error = Some(e);
                false
            }
        }
    }

    pub fn set_enabled(&mut self, host: &dyn PagesHost, id: &str, on: bool) -> bool {
        self.update(host, id, json!({ "enabled": on }))
    }

    pub fn remove(&mut self, host: &dyn PagesHost, id: &str) -> bool {
        if !self.can_remove(id) {
            return false;
        }
        match host.delete_pet_record(id) {
            Ok(()) => {
                self.records.retain(|r| r.id != id);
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

    fn record(id: &str, number: i64, name: &str, enabled: bool) -> PetRecord {
        PetRecord { id: id.into(), number, name: name.into(), pet: None, agent_cli: "claude".into(), model: None, instructions: String::new(), enabled }
    }

    fn asset(name: &str) -> Asset {
        serde_json::from_value(json!({"id": format!("sprite:{name}"), "kind": "spritesheet", "name": name, "sha256": format!("h-{name}")})).unwrap()
    }

    #[test]
    fn a_pets_sheet_is_found_by_its_file_name_and_ghost_by_its_name() {
        let assets = [asset("bunny.webp"), asset("ghost.webp")];
        assert_eq!(sheet_asset(Some("/Users/me/.ironpet/pets/bunny.webp"), &assets).unwrap().name, "bunny.webp");
        assert_eq!(sheet_asset(Some(r"C:\\pets\\bunny.webp"), &assets).unwrap().name, "bunny.webp");
        assert_eq!(sheet_asset(None, &assets).unwrap().name, "ghost.webp");
        assert_eq!(sheet_asset(Some(""), &assets).unwrap().name, "ghost.webp");
        assert!(sheet_asset(Some("/x/missing.webp"), &assets).is_none());
    }

    #[test]
    fn the_first_pet_stays_and_a_single_pet_cannot_be_removed() {
        let model = PetRecordsModel::with_records(vec![record("a", 1, "Ghost", true)]);
        assert!(!model.can_remove("a"));
        let model = PetRecordsModel::with_records(vec![record("a", 1, "Ghost", true), record("b", 2, "Bunny", true)]);
        assert!(!model.can_remove("a"));
        assert!(model.can_remove("b"));
    }

    #[test]
    fn a_host_record_decodes_and_a_switch_sends_one_field() {
        let list: PetRecordList = serde_json::from_str(
            r#"{"agents":[{"id":"agent-2","number":2,"name":"Bunny","agentCli":"claude","enabled":false,"instructions":"x","created":"2026-12-01T00:00:00Z"}]}"#,
        )
        .unwrap();
        assert_eq!(list.agents[0].agent_cli, "claude");
        assert!(!list.agents[0].enabled);
        let host = FakePages::new();
        *host.pet_records.borrow_mut() = list.agents.clone();
        let mut model = PetRecordsModel::with_records(list.agents);
        assert!(model.set_enabled(&host, "agent-2", true));
        assert_eq!(host.calls.borrow().as_slice(), [r#"update_pet_record agent-2 {"enabled":true}"#]);
        assert!(model.get("agent-2").unwrap().enabled);
    }

    #[test]
    fn adding_names_the_pet_by_count_and_reloads_the_list() {
        let host = FakePages::new();
        *host.pet_records.borrow_mut() = vec![record("agent-1", 1, "Ghost", true)];
        let mut model = PetRecordsModel::default();
        model.load(&host);
        assert!(model.add(&host, "codex"));
        assert_eq!(host.calls.borrow().as_slice(), ["create_pet_record Pet 2 codex"]);
        assert_eq!(model.records().len(), 2);
        assert_eq!(model.records()[1].agent_cli, "codex");
    }

    #[test]
    fn a_refusal_keeps_the_list_and_shows_the_hosts_words() {
        let host = FakePages::new();
        *host.fail_call.borrow_mut() = Some(("delete_pet_record".into(), "no".into()));
        let mut model = PetRecordsModel::with_records(vec![record("a", 1, "Ghost", true), record("b", 2, "Bunny", true)]);
        assert!(!model.remove(&host, "b"));
        assert_eq!(model.records().len(), 2);
        assert_eq!(model.error(), Some("no"));
    }
}
