//! The tasks window: the host's inbox, a field to add a task, and Done and Delete on each row.

use gpui::{
    div, prelude::*, px, rgb, ClipboardItem, Context, Entity, FocusHandle, Focusable, KeyDownEvent,
    SharedString, Window,
};
use ironpet_shell_core::tasks::TasksModel;

use crate::state::AppState;

pub struct TasksView {
    state: Entity<AppState>,
    focus: FocusHandle,
    draft: String,
}

impl TasksView {
    pub fn new(state: Entity<AppState>, window: &mut Window, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        state.read(cx).refresh_lists();
        let focus = cx.focus_handle();
        focus.focus(window, cx);
        Self {
            state,
            focus,
            draft: String::new(),
        }
    }

    fn key_down(&mut self, event: &KeyDownEvent, _window: &mut Window, cx: &mut Context<Self>) {
        let key = &event.keystroke;
        let modifiers = key.modifiers;
        if (modifiers.control || modifiers.platform) && key.key == "v" {
            if let Some(text) = cx
                .read_from_clipboard()
                .and_then(|item: ClipboardItem| item.text())
            {
                self.draft.push_str(&text.replace(['\r', '\n'], " "));
                cx.notify();
            }
            return;
        }
        match key.key.as_str() {
            "enter" => {
                if self.state.read(cx).add_task(&self.draft) {
                    self.draft.clear();
                }
                cx.notify();
            }
            "backspace" => {
                self.draft.pop();
                cx.notify();
            }
            _ => {
                if modifiers.control || modifiers.platform || modifiers.alt {
                    return;
                }
                if let Some(text) = &key.key_char {
                    if !text.chars().any(char::is_control) {
                        self.draft.push_str(text);
                        cx.notify();
                    }
                }
            }
        }
    }
}

impl Focusable for TasksView {
    fn focus_handle(&self, _cx: &gpui::App) -> FocusHandle {
        self.focus.clone()
    }
}

fn button(label: &'static str, colour: u32) -> gpui::Div {
    div()
        .px_2()
        .py_1()
        .rounded_md()
        .bg(rgb(0x2a2d36))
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

        let draft: SharedString = if self.draft.is_empty() {
            "Add a task and press Enter".into()
        } else {
            self.draft.clone().into()
        };
        let draft_colour = if self.draft.is_empty() {
            0x6b7280
        } else {
            0xffffff
        };

        div()
            .id("tasks")
            .track_focus(&self.focus)
            .on_key_down(cx.listener(Self::key_down))
            .size_full()
            .flex()
            .flex_col()
            .bg(rgb(0x1b1d23))
            .text_color(rgb(0xe0e0e0))
            .child(
                div()
                    .m_3()
                    .px_3()
                    .py_2()
                    .rounded_md()
                    .bg(rgb(0x2a2d36))
                    .text_sm()
                    .text_color(rgb(draft_colour))
                    .child(draft),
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
                        list.child(div().text_sm().text_color(rgb(0x9aa5b1)).child(empty))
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
                                                        .text_color(rgb(0x9aa5b1))
                                                        .child(detail),
                                                )
                                            }),
                                    )
                                    .child(button("Done", 0x9ece6a).id(("done", ix)).on_click(
                                        cx.listener(move |this, _, _, cx| {
                                            this.state.read(cx).complete_task(&done_id)
                                        }),
                                    ))
                                    .child(button("Delete", 0xf7768e).id(("delete", ix)).on_click(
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
                    .text_color(rgb(0xf7768e))
                    .child(status),
            )
    }
}
