//! The read-only lists: Alerts, Agents, Memory and Transcripts. One screen draws them all from the rows `browse` builds. An
//! alert can be dismissed and a meeting opens its transcript. The Mac views are the reference.

use ironpet_shell_core::browse::{self, Kind, Row, RowAction, Tone};
use ironpet_shell_core::client::Client;
use ironpet_shell_core::inbox;
use ironpet_shell_core::watch_sessions::{self, FocusOutcome};

use gpui::{
    div, prelude::*, px, rgb, Context, Entity, FocusHandle, Focusable, SharedString, Window,
};

mod memory;

use crate::state::AppState;
use crate::text_input::TextInput;
use crate::ui;

/// The Memory list's empty state asks for the Memory settings.
pub struct OpenMemorySettings;

/// "Ask Ghost" on a transcript page: these files go on the chat's message and the chat opens.
pub struct AttachToChat(pub Vec<std::path::PathBuf>);

/// A source chip or an Inbox item on a memory page opens that section of the window.
pub struct OpenSection(pub ironpet_shell_core::nav::NavItem);

pub struct BrowseView {
    state: Entity<AppState>,
    kind: Kind,
    /// None until the first read ends.
    rows: Option<Result<Vec<Row>, String>>,
    search: Entity<TextInput>,
    focus: FocusHandle,
    /// The transcript the person opened: the meeting's title and its text, or why it could not be read.
    detail: Option<(String, Option<Result<String, String>>)>,
    /// The chip of the Memory list.
    filter: browse::MemoryFilter,
    /// The pages opened from the Memory list, as (id, name). Empty while the list shows.
    trail: Vec<(String, String)>,
    page: Option<Result<ironpet_shell_core::memory::Page, String>>,
    /// The Transcripts screen, which draws itself.
    transcripts: Option<Entity<crate::transcripts_view::TranscriptsView>>,
    /// The editors, toggles and extra data of the open page.
    ui: memory::PageUi,
    /// The Clean up sheet.
    cleanup: Option<memory::Cleanup>,
    /// Seconds since 1970 for "5 min. ago". The previews fix it.
    now: Option<i64>,
    /// Why the server did not open a session's window, shown above the Agents list.
    open_notice: Option<String>,
}

impl BrowseView {
    pub fn new(
        state: Entity<AppState>,
        kind: Kind,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        let search = cx.new(|cx| TextInput::new(if kind == Kind::Memory { "Search pages and facts" } else { "Search" }, cx));
        cx.observe(&search, |_, _, cx| cx.notify()).detach();
        let mut view = Self {
            state,
            kind,
            rows: None,
            search,
            focus: cx.focus_handle(),
            detail: None,
            trail: Vec::new(),
            page: None,
            ui: memory::PageUi::default(),
            transcripts: None,
            cleanup: None,
            filter: browse::MemoryFilter::All,
            now: None,
            open_notice: None,
        };
        if kind == Kind::Transcripts {
            let screen = cx.new(|cx| crate::transcripts_view::TranscriptsView::new(view.state.clone(), cx));
            cx.subscribe(&screen, |_, _, event: &crate::transcripts_view::AskAbout, cx| cx.emit(AttachToChat(event.0.clone()))).detach();
            view.transcripts = Some(screen);
        }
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

    /// The Transcripts screen with a library read before, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_transcripts(
        &mut self,
        library: ironpet_shell_core::transcripts::Library,
        open: Option<(String, ironpet_shell_core::transcripts::Page)>,
        text: Option<&'static str>,
        cx: &mut Context<Self>,
    ) {
        let state = self.state.clone();
        self.transcripts = Some(cx.new(|cx| crate::transcripts_view::TranscriptsView::for_preview(state, library, open, text, cx)));
    }

