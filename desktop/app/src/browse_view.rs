//! The read-only lists: Alerts, Agents, Today, Memory and Transcripts. One screen draws them all from the rows `browse` builds. An
//! alert can be dismissed and a meeting opens its transcript. The Mac views are the reference.

use ironpet_shell_core::browse::{self, Kind, Row, RowAction, Tone};
use ironpet_shell_core::client::Client;
use ironpet_shell_core::inbox;

use gpui::{
    div, prelude::*, px, rgb, Context, Entity, FocusHandle, Focusable, SharedString, Window,
};

use crate::state::AppState;
use crate::text_input::TextInput;
use crate::ui;

pub struct BrowseView {
    state: Entity<AppState>,
    kind: Kind,
    /// None until the first read ends.
    rows: Option<Result<Vec<Row>, String>>,
    search: Entity<TextInput>,
    /// The transcript the person opened: the meeting's title and its text, or why it could not be read.
    detail: Option<(String, Option<Result<String, String>>)>,
    /// Seconds since 1970 for "5 min. ago". The previews fix it.
    now: Option<i64>,
}

impl BrowseView {
    pub fn new(
        state: Entity<AppState>,
        kind: Kind,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        let search = cx.new(|cx| TextInput::new("Search", cx));
        cx.observe(&search, |_, _, cx| cx.notify()).detach();
        window.focus(&search.read(cx).focus_handle(cx), cx);
        let mut view = Self {
            state,
            kind,
            rows: None,
            search,
            detail: None,
            now: None,
        };
        view.reload(cx);
        view
    }

    /// A view with rows read before and a fixed clock, for previews.
    #[cfg(feature = "previews")]
    pub fn for_preview(
        state: Entity<AppState>,
        kind: Kind,
        rows: Vec<Row>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let mut view = Self::new(state, kind, window, cx);
        view.rows = Some(Ok(rows));
        view
    }

    fn now(&self) -> i64 {
        self.now.unwrap_or_else(inbox::now)
    }

    /// Runs a call against the host off the UI thread. A view without a host does nothing.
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

    /// Reads the list again.
    pub fn reload(&mut self, cx: &mut Context<Self>) {
        let kind = self.kind;
        let now = self.now();
        self.on_host(
            cx,
            move |client| browse::load(client, kind, now),
            |this, rows, _| this.rows = Some(rows),
        );
    }

    fn dismiss(&mut self, id: String, cx: &mut Context<Self>) {
        self.on_host(
            cx,
            move |client| {
                client.dismiss_alert(&id).map_err(|e| e.to_string())
            },
            |this, result, cx| {
                if let Err(e) = result {
                    this.rows = Some(Err(e));
                } else {
                    this.reload(cx);
                }
            },
        );
    }

    fn open_text(&mut self, id: String, title: String, cx: &mut Context<Self>) {
        self.detail = Some((title, None));
        self.on_host(
            cx,
            move |client| {
                client.meeting_transcript(&id).map_err(|e| e.to_string())
            },
            |this, text, _| {
                if let Some((_, slot)) = &mut this.detail {
                    *slot = Some(text);
                }
            },
        );
    }
}

impl Focusable for BrowseView {
    fn focus_handle(&self, cx: &gpui::App) -> FocusHandle {
        self.search.read(cx).focus_handle(cx)
    }
}

fn tone_colour(tone: Tone) -> u32 {
    let p = ui::palette();
    match tone {
        Tone::Neutral => p.muted,
        Tone::Good => p.good,
        Tone::Warn => p.warn,
        Tone::Bad => p.bad,
    }
}

impl Render for BrowseView {
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let _ = self.now();
        let query = self.search.read(cx).text().to_string();
        let notice: SharedString = self
            .state
            .read(cx)
            .connection_notice()
            .unwrap_or_default()
            .into();
        let (rows, error) = match &self.rows {
            Some(Ok(rows)) => (browse::search(rows, &query), None),
            Some(Err(e)) => (vec![], Some(e.clone())),
            None => (vec![], None),
        };
        let count = rows.iter().filter(|r| !r.heading).count();

