//! The automations window: a search field, each automation with a switch, its schedule, the next run as a relative time and the
//! computer it runs on, a menu of actions and a detail view with the log. The Mac Automations window is the reference.

mod editor;

use gpui::{
    div, prelude::*, px, rgb, Context, Entity, FocusHandle, Focusable, SharedString, Window,
};
use ironpet_shell_core::automations::meta_line;
use ironpet_shell_core::client::Client;
use ironpet_shell_core::inbox;

use crate::state::AppState;
use crate::text_input::TextInput;
use crate::ui;

pub struct AutomationsView {
    state: Entity<AppState>,
    search: Entity<TextInput>,
    focus: FocusHandle,
    /// The automation whose detail page is open.
    detail: Option<String>,
    /// The log page is open. `log_pick` is the entry shown on its right.
    logs: bool,
    log_pick: Option<i64>,
    /// The log page lists only the automation with this id.
    log_only: Option<String>,
    problems_only: bool,
    /// The automation whose actions menu is open.
    menu: Option<String>,
    /// The computer the automations run on. The host's name, as the pairing knows it.
    device: String,
    /// Seconds since 1970. The previews fix it so a capture is the same on every run.
    now: Option<i64>,
    /// The form, editor or JSON view that replaces the list while it is open.
    panel: editor::Panel,
    /// The automation whose Delete waits for a second press.
    confirm_delete: Option<String>,
    /// What the last action did, when it is not an error of the host's list.
    notice: Option<String>,
}

impl AutomationsView {
    pub fn new(state: Entity<AppState>, _window: &mut Window, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        state.read(cx).refresh_lists();
        let device = state
            .read(cx)
            .setup
            .as_ref()
            .map(|s| s.host_name.clone())
            .unwrap_or_default();
        let search = cx.new(|cx| TextInput::new("Search", cx));
        cx.observe(&search, |_, _, cx| cx.notify()).detach();
        Self {
            state,
            search,
            focus: cx.focus_handle(),
            detail: None,
            logs: false,
            log_pick: None,
            log_only: None,
            problems_only: false,
            menu: None,
            device,
            now: None,
            panel: editor::Panel::None,
            confirm_delete: None,
            notice: None,
        }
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

    /// A view with a fixed clock and device name, with the details of some automations open, for previews.
    #[cfg(feature = "previews")]
    pub fn for_preview(
        state: Entity<AppState>,
        window: &mut Window,
        now: i64,
        device: &str,
        open: &[&str],
        cx: &mut Context<Self>,
    ) -> Self {
        let mut view = Self::new(state, window, cx);
        view.now = Some(now);
        view.device = device.to_string();
        view.detail = open.first().map(|s| s.to_string());
        view
    }

    fn open_detail(&mut self, id: &str, cx: &mut Context<Self>) {
        self.detail = Some(id.to_string());
        self.logs = false;
        self.menu = None;
        self.confirm_delete = None;
        cx.notify();
    }

    fn open_logs(&mut self, only: Option<String>, cx: &mut Context<Self>) {
        let ids: Vec<String> = match &only {
            Some(id) => vec![id.clone()],
            None => self.state.read(cx).automations.rows().into_iter().map(|r| r.id).collect(),
        };
        for id in ids {
            self.state.read(cx).load_automation_log(&id);
        }
        self.logs = true;
        self.log_only = only;
        self.log_pick = None;
        self.menu = None;
        cx.notify();
    }

    /// Back one step: the log page, then the detail page.
    fn back(&mut self, cx: &mut Context<Self>) {
        if self.logs {
            self.logs = false;
        } else {
            self.detail = None;
        }
        self.confirm_delete = None;
        cx.notify();
    }
}

impl Focusable for AutomationsView {
    fn focus_handle(&self, _cx: &gpui::App) -> FocusHandle {
        self.focus.clone()
    }
}

/// The on and off switch of a row. It draws the state and does nothing by itself.
fn switch(on: bool, enabled: bool) -> gpui::Div {
    let p = ui::palette();
    let track = if on { p.accent } else { p.field_hover };
    div()
        .flex_none()
        .w(px(36.0))
        .h(px(20.0))
        .rounded_full()
        .bg(rgb(track))
        .opacity(if enabled { 1.0 } else { 0.5 })
        .flex()
        .items_center()
        .px(px(2.0))
        .when(on, |t| t.justify_end())
        .child(div().size(px(16.0)).rounded_full().bg(rgb(0xffffff)))
}

fn outcome_colour(outcome: &str) -> u32 {
    let p = ui::palette();
    match outcome {
        "failed" => p.bad,
        "ok" | "fired" => p.good,
        "waiting" | "skipped" => p.warn,
        _ => p.accent,
    }
}

/// A group of rows on one rounded card.
fn card() -> gpui::Div {
    let p = ui::palette();
    div()
        .flex_none()
        .flex()
        .flex_col()
        .rounded(px(10.0))
        .border_1()
        .border_color(ui::divider())
        .bg(gpui::rgba((p.field_bg << 8) | 0x66))
        .overflow_hidden()
}

/// The small caps title bar above a card.
fn bar(title: &'static str) -> gpui::Div {
    let p = ui::palette();
    div()
        .flex_none()
        .h(px(22.0))
        .px_3()
        .flex()
        .items_center()
        .rounded_md()
        .bg(gpui::rgba((p.field_bg << 8) | 0x55))
        .text_size(crate::ui::tpx(11.0))
        .font_weight(gpui::FontWeight::SEMIBOLD)
        .text_color(rgb(p.muted))
        .child(title)
}

/// A small grey button, as the Mac draws the ones inside a card.
fn small_button(id: impl Into<gpui::ElementId>, label: impl Into<SharedString>, colour: u32) -> gpui::Stateful<gpui::Div> {
    div()
        .id(id)
        .flex_none()
        .h(px(20.0))
        .px_2()
        .flex()
        .items_center()
        .rounded_md()
        .bg(crate::ui::quiet_fill())
        .text_size(crate::ui::tpx(11.0))
        .text_color(rgb(colour))
        .cursor_pointer()
        .hover(|s| s.bg(crate::ui::field_hover_fill()))
        .child(label.into())
}

fn icon(path: &'static str, size: f32, colour: u32) -> gpui::Svg {
    gpui::svg().path(path).size(px(size)).flex_none().text_color(rgb(colour))
}

impl AutomationsView {
    fn offset(&self) -> i32 {
        if self.now.is_some() {
            return 0;
        }
        use chrono::Offset;
        chrono::Local::now().offset().fix().local_minus_utc()
    }

