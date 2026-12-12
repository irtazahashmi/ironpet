//! The chat window: the transcript, a status line and a one-line composer.

use gpui::{
    div, prelude::*, px, rgb, ClipboardItem, Context, Entity, FocusHandle, Focusable, KeyDownEvent,
    ScrollHandle, SharedString, Window,
};

use crate::state::AppState;

pub struct ChatView {
    state: Entity<AppState>,
    focus: FocusHandle,
    scroll: ScrollHandle,
    draft: String,
    last_len: usize,
}

impl ChatView {
    pub fn new(state: Entity<AppState>, window: &mut Window, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        let focus = cx.focus_handle();
        focus.focus(window, cx);
        Self {
            state,
            focus,
            scroll: ScrollHandle::new(),
            draft: String::new(),
            last_len: 0,
        }
    }

    fn key_down(&mut self, event: &KeyDownEvent, _window: &mut Window, cx: &mut Context<Self>) {
        let key = &event.keystroke;
        let modifiers = key.modifiers;
        let paste = (modifiers.control || modifiers.platform) && key.key == "v";
        if paste {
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
                let text = std::mem::take(&mut self.draft);
                let sent = self.state.update(cx, |state, cx| state.send(&text, cx));
                if !sent {
                    // A refused send keeps what the person typed.
                    self.draft = text;
                }
                cx.notify();
            }
            "backspace" => {
                self.draft.pop();
                cx.notify();
            }
            "escape" => {
                self.state.read(cx).stop();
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

impl Focusable for ChatView {
    fn focus_handle(&self, _cx: &gpui::App) -> FocusHandle {
        self.focus.clone()
    }
}

impl Render for ChatView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let state = self.state.read(cx);
        let chat = &state.chat;

        let mut rows: Vec<(String, SharedString, u32)> = Vec::new();
        for item in chat.items() {
            let Some(text) = item.text.as_deref().filter(|t| !t.is_empty()) else {
                continue;
            };
            let (who, colour) = match item.kind.as_str() {
                "user" => ("You", 0x7aa2f7),
                "assistant" => ("ironpet", 0xe0e0e0),
                "error" => ("Error", 0xf7768e),
                "tool" => ("Tool", 0x9aa5b1),
                _ => continue,
            };
            rows.push((who.to_string(), text.to_string().into(), colour));
        }
        for pending in chat.pending() {
            rows.push(("You".to_string(), pending.text.clone().into(), 0x7aa2f7));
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
        } else if let Some(notice) = chat.notice() {
            notice.to_string().into()
        } else if chat.running() {
            chat.activity().unwrap_or("Working...").to_string().into()
        } else {
            "".into()
        };

        let draft: SharedString = if self.draft.is_empty() {
            "Message ironpet".into()
        } else {
            self.draft.clone().into()
        };
        let draft_colour = if self.draft.is_empty() {
            0x6b7280
        } else {
            0xffffff
        };

        // The caret shows while the composer has the keyboard, so the person can tell where typing goes.
        let caret = self.focus.is_focused(window);

        div()
            .id("chat")
            .track_focus(&self.focus)
            .on_key_down(cx.listener(Self::key_down))
            .size_full()
            .flex()
            .flex_col()
            .bg(rgb(0x1b1d23))
            .text_color(rgb(0xe0e0e0))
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
                    .children(rows.into_iter().map(|(who, text, colour)| {
                        div()
                            .flex()
                            .flex_col()
                            .child(div().text_xs().text_color(rgb(colour)).child(who))
                            .child(div().text_sm().whitespace_normal().child(text))
                    })),
            )
            .child(
                div()
                    .px_3()
                    .h(px(20.0))
                    .text_xs()
                    .text_color(rgb(0x9aa5b1))
                    .child(status),
            )
            .child(
                div()
                    .id("composer")
                    .m_3()
                    .mt_0()
                    .px_3()
                    .py_2()
                    .rounded_md()
                    .bg(rgb(0x2a2d36))
                    .text_sm()
                    .cursor_text()
                    .flex()
                    .flex_row()
                    .items_center()
                    // A click on the field gives it the keyboard, as in any text field.
                    .on_click(cx.listener(|this, _, window, cx| {
                        this.focus.focus(window, cx);
                        cx.notify();
                    }))
                    .child(div().text_color(rgb(draft_colour)).child(draft))
                    .child(
                        div()
                            .id("caret")
                            .w(px(1.5))
                            .h(px(16.0))
                            .ml(px(1.0))
                            .bg(rgb(if caret { 0xe0e0e0 } else { 0x2a2d36 })),
                    ),
            )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use gpui::{point, Modifiers, TestAppContext, VisualTestContext};
    use std::sync::mpsc::channel;

    #[gpui::test]
    fn clicking_the_composer_gives_it_the_keyboard(cx: &mut TestAppContext) {
        let (commands, _unused) = channel();
        let state = cx.new(|_| AppState::new(commands));
        let window = cx.add_window(|window, cx| ChatView::new(state.clone(), window, cx));
        let mut vcx = VisualTestContext::from_window(window.into(), cx);
        // Something else holds the keyboard, as after a click on the transcript or another window.
        window
            .update(&mut vcx, |_, window, cx| window.blur(cx))
            .unwrap();
        let focused = |vcx: &mut VisualTestContext| {
            window
                .update(vcx, |v, window, _| v.focus.is_focused(window))
                .unwrap()
        };
        assert!(!focused(&mut vcx), "the test starts without focus");
        let height = vcx.update(|window, _| window.viewport_size().height);
        vcx.simulate_click(point(px(60.0), height - px(30.0)), Modifiers::none());
        assert!(focused(&mut vcx), "a click on the composer focuses it");
    }
}
