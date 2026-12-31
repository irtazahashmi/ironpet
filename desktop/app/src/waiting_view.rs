//! What waits for the person, drawn from `ironpet_shell_core::waiting`: a card beside the pet for the newest bubble with buttons
//! (`pet_bubble.rs` puts it in its own window), and a group at the top of the Notifications screen for everything that waits. Both
//! draw the card of the Mac's `BubbleView.standard`: the title (2 lines), who made it (1 line), what it runs (4 lines, then "Show
//! details"), and the buttons, the primary one filled with the accent colour. The same code runs on all three systems.

use gpui::{div, prelude::*, px, rgb, AnyElement, Div, Entity, SharedString};
use ironpet_shell_core::waiting::{Item, Waiting, BODY_LINES, SUBTITLE_LINES, TITLE_LINES};

use crate::state::AppState;
use crate::ui;

/// How many characters of the body fit on a line of a card, for deciding whether "Show details" has more to show.
pub const CHARS_PER_LINE: usize = 44;

/// One thing that waits as a card. A press goes to the worker, which sends it and reads the list again. `expanded` shows the whole
/// body; `trailing` is the "N more" link of the card beside the pet.
pub fn content(item: &Item, state: &Entity<AppState>, id: &str, expanded: bool, trailing: Option<AnyElement>) -> Div {
    let p = ui::palette();
    let buttons = item.buttons.iter().enumerate().map(|(ix, button)| {
        let press = button.press.clone();
        let state = state.clone();
        ui::bubble_button((SharedString::from(format!("{id}-{}", item.id)), ix), button.label.clone(), button.style).on_click(move |_, _, cx| {
            state.update(cx, |s, _| s.press(press.clone()));
        })
    });
    let more_body = item.has_more_body(CHARS_PER_LINE);
    let details = more_body.then(|| {
        let (state, key) = (state.clone(), item.id.clone());
        div()
            .id(SharedString::from(format!("{id}-details-{}", item.id)))
            .text_size(crate::ui::tpx(11.0))
            .text_color(rgb(p.accent))
            .cursor_pointer()
            .on_click(move |_, _, cx| state.update(cx, |s, cx| s.toggle_waiting_details(&key, cx)))
            .child(if expanded { "Hide details" } else { "Show details" })
    });
    let mut text = div().flex().flex_col().gap_0p5().min_w(px(0.0)).child(
        div().text_size(crate::ui::tpx(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).text_color(rgb(p.text)).line_clamp(TITLE_LINES).text_ellipsis().child(SharedString::from(item.card_title().to_string())),
    );
    if !item.subtitle.is_empty() {
        text = text.child(div().text_size(crate::ui::tpx(11.0)).text_color(rgb(p.muted)).line_clamp(SUBTITLE_LINES).text_ellipsis().child(SharedString::from(item.subtitle.clone())));
    }
    if !item.body.is_empty() {
        let shown = if expanded { item.body.clone() } else { item.body_preview() };
        let body = div().text_size(crate::ui::tpx(12.0)).text_color(rgb(p.text)).child(SharedString::from(shown));
        text = text.child(if expanded { body } else { body.line_clamp(BODY_LINES).text_ellipsis() });
    }
    div()
        .flex()
        .flex_col()
        .gap_1p5()
        .child(text)
        .children(details)
        .child(div().flex().items_center().gap_2().children(buttons).children(trailing))
}

/// `content` as a card of the Notifications group: padded, with the card fill.
pub fn card(item: &Item, state: &Entity<AppState>, id: &str, expanded: bool) -> Div {
    content(item, state, id, expanded, None).flex_none().px_3().py_2().rounded(px(8.0)).bg(ui::card_fill())
}

/// The height of the card beside the pet, from the model's line limits, so its window is as tall as the card and covers nothing else.
pub fn bubble_height(item: &Item, expanded: bool) -> f32 {
    let lines = |text: &str, limit: usize| text.lines().map(|l| l.chars().count().div_ceil(CHARS_PER_LINE).max(1)).sum::<usize>().min(limit);
    let body = if item.body.is_empty() { 0 } else if expanded { item.body_lines(CHARS_PER_LINE) } else { lines(&item.body, BODY_LINES) };
    let mut height = 24.0 + lines(item.card_title(), TITLE_LINES) as f32 * 17.0 + body as f32 * 16.0 + 34.0 + 6.0;
    if !item.subtitle.is_empty() {
        height += SUBTITLE_LINES as f32 * 15.0;
    }
    if item.has_more_body(CHARS_PER_LINE) {
        height += 16.0;
    }
    height + 16.0
}

/// The group at the top of the Notifications screen: every bubble with buttons and every automation waiting for approval, as
/// compact stacked cards.
pub fn group(app: &AppState, state: &Entity<AppState>) -> Option<AnyElement> {
    let waiting: &Waiting = &app.waiting;
    if waiting.is_empty() {
        return None;
    }
    Some(
        div()
            .id("waiting-group")
            .flex_none()
            .pt_2()
            .pb_1()
            .flex()
            .flex_col()
            .gap_2()
            .child(ui::group_title(format!("Waiting for you ({})", waiting.count())))
            .children(waiting.items.iter().map(|item| card(item, state, "waiting-group", app.waiting_expanded.contains(&item.id))))
            .into_any_element(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use ironpet_shell_core::waiting::Kind;

    fn item(body: &str) -> Item {
        Item {
            id: "a".into(),
            kind: Kind::Bubble,
            title: "Title".into(),
            subtitle: String::new(),
            body: body.into(),
            buttons: Vec::new(),
        }
    }

    #[test]
    fn the_card_grows_with_its_body_up_to_the_line_limit_and_with_show_details() {
        let none = bubble_height(&item(""), false);
        let one = bubble_height(&item("ok"), false);
        let long = "word ".repeat(400);
        let clipped = bubble_height(&item(&long), false);
        let expanded = bubble_height(&item(&long), true);
        assert!(none < one, "a body adds a line");
        assert!(one < clipped, "a long body adds lines");
        assert!(expanded > clipped, "the full text is taller than the clipped one");
        let longer = "word ".repeat(800);
        assert_eq!(clipped, bubble_height(&item(&longer), false), "the clipped card stops at the line limit");
    }
}
