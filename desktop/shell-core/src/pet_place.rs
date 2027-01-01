//! Where the pet window opens: the spot the person left it at, moved onto a display that still exists.

/// A display's area, or a window's, in the window system's logical points with the origin at the top left.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Area {
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
}

impl Area {
    pub fn new(x: f32, y: f32, width: f32, height: f32) -> Self {
        Self { x, y, width, height }
    }

    fn contains(&self, inner: &Area) -> bool {
        inner.x >= self.x
            && inner.y >= self.y
            && inner.x + inner.width <= self.x + self.width
            && inner.y + inner.height <= self.y + self.height
    }

    /// How far a point is from this area. Zero inside it.
    fn distance_to(&self, px: f32, py: f32) -> f32 {
        let dx = (self.x - px).max(0.0).max(px - (self.x + self.width));
        let dy = (self.y - py).max(0.0).max(py - (self.y + self.height));
        dx.hypot(dy)
    }
}

/// The top-left corner the pet window opens at. The saved corner is kept when the whole window fits on one display. Otherwise the
/// window moves the shortest way onto the display nearest to its center, so it is never off screen. None when there is no display
/// to place it on, and the caller uses its default spot.
pub fn place(saved: (i32, i32), window: (f32, f32), displays: &[Area]) -> Option<(f32, f32)> {
    let (x, y) = (saved.0 as f32, saved.1 as f32);
    let rect = Area::new(x, y, window.0, window.1);
    if displays.iter().any(|d| d.contains(&rect)) {
        return Some((x, y));
    }
    let (cx, cy) = (x + window.0 / 2.0, y + window.1 / 2.0);
    let nearest = displays.iter().min_by(|a, b| a.distance_to(cx, cy).total_cmp(&b.distance_to(cx, cy)))?;
    // A window larger than the display sits at its top left.
    let max_x = (nearest.x + nearest.width - window.0).max(nearest.x);
    let max_y = (nearest.y + nearest.height - window.1).max(nearest.y);
    Some((x.clamp(nearest.x, max_x), y.clamp(nearest.y, max_y)))
}

#[cfg(test)]
mod tests {
    use super::*;

    const PET: (f32, f32) = (240.0, 240.0);
    fn main_display() -> Area {
        Area::new(0.0, 0.0, 1440.0, 900.0)
    }
    fn right_display() -> Area {
        Area::new(1440.0, 0.0, 1920.0, 1080.0)
    }

    #[test]
    fn a_spot_fully_on_a_display_is_kept() {
        assert_eq!(place((1000, 500), PET, &[main_display()]), Some((1000.0, 500.0)));
        assert_eq!(place((1500, 100), PET, &[main_display(), right_display()]), Some((1500.0, 100.0)));
    }

    #[test]
    fn a_spot_on_a_display_that_is_gone_moves_onto_the_nearest_one() {
        // Saved on the right display, which was unplugged.
        assert_eq!(place((2000, 300), PET, &[main_display()]), Some((1200.0, 300.0)));
        // Below the bottom edge.
        assert_eq!(place((100, 2000), PET, &[main_display()]), Some((100.0, 660.0)));
        // Far to the top left, off every display.
        assert_eq!(place((-5000, -5000), PET, &[main_display()]), Some((0.0, 0.0)));
    }

    #[test]
    fn a_spot_partly_off_the_display_is_pulled_back_in() {
        assert_eq!(place((1300, 800), PET, &[main_display()]), Some((1200.0, 660.0)));
        assert_eq!(place((-100, 50), PET, &[main_display()]), Some((0.0, 50.0)));
    }

    #[test]
    fn a_spot_between_two_displays_goes_to_the_one_its_center_is_nearest() {
        let displays = [main_display(), right_display()];
        // The window straddles the seam, with its center on the right display.
        assert_eq!(place((1400, 100), PET, &displays), Some((1440.0, 100.0)));
        // With its center on the main display.
        assert_eq!(place((1300, 100), PET, &displays), Some((1200.0, 100.0)));
    }

    #[test]
    fn no_display_gives_no_spot_and_a_display_smaller_than_the_pet_uses_its_corner() {
        assert_eq!(place((10, 10), PET, &[]), None);
        assert_eq!(place((10, 10), PET, &[Area::new(100.0, 50.0, 200.0, 200.0)]), Some((100.0, 50.0)));
    }
}
