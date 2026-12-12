//! Colours and small pieces shared by the main window's screens. The palette follows the Mac app's dark theme.

use gpui::{div, prelude::*, px, rgb, Div, SharedString, Stateful};

pub const SIDEBAR_BG: u32 = 0x15171c;
pub const CONTENT_BG: u32 = 0x1b1d23;
pub const FIELD_BG: u32 = 0x2a2d36;
pub const HOVER_BG: u32 = 0x24272e;
pub const ACCENT: u32 = 0x0a6cf0;
pub const TEXT: u32 = 0xe0e0e0;
pub const MUTED: u32 = 0x9aa5b1;
pub const GOOD: u32 = 0x9ece6a;
pub const WARN: u32 = 0xe0af68;
pub const BAD: u32 = 0xf7768e;

pub fn heading(text: &'static str) -> Div {
    div()
        .text_sm()
        .font_weight(gpui::FontWeight::SEMIBOLD)
        .text_color(rgb(TEXT))
        .child(text)
}

pub fn muted(text: impl Into<SharedString>) -> Div {
    div().text_xs().text_color(rgb(MUTED)).child(text.into())
}

/// A rounded button. The caller gives it an id and an `on_click`.
pub fn button(
    id: impl Into<gpui::ElementId>,
    label: impl Into<SharedString>,
    colour: u32,
) -> Stateful<Div> {
    div()
        .id(id)
        .px_3()
        .py_1p5()
        .rounded_md()
        .bg(rgb(FIELD_BG))
        .text_sm()
        .text_color(rgb(colour))
        .cursor_pointer()
        .hover(|s| s.bg(rgb(0x343843)))
        .child(label.into())
}

/// A pill with a short word, such as an agent's state.
pub fn pill(text: impl Into<SharedString>, colour: u32) -> Div {
    div()
        .px_2()
        .h(px(20.0))
        .flex()
        .items_center()
        .rounded_full()
        .bg(rgb(FIELD_BG))
        .text_xs()
        .text_color(rgb(colour))
        .child(text.into())
}
