//! The layout helpers of the Settings pages: groups, lines, steppers, segments and chips.

use gpui::{div, prelude::*, px, rgb, Div, SharedString, Stateful};

use super::muted;
use crate::ui;

/// A section: an optional heading, rows in a card, and a note under it.
pub(super) fn group(title: Option<&'static str>, rows: Vec<Div>, note: Option<String>) -> Div {
    group_with(title.map(SharedString::from), rows, note)
}

pub(super) fn group_with(title: Option<SharedString>, rows: Vec<Div>, note: Option<String>) -> Div {
    let p = ui::palette();
    let mut card = div().flex().flex_col().rounded_md().bg(crate::ui::card_fill()).px_3();
    for (ix, row) in rows.into_iter().enumerate() {
        card = card.child(if ix == 0 {
            row
        } else {
            row.border_t_1().border_color(crate::ui::field_edge())
        });
    }
    div()
        .flex()
        .flex_col()
        .gap_2()
        .children(title.map(|t| div().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).text_color(rgb(p.text)).child(t)))
        .child(card)
        .children(note.map(muted))
}

/// A label with its help text on the left and a control on the right.
/// The help shows as a tooltip on the label, as on the Mac, never as a line under it.
pub(super) fn line(label: impl Into<SharedString>, help: Option<&'static str>, control: impl IntoElement) -> Div {
    let label: SharedString = label.into();
    let title = div().min_w(px(0.0)).overflow_hidden().whitespace_nowrap().text_ellipsis().text_size(crate::ui::tpx(12.0)).child(label.clone());
    let title: gpui::AnyElement = match help {
        Some(text) => title.id(SharedString::from(format!("help-{label}"))).tooltip(ui::tooltip(text)).into_any_element(),
        None => title.into_any_element(),
    };
    div()
        .flex()
        .items_center()
        .gap_3()
        .py_2()
        .child(
            div()
                .flex_1()
                .min_w(px(0.0))
                .flex()
                .flex_col()
                .gap_0p5()
                .child(div().flex().min_w(px(0.0)).child(title)),
        )
        .child(div().flex_none().child(control))
}

/// A sentence that wraps over as many lines as it needs, and a control on the right. For a line that explains something, such as a
/// notice, where an ellipsis would hide the reason.
pub(super) fn wrapped_line(text: impl Into<SharedString>, control: impl IntoElement) -> Div {
    div()
        .flex()
        .items_center()
        .gap_3()
        .py_2()
        .child(div().flex_1().min_w(px(0.0)).text_size(crate::ui::tpx(12.0)).child(text.into()))
        .child(div().flex_none().child(control))
}

/// A title with its detail under it, which wraps, and a control on the right.
pub(super) fn shortcut_line(title: &'static str, detail: &'static str, control: impl IntoElement) -> Div {
    div()
        .flex()
        .items_center()
        .gap_3()
        .child(div().flex_1().min_w(px(0.0)).flex().flex_col().gap_0p5().child(div().text_size(crate::ui::tpx(12.0)).child(title)).child(muted(detail)))
        .child(div().flex_none().child(control))
}

/// A label with a wide control under it.
pub(super) fn stacked(label: impl Into<SharedString>, help: Option<&str>, control: impl IntoElement) -> Div {
    div()
        .flex()
        .flex_col()
        .gap_1p5()
        .py_2()
        .child(div().text_size(crate::ui::tpx(12.0)).child(label.into()))
        .children(help.map(|h| muted(h.to_string())))
        .child(control)
}

pub(super) fn text_line(text: impl Into<SharedString>) -> Div {
    div().py_2().text_size(crate::ui::tpx(12.0)).child(text.into())
}

/// A row that does something when pressed.
pub(super) fn pressable(
    id: impl Into<gpui::ElementId>,
    body: Div,
    on_click: impl Fn(&gpui::ClickEvent, &mut gpui::Window, &mut gpui::App) + 'static,
) -> Div {
    div().child(div().id(id).cursor_pointer().on_click(on_click).child(body))
}

/// An icon in the text colour.
pub(super) fn glyph(path: &'static str, size: f32, colour: u32) -> gpui::Svg {
    gpui::svg().path(path).size(px(size)).flex_none().text_color(rgb(colour))
}

pub(super) type ClickHandler = Box<dyn Fn(&gpui::ClickEvent, &mut gpui::Window, &mut gpui::App)>;

/// The Mac's stepper: up and down arrows in one small capsule.
pub(super) fn stepper(
    id: SharedString,
    enabled: bool,
    up: impl Fn(&gpui::ClickEvent, &mut gpui::Window, &mut gpui::App) + 'static,
    down: impl Fn(&gpui::ClickEvent, &mut gpui::Window, &mut gpui::App) + 'static,
) -> Div {
    let p = ui::palette();
    let half = |suffix: &str, icon: &'static str, handler: ClickHandler| {
        div()
            .id(SharedString::from(format!("{id}-{suffix}")))
            .w(px(22.0))
            .h(px(12.0))
            .flex()
            .items_center()
            .justify_center()
            .when(enabled, |c| c.cursor_pointer().hover(|s| s.bg(crate::ui::field_hover_fill())).on_click(handler))
            .child(glyph(icon, 8.0, p.text))
    };
    div()
        .flex()
        .flex_col()
        .rounded(px(5.0))
        .overflow_hidden()
        .bg(crate::ui::field_fill())
        .opacity(if enabled { 1.0 } else { 0.4 })
        .child(half("up", "icons/chevron-up.svg", Box::new(up)))
        .child(half("down", "icons/chevron-down.svg", Box::new(down)))
}

