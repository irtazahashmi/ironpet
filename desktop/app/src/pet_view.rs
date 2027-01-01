//! The pet window: transparent, borderless, always on top. It plays the idle row of the host's sprite sheet.

use std::time::Instant;

use gpui::{
    div, img, prelude::*, px, rgb, Context, Entity, MouseButton, MouseDownEvent, MouseMoveEvent, Pixels, SharedString,
    Point, Window, WindowControlArea,
};
use ironpet_shell_core::atlas::AtlasRow;

use crate::state::AppState;

/// The badge's size and its distance from the corner at Medium (the 0.6 scale). Every size multiplies them by `scale / 0.6`, so the
/// badge keeps its place on the pet's corner.
const BADGE_DIAMETER: f32 = 18.0;
const BADGE_INSET: f32 = 4.0;
/// How far the pointer travels with the button down before a press is a drag and not a click.
const DRAG_DISTANCE: f32 = 4.0;

type ClickHandler = Box<dyn Fn(&mut Window, &mut gpui::App)>;
type MenuHandler = Box<dyn Fn(&mut Window, Point<Pixels>, &mut gpui::App)>;

pub struct PetView {
    state: Entity<AppState>,
    started: Instant,
    pressed_at: Option<Point<Pixels>>,
    on_click: ClickHandler,
    on_context_menu: Option<MenuHandler>,
    /// The timer for the next frame change. A new render replaces it.
    next_frame: Option<gpui::Task<()>>,
    /// The wait before the spot the window stopped at is saved. Another move replaces it, so a drag writes the file once, when it ends.
    save_spot: Option<gpui::Task<()>>,
    /// The window's bounds change for a drag, a resize and a move by the system. This keeps the subscription alive.
    _bounds_watch: Option<gpui::Subscription>,
}

/// How long the window stays still before its spot is saved. GPUI does not report the end of a native window move, so a drag
/// ends when the bounds stop changing.
const SAVE_SPOT_AFTER: std::time::Duration = std::time::Duration::from_millis(500);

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
            on_context_menu: None,
            next_frame: None,
            save_spot: None,
            _bounds_watch: None,
        }
    }

    /// Saves where the window rests after it moves, so the pet opens there after a restart.
    pub fn remember_spot(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self._bounds_watch = Some(cx.observe_window_bounds(window, |this, window, cx| {
            let origin = window.bounds().origin;
            let origin = (f32::from(origin.x).round() as i32, f32::from(origin.y).round() as i32);
            let display = window.display(cx).and_then(|d| d.uuid().ok()).map(|u| u.to_string());
            this.save_spot = Some(cx.spawn(async move |this, cx| {
                cx.background_executor().timer(SAVE_SPOT_AFTER).await;
                let _ = this.update(cx, |this, cx| {
                    this.state.update(cx, |state, _| state.set_pet_origin(origin, display.clone()));
                });
            }));
        }));
    }

    /// What a right-click on the pet does, given where the click was in the pet window.
    pub fn on_context_menu(mut self, handler: impl Fn(&mut Window, Point<Pixels>, &mut gpui::App) + 'static) -> Self {
        self.on_context_menu = Some(Box::new(handler));
        self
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
    fn render(&mut self, _window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let state = self.state.read(cx);
        let (pet_width, pet_height) = state.pet_size.window();
        let k = state.pet_size.scale() / ironpet_shell_core::desktop_settings::PetSize::Medium.scale();
        let row = state
            .pet
            .as_ref()
            .map(|p| Self::row_for(&p.mood))
            .unwrap_or_else(AtlasRow::idle);
        let waiting = state.waiting.count();
        let state_badge = state.pet.as_ref().and_then(|p| p.badge_label().map(|label| (label, p.mood != "done")));
        let mut elapsed = self.started.elapsed().as_secs_f64();
        // A trick from a `pet.trick` event plays its rows from their first frame, then the pet goes back to its mood.
        let mut row = row;
        let mut trick_left = None;
        let mut playing = false;
        if let Some(trick) = &state.trick {
            let since = trick.started.elapsed().as_secs_f64();
            if let Some((step, into)) = ironpet_shell_core::tricks::step_at(&trick.steps, since) {
                playing = true;
                row = step.row.clone();
                elapsed = into;
                trick_left = Some((step.seconds - into).max(0.0));
            }
        }
        let mut until_next = None;
        let frame = state.sheet.as_ref().and_then(|sheet| {
            // A sheet without the Mac's drinking and stretching rows plays waving for them, as the Mac does for a Codex sheet.
            let missing = if playing { AtlasRow::waving() } else { AtlasRow::idle() };
            let frames = sheet.frames(&row).or_else(|| sheet.frames(&missing)).or_else(|| sheet.frames(&AtlasRow::idle()))?;
            let row = if sheet.frames(&row).is_some() {
                row.clone()
            } else if sheet.frames(&missing).is_some() {
                missing
            } else {
                AtlasRow::idle()
            };
            until_next = row.seconds_until_next_frame(elapsed);
            frames.get(row.frame_at(elapsed)).cloned()
        });
        // The next step starts, or the trick ends, at the end of the step.
        if let Some(left) = trick_left {
            until_next = Some(until_next.map_or(left, |next| next.min(left)) + 0.001);
        }
        // Draw again when the frame changes, not at every display refresh: a sheet frame lasts 120 to 280 ms.
        self.next_frame = until_next.map(|seconds| {
            cx.spawn(async move |this, cx| {
                cx.background_executor().timer(std::time::Duration::from_secs_f64(seconds)).await;
                let _ = this.update(cx, |_, cx| cx.notify());
            })
        });

        let body = div()
            .id("pet")
            .relative()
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
            .on_mouse_down(
                MouseButton::Right,
                cx.listener(|this, event: &MouseDownEvent, window, cx| {
                    if let Some(open) = &this.on_context_menu {
                        open(window, event.position, cx);
                    }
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
        // The host's badge, or the count of what waits for the person when the host has none.
        let badge = state_badge.or_else(|| (waiting > 0).then(|| (waiting.to_string(), true)));
        let body = match frame {
            Some(frame) => body.child(img(frame).w(px(pet_width)).h(px(pet_height))),
            None => body,
        };
        // The count of sessions that wait for the user, as the Mac pet's badge: a red dot at the pet's top right.
        match badge {
            Some((label, urgent)) => {
                let colour = if urgent { 0xE5484D } else { 0x30A46C };
                body.relative().child(
                    div()
                        .debug_selector(|| "pet-badge".to_string())
                        .absolute()
                        .top(px(BADGE_INSET * k))
                        .right(px(BADGE_INSET * k))
                        .min_w(px(BADGE_DIAMETER * k))
                        .h(px(BADGE_DIAMETER * k))
                        .px_1()
                        .flex()
                        .items_center()
                        .justify_center()
                        .rounded_full()
                        .bg(rgb(colour))
                        .text_size(px(11.0 * k))
                        .text_color(rgb(0xFFFFFF))
                        .child(SharedString::from(label)),
                )
            }
            None => body,
        }
    }
}