    /// A Memory view with one page open, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_page(&mut self, page: ironpet_shell_core::memory::Page) {
        self.trail = vec![(page.id.clone(), page.title.clone())];
        // The Mac sample reaches Maya Chen from Lighthouse, and a second Maya page may be the same person.
        let person = page.kind == "person";
        if person {
            self.trail.insert(0, ("page_dcbe83cea3fc".into(), "Lighthouse".into()));
        }
        let duplicates = if person { vec![ironpet_shell_core::memory::Duplicate { id: "page_maya_cheng".into(), name: "Maya Cheng".into(), facts: 1 }] } else { Vec::new() };
        self.ui.details = Some(ironpet_shell_core::memory::Details { name: page.title.clone(), user_name: (page.kind == "me").then(|| "Alex Morgan".to_string()), duplicates, ..Default::default() });
        self.page = Some(Ok(page));
    }

    /// A Memory view with the Clean up sheet showing what it found, for previews.
    #[cfg(feature = "previews")]
    pub fn preview_cleanup(&mut self, run: ironpet_shell_core::memory::CleanupRun) {
        self.cleanup = Some(memory::Cleanup { running: false, run: Some(run), message: None });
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
        if let Some(screen) = self.transcripts.clone() {
            screen.update(cx, |t, cx| t.reload(cx));
            return;
        }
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

    /// The chips of the Memory list: All, People, Projects, Organizations, Topics and Tools.
    fn filter_chips(&self, cx: &mut Context<Self>) -> gpui::Div {
        let p = ui::palette();
        // The chips give way first when the window is narrow: the title and the search field stay, and the chips scroll sideways
        // so none is cut off for good. The wand stays outside the scrolling part.
        let mut row = div().id("memory-chips").flex_shrink(1.0).min_w(px(0.0)).overflow_x_scroll().flex().items_center().gap_1p5();
        for (ix, chip) in browse::MemoryFilter::ALL.into_iter().enumerate() {
            let on = self.filter == chip;
            row = row.child(
                div()
                    .id(("chip", ix))
                    .flex_none()
                    .h(px(22.0))
                    .px_2p5()
                    .flex()
                    .items_center()
                    .rounded_full()
                    .text_size(crate::ui::tpx(12.0))
                    .font_weight(if on { gpui::FontWeight::SEMIBOLD } else { gpui::FontWeight::NORMAL })
                    .bg(if on { rgb(p.accent) } else { gpui::rgba((p.field_bg << 8) | 0xff) })
                    .text_color(if on { gpui::white() } else { rgb(p.text).into() })
                    .cursor_pointer()
                    .child(chip.title())
                    .on_click(cx.listener(move |this, _, _, cx| {
                        this.filter = chip;
                        cx.notify();
                    })),
            );
        }
        // A chip that is cut off by the edge fades out instead of leaving a sliver.
        let fade = div().absolute().top_0().right_0().h_full().w(px(18.0)).bg(gpui::linear_gradient(
            90.0,
            gpui::linear_color_stop(gpui::rgba(p.content_bg << 8), 0.0),
            gpui::linear_color_stop(gpui::rgba((p.content_bg << 8) | 0xff), 1.0),
        ));
        div().flex_shrink(1.0).min_w(px(0.0)).flex().items_center().gap_1p5().child(div().relative().min_w(px(0.0)).flex_shrink(1.0).child(row).child(fade)).child(
            div()
                .id("memory-cleanup")
                .flex_none()
                .size(px(22.0))
                .flex()
                .items_center()
                .justify_center()
                .rounded_md()
                .bg(crate::ui::field_fill())
                .cursor_pointer()
                .child(gpui::svg().path("icons/wand.svg").size(px(12.0)).text_color(rgb(p.text)))
                .on_click(cx.listener(|this, _, _, cx| this.start_cleanup(cx))),
        )
    }

    fn dismiss_all(&mut self, cx: &mut Context<Self>) {
        self.on_host(
            cx,
            |client| client.dismiss_all_alerts().map_err(|e| e.to_string()),
            |this, result, cx| match result {
                Err(e) => this.rows = Some(Err(e)),
                Ok(()) => this.reload(cx),
            },
        );
    }

    fn clear_finished(&mut self, cx: &mut Context<Self>) {
        let ids: Vec<String> = match &self.rows {
            Some(Ok(rows)) => rows.iter().filter(|r| r.agent.as_ref().is_some_and(|a| a.group.finished())).map(|r| r.id.clone()).collect(),
            _ => return,
        };
        self.on_host(
            cx,
            move |client| {
                for id in &ids {
                    client.acknowledge_agent(id).map_err(|e| e.to_string())?;
                }
                Ok::<(), String>(())
            },
            |this, result, cx| match result {
                Err(e) => this.rows = Some(Err(e)),
                Ok(()) => this.reload(cx),
            },
        );
    }

    fn focus_agent(&mut self, id: String, cx: &mut Context<Self>) {
        self.on_host(
            cx,
            move |client| client.focus_agent(&id),
            |this, result, cx| match result {
                // A 403 or 503 says where Open works. The list stays, with a line above it.
                Err(e) => match focus_outcome(this, &e, cx) {
                    FocusOutcome::Notice(text) => this.open_notice = Some(text),
                    FocusOutcome::Error(text) => this.rows = Some(Err(text)),
                },
                // The server marks a finished session as seen, so the list changes.
                Ok(()) => {
                    this.open_notice = None;
                    this.reload(cx);
                }
            },
        );
    }

    fn ask_about(&mut self, id: String, cx: &mut Context<Self>) {
        self.on_host(
            cx,
            move |client| client.ask_about_alert(&id).map_err(|e| e.to_string()),
            |this, result, _| {
                if let Err(e) = result {
                    this.rows = Some(Err(e));
                }
            },
        );
    }

    /// One alert as the Mac draws it: the status icon, the title and subtitle, the coloured label with the time since, and the buttons.
    fn alert_card(&mut self, ix: usize, row: &Row, card: browse::AlertCard, pet: &str, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let colour = match card.tone {
            Tone::Bad => p.bad,
            Tone::Warn => p.warn,
            Tone::Good => p.good,
            Tone::Neutral => p.accent,
        };
        let icon = if card.symbol.contains("eye") {
            "icons/alert-eye.svg"
        } else if card.symbol.contains("thumb") {
            "icons/alert-thumb.svg"
        } else {
            "icons/alert-x.svg"
        };
        let button = |id: &'static str, label: String, with_icon: bool| {
            div()
                .id((id, ix))
                .flex_none()
                .h(px(20.0))
                .px_2()
                .flex()
                .items_center()
                .gap_1()
                .rounded_md()
                .bg(crate::ui::button_fill())
                .when(crate::ui::is_light(), |b| b.border_1().border_color(crate::ui::field_edge()))
                .text_size(crate::ui::tpx(11.0))
                .cursor_pointer()
                .hover(|s| s.bg(crate::ui::field_hover_fill()))
                .when(with_icon, |b| b.child(gpui::svg().path("icons/sparkle.svg").size(px(11.0)).text_color(rgb(p.text))))
                .child(SharedString::from(label))
        };
        let (open_id, ask_id, dismiss_id, close_id) = (card.url.clone(), row.id.clone(), row.id.clone(), row.id.clone());
        let group = SharedString::from(format!("alert-{ix}"));
        let title = one_line_title(&row.title);
        div()
            .group(group.clone())
            .flex_none()
            .flex()
            .gap(px(10.0))
            .px(px(12.0))
            .py(px(9.0))
            .rounded(px(10.0))
            .bg(crate::ui::card_fill())
            .child(div().flex_none().mt(px(1.0)).size(px(18.0)).flex().items_center().justify_center().child(gpui::svg().path(icon).size(px(16.0)).flex_none().text_color(rgb(colour))))
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .flex_col()
                    .gap(px(3.0))
                    .child(div().min_w_0().overflow_hidden().whitespace_nowrap().text_ellipsis().text_size(crate::ui::tpx(13.0)).line_height(crate::ui::tpx(16.0)).font_weight(gpui::FontWeight::MEDIUM).child(SharedString::from(title)))
                    .when(!row.subtitle.is_empty(), |c| {
                        c.child(div().min_w_0().overflow_hidden().whitespace_nowrap().text_ellipsis().text_size(crate::ui::tpx(11.0)).line_height(crate::ui::tpx(13.0)).text_color(rgb(p.muted)).child(SharedString::from(row.subtitle.clone())))
                    })
                    .child(
                        div()
                            .flex()
                            .gap_1p5()
                            .pt_0p5()
                            .when_some(card.url.clone(), |r, _| {
                                r.child(button("alert-open", "Open".to_string(), false).on_click(cx.listener(move |this, _, _, cx| {
                                    // As on the Mac, opening an alert also dismisses it.
                                    if let Some(url) = &open_id {
                                        crate::tasks_view::open_in_browser(url);
                                    }
                                    this.dismiss(dismiss_id.clone(), cx);
                                })))
                            })
                            .when(card.can_ask, |r| {
                                r.child(button("alert-ask", format!("Ask {pet}"), true).on_click(cx.listener(move |this, _, _, cx| this.ask_about(ask_id.clone(), cx))))
                            }),
                    ),
            )
            .child(
                div()
                    .flex_none()
                    .flex()
                    .items_start()
                    .gap_2()
                    .text_size(crate::ui::tpx(11.0))
                    .child(div().font_weight(gpui::FontWeight::BOLD).text_color(rgb(colour)).child(SharedString::from(row.badge.as_ref().map(|b| b.0.clone()).unwrap_or_default())))
                    // The time gives way to the dismiss button while the pointer is over the card.
                    .child(
                        div()
                            .relative()
                            .child(div().text_color(rgb(p.muted)).group_hover(group.clone(), |s| s.invisible()).child(SharedString::from(card.elapsed.clone())))
                            .child(
                                div()
                                    .id(("alert-dismiss", ix))
                                    .absolute()
                                    .top_0()
                                    .right_0()
                                    .size(px(16.0))
                                    .flex()
                                    .items_center()
                                    .justify_center()
                                    .cursor_pointer()
                                    .invisible()
                                    .group_hover(group, |s| s.visible())
                                    .child(gpui::svg().path("icons/x.svg").size(px(12.0)).text_color(rgb(p.muted)))
                                    .on_click(cx.listener(move |this, _, _, cx| this.dismiss(close_id.clone(), cx))),
                            ),
                    ),
            )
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

