//! Which screen the main window shows, and whether its sidebar is collapsed. No GUI code, so a test can drive it.

use std::sync::Arc;

use crate::browse::Kind;
use crate::desktop_settings::SettingsStore;
use crate::menu::MenuAction;
use crate::notify::Target;

/// An entry of the sidebar.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum NavItem {
    Chat,
    Agents,
    Alerts,
    Notifications,
    Tasks,
    Transcripts,
    Memory,
    Screen,
    Actions,
    Timeline,
    Dashboards,
    Automations,
    Settings,
}

/// What the content area of the main window draws.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Screen {
    Chat,
    Tasks,
    Automations,
    Timeline,
    Dashboards,
    /// The pet's tricks.
    Actions,
    /// What screen capture stored on the host.
    Captures,
    /// Every bubble the pet showed, with its full text and links.
    Notifications,
    /// One of the read-only lists: Alerts, Agents, Memory or Transcripts.
    Browse(Kind),
    Settings,
    /// The first-run screens. They replace the sidebar and every item until they are finished.
    Onboarding,
}

impl NavItem {
    /// The entries above the divider, in the Mac's order. Timeline joins them when the journal is on (see `items`). Settings sits alone
    /// at the bottom.
    pub const MAIN: [NavItem; 10] = [
        NavItem::Chat,
        NavItem::Agents,
        NavItem::Alerts,
        NavItem::Notifications,
        NavItem::Tasks,
        NavItem::Transcripts,
        NavItem::Screen,
        NavItem::Actions,
        NavItem::Automations,
        NavItem::Memory,
    ];

    /// The entries to list now: `MAIN`, with Timeline after Memory only while the journal is on, as the Mac lists it.
    pub fn items(journal: bool) -> Vec<NavItem> {
        let mut items = Vec::with_capacity(Self::MAIN.len() + 1);
        for item in Self::MAIN {
            items.push(item);
            if item == NavItem::Memory && journal {
                items.push(NavItem::Timeline);
            }
        }
        items
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Chat => "Chat",
            Self::Agents => "Agents",
            Self::Alerts => "Alerts",
            Self::Notifications => "Notifications",
            Self::Transcripts => "Transcripts",
            Self::Memory => "Memory",
            Self::Screen => "Screen",
            Self::Actions => "Actions",
            Self::Timeline => "Timeline",
            Self::Dashboards => "Dashboards",
            Self::Tasks => "Inbox",
            Self::Automations => "Automations",
            Self::Settings => "Settings",
        }
    }

    pub fn screen(self) -> Screen {
        match self {
            Self::Chat => Screen::Chat,
            Self::Agents => Screen::Browse(Kind::Agents),
            Self::Alerts => Screen::Browse(Kind::Alerts),
            Self::Transcripts => Screen::Browse(Kind::Transcripts),
            Self::Memory => Screen::Browse(Kind::Memory),
            Self::Notifications => Screen::Notifications,
            Self::Tasks => Screen::Tasks,
            Self::Automations => Screen::Automations,
            Self::Screen => Screen::Captures,
            Self::Actions => Screen::Actions,
            Self::Timeline => Screen::Timeline,
            Self::Dashboards => Screen::Dashboards,
            Self::Settings => Screen::Settings,
        }
    }

    /// The item a notification click, the hotkey or a window request opens.
    pub fn for_target(target: Target) -> Self {
        match target {
            Target::Chat => Self::Chat,
            Target::Tasks => Self::Tasks,
            Target::Automations => Self::Automations,
            Target::Notifications => Self::Notifications,
            Target::Integrations => Self::Settings,
        }
    }

    /// The item a tray action opens. The pet toggle and Quit open none.
    pub fn for_action(action: MenuAction) -> Option<Self> {
        action.target().map(Self::for_target)
    }
}

/// Which pet's chat a window opening shows.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub enum PetChoice {
    /// The selected pet stays: the tray, the hotkey and the pet window open Chat this way.
    #[default]
    Keep,
    /// A pet named by a notification, or the first pet when the notification names none.
    Of(Option<String>),
}

pub struct Nav {
    selected: NavItem,
    /// The pet whose chat the Chat item shows: the first pet until the person picks another.
    pet: Option<String>,
    collapsed: bool,
    onboarding: bool,
    store: Option<Arc<SettingsStore>>,
}

