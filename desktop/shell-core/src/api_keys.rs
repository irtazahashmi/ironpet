//! Settings, API keys: the keys saved on the server's computer and which feature uses which, as the Mac's `APIKeysSettings` shows them.
//! The server keeps every value in its secret store and never sends one back, so this model holds ids, titles and feature names only.
//! A value a person types goes from the field to the server and is dropped. No GUI code.

use serde::Deserialize;

use crate::pages::PagesHost;

pub const EMPTY: &str = "No keys yet.";
pub const NO_KEY: &str = "No key selected";
pub const ADD_KEY: &str = "Add new key…";
/// The value of the picker's last entry, which opens the Add form for the feature.
pub const ADD_TAG: &str = "add-new-key";
pub const ADD_NOTE: &str = "The key stays on the server's computer. Only the title goes in config.json.";
pub const REPLACE_NOTE: &str = "Every feature that uses this key switches to the new one at its next request.";

/// One feature that uses a key, as the server names it.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct KeyUse {
    #[serde(rename = "use")]
    pub feature: String,
    pub name: String,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct KeyRow {
    pub id: String,
    pub title: String,
    #[serde(default)]
    pub used_by: Vec<KeyUse>,
}

/// One feature that takes a key: the key it uses, and the keys it may pick.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct Feature {
    #[serde(rename = "use")]
    pub feature: String,
    pub name: String,
    #[serde(default)]
    pub selected: Option<String>,
    #[serde(default)]
    pub choices: Vec<String>,
}

/// The server's answer to every route of the page.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct KeyList {
    #[serde(default)]
    pub keys: Vec<KeyRow>,
    #[serde(default)]
    pub features: Vec<Feature>,
    /// The names of the features that lost their key, in the answer to a removal.
    #[serde(default)]
    pub affected: Vec<String>,
}

/// Why a call of the page did not work.
#[derive(Debug, Clone, PartialEq)]
pub enum KeysError {
    /// The server has no API keys routes (an older server answers 404), or keeps its keys in its own app (503).
    Unsupported(u16),
    /// The text to show.
    Failed(String),
}

impl From<String> for KeysError {
    fn from(text: String) -> Self {
        Self::Failed(text)
    }
}

#[derive(Debug, Clone, Default, PartialEq)]
pub enum State {
    #[default]
    Loading,
    /// The status of the answer that said so: 404 or 503.
    Unsupported(u16),
    Loaded,
}

/// The inline form that is open. No form holds a value: the fields are on screen and the text goes to the server when it is sent.
#[derive(Debug, Clone, Default, PartialEq)]
pub enum Form {
    #[default]
    None,
    /// A new key. With `feature` the server also selects it for that feature.
    Add { feature: Option<String> },
    Replace { id: String },
    Rename { id: String },
    /// Remove was pressed once. Confirm sends it.
    ConfirmRemove { id: String },
}

/// The server's computer, as the page names it.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Computer {
    /// `remote.machineName` of the server, if it has one.
    pub machine: Option<String>,
    /// The name the app paired with.
    pub paired: String,
    pub same_machine: bool,
}

impl Computer {
    /// "this computer", or the server's name.
    pub fn label(&self) -> String {
        if self.same_machine {
            return "this computer".into();
        }
        let named = self.machine.as_deref().map(str::trim).filter(|n| !n.is_empty());
        match named {
            Some(name) => name.to_string(),
            None if !self.paired.trim().is_empty() => self.paired.trim().to_string(),
            None => "the server's computer".into(),
        }
    }
}

/// The footer under the list.
pub fn footer(computer: &Computer) -> String {
    format!(
        "Each feature that needs a key has a drop-down of these keys. The keys are kept on {}, in its secret store. Its config.json holds only each key's title.",
        computer.label()
    )
}

/// Why the page has no buttons. Names the computer.
pub fn unsupported_reason(computer: &Computer, status: u16) -> String {
    let name = computer.label();
    if status == 503 {
        format!("The server on {name} keeps its API keys in its own app, so they cannot be managed here.")
    } else {
        format!("The server on {name} is too old to manage API keys from here. Update it, then open this page again.")
    }
}