impl gpui::EventEmitter<OpenMemorySettings> for BrowseView {}
impl gpui::EventEmitter<OpenSection> for BrowseView {}
impl gpui::EventEmitter<AttachToChat> for BrowseView {}

impl Focusable for BrowseView {
    fn focus_handle(&self, _cx: &gpui::App) -> FocusHandle {
        self.focus.clone()
    }
}

/// The little numbers in the Agents header: how many sessions need you, work, failed and are done.
fn count_dots(rows: Option<&Vec<Row>>) -> gpui::Div {
    let p = ui::palette();
    let count = |g: browse::AgentGroup| rows.map_or(0, |r| r.iter().filter(|r| r.agent.as_ref().is_some_and(|a| a.group == g)).count());
    let mut out = div().flex().items_center().gap_1();
    for (group, colour) in [
        (browse::AgentGroup::NeedsYou, p.warn),
        (browse::AgentGroup::Working, p.accent),
        (browse::AgentGroup::Failed, p.bad),
        (browse::AgentGroup::Done, p.good),
    ] {
        let n = count(group);
        if n > 0 {
            out = out.child(
                div()
                    .px_1p5()
                    .h(px(16.0))
                    .flex()
                    .items_center()
                    .rounded_full()
                    .bg(gpui::rgba((colour << 8) | 0x33))
                    .text_size(crate::ui::tpx(10.0))
                    .font_weight(gpui::FontWeight::SEMIBOLD)
                    .text_color(rgb(colour))
                    .child(SharedString::from(n.to_string())),
            );
        }
    }
    out
}

