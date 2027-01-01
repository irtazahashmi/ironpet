//! The offer to record a call, a small card beside the pet, as the Mac's bubble is: "Looks like a call in Zoom. Record it?" with Record
//! and Not now. When the app's own audio cannot be recorded on this computer (S8), pressing Record shows one line saying why and the
//! choices that work, so a recording never starts in another mode without the person choosing it. The card takes no focus, so the call
//! keeps the keyboard. When the pet window is hidden the offer is a system notification instead (`notifier`).

use gpui::{
    div, px, rgb, size, App, AppContext as _, Bounds, Context, IntoElement, ParentElement as _, Render, Styled as _, Window, WindowBackgroundAppearance,
    WindowBounds, WindowHandle, WindowKind, WindowOptions,
};
use gpui::StatefulInteractiveElement as _;
use ironpet_shell_core::call_offer::offer_text;
use ironpet_shell_core::meeting_live::{CONSENT_BODY, CONSENT_CANCEL, CONSENT_CONFIRM, CONSENT_TITLE};
use ironpet_shell_core::capture_plan::Source;

use crate::ui;

pub const WIDTH: f32 = 320.0;
pub const HEIGHT: f32 = 110.0;
const CONSENT_HEIGHT: f32 = 330.0;

/// The window height a card needs.
pub fn height(card: &Card) -> f32 {
    match card {
        Card::Consent { .. } => CONSENT_HEIGHT,
        Card::Choose { line, .. } if line.len() > 90 => HEIGHT + 24.0,
        _ => HEIGHT,
    }
}
const RED: u32 = 0xff453a;

/// What the card shows.
#[derive(Debug, Clone, PartialEq)]
pub enum Card {
    /// The question about a call in this app.
    Offer { app_name: String },
    /// The app's own audio cannot be recorded: one line why, and what the person can choose instead. With no offers the card only says
    /// what happened and closes.
    Choose { line: String, offers: Vec<Source> },
    /// The one-time notice before the first recording on this computer. Record shows it, and "I will tell them" starts the recording.
    Consent { app_name: String },
}

/// What a press on the card means.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Press {
    Record,
    NotNow,
    Use(Source),
}

pub fn card(card: &Card, on_press: impl Fn(Press, &mut Window, &mut App) + Clone + 'static) -> gpui::Div {
    let p = ui::palette();
    let mut body = div().w_full().p_3().flex().flex_col().gap_2().rounded_lg().bg(rgb(p.content_bg)).border_1().border_color(rgb(p.field_bg));
    match card {
        Card::Offer { app_name } => {
            let (record, later) = (on_press.clone(), on_press);
            body = body
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap_2()
                        .child(div().flex_none().size(px(8.0)).rounded_full().bg(rgb(RED)))
                        .child(div().flex_1().min_w(px(0.0)).text_size(px(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).text_color(rgb(p.text)).child(offer_text(app_name))),
                )
                .child(
                    div()
                        .flex()
                        .justify_end()
                        .gap_2()
                        .child(ui::button("call-offer-later", "Not now", p.muted).on_click(move |_, window, cx| later(Press::NotNow, window, cx)))
                        .child(ui::button("call-offer-record", "Record", RED).on_click(move |_, window, cx| record(Press::Record, window, cx))),
                );
        }
        Card::Choose { line, offers } => {
            let mut buttons = div().flex().justify_end().gap_2();
            for (index, offer) in offers.iter().copied().enumerate() {
                let press = on_press.clone();
                buttons = buttons.child(ui::button(("call-offer-use", index), offer.label(), if index == 0 { p.accent } else { p.muted }).on_click(move |_, window, cx| press(Press::Use(offer), window, cx)));
            }
            if offers.is_empty() {
                let press = on_press.clone();
                buttons = buttons.child(ui::button("call-offer-close", "Close", p.muted).on_click(move |_, window, cx| press(Press::NotNow, window, cx)));
            }
            body = body.child(div().text_size(px(12.0)).text_color(rgb(p.text)).child(line.clone())).child(buttons);
        }
        Card::Consent { .. } => {
            let (yes, no) = (on_press.clone(), on_press);
            body = body
                .child(div().text_size(px(13.0)).font_weight(gpui::FontWeight::SEMIBOLD).text_color(rgb(p.text)).child(CONSENT_TITLE))
                .child(div().text_size(px(12.0)).text_color(rgb(p.text)).child(CONSENT_BODY))
                .child(
                    div()
                        .flex()
                        .justify_end()
                        .gap_2()
                        .child(ui::button("call-offer-consent-no", CONSENT_CANCEL, p.muted).on_click(move |_, window, cx| no(Press::NotNow, window, cx)))
                        .child(ui::button("call-offer-consent-yes", CONSENT_CONFIRM, RED).on_click(move |_, window, cx| yes(Press::Record, window, cx))),
                );
        }
    }
    body
}

