//! The chat window: a header with the pet and its name, the transcript, tool calls folded into one row, approval cards, a status
//! line and the composer with a send button. The Mac chat is the reference.

use std::collections::HashSet;

use gpui::{
    div, img, prelude::*, px, rgb, Context, Entity, EventEmitter, FocusHandle, Focusable, Font,
    FontWeight, Hsla, KeyDownEvent, ScrollHandle, SharedString, StyledText, TextRun, Window,
};
use ironpet_shell_core::atlas::AtlasRow;
use ironpet_shell_core::models::Approval;
use ironpet_shell_core::transcript::{self, Block, Row, Span, Style, ToolStatus};

use crate::state::AppState;
use crate::text_input::{InputEvent, TextInput};
use crate::ui;

/// The header's settings button was pressed. The main window shows Settings.
pub struct OpenSettings;

#[cfg(target_os = "macos")]
const MONO: &str = "Menlo";
#[cfg(windows)]
const MONO: &str = "Consolas";
#[cfg(not(any(target_os = "macos", windows)))]
const MONO: &str = "monospace";

/// Text in runs: plain, bold, italic and code, laid out and wrapped as one piece.
fn styled(spans: &[Span], base: &Font, colour: Hsla, force_bold: bool) -> StyledText {
    let p = ui::palette();
    let mut text = String::new();
    let mut runs = Vec::new();
    for span in spans {
        if span.text.is_empty() {
            continue;
        }
        let mut font = base.clone();
        let mut background = None;
        match span.style {
            Style::Plain => {}
            Style::Bold => font.weight = FontWeight::BOLD,
            Style::Italic => font.style = gpui::FontStyle::Italic,
            Style::Code => {
                font.family = MONO.into();
                background = Some(Hsla::from(rgb(p.field_bg)));
            }
        }
        if force_bold {
            font.weight = FontWeight::BOLD;
        }
        text.push_str(&span.text);
        runs.push(TextRun {
            len: span.text.len(),
            font,
            color: colour,
            background_color: background,
            underline: None,
            strikethrough: None,
        });
    }
    StyledText::new(text).with_runs(runs)
}

fn time_label(time: Option<String>) -> Option<gpui::Div> {
    time.map(|t| {
        div()
            .text_xs()
            .text_color(rgb(ui::palette().muted))
            .child(SharedString::from(t))
    })
}

fn blocks_view(blocks: &[Block], window: &Window) -> gpui::Div {
    let p = ui::palette();
    let base = window.text_style().font();
    let colour = Hsla::from(rgb(p.text));
    let mut col = div().flex().flex_col().gap_1p5().min_w_0();
    for block in blocks {
        col = match block {
            Block::Paragraph(spans) => col.child(
                div().text_sm().whitespace_normal().child(styled(spans, &base, colour, false)),
            ),
            Block::Heading(spans) => col.child(
                div().text_base().whitespace_normal().child(styled(spans, &base, colour, true)),
            ),
            Block::Bullet(spans) => {
                let mut with_dot = vec![Span { text: "\u{2022} ".into(), style: Style::Plain }];
                with_dot.extend(spans.iter().cloned());
                col.child(div().text_sm().pl_2().whitespace_normal().child(styled(&with_dot, &base, colour, false)))
            }
            Block::Code(code) => {
                let spans = [Span { text: code.clone(), style: Style::Plain }];
                let mut mono = base.clone();
                mono.family = MONO.into();
                col.child(
                    div()
                        .px_2()
                        .py_1p5()
                        .rounded_md()
                        .bg(rgb(p.field_bg))
                        .text_xs()
                        .whitespace_normal()
                        .child(styled(&spans, &mono, colour, false)),
                )
            }
        };
    }
    col
}

pub struct ChatView {
    state: Entity<AppState>,
    input: Entity<TextInput>,
    scroll: ScrollHandle,
    last_len: usize,
    /// The tool rows that are open, by the id of their first call.
    open_tools: HashSet<String>,
    /// Seconds east of UTC for the clock under each message. The previews fix it so a capture is the same on every run.
    offset_secs: Option<i32>,
}

impl EventEmitter<OpenSettings> for ChatView {}