    fn list_page(&mut self, cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        let now = self.now.unwrap_or_else(inbox::now);
        let query = self.search.read(cx).text().to_string();
        let (rows, nexts, loaded) = {
            let state = self.state.read(cx);
            let model = &state.automations;
            let rows = model.rows_matching(&query);
            let nexts: Vec<Option<String>> = rows.iter().map(|r| model.next_run(&r.id).map(str::to_string)).collect();
            (rows, nexts, model.loaded())
        };
        let empty = if loaded { "No automations" } else { "Loading automations" };
        let none = rows.is_empty();
        let device = self.device.clone();
        let mut list = card();
        for (ix, (row, next)) in rows.into_iter().zip(nexts).enumerate() {
            let meta = meta_line(&row, next.as_deref(), now);
            let id = row.id.clone();
            let menu_open = self.menu.as_deref() == Some(id.as_str());
            let toggle_id = id.clone();
            let action = row.action;
            let switch_el = div()
                .id(("switch", ix))
                .cursor_pointer()
                .child(switch(row.enabled, row.action.is_some()))
                .when_some(action, |el, action| {
                    el.on_click(cx.listener(move |this, _, _, cx| {
                        this.state.read(cx).set_automation_enabled(&toggle_id, action.set_enabled)
                    }))
                });
            let name_id = id.clone();
            let menu_id = id.clone();
            let (approve_id, reject_id) = (id.clone(), id.clone());
            let trigger = 
                div()
                    .id(("more", ix))
                    .flex()
                    .items_center()
                    .gap_0p5()
                    .p_1()
                    .rounded_md()
                    .cursor_pointer()
                    .hover(|s| s.bg(crate::ui::hover_fill()))
                    .child(icon("icons/ellipsis-circle.svg", 16.0, p.text))
                    .child(icon("icons/chevron-down.svg", 10.0, p.muted))
                    .on_click(cx.listener(move |this, _, window, cx| {
                        this.menu = if this.menu.as_deref() == Some(menu_id.as_str()) { None } else { Some(menu_id.clone()) };
                        window.focus(&this.focus, cx);
                        cx.notify();
                    }));
            let mut panel = None;
            if menu_open {
                let run_id = id.clone();
                let edit_id = id.clone();
                let edit_name = row.name.clone();
                let delete_id = id.clone();
                let confirming = self.confirm_delete.as_deref() == Some(id.as_str());
                let item = |key: &'static str, label: &'static str, colour: u32| {
                    div()
                        .id((key, ix))
                        .px_2p5()
                        .h(px(24.0))
                        .flex()
                        .items_center()
                        .rounded_md()
                        .text_size(crate::ui::tpx(12.0))
                        .text_color(rgb(colour))
                        .cursor_pointer()
                        .hover(|s| s.bg(crate::ui::hover_fill()))
                        .child(label)
                };
                let mut dropdown = div()
                    .debug_selector(|| "automation-menu".to_string())
                    .w(px(170.0))
                    .p_1()
                    .flex()
                    .flex_col()
                    .rounded_lg()
                    .border_1()
                    .border_color(ui::popover_edge())
                    .bg(ui::popover_bg())
                    .shadow_md();
                if row.action.is_some() {
                    dropdown = dropdown.child(item("run", "Run now", p.text).on_click(cx.listener(move |this, _, _, cx| {
                        this.state.read(cx).run_automation_now(&run_id);
                        this.menu = None;
                        cx.notify();
                    })));
                }
                dropdown = dropdown
                    .child(item("edit", "Edit...", p.text).on_click(cx.listener(move |this, _, _, cx| {
                        this.open_edit(edit_id.clone(), edit_name.clone(), cx)
                    })))
                    .child(
                        item("delete", if confirming { "Press again to delete" } else { "Delete" }, p.bad)
                            .on_click(cx.listener(move |this, _, _, cx| this.delete(delete_id.clone(), cx))),
                    );
                panel = Some(dropdown.into_any_element());
            }
            let view = cx.entity().downgrade();
            let menu_cell = ui::dropdown(("automation-overlay", ix), trigger, ui::Edge::Right, panel, move |_, app| {
                let _ = view.update(app, |this, cx| {
                    this.menu = None;
                    cx.notify();
                });
            })
            .flex_none();
            list = list.child(
                div()
                    .flex_none()
                    .flex()
                    .items_center()
                    .gap_3()
                    .px_3()
                    .py_2()
                    .when(ix > 0, |b| b.border_t_1().border_color(ui::divider()))
                    .child(switch_el)
                    .child(
                        div()
                            .id(("automation", ix))
                            .flex_1()
                            .min_w_0()
                            .cursor_pointer()
                            .on_click(cx.listener(move |this, _, _, cx| this.open_detail(&name_id, cx)))
                            .child(div().min_w_0().overflow_hidden().whitespace_nowrap().text_ellipsis().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(SharedString::from(row.name.clone())))
                            .child(
                                div()
                                    .flex()
                                    .items_center()
                                    .gap_1()
                                    .text_size(crate::ui::tpx(11.0))
                                    .text_color(rgb(p.muted))
                                    .child(SharedString::from(meta))
                                    .when(!device.is_empty(), |d| {
                                        d.child("\u{b7}")
                                            .child(icon("icons/laptop.svg", 12.0, p.muted))
                                            .child(SharedString::from(device.clone()))
                                    }),
                            ),
                    )
                    .when(row.decide, |r| {
                        r.child(
                            div()
                                .flex_none()
                                .flex()
                                .gap_1p5()
                                .child(small_button(("approve", ix), "Approve", p.text).on_click(cx.listener(move |this, _, _, cx| {
                                    this.state.read(cx).approve_automation(&approve_id)
                                })))
                                .child(small_button(("reject", ix), "Reject", p.bad).on_click(cx.listener(move |this, _, _, cx| {
                                    this.state.read(cx).reject_automation(&reject_id)
                                }))),
                        )
                    })
                    .child(menu_cell),
            );
        }
        if !none || loaded {
            list = list.child(
                div()
                    .flex_none()
                    .flex()
                    .gap_2()
                    .px_3()
                    .py_2()
                    .border_t_1()
                    .border_color(ui::divider())
                    .child(small_button("new-automation", "New automation...", p.text).on_click(cx.listener(|this, _, _, cx| this.open_new(cx))))
                    .when(!none, |row| {
                        row.child(small_button("show-logs", "Show logs", p.text).on_click(cx.listener(|this, _, _, cx| this.open_logs(None, cx))))
                    })
                    .child(small_button("open-file", "Open automations.json", p.text).on_click(cx.listener(|this, _, _, cx| this.open_file(cx)))),
            );
        }
        div()
            .relative()
            .flex_1()
            .min_h_0()
            .flex()
            .flex_col()
            .child(
                div()
                    .id("automation-list")
                    .flex_1()
                    .overflow_y_scroll()
                    .pt(ui::under_header(12.0)).pb_3().px(ui::gutter(12.0))
                    .flex()
                    .flex_col()
                    .gap_2()
                    .child(bar("AUTOMATIONS"))
                    .when(none && !loaded, |col| col.child(ui::muted(empty)))
                    .child(list),
            )
            .child(ui::pinned(ui::view_header("Automations").child(div().flex_1()).child(ui::search_box(self.search.clone()))))
            .into_any_element()
    }