/// "Not used" or the feature names, as the Mac's list words it.
pub fn usage(row: &KeyRow) -> String {
    if row.used_by.is_empty() {
        "Not used".into()
    } else {
        row.used_by.iter().map(|u| u.name.as_str()).collect::<Vec<_>>().join(", ")
    }
}

/// What the confirmation before a removal says. It names the features that use the key and the server's computer.
pub fn removal_prompt(row: &KeyRow, computer: &Computer) -> String {
    let name = computer.label();
    if row.used_by.is_empty() {
        return format!("Remove \"{}\"? No feature uses it. ironpet deletes it from {name}.", row.title);
    }
    let names = usage(row);
    let verb = if row.used_by.len() == 1 { "uses" } else { "use" };
    format!(
        "Remove \"{}\"? {names} {verb} it and will have no key selected until you pick another. ironpet deletes it from {name}.",
        row.title
    )
}

/// A drop-down for one feature: the value the menu shows as chosen and its entries as `(value, label)`.
#[derive(Debug, Clone, PartialEq)]
pub struct Picker {
    pub chosen: String,
    pub options: Vec<(String, String)>,
}

#[derive(Debug, Clone, Default)]
pub struct ApiKeysModel {
    state: State,
    list: KeyList,
    computer: Computer,
    form: Form,
    error: Option<String>,
}

impl ApiKeysModel {
    /// A model that holds a list the server answered, for previews and tests.
    pub fn with_list(list: KeyList, computer: Computer) -> Self {
        Self { state: State::Loaded, list, computer, form: Form::None, error: None }
    }

    /// A model of a server that answered 404 or 503, for previews.
    pub fn with_unsupported(status: u16, computer: Computer) -> Self {
        Self { state: State::Unsupported(status), list: KeyList::default(), computer, form: Form::None, error: None }
    }

    /// The same model with a form open, for previews.
    pub fn with_form(mut self, form: Form) -> Self {
        self.form = form;
        self
    }

    /// Reads the list. The same call serves the page and every picker, so a picker that opens reads it again.
    pub fn load(&mut self, host: &dyn PagesHost) {
        self.computer.same_machine = host.same_machine();
        match host.api_keys() {
            Ok(list) => {
                self.list = list;
                self.state = State::Loaded;
                self.error = None;
                // A form of a key that is gone has nothing to act on.
                let gone = |id: &String| !self.list.keys.iter().any(|k| &k.id == id);
                if matches!(&self.form, Form::Replace { id } | Form::Rename { id } | Form::ConfirmRemove { id } if gone(id)) {
                    self.form = Form::None;
                }
            }
            Err(KeysError::Unsupported(status)) => {
                self.list = KeyList::default();
                self.state = State::Unsupported(status);
                self.form = Form::None;
                self.error = None;
            }
            Err(KeysError::Failed(text)) => {
                // The last good list stays. A first read that failed leaves the page loading, with the reason.
                self.error = Some(text);
            }
        }
    }

    /// The server's name, from `remote.machineName` of its settings.
    pub fn set_machine_name(&mut self, name: Option<&str>) {
        self.computer.machine = name.map(str::to_string);
    }

    /// The name the app paired with, for a server that has no name of its own.
    pub fn set_paired_name(&mut self, name: &str) {
        self.computer.paired = name.to_string();
    }

    pub fn computer(&self) -> &Computer {
        &self.computer
    }

    pub fn state(&self) -> &State {
        &self.state
    }

    /// The server has the routes: the page shows its buttons and the pickers replace the paste fields.
    pub fn supported(&self) -> bool {
        self.state == State::Loaded
    }

    pub fn error(&self) -> Option<&str> {
        self.error.as_deref()
    }

    pub fn dismiss_error(&mut self) {
        self.error = None;
    }

    pub fn rows(&self) -> &[KeyRow] {
        &self.list.keys
    }

