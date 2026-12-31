//! Settings, Models: every on-device model in one place, grouped by use, as the Mac's Settings > Models lists them. The host
//! answers `GET /v1/settings/models` with the groups, rows, states and actions, and this model holds what the page draws and the
//! words it uses. A host that has no such route (404) is an older server: the page then builds the same groups from
//! `/v1/settings/speech-models`. No GUI code.

use serde::Deserialize;

use crate::onboarding_shell::Place;
use crate::setup::Platform;
use crate::speech_models::{size_text, ModelsState};

/// Why a call to the Models routes did not give a page.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ModelsError {
    /// 404: an older server, which has only `/v1/settings/speech-models`.
    OldServer,
    /// 503: the server runs no on-device models (the Windows and Linux server).
    Unavailable,
    Failed(String),
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct Rating {
    pub code: String,
    pub label: String,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct PageRow {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub detail: String,
    #[serde(default)]
    pub size_bytes: i64,
    /// `notDownloaded`, `downloading`, `ready` or `failed`.
    #[serde(default)]
    pub state: String,
    #[serde(default)]
    pub fraction: f64,
    #[serde(default)]
    pub message: Option<String>,
    #[serde(default)]
    pub in_use_text: Option<String>,
    #[serde(default)]
    pub chosen: bool,
    /// `download`, `cancel`, `retry`, `use` and `delete`.
    #[serde(default)]
    pub actions: Vec<String>,
    /// Null for speaker labels, which have no ratings.
    #[serde(default)]
    pub memory_text: Option<String>,
    #[serde(default)]
    pub speed_level: Option<u8>,
    #[serde(default)]
    pub ratings: Vec<Rating>,
    /// What to ask before deleting. Null when nothing uses the model, and Delete runs at once.
    #[serde(default)]
    pub delete_confirmation: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct PageGroup {
    pub id: String,
    pub title: String,
    #[serde(default)]
    pub in_use_text: Option<String>,
    #[serde(default)]
    pub footer: String,
    /// What the Use button of a row says when the pointer rests on it. A server older than the field sends none.
    #[serde(default)]
    pub use_tooltip: Option<String>,
    #[serde(default)]
    pub rows: Vec<PageRow>,
}

impl PageGroup {
    /// The tooltip of the Use button in this group. The Mac's words, and for speech to text on a Windows or Linux computer the
    /// desktop agent too, since it transcribes with the model picked here. A host that sends the text wins.
    pub fn use_tooltip(&self, platform: Platform, place: &Place) -> String {
        if let Some(text) = self.use_tooltip.as_deref().filter(|t| !t.is_empty()) {
            return text.to_string();
        }
        let on_mac = matches!(place, Place::ThisComputer) && platform == Platform::Mac;
        match self.id.as_str() {
            "speechToText" if on_mac || !matches!(place, Place::ThisComputer) => "Use for dictation, voice notes, voice mode and meetings".into(),
            "speechToText" => "Use for dictation, voice notes, voice mode, meetings and the desktop agent".into(),
            "textToSpeech" => "Use for spoken replies".into(),
            _ => "Use for this".into(),
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
pub struct PageState {
    #[serde(default)]
    pub supported: bool,
    #[serde(default)]
    pub message: Option<String>,
    #[serde(default)]
    pub preparing: bool,
    #[serde(default)]
    pub groups: Vec<PageGroup>,
}

impl PageState {
    /// Whether any model is downloading, so the page reads the host again.
    pub fn downloading(&self) -> bool {
        self.groups.iter().flat_map(|g| &g.rows).any(|r| r.state == "downloading")
    }
}

/// A button on a row.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RowAction {
    Download,
    /// Stops a download. The percent so far is in the row's status text, not on the button.
    Cancel,
    Retry,
    Use,
    Delete,
}

impl RowAction {
    pub fn label(&self) -> String {
        match self {
            Self::Download => "Download".into(),
            Self::Cancel => "Cancel download".into(),
            Self::Retry => "Retry".into(),
            Self::Use => "Use".into(),
            Self::Delete => "Delete".into(),
        }
    }

    /// The icon of the button every action has.
    pub fn icon(&self) -> Option<&'static str> {
        match self {
            Self::Download => Some("icons/download.svg"),
            Self::Cancel => Some("icons/square.svg"),
            Self::Retry => Some("icons/refresh.svg"),
            Self::Use => Some("icons/check-circle.svg"),
            Self::Delete => Some("icons/trash.svg"),
        }
    }

    /// What the icon button says when the pointer rests on it. Use says more in its group, see `PageGroup::use_tooltip`.
    pub fn tooltip(&self) -> Option<String> {
        self.icon().map(|_| self.label())
    }

    /// The route the action calls.
    pub fn verb(&self) -> &'static str {
        match self {
            Self::Download | Self::Retry => "download",
            Self::Cancel => "cancel",
            Self::Use => "use",
            Self::Delete => "delete",
        }
    }
}

pub fn percent(fraction: f64) -> i64 {
    (fraction.clamp(0.0, 1.0) * 100.0).round() as i64
}

/// The buttons of a row, in the host's order. An action this app does not know is left out.
pub fn row_actions(row: &PageRow) -> Vec<RowAction> {
    row.actions
        .iter()
        .filter_map(|a| match a.as_str() {
            "download" => Some(RowAction::Download),
            "cancel" => Some(RowAction::Cancel),
            "retry" => Some(RowAction::Retry),
            "use" => Some(RowAction::Use),
            "delete" => Some(RowAction::Delete),
            _ => None,
        })
        .collect()
}

/// The state in words, as the Mac's row shows it.
pub fn state_text(row: &PageRow) -> String {
    match row.state.as_str() {
        "downloading" => format!("Downloading {}%", percent(row.fraction)),
        "ready" => "Downloaded".into(),
        "failed" => "Failed".into(),
        _ => "Not downloaded".into(),
    }
}

/// "Size 630 MB", the size on disk once downloaded and the estimate before.
pub fn size_line(row: &PageRow) -> String {
    format!("Size {}", size_text(row.size_bytes))
}

/// The speed bars in words, "Speed 4 of 4", or "Speed not rated".
pub fn speed_text(row: &PageRow) -> String {
    match row.speed_level {
        Some(level) => format!("Speed {level} of 4"),
        None => "Speed not rated".into(),
    }
}

/// "Accuracy: en A, de A, hr C", the grades the row carries.
pub fn ratings_text(row: &PageRow) -> Option<String> {
    if row.ratings.is_empty() {
        return None;
    }
    Some(format!("Accuracy: {}", row.ratings.iter().map(|r| format!("{} {}", r.code, r.label)).collect::<Vec<_>>().join(", ")))
}

/// What the section says about where the models are: the server's computer, since a download is stored there.
pub fn computer_line(platform: Platform, place: &Place) -> String {
    match place {
        Place::ThisComputer => format!("Models run on and are stored on {}.", crate::onboarding_shell::computer(platform)),
        Place::Server(Some(name)) => format!("Models run on {name}, the computer this app is connected to. A download is stored there."),
        Place::Server(None) => "Models run on the server you connected to, which is another computer. A download is stored there.".into(),
    }
}

/// The name of the computer in a sentence.
fn computer_name(platform: Platform, place: &Place) -> String {
    match place {
        Place::ThisComputer => crate::onboarding_shell::computer(platform).into(),
        Place::Server(Some(name)) => name.clone(),
        Place::Server(None) => "the server you connected to".into(),
    }
}

/// The text when the server runs no on-device models.
pub fn unavailable_text(platform: Platform, place: &Place) -> String {
    format!("On-device models are not available on {}. Choose a speech server in Settings > Voice instead.", computer_name(platform, place))
}

/// The note under the groups of an older server.
pub const OLD_SERVER_NOTE: &str = "This server is older and lists fewer models. Update ironpet on it to see every model.";

/// The three groups of an older server's answer. Its rows are the ones `/v1/settings/speech-models` lists. Every one can be
/// downloaded. Only Whisper can be deleted, because the older remove route deletes every model for any other id.
pub fn legacy_page(state: &ModelsState) -> PageState {
    const STT: [&str; 3] = ["transcription", "whisper", "whisperLargeV3"];
    const TTS: [&str; 2] = ["speech", "supertonic"];
    let rows = |ids: &[&str]| -> Vec<PageRow> {
        ids.iter()
            .filter_map(|id| state.models.iter().find(|m| m.id == *id))
            .map(|m| {
                let mut actions = Vec::new();
                match m.state.as_str() {
                    "downloading" => actions.push("cancel".to_string()),
                    "failed" => actions.push("retry".to_string()),
                    "ready" => {
                        if m.id == "whisper" {
                            actions.push("delete".to_string());
                        }
                    }
                    _ => actions.push("download".to_string()),
                }
                PageRow {
                    id: m.id.clone(),
                    name: m.model_name.clone(),
                    detail: m.title.clone(),
                    size_bytes: if m.state == "ready" && m.bytes_on_disk > 0 { m.bytes_on_disk } else { m.estimated_bytes },
                    state: m.state.clone(),
                    fraction: m.fraction,
                    message: m.message.clone(),
                    in_use_text: None,
                    chosen: false,
                    actions: if state.supported { actions } else { Vec::new() },
                    memory_text: None,
                    speed_level: None,
                    ratings: Vec::new(),
                    delete_confirmation: None,
                }
            })
            .collect()
    };
    let group = |id: &str, title: &str, ids: &[&str]| PageGroup { id: id.into(), title: title.into(), in_use_text: None, footer: String::new(), use_tooltip: None, rows: rows(ids) };
    PageState {
        supported: state.supported,
        message: state.message.clone(),
        preparing: state.preparing,
        groups: vec![group("speechToText", "Speech to text", &STT), group("textToSpeech", "Text to speech", &TTS)].into_iter().filter(|g| !g.rows.is_empty()).collect(),
    }
}

/// The calls the page makes. `PagesHost` has them, and a test answers them without a host.
pub trait ModelsApi {
    fn page(&self) -> Result<PageState, ModelsError>;
    /// `verb` is `download`, `cancel`, `delete` or `use`.
    fn act(&self, verb: &str, id: &str) -> Result<PageState, ModelsError>;
    fn legacy_state(&self) -> Result<ModelsState, String>;
    fn legacy_download(&self, id: &str) -> Result<ModelsState, String>;
    fn legacy_cancel(&self) -> Result<ModelsState, String>;
    fn legacy_remove(&self, id: &str) -> Result<ModelsState, String>;
}

/// A delete waiting for the person's answer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeleteAsk {
    pub id: String,
    pub name: String,
    pub text: String,
}

#[derive(Debug, Clone, Default)]
pub struct ModelsPageModel {
    pub state: Option<PageState>,
    /// The server is older and the groups come from `/v1/settings/speech-models`.
    pub legacy: bool,
    /// The server runs no on-device models.
    pub unavailable: bool,
    pub error: Option<String>,
    pub confirm: Option<DeleteAsk>,
}

impl ModelsPageModel {
    pub fn load(&mut self, host: &(impl ModelsApi + ?Sized)) {
        match host.page() {
            Ok(state) => self.show(state, false),
            Err(ModelsError::OldServer) => match host.legacy_state() {
                Ok(old) => self.show_legacy(&old),
                Err(e) => self.error = Some(e),
            },
            Err(e) => self.fail(e),
        }
    }

    fn show(&mut self, state: PageState, legacy: bool) {
        self.state = Some(state);
        self.legacy = legacy;
        self.unavailable = false;
        self.error = None;
    }

    fn show_legacy(&mut self, old: &ModelsState) {
        self.show(legacy_page(old), true);
    }

    fn fail(&mut self, error: ModelsError) {
        match error {
            ModelsError::Unavailable => {
                self.state = None;
                self.unavailable = true;
                self.error = None;
            }
            ModelsError::OldServer => self.error = Some("The server does not know this page.".into()),
            ModelsError::Failed(message) => self.error = Some(message),
        }
    }

    fn take(&mut self, answer: Result<PageState, ModelsError>) {
        match answer {
            Ok(state) => self.show(state, false),
            Err(e) => self.fail(e),
        }
    }

    fn take_legacy(&mut self, answer: Result<ModelsState, String>) {
        match answer {
            Ok(old) => self.show_legacy(&old),
            Err(e) => self.error = Some(e),
        }
    }

    pub fn downloading(&self) -> bool {
        self.state.as_ref().is_some_and(PageState::downloading)
    }

    pub fn row(&self, id: &str) -> Option<&PageRow> {
        self.state.as_ref()?.groups.iter().flat_map(|g| &g.rows).find(|r| r.id == id)
    }

    /// Download, Retry, Cancel and Use. Delete goes through `ask_delete`. An older server cancels every download, since it has no
    /// per-model route.
    pub fn run(&mut self, host: &(impl ModelsApi + ?Sized), action: &RowAction, id: &str) {
        if *action == RowAction::Delete {
            return self.ask_delete(host, id);
        }
        if self.legacy {
            let answer = match action {
                RowAction::Download | RowAction::Retry => host.legacy_download(id),
                RowAction::Cancel => host.legacy_cancel(),
                // An older server has no choice to make here.
                _ => return,
            };
            return self.take_legacy(answer);
        }
        let answer = host.act(action.verb(), id);
        self.take(answer);
    }

    /// Delete: a model something uses asks first, and any other deletes at once.
    pub fn ask_delete(&mut self, host: &(impl ModelsApi + ?Sized), id: &str) {
        let Some(row) = self.row(id).cloned() else { return };
        if !row.actions.iter().any(|a| a == "delete") {
            return;
        }
        match row.delete_confirmation {
            Some(text) => self.confirm = Some(DeleteAsk { id: row.id, name: row.name, text }),
            None => self.delete(host, id),
        }
    }

    pub fn confirm_delete(&mut self, host: &(impl ModelsApi + ?Sized)) {
        if let Some(ask) = self.confirm.take() {
            self.delete(host, &ask.id);
        }
    }

    pub fn cancel_delete(&mut self) {
        self.confirm = None;
    }

    fn delete(&mut self, host: &(impl ModelsApi + ?Sized), id: &str) {
        if self.legacy {
            // The older remove route deletes every model for any id but Whisper, so only Whisper is ever sent.
            if id != "whisper" {
                return;
            }
            let answer = host.legacy_remove(id);
            return self.take_legacy(answer);
        }
        let answer = host.act("delete", id);
        self.take(answer);
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;

    use super::*;
    use crate::speech_models::ModelRow;

    fn row(id: &str, state: &str, actions: &[&str]) -> PageRow {
        PageRow {
            id: id.into(),
            name: id.into(),
            detail: String::new(),
            size_bytes: 630_000_000,
            state: state.into(),
            fraction: 0.425,
            message: None,
            in_use_text: None,
            chosen: false,
            actions: actions.iter().map(|a| a.to_string()).collect(),
            memory_text: None,
            speed_level: None,
            ratings: Vec::new(),
            delete_confirmation: None,
        }
    }

    /// What a Windows or Linux server answers, from `HostModelsJSONTests` in the Swift tests: the helper's four models.
    #[test]
    fn reads_the_models_of_a_windows_or_linux_server() {
        let state: PageState = serde_json::from_str(include_str!("../tests/fixtures/models_host.json")).unwrap();
        assert!(state.supported);
        let titles: Vec<&str> = state.groups.iter().map(|g| g.title.as_str()).collect();
        assert_eq!(titles, ["Speech to text", "Text to speech", "Speaker labels"]);
        let rows: Vec<&PageRow> = state.groups.iter().flat_map(|g| &g.rows).collect();
        let ids: Vec<&str> = rows.iter().map(|r| r.id.as_str()).collect();
        assert_eq!(ids, ["whisperSmall", "whisper", "supertonic", "speakers"]);
        assert_eq!(rows[0].name, "Whisper Small");
        assert!(rows[0].chosen && rows[0].state == "ready");
        assert_eq!(rows[1].state, "downloading");
        assert_eq!(rows[1].actions, ["cancel"]);
        assert_eq!(rows[3].actions, ["download"]);
        assert!(state.downloading(), "a running download makes the page read again");
        assert!(state.groups.iter().all(|g| !g.footer.contains("wake")), "the host footers do not name the wake word");
    }

    fn page(rows: Vec<PageRow>) -> PageState {
        PageState { supported: true, groups: vec![PageGroup { id: "speechToText".into(), title: "Speech to text".into(), in_use_text: None, footer: String::new(), use_tooltip: None, rows }], ..Default::default() }
    }

    #[derive(Default)]
    struct Fake {
        page: RefCell<Option<Result<PageState, ModelsError>>>,
        legacy: RefCell<Option<Result<ModelsState, String>>>,
        calls: RefCell<Vec<String>>,
    }

    impl Fake {
        fn page_answer(&self) -> Result<PageState, ModelsError> {
            self.page.borrow().clone().unwrap_or(Err(ModelsError::OldServer))
        }
        fn legacy_answer(&self) -> Result<ModelsState, String> {
            self.legacy.borrow().clone().unwrap_or(Err("no".into()))
        }
    }

    impl ModelsApi for Fake {
        fn page(&self) -> Result<PageState, ModelsError> {
            self.calls.borrow_mut().push("page".into());
            self.page_answer()
        }
        fn act(&self, verb: &str, id: &str) -> Result<PageState, ModelsError> {
            self.calls.borrow_mut().push(format!("{verb} {id}"));
            self.page_answer()
        }
        fn legacy_state(&self) -> Result<ModelsState, String> {
            self.calls.borrow_mut().push("legacy".into());
            self.legacy_answer()
        }
        fn legacy_download(&self, id: &str) -> Result<ModelsState, String> {
            self.calls.borrow_mut().push(format!("legacy download {id}"));
            self.legacy_answer()
        }
        fn legacy_cancel(&self) -> Result<ModelsState, String> {
            self.calls.borrow_mut().push("legacy cancel".into());
            self.legacy_answer()
        }
        fn legacy_remove(&self, id: &str) -> Result<ModelsState, String> {
            self.calls.borrow_mut().push(format!("legacy remove {id}"));
            self.legacy_answer()
        }
    }

    fn old_row(id: &str, state: &str) -> ModelRow {
        ModelRow { id: id.into(), title: "Speech to text, optional".into(), model_name: id.into(), state: state.into(), fraction: 0.5, message: None, bytes_on_disk: 0, estimated_bytes: 632_000_000, required: false }
    }

    fn old_state(models: Vec<ModelRow>) -> ModelsState {
        ModelsState { supported: true, models, ..Default::default() }
    }

    #[test]
    fn the_hosts_answer_decodes_into_groups_rows_and_ratings() {
        let state: PageState = serde_json::from_value(serde_json::json!({
            "supported": true, "message": null, "preparing": false,
            "groups": [{"id": "speechToText", "title": "Speech to text", "in_use_text": "In use: the speech server at http://x", "footer": "Footer",
                "rows": [{"id": "whisper", "name": "Whisper Large v3 Turbo", "detail": "Hears 99 languages.", "size_bytes": 632000000, "state": "ready",
                    "fraction": 0, "message": null, "runs_on": "Runs on this Mac", "in_use_text": null, "chosen": false, "actions": ["use", "delete"],
                    "memory_text": "not rated", "speed_level": null, "ratings": [{"code": "en", "label": "B"}], "delete_confirmation": null}]}]
        }))
        .unwrap();
        let group = &state.groups[0];
        assert_eq!(group.in_use_text.as_deref(), Some("In use: the speech server at http://x"));
        let row = &group.rows[0];
        assert_eq!(row.name, "Whisper Large v3 Turbo");
        assert_eq!(size_line(row), "Size 632 MB");
        assert_eq!(speed_text(row), "Speed not rated");
        assert_eq!(ratings_text(row).as_deref(), Some("Accuracy: en B"));
        assert_eq!(row_actions(row), [RowAction::Use, RowAction::Delete]);
        assert_eq!(state_text(row), "Downloaded");
    }

    #[test]
    fn the_actions_follow_the_state() {
        assert_eq!(row_actions(&row("a", "notDownloaded", &["download"])), [RowAction::Download]);
        let downloading = row_actions(&row("a", "downloading", &["cancel"]));
        assert_eq!(downloading, [RowAction::Cancel]);
        assert_eq!(state_text(&row("a", "downloading", &["cancel"])), "Downloading 43%");
        assert_eq!(row_actions(&row("a", "failed", &["retry"])), [RowAction::Retry]);
        assert_eq!(row_actions(&row("a", "ready", &["bogus", "delete"])), [RowAction::Delete], "an unknown action is left out");
    }

    /// Every action is an icon button with a tooltip. The progress is in the status text, so neither the tooltip nor the label has a
    /// percent. Use says what it is for in its group.
    #[test]
    fn every_action_is_an_icon_button_with_a_tooltip_and_no_percent() {
        let expected = [
            (RowAction::Download, "icons/download.svg", "Download"),
            (RowAction::Cancel, "icons/square.svg", "Cancel download"),
            (RowAction::Retry, "icons/refresh.svg", "Retry"),
            (RowAction::Use, "icons/check-circle.svg", "Use"),
            (RowAction::Delete, "icons/trash.svg", "Delete"),
        ];
        for (action, icon, tip) in expected {
            assert_eq!(action.icon(), Some(icon));
            assert_eq!(action.tooltip().as_deref(), Some(tip));
            assert!(!action.label().contains('%') && !tip.contains('%'));
        }
        let mut downloading = row("a", "downloading", &["cancel"]);
        downloading.fraction = 0.63;
        assert_eq!(state_text(&downloading), "Downloading 63%");
    }

    #[test]
    fn the_use_tooltip_says_what_the_model_is_used_for() {
        let group = |id: &str, tip: Option<&str>| PageGroup {
            id: id.into(),
            title: String::new(),
            in_use_text: None,
            footer: String::new(),
            use_tooltip: tip.map(str::to_string),
            rows: vec![],
        };
        let stt = group("speechToText", None);
        let tts = group("textToSpeech", None);
        let mac = "Use for dictation, voice notes, voice mode and meetings";
        assert_eq!(stt.use_tooltip(Platform::Mac, &Place::ThisComputer), mac);
        assert_eq!(tts.use_tooltip(Platform::Mac, &Place::ThisComputer), "Use for spoken replies");
        // A Windows or Linux server also serves the desktop agent.
        let agent = "Use for dictation, voice notes, voice mode, meetings and the desktop agent";
        assert_eq!(stt.use_tooltip(Platform::Windows, &Place::ThisComputer), agent);
        assert_eq!(stt.use_tooltip(Platform::Linux, &Place::ThisComputer), agent);
        assert_eq!(tts.use_tooltip(Platform::Windows, &Place::ThisComputer), "Use for spoken replies");
        // The host knows its own platform and says so.
        let said = group("speechToText", Some(agent));
        assert_eq!(said.use_tooltip(Platform::Mac, &Place::Server(None)), agent);
        assert_eq!(stt.use_tooltip(Platform::Windows, &Place::Server(Some("Mini".into()))), mac, "another computer's platform is not this one's");
        // It parses from the page the host sends.
        let page: PageState = serde_json::from_str(r#"{"supported":true,"groups":[{"id":"speechToText","title":"Speech to text","use_tooltip":"Use for x","rows":[]}]}"#).unwrap();
        assert_eq!(page.groups[0].use_tooltip.as_deref(), Some("Use for x"));
    }

    #[test]
    fn a_failed_row_gives_the_reason_and_retry() {
        let mut failed = row("a", "failed", &["retry"]);
        failed.message = Some("No space left".into());
        assert_eq!(state_text(&failed), "Failed");
        assert_eq!(failed.message.as_deref(), Some("No space left"));
        assert_eq!(row_actions(&failed)[0].label(), "Retry");
    }

    #[test]
    fn a_row_in_use_asks_with_the_macs_text_and_a_row_without_uses_deletes_at_once() {
        let fake = Fake::default();
        let mut used = row("transcription", "ready", &["delete"]);
        used.delete_confirmation = Some("Parakeet Ultra is used for wake word. Deleting it turns these off until you download it again. Delete it?".into());
        let free = row("whisper", "ready", &["use", "delete"]);
        *fake.page.borrow_mut() = Some(Ok(page(vec![used.clone(), free.clone()])));
        let mut model = ModelsPageModel { state: Some(page(vec![used, free])), ..Default::default() };
        model.ask_delete(&fake, "transcription");
        assert_eq!(model.confirm.as_ref().unwrap().text, "Parakeet Ultra is used for wake word. Deleting it turns these off until you download it again. Delete it?");
        assert!(fake.calls.borrow().is_empty(), "nothing is deleted before the answer");
        model.cancel_delete();
        assert!(model.confirm.is_none());
        model.ask_delete(&fake, "whisper");
        assert_eq!(*fake.calls.borrow(), ["delete whisper"]);
        model.ask_delete(&fake, "transcription");
        model.confirm_delete(&fake);
        assert_eq!(*fake.calls.borrow(), ["delete whisper", "delete transcription"]);
    }

    #[test]
    fn a_row_without_a_delete_action_is_never_deleted() {
        let fake = Fake::default();
        let mut model = ModelsPageModel { state: Some(page(vec![row("a", "notDownloaded", &["download"])])), ..Default::default() };
        model.ask_delete(&fake, "a");
        assert!(fake.calls.borrow().is_empty());
    }

    #[test]
    fn download_cancel_and_use_call_the_route_for_that_id() {
        let fake = Fake::default();
        *fake.page.borrow_mut() = Some(Ok(page(vec![row("whisperLargeV3", "downloading", &["cancel"])])));
        let mut model = ModelsPageModel::default();
        model.run(&fake, &RowAction::Download, "whisperLargeV3");
        assert!(model.downloading());
        model.run(&fake, &RowAction::Cancel, "whisperLargeV3");
        model.run(&fake, &RowAction::Use, "whisper");
        assert_eq!(*fake.calls.borrow(), ["download whisperLargeV3", "cancel whisperLargeV3", "use whisper"]);
    }

    #[test]
    fn the_computer_line_names_the_computer() {
        assert_eq!(computer_line(Platform::Mac, &Place::ThisComputer), "Models run on and are stored on this Mac.");
        assert_eq!(computer_line(Platform::Windows, &Place::ThisComputer), "Models run on and are stored on this PC.");
        assert_eq!(
            computer_line(Platform::Windows, &Place::of(false, "studio")),
            "Models run on studio, the computer this app is connected to. A download is stored there."
        );
        let unnamed = computer_line(Platform::Mac, &Place::of(false, "http://10.0.0.5:7777"));
        assert!(unnamed.contains("another computer") && unnamed.contains("stored there"), "{unnamed}");
    }

    #[test]
    fn a_server_without_models_says_so_and_points_to_voice() {
        let fake = Fake::default();
        *fake.page.borrow_mut() = Some(Err(ModelsError::Unavailable));
        let mut model = ModelsPageModel::default();
        model.load(&fake);
        assert!(model.unavailable && model.state.is_none() && model.error.is_none());
        let text = unavailable_text(Platform::Windows, &Place::of(false, "studio"));
        assert_eq!(text, "On-device models are not available on studio. Choose a speech server in Settings > Voice instead.");
        assert!(unavailable_text(Platform::Windows, &Place::ThisComputer).contains("not available on this PC"));
        assert!(unavailable_text(Platform::Mac, &Place::Server(None)).contains("the server you connected to"));
    }

    #[test]
    fn an_older_server_falls_back_to_the_speech_models_route() {
        let fake = Fake::default();
        *fake.legacy.borrow_mut() = Some(Ok(old_state(vec![old_row("transcription", "ready"), old_row("speech", "notDownloaded"), old_row("whisper", "failed")])));
        let mut model = ModelsPageModel::default();
        model.load(&fake);
        assert!(model.legacy && !model.unavailable);
        let state = model.state.as_ref().unwrap();
        assert_eq!(state.groups.iter().map(|g| g.title.as_str()).collect::<Vec<_>>(), ["Speech to text", "Text to speech"]);
        assert_eq!(model.row("speech").unwrap().actions, ["download"]);
        assert_eq!(model.row("whisper").unwrap().actions, ["retry"]);
    }

    #[test]
    fn the_fallback_offers_delete_only_for_whisper_and_never_sends_another_id() {
        let fake = Fake::default();
        *fake.legacy.borrow_mut() = Some(Ok(old_state(vec![old_row("transcription", "ready"), old_row("speech", "ready"), old_row("whisper", "ready")])));
        let mut model = ModelsPageModel::default();
        model.load(&fake);
        let with_delete: Vec<_> = model.state.as_ref().unwrap().groups.iter().flat_map(|g| &g.rows).filter(|r| r.actions.iter().any(|a| a == "delete")).map(|r| r.id.as_str()).collect();
        assert_eq!(with_delete, ["whisper"]);
        model.delete(&fake, "transcription");
        model.ask_delete(&fake, "speech");
        assert!(!fake.calls.borrow().iter().any(|c| c.starts_with("legacy remove")), "{:?}", fake.calls.borrow());
        model.ask_delete(&fake, "whisper");
        assert_eq!(fake.calls.borrow().last().map(String::as_str), Some("legacy remove whisper"));
    }

    #[test]
    fn the_fallback_downloads_one_model_and_cancels_through_the_old_route() {
        let fake = Fake::default();
        *fake.legacy.borrow_mut() = Some(Ok(old_state(vec![old_row("whisper", "downloading")])));
        let mut model = ModelsPageModel::default();
        model.load(&fake);
        assert_eq!(model.row("whisper").unwrap().actions, ["cancel"]);
        model.run(&fake, &RowAction::Download, "whisper");
        model.run(&fake, &RowAction::Cancel, "whisper");
        assert_eq!(*fake.calls.borrow(), ["page", "legacy", "legacy download whisper", "legacy cancel"]);
    }

    #[test]
    fn a_failure_keeps_the_page_and_shows_the_message() {
        let fake = Fake::default();
        *fake.page.borrow_mut() = Some(Ok(page(vec![row("a", "notDownloaded", &["download"])])));
        let mut model = ModelsPageModel::default();
        model.load(&fake);
        *fake.page.borrow_mut() = Some(Err(ModelsError::Failed("The host is busy.".into())));
        model.run(&fake, &RowAction::Download, "a");
        assert_eq!(model.error.as_deref(), Some("The host is busy."));
        assert!(model.state.is_some());
    }

    #[test]
    fn use_reads_the_settings_again_so_the_voice_select_shows_the_choice() {
        use crate::pages::{fake::FakePages, PagesModel};
        let host = FakePages::new();
        *host.settings.borrow_mut() = serde_json::json!({"voice": {"transcriptionModel": "parakeet-ultra"}});
        let mut pages = PagesModel::new();
        pages.form.load(&host);
        assert_eq!(pages.form.text("voice.transcriptionModel"), Some("parakeet-ultra"));
        *host.settings.borrow_mut() = serde_json::json!({"voice": {"transcriptionModel": "whisper-large-v3"}});
        pages.models_run(&host, &RowAction::Use, "whisperLargeV3");
        assert_eq!(pages.form.text("voice.transcriptionModel"), Some("whisper-large-v3"));
        // Another button does not read the settings again.
        *host.settings.borrow_mut() = serde_json::json!({"voice": {"transcriptionModel": "whisper-turbo"}});
        pages.models_run(&host, &RowAction::Download, "whisper");
        assert_eq!(pages.form.text("voice.transcriptionModel"), Some("whisper-large-v3"));
    }
}
