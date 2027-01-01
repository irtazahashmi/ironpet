//! The main window: a sidebar with Chat, Tasks and Automations and, at the bottom, Settings, and the screen of the item picked. The
//! sidebar collapses to an icon rail. The first-run screens take the whole window until they are finished.

use gpui::{
    div, prelude::*, px, rgb, svg, Context, CursorStyle, Entity, Focusable, MouseButton,
    MouseDownEvent, MouseMoveEvent, MouseUpEvent, Pixels, Point, SharedString, Subscription, Window,
};
use ironpet_shell_core::browse::Kind;
use ironpet_shell_core::background::Chrome;
use ironpet_shell_core::atlas::{AtlasRow, CELL_HEIGHT, CELL_WIDTH};
use ironpet_shell_core::nav::{Nav, NavItem, PetChoice, Screen, SidebarRow, RAIL_SNAP, RAIL_WIDTH, SIDEBAR_MAX, SIDEBAR_MIN, sidebar_rows};
use ironpet_shell_core::pet_chats::{PetRow, RowState};
use ironpet_shell_core::notify::{OpenChat as ShownChat, Target};
use ironpet_shell_core::theme::Mode;

use crate::assets::icon_path;
use crate::actions_view::ActionsView;
use crate::automations_view::AutomationsView;
use crate::backdrop;
use crate::browse_view::BrowseView;
use crate::chat_view::{ChatView, OpenSettings};
use crate::dashboards_view::DashboardsView;
use crate::notifications_view::NotificationsView;
use crate::onboarding_view::{OnboardingDone, OnboardingSettings, OnboardingView};
use crate::screen_view::ScreenView;
use crate::settings_view::SettingsView;
use crate::state::AppState;
use crate::tasks_view::TasksView;
use crate::timeline_view::{OpenChat, TimelineView};
use crate::ui;

/// The count a dashboard row shows. A count of 0 shows no badge, as on the Mac.
fn dashboard_badge(count: Option<i64>) -> Option<i64> {
    count.filter(|n| *n != 0)
}

/// The size of a sidebar icon in the rail and in the open sidebar. The SVGs keep a margin inside their 24 x 24 box, so these are larger
/// than the Mac's symbols on paper and match them on screen.
const RAIL_ICON: f32 = 26.0;
const ROW_ICON: f32 = 18.0;
/// The element ids of the pet rows start here, clear of the fixed items and the dashboards.
const PET_ROW_BASE: usize = 1000;
/// A drag of the sidebar's edge that is still going on.
#[derive(Clone, Copy)]
struct Resize {
    start_x: f32,
    start_width: f32,
    width: f32,
}

/// What a right-click in the sidebar opened.
#[derive(Clone)]
enum SidebarMenu {
    /// Every section, with a check on the ones that show.
    Sections,
    Dashboard(String),
}

/// A section or a dashboard on its way to another place in the sidebar, and where it came from. A pet row also names its pet, because
/// a press that moved a few points starts a drag and ends as a drop on the row it started on, which the row takes for the click.
#[derive(Clone)]
struct DragSection(NavItem, usize, Option<String>);
#[derive(Clone)]
struct DragDashboard(String, usize);

/// The small label under the pointer while a row is dragged, and the name of a rail icon under the pointer.
struct RowLabel(SharedString);

impl Render for RowLabel {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        div()
            .px_2()
            .py_1()
            .rounded_md()
            .bg(ui::popover_bg())
            .border_1()
            .border_color(ui::popover_edge())
            .shadow_md()
            .text_size(crate::ui::tpx(12.0))
            .text_color(rgb(ui::palette().text))
            .child(self.0.clone())
    }
}

/// What the icon-only sidebar draws in the upper right corner of a pet's icon.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum RailMark {
    None,
    Spinner,
    Dot,
}

/// A working pet shows the spinner, a pet that needs you shows the dot, any other shows nothing.
fn rail_mark(status: RowState) -> RailMark {
    match status {
        RowState::None => RailMark::None,
        RowState::Working => RailMark::Spinner,
        RowState::Attention => RailMark::Dot,
    }
}

/// The spinner and the attention dot are this wide, and sit this far from the top and the right edge of the icon.
const RAIL_MARK_SIZE: f32 = 9.0;
const RAIL_MARK_INSET: f32 = 2.0;

/// The screens the content area switches between.
pub struct Screens {
    pub chat: Entity<ChatView>,
    pub tasks: Entity<TasksView>,
    pub automations: Entity<AutomationsView>,
    pub settings: Entity<SettingsView>,
    pub timeline: Entity<TimelineView>,
    pub dashboards: Entity<DashboardsView>,
    pub captures: Entity<ScreenView>,
    pub actions: Entity<ActionsView>,
    pub notifications: Entity<NotificationsView>,
    /// The read-only lists, one view each.
    pub browse: Vec<(Kind, Entity<BrowseView>)>,
    pub onboarding: Entity<OnboardingView>,
}

/// How far the pointer moves from a press in the header before the press becomes a window move.
const HEADER_DRAG_SLOP: f32 = 3.0;

/// What a left press means for the header. Below the header, or in a field that took the press, it means nothing.
#[derive(Debug, PartialEq, Eq)]
enum HeaderPress {
    Ignore,
    DoubleClick,
    Start,
}

fn header_press(y: f32, click_count: usize, claimed: bool) -> HeaderPress {
    if y > ui::HEADER_HEIGHT || claimed {
        HeaderPress::Ignore
    } else if click_count == 2 {
        HeaderPress::DoubleClick
    } else {
        HeaderPress::Start
    }
}

/// Whether the pointer has moved far enough from `start` to move the window.
fn header_drag_started(start: Point<Pixels>, now: Point<Pixels>) -> bool {
    (now - start).magnitude() > f64::from(HEADER_DRAG_SLOP)
}

/// What keeps the main window open although another app took the focus, as on the Mac: a file dialog of the app, a meeting being
/// recorded, a voice recording or transcription under way, and another window of the app that took the focus.
#[derive(Clone, Copy, Default)]
struct Holds {
    dialog_open: bool,
    capture_running: bool,
    voice_busy: bool,
    other_window_active: bool,
}

/// Whether the window closes now that it lost the focus.
fn should_auto_hide(enabled: bool, holds: Holds) -> bool {
    enabled && !(holds.dialog_open || holds.capture_running || holds.voice_busy || holds.other_window_active)
}

pub struct MainView {
    state: Entity<AppState>,
    nav: Nav,
    screens: Screens,
    _done: Subscription,
    /// The Settings dialog is open over the screen, and the handle that holds the keyboard focus for it.
    settings_open: bool,
    settings_focus: gpui::FocusHandle,
    _onboarding_settings: Subscription,
    _settings: Subscription,
    _connect_link: Subscription,
    _summary: Subscription,
    _dashboard_chat: Subscription,
    _memory_settings: Option<Subscription>,
    _memory_sections: Option<Subscription>,
    _transcripts_ask: Option<Subscription>,
    _screen_settings: Subscription,
    _open_memory: Subscription,
    _open_pet_chat: Subscription,
    _open_screen: Subscription,
    _notification_links: Subscription,
    _auto_hide: Subscription,
    _dashboards: Vec<Subscription>,
    resize: Option<Resize>,
    /// Where the mouse went down on the header, until it moves far enough to drag the window.
    header_press: Option<Point<Pixels>>,
    menu: Option<(Point<Pixels>, SidebarMenu)>,
    /// The window has the keyboard focus. A window behind another app or minimized does not, and its chat is not being read.
    active: bool,
    /// The chat last sent to the worker, so a change is sent once.
    reported_chat: Option<ShownChat>,
    _activation: Subscription,
    _release: Subscription,
}

impl MainView {
    pub fn new(
        state: Entity<AppState>,
        nav: Nav,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let screens = Screens {
            chat: cx.new(|cx| ChatView::new(state.clone(), window, cx)),
            tasks: cx.new(|cx| TasksView::new(state.clone(), window, cx)),
            automations: cx.new(|cx| AutomationsView::new(state.clone(), window, cx)),
            settings: cx.new(|cx| SettingsView::new(state.clone(), cx)),
            timeline: cx.new(|cx| TimelineView::new(state.clone(), cx)),
            dashboards: cx.new(|cx| DashboardsView::new(state.clone(), cx)),
            captures: cx.new(|cx| ScreenView::new(state.clone(), window, cx)),
            actions: cx.new(|cx| ActionsView::new(state.clone(), cx)),
            notifications: cx.new(|cx| NotificationsView::new(state.clone(), cx)),
            browse: [Kind::Alerts, Kind::Agents, Kind::Memory, Kind::Transcripts]
                .into_iter()
                .map(|kind| (kind, cx.new(|cx| BrowseView::new(state.clone(), kind, window, cx))))
                .collect(),
            onboarding: cx.new(|cx| OnboardingView::new(state.clone(), cx)),
        };
        let view = Self::from_screens(state, nav, screens, window, cx);
        view.watch_chrome(cx);
        view
    }

    /// Reads the background, the pet's name, the journal switch and the Agents and Alerts counts now and every half minute. The name
    /// and background are kept, so the next start shows them before the host answers. Until the first read works it asks every 3 seconds.
    fn watch_chrome(&self, cx: &mut Context<Self>) {
        cx.spawn(async move |this, cx| {
            let mut first_read_done = false;
            loop {
                let Ok(setup) = this.update(cx, |this, cx| this.state.read(cx).setup.clone()) else {
                    return;
                };
                if let Some(setup) = setup {
                    if !first_read_done {
                        let saved = Chrome::from_saved(&setup.settings.load());
                        let _ = this.update(cx, |this, cx| {
                            this.state.update(cx, |state, cx| {
                                if state.chrome == Chrome::default() {
                                    state.chrome = saved;
                                    cx.notify();
                                }
                            })
                        });
                    }
                    let client = setup.client.clone();
                    let read = cx
                        .background_spawn(async move {
                            (
                                client.settings().ok().map(|s| Chrome::from_settings(&s)),
                                client.agent_sessions().ok().map(|a| a.len()),
                                client.alerts().ok().map(|a| a.len()),
                            )
                        })
                        .await;
                    if let Some(chrome) = &read.0 {
                        first_read_done = true;
                        chrome.remember(&setup.settings);
                    }
                    let ok = this.update(cx, |this, cx| {
                        this.state.update(cx, |state, cx| {
                            if let Some(chrome) = read.0 {
                                state.chrome = chrome;
                            }
                            if let Some(n) = read.1 {
                                state.counts.agents = n;
                            }
                            if let Some(n) = read.2 {
                                state.counts.alerts = n;
                            }
                            cx.notify();
                        });
                    });
                    if ok.is_err() {
                        return;
                    }
                    // Tracking turned off somewhere else: the Agents list is gone, so leave it.
                    let _ = this.update(cx, |this, cx| {
                        let agents_on = this.state.read(cx).chrome.agents_on;
                        if this.nav.leave_agents_when_off(agents_on) {
                            cx.notify();
                        }
                    });
                }
                let wait = if first_read_done { 30 } else { 3 };
                cx.background_executor().timer(std::time::Duration::from_secs(wait)).await;
            }
        })
        .detach();
    }

