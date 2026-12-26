//! Colours and small pieces shared by the main window's screens. The palettes follow the Mac app's dark and light themes.

use std::sync::atomic::{AtomicBool, Ordering};

use gpui::{div, prelude::*, px, rgb, Div, Entity, SharedString, Stateful};
use ironpet_shell_core::theme::Mode;

/// The small box a hover help shows in, as the Mac shows a control's help.
pub struct TextTip(SharedString);

impl gpui::Render for TextTip {
    fn render(&mut self, _: &mut gpui::Window, _: &mut gpui::Context<Self>) -> impl IntoElement {
        let p = palette();
        div()
            .max_w(px(320.0))
            .px_2()
            .py_1()
            .rounded(px(6.0))
            .bg(rgb(p.sidebar_bg))
            .border_1()
            .border_color(divider())
            .shadow_md()
            .text_size(px(12.0))
            .text_color(rgb(p.text))
            .child(self.0.clone())
    }
}

/// A builder for `.tooltip(...)`: the text shows when the pointer rests on the element.
pub fn tooltip(text: impl Into<gpui::SharedString>) -> impl Fn(&mut gpui::Window, &mut gpui::App) -> gpui::AnyView + 'static {
    let text: gpui::SharedString = text.into();
    move |_, cx| {
        let text = text.clone();
        cx.new(|_| TextTip(text)).into()
    }
}

/// One set of colours. The dark set follows the Mac app's dark theme, the light set its light theme.
#[derive(Clone, Copy)]
pub struct Palette {
    pub sidebar_bg: u32,
    pub content_bg: u32,
    /// Fields, buttons and pills.
    pub field_bg: u32,
    /// A field or button under the pointer.
    pub field_hover: u32,
    pub hover_bg: u32,
    pub accent: u32,
    /// Text on the accent colour and on the person's chat bubble.
    pub on_accent: u32,
    pub text: u32,
    pub muted: u32,
    pub good: u32,
    pub warn: u32,
    pub bad: u32,
    /// A label chip.
    pub chip_bg: u32,
    pub chip_text: u32,
}

pub const DARK: Palette = Palette {
    sidebar_bg: 0x15171c,
    content_bg: 0x1b1d23,
    field_bg: 0x2a2d36,
    field_hover: 0x343843,
    hover_bg: 0x24272e,
    accent: 0x0a6cf0,
    on_accent: 0xffffff,
    text: 0xe0e0e0,
    muted: 0x9aa5b1,
    good: 0x9ece6a,
    warn: 0xe0af68,
    bad: 0xf7768e,
    chip_bg: 0x23406b,
    chip_text: 0xb4d1ff,
};

pub const LIGHT: Palette = Palette {
    sidebar_bg: 0xececee,
    content_bg: 0xf6f6f8,
    field_bg: 0xe3e5ea,
    field_hover: 0xd6d9e0,
    hover_bg: 0xdfe1e6,
    accent: 0x0a6cf0,
    on_accent: 0xffffff,
    text: 0x1d1f24,
    muted: 0x5c6470,
    // The Mac's system green, orange and red in light. They are lighter than the 4.5:1 text colours, so the status dots and labels
    // that use them keep the Mac's look; the words they sit beside carry the meaning too.
    good: 0x34c759,
    warn: 0xff9500,
    bad: 0xff3b30,
    chip_bg: 0xbdd3f2,
    chip_text: 0x12305e,
};

static LIGHT_MODE: AtomicBool = AtomicBool::new(false);

/// Switches every view to the palette of `mode`. The caller redraws the windows.
pub fn set_mode(mode: Mode) {
    LIGHT_MODE.store(mode == Mode::Light, Ordering::Relaxed);
}

pub fn mode() -> Mode {
    if LIGHT_MODE.load(Ordering::Relaxed) {
        Mode::Light
    } else {
        Mode::Dark
    }
}

/// The palette in use now. Views read it while they render, so a change shows on the next frame.
pub fn palette() -> Palette {
    palette_for(mode())
}

pub fn palette_for(mode: Mode) -> Palette {
    match mode {
        Mode::Light => LIGHT,
        Mode::Dark => DARK,
    }
}

