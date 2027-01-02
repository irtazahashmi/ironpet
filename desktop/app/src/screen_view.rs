//! The Screen page: what screen capture stored on the host, as the Mac's Screen section shows it. The windows that changed with their
//! newest changes, a search over the stored text, one capture in full, and the status with its pause buttons. A host with no capture
//! (the Windows and Linux host) or a device that may not read it answers with its own words, and the page shows them in place of the
//! list. Nothing is polled: the host counts screen reads against an hourly limit.

use ironpet_shell_core::client::Client;
use ironpet_shell_core::inbox;
use ironpet_shell_core::screen::{self, Loaded, ScreenModel};

use gpui::{div, prelude::*, px, rgb, Context, Entity, FocusHandle, Focusable, SharedString, Subscription, Window};

use crate::chat_view::MONO;
use crate::state::AppState;
use crate::text_input::{InputEvent, TextInput};
use crate::ui;

/// "Open Settings" on the off notice: the main window shows Settings.
pub struct OpenSettings;

pub struct ScreenView {
    state: Entity<AppState>,
    model: ScreenModel,
    search: Entity<TextInput>,
    focus: FocusHandle,
    _search_changed: Subscription,
    _search_submit: Subscription,
    /// Seconds since 1970 and the zone, so the previews are the same on every run.
    now: Option<i64>,
    offset_secs: Option<i32>,
}

impl ScreenView {
    pub fn new(state: Entity<AppState>, _window: &mut Window, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        let search = cx.new(|cx| TextInput::new("Search", cx));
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
        let mut view = Self {
            state,
            model: ScreenModel::new(),
            search,
            focus: cx.focus_handle(),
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
        self.on_host(cx, screen::load, |this, loaded: Loaded, _| this.model.apply_load(loaded));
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
}

impl gpui::EventEmitter<OpenSettings> for ScreenView {}

impl Focusable for ScreenView {
    fn focus_handle(&self, _cx: &gpui::App) -> FocusHandle {
        self.focus.clone()
    }
}

fn card() -> gpui::Div {
    div().rounded(px(10.0)).bg(crate::ui::card_fill())
}

impl ScreenView {
    /// A row of the list, as the Mac draws it: a window icon, "App: window" in bold, the first line of the text, and the time.
    fn row(&self, id: gpui::ElementId, capture: i64, top: String, text: String, when: String, cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        div()
            .id(id)
            .flex_none()
            .flex()
            .items_center()
            .gap_3()
            .px_3()
            .py_1()
            .rounded(px(8.0))
            .bg(crate::ui::card_fill())
            .cursor_pointer()
            .hover(|s| s.bg(crate::ui::card_hover_fill()))
            .child(gpui::svg().path("icons/window.svg").size(px(14.0)).flex_none().text_color(rgb(p.muted)))
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .flex_col()
                    .child(div().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::BOLD).child(SharedString::from(top)))
                    .when(!text.is_empty(), |c| c.child(ui::muted(text).text_size(crate::ui::tpx(11.0)))),
            )
            .child(div().text_size(crate::ui::tpx(10.0)).text_color(rgb(p.muted)).child(SharedString::from(when)))
            .on_click(cx.listener(move |this, _, _, cx| this.open_capture(capture, cx)))
            .into_any_element()
    }