    /// A window around screens the caller built, for the previews.
    pub fn from_screens(
        state: Entity<AppState>,
        nav: Nav,
        screens: Screens,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        cx.observe(&state, |this, _, cx| {
            this.sync_pets(cx);
            this.report_open_chat(cx);
            cx.notify();
        })
        .detach();
        // A change of the system appearance redraws the window in the other palette.
        cx.observe_window_appearance(window, |_, _, cx| cx.notify())
            .detach();
        let done = cx.subscribe_in(
            &screens.onboarding,
            window,
            |this, _, _: &OnboardingDone, window, cx| {
                this.nav.finish_onboarding();
                this.focus_screen(window, cx);
                cx.notify();
            },
        );
        // "Set up in Settings" on the last step opens the page of the step that was skipped.
        let onboarding_settings = cx.subscribe_in(
            &screens.onboarding,
            window,
            |this, _, event: &OnboardingSettings, window, cx| {
                let tab = event.0;
                this.open_settings(window, cx);
                this.screens.settings.update(cx, |v, cx| v.open_tab(tab, cx));
            },
        );
        // The chat header's settings button shows Settings.
        let settings = cx.subscribe_in(&screens.chat, window, |this, _, _: &OpenSettings, window, cx| {
            this.open_settings(window, cx);
        });
        // A "Connect <App>" link under a reply opens Connect apps at that app's step.
        let connect_link = cx.subscribe_in(&screens.chat, window, |this, _, event: &crate::chat_view::ConnectApp, window, cx| {
            this.open_settings(window, cx);
            let slug = event.0.clone();
            this.screens.settings.update(cx, |v, cx| v.open_connect(&slug, cx));
        });
        // A summary sent from the Timeline is answered in the chat.
        let summary = cx.subscribe_in(&screens.timeline, window, |this, _, _: &OpenChat, window, cx| {
            this.select(NavItem::Chat, window, cx);
        });
        // So is a "chat" effect of a dashboard's button.
        let dashboard_chat = cx.subscribe_in(&screens.dashboards, window, |this, _, _: &OpenChat, window, cx| {
            this.select(NavItem::Chat, window, cx);
        });
        // The Memory list's empty state opens the Memory tab of Settings.
        let memory_settings = screens.browse.iter().find(|(k, _)| *k == Kind::Memory).map(|(_, view)| {
            cx.subscribe_in(view, window, |this, _, _: &crate::browse_view::OpenMemorySettings, window, cx| {
                this.open_settings(window, cx);
                this.screens.settings.update(cx, |v, cx| v.open_memory_tab(cx));
            })
        });
        let memory_sections = screens.browse.iter().find(|(k, _)| *k == Kind::Memory).map(|(_, view)| {
            cx.subscribe_in(view, window, |this, _, event: &crate::browse_view::OpenSection, window, cx| {
                this.select(event.0, window, cx);
            })
        });
        let transcripts_ask = screens.browse.iter().find(|(k, _)| *k == Kind::Transcripts).map(|(_, view)| {
            cx.subscribe_in(view, window, |this, _, event: &crate::browse_view::AttachToChat, window, cx| {
                this.select(NavItem::Chat, window, cx);
                let files = event.0.clone();
                this.screens.chat.update(cx, |chat, cx| chat.attach_paths(files, cx));
            })
        });
        let screen_settings = cx.subscribe_in(&screens.captures, window, |this, _, _: &crate::screen_view::OpenSettings, window, cx| {
            this.open_settings(window, cx);
        });
        let open_memory = cx.subscribe_in(&screens.settings, window, |this, _, _: &crate::settings_view::OpenMemory, window, cx| {
            this.select(NavItem::Memory, window, cx);
        });
        // "Build a new pet" sent its request: show that pet's chat.
        let open_pet_chat = cx.subscribe_in(&screens.settings, window, |this, _, event: &crate::settings_view::OpenPetChat, window, cx| {
            let pets = this.state.read(cx).pets.pets().to_vec();
            this.leave_inbox(cx);
            this.nav.open_chat_for(Some(&event.0), &pets);
            this.push_pet(cx);
            this.select(NavItem::Chat, window, cx);
        });
        let open_screen = cx.subscribe_in(&screens.settings, window, |this, _, _: &crate::settings_view::OpenScreen, window, cx| {
            this.select(NavItem::Screen, window, cx);
        });
        // The sidebar lists the dashboards, so it redraws when they change, and a deleted one is left.
        let dashboards_watch = vec![
            cx.observe(&screens.dashboards, |_, _, cx| cx.notify()),
            cx.subscribe_in(&screens.dashboards, window, |this, _, _: &crate::dashboards_view::Deleted, window, cx| {
                this.select(NavItem::Chat, window, cx);
            }),
        ];
        let notification_links = cx.subscribe_in(&screens.notifications, window, |this, _, event: &crate::browse_view::OpenSection, window, cx| {
            this.select(event.0, window, cx);
        });
        // With "Auto-hide chat when not in focus" on, the window closes when another app takes the focus. The setting is read here each
        // time, so a change applies without a restart.
        let auto_hide = cx.observe_window_activation(window, |this, window, cx| {
            if window.is_window_active() {
                return;
            }
            let holds = Holds {
                dialog_open: ui::dialog_open(),
                capture_running: crate::meeting_panel::recording(),
                voice_busy: this.screens.chat.read(cx).voice_busy(),
                other_window_active: cx.active_window().is_some_and(|other| other != window.window_handle()),
            };
            if should_auto_hide(this.state.read(cx).auto_hide, holds) {
                // The chat and the draft stay in the state, and the next window opens on them.
                this.screens.chat.update(cx, |chat, cx| chat.stash_draft(cx));
                window.remove_window();
            }
        });
        let mut view = Self {
            state,
            nav,
            screens,
            _done: done,
            _onboarding_settings: onboarding_settings,
            _settings: settings,
            _connect_link: connect_link,
            _summary: summary,
            _dashboard_chat: dashboard_chat,
            _memory_settings: memory_settings,
            _memory_sections: memory_sections,
            _transcripts_ask: transcripts_ask,
            _screen_settings: screen_settings,
            _open_memory: open_memory,
            _open_pet_chat: open_pet_chat,
            _open_screen: open_screen,
            _notification_links: notification_links,
            _auto_hide: auto_hide,
            _dashboards: dashboards_watch,
            settings_open: false,
            settings_focus: cx.focus_handle(),
            resize: None,
            header_press: None,
            menu: None,
            active: window.is_window_active(),
            reported_chat: None,
            _activation: cx.observe_window_activation(window, |this, window, cx| {
                this.active = window.is_window_active();
                this.report_open_chat(cx);
            }),
            // A closed window shows no chat. The worker would otherwise hold notifications for a chat nobody sees.
            _release: cx.on_release(|this, cx| {
                if this.reported_chat.take().is_some() {
                    this.state.read(cx).chat_on_screen(None);
                }
                // Closing the window leaves the Inbox: what was ticked there joins Resolved today.
                this.state.update(cx, |state, _| state.end_inbox_visit());
            }),
        };
        // Each screen takes the focus when it is built. The one on show must have it.
        view.focus_screen(window, cx);
        view.sync_pets(cx);
        view.watch_chat(cx);
        view
    }

    /// The pets changed. The nav picks the first pet when its own is gone, and the chats follow the nav.
    fn sync_pets(&mut self, cx: &mut Context<Self>) {
        let pets = self.state.read(cx).pets.pets().to_vec();
        self.nav.sync_pets(&pets);
        self.push_pet(cx);
    }

    /// Tells the chats which pet the nav shows. Nothing is sent when they agree, so the state's own change does not come back here.
    fn push_pet(&self, cx: &mut Context<Self>) {
        let Some(id) = self.nav.pet().map(str::to_string) else {
            return;
        };
        if self.state.read(cx).pets.selected() != Some(id.as_str()) {
            self.state.update(cx, |state, cx| {
                state.pets.select(&id);
                cx.notify();
            });
        }
    }

    /// The chat the person is looking at: the selected pet's, while the window has the keyboard focus and shows Chat.
    fn open_chat(&self, cx: &Context<Self>) -> Option<ShownChat> {
        if !self.active || self.nav.screen() != Screen::Chat {
            return None;
        }
        let state = self.state.read(cx);
        Some(ShownChat::of(state.pets.selected_agent(), state.chat().approvals()))
    }

    /// Sends the open chat to the worker when it changed: the window was focused, minimized or closed, the section or the pet changed,
    /// or a card came or went.
    fn report_open_chat(&mut self, cx: &mut Context<Self>) {
        let open = self.open_chat(cx);
        if open != self.reported_chat {
            self.reported_chat = open.clone();
            self.state.read(cx).chat_on_screen(open);
        }
    }

    /// Whether the chat is on screen decides if a reply that ends is seen.
    fn watch_chat(&self, cx: &mut Context<Self>) {
        let watching = self.nav.screen() == Screen::Chat;
        self.state.update(cx, |state, _| state.pets.set_watching(watching));
    }

    /// Shows one pet's chat in this window.
    fn select_pet(&mut self, id: &str, window: &mut Window, cx: &mut Context<Self>) {
        self.nav.select_pet(id);
        self.push_pet(cx);
        self.select(NavItem::Chat, window, cx);
    }

    #[cfg(test)]
    pub fn header_pressed(&self) -> bool {
        self.header_press.is_some()
    }

    #[cfg(test)]
    pub fn nav(&self) -> &Nav {
        &self.nav
    }

    /// Test hook: shows `item`, or with none the Settings dialog, and on Settings the `tab`, as a click on the sidebar and the tab would.
    #[cfg(feature = "e2e-hooks")]
    pub fn e2e_open(&mut self, item: Option<NavItem>, tab: Option<ironpet_shell_core::setup::SettingsTab>, window: &mut Window, cx: &mut Context<Self>) {
        match item {
            Some(item) => self.select(item, window, cx),
            None => self.open_settings(window, cx),
        }
        if let Some(tab) = tab {
            self.screens.settings.update(cx, |v, cx| v.open_tab(tab, cx));
        }
    }

    /// A recording or a transcription of the chat is under way, which a restart would cut off.
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn voice_busy(&self, cx: &gpui::App) -> bool {
        self.screens.chat.read(cx).voice_busy()
    }

    /// Test hook: the Settings view.
    #[cfg(feature = "e2e-hooks")]
    pub fn e2e_settings(&self) -> Entity<SettingsView> {
        self.screens.settings.clone()
    }

