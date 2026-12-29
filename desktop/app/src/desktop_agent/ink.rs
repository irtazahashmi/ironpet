//! The `draw` tool's marks, after `DesktopDrawingOverlay`: one transparent window per display that holds marks, one level under the
//! avatar's. The windows let every click through, except while the pointer is on the big message's x. Marks are pink with a white halo
//! so they read on light and dark windows.

use std::rc::Rc;
use std::time::Instant;

use gpui::{
    canvas, div, point, App, px, rgb, rgba, svg, Bounds, Div, Entity, InteractiveElement as _, IntoElement, LineCap, LineJoin, ParentElement as _, PathBuilder, PathStyle,
    Pixels, Render, StatefulInteractiveElement as _, Styled as _, Window,
};
use ironpet_shell_core::desktop_agent::{Ink, InkShape, Rect, ShapeKind};
use ironpet_shell_core::desktop_agent_ui::{message_close_button, message_opacity, message_pad, message_text_width, DisplayInk};

const INK: u32 = 0xFF1C75;
const HALO: u32 = 0xFFFFFFD9;

/// One line of marks to paint: its points and whether it closes.
pub struct Stroke {
    pub points: Vec<(f32, f32)>,
    pub closed: bool,
}

fn ellipse(rect: &Rect) -> Vec<(f32, f32)> {
    // A circle of the Mac passes outside the corners of the area, so the circled thing is inside it.
    let grown = rect.grown_by(0.2);
    let (cx, cy, rx, ry) = (grown.x + grown.width / 2.0, grown.y + grown.height / 2.0, grown.width / 2.0, grown.height / 2.0);
    (0..48)
        .map(|i| {
            let a = i as f64 * std::f64::consts::TAU / 48.0;
            ((cx + rx * a.cos()) as f32, (cy + ry * a.sin()) as f32)
        })
        .collect()
}

fn rounded(rect: &Rect, radius: f64) -> Vec<(f32, f32)> {
    let r = radius.min(rect.width / 2.0).min(rect.height / 2.0);
    let mut out = Vec::new();
    let corners = [
        (rect.x + rect.width - r, rect.y + r, -90.0_f64),
        (rect.x + rect.width - r, rect.y + rect.height - r, 0.0),
        (rect.x + r, rect.y + rect.height - r, 90.0),
        (rect.x + r, rect.y + r, 180.0),
    ];
    for (cx, cy, start) in corners {
        for step in 0..=4 {
            let a = (start + 22.5 * step as f64).to_radians();
            out.push(((cx + r * a.cos()) as f32, (cy + r * a.sin()) as f32));
        }
    }
    out
}

/// The strokes of a shape in screen points.
pub fn strokes(shape: &InkShape) -> Vec<Stroke> {
    let line = |points: Vec<(f32, f32)>| Stroke { points, closed: false };
    match (shape.kind, shape.rect) {
        (ShapeKind::Box, Some(r)) => vec![Stroke { points: rounded(&r, 6.0), closed: true }],
        (ShapeKind::Circle, Some(r)) => vec![Stroke { points: ellipse(&r), closed: true }],
        (ShapeKind::Underline, Some(r)) => {
            let y = (r.y + r.height + 2.0) as f32;
            vec![line(vec![(r.x as f32, y), ((r.x + r.width) as f32, y)])]
        }
        (ShapeKind::Arrow, _) if shape.points.len() == 2 => {
            let (from, to) = (shape.points[0], shape.points[1]);
            let angle = (to.y - from.y).atan2(to.x - from.x);
            let mut out = vec![line(vec![(from.x as f32, from.y as f32), (to.x as f32, to.y as f32)])];
            for turn in [std::f64::consts::PI * 0.85, -std::f64::consts::PI * 0.85] {
                out.push(line(vec![(to.x as f32, to.y as f32), ((to.x + 16.0 * (angle + turn).cos()) as f32, (to.y + 16.0 * (angle + turn).sin()) as f32)]));
            }
            out
        }
        (ShapeKind::Line, _) if shape.points.len() >= 2 => vec![line(shape.points.iter().map(|p| (p.x as f32, p.y as f32)).collect())],
        _ => Vec::new(),
    }
}

