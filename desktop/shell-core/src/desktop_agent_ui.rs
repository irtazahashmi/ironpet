//! The pure rules of the voice agent's ink, chip and flame drag, after `DesktopDrawingOverlay`, `DesktopTaskChip`,
//! `DesktopFlameHome` and `DesktopFlameDrag` of the Mac app. Screen points are y down from the first display's top left corner.

use crate::desktop_agent::{Chip, FlameHome, Ink, InkShape, Point, Rect};

/// Seconds the big message stays before it fades, and the seconds it takes to fade.
pub const MESSAGE_HOLD: f64 = 3.0;
pub const FADE_OUT: f64 = 0.8;

/// Whether the big message is on screen, holding or fading, `elapsed` seconds after it showed. While it is, it can be closed.
pub fn message_closeable(elapsed: f64) -> bool {
    (0.0..MESSAGE_HOLD + FADE_OUT).contains(&elapsed)
}

/// The message's opacity: 1 while it holds, then down to 0 over the fade.
pub fn message_opacity(elapsed: f64) -> f32 {
    if elapsed <= MESSAGE_HOLD {
        1.0
    } else {
        (1.0 - (elapsed - MESSAGE_HOLD) / FADE_OUT).clamp(0.0, 1.0) as f32
    }
}

/// The point a shape sits at, to pick its display.
pub fn shape_anchor(shape: &InkShape) -> Option<Point> {
    shape.rect.map(|r| r.center()).or_else(|| shape.points.last().copied())
}

/// The index of the frame holding the point, or the nearest one when it is on none.
pub fn display_index(point: Point, frames: &[Rect]) -> Option<usize> {
    if let Some(hit) = frames.iter().position(|f| f.contains(point.x, point.y)) {
        return Some(hit);
    }
    let distance = |f: &Rect| {
        let dx = (f.x - point.x).max(0.0).max(point.x - (f.x + f.width));
        let dy = (f.y - point.y).max(0.0).max(point.y - (f.y + f.height));
        dx * dx + dy * dy
    };
    (0..frames.len()).min_by(|&a, &b| distance(&frames[a]).total_cmp(&distance(&frames[b])))
}

/// What one display's window draws.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct DisplayInk {
    /// Indexes into the ink's shapes.
    pub shapes: Vec<usize>,
    pub message: bool,
}

/// Sorts the marks onto the displays: each shape to the display of its anchor, the message to the display that holds the middle of
/// the window it is about (else the first display).
pub fn split_by_display(ink: &Ink, frames: &[Rect]) -> Vec<DisplayInk> {
    let mut out = vec![DisplayInk::default(); frames.len()];
    for (i, shape) in ink.shapes.iter().enumerate() {
        if let Some(index) = shape_anchor(shape).and_then(|p| display_index(p, frames)) {
            out[index].shapes.push(i);
        }
    }
    if ink.message.is_some() && !frames.is_empty() {
        let at = ink.window.map(|w| w.center()).unwrap_or(Point { x: frames[0].x + 1.0, y: frames[0].y + 1.0 });
        if let Some(index) = display_index(at, frames) {
            out[index].message = true;
        }
    }
    out
}

/// The big message's pad in its display's own coordinates: the text plus 68 and 36 points, centred, its middle 30 % up from the
/// bottom, and 20 points short of each edge at most. `text_width` is the text's width at 54 points.
pub fn message_pad(text_width: f64, display_width: f64, display_height: f64) -> Rect {
    let width = (text_width.ceil() + 68.0).min(display_width - 40.0);
    let height = 65.0 + 36.0;
    Rect { x: display_width / 2.0 - width / 2.0, y: display_height * 0.7 - height / 2.0, width, height }
}

/// A guess of the message's width at 54 points, heavy: about 0.56 em per character.
pub fn message_text_width(text: &str) -> f64 {
    text.chars().count() as f64 * 54.0 * 0.56
}

/// Where the pointer shows the x: the pad grown by 8 points.
pub fn message_close_area(pad: &Rect) -> Rect {
    pad.grown(8.0)
}

/// The x's hit rectangle: 24 by 24 points, centred 16 points in from the pad's top right corner.
pub fn message_close_button(pad: &Rect) -> Rect {
    Rect { x: pad.x + pad.width - 16.0 - 12.0, y: pad.y + 16.0 - 12.0, width: 24.0, height: 24.0 }
}

/// What the chip says: the task, and under it the running time and the stated end.
#[derive(Debug, Clone, PartialEq)]
pub struct ChipLines {
    pub title: String,
    pub detail: Option<String>,
}