    /// Shows the item a tray action, the hotkey or a notification click names. For Chat, a notification's pet choice picks the pet. A new window may not know the pets yet, so the nav keeps the
    /// id until the list arrives.
    pub fn open_for(&mut self, target: Target, pet: &PetChoice, window: &mut Window, cx: &mut Context<Self>) {
        if let (Target::Chat, PetChoice::Of(id)) = (target, pet) {
            let pets = self.state.read(cx).pets.pets().to_vec();
            self.leave_inbox(cx);
            self.nav.open_chat_for(id.as_deref(), &pets);
            self.push_pet(cx);
        }
        match NavItem::for_target(target) {
            Some(item) => self.select(item, window, cx),
            // A Settings page opens as the dialog over the item that is selected.
            None => self.open_settings(window, cx),
        }
        if target == Target::Integrations {
            self.screens.settings.update(cx, |v, cx| v.open_integrations_tab(cx));
        }
        if target == Target::DesktopAgent {
            self.screens.settings.update(cx, |v, cx| v.open_desktop_agent_tab(cx));
        }
        if target == Target::Meetings {
            // The pet menu asked for a start: Settings shows Meetings and presses Start, as the Start buttons do.
            if let Some(app) = self.state.update(cx, |s, _| s.pending_meeting_start.take()) {
                self.screens.settings.update(cx, |v, cx| v.open_meetings_and_start(app, cx));
            }
        }
        if target == Target::ScreenSettings {
            self.screens.settings.update(cx, |v, cx| v.open_screen_tab(cx));
        }
        if target == Target::Notifications {
            if let Some(id) = self.state.update(cx, |s, _| s.pending_notification.take()) {
                self.screens.notifications.update(cx, |v, cx| v.show(id, cx));
            }
        }
    }

    /// Leaving the Inbox ends its visit: what the person ticked there joins Resolved today.
    fn leave_inbox(&mut self, cx: &mut Context<Self>) {
        if self.nav.selected() == NavItem::Tasks {
            self.state.update(cx, |state, _| state.end_inbox_visit());
        }
    }

    /// Shows Settings as a dialog over the screen that is selected. The selected item stays. Opening it again leaves it open.
    fn open_settings(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.nav.screen() == Screen::Onboarding {
            return;
        }
        if !self.settings_open {
            self.settings_open = true;
            self.screens.settings.update(cx, |s, cx| s.refresh(cx));
        }
        self.settings_focus.focus(window, cx);
        cx.notify();
    }

    /// Closes the Settings dialog and gives the keyboard back to the screen behind it.
    fn close_settings(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.settings_open = false;
        self.focus_screen(window, cx);
        cx.notify();
    }

    /// Esc in the dialog: a pop-up menu or sheet of a page closes first, then the dialog.
    fn escape_settings(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.screens.settings.update(cx, |s, cx| s.close_overlay(cx)) {
            self.close_settings(window, cx);
        }
    }

    #[cfg(feature = "previews")]
    pub fn preview_open_settings(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.open_settings(window, cx);
    }

    /// Whether the sidebar row of this pet is the highlighted one.
    #[cfg(test)]
    pub fn pet_row_selected(&self, id: &str, _cx: &gpui::App) -> bool {
        self.nav.selected() == NavItem::Chat && self.nav.pet() == Some(id) && self.nav.screen() != Screen::Onboarding
    }

    #[cfg(test)]
    pub fn settings_open(&self) -> bool {
        self.settings_open
    }

    fn select(&mut self, item: NavItem, window: &mut Window, cx: &mut Context<Self>) {
        // Showing an item closes the Settings dialog over the one before.
        self.settings_open = false;
        // An open dashboard runs only while it is on screen. Leaving it tells the host to stop its instance.
        if item != NavItem::Dashboards && self.nav.selected() == NavItem::Dashboards {
            self.screens.dashboards.update(cx, |v, cx| v.leave(cx));
        }
        if item != NavItem::Tasks {
            self.leave_inbox(cx);
        }
        self.nav.select(item);
        if item == NavItem::Timeline {
            self.screens.timeline.update(cx, |v, cx| v.reload(cx));
        }
        if item == NavItem::Notifications {
            self.screens.notifications.update(cx, |v, cx| v.reload(cx));
        }
        if item == NavItem::Screen {
            self.screens.captures.update(cx, |v, cx| v.reload(cx));
        }
        if item == NavItem::Dashboards {
            self.screens.dashboards.update(cx, |v, cx| v.reload(cx));
        }
        // A list is read again each time it is opened, so it shows what the host holds now.
        if let Screen::Browse(kind) = item.screen() {
            if let Some((_, view)) = self.screens.browse.iter().find(|(k, _)| *k == kind) {
                view.update(cx, |v, cx| v.reload(cx));
            }
        }
        self.watch_chat(cx);
        self.report_open_chat(cx);
        self.focus_screen(window, cx);
        cx.notify();
    }

    fn focus_screen(&self, window: &mut Window, cx: &mut Context<Self>) {
        if self.settings_open {
            self.settings_focus.focus(window, cx);
            return;
        }
        let handle = match self.nav.screen() {
            Screen::Chat => self.screens.chat.focus_handle(cx),
            Screen::Tasks => self.screens.tasks.focus_handle(cx),
            Screen::Automations => self.screens.automations.focus_handle(cx),
            Screen::Timeline => self.screens.timeline.focus_handle(cx),
            Screen::Dashboards => self.screens.dashboards.focus_handle(cx),
            Screen::Captures => self.screens.captures.focus_handle(cx),
            Screen::Actions => self.screens.actions.focus_handle(cx),
            Screen::Notifications => self.screens.notifications.focus_handle(cx),
            Screen::Browse(kind) => match self.screens.browse.iter().find(|(k, _)| *k == kind) {
                Some((_, view)) => view.focus_handle(cx),
                None => return,
            },
            // The first-run screens have no text field.
            Screen::Onboarding => return,
        };
        handle.focus(window, cx);
    }

    /// Whether the sidebar is the icon rail now. During a drag this follows the pointer.
    fn shows_rail(&self) -> bool {
        self.resize.map_or(self.nav.collapsed(), |r| r.width < RAIL_SNAP)
    }

    fn sidebar_width(&self) -> f32 {
        match self.resize {
            Some(r) if r.width < RAIL_SNAP => r.width,
            Some(r) => r.width.max(SIDEBAR_MIN),
            None if self.nav.collapsed() => RAIL_WIDTH,
            None => self.nav.width() * Self::sidebar_growth(),
        }
    }

    /// The sidebar grows with the Text size, so its labels keep room. It never shrinks below the saved width.
    fn sidebar_growth() -> f32 {
        // Labels such as "Notifications" are wide, so the sidebar grows faster than the text.
        ui::text_scale().max(1.0).powf(1.5)
    }

    fn end_resize(&mut self, cx: &mut Context<Self>) {
        if let Some(r) = self.resize.take() {
            self.nav.finish_resize(r.width / Self::sidebar_growth());
            cx.notify();
        }
    }