impl ChatView {
    pub fn new(state: Entity<AppState>, window: &mut Window, cx: &mut Context<Self>) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        let input = cx.new(|cx| TextInput::new("Message ironpet", cx));
        window.focus(&input.read(cx).focus_handle(cx), cx);
        cx.subscribe(&input, |this, _, event: &InputEvent, cx| match event {
            InputEvent::Submit => this.submit(cx),
        })
        .detach();
        cx.observe(&input, |_, _, cx| cx.notify()).detach();
        Self {
            state,
            input,
            scroll: ScrollHandle::new(),
            last_len: 0,
            open_tools: HashSet::new(),
            offset_secs: None,
        }
    }

    /// A view with a fixed time zone and some tool rows open, for previews.
    #[cfg(feature = "previews")]
    pub fn for_preview(
        state: Entity<AppState>,
        window: &mut Window,
        open_tools: &[&str],
        cx: &mut Context<Self>,
    ) -> Self {
        let mut view = Self::new(state, window, cx);
        view.offset_secs = Some(0);
        view.open_tools = open_tools.iter().map(|s| s.to_string()).collect();
        view
    }

    fn offset(&self) -> i32 {
        self.offset_secs.unwrap_or_else(|| {
            use chrono::Offset;
            chrono::Local::now().offset().fix().local_minus_utc()
        })
    }

    fn submit(&mut self, cx: &mut Context<Self>) {
        let text = self.input.update(cx, |input, cx| input.take_text(cx));
        let sent = self.state.update(cx, |state, cx| state.send(&text, cx));
        if !sent {
            // A refused send keeps what the person typed.
            self.input.update(cx, |input, cx| input.restore(&text, cx));
        }
        cx.notify();
    }

    /// Escape stops the running turn. Everything else a field needs goes through `TextInput`.
    fn key_down(&mut self, event: &KeyDownEvent, _window: &mut Window, cx: &mut Context<Self>) {
        if event.keystroke.key == "escape" {
            self.state.read(cx).stop();
        }
    }

    fn avatar(&self, cx: &Context<Self>, size: f32) -> gpui::Div {
        let frame = self.state.read(cx).sheet.as_ref().and_then(|sheet| {
            sheet
                .frames(&AtlasRow::idle())
                .and_then(|f| f.first().cloned())
        });
        let slot = div().flex_none().size(px(size));
        match frame {
            Some(frame) => slot.child(img(frame).size(px(size))),
            None => slot.rounded_full().bg(rgb(ui::palette().field_bg)),
        }
    }

    fn tool_row(&self, ix: usize, id: &str, summary: &str, status: ToolStatus, lines: &[String], cx: &mut Context<Self>) -> gpui::Div {
        let p = ui::palette();
        let open = self.open_tools.contains(id);
        let (glyph, colour) = match status {
            ToolStatus::Done => ("\u{2713}", p.good),
            ToolStatus::Failed => ("!", p.warn),
            ToolStatus::Running => ("\u{2026}", p.muted),
        };
        let toggle_id = id.to_string();
        let mut col = div().flex().flex_col().gap_1().child(
            div()
                .id(("tools", ix))
                .flex()
                .items_center()
                .gap_2()
                .cursor_pointer()
                .text_xs()
                .text_color(rgb(p.muted))
                .child(
                    div()
                        .size(px(14.0))
                        .flex()
                        .items_center()
                        .justify_center()
                        .rounded_full()
                        .border_1()
                        .border_color(rgb(colour))
                        .text_color(rgb(colour))
                        .child(glyph),
                )
                .child(SharedString::from(summary.to_string()))
                .child(if open { "\u{2304}" } else { "\u{203a}" })
                .on_click(cx.listener(move |this, _, _, cx| {
                    if !this.open_tools.remove(&toggle_id) {
                        this.open_tools.insert(toggle_id.clone());
                    }
                    cx.notify();
                })),
        );
        if open {
            for line in lines {
                col = col.child(
                    div()
                        .pl(px(22.0))
                        .text_xs()
                        .text_color(rgb(p.muted))
                        .whitespace_normal()
                        .child(SharedString::from(line.clone())),
                );
            }
        }
        col
    }

    fn approval_card(&self, ix: usize, approval: &Approval, cx: &mut Context<Self>) -> gpui::Div {
        let p = ui::palette();
        let allow_id = approval.id.clone();
        let deny_id = approval.id.clone();
        div()
            .flex_none()
            .flex()
            .flex_col()
            .gap_2()
            .p_3()
            .rounded(px(10.0))
            .border_1()
            .border_color(rgb(p.warn))
            .child(
                div()
                    .text_sm()
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(rgb(p.warn))
                    .child(SharedString::from(if approval.title.is_empty() {
                        "Allow this?".to_string()
                    } else {
                        approval.title.clone()
                    })),
            )
            .when(!approval.detail.is_empty(), |card| {
                card.child(
                    div()
                        .px_2()
                        .py_1p5()
                        .rounded_md()
                        .bg(rgb(p.field_bg))
                        .text_xs()
                        .font_family(MONO)
                        .whitespace_normal()
                        .child(SharedString::from(approval.detail.clone())),
                )
            })
            .child(
                div()
                    .flex()
                    .gap_2()
                    .child(
                        ui::button(("allow", ix), "Allow", p.good).on_click(cx.listener(
                            move |this, _, _, cx| this.state.read(cx).decide(&allow_id, true),
                        )),
                    )
                    .child(
                        ui::button(("deny", ix), "Deny", p.bad).on_click(cx.listener(
                            move |this, _, _, cx| this.state.read(cx).decide(&deny_id, false),
                        )),
                    ),
            )
    }
}

impl Focusable for ChatView {
    fn focus_handle(&self, cx: &gpui::App) -> FocusHandle {
        self.input.read(cx).focus_handle(cx)
    }
}

