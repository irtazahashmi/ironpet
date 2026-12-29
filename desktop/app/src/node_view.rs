//! The node renderer the dashboards page and the chat widgets share. It draws a tree of `Node`s with native components and sends what
//! the person does to a sink, so it knows no view. The owner keeps the state a tree needs between frames (text fields, control values,
//! the tab and "Show more" picks) and answers each `NodeAction`. The Mac's `DashboardNodeView` is the reference.

use std::collections::{HashMap, HashSet};
use std::rc::Rc;
use std::sync::Arc;

use ironpet_shell_core::dashboards::{
    self, child_path, format_number, more_button_title, more_has_button, more_visible, number_of, range_fractions, range_value_text,
    slider_fraction, slider_step, stepped, tabs_selected_child, tabs_selected_index, Node, Tone,
};
use ironpet_shell_core::{timeline, transcript};

use gpui::{
    canvas, div, fill, img, prelude::*, px, relative, rgb, rgba, AnyElement, PathBuilder, RenderImage, SharedString, Window,
};

use crate::chat_view::{blocks_view, MONO};
use crate::text_input::TextInput;
use crate::ui;

/// What the person did in a tree.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NodeAction {
    /// A button, card or list row ran this handler.
    Click(String),
    /// A control changed: the owner shows `value` at once and sends it to `handler` when there is one.
    Control { path: String, handler: Option<String>, value: String },
    /// A tab was picked. The owner remembers it, and nothing goes to the host.
    Pick { path: String, index: usize },
    /// "Show more" or "Show less" was pressed. The owner remembers it, and nothing goes to the host.
    Expand { path: String },
}

impl NodeAction {
    pub fn control(path: &str, handler: Option<&str>, value: String) -> Self {
        Self::Control { path: path.into(), handler: handler.map(str::to_string), value }
    }
}

/// Where a `NodeAction` goes. The owner makes it from a weak handle to its entity.
pub type Sink = Rc<dyn Fn(NodeAction, &mut Window, &mut gpui::App)>;

/// What the person picked in the `tabs` and `more` nodes of a tree, by path. It never goes to the host.
#[derive(Debug, Default, Clone)]
pub struct LocalState {
    picks: HashMap<String, usize>,
    expanded: HashSet<String>,
}

impl LocalState {
    pub fn pick(&mut self, path: &str, index: usize) {
        self.picks.insert(path.to_string(), index);
    }

    pub fn picked(&self, path: &str) -> Option<usize> {
        self.picks.get(path).copied()
    }

    /// Flips "Show more" and "Show less".
    pub fn toggle(&mut self, path: &str) {
        if !self.expanded.remove(path) {
            self.expanded.insert(path.to_string());
        }
    }

    pub fn is_expanded(&self, path: &str) -> bool {
        self.expanded.contains(path)
    }

    /// The owner took an action that is about this state.
    pub fn apply(&mut self, action: &NodeAction) -> bool {
        match action {
            NodeAction::Pick { path, index } => self.pick(path, *index),
            NodeAction::Expand { path } => self.toggle(path),
            _ => return false,
        }
        true
    }
}

/// What the renderer reads from its owner.
pub struct NodeEnv<'a> {
    pub sink: Sink,
    /// Put before every element id, so two trees on one page have no id twice.
    pub prefix: &'a str,
    pub local: &'a LocalState,
    /// The text input of the field at a path.
    pub field: &'a dyn Fn(&str) -> Option<gpui::Entity<TextInput>>,
    /// The picture of an `image` address, once it loaded.
    pub picture: &'a dyn Fn(&str) -> Option<Arc<RenderImage>>,
    /// The value a control shows: the person's setting, else the script's.
    pub value: &'a dyn Fn(&str, &Node) -> String,
    /// The terminal drawn for the `terminal` node at a path, when this page runs one.
    pub terminal: &'a dyn Fn(&str) -> Option<AnyElement>,
}

impl NodeEnv<'_> {
    /// A press that sends `action`.
    fn on(&self, action: NodeAction) -> impl Fn(&gpui::ClickEvent, &mut Window, &mut gpui::App) + 'static {
        let sink = self.sink.clone();
        move |_, window, app| sink(action.clone(), window, app)
    }

    fn click(&self, handler: String) -> impl Fn(&gpui::ClickEvent, &mut Window, &mut gpui::App) + 'static {
        self.on(NodeAction::Click(handler))
    }

    /// A press that decides what to send when it happens.
    fn listen(&self, f: impl Fn(&mut dyn FnMut(NodeAction)) + 'static) -> impl Fn(&gpui::ClickEvent, &mut Window, &mut gpui::App) + 'static {
        let sink = self.sink.clone();
        move |_, window, app| f(&mut |action| sink(action, window, app))
    }
}

