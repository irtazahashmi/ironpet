//! The Timeline: one card per day from the host's journal, newest first, and an open day with its entry rendered as Markdown. The
//! Mac's Timeline page is the reference. "Summarise" reads the entries of a range and sends them to the chat.

use ironpet_shell_core::client::{host_message, Client};
use ironpet_shell_core::inbox;
use ironpet_shell_core::timeline::{self, Card, Range, TimelineModel};

use gpui::{div, prelude::*, px, rgb, Context, EventEmitter, Entity, FocusHandle, Focusable, SharedString, Window};

use crate::chat_view::blocks_view;
use crate::state::AppState;
use crate::tasks_view::open_in_browser;
use crate::ui;

/// A summary was sent to the chat. The main window shows the Chat screen.
pub struct OpenChat;

pub struct TimelineView {
    state: Entity<AppState>,
    model: TimelineModel,
    focus: FocusHandle,
    /// The Summarise menu is open.
    menu: bool,
    /// Seconds since 1970 and the zone, so the previews are the same on every run.
    now: Option<i64>,
    offset_secs: Option<i32>,
}

impl EventEmitter<OpenChat> for TimelineView {}

impl TimelineView {
    pub fn new(state: Entity<AppState>, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        let mut view = Self {
            state,
            model: TimelineModel::new(),
            focus: cx.focus_handle(),
            menu: false,
            now: None,
            offset_secs: None,
        };
        view.reload(cx);
        view
    }

    /// A view with a list and an open entry set, and a fixed clock, for previews.
    #[cfg(feature = "previews")]
    pub fn for_preview(
        state: Entity<AppState>,
        list: timeline::DayList,
        open: Option<timeline::Day>,
        now: i64,
        cx: &mut Context<Self>,
    ) -> Self {
        let mut view = Self::new(state, cx);
        view.model = TimelineModel::with_list(list);
        if let Some(entry) = open {
            view.model.open(&entry.day);
            let day = entry.day.clone();
            view.model.apply_entry(&day, Ok(entry));
        }
        view.now = Some(now);
        view.offset_secs = Some(0);
        view
    }

    fn offset(&self) -> i32 {
        self.offset_secs.unwrap_or_else(|| {
            use chrono::Offset;
            chrono::Local::now().offset().fix().local_minus_utc()
        })
    }

    fn today(&self) -> String {
        timeline::day_key(self.now.unwrap_or_else(inbox::now), self.offset())
    }

