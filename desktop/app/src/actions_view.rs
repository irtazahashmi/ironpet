//! Actions: tricks the pet does on request. A grid of buttons, four to a row, as the Mac shows it. A press asks the host to run the
//! trick by name.

use std::sync::Arc;

use gpui::{
    div, prelude::*, px, rgb, svg, Context, Entity, FocusHandle, Focusable, SharedString, Window,
};
use ironpet_shell_core::tricks::{prompt, TRICKS};

use crate::state::AppState;
use crate::ui;

pub struct ActionsView {
    state: Entity<AppState>,
    focus: FocusHandle,
    notice: Option<String>,
}

impl ActionsView {
    pub fn new(state: Entity<AppState>, cx: &mut Context<Self>) -> Self {
        Self { state, focus: cx.focus_handle(), notice: None }
    }

    fn perform(&mut self, name: &'static str, cx: &mut Context<Self>) {
        let Some(setup) = self.state.read(cx).setup.clone() else {
            return;
        };
        let client = Arc::clone(&setup.client);
        let task = cx.background_spawn(async move { client.perform_trick(name).map_err(|e| ironpet_shell_core::tricks::error_text(&e)) });
        cx.spawn(async move |this, cx| {
            let result = task.await;
            let _ = this.update(cx, |this, cx| {
                this.notice = result.err();
                cx.notify();
            });
        })
        .detach();
    }
}

impl Focusable for ActionsView {
    fn focus_handle(&self, _: &gpui::App) -> FocusHandle {
        self.focus.clone()
    }
}

impl Render for ActionsView {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let pet = self.state.read(cx).chrome.pet_name.clone();
        let mut grid = div().flex().flex_col().gap_2();
        let mut row = div().flex().gap_2();
        for (ix, (name, icon)) in TRICKS.iter().enumerate() {
            let name: &'static str = name;
            if ix > 0 && ix % 4 == 0 {
                grid = grid.child(std::mem::replace(&mut row, div().flex().gap_2()));
            }
            row = row.child(
                div()
                    .id(("trick", ix))
                    .flex_1()
                    .h(px(76.0))
                    .flex()
                    .flex_col()
                    .items_center()
                    .justify_center()
                    .gap_1p5()
                    .rounded_lg()
                    .bg(gpui::rgba((p.field_bg << 8) | 0x99))
                    .cursor_pointer()
                    .hover(|s| s.bg(crate::ui::field_hover_fill()))
                    .on_click(cx.listener(move |this, _, _, cx| this.perform(name, cx)))
                    .child(svg().path(*icon).size(px(24.0)).text_color(rgb(p.accent)))
                    .child(
                        div()
                            .text_size(crate::ui::tpx(13.0))
                            .font_weight(gpui::FontWeight::SEMIBOLD)
                            .child(SharedString::from(name)),
                    ),
            );
        }
        // The last row keeps four columns, so a short one leaves the space at its end as the Mac does.
        let left = TRICKS.len() % 4;
        if left != 0 {
            for _ in left..4 {
                row = row.child(div().flex_1());
            }
        }
        grid = grid.child(row);
        div()
            .id("actions")
            .track_focus(&self.focus)
            .size_full()
            .flex()
            .flex_col()
            .relative()
            .text_color(rgb(p.text))
            .child(
                div()
                    .id("actions-body")
                    .flex_1()
                    .overflow_y_scroll()
                    .pt(ui::under_header(16.0)).pb_4().px(ui::gutter(16.0))
                    .flex()
                    .flex_col()
                    .gap_2()
                    .child(div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child(prompt(&pet)))
                    .child(grid)
                    .children(self.notice.clone().map(|n| div().text_sm().text_color(rgb(p.bad)).child(n))),
            )
            .child(ui::pinned(ui::view_header("Actions")))
    }
}