    fn detail_page(&mut self, id: &str, cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        let now = self.now.unwrap_or_else(inbox::now);
        let (row, next, action, created_by) = {
            let state = self.state.read(cx);
            let model = &state.automations;
            let row = model.rows().into_iter().find(|r| r.id == id);
            let source = model.automation(id);
            (
                row,
                model.next_run(id).map(str::to_string),
                source.map(|a| a.action.clone()).unwrap_or_default(),
                source.map(|a| a.created_by.clone()).unwrap_or_default(),
            )
        };
        let Some(row) = row else {
            self.detail = None;
            return div().into_any_element();
        };
        let meta = meta_line(&row, next.as_deref(), now);
        let device = if self.device.is_empty() { "the host".to_string() } else { self.device.clone() };
        let on = row.enabled;
        let (run_id, edit_id, edit_name, delete_id, copy_id, toggle_id) =
            (id.to_string(), id.to_string(), row.name.clone(), id.to_string(), id.to_string(), id.to_string());
        let confirming = self.confirm_delete.as_deref() == Some(id);
        let tag_colour = if on { p.good } else { p.muted };
        let summary_row = |ix: usize, glyph: &'static str, label: &'static str, value: gpui::AnyElement| {
            div()
                .flex_none()
                .h(px(38.0))
                .px_3()
                .flex()
                .items_center()
                .gap_2p5()
                .when(ix > 0, |r| r.border_t_1().border_color(ui::divider()))
                .child(icon(glyph, 14.0, p.muted))
                .child(div().flex_1().text_size(crate::ui::tpx(13.0)).text_color(rgb(p.muted)).child(label))
                .child(value)
        };
        let text_value = |t: String| div().text_size(crate::ui::tpx(13.0)).child(SharedString::from(t)).into_any_element();
        let enabled_value = div()
            .id("detail-switch")
            .cursor_pointer()
            .child(switch(on, row.action.is_some()))
            .when_some(row.action, |el, action| {
                el.on_click(cx.listener(move |this, _, _, cx| {
                    this.state.read(cx).set_automation_enabled(&toggle_id, action.set_enabled)
                }))
            })
            .into_any_element();
        div()
            .relative()
            .flex_1()
            .min_h_0()
            .flex()
            .flex_col()
            .child(
                div()
                    .id("automation-detail")
                    .flex_1()
                    .overflow_y_scroll().pt(ui::under_header(0.0)).px(ui::gutter(0.0))
                    .flex()
                    .flex_col()
                    .gap_2()
                    .child(
                        div()
                            .id("back")
                            .flex_none()
                            .flex()
                            .items_center()
                            .gap_1p5()
                            .px_3()
                            .h(px(28.0))
                            .text_size(crate::ui::tpx(12.0))
                            .text_color(rgb(p.muted))
                            .cursor_pointer()
                            .child(icon("icons/chevron-left.svg", 12.0, p.muted))
                            .child("Automations")
                            .on_click(cx.listener(|this, _, _, cx| this.back(cx))),
                    )
                    .child(
                        div().px_3().child(
                            card().p_3().gap_2().child(
                                div().flex().child(
                                    div()
                                        .px_2p5()
                                        .h(px(18.0))
                                        .flex()
                                        .items_center()
                                        .rounded_full()
                                        .bg(gpui::rgba((tag_colour << 8) | 0x30))
                                        .text_size(crate::ui::tpx(11.0))
                                        .font_weight(gpui::FontWeight::SEMIBOLD)
                                        .text_color(rgb(tag_colour))
                                        .child(if on { "On" } else { "Off" }),
                                ),
                            )
                            .child(div().text_size(crate::ui::tpx(22.0)).font_weight(gpui::FontWeight::BOLD).child(SharedString::from(row.name.clone())))
                            .child(
                                div()
                                    .id("copy-id")
                                    .flex()
                                    .items_center()
                                    .gap_1p5()
                                    .text_size(crate::ui::tpx(11.0))
                                    .font_family(crate::chat_view::MONO)
                                    .text_color(rgb(p.muted))
                                    .cursor_pointer()
                                    .child(SharedString::from(row.id.clone()))
                                    .child(icon("icons/copy.svg", 11.0, p.muted))
                                    .on_click(cx.listener(move |_, _, _, cx| {
                                        cx.write_to_clipboard(gpui::ClipboardItem::new_string(copy_id.clone()))
                                    })),
                            )
                            .child(
                                div()
                                    .flex()
                                    .flex_wrap()
                                    .gap_1p5()
                                    .child(small_button("d-logs", "Show logs...", p.text).on_click(cx.listener(move |this, _, _, cx| this.open_logs(None, cx))))
                                    .when(row.action.is_some(), |r| {
                                        r.child(small_button("d-run", "Run now", p.text).on_click(cx.listener(move |this, _, _, cx| {
                                            this.state.read(cx).run_automation_now(&run_id);
                                            cx.notify();
                                        })))
                                    })
                                    .child(small_button("d-edit", "Edit...", p.text).on_click(cx.listener(move |this, _, _, cx| {
                                        this.open_edit(edit_id.clone(), edit_name.clone(), cx)
                                    })))
                                    .child(
                                        small_button("d-delete", if confirming { "Press again to delete" } else { "Delete" }, if confirming { p.bad } else { p.text })
                                            .on_click(cx.listener(move |this, _, _, cx| this.delete(delete_id.clone(), cx))),
                                    ),
                            ),
                        ),
                    )
                    .child(
                        div().px_3().flex().flex_col().gap_2().child(bar("SUMMARY")).child(
                            card()
                                .child(summary_row(0, "icons/power.svg", "Enabled", enabled_value))
                                .child(summary_row(1, "icons/clock.svg", "Schedule", text_value(meta)))
                                .child(summary_row(2, "icons/laptop.svg", "Host", text_value(device)))
                                .child(summary_row(3, "icons/play.svg", "Runs", text_value(if action.is_empty() { "nothing".into() } else { action })))
                                .child(summary_row(4, "icons/person.svg", "Created by", text_value(if created_by.is_empty() { "user".into() } else { created_by }))),
                        ),
                    ),
            )
            .child(ui::pinned(ui::view_header("Automations")))
            .into_any_element()
    }