    /// The strip on the sidebar's edge that takes the drag. While a drag goes on it covers the window, so the pointer may leave the
    /// edge.
    fn resize_handle(&self, cx: &mut Context<Self>) -> impl IntoElement {
        let dragging = self.resize.is_some();
        let width = self.sidebar_width();
        div()
            .id("sidebar-resize")
            .absolute()
            .top_0()
            .occlude()
            .cursor(CursorStyle::ResizeLeftRight)
            .map(|d| if dragging { d.left_0().size_full() } else { d.left(px(width - 4.0)).w(px(9.0)).h_full() })
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(move |this, event: &MouseDownEvent, _, cx| {
                    this.resize = Some(Resize { start_x: f32::from(event.position.x), start_width: width, width });
                    cx.notify();
                }),
            )
            .on_mouse_move(cx.listener(|this, event: &MouseMoveEvent, _, cx| {
                let Some(r) = this.resize.as_mut() else { return };
                r.width = (r.start_width + f32::from(event.position.x) - r.start_x).clamp(RAIL_WIDTH, SIDEBAR_MAX * Self::sidebar_growth());
                cx.notify();
            }))
            .on_mouse_up(MouseButton::Left, cx.listener(|this, _: &MouseUpEvent, _, cx| this.end_resize(cx)))
            .on_mouse_up_out(MouseButton::Left, cx.listener(|this, _: &MouseUpEvent, _, cx| this.end_resize(cx)))
    }

    /// One line of a right-click menu.
    fn menu_line(id: impl Into<gpui::ElementId>, label: impl Into<SharedString>, checked: bool, enabled: bool, colour: u32) -> gpui::Stateful<gpui::Div> {
        div()
            .id(id)
            .flex()
            .items_center()
            .gap_1p5()
            .h(px(24.0))
            .px_1p5()
            .rounded(px(5.0))
            .text_size(crate::ui::tpx(13.0))
            .text_color(rgb(colour))
            .when(!enabled, |d| d.opacity(0.45))
            .when(enabled, |d| d.cursor_pointer().hover(|s| s.bg(ui::hover_fill())))
            .child(
                div().w(px(14.0)).flex_none().when(checked, |d| {
                    d.child(svg().path("icons/check.svg").size(px(12.0)).text_color(rgb(colour)))
                }),
            )
            .child(label.into())
    }

    /// The open right-click menu, over a layer that closes it.
    fn sidebar_menu(&self, cx: &mut Context<Self>) -> Option<impl IntoElement> {
        let (at, menu) = self.menu.clone()?;
        let p = ui::palette();
        let mut panel = div()
            .id("sidebar-menu")
            .occlude()
            .w(px(200.0))
            .p_1()
            .flex()
            .flex_col()
            .rounded(px(8.0))
            .bg(ui::popover_bg())
            .border_1()
            .border_color(ui::popover_edge())
            .shadow_lg();
        match menu {
            SidebarMenu::Sections => {
                let (journal, agents) = self.state.read(cx).chrome.nav_flags();
                for (ix, item) in self.nav.arranged_for(journal, agents).into_iter().enumerate() {
                    let shown = !self.nav.is_hidden(item);
                    let line = Self::menu_line(("section", ix), item.label(), shown, item != NavItem::Chat, p.text);
                    panel = panel.child(line.on_click(cx.listener(move |this, _, _, cx| {
                        if item != NavItem::Chat {
                            this.nav.toggle_hidden(item);
                            this.menu = None;
                            cx.notify();
                        }
                    })));
                }
            }
            SidebarMenu::Dashboard(id) => {
                let other = id.clone();
                panel = panel
                    .child(Self::menu_line("dash-icon", "Edit dashboard\u{2026}", false, true, p.text).debug_selector(|| "dash-icon".to_string()).on_click(cx.listener(move |this, _, window, cx| {
                        this.menu = None;
                        this.select_dashboard(&id, window, cx);
                        this.screens.dashboards.update(cx, |v, cx| v.open_editor(cx));
                    })))
                    .child(div().my_1().h(px(1.0)).bg(ui::divider()))
                    .child(Self::menu_line("dash-delete", "Delete dashboard\u{2026}", false, true, p.bad).on_click(cx.listener(move |this, _, window, cx| {
                        this.menu = None;
                        this.select_dashboard(&other, window, cx);
                        this.screens.dashboards.update(cx, |v, cx| v.ask_delete(cx));
                    })));
            }
        }
        let close = |this: &mut Self, _: &MouseDownEvent, _: &mut Window, cx: &mut Context<Self>| {
            this.menu = None;
            cx.notify();
        };
        Some(
            div()
                .id("sidebar-menu-backdrop")
                .absolute()
                .top_0()
                .left_0()
                .size_full()
                .occlude()
                .on_mouse_down(MouseButton::Left, cx.listener(close))
                .on_mouse_down(MouseButton::Right, cx.listener(close))
                .child(ui::overlay_at(at, panel)),
        )
    }

    fn item_row(&self, item: NavItem, ix: usize, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let collapsed = self.shows_rail();
        let selected = self.nav.selected() == item && self.nav.screen() != Screen::Onboarding;
        let badge = Nav::badge(item, &self.state.read(cx).badges());
        let light = ui::mode() == Mode::Light;
        // The selected row is a translucent grey fill. In the rail it is a square tinted with the accent.
        let fill = if !selected {
            gpui::rgba(0x00000000)
        } else if collapsed {
            gpui::rgba((p.accent << 8) | 0x47)
        } else if light {
            gpui::rgba(0x00000018)
        } else {
            gpui::rgba(0xffffff26)
        };
        let icon_colour = if collapsed && selected { p.accent } else { p.text };
        div()
            .id((item.label(), 0usize))
            .relative()
            .flex()
            .items_center()
            .gap_2()
            .h(px(28.0))
            .px_2p5()
            .rounded_md()
            .bg(fill)
            .text_color(rgb(p.text))
            .cursor_pointer()
            .when(collapsed, |row| row.justify_center().px_0().mx_auto().w(px(40.0)).h(px(38.0)))
            .on_click(cx.listener(move |this, _, window, cx| this.select(item, window, cx)))
            .when(collapsed, |row| row.tooltip(move |_, cx| cx.new(|_| RowLabel(item.label().into())).into()))
            .on_drag(DragSection(item, ix, None), |drag, _, _, cx| {
                let name = drag.0.label();
                cx.new(|_| RowLabel(name.into()))
            })
            .drag_over::<DragSection>(move |style, drag, _, _| drop_line(style, drag.1, ix))
            .on_drop(cx.listener(move |this, drag: &DragSection, _, cx| {
                this.nav.move_section(drag.0, item);
                cx.notify();
            }))
            .child(
                svg()
                    .path(icon_path(item))
                    .size(px(if collapsed { RAIL_ICON } else { ROW_ICON }))
                    .flex_none()
                    .text_color(rgb(icon_colour)),
            )
            .when(!collapsed, |row| {
                row.child(div().flex_1().min_w_0().truncate().text_size(crate::ui::tpx(13.0)).child(item.label()))
                    .when_some(badge, |row, count| {
                        row.child(
                            div()
                                .px_1p5()
                                .rounded_full()
                                .bg(ui::hover_fill())
                                .text_size(crate::ui::tpx(11.0))
                                .text_color(rgb(p.muted))
                                .child(count.to_string()),
                        )
                    })
            })
            .when(collapsed, |row| {
                row.when_some(badge, |row, count| {
                    row.child(
                        div()
                            .absolute()
                            .top(px(-2.0))
                            .right(px(-2.0))
                            .min_w(px(16.0))
                            .h(px(16.0))
                            .px_1()
                            .flex()
                            .items_center()
                            .justify_center()
                            .rounded_full()
                            .bg(rgb(p.accent))
                            .text_size(crate::ui::tpx(10.0))
                            .font_weight(gpui::FontWeight::BOLD)
                            .text_color(rgb(p.on_accent))
                            .child(count.to_string()),
                    )
                })
            })
    }

    /// The Settings button at the bottom of the sidebar. It opens the dialog and is never the selected row.
    fn settings_row(&self, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let collapsed = self.shows_rail();
        div()
            .id("settings-row")
            .debug_selector(|| "settings-row".to_string())
            .relative()
            .flex()
            .items_center()
            .gap_2()
            .h(px(28.0))
            .px_2p5()
            .rounded_md()
            .text_color(rgb(p.text))
            .cursor_pointer()
            .hover(|row| row.bg(ui::hover_fill()))
            .when(collapsed, |row| row.justify_center().px_0().mx_auto().w(px(40.0)).h(px(38.0)))
            .on_click(cx.listener(|this, _, window, cx| this.open_settings(window, cx)))
            .when(collapsed, |row| row.tooltip(|_, cx| cx.new(|_| RowLabel("Settings".into())).into()))
            .child(svg().path(crate::assets::SETTINGS_ICON).size(px(if collapsed { RAIL_ICON } else { ROW_ICON })).flex_none().text_color(rgb(p.text)))
            .when(!collapsed, |row| row.child(div().flex_1().min_w_0().truncate().text_size(crate::ui::tpx(13.0)).child("Settings")))
    }

    /// The row of one pet where Chat is: its face, its name and, on the right, whether it is answering or needs the person.
    fn pet_row(&self, row: &PetRow, ix: usize, chat_slot: usize, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let collapsed = self.shows_rail();
        let state = self.state.read(cx);
        let selected = self.nav.selected() == NavItem::Chat && self.nav.pet() == Some(row.id.as_str()) && self.nav.screen() != Screen::Onboarding;
        let status = state.pets.row_state(&row.id);
        let face = state
            .faces
            .get(&row.id)
            .and_then(|sheet| sheet.frames(&AtlasRow::idle()))
            .and_then(|frames| frames.first().cloned());
        let light = ui::mode() == Mode::Light;
        let fill = if !selected {
            gpui::rgba(0x00000000)
        } else if collapsed {
            gpui::rgba((p.accent << 8) | 0x40)
        } else if light {
            gpui::rgba(0x00000018)
        } else {
            gpui::rgba(0xffffff26)
        };
        let size = if collapsed { 24.0 } else { 16.0 };
        let id = row.id.clone();
        let name = gpui::SharedString::from(row.name.clone());
        let face = match face {
            Some(frame) => gpui::img(frame).h(px(size)).w(px(size * CELL_WIDTH as f32 / CELL_HEIGHT as f32)).flex_none().into_any_element(),
            None => svg().path("icons/paw.svg").size(px(size)).flex_none().text_color(rgb(p.text)).into_any_element(),
        };
        let dots = || {
            div().flex_none().flex().items_center().gap(px(2.0)).children((0..3).map(|_| div().size(px(3.0)).rounded_full().bg(rgb(p.muted))))
        };
        div()
            .id(("nav", ix))
            .relative()
            .flex()
            .items_center()
            .gap_2()
            .h(px(28.0))
            .px_2p5()
            .rounded_md()
            .bg(fill)
            .text_color(rgb(p.text))
            .cursor_pointer()
            .when(collapsed, |row| row.justify_center().px_0().mx_auto().w(px(40.0)).h(px(38.0)))
            .tooltip(ui::tooltip(name.clone()))
            .debug_selector({
                let id = id.clone();
                move || format!("pet-row-{id}")
            })
            .on_click({
                let id = id.clone();
                cx.listener(move |this, _, window, cx| this.select_pet(&id, window, cx))
            })
            // A pet row is Chat's place in the sidebar: dragging it moves Chat, and a drop on it is a drop on Chat.
            .on_drag(DragSection(NavItem::Chat, chat_slot, Some(id.clone())), |drag, _, _, cx| {
                let name = drag.0.label();
                cx.new(|_| RowLabel(name.into()))
            })
            .drag_over::<DragSection>(move |style, drag, _, _| drop_line(style, drag.1, chat_slot))
            .on_drop(cx.listener(move |this, drag: &DragSection, window, cx| {
                if drag.2.as_deref() == Some(id.as_str()) {
                    // The press started here and moved a little: it was a click.
                    this.select_pet(&id, window, cx);
                } else {
                    this.nav.move_section(drag.0, NavItem::Chat);
                    cx.notify();
                }
            }))
            .child(face)
            .when(!collapsed, |r| {
                r.child(div().flex_1().min_w_0().overflow_hidden().whitespace_nowrap().text_ellipsis().text_size(crate::ui::tpx(13.0)).child(name))
                    .when(status == RowState::Working, |r| r.child(dots()))
                    .when(status == RowState::Attention, |r| r.child(div().flex_none().size(px(8.0)).rounded_full().bg(rgb(p.accent))))
            })
            .when(collapsed, |r| {
                // The mark of a working pet takes the attention dot's place, in the upper right corner of the icon.
                let corner = || div().absolute().top(px(RAIL_MARK_INSET)).right(px(RAIL_MARK_INSET)).size(px(RAIL_MARK_SIZE));
                match rail_mark(status) {
                    RailMark::None => r,
                    RailMark::Spinner => r.child(corner().child(crate::chat_view::spinner(&format!("rail-{ix}"), RAIL_MARK_SIZE))),
                    RailMark::Dot => r.child(corner().rounded_full().bg(rgb(p.accent))),
                }
            })
    }

    /// Opens one dashboard, as the Mac's sidebar item for it does.
    fn select_dashboard(&mut self, id: &str, window: &mut Window, cx: &mut Context<Self>) {
        self.select(NavItem::Dashboards, window, cx);
        let id = id.to_string();
        self.screens.dashboards.update(cx, |v, cx| v.show(&id, cx));
        cx.notify();
    }

    /// The row of one dashboard: its own icon in its own colour, its title and the count it shows.
    fn dashboard_row(&self, item: crate::dashboards_view::SidebarItem, ix: usize, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let collapsed = self.shows_rail();
        let selected = self.nav.selected() == NavItem::Dashboards && self.screens.dashboards.read(cx).open_id() == Some(item.id.as_str());
        let light = ui::mode() == Mode::Light;
        let fill = if !selected {
            gpui::rgba(0x00000000)
        } else if collapsed {
            gpui::rgba((item.color << 8) | 0x47)
        } else if light {
            gpui::rgba(0x00000018)
        } else {
            gpui::rgba(0xffffff26)
        };
        let id = item.id.clone();
        let (menu_id, drop_id) = (id.clone(), id.clone());
        let title = SharedString::from(item.title.clone());
        let tip = title.clone();
        let full_title = title.clone();
        div()
            .id(gpui::ElementId::from(SharedString::from(format!("dashboard-{id}"))))
            .debug_selector({
                let row = format!("dashboard-{id}");
                move || row.clone()
            })
            .relative()
            .flex()
            .items_center()
            .gap_2()
            .h(px(28.0))
            .px_2p5()
            .rounded_md()
            .bg(fill)
            .text_color(rgb(p.text))
            .cursor_pointer()
            .when(collapsed, |row| row.justify_center().px_0().mx_auto().w(px(40.0)).h(px(38.0)))
            .on_mouse_down(
                MouseButton::Right,
                cx.listener(move |this, event: &MouseDownEvent, _, cx| {
                    this.menu = Some((event.position, SidebarMenu::Dashboard(menu_id.clone())));
                    cx.stop_propagation();
                    cx.notify();
                }),
            )
            .when(collapsed, |row| row.tooltip(move |_, cx| cx.new(|_| RowLabel(tip.clone())).into()))
            .when(!collapsed, |row| row.tooltip(ui::tooltip(full_title)))
            .on_drag(DragDashboard(id.clone(), ix), move |_, _, _, cx| cx.new(|_| RowLabel(title.clone())))
            .drag_over::<DragDashboard>(move |style, drag, _, _| drop_line(style, drag.1, ix))
            .on_drop(cx.listener(move |this, drag: &DragDashboard, _, cx| {
                let shown = this.dashboards(cx).into_iter().map(|d| d.id).collect();
                this.nav.move_dashboard(shown, &drag.0, &drop_id);
                cx.notify();
            }))
            .on_click(cx.listener(move |this, _, window, cx| this.select_dashboard(&id, window, cx)))
            .child(svg().path(item.icon).size(px(if collapsed { RAIL_ICON } else { ROW_ICON })).flex_none().text_color(rgb(item.color)))
            .when(!collapsed, |row| {
                row.child(div().flex_1().min_w_0().overflow_hidden().whitespace_nowrap().text_ellipsis().text_size(crate::ui::tpx(13.0)).child(gpui::SharedString::from(item.title.clone())))
                    .when_some(dashboard_badge(item.count), |row, count| {
                        row.child(div().flex_none().px_1p5().rounded_full().bg(ui::hover_fill()).text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(count.to_string()))
                    })
            })
            .when(collapsed, |row| {
                row.when_some(dashboard_badge(item.count), |row, count| {
                    row.child(
                        div()
                            .absolute()
                            .top(px(-2.0))
                            .right(px(-2.0))
                            .min_w(px(16.0))
                            .h(px(16.0))
                            .px_1()
                            .flex()
                            .items_center()
                            .justify_center()
                            .rounded_full()
                            .bg(rgb(p.accent))
                            .text_size(crate::ui::tpx(10.0))
                            .font_weight(gpui::FontWeight::BOLD)
                            .text_color(rgb(p.on_accent))
                            .child(count.to_string()),
                    )
                })
            })
    }

    /// The dashboards in the order the person gave them.
    fn dashboards(&self, cx: &gpui::App) -> Vec<crate::dashboards_view::SidebarItem> {
        self.nav.arrange_dashboards(&self.screens.dashboards.read(cx).sidebar_items(), |d| d.id.clone())
    }

    fn sidebar(&self, cx: &mut Context<Self>) -> impl IntoElement {
        let collapsed = self.shows_rail();
        let column = div()
            .w(px(self.sidebar_width()))
            .h_full()
            .flex_none()
            .flex()
            .flex_col()
            .gap_1()
            .px_2p5()
            .pt(px(if cfg!(target_os = "macos") { ui::HEADER_HEIGHT } else { 16.0 }))
            .pb_3()
            .bg(gpui::rgba(backdrop::veil(ui::mode())))
            .border_r_1()
            .border_color(ui::divider())
            .on_mouse_down(
                MouseButton::Right,
                cx.listener(|this, event: &MouseDownEvent, _, cx| {
                    this.menu = Some((event.position, SidebarMenu::Sections));
                    cx.notify();
                }),
            );
        // The items scroll when the window is too short for them, and Settings stays at the bottom.
        let mut items = div()
            .id("nav-items")
            .flex_1()
            .min_h_0()
            .overflow_y_scroll()
            .flex()
            .flex_col()
            .gap_1();
        let (journal, agents) = self.state.read(cx).chrome.nav_flags();
        let list = self.nav.visible_for(journal, agents);
        // With two or more pets on, each pet has a row where Chat is.
        let pet_rows = self.state.read(cx).pets.rows();
        for (slot, row) in sidebar_rows(&list, pet_rows.len()) {
            items = match row {
                SidebarRow::Pet(n) => items.child(self.pet_row(&pet_rows[n], PET_ROW_BASE + n, slot, cx)),
                SidebarRow::Item(item) => items.child(self.item_row(item, slot, cx)),
            };
        }
        // Each dashboard has its own item after the fixed ones.
        let dashboards = self.dashboards(cx);
        if collapsed && !dashboards.is_empty() {
            items = items.child(div().flex_none().mx_auto().my_1().w(px(28.0)).h(px(1.0)).bg(ui::divider()));
        }
        for (i, item) in dashboards.into_iter().enumerate() {
            items = items.child(self.dashboard_row(item, list.len() + 1 + i, cx));
        }
        // The sidebar folds to the rail with the small button next to Settings.
        let footer = div()
            .flex()
            .items_center()
            .gap_1()
            .when(collapsed, |f| f.flex_col().items_center())
            .child(div().when(!collapsed, |d| d.flex_1()).child(self.settings_row(cx)));
        column.child(items).child(footer)
    }
}

