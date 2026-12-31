//! The card beside the pet for the newest bubble with buttons, as the Mac's `BubbleView.standard`: 300 wide, the title, who made it,
//! what it runs and the buttons, with "N more" opening Notifications. It is its own transparent window next to the pet window, like
//! the offer to record a call (`call_offer_view.rs`), and it takes no focus. It opens only while the pet is shown; a hidden pet leaves
//! the question in the Notifications group and the sidebar's count, and the notifier's system notification still shows.

use std::cell::RefCell;
use std::rc::Rc;
use std::time::Duration;

use gpui::{
    div, prelude::*, px, rgb, size, App, Bounds, Context, Entity, IntoElement, Render, Window, WindowBackgroundAppearance, WindowBounds, WindowHandle,
    WindowKind, WindowOptions,
};
use ironpet_shell_core::notify::Target;
use ironpet_shell_core::waiting::Card;

use crate::state::AppState;
use crate::ui;
use crate::waiting_view;
use crate::windows::Windows;

/// The card's width, as the Mac's.
pub const CARD_WIDTH: f32 = 300.0;
/// The window is a little wider than the card, so its edge and shadow are not cut.
const MARGIN: f32 = 4.0;

/// What the open window shows, so the loop reopens it only when something visible changed.
#[derive(Debug, Clone, PartialEq)]
struct Shown {
    id: String,
    more: usize,
    expanded: bool,
    height: u32,
    /// The card sits beside the pet window, so a new pet size puts it somewhere else.
    pet_size: ironpet_shell_core::desktop_settings::PetSize,
}

/// The card to show now, or nothing: no bubble with buttons waits, or the pet is hidden.
fn wanted(state: &AppState) -> Option<(Card, Shown)> {
    let card = state.waiting.card(state.pet_shown)?;
    let expanded = state.waiting_expanded.contains(&card.item.id);
    let height = waiting_view::bubble_height(&card.item, expanded) + 2.0 * MARGIN;
    let shown = Shown { id: card.item.id.clone(), more: card.more, expanded, height: height as u32, pet_size: state.pet_size };
    Some((card, shown))
}

pub struct BubbleView {
    pub(crate) state: Entity<AppState>,
    pub(crate) windows: Rc<RefCell<Windows>>,
}

impl Render for BubbleView {
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        ui::set_text_scale(1.0);
        div().size_full().p(px(MARGIN)).children(card_for(&self.state, &self.windows, cx))
    }
}

/// The framed card for what waits now, with its "N more" link. Previews draw it too.
pub fn card_for(state: &Entity<AppState>, windows: &Rc<RefCell<Windows>>, cx: &App) -> Option<gpui::Div> {
    let app = state.read(cx);
    let card = app.waiting.card(app.pet_shown)?;
    let expanded = app.waiting_expanded.contains(&card.item.id);
    let more = card.more_label().map(|label| {
        let (state, windows) = (state.clone(), windows.clone());
        ui::button("pet-bubble-more", label, ui::palette().accent)
            .on_click(move |_, _, cx| crate::windows::open_target(cx, &state, &windows, Target::Notifications))
            .into_any_element()
    });
    Some(frame(waiting_view::content(&card.item, state, "pet-bubble", expanded, more)))
}

/// The card's frame: the window colour, the rounded edge and the Mac's shadow, 300 wide.
pub fn frame(content: gpui::Div) -> gpui::Div {
    let p = ui::palette();
    div()
        .w(px(CARD_WIDTH))
        .p_3()
        .rounded(px(14.0))
        .bg(rgb(p.content_bg))
        .border_1()
        .border_color(ui::divider())
        .shadow(ui::bubble_shadow())
        .child(content)
}

/// Where the window goes: left of the pet with its bottom edge near the pet's middle, or right of it when the left has no room. The
/// pet window's own bounds place it, so a pet of any size has its card beside it.
fn place(pet: Bounds<gpui::Pixels>, display: Bounds<gpui::Pixels>, height: f32) -> Bounds<gpui::Pixels> {
    let width = px(CARD_WIDTH + 2.0 * MARGIN);
    let left = pet.left() - width - px(4.0);
    let x = if left >= display.left() { left } else { pet.right() + px(4.0) };
    let y = (pet.center().y - px(height) + px(20.0)).max(display.top());
    Bounds::new(gpui::point(x, y), size(width, px(height)))
}