pub struct OfferView {
    pub card: Card,
    pub on_press: std::rc::Rc<dyn Fn(Press, &mut Window, &mut App)>,
}

impl Render for OfferView {
    fn render(&mut self, window: &mut Window, _cx: &mut Context<Self>) -> impl IntoElement {
        ui::follow_appearance(window);
        ui::set_text_scale(1.0);
        let on_press = self.on_press.clone();
        div().size_full().p_1().child(card(&self.card, move |press, window, cx| on_press(press, window, cx)))
    }
}

/// Opens the card to the left of the pet, or in the top right corner of the main display when the pet's place is not known.
pub fn open(cx: &mut App, pet: Option<Bounds<gpui::Pixels>>, card: Card, on_press: impl Fn(Press, &mut Window, &mut App) + 'static) -> Option<impl std::future::Future<Output = Option<WindowHandle<OfferView>>>> {
    let display = cx.primary_display()?.bounds();
    let origin = match pet {
        Some(pet) => gpui::point((pet.left() - px(WIDTH) - px(8.0)).max(display.left()), pet.top().max(display.top())),
        None => gpui::point(display.right() - px(WIDTH) - px(24.0), display.top() + px(48.0) + px(100.0)),
    };
    let on_press: std::rc::Rc<dyn Fn(Press, &mut Window, &mut App)> = std::rc::Rc::new(on_press);
    let task = cx.open_window(
        WindowOptions {
            window_bounds: Some(WindowBounds::Windowed(Bounds::new(origin, size(px(WIDTH), px(height(&card)))))),
            titlebar: None,
            focus: false,
            show: true,
            kind: WindowKind::PopUp,
            is_movable: true,
            is_resizable: false,
            is_minimizable: false,
            window_background: WindowBackgroundAppearance::Transparent,
            app_id: Some("ai.ironpet.desktop".into()),
            ..Default::default()
        },
        move |window, cx| {
            crate::pet_frame::strip_frame(window);
            cx.new(|cx| {
                ui::redraw_on_appearance_change(window, cx);
                OfferView { card, on_press }
            })
        },
    );
    Some(async move { task.await.ok() })
}

/// The card that shows now, if any. One card at a time.
pub type Slot = std::rc::Rc<std::cell::RefCell<Option<WindowHandle<OfferView>>>>;

/// Closes the card in `slot`, if there is one.
pub fn close(cx: &mut App, slot: &Slot) {
    if let Some(handle) = slot.borrow_mut().take() {
        let _ = handle.update(cx, |_, window, _| window.remove_window());
    }
}

/// Replaces the card in `slot` with `card`.
pub fn show(cx: &mut App, slot: &Slot, pet: Option<Bounds<gpui::Pixels>>, card: Card, on_press: impl Fn(Press, &mut Window, &mut App) + 'static) {
    close(cx, slot);
    let Some(opening) = open(cx, pet, card, on_press) else { return };
    let slot = slot.clone();
    cx.spawn(async move |_| {
        *slot.borrow_mut() = opening.await;
    })
    .detach();
}

/// The card for a Start that found the app's own audio out of reach (S8). The person picks one of `offers`, and the recording starts with
/// that choice. A failure of that start shows its message on a card with a Close button.
pub fn choose(cx: &mut App, request: crate::meeting_client::Start, line: String, offers: Vec<Source>) {
    let slot: Slot = Slot::default();
    let on_slot = slot.clone();
    show(cx, &slot, None, Card::Choose { line, offers }, move |press, _, cx| {
        close(cx, &on_slot);
        let Press::Use(source) = press else { return };
        let mut again = request.clone();
        again.choice = Some(source);
        let task = cx.background_spawn(async move { crate::meeting_client::start(again) });
        cx.spawn(async move |cx| {
            if let Err(error) = task.await {
                cx.update(|cx| message(cx, error.to_string()));
            }
        })
        .detach();
    });
}

/// A card that says what went wrong and closes.
pub fn message(cx: &mut App, text: String) {
    let slot: Slot = Slot::default();
    let on_slot = slot.clone();
    show(cx, &slot, None, Card::Choose { line: text, offers: Vec::new() }, move |_, _, cx| close(cx, &on_slot));
}