/// The line that shows where a dragged row lands: under the target when it comes from above, over it when it comes from below.
fn drop_line(style: gpui::StyleRefinement, from: usize, to: usize) -> gpui::StyleRefinement {
    let accent = rgb(ui::palette().accent);
    match from.cmp(&to) {
        std::cmp::Ordering::Less => style.border_b_2().border_color(accent),
        std::cmp::Ordering::Greater => style.border_t_2().border_color(accent),
        std::cmp::Ordering::Equal => style,
    }
}

impl Render for MainView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        // The palette is chosen before any screen below draws, so every view of this frame uses the same one.
        ui::set_theme_choice(self.state.read(cx).theme);
        ui::follow_appearance(window);
        // The text size too: `tpx` reads the scale while the pages draw, and `text_sm`, `text_xs` and unsized text follow the rem.
        let scale = self.state.read(cx).text_size.scale();
        ui::set_text_scale(scale);
        window.set_rem_size(px(16.0 * scale));
        let background = self.state.read(cx).chrome.background.clone();
        ui::set_content_width(f32::from(window.viewport_size().width) - self.sidebar_width());
        let root = div()
            .id("main")
            .on_action(cx.listener(|_, _: &crate::app_menu::CloseWindow, window, _| window.remove_window()))
            .on_action(cx.listener(|_, _: &crate::app_menu::Minimize, window, _| window.minimize_window()))
            .on_action(cx.listener(|this, _: &crate::app_menu::OpenSettings, window, cx| this.open_settings(window, cx)))
            .on_action(cx.listener(|this, _: &crate::app_menu::ToggleSidebar, _, cx| {
                this.nav.toggle_collapsed();
                cx.notify();
            }))
            .relative()
            .size_full()
            .flex()
            .bg(rgb(ui::palette().content_bg))
            .text_color(rgb(ui::palette().text))
            // On the Mac the header is the title bar: a drag from it moves the window and a double click zooms it.
            .when(cfg!(target_os = "macos"), |root| {
                // A press in a text field, or on a control that claimed it, is not a press on the title bar. The pages' own focus
                // handling prevents the default on every press, so that cannot be used to tell them apart.
                root.capture_any_mouse_down(|_, _, _| crate::text_input::PRESSED_IN_FIELD.set(false)).on_mouse_down(
                    MouseButton::Left,
                    cx.listener(|this, event: &MouseDownEvent, window, _| this.press_header(event, window)),
                )
                .on_mouse_up(MouseButton::Left, cx.listener(|this, _, _, _| this.header_press = None))
                .on_mouse_move(cx.listener(|this, event: &MouseMoveEvent, window, _| {
                    let Some(start) = this.header_press else { return };
                    if event.pressed_button != Some(MouseButton::Left) {
                        this.header_press = None;
                    } else if header_drag_started(start, event.position) {
                        this.header_press = None;
                        window.start_window_move();
                    }
                }))
            })
            .child(backdrop::backdrop(&background, ui::mode()));
        let screen = self.nav.screen();
        if screen == Screen::Onboarding {
            return root.child(self.screens.onboarding.clone());
        }
        let content = match screen {
            Screen::Chat => self.screens.chat.clone().into_any_element(),
            Screen::Tasks => self.screens.tasks.clone().into_any_element(),
            Screen::Automations => self.screens.automations.clone().into_any_element(),
            Screen::Timeline => self.screens.timeline.clone().into_any_element(),
            Screen::Dashboards => self.screens.dashboards.clone().into_any_element(),
            Screen::Captures => self.screens.captures.clone().into_any_element(),
            Screen::Actions => self.screens.actions.clone().into_any_element(),
            Screen::Notifications => self.screens.notifications.clone().into_any_element(),
            Screen::Browse(kind) => match self.screens.browse.iter().find(|(k, _)| *k == kind) {
                Some((_, view)) => view.clone().into_any_element(),
                None => div().into_any_element(),
            },
            Screen::Onboarding => unreachable!("returned above"),
        };
        root.child(self.sidebar(cx))
            .child(div().flex_1().h_full().min_w(px(0.0)).flex().flex_col().child(div().flex_1().min_h(px(0.0)).child(content)))
            .child(self.resize_handle(cx))
            .children(self.sidebar_menu(cx))
            .children(self.on_server_notice(cx))
            .children(self.settings_open.then(|| self.settings_dialog(window, cx)))
    }
}

impl MainView {
    /// A left press on the window: in the header it starts a move of the window, and a double click zooms it.
    fn press_header(&mut self, event: &MouseDownEvent, window: &mut Window) {
        match header_press(f32::from(event.position.y), event.click_count, crate::text_input::PRESSED_IN_FIELD.get()) {
            HeaderPress::Ignore => {}
            HeaderPress::DoubleClick => window.titlebar_double_click(),
            HeaderPress::Start => self.header_press = Some(event.position),
        }
    }

    /// Settings over the screen: the current view dimmed behind a card with the section list and the page, and a close button.
    fn settings_dialog(&self, window: &Window, cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        let (width, height) = ui::settings_dialog_size(window.viewport_size());
        ui::dialog_scrim()
            .id("settings-dialog")
            .track_focus(&self.settings_focus)
            // The scrim hides the window from its own handler, so the dimmed header still moves the window.
            .when(cfg!(target_os = "macos"), |scrim| {
                scrim
                    .capture_any_mouse_down(|_, _, _| crate::text_input::PRESSED_IN_FIELD.set(false))
                    .on_mouse_down(MouseButton::Left, cx.listener(|this, event: &MouseDownEvent, window, _| this.press_header(event, window)))
            })
            .on_key_down(cx.listener(|this, event: &gpui::KeyDownEvent, window, cx| {
                if event.keystroke.key == "escape" {
                    cx.stop_propagation();
                    this.escape_settings(window, cx);
                }
            }))
            .child(
                // A press on the card is not a press on the title bar behind it. The dimmed rest of the window still drags it.
                ui::claims_press(div().id("settings-card"))
                    .relative()
                    .w(px(width))
                    .h(px(height))
                    .overflow_hidden()
                    .rounded(px(12.0))
                    .bg(ui::dialog_bg())
                    .border_1()
                    .border_color(ui::dialog_edge())
                    .shadow_lg()
                    .debug_selector(|| "settings-card".to_string())
                    .child(self.screens.settings.clone())
                    .child(
                        ui::claims_press(div().id("settings-close"))
                            .debug_selector(|| "settings-close".to_string())
                            .absolute()
                            .top(px(12.0))
                            .right(px(12.0))
                            .size(px(24.0))
                            .flex()
                            .items_center()
                            .justify_center()
                            .rounded_full()
                            .bg(ui::dialog_button())
                            .cursor_pointer()
                            .tooltip(ui::tooltip("Close"))
                            .on_click(cx.listener(|this, _, window, cx| this.close_settings(window, cx)))
                            .child(gpui::svg().path("icons/x.svg").size(px(11.0)).text_color(rgb(p.muted))),
                    ),
            )
            .into_any_element()
    }