    fn list_page(&self, cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        let offset = self.offset();
        let mut list = div().id("screen-list").flex_1().min_h_0().overflow_y_scroll().px(ui::gutter(16.0)).pt(ui::under_header(12.0)).pb_3().flex().flex_col().gap_2();
        if let Some(reason) = self.model.unavailable() {
            return list
                .child(
                    div()
                        .flex_1()
                        .flex()
                        .flex_col()
                        .items_center()
                        .justify_center()
                        .gap_1()
                        .child(div().text_base().font_weight(gpui::FontWeight::SEMIBOLD).child("Screen capture is not available"))
                        .child(div().max_w(px(420.0)).text_sm().text_color(rgb(p.muted)).whitespace_normal().child(SharedString::from(reason.to_string()))),
                )
                .into_any_element();
        }
        let recent = self.model.recent();
        // A server on another computer holds the text, so the footer names it instead of "this PC".
        let other_server = self.state.read(cx).setup.as_ref().filter(|setup| !setup.same_computer()).map(|setup| setup.host_name.clone());
        if let Some(r) = recent {
            let mut head = div().flex().flex_col().gap_1().px_0p5().child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(SharedString::from(r.summary(self.now()))));
            if !r.enabled {
                head = head.child(
                    div()
                        .flex()
                        .items_center()
                        .gap_2()
                        .child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child("Screen capture is off"))
                        .child(
                            div()
                                .id("open-settings")
                                .h(px(20.0))
                                .px_2()
                                .flex()
                                .items_center()
                                .rounded_md()
                                .bg(crate::ui::field_hover_fill())
                                .text_size(crate::ui::tpx(11.0))
                                .cursor_pointer()
                                .child("Open Settings")
                                .on_click(cx.listener(|_, _, _, cx| cx.emit(OpenSettings))),
                        ),
                );
            }
            list = list.child(head);
        }
        if let Some((query, hits)) = self.model.search() {
            list = list.child(group_title(format!("Results for \"{query}\"")));
            if hits.is_empty() {
                list = list.child(ui::muted("No matches"));
            }
            for (ix, hit) in hits.iter().enumerate() {
                let top = screen::with_device(screen::capture_title(&hit.app, &hit.window, hit.url.as_deref()), hit.device.as_deref());
                list = list.child(self.row(("hit", ix).into(), hit.id, top, hit.snippet.replace('\n', " "), ironpet_shell_core::transcripts::date_label(&hit.time, offset), cx));
            }
        } else {
            if !self.model.loaded() {
                list = list.child(ui::muted("Loading"));
            }
            if let Some(text) = self.model.empty_text() {
                list = list.child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(text));
            }
            for (ix, c) in recent.map(|r| r.captures.as_slice()).unwrap_or(&[]).iter().enumerate() {
                let top = screen::with_device(screen::capture_title(&c.app, &c.window, c.url.as_deref()), c.device.as_deref());
                list = list.child(self.row(("capture", ix).into(), c.id, top, screen::preview_line(&c.text), ironpet_shell_core::transcripts::date_label(&c.time, offset), cx));
            }
        }
        if let Some(r) = recent {
            list = list.child(div().px_0p5().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(SharedString::from(r.footer_on(other_server.as_deref()))));
        }
        list.into_any_element()
    }

    /// Back from a capture to the list.
    fn go_back(&mut self, cx: &mut Context<Self>) {
        self.model.close();
        cx.notify();
    }

    fn detail_page(&self, cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        let offset = self.offset();
        let mut page = div().id("screen-capture").flex_1().overflow_y_scroll().px(ui::gutter(16.0)).pt(ui::under_header(12.0)).pb_4().flex().flex_col().gap_3();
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
                            .gap_2()
                            .child(div().flex().child(ui::pill(capture.app.clone(), p.chip_text)))
                            .child(
                                div()
                                    .text_size(crate::ui::tpx(20.0))
                                    .font_weight(gpui::FontWeight::BOLD)
                                    .whitespace_normal()
                                    .child(SharedString::from(screen::with_device(screen::capture_title(&capture.app, &capture.window, capture.url.as_deref()), capture.device.as_deref()))),
                            )
                            .child(div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child(SharedString::from(ironpet_shell_core::transcripts::date_label(&capture.time, offset))))
                            .children(capture.reference.clone().map(|r| {
                                div().flex().child(
                                    div().px_1p5().h(px(18.0)).flex().items_center().rounded_md().bg(crate::ui::field_fill()).font_family(MONO).text_size(crate::ui::tpx(11.0)).child(SharedString::from(r)),
                                )
                            })),
                    )
                    .child(group_title("Captured text".into()))
                    .child(
                        card().p(px(14.0)).flex().flex_col().text_size(crate::ui::tpx(12.0)).children(
                            lines.into_iter().map(|line| div().whitespace_normal().child(SharedString::from(if line.is_empty() { " ".to_string() } else { line }))),
                        ),
                    );
            }
        }
        div()
            .relative()
            .flex_1()
            .min_h_0()
            .flex()
            .flex_col()
            .child(page)
            .child(ui::pinned(ui::detail_header("Screen", cx.listener(|this, _, _, cx| this.go_back(cx)), Vec::new())))
            .into_any_element()
    }
}

fn group_title(text: String) -> gpui::Div {
    ui::group_title(text)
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
                .relative()
                .flex_1()
                .min_h_0()
                .flex()
                .flex_col()
                .child(self.list_page(cx))
                .child(ui::pinned(
                    ui::view_header("Screen")
                        .child(div().flex_1())
                        .child(ui::search_box(self.search.clone())),
                ))
                .into_any_element()
        };
        div()
            .id("screen")
            .track_focus(&self.focus)
            .on_key_down(cx.listener(|this, event: &gpui::KeyDownEvent, _, cx| {
                // Esc goes back from a capture, as the Mac's `.cancelAction`.
                if ui::is_escape(event) && this.model.open_id().is_some() {
                    this.go_back(cx);
                    cx.stop_propagation();
                }
            }))
            .size_full()
            .flex()
            .flex_col()
            .relative()
            .text_color(rgb(p.text))
            .child(body)
            .children((!status.is_empty()).then(|| {
                div()
                    .absolute()
                    .bottom_0()
                    .left_0()
                    .w_full()
                    .px(ui::gutter(12.0))
                    .py_1()
                    .text_xs()
                    .text_color(rgb(if is_error { p.bad } else { p.muted }))
                    .child(SharedString::from(status))
            }))
    }
}

#[cfg(test)]
mod tests {
    use std::sync::mpsc::channel;

    use gpui::TestAppContext;
    use ironpet_shell_core::screen::Capture;

    use super::*;

    #[gpui::test]
    fn an_open_capture_has_a_pinned_header_with_a_back_arrow_and_esc_goes_back(cx: &mut TestAppContext) {
        let (tx, _rx) = channel();
        let state = cx.new(|_| AppState::new(tx));
        let (view, vcx) = cx.add_window_view(|window, cx| {
            let mut view = ScreenView::new(state.clone(), window, cx);
            view.model.open(7);
            view.model.apply_capture(7, Ok(Capture { id: 7, app: "Safari".into(), window: "Docs".into(), text: Some("hello".into()), ..Capture::default() }));
            view
        });
        crate::ui::set_content_width(1000.0);
        vcx.simulate_resize(gpui::size(px(1000.0), px(700.0)));
        vcx.run_until_parked();
        ui::assert_detail_header(vcx, &[]);
        let focus = view.read_with(vcx, |view, _| view.focus.clone());
        vcx.update(|window, cx| window.focus(&focus, cx));
        vcx.simulate_keystrokes("escape");
        assert!(view.read_with(vcx, |view, _| view.model.open_id().is_none()), "Esc went back to the list");
        crate::ui::set_content_width(0.0);
    }
}