    fn logs_page(&mut self, cx: &mut Context<Self>) -> gpui::AnyElement {
        let p = ui::palette();
        let offset = self.offset();
        let mut entries: Vec<(String, ironpet_shell_core::models::AutomationLog)> = {
            let state = self.state.read(cx);
            let model = &state.automations;
            model
                .rows()
                .into_iter()
                .filter(|r| self.log_only.as_deref().is_none_or(|only| only == r.id))
                .flat_map(|r| match model.log(&r.id) {
                    Some(Ok(list)) => list.iter().map(|e| (r.name.clone(), e.clone())).collect::<Vec<_>>(),
                    _ => Vec::new(),
                })
                .collect()
        };
        if self.problems_only {
            entries.retain(|(_, e)| e.outcome == "failed");
        }
        entries.sort_by(|a, b| a.1.date.cmp(&b.1.date).then(a.1.id.cmp(&b.1.id)));
        let picked = self.log_pick.and_then(|id| entries.iter().position(|(_, e)| e.id == id)).unwrap_or(entries.len().saturating_sub(1));
        let which = match &self.log_only {
            Some(id) => self.state.read(cx).automations.rows().into_iter().find(|r| &r.id == id).map(|r| r.name).unwrap_or_default(),
            None => "All automations".to_string(),
        };
        let mut left = div().id("log-list").flex_1().min_h_0().overflow_y_scroll().p_1().flex().flex_col();
        for (ix, (name, e)) in entries.iter().enumerate() {
            let id = e.id;
            left = left.child(
                div()
                    .id(("log", ix))
                    .flex_none()
                    .px_2()
                    .py_1p5()
                    .rounded_md()
                    .cursor_pointer()
                    .when(ix == picked, |r| r.bg(gpui::rgba(0xffffff26)))
                    .on_click(cx.listener(move |this, _, _, cx| {
                        this.log_pick = Some(id);
                        cx.notify();
                    }))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap_2()
                            .child(div().size(px(8.0)).flex_none().rounded_full().bg(rgb(outcome_colour(&e.outcome))))
                            .child(div().min_w_0().overflow_hidden().whitespace_nowrap().text_ellipsis().flex_1().min_w_0().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(SharedString::from(name.clone())))
                            .child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(SharedString::from(inbox::list_time(&e.date, offset)))),
                    )
                    .child(div().pl(px(16.0)).text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).overflow_hidden().whitespace_nowrap().text_ellipsis().child(SharedString::from(e.summary.clone()))),
            );
        }
        if entries.is_empty() {
            left = left.child(div().p_2().child(ui::muted("No runs yet")));
        }
        let right = match entries.get(picked) {
            None => div().flex_1(),
            Some((name, e)) => {
                let colour = outcome_colour(&e.outcome);
                div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .flex_col()
                    .gap_2()
                    .child(
                        card().p_3().gap_1p5().child(
                            div().flex().child(
                                div()
                                    .px_2p5()
                                    .h(px(18.0))
                                    .flex()
                                    .items_center()
                                    .rounded_full()
                                    .bg(gpui::rgba((colour << 8) | 0x30))
                                    .text_size(crate::ui::tpx(11.0))
                                    .font_weight(gpui::FontWeight::SEMIBOLD)
                                    .text_color(rgb(colour))
                                    .child(SharedString::from(e.outcome.clone())),
                            ),
                        )
                        .child(div().text_size(crate::ui::tpx(14.0)).font_weight(gpui::FontWeight::BOLD).child(SharedString::from(name.clone())))
                        .child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(SharedString::from(format!(
                            "{} \u{b7} {:.2} s",
                            inbox::long_time(&e.date, offset, true),
                            e.duration
                        )))),
                    )
                    .child(bar("SUMMARY"))
                    .child(card().p_3().text_size(crate::ui::tpx(13.0)).whitespace_normal().child(SharedString::from(e.summary.clone())))
                    .when(!e.detail.is_empty(), |c| {
                        c.child(bar("OUTPUT")).child(
                            card().p_3().text_size(crate::ui::tpx(11.0)).font_family(crate::chat_view::MONO).whitespace_normal().child(SharedString::from(e.detail.clone())),
                        )
                    })
            }
        };
        div()
            .relative()
            .flex_1()
            .min_h_0()
            .flex()
            .flex_col()
            .child(
                div()
                    .id("automation-logs")
                    .flex_1()
                    .min_h_0()
                    .pt(ui::under_header(12.0))
                    .pb_3()
                    .px(ui::gutter(12.0))
                    .flex()
                    .flex_col()
                    .gap_2()
                    .child(
                        div()
                            .id("back")
                            .flex_none()
                            .flex()
                            .items_center()
                            .gap_1p5()
                            .h(px(22.0))
                            .text_size(crate::ui::tpx(12.0))
                            .text_color(rgb(p.muted))
                            .cursor_pointer()
                            .child(icon("icons/chevron-left.svg", 12.0, p.muted))
                            .child(if self.log_only.is_some() { "Back" } else { "Automations" })
                            .on_click(cx.listener(|this, _, _, cx| this.back(cx))),
                    )
                    .child(
                        card().p_2().flex_row().items_center().gap_3().child(div().text_size(crate::ui::tpx(13.0)).child("Automation")).child(
                            div()
                                .flex()
                                .items_center()
                                .gap_2()
                                .px_2()
                                .h(px(22.0))
                                .rounded_md()
                                .bg(crate::ui::quiet_fill())
                                .text_size(crate::ui::tpx(12.0))
                                .child(SharedString::from(which))
                                .child(icon("icons/chevron-down.svg", 10.0, p.muted)),
                        )
                        .child(
                            div()
                                .id("problems-only")
                                .flex()
                                .items_center()
                                .gap_1p5()
                                .cursor_pointer()
                                .text_size(crate::ui::tpx(13.0))
                                .child(
                                    div()
                                        .size(px(14.0))
                                        .rounded(px(3.0))
                                        .border_1()
                                        .border_color(rgb(p.muted))
                                        .when(self.problems_only, |b| b.bg(rgb(p.accent)).border_color(rgb(p.accent))),
                                )
                                .child("Problems only")
                                .on_click(cx.listener(|this, _, _, cx| {
                                    this.problems_only = !this.problems_only;
                                    this.log_pick = None;
                                    cx.notify();
                                })),
                        )
                        .child(div().flex_1())
                        .child(small_button("logs-refresh", "Refresh", p.text).on_click(cx.listener(|this, _, _, cx| {
                            let only = this.log_only.clone();
                            this.open_logs(only, cx);
                        })))
                        .child(small_button("logs-clear", "Clear", p.text).on_click(cx.listener(|this, _, _, cx| {
                            let only = this.log_only.clone();
                            this.on_host(
                                cx,
                                move |client| client.clear_automation_logs(only.as_deref()).map_err(|e| e.to_string()),
                                |this, result, cx| {
                                    this.notice = result.err();
                                    let only = this.log_only.clone();
                                    this.open_logs(only, cx);
                                },
                            );
                        }))),
                    )
                    .child(
                        div()
                            .flex_1()
                            .min_h_0()
                            .flex()
                            .gap_2()
                            .child(card().w(px(300.0)).flex_none().h_full().child(left))
                            .child(right),
                    )
                    .child(div().flex_none().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child("Logs older than 14 days are deleted. Change this under Automations in the ironpet window on the host.")),
            )
            .child(ui::pinned(ui::view_header("Automations")))
            .into_any_element()
    }
}