/// One choice of a segmented control. The caller adds the click.
pub(super) fn segment(id: impl Into<SharedString>, label: impl Into<SharedString>, chosen: bool, enabled: bool) -> Stateful<Div> {
    div()
        .id(id.into())
        .px_3()
        .py_1()
        .rounded(px(5.0))
        .text_size(crate::ui::tpx(12.0))
        .when(chosen, |c| c.bg(crate::ui::field_hover_fill()).font_weight(gpui::FontWeight::SEMIBOLD))
        .when(!enabled, |c| c.opacity(0.4))
        .when(enabled, |c| c.cursor_pointer())
        .child(label.into())
}

/// Two or more choices side by side in one capsule, as the Mac draws "Voice runs on".
pub(super) fn segmented(items: Vec<Stateful<Div>>) -> Div {
    div().flex().p(px(2.0)).rounded_md().bg(crate::ui::field_fill()).children(items)
}

pub(super) fn id(prefix: &str, key: &str) -> SharedString {
    SharedString::from(format!("{prefix}-{key}"))
}

/// The notification row's label. Every system the app runs on shows system notifications, so every system has the row.
pub(super) fn system_notifications_label() -> Option<&'static str> {
    if cfg!(target_os = "macos") {
        Some("Show macOS notifications")
    } else if cfg!(windows) {
        Some("Show Windows notifications")
    } else {
        Some("Show system notifications")
    }
}

/// The colour of a feature in the chart and its legend, the Mac's categorical colours in order.
pub(super) fn feature_colour(feature: &str) -> u32 {
    match feature {
        "chat" | "memory" => 0x0a84ff,
        "automations" | "taskScan" => 0x30d158,
        "jobs" | "replyDraft" => 0xff9f0a,
        "voiceMode" => 0xbf5af2,
        "meetingSummary" | "inboxReview" => 0xff453a,
        "voiceTranscription" => 0x64d2ff,
        "meetingTranscription" => 0xffd60a,
        "journal" => 0xe040d0,
        _ => 0x8e8e93,
    }
}

/// The text of a setting, or the default the Mac uses when the host did not send it.
pub(super) fn form_text(form: &ironpet_shell_core::settings_form::SettingsForm, key: &str, default: &str) -> String {
    form.text(key).unwrap_or(default).to_string()
}

pub(super) fn chip_text(text: &str) -> String {
    // A combination shows as the system writes it: the Mac's symbols, or `Alt+Space`.
    if let Ok(hotkey) = ironpet_shell_core::hotkey::Hotkey::parse(text) {
        return hotkey.display(ironpet_shell_core::hotkey::KeyNames::current());
    }
    if !cfg!(target_os = "macos") {
        return text.to_string();
    }
    text.split('+')
        .map(|part| match part.trim().to_lowercase().as_str() {
            "ctrl" | "control" => "\u{2303}".to_string(),
            "alt" | "option" | "opt" => "\u{2325}".to_string(),
            "shift" => "\u{21E7}".to_string(),
            "cmd" | "command" | "super" | "meta" => "\u{2318}".to_string(),
            other => other.to_uppercase(),
        })
        .collect()
}

/// A read-only value at the right of a row, in the secondary text colour.
pub(super) fn muted_value(text: impl Into<SharedString>) -> Div {
    div().text_size(crate::ui::tpx(12.0)).text_color(rgb(ui::palette().muted)).child(text.into())
}

pub(super) fn qr_block(link: &str) -> Div {
    let size = 150.0;
    let Some((width, dark)) = ironpet_shell_core::qr::modules(link) else {
        return div().w(px(size)).h(px(size)).child(muted("The link is too long for a QR code. Copy it instead."));
    };
    let quiet = 4usize;
    let cells = (width + 2 * quiet) as f32;
    let cell = size / cells;
    div().w(px(size)).h(px(size)).flex_none().bg(rgb(0xffffff)).rounded_sm().child(
        gpui::canvas(
            |_, _, _| (),
            move |bounds, _, window, _| {
                for y in 0..width {
                    for x in 0..width {
                        if dark[y * width + x] {
                            let origin = gpui::point(bounds.origin.x + px((x + quiet) as f32 * cell), bounds.origin.y + px((y + quiet) as f32 * cell));
                            let size = gpui::size(px(cell.ceil()), px(cell.ceil()));
                            window.paint_quad(gpui::fill(gpui::Bounds { origin, size }, rgb(0x000000)));
                        }
                    }
                }
            },
        )
        .size_full(),
    )
}
