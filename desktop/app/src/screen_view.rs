//! The Screen page: what screen capture stored on the host, as the Mac's Screen section shows it. The windows that changed with their
//! newest changes, a search over the stored text, one capture in full, and the status with its pause buttons. A host with no capture
//! (the Windows and Linux host) or a device that may not read it answers with its own words, and the page shows them in place of the
//! list. Nothing is polled: the host counts screen reads against an hourly limit.

use ironpet_shell_core::client::Client;
use ironpet_shell_core::inbox;
use ironpet_shell_core::screen::{self, Failure, Loaded, Pause, Range, ScreenModel, State};

use gpui::{div, prelude::*, px, rgb, Context, Entity, FocusHandle, Focusable, SharedString, Subscription, Window};

use crate::chat_view::MONO;
use crate::state::AppState;
use crate::text_input::{InputEvent, TextInput};
use crate::ui;

pub struct ScreenView {
    state: Entity<AppState>,
    model: ScreenModel,
    search: Entity<TextInput>,
    _search_changed: Subscription,
    _search_submit: Subscription,
    /// Seconds since 1970 and the zone, so the previews are the same on every run.
    now: Option<i64>,
    offset_secs: Option<i32>,
}

impl ScreenView {
    pub fn new(state: Entity<AppState>, window: &mut Window, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        let search = cx.new(|cx| TextInput::new("Search screen text", cx));
        // Emptying the field brings the list back.
        let changed = cx.observe(&search, |this, input, cx| {
            if input.read(cx).text().trim().is_empty() && this.model.search().is_some() {
                this.model.clear_search();
                cx.notify();
            }
        });
        let submit = cx.subscribe(&search, |this, input, _: &InputEvent, cx| {
            let text = input.read(cx).text().trim().to_string();
            this.run_search(text, cx);
        });
        window.focus(&search.read(cx).focus_handle(cx), cx);
        let mut view = Self {
            state,
            model: ScreenModel::new(),
            search,
            _search_changed: changed,
            _search_submit: submit,
            now: None,
            offset_secs: None,
        };
        view.reload(cx);
        view
    }

    /// A view with what the host answered, and a fixed clock, for previews.
    #[cfg(feature = "previews")]
    pub fn for_preview(
        state: Entity<AppState>,
        loaded: Loaded,
        open: Option<screen::Capture>,
        now: i64,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let mut view = Self::new(state, window, cx);
        view.model.apply_load(loaded);
        if let Some(capture) = open {
            view.model.open(capture.id);
            let id = capture.id;
            view.model.apply_capture(id, Ok(capture));
        }
        view.now = Some(now);
        view.offset_secs = Some(0);
        view
    }

    fn now(&self) -> i64 {
        self.now.unwrap_or_else(inbox::now)
    }

