//! The main window: a sidebar with Chat, Tasks and Automations and, at the bottom, Settings, and the screen of the item picked. The
//! sidebar collapses to an icon rail. The first-run screens take the whole window until they are finished.

use gpui::{
    div, prelude::*, px, rgb, svg, Context, Entity, Focusable, Subscription, Window,
    WindowAppearance,
};
use ironpet_shell_core::browse::Kind;
use ironpet_shell_core::nav::{Nav, NavItem, Screen};
use ironpet_shell_core::notify::Target;

use crate::assets::icon_path;
use crate::automations_view::AutomationsView;
use crate::browse_view::BrowseView;
use crate::chat_view::{ChatView, OpenSettings};
use crate::dashboards_view::DashboardsView;
use crate::onboarding_view::{OnboardingDone, OnboardingView};
use crate::screen_view::ScreenView;
use crate::settings_view::SettingsView;
use crate::state::AppState;
use crate::tasks_view::TasksView;
use crate::timeline_view::{OpenChat, TimelineView};
use crate::ui;

pub const EXPANDED_WIDTH: f32 = 220.0;
pub const COLLAPSED_WIDTH: f32 = 64.0;

/// The screens the content area switches between.
pub struct Screens {
    pub chat: Entity<ChatView>,
    pub tasks: Entity<TasksView>,
    pub automations: Entity<AutomationsView>,
    pub settings: Entity<SettingsView>,
    pub timeline: Entity<TimelineView>,
    pub dashboards: Entity<DashboardsView>,
    pub captures: Entity<ScreenView>,
    /// The read-only lists, one view each.
    pub browse: Vec<(Kind, Entity<BrowseView>)>,
    pub onboarding: Entity<OnboardingView>,
}

pub struct MainView {
    state: Entity<AppState>,
    nav: Nav,
    screens: Screens,
    _done: Subscription,
    _settings: Subscription,
    _summary: Subscription,
    _dashboard_chat: Subscription,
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
            browse: [Kind::Alerts, Kind::Agents, Kind::Today, Kind::Memory, Kind::Transcripts]
                .into_iter()
                .map(|kind| (kind, cx.new(|cx| BrowseView::new(state.clone(), kind, window, cx))))
                .collect(),
            onboarding: cx.new(|cx| OnboardingView::new(state.clone(), cx)),
        };
        Self::from_screens(state, nav, screens, window, cx)
    }

    /// A window around screens the caller built, for the previews.
    pub fn from_screens(
        state: Entity<AppState>,
        nav: Nav,
        screens: Screens,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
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
        let view = Self {
            state,
            nav,
            screens,
            _done: done,
            _settings: settings,
            _summary: summary,
            _dashboard_chat: dashboard_chat,
        };
        // Each screen takes the focus when it is built. The one on show must have it.
        view.focus_screen(window, cx);
        view
    }

    #[cfg(test)]
    pub fn nav(&self) -> &Nav {
        &self.nav
    }

    /// Shows the item a tray action, the hotkey or a notification click names.
    pub fn open(&mut self, target: Target, window: &mut Window, cx: &mut Context<Self>) {
        self.select(NavItem::for_target(target), window, cx);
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
        let collapsed = self.nav.collapsed();
        let selected = self.nav.selected() == item && self.nav.screen() != Screen::Onboarding;
        let badge = Nav::badge(item, self.state.read(cx).open_tasks());
        let (fg, bg) = if selected {
            (ui::palette().on_accent, ui::palette().accent)
        } else {
            (ui::palette().text, ui::palette().sidebar_bg)
        };
        div()
            .id(("nav", ix))
            .relative()
            .flex()
            .items_center()
            .gap_3()
            .h(px(32.0))
            .px_3()
            .rounded_md()
            .bg(rgb(bg))
            .text_color(rgb(fg))
            .cursor_pointer()
            .when(collapsed, |row| row.justify_center().px_0().h(px(40.0)))
            .when(!selected, |row| {
                row.hover(|s| s.bg(rgb(ui::palette().hover_bg)))
            })
            .on_click(cx.listener(move |this, _, window, cx| this.select(item, window, cx)))
            .child(
                svg()
                    .path(icon_path(item))
                    .size(px(if collapsed { 22.0 } else { 16.0 }))
                    .text_color(rgb(fg)),
            )
            .when(!collapsed, |row| {
                row.child(div().flex_1().text_sm().child(item.label()))
                    .when_some(badge, |row, count| {
                        row.child(
                            div()
                                .px_1p5()
                                .rounded_full()
                                .bg(rgb(ui::palette().field_bg))
                                .text_xs()
                                .text_color(rgb(ui::palette().muted))
                                .child(count.to_string()),
                        )
                    })
            })
            .when(collapsed, |row| {
                row.when_some(badge, |row, count| {
                    row.child(
                        div()
                            .absolute()
                            .top(px(0.0))
                            .right(px(6.0))
                            .min_w(px(16.0))
                            .h(px(16.0))
                            .px_1()
                            .flex()
                            .items_center()
                            .justify_center()
                            .rounded_full()
                            .bg(rgb(ui::palette().accent))
                            .text_xs()
                            .text_color(rgb(ui::palette().on_accent))
                            .child(count.to_string()),
                    )
                })
            })
    }

    fn sidebar(&self, cx: &mut Context<Self>) -> impl IntoElement {
        let collapsed = self.nav.collapsed();
        let toggle = div()
            .id("collapse")
            .flex()
            .items_center()
            .h(px(32.0))
            .mb_2()
            .px_2()
            .when(collapsed, |row| row.justify_center())
            .when(!collapsed, |row| row.justify_end())
            .child(
                div()
                    .id("collapse-button")
                    .p_1p5()
                    .rounded_md()
                    .cursor_pointer()
                    .hover(|s| s.bg(rgb(ui::palette().hover_bg)))
                    .on_click(cx.listener(|this, _, _, cx| {
                        this.nav.toggle_collapsed();
                        cx.notify();
                    }))
                    .child(
                        svg()
                            .path("icons/sidebar.svg")
                            .size(px(16.0))
                            .text_color(rgb(ui::palette().muted)),
                    ),
            );
        let column = div()
            .w(px(if collapsed {
                COLLAPSED_WIDTH
            } else {
                EXPANDED_WIDTH
            }))
            .h_full()
            .flex_none()
            .flex()
            .flex_col()
            .gap_1()
            .p_2()
            .bg(rgb(ui::palette().sidebar_bg))
            .child(toggle);
        // The items scroll when the window is too short for them, and Settings stays at the bottom.
        let mut items = div()
            .id("nav-items")
            .flex_1()
            .min_h_0()
            .overflow_y_scroll()
            .flex()
            .flex_col()
            .gap_1();
        for (ix, item) in NavItem::MAIN.into_iter().enumerate() {
            items = items.child(self.item_row(item, ix, cx));
        }
        column
            .child(items)
            .child(self.item_row(NavItem::Settings, NavItem::MAIN.len(), cx))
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
        let root = div()
            .size_full()
            .flex()
            .bg(rgb(ui::palette().content_bg))
            .text_color(rgb(ui::palette().text));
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
