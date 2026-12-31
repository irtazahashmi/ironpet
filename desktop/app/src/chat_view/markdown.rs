//! Draws the blocks of a reply: text with links, quotes, lists, tables, rules and code. Sizes and colours follow the Mac's
//! `MarkdownText` and `MarkdownView`. A link is an `InteractiveText` range, so GPUI shows the pointing hand over it and a click
//! opens the address in the browser.

use std::ops::Range;
use std::rc::Rc;
use std::sync::Arc;

use gpui::{div, IsZero, prelude::*, px, rgb, AnyElement, ClipboardItem, Font, FontWeight, Hsla, InteractiveText, SharedString, StrikethroughStyle, StyledText, TextRun, Window};
use ironpet_shell_core::text_selection::{PieceKey, PieceKind};
use ironpet_shell_core::transcript::{Block, ListItem, Marker, Span};

use super::{ChatView, MONO};
use crate::selectable_text::{SelectableText, Shared};
use crate::ui;

/// What turns the pieces of a message into selectable text: the chat's selection state, the view that shows "Copied", and the
/// code block that shows it now. Without one, text is `InteractiveText` and nothing can be selected.
#[derive(Clone)]
pub(crate) struct Select {
    pub state: Shared,
    pub view: gpui::WeakEntity<ChatView>,
    /// The code block whose Copy button was pressed a moment ago, by its element id.
    pub copied: Option<String>,
    /// The pictures of files on the server, by path.
    pub images: Images,
}

/// A picture of a file on the server that a reply shows.
pub(crate) enum ServerImage {
    Loading,
    Ready(Arc<gpui::RenderImage>),
    /// The reason the server gave for not sending it, or that it is not a picture.
    Failed(String),
}

pub(crate) type Images = Rc<std::cell::RefCell<std::collections::HashMap<String, ServerImage>>>;

thread_local! {
    /// The scroll position of each wide table and code block, by element id. A handle that outlives the frame keeps the position
    /// between redraws, and a test reads it.
    static SCROLLS: std::cell::RefCell<std::collections::HashMap<String, gpui::ScrollHandle>> = Default::default();
}

/// The scroll handle of the table or code block with element id `key`.
pub(crate) fn scroll_handle(key: &str) -> gpui::ScrollHandle {
    SCROLLS.with(|all| all.borrow_mut().entry(key.to_string()).or_default().clone())
}

/// Shift with a vertical wheel over a wide block moves it sideways on every system. macOS swaps the axes for a mouse wheel
/// itself, but not for a trackpad, and Windows and Linux never do. The chat does not scroll for that event.
fn shift_scrolls_sideways(handle: gpui::ScrollHandle) -> impl Fn(&gpui::ScrollEvent, &mut Window, &mut gpui::App) + 'static {
    move |event, window, cx| {
        let delta = event.delta.pixel_delta(window.line_height());
        if !event.modifiers.shift || delta.y.is_zero() || !delta.x.is_zero() {
            return;
        }
        let max = handle.max_offset().x;
        if max.is_zero() {
            return;
        }
        let at = handle.offset();
        let x = (at.x + delta.y).clamp(-max, px(0.0));
        handle.set_offset(gpui::point(x, at.y));
        window.refresh();
        cx.stop_propagation();
    }
}

/// The colour a selection is painted in over the text of a reply.
pub(crate) fn selection_colour() -> Hsla {
    Hsla::from(rgb(ui::palette().accent)).opacity(0.35)
}

/// The size of headings.
#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) enum Headings {
    /// Levels 1 and 2 are larger than the text, in the Mac's ratio (17, 15.5 and 13.5 at its 13.5 base).
    Scaled,
    /// Every level has this size, as the Timeline's section names do.
    Flat(f32),
    /// Level 1 has this size and the other levels follow the Mac's ratio.
    FirstLevel(f32),
}

/// How a run of blocks is drawn.
#[derive(Debug, Clone, Copy)]
pub(crate) struct Look {
    /// The size of body text.
    pub base: f32,
    pub headings: Headings,
}

impl Look {
    pub(crate) const CHAT: Look = Look { base: 13.0, headings: Headings::Scaled };