pub(crate) fn tone_colour(tone: Tone) -> u32 {
    let p = ui::palette();
    match tone {
        Tone::Neutral => p.text,
        Tone::Good => p.good,
        Tone::Warn => p.warn,
        Tone::Bad => p.bad,
        Tone::Info => p.accent,
    }
}

pub(crate) fn card_frame() -> gpui::Div {
    div().rounded(px(10.0)).bg(crate::ui::card_fill()).border_1().border_color(crate::ui::field_edge())
}

pub(crate) fn badge(text: &str, tone: Tone) -> gpui::Div {
    let p = ui::palette();
    let colour = if tone == Tone::Neutral { p.text } else { tone_colour(tone) };
    div()
        .px(px(6.0))
        .h(px(18.0))
        .flex()
        .items_center()
        .rounded_full()
        .bg(crate::ui::field_fill())
        .text_size(crate::ui::tpx(10.0))
        .font_weight(gpui::FontWeight::SEMIBOLD)
        .text_color(rgb(colour))
        .child(SharedString::from(text.to_string()))
}

pub(crate) fn small_button(id: impl Into<gpui::ElementId>, label: &str) -> gpui::Stateful<gpui::Div> {
    div()
        .id(id)
        .min_w(px(24.0))
        .h(px(22.0))
        .px_2()
        .flex()
        .items_center()
        .justify_center()
        .rounded_md()
        .bg(ui::button_fill())
        .text_size(crate::ui::tpx(12.0))
        .cursor_pointer()
        .hover(|s| s.bg(crate::ui::field_hover_fill()))
        .child(SharedString::from(label.to_string()))
}


