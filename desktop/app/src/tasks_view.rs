//! The tasks window: the host's inbox, a field to add a task, and Done and Delete on each row.

use gpui::{
    div, prelude::*, px, rgb, Context, Entity, FocusHandle, Focusable, SharedString, Window,
};
use ironpet_shell_core::tasks::TasksModel;

use crate::state::AppState;
use crate::text_input::{InputEvent, TextInput};
use crate::ui;

pub struct TasksView {
    state: Entity<AppState>,
    input: Entity<TextInput>,
}

impl TasksView {
    pub fn new(state: Entity<AppState>, window: &mut Window, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        state.read(cx).refresh_lists();
        let input = cx.new(|cx| TextInput::new("Add a task and press Enter", cx));
        window.focus(&input.read(cx).focus_handle(cx), cx);
        cx.subscribe(&input, |this, input, event: &InputEvent, cx| match event {
            InputEvent::Submit => {
                let draft = input.read(cx).text().to_string();
                if this.state.read(cx).add_task(&draft) {
                    input.update(cx, |input, cx| {
                        input.take_text(cx);
                    });
                }
                cx.notify();
            }
        })
        .detach();
        Self { state, input }
    }
}

impl Focusable for TasksView {
    fn focus_handle(&self, cx: &gpui::App) -> FocusHandle {
        self.input.read(cx).focus_handle(cx)
    }
}

fn button(label: &'static str, colour: u32) -> gpui::Div {
    div()
        .px_2()
        .py_1()
        .rounded_md()
        .bg(rgb(ui::palette().field_bg))
        .text_xs()
        .text_color(rgb(colour))
        .cursor_pointer()
        .child(label)
}

impl Render for TasksView {
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let state = self.state.read(cx);
        let model = &state.tasks;
        let status: SharedString = state
            .connection_notice()
            .or_else(|| model.error().map(str::to_string))
            .unwrap_or_default()
            .into();
        let empty: SharedString = if !model.loaded() {
            "Loading tasks".into()
        } else {
            "No tasks".into()
        };
        let rows: Vec<_> = model
            .tasks()
            .iter()
            .map(|t| {
                (
                    t.id.clone(),
                    SharedString::from(t.title.clone()),
                    SharedString::from(TasksModel::detail(t)),
                )
            })
            .collect();
        let none = rows.is_empty();

        let open = rows.len();
        div()
            .id("tasks")
            .size_full()
            .flex()
            .flex_col()
            .bg(rgb(ui::palette().content_bg))
            .text_color(rgb(ui::palette().text))
            .child(
                div()
                    .flex()
                    .items_baseline()
                    .gap_2()
                    .px_3()
                    .pt_3()
                    .child(
                        div()
                            .text_lg()
                            .font_weight(gpui::FontWeight::SEMIBOLD)
                            .child("Tasks"),
                    )
                    .child(
                        div()
                            .text_sm()
                            .text_color(rgb(ui::palette().muted))
                            .child(format!("{open} open")),
                    ),
            )
            .child(
                div()
                    .m_3()
                    .px_3()
                    .py_2()
                    .rounded_md()
                    .bg(rgb(ui::palette().field_bg))
                    .text_sm()
                    .text_color(rgb(ui::palette().text))
                    .child(self.input.clone()),
            )
            .child(
                div()
                    .id("task-list")
                    .flex_1()
                    .overflow_y_scroll()
                    .px_3()
                    .flex()
                    .flex_col()
                    .gap_2()
                    .when(none, |list| {
                        list.child(div().text_sm().text_color(rgb(ui::palette().muted)).child(empty))
                    })
                    .children(
                        rows.into_iter()
                            .enumerate()
                            .map(|(ix, (id, title, detail))| {
                                let done_id = id.clone();
                                let delete_id = id;
                                div()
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
                                            .child(div().text_sm().whitespace_normal().child(title))
                                            .when(!detail.is_empty(), |col| {
                                                col.child(
                                                    div()
                                                        .text_xs()
                                                        .text_color(rgb(ui::palette().muted))
                                                        .child(detail),
                                                )
                                            }),
                                    )
                                    .child(button("Done", ui::palette().good).id(("done", ix)).on_click(
                                        cx.listener(move |this, _, _, cx| {
                                            this.state.read(cx).complete_task(&done_id)
                                        }),
                                    ))
                                    .child(button("Delete", ui::palette().bad).id(("delete", ix)).on_click(
                                        cx.listener(move |this, _, _, cx| {
                                            this.state.read(cx).delete_task(&delete_id)
                                        }),
                                    ))
                            }),
                    ),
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