/// Where a shape's label goes: the label's top left corner, in screen points. The Mac hangs it 6 points above the mark, and under an
/// underline.
pub fn label_at(shape: &InkShape) -> Option<(f32, f32)> {
    let above = |x: f64, y: f64| Some((x as f32, (y - 6.0 - 24.0) as f32));
    match shape.kind {
        ShapeKind::Box | ShapeKind::Highlight => shape.rect.and_then(|r| above(r.x, r.y)),
        ShapeKind::Circle => shape.rect.and_then(|r| {
            let g = r.grown_by(0.2);
            above(g.x, g.y)
        }),
        ShapeKind::Underline => shape.rect.map(|r| (r.x as f32, (r.y + r.height + 2.0) as f32)),
        ShapeKind::Arrow | ShapeKind::Line => shape.points.first().and_then(|p| above(p.x, p.y)),
        ShapeKind::Step => shape.points.first().map(|p| ((p.x + 18.0) as f32, (p.y - 12.0) as f32)),
        ShapeKind::Text => shape.points.first().map(|p| (p.x as f32, (p.y - 24.0) as f32)),
        ShapeKind::Unknown => None,
    }
}

fn stroke_path(stroke: &Stroke, width: f32, origin: Point2) -> Option<gpui::Path> {
    let mut builder = PathBuilder::stroke(px(width)).with_style(PathStyle::Stroke(gpui::StrokeOptions {
        line_width: width,
        line_cap: LineCap::Round,
        line_join: LineJoin::Round,
        ..Default::default()
    }));
    let points: Vec<_> = stroke.points.iter().map(|&(x, y)| point(px(x - origin.0), px(y - origin.1))).collect();
    builder.add_polygon(&points, stroke.closed);
    builder.build().ok()
}

/// A point in screen space, used for the display's origin.
pub type Point2 = (f32, f32);

fn paint(shapes: &[InkShape], display_origin: Point2, bounds: Bounds<Pixels>, window: &mut Window) {
    for shape in shapes {
        if shape.kind == ShapeKind::Highlight {
            if let Some(r) = shape.rect {
                let mut fill = PathBuilder::fill();
                let local = Rect { x: r.x - display_origin.0 as f64, y: r.y - display_origin.1 as f64, ..r };
                let points: Vec<_> = rounded(&local, 5.0).into_iter().map(|(x, y)| point(bounds.origin.x + px(x), bounds.origin.y + px(y))).collect();
                fill.add_polygon(&points, true);
                if let Ok(path) = fill.build() {
                    window.paint_path(path, rgba((INK << 8) | 0x4D));
                }
            }
            continue;
        }
        for stroke in strokes(shape) {
            for (width, colour) in [(8.0, rgba(HALO)), (4.0, rgba((INK << 8) | 0xFF))] {
                if let Some(path) = stroke_path(&stroke, width, (display_origin.0 - f32::from(bounds.origin.x), display_origin.1 - f32::from(bounds.origin.y))) {
                    window.paint_path(path, colour);
                }
            }
        }
    }
}

fn label(text: &str, at: (f32, f32), origin: Point2) -> Div {
    let width = text.chars().count() as f32 * 7.2 + 16.0;
    div()
        .absolute()
        .left(px(at.0 - origin.0))
        .top(px(at.1 - origin.1))
        .w(px(width))
        .h(px(24.0))
        .flex()
        .items_center()
        .justify_center()
        .rounded(px(7.0))
        .bg(rgba(0x141414EB))
        .text_size(px(13.0))
        .font_weight(gpui::FontWeight::SEMIBOLD)
        .text_color(rgb(0xFFFFFF))
        .whitespace_nowrap()
        .child(text.to_string())
}

fn badge(number: i64, centre: &ironpet_shell_core::desktop_agent::Point, origin: Point2) -> Div {
    div()
        .absolute()
        .left(px(centre.x as f32 - 14.0 - origin.0))
        .top(px(centre.y as f32 - 14.0 - origin.1))
        .size(px(28.0))
        .flex()
        .items_center()
        .justify_center()
        .rounded_full()
        .bg(rgb(INK))
        .border_2()
        .border_color(rgba(HALO))
        .text_size(px(15.0))
        .font_weight(gpui::FontWeight::EXTRA_BOLD)
        .text_color(rgb(0xFFFFFF))
        .child(number.to_string())
}

