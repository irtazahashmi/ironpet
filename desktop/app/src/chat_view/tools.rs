//! The tool steps of the chat: the folded line, and the card of one-line steps under it. The Mac's `ToolSteps`,
//! `ChatToolRunIcon`, `ChatStepList` and `ChatToolStepRow` are the reference.

use std::cell::RefCell;
use std::collections::HashSet;
use std::rc::Rc;

use gpui::{div, prelude::*, px, rgb, AnyElement, AnimationExt as _, Context, Font, Hsla, SharedString, StyledText, TextRun};
use ironpet_shell_core::transcript::{
    has_line_breaks, ran_on_label, single_line, step_parts, tool_header, tool_state, ToolState, ToolStep,
};

use ironpet_shell_core::text_selection::{PieceKey, PieceKind};

use super::markdown::selection_colour;
use super::{ChatView, MONO};
use crate::selectable_text::SelectableText;
use crate::ui;

const SIZE: f32 = 11.5;

/// The steps whose text did not fit on its one line, found when the line was drawn. Shared with the paint callback.
pub(super) type Cut = Rc<RefCell<HashSet<String>>>;

fn muted() -> Hsla {
    Hsla::from(rgb(ui::palette().muted))
}

fn tint(alpha: f32) -> Hsla {
    Hsla::from(rgb(ui::palette().text)).opacity(alpha)
}

/// The text of a step: the verb as it is and the command in monospace, with no backticks. `flat` puts line breaks as spaces.
fn step_text(text: &str, flat: bool, base: &Font) -> StyledText {
    step_text_plain(text, flat, base).0
}

/// As `step_text`, with the text it shows, which is what a copy writes.
fn step_text_plain(text: &str, flat: bool, base: &Font) -> (StyledText, SharedString) {
    let text = if flat { single_line(text) } else { text.to_string() };
    let (verb, command) = step_parts(&text);
    let run = |len: usize, mono: bool| {
        let mut font = base.clone();
        if mono {
            font.family = MONO.into();
        }
        TextRun { len, font, color: muted(), background_color: None, underline: None, strikethrough: None }
    };
    match command {
        Some(command) => {
            let lead = if verb.is_empty() { String::new() } else { format!("{verb} ") };
            let (lead_len, command_len) = (lead.len(), command.len());
            let mut runs = Vec::new();
            if lead_len > 0 {
                runs.push(run(lead_len, false));
            }
            runs.push(run(command_len, true));
            let plain = SharedString::from(format!("{lead}{command}"));
            (StyledText::new(plain.clone()).with_runs(runs), plain)
        }
        None => {
            let plain = SharedString::from(text.clone());
            (StyledText::new(plain.clone()).with_runs(vec![run(text.len(), false)]), plain)
        }
    }
}

/// The turning ring of agent-spinner.svg, `size` px wide. `key` keeps its animation apart from the others on screen.
pub(crate) fn spinner(key: &str, size: f32) -> AnyElement {
    gpui::svg()
        .path("icons/agent-spinner.svg")
        .size(px(size))
        .flex_none()
        .text_color(muted())
        .with_animation(
            SharedString::from(format!("spin-{key}")),
            gpui::Animation::new(std::time::Duration::from_millis(900)).repeat(),
            |icon, t| icon.with_transformation(gpui::Transformation::rotate(gpui::percentage(t))),
        )
        .into_any_element()
}

fn glyph(path: &'static str, colour: u32) -> AnyElement {
    gpui::svg().path(path).size(px(12.0)).flex_none().text_color(rgb(colour)).into_any_element()
}

/// The mark of one step.
fn step_icon(step: &ToolStep) -> AnyElement {
    let p = ui::palette();
    match step.ok {
        None => spinner(&step.id, 12.0),
        Some(true) => glyph("icons/check.svg", p.good),
        Some(false) => glyph("icons/x.svg", p.bad),
    }
}

/// The mark of the folded line: a spinner while a step runs, an orange warning when one failed, a grey check otherwise.
fn row_icon(state: ToolState, key: &str) -> AnyElement {
    let p = ui::palette();
    match state {
        ToolState::Running => spinner(key, 12.0),
        ToolState::Failed => div()
            .flex_none()
            .size(px(12.0))
            .flex()
            .items_center()
            .justify_center()
            .rounded_full()
            .bg(rgb(p.warn))
            .text_size(crate::ui::tpx(8.0))
            .text_color(rgb(0xffffff))
            .child("!")
            .into_any_element(),
        ToolState::Done => glyph("icons/check-circle.svg", p.muted),
    }
}

fn chevron(open: bool) -> gpui::Svg {
    gpui::svg()
        .path(if open { "icons/chevron-down.svg" } else { "icons/chevron-right.svg" })
        .size(px(10.0))
        .flex_none()
        .text_color(muted().opacity(0.6))
}

