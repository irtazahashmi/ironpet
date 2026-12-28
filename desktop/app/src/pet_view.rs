//! The pet window: transparent, borderless, always on top. It plays the idle row of the host's sprite sheet.

use std::time::Instant;

use gpui::{
    div, img, prelude::*, px, rgb, Context, Entity, MouseButton, MouseDownEvent, MouseMoveEvent, Pixels, SharedString,
    Point, Window, WindowControlArea,
};
use ironpet_shell_core::atlas::AtlasRow;

use crate::state::AppState;

pub const PET_WIDTH: f32 = 144.0;
pub const PET_HEIGHT: f32 = 156.0;
/// How far the pointer travels with the button down before a press is a drag and not a click.
const DRAG_DISTANCE: f32 = 4.0;

type ClickHandler = Box<dyn Fn(&mut Window, &mut gpui::App)>;

pub struct PetView {
    state: Entity<AppState>,
    started: Instant,
    pressed_at: Option<Point<Pixels>>,
    on_click: ClickHandler,
}

impl PetView {
    pub fn new(
        state: Entity<AppState>,
        on_click: impl Fn(&mut Window, &mut gpui::App) + 'static,
        cx: &mut Context<Self>,
    ) -> Self {
        cx.observe(&state, |_, _, cx| cx.notify()).detach();
        Self {
            state,
            started: Instant::now(),
            pressed_at: None,
            on_click: Box::new(on_click),
        }
    }

    fn row_for(mood: &str) -> AtlasRow {
        match mood {
            "working" | "running" | "busy" => AtlasRow::running(),
            "waiting" | "needsInput" | "attention" => AtlasRow::waiting(),
            "failed" | "error" => AtlasRow::failed(),
            "done" => AtlasRow::jumping(),
            "review" => AtlasRow::review(),
            _ => AtlasRow::idle(),
        }
    }
}

impl Render for PetView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let state = self.state.read(cx);
        let row = state
            .pet
            .as_ref()
            .map(|p| Self::row_for(&p.mood))
            .unwrap_or_else(AtlasRow::idle);
        let frame = state.sheet.as_ref().and_then(|sheet| {
            let frames = sheet
                .frames(&row)
                .or_else(|| sheet.frames(&AtlasRow::idle()))?;
            let row = if sheet.frames(&row).is_some() {
                row.clone()
            } else {
                AtlasRow::idle()
            };
            frames
                .get(row.frame_at(self.started.elapsed().as_secs_f64()))
                .cloned()
        });
        // The sheet animates, so ask for the next frame as soon as this one is drawn.
        window.request_animation_frame();

        let body = div()
            .id("pet")
            .size_full()
            // Windows has no `start_window_move`. It drags a window by the caption hit test, which this area answers. A click
            // without movement still reaches `on_click` as a non-client click.
            .window_control_area(WindowControlArea::Drag)
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|this, event: &MouseDownEvent, _, _| {
                    this.pressed_at = Some(event.position);
                }),
            )
            .on_mouse_move(cx.listener(|this, event: &MouseMoveEvent, window, _| {
                if event.pressed_button != Some(MouseButton::Left) {
                    return;
                }
                if let Some(start) = this.pressed_at {
                    let dx: f32 = (event.position.x - start.x).into();
                    let dy: f32 = (event.position.y - start.y).into();
                    if dx.hypot(dy) > DRAG_DISTANCE {
                        this.pressed_at = None;
                        window.start_window_move();
                    }
                }
            }))
            .on_click(cx.listener(|this, _, window, cx| {
                this.pressed_at = None;
                (this.on_click)(window, cx);
            }));
        let badge = state.pet.as_ref().and_then(|p| p.badge_label().map(|label| (label, p.mood != "done")));
        let body = match frame {
            Some(frame) => body.child(img(frame).w(px(PET_WIDTH)).h(px(PET_HEIGHT))),
            None => body,
        };
        // The count of sessions that wait for the user, as the Mac pet's badge: a red dot at the pet's top right.
        match badge {
            Some((label, urgent)) => {
                let colour = if urgent { 0xE5484D } else { 0x30A46C };
                body.relative().child(
                    div()
                        .absolute()
                        .top(px(4.0))
                        .right(px(4.0))
                        .min_w(px(18.0))
                        .h(px(18.0))
                        .px_1()
                        .flex()
                        .items_center()
                        .justify_center()
                        .rounded_full()
                        .bg(rgb(colour))
                        .text_size(px(11.0))
                        .text_color(rgb(0xFFFFFF))
                        .child(SharedString::from(label)),
                )
            }
            None => body,
        }
    }
}
