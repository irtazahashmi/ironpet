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
    /// The first-run screens. They replace the sidebar and every item until they are finished.
    Onboarding,
}

impl NavItem {
    /// The entries above the divider, in the Mac's order. Timeline joins them when the journal is on (see `items`). Settings is not an
    /// entry: it opens as a dialog over the entry that is selected.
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
        Self::items_for(journal, true)
    }

    /// `items`, without Agents while ironpet does not track coding agents.
    pub fn items_for(journal: bool, agents: bool) -> Vec<NavItem> {
        let mut items = Vec::with_capacity(Self::MAIN.len() + 1);
        for item in Self::MAIN.into_iter().filter(|i| agents || *i != NavItem::Agents) {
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
        }
    }

    /// The item a notification click, the hotkey or a window request opens. The targets that name a Settings page open the Settings
    /// dialog over the selected item and have none.
    pub fn for_target(target: Target) -> Option<Self> {
        match target {
            Target::Chat => Some(Self::Chat),
            Target::Tasks => Some(Self::Tasks),
            Target::Automations => Some(Self::Automations),
            Target::Notifications => Some(Self::Notifications),
            Target::Agents => Some(Self::Agents),
            Target::Screen => Some(Self::Screen),
            Target::Integrations | Target::DesktopAgent | Target::Settings | Target::ScreenSettings | Target::Meetings => None,
        }
    }

    /// The item a tray action opens. The pet toggle and Quit open none.
    pub fn for_action(action: MenuAction) -> Option<Self> {
        action.target().and_then(Self::for_target)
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

/// The open sidebar's width before the person drags it, its limits, the width of the icon rail and the width under which a drag
/// folds the sidebar to the rail. The Mac uses the same numbers.
pub const SIDEBAR_WIDTH: f32 = 160.0;
pub const SIDEBAR_MIN: f32 = 156.0;
pub const SIDEBAR_MAX: f32 = 300.0;
pub const RAIL_WIDTH: f32 = 78.0;
pub const RAIL_SNAP: f32 = 117.0;

/// `ids` in the saved order. Ids that are no longer there are dropped, and new ones keep their default order at the end.
fn arrange<T: Clone>(items: &[T], saved: &[String], id: impl Fn(&T) -> String) -> Vec<T> {
    let mut out: Vec<T> = Vec::with_capacity(items.len());
    for name in saved {
        if let Some(item) = items.iter().find(|i| id(i) == *name) {
            if !out.iter().any(|o| id(o) == *name) {
                out.push(item.clone());
            }
        }
    }
    for item in items {
        if !out.iter().any(|o| id(o) == id(item)) {
            out.push(item.clone());
        }
    }
    out
}

/// Moves `from` to the place of `to`: after it when it comes from above, before it when it comes from below.
fn move_to<T: PartialEq + Clone>(items: &mut Vec<T>, from: &T, to: &T) {
    let (Some(a), Some(b)) = (items.iter().position(|i| i == from), items.iter().position(|i| i == to)) else {
        return;
    };
    let item = items.remove(a);
    items.insert(b, item);
}

/// One row of the sidebar's sections. With two or more pets on, each pet has a row where Chat is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SidebarRow {
    Item(NavItem),
    /// The pet at this place in the list of pet rows.
    Pet(usize),
}

impl SidebarRow {
    /// The section a drag of this row moves and a drop on it targets. A pet row acts as Chat, so the saved order never holds a pet.
    pub fn nav_item(self) -> NavItem {
        match self {
            Self::Item(item) => item,
            Self::Pet(_) => NavItem::Chat,
        }
    }
}

/// The rows the sidebar draws for `list`, each with the place of its section in `list`. Chat is replaced by `pets` pet rows.
pub fn sidebar_rows(list: &[NavItem], pets: usize) -> Vec<(usize, SidebarRow)> {
    let mut rows = Vec::new();
    for (slot, item) in list.iter().enumerate() {
        if *item == NavItem::Chat && pets > 0 {
            rows.extend((0..pets).map(|n| (slot, SidebarRow::Pet(n))));
        } else {
            rows.push((slot, SidebarRow::Item(*item)));
        }
    }
    rows
}

pub struct Nav {
    selected: NavItem,
    /// The pet whose chat the Chat item shows: the first pet until the person picks another.
    pet: Option<String>,
    width: f32,
    order: Vec<String>,
    hidden: Vec<String>,
    dashboard_order: Vec<String>,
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
            width: saved.sidebar_width.map_or(SIDEBAR_WIDTH, f32::from).clamp(SIDEBAR_MIN, SIDEBAR_MAX),
            order: saved.sidebar_order,
            hidden: saved.sidebar_hidden,
            dashboard_order: saved.sidebar_dashboard_order,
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
            width: SIDEBAR_WIDTH,
            order: Vec::new(),
            hidden: Vec::new(),
            dashboard_order: Vec::new(),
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

