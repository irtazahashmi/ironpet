//! The small pieces every first-run step draws: the pet's avatar and bubbles, grey pills, cards, badges and the notes under a card.
//! Colours come from the palette in `ui.rs`. The Mac draws a bubble or card one step lighter than the window in the dark theme and one
//! step darker in the light theme.

use std::sync::Arc;

use gpui::{
    div, img, prelude::*, px, rgb, rgba, svg, AnyElement, Div, FontWeight, Hsla, Rgba, SharedString, Stateful, StyledText,
    TextRun, Window,
};
use gpui::RenderImage;
use ironpet_shell_core::theme::Mode;

use crate::ui;

/// The column the steps sit in: the avatar, the gap and the content.
pub const COLUMN: f32 = 700.0;
pub const AVATAR: f32 = 30.0;
/// The content starts here, under the bubbles' text.
pub const INDENT: f32 = 40.0;
pub const CONTENT: f32 = COLUMN - INDENT;
/// The widest a bubble grows.
pub const BUBBLE_MAX: f32 = 560.0;

pub type Sprite = Option<Arc<RenderImage>>;

fn dark() -> bool {
    ui::mode() == Mode::Dark
}

/// The fill of a bubble, a card and a grey field.
pub fn card_bg() -> Rgba {
    rgb(if dark() { 0x3b3b3b } else { 0xe2e2e2 })
}

/// A text field on a card, in the neutral grey of the steps.
pub fn neutral_field(input: gpui::Entity<crate::text_input::TextInput>) -> Div {
    div()
        .flex_1()
        .min_w(px(0.0))
        .px_3()
        .py_1p5()
        .rounded_md()
        .bg(rgb(if dark() { 0x474747 } else { 0xf6f6f6 }))
        .text_size(crate::ui::tpx(12.0))
        .text_color(rgb(ui::palette().text))
        .child(input)
}

/// The window behind the steps: the Mac's neutral grey, with no tint of the app's blue-grey palette.
pub fn window_bg() -> Rgba {
    rgb(if dark() { 0x323232 } else { 0xececec })
}

/// The fill of a card that is chosen.
pub fn selected_bg() -> Rgba {
    rgb(if dark() { 0x2a3c58 } else { 0xcfdced })
}

/// The text colour with an opacity, for the dim lines.
pub fn faint(alpha: u8) -> Rgba {
    rgba((ui::palette().text << 8) | u32::from(alpha))
}

pub fn dim_text() -> Rgba {
    rgb(ui::palette().muted)
}

fn colour(c: Rgba) -> Hsla {
    Hsla::from(c)
}

/// A round pet picture: the sprite's first frame, or the paw when there is none.
pub fn avatar(sprite: &Sprite, size: f32, ring: bool) -> Div {
    let p = ui::palette();
    let inner = match sprite {
        Some(frame) => div().size(px(size * 0.8)).child(img(frame.clone()).size(px(size * 0.8))),
        None => div().child(svg().path("icons/paw.svg").size(px(if size > 60.0 { 16.0 } else { size * 0.42 })).text_color(rgb(p.muted))),
    };
    div()
        .flex_none()
        .size(px(size))
        .rounded_full()
        .flex()
        .items_center()
        .justify_center()
        .bg(card_bg())
        .when(ring, |d| d.border_2().border_color(rgba((p.accent << 8) | 0x99)))
        .child(inner)
}

/// One line of the pet's speech: a rounded bubble, with the avatar at its left when `first` is set.
pub fn pet_row(sprite: &Sprite, first: bool, bubble: impl IntoElement) -> Div {
    div()
        .w_full()
        .flex()
        .items_center()
        .gap(px(INDENT - AVATAR))
        .child(if first {
            avatar(sprite, AVATAR, true)
        } else {
            div().flex_none().size(px(AVATAR))
        })
        .child(bubble)
}

pub fn bubble(text: impl Into<SharedString>) -> Div {
    div()
        .max_w(px(BUBBLE_MAX))
        .px(px(13.0))
        .py(px(8.0))
        .rounded(px(16.0))
        .bg(card_bg())
        .text_size(crate::ui::tpx(14.0))
        .line_height(crate::ui::tpx(19.0))
        .whitespace_normal()
        .child(text.into())
}

