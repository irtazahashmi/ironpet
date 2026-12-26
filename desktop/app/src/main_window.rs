//! The main window: a sidebar with Chat, Tasks and Automations and, at the bottom, Settings, and the screen of the item picked. The
//! sidebar collapses to an icon rail. The first-run screens take the whole window until they are finished.

use gpui::{
    div, prelude::*, px, rgb, svg, Context, Entity, Focusable, Subscription, Window,
    WindowAppearance,
};
use ironpet_shell_core::browse::Kind;
use ironpet_shell_core::background::Chrome;
use ironpet_shell_core::atlas::{AtlasRow, CELL_HEIGHT, CELL_WIDTH};
use ironpet_shell_core::nav::{Nav, NavItem, PetChoice, Screen};
use ironpet_shell_core::pet_chats::{PetRow, RowState};
use ironpet_shell_core::notify::Target;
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

pub const EXPANDED_WIDTH: f32 = 160.0;
pub const COLLAPSED_WIDTH: f32 = 78.0;
/// The element ids of the pet rows start here, clear of the fixed items and the dashboards.
const PET_ROW_BASE: usize = 1000;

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

pub struct MainView {
    state: Entity<AppState>,
    nav: Nav,
    screens: Screens,
    _done: Subscription,
    _onboarding_settings: Subscription,
    _settings: Subscription,
    _summary: Subscription,
    _dashboard_chat: Subscription,
    _memory_settings: Option<Subscription>,
    _memory_sections: Option<Subscription>,
    _transcripts_ask: Option<Subscription>,
    _screen_settings: Subscription,
    _open_memory: Subscription,
    _open_screen: Subscription,
    _notification_links: Subscription,
    _dashboards: Vec<Subscription>,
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