/// One session as the Mac draws it: a status icon, the folder name and prompt, the step it is on, the agent's name and the time.
fn agent_card(ix: usize, row: &Row, card: browse::AgentCard) -> gpui::Stateful<gpui::Div> {
    use browse::AgentGroup::*;
    let p = ui::palette();
    let (icon, colour) = match card.group {
        NeedsYou => ("icons/agent-hand.svg", p.warn),
        Working => ("icons/agent-spinner.svg", p.text),
        Failed => ("icons/alert-x.svg", p.bad),
        Done => ("icons/agent-check.svg", p.good),
    };
    let time_colour = match card.group {
        NeedsYou => p.warn,
        Working => p.accent,
        _ => p.muted,
    };
    let chip = card.detail.clone().map(|d| {
        let (glyph, text) = if card.group == NeedsYou {
            ("icons/bubble.svg", p.warn)
        } else if d.starts_with("Edit") {
            ("icons/pencil.svg", p.muted)
        } else {
            ("icons/settings.svg", p.muted)
        };
        div()
            .flex_none()
            .max_w_full()
            .h(px(20.0))
            .px_2()
            .flex()
            .items_center()
            .gap_1p5()
            .rounded_md()
            .bg(gpui::rgba((p.field_hover << 8) | 0x88))
            .text_size(crate::ui::tpx(11.0))
            .text_color(rgb(text))
            .child(gpui::svg().path(glyph).size(px(11.0)).flex_none().text_color(rgb(text)))
            .child(div().min_w_0().text_ellipsis().overflow_hidden().whitespace_nowrap().child(SharedString::from(d)))
    });
    div()
        .id(("agent", ix))
        .flex_none()
        .flex()
        .gap_3()
        .px_3()
        .py_2()
        .rounded(px(8.0))
        .bg(crate::ui::card_fill())
        .cursor_pointer()
        .child(div().pt_0p5().child(gpui::svg().path(icon).size(px(16.0)).flex_none().text_color(rgb(colour))))
        .child(
            div()
                .flex_1()
                .min_w_0()
                .flex()
                .flex_col()
                .gap_0p5()
                .child(div().min_w_0().overflow_hidden().whitespace_nowrap().text_ellipsis().text_size(crate::ui::tpx(13.0)).line_height(crate::ui::tpx(17.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(SharedString::from(row.title.clone())))
                .when(!row.subtitle.is_empty(), |c| {
                    c.child(div().text_size(crate::ui::tpx(11.0)).line_height(crate::ui::tpx(14.0)).text_color(rgb(p.muted)).whitespace_normal().child(SharedString::from(row.subtitle.clone())))
                })
                .children(chip.map(|c| div().flex().pt_1().child(c))),
        )
        .child(
            div()
                .flex_none()
                .flex()
                .items_start()
                .gap_2()
                .text_size(crate::ui::tpx(11.0))
                .child(
                    div()
                        .px_2()
                        .h(px(18.0))
                        .flex()
                        .items_center()
                        .rounded_full()
                        .bg(crate::ui::field_fill())
                        .text_color(rgb(p.muted))
                        .child(SharedString::from(card.source.clone())),
                )
                .child(div().h(px(18.0)).flex().items_center().text_color(rgb(time_colour)).child(SharedString::from(card.duration.clone()))),
        )
}

/// An item's icon: the host names an SF Symbol, and the nearest of the app's own icons is drawn in the colour the Mac uses for it.
fn symbol_icon(symbol: &str) -> gpui::Svg {
    let p = ui::palette();
    let (path, colour) = if symbol.starts_with("xmark") {
        ("icons/alert-x.svg", p.bad)
    } else if symbol.starts_with("eye") {
        ("icons/alert-eye.svg", p.accent)
    } else if symbol.starts_with("waveform") {
        ("icons/transcripts.svg", p.accent)
    } else if symbol.starts_with("hand.raised") {
        ("icons/agent-hand.svg", p.warn)
    } else if symbol.starts_with("checkmark") {
        ("icons/agent-check.svg", p.good)
    } else if symbol.starts_with("hand.thumbsup") {
        ("icons/alert-thumb.svg", p.accent)
    } else {
        ("icons/bubble.svg", p.muted)
    };
    gpui::svg().path(path).size(px(16.0)).flex_none().text_color(rgb(colour))
}

/// A memory page as the Mac lists it: a kind icon, the name with a coloured kind tag, the summary, and the fact count over the date.
fn memory_card(ix: usize, row: &Row) -> gpui::Stateful<gpui::Div> {
    let p = ui::palette();
    let kind = row.symbol.clone().unwrap_or_default();
    let icon = match kind.as_str() {
        "me" => "icons/person-circle.svg",
        "project" => "icons/folder.svg",
        _ => "icons/person.svg",
    };
    div()
        .id(("memory", ix))
        .flex_none()
        .flex()
        .gap_3()
        .px_3()
        .py_2()
        .rounded(px(8.0))
        .bg(crate::ui::card_fill())
        .child(div().pt_0p5().child(gpui::svg().path(icon).size(px(14.0)).flex_none().text_color(rgb(p.accent))))
        .child(
            div()
                .flex_1()
                .min_w_0()
                .flex()
                .flex_col()
                .gap_0p5()
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap_2()
                        .child(div().min_w_0().overflow_hidden().whitespace_nowrap().text_ellipsis().text_size(crate::ui::tpx(13.0)).line_height(crate::ui::tpx(17.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(SharedString::from(row.title.clone())))
                        .children(row.badge.as_ref().map(|(label, _)| {
                            div()
                                .px_1p5()
                                .h(px(16.0))
                                .flex()
                                .items_center()
                                .rounded_md()
                                .bg(gpui::rgba((p.accent << 8) | 0x2e))
                                .text_size(crate::ui::tpx(10.0))
                                .font_weight(gpui::FontWeight::SEMIBOLD)
                                .text_color(rgb(p.accent))
                                .child(SharedString::from(label.clone()))
                        })),
                )
                .child(div().text_size(crate::ui::tpx(11.0)).line_height(crate::ui::tpx(14.0)).text_color(rgb(p.muted)).whitespace_normal().child(SharedString::from(row.subtitle.clone()))),
        )
        .child(
            div()
                .flex_none()
                .flex()
                .flex_col()
                .items_end()
                .gap_0p5()
                .text_size(crate::ui::tpx(11.0))
                .child(div().child(SharedString::from(row.count_label.clone().unwrap_or_default())))
                .child(div().text_size(crate::ui::tpx(10.0)).text_color(rgb(p.muted)).child(SharedString::from(row.when.clone().unwrap_or_default()))),
        )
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
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        if let Some(screen) = &self.transcripts {
            return screen.clone().into_any_element();
        }
        if self.kind == Kind::Memory && !self.trail.is_empty() {
            return self.render_page(window, cx);
        }
        let sheet = self.cleanup_sheet(cx);
        self.render_list(sheet, cx).into_any_element()
    }
}

impl BrowseView {
    fn render_list(&mut self, sheet: Option<gpui::AnyElement>, cx: &mut Context<Self>) -> gpui::Stateful<gpui::Div> {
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
            Some(Ok(rows)) if self.kind == Kind::Memory => (browse::search(&browse::memory_filter(rows, self.filter), &query), None),
            Some(Ok(rows)) => (browse::search(rows, &query), None),
            Some(Err(e)) => (vec![], Some(e.clone())),
            None => (vec![], None),
        };
        let _count = rows.iter().filter(|r| !r.heading).count();

        let pet = self.state.read(cx).chrome.pet_name.clone();
        let mut list = div()
            .id("browse-list")
            .flex_1()
            .overflow_y_scroll()
            .px(ui::gutter(12.0))
            .flex()
            .flex_col()
            .gap_2();
        if let Some(text) = &self.open_notice {
            list = list.child(div().flex_none().px_1().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child(SharedString::from(text.clone())));
        }
        let nothing_yet = self.kind == Kind::Memory && matches!(&self.rows, Some(Ok(r)) if r.is_empty());
        if nothing_yet {
            list = list.child(
                div()
                    .flex_1()
                    .flex()
                    .flex_col()
                    .items_center()
                    .justify_center()
                    .gap_1()
                    .child(gpui::svg().path("icons/memory.svg").size(px(24.0)).text_color(rgb(p.muted)))
                    .child(div().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).child("No pages yet"))
                    .child(
                        div()
                            .max_w(px(360.0))
                            .text_size(crate::ui::tpx(11.0))
                            .text_color(rgb(p.muted))
                            .text_center()
                            .whitespace_normal()
                            .child(SharedString::from(format!("{} writes a page for each person, project and tool it learns about from your chats and meetings. Pages appear after the first learning pass.", ironpet_shell_core::background::sentence_name(&pet)))),
                    )
                    .child(
                        div()
                            .id("memory-settings")
                            .mt_1()
                            .h(px(20.0))
                            .px_2()
                            .flex()
                            .items_center()
                            .gap_1p5()
                            .rounded_md()
                            .bg(gpui::rgba((p.field_hover << 8) | 0xaa))
                            .text_size(crate::ui::tpx(11.0))
                            .cursor_pointer()
                            .child(gpui::svg().path("icons/settings.svg").size(px(11.0)).text_color(rgb(p.text)))
                            .child("Memory settings")
                            .on_click(cx.listener(|_, _, _, cx| cx.emit(OpenMemorySettings))),
                    ),
            );
        } else if rows.is_empty() {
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
                let finished = row.id == "group-finished";
                list = list.child(
                    ui::group_title(row.title.clone())
                        .flex()
                        .items_center()
                        .child(div().flex_1())
                        .when(finished, |h| {
                            h.child(
                                div()
                                    .id("clear-finished")
                                    .text_size(crate::ui::tpx(11.0))
                                    .text_color(rgb(p.muted))
                                    .cursor_pointer()
                                    .hover(|s| s.text_color(rgb(p.text)))
                                    .child("Clear finished")
                                    .on_click(cx.listener(|this, _, _, cx| this.clear_finished(cx))),
                            )
                        }),
                );
                continue;
            }
            if self.kind == Kind::Memory {
                let (id, name) = (row.id.clone(), row.title.clone());
                list = list.child(memory_card(ix, &row).on_click(cx.listener(move |this, _, _, cx| this.open_page(id.clone(), name.clone(), cx))));
                continue;
            }
            if row.id.starts_with("line-") {
                list = list.child(div().flex_none().px_1().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child(SharedString::from(row.title.clone())));
                continue;
            }
            if let Some(card) = row.agent.clone() {
                let id = row.id.clone();
                list = list.child(agent_card(ix, &row, card).on_click(cx.listener(move |this, _, _, cx| this.focus_agent(id.clone(), cx))));
                continue;
            }
            if let Some(card) = row.alert.clone() {
                list = list.child(self.alert_card(ix, &row, card, &pet, cx));
                continue;
            }
            let id = row.id.clone();
            let title = row.title.clone();
            let action = row.action;
            let symbol = row.symbol.clone();
            let mut line = div()
                .id(("row", ix))
                .flex_none()
                .flex()
                .items_center()
                .gap_3()
                .px_3()
                .py_2()
                .rounded(px(8.0))
                .bg(crate::ui::card_fill())
                .when_some(symbol, |l, symbol| l.child(symbol_icon(&symbol)))
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .flex()
                        .flex_col()
                        .child(div().text_size(crate::ui::tpx(13.0)).line_height(crate::ui::tpx(17.0)).font_weight(gpui::FontWeight::SEMIBOLD).whitespace_normal().child(SharedString::from(row.title)))
                        .when(!row.subtitle.is_empty(), |col| {
                            col.child(
                                div()
                                    .text_size(crate::ui::tpx(11.0))
                                    .line_height(crate::ui::tpx(14.0))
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
                .bg(crate::ui::card_fill())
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
            .track_focus(&self.focus)
            .relative()
            .size_full()
            .flex()
            .flex_col()
            .gap_2()
            .text_color(rgb(p.text))
            .child(
                ui::view_header(self.kind.title())
                    .child(div().flex_1())
                    .when(self.kind == Kind::Memory, |h| h.child(self.filter_chips(cx)))
                    .when(self.kind == Kind::Agents, |h| h.child(count_dots(self.rows.as_ref().and_then(|r| r.as_ref().ok()))))
                    .when(self.kind == Kind::Alerts, |h| {
                        h.child(
                            div()
                                .id("clear-all")
                                .text_size(crate::ui::tpx(11.0))
                                .text_color(rgb(p.muted))
                                .cursor_pointer()
                                .hover(|s| s.text_color(rgb(p.text)))
                                .child("Clear all")
                                .on_click(cx.listener(|this, _, _, cx| this.dismiss_all(cx))),
                        )
                    })
                    .when(self.kind.searchable(), |h| h.child(ui::search_box(self.search.clone()))),
            )
            .child(list)
            .children(detail)
            .child(
                div()
                    .px(ui::gutter(12.0))
                    .h(px(24.0))
                    .text_xs()
                    .text_color(rgb(p.bad))
                    .child(SharedString::from(error.unwrap_or_else(|| notice.to_string()))),
            )
            .children(sheet)
    }
}

/// The title of an alert card on one line, as on the Mac. A title may hold line breaks, which would add empty lines to the card.
fn one_line_title(title: &str) -> String {
    let mut lines = title.lines().map(str::trim).filter(|l| !l.is_empty());
    let first = lines.next().unwrap_or_default();
    if lines.next().is_some() {
        format!("{first} \u{2026}")
    } else {
        first.to_string()
    }
}

/// What a failed Open shows, naming the server's computer.
fn focus_outcome(view: &BrowseView, error: &ironpet_shell_core::client::ClientError, cx: &Context<BrowseView>) -> FocusOutcome {
    let (same, name) = match &view.state.read(cx).setup {
        Some(setup) => (setup.same_computer(), setup.host_name.clone()),
        None => (true, String::new()),
    };
    watch_sessions::focus_outcome(error, &watch_sessions::place(&name, same))
}

#[cfg(test)]
mod title_tests {
    use super::one_line_title;

    #[test]
    fn an_alert_title_is_one_line() {
        assert_eq!(one_line_title("Build failed"), "Build failed");
        assert_eq!(one_line_title("  Build failed \n"), "Build failed");
        assert_eq!(one_line_title("Build failed\n\nmain, 3 jobs"), "Build failed \u{2026}");
        assert_eq!(one_line_title(""), "");
    }
}