/// Draws `node`, whose address in the tree is `path` (`0` for the root, `0.2` for its third child).
pub fn draw(env: &NodeEnv, node: &Node, path: &str, window: &Window) -> AnyElement {
        let p = ui::palette();
        let tone = Tone::parse(node.tone.as_deref());
        let id = |what: &str| SharedString::from(format!("{}dn-{what}-{path}", env.prefix));
        match node.kind.as_str() {
            "row" if node.scrolls() => {
                // The children keep their natural width and the row scrolls sideways. They never share leftover room.
                let mut inner = div().flex().flex_row().items_start().gap(px(10.0));
                for (ix, child) in node.flow_children().filter(|(_, c)| c.kind != "spacer") {
                    inner = inner.child(div().flex_none().child(draw(env, child, &child_path(path, ix), window)));
                }
                div().id(id("scroll")).w_full().overflow_x_scroll().child(inner).into_any_element()
            }
            "tabs" => {
                let selected = tabs_selected_index(node, env.local.picked(path));
                let mut column = div().w_full().flex().flex_col().gap(px(10.0));
                if let Some(selected) = selected {
                    // One track with equal segments, as the picker draws a segmented control.
                    let mut track = div()
                        .flex_1()
                        .min_w_0()
                        .flex()
                        .p(px(2.0))
                        .rounded(px(7.0))
                        .bg(if ui::mode() == ironpet_shell_core::theme::Mode::Light { rgba(0x00000012) } else { rgba(0x00000038) })
                        .border_1()
                        .border_color(ui::field_edge());
                    let selected_fill =
                        if ui::mode() == ironpet_shell_core::theme::Mode::Light { rgb(0xffffff) } else { rgba(0xffffff4a) };
                    for (ix, option) in node.options.iter().enumerate() {
                        track = track.child(
                            div()
                                .id(id(&format!("tab-{ix}")))
                                .flex_1()
                                .min_w_0()
                                .h(px(20.0))
                                .px_1()
                                .flex()
                                .items_center()
                                .justify_center()
                                .rounded(px(5.0))
                                .text_size(crate::ui::tpx(12.0))
                                .font_weight(gpui::FontWeight::MEDIUM)
                                .cursor_pointer()
                                .when(ix == selected, |b| b.bg(selected_fill))
                                .child(div().truncate().child(SharedString::from(option.clone())))
                                .on_click(env.on(NodeAction::Pick { path: path.to_string(), index: ix })),
                        );
                    }
                    column = column.child(
                        div()
                            .flex()
                            .items_center()
                            .gap(px(10.0))
                            .when_some(node.text.clone().filter(|t| !t.is_empty()), |c, title| {
                                c.child(
                                    div()
                                        .flex_none()
                                        .text_size(crate::ui::tpx(12.0))
                                        .font_weight(gpui::FontWeight::MEDIUM)
                                        .text_color(rgb(p.muted))
                                        .child(SharedString::from(title)),
                                )
                            })
                            .child(track),
                    );
                    if let Some(child) = tabs_selected_child(node, Some(selected)) {
                        column = column.child(draw(env, child, &child_path(path, selected), window));
                    }
                }
                column.into_any_element()
            }
            "more" => {
                let expanded = env.local.is_expanded(path);
                let mut column = div().w_full().flex().flex_col().gap(px(12.0));
                for (ix, child) in more_visible(node, expanded) {
                    column = column.child(draw(env, child, &child_path(path, ix), window));
                }
                if more_has_button(node) {
                    column = column.child(
                        div().flex().child(
                            div()
                                .id(id("more"))
                                .text_size(crate::ui::tpx(12.0))
                                .font_weight(gpui::FontWeight::MEDIUM)
                                .text_color(rgb(p.accent))
                                .cursor_pointer()
                                .hover(|s| s.opacity(0.75))
                                .child(SharedString::from(more_button_title(node, expanded)))
                                .on_click(env.on(NodeAction::Expand { path: path.to_string() })),
                        ),
                    );
                }
                column.into_any_element()
            }
            "range" => {
                let (start, end) = range_fractions(node);
                let colour = if node.tone.is_some() { tone_colour(tone) } else { p.accent };
                div()
                    .w_full()
                    .flex()
                    .flex_col()
                    .gap_1()
                    .when_some(node.text.clone(), |c, label| {
                        c.child(
                            div()
                                .flex()
                                .items_center()
                                .gap_1p5()
                                .text_size(crate::ui::tpx(11.0))
                                .text_color(rgb(p.muted))
                                .child(div().flex_1().min_w_0().child(SharedString::from(label)))
                                .child(SharedString::from(range_value_text(node))),
                        )
                    })
                    .child(
                        div().relative().w_full().h(px(6.0)).rounded_full().bg(crate::ui::field_fill()).child(
                            div()
                                .absolute()
                                .top_0()
                                .h_full()
                                .left(relative(start as f32))
                                .w(relative((end - start).max(0.0) as f32))
                                .rounded_full()
                                .bg(rgb(colour)),
                        ),
                    )
                    .when_some(node.caption.clone(), |c, t| c.child(ui::muted(t)))
                    .into_any_element()
            }
            "column" | "row" => {
                let row = node.kind == "row";
                let mut flex = div().flex().min_w_0();
                flex = if row { flex.flex_row().items_start().gap(px(10.0)) } else { flex.flex_col().gap(px(12.0)) };
                for (ix, child) in node.flow_children() {
                    let child_path = child_path(path, ix);
                    flex = flex.child(if child.kind == "spacer" {
                        div().flex_1().into_any_element()
                    } else if child.grows(row) {
                        div().flex_1().min_w_0().child(draw(env, child, &child_path, window)).into_any_element()
                    } else if row && child.is_field() {
                        div().w(px(200.0)).flex_none().child(draw(env, child, &child_path, window)).into_any_element()
                    } else if row && matches!(child.kind.as_str(), "stat" | "button") {
                        div().flex_none().child(draw(env, child, &child_path, window)).into_any_element()
                    } else {
                        draw(env, child, &child_path, window)
                    });
                }
                flex.into_any_element()
            }
            "card" => {
                let mut card = card_frame().id(id("card")).p(px(12.0)).flex().flex_col().gap_2();
                if node.text.is_some() || node.badge.is_some() {
                    card = card.child(
                        div()
                            .flex()
                            .items_center()
                            .gap_1p5()
                            .child(
                                div()
                                    .flex_1()
                                    .text_size(crate::ui::tpx(12.0))
                                    .font_weight(gpui::FontWeight::SEMIBOLD)
                                    .child(SharedString::from(node.text.clone().unwrap_or_default())),
                            )
                            .children(node.badge.as_deref().map(|b| badge(b, tone))),
                    );
                }
                if let Some(caption) = &node.caption {
                    card = card.child(ui::muted(caption.clone()));
                }
                for (ix, child) in node.flow_children() {
                    card = card.child(draw(env, child, &child_path(path, ix), window));
                }
                if let Some(action) = node.action.clone() {
                    card = card
                        .cursor_pointer()
                        .on_click(env.click(action.clone()));
                }
                card.into_any_element()
            }
            "text" => {
                let text = SharedString::from(node.text.clone().unwrap_or_default());
                let base = div().whitespace_normal();
                match node.style.as_deref() {
                    Some("title") => base.text_size(crate::ui::tpx(17.0)).font_weight(gpui::FontWeight::BOLD).text_color(rgb(tone_colour(tone))),
                    Some("heading") => base.text_size(crate::ui::tpx(12.0)).font_weight(gpui::FontWeight::SEMIBOLD).text_color(rgb(tone_colour(tone))),
                    Some("caption") => base.text_size(crate::ui::tpx(10.0)).text_color(rgb(if tone == Tone::Neutral { p.muted } else { tone_colour(tone) })),
                    Some("code") => base.text_size(crate::ui::tpx(10.0)).font_family(MONO).text_color(rgb(tone_colour(tone))),
                    _ => base.text_size(crate::ui::tpx(12.0)).text_color(rgb(tone_colour(tone))),
                }
                .child(text)
                .into_any_element()
            }
            "markdown" => {
                let text = node.text.clone().unwrap_or_default();
                if text.trim().is_empty() {
                    return div().into_any_element();
                }
                blocks_view(&transcript::markdown(&text), window, &format!("{}dash-{path}", env.prefix)).into_any_element()
            }
            "stat" => card_frame()
                .p(px(12.0))
                .flex()
                .flex_col()
                .gap_0p5()
                .when_some(node.label.clone(), |c, l| c.child(ui::muted(l)))
                .child(
                    div()
                        .text_2xl()
                        .font_weight(gpui::FontWeight::BOLD)
                        .text_color(rgb(tone_colour(tone)))
                        .child(SharedString::from(node.value.clone().unwrap_or_default())),
                )
                .when_some(node.caption.clone(), |c, l| c.child(ui::muted(l)))
                .into_any_element(),
            "list" => {
                let mut list = card_frame().flex().flex_col().overflow_hidden();
                for (ix, item) in node.children.iter().enumerate() {
                    let item_tone = Tone::parse(item.tone.as_deref());
                    let mut row = div()
                        .id(id(&format!("item-{ix}")))
                        .px_3()
                        .py(px(7.0))
                        .flex()
                        .items_start()
                        .gap_2()
                        .when(ix > 0, |r| r.border_t_1().border_color(crate::ui::field_edge()))
                        .when(item.symbol.is_some() || item.tone.is_some(), |r| {
                            let colour = rgb(if item_tone == Tone::Neutral { p.muted } else { tone_colour(item_tone) });
                            r.child(match item.symbol.as_deref().and_then(dashboards::known_symbol_icon) {
                                Some(icon) => {
                                    gpui::svg().path(icon).mt(px(1.0)).size(px(15.0)).flex_none().text_color(colour).into_any_element()
                                }
                                None => div().mt(px(5.0)).size(px(8.0)).flex_none().rounded_full().bg(colour).into_any_element(),
                            })
                        })
                        .child(
                            div()
                                .flex_1()
                                .min_w_0()
                                .flex()
                                .flex_col()
                                .child(
                                    div()
                                        .text_size(crate::ui::tpx(13.0))
                                        .font_weight(gpui::FontWeight::MEDIUM)
                                        .whitespace_normal()
                                        .child(SharedString::from(item.text.clone().unwrap_or_default())),
                                )
                                .when_some(item.caption.clone(), |c, t| c.child(ui::muted(t))),
                        )
                        .children(item.badge.as_deref().map(|b| badge(b, item_tone)));
                    // The Mac's right-click menu: each action is a small button on the row.
                    for (aix, action) in item.actions.iter().enumerate().filter(|(_, a)| a.action.is_some()) {
                        let handler = action.action.clone().unwrap_or_default();
                        let colour = if Tone::parse(action.tone.as_deref()) == Tone::Neutral {
                            p.text
                        } else {
                            tone_colour(Tone::parse(action.tone.as_deref()))
                        };
                        row = row.child(
                            small_button(id(&format!("act-{ix}-{aix}")), &action.label)
                                .text_color(rgb(colour))
                                .on_click(env.click(handler.clone())),
                        );
                    }
                    if let Some(handler) = item.action.clone() {
                        row = row
                            .cursor_pointer()
                            .hover(|s| s.bg(crate::ui::hover_fill()))
                            .on_click(env.click(handler.clone()));
                    }
                    list = list.child(row);
                }
                list.into_any_element()
            }
            "table" => {
                let (count, rows) = ironpet_shell_core::dashboards::table_grid(&node.columns, &node.rows);
                let has_header = !node.columns.is_empty();
                // Each column is as wide as its widest cell and no cell wraps. The column gap is right padding inside the cell, so the line
                // under the header has no breaks.
                let cell = |text: &str, head: bool, last: bool| {
                    div()
                        .flex_none()
                        .whitespace_nowrap()
                        .py(px(3.0))
                        .line_height(crate::ui::tpx(15.0))
                        .min_h(px(15.0 + 6.0))
                        .when(!last, |c| c.pr(px(16.0)))
                        .text_color(rgb(if head { p.muted } else { p.text }))
                        .text_size(crate::ui::tpx(if head { 11.0 } else { 12.0 }))
                        .when(head, |c| c.font_weight(gpui::FontWeight::SEMIBOLD))
                        .child(SharedString::from(text.to_string()))
                };
                let mut columns = div().flex().flex_none();
                for column in 0..count {
                    let last = column + 1 == count;
                    let mut col = div().flex().flex_col().flex_none();
                    if has_header {
                        let title = node.columns.get(column).map(String::as_str).unwrap_or("");
                        col = col.child(
                            cell(title, true, last).pb(px(6.0)).min_h(px(24.0)).mb(px(3.0)).border_b_1().border_color(crate::ui::field_edge()),
                        );
                    }
                    for row in &rows {
                        col = col.child(cell(&row[column], false, last));
                    }
                    columns = columns.child(col);
                }
                // A table wider than its card scrolls inside the card. min_w_0 and max_w_full stop the card from growing with it.
                card_frame()
                    .id(id("table"))
                    .overflow_x_scroll()
                    .min_w_0()
                    .max_w_full()
                    .p(px(10.0))
                    .child(columns)
                    .into_any_element()
            }
            "chart" => {
                let bars = node.chart.as_deref() == Some("bar");
                let colour = tone_colour(if node.tone.is_some() { tone } else { Tone::Info });
                let points = node.points.clone();
                card_frame()
                    .p(px(12.0))
                    .flex()
                    .flex_col()
                    .gap_1p5()
                    .when_some(node.text.clone(), |c, t| {
                        c.child(div().text_size(crate::ui::tpx(10.0)).font_weight(gpui::FontWeight::SEMIBOLD).child(SharedString::from(t)))
                    })
                    .child(
                        canvas(
                            |_, _, _| (),
                            move |bounds, _, window, _| paint_chart(&points, bars, colour, bounds, window),
                        )
                        .w_full()
                        .h(px(90.0)),
                    )
                    .when(!node.labels.is_empty(), |c| {
                        c.child(div().flex().children(node.labels.iter().map(|l| {
                            div().flex_1().flex().justify_center().text_size(crate::ui::tpx(10.0)).text_color(rgb(p.muted)).child(SharedString::from(l.clone()))
                        })))
                    })
                    .into_any_element()
            }
            "button" => {
                let Some(handler) = node.action.clone() else { return div().into_any_element() };
                let colour = if tone == Tone::Neutral { p.text } else { tone_colour(tone) };
                div()
                    .flex()
                    .child(
                        // The Mac's button: the tone as text on a faint fill of the same tone, with its symbol first.
                        div()
                            .id(id("button"))
                            .flex()
                            .items_center()
                            .justify_center()
                            .gap_1p5()
                            .min_h(px(26.0))
                            .px(px(10.0))
                            .py(px(5.0))
                            .rounded(px(7.0))
                            .bg(rgba((colour << 8) | 0x26))
                            .hover(|s| s.bg(rgba((colour << 8) | 0x3d)))
                            .text_size(crate::ui::tpx(12.0))
                            .font_weight(gpui::FontWeight::MEDIUM)
                            .text_color(rgb(colour))
                            .cursor_pointer()
                            .children(
                                node.symbol
                                    .as_deref()
                                    .and_then(dashboards::known_symbol_icon)
                                    .map(|icon| gpui::svg().path(icon).size(px(13.0)).flex_none().text_color(rgb(colour))),
                            )
                            .when_some(node.label.clone().filter(|l| !l.is_empty()), |b, l| b.child(SharedString::from(l)))
                            .on_click(env.click(handler.clone())),
                    )
                    .into_any_element()
            }
            "divider" => div().h(px(1.0)).w_full().bg(crate::ui::field_fill()).into_any_element(),
            "web" => {
                if node.html.as_deref().unwrap_or("").trim().is_empty() {
                    return div().into_any_element();
                }
                note_card("This dashboard shows a web page, which the desktop app does not draw. Open it on the Mac.", None)
            }
            "terminal" => {
                if node.approved != Some(true) {
                    note_card("This dashboard needs approval to open a terminal", Some(node.command.join(" ")))
                } else if let Some(why) = ironpet_shell_core::terminal::unavailable_here() {
                    note_card(why, Some(node.command.join(" ")))
                } else if let Some(terminal) = (env.terminal)(path) {
                    terminal
                } else {
                    note_card("Open this dashboard in the desktop app to use the terminal", None)
                }
            }
            "textfield" | "search" => match (env.field)(path) {
                Some(field) => {
                    let magnifier = node.kind == "search";
                    div()
                        .w_full()
                        .px_2p5()
                        .py_1()
                        .rounded(px(8.0))
                        .flex()
                        .items_center()
                        .gap_2()
                        .bg(ui::field_fill())
                        .border_1()
                        .border_color(crate::ui::field_edge())
                        .text_size(crate::ui::tpx(12.0))
                        .when(magnifier, |d| d.child(gpui::svg().path("icons/search.svg").size(px(12.0)).flex_none().text_color(rgb(p.muted))))
                        .child(div().flex_1().min_w_0().child(field))
                        .into_any_element()
                }
                None => div().into_any_element(),
            },
            "image" => {
                let alt = node.text.as_deref().filter(|t| !t.is_empty());
                let ready = dashboards::image_source(node).and_then(|url| (env.picture)(url));
                match (ready, alt) {
                    (Some(image), _) => img(image).max_w_full().rounded_md().into_any_element(),
                    // The alt text stands in while a picture loads and when it cannot load, as the Mac does.
                    (None, Some(alt)) => div()
                        .px_2()
                        .py_1p5()
                        .rounded_md()
                        .bg(crate::ui::card_fill())
                        .text_size(crate::ui::tpx(10.0))
                        .text_color(rgb(p.muted))
                        .child(SharedString::from(format!("Image: {alt}")))
                        .into_any_element(),
                    (None, None) => div().into_any_element(),
                }
            }
            "progress" => {
                let fill_width = node.fraction.map(|f| f.clamp(0.0, 1.0) as f32).unwrap_or(0.35);
                let colour = if node.tone.is_some() { tone_colour(tone) } else { p.accent };
                div()
                    .flex()
                    .flex_col()
                    .gap_1()
                    .when_some(node.text.clone(), |c, t| c.child(ui::muted(t)))
                    .child(
                        div()
                            .w_full()
                            .h(px(6.0))
                            .rounded_full()
                            .bg(crate::ui::field_fill())
                            .child(div().h_full().w(relative(fill_width)).rounded_full().bg(rgb(colour))),
                    )
                    .into_any_element()
            }
            "toggle" | "picker" | "datepicker" | "stepper" | "slider" => control(env, node, path),
            // A `sheet` is drawn over the page, and an unknown kind is skipped.
            _ => div().into_any_element(),
        }
    }

