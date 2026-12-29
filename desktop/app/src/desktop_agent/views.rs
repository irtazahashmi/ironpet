//! What the voice agent's windows draw, after `DesktopAvatarView`, `DesktopAgentPill` and `DesktopMarker` of the Mac app: the avatar
//! with its x and the label under it, the card with its buttons, and the marker where the agent acts. Each is a plain element, so
//! the previews draw it without a window.

use std::rc::Rc;

use gpui::{div, px, rgb, rgba, svg, App, Div, InteractiveElement as _, IntoElement, ParentElement as _, Render, StatefulInteractiveElement as _, Styled as _, Window};
use ironpet_shell_core::desktop_agent::{Action, AvatarStyle, CardModel, Marker};

/// The Mac flame's orange.
pub const ORANGE: u32 = 0xFF9E33;
/// The card's Yes button.
const BLUE: u32 = 0x0A85FF;
pub const CIRCLE: f32 = 56.0;
pub const AVATAR_W: f32 = 220.0;
pub const AVATAR_H: f32 = 100.0;
pub const CARD_W: f32 = 330.0;
/// The circle's centre from the avatar window's top left corner: 9 points of room above and to its right, and half the circle.
pub const CIRCLE_AT: (f64, f64) = ((AVATAR_W - 9.0 - CIRCLE / 2.0) as f64, (9.0 + CIRCLE / 2.0) as f64);

pub type OnAction = Rc<dyn Fn(Action, &mut Window, &mut App)>;

/// A line on the avatar: black with white text, as the Mac's label chip.
fn chip(text: String) -> Div {
    div()
        .max_w(px(AVATAR_W - 12.0))
        .px(px(8.0))
        .py(px(4.0))
        .rounded(px(7.0))
        .bg(rgba(0x000000D9))
        .border_1()
        .border_color(rgba(0xFFFFFF33))
        .text_size(px(12.0))
        .font_weight(gpui::FontWeight::SEMIBOLD)
        .text_color(rgb(0xFFFFFF))
        .overflow_hidden()
        .text_ellipsis()
        .whitespace_nowrap()
        .child(text)
}

/// The avatar: a circle in the look's colour with its glyph, the x at its top right, and the label under it.
/// `ring` is on while the microphone is open (`Look::shows_ring`).
pub fn avatar(style: AvatarStyle, label: Option<String>, ring: bool, on_x: impl Fn(&mut Window, &mut App) + 'static) -> Div {
    let x = div()
        .id("desktop-agent-x")
        .absolute()
        .top(px(0.0))
        .right(px(0.0))
        .size(px(18.0))
        .flex()
        .items_center()
        .justify_center()
        .rounded_full()
        .bg(rgba(0x000000A0))
        .cursor_pointer()
        .child(svg().path("icons/x.svg").size(px(8.0)).text_color(rgb(0xFFFFFF)))
        .on_click(move |_, window, cx| on_x(window, cx));
    let body = div()
        .size(px(CIRCLE))
        .flex()
        .items_center()
        .justify_center()
        .rounded_full()
        .bg(rgb(style.colour))
        .border_2()
        .border_color(rgba(0xFFFFFF55))
        .text_size(px(26.0))
        .font_weight(gpui::FontWeight::BOLD)
        .text_color(rgb(0xFFFFFF))
        .child(style.glyph);
    let mut circle = div().relative().pt(px(9.0)).pr(px(9.0));
    if ring {
        // The ring stands 5 points outside the circle and shows that the microphone is open.
        circle = circle.child(
            div()
                .id("desktop-agent-ring")
                .absolute()
                .left(px(-5.0))
                .top(px(4.0))
                .size(px(CIRCLE + 10.0))
                .rounded_full()
                .border_2()
                .border_color(rgba(0xFF9E33CC)),
        );
    }
    let mut column = div().size_full().flex().flex_col().items_end().gap(px(6.0)).child(circle.child(body).child(x));
    if let Some(label) = label {
        column = column.child(chip(label));
    }
    column
}

/// The window's height for a card: the lines of its text, the buttons and the hint.
pub fn card_height(card: &CardModel) -> f32 {
    let lines = |text: &str| text.chars().count().div_ceil(36).max(1) as f32;
    let mut height = 32.0 + 20.0 * lines(&card.text);
    if !card.buttons.is_empty() {
        height += 12.0 + 34.0;
    }
    if let Some(hint) = &card.hint {
        height += 8.0 + 16.0 * lines(hint);
    }
    height
}