        let mut list = div()
            .id("browse-list")
            .flex_1()
            .overflow_y_scroll()
            .px_3()
            .flex()
            .flex_col()
            .gap_2();
        if rows.is_empty() {
            let text = match (&self.rows, &error) {
                (None, _) => "Loading".to_string(),
                (_, Some(_)) => String::new(),
                _ if !query.trim().is_empty() => "No match".to_string(),
                _ => self.kind.empty_text().to_string(),
            };
            list = list.child(div().text_sm().text_color(rgb(p.muted)).child(text));
        }
        for (ix, row) in rows.into_iter().enumerate() {
            if row.heading {
                list = list.child(
                    div()
                        .flex_none()
                        .pt_1()
                        .text_xs()
                        .font_weight(gpui::FontWeight::SEMIBOLD)
                        .text_color(rgb(p.muted))
                        .child(SharedString::from(row.title.to_uppercase())),
                );
                continue;
            }
            let id = row.id.clone();
            let title = row.title.clone();
            let action = row.action;
            let mut line = div()
                .id(("row", ix))
                .flex_none()
                .flex()
                .items_center()
                .gap_3()
                .px_3()
                .py_2()
                .rounded(px(8.0))
                .bg(rgb(p.card_bg))
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .flex()
                        .flex_col()
                        .child(div().text_sm().whitespace_normal().child(SharedString::from(row.title)))
                        .when(!row.subtitle.is_empty(), |col| {
                            col.child(
                                div()
                                    .text_xs()
                                    .text_color(rgb(p.muted))
                                    .whitespace_normal()
                                    .child(SharedString::from(row.subtitle.clone())),
                            )
                        }),
                );
            if let Some((text, tone)) = row.badge {
                line = line.child(ui::pill(text, tone_colour(tone)));
            }
            if let Some(when) = row.when {
                line = line.child(
                    div().text_xs().text_color(rgb(p.muted)).child(SharedString::from(when)),
                );
            }
            line = match action {
                Some(RowAction::Dismiss) => line.child(
                    ui::button(("dismiss", ix), "Dismiss", p.text).on_click(cx.listener(
                        move |this, _, _, cx| this.dismiss(id.clone(), cx),
                    )),
                ),
                Some(RowAction::OpenText) => line.child(
                    ui::button(("open-text", ix), "Transcript", p.text).on_click(cx.listener(
                        move |this, _, _, cx| this.open_text(id.clone(), title.clone(), cx),
                    )),
                ),
                None => line,
            };
            list = list.child(line);
        }

        let detail = self.detail.as_ref().map(|(title, text)| {
            let body: SharedString = match text {
                None => "Loading the transcript".into(),
                Some(Ok(t)) if t.trim().is_empty() => "The transcript is empty.".into(),
                Some(Ok(t)) => t.clone().into(),
                Some(Err(e)) => e.clone().into(),
            };
            div()
                .flex_none()
                .max_h(px(220.0))
                .mx_3()
                .p_3()
                .rounded(px(8.0))
                .bg(rgb(p.card_bg))
                .flex()
                .flex_col()
                .gap_1()
                .child(
                    div()
                        .flex()
                        .items_center()
                        .child(
                            div()
                                .flex_1()
                                .text_sm()
                                .font_weight(gpui::FontWeight::SEMIBOLD)
                                .child(SharedString::from(title.clone())),
                        )
                        .child(ui::button("close-text", "Close", p.muted).on_click(cx.listener(
                            |this, _, _, cx| {
                                this.detail = None;
                                cx.notify();
                            },
                        ))),
                )
                .child(
                    div()
                        .id("transcript-text")
                        .overflow_y_scroll()
                        .text_xs()
                        .whitespace_normal()
                        .child(body),
                )
        });

        div()
            .id("browse")
            .size_full()
            .flex()
            .flex_col()
            .gap_2()
            .bg(rgb(p.content_bg))
            .text_color(rgb(p.text))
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
                            .child(
                                div()
                                    .text_lg()
                                    .font_weight(gpui::FontWeight::SEMIBOLD)
                                    .child(self.kind.title()),
                            )
                            .child(
                                div()
                                    .text_sm()
                                    .text_color(rgb(p.muted))
                                    .child(SharedString::from(count.to_string())),
                            ),
                    )
                    .child(div().flex_1())
                    .child(
                        ui::button("refresh", "Refresh", p.text)
                            .on_click(cx.listener(|this, _, _, cx| this.reload(cx))),
                    )
                    .when(self.kind.searchable(), |h| {
                        h.child(
                            div()
                                .w(px(170.0))
                                .px_3()
                                .py_1p5()
                                .rounded_md()
                                .bg(rgb(p.field_bg))
                                .text_sm()
                                .child(self.search.clone()),
                        )
                    }),
            )
            .child(list)
            .children(detail)
            .child(
                div()
                    .px_3()
                    .h(px(24.0))
                    .text_xs()
                    .text_color(rgb(p.bad))
                    .child(SharedString::from(error.unwrap_or_else(|| notice.to_string()))),
            )
    }
}