    pub fn empty_text(&self) -> Option<&'static str> {
        (self.supported() && self.list.keys.is_empty()).then_some(EMPTY)
    }

    /// Whether the page offers Add key. It does while the server has the routes.
    pub fn can_add(&self) -> bool {
        self.supported()
    }

    pub fn reason(&self) -> Option<String> {
        match self.state {
            State::Unsupported(status) => Some(unsupported_reason(&self.computer, status)),
            _ => None,
        }
    }

    pub fn footer(&self) -> String {
        footer(&self.computer)
    }

    pub fn form(&self) -> &Form {
        &self.form
    }

    pub fn title_of(&self, id: &str) -> Option<&str> {
        self.list.keys.iter().find(|k| k.id == id).map(|k| k.title.as_str())
    }

    /// The prompt of the removal that waits for Confirm.
    pub fn removal_text(&self) -> Option<String> {
        let Form::ConfirmRemove { id } = &self.form else { return None };
        self.list.keys.iter().find(|k| &k.id == id).map(|row| removal_prompt(row, &self.computer))
    }

    // Forms

    pub fn open_add(&mut self, feature: Option<&str>) {
        self.error = None;
        self.form = Form::Add { feature: feature.map(str::to_string) };
    }

    pub fn open_replace(&mut self, id: &str) {
        self.error = None;
        self.form = Form::Replace { id: id.to_string() };
    }

    pub fn open_rename(&mut self, id: &str) {
        self.error = None;
        self.form = Form::Rename { id: id.to_string() };
    }

    /// Remove only asks. The key stays until `confirm_remove`.
    pub fn press_remove(&mut self, id: &str) {
        self.error = None;
        self.form = Form::ConfirmRemove { id: id.to_string() };
    }

    /// Cancel closes the open form and changes nothing.
    pub fn cancel_form(&mut self) {
        self.error = None;
        self.form = Form::None;
    }

    // Changes. Each takes the answer's list, or shows the server's own message and keeps the form open.

    fn take(&mut self, answer: Result<KeyList, String>) -> bool {
        match answer {
            Ok(list) => {
                self.list = KeyList { affected: Vec::new(), ..list };
                self.state = State::Loaded;
                self.error = None;
                self.form = Form::None;
                true
            }
            Err(text) => {
                self.error = Some(text);
                false
            }
        }
    }

    /// Saves the new key of the open Add form. The value is not kept.
    pub fn add(&mut self, host: &dyn PagesHost, title: &str, value: &str) -> bool {
        let Form::Add { feature } = self.form.clone() else { return false };
        if title.trim().is_empty() {
            self.error = Some("Give the key a title.".into());
            return false;
        }
        if value.trim().is_empty() {
            self.error = Some("Paste the key itself. The value is empty.".into());
            return false;
        }
        self.take(host.add_api_key(title, value, feature.as_deref()))
    }

    pub fn replace(&mut self, host: &dyn PagesHost, value: &str) -> bool {
        let Form::Replace { id } = self.form.clone() else { return false };
        if value.trim().is_empty() {
            self.error = Some("Paste the key itself. The value is empty.".into());
            return false;
        }
        self.take(host.replace_api_key(&id, value))
    }

    pub fn rename(&mut self, host: &dyn PagesHost, title: &str) -> bool {
        let Form::Rename { id } = self.form.clone() else { return false };
        if title.trim().is_empty() {
            self.error = Some("Give the key a title.".into());
            return false;
        }
        self.take(host.rename_api_key(&id, title))
    }

    /// Confirm of a removal: the server deletes the key and the features that used it have none selected.
    pub fn confirm_remove(&mut self, host: &dyn PagesHost) -> bool {
        let Form::ConfirmRemove { id } = self.form.clone() else { return false };
        self.take(host.remove_api_key(&id))
    }

    /// Picks the key for a feature, or none for `None`.
    pub fn select(&mut self, host: &dyn PagesHost, feature: &str, id: Option<&str>) -> bool {
        self.take(host.select_api_key(feature, id))
    }

    // Pickers

    /// The drop-down of one feature, when the server has the routes and knows the feature.
    pub fn picker(&self, feature: &str) -> Option<Picker> {
        if !self.supported() {
            return None;
        }
        let item = self.list.features.iter().find(|f| f.feature == feature)?;
        let mut options = vec![(String::new(), NO_KEY.to_string())];
        for id in &item.choices {
            if let Some(title) = self.title_of(id) {
                options.push((id.clone(), title.to_string()));
            }
        }
        options.push((ADD_TAG.to_string(), ADD_KEY.to_string()));
        Some(Picker { chosen: item.selected.clone().unwrap_or_default(), options })
    }

    /// A pick in a feature's drop-down. The last entry opens the Add form for the feature and changes nothing yet.
    pub fn pick(&mut self, host: &dyn PagesHost, feature: &str, value: &str) -> bool {
        if value == ADD_TAG {
            self.open_add(Some(feature));
            return false;
        }
        self.select(host, feature, (!value.is_empty()).then_some(value))
    }

    /// Whether the Add form that is open belongs to this feature's picker.
    pub fn adding_for(&self, feature: &str) -> bool {
        matches!(&self.form, Form::Add { feature: Some(f) } if f == feature)
    }

    /// The title of the key a feature has selected.
    pub fn selected_title(&self, feature: &str) -> Option<&str> {
        let id = self.list.features.iter().find(|f| f.feature == feature)?.selected.as_deref()?;
        self.title_of(id)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pages::fake::FakePages;

    fn host() -> FakePages {
        let host = FakePages::new();
        host.seed_api_keys(&[("voice", "Voice transcription and spoken replies"), ("composio", "Composio"), ("telegram", "Telegram")]);
        host
    }

    fn loaded(host: &FakePages) -> ApiKeysModel {
        let mut model = ApiKeysModel::default();
        model.set_paired_name("Office PC");
        model.load(host);
        model
    }

    // S1
    #[test]
    fn a_server_with_no_keys_says_so_and_offers_add_key() {
        let host = host();
        let model = loaded(&host);
        assert!(model.supported());
        assert_eq!(model.empty_text(), Some("No keys yet."));
        assert!(model.can_add());
        assert!(model.rows().is_empty());
    }

    #[test]
    fn nothing_is_said_before_the_first_answer() {
        let model = ApiKeysModel::default();
        assert_eq!(model.state(), &State::Loading);
        assert_eq!(model.empty_text(), None);
        assert!(!model.can_add());
    }

    // S2
    #[test]
    fn a_saved_key_is_listed_by_title_and_is_not_used() {
        let host = host();
        let mut model = loaded(&host);
        model.open_add(None);
        assert!(model.add(&host, "OpenAI work", "sk-secret-value"));
        assert_eq!(model.rows().len(), 1);
        assert_eq!(model.rows()[0].title, "OpenAI work");
        assert_eq!(usage(&model.rows()[0]), "Not used");
        assert_eq!(model.form(), &Form::None, "the form closes");
        // No call and no text of the model holds the value.
        assert!(host.calls.borrow().iter().all(|c| !c.contains("sk-secret-value")));
        assert!(!format!("{model:?}").contains("sk-secret-value"));
    }

    #[test]
    fn a_missing_title_or_value_is_refused_before_the_server_is_asked() {
        let host = host();
        let mut model = loaded(&host);
        model.open_add(None);
        assert!(!model.add(&host, "  ", "sk"));
        assert_eq!(model.error(), Some("Give the key a title."));
        assert!(!model.add(&host, "Work", " "));
        assert_eq!(model.error(), Some("Paste the key itself. The value is empty."));
        assert_eq!(model.form(), &Form::Add { feature: None }, "the form stays open");
        assert!(host.calls.borrow().iter().all(|c| !c.starts_with("api_key_add")));
    }

    #[test]
    fn the_servers_own_refusal_shows_and_the_form_stays_open() {
        let host = host();
        let mut model = loaded(&host);
        model.open_add(None);
        model.add(&host, "Work", "sk-1");
        model.open_add(None);
        assert!(!model.add(&host, "work", "sk-2"));
        assert!(model.error().unwrap().contains("already exists"));
        assert_eq!(model.form(), &Form::Add { feature: None });
        model.cancel_form();
        assert_eq!(model.error(), None);
    }

    // S3
    #[test]
    fn a_key_picked_for_voice_shows_the_feature_in_its_row() {
        let host = host();
        let mut model = loaded(&host);
        model.open_add(None);
        model.add(&host, "Voice work", "sk-1");
        let id = model.rows()[0].id.clone();
        assert!(model.pick(&host, "voice", &id));
        assert_eq!(usage(&model.rows()[0]), "Voice transcription and spoken replies");
        assert_eq!(model.selected_title("voice"), Some("Voice work"));
        assert!(model.pick(&host, "voice", ""));
        assert_eq!(usage(&model.rows()[0]), "Not used");
    }

    #[test]
    fn a_row_with_two_features_joins_their_names() {
        let host = host();
        let mut model = loaded(&host);
        model.open_add(None);
        model.add(&host, "Shared", "sk-1");
        let id = model.rows()[0].id.clone();
        model.pick(&host, "voice", &id);
        model.pick(&host, "composio", &id);
        assert_eq!(usage(&model.rows()[0]), "Voice transcription and spoken replies, Composio");
    }

    // The picker
    #[test]
    fn a_picker_lists_no_key_the_choices_by_title_and_add_new_key() {
        let host = host();
        let mut model = loaded(&host);
        model.open_add(None);
        model.add(&host, "Voice work", "sk-1");
        let picker = model.picker("voice").unwrap();
        assert_eq!(picker.chosen, "");
        let labels: Vec<&str> = picker.options.iter().map(|(_, l)| l.as_str()).collect();
        assert_eq!(labels, vec!["No key selected", "Voice work", "Add new key…"]);
        assert_eq!(picker.options.last().unwrap().0, ADD_TAG);
        assert!(model.picker("unknown").is_none());
    }

    #[test]
    fn add_new_key_opens_the_form_for_the_feature_and_saving_selects_the_key() {
        let host = host();
        let mut model = loaded(&host);
        assert!(!model.pick(&host, "voice", ADD_TAG));
        assert!(model.adding_for("voice"));
        assert!(!model.adding_for("composio"));
        assert!(model.add(&host, "Voice work", "sk-1"));
        assert_eq!(model.selected_title("voice"), Some("Voice work"));
        assert_eq!(model.picker("voice").unwrap().chosen, model.rows()[0].id);
    }

    // S4
    #[test]
    fn the_first_remove_only_asks_and_the_text_names_each_feature_and_the_computer() {
        let host = host();
        let mut model = loaded(&host);
        model.open_add(None);
        model.add(&host, "Shared", "sk-1");
        let id = model.rows()[0].id.clone();
        model.pick(&host, "voice", &id);
        model.pick(&host, "composio", &id);
        model.press_remove(&id);
        assert!(host.calls.borrow().iter().all(|c| !c.starts_with("api_key_remove")), "Remove alone asks");
        assert_eq!(
            model.removal_text().unwrap(),
            "Remove \"Shared\"? Voice transcription and spoken replies, Composio use it and will have no key selected until you pick another. ironpet deletes it from Office PC."
        );
        // Cancel leaves the list as it was.
        model.cancel_form();
        assert_eq!(model.rows().len(), 1);
        assert_eq!(model.removal_text(), None);
        assert!(host.calls.borrow().iter().all(|c| !c.starts_with("api_key_remove")));
        // Confirm sends the removal.
        model.press_remove(&id);
        assert!(model.confirm_remove(&host));
        assert!(host.calls.borrow().iter().any(|c| c == &format!("api_key_remove {id}")));
        assert!(model.rows().is_empty());
        assert_eq!(model.empty_text(), Some("No keys yet."));
        assert_eq!(model.picker("voice").unwrap().chosen, "");
    }

    #[test]
    fn the_removal_text_for_one_feature_and_for_none() {
        let computer = Computer { same_machine: true, ..Default::default() };
        let one = KeyRow { id: "a".into(), title: "T".into(), used_by: vec![KeyUse { feature: "voice".into(), name: "Voice".into() }] };
        assert_eq!(
            removal_prompt(&one, &computer),
            "Remove \"T\"? Voice uses it and will have no key selected until you pick another. ironpet deletes it from this computer."
        );
        let none = KeyRow { used_by: Vec::new(), ..one };
        assert_eq!(removal_prompt(&none, &computer), "Remove \"T\"? No feature uses it. ironpet deletes it from this computer.");
    }

    // S5
    #[test]
    fn replace_and_rename_keep_the_key_and_send_no_value_back_into_the_model() {
        let host = host();
        let mut model = loaded(&host);
        model.open_add(None);
        model.add(&host, "Work", "sk-old");
        let id = model.rows()[0].id.clone();
        model.open_replace(&id);
        assert!(!model.replace(&host, " "));
        assert!(model.replace(&host, "sk-new-value"));
        model.open_rename(&id);
        assert!(model.rename(&host, "Personal"));
        assert_eq!(model.rows()[0].title, "Personal");
        assert_eq!(model.rows()[0].id, id);
        assert!(!format!("{model:?}").contains("sk-new-value"));
        assert!(host.calls.borrow().iter().all(|c| !c.contains("sk-new-value")));
    }

    // S7
    #[test]
    fn the_footer_and_the_removal_text_name_the_servers_computer() {
        let mut computer = Computer { machine: Some("Studio Mac".into()), paired: "Office PC".into(), same_machine: false };
        assert!(footer(&computer).contains("kept on Studio Mac, in its secret store"));
        let row = KeyRow { id: "a".into(), title: "T".into(), used_by: Vec::new() };
        assert!(removal_prompt(&row, &computer).ends_with("ironpet deletes it from Studio Mac."));
        // Without a name of its own the server is named as the app paired with it.
        computer.machine = Some("  ".into());
        assert_eq!(computer.label(), "Office PC");
        computer.machine = None;
        computer.paired = String::new();
        assert_eq!(computer.label(), "the server's computer");
        // On the same computer it says so.
        computer.same_machine = true;
        assert!(footer(&computer).contains("kept on this computer"));
        assert!(removal_prompt(&row, &computer).ends_with("ironpet deletes it from this computer."));
    }

    #[test]
    fn the_model_takes_the_name_and_the_same_computer_flag_from_the_host() {
        let host = host();
        host.same_machine.set(true);
        let mut model = loaded(&host);
        assert!(model.footer().contains("this computer"));
        host.same_machine.set(false);
        model.set_machine_name(Some("Studio Mac"));
        model.load(&host);
        assert!(model.footer().contains("Studio Mac"));
    }

    // S8
    #[test]
    fn an_older_server_gives_one_reason_naming_the_computer_and_no_buttons() {
        for status in [404, 503] {
            let host = host();
            *host.keys_unsupported.borrow_mut() = Some(status);
            let mut model = loaded(&host);
            model.set_machine_name(Some("Studio Mac"));
            assert_eq!(model.state(), &State::Unsupported(status));
            assert!(!model.can_add());
            assert!(!model.supported());
            assert!(model.rows().is_empty());
            assert_eq!(model.empty_text(), None);
            assert!(model.picker("voice").is_none(), "the old paste field stays");
            let reason = model.reason().unwrap();
            assert!(reason.contains("Studio Mac"), "{reason}");
            assert!(!reason.contains('\n'));
            if status == 503 {
                assert!(reason.contains("its own app"));
            } else {
                assert!(reason.contains("too old"));
            }
        }
    }

    #[test]
    fn a_failed_read_keeps_the_last_list_and_shows_the_servers_text() {
        let host = host();
        let mut model = loaded(&host);
        model.open_add(None);
        model.add(&host, "Work", "sk-1");
        *host.fail.borrow_mut() = Some("The connection dropped.".into());
        model.load(&host);
        assert_eq!(model.rows().len(), 1);
        assert_eq!(model.error(), Some("The connection dropped."));
        assert!(model.supported());
    }

    #[test]
    fn a_form_of_a_key_that_is_gone_closes_when_the_list_is_read_again() {
        let host = host();
        let mut model = loaded(&host);
        model.open_add(None);
        model.add(&host, "Work", "sk-1");
        let id = model.rows()[0].id.clone();
        model.open_rename(&id);
        host.keys.borrow_mut().keys.clear();
        model.load(&host);
        assert_eq!(model.form(), &Form::None);
    }

    #[test]
    fn the_list_decodes_the_servers_answer() {
        let list: KeyList = serde_json::from_str(
            r#"{"keys":[{"id":"k1","title":"Work","used_by":[{"use":"voice","name":"Voice transcription and spoken replies"}]}],
                "features":[{"use":"voice","name":"Voice transcription and spoken replies","selected":"k1","choices":["k1"]},
                            {"use":"composio","name":"Composio","selected":null,"choices":["k1"]}],
                "affected":["Composio"]}"#,
        )
        .unwrap();
        assert_eq!(list.keys[0].used_by[0].feature, "voice");
        assert_eq!(list.features[0].selected.as_deref(), Some("k1"));
        assert_eq!(list.features[1].selected, None);
        assert_eq!(list.affected, vec!["Composio"]);
    }
}