    fn on_host<T: Send + 'static>(
        &mut self,
        cx: &mut Context<Self>,
        work: impl FnOnce(&Client) -> T + Send + 'static,
        done: impl FnOnce(&mut Self, T, &mut Context<Self>) + 'static,
    ) {
        let Some(setup) = self.state.read(cx).setup.clone() else {
            return;
        };
        let task = cx.background_spawn(async move { work(&setup.client) });
        cx.spawn(async move |this, cx| {
            let value = task.await;
            let _ = this.update(cx, |this, cx| {
                done(this, value, cx);
                cx.notify();
            });
        })
        .detach();
    }

    /// Reads the list again, and the open day with it.
    pub fn reload(&mut self, cx: &mut Context<Self>) {
        self.on_host(
            cx,
            |client| client.journal_days().map_err(|e| host_message(&e)),
            |this, list, _| this.model.apply_list(list),
        );
        if let Some(day) = self.model.open_day().map(str::to_string) {
            self.read_day(day, cx);
        }
    }

    fn read_day(&mut self, day: String, cx: &mut Context<Self>) {
        let key = day.clone();
        self.on_host(
            cx,
            move |client| client.journal_day(&key).map_err(|e| host_message(&e)),
            move |this, entry, _| this.model.apply_entry(&day, entry),
        );
    }

    fn open_day(&mut self, day: String, cx: &mut Context<Self>) {
        self.menu = false;
        self.model.open(&day);
        self.read_day(day, cx);
    }

    fn summarise(&mut self, range: Range, cx: &mut Context<Self>) {
        self.menu = false;
        if self.model.summarising {
            return;
        }
        self.model.summarising = true;
        self.model.notice = None;
        let days = self.model.days().to_vec();
        let today = self.today();
        let label = range.label();
        self.on_host(
            cx,
            move |client| timeline::read_range(client, &days, &range, &today),
            move |this, text, cx| {
                this.model.summarising = false;
                match text {
                    Ok(Some(text)) => {
                        let sent = this.state.update(cx, |state, cx| state.send(&text, vec![], cx));
                        if sent {
                            cx.emit(OpenChat);
                        } else {
                            this.model.notice = Some("The chat could not take the message.".into());
                        }
                    }
                    Ok(None) => this.model.notice = Some(format!("No journal entries for {label}.")),
                    Err(e) => this.model.notice = Some(format!("The journal could not be read: {e}")),
                }
            },
        );
    }

    fn summarise_menu(&self, day: Option<&str>, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let mut ranges: Vec<Range> = day.map(|d| Range::Day(d.to_string())).into_iter().collect();
        ranges.extend(Range::LIST);
        let busy = self.model.summarising;
        div()
            .relative()
            .child(
                ui::button("summarise", if busy { "Summarising" } else { "Summarise" }, if busy { p.muted } else { p.text })
                    .on_click(cx.listener(move |this, _, _, cx| {
                        if !this.model.summarising {
                            this.menu = !this.menu;
                            cx.notify();
                        }
                    })),
            )
            .when(self.menu, |anchor| {
                anchor.child(
                    div()
                        .absolute()
                        .top(px(36.0))
                        .right(px(0.0))
                        .w(px(150.0))
                        .p_1()
                        .rounded_md()
                        .bg(rgb(p.field_bg))
                        .border_1()
                        .border_color(rgb(p.field_hover))
                        .flex()
                        .flex_col()
                        .children(ranges.into_iter().enumerate().map(|(ix, range)| {
                            let label = range.menu_label();
                            div()
                                .id(("range", ix))
                                .px_2()
                                .py_1()
                                .rounded_md()
                                .text_sm()
                                .cursor_pointer()
                                .hover(|s| s.bg(rgb(p.field_hover)))
                                .child(label)
                                .on_click(cx.listener(move |this, _, _, cx| this.summarise(range.clone(), cx)))
                        })),
                )
            })
    }

    fn card_view(&self, ix: usize, card: Card, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let day = card.day.clone();
        let status = if card.live {
            Some("Updating")
        } else if card.finalized {
            Some("Finished")
        } else {
            None
        };
        div()
            .id(("day", ix))
            .flex_none()
            .flex()
            .flex_col()
            .gap_1()
            .px_3()
            .py_2()
            .rounded(px(10.0))
            .bg(rgb(p.card_bg))
            .cursor_pointer()
            .hover(|s| s.bg(rgb(p.hover_bg)))
            .on_click(cx.listener(move |this, _, _, cx| this.open_day(day.clone(), cx)))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(
                        div()
                            .text_sm()
                            .font_weight(gpui::FontWeight::SEMIBOLD)
                            .child(SharedString::from(card.weekday)),
                    )
                    .child(div().text_xs().text_color(rgb(p.muted)).child(SharedString::from(card.date)))
                    .when_some(status, |row, text| row.child(div().text_xs().text_color(rgb(p.muted)).child(text)))
                    .child(div().flex_1())
                    .children(card.apps.into_iter().map(|name| ui::pill(name, p.text))),
            )
            .when(!card.time_spent.is_empty(), |col| {
                col.child(div().text_xs().text_color(rgb(p.muted)).whitespace_normal().child(SharedString::from(card.time_spent)))
            })
    }
}

impl Focusable for TimelineView {
    fn focus_handle(&self, _cx: &gpui::App) -> FocusHandle {
        self.focus.clone()
    }
}