    fn heading_px(&self, level: u8) -> f32 {
        let scaled = |ratio: f32| self.base * ratio / 13.5;
        match (self.headings, level) {
            (Headings::Flat(px), _) => px,
            (Headings::FirstLevel(px), 1) => px,
            (_, 1) => scaled(17.0),
            (_, 2) => scaled(15.5),
            (_, _) => scaled(14.0),
        }
    }
}

fn text_colour() -> Hsla {
    Hsla::from(rgb(ui::palette().text))
}

fn muted_colour() -> Hsla {
    Hsla::from(rgb(ui::palette().muted))
}

/// The text colour at a fraction, for the fills and lines of cards.
fn tint(alpha: f32) -> Hsla {
    text_colour().opacity(alpha)
}

/// Text in runs: plain, bold, italic, code, struck through and links, laid out and wrapped as one piece. The ranges are the
/// bytes of each link with its address.
pub(crate) fn styled_links(spans: &[Span], base: &Font, colour: Hsla, weight: Option<FontWeight>) -> (StyledText, SharedString, Vec<(Range<usize>, String)>) {
    let p = ui::palette();
    let mut text = String::new();
    let mut runs = Vec::new();
    let mut links: Vec<(Range<usize>, String)> = Vec::new();
    for span in spans {
        if span.text.is_empty() {
            continue;
        }
        let mut font = base.clone();
        let mut background = None;
        if span.style.bold {
            font.weight = FontWeight::BOLD;
        } else if let Some(weight) = weight {
            font.weight = weight;
        }
        if span.style.italic {
            font.style = gpui::FontStyle::Italic;
        }
        if span.style.code {
            font.family = MONO.into();
            background = Some(Hsla::from(ui::field_fill()));
        }
        let start = text.len();
        text.push_str(&span.text);
        if let Some(url) = &span.style.link {
            links.push((start..text.len(), url.clone()));
        }
        let run_colour = if span.style.link.is_some() { Hsla::from(rgb(p.accent)) } else { colour };
        runs.push(TextRun {
            len: span.text.len(),
            font,
            color: run_colour,
            background_color: background,
            underline: None,
            strikethrough: span.style.strike.then_some(StrikethroughStyle { thickness: px(1.0), color: Some(run_colour) }),
        });
    }
    let plain = SharedString::from(text);
    (StyledText::new(plain.clone()).with_runs(runs), plain, links)
}

/// Text in runs, without the links' addresses.
pub(crate) fn styled(spans: &[Span], base: &Font, colour: Hsla, force_bold: bool) -> StyledText {
    styled_links(spans, base, colour, force_bold.then_some(FontWeight::BOLD)).0
}

/// The spans as an element. With `clickable`, a link opens in the browser and the pointer over it is a hand.
pub(crate) fn text_element(id: String, spans: &[Span], base: &Font, colour: Hsla, weight: Option<FontWeight>, clickable: bool) -> AnyElement {
    let (text, _, links) = styled_links(spans, base, colour, weight);
    if !clickable || links.is_empty() {
        return text.into_any_element();
    }
    let (ranges, urls): (Vec<_>, Vec<_>) = links.into_iter().unzip();
    InteractiveText::new(id, text)
        .on_click(ranges, move |ix, _, _| crate::tasks_view::open_in_browser(&urls[ix]))
        .into_any_element()
}

struct Ctx {
    base: Font,
    look: Look,
    /// The selection state and the message id, when the text can be selected.
    select: Option<(Select, Arc<str>)>,
}

impl Ctx {
    /// A piece of text: selectable with its path in the message, or an `InteractiveText` where nothing can be selected.
    fn piece(&self, id: String, spans: &[Span], colour: Hsla, weight: Option<FontWeight>, path: &[u32], kind: PieceKind) -> AnyElement {
        let Some((select, message)) = &self.select else {
            return text_element(id, spans, &self.base, colour, weight, true);
        };
        let (text, plain, links) = styled_links(spans, &self.base, colour, weight);
        SelectableText::new(id, text, plain, Rc::new(links), PieceKey::new(message.clone(), path), kind, select.state.clone(), selection_colour()).into_any_element()
    }
}

fn at(path: &[u32], ix: usize) -> Vec<u32> {
    let mut next = path.to_vec();
    next.push(ix as u32);
    next
}