fn open(
    cx: &mut App,
    state: &Entity<AppState>,
    windows: &Rc<RefCell<Windows>>,
    pet: Bounds<gpui::Pixels>,
    height: f32,
) -> Option<impl std::future::Future<Output = Option<WindowHandle<BubbleView>>>> {
    let display = cx.primary_display()?.bounds();
    let (state, shared) = (state.clone(), windows.clone());
    let task = cx.open_window(
        WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(place(pet, display, height))),
            titlebar: None,
            focus: false,
            show: true,
            kind: WindowKind::PopUp,
            is_movable: false,
            is_resizable: false,
            is_minimizable: false,
            window_background: WindowBackgroundAppearance::Transparent,
            app_id: Some("ai.ironpet.desktop".into()),
            ..Default::default()
        },
        move |window, cx| {
            crate::pet_frame::strip_frame(window);
            cx.new(|cx| {
                cx.observe(&state, |_, _, cx| cx.notify()).detach();
                BubbleView { state: state.clone(), windows: shared }
            })
        },
    );
    Some(async move { task.await.ok() })
}

/// Watches what waits and the pet, and keeps the card window in step. One call from `main`.
pub fn start(cx: &mut App, state: &Entity<AppState>, windows: Rc<RefCell<Windows>>) {
    let state = state.clone();
    cx.spawn(async move |cx| {
        let mut open_card: Option<(WindowHandle<BubbleView>, Shown)> = None;
        loop {
            let now = cx.update(|cx| wanted(state.read(cx)).map(|(_, shown)| shown));
            let same = open_card.as_ref().map(|(_, shown)| shown) == now.as_ref();
            if !same {
                if let Some((handle, _)) = open_card.take() {
                    let _ = cx.update(|cx| handle.update(cx, |_, window, _| window.remove_window()));
                }
                if let Some(shown) = now {
                    let pet = {
                        let handle = windows.borrow().pet;
                        handle.and_then(|handle| cx.update(|cx| handle.update(cx, |_, window, _| window.bounds()).ok()))
                    };
                    if let Some(pet) = pet {
                        let height = shown.height as f32;
                        if let Some(opening) = cx.update(|cx| open(cx, &state, &windows, pet, height)) {
                            if let Some(handle) = opening.await {
                                open_card = Some((handle, shown));
                            }
                        }
                    }
                }
            }
            cx.background_executor().timer(Duration::from_millis(400)).await;
        }
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use super::*;

    fn bounds(x: f32, y: f32, w: f32, h: f32) -> Bounds<gpui::Pixels> {
        Bounds::new(gpui::point(px(x), px(y)), size(px(w), px(h)))
    }

    #[test]
    fn the_card_sits_left_of_the_pet_from_its_actual_bounds_and_right_of_it_at_the_screens_edge() {
        let display = bounds(0.0, 0.0, 1920.0, 1080.0);
        for pet_size in [150.0, 300.0] {
            let pet = bounds(1500.0, 600.0, pet_size, pet_size);
            let card = place(pet, display, 120.0);
            assert!(card.right() <= pet.left(), "left of a {pet_size} px pet");
            assert_eq!(card.size.width, px(CARD_WIDTH + 2.0 * MARGIN));
        }
        // At each pet size the card stays attached: its right edge a few pixels left of the pet, and its bottom near the pet's middle.
        for size in ironpet_shell_core::desktop_settings::PetSize::ALL {
            let (w, h) = size.window();
            let pet = bounds(1500.0, 600.0, w, h);
            let card = place(pet, display, 120.0);
            assert_eq!(card.right(), pet.left() - px(4.0), "{size:?}: the card touches the pet's left side with the same gap");
            assert_eq!(card.bottom(), pet.center().y + px(20.0), "{size:?}: the card's bottom follows the pet's middle");
        }
        let at_edge = place(bounds(10.0, 600.0, 150.0, 150.0), display, 120.0);
        assert!(at_edge.left() >= px(160.0), "no room on the left, so it goes right of the pet");
    }
}