    fn offset(&self) -> i32 {
        self.offset_secs.unwrap_or_else(|| {
            use chrono::Offset;
            chrono::Local::now().offset().fix().local_minus_utc()
        })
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

    /// Reads the status and the change list again.
    pub fn reload(&mut self, cx: &mut Context<Self>) {
        let range = self.model.range();
        self.on_host(cx, move |client| screen::load(client, range), |this, loaded: Loaded, _| this.model.apply_load(loaded));
    }

    fn set_range(&mut self, range: Range, cx: &mut Context<Self>) {
        self.model.range = Some(range);
        self.reload(cx);
    }

    fn run_search(&mut self, text: String, cx: &mut Context<Self>) {
        if text.is_empty() {
            self.model.clear_search();
            cx.notify();
            return;
        }
        let asked = text.clone();
        self.on_host(
            cx,
            move |client| client.screen_search(&text).map_err(|e| screen::failure(&e)),
            move |this, hits, _| this.model.apply_search(&asked, hits),
        );
    }

    fn open_capture(&mut self, id: i64, cx: &mut Context<Self>) {
        self.model.open(id);
        self.on_host(
            cx,
            move |client| client.screen_capture(id).map_err(|e| screen::failure(&e)),
            move |this, capture, _| this.model.apply_capture(id, capture),
        );
        cx.notify();
    }

    fn resume(&mut self, cx: &mut Context<Self>) {
        self.on_host(
            cx,
            move |client| client.screen_resume().map_err(|e| screen::failure(&e)),
            |this, status: Result<screen::Status, Failure>, _| this.model.apply_resume(status),
        );
    }

    fn pause(&mut self, pause: Pause, cx: &mut Context<Self>) {
        self.on_host(
            cx,
            move |client| client.screen_pause(pause).map_err(|e| screen::failure(&e)),
            |this, status: Result<screen::Status, Failure>, _| this.model.apply_pause(status),
        );
    }
}

impl Focusable for ScreenView {
    fn focus_handle(&self, cx: &gpui::App) -> FocusHandle {
        self.search.read(cx).focus_handle(cx)
    }
}

fn card() -> gpui::Div {
    div().rounded(px(10.0)).bg(rgb(ui::palette().card_bg))
}

impl ScreenView {
    fn status_card(&self, cx: &mut Context<Self>) -> Option<gpui::AnyElement> {
        let p = ui::palette();
        let status = self.model.status()?;
        let colour = match status.state() {
            State::Capturing => p.good,
            State::Paused => p.warn,
            State::Off => p.muted,
        };
        let mut buttons = div().flex().gap_2();
        if status.can_pause() {
            for (ix, pause) in Pause::ALL.into_iter().enumerate() {
                buttons = buttons.child(
                    ui::button(("pause", ix), pause.label(), p.text).on_click(cx.listener(move |this, _, _, cx| this.pause(pause, cx))),
                );
            }
        }
        if status.shows_resume() {
            let enabled = status.can_resume();
            let mut resume = ui::button("resume", "Resume", if enabled { p.text } else { p.muted }).opacity(if enabled { 1.0 } else { 0.5 });
            if enabled {
                resume = resume.on_click(cx.listener(|this, _, _, cx| this.resume(cx)));
            } else {
                resume = resume.cursor_default();
            }
            buttons = buttons.child(resume);
        }
        Some(
            card()
                .mx_3()
                .px_3()
                .py_2()
                .flex()
                .items_center()
                .gap_3()
                .child(div().size(px(8.0)).flex_none().rounded_full().bg(rgb(colour)))
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .flex()
                        .flex_col()
                        .child(
                            div()
                                .text_sm()
                                .font_weight(gpui::FontWeight::SEMIBOLD)
                                .text_color(rgb(colour))
                                .child(SharedString::from(status.headline(self.offset()))),
                        )
                        .child(ui::muted(status.summary(self.now()))),
                )
                .child(buttons)
                .into_any_element(),
        )
    }