/// A bubble with some words in bold, such as the pet's name. Each segment is its text and whether it is bold.
pub fn bubble_rich(window: &Window, segments: &[(&str, bool)]) -> Div {
    let base = window.text_style().font();
    let text_colour = colour(rgb(ui::palette().text));
    let mut text = String::new();
    let mut runs = Vec::new();
    for (part, bold) in segments {
        let mut font = base.clone();
        if *bold {
            font.weight = FontWeight::BOLD;
        }
        text.push_str(part);
        runs.push(TextRun {
            len: part.len(),
            font,
            color: text_colour,
            background_color: None,
            underline: None,
            strikethrough: None,
        });
    }
    div()
        .max_w(px(BUBBLE_MAX))
        .px(px(13.0))
        .py(px(8.0))
        .rounded(px(16.0))
        .bg(card_bg())
        .text_size(crate::ui::tpx(14.0))
        .line_height(crate::ui::tpx(19.0))
        .child(StyledText::new(text).with_runs(runs))
}

/// What the person said, on the right.
pub fn user_bubble(text: impl Into<SharedString>) -> Div {
    let p = ui::palette();
    div().w_full().flex().justify_end().child(
        div()
            .max_w(px(BUBBLE_MAX))
            .px(px(13.0))
            .py(px(8.0))
            .rounded(px(16.0))
            .bg(rgb(0x0a7aff))
            .text_color(rgb(p.on_accent))
            .text_size(crate::ui::tpx(14.0))
            .line_height(crate::ui::tpx(19.0))
            .whitespace_normal()
            .child(text.into()),
    )
}

/// A grey rounded button. The caller gives it an `on_click`, or draws it faint with `enabled` false.
pub fn grey_button(id: impl Into<gpui::ElementId>, label: impl Into<SharedString>, enabled: bool) -> Stateful<Div> {
    let p = ui::palette();
    let b = div()
        .id(id)
        .flex_none()
        .h(px(22.0))
        .px(px(9.0))
        .flex()
        .items_center()
        .gap_1()
        .rounded(px(6.0))
        .text_size(crate::ui::tpx(12.5))
        .when(dark(), |d| d.bg(rgb(0x5d616c)).text_color(rgb(0xffffff)))
        .when(!dark(), |d| d.bg(rgb(0xffffff)).border_1().border_color(rgb(0xd4d4d8)).text_color(rgb(p.text)))
        .child(label.into());
    if enabled {
        b.cursor_pointer()
    } else {
        b.opacity(0.4).cursor_default()
    }
}

/// A button with an icon before its label, such as Skip.
pub fn grey_button_icon(id: impl Into<gpui::ElementId>, icon: &'static str, label: impl Into<SharedString>, enabled: bool) -> Stateful<Div> {
    let p = ui::palette();
    let tint = if dark() { 0xffffff } else { p.text };
    grey_button(id, "", enabled).child(svg().path(icon).size(px(11.0)).text_color(rgb(tint))).child(label.into())
}

/// A blue text link.
pub fn link(id: impl Into<gpui::ElementId>, label: impl Into<SharedString>) -> Stateful<Div> {
    div()
        .id(id)
        .flex_none()
        .text_size(crate::ui::tpx(12.5))
        .text_color(rgb(if dark() { 0x4aa3ff } else { 0x0a6cf0 }))
        .cursor_pointer()
        .child(label.into())
}

/// A card: a rounded fill.
pub fn card() -> Div {
    div().rounded(px(12.0)).bg(card_bg())
}

/// A rounded square with a glyph, the stand-in for an app's icon.
pub fn icon_tile(size: f32, fill: u32, icon: &'static str) -> Div {
    div()
        .flex_none()
        .size(px(size))
        .rounded(px(size * 0.24))
        .bg(rgb(fill))
        .flex()
        .items_center()
        .justify_center()
        .child(svg().path(icon).size(px(size * 0.55)).text_color(rgb(0xffffff)))
}