impl Render for TimelineView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let notice: SharedString = self.state.read(cx).connection_notice().unwrap_or_default().into();
        let status = self
            .model
            .error()
            .map(str::to_string)
            .or_else(|| self.model.notice.clone())
            .unwrap_or_else(|| notice.to_string());
        let is_error = self.model.error().is_some();
        let today = self.today();
        let open = self.model.detail(self.offset());

        let body = if let Some((title, entry)) = open {
            let day = self.model.open_day().map(str::to_string);
            let mut page = div()
                .id("timeline-day")
                .flex_1()
                .overflow_y_scroll()
                .px_3()
                .flex()
                .flex_col()
                .gap_2();
            match entry {
                Err(reason) => {
                    let text = if self.model.loading_detail() { "Loading".to_string() } else { reason };
                    page = page.child(div().text_sm().text_color(rgb(p.muted)).child(SharedString::from(text)));
                }
                Ok(detail) => {
                    page = page.child(blocks_view(&detail.blocks, window));
                    if !detail.times.is_empty() {
                        page = page
                            .child(group_title("Time per project"))
                            .child(div().text_sm().whitespace_normal().child(SharedString::from(detail.times.join(" \u{b7} "))));
                    }
                    if !detail.links.is_empty() {
                        page = page.child(group_title("Links"));
                        for (ix, link) in detail.links.iter().enumerate() {
                            let url = link.url.clone();
                            page = page.child(
                                div()
                                    .id(("link", ix))
                                    .text_sm()
                                    .text_color(rgb(p.accent))
                                    .cursor_pointer()
                                    .on_click(move |_, _, _| open_in_browser(&url))
                                    .child(SharedString::from(format!("{}  {}", link.title, link.host))),
                            );
                        }
                    }
                    page = page.child(
                        div().pt_2().text_xs().text_color(rgb(p.muted)).child(SharedString::from(detail.footer)),
                    );
                }
            }
            div()
                .flex_1()
                .min_h_0()
                .flex()
                .flex_col()
                .gap_2()
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap_2()
                        .px_3()
                        .pt_3()
                        .child(ui::button("back", "Timeline", p.text).on_click(cx.listener(|this, _, _, cx| {
                            this.model.close();
                            this.menu = false;
                            cx.notify();
                        })))
                        .child(
                            div()
                                .flex_1()
                                .text_lg()
                                .font_weight(gpui::FontWeight::SEMIBOLD)
                                .child(SharedString::from(title)),
                        )
                        .child(self.summarise_menu(day.as_deref(), cx)),
                )
                .child(page)
                .into_any_element()
        } else {
            let cards = self.model.cards(&today);
            let count = cards.len();
            let mut list = div()
                .id("timeline-list")
                .flex_1()
                .overflow_y_scroll()
                .px_3()
                .flex()
                .flex_col()
                .gap_2();
            if let Some(empty) = self.model.empty() {
                list = list.child(
                    div()
                        .flex_1()
                        .flex()
                        .flex_col()
                        .items_center()
                        .justify_center()
                        .gap_1()
                        .child(div().text_base().font_weight(gpui::FontWeight::SEMIBOLD).child(empty.title))
                        .child(
                            div()
                                .text_sm()
                                .text_color(rgb(p.muted))
                                .whitespace_normal()
                                .child(SharedString::from(empty.detail)),
                        ),
                );
            } else if !self.model.loaded() {
                list = list.child(div().text_sm().text_color(rgb(p.muted)).child("Loading"));
            }
            for (ix, card) in cards.into_iter().enumerate() {
                list = list.child(self.card_view(ix, card, cx));
            }
            div()
                .flex_1()
                .min_h_0()
                .flex()
                .flex_col()
                .gap_2()
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap_2()
                        .px_3()
                        .pt_3()
                        .child(
                            div()
                                .flex()
                                .items_baseline()
                                .gap_2()
                                .child(div().text_lg().font_weight(gpui::FontWeight::SEMIBOLD).child("Timeline"))
                                .child(div().text_sm().text_color(rgb(p.muted)).child(SharedString::from(count.to_string()))),
                        )
                        .child(div().flex_1())
                        .child(ui::button("refresh", "Refresh", p.text).on_click(cx.listener(|this, _, _, cx| this.reload(cx))))
                        .child(self.summarise_menu(None, cx)),
                )
                .child(list)
                .into_any_element()
        };

        div()
            .id("timeline")
            .size_full()
            .flex()
            .flex_col()
            .bg(rgb(p.content_bg))
            .text_color(rgb(p.text))
            .child(body)
            .child(
                div()
                    .px_3()
                    .h(px(24.0))
                    .text_xs()
                    .text_color(rgb(if is_error { p.bad } else { p.muted }))
                    .child(SharedString::from(status)),
            )
    }
}

fn group_title(text: &'static str) -> gpui::Div {
    div()
        .pt_2()
        .text_xs()
        .font_weight(gpui::FontWeight::SEMIBOLD)
        .text_color(rgb(ui::palette().muted))
        .child(text.to_uppercase())
}

