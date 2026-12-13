//! The automations window: each automation with its schedule and state, and a Pause or Resume button.

use gpui::{
    div, prelude::*, px, rgb, Context, Entity, FocusHandle, Focusable, SharedString, Window,
};

use crate::state::AppState;
use crate::ui;

pub struct AutomationsView {
    state: Entity<AppState>,
    focus: FocusHandle,
}

impl AutomationsView {
    pub fn new(state: Entity<AppState>, window: &mut Window, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        state.read(cx).refresh_lists();
        let focus = cx.focus_handle();
        focus.focus(window, cx);
        Self { state, focus }
    }
}

impl Focusable for AutomationsView {
    fn focus_handle(&self, _cx: &gpui::App) -> FocusHandle {
        self.focus.clone()
    }
}

impl Render for AutomationsView {
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let state = self.state.read(cx);
        let model = &state.automations;
        let status: SharedString = state
            .connection_notice()
            .or_else(|| model.error().map(str::to_string))
            .unwrap_or_default()
            .into();
        let rows = model.rows();
        let empty: SharedString = if model.loaded() {
            "No automations".into()
        } else {
            "Loading automations".into()
        };
        let none = rows.is_empty();

        div()
            .id("automations")
            .track_focus(&self.focus)
            .size_full()
            .flex()
            .flex_col()
            .bg(rgb(ui::palette().content_bg))
            .text_color(rgb(ui::palette().text))
            .child(
                div()
                    .id("automation-list")
                    .flex_1()
                    .overflow_y_scroll()
                    .p_3()
                    .flex()
                    .flex_col()
                    .gap_2()
                    .when(none, |list| {
                        list.child(div().text_sm().text_color(rgb(ui::palette().muted)).child(empty))
                    })
                    .children(rows.into_iter().enumerate().map(|(ix, row)| {
                        let state_colour = match row.state.as_str() {
                            "Active" => ui::palette().good,
                            "Paused" => ui::palette().muted,
                            _ => ui::palette().warn,
                        };
                        let id = row.id.clone();
                        let mut line = div()
                            .flex()
                            .items_center()
                            .gap_2()
                            .px_3()
                            .py_2()
                            .rounded(px(8.0))
                            .bg(rgb(ui::palette().card_bg))
                            .child(
                                div()
                                    .flex_1()
                                    .flex()
                                    .flex_col()
                                    .child(div().text_sm().child(SharedString::from(row.name)))
                                    .child(
                                        div()
                                            .text_xs()
                                            .text_color(rgb(ui::palette().muted))
                                            .child(SharedString::from(row.schedule)),
                                    )
                                    .child(
                                        div()
                                            .text_xs()
                                            .text_color(rgb(state_colour))
                                            .child(SharedString::from(row.state)),
                                    )
                                    .when(!row.runs.is_empty(), |col| {
                                        col.child(
                                            div()
                                                .text_xs()
                                                .text_color(rgb(ui::palette().muted))
                                                .child(SharedString::from(row.runs.clone())),
                                        )
                                    }),
                            );
                        if let Some(action) = row.action {
                            line = line.child(
                                div()
                                    .id(("toggle", ix))
                                    .px_2()
                                    .py_1()
                                    .rounded_md()
                                    .bg(rgb(ui::palette().field_bg))
                                    .text_xs()
                                    .cursor_pointer()
                                    .child(action.label)
                                    .on_click(cx.listener(move |this, _, _, cx| {
                                        this.state
                                            .read(cx)
                                            .set_automation_enabled(&id, action.set_enabled)
                                    })),
                            );
                        }
                        line
                    })),
            )
            .child(
                div()
                    .px_3()
                    .h(px(24.0))
                    .text_xs()
                    .text_color(rgb(ui::palette().bad))
                    .child(status),
            )
    }
}
