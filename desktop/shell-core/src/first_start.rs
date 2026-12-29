//! The first start of the desktop app: whether it asks where IronPet runs, and what the question shows. No GUI code.
//!
//! A new install asks before anything starts. "Run IronPet on this computer" starts the server that comes with the app. "Connect to my
//! server" pairs with a server found on the network (an Allow on a computer already connected to it), or with a pairing link. An
//! existing install never sees the question: an update keeps its setup.

use std::time::Duration;

use crate::ask_pairing::AskError;
use crate::desktop_settings::DesktopSettings;
use crate::discovery::{BrowseEvent, FoundList, FoundServer};

/// How long the screen says it is looking before it says nothing was found.
pub const SEARCH_TIME: Duration = Duration::from_secs(5);

/// Whether the app asks where IronPet runs. Only a new install does: no pairing file, the first-run steps never finished, no saved
/// choice, no `ironpet.db` in the data folder (the Swift app's data on a Mac makes the take-over screen come first), and no link given
/// at start. An app with no server program cannot run IronPet itself, so it keeps its Connect window.
pub fn should_ask(pairing_file_exists: bool, settings: &DesktopSettings, data_folder_has_db: bool, start_link_given: bool, has_server: bool) -> bool {
    has_server && !pairing_file_exists && !settings.onboarding_done && settings.server_choice.is_none() && !data_folder_has_db && !start_link_given
}

/// `should_ask` for this computer's files.
pub fn ask_at_start(start_link_given: bool) -> bool {
    let Some(pairing_file) = crate::pairing::PairingStore::default_path() else { return false };
    let settings = crate::desktop_settings::SettingsStore::new(pairing_file.with_file_name("desktop-settings.json")).load();
    let has_db = crate::bundled_server::data_folder().is_some_and(|folder| folder.join("ironpet.db").exists());
    should_ask(pairing_file.exists(), &settings, has_db, start_link_given, crate::local_server::local().has_server())
}

/// What Continue would do.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Choice {
    /// Run IronPet on this computer.
    Local,
    /// Connect to a server found on the network.
    Connect,
}

/// What the screen shows under "Connect to my server" about the search.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Search {
    /// Nothing found yet, and the search is young.
    Searching,
    /// Nothing found after `SEARCH_TIME`.
    NoneFound,
    /// At least one server is listed.
    Found,
}

/// The part of the screen the person is in.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Stage {
    /// The two cards.
    Choose,
    /// The request is with the server. `digits` are the six digits once the server holds it.
    Waiting { server: FoundServer, digits: Option<String> },
    /// The request did not work. The screen says which reason and offers three ways on.
    Failed { server: FoundServer, reason: AskError },
    /// The field for a pairing link. `busy` while the connection is made.
    Link { busy: bool, note: Option<String> },
    /// The local server is starting.
    StartingLocal,
}

/// What the app does after a press. The model changes only its own state. The window runs the work and reports back.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Action {
    Nothing,
    /// Save the choice "local", start the server of the app, and open the first-run steps.
    StartLocal,
    /// Ask this server to show an Allow request.
    Ask(FoundServer),
    /// Connect with this pairing link.
    UseLink(String),
}

#[derive(Debug, Clone)]
pub struct ChoiceModel {
    found: FoundList,
    /// The person's pick. `None` follows the suggestion.
    pick: Option<Pick>,
    elapsed: Duration,
    stage: Stage,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Pick {
    Local,
    /// Connect to the found server with this key.
    Server(String),
    /// Connect, with no server picked yet.
    Connect,
}

impl Default for ChoiceModel {
    fn default() -> Self {
        Self::new()
    }
}

impl ChoiceModel {
    pub fn new() -> Self {
        Self { found: FoundList::default(), pick: None, elapsed: Duration::ZERO, stage: Stage::Choose }
    }

    pub fn stage(&self) -> &Stage {
        &self.stage
    }

    pub fn found(&self) -> &[FoundServer] {
        self.found.servers()
    }

