//! The picture behind every view of the main window, drawn as the Mac draws it: a gradient with a repeating tile of line doodles. The
//! colours are in `ironpet_shell_core::background`, the tile in `ironpet_shell_core::doodle_tile`.

use std::cell::RefCell;
use std::collections::HashMap;

use gpui::{canvas, div, fill, linear_color_stop, linear_gradient, point, prelude::*, px, rgb, rgba, Bounds, Div, Path, PathBuilder, Pixels, Window};
use ironpet_shell_core::background::built_in;
use ironpet_shell_core::doodle_tile::{KINDS, LINE_WIDTH, PLACEMENTS, SIZE};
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
            let doodles = b.has_doodles;
            base.child(
                canvas(
                    |_, _, _| (),
                    move |bounds, _, window, _| {
                        paint_gradient(top, bottom, bounds, window);
                        if doodles {
                            paint_doodles(ink, opacity, scale, bounds, window);
                        }
                    },
                )
                .size_full(),
            )
        }
        None => base.bg(rgb(p.content_bg)),
    }
}

/// The Mac's gradient runs from the top left corner (0, 0) to (0.4 width, height). As a CSS-style angle, 0 points up and the angle
/// grows clockwise, so a direction of (0.4 width, height) is 180 degrees minus its lean from the vertical.
fn gradient_angle(width: f32, height: f32) -> f32 {
    180.0 - (0.4 * width / height.max(1.0)).atan().to_degrees()
}

fn paint_gradient(top: u32, bottom: u32, bounds: Bounds<Pixels>, window: &mut Window) {
    let angle = gradient_angle(f32::from(bounds.size.width), f32::from(bounds.size.height));
    window.paint_quad(fill(bounds, linear_gradient(angle, linear_color_stop(rgb(top), 0.0), linear_color_stop(rgb(bottom), 1.0))));
}

thread_local! {
    /// The tiles already built, by scale, origin and tile number, so a repaint draws them again instead of tracing 300 doodles.
    static TILES: RefCell<HashMap<(u32, u32, u32, i32, i32), Path>> = RefCell::new(HashMap::new());
}

/// Draws the doodle tile over `bounds`, one copy per 512 pt tile (times `scale`). The tiles before the first one and after the last one are drawn
/// too, because their doodles reach over the edge into view.
fn paint_doodles(ink: u32, opacity: f32, scale: f32, bounds: Bounds<Pixels>, window: &mut Window) {
    let colour = rgba((ink << 8) | (opacity * 255.0).round() as u32);
    let tile = SIZE * scale;
    let rows = (f32::from(bounds.size.height) / tile).ceil() as i32;
    let cols = (f32::from(bounds.size.width) / tile).ceil() as i32;
    for row in -1..=rows {
        for col in -1..=cols {
            let key = (scale.to_bits(), f32::from(bounds.origin.x).to_bits(), f32::from(bounds.origin.y).to_bits(), col, row);
            let cached = TILES.with(|t| t.borrow().get(&key).cloned());
            let path = match cached {
                Some(path) => path,
                None => {
                    let origin = (f32::from(bounds.origin.x) + col as f32 * tile, f32::from(bounds.origin.y) + row as f32 * tile);
                    let Some(path) = tile_path(scale, origin) else { continue };
                    TILES.with(|t| {
                        let mut t = t.borrow_mut();
                        if t.len() > 256 {
                            t.clear();
                        }
                        t.insert(key, path.clone());
                    });
                    path
                }
            };
            window.paint_path(path, colour);
        }
    }
}

/// Every doodle of the tile as one stroked path, its corner at `origin`. The copies that wrap over an edge are left out: the next
/// tile's own doodle reaches over the edge, so drawing them too would draw a doodle twice.
fn tile_path(scale: f32, origin: (f32, f32)) -> Option<Path> {
    let mut path = PathBuilder::stroke(px(LINE_WIDTH * scale.max(0.6)));
    for place in PLACEMENTS.iter().filter(|p| !p.wrap) {
        let (sin, cos) = place.rotation.to_radians().sin_cos();
        let unit = place.scale * scale;
        let at = |x: f32, y: f32| {
            let (x, y) = (x * unit, y * unit);
            point(px(origin.0 + place.x * scale + x * cos - y * sin), px(origin.1 + place.y * scale + x * sin + y * cos))
        };
        for c in KINDS[place.kind].path {
            match c[0] as u8 {
                0 => path.move_to(at(c[1], c[2])),
                1 => path.line_to(at(c[1], c[2])),
                2 => path.cubic_bezier_to(at(c[5], c[6]), at(c[1], c[2]), at(c[3], c[4])),
                _ => path.close(),
            }
        }
    }
    path.build().ok()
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

    #[test]
    fn the_gradient_leans_as_the_macs_does() {
        // From (0, 0) to (0.4 w, h): a square leans about 22 degrees off straight down, a wide window leans more.
        assert!((gradient_angle(100.0, 100.0) - 158.2).abs() < 0.1);
        assert!(gradient_angle(1400.0, 800.0) < gradient_angle(800.0, 800.0));
        assert!(gradient_angle(10.0, 1000.0) > 177.0);
    }

    #[test]
    fn a_tile_traces_into_a_path_at_every_scale() {
        assert!(tile_path(1.0, (0.0, 0.0)).is_some());
        assert!(tile_path(0.45, (120.0, 40.0)).is_some());
    }
}