/// The card: the question or the failure, its buttons and a hint. `dark` follows the app's theme.
pub fn card(card: &CardModel, dark: bool, on_action: OnAction) -> Div {
    let (back, text, muted, edge) = if dark { (0x212121, 0xF2F2F7, 0x98989D, 0x3A3A3C) } else { (0xFAFAFA, 0x1B1B1B, 0x6B6B70, 0xD8D8DC) };
    let mut buttons = div().flex().flex_row().gap(px(8.0));
    for (i, button) in card.buttons.iter().enumerate() {
        let action = button.action;
        let on_action = on_action.clone();
        let (fill, ink) = if button.quiet { (if dark { 0x3A3A3C } else { 0xE9E9EC }, text) } else { (BLUE, 0xFFFFFF) };
        buttons = buttons.child(
            div()
                .id(("desktop-agent-button", i))
                .px(px(14.0))
                .py(px(7.0))
                .rounded(px(9.0))
                .bg(rgb(fill))
                .text_size(px(13.0))
                .font_weight(gpui::FontWeight::SEMIBOLD)
                .text_color(rgb(ink))
                .cursor_pointer()
                .child(button.title.clone())
                .on_click(move |_, window, cx| on_action(action, window, cx)),
        );
    }
    let mut body = div()
        .w(px(CARD_W))
        .p(px(16.0))
        .flex()
        .flex_col()
        .gap(px(12.0))
        .rounded(px(16.0))
        .bg(rgb(back))
        .border_1()
        .border_color(rgb(edge))
        .child(div().text_size(px(15.0)).text_color(rgb(text)).child(card.text.clone()));
    if !card.buttons.is_empty() {
        body = body.child(buttons);
    }
    if let Some(hint) = &card.hint {
        body = body.child(div().text_size(px(12.0)).text_color(rgb(muted)).child(hint.clone()));
    }
    body
}

/// The marker over the whole display: an outline around a frame or a ring around a point, with its label.
pub fn marker(marker: &Marker) -> Div {
    let layer = div().size_full().relative();
    match marker {
        Marker::Outline { frame, label, effect } => {
            let (x, y, w, h) = (frame.x as f32, frame.y as f32, frame.width as f32, frame.height as f32);
            let mut outline = div().absolute().left(px(x)).top(px(y)).w(px(w)).h(px(h)).rounded(px(6.0)).border_2().border_color(rgb(ORANGE));
            if effect == "drag" {
                outline = outline.border_dashed();
            } else {
                outline = outline.bg(rgba(0xFF9E331A));
            }
            let mut layer = layer.child(outline);
            if !label.is_empty() {
                // The label sits above the frame, or below it at the top of the display.
                let above = y > 34.0;
                let top = if above { y - 30.0 } else { y + h + 6.0 };
                layer = layer.child(div().absolute().left(px(x)).top(px(top)).child(chip(label.clone())));
            }
            if effect == "typing" {
                layer = layer.child(div().absolute().left(px(x + 6.0)).top(px(y + 6.0)).w(px(2.0)).h(px((h - 12.0).clamp(8.0, 20.0))).rounded(px(1.0)).bg(rgb(ORANGE)));
            }
            layer
        }
        Marker::Ring { point, label, effect } => {
            let (x, y) = (point.x as f32, point.y as f32);
            let d = 44.0;
            let mut layer = layer.child(
                div().absolute().left(px(x - d / 2.0)).top(px(y - d / 2.0)).size(px(d)).rounded_full().border_2().border_color(rgba(0xFF9E33B3)),
            );
            let dot = if effect == "click" { 12.0 } else { 6.0 };
            layer = layer.child(div().absolute().left(px(x - dot / 2.0)).top(px(y - dot / 2.0)).size(px(dot)).rounded_full().bg(rgb(ORANGE)));
            if !label.is_empty() {
                layer = layer.child(div().absolute().left(px(x + d / 2.0 + 6.0)).top(px(y - 12.0)).child(chip(label.clone())));
            }
            layer
        }
    }
}

/// The avatar window's content.
pub struct AvatarView {
    pub state: gpui::Entity<crate::state::AppState>,
    pub agent: gpui::Entity<super::Agent>,
    /// Where the left button went down, until it goes up or the window starts to move.
    pub pressed: Option<gpui::Point<gpui::Pixels>>,
}

