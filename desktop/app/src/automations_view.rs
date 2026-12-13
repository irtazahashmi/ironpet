//! The automations window: a search field, each automation with a switch, its schedule, the next run as a relative time and the
//! computer it runs on, a menu of actions and a detail view with the log. The Mac Automations window is the reference.

mod editor;

use std::collections::HashSet;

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
    /// The automations whose detail view is open.
    expanded: HashSet<String>,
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
    pub fn new(state: Entity<AppState>, window: &mut Window, cx: &mut Context<Self>) -> Self {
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
        window.focus(&search.read(cx).focus_handle(cx), cx);
        Self {
            state,
            search,
            expanded: HashSet::new(),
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
        view.expanded = open.iter().map(|s| s.to_string()).collect();
        view
    }

    fn toggle_detail(&mut self, id: &str, cx: &mut Context<Self>) {
        if !self.expanded.remove(id) {
            self.expanded.insert(id.to_string());
            self.state.read(cx).load_automation_log(id);
        }
        self.menu = None;
        cx.notify();
    }
}

impl Focusable for AutomationsView {
    fn focus_handle(&self, cx: &gpui::App) -> FocusHandle {
        self.search.read(cx).focus_handle(cx)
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

impl Render for AutomationsView {
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        if !matches!(self.panel, editor::Panel::None) {
            let panel = self.render_panel(cx);
            return div()
                .id("automations")
                .size_full()
                .flex()
                .flex_col()
                .gap_2()
                .pt_3()
                .bg(rgb(p.content_bg))
                .text_color(rgb(p.text))
                .child(panel);
        }
        let now = self.now.unwrap_or_else(inbox::now);
        let query = self.search.read(cx).text().to_string();
        let (rows, nexts, logs, status, loaded, is_problem) = {
            let state = self.state.read(cx);
            let model = &state.automations;
            let rows = model.rows_matching(&query);
            let nexts: Vec<Option<String>> = rows
                .iter()
                .map(|r| model.next_run(&r.id).map(str::to_string))
                .collect();
            let logs: Vec<_> = rows.iter().map(|r| model.log(&r.id).cloned()).collect();
            let problem = state
                .connection_notice()
                .or_else(|| model.error().map(str::to_string));
            let status: SharedString = problem
                .clone()
                .or_else(|| self.notice.clone())
                .unwrap_or_default()
                .into();
            (rows, nexts, logs, status, model.loaded(), problem.is_some())
        };
        let empty = if loaded { "No automations" } else { "Loading automations" };
        let none = rows.is_empty();

        let mut list = div()
            .flex()
            .flex_col()
            .rounded(px(10.0))
            .bg(rgb(p.card_bg))
            .overflow_hidden();
        for (ix, ((row, next), log)) in rows.into_iter().zip(nexts).zip(logs).enumerate() {
            let meta = meta_line(&row, next.as_deref(), now, &self.device);
            let id = row.id.clone();
            let open = self.expanded.contains(&id);
            let menu_open = self.menu.as_deref() == Some(id.as_str());
            let enabled_switch = switch(row.enabled, row.action.is_some());
            let toggle_id = id.clone();
            let action = row.action;
            let switch_el = div()
                .id(("switch", ix))
                .cursor_pointer()
                .child(enabled_switch)
                .when_some(action, |el, action| {
                    el.on_click(cx.listener(move |this, _, _, cx| {
                        this.state
                            .read(cx)
                            .set_automation_enabled(&toggle_id, action.set_enabled)
                    }))
                });
            let name_id = id.clone();
            let menu_id = id.clone();
            let mut block = div()
                .flex_none()
                .flex()
                .flex_col()
                .when(ix > 0, |b| b.border_t_1().border_color(rgb(p.field_bg)))
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap_3()
                        .px_3()
                        .py_2()
                        .child(switch_el)
                        .child(
                            div()
                                .id(("automation", ix))
                                .flex_1()
                                .min_w_0()
                                .cursor_pointer()
                                .on_click(cx.listener(move |this, _, _, cx| {
                                    this.toggle_detail(&name_id, cx)
                                }))
                                .child(div().text_sm().child(SharedString::from(row.name.clone())))
                                .child(
                                    div()
                                        .text_xs()
                                        .text_color(rgb(p.muted))
                                        .child(SharedString::from(meta)),
                                ),
                        )
                        .child(
                            div()
                                .id(("more", ix))
                                .px_2()
                                .py_1()
                                .rounded_md()
                                .cursor_pointer()
                                .text_sm()
                                .text_color(rgb(p.muted))
                                .hover(|s| s.bg(rgb(p.field_bg)))
                                .child("...")
                                .on_click(cx.listener(move |this, _, _, cx| {
                                    this.menu = if this.menu.as_deref() == Some(menu_id.as_str()) {
                                        None
                                    } else {
                                        Some(menu_id.clone())
                                    };
                                    cx.notify();
                                })),
                        ),
                );
            if menu_open {
                let run_id = id.clone();
                let detail_id = id.clone();
                let mut actions = div().flex().flex_wrap().gap_2().px_3().pb_2().pl(px(60.0));
                if row.action.is_some() {
                    actions = actions.child(
                        ui::button(("run", ix), "Run now", p.text).on_click(cx.listener(
                            move |this, _, _, cx| {
                                this.state.read(cx).run_automation_now(&run_id);
                                this.menu = None;
                                cx.notify();
                            },
                        )),
                    );
                }
                let edit_id = id.clone();
                let edit_name = row.name.clone();
                let delete_id = id.clone();
                let confirming = self.confirm_delete.as_deref() == Some(id.as_str());
                actions = actions
                    .child(ui::button(("edit", ix), "Edit", p.text).on_click(cx.listener(
                        move |this, _, _, cx| this.open_edit(edit_id.clone(), edit_name.clone(), cx),
                    )))
                    .child(
                        ui::button(
                            ("delete", ix),
                            if confirming { "Press again to delete" } else { "Delete" },
                            p.bad,
                        )
                        .on_click(cx.listener(move |this, _, _, cx| this.delete(delete_id.clone(), cx))),
                    );
                actions = actions.child(
                    ui::button(
                        ("details", ix),
                        if open { "Hide details" } else { "Show details" },
                        p.text,
                    )
                    .on_click(cx.listener(move |this, _, _, cx| this.toggle_detail(&detail_id, cx))),
                );
                block = block.child(actions);
            }
            if open {
                let mut detail = div()
                    .flex()
                    .flex_col()
                    .gap_1()
                    .px_3()
                    .pb_2()
                    .pl(px(60.0))
                    .child(
                        div()
                            .text_xs()
                            .text_color(rgb(p.muted))
                            .child(SharedString::from(format!(
                                "Runs on {}",
                                if self.device.is_empty() { "the host" } else { &self.device }
                            ))),
                    );
                detail = match log {
                    None => detail.child(ui::muted("Loading the log")),
                    Some(Err(e)) => detail.child(
                        div().text_xs().text_color(rgb(p.bad)).child(SharedString::from(e)),
                    ),
                    Some(Ok(entries)) if entries.is_empty() => detail.child(ui::muted("No runs yet")),
                    Some(Ok(entries)) => {
                        for entry in entries.iter().take(5) {
                            let when = inbox::ago(&entry.date, now).unwrap_or_default();
                            detail = detail.child(
                                div()
                                    .flex()
                                    .items_center()
                                    .gap_2()
                                    .text_xs()
                                    .child(
                                        div()
                                            .size(px(8.0))
                                            .flex_none()
                                            .rounded_full()
                                            .bg(rgb(outcome_colour(&entry.outcome))),
                                    )
                                    .child(div().flex_1().child(SharedString::from(entry.summary.clone())))
                                    .child(
                                        div().text_color(rgb(p.muted)).child(SharedString::from(when)),
                                    ),
                            );
                        }
                        detail
                    }
                };
                block = block.child(detail);
            }
            list = list.child(block);
        }

        div()
            .id("automations")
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
                            .text_lg()
                            .font_weight(gpui::FontWeight::SEMIBOLD)
                            .child("Automations"),
                    )
                    .child(div().flex_1())
                    .child(
                        div()
                            .w(px(180.0))
                            .px_3()
                            .py_1p5()
                            .rounded_md()
                            .bg(rgb(p.field_bg))
                            .text_sm()
                            .child(self.search.clone()),
                    ),
            )
            .child(
                div()
                    .id("automation-list")
                    .flex_1()
                    .overflow_y_scroll()
                    .px_3()
                    .flex()
                    .flex_col()
                    .gap_2()
                    .child(
                        div()
                            .text_xs()
                            .font_weight(gpui::FontWeight::SEMIBOLD)
                            .text_color(rgb(p.muted))
                            .child("AUTOMATIONS"),
                    )
                    .when(none, |col| col.child(ui::muted(empty)))
                    .when(!none, |col| col.child(list))
                    .child(
                        div()
                            .flex()
                            .flex_wrap()
                            .gap_2()
                            .child(
                                ui::button("new-automation", "New automation", p.text)
                                    .on_click(cx.listener(|this, _, _, cx| this.open_new(cx))),
                            )
                            .when(!none, |row| {
                                row.child(ui::button("show-logs", "Show logs", p.text).on_click(cx.listener(
                                    move |this, _, _, cx| {
                                        let ids: Vec<String> =
                                            this.state.read(cx).automations.rows().into_iter().map(|r| r.id).collect();
                                        for id in ids {
                                            if this.expanded.insert(id.clone()) {
                                                this.state.read(cx).load_automation_log(&id);
                                            }
                                        }
                                        cx.notify();
                                    },
                                )))
                            })
                            .child(
                                ui::button("open-file", "Open automations.json", p.text)
                                    .on_click(cx.listener(|this, _, _, cx| this.open_file(cx))),
                            ),
                    ),
            )
            .child(
                div()
                    .px_3()
                    .h(px(24.0))
                    .text_xs()
                    .text_color(rgb(if is_problem { p.bad } else { p.muted }))
                    .child(status),
            )
    }
}