    pub fn width(&self) -> f32 {
        self.width
    }

    /// Ends a drag of the sidebar's edge at `width`: under the snap width the sidebar folds, else it opens at that width.
    pub fn finish_resize(&mut self, width: f32) {
        if width < RAIL_SNAP {
            self.set_collapsed(true);
            return;
        }
        self.width = width.clamp(SIDEBAR_MIN, SIDEBAR_MAX);
        self.collapsed = false;
        let saved = self.width.round() as u16;
        if let Some(store) = &self.store {
            store.update(|s| {
                s.sidebar_collapsed = false;
                s.sidebar_width = Some(saved);
            });
        }
    }

    /// Every section in the person's order, hidden ones included, for the right-click list.
    pub fn arranged(&self, journal: bool) -> Vec<NavItem> {
        self.arranged_for(journal, true)
    }

    /// `arranged`, without Agents while tracking is off. The saved order keeps Agents where it was.
    pub fn arranged_for(&self, journal: bool, agents: bool) -> Vec<NavItem> {
        arrange(&NavItem::items_for(journal, agents), &self.order, |i| i.label().to_string())
    }

    /// The sections the sidebar shows, in the person's order.
    pub fn visible(&self, journal: bool) -> Vec<NavItem> {
        self.visible_for(journal, true)
    }

    pub fn visible_for(&self, journal: bool, agents: bool) -> Vec<NavItem> {
        self.arranged_for(journal, agents).into_iter().filter(|i| !self.is_hidden(*i)).collect()
    }

    /// Goes to Chat when the Agents list is open and tracking is off, since the item is gone. Answers whether it moved.
    pub fn leave_agents_when_off(&mut self, agents_on: bool) -> bool {
        if agents_on || self.selected != NavItem::Agents {
            return false;
        }
        self.select(NavItem::Chat);
        true
    }

    /// Chat always stays, as on the Mac.
    pub fn is_hidden(&self, item: NavItem) -> bool {
        item != NavItem::Chat && self.hidden.iter().any(|h| h == item.label())
    }

    pub fn toggle_hidden(&mut self, item: NavItem) {
        if item == NavItem::Chat {
            return;
        }
        if self.is_hidden(item) {
            self.hidden.retain(|h| h != item.label());
        } else {
            self.hidden.push(item.label().to_string());
        }
        self.save_layout();
    }

    /// Moves a visible section to the place of another. The sections that are hidden now keep their places.
    pub fn move_section(&mut self, from: NavItem, to: NavItem) {
        let mut all = self.arranged(true);
        let mut shown: Vec<NavItem> = all.iter().copied().filter(|i| !self.is_hidden(*i)).collect();
        move_to(&mut shown, &from, &to);
        let mut next = shown.into_iter();
        for slot in all.iter_mut() {
            if !self.hidden.iter().any(|h| h == slot.label()) || *slot == NavItem::Chat {
                if let Some(item) = next.next() {
                    *slot = item;
                }
            }
        }
        self.order = all.iter().map(|i| i.label().to_string()).collect();
        self.save_layout();
    }

    /// The dashboards in the person's order.
    pub fn arrange_dashboards<T: Clone>(&self, items: &[T], id: impl Fn(&T) -> String) -> Vec<T> {
        arrange(items, &self.dashboard_order, id)
    }

    /// Moves a dashboard to the place of another. `shown` is the order on screen.
    pub fn move_dashboard(&mut self, mut shown: Vec<String>, from: &str, to: &str) {
        move_to(&mut shown, &from.to_string(), &to.to_string());
        self.dashboard_order = shown;
        self.save_layout();
    }