impl Render for AvatarView {
    fn render(&mut self, _window: &mut Window, cx: &mut gpui::Context<Self>) -> impl IntoElement {
        let model = &self.state.read(cx).desktop_agent;
        let (style, label) = (model.avatar_style(), model.label());
        let ring = model.view().look.shows_ring(self.agent.read(cx).mic_open(), model.mode_on());
        let agent = self.agent.clone();
        // A press and a move of 4 points or more drags the flame, when no task runs. The x is never a drag.
        div()
            .id("desktop-agent-avatar")
            .size_full()
            .on_mouse_down(
                gpui::MouseButton::Left,
                cx.listener(|this, event: &gpui::MouseDownEvent, _, _| {
                    let on_x = f32::from(event.position.x) > AVATAR_W - 22.0 && f32::from(event.position.y) < 22.0;
                    this.pressed = (!on_x).then_some(event.position);
                }),
            )
            .on_mouse_up(gpui::MouseButton::Left, cx.listener(|this, _, _, _| this.pressed = None))
            .on_mouse_move(cx.listener(|this, event: &gpui::MouseMoveEvent, window, cx| {
                let Some(start) = this.pressed else { return };
                if event.pressed_button != Some(gpui::MouseButton::Left) {
                    this.pressed = None;
                    return;
                }
                let (dx, dy): (f32, f32) = ((event.position.x - start.x).into(), (event.position.y - start.y).into());
                if f64::from(dx.hypot(dy)) >= ironpet_shell_core::desktop_agent_ui::Drag::THRESHOLD && this.agent.read(cx).can_drag(cx) {
                    this.pressed = None;
                    this.agent.update(cx, |a, cx| a.drag_began(cx));
                    window.start_window_move();
                }
            }))
            .child(avatar(style, label, ring, move |_, cx| agent.update(cx, |a, cx| a.stop(cx))))
    }
}

/// The card window's content.
pub struct CardView {
    pub state: gpui::Entity<crate::state::AppState>,
    pub agent: gpui::Entity<super::Agent>,
}

impl Render for CardView {
    fn render(&mut self, window: &mut Window, cx: &mut gpui::Context<Self>) -> impl IntoElement {
        // No main window may be open, so the card picks the palette from the saved theme, as the main window does.
        let system_is_light = matches!(window.appearance(), gpui::WindowAppearance::Light | gpui::WindowAppearance::VibrantLight);
        crate::ui::set_mode(self.state.read(cx).theme.resolve(system_is_light));
        let Some(shown) = self.agent.read(cx).card_now(cx) else { return div() };
        let agent = self.agent.clone();
        let on_action: OnAction = Rc::new(move |action, window, cx| {
            agent.update(cx, |a, cx| a.act(action, window, cx));
        });
        div().size_full().child(card(&shown, !crate::ui::is_light(), on_action))
    }
}

/// The marker with its frame or point moved into the display's own coordinates.
fn shifted(marker: Marker, origin: (f64, f64)) -> Marker {
    match marker {
        Marker::Outline { mut frame, label, effect } => {
            frame.x -= origin.0;
            frame.y -= origin.1;
            Marker::Outline { frame, label, effect }
        }
        Marker::Ring { mut point, label, effect } => {
            point.x -= origin.0;
            point.y -= origin.1;
            Marker::Ring { point, label, effect }
        }
    }
}

/// The marker window's content.
pub struct MarkerView {
    pub state: gpui::Entity<crate::state::AppState>,
    /// The top left corner of the display the window covers, in screen points. The marker is drawn from there.
    pub origin: (f64, f64),
}

impl Render for MarkerView {
    fn render(&mut self, _window: &mut Window, cx: &mut gpui::Context<Self>) -> impl IntoElement {
        match self.state.read(cx).desktop_agent.marker() {
            Some(shown) => marker(&shifted(shown, self.origin)),
            None => div(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ironpet_shell_core::desktop_agent::{Point, Rect};
    use ironpet_shell_core::desktop_agent_ui::display_index;

    #[test]
    fn a_target_on_the_second_display_opens_the_marker_there_and_is_drawn_from_that_displays_corner() {
        let frames = [Rect { x: 0.0, y: 0.0, width: 1440.0, height: 900.0 }, Rect { x: 1440.0, y: 0.0, width: 1920.0, height: 1080.0 }];
        let target = Marker::Outline { frame: Rect { x: 1540.0, y: 100.0, width: 200.0, height: 40.0 }, label: "Send".into(), effect: "click".into() };
        let centre = Point { x: 1640.0, y: 120.0 };
        let index = display_index(centre, &frames).unwrap();
        assert_eq!(index, 1);
        let origin = (frames[index].x, frames[index].y);
        match shifted(target, origin) {
            Marker::Outline { frame, .. } => assert_eq!((frame.x, frame.y), (100.0, 100.0)),
            _ => panic!("an outline"),
        }
        match shifted(Marker::Ring { point: Point { x: 1500.0, y: 50.0 }, label: String::new(), effect: String::new() }, origin) {
            Marker::Ring { point, .. } => assert_eq!((point.x, point.y), (60.0, 50.0)),
            _ => panic!("a ring"),
        }
    }
}