/// "12 min", "1 h 5 min", or "under 1 min".
pub fn running_text(seconds: f64) -> String {
    let minutes = (seconds / 60.0).max(0.0) as i64;
    if minutes < 1 {
        "under 1 min".to_string()
    } else if minutes < 60 {
        format!("{minutes} min")
    } else if minutes % 60 == 0 {
        format!("{} h", minutes / 60)
    } else {
        format!("{} h {} min", minutes / 60, minutes % 60)
    }
}

impl Chip {
    /// The chip's two lines `now` seconds since 1970.
    pub fn lines(&self, now: f64) -> ChipLines {
        let time = self.show_time.then(|| running_text(now - self.started_at));
        let until = self.until.as_ref().map(|u| format!("until {u}"));
        let detail = [time, until].into_iter().flatten().collect::<Vec<_>>().join(", ");
        ChipLines { title: self.title.clone(), detail: (!detail.is_empty()).then_some(detail) }
    }
}

/// A display for the flame's spot: its UUID in upper case, its visible frame and whether it is the main one.
#[derive(Debug, Clone, PartialEq)]
pub struct Display {
    pub id: String,
    pub visible: Rect,
    pub is_main: bool,
}

/// The room under the flame for its label: 24 high, a gap of 6 and an inset of 4.
pub const LABEL_ROOM: f64 = 34.0;

/// The flame's centre kept inside its display: 4 points from each edge, with room for the label under it.
pub fn clamp_flame(point: Point, display: &Rect) -> Point {
    let (half_w, half_h, margin) = (12.0, 14.0, 4.0);
    let min_x = display.x + margin + half_w;
    let max_x = (display.x + display.width - margin - half_w).max(min_x);
    let min_y = display.y + margin + half_h;
    let max_y = (display.y + display.height - LABEL_ROOM - half_h).max(min_y);
    Point { x: point.x.clamp(min_x, max_x), y: point.y.clamp(min_y, max_y) }
}

impl FlameHome {
    /// The spot for a flame dropped with its centre at `point`: the display it is on (else the nearest one) and the fractions there.
    pub fn make(point: Point, displays: &[Display]) -> Option<FlameHome> {
        let frames: Vec<Rect> = displays.iter().map(|d| d.visible).collect();
        let display = &displays[display_index(point, &frames)?];
        let v = display.visible;
        if v.width <= 0.0 || v.height <= 0.0 {
            return None;
        }
        let unit = |value: f64| value.clamp(0.0, 1.0);
        Some(FlameHome { display_id: display.id.clone(), x: unit((point.x - v.x) / v.width), y: unit((v.y + v.height - point.y) / v.height) })
    }

    /// The spot in screen points: its display, else the main one (else the first), at the same fractions, inside the frame.
    pub fn resolve(&self, displays: &[Display]) -> Option<Point> {
        let display = displays
            .iter()
            .find(|d| d.id.eq_ignore_ascii_case(&self.display_id))
            .or_else(|| displays.iter().find(|d| d.is_main))
            .or_else(|| displays.first())?;
        let v = display.visible;
        Some(clamp_flame(Point { x: v.x + self.x * v.width, y: v.y + v.height - self.y * v.height }, &v))
    }
}

/// One drag of the flame: under `THRESHOLD` points before the end it is a click.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Drag {
    start: Point,
    moved: f64,
}

impl Drag {
    pub const THRESHOLD: f64 = 4.0;

    pub fn new(start: Point) -> Self {
        Drag { start, moved: 0.0 }
    }

    /// The pointer is now at `at`. True once this is a drag.
    pub fn moved_to(&mut self, at: Point) -> bool {
        self.moved = self.moved.max((at.x - self.start.x).hypot(at.y - self.start.y));
        self.is_drag()
    }

    pub fn is_drag(&self) -> bool {
        self.moved >= Self::THRESHOLD
    }
}

/// Where the avatar window goes so that the circle's centre is at `center`, kept inside `display`. `circle` is the circle's centre
/// from the window's top left corner.
pub fn avatar_rect(center: Point, size: (f64, f64), circle: (f64, f64), display: &Rect) -> Rect {
    let x = (center.x - circle.0).clamp(display.x, (display.x + display.width - size.0).max(display.x));
    let y = (center.y - circle.1).clamp(display.y, (display.y + display.height - size.1).max(display.y));
    Rect { x, y, width: size.0, height: size.1 }
}