    fn row(&self, id: gpui::ElementId, capture: Option<i64>, top: String, text: String, when: String, cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        let mut row = div()
            .id(id)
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
                    .child(div().text_sm().whitespace_normal().child(SharedString::from(top)))
                    .when(!text.is_empty(), |c| c.child(ui::muted(text).whitespace_normal())),
            )
            .child(div().text_xs().text_color(rgb(p.muted)).child(SharedString::from(when)));
        if let Some(id) = capture {
            row = row
                .cursor_pointer()
                .hover(|s| s.bg(rgb(p.hover_bg)))
                .on_click(cx.listener(move |this, _, _, cx| this.open_capture(id, cx)));
        }
        row.into_any_element()
    }

    fn list_page(&self, cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        let offset = self.offset();
        let mut list = div().id("screen-list").flex_1().overflow_y_scroll().px_3().flex().flex_col().gap_2();
        if let Some(reason) = self.model.unavailable() {
            list = list.child(
                div()
                    .flex_1()
                    .flex()
                    .flex_col()
                    .items_center()
                    .justify_center()
                    .gap_1()
                    .child(div().text_base().font_weight(gpui::FontWeight::SEMIBOLD).child("Screen capture is not available"))
                    .child(div().max_w(px(420.0)).text_sm().text_color(rgb(p.muted)).whitespace_normal().child(SharedString::from(reason.to_string()))),
            );
        } else if let Some((query, hits)) = self.model.search() {
            list = list.child(group_title(format!("Results for \"{query}\"")));
            if hits.is_empty() {
                list = list.child(ui::muted("No captures match."));
            }
            for (ix, hit) in hits.iter().enumerate() {
                let top = screen::capture_title(&hit.app, &hit.window, hit.url.as_deref());
                list = list.child(self.row(("hit", ix).into(), Some(hit.id), top, hit.snippet.replace('\n', " "), screen::short_time(&hit.time, offset), cx));
            }
        } else {
            let mut ranges = div().flex().gap_1p5();
            for (ix, range) in Range::ALL.into_iter().enumerate() {
                let on = self.model.range() == range;
                ranges = ranges.child(
                    div()
                        .id(("range", ix))
                        .px_2p5()
                        .py_1()
                        .rounded_full()
                        .text_xs()
                        .cursor_pointer()
                        .bg(rgb(if on { p.accent } else { p.field_bg }))
                        .text_color(rgb(if on { p.on_accent } else { p.text }))
                        .child(range.title())
                        .on_click(cx.listener(move |this, _, _, cx| this.set_range(range, cx))),
                );
            }
            list = list.child(ranges);
            if !self.model.loaded() {
                list = list.child(ui::muted("Loading"));
            }
            if let Some(text) = self.model.empty_text() {
                list = list.child(ui::muted(text));
            }
            for (wix, window) in self.model.windows().iter().enumerate() {
                list = list.child(group_title(screen::window_title(window)));
                if let Some(container) = &window.container {
                    list = list.child(ui::muted(format!("in {container}")));
                }
                for (lix, line) in window.changes.iter().enumerate() {
                    let change = screen::parse_change(line);
                    list = list.child(self.row(("change", wix * 1000 + lix).into(), change.id, change.text, String::new(), change.when, cx));
                }
                if let Some(more) = window.more.filter(|m| *m > 0) {
                    list = list.child(ui::muted(format!("{more} older")));
                }
            }
        }
        if self.model.unavailable().is_none() {
            list = list.child(ui::muted("Text is stored on the host with secrets redacted."));
        }
        list.into_any_element()
    }

    fn detail_page(&self, cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        let offset = self.offset();
        let mut page = div().id("screen-capture").flex_1().overflow_y_scroll().px_3().flex().flex_col().gap_3();
        match self.model.capture() {
            None => page = page.child(ui::muted("Loading")),
            Some(Err(e)) => page = page.child(div().text_sm().text_color(rgb(p.bad)).child(SharedString::from(e.clone()))),
            Some(Ok(capture)) => {
                let lines = screen::text_lines(capture);
                page = page
                    .child(
                        card()
                            .p(px(14.0))
                            .flex()
                            .flex_col()
                            .gap_1p5()
                            .child(div().flex().child(ui::pill(capture.app.clone(), p.chip_text)))
                            .child(
                                div()
                                    .text_xl()
                                    .font_weight(gpui::FontWeight::BOLD)
                                    .whitespace_normal()
                                    .child(SharedString::from(screen::capture_title(&capture.app, &capture.window, capture.url.as_deref()))),
                            )
                            .child(ui::muted(screen::short_time(&capture.time, offset)))
                            .children(capture.reference.clone().map(ui::muted)),
                    )
                    .child(group_title("Captured text".into()))
                    .child(
                        card().p(px(14.0)).flex().flex_col().text_xs().font_family(MONO).children(
                            lines.into_iter().map(|line| div().whitespace_normal().child(SharedString::from(if line.is_empty() { " ".to_string() } else { line }))),
                        ),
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
                div().flex().items_center().gap_2().px_3().pt_3().child(
                    ui::button("back", "Screen", p.text).on_click(cx.listener(|this, _, _, cx| {
                        this.model.close();
                        cx.notify();
                    })),
                ),
            )
            .child(page)
            .into_any_element()
    }
}

fn group_title(text: String) -> gpui::Div {
    div()
        .flex_none()
        .pt_1()
        .text_xs()
        .font_weight(gpui::FontWeight::SEMIBOLD)
        .text_color(rgb(ui::palette().muted))
        .child(SharedString::from(text))
}

impl Render for ScreenView {
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let connection = self.state.read(cx).connection_notice().unwrap_or_default();
        let (status, is_error) = match (self.model.error(), self.model.notice.clone()) {
            (Some(e), _) => (e.to_string(), true),
            (None, Some(n)) => (n, false),
            _ => (connection, true),
        };
        let open = self.model.open_id().is_some();
        let body = if open {
            self.detail_page(cx)
        } else {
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
                        .child(div().text_lg().font_weight(gpui::FontWeight::SEMIBOLD).child("Screen"))
                        .child(div().flex_1())
                        .child(ui::button("refresh", "Refresh", p.text).on_click(cx.listener(|this, _, _, cx| this.reload(cx))))
                        .child(
                            div()
                                .w(px(190.0))
                                .px_3()
                                .py_1p5()
                                .rounded_md()
                                .bg(rgb(p.field_bg))
                                .text_sm()
                                .child(self.search.clone()),
                        ),
                )
                .children(self.status_card(cx))
                .child(self.list_page(cx))
                .into_any_element()
        };
        div()
            .id("screen")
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
