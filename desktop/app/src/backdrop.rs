//! The picture behind every view of the main window, drawn as the Mac draws it: a gradient with tiled doodles. The table and the
//! placement are in `ironpet_shell_core::background`.

use gpui::{
    canvas, div, linear_color_stop, linear_gradient, point, prelude::*, px, rgb, rgba, Bounds, Div, Pixels, PathBuilder, Window,
};
use ironpet_shell_core::background::{built_in, doodle_cell, BuiltIn, Doodle};
use ironpet_shell_core::theme::Mode;

use crate::ui;

/// An element that fills its parent and draws the background `id`. A plain id, or one the app cannot draw, is the window colour.
pub fn backdrop(id: &str, mode: Mode) -> Div {
    backdrop_scaled(id, mode, 1.0)
}

/// The same at a fraction of the size, for the swatches of the background picker.
pub fn backdrop_scaled(id: &str, mode: Mode, scale: f32) -> Div {
    let p = ui::palette_for(mode);
    let base = div().absolute().top_0().left_0().size_full();
    match built_in(id) {
        Some(b) => {
            let (top, bottom) = b.colors(mode);
            let (ink, opacity) = b.ink(mode);
            let b: BuiltIn = *b;
            base.bg(linear_gradient(
                166.0,
                linear_color_stop(rgb(top), 0.0),
                linear_color_stop(rgb(bottom), 1.0),
            ))
            .child(
                canvas(
                    |_, _, _| (),
                    move |bounds, _, window, _| paint_doodles(&b, ink, opacity, scale, bounds, window),
                )
                .size_full(),
            )
        }
        None => base.bg(rgb(p.content_bg)),
    }
}

fn paint_doodles(b: &BuiltIn, ink: u32, opacity: f32, scale: f32, bounds: Bounds<Pixels>, window: &mut Window) {
    if b.doodles.is_empty() {
        return;
    }
    let colour = rgba((ink << 8) | (opacity * 255.0).round() as u32);
    let cell = 78.0 * scale;
    let rows = (f32::from(bounds.size.height) / cell) as i32 + 2;
    let cols = (f32::from(bounds.size.width) / cell) as i32 + 2;
    for row in -1..rows {
        for col in -1..cols {
            let Some((x, y, tilt, kind)) = doodle_cell(b.doodles, row, col, scale) else {
                continue;
            };
            let mut path = PathBuilder::stroke(px(1.6 * scale.max(0.6)));
            doodle(&mut path, kind);
            path.scale(scale);
            path.rotate(tilt);
            path.translate(point(bounds.origin.x + px(x), bounds.origin.y + px(y)));
            if let Ok(built) = path.build() {
                window.paint_path(built, colour);
            }
        }
    }
}

fn pt(x: f32, y: f32) -> gpui::Point<Pixels> {
    point(px(x), px(y))
}

fn ellipse(path: &mut PathBuilder, x: f32, y: f32, w: f32, h: f32) {
    let (cx, cy, rx, ry) = (x + w / 2.0, y + h / 2.0, w / 2.0, h / 2.0);
    let points: Vec<_> = (0..20)
        .map(|i| {
            let a = i as f32 * std::f32::consts::TAU / 20.0;
            pt(cx + rx * a.cos(), cy + ry * a.sin())
        })
        .collect();
    path.add_polygon(&points, true);
}

/// A doodle about 26 px across, centred on the origin. The shapes are the Mac's.
fn doodle(path: &mut PathBuilder, kind: Doodle) {
    match kind {
        Doodle::Paw => {
            ellipse(path, -6.0, 1.0, 12.0, 9.0);
            for (x, y) in [(-9.0, -3.0), (-3.5, -8.0), (3.5, -8.0), (9.0, -3.0)] {
                ellipse(path, x - 2.4, y - 3.0, 4.8, 6.0);
            }
        }
        Doodle::Ghost => {
            path.move_to(pt(-9.0, 10.0));
            path.line_to(pt(-9.0, -2.0));
            path.cubic_bezier_to(pt(9.0, -2.0), pt(-9.0, -16.0), pt(9.0, -16.0));
            path.line_to(pt(9.0, 10.0));
            path.line_to(pt(4.5, 6.0));
            path.line_to(pt(0.0, 10.0));
            path.line_to(pt(-4.5, 6.0));
            path.close();
            ellipse(path, -5.0, -4.0, 2.4, 3.0);
            ellipse(path, 2.6, -4.0, 2.4, 3.0);
        }
        Doodle::Star => {
            let points: Vec<_> = (0..10)
                .map(|i| {
                    let a = i as f32 * std::f32::consts::PI / 5.0 - std::f32::consts::FRAC_PI_2;
                    let r = if i % 2 == 0 { 10.0 } else { 4.2 };
                    pt(r * a.cos(), r * a.sin())
                })
                .collect();
            path.add_polygon(&points, true);
        }
        Doodle::Bubble => {
            path.add_polygon(
                &[pt(-5.0, -9.0), pt(5.0, -9.0), pt(11.0, -5.0), pt(11.0, 1.0), pt(5.0, 6.0), pt(1.0, 6.0), pt(-7.0, 11.0), pt(-4.0, 6.0), pt(-5.0, 6.0), pt(-11.0, 1.0), pt(-11.0, -5.0)],
                true,
            );
        }
        Doodle::Leaf => {
            path.move_to(pt(-9.0, 9.0));
            path.cubic_bezier_to(pt(9.0, -9.0), pt(-12.0, -6.0), pt(0.0, -12.0));
            path.cubic_bezier_to(pt(-9.0, 9.0), pt(12.0, 4.0), pt(0.0, 12.0));
            path.move_to(pt(-9.0, 9.0));
            path.line_to(pt(3.0, -3.0));
        }
    }
}

/// A veil over the backdrop for a panel that sits one step off it, such as the sidebar: a touch lighter in dark, a touch darker in light.
pub fn veil(mode: Mode) -> u32 {
    match mode {
        Mode::Dark => 0xffffff0d,
        Mode::Light => 0x0000000a,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_sidebar_veil_is_lighter_in_dark_and_darker_in_light() {
        assert_eq!(veil(Mode::Dark) >> 8, 0xffffff);
        assert_eq!(veil(Mode::Light) >> 8, 0x000000);
        // Both are faint: an alpha of about 4 to 5 percent.
        assert!((veil(Mode::Dark) & 0xff) < 0x20 && (veil(Mode::Light) & 0xff) < 0x20);
    }
}