/// The centre of the circle for an avatar window at `window`.
pub fn circle_center(window: &Rect, circle: (f64, f64)) -> Point {
    Point { x: window.x + circle.0, y: window.y + circle.1 }
}

/// Stacks windows of the given (width, height) beside the avatar, nearest first, right edges level with the avatar's. They go above
/// it, or below it when the display has no room above.
pub fn stack_beside(avatar: &Rect, display: &Rect, sizes: &[(f64, f64)], gap: f64) -> Vec<Rect> {
    let total: f64 = sizes.iter().map(|s| s.1).sum::<f64>() + gap * sizes.len() as f64;
    let above = avatar.y - total >= display.y;
    let mut edge = if above { avatar.y } else { avatar.y + avatar.height };
    sizes
        .iter()
        .map(|&(width, h)| {
            let x = (avatar.x + avatar.width - width).clamp(display.x, (display.x + display.width - width).max(display.x));
            if above {
                edge -= gap + h;
                Rect { x, y: edge, width, height: h }
            } else {
                let rect = Rect { x, y: edge + gap, width, height: h };
                edge += gap + h;
                rect
            }
        })
        .collect()
}

/// Which side of the pet the resting flame is on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Side {
    Left,
    Right,
}

/// The size of the resting flame's frame, its gap to the pet's edge, how far above the pet's bottom its centre is, its margin to the
/// display and how far past the display's middle the pet goes before the flame changes side. After `DesktopHelperPlacement`.
const REST_SIZE: f64 = 40.0;
const REST_GAP: f64 = 4.0;
const REST_LIFT: f64 = 18.0;
const REST_MARGIN: f64 = 4.0;
const REST_HYSTERESIS: f64 = 24.0;

fn overlap(a: &Rect, b: &Rect) -> f64 {
    let w = (a.x + a.width).min(b.x + b.width) - a.x.max(b.x);
    let h = (a.y + a.height).min(b.y + b.height) - a.y.max(b.y);
    if w > 0.0 && h > 0.0 { w * h } else { 0.0 }
}

/// The display the pet overlaps most, else the one whose centre is nearest the pet's centre.
fn display_of_pet<'a>(pet: &Rect, displays: &'a [Rect]) -> Option<&'a Rect> {
    let best = displays.iter().max_by(|a, b| overlap(a, pet).total_cmp(&overlap(b, pet)))?;
    if overlap(best, pet) > 0.0 {
        return Some(best);
    }
    let (px, py) = (pet.x + pet.width / 2.0, pet.y + pet.height / 2.0);
    let distance = |d: &Rect| (d.x + d.width / 2.0 - px).powi(2) + (d.y + d.height / 2.0 - py).powi(2);
    displays.iter().min_by(|a, b| distance(a).total_cmp(&distance(b)))
}

/// Where the flame rests beside the pet, after `DesktopHelperPlacement.place`, in y-down points. It returns the flame's centre and its
/// side. The flame is on the side of the pet that faces the middle of the pet's display, and keeps its side until the pet is 24 points
/// past the middle. Without displays the flame sits beside the pet, unclamped.
pub fn rest_spot(pet: Rect, displays: &[Rect], current: Option<Side>) -> (Point, Side) {
    let screen = display_of_pet(&pet, displays);
    let pet_mid = pet.x + pet.width / 2.0;
    let mut side = Side::Right;
    if let Some(s) = screen {
        let middle = s.x + s.width / 2.0;
        side = match current {
            Some(Side::Left) => if pet_mid < middle - REST_HYSTERESIS { Side::Right } else { Side::Left },
            Some(Side::Right) => if pet_mid > middle + REST_HYSTERESIS { Side::Left } else { Side::Right },
            None => if pet_mid >= middle { Side::Left } else { Side::Right },
        };
    } else if let Some(c) = current {
        side = c;
    }
    let mut x = if side == Side::Right { pet.x + pet.width + REST_GAP } else { pet.x - REST_GAP } - REST_SIZE / 2.0;
    // AppKit puts the centre 18 above the pet's bottom edge, which is 18 up from the bottom in y-down.
    let mut y = pet.y + pet.height - REST_LIFT - REST_SIZE / 2.0;
    if let Some(s) = screen {
        let bottom = s.y + s.height;
        // The frame's bottom edge, measured up from the display's bottom, keeps room for the label under the flame (28 high, centred).
        let up = bottom - (y + REST_SIZE);
        let room = LABEL_ROOM + 14.0 - REST_SIZE / 2.0;
        let lowest = REST_MARGIN.max(room.min(s.height - REST_MARGIN - REST_SIZE));
        let highest = (s.height - REST_MARGIN - REST_SIZE).max(lowest);
        y = bottom - up.clamp(lowest, highest) - REST_SIZE;
        let min_x = s.x + REST_MARGIN;
        x = x.clamp(min_x, (s.x + s.width - REST_MARGIN - REST_SIZE).max(min_x));
    }
    (Point { x: x + REST_SIZE / 2.0, y: y + REST_SIZE / 2.0 }, side)
}