/// The blocks of a reply. `ids` names the message, so each link has an id no other text in the window has.
pub(crate) fn blocks_view(blocks: &[Block], window: &Window, ids: &str) -> gpui::Div {
    blocks_view_sized(blocks, window, ids, Look::CHAT)
}

/// The blocks with a look of the caller's choosing: the Timeline's section names are as small as its text.
pub(crate) fn blocks_view_sized(blocks: &[Block], window: &Window, ids: &str, look: Look) -> gpui::Div {
    let ctx = Ctx { base: window.text_style().font(), look, select: None };
    render(blocks, &ctx, text_colour(), ids, &[])
}

/// The blocks of the message `message`, with text that can be selected and a Copy button on each code block.
pub(crate) fn blocks_view_selectable(blocks: &[Block], window: &Window, ids: &str, select: &Select, message: &str) -> gpui::Div {
    let ctx = Ctx { base: window.text_style().font(), look: Look::CHAT, select: Some((select.clone(), message.into())) };
    render(blocks, &ctx, text_colour(), ids, &[])
}

fn render(blocks: &[Block], ctx: &Ctx, colour: Hsla, scope: &str, path: &[u32]) -> gpui::Div {
    let size = ctx.look.base;
    let mut col = div().flex().flex_col().gap(px(8.0)).min_w_0();
    for (ix, block) in blocks.iter().enumerate() {
        let id = format!("{scope}-b{ix}");
        let here = at(path, ix);
        col = match block {
            Block::Paragraph(spans) => col.child(
                div()
                    .text_size(crate::ui::tpx(size))
                    .whitespace_normal()
                    .child(ctx.piece(id, spans, colour, None, &here, PieceKind::Text)),
            ),
            Block::Heading { level, spans } => {
                let weight = if *level <= 2 || matches!(ctx.look.headings, Headings::Flat(_)) { FontWeight::BOLD } else { FontWeight::SEMIBOLD };
                col.child(
                    div()
                        .text_size(crate::ui::tpx(ctx.look.heading_px(*level)))
                        .whitespace_normal()
                        .child(ctx.piece(id, spans, colour, Some(weight), &here, PieceKind::Text)),
                )
            }
            Block::List(items) => col.child(list(items, ctx, colour, &id, &here)),
            Block::Quote(inner) => col.child(
                div()
                    .flex()
                    .gap(px(8.0))
                    .child(div().flex_none().w(px(3.0)).rounded(px(1.5)).bg(muted_colour().opacity(0.4)))
                    .child(div().flex_1().min_w_0().child(render(inner, ctx, muted_colour(), &id, &here))),
            ),
            Block::Code { language, text } => col.child(code_block(language.as_deref(), text, ctx, colour, &id, &here)),
            Block::Table { header, rows } => col.child(table(header, rows, ctx, colour, &id, &here)),
            Block::Rule => col.child(div().flex_none().w_full().h(px(1.0)).my(px(2.0)).bg(tint(0.12))),
            Block::Image { alt, path } => col.child(server_image(ctx, alt, path, size)),
            // The chat draws its own button for this (see `ConnectApp`). Elsewhere it reads as its label.
            Block::Connect { label, .. } => {
                let spans = [Span { text: label.clone(), style: ironpet_shell_core::transcript::Style::plain() }];
                col.child(div().text_size(crate::ui::tpx(size)).whitespace_normal().child(ctx.piece(id, &spans, colour, None, &here, PieceKind::Text)))
            }
        };
    }
    col
}

/// The largest a picture of a reply is drawn, in points.
const PICTURE_MAX: (f32, f32) = (320.0, 240.0);

