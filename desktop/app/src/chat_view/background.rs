//! The background work of the chat: the capsule above the message field and the list it opens. The Mac's `BackgroundWorkView` is the
//! reference. What the list says comes from `shell_core::background_work`.

use std::collections::HashSet;
use std::time::Duration;

use gpui::{div, prelude::*, px, rgb, Bounds, Context, FontWeight, MouseDownEvent, Pixels, Rgba, SharedString, Task, Window};
use ironpet_shell_core::background_work::{self as work, BackgroundItem, Capsule};

use crate::ui;

/// What the view keeps of the list. The items and the seen failures live in the pet's chat.
#[derive(Default)]
pub(super) struct BackgroundUi {
    pub open: bool,
    /// The rows that are open, by item id.
    pub expanded: HashSet<String>,
    /// Where the capsule was drawn last, so a press on it is not also a click outside the list.
    pub capsule_bounds: Option<Bounds<Pixels>>,
    /// Redraws the clocks every second while the list is open and something in it runs. Dropping it stops it.
    ticker: Option<Task<()>>,
    /// A fixed "now" in seconds since 1970, for previews.
    pub fixed_now: Option<i64>,
}

/// What a frame draws of the background work.
pub(super) struct Shown {
    pub capsule: Capsule,
    pub items: Vec<BackgroundItem>,
    pub summary: String,
    pub has_finished: bool,
}

fn alpha(colour: u32, a: f32) -> Rgba {
    let mut c = rgb(colour);
    c.a = a;
    c
}

impl super::ChatView {
    pub(super) fn shown_background(&self, cx: &Context<Self>) -> Shown {
        let state = self.state.read(cx);
        let work = state.chat().background();
        Shown {
            capsule: work.capsule(),
            items: work.ordered().into_iter().cloned().collect(),
            summary: work.header_summary(),
            has_finished: work.has_finished(),
        }
    }

    fn background_now(&self) -> i64 {
        self.background.fixed_now.unwrap_or_else(ironpet_shell_core::inbox::now)
    }

    pub(super) fn toggle_background(&mut self, cx: &mut Context<Self>) {
        if self.background.open {
            self.close_background(cx);
        } else {
            self.background.open = true;
            // The failures in the list count as seen from now on.
            self.state.update(cx, |state, _| state.mark_background_seen());
            self.sync_background_ticker(cx);
            cx.notify();
        }
    }

    pub(super) fn close_background(&mut self, cx: &mut Context<Self>) {
        self.background.open = false;
        self.background.ticker = None;
        cx.notify();
    }

    /// Another pet is on screen: its list starts closed.
    pub(super) fn reset_background(&mut self) {
        self.background.open = false;
        self.background.expanded.clear();
        self.background.ticker = None;
    }

    fn toggle_background_row(&mut self, id: &str, cx: &mut Context<Self>) {
        if !self.background.expanded.remove(id) {
            self.background.expanded.insert(id.to_string());
        }
        cx.notify();
    }

    /// Runs the one-second redraw while the list is open and an unfinished item has a clock, and only then.
    pub(super) fn sync_background_ticker(&mut self, cx: &mut Context<Self>) {
        let live = self.background.open && self.state.read(cx).chat().background().has_live_clock();
        if !live {
            self.background.ticker = None;
            return;
        }
        if self.background.ticker.is_some() {
            return;
        }
        self.background.ticker = Some(cx.spawn(async move |this, cx| loop {
            cx.background_executor().timer(Duration::from_secs(1)).await;
            let keep = this.update(cx, |this, cx| {
                let live = this.background.open && this.state.read(cx).chat().background().has_live_clock();
                if live {
                    cx.notify();
                } else {
                    this.background.ticker = None;
                }
                live
            });
            if !matches!(keep, Ok(true)) {
                break;
            }
        }));
    }

