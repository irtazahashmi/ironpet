//! The chat window: the transcript, a status line and a one-line composer.

use gpui::{
    div, prelude::*, px, rgb, Context, Entity, FocusHandle, Focusable, KeyDownEvent, ScrollHandle,
    SharedString, Window,
};

use crate::state::AppState;
use crate::text_input::{InputEvent, TextInput};
use crate::ui;

/// Who a transcript row is from. It decides the row's look, as on the Mac: a blue bubble on the right for the person, plain text for the
/// agent, a small grey line for a tool, red text for an error.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Role {
    User,
    Assistant,
    Error,
    Tool,
}

fn message_row(role: Role, text: SharedString) -> gpui::Div {
    let row = div().w_full().flex();
    match role {
        Role::User => row.justify_end().child(
            div()
                .max_w(px(560.0))
                .px_3()
                .py_1p5()
                .rounded(px(16.0))
                .bg(rgb(ui::palette().accent))
                .text_sm()
                .text_color(rgb(ui::palette().on_accent))
                .whitespace_normal()
                .child(text),
        ),
        Role::Assistant => row.child(
            div()
                .flex_1()
                .min_w_0()
                .text_sm()
                .text_color(rgb(ui::palette().text))
                .whitespace_normal()
                .child(text),
        ),
        Role::Tool => row.child(
            div()
                .flex_1()
                .min_w_0()
                .text_xs()
                .text_color(rgb(ui::palette().muted))
                .whitespace_normal()
                .child(text),
        ),
        Role::Error => row.child(
            div()
                .flex_1()
                .min_w_0()
                .text_sm()
                .text_color(rgb(ui::palette().bad))
                .whitespace_normal()
                .child(text),
        ),
    }
}

pub struct ChatView {
    state: Entity<AppState>,
    input: Entity<TextInput>,
    scroll: ScrollHandle,
    last_len: usize,
}

impl ChatView {
    pub fn new(state: Entity<AppState>, window: &mut Window, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        let input = cx.new(|cx| TextInput::new("Message ironpet", cx));
        window.focus(&input.read(cx).focus_handle(cx), cx);
        cx.subscribe(&input, |this, input, event: &InputEvent, cx| match event {
            InputEvent::Submit => {
                let text = input.update(cx, |input, cx| input.take_text(cx));
                let sent = this.state.update(cx, |state, cx| state.send(&text, cx));
                if !sent {
                    // A refused send keeps what the person typed.
                    input.update(cx, |input, cx| input.restore(&text, cx));
                }
                cx.notify();
            }
        })
        .detach();
        Self {
            state,
            input,
            scroll: ScrollHandle::new(),
            last_len: 0,
        }
    }

    /// Escape stops the running turn. Everything else a field needs goes through `TextInput`.
    fn key_down(&mut self, event: &KeyDownEvent, _window: &mut Window, cx: &mut Context<Self>) {
        if event.keystroke.key == "escape" {
            self.state.read(cx).stop();
        }
    }
}

impl Focusable for ChatView {
    fn focus_handle(&self, cx: &gpui::App) -> FocusHandle {
        self.input.read(cx).focus_handle(cx)
    }
}

impl Render for ChatView {
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let state = self.state.read(cx);
        let chat = &state.chat;

        let mut rows: Vec<(Role, SharedString)> = Vec::new();
        for item in chat.items() {
            let Some(text) = item.text.as_deref().filter(|t| !t.is_empty()) else {
                continue;
            };
            let role = match item.kind.as_str() {
                "user" => Role::User,
                "assistant" => Role::Assistant,
                "error" => Role::Error,
                "tool" => Role::Tool,
                _ => continue,
            };
            rows.push((role, text.to_string().into()));
        }
        for pending in chat.pending() {
            rows.push((Role::User, pending.text.clone().into()));
        }
        // Keep the newest message in view when messages are added.
        if rows.len() != self.last_len {
            self.last_len = rows.len();
            self.scroll.scroll_to_bottom();
        }

        let status: SharedString = if state.unpaired {
            "Not paired. Start ironpet with a pairing link.".into()
        } else if let Some(notice) = state.connection_notice() {
            notice.into()
        } else if let Some(error) = chat.error() {
            error.to_string().into()
        } else if let Some(notice) = chat.notice().filter(|_| chat.runtime().is_none()) {
            notice.to_string().into()
        } else if chat.running() {
            chat.activity().unwrap_or("Working...").to_string().into()
        } else {
            "".into()
        };

        div()
            .id("chat")
            .on_key_down(cx.listener(Self::key_down))
            .size_full()
            .flex()
            .flex_col()
            .bg(rgb(ui::palette().content_bg))
            .text_color(rgb(ui::palette().text))
            .child(
                div()
                    .id("transcript")
                    .flex_1()
                    .overflow_y_scroll()
                    .track_scroll(&self.scroll)
                    .p_3()
                    .flex()
                    .flex_col()
                    .gap_3()
                    .children(rows.into_iter().map(|(role, text)| message_row(role, text))),
            )
            .children(chat.runtime().map(|offer| {
                div().px_3().pb_2().child(crate::ui::runtime_card(
                    offer,
                    state.runtime_error.as_deref(),
                    cx.listener(|this, _, _, cx| {
                        this.state.update(cx, |state, cx| state.install_runtime(cx));
                    }),
                ))
            }))
            .child(
                div()
                    .px_3()
                    .h(px(20.0))
                    .text_xs()
                    .text_color(rgb(ui::palette().muted))
                    .child(status),
            )
            .child(
                div()
                    .id("composer")
                    .m_3()
                    .mt_0()
                    .px_3()
                    .py_2()
                    .rounded(px(20.0))
                    .bg(rgb(ui::palette().field_bg))
                    .text_sm()
                    .text_color(rgb(ui::palette().text))
                    // A click anywhere on the bar, also outside the text, gives the field the keyboard.
                    .on_click(cx.listener(|this, _, window, cx| {
                        window.focus(&this.input.read(cx).focus_handle(cx), cx);
                    }))
                    .child(self.input.clone()),
            )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use gpui::{point, Modifiers, TestAppContext, VisualTestContext};
    use std::sync::mpsc::channel;

    #[gpui::test]
    fn clicking_the_composer_gives_the_field_the_keyboard_and_typing_fills_it(
        cx: &mut TestAppContext,
    ) {
        cx.update(crate::text_input::bind_keys);
        let (commands, _unused) = channel();
        let state = cx.new(|_| AppState::new(commands));
        let window = cx.add_window(|window, cx| ChatView::new(state.clone(), window, cx));
        let mut vcx = VisualTestContext::from_window(window.into(), cx);
        window
            .update(&mut vcx, |_, window, cx| window.blur(cx))
            .unwrap();
        let focused = |vcx: &mut VisualTestContext| {
            window
                .update(vcx, |v, window, cx| {
                    v.input.read(cx).focus_handle(cx).is_focused(window)
                })
                .unwrap()
        };
        assert!(!focused(&mut vcx), "the test starts without focus");
        let height = vcx.update(|window, _| window.viewport_size().height);
        vcx.simulate_click(point(px(60.0), height - px(30.0)), Modifiers::none());
        assert!(
            focused(&mut vcx),
            "a click on the composer focuses the field"
        );
        vcx.simulate_input("hi");
        let text = window
            .update(&mut vcx, |v, _, cx| v.input.read(cx).text().to_string())
            .unwrap();
        assert_eq!(text, "hi");
    }
}