/// A picture of a file on the server: the picture, "Loading", or the reason the server did not send it. Without a chat to ask (the
/// Timeline), the description.
fn server_image(ctx: &Ctx, alt: &str, path: &str, size: f32) -> gpui::Div {
    let line = |text: String, colour: Hsla| div().text_size(crate::ui::tpx(size)).whitespace_normal().text_color(colour).child(SharedString::from(text));
    let Some((select, _)) = &ctx.select else { return line(alt.to_string(), muted_colour()) };
    match select.images.borrow().get(path) {
        Some(ServerImage::Ready(picture)) => {
            let real = picture.size(0);
            let (w, h) = (i32::from(real.width).max(1) as f32, i32::from(real.height).max(1) as f32);
            let scale = (PICTURE_MAX.0 / w).min(PICTURE_MAX.1 / h).min(0.5_f32.max(48.0 / w.max(h)));
            div().child(gpui::img(picture.clone()).w(px(w * scale)).h(px(h * scale)).rounded(px(10.0)))
        }
        Some(ServerImage::Failed(reason)) => {
            let name = path.rsplit(['/', '\\']).next().unwrap_or(path);
            line(format!("{name}: {reason}"), Hsla::from(rgb(ui::palette().bad)))
        }
        _ => line(format!("Loading {alt}\u{2026}"), muted_colour()),
    }
}

/// Items with a marker column, so a wrapped line starts under the text and not under the marker.
fn list(items: &[ListItem], ctx: &Ctx, colour: Hsla, scope: &str, path: &[u32]) -> gpui::Div {
    let p = ui::palette();
    let size = ctx.look.base;
    let mut col = div().flex().flex_col().gap(px(4.0)).min_w_0();
    for (ix, item) in items.iter().enumerate() {
        let marker = match item.marker {
            Marker::Task(done) => div()
                .flex_none()
                .min_w(px(10.0))
                .pt(px(2.0))
                .child(
                    div()
                        .size(px(size - 1.5))
                        .flex()
                        .items_center()
                        .justify_center()
                        .rounded(px(3.0))
                        .border_1()
                        .border_color(if done { Hsla::from(rgb(p.accent)) } else { muted_colour() })
                        .when(done, |d| d.bg(rgb(p.accent)).text_color(rgb(p.on_accent)).text_size(crate::ui::tpx(size - 4.0)).child("\u{2713}")),
                ),
            Marker::Number(n) => div()
                .flex_none()
                .min_w(px(18.0))
                .font_family(MONO)
                .text_color(muted_colour())
                .child(SharedString::from(format!("{n}."))),
            Marker::Bullet => div()
                .flex_none()
                .min_w(px(10.0))
                .text_color(muted_colour())
                .child(if item.indent == 0 { "\u{2022}" } else { "\u{25e6}" }),
        };
        col = col.child(
            div()
                .flex()
                .gap(px(6.0))
                .pl(px(14.0 * item.indent as f32))
                .text_size(crate::ui::tpx(size))
                .child(marker)
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .whitespace_normal()
                        .child(ctx.piece(
                            format!("{scope}-i{ix}"),
                            &item.spans,
                            colour,
                            None,
                            &at(path, ix),
                            PieceKind::ListItem {
                                indent: item.indent.min(255) as u8,
                                marker: match item.marker {
                                    Marker::Bullet => "- ".to_string(),
                                    Marker::Number(n) => format!("{n}. "),
                                    Marker::Task(true) => "- [x] ".to_string(),
                                    Marker::Task(false) => "- [ ] ".to_string(),
                                },
                            },
                        )),
                ),
        );
    }
    col
}

fn code_block(language: Option<&str>, text: &str, ctx: &Ctx, colour: Hsla, scope: &str, path: &[u32]) -> gpui::Div {
    let mut mono = ctx.base.clone();
    mono.family = MONO.into();
    let spans = [Span::new(text, ironpet_shell_core::transcript::Style::plain())];
    div()
        .flex()
        .flex_col()
        .min_w_0()
        .rounded(px(8.0))
        .bg(tint(0.06))
        .border_1()
        .border_color(tint(0.08))
        .child(
            div()
                .flex()
                .items_center()
                .justify_between()
                .px(px(10.0))
                .pt(px(6.0))
                .text_size(crate::ui::tpx(10.5))
                .font_weight(FontWeight::MEDIUM)
                .text_color(muted_colour())
                .child(SharedString::from(language.unwrap_or("code").to_string()))
                .children(ctx.select.as_ref().map(|(select, _)| copy_button(scope, text, select))),
        )
        .child(
            div()
                .id(SharedString::from(format!("{scope}-code")))
                .track_scroll(&scroll_handle(&format!("{scope}-code")))
                .on_scroll(shift_scrolls_sideways(scroll_handle(&format!("{scope}-code"))))
                .restrict_scroll_to_axis()
                .flex()
                .overflow_x_scroll()
                .px(px(10.0))
                .pt(px(4.0))
                .pb(px(9.0))
                .text_size(crate::ui::tpx(12.0))
                .whitespace_nowrap()
                .child(div().flex_none().child(match &ctx.select {
                    Some((select, message)) => {
                        let (styled, plain, links) = styled_links(&spans, &mono, colour, None);
                        SelectableText::new(
                            SharedString::from(format!("{scope}-text")),
                            styled,
                            plain,
                            Rc::new(links),
                            PieceKey::new(message.clone(), path),
                            PieceKind::Code,
                            select.state.clone(),
                            selection_colour(),
                        )
                        .into_any_element()
                    }
                    None => styled(&spans, &mono, colour, false).into_any_element(),
                })),
        )
}