fn control(env: &NodeEnv, node: &Node, path: &str) -> AnyElement {
        let p = ui::palette();
        let value = (env.value)(path, node);
        let id = |what: &str| SharedString::from(format!("{}dc-{what}-{path}", env.prefix));
        let handler = node.action.clone();
        let label = node.label.clone().unwrap_or_default();
        let row = || div().flex().items_center().gap_2().text_size(crate::ui::tpx(12.0));
        match node.kind.as_str() {
            "toggle" => {
                let on = value == "true";
                let (path, handler) = (path.to_string(), handler);
                row()
                    .child(div().flex_1().child(SharedString::from(label)))
                    .child(ui::switch(id("toggle"), on, true).on_click(env.listen(move |send| {
                        send(NodeAction::control(&path, handler.as_deref(), if on { "false" } else { "true" }.into()))
                    })))
                    .into_any_element()
            }
            "picker" => {
                // One track with equal segments, as the Mac draws a segmented control.
                let mut options = div()
                    .w_full()
                    .flex()
                    .p(px(2.0))
                    .rounded(px(7.0))
                    .bg(if ui::mode() == ironpet_shell_core::theme::Mode::Light { rgba(0x00000012) } else { rgba(0x00000038) })
                    .border_1()
                    .border_color(ui::field_edge());
                let selected_fill =
                    if ui::mode() == ironpet_shell_core::theme::Mode::Light { rgb(0xffffff) } else { rgba(0xffffff4a) };
                for (ix, option) in node.options.iter().enumerate() {
                    let selected = *option == value;
                    let (path, handler, chosen) = (path.to_string(), handler.clone(), option.clone());
                    options = options.child(
                        div()
                            .id(id(&format!("opt-{ix}")))
                            .flex_1()
                            .min_w_0()
                            .h(px(20.0))
                            .px_1()
                            .flex()
                            .items_center()
                            .justify_center()
                            .rounded(px(5.0))
                            .text_size(crate::ui::tpx(12.0))
                            .font_weight(gpui::FontWeight::MEDIUM)
                            .cursor_pointer()
                            .when(selected, |b| b.bg(selected_fill))
                            .child(div().truncate().child(SharedString::from(option.clone())))
                            .on_click(env.listen(move |send| {
                                send(NodeAction::control(&path, handler.as_deref(), chosen.clone()))
                            })),
                    );
                }
                div()
                    .flex()
                    .flex_col()
                    .gap_1()
                    .when(!label.is_empty(), |c| c.child(ui::muted(label)))
                    .child(options)
                    .into_any_element()
            }
            "datepicker" => {
                let shift = |delta: i64, name: &str, glyph: &str| {
                    let (path, handler, current) = (path.to_string(), handler.clone(), value.clone());
                    small_button(id(name), glyph).on_click(env.listen(move |send| {
                        if let Some(next) = timeline::shift_day(&current, delta) {
                            send(NodeAction::control(&path, handler.as_deref(), next));
                        }
                    }))
                };
                row()
                    .child(div().flex_1().child(SharedString::from(label)))
                    .child(shift(-1, "prev", "\u{2039}"))
                    .child(div().text_color(rgb(p.muted)).child(SharedString::from(value.clone())))
                    .child(shift(1, "next", "\u{203a}"))
                    .into_any_element()
            }
            "stepper" => {
                let current = number_of(node, &value);
                let step = |direction: i32, name: &str, glyph: &str| {
                    let (path, handler) = (path.to_string(), handler.clone());
                    let (min, max, size) = (node.min, node.max, node.step);
                    small_button(id(name), glyph).on_click(env.listen(move |send| {
                        // At a limit nothing is sent.
                        if let Some(next) = stepped(current, direction, min, max, size) {
                            send(NodeAction::control(&path, handler.as_deref(), format_number(next)));
                        }
                    }))
                };
                row()
                    .child(div().flex_1().child(SharedString::from(label)))
                    .child(div().text_color(rgb(p.muted)).child(SharedString::from(format_number(current))))
                    .child(step(-1, "minus", "\u{2212}"))
                    .child(step(1, "plus", "+"))
                    .into_any_element()
            }
            _ => {
                // A slider is drawn as a bar with - and + buttons: GPUI has no drag control here.
                let current = number_of(node, &value);
                let size = slider_step(node);
                let (lo, hi) = (node.min.unwrap_or(0.0), node.max.unwrap_or(100.0));
                let (lo, hi) = if lo <= hi { (lo, hi) } else { (hi, lo) };
                let step = |direction: f64, name: &str, glyph: &str| {
                    let (path, handler) = (path.to_string(), handler.clone());
                    small_button(id(name), glyph).on_click(env.listen(move |send| {
                        let next = (((current + direction * size).clamp(lo, hi)) * 1e9).round() / 1e9;
                        if next != current {
                            send(NodeAction::control(&path, handler.as_deref(), format_number(next)));
                        }
                    }))
                };
                div()
                    .flex()
                    .flex_col()
                    .gap_1()
                    .when(!label.is_empty(), |c| c.child(ui::muted(label)))
                    .child(
                        row()
                            .child(step(-1.0, "minus", "\u{2212}"))
                            .child(
                                div()
                                    .flex_1()
                                    .h(px(6.0))
                                    .rounded_full()
                                    .bg(crate::ui::field_fill())
                                    .child(div().h_full().w(relative(slider_fraction(node, current) as f32)).rounded_full().bg(rgb(p.accent))),
                            )
                            .child(step(1.0, "plus", "+"))
                            .child(div().w(px(40.0)).text_color(rgb(p.muted)).child(SharedString::from(format_number(current)))),
                    )
                    .into_any_element()
            }
        }
    }