/// Where the flame rests: its saved spot whatever the pet does, else beside the pet, else `None` (the caller's default spot). The
/// side is kept for the next call.
pub fn rest_center(home: Option<Point>, pet: Option<Rect>, displays: &[Rect], side: &mut Option<Side>) -> Option<Point> {
    if home.is_some() {
        return home;
    }
    let (spot, now) = rest_spot(pet?, displays, *side);
    *side = Some(now);
    Some(spot)
}

/// Where the flame's centre goes to reach the point the server named: 14 points right and 14 up from it (the Mac's `flameFlies`),
/// kept inside the display that holds it (else the first).
pub fn flame_target(flame: Point, displays: &[Rect]) -> Point {
    let target = Point { x: flame.x + 14.0, y: flame.y - 14.0 };
    match displays.iter().find(|d| d.contains(target.x, target.y)).or(displays.first()) {
        Some(display) => clamp_flame(target, display),
        None => target,
    }
}

/// Seconds the flame takes to fly to an element.
pub const FLY_SECONDS: f64 = 0.2;
/// The points of one flight, each its own step of `FLY_SECONDS / FLY_STEPS`.
pub const FLY_STEPS: usize = 12;

/// The points the flame passes from `from` to `to`, the last being `to`. With Reduce Motion it is one step.
pub fn flight(from: Point, to: Point, reduce_motion: bool) -> Vec<Point> {
    if reduce_motion || from == to {
        return vec![to];
    }
    (1..=FLY_STEPS)
        .map(|i| {
            let t = i as f64 / FLY_STEPS as f64;
            // Ease in and out.
            let e = t * t * (3.0 - 2.0 * t);
            Point { x: from.x + (to.x - from.x) * e, y: from.y + (to.y - from.y) * e }
        })
        .collect()
}

/// The drawing's opacity `elapsed` seconds after it began to fade: 1 down to 0 over `FADE_OUT`, ease in (slow first).
pub fn ink_fade_opacity(elapsed: f64) -> f32 {
    let t = (elapsed / FADE_OUT).clamp(0.0, 1.0);
    (1.0 - t * t) as f32
}

/// What happens to the drawing's windows when the ink the server shows changes from `before` to `after` (id and whether it has a
/// message). The drawing ending fades them out. Any other change, a new drawing or one without its message, replaces them at once.
pub fn ink_change_fades(before: Option<(i64, bool)>, after: Option<(i64, bool)>, has_windows: bool) -> bool {
    before.is_some() && after.is_none() && has_windows
}

/// The circle's side and the grow of its hit area.
const CIRCLE_SIZE: f64 = 56.0;
const HIT_GROW: f64 = 8.0;

/// Whether the avatar window takes the mouse at `at` (window coordinates): on the circle's 56 by 56 frame grown by 8, or on the x.
/// `circle_at` is the circle's centre in the window, and `x_button` the x's frame.
pub fn avatar_hit(at: Point, circle_at: (f64, f64), x_button: &Rect) -> bool {
    let circle = Rect { x: circle_at.0 - CIRCLE_SIZE / 2.0, y: circle_at.1 - CIRCLE_SIZE / 2.0, width: CIRCLE_SIZE, height: CIRCLE_SIZE };
    circle.grown(HIT_GROW).contains(at.x, at.y) || x_button.contains(at.x, at.y)
}

