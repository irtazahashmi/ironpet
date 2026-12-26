//! Draws the blocks of a reply: text with links, quotes, lists, tables, rules and code. Sizes and colours follow the Mac's
//! `MarkdownText` and `MarkdownView`. A link is an `InteractiveText` range, so GPUI shows the pointing hand over it and a click
//! opens the address in the browser.

use std::ops::Range;

use gpui::{div, prelude::*, px, rgb, AnyElement, Font, FontWeight, Hsla, InteractiveText, SharedString, StrikethroughStyle, StyledText, TextRun, Window};
use ironpet_shell_core::transcript::{Block, ListItem, Marker, Span};

use super::MONO;
use crate::ui;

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
pub(crate) fn styled_links(spans: &[Span], base: &Font, colour: Hsla, weight: Option<FontWeight>) -> (StyledText, Vec<(Range<usize>, String)>) {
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
    (StyledText::new(text).with_runs(runs), links)
}

/// Text in runs, without the links' addresses.
pub(crate) fn styled(spans: &[Span], base: &Font, colour: Hsla, force_bold: bool) -> StyledText {
    styled_links(spans, base, colour, force_bold.then_some(FontWeight::BOLD)).0
}

/// The spans as an element. With `clickable`, a link opens in the browser and the pointer over it is a hand.
pub(crate) fn text_element(id: String, spans: &[Span], base: &Font, colour: Hsla, weight: Option<FontWeight>, clickable: bool) -> AnyElement {
    let (text, links) = styled_links(spans, base, colour, weight);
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
}

/// The blocks of a reply. `ids` names the message, so each link has an id no other text in the window has.
pub(crate) fn blocks_view(blocks: &[Block], window: &Window, ids: &str) -> gpui::Div {
    blocks_view_sized(blocks, window, ids, Look::CHAT)
}

/// The blocks with a look of the caller's choosing: the Timeline's section names are as small as its text.
pub(crate) fn blocks_view_sized(blocks: &[Block], window: &Window, ids: &str, look: Look) -> gpui::Div {
    let ctx = Ctx { base: window.text_style().font(), look };
    render(blocks, &ctx, text_colour(), ids)
}

fn render(blocks: &[Block], ctx: &Ctx, colour: Hsla, scope: &str) -> gpui::Div {
    let size = ctx.look.base;
    let mut col = div().flex().flex_col().gap(px(8.0)).min_w_0();
    for (ix, block) in blocks.iter().enumerate() {
        let id = format!("{scope}-b{ix}");
        col = match block {
            Block::Paragraph(spans) => col.child(
                div()
                    .text_size(px(size))
                    .whitespace_normal()
                    .child(text_element(id, spans, &ctx.base, colour, None, true)),
            ),
            Block::Heading { level, spans } => {
                let weight = if *level <= 2 || matches!(ctx.look.headings, Headings::Flat(_)) { FontWeight::BOLD } else { FontWeight::SEMIBOLD };
                col.child(
                    div()
                        .text_size(px(ctx.look.heading_px(*level)))
                        .whitespace_normal()
                        .child(text_element(id, spans, &ctx.base, colour, Some(weight), true)),
                )
            }
            Block::List(items) => col.child(list(items, ctx, colour, &id)),
            Block::Quote(inner) => col.child(
                div()
                    .flex()
                    .gap(px(8.0))
                    .child(div().flex_none().w(px(3.0)).rounded(px(1.5)).bg(muted_colour().opacity(0.4)))
                    .child(div().flex_1().min_w_0().child(render(inner, ctx, muted_colour(), &id))),
            ),
            Block::Code { language, text } => col.child(code_block(language.as_deref(), text, ctx, colour, &id)),
            Block::Table { header, rows } => col.child(table(header, rows, ctx, colour, &id)),
            Block::Rule => col.child(div().flex_none().w_full().h(px(1.0)).my(px(2.0)).bg(tint(0.12))),
        };
    }
    col
}

/// Items with a marker column, so a wrapped line starts under the text and not under the marker.
fn list(items: &[ListItem], ctx: &Ctx, colour: Hsla, scope: &str) -> gpui::Div {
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
                        .when(done, |d| d.bg(rgb(p.accent)).text_color(rgb(p.on_accent)).text_size(px(size - 4.0)).child("\u{2713}")),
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
                .text_size(px(size))
                .child(marker)
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .whitespace_normal()
                        .child(text_element(format!("{scope}-i{ix}"), &item.spans, &ctx.base, colour, None, true)),
                ),
        );
    }
    col
}

fn code_block(language: Option<&str>, text: &str, ctx: &Ctx, colour: Hsla, scope: &str) -> gpui::Div {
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
                .px(px(10.0))
                .pt(px(6.0))
                .text_size(px(10.5))
                .font_weight(FontWeight::MEDIUM)
                .text_color(muted_colour())
                .child(SharedString::from(language.unwrap_or("code").to_string())),
        )
        .child(
            div()
                .id(SharedString::from(format!("{scope}-code")))
                .overflow_x_scroll()
                .px(px(10.0))
                .pt(px(4.0))
                .pb(px(9.0))
                .text_size(px(12.0))
                .whitespace_nowrap()
                .child(styled(&spans, &mono, colour, false)),
        )
}

/// A grid made of columns, each a column of one-line cells, so every row has one height and the columns line up. The column gap
/// is padding inside the cells, so the line under the header is one line.
fn table(header: &[Vec<Span>], rows: &[Vec<Vec<Span>>], ctx: &Ctx, colour: Hsla, scope: &str) -> gpui::Stateful<gpui::Div> {
    let size = ctx.look.base;
    let mut columns = div().flex().flex_none();
    for column in 0..header.len() {
        let last = column + 1 == header.len();
        let cell = |spans: &[Span], id: String, weight: Option<FontWeight>| {
            div()
                .flex_none()
                .whitespace_nowrap()
                .py(px(3.0))
                .when(!last, |d| d.pr(px(16.0)))
                .min_h(px(size * 1.4 + 6.0))
                .child(text_element(id, spans, &ctx.base, colour, weight, true))
        };
        let mut col = div()
            .flex()
            .flex_col()
            .flex_none()
            .child(cell(&header[column], format!("{scope}-h{column}"), Some(FontWeight::SEMIBOLD)).border_b_1().border_color(tint(0.12)));
        for (r, row) in rows.iter().enumerate() {
            col = col.child(cell(row.get(column).map(Vec::as_slice).unwrap_or(&[]), format!("{scope}-c{r}-{column}"), None));
        }
        columns = columns.child(col);
    }
    div()
        .id(SharedString::from(format!("{scope}-table")))
        .overflow_x_scroll()
        .min_w_0()
        .max_w_full()
        .p(px(10.0))
        .rounded(px(8.0))
        .bg(tint(0.04))
        .border_1()
        .border_color(tint(0.08))
        .text_size(px(size))
        .child(columns)
}
