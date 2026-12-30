//! Where things are on a Windows desktop with more than one display. Foundation-only and pure, so the tests run on every system.
//!
//! The wire space of the desktop agent on Windows is physical pixels of the virtual screen: UI Automation's `BoundingRectangle`,
//! `SetCursorPos`, `GetCursorPos` and `SendInput` with `MOUSEEVENTF_VIRTUALDESK` all use it in a per-monitor DPI aware thread. The
//! origin is the top left of the main display, and a display to its left or above has negative coordinates.
//!
//! GPUI places a window in logical pixels. Its Windows platform divides a display's physical origin by that display's own scale, so
//! a point on a display at 150 % is the physical point divided by 1.5, and the same number on a display at 100 % is a different spot.
//! `physical_to_logical` and `logical_to_physical` are that rule, in both directions.

/// A rectangle in physical pixels of the virtual screen.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PxRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl PxRect {
    pub fn new(x: f64, y: f64, width: f64, height: f64) -> Self {
        Self { x, y, width, height }
    }

    pub fn contains(&self, x: f64, y: f64) -> bool {
        x >= self.x && x < self.x + self.width && y >= self.y && y < self.y + self.height
    }

    pub fn center(&self) -> (f64, f64) {
        (self.x + self.width / 2.0, self.y + self.height / 2.0)
    }

    /// The square distance from the point to the nearest spot of the rectangle, 0 inside it.
    fn distance_squared(&self, x: f64, y: f64) -> f64 {
        let dx = (self.x - x).max(0.0).max(x - (self.x + self.width));
        let dy = (self.y - y).max(0.0).max(y - (self.y + self.height));
        dx * dx + dy * dy
    }
}

/// One display: its frame in physical pixels of the virtual screen and its scale (1.0 at 100 %, 1.5 at 150 %, `dpi / 96`).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Display {
    pub frame_px: PxRect,
    pub scale: f64,
}

impl Display {
    pub fn new(frame_px: PxRect, scale: f64) -> Self {
        Self { frame_px, scale: if scale.is_finite() && scale > 0.0 { scale } else { 1.0 } }
    }

    /// The display's frame in GPUI's logical pixels.
    pub fn frame_logical(&self) -> PxRect {
        let f = self.frame_px;
        PxRect::new(f.x / self.scale, f.y / self.scale, f.width / self.scale, f.height / self.scale)
    }
}

/// The display that holds the physical point, else the nearest one. None when there is no display.
pub fn display_at_physical(displays: &[Display], x: f64, y: f64) -> Option<&Display> {
    displays.iter().min_by(|a, b| a.frame_px.distance_squared(x, y).total_cmp(&b.frame_px.distance_squared(x, y)))
}

/// The display whose logical frame holds the logical point, else the nearest one.
pub fn display_at_logical(displays: &[Display], x: f64, y: f64) -> Option<&Display> {
    displays.iter().min_by(|a, b| a.frame_logical().distance_squared(x, y).total_cmp(&b.frame_logical().distance_squared(x, y)))
}

/// A physical point as GPUI's logical position on the display that holds it.
pub fn physical_to_logical(displays: &[Display], x: f64, y: f64) -> Option<(f64, f64)> {
    let display = display_at_physical(displays, x, y)?;
    Some((x / display.scale, y / display.scale))
}

/// A GPUI logical position as the physical point it is on the display that holds it.
pub fn logical_to_physical(displays: &[Display], x: f64, y: f64) -> Option<(f64, f64)> {
    let display = display_at_logical(displays, x, y)?;
    Some((x * display.scale, y * display.scale))
}

/// A physical rectangle (a UI Automation frame) as the logical rectangle on the display that holds its center.
pub fn rect_to_logical(displays: &[Display], rect: PxRect) -> Option<PxRect> {
    let (cx, cy) = rect.center();
    let display = display_at_physical(displays, cx, cy)?;
    let s = display.scale;
    Some(PxRect::new(rect.x / s, rect.y / s, rect.width / s, rect.height / s))
}

/// The virtual screen: the smallest rectangle that holds every display. `SM_XVIRTUALSCREEN` and its siblings give the same.
pub fn virtual_screen(displays: &[Display]) -> Option<PxRect> {
    let first = displays.first()?.frame_px;
    let (mut left, mut top, mut right, mut bottom) = (first.x, first.y, first.x + first.width, first.y + first.height);
    for display in displays {
        let f = display.frame_px;
        left = left.min(f.x);
        top = top.min(f.y);
        right = right.max(f.x + f.width);
        bottom = bottom.max(f.y + f.height);
    }
    Some(PxRect::new(left, top, right - left, bottom - top))
}

/// The largest value `SendInput` takes for an absolute position.
pub const ABSOLUTE_MAX: i32 = 65_535;

/// A physical point as the `dx` and `dy` of a `MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK` event: 0 is the virtual screen's left and
/// top edge, 65535 its right and bottom pixel.
pub fn to_absolute(screen: PxRect, x: f64, y: f64) -> (i32, i32) {
    let axis = |value: f64, origin: f64, extent: f64| {
        let last = (extent - 1.0).max(1.0);
        (((value - origin).clamp(0.0, last) * f64::from(ABSOLUTE_MAX) / last).round() as i32).clamp(0, ABSOLUTE_MAX)
    };
    (axis(x, screen.x, screen.width), axis(y, screen.y, screen.height))
}