impl Nav {
    /// Reads the collapsed state and whether onboarding is finished from the store.
    pub fn load(store: Arc<SettingsStore>) -> Self {
        let saved = store.load();
        Self {
            selected: NavItem::Chat,
            pet: None,
            collapsed: saved.sidebar_collapsed,
            onboarding: !saved.onboarding_done,
            store: Some(store),
        }
    }

    /// A model with no file, for previews and tests of the screens.
    pub fn in_memory(collapsed: bool, onboarding: bool) -> Self {
        Self {
            selected: NavItem::Chat,
            pet: None,
            collapsed,
            onboarding,
            store: None,
        }
    }

    pub fn selected(&self) -> NavItem {
        self.selected
    }

    pub fn collapsed(&self) -> bool {
        self.collapsed
    }

    /// The id of the pet the chat shows, once the host's pets are known.
    pub fn pet(&self) -> Option<&str> {
        self.pet.as_deref()
    }

    /// Shows one pet's chat in the same window.
    pub fn select_pet(&mut self, id: &str) {
        self.pet = Some(id.to_string());
        self.select(NavItem::Chat);
    }

    /// Opens Chat for the pet a notification names. A listed id selects it. A missing id, or one that is not listed because the pet
    /// was turned off, selects the first pet. While the list is still empty (a new window) the id is kept, and `sync_pets` drops it
    /// later if the host does not list it.
    pub fn open_chat_for(&mut self, pet: Option<&str>, pets: &[crate::pet_records::PetRecord]) {
        self.pet = pet
            .filter(|id| pets.is_empty() || pets.iter().any(|p| p.id == *id))
            .map(str::to_string)
            .or_else(|| pets.first().map(|p| p.id.clone()));
        self.select(NavItem::Chat);
    }

    /// A new list of the pets that are on, in number order. A selected pet that is missing from it, because it was turned off or
    /// deleted, gives way to the first pet.
    pub fn sync_pets(&mut self, pets: &[crate::pet_records::PetRecord]) {
        if !self.pet.as_ref().is_some_and(|id| pets.iter().any(|p| &p.id == id)) {
            self.pet = pets.first().map(|p| p.id.clone());
        }
    }

    pub fn screen(&self) -> Screen {
        if self.onboarding {
            Screen::Onboarding
        } else {
            self.selected.screen()
        }
    }

    /// Picks an item. Onboarding keeps the window until it is finished, and the item is shown after it.
    pub fn select(&mut self, item: NavItem) {
        self.selected = item;
    }

    /// Opens the item a target names, as the tray, the hotkey and a notification click do.
    pub fn open(&mut self, target: Target) {
        self.select(NavItem::for_target(target));
    }

    pub fn toggle_collapsed(&mut self) {
        self.set_collapsed(!self.collapsed);
    }

    pub fn set_collapsed(&mut self, collapsed: bool) {
        self.collapsed = collapsed;
        if let Some(store) = &self.store {
            store.update(|s| s.sidebar_collapsed = collapsed);
        }
    }

    pub fn onboarding(&self) -> bool {
        self.onboarding
    }

    /// Ends the first-run screens for good.
    pub fn finish_onboarding(&mut self) {
        self.onboarding = false;
        if let Some(store) = &self.store {
            store.update(|s| s.onboarding_done = true);
        }
    }

    /// The count badge of an item. Agents, Alerts and Inbox have one, and zero shows none.
    pub fn badge(item: NavItem, counts: &Badges) -> Option<usize> {
        let n = match item {
            NavItem::Agents => counts.agents,
            NavItem::Alerts => counts.alerts,
            NavItem::Tasks => counts.inbox,
            NavItem::Notifications => counts.notifications,
            _ => 0,
        };
        (n > 0).then_some(n)
    }
}