    /// "This file is on <server name>: <path>", with a Copy path button, for a file that the server owns and another computer holds.
    fn on_server_notice(&self, cx: &mut Context<Self>) -> Option<gpui::AnyElement> {
        let notice = self.state.read(cx).on_server_file.clone()?;
        let p = ui::palette();
        let path = notice.path.clone();
        Some(
            div()
                .absolute()
                .bottom_4()
                .left_0()
                .right_0()
                .flex()
                .justify_center()
                .child(
                    div()
                        .max_w(px(640.0))
                        .px_3()
                        .py_2()
                        .rounded_md()
                        .bg(ui::popover_bg())
                        .border_1()
                        .border_color(ui::popover_edge())
                        .shadow_md()
                        .flex()
                        .items_center()
                        .gap_3()
                        .text_size(crate::ui::tpx(12.0))
                        .text_color(rgb(p.text))
                        .child(div().flex_1().min_w(px(0.0)).child(SharedString::from(notice.text)))
                        .child(ui::button("on-server-copy", "Copy path", p.text).on_click(cx.listener(move |_, _, _, cx| {
                            cx.write_to_clipboard(gpui::ClipboardItem::new_string(path.clone()));
                        })))
                        .child(ui::button("on-server-dismiss", "Dismiss", p.muted).on_click(cx.listener(|this, _, _, cx| {
                            this.state.update(cx, |state, cx| {
                                state.on_server_file = None;
                                cx.notify();
                            });
                        }))),
                )
                .into_any_element(),
        )
    }
}

#[cfg(test)]
mod rail_tests {
    use super::*;

    #[test]
    fn a_working_pet_shows_a_spinner_and_a_pet_that_needs_you_shows_the_dot() {
        assert_eq!(rail_mark(RowState::None), RailMark::None);
        assert_eq!(rail_mark(RowState::Working), RailMark::Spinner);
        assert_eq!(rail_mark(RowState::Attention), RailMark::Dot);
    }

    #[test]
    fn the_mark_fits_the_icon_clear_of_the_face() {
        // The icon is 40 x 38 px with a 24 px face in the middle. The face's middle is that rect inset by 5 px.
        let (icon_w, icon_h, face) = (40.0_f32, 38.0_f32, 24.0_f32);
        let left = icon_w - RAIL_MARK_INSET - RAIL_MARK_SIZE;
        let face_core_right = (icon_w + face) / 2.0 - 5.0;
        assert!(RAIL_MARK_INSET >= 0.0 && RAIL_MARK_INSET + RAIL_MARK_SIZE <= icon_h);
        assert!(left >= face_core_right, "the mark starts at {left}, the face's middle ends at {face_core_right}");
        assert!((8.0..=10.0).contains(&RAIL_MARK_SIZE));
    }
}

#[cfg(test)]
mod auto_hide_tests {
    use super::*;

    #[test]
    fn the_window_closes_only_when_the_setting_is_on_and_nothing_holds_it() {
        assert!(should_auto_hide(true, Holds::default()));
        assert!(!should_auto_hide(false, Holds::default()), "off: it stays open");
        for held in [
            Holds { dialog_open: true, ..Holds::default() },
            Holds { capture_running: true, ..Holds::default() },
            Holds { voice_busy: true, ..Holds::default() },
            Holds { other_window_active: true, ..Holds::default() },
        ] {
            assert!(!should_auto_hide(true, held));
        }
    }
}

#[cfg(test)]
mod auto_hide_window_tests {
    use super::*;
    use gpui::{TestAppContext, VisualTestContext};

    fn open(cx: &mut TestAppContext, auto_hide: bool) -> (gpui::WindowHandle<MainView>, Entity<AppState>) {
        let (commands, _unused) = std::sync::mpsc::channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.auto_hide = auto_hide;
            let record = ironpet_shell_core::pet_records::PetRecord {
                id: "agent-1".into(),
                number: 1,
                name: "Ghost".into(),
                pet: None,
                agent_cli: "claude".into(),
                model: None,
                instructions: String::new(),
                enabled: true,
            };
            state.pets.set_pets(ironpet_shell_core::pet_chats::sidebar_pets(&[record]));
            state.pets.select("agent-1");
            state
        });
        let window = cx.add_window(|window, cx| MainView::new(state.clone(), Nav::in_memory(false, false), window, cx));
        (window, state)
    }

    #[gpui::test]
    fn another_app_taking_the_focus_closes_the_window_and_keeps_the_draft(cx: &mut TestAppContext) {
        let (window, state) = open(cx, true);
        let mut vcx = VisualTestContext::from_window(window.into(), cx);
        vcx.run_until_parked();
        vcx.update(|window, _| window.activate_window());
        vcx.run_until_parked();
        window.update(&mut vcx, |view, _, cx| view.screens.chat.update(cx, |chat, cx| chat.type_draft("half a message", cx))).unwrap();
        vcx.deactivate_window();
        assert!(window.update(&mut vcx, |_, _, _| ()).is_err(), "the window is gone");
        let kept = state.update(&mut vcx, |state, _| {
            let key = state.pets.routing().key(Some("agent-1"));
            state.pets.slot(&key).draft.clone()
        });
        assert_eq!(kept, "half a message");

        // The next window shows the draft again.
        let reopened = vcx.add_window(|window, cx| MainView::new(state.clone(), Nav::in_memory(false, false), window, cx));
        let shown = reopened.update(&mut vcx, |view, _, cx| view.screens.chat.read(cx).draft(cx)).unwrap();
        assert_eq!(shown, "half a message");
    }

    #[gpui::test]
    fn with_the_setting_off_the_window_stays_open(cx: &mut TestAppContext) {
        let (window, _state) = open(cx, false);
        let mut vcx = VisualTestContext::from_window(window.into(), cx);
        vcx.run_until_parked();
        vcx.update(|window, _| window.activate_window());
        vcx.run_until_parked();
        vcx.deactivate_window();
        assert!(window.update(&mut vcx, |_, _, _| ()).is_ok(), "the window is still open");
    }

    #[gpui::test]
    fn the_text_size_sets_the_scale_and_the_rem_of_the_window_at_once(cx: &mut TestAppContext) {
        let (window, state) = open(cx, false);
        let mut vcx = VisualTestContext::from_window(window.into(), cx);
        vcx.run_until_parked();
        assert_eq!(window.update(&mut vcx, |_, window, _| f32::from(window.rem_size())).unwrap(), 16.0);
        assert_eq!(ui::text_scale(), 1.0);
        state.update(&mut vcx, |state, cx| state.set_text_size(ironpet_shell_core::theme::TextSize::ExtraLarge, cx));
        vcx.run_until_parked();
        vcx.update(|window, _| window.refresh());
        vcx.run_until_parked();
        assert_eq!(ui::text_scale(), 1.3, "the pages draw at the new size without a reopen");
        let rem = window.update(&mut vcx, |_, window, _| f32::from(window.rem_size())).unwrap();
        assert!((rem - 20.8).abs() < 0.01, "the rem follows: {rem}");
    }
}

#[cfg(test)]
mod badge_tests {
    use super::dashboard_badge;

    #[test]
    fn a_dashboard_with_a_count_of_zero_shows_no_badge() {
        assert_eq!(dashboard_badge(None), None);
        assert_eq!(dashboard_badge(Some(0)), None);
        assert_eq!(dashboard_badge(Some(2)), Some(2));
    }
}

#[cfg(test)]
mod header_tests {
    use super::*;

    #[test]
    fn a_press_in_the_header_starts_a_move_and_a_double_click_zooms() {
        let top = ui::HEADER_HEIGHT;
        assert_eq!(header_press(10.0, 1, false), HeaderPress::Start);
        assert_eq!(header_press(top, 1, false), HeaderPress::Start);
        assert_eq!(header_press(10.0, 2, false), HeaderPress::DoubleClick);
        assert_eq!(header_press(top + 1.0, 1, false), HeaderPress::Ignore, "under the header");
        assert_eq!(header_press(top + 1.0, 2, false), HeaderPress::Ignore);
        assert_eq!(header_press(10.0, 1, true), HeaderPress::Ignore, "a field took the press");
        assert_eq!(header_press(10.0, 2, true), HeaderPress::Ignore);
    }

    #[test]
    fn a_drag_of_more_than_three_points_moves_the_window() {
        let at = |x: f32, y: f32| gpui::point(px(x), px(y));
        assert!(!header_drag_started(at(100.0, 20.0), at(100.0, 20.0)));
        assert!(!header_drag_started(at(100.0, 20.0), at(102.0, 22.0)), "under 3 points is still a click");
        assert!(!header_drag_started(at(100.0, 20.0), at(103.0, 20.0)), "exactly 3 points is not enough");
        assert!(header_drag_started(at(100.0, 20.0), at(103.5, 20.0)));
        assert!(header_drag_started(at(100.0, 20.0), at(100.0, 15.0)), "any direction");
    }
}

#[cfg(test)]
mod menu_tests {
    use super::*;
    use gpui::{point, Modifiers, TestAppContext, VisualTestContext};

    #[gpui::test]
    fn a_second_right_click_on_the_sidebar_closes_its_menu(cx: &mut TestAppContext) {
        let (commands, _unused) = std::sync::mpsc::channel();
        let state = cx.new(|_| AppState::new(commands));
        let window = cx.add_window(|window, cx| MainView::new(state.clone(), Nav::in_memory(false, false), window, cx));
        let mut vcx = VisualTestContext::from_window(window.into(), cx);
        let open = |vcx: &mut VisualTestContext| window.update(vcx, |v, _, _| v.menu.is_some()).unwrap();
        // The menu opens at the pointer, so the second click is elsewhere on the sidebar, outside the menu.
        let right = |vcx: &mut VisualTestContext, spot| {
            vcx.simulate_mouse_down(spot, MouseButton::Right, Modifiers::none());
            vcx.simulate_mouse_up(spot, MouseButton::Right, Modifiers::none());
        };
        let (first, second) = (point(px(80.0), px(500.0)), point(px(80.0), px(120.0)));
        assert!(!open(&mut vcx));
        right(&mut vcx, first);
        assert!(open(&mut vcx), "a right click on the sidebar opens the list of sections");
        right(&mut vcx, second);
        assert!(!open(&mut vcx), "a second right click closes it and does not open it again");
        right(&mut vcx, first);
        assert!(open(&mut vcx));
        vcx.simulate_mouse_down(point(px(600.0), px(300.0)), MouseButton::Left, Modifiers::none());
        vcx.simulate_mouse_up(point(px(600.0), px(300.0)), MouseButton::Left, Modifiers::none());
        assert!(!open(&mut vcx), "a click outside closes it");
    }
}

#[cfg(test)]
mod settings_dialog_tests {
    use super::*;
    use gpui::{point, Modifiers, TestAppContext, VisualTestContext};
    use ironpet_shell_core::setup::SettingsTab;

    fn record(id: &str, number: i64, name: &str) -> ironpet_shell_core::pet_records::PetRecord {
        ironpet_shell_core::pet_records::PetRecord {
            id: id.into(),
            number,
            name: name.into(),
            pet: None,
            agent_cli: "claude".into(),
            model: None,
            instructions: String::new(),
            enabled: true,
        }
    }