/// The circle's frame at its centre: what the agent's clicks must not land on while the flame is away from rest.
pub fn circle_frame(center: Point) -> Rect {
    Rect { x: center.x - CIRCLE_SIZE / 2.0, y: center.y - CIRCLE_SIZE / 2.0, width: CIRCLE_SIZE, height: CIRCLE_SIZE }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rect(x: f64, y: f64, w: f64, h: f64) -> Rect {
        Rect { x, y, width: w, height: h }
    }
    fn pt(x: f64, y: f64) -> Point {
        Point { x, y }
    }
    fn two_displays() -> Vec<Display> {
        vec![
            Display { id: "AAAA".into(), visible: rect(0.0, 25.0, 1440.0, 800.0), is_main: true },
            Display { id: "BBBB".into(), visible: rect(1440.0, 0.0, 1920.0, 1080.0), is_main: false },
        ]
    }

    #[test]
    fn each_mark_goes_to_the_display_it_is_on_and_the_message_to_the_one_with_its_window() {
        let frames = [rect(0.0, 0.0, 1440.0, 900.0), rect(1440.0, 0.0, 1920.0, 1080.0)];
        let ink = Ink {
            id: 1,
            shapes: vec![
                InkShape { rect: Some(rect(100.0, 100.0, 50.0, 20.0)), ..Default::default() },
                InkShape { points: vec![pt(1500.0, 10.0), pt(1700.0, 40.0)], ..Default::default() },
            ],
            message: Some("Here".into()),
            window: Some(rect(1500.0, 100.0, 800.0, 600.0)),
        };
        let split = split_by_display(&ink, &frames);
        assert_eq!(split[0], DisplayInk { shapes: vec![0], message: false });
        assert_eq!(split[1], DisplayInk { shapes: vec![1], message: true });
        // A point just outside every display goes to the nearest.
        assert_eq!(display_index(pt(-3.0, 10.0), &frames), Some(0));
        let no_window = Ink { message: Some("Hi".into()), ..Default::default() };
        assert!(split_by_display(&no_window, &frames)[0].message);
    }

    #[test]
    fn the_message_can_be_closed_while_it_holds_and_fades() {
        assert!(message_closeable(0.0));
        assert!(message_closeable(3.7));
        assert!(!message_closeable(3.8));
        assert!(!message_closeable(-1.0));
        assert_eq!(message_opacity(2.0), 1.0);
        assert!((message_opacity(3.4) - 0.5).abs() < 1e-6);
        assert_eq!(message_opacity(9.0), 0.0);
    }

    #[test]
    fn the_message_pad_is_centred_capped_and_has_its_x_in_the_top_right() {
        let pad = message_pad(200.0, 1440.0, 900.0);
        assert_eq!(pad.width, 268.0);
        assert!((pad.x + pad.width / 2.0 - 720.0).abs() < 1e-9);
        assert!((pad.y + pad.height / 2.0 - 630.0).abs() < 1e-9, "its middle is 30 % up from the bottom");
        assert_eq!(message_pad(5000.0, 1440.0, 900.0).width, 1400.0);
        let x = message_close_button(&pad);
        assert_eq!((x.width, x.height), (24.0, 24.0));
        assert!((x.x + 12.0 - (pad.x + pad.width - 16.0)).abs() < 1e-9);
        assert!(message_close_area(&pad).contains(pad.x - 7.0, pad.y - 7.0));
        assert!(!message_close_area(&pad).contains(pad.x - 9.0, pad.y));
    }

    #[test]
    fn the_chip_shows_the_task_the_time_when_it_is_on_and_the_stated_end() {
        let chip = Chip { id: "1".into(), title: "Fill in the form".into(), started_at: 1000.0, until: None, show_time: false };
        assert_eq!(chip.lines(5000.0), ChipLines { title: "Fill in the form".into(), detail: None });
        let timed = Chip { show_time: true, ..chip.clone() };
        assert_eq!(timed.lines(1000.0 + 30.0).detail.as_deref(), Some("under 1 min"));
        assert_eq!(timed.lines(1000.0 + 12.0 * 60.0).detail.as_deref(), Some("12 min"));
        assert_eq!(timed.lines(1000.0 + 65.0 * 60.0).detail.as_deref(), Some("1 h 5 min"));
        assert_eq!(timed.lines(1000.0 + 120.0 * 60.0).detail.as_deref(), Some("2 h"));
        let until = Chip { until: Some("game over".into()), ..timed };
        assert_eq!(until.lines(1000.0 + 120.0).detail.as_deref(), Some("2 min, until game over"));
        let only_end = Chip { show_time: false, ..until };
        assert_eq!(only_end.lines(0.0).detail.as_deref(), Some("until game over"));
    }

    #[test]
    fn marks_the_server_draws_from_this_computers_own_frames_land_on_the_display_those_frames_are_on() {
        // This computer has a second display to the left of the first, so its frames have negative x. The server takes element frames
        // from the app's `desktop_read` unchanged and pads a box by 6 points, so the mark's middle is the element's middle.
        let displays = [Rect { x: 0.0, y: 0.0, width: 1440.0, height: 900.0 }, Rect { x: -1920.0, y: -100.0, width: 1920.0, height: 1080.0 }];
        let element = Rect { x: -1500.0, y: 300.0, width: 80.0, height: 30.0 };
        let padded = Rect { x: element.x - 6.0, y: element.y - 6.0, width: element.width + 12.0, height: element.height + 12.0 };
        let ink = Ink {
            id: 1,
            shapes: vec![InkShape { kind: Default::default(), rect: Some(padded), points: vec![], label: String::new(), number: 0 }],
            message: Some("Here".into()),
            window: Some(Rect { x: -1700.0, y: 100.0, width: 600.0, height: 400.0 }),
        };
        let split = split_by_display(&ink, &displays);
        assert!(split[0].shapes.is_empty() && !split[0].message);
        assert_eq!(split[1].shapes, vec![0], "the mark is drawn on the display the element is on, not on the first one");
        assert!(split[1].message, "the message goes to the display of the window");
        assert_eq!(padded.center(), element.center());
    }

    #[test]
    fn a_dropped_flame_is_saved_as_fractions_of_its_display_and_comes_back_there() {
        let displays = two_displays();
        // The middle of the right display, a quarter up from its bottom.
        let home = FlameHome::make(pt(1440.0 + 960.0, 1080.0 - 270.0), &displays).unwrap();
        assert_eq!(home.display_id, "BBBB");
        assert!((home.x - 0.5).abs() < 1e-9 && (home.y - 0.25).abs() < 1e-9);
        let back = home.resolve(&displays).unwrap();
        assert!((back.x - 2400.0).abs() < 1e-6 && (back.y - 810.0).abs() < 1e-6);
        // A display that is gone falls back to the main one. The match ignores case.
        let gone = FlameHome { display_id: "CCCC".into(), x: 0.5, y: 0.5 };
        assert_eq!(gone.resolve(&displays).unwrap().x, 720.0);
        let lower = FlameHome { display_id: "bbbb".into(), ..home };
        assert!(lower.resolve(&displays).unwrap().x > 1440.0);
        assert_eq!(FlameHome::make(pt(0.0, 0.0), &[]), None);
    }

    #[test]
    fn a_spot_at_an_edge_stays_inside_the_display_with_room_for_the_label() {
        let v = rect(0.0, 0.0, 1000.0, 800.0);
        assert_eq!(clamp_flame(pt(-50.0, -50.0), &v), pt(16.0, 18.0));
        assert_eq!(clamp_flame(pt(5000.0, 5000.0), &v), pt(984.0, 800.0 - 34.0 - 14.0));
        assert_eq!(clamp_flame(pt(500.0, 400.0), &v), pt(500.0, 400.0));
    }

    #[test]
    fn under_four_points_is_a_click_and_from_four_on_a_drag() {
        let mut drag = Drag::new(pt(100.0, 100.0));
        assert!(!drag.moved_to(pt(102.0, 102.0)));
        assert!(!drag.is_drag());
        assert!(drag.moved_to(pt(104.0, 100.0)));
        assert!(drag.moved_to(pt(100.0, 100.0)), "coming back does not make it a click again");
    }

    #[test]
    fn the_flame_drags_only_while_it_shows_and_no_task_runs() {
        use crate::desktop_agent::{AgentModel, View};
        let view = |json: &str| serde_json::from_str::<View>(json).unwrap();
        let mut model = AgentModel::new();
        assert!(!model.can_drag(), "nothing shows");
        model.apply(view(r#"{"revision":1,"mode":"finished","look":"done"}"#));
        assert!(model.can_drag());
        model.apply(view(r#"{"revision":2,"mode":"listening","look":"listening"}"#));
        assert!(model.can_drag());
        model.apply(view(r#"{"revision":3,"mode":"working","look":"thinking"}"#));
        assert!(!model.can_drag());
        model.apply(view(r#"{"revision":4,"mode":"finished","look":"done","chip":{"id":"1","title":"x"}}"#));
        assert!(!model.can_drag(), "a task still runs");
    }

    #[test]
    fn the_avatar_window_follows_the_circle_and_stays_on_its_display() {
        let display = rect(0.0, 0.0, 1000.0, 800.0);
        let r = avatar_rect(pt(500.0, 400.0), (220.0, 100.0), (183.0, 37.0), &display);
        assert_eq!((r.x, r.y), (317.0, 363.0));
        assert_eq!(circle_center(&r, (183.0, 37.0)), pt(500.0, 400.0));
        let edge = avatar_rect(pt(999.0, 2.0), (220.0, 100.0), (183.0, 37.0), &display);
        assert_eq!((edge.x, edge.y), (780.0, 0.0));
    }

    #[test]
    fn the_chip_and_the_card_stack_above_the_avatar_or_below_it_at_the_top() {
        let display = rect(0.0, 0.0, 1000.0, 800.0);
        let avatar = rect(700.0, 600.0, 220.0, 100.0);
        let above = stack_beside(&avatar, &display, &[(250.0, 50.0), (330.0, 80.0)], 10.0);
        assert_eq!(above[0].y, 540.0);
        assert_eq!(above[1].y, 450.0);
        assert_eq!(above[0].x + above[0].width, 920.0);
        assert_eq!(above[0].width, 250.0);
        let top = rect(700.0, 10.0, 220.0, 100.0);
        let below = stack_beside(&top, &display, &[(250.0, 50.0), (330.0, 80.0)], 10.0);
        assert_eq!(below[0].y, 120.0);
        assert_eq!(below[1].y, 180.0);
        // A window that would pass the left edge is pushed in.
        let left = stack_beside(&rect(0.0, 600.0, 220.0, 100.0), &display, &[(330.0, 50.0)], 10.0);
        assert_eq!(left[0].x, 0.0);
    }

    fn displays2() -> Vec<Rect> {
        vec![rect(0.0, 0.0, 1440.0, 900.0), rect(1440.0, 0.0, 1920.0, 1080.0)]
    }

    #[test]
    fn the_flame_rests_on_the_side_of_the_pet_that_faces_the_middle_of_its_display() {
        let d = displays2();
        let (spot, side) = rest_spot(rect(200.0, 700.0, 120.0, 120.0), &d, None);
        assert_eq!(side, Side::Right, "a pet left of the middle");
        assert_eq!(spot.x, 200.0 + 120.0 + 4.0);
        assert_eq!(spot.y, 700.0 + 120.0 - 18.0, "18 above the pet's bottom edge");
        let (spot, side) = rest_spot(rect(1100.0, 700.0, 120.0, 120.0), &d, None);
        assert_eq!(side, Side::Left);
        assert_eq!(spot.x, 1100.0 - 4.0);
    }

    #[test]
    fn the_flame_keeps_its_side_until_the_pet_is_24_points_past_the_middle() {
        let d = displays2();
        // The pet's middle is 720 + 10 on a 1440 wide display.
        let pet = |mid: f64| rect(mid - 60.0, 700.0, 120.0, 120.0);
        assert_eq!(rest_spot(pet(730.0), &d, Some(Side::Right)).1, Side::Right);
        assert_eq!(rest_spot(pet(745.0), &d, Some(Side::Right)).1, Side::Left);
        assert_eq!(rest_spot(pet(710.0), &d, Some(Side::Left)).1, Side::Left);
        assert_eq!(rest_spot(pet(695.0), &d, Some(Side::Left)).1, Side::Right);
        assert_eq!(rest_spot(pet(720.0), &d, None).1, Side::Left, "no side yet: on the middle or past it is left");
    }

    #[test]
    fn a_pet_on_the_second_display_gives_a_spot_on_that_display() {
        let d = displays2();
        let (spot, _) = rest_spot(rect(2000.0, 800.0, 120.0, 120.0), &d, None);
        assert!(d[1].contains(spot.x, spot.y));
        // A pet half on the first display counts for the one it overlaps most.
        let (spot, _) = rest_spot(rect(1400.0, 500.0, 120.0, 120.0), &d, None);
        assert!(d[1].contains(spot.x, spot.y));
    }

    #[test]
    fn the_flame_stays_inside_its_display_with_room_for_its_label() {
        let d = displays2();
        // A pet at the very bottom: the flame lifts off the edge by the label's room, 48 up from the bottom.
        let (spot, _) = rest_spot(rect(200.0, 780.0, 120.0, 120.0), &d, None);
        assert_eq!(spot.y, 900.0 - 48.0);
        // A pet off the left edge: the frame keeps 4 points from it.
        let (spot, _) = rest_spot(rect(-100.0, 400.0, 120.0, 120.0), &d, Some(Side::Left));
        assert_eq!(spot.x, 4.0 + 20.0);
        // No displays: beside the pet, unclamped.
        let (spot, side) = rest_spot(rect(10.0, 10.0, 100.0, 100.0), &[], None);
        assert_eq!((spot.x, side), (114.0, Side::Right));
    }

    #[test]
    fn the_flame_target_is_the_point_plus_its_offset_clamped_to_its_display() {
        let d = displays2();
        assert_eq!(flame_target(pt(500.0, 400.0), &d), pt(514.0, 386.0));
        assert_eq!(flame_target(pt(1500.0, 400.0), &d), pt(1514.0, 386.0), "on the second display");
        let corner = flame_target(pt(1420.0, 895.0), &d);
        assert!(corner.x <= 1440.0 - 16.0 && corner.y <= 900.0 - 48.0, "{corner:?}");
    }

    #[test]
    fn a_flight_has_about_twelve_eased_steps_and_one_with_reduce_motion() {
        let (a, b) = (pt(0.0, 0.0), pt(120.0, 60.0));
        let steps = flight(a, b, false);
        assert_eq!(steps.len(), FLY_STEPS);
        assert_eq!(*steps.last().unwrap(), b);
        assert!(steps.windows(2).all(|w| w[1].x >= w[0].x), "it only moves forward");
        assert!(steps[0].x < 120.0 / FLY_STEPS as f64, "it starts slowly");
        assert_eq!(FLY_SECONDS, 0.2);
        assert_eq!(flight(a, b, true), vec![b], "Reduce Motion: no animation");
        assert_eq!(flight(b, b, false), vec![b]);
    }

    #[test]
    fn a_task_that_clicks_two_elements_sends_the_flame_to_each_and_home_at_the_end() {
        let d = displays2();
        let home = rest_spot(rect(200.0, 700.0, 120.0, 120.0), &d, None).0;
        let views = [Some(pt(300.0, 200.0)), Some(pt(900.0, 500.0)), None];
        let at = |flame: Option<Point>| flame.map(|p| flame_target(p, &d)).unwrap_or(home);
        let seen: Vec<Point> = views.into_iter().map(at).collect();
        assert_eq!(seen, [pt(314.0, 186.0), pt(914.0, 486.0), home]);
    }

    #[test]
    fn the_drawing_fades_from_1_to_0_over_0_8_seconds_slowly_at_first() {
        assert_eq!(ink_fade_opacity(0.0), 1.0);
        assert!(ink_fade_opacity(0.2) > 0.9, "ease in: slow at the start");
        assert!((ink_fade_opacity(0.4) - 0.75).abs() < 1e-6);
        assert_eq!(ink_fade_opacity(0.8), 0.0);
        assert_eq!(ink_fade_opacity(5.0), 0.0);
        assert_eq!(ink_fade_opacity(-1.0), 1.0);
    }

    #[test]
    fn the_avatar_takes_the_mouse_on_the_circle_grown_by_8_and_on_the_x() {
        let circle = (100.0, 40.0);
        let x = rect(190.0, 0.0, 22.0, 22.0);
        assert!(avatar_hit(pt(100.0, 40.0), circle, &x));
        assert!(avatar_hit(pt(100.0 - 36.0, 40.0), circle, &x), "8 outside the 56 wide circle");
        assert!(!avatar_hit(pt(100.0 - 37.0, 40.0), circle, &x));
        assert!(!avatar_hit(pt(100.0, 40.0 + 37.0), circle, &x), "the label under the flame passes clicks");
        assert!(avatar_hit(pt(200.0, 10.0), circle, &x));
        assert_eq!(circle_frame(pt(100.0, 40.0)), rect(72.0, 12.0, 56.0, 56.0));
    }

    #[test]
    fn a_saved_spot_rests_where_it_is_whatever_the_pet_does_and_without_one_the_flame_follows_the_pet() {
        let d = displays2();
        let mut side = None;
        let saved = pt(500.0, 300.0);
        assert_eq!(rest_center(Some(saved), Some(rect(2000.0, 800.0, 120.0, 120.0)), &d, &mut side), Some(saved));
        assert_eq!(side, None);
        let beside = rest_center(None, Some(rect(2000.0, 800.0, 120.0, 120.0)), &d, &mut side).unwrap();
        assert!(d[1].contains(beside.x, beside.y));
        assert!(side.is_some());
        assert_eq!(rest_center(None, None, &d, &mut side), None, "no pet window: the caller's spot");
    }

    #[test]
    fn a_drawing_that_ends_fades_and_a_new_one_replaces_the_old_at_once() {
        assert!(ink_change_fades(Some((1, true)), None, true));
        assert!(!ink_change_fades(Some((1, true)), Some((2, false)), true), "a new drawing: no fade");
        assert!(!ink_change_fades(Some((1, true)), Some((1, false)), true), "the message went, the marks stay: no fade");
        assert!(!ink_change_fades(None, None, true));
        assert!(!ink_change_fades(Some((1, true)), None, false), "no window, nothing to fade");
    }
}