/// The numbers the sidebar shows beside Agents, Alerts and Inbox.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Badges {
    pub agents: usize,
    pub alerts: usize,
    pub inbox: usize,
    pub notifications: usize,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::desktop_settings::DesktopSettings;

    fn finished(dir: &tempfile::TempDir) -> SettingsStore {
        let store = SettingsStore::new(dir.path().join("s.json"));
        store
            .save(&DesktopSettings {
                onboarding_done: true,
                ..Default::default()
            })
            .unwrap();
        store
    }

    fn pet(id: &str, number: i64) -> crate::pet_records::PetRecord {
        serde_json::from_value(serde_json::json!({"id": id, "number": number, "name": id, "agentCli": "claude"})).unwrap()
    }

    #[test]
    fn the_first_pet_is_selected_and_a_missing_one_gives_way_to_it() {
        let mut nav = Nav::in_memory(false, false);
        assert_eq!(nav.pet(), None);
        nav.sync_pets(&[pet("a1", 1), pet("a2", 2)]);
        assert_eq!(nav.pet(), Some("a1"));
        nav.select(NavItem::Tasks);
        nav.select_pet("a2");
        assert_eq!((nav.pet(), nav.selected()), (Some("a2"), NavItem::Chat));
        nav.sync_pets(&[pet("a1", 1), pet("a2", 2)]);
        assert_eq!(nav.pet(), Some("a2"));
        nav.sync_pets(&[pet("a1", 1)]);
        assert_eq!(nav.pet(), Some("a1"));
        nav.sync_pets(&[]);
        assert_eq!(nav.pet(), None);
    }

    #[test]
    fn a_notification_opens_chat_for_its_pet_or_the_first() {
        let pets = [pet("a1", 1), pet("a2", 2)];
        let mut nav = Nav::in_memory(false, false);
        nav.sync_pets(&pets);
        nav.select(NavItem::Tasks);
        nav.open_chat_for(Some("a2"), &pets);
        assert_eq!((nav.pet(), nav.selected()), (Some("a2"), NavItem::Chat));
        nav.select(NavItem::Tasks);
        nav.open_chat_for(None, &pets);
        assert_eq!((nav.pet(), nav.selected()), (Some("a1"), NavItem::Chat));
        nav.open_chat_for(Some("a2"), &pets);
        nav.open_chat_for(Some("gone"), &pets);
        assert_eq!(nav.pet(), Some("a1"));
    }

    #[test]
    fn a_pet_chosen_before_the_list_arrives_survives_when_it_is_listed() {
        let mut nav = Nav::in_memory(false, false);
        nav.open_chat_for(Some("a2"), &[]);
        assert_eq!(nav.pet(), Some("a2"));
        nav.sync_pets(&[pet("a1", 1), pet("a2", 2)]);
        assert_eq!(nav.pet(), Some("a2"));
        let mut nav = Nav::in_memory(false, false);
        nav.open_chat_for(Some("gone"), &[]);
        nav.sync_pets(&[pet("a1", 1)]);
        assert_eq!(nav.pet(), Some("a1"));
    }

    #[test]
    fn opening_chat_with_no_pet_choice_keeps_the_selected_pet() {
        let mut nav = Nav::in_memory(false, false);
        nav.sync_pets(&[pet("a1", 1), pet("a2", 2)]);
        nav.select_pet("a2");
        nav.select(NavItem::Tasks);
        nav.open(Target::Chat);
        assert_eq!((nav.pet(), nav.selected()), (Some("a2"), NavItem::Chat));
    }

    #[test]
    fn each_item_shows_its_own_screen() {
        let screens: Vec<_> = [
            NavItem::Chat,
            NavItem::Tasks,
            NavItem::Automations,
            NavItem::Settings,
        ]
        .map(NavItem::screen)
        .to_vec();
        assert_eq!(
            screens,
            [
                Screen::Chat,
                Screen::Tasks,
                Screen::Automations,
                Screen::Settings
            ]
        );
    }

    #[test]
    fn the_sidebar_lists_the_macs_views_with_settings_apart() {
        let labels: Vec<_> = NavItem::MAIN.iter().map(|i| i.label()).collect();
        assert_eq!(
            labels,
            ["Chat", "Agents", "Alerts", "Notifications", "Inbox", "Transcripts", "Screen", "Actions", "Automations", "Memory"]
        );
        assert_eq!(NavItem::Settings.label(), "Settings");
        assert!(!NavItem::MAIN.contains(&NavItem::Settings));
    }

    #[test]
    fn tray_actions_open_the_item_they_name() {
        assert_eq!(NavItem::for_action(MenuAction::Chat), Some(NavItem::Chat));
        assert_eq!(NavItem::for_action(MenuAction::Tasks), Some(NavItem::Tasks));
        assert_eq!(
            NavItem::for_action(MenuAction::Automations),
            Some(NavItem::Automations)
        );
        assert_eq!(NavItem::for_action(MenuAction::TogglePet), None);
        assert_eq!(NavItem::for_action(MenuAction::Quit), None);
    }

    #[test]
    fn a_target_opens_its_item_in_the_same_window() {
        let dir = tempfile::tempdir().unwrap();
        let mut nav = Nav::load(Arc::new(finished(&dir)));
        assert_eq!(nav.screen(), Screen::Chat);
        nav.open(Target::Automations);
        assert_eq!(nav.screen(), Screen::Automations);
        nav.open(Target::Tasks);
        assert_eq!(nav.selected(), NavItem::Tasks);
    }

    #[test]
    fn onboarding_holds_the_window_until_it_is_finished() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("s.json");
        let mut nav = Nav::load(Arc::new(SettingsStore::new(&path)));
        assert_eq!(nav.screen(), Screen::Onboarding);
        nav.open(Target::Tasks);
        assert_eq!(nav.screen(), Screen::Onboarding);
        nav.finish_onboarding();
        assert_eq!(nav.screen(), Screen::Tasks);
        // A later start does not show it again.
        assert_eq!(
            Nav::load(Arc::new(SettingsStore::new(&path))).screen(),
            Screen::Chat
        );
    }

    #[test]
    fn the_collapsed_choice_persists_across_restarts() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("s.json");
        let mut nav = Nav::load(Arc::new(SettingsStore::new(&path)));
        assert!(!nav.collapsed());
        nav.toggle_collapsed();
        assert!(nav.collapsed());
        assert!(Nav::load(Arc::new(SettingsStore::new(&path))).collapsed());
        let mut again = Nav::load(Arc::new(SettingsStore::new(&path)));
        again.toggle_collapsed();
        assert!(!Nav::load(Arc::new(SettingsStore::new(&path))).collapsed());
    }

    #[test]
    fn agents_alerts_and_inbox_have_a_badge_and_zero_hides_it() {
        let counts = Badges { agents: 5, alerts: 3, inbox: 9, notifications: 0 };
        assert_eq!(Nav::badge(NavItem::Agents, &counts), Some(5));
        assert_eq!(Nav::badge(NavItem::Alerts, &counts), Some(3));
        assert_eq!(Nav::badge(NavItem::Tasks, &counts), Some(9));
        assert_eq!(Nav::badge(NavItem::Tasks, &Badges::default()), None);
        assert_eq!(Nav::badge(NavItem::Chat, &counts), None);
        assert_eq!(Nav::badge(NavItem::Automations, &counts), None);
    }

    #[test]
    fn timeline_is_listed_directly_after_memory_only_while_the_journal_is_on() {
        assert!(!NavItem::items(false).contains(&NavItem::Timeline));
        let on = NavItem::items(true);
        let memory = on.iter().position(|i| *i == NavItem::Memory).unwrap();
        assert_eq!(on[memory + 1], NavItem::Timeline);
    }

    #[test]
    fn the_sidebar_has_no_today_row() {
        for journal in [true, false] {
            assert!(NavItem::items(journal).iter().all(|i| i.label() != "Today"));
        }
        assert_eq!(NavItem::items(false).len(), 10);
        assert_eq!(NavItem::items(true).len(), 11);
    }

    #[test]
    fn the_read_only_items_show_their_own_list() {
        assert_eq!(NavItem::Alerts.screen(), Screen::Browse(Kind::Alerts));
        assert_eq!(NavItem::Agents.screen(), Screen::Browse(Kind::Agents));
        assert_eq!(NavItem::Memory.screen(), Screen::Browse(Kind::Memory));
        assert_eq!(NavItem::Transcripts.screen(), Screen::Browse(Kind::Transcripts));
        assert_eq!(NavItem::Timeline.screen(), Screen::Timeline);
        assert_eq!(NavItem::Dashboards.screen(), Screen::Dashboards);
        assert_eq!(NavItem::Screen.screen(), Screen::Captures);
        assert_eq!(NavItem::Actions.screen(), Screen::Actions);
        // Every sidebar item has a screen of its own.
        let mut screens: Vec<_> = NavItem::MAIN.iter().map(|i| format!("{:?}", i.screen())).collect();
        screens.sort();
        screens.dedup();
        assert_eq!(screens.len(), NavItem::MAIN.len());
    }
}