/// A card that says what the desktop cannot draw, with the command a terminal would run.
pub(crate) fn note_card(text: &str, detail: Option<String>) -> AnyElement {
    let p = ui::palette();
    div()
        .p(px(12.0))
        .rounded(px(10.0))
        .bg(crate::ui::field_fill())
        .flex()
        .flex_col()
        .gap_1()
        .child(div().text_sm().whitespace_normal().child(SharedString::from(text.to_string())))
        .children(detail.filter(|d| !d.is_empty()).map(|d| {
            div().text_xs().font_family(MONO).text_color(rgb(p.muted)).child(SharedString::from(d))
        }))
        .into_any_element()
}

/// The values of a chart as bars or as a line, scaled to the frame. Zero is the bottom unless a value is negative.
pub(crate) fn paint_chart(points: &[f64], bars: bool, colour: u32, bounds: gpui::Bounds<gpui::Pixels>, window: &mut Window) {
    if points.is_empty() {
        return;
    }
    let low = points.iter().copied().fold(0.0f64, f64::min);
    let high = points.iter().copied().fold(f64::MIN, f64::max).max(low + 1.0);
    let height = f32::from(bounds.size.height);
    let width = f32::from(bounds.size.width);
    let y = |value: f64| bounds.origin.y + px((1.0 - ((value - low) / (high - low)) as f32) * height);
    if bars {
        let slot = width / points.len() as f32;
        for (i, value) in points.iter().enumerate() {
            let (top, base) = (y(*value), y(0.0));
            let (top, bottom) = if top < base { (top, base) } else { (base, top) };
            let origin = gpui::point(bounds.origin.x + px(slot * i as f32 + slot * 0.15), top);
            let size = gpui::size(px(slot * 0.7), (bottom - top).max(px(1.0)));
            window.paint_quad(fill(gpui::Bounds { origin, size }, rgb(colour)));
        }
    } else {
        let step = if points.len() > 1 { width / (points.len() - 1) as f32 } else { 0.0 };
        let mut path = PathBuilder::stroke(px(2.0));
        for (i, value) in points.iter().enumerate() {
            let x = if points.len() > 1 { bounds.origin.x + px(step * i as f32) } else { bounds.origin.x + px(width / 2.0) };
            let point = gpui::point(x, y(*value));
            if i == 0 {
                path.move_to(point);
            } else {
                path.line_to(point);
            }
        }
        if let Ok(path) = path.build() {
            window.paint_path(path, rgb(colour));
        }
    }
}


#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_pick_and_the_more_toggle_stay_on_this_side_and_apply_only_their_own_actions() {
        let mut local = LocalState::default();
        assert_eq!(local.picked("0.1"), None);
        assert!(local.apply(&NodeAction::Pick { path: "0.1".into(), index: 2 }));
        assert_eq!(local.picked("0.1"), Some(2));
        assert!(!local.is_expanded("0.2"));
        assert!(local.apply(&NodeAction::Expand { path: "0.2".into() }));
        assert!(local.is_expanded("0.2"));
        assert!(local.apply(&NodeAction::Expand { path: "0.2".into() }));
        assert!(!local.is_expanded("0.2"), "the second press is Show less");
        assert!(!local.apply(&NodeAction::Click("go".into())), "a click goes to the host");
        assert!(!local.apply(&NodeAction::control("0.3", Some("h"), "1".into())));
    }
}