impl ChatView {
    /// The steps of one folded row.
    pub(super) fn tool_row(&self, ix: usize, id: &str, steps: &[ToolStep], window: &gpui::Window, cx: &mut Context<Self>) -> gpui::Div {
        let open = self.open_tools.contains(id);
        let base = window.text_style().font();
        let state = tool_state(steps);
        let header = tool_header(steps, open);
        // While folded and a step runs, the line is that step, with its command in monospace.
        let running = !open && state == ToolState::Running;
        let label: AnyElement = if running {
            div().flex_1().min_w_0().overflow_hidden().whitespace_nowrap().text_ellipsis().font_family(MONO).child(step_text(&header, true, &base)).into_any_element()
        } else {
            div().flex_1().min_w_0().overflow_hidden().whitespace_nowrap().text_ellipsis().child(SharedString::from(header)).into_any_element()
        };
        let toggle_id = id.to_string();
        let mut col = div().flex().flex_col().gap(px(4.0)).pl(px(32.0)).child(
            div()
                .id(("tools", ix))
                .flex()
                .items_center()
                .gap_2()
                .cursor_pointer()
                .text_size(crate::ui::tpx(SIZE))
                .text_color(muted())
                .child(row_icon(state, id))
                .child(label)
                .child(chevron(open))
                .on_click(cx.listener(move |this, _, _, cx| {
                    if !this.open_tools.remove(&toggle_id) {
                        this.open_tools.insert(toggle_id.clone());
                    }
                    cx.notify();
                })),
        );
        if open {
            let mut card = div()
                .flex()
                .flex_col()
                .overflow_hidden()
                .mt(px(2.0))
                .rounded(px(8.0))
                .bg(tint(0.035))
                .border_1()
                .border_color(tint(0.08));
            for (n, step) in steps.iter().enumerate() {
                if n > 0 {
                    card = card.child(div().flex_none().h(px(1.0)).w_full().bg(tint(0.07)));
                }
                card = card.child(self.step_row(step, &base, cx));
            }
            col = col.child(card);
        }
        col
    }

    /// One step: a line that ends in an ellipsis when it does not fit. A step that is cut, or has line breaks, has a chevron and
    /// a click opens its full text.
    fn step_row(&self, step: &ToolStep, base: &Font, cx: &mut Context<Self>) -> gpui::Stateful<gpui::Div> {
        let ran_on = self.ran_on(step);
        let multi = has_line_breaks(&step.text);
        let cut = self.cut.borrow().contains(&step.id);
        let expanded = self.open_steps.contains(&step.id);
        let can_expand = multi || cut;
        let key = step.id.clone();
        let mut row = div().id(SharedString::from(format!("step-{}", step.id))).px(px(10.0)).py(px(6.0)).text_size(crate::ui::tpx(SIZE)).text_color(muted());
        if expanded {
            let toggle = key.clone();
            return row
                .flex()
                .flex_col()
                .gap(px(4.0))
                .child(
                    div()
                        .flex()
                        .items_start()
                        .gap_2()
                        .child(div().pt(px(1.0)).child(step_icon(step)))
                        .child(div().flex_1().min_w_0().whitespace_normal().child({
                            // The full text of an opened step is selectable. The chevron beside it still folds the step.
                            let (text, plain) = step_text_plain(&step.text, false, base);
                            SelectableText::new(
                                SharedString::from(format!("step-text-{key}")),
                                text,
                                plain,
                                Rc::new(Vec::new()),
                                PieceKey::new(step.id.as_str(), &[0]),
                                PieceKind::Text,
                                self.select.clone(),
                                selection_colour(),
                            )
                        }))
                        .child(
                            div()
                                .id(SharedString::from(format!("step-fold-{key}")))
                                .debug_selector(|| "step-chevron".to_string())
                                .cursor_pointer()
                                .pt(px(3.0))
                                .child(chevron(true))
                                .on_click(cx.listener(move |this, _, _, cx| {
                                    this.open_steps.remove(&toggle);
                                    cx.notify();
                                })),
                        ),
                )
                .children(ran_on.map(|label| div().pl(px(20.0)).text_color(muted().opacity(0.6)).child(SharedString::from(label))));
        }
        let flat = single_line(&step.text);
        let text = step_text(&step.text, true, base);
        let layout = text.layout().clone();
        let cuts = self.cut.clone();
        // The line shows the verb and the command without the backticks, so that is the length a cut line falls short of.
        let shown = match step_parts(&flat) {
            (verb, Some(command)) if verb.is_empty() => command.len(),
            (verb, Some(command)) => verb.len() + 1 + command.len(),
            (verb, None) => verb.len(),
        };
        let (view, cut_key) = (cx.entity_id(), key.clone());
        // After the line is laid out, the text it shows is shorter than the text when it was cut for the ellipsis.
        let probe = gpui::canvas(
            |_, _, _| (),
            move |_, _, _, cx| {
                let is_cut = layout.len() != shown;
                let changed = if is_cut { cuts.borrow_mut().insert(cut_key.clone()) } else { cuts.borrow_mut().remove(&cut_key) };
                if changed {
                    cx.notify(view);
                }
            },
        )
        .absolute()
        .size_full();
        let line = div()
            .relative()
            .flex_1()
            .min_w_0()
            .overflow_hidden()
            .whitespace_nowrap()
            .text_ellipsis()
            // GPUI picks the cut point from the element's own font, not from the runs. A command is monospace, so the
            // element is too; otherwise the proportional widths keep too many characters and the ellipsis falls outside.
            .when(step_parts(&flat).1.is_some(), |d| d.font_family(MONO))
            .child(text)
            .child(probe);
        row = row
            .flex()
            .items_center()
            .gap_2()
            .child(step_icon(step))
            .child(line)
            .children(ran_on.map(|label| div().flex_none().text_color(muted().opacity(0.6)).child(SharedString::from(label))));
        if can_expand {
            let open = key;
            row.child(div().flex_none().w(px(10.0)).child(chevron(false))).cursor_pointer().on_click(cx.listener(move |this, _, _, cx| {
                this.open_steps.insert(open.clone());
                cx.notify();
            }))
        } else {
            // The slot keeps its width, so the line is laid out at one width whether or not the chevron shows.
            row.child(div().flex_none().w(px(10.0)))
        }
    }

    fn ran_on(&self, step: &ToolStep) -> Option<String> {
        let (owner, names) = self.owner.as_ref()?;
        ran_on_label(step.ran_node.as_deref(), step.ran_name.as_deref(), Some(owner), names)
    }
}