impl Render for ChatView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let p = ui::palette();
        let (rows, approvals, title, status, runtime_card) = {
            let state = self.state.read(cx);
            let chat = &state.chat;
            let mut rows = transcript::rows(chat.items(), self.offset());
            for (n, pending) in chat.pending().iter().enumerate() {
                rows.push(Row::User {
                    id: format!("pending-{n}"),
                    text: pending.text.clone(),
                    time: None,
                });
            }
            let title = state
                .pet
                .as_ref()
                .map(|pet| pet.name.clone())
                .or_else(|| chat.agent_name().map(str::to_string))
                .unwrap_or_else(|| "ironpet".into());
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
            (
                rows,
                chat.approvals().to_vec(),
                title,
                status,
                chat.runtime().map(|offer| (offer.clone(), state.runtime_error.clone())),
            )
        };
        // Keep the newest message in view when messages are added.
        if rows.len() != self.last_len {
            self.last_len = rows.len();
            self.scroll.scroll_to_bottom();
        }
        let has_text = !self.input.read(cx).text().trim().is_empty();

        let mut transcript = div()
            .id("transcript")
            .flex_1()
            .overflow_y_scroll()
            .track_scroll(&self.scroll)
            .p_3()
            .flex()
            .flex_col()
            .gap_3();
        for (ix, row) in rows.iter().enumerate() {
            transcript = transcript.child(match row {
                Row::User { text, time, .. } => div()
                    .flex_none()
                    .w_full()
                    .flex()
                    .flex_col()
                    .items_end()
                    .gap_0p5()
                    .child(
                        div()
                            .max_w(px(560.0))
                            .px_3()
                            .py_1p5()
                            .rounded(px(16.0))
                            .bg(rgb(p.accent))
                            .text_sm()
                            .text_color(rgb(p.on_accent))
                            .whitespace_normal()
                            .child(SharedString::from(text.clone())),
                    )
                    .children(time_label(time.clone())),
                Row::Assistant { blocks, time, .. } => div()
                    .flex_none()
                    .w_full()
                    .flex()
                    .gap_2()
                    .child(self.avatar(cx, 24.0))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .flex()
                            .flex_col()
                            .gap_0p5()
                            .child(blocks_view(blocks, window))
                            .children(time_label(time.clone())),
                    ),
                Row::Tools { id, summary, status, lines } => self.tool_row(ix, id, summary, *status, lines, cx),
                Row::Error { text, .. } => div()
                    .flex_none()
                    .w_full()
                    .text_sm()
                    .text_color(rgb(p.bad))
                    .whitespace_normal()
                    .child(SharedString::from(text.clone())),
            });
        }

        div()
            .id("chat")
            .on_key_down(cx.listener(Self::key_down))
            .size_full()
            .flex()
            .flex_col()
            .bg(rgb(p.content_bg))
            .text_color(rgb(p.text))
            .child(
                div()
                    .flex_none()
                    .flex()
                    .items_center()
                    .gap_2()
                    .px_3()
                    .h(px(44.0))
                    .border_b_1()
                    .border_color(rgb(p.field_bg))
                    .child(self.avatar(cx, 24.0))
                    .child(
                        div()
                            .text_sm()
                            .font_weight(FontWeight::SEMIBOLD)
                            .child(SharedString::from(title)),
                    )
                    .child(div().flex_1())
                    .child(
                        div()
                            .id("chat-settings")
                            .p_1p5()
                            .rounded_md()
                            .cursor_pointer()
                            .hover(|s| s.bg(rgb(p.hover_bg)))
                            .on_click(cx.listener(|_, _, _, cx| cx.emit(OpenSettings)))
                            .child(
                                gpui::svg()
                                    .path("icons/settings.svg")
                                    .size(px(16.0))
                                    .text_color(rgb(p.muted)),
                            ),
                    ),
            )
            .child(transcript)
            .children(approvals.iter().enumerate().map(|(ix, a)| {
                div().px_3().pb_2().child(self.approval_card(ix, a, cx))
            }))
            .children(runtime_card.map(|(offer, error)| {
                div().px_3().pb_2().child(crate::ui::runtime_card(
                    &offer,
                    error.as_deref(),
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
                    .text_color(rgb(p.muted))
                    .child(status),
            )
            .child(
                div()
                    .id("composer")
                    .m_3()
                    .mt_0()
                    .pl_3()
                    .pr_1p5()
                    .py_1p5()
                    .rounded(px(20.0))
                    .bg(rgb(p.field_bg))
                    .text_sm()
                    .text_color(rgb(p.text))
                    .flex()
                    .items_center()
                    .gap_2()
                    // A click anywhere on the bar, also outside the text, gives the field the keyboard.
                    .on_click(cx.listener(|this, _, window, cx| {
                        window.focus(&this.input.read(cx).focus_handle(cx), cx);
                    }))
                    .child(div().flex_1().min_w_0().child(self.input.clone()))
                    .child(
                        div()
                            .id("send")
                            .flex_none()
                            .size(px(28.0))
                            .flex()
                            .items_center()
                            .justify_center()
                            .rounded_full()
                            .bg(rgb(if has_text { p.accent } else { p.field_hover }))
                            .text_color(rgb(if has_text { p.on_accent } else { p.muted }))
                            .cursor_pointer()
                            .child("\u{2191}")
                            .on_click(cx.listener(|this, _, _, cx| this.submit(cx))),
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