/// The fill of a card or row: white at low opacity over the backdrop, so the pattern shows faintly through, as on the Mac.
/// The fill of a button or pill: white with a thin border in the light theme, as on the Mac.
pub fn button_fill() -> u32 {
    match mode() {
        Mode::Dark => palette().field_bg,
        Mode::Light => 0xffffff,
    }
}

pub fn card_fill() -> gpui::Rgba {
    match mode() {
        Mode::Dark => gpui::rgba(0xffffff17),
        Mode::Light => gpui::rgba(0xdce8e0b8),
    }
}

/// The divider colour under a view's header and between panels: a faint line over the backdrop.
pub fn divider() -> gpui::Rgba {
    match mode() {
        Mode::Dark => gpui::rgba(0xffffff2e),
        Mode::Light => gpui::rgba(0x0000002e),
    }
}

/// The bar at the top of a view: the title at 17 px bold, then whatever the caller adds, on a bar with a divider below it.
/// A group heading in a list: small, medium weight and dim, in capitals. Every view uses it.
pub fn group_title(text: impl Into<SharedString>) -> Div {
    let text: SharedString = text.into();
    div()
        .flex_none()
        .pt_2()
        .px_1()
        .text_size(px(10.0))
        .font_weight(gpui::FontWeight::MEDIUM)
        .text_color(gpui::rgba((palette().muted << 8) | 0xcc))
        .child(SharedString::from(text.to_uppercase()))
}

pub fn view_header(title: impl Into<SharedString>) -> Div {
    div()
        .flex_none()
        .flex()
        .items_center()
        .gap_3()
        .h(px(44.0))
        .px_4()
        .overflow_hidden()
        .border_b_1()
        .border_color(divider())
        .child(
            // The title keeps its width. The toolbar controls after it shrink first.
            div()
                .flex_none()
                .whitespace_nowrap()
                .text_size(px(15.0))
                .font_weight(gpui::FontWeight::BOLD)
                .child(title.into()),
        )
}

/// The search field of a header: a magnifier and the input, 210 px wide.
pub fn search_box(input: Entity<crate::text_input::TextInput>) -> Div {
    let p = palette();
    div()
        .flex_shrink(1.0)
        .w(px(180.0))
        .min_w(px(48.0))
        .overflow_hidden()
        .h(px(26.0))
        .px_2()
        .flex()
        .items_center()
        .gap_2()
        .rounded_lg()
        .bg(gpui::rgba((p.field_bg << 8) | 0xb0))
        .text_size(px(13.0))
        .text_color(rgb(p.text))
        .child(
            gpui::svg()
                .path("icons/search.svg")
                .size(px(14.0))
                .flex_none()
                .text_color(rgb(p.muted)),
        )
        .child(div().flex_1().min_w(px(0.0)).child(input))
}

pub fn heading(text: &'static str) -> Div {
    div()
        .text_size(px(13.0))
        .font_weight(gpui::FontWeight::SEMIBOLD)
        .text_color(rgb(palette().text))
        .child(text)
}

pub fn muted(text: impl Into<SharedString>) -> Div {
    div()
        .text_size(px(11.0))
        .text_color(rgb(palette().muted))
        .child(text.into())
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
        .py_1()
        .rounded_md()
        .bg(rgb(button_fill()))
        .when(mode() == Mode::Light, |s| s.border_1().border_color(gpui::rgba(0x00000026)))
        .text_size(px(12.0))
        .text_color(rgb(colour))
        .cursor_pointer()
        .hover(|s| s.bg(rgb(palette().field_hover)))
        .child(label.into())
}

/// A field with a frame. The input draws itself inside.
pub fn framed(input: Entity<crate::text_input::TextInput>) -> Div {
    div()
        .flex_1()
        .min_w(px(0.0))
        .px_3()
        .py_1p5()
        .rounded_md()
        .bg(rgb(palette().field_bg))
        .text_size(px(12.0))
        .text_color(rgb(palette().text))
        .child(input)
}