    /// Takes what the browse reported. A server that went away while it was picked leaves the pick on "connect".
    pub fn apply(&mut self, events: impl IntoIterator<Item = BrowseEvent>) {
        for event in events {
            self.found.apply(event);
        }
        if let Some(Pick::Server(key)) = &self.pick {
            if self.found.find(key).is_none() {
                self.pick = Some(Pick::Connect);
            }
        }
    }

    /// The time since the screen opened.
    pub fn set_elapsed(&mut self, elapsed: Duration) {
        self.elapsed = elapsed;
    }

    pub fn search(&self) -> Search {
        if !self.found.is_empty() {
            Search::Found
        } else if self.elapsed < SEARCH_TIME {
            Search::Searching
        } else {
            Search::NoneFound
        }
    }

    /// What the screen suggests: connect when a server is found, else run here.
    pub fn suggestion(&self) -> Choice {
        if self.found.is_empty() { Choice::Local } else { Choice::Connect }
    }

    /// What Continue does now: the person's pick, or the suggestion.
    pub fn choice(&self) -> Choice {
        match &self.pick {
            Some(Pick::Local) => Choice::Local,
            Some(Pick::Server(_) | Pick::Connect) => Choice::Connect,
            None => self.suggestion(),
        }
    }

    /// The server Continue would ask: the one picked, else the first found. `None` when the choice is local or nothing is found.
    pub fn selected_server(&self) -> Option<&FoundServer> {
        if self.choice() != Choice::Connect {
            return None;
        }
        match &self.pick {
            Some(Pick::Server(key)) => self.found.find(key),
            _ => self.found.servers().first(),
        }
    }

    pub fn pick_local(&mut self) {
        self.pick = Some(Pick::Local);
    }

    pub fn pick_connect(&mut self) {
        if !matches!(self.pick, Some(Pick::Server(_))) {
            self.pick = Some(Pick::Connect);
        }
    }

    /// A click on a found server picks it, and so picks "connect".
    pub fn pick_server(&mut self, key: &str) {
        if self.found.find(key).is_some() {
            self.pick = Some(Pick::Server(key.to_string()));
        }
    }

    /// Whether Continue can do something: a local run always, a connection only with a server to ask.
    pub fn can_continue(&self) -> bool {
        matches!(self.stage, Stage::Choose) && (self.choice() == Choice::Local || self.selected_server().is_some())
    }

    /// Continue. The local choice returns `StartLocal` and only that choice does. A connection returns `Ask` and starts no server.
    pub fn continue_pressed(&mut self) -> Action {
        if !self.can_continue() {
            return Action::Nothing;
        }
        match self.selected_server().cloned() {
            None => {
                self.stage = Stage::StartingLocal;
                Action::StartLocal
            }
            Some(server) => {
                self.stage = Stage::Waiting { server: server.clone(), digits: None };
                Action::Ask(server)
            }
        }
    }

    /// The server holds the request and shows these six digits.
    pub fn digits(&mut self, digits: String) {
        if let Stage::Waiting { digits: slot, .. } = &mut self.stage {
            *slot = Some(digits);
        }
    }

    /// Cancel while waiting: back to the two cards.
    pub fn cancel(&mut self) {
        if matches!(self.stage, Stage::Waiting { .. }) {
            self.stage = Stage::Choose;
        }
    }

    /// The ask ended without a pairing. A cancel goes back to the cards, every other reason is shown.
    pub fn ask_failed(&mut self, reason: AskError) {
        let Stage::Waiting { server, .. } = &self.stage else { return };
        self.stage = if reason == AskError::Cancelled { Stage::Choose } else { Stage::Failed { server: server.clone(), reason } };
    }

    /// Try again after a failure: asks the same server once more.
    pub fn try_again(&mut self) -> Action {
        let Stage::Failed { server, .. } = &self.stage else { return Action::Nothing };
        let server = server.clone();
        self.stage = Stage::Waiting { server: server.clone(), digits: None };
        Action::Ask(server)
    }

    /// "Use a pairing link", from the cards or after a failure.
    pub fn open_link(&mut self) {
        if matches!(self.stage, Stage::Choose | Stage::Failed { .. }) {
            self.stage = Stage::Link { busy: false, note: None };
        }
    }

