//! What waits for the person, drawn from `ironpet_shell_core::waiting`: a banner at the top of the main window for the newest
//! bubble with buttons, and a group at the top of the Notifications screen for everything that waits. The same code runs on all
//! three systems. The Mac's bubble beside the pet is the reference for the text and the order of the buttons.

use gpui::{div, prelude::*, px, rgb, AnyElement, Div, Entity, SharedString};
use ironpet_shell_core::waiting::{Banner, Item, Waiting};

use crate::state::AppState;
use crate::ui;

/// One thing that waits as a card: the title, the text and its buttons. The first button is the accent one, as the Mac's primary
/// button. A press goes to the worker, which sends it and reads the list again.
fn card(item: &Item, state: &Entity<AppState>, id: &str, trailing: Option<AnyElement>) -> Div {
    let p = ui::palette();
    let buttons = item.buttons.iter().enumerate().map(|(ix, button)| {
        let press = button.press.clone();
        let state = state.clone();
        ui::button((SharedString::from(format!("{id}-{}", item.id)), ix), button.label.clone(), if ix == 0 { p.accent } else { p.text }).on_click(
            move |_, _, cx| {
                state.update(cx, |s, _| s.press(press.clone()));
            },
        )
    });
    div()
        .flex_none()
        .px_3()
        .py_2()
        .rounded(px(8.0))
        .bg(ui::card_fill())
        .flex()
        .items_center()
        .gap_3()
        .child(
            div()
                .flex_1()
                .min_w(px(0.0))
                .flex()
                .flex_col()
                .gap_0p5()
                .child(div().text_size(px(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).whitespace_normal().child(SharedString::from(item.title.clone())))
                .when(!item.text.is_empty(), |c| {
                    c.child(div().text_size(px(11.0)).text_color(rgb(p.muted)).whitespace_normal().child(SharedString::from(item.text.clone())))
                }),
        )
        .children(trailing)
        .child(div().flex_none().flex().gap_2().children(buttons))
}

/// The banner at the top of the main window, or nothing when no bubble waits. `more` is the "N more" link the window builds, because
/// opening the Notifications screen is the window's job.
pub fn banner(banner: &Banner, state: &Entity<AppState>, more: Option<AnyElement>) -> AnyElement {
    div()
        .id("waiting-banner")
        .flex_none()
        .px(ui::gutter(16.0))
        .py_2()
        .border_b_1()
        .border_color(ui::divider())
        .flex()
        .flex_col()
        .gap_1()
        .child(ui::group_title("Waiting for you"))
        .child(card(&banner.item, state, "waiting-banner", more))
        .into_any_element()
}

/// The group at the top of the Notifications screen: every bubble with buttons and every automation waiting for approval.
pub fn group(waiting: &Waiting, state: &Entity<AppState>) -> Option<AnyElement> {
    if waiting.is_empty() {
        return None;
    }
    Some(
        div()
            .id("waiting-group")
            .flex_none()
            .px(ui::gutter(16.0))
            .pt_2()
            .pb_1()
            .flex()
            .flex_col()
            .gap_2()
            .child(ui::group_title(format!("Waiting for you ({})", waiting.count())))
            .children(waiting.items.iter().map(|item| card(item, state, "waiting-group", None)))
            .into_any_element(),
    )
}

/// The count on the pet window: a small round badge at the pet's top right corner, or nothing at zero.
pub fn pet_badge(count: usize) -> Option<AnyElement> {
    if count == 0 {
        return None;
    }
    let p = ui::palette();
    Some(
        div()
            .absolute()
            .top_0()
            .right_0()
            .min_w(px(18.0))
            .h(px(18.0))
            .px_1()
            .rounded_full()
            .bg(rgb(p.bad))
            .text_color(rgb(0xffffff))
            .text_size(px(11.0))
            .font_weight(gpui::FontWeight::BOLD)
            .flex()
            .items_center()
            .justify_center()
            .child(SharedString::from(if count > 9 { "9+".to_string() } else { count.to_string() }))
            .into_any_element(),
    )
}