    /// The capsule and, while open, the list above it. None while nothing runs, waits or failed and the list is closed.
    pub(super) fn background_capsule(&self, shown: &Shown, cx: &Context<Self>) -> Option<gpui::Div> {
        let open = self.background.open;
        if !shown.capsule.is_visible() && !open {
            return None;
        }
        let p = ui::palette();
        let tint = match shown.capsule {
            Capsule::Idle => p.muted,
            Capsule::Running(_) => p.accent,
            Capsule::Waiting(_) => p.warn,
            Capsule::Failed(_) => p.bad,
        };
        let ink = if open { p.on_accent } else { tint };
        let view = cx.entity().downgrade();
        let pill = div()
            .id("background-capsule")
            .debug_selector(|| "background-capsule".into())
            .flex_none()
            .rounded_full()
            .bg(ui::composer_fill())
            .cursor_pointer()
            .on_click(cx.listener(|this, _, _, cx| this.toggle_background(cx)))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(6.0))
                    .px(px(10.0))
                    .py(px(5.0))
                    .rounded_full()
                    .border_1()
                    .border_color(alpha(tint, 0.45))
                    .bg(if open { rgb(p.accent) } else { alpha(tint, 0.14) })
                    .text_color(rgb(ink))
                    .child(gpui::svg().path(shown.capsule.icon()).flex_none().size(px(11.0)).text_color(rgb(ink)))
                    .child(div().text_size(crate::ui::tpx(12.0)).font_weight(FontWeight::MEDIUM).child(SharedString::from(shown.capsule.label())))
                    .child(
                        gpui::svg()
                            .path(if open { "icons/chevron-down.svg" } else { "icons/chevron-up.svg" })
                            .flex_none()
                            .size(px(9.0))
                            .text_color(rgb(ink)),
                    ),
            );
        let mut column = div()
            .relative()
            .flex_none()
            .flex()
            .justify_center()
            .child(pill)
            .on_children_prepainted(move |bounds, _, cx| {
                let Some(first) = bounds.first().copied() else { return };
                let view = view.clone();
                cx.defer(move |cx| {
                    let _ = view.update(cx, |this, _| this.background.capsule_bounds = Some(first));
                });
            });
        if open {
            column = column.child(
                div()
                    .absolute()
                    .bottom(gpui::relative(1.0))
                    .left_0()
                    .w_full()
                    .pb(px(6.0))
                    .flex()
                    .justify_center()
                    .child(self.background_list(shown, cx)),
            );
        }
        Some(column)
    }

    fn background_list(&self, shown: &Shown, cx: &Context<Self>) -> gpui::Stateful<gpui::Div> {
        let p = ui::palette();
        let now = self.background_now();
        let mut header = div()
            .flex_none()
            .flex()
            .items_baseline()
            .gap_2()
            .px(px(14.0))
            .py(px(10.0))
            .child(div().text_size(crate::ui::tpx(13.0)).font_weight(FontWeight::SEMIBOLD).child("Background work"))
            .when(!shown.summary.is_empty(), |h| {
                h.child(div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child(SharedString::from(shown.summary.clone())))
            })
            .child(div().flex_1());
        if shown.has_finished {
            header = header.child(
                div()
                    .id("background-clear")
                    .debug_selector(|| "background-clear".into())
                    .text_size(crate::ui::tpx(12.0))
                    .text_color(rgb(p.accent))
                    .cursor_pointer()
                    .on_click(cx.listener(|this, _, _, cx| {
                        this.state.update(cx, |state, _| state.clear_background());
                        cx.notify();
                    }))
                    .child("Clear finished"),
            );
        }
        let body = if shown.items.is_empty() {
            div().p(px(14.0)).text_size(crate::ui::tpx(12.0)).text_color(rgb(p.muted)).child(work::NOTHING_RAN).into_any_element()
        } else {
            div()
                .id("background-scroll")
                .max_h(px(420.0))
                .overflow_y_scroll()
                .child(
                    div()
                        .flex()
                        .flex_col()
                        .gap(px(2.0))
                        .p(px(6.0))
                        .children(shown.items.iter().map(|item| self.background_row(item, now, cx))),
                )
                .into_any_element()
        };
        div()
            .id("background-list")
            .debug_selector(|| "background-list".into())
            .occlude()
            .flex_none()
            .w(px(380.0))
            .flex()
            .flex_col()
            .rounded(px(12.0))
            .bg(ui::popover_bg())
            .border_1()
            .border_color(ui::popover_edge())
            .shadow_lg()
            .text_color(rgb(p.text))
            .on_mouse_down_out(cx.listener(|this, event: &MouseDownEvent, _: &mut Window, cx| {
                // The press on the capsule is also a press outside the list. The capsule's own click toggles, so closing here would
                // let that click open the list again.
                if this.background.capsule_bounds.is_some_and(|b| b.contains(&event.position)) {
                    return;
                }
                this.close_background(cx);
            }))
            .child(header)
            .child(div().flex_none().h(px(1.0)).bg(ui::divider()))
            .child(body)
    }

    fn background_row(&self, item: &BackgroundItem, now: i64, cx: &Context<Self>) -> gpui::Div {
        let p = ui::palette();
        let open = self.background.expanded.contains(&item.id);
        let id = item.id.clone();
        let subtitle_colour = match item.state.as_str() {
            "done" => p.good,
            "failed" => p.bad,
            "waiting" => p.warn,
            _ => p.muted,
        };
        let glyph = match item.state.as_str() {
            "running" => {
                use gpui::AnimationExt as _;
                gpui::svg()
                    .path(work::state_icon("running"))
                    .flex_none()
                    .size(px(12.0))
                    .text_color(rgb(p.muted))
                    .with_animation(
                        SharedString::from(format!("background-spin-{}", item.id)),
                        gpui::Animation::new(Duration::from_millis(900)).repeat(),
                        |icon, turn| icon.with_transformation(gpui::Transformation::rotate(gpui::percentage(turn))),
                    )
                    .into_any_element()
            }
            state => {
                let (colour, size) = match state {
                    "waiting" => (p.warn, 11.0),
                    "done" => (p.good, 12.0),
                    "failed" => (p.bad, 12.0),
                    _ => (p.muted, 12.0),
                };
                gpui::svg().path(work::state_icon(state)).flex_none().size(px(size)).text_color(rgb(colour)).into_any_element()
            }
        };
        let head = div()
            .id(SharedString::from(format!("background-row-{}", item.id)))
            .debug_selector(|| format!("background-row-{}", item.id))
            .flex()
            .items_start()
            .gap_2p5()
            .cursor_pointer()
            .on_click(cx.listener(move |this, _, _, cx| this.toggle_background_row(&id, cx)))
            .child(
                div()
                    .flex_none()
                    .size(px(26.0))
                    .flex()
                    .items_center()
                    .justify_center()
                    .rounded(px(7.0))
                    .bg(alpha(p.text, 0.08))
                    .child(gpui::svg().path(work::kind_icon(&item.kind)).size(px(12.0)).text_color(rgb(p.text))),
            )
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .flex_col()
                    .gap_0p5()
                    .child(
                        div()
                            .truncate()
                            .text_size(crate::ui::tpx(13.0))
                            .font_weight(FontWeight::MEDIUM)
                            .child(SharedString::from(item.title.clone())),
                    )
                    .children(item.subtitle().map(|text| {
                        div().truncate().text_size(crate::ui::tpx(11.0)).text_color(rgb(subtitle_colour)).child(SharedString::from(text))
                    })),
            )
            .children(item.clock(now).map(|clock| {
                div()
                    .flex_none()
                    .text_size(crate::ui::tpx(11.0))
                    .font_family(super::MONO)
                    .text_color(rgb(p.muted))
                    .child(SharedString::from(clock))
            }))
            .child(glyph)
            .child(
                gpui::svg()
                    .path(if open { "icons/chevron-down.svg" } else { "icons/chevron-right.svg" })
                    .flex_none()
                    .mt(px(2.0))
                    .size(px(9.0))
                    .text_color(alpha(p.muted, 0.7)),
            );
        div()
            .flex()
            .flex_col()
            .gap_2()
            .px_2()
            .py_1p5()
            .rounded(px(10.0))
            .when(open, |row| row.bg(alpha(p.text, 0.06)))
            .when(!open, |row| row.hover(|s| s.bg(ui::hover_fill())))
            .child(head)
            .when(open, |row| row.child(self.background_details(item, cx)))
    }

    fn background_details(&self, item: &BackgroundItem, cx: &Context<Self>) -> gpui::Div {
        let p = ui::palette();
        let mono = work::monospaced(&item.kind);
        let lines = item.detail_lines();
        let mut details = div().flex().flex_col().gap_2().pl(px(36.0));
        if let Some(waiting) = item.waiting_for.as_deref() {
            details = details.child(
                div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.warn)).child(SharedString::from(format!("Waiting for: {waiting}"))),
            );
        }
        if !lines.is_empty() {
            details = details.child(
                div()
                    .flex()
                    .flex_col()
                    .rounded(px(8.0))
                    .bg(alpha(p.text, 0.08))
                    .children(lines.iter().enumerate().map(|(ix, line)| {
                        div()
                            .when(ix > 0, |l| l.border_t_1().border_color(ui::divider()))
                            .px_2()
                            .py(px(3.0))
                            .text_size(crate::ui::tpx(11.0))
                            .whitespace_nowrap()
                            .overflow_hidden()
                            .when(mono, |l| l.font_family(super::MONO))
                            .child(SharedString::from(work::cut_middle(line, if mono { 42 } else { 50 })))
                    })),
            );
        }
        let same_computer = self.state.read(cx).setup.as_ref().is_none_or(|setup| setup.same_computer());
        let output = item
            .output_file
            .clone()
            .filter(|path| work::shows_output_file(Some(path), same_computer, || std::path::Path::new(path).exists()));
        let mut actions = div().flex().items_center().gap_2();
        if let Some(path) = output {
            actions = actions.child(
                div()
                    .id(SharedString::from(format!("background-output-{}", item.id)))
                    .text_size(crate::ui::tpx(11.0))
                    .text_color(rgb(p.accent))
                    .cursor_pointer()
                    .on_click(cx.listener(move |this, _, _, cx| {
                        this.open_or_show(std::path::Path::new(&path));
                        cx.notify();
                    }))
                    .child("Open output file"),
            );
        }
        actions = actions.child(div().flex_1());
        if item.stoppable() {
            let id = item.id.clone();
            actions = actions.child(
                div()
                    .id(SharedString::from(format!("background-stop-{}", item.id)))
                    .debug_selector(|| format!("background-stop-{}", item.id))
                    .flex()
                    .items_center()
                    .gap_1()
                    .px_2()
                    .py(px(3.0))
                    .rounded(px(6.0))
                    .border_1()
                    .border_color(alpha(p.bad, 0.5))
                    .text_size(crate::ui::tpx(11.0))
                    .text_color(rgb(p.bad))
                    .cursor_pointer()
                    .hover(|s| s.bg(alpha(p.bad, 0.1)))
                    .on_click(cx.listener(move |this, _, _, cx| {
                        this.state.update(cx, |state, _| state.stop_background(&id));
                        cx.notify();
                    }))
                    .child(gpui::svg().path("icons/stop-fill.svg").size(px(9.0)).text_color(rgb(p.bad)))
                    .child("Stop"),
            );
        } else if !item.is_finished() {
            if let Some(hint) = item.stop_hint.as_deref() {
                actions = actions.child(
                    div()
                        .debug_selector(|| format!("background-hint-{}", item.id))
                        .text_size(crate::ui::tpx(11.0))
                        .text_color(rgb(p.muted))
                        .child(SharedString::from(hint.to_string())),
                );
            }
        }
        details.child(actions)
    }
}