/// "Copy" with the copy icon, or "Copied" with a check for a moment after a press. A press writes the code, without its fence and
/// language, to the clipboard.
fn copy_button(scope: &str, code: &str, select: &Select) -> gpui::Stateful<gpui::Div> {
    let copied = select.copied.as_deref() == Some(scope);
    let (view, key, code) = (select.view.clone(), scope.to_string(), code.to_string());
    div()
        .id(SharedString::from(format!("{scope}-copy")))
        .debug_selector(|| "code-copy".to_string())
        .flex()
        .items_center()
        .gap(px(4.0))
        .cursor_pointer()
        .child(gpui::svg().path(if copied { "icons/check.svg" } else { "icons/copy.svg" }).size(px(10.5)).flex_none().text_color(muted_colour()))
        .child(if copied { "Copied" } else { "Copy" })
        .on_click(move |_, _, cx| {
            cx.write_to_clipboard(ClipboardItem::new_string(code.clone()));
            let key = key.clone();
            let _ = view.update(cx, |this, cx| this.code_copied(key, cx));
        })
}

/// A grid made of columns, each a column of one-line cells, so every row has one height and the columns line up. The column gap
/// is padding inside the cells, so the line under the header is one line.
fn table(header: &[Vec<Span>], rows: &[Vec<Vec<Span>>], ctx: &Ctx, colour: Hsla, scope: &str, path: &[u32]) -> gpui::Stateful<gpui::Div> {
    let size = ctx.look.base;
    let mut columns = div().flex().flex_none();
    for column in 0..header.len() {
        let last = column + 1 == header.len();
        // The columns are drawn one after the other, so the path (row, then column) is what puts the cells in reading order.
        let cell = |spans: &[Span], id: String, weight: Option<FontWeight>, row: usize| {
            div()
                .flex_none()
                .whitespace_nowrap()
                .py(px(3.0))
                .when(!last, |d| d.pr(px(16.0)))
                .min_h(px(size * 1.4 + 6.0))
                .child(ctx.piece(id, spans, colour, weight, &[path, &[row as u32, column as u32]].concat(), PieceKind::Cell { row: row as u32, column: column as u32 }))
        };
        let mut col = div()
            .flex()
            .flex_col()
            .flex_none()
            .child(cell(&header[column], format!("{scope}-h{column}"), Some(FontWeight::SEMIBOLD), 0).border_b_1().border_color(tint(0.12)));
        for (r, row) in rows.iter().enumerate() {
            col = col.child(cell(row.get(column).map(Vec::as_slice).unwrap_or(&[]), format!("{scope}-c{r}-{column}"), None, r + 1));
        }
        columns = columns.child(col);
    }
    div()
        .id(SharedString::from(format!("{scope}-table")))
        .track_scroll(&scroll_handle(&format!("{scope}-table")))
        .on_scroll(shift_scrolls_sideways(scroll_handle(&format!("{scope}-table"))))
        .restrict_scroll_to_axis()
        // Flex, not block: a block child stretches to the frame, so the scroll range was 0 and a wide table was cut off.
        .flex()
        .overflow_x_scroll()
        .min_w_0()
        .max_w_full()
        .p(px(10.0))
        .rounded(px(8.0))
        .bg(tint(0.04))
        .border_1()
        .border_color(tint(0.08))
        .text_size(crate::ui::tpx(size))
        .child(columns)
}