impl Render for AutomationsView {
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let status: SharedString = {
            let state = self.state.read(cx);
            state
                .connection_notice()
                .or_else(|| state.automations.error().map(str::to_string))
                .or_else(|| self.notice.clone())
                .unwrap_or_default()
                .into()
        };
        let page = if self.logs {
            self.logs_page(cx)
        } else if let Some(id) = self.detail.clone() {
            self.detail_page(&id, cx)
        } else {
            self.list_page(cx)
        };
        let sheet = if matches!(self.panel, editor::Panel::None) { None } else { Some(self.render_panel(cx)) };
        div()
            .id("automations")
            .track_focus(&self.focus)
            .on_key_down(cx.listener(|this, event: &gpui::KeyDownEvent, _, cx| {
                // Esc closes an open actions menu and nothing else.
                if event.keystroke.key == "escape" && this.menu.take().is_some() {
                    cx.stop_propagation();
                    cx.notify();
                }
            }))
            .relative()
            .size_full()
            .flex()
            .flex_col()
            .text_color(rgb(p.text))
            .child(page)
            .children((!status.is_empty()).then(|| {
                div().absolute().bottom_0().left_0().w_full().px(ui::gutter(12.0)).py_1().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).child(status)
            }))
            .when_some(sheet, |root, sheet| {
                root.child(
                    ui::dialog_scrim().child(sheet),
                )
            })
    }
}