    /// A main window with the pets Bunny and Cat, Bunny active, and the keys bound as the app binds them.
    fn open(cx: &mut TestAppContext) -> (gpui::WindowHandle<MainView>, Entity<AppState>, VisualTestContext) {
        cx.update(crate::app_menu::install);
        let (commands, _unused) = std::sync::mpsc::channel();
        let state = cx.new(|_| {
            let mut state = AppState::new(commands);
            state.pets.set_pets(ironpet_shell_core::pet_chats::sidebar_pets(&[record("bunny", 1, "Bunny"), record("cat", 2, "Cat")]));
            state.pets.select("bunny");
            state
        });
        let window = cx.add_window(|window, cx| MainView::new(state.clone(), Nav::in_memory(false, false), window, cx));
        let mut vcx = VisualTestContext::from_window(window.into(), cx);
        vcx.run_until_parked();
        (window, state, vcx)
    }

    fn platform_settings_keys() -> &'static str {
        if cfg!(target_os = "macos") {
            "cmd-,"
        } else {
            "ctrl-,"
        }
    }

    fn show(window: gpui::WindowHandle<MainView>, vcx: &mut VisualTestContext, item: NavItem) {
        window.update(vcx, |view, window, cx| view.select(item, window, cx)).unwrap();
        vcx.run_until_parked();
    }

    fn is_open(window: gpui::WindowHandle<MainView>, vcx: &mut VisualTestContext) -> bool {
        window.update(vcx, |view, _, _| view.settings_open()).unwrap()
    }

    fn selected(window: gpui::WindowHandle<MainView>, vcx: &mut VisualTestContext) -> NavItem {
        window.update(vcx, |view, _, _| view.nav().selected()).unwrap()
    }

    #[gpui::test]
    fn a_waiting_bubble_puts_no_band_above_a_screen_and_the_sidebar_counts_it(cx: &mut TestAppContext) {
        use ironpet_shell_core::models::{Bubble, BubbleAction};
        let (window, state, mut vcx) = open(cx);
        let ask = Bubble {
            id: "approval:t1".into(),
            title: "Allow Bash?".into(),
            subtitle: None,
            body: Some("swift test".into()),
            lines: vec![],
            notification_id: None,
            agent_id: None,
            actions: vec![BubbleAction { id: "allow".into(), title: "Allow".into(), style: Some("primary".into()) }],
        };
        state.update(&mut vcx, |s, cx| {
            s.waiting = ironpet_shell_core::waiting::Waiting::from_lists(&[ask], &[], true);
            cx.notify();
        });
        for item in [NavItem::Chat, NavItem::Tasks, NavItem::Automations] {
            show(window, &mut vcx, item);
            let bar = vcx.debug_bounds("title-bar").unwrap_or_else(|| panic!("{item:?} draws its title bar"));
            assert_eq!(bar.top(), px(0.0), "{item:?}: the title row is at the top of the window, with no band above it");
            assert!(vcx.debug_bounds("waiting-banner").is_none(), "the band is gone");
        }
        assert_eq!(state.read_with(&vcx, |s, _| s.badges().notifications), 1);
    }

    #[gpui::test]
    fn settings_opens_over_the_inbox_and_the_inbox_stays_selected(cx: &mut TestAppContext) {
        let (window, _state, mut vcx) = open(cx);
        show(window, &mut vcx, NavItem::Tasks);
        assert!(!is_open(window, &mut vcx));
        window.update(&mut vcx, |view, window, cx| view.open_settings(window, cx)).unwrap();
        vcx.run_until_parked();
        assert!(is_open(window, &mut vcx));
        assert_eq!(selected(window, &mut vcx), NavItem::Tasks);
        assert_eq!(window.update(&mut vcx, |view, _, _| view.nav().screen()).unwrap(), Screen::Tasks);
        assert!(vcx.debug_bounds("inbox").is_some(), "the Inbox is still drawn behind the dialog");
        let card = vcx.debug_bounds("settings-card").expect("the dialog is drawn");
        let window_size = vcx.update(|window, _| window.viewport_size());
        let want_w = 760.0f32.min(f32::from(window_size.width) - 48.0);
        let want_h = 600.0f32.min(f32::from(window_size.height) - 48.0);
        assert_eq!((f32::from(card.size.width), f32::from(card.size.height)), (want_w, want_h));
    }

    fn work_dashboard() -> (ironpet_shell_core::dashboards::Dashboard, ironpet_shell_core::dashboards::DashboardView) {
        use ironpet_shell_core::dashboards::{Dashboard, DashboardView};
        let work = Dashboard {
            id: "d1".into(),
            title: "Work".into(),
            icon: "briefcase".into(),
            color: "teal".into(),
            approval: "approved".into(),
            decided: true,
            ..Dashboard::default()
        };
        let view = DashboardView { dashboard: work.clone(), ..DashboardView::default() };
        (work, view)
    }

    fn click_selector(vcx: &mut VisualTestContext, selector: &'static str) {
        let bounds = vcx.debug_bounds(selector).unwrap_or_else(|| panic!("{selector} is drawn"));
        vcx.simulate_click(bounds.center(), Modifiers::none());
    }

    #[gpui::test]
    fn edit_dashboard_in_the_header_menu_opens_the_editor_in_the_main_window(cx: &mut TestAppContext) {
        let (window, _state, mut vcx) = open(cx);
        show(window, &mut vcx, NavItem::Dashboards);
        let (work, view) = work_dashboard();
        window
            .update(&mut vcx, |v, _, cx| v.screens.dashboards.update(cx, |d, cx| d.load_for_test(vec![work], Some(("d1", view)), cx)))
            .unwrap();
        vcx.run_until_parked();
        vcx.simulate_resize(gpui::size(px(980.0), px(700.0)));
        vcx.run_until_parked();
        click_selector(&mut vcx, "dashboard-menu");
        assert!(vcx.debug_bounds("dashboard-menu-panel").is_some(), "the menu opens");
        let item = vcx.debug_bounds("menu-icon").unwrap();
        // a press near the top edge of the item, as the brief suspects
        let at = point(item.center().x, item.origin.y + px(1.5));
        vcx.simulate_mouse_move(at, None, Modifiers::none());
        vcx.simulate_mouse_down(at, MouseButton::Left, Modifiers::none());
        vcx.simulate_mouse_up(at, MouseButton::Left, Modifiers::none());
        assert!(vcx.debug_bounds("dashboard-editor-panel").is_some(), "Edit dashboard opens the editor");
        vcx.simulate_keystrokes("escape");
        assert!(vcx.debug_bounds("dashboard-editor-panel").is_none(), "Esc closes it");
    }

    #[gpui::test]
    fn the_sidebar_menu_opens_the_editor_in_the_main_window(cx: &mut TestAppContext) {
        let (window, _state, mut vcx) = open(cx);
        let (work, view) = work_dashboard();
        window
            .update(&mut vcx, |v, window, cx| {
                v.screens.dashboards.update(cx, |d, cx| d.load_for_test(vec![work], None, cx));
                v.select_dashboard("d1", window, cx);
                v.screens.dashboards.update(cx, |d, cx| d.load_for_test(vec![ironpet_shell_core::dashboards::Dashboard { id: "d1".into(), title: "Work".into(), approval: "approved".into(), decided: true, ..Default::default() }], Some(("d1", view)), cx));
            })
            .unwrap();
        vcx.run_until_parked();
        window
            .update(&mut vcx, |v, window, cx| {
                v.menu = Some((point(px(60.0), px(200.0)), SidebarMenu::Dashboard("d1".into())));
                let _ = window;
                cx.notify();
            })
            .unwrap();
        vcx.run_until_parked();
        click_selector(&mut vcx, "dash-icon");
        assert!(vcx.debug_bounds("dashboard-editor-panel").is_some(), "the sidebar's Edit dashboard opens the editor");
    }

    /// The whole path of the issue: a right-click on the sidebar icon opens the menu where the pointer is, and a click on its first line
    /// opens the editor in the main window.
    #[gpui::test]
    fn a_right_click_on_the_sidebar_icon_then_edit_dashboard_opens_the_editor(cx: &mut TestAppContext) {
        let (window, _state, mut vcx) = open(cx);
        let (work, view) = work_dashboard();
        window.update(&mut vcx, |v, _, cx| v.screens.dashboards.update(cx, |d, cx| d.load_for_test(vec![work], Some(("d1", view)), cx))).unwrap();
        vcx.run_until_parked();
        let row = vcx.debug_bounds("dashboard-d1").expect("the dashboard's sidebar row is drawn");
        vcx.simulate_mouse_move(row.center(), None, Modifiers::none());
        vcx.simulate_mouse_down(row.center(), MouseButton::Right, Modifiers::none());
        vcx.simulate_mouse_up(row.center(), MouseButton::Right, Modifiers::none());
        vcx.run_until_parked();
        assert!(vcx.debug_bounds("dash-icon").is_some(), "the right-click opens the menu and its release does not close it");
        let line = vcx.debug_bounds("dash-icon").unwrap();
        vcx.simulate_mouse_move(line.center(), None, Modifiers::none());
        vcx.run_until_parked();
        vcx.simulate_mouse_down(line.center(), MouseButton::Left, Modifiers::none());
        vcx.run_until_parked();
        vcx.simulate_mouse_up(line.center(), MouseButton::Left, Modifiers::none());
        assert!(vcx.debug_bounds("dashboard-editor-panel").is_some(), "Edit dashboard opens the editor after a real right-click");
    }

    #[gpui::test]
    fn the_dialog_keeps_a_margin_in_a_small_window(cx: &mut TestAppContext) {
        let (window, _state, mut vcx) = open(cx);
        vcx.simulate_resize(gpui::size(px(500.0), px(400.0)));
        window.update(&mut vcx, |view, window, cx| view.open_settings(window, cx)).unwrap();
        vcx.run_until_parked();
        let card = vcx.debug_bounds("settings-card").expect("the dialog is drawn");
        assert_eq!((f32::from(card.size.width), f32::from(card.size.height)), (452.0, 352.0));
        assert_eq!((f32::from(card.origin.x), f32::from(card.origin.y)), (24.0, 24.0));
    }

    #[gpui::test]
    fn the_sidebar_button_opens_settings(cx: &mut TestAppContext) {
        let (window, _state, mut vcx) = open(cx);
        show(window, &mut vcx, NavItem::Automations);
        let button = vcx.debug_bounds("settings-row").expect("the Settings button is drawn");
        vcx.simulate_click(button.center(), Modifiers::none());
        assert!(is_open(window, &mut vcx));
        assert_eq!(selected(window, &mut vcx), NavItem::Automations);
    }

    #[gpui::test]
    fn the_close_button_and_esc_close_the_dialog(cx: &mut TestAppContext) {
        let (window, _state, mut vcx) = open(cx);
        show(window, &mut vcx, NavItem::Tasks);
        window.update(&mut vcx, |view, window, cx| view.open_settings(window, cx)).unwrap();
        vcx.run_until_parked();
        let close = vcx.debug_bounds("settings-close").expect("the close button is drawn");
        vcx.simulate_click(close.center(), Modifiers::none());
        assert!(!is_open(window, &mut vcx), "the close button closes it");
        assert_eq!(selected(window, &mut vcx), NavItem::Tasks);
        assert!(vcx.debug_bounds("inbox").is_some());

        window.update(&mut vcx, |view, window, cx| view.open_settings(window, cx)).unwrap();
        vcx.run_until_parked();
        vcx.simulate_keystrokes("escape");
        assert!(!is_open(window, &mut vcx), "Esc closes it");
        assert_eq!(selected(window, &mut vcx), NavItem::Tasks);
    }

    #[gpui::test]
    fn esc_closes_an_open_picker_before_the_dialog(cx: &mut TestAppContext) {
        let (window, _state, mut vcx) = open(cx);
        window.update(&mut vcx, |view, window, cx| view.open_settings(window, cx)).unwrap();
        vcx.run_until_parked();
        let picker_open = |window: gpui::WindowHandle<MainView>, vcx: &mut VisualTestContext| {
            window.update(vcx, |view, _, cx| view.screens.settings.read(cx).menu_open()).unwrap()
        };
        window
            .update(&mut vcx, |view, _, cx| view.screens.settings.update(cx, |s, cx| s.open_menu_for_test("select-memory.reflectAgent", cx)))
            .unwrap();
        vcx.run_until_parked();
        assert!(picker_open(window, &mut vcx));
        vcx.simulate_keystrokes("escape");
        assert!(!picker_open(window, &mut vcx), "the first Esc closes the picker");
        assert!(is_open(window, &mut vcx), "and leaves the dialog");
        vcx.simulate_keystrokes("escape");
        assert!(!is_open(window, &mut vcx), "the second Esc closes the dialog");
    }

    #[gpui::test]
    fn every_section_of_the_list_opens_its_page(cx: &mut TestAppContext) {
        let (window, _state, mut vcx) = open(cx);
        window.update(&mut vcx, |view, window, cx| view.open_settings(window, cx)).unwrap();
        vcx.run_until_parked();
        let tabs = SettingsTab::for_platform(ironpet_shell_core::setup::Platform::current());
        assert!(!tabs.is_empty());
        for tab in tabs {
            let row = vcx.debug_bounds(Box::leak(format!("settings-tab-{}", tab as usize).into_boxed_str())).unwrap_or_else(|| panic!("{tab:?} has a row in the list"));
            vcx.simulate_click(row.center(), Modifiers::none());
            vcx.run_until_parked();
            let open = window.update(&mut vcx, |view, _, cx| view.screens.settings.read(cx).tab()).unwrap();
            assert_eq!(open, tab);
            assert!(is_open(window, &mut vcx));
        }
        // A page that opens another page works inside the dialog.
        window.update(&mut vcx, |view, _, cx| view.screens.settings.update(cx, |s, cx| s.open_connect("github", cx))).unwrap();
        vcx.run_until_parked();
        assert!(is_open(window, &mut vcx));
        assert_eq!(window.update(&mut vcx, |view, _, cx| view.screens.settings.read(cx).tab()).unwrap(), SettingsTab::Connections);
    }

    /// Every item of the sidebar, with the dashboard open for Dashboards.
    fn show_every_view(window: gpui::WindowHandle<MainView>, vcx: &mut VisualTestContext, mut check: impl FnMut(&mut VisualTestContext, NavItem)) {
        let items = [
            NavItem::Chat,
            NavItem::Tasks,
            NavItem::Automations,
            NavItem::Timeline,
            NavItem::Dashboards,
            NavItem::Screen,
            NavItem::Actions,
            NavItem::Notifications,
            NavItem::Agents,
            NavItem::Alerts,
            NavItem::Transcripts,
            NavItem::Memory,
        ];
        for item in items {
            show(window, vcx, item);
            if item == NavItem::Dashboards {
                window
                    .update(vcx, |view, window, cx| {
                        let state = view.state.clone();
                        view.screens.dashboards.update(cx, |v, cx| {
                            let list = vec![ironpet_shell_core::dashboards::Dashboard { id: "d1".into(), title: "Sales".into(), ..Default::default() }];
                            *v = crate::dashboards_view::DashboardsView::for_preview(state, list, Some(("d1", Default::default())), cx);
                        });
                        view.focus_screen(window, cx);
                    })
                    .unwrap();
                vcx.run_until_parked();
            }
            check(vcx, item);
        }
    }
    #[gpui::test]
    fn the_settings_key_opens_the_dialog_from_every_view(cx: &mut TestAppContext) {
        let (window, _state, mut vcx) = open(cx);
        let mut seen = 0;
        show_every_view(window, &mut vcx, |vcx, item| {
            assert!(!is_open(window, vcx), "{item:?}: closed before the key");
            vcx.simulate_keystrokes(platform_settings_keys());
            assert!(is_open(window, vcx), "{item:?}: the key opens Settings");
            assert_eq!(selected(window, vcx), item, "{item:?}: the selected view stays");
            vcx.simulate_keystrokes(platform_settings_keys());
            assert!(is_open(window, vcx), "{item:?}: the key again leaves it open");
            window.update(vcx, |view, window, cx| view.close_settings(window, cx)).unwrap();
            vcx.run_until_parked();
            seen += 1;
        });
        assert_eq!(seen, 12);
    }

    #[gpui::test]
    fn the_window_actions_reach_the_main_window_from_every_view(cx: &mut TestAppContext) {
        let (window, _state, mut vcx) = open(cx);
        show_every_view(window, &mut vcx, |vcx, item| {
            vcx.update(|window, cx| {
                assert!(window.is_action_available(&crate::app_menu::CloseWindow, cx), "{item:?}: Close");
                assert!(window.is_action_available(&crate::app_menu::Minimize, cx), "{item:?}: Minimize");
                assert!(window.is_action_available(&crate::app_menu::ToggleSidebar, cx), "{item:?}: Toggle Sidebar");
                assert!(window.is_action_available(&crate::app_menu::OpenSettings, cx), "{item:?}: Settings");
            });
        });
    }

    #[cfg(target_os = "macos")]
    #[gpui::test]
    fn ctrl_cmd_s_toggles_the_sidebar_from_every_view(cx: &mut TestAppContext) {
        let (window, _state, mut vcx) = open(cx);
        show_every_view(window, &mut vcx, |vcx, item| {
            let collapsed = |vcx: &mut VisualTestContext| window.update(vcx, |view, _, _| view.nav().collapsed()).unwrap();
            let before = collapsed(vcx);
            vcx.simulate_keystrokes("ctrl-cmd-s");
            assert_ne!(collapsed(vcx), before, "{item:?}");
            vcx.simulate_keystrokes("ctrl-cmd-s");
            assert_eq!(collapsed(vcx), before, "{item:?}");
        });
    }

    #[gpui::test]
    fn a_click_on_a_pet_row_makes_it_the_active_pet(cx: &mut TestAppContext) {
        let (window, state, mut vcx) = open(cx);
        for collapsed in [false, true] {
            window.update(&mut vcx, |view, _, _| view.nav.set_collapsed(collapsed)).unwrap();
            for (clicked, other) in [("cat", "bunny"), ("bunny", "cat")] {
                show(window, &mut vcx, NavItem::Tasks);
                let row = vcx.debug_bounds(Box::leak(format!("pet-row-{clicked}").into_boxed_str())).expect("the pet has a row");
                vcx.simulate_click(row.center(), Modifiers::none());
                vcx.run_until_parked();
                let (nav_pet, nav_item) = window.update(&mut vcx, |view, _, _| (view.nav().pet().map(str::to_string), view.nav().selected())).unwrap();
                assert_eq!(nav_pet.as_deref(), Some(clicked), "collapsed {collapsed}: the nav");
                assert_eq!(nav_item, NavItem::Chat);
                assert_eq!(state.read_with(&vcx, |s, _| s.pets.selected().map(str::to_string)).as_deref(), Some(clicked), "collapsed {collapsed}: the state");
                let lit = |id: &str, vcx: &mut VisualTestContext| window.update(vcx, |view, _, cx| view.pet_row_selected(id, cx)).unwrap();
                assert!(lit(clicked, &mut vcx), "collapsed {collapsed}: {clicked} is highlighted");
                assert!(!lit(other, &mut vcx), "collapsed {collapsed}: {other} is not");
            }
        }
    }

    /// The second pet's row is picked, and the pets refresh with the same two pets several times: the pick stays.
    #[gpui::test]
    fn the_second_pet_stays_selected_across_pet_refreshes(cx: &mut TestAppContext) {
        let (window, state, mut vcx) = open(cx);
        let row = vcx.debug_bounds("pet-row-cat").expect("the second pet has a row");
        vcx.simulate_click(row.center(), Modifiers::none());
        vcx.run_until_parked();
        for _ in 0..3 {
            let pets = ironpet_shell_core::pet_chats::sidebar_pets(&[record("bunny", 1, "Bunny"), record("cat", 2, "Cat")]);
            state.update(&mut vcx, |s, cx| s.apply(crate::backend::Update::Pets { pets, faces: Vec::new() }, cx));
            vcx.run_until_parked();
            let nav_pet = window.update(&mut vcx, |view, _, _| view.nav().pet().map(str::to_string)).unwrap();
            assert_eq!(nav_pet.as_deref(), Some("cat"), "the nav keeps the second pet");
            assert_eq!(state.read_with(&vcx, |s, _| s.pets.selected().map(str::to_string)).as_deref(), Some("cat"));
            assert!(window.update(&mut vcx, |view, _, cx| view.pet_row_selected("cat", cx)).unwrap(), "its row stays lit");
            assert!(vcx.debug_bounds("pet-row-bunny").is_some() && vcx.debug_bounds("pet-row-cat").is_some(), "both rows stay");
        }
    }

    #[gpui::test]
    fn a_press_that_moves_a_few_points_still_picks_the_pet(cx: &mut TestAppContext) {
        let (window, _state, mut vcx) = open(cx);
        let row = vcx.debug_bounds("pet-row-cat").unwrap();
        let at = row.center();
        vcx.simulate_mouse_down(at, gpui::MouseButton::Left, Modifiers::none());
        vcx.simulate_mouse_move(at + gpui::point(px(3.0), px(0.0)), Some(gpui::MouseButton::Left), Modifiers::none());
        vcx.simulate_mouse_up(at + gpui::point(px(3.0), px(0.0)), gpui::MouseButton::Left, Modifiers::none());
        vcx.run_until_parked();
        let pet = window.update(&mut vcx, |view, _, _| view.nav().pet().map(str::to_string)).unwrap();
        assert_eq!(pet.as_deref(), Some("cat"), "the press moved 3 points, which GPUI takes for the start of a drag");

        // A drag from one row to the other is a move of the section, not a pick of the row it ends on.
        let from = vcx.debug_bounds("pet-row-cat").unwrap().center();
        let to = vcx.debug_bounds("pet-row-bunny").unwrap().center();
        vcx.simulate_mouse_down(from, gpui::MouseButton::Left, Modifiers::none());
        vcx.simulate_mouse_move(to, Some(gpui::MouseButton::Left), Modifiers::none());
        vcx.simulate_mouse_up(to, gpui::MouseButton::Left, Modifiers::none());
        vcx.run_until_parked();
        let pet = window.update(&mut vcx, |view, _, _| view.nav().pet().map(str::to_string)).unwrap();
        assert_eq!(pet.as_deref(), Some("cat"), "a drop on the other row does not pick it");
    }
}