/// A rounded square with one letter, for an app that has no glyph here.
pub fn letter_tile(size: f32, fill: u32, letter: impl Into<SharedString>) -> Div {
    div()
        .flex_none()
        .size(px(size))
        .rounded(px(size * 0.24))
        .bg(rgb(fill))
        .flex()
        .items_center()
        .justify_center()
        .text_size(crate::ui::tpx(size * 0.5))
        .font_weight(FontWeight::BOLD)
        .text_color(rgb(0xffffff))
        .child(letter.into())
}

/// An agent's tile: its own mark in white on its colour, the sparkle on the built-in agent, or the first letter of its name.
pub fn agent_tile(id: &str, name: &str, size: f32) -> Div {
    let (fill, icon): (u32, Option<&'static str>) = match id {
        "claude" => (0xd97857, Some("icons/agent-claude.svg")),
        "codex" => (0x121214, Some("icons/agent-codex.svg")),
        "cursor" => (0x121214, Some("icons/agent-cursor.svg")),
        "gemini" => (0x5c4d8c, Some("icons/agent-gemini.svg")),
        "builtin" => (0x6a5cf0, Some("icons/sparkle.svg")),
        _ => (0x808085, None),
    };
    match icon {
        Some(icon) => icon_tile(size, fill, icon),
        None => letter_tile(size, fill, name.chars().next().map(String::from).unwrap_or_default()),
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Tone {
    Good,
    Info,
    Quiet,
}

/// A small rounded label beside a name: "Detected", "Private", "Not installed".
pub fn badge(text: impl Into<SharedString>, tone: Tone) -> Div {
    let (fill, ink) = match (tone, dark()) {
        (Tone::Good, true) => (0x1f4a30, 0x4cd47a),
        (Tone::Good, false) => (0xc9efd6, 0x1c7a3e),
        (Tone::Info, true) => (0x1d3a63, 0x4aa3ff),
        (Tone::Info, false) => (0xcbe0fa, 0x0a5fd0),
        (Tone::Quiet, true) => (0x4a4d56, 0xb0b3bc),
        (Tone::Quiet, false) => (0xd0d2d8, 0x5c6470),
    };
    div()
        .flex_none()
        .px(px(6.0))
        .h(px(16.0))
        .flex()
        .items_center()
        .rounded_full()
        .bg(rgb(fill))
        .text_size(crate::ui::tpx(10.5))
        .font_weight(FontWeight::MEDIUM)
        .text_color(rgb(ink))
        .child(text.into())
}

/// A small heading over a group of cards, such as "On this PC".
pub fn group_label(text: impl Into<SharedString>) -> Div {
    div().text_size(crate::ui::tpx(12.0)).text_color(dim_text()).pt(px(2.0)).child(text.into())
}

/// The icon at the start of a note.
pub enum NoteIcon {
    Info,
    Lock,
    Warn,
    Wait,
}

/// A line of small text with an icon, under a card.
pub fn note(icon: NoteIcon, text: impl Into<SharedString>) -> Div {
    let p = ui::palette();
    let glyph: AnyElement = match icon {
        NoteIcon::Info => info_dot(p.muted).into_any_element(),
        NoteIcon::Lock => svg().path("icons/dash-lock.svg").size(px(12.0)).text_color(rgb(p.muted)).into_any_element(),
        NoteIcon::Warn => div()
            .flex_none()
            .size(px(13.0))
            .rounded_full()
            .bg(rgb(0xff9f0a))
            .flex()
            .items_center()
            .justify_center()
            .text_size(crate::ui::tpx(9.0))
            .font_weight(FontWeight::BOLD)
            .text_color(rgb(0x000000))
            .child("!")
            .into_any_element(),
        NoteIcon::Wait => svg().path("icons/clock.svg").size(px(12.0)).text_color(rgb(p.muted)).into_any_element(),
    };
    div()
        .flex()
        .items_start()
        .gap(px(7.0))
        .text_size(crate::ui::tpx(11.5))
        .text_color(dim_text())
        .child(div().flex_none().mt(px(1.0)).child(glyph))
        .child(div().flex_1().min_w(px(0.0)).whitespace_normal().child(text.into()))
}

fn info_dot(ink: u32) -> Div {
    div()
        .flex_none()
        .size(px(13.0))
        .rounded_full()
        .border_1()
        .border_color(rgb(ink))
        .flex()
        .items_center()
        .justify_center()
        .text_size(crate::ui::tpx(8.5))
        .font_weight(FontWeight::BOLD)
        .text_color(rgb(ink))
        .child("i")
}

/// The round mark of a radio. `on` fills it with the accent.
pub fn radio(on: bool) -> Div {
    let p = ui::palette();
    div()
        .flex_none()
        .size(px(14.0))
        .rounded_full()
        .border_1()
        .border_color(if on { rgb(0x0a7aff) } else { dim_text() })
        .flex()
        .items_center()
        .justify_center()
        .when(on, |r| r.child(div().size(px(8.0)).rounded_full().bg(rgb(if on { 0x0a7aff } else { p.muted }))))
}

/// The pill at the right of an agent card: a radio and "Selected" or "Use this".
pub fn radio_pill(label: &'static str, on: bool) -> Div {
    div()
        .flex_none()
        .h(px(26.0))
        .px(px(10.0))
        .flex()
        .items_center()
        .gap(px(6.0))
        .rounded_full()
        .border_1()
        .border_color(if on { rgb(0x0a7aff) } else { faint(0x40) })
        .text_size(crate::ui::tpx(12.5))
        .child(radio(on))
        .child(label)
}

/// A square check in a rounded box, for a chip that can be one of several.
pub fn checkbox(on: bool) -> Div {
    let box_ = div()
        .flex_none()
        .size(px(13.0))
        .rounded(px(3.0))
        .flex()
        .items_center()
        .justify_center();
    if on {
        box_.bg(rgb(0x0a7aff)).child(svg().path("icons/check.svg").size(px(10.0)).text_color(rgb(0xffffff)))
    } else {
        box_.border_1().border_color(dim_text())
    }
}

/// A progress bar, `fraction` from 0 to 1.
pub fn bar(fraction: f64) -> Div {
    div()
        .w_full()
        .h(px(4.0))
        .rounded_full()
        .bg(faint(0x1f))
        .child(div().h_full().w(gpui::relative(fraction.clamp(0.0, 1.0) as f32)).rounded_full().bg(rgb(0x0a7aff)))
}

/// Puts a block under the bubbles' text, where the Mac starts its controls.
pub fn indent(child: impl IntoElement) -> Div {
    div().w_full().pl(px(INDENT)).child(child)
}

/// An answer choice of About you: a rounded pill with an optional check box, and a dashed edge for "Something else".
pub fn answer_chip(
    id: impl Into<gpui::ElementId>,
    label: impl Into<SharedString>,
    checked: Option<bool>,
    dashed: bool,
    prominent: bool,
) -> Stateful<Div> {
    let on = checked == Some(true) || prominent;
    let chip = div()
        .id(id)
        .flex()
        .items_center()
        .gap(px(7.0))
        .px(px(13.0))
        .py(px(6.0))
        .rounded_full()
        .bg(card_bg())
        .border_1()
        .border_color(if on { rgb(0x0a7aff) } else { faint(0x30) })
        .text_size(crate::ui::tpx(13.5))
        .cursor_pointer()
        .when_some(checked, |c, on| c.child(checkbox(on)))
        .when(dashed, |c| c.child(svg().path("icons/pencil.svg").size(px(11.0)).text_color(dim_text())))
        .child(label.into());
    if dashed {
        chip.border_dashed()
    } else {
        chip
    }
}

/// Whether the sheet file named `name` is the one of the pet with this id. A pet's id is the path of its sheet, so the file name ends it.
pub fn sheet_matches(pet_id: &str, name: &str) -> bool {
    !name.is_empty() && (pet_id == name || pet_id.ends_with(&format!("/{name}")))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_pets_sheet_is_the_file_that_ends_its_id() {
        assert!(sheet_matches("/Users/me/.ironpet/pets/fox.webp", "fox.webp"));
        assert!(sheet_matches("fox.webp", "fox.webp"));
        assert!(!sheet_matches("/Users/me/.ironpet/pets/redfox.webp", "fox.webp"));
        assert!(!sheet_matches("/a/b.webp", ""));
    }
}