    /// Connect with the typed link.
    pub fn submit_link(&mut self, text: &str) -> Action {
        let Stage::Link { busy: false, .. } = self.stage else { return Action::Nothing };
        let text = text.trim();
        if text.is_empty() {
            return Action::Nothing;
        }
        self.stage = Stage::Link { busy: true, note: None };
        Action::UseLink(text.to_string())
    }

    pub fn link_failed(&mut self, note: String) {
        if matches!(self.stage, Stage::Link { .. }) {
            self.stage = Stage::Link { busy: false, note: Some(note) };
        }
    }

    /// Back to the two cards, from the link field or a failure.
    pub fn back(&mut self) {
        if matches!(self.stage, Stage::Link { busy: false, .. } | Stage::Failed { .. }) {
            self.stage = Stage::Choose;
        }
    }

    /// "Run IronPet on this computer" from a failure or the link field: the same as picking it and pressing Continue.
    pub fn run_here(&mut self) -> Action {
        if matches!(self.stage, Stage::Failed { .. } | Stage::Link { busy: false, .. }) {
            self.stage = Stage::Choose;
            self.pick = Some(Pick::Local);
            return self.continue_pressed();
        }
        Action::Nothing
    }

    /// The local start did not finish with the app open: the person is back at the cards.
    pub fn local_failed(&mut self) {
        if matches!(self.stage, Stage::StartingLocal) {
            self.stage = Stage::Choose;
        }
    }
}

/// The pairing link path: pairs with the server of `link` through `server::switch_server`, which checks the new token before it saves
/// the pairing in `store`. No server of this app has started, so nothing is stopped.
pub fn use_link(link: &str, device_name: &str, store: &crate::pairing::PairingStore) -> Result<crate::pairing::Pairing, String> {
    crate::server::switch_server(link, device_name, store, Duration::from_secs(1), || {}, || {}).map(|switched| switched.pairing).map_err(|e| e.to_string())
}

/// The line under "Run IronPet on this computer" in Settings, Devices, Server.
pub fn run_here_detail(server: &str) -> String {
    format!("This computer starts its own IronPet. Your chats stay on {server}.")
}

/// "123 456" from six digits.
pub fn spaced(digits: &str) -> String {
    if digits.len() == 6 { format!("{} {}", &digits[..3], &digits[3..]) } else { digits.to_string() }
}

/// What the screen says while the request is with `server`.
pub fn waiting_text(server: &str, digits: Option<&str>) -> String {
    match digits {
        Some(digits) => format!("Waiting for {server}. On a computer connected to {server}, press Allow if it shows the code {}.", spaced(digits)),
        None => format!("Asking {server}\u{2026}"),
    }
}

/// What the screen says when the request did not work.
pub fn failure_text(server: &str, reason: &AskError) -> String {
    match reason {
        AskError::Denied => format!("{server} did not allow this computer."),
        AskError::Expired => "Nobody allowed this computer within two minutes.".to_string(),
        AskError::Busy => format!("{server} is waiting for another approval. Try again in a minute."),
        AskError::OldServer => {
            format!("{server} runs an older IronPet that cannot approve a computer this way. Use a pairing link, or update IronPet there.")
        }
        AskError::Unreachable(detail) => format!("This computer could not reach {server}. {detail}"),
        AskError::Cancelled => String::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn found(name: &str, node: &str, address: &str) -> FoundServer {
        FoundServer { key: format!("{name}._ironpet._tcp.local."), name: name.into(), node_id: Some(node.into()), base_url: format!("https://{address}:47382") }
    }

    fn studio() -> FoundServer {
        found("Studio", "n-1", "192.0.2.10")
    }

    #[test]
    fn only_a_new_install_asks() {
        let new = DesktopSettings::default();
        assert!(should_ask(false, &new, false, false, true));
        assert!(!should_ask(true, &new, false, false, true), "a pairing file");
        assert!(!should_ask(false, &DesktopSettings { onboarding_done: true, ..DesktopSettings::default() }, false, false, true), "the first run was finished");
        let chose = DesktopSettings { server_choice: Some(crate::desktop_settings::ServerChoice::Remote), ..DesktopSettings::default() };
        assert!(!should_ask(false, &chose, false, false, true), "a saved choice");
        assert!(!should_ask(false, &new, true, false, true), "an ironpet.db in the data folder, also the Swift app's");
        assert!(!should_ask(false, &new, false, true, true), "a link given at start");
        assert!(!should_ask(false, &new, false, false, false), "no server program to run");
    }

    #[test]
    fn with_no_server_found_the_screen_suggests_this_computer_and_continue_starts_it() {
        let mut model = ChoiceModel::new();
        assert_eq!(model.suggestion(), Choice::Local);
        assert_eq!(model.choice(), Choice::Local);
        assert_eq!(model.search(), Search::Searching);
        model.set_elapsed(Duration::from_secs(6));
        assert_eq!(model.search(), Search::NoneFound);
        assert!(model.can_continue());
        assert_eq!(model.continue_pressed(), Action::StartLocal);
        assert_eq!(model.stage(), &Stage::StartingLocal);
    }

    #[test]
    fn a_found_server_is_named_and_suggested_and_continue_asks_it() {
        let mut model = ChoiceModel::new();
        model.apply([BrowseEvent::Found(studio())]);
        assert_eq!(model.search(), Search::Found);
        assert_eq!(model.suggestion(), Choice::Connect);
        assert_eq!(model.found()[0].name, "Studio");
        assert_eq!(model.selected_server().map(|s| s.name.as_str()), Some("Studio"));
        assert_eq!(model.continue_pressed(), Action::Ask(studio()));
        assert!(matches!(model.stage(), Stage::Waiting { digits: None, .. }));
    }

    #[test]
    fn the_connect_path_never_asks_for_the_local_start() {
        let mut model = ChoiceModel::new();
        model.apply([BrowseEvent::Found(studio())]);
        let mut actions = vec![model.continue_pressed()];
        model.digits("123456".into());
        model.ask_failed(AskError::Denied);
        actions.push(model.try_again());
        model.ask_failed(AskError::Expired);
        model.open_link();
        actions.push(model.submit_link("ironpet://pair?u=https%3A%2F%2F192.0.2.10%3A47382&c=abc"));
        assert!(!actions.contains(&Action::StartLocal), "{actions:?}");
        // The person's pick of the local card is the one way to the local start.
        let mut model = ChoiceModel::new();
        model.apply([BrowseEvent::Found(studio())]);
        model.pick_local();
        assert_eq!(model.continue_pressed(), Action::StartLocal);
    }

    #[test]
    fn a_pick_beats_the_suggestion_and_a_vanished_server_drops_its_pick() {
        let mut model = ChoiceModel::new();
        let office = found("Office", "n-2", "192.0.2.20");
        model.apply([BrowseEvent::Found(studio()), BrowseEvent::Found(office.clone())]);
        model.pick_server(&office.key);
        assert_eq!(model.selected_server(), Some(&office));
        model.apply([BrowseEvent::Gone(office.key.clone())]);
        assert_eq!(model.choice(), Choice::Connect);
        assert_eq!(model.selected_server().map(|s| s.name.as_str()), Some("Studio"));
        model.pick_local();
        assert_eq!(model.choice(), Choice::Local);
        assert!(model.selected_server().is_none());
    }

    #[test]
    fn choosing_connect_with_nothing_found_waits_for_a_server_or_a_link() {
        let mut model = ChoiceModel::new();
        model.pick_connect();
        assert_eq!(model.choice(), Choice::Connect);
        assert!(!model.can_continue());
        assert_eq!(model.continue_pressed(), Action::Nothing);
        model.apply([BrowseEvent::Found(studio())]);
        assert!(model.can_continue());
    }

    #[test]
    fn each_failure_is_named_and_offers_try_again_a_link_and_this_computer() {
        for (reason, text) in [
            (AskError::Denied, "Studio did not allow this computer."),
            (AskError::Expired, "Nobody allowed this computer within two minutes."),
            (AskError::Busy, "Studio is waiting for another approval. Try again in a minute."),
            (AskError::OldServer, "Studio runs an older IronPet that cannot approve a computer this way. Use a pairing link, or update IronPet there."),
        ] {
            let mut model = ChoiceModel::new();
            model.apply([BrowseEvent::Found(studio())]);
            model.continue_pressed();
            model.ask_failed(reason.clone());
            assert_eq!(model.stage(), &Stage::Failed { server: studio(), reason: reason.clone() });
            assert_eq!(failure_text("Studio", &reason), text);
            // Try again asks the same server.
            let mut again = model.clone();
            assert_eq!(again.try_again(), Action::Ask(studio()));
            // The link field opens.
            let mut link = model.clone();
            link.open_link();
            assert_eq!(link.stage(), &Stage::Link { busy: false, note: None });
            // This computer starts the local server.
            assert_eq!(model.run_here(), Action::StartLocal);
        }
        assert!(failure_text("Studio", &AskError::Unreachable("Connection refused.".into())).contains("Connection refused."));
    }

    #[test]
    fn the_waiting_text_names_the_server_and_spaces_the_digits() {
        assert_eq!(waiting_text("Studio", Some("123456")), "Waiting for Studio. On a computer connected to Studio, press Allow if it shows the code 123 456.");
        let mut model = ChoiceModel::new();
        model.apply([BrowseEvent::Found(studio())]);
        model.continue_pressed();
        model.digits("506943".into());
        assert_eq!(model.stage(), &Stage::Waiting { server: studio(), digits: Some("506943".into()) });
    }

    #[test]
    fn cancel_goes_back_to_the_cards_and_a_cancelled_ask_is_not_shown_as_a_failure() {
        let mut model = ChoiceModel::new();
        model.apply([BrowseEvent::Found(studio())]);
        model.continue_pressed();
        model.cancel();
        assert_eq!(model.stage(), &Stage::Choose);
        model.continue_pressed();
        model.ask_failed(AskError::Cancelled);
        assert_eq!(model.stage(), &Stage::Choose);
    }

    #[test]
    fn a_pairing_link_goes_out_once_and_a_failure_reopens_the_field_with_its_note() {
        let mut model = ChoiceModel::new();
        model.open_link();
        assert_eq!(model.submit_link("   "), Action::Nothing);
        assert_eq!(model.submit_link(" ironpet://pair?u=a&c=b "), Action::UseLink("ironpet://pair?u=a&c=b".into()));
        assert_eq!(model.submit_link("again"), Action::Nothing, "busy");
        model.link_failed("That is not a pairing link.".into());
        assert_eq!(model.stage(), &Stage::Link { busy: false, note: Some("That is not a pairing link.".into()) });
        model.back();
        assert_eq!(model.stage(), &Stage::Choose);
    }

    #[test]
    fn the_link_path_pairs_through_switch_server_and_saves_the_pairing() {
        use crate::client::fake::serve;
        let fake = serve(vec![
            (202, r#"{"pairing_id":"p1","secret":"s3cret-value","expires_in":60}"#),
            (200, r#"{"status":"allowed","token":"tok-link-123","device_id":"dev_1","node_id":null,"name":"Studio"}"#),
            (200, r#"{"id":"dev_1"}"#),
        ]);
        let dir = tempfile::tempdir().unwrap();
        let store = crate::pairing::PairingStore::with_store(dir.path().join("pairing.json"), Box::new(crate::secret::MemoryStore::new()));
        let pairing = use_link(&format!("ironpet://pair?u={}&c=123456", fake.url), "Office PC", &store).unwrap();
        assert_eq!(pairing.token, "tok-link-123");
        assert_eq!(store.load().unwrap(), Some(pairing));
        let failed = use_link("not a link", "Office PC", &store).unwrap_err();
        assert!(failed.contains("not a pairing link"), "{failed}");
    }

    #[test]
    fn a_failed_local_start_returns_to_the_cards() {
        let mut model = ChoiceModel::new();
        model.continue_pressed();
        model.local_failed();
        assert_eq!(model.stage(), &Stage::Choose);
    }
}