    fn save_layout(&self) {
        if let Some(store) = &self.store {
            store.update(|s| {
                s.sidebar_order = self.order.clone();
                s.sidebar_hidden = self.hidden.clone();
                s.sidebar_dashboard_order = self.dashboard_order.clone();
            });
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
        if let Some(item) = NavItem::for_target(target) {
            self.select(item);
        }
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
        ]
        .map(NavItem::screen)
        .to_vec();
        assert_eq!(
            screens,
            [
                Screen::Chat,
                Screen::Tasks,
                Screen::Automations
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
        assert!(NavItem::items(true).iter().all(|i| i.label() != "Settings"), "Settings is a dialog, not an entry");
    }

    #[test]
    fn a_target_that_names_a_settings_page_selects_no_item() {
        let mut nav = Nav::in_memory(false, false);
        nav.select(NavItem::Tasks);
        for target in [Target::Integrations, Target::DesktopAgent] {
            assert_eq!(NavItem::for_target(target), None);
            nav.open(target);
            assert_eq!(nav.selected(), NavItem::Tasks, "Settings opens over the selected item");
        }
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
    fn agents_is_left_out_while_tracking_is_off_and_the_others_keep_their_order() {
        assert!(NavItem::items_for(false, true).contains(&NavItem::Agents));
        let off = NavItem::items_for(false, false);
        assert!(!off.contains(&NavItem::Agents));
        assert_eq!(off.len(), NavItem::items(false).len() - 1);
        let nav = Nav::in_memory(false, false);
        assert!(!nav.visible_for(true, false).contains(&NavItem::Agents));
        assert!(nav.visible_for(true, true).contains(&NavItem::Agents));
        assert_eq!(nav.visible(true), nav.visible_for(true, true));
    }

    #[test]
    fn the_open_agents_list_gives_way_to_chat_only_while_tracking_is_off() {
        let mut nav = Nav::in_memory(false, false);
        nav.select(NavItem::Agents);
        assert!(!nav.leave_agents_when_off(true));
        assert_eq!(nav.selected(), NavItem::Agents);
        assert!(nav.leave_agents_when_off(false));
        assert_eq!(nav.selected(), NavItem::Chat);
        nav.select(NavItem::Tasks);
        assert!(!nav.leave_agents_when_off(false));
        assert_eq!(nav.selected(), NavItem::Tasks);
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

    #[test]
    fn a_hidden_section_keeps_its_place_when_others_move() {
        let mut nav = Nav::in_memory(false, false);
        nav.toggle_hidden(NavItem::Agents);
        nav.toggle_hidden(NavItem::Chat);
        assert!(!nav.is_hidden(NavItem::Chat));
        nav.move_section(NavItem::Alerts, NavItem::Tasks);
        let labels = |v: Vec<NavItem>| v.into_iter().take(5).map(NavItem::label).collect::<Vec<_>>();
        assert_eq!(labels(nav.arranged(false)), ["Chat", "Agents", "Notifications", "Inbox", "Alerts"]);
        assert_eq!(labels(nav.visible(false))[..4], ["Chat", "Notifications", "Inbox", "Alerts"]);
        nav.move_section(NavItem::Alerts, NavItem::Chat);
        assert_eq!(nav.visible(false)[0], NavItem::Alerts);
    }

    #[test]
    fn a_drag_under_the_snap_width_folds_and_keeps_the_width() {
        let mut nav = Nav::in_memory(false, false);
        nav.finish_resize(240.0);
        assert_eq!((nav.width(), nav.collapsed()), (240.0, false));
        nav.finish_resize(90.0);
        assert_eq!((nav.width(), nav.collapsed()), (240.0, true));
        nav.finish_resize(130.0);
        assert_eq!((nav.width(), nav.collapsed()), (SIDEBAR_MIN, false));
    }

    fn temp_nav() -> (tempfile::TempDir, std::path::PathBuf) {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("desktop-settings.json");
        (dir, path)
    }

    fn reload(path: &std::path::Path) -> Nav {
        Nav::load(Arc::new(SettingsStore::new(path)))
    }

    fn labels(items: Vec<NavItem>) -> Vec<&'static str> {
        items.into_iter().map(NavItem::label).collect()
    }

    #[test]
    fn a_hidden_section_a_new_order_and_a_width_survive_a_restart() {
        let (_dir, path) = temp_nav();
        let mut nav = reload(&path);
        nav.toggle_hidden(NavItem::Agents);
        nav.move_section(NavItem::Alerts, NavItem::Tasks);
        nav.finish_resize(220.0);
        let (arranged, visible, width) = (labels(nav.arranged(true)), labels(nav.visible(true)), nav.width());
        let again = reload(&path);
        assert_eq!(labels(again.arranged(true)), arranged);
        assert_eq!(labels(again.visible(true)), visible);
        assert_eq!(again.width(), width);
        assert_eq!(again.width(), 220.0);
        assert!(again.is_hidden(NavItem::Agents));
        assert!(!visible.contains(&"Agents"));
        // The inbox is saved under its label, which is not the name of its variant.
        assert!(std::fs::read_to_string(&path).unwrap().contains("\"Inbox\""));
    }

    #[test]
    fn the_width_clamps_and_a_drag_under_117_folds_to_the_rail() {
        let (_dir, path) = temp_nav();
        let mut nav = reload(&path);
        nav.finish_resize(1_000.0);
        assert_eq!(nav.width(), SIDEBAR_MAX);
        nav.finish_resize(RAIL_SNAP);
        assert_eq!((nav.width(), nav.collapsed()), (SIDEBAR_MIN, false));
        nav.finish_resize(RAIL_SNAP - 0.5);
        assert!(nav.collapsed());
        assert!(reload(&path).collapsed());
        // A width saved outside the limits is clamped on load.
        SettingsStore::new(&path).update(|s| s.sidebar_width = Some(9_999));
        assert_eq!(reload(&path).width(), SIDEBAR_MAX);
        SettingsStore::new(&path).update(|s| s.sidebar_width = Some(10));
        assert_eq!(reload(&path).width(), SIDEBAR_MIN);
    }

    #[test]
    fn chat_cannot_be_hidden_even_from_a_saved_list() {
        let (_dir, path) = temp_nav();
        SettingsStore::new(&path).update(|s| s.sidebar_hidden = vec!["Chat".into(), "Memory".into()]);
        let nav = reload(&path);
        assert!(!nav.is_hidden(NavItem::Chat));
        assert!(nav.is_hidden(NavItem::Memory));
        assert!(nav.visible(true).contains(&NavItem::Chat));
    }

    #[test]
    fn a_sidebar_saved_before_the_layout_existed_opens_in_the_default_order() {
        let (_dir, path) = temp_nav();
        std::fs::write(&path, r#"{"sidebar_collapsed":true,"onboarding_done":true,"hotkey":"Ctrl+Alt+Space"}"#).unwrap();
        let nav = reload(&path);
        assert!(nav.collapsed());
        assert_eq!(nav.width(), SIDEBAR_WIDTH);
        assert_eq!(nav.arranged(true), NavItem::items(true));
        assert_eq!(nav.visible(false), NavItem::items(false));
    }

    #[test]
    fn a_saved_order_drops_an_id_that_is_gone_and_appends_a_new_section() {
        let (_dir, path) = temp_nav();
        SettingsStore::new(&path).update(|s| s.sidebar_order = vec!["Memory".into(), "Today".into(), "Chat".into(), "Memory".into()]);
        let nav = reload(&path);
        let all = labels(nav.arranged(true));
        assert_eq!(all[..2], ["Memory", "Chat"], "the unknown id is dropped and a repeated one counts once");
        assert_eq!(all.len(), NavItem::items(true).len());
        assert!(!all.contains(&"Today"));
        // Timeline comes and goes with the journal without moving the others.
        assert_eq!(labels(nav.arranged(false)), all.iter().copied().filter(|l| *l != "Timeline").collect::<Vec<_>>());
    }

    #[test]
    fn the_journal_turning_on_does_not_shuffle_the_saved_order() {
        let mut nav = Nav::in_memory(false, false);
        nav.move_section(NavItem::Alerts, NavItem::Chat);
        let before = labels(nav.visible(false));
        let with: Vec<_> = labels(nav.visible(true)).into_iter().filter(|l| *l != "Timeline").collect();
        assert_eq!(before, with);
    }

    #[test]
    fn the_pet_rows_take_chats_place_and_a_pet_row_is_chat_when_dragged_or_dropped_on() {
        let mut nav = Nav::in_memory(false, false);
        let rows = |nav: &Nav| sidebar_rows(&nav.visible(false), 2);
        let first = rows(&nav);
        assert_eq!(first[0], (0, SidebarRow::Pet(0)));
        assert_eq!(first[1], (0, SidebarRow::Pet(1)));
        assert_eq!(first[2].0, 1);
        // Chat moves down: both pet rows go with it as one group.
        nav.move_section(NavItem::Chat, NavItem::Alerts);
        let moved = rows(&nav);
        let at: Vec<_> = moved.iter().filter(|(_, r)| matches!(r, SidebarRow::Pet(_))).collect();
        let slot = nav.visible(false).iter().position(|i| *i == NavItem::Chat).unwrap();
        assert!(slot > 0);
        assert_eq!(at.len(), 2);
        assert!(at.iter().all(|(s, _)| *s == slot));
        assert_eq!(moved.iter().position(|(_, r)| *r == SidebarRow::Pet(1)).unwrap(), moved.iter().position(|(_, r)| *r == SidebarRow::Pet(0)).unwrap() + 1);
        // The saved order holds Chat and no pet.
        assert!(nav.arranged(true).contains(&NavItem::Chat));
        assert!(SidebarRow::Pet(1).nav_item() == NavItem::Chat);
        assert_eq!(SidebarRow::Item(NavItem::Memory).nav_item(), NavItem::Memory);
        // Dropping another section on a pet row moves it to Chat's slot.
        nav.move_section(NavItem::Memory, SidebarRow::Pet(0).nav_item());
        let list = nav.visible(false);
        let (memory, chat) = (list.iter().position(|i| *i == NavItem::Memory), list.iter().position(|i| *i == NavItem::Chat));
        assert!(memory.unwrap().abs_diff(chat.unwrap()) == 1);
        // With one pet or none there is no pet row.
        assert!(sidebar_rows(&nav.visible(false), 0).iter().all(|(_, r)| matches!(r, SidebarRow::Item(_))));
    }
}