/// One display's window of marks.
pub struct InkView {
    pub agent: Entity<super::Agent>,
    pub ink: Ink,
    /// The display's frame in screen points.
    pub frame: Rect,
    pub shown: DisplayInk,
    pub shown_at: Instant,
    /// The pointer is on the message, so the window takes the click on the x.
    pub hover: bool,
    /// Set when the drawing ended: the window fades out from then.
    pub fading_since: Option<Instant>,
}

impl InkView {
    /// The message's pad in this display's own coordinates.
    pub fn pad(&self) -> Option<Rect> {
        let text = self.ink.message.as_ref().filter(|_| self.shown.message)?;
        Some(message_pad(message_text_width(text), self.frame.width, self.frame.height))
    }
}

/// The marks of one display and its message. `elapsed` is the seconds since they showed, `hover` whether the pointer is on the message, and
/// `on_x` what the x does. The previews draw it with no window.
pub fn layer(ink: &Ink, shown: &DisplayInk, frame: &Rect, elapsed: f64, hover: bool, on_x: Rc<dyn Fn(&mut Window, &mut App)>) -> Div {
    let origin: Point2 = (frame.x as f32, frame.y as f32);
    let shapes: Vec<InkShape> = shown.shapes.iter().filter_map(|&i| ink.shapes.get(i).cloned()).collect();
    let mut layer = div().size_full().relative().child(
        canvas(|_, _, _| (), {
            let shapes = shapes.clone();
            move |bounds, _, window, _| paint(&shapes, origin, bounds, window)
        })
        .size_full()
        .absolute(),
    );
    for shape in &shapes {
        if shape.kind == ShapeKind::Step {
            if let Some(centre) = shape.points.first() {
                layer = layer.child(badge(shape.number, centre, origin));
            }
        }
        if !shape.label.is_empty() {
            if let Some(at) = label_at(shape) {
                layer = layer.child(label(&shape.label, at, origin));
            }
        }
    }
    if let (Some(text), true) = (ink.message.clone(), shown.message) {
        let pad = message_pad(message_text_width(&text), frame.width, frame.height);
        let closeable = ironpet_shell_core::desktop_agent_ui::message_closeable(elapsed);
        let button = message_close_button(&pad);
        let mut pad_div = div()
            .absolute()
            .left(px(pad.x as f32))
            .top(px(pad.y as f32))
            .w(px(pad.width as f32))
            .h(px(pad.height as f32))
            .opacity(message_opacity(elapsed))
            .flex()
            .items_center()
            .justify_center()
            .rounded(px(22.0))
            .bg(rgba(0x0F0F14C7))
            .border_3()
            .border_color(rgba((INK << 8) | 0x8C))
            .text_size(px(54.0))
            .font_weight(gpui::FontWeight::EXTRA_BOLD)
            .text_color(rgb(0xFFFFFF))
            .overflow_hidden()
            .text_ellipsis()
            .whitespace_nowrap()
            .child(text);
        if hover && closeable {
            pad_div = pad_div.child(
                div()
                    .id("desktop-agent-ink-x")
                    .absolute()
                    .left(px((button.x - pad.x) as f32 + 3.0))
                    .top(px((button.y - pad.y) as f32 + 3.0))
                    .size(px(18.0))
                    .flex()
                    .items_center()
                    .justify_center()
                    .rounded_full()
                    .bg(rgba(0xFFFFFF33))
                    .cursor_pointer()
                    .child(svg().path("icons/x.svg").size(px(8.0)).text_color(rgb(0xFFFFFF)))
                    .on_click(move |_, window, cx| on_x(window, cx)),
            );
        }
        layer = layer.child(pad_div);
    }
    layer
}

impl Render for InkView {
    fn render(&mut self, _window: &mut Window, _cx: &mut gpui::Context<Self>) -> impl IntoElement {
        let agent = self.agent.clone();
        let on_x: Rc<dyn Fn(&mut Window, &mut App)> = Rc::new(move |_, cx| agent.update(cx, |a, cx| a.message_closed(cx)));
        let opacity = self.fading_since.map(|since| ironpet_shell_core::desktop_agent_ui::ink_fade_opacity(since.elapsed().as_secs_f64())).unwrap_or(1.0);
        layer(&self.ink, &self.shown, &self.frame, self.shown_at.elapsed().as_secs_f64(), self.hover, on_x).opacity(opacity)
    }
}