/// The physical pixel an absolute position lands on. The inverse of `to_absolute` to the pixel.
pub fn from_absolute(screen: PxRect, dx: i32, dy: i32) -> (f64, f64) {
    let axis = |value: i32, origin: f64, extent: f64| {
        let last = (extent - 1.0).max(1.0);
        origin + (f64::from(value) * last / f64::from(ABSOLUTE_MAX)).round()
    };
    (axis(dx, screen.x, screen.width), axis(dy, screen.y, screen.height))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A 1920 x 1080 main display at 100 % and a 2880 x 1620 display at 150 % to its left, so its x is negative.
    fn two() -> Vec<Display> {
        vec![
            Display::new(PxRect::new(0.0, 0.0, 1920.0, 1080.0), 1.0),
            Display::new(PxRect::new(-2880.0, -200.0, 2880.0, 1620.0), 1.5),
        ]
    }

    #[test]
    fn a_point_is_found_on_the_display_that_holds_it_or_the_nearest() {
        let d = two();
        assert_eq!(display_at_physical(&d, 100.0, 100.0).unwrap().scale, 1.0);
        assert_eq!(display_at_physical(&d, -100.0, 100.0).unwrap().scale, 1.5);
        assert_eq!(display_at_physical(&d, -5000.0, 100.0).unwrap().scale, 1.5, "off the screen: the nearest display");
        assert_eq!(display_at_physical(&d, 5000.0, 100.0).unwrap().scale, 1.0);
        assert!(display_at_physical(&[], 0.0, 0.0).is_none());
    }

    #[test]
    fn the_150_percent_display_to_the_left_divides_by_1_5_and_the_main_display_by_1() {
        let d = two();
        assert_eq!(physical_to_logical(&d, 960.0, 540.0), Some((960.0, 540.0)));
        assert_eq!(physical_to_logical(&d, -1440.0, 610.0), Some((-960.0, 610.0 / 1.5)));
        assert_eq!(display_at_logical(&d, -960.0, 400.0).unwrap().scale, 1.5);
        assert_eq!(logical_to_physical(&d, -960.0, 400.0), Some((-1440.0, 600.0)));
    }

    #[test]
    fn a_point_comes_back_the_same_from_both_directions_on_every_display() {
        let d = two();
        for (x, y) in [(10.0, 10.0), (1900.0, 1070.0), (-10.0, 0.0), (-2870.0, 1400.0), (-1440.0, 610.0), (0.0, 0.0), (-1.0, -150.0)] {
            let (lx, ly) = physical_to_logical(&d, x, y).unwrap();
            let (px, py) = logical_to_physical(&d, lx, ly).unwrap();
            assert!((px - x).abs() < 1e-9 && (py - y).abs() < 1e-9, "({x}, {y}) -> ({lx}, {ly}) -> ({px}, {py})");
        }
    }

    #[test]
    fn a_frame_on_the_left_display_maps_to_one_send_input_point_and_one_logical_position() {
        let d = two();
        let screen = virtual_screen(&d).unwrap();
        assert_eq!(screen, PxRect::new(-2880.0, -200.0, 4800.0, 1620.0));
        // A UI Automation frame of a button on the 150 % display.
        let frame = PxRect::new(-1500.0, 300.0, 300.0, 90.0);
        let (cx, cy) = frame.center();
        assert_eq!((cx, cy), (-1350.0, 345.0));
        let (dx, dy) = to_absolute(screen, cx, cy);
        assert_eq!(from_absolute(screen, dx, dy), (cx, cy), "SendInput lands on the frame's center pixel");
        let logical = rect_to_logical(&d, frame).unwrap();
        assert_eq!(logical, PxRect::new(-1000.0, 200.0, 200.0, 60.0));
        assert_eq!(logical_to_physical(&d, logical.center().0, logical.center().1), Some((cx, cy)));
    }

    #[test]
    fn the_edges_of_the_virtual_screen_map_to_the_ends_of_the_absolute_range() {
        let screen = virtual_screen(&two()).unwrap();
        assert_eq!(to_absolute(screen, screen.x, screen.y), (0, 0));
        assert_eq!(to_absolute(screen, screen.x + screen.width - 1.0, screen.y + screen.height - 1.0), (ABSOLUTE_MAX, ABSOLUTE_MAX));
        assert_eq!(to_absolute(screen, -99_999.0, 99_999.0), (0, ABSOLUTE_MAX), "a point off the screen is held to its edge");
        // The main display's top left is not 0 when a display lies left and above.
        let (dx, dy) = to_absolute(screen, 0.0, 0.0);
        assert_eq!(from_absolute(screen, dx, dy), (0.0, 0.0));
    }

    #[test]
    fn every_pixel_of_a_row_round_trips_through_the_absolute_range() {
        let screen = virtual_screen(&two()).unwrap();
        let mut x = screen.x;
        while x < screen.x + screen.width {
            let (dx, _) = to_absolute(screen, x, 0.0);
            assert_eq!(from_absolute(screen, dx, 0).0, x);
            x += 1.0;
        }
    }

    #[test]
    fn a_scale_that_is_not_a_positive_number_counts_as_100_percent() {
        for bad in [0.0, -1.0, f64::NAN, f64::INFINITY] {
            assert_eq!(Display::new(PxRect::new(0.0, 0.0, 100.0, 100.0), bad).scale, 1.0);
        }
    }
}