    /// Reads the background, the pet's name, the journal switch and the Agents and Alerts counts now and every half minute.
    fn watch_chrome(&self, cx: &mut Context<Self>) {
        cx.spawn(async move |this, cx| loop {
            let Ok(setup) = this.update(cx, |this, cx| this.state.read(cx).setup.clone()) else {
                return;
            };
            if let Some(setup) = setup {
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
            }
            cx.background_executor().timer(std::time::Duration::from_secs(30)).await;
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
                this.select(NavItem::Settings, window, cx);
                let tab = event.0;
                this.screens.settings.update(cx, |v, cx| v.open_tab(tab, cx));
            },
        );
        // The chat header's settings button shows Settings.
        let settings = cx.subscribe_in(&screens.chat, window, |this, _, _: &OpenSettings, window, cx| {
            this.select(NavItem::Settings, window, cx);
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
                this.select(NavItem::Settings, window, cx);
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
            this.select(NavItem::Settings, window, cx);
        });
        let open_memory = cx.subscribe_in(&screens.settings, window, |this, _, _: &crate::settings_view::OpenMemory, window, cx| {
            this.select(NavItem::Memory, window, cx);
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
        let mut view = Self {
            state,
            nav,
            screens,
            _done: done,
            _onboarding_settings: onboarding_settings,
            _settings: settings,
            _summary: summary,
            _dashboard_chat: dashboard_chat,
            _memory_settings: memory_settings,
            _memory_sections: memory_sections,
            _transcripts_ask: transcripts_ask,
            _screen_settings: screen_settings,
            _open_memory: open_memory,
            _open_screen: open_screen,
            _notification_links: notification_links,
            _dashboards: dashboards_watch,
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
    pub fn nav(&self) -> &Nav {
        &self.nav
    }

    /// Shows the item a tray action, the hotkey or a notification click names. For Chat, a notification's pet choice picks the pet. A new window may not know the pets yet, so the nav keeps the
    /// id until the list arrives.
    pub fn open_for(&mut self, target: Target, pet: &PetChoice, window: &mut Window, cx: &mut Context<Self>) {
        if let (Target::Chat, PetChoice::Of(id)) = (target, pet) {
            let pets = self.state.read(cx).pets.pets().to_vec();
            self.nav.open_chat_for(id.as_deref(), &pets);
            self.push_pet(cx);
        }
        self.select(NavItem::for_target(target), window, cx);
        if target == Target::Integrations {
            self.screens.settings.update(cx, |v, cx| v.open_integrations_tab(cx));
        }
        if target == Target::Notifications {
            if let Some(id) = self.state.update(cx, |s, _| s.pending_notification.take()) {
                self.screens.notifications.update(cx, |v, cx| v.show(id, cx));
            }
        }
    }

    fn select(&mut self, item: NavItem, window: &mut Window, cx: &mut Context<Self>) {
        // An open dashboard runs only while it is on screen. Leaving it tells the host to stop its instance.
        if item != NavItem::Dashboards && self.nav.selected() == NavItem::Dashboards {
            self.screens.dashboards.update(cx, |v, cx| v.leave(cx));
        }
        self.nav.select(item);
        if item == NavItem::Settings {
            self.screens.settings.update(cx, |s, cx| s.refresh(cx));
        }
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
        self.focus_screen(window, cx);
        cx.notify();
    }

    fn focus_screen(&self, window: &mut Window, cx: &mut Context<Self>) {
        let handle = match self.nav.screen() {
            Screen::Chat => self.screens.chat.focus_handle(cx),
            Screen::Tasks => self.screens.tasks.focus_handle(cx),
            Screen::Automations => self.screens.automations.focus_handle(cx),
            Screen::Settings => self.screens.settings.focus_handle(cx),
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

    fn item_row(&self, item: NavItem, ix: usize, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let collapsed = self.nav.collapsed();
        let selected = self.nav.selected() == item && self.nav.screen() != Screen::Onboarding;
        let badge = Nav::badge(item, &self.state.read(cx).badges());
        let light = ui::mode() == Mode::Light;
        // The selected row is a translucent grey fill. In the rail it is a square tinted with the accent.
        let fill = if !selected {
            gpui::rgba(0x00000000)
        } else if collapsed {
            gpui::rgba((p.accent << 8) | 0x40)
        } else if light {
            gpui::rgba(0x00000018)
        } else {
            gpui::rgba(0xffffff26)
        };
        let icon_colour = if collapsed && selected { p.accent } else { p.text };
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
            .when(collapsed, |row| row.justify_center().px_0().mx_auto().size(px(40.0)))
            .when(!selected, |row| row.hover(|s| s.bg(rgb(p.hover_bg))))
            .on_click(cx.listener(move |this, _, window, cx| this.select(item, window, cx)))
            .child(
                svg()
                    .path(icon_path(item))
                    .size(px(if collapsed { 24.0 } else { 16.0 }))
                    .flex_none()
                    .text_color(rgb(icon_colour)),
            )
            .when(!collapsed, |row| {
                row.child(div().flex_1().text_size(px(13.0)).child(item.label()))
                    .when_some(badge, |row, count| {
                        row.child(
                            div()
                                .px_1p5()
                                .rounded_full()
                                .bg(rgb(p.field_bg))
                                .text_size(px(11.0))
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
                            .text_size(px(10.0))
                            .font_weight(gpui::FontWeight::BOLD)
                            .text_color(rgb(p.on_accent))
                            .child(count.to_string()),
                    )
                })
            })
    }

    /// The row of one pet where Chat is: its face, its name and, on the right, whether it is answering or needs the person.
    fn pet_row(&self, row: &PetRow, ix: usize, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let collapsed = self.nav.collapsed();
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
            .when(collapsed, |row| row.justify_center().px_0().mx_auto().size(px(40.0)))
            .when(!selected, |row| row.hover(|s| s.bg(rgb(p.hover_bg))))
            .tooltip(ui::tooltip(name.clone()))
            .on_click(cx.listener(move |this, _, window, cx| this.select_pet(&id, window, cx)))
            .child(face)
            .when(!collapsed, |r| {
                r.child(div().flex_1().min_w_0().overflow_hidden().whitespace_nowrap().text_ellipsis().text_size(px(13.0)).child(name))
                    .when(status == RowState::Working, |r| r.child(dots()))
                    .when(status == RowState::Attention, |r| r.child(div().flex_none().size(px(8.0)).rounded_full().bg(rgb(p.accent))))
            })
            .when(collapsed, |r| {
                r.when(status == RowState::Attention, |r| {
                    r.child(div().absolute().top(px(2.0)).right(px(2.0)).size(px(8.0)).rounded_full().bg(rgb(p.accent)))
                })
                .when(status == RowState::Working, |r| r.child(div().absolute().bottom(px(2.0)).right(px(4.0)).child(dots())))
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
        let collapsed = self.nav.collapsed();
        let selected = self.nav.selected() == NavItem::Dashboards && self.screens.dashboards.read(cx).open_id() == Some(item.id.as_str());
        let light = ui::mode() == Mode::Light;
        let fill = if !selected {
            gpui::rgba(0x00000000)
        } else if collapsed {
            gpui::rgba((item.color << 8) | 0x40)
        } else if light {
            gpui::rgba(0x00000018)
        } else {
            gpui::rgba(0xffffff26)
        };
        let id = item.id.clone();
        let full_title = gpui::SharedString::from(item.title.clone());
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
            .when(collapsed, |row| row.justify_center().px_0().mx_auto().size(px(40.0)))
            .when(!selected, |row| row.hover(|s| s.bg(rgb(p.hover_bg))))
            .when(!collapsed, |row| row.tooltip(ui::tooltip(full_title)))
            .on_click(cx.listener(move |this, _, window, cx| this.select_dashboard(&id, window, cx)))
            .child(svg().path(item.icon).size(px(if collapsed { 24.0 } else { 16.0 })).flex_none().text_color(rgb(item.color)))
            .when(!collapsed, |row| {
                row.child(div().flex_1().min_w_0().overflow_hidden().whitespace_nowrap().text_ellipsis().text_size(px(13.0)).child(gpui::SharedString::from(item.title.clone())))
                    .when_some(item.count, |row, count| {
                        row.child(div().flex_none().px_1p5().rounded_full().bg(rgb(p.field_bg)).text_size(px(11.0)).text_color(rgb(p.muted)).child(count.to_string()))
                    })
            })
            .when(collapsed, |row| {
                row.when_some(item.count, |row, count| {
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
                            .text_size(px(10.0))
                            .font_weight(gpui::FontWeight::BOLD)
                            .text_color(rgb(p.on_accent))
                            .child(count.to_string()),
                    )
                })
            })
    }

    fn sidebar(&self, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let collapsed = self.nav.collapsed();
        let column = div()
            .w(px(if collapsed { COLLAPSED_WIDTH } else { EXPANDED_WIDTH }))
            .h_full()
            .flex_none()
            .flex()
            .flex_col()
            .gap_1()
            .px_2p5()
            .pt_4()
            .pb_3()
            .bg(gpui::rgba(backdrop::veil(ui::mode())))
            .border_r_1()
            .border_color(ui::divider());
        // The items scroll when the window is too short for them, and Settings stays at the bottom.
        let mut items = div()
            .id("nav-items")
            .flex_1()
            .min_h_0()
            .overflow_y_scroll()
            .flex()
            .flex_col()
            .gap_1();
        let journal = self.state.read(cx).chrome.journal_on;
        let list = NavItem::items(journal);
        // With two or more pets on, each pet has a row where Chat is.
        let pet_rows = self.state.read(cx).pets.rows();
        for (ix, item) in list.iter().enumerate() {
            if *item == NavItem::Chat && !pet_rows.is_empty() {
                for (n, row) in pet_rows.iter().enumerate() {
                    items = items.child(self.pet_row(row, PET_ROW_BASE + n, cx));
                }
            } else {
                items = items.child(self.item_row(*item, ix, cx));
            }
        }
        // Each dashboard has its own item after the fixed ones.
        let dashboards = self.screens.dashboards.read(cx).sidebar_items();
        for (i, item) in dashboards.into_iter().enumerate() {
            items = items.child(self.dashboard_row(item, list.len() + 1 + i, cx));
        }
        // The sidebar folds to the rail with the small button next to Settings.
        let footer = div()
            .flex()
            .items_center()
            .gap_1()
            .when(collapsed, |f| f.flex_col().items_center())
            .child(div().when(!collapsed, |d| d.flex_1()).child(self.item_row(NavItem::Settings, list.len(), cx)))
            .child(
                div()
                    .id("collapse-button")
                    .p_1p5()
                    .rounded_md()
                    .cursor_pointer()
                    .hover(|s| s.bg(rgb(p.hover_bg)))
                    .on_click(cx.listener(|this, _, _, cx| {
                        this.nav.toggle_collapsed();
                        cx.notify();
                    }))
                    .child(svg().path("icons/sidebar.svg").size(px(16.0)).text_color(rgb(p.muted))),
            );
        column.child(items).child(footer)
    }
}

impl Render for MainView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        // The palette is chosen before any screen below draws, so every view of this frame uses the same one.
        let system_is_light = matches!(
            window.appearance(),
            WindowAppearance::Light | WindowAppearance::VibrantLight
        );
        ui::set_mode(self.state.read(cx).theme.resolve(system_is_light));
        let background = self.state.read(cx).chrome.background.clone();
        let root = div()
            .relative()
            .size_full()
            .flex()
            .bg(rgb(ui::palette().content_bg))
            .text_color(rgb(ui::palette().text))
            .child(backdrop::backdrop(&background, ui::mode()));
        let screen = self.nav.screen();
        if screen == Screen::Onboarding {
            return root.child(self.screens.onboarding.clone());
        }
        let content = match screen {
            Screen::Chat => self.screens.chat.clone().into_any_element(),
            Screen::Tasks => self.screens.tasks.clone().into_any_element(),
            Screen::Automations => self.screens.automations.clone().into_any_element(),
            Screen::Settings => self.screens.settings.clone().into_any_element(),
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
            .child(div().flex_1().h_full().min_w(px(0.0)).child(content))
    }
}