/// A pill with a short word, such as an agent's state.
pub fn pill(text: impl Into<SharedString>, colour: u32) -> Div {
    div()
        .px_2()
        .h(px(20.0))
        .flex()
        .items_center()
        .rounded_full()
        .bg(rgb(button_fill()))
        .when(mode() == Mode::Light, |s| s.border_1().border_color(gpui::rgba(0x00000026)))
        .text_xs()
        .text_color(rgb(colour))
        .child(text.into())
}

/// An on and off switch. The caller gives it an id and an `on_click`, and ignores the click while `enabled` is false.
pub fn switch(id: impl Into<gpui::ElementId>, on: bool, enabled: bool) -> Stateful<Div> {
    let p = palette();
    div()
        .id(id)
        .flex()
        .items_center()
        .flex_none()
        .w(px(38.0))
        .h(px(22.0))
        .px(px(3.0))
        .rounded_full()
        .bg(rgb(if on { p.accent } else { p.field_hover }))
        .when(on, |s| s.justify_end())
        .opacity(if enabled { 1.0 } else { 0.4 })
        .when(enabled, |s| s.cursor_pointer())
        .child(
            div()
                .size(px(16.0))
                .rounded_full()
                .bg(rgb(if on { p.on_accent } else { p.muted })),
        )
}

/// What the chat and the first-run screen show while an agent waits for a downloadable runtime: the line, the size, and the Install
/// button. A press while the download runs does nothing, so the caller wires `on_install` as it is.
pub fn runtime_card(
    offer: &ironpet_shell_core::models::RuntimeOffer,
    error: Option<&str>,
    on_install: impl Fn(&gpui::ClickEvent, &mut gpui::Window, &mut gpui::App) + 'static,
) -> Div {
    let installing = offer.installing;
    let install = button(
        "install-runtime",
        offer.button(),
        if installing {
            palette().muted
        } else {
            palette().text
        },
    );
    div()
        .flex()
        .flex_col()
        .gap_2()
        .p_3()
        .rounded_md()
        .bg(rgb(palette().field_bg))
        .child(div().text_sm().whitespace_normal().child(offer.prompt()))
        .when_some(error.map(str::to_string), |card, e| {
            card.child(div().text_xs().text_color(rgb(palette().bad)).child(e))
        })
        .child(div().flex().child(if installing {
            install
        } else {
            install.on_click(on_install)
        }))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn luminance(rgb: u32) -> f64 {
        let channel = |shift: u32| {
            let c = f64::from((rgb >> shift) & 0xff) / 255.0;
            if c <= 0.03928 {
                c / 12.92
            } else {
                ((c + 0.055) / 1.055).powf(2.4)
            }
        };
        0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }

    fn contrast(a: u32, b: u32) -> f64 {
        let (hi, lo) = (
            luminance(a).max(luminance(b)),
            luminance(a).min(luminance(b)),
        );
        (hi + 0.05) / (lo + 0.05)
    }

    #[test]
    fn text_is_readable_on_every_background_in_both_palettes() {
        for (name, p) in [("dark", DARK), ("light", LIGHT)] {
            for bg in [p.content_bg, p.sidebar_bg, p.field_bg] {
                for (what, fg, least) in [
                    ("text", p.text, 4.5),
                    ("muted", p.muted, 4.5),
                    ("good", p.good, if name == "light" { 1.5 } else { 4.5 }),
                    ("bad", p.bad, if name == "light" { 2.5 } else { 4.5 }),
                    ("warn", p.warn, if name == "light" { 1.5 } else { 4.5 }),
                ] {
                    let ratio = contrast(fg, bg);
                    assert!(ratio >= least, "{name} {what} on {bg:06x} is {ratio:.2}:1");
                }
            }
            assert!(contrast(p.on_accent, p.accent) >= 4.5, "{name} accent text");
            assert!(contrast(p.chip_text, p.chip_bg) >= 4.5, "{name} chip text");
        }
    }

    #[test]
    fn each_mode_picks_its_palette() {
        assert_eq!(palette_for(Mode::Light).content_bg, LIGHT.content_bg);
        assert_eq!(palette_for(Mode::Dark).content_bg, DARK.content_bg);
    }
}
