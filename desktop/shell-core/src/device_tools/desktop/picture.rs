//! What the screen picture and the pointer tools decide, apart from the system: which display a picture is of, which windows are in it,
//! the small grey print a settle compares, and where a hovered pointer goes back to. A source only talks to the system.

use image::imageops::{self, FilterType};
use image::RgbaImage;

use super::source::{Point, Rect};

/// The side of the grey print: a grid of this many cells each way, the same grid the server's own screen uses.
pub const PRINT_SIDE: u32 = 32;

/// How far the pointer may be from where a hover put it and still count as untouched.
const POINTER_TOLERANCE: f64 = 3.0;

/// The display of a picture: the one that holds most of the front window, else the one with the pointer, else the first.
pub fn pick_display(displays: &[Rect], front: Option<Rect>, pointer: Option<Point>) -> usize {
    if let Some(window) = front {
        let (mut best, mut area) = (None, 0.0);
        for (index, display) in displays.iter().enumerate() {
            let width = (window.x + window.width).min(display.x + display.width) - window.x.max(display.x);
            let height = (window.y + window.height).min(display.y + display.height) - window.y.max(display.y);
            if width > 0.0 && height > 0.0 && width * height > area {
                best = Some(index);
                area = width * height;
            }
        }
        if let Some(index) = best {
            return index;
        }
    }
    pointer.and_then(|p| displays.iter().position(|d| d.contains(p))).unwrap_or(0)
}

/// One window of the system's list, for choosing what a picture shows.
#[derive(Debug, Clone, PartialEq)]
pub struct ListedWindow {
    pub id: u64,
    pub pid: u32,
    pub app: String,
    pub title: String,
}

/// The windows a picture is made of: every window of the list except ironpet's own (the flame, its label, the outline, the ink and the
/// cards). The order stays, the front first. The windows the privacy rules refuse are painted grey afterwards (`fill_hidden`).
pub fn windows_for_picture(list: &[ListedWindow], own_pid: u32) -> Vec<u64> {
    list.iter().filter(|w| w.pid != own_pid).map(|w| w.id).collect()
}

/// The picture as a grey grid, `PRINT_SIDE` cells each way, top row first. A screen that did not change gives the same bytes.
pub fn grey_print(image: &RgbaImage) -> Vec<u8> {
    let small = imageops::resize(image, PRINT_SIDE, PRINT_SIDE, FilterType::Triangle);
    small
        .pixels()
        .map(|p| ((p[0] as u32 * 299 + p[1] as u32 * 587 + p[2] as u32 * 114) / 1000) as u8)
        .collect()
}

/// What is left of `frame` after the rectangles in `above` (the windows in front of it) are cut out.
pub fn visible_parts(frame: Rect, above: &[Rect]) -> Vec<Rect> {
    let mut parts = vec![frame];
    for cut in above {
        let mut next = Vec::new();
        for part in parts {
            let (x0, y0) = (part.x.max(cut.x), part.y.max(cut.y));
            let (x1, y1) = ((part.x + part.width).min(cut.x + cut.width), (part.y + part.height).min(cut.y + cut.height));
            if x1 <= x0 || y1 <= y0 {
                next.push(part);
                continue;
            }
            let (right, bottom) = (part.x + part.width, part.y + part.height);
            if y0 > part.y {
                next.push(Rect::new(part.x, part.y, part.width, y0 - part.y));
            }
            if y1 < bottom {
                next.push(Rect::new(part.x, y1, part.width, bottom - y1));
            }
            if x0 > part.x {
                next.push(Rect::new(part.x, y0, x0 - part.x, y1 - y0));
            }
            if x1 < right {
                next.push(Rect::new(x1, y0, right - x1, y1 - y0));
            }
        }
        parts = next;
    }
    parts
}

/// The grey a refused window is painted in.
pub const HIDDEN_GREY: u8 = 128;

/// Paints the parts of `image` that lie under `rects` (points of the screen) flat grey. `shown` is the part of the screen the image shows.
pub fn fill_hidden(image: &mut RgbaImage, shown: Rect, rects: &[Rect]) {
    if shown.width <= 0.0 || shown.height <= 0.0 {
        return;
    }
    let (sx, sy) = (image.width() as f64 / shown.width, image.height() as f64 / shown.height);
    for rect in rects {
        let x0 = (((rect.x - shown.x) * sx).floor().max(0.0)) as u32;
        let y0 = (((rect.y - shown.y) * sy).floor().max(0.0)) as u32;
        let x1 = (((rect.x + rect.width - shown.x) * sx).ceil().min(image.width() as f64)).max(0.0) as u32;
        let y1 = (((rect.y + rect.height - shown.y) * sy).ceil().min(image.height() as f64)).max(0.0) as u32;
        for y in y0..y1 {
            for x in x0..x1 {
                image.put_pixel(x, y, image::Rgba([HIDDEN_GREY, HIDDEN_GREY, HIDDEN_GREY, 255]));
            }
        }
    }
}

/// Where the pointer was before a hover took it, and where the hover put it. The first hover of a run keeps the original place.
#[derive(Debug, Default)]
pub struct PointerMemory {
    original: Option<Point>,
    placed: Option<Point>,
}

impl PointerMemory {
    /// The pointer was at `from` and a hover moved it to `to`.
    pub fn moved(&mut self, from: Point, to: Point) {
        if self.original.is_none() {
            self.original = Some(from);
        }
        self.placed = Some(to);
    }

    /// The place to put the pointer back to, or None when nothing was moved or the user moved it since. Forgets both either way.
    pub fn restore(&mut self, now: Point) -> Option<Point> {
        let (original, placed) = (self.original.take(), self.placed.take());
        let (original, placed) = (original?, placed?);
        ((now.x - placed.x).abs() <= POINTER_TOLERANCE && (now.y - placed.y).abs() <= POINTER_TOLERANCE).then_some(original)
    }

    pub fn holds(&self) -> bool {
        self.placed.is_some()
    }
}

/// A point is inside a picture of `width` by `height` pixels that shows `frame`, as a fraction of the picture, for tests and facts.
pub fn pixel_to_point(frame: Rect, width: u32, height: u32, x: f64, y: f64) -> Option<Point> {
    if width == 0 || height == 0 || x < 0.0 || y < 0.0 || x > width as f64 || y > height as f64 {
        return None;
    }
    Some(Point { x: frame.x + x * frame.width / width as f64, y: frame.y + y * frame.height / height as f64 })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn window(id: u64, pid: u32, _bundle: &str, app: &str, title: &str) -> ListedWindow {
        ListedWindow { id, pid, app: app.into(), title: title.into() }
    }

    #[test]
    fn the_picture_leaves_out_ironpets_own_windows_and_keeps_the_order_of_the_rest() {
        const OWN: u32 = 500;
        let list = vec![
            window(1, OWN, "ai.ironpet.desktop", "ironpet", "flame"),
            window(2, 10, "com.apple.Notes", "Notes", "Shopping"),
            window(3, OWN, "ai.ironpet.desktop", "ironpet", "label"),
            window(4, OWN, "ai.ironpet.desktop", "ironpet", "outline"),
            window(5, 11, "com.apple.finder", "Finder", ""),
            window(6, OWN, "ai.ironpet.desktop", "ironpet", "card"),
            window(7, OWN, "ai.ironpet.desktop", "ironpet", "ink"),
        ];
        assert_eq!(windows_for_picture(&list, OWN), vec![2, 5]);
    }

    #[test]
    fn the_display_is_the_one_with_most_of_the_front_window_else_the_pointer_else_the_first() {
        let left = Rect::new(-1920.0, 0.0, 1920.0, 1080.0);
        let main = Rect::new(0.0, 0.0, 1440.0, 900.0);
        let displays = [main, left];
        assert_eq!(pick_display(&displays, Some(Rect::new(-1500.0, 100.0, 800.0, 600.0)), None), 1);
        assert_eq!(pick_display(&displays, Some(Rect::new(-100.0, 100.0, 400.0, 300.0)), None), 0, "most of it is on the main display");
        assert_eq!(pick_display(&displays, None, Some(Point { x: -50.0, y: 10.0 })), 1);
        assert_eq!(pick_display(&displays, None, None), 0);
        assert_eq!(pick_display(&displays, Some(Rect::new(9000.0, 0.0, 10.0, 10.0)), Some(Point { x: -50.0, y: 10.0 })), 1);
    }

    #[test]
    fn a_pixel_of_a_scaled_picture_lands_at_the_same_point_of_the_display_as_on_the_servers_own_map() {
        // A second display to the left, shown at 1920 by 1080 pixels for a frame of 2560 by 1440 points.
        let frame = Rect::new(-2560.0, -200.0, 2560.0, 1440.0);
        let at = pixel_to_point(frame, 1920, 1080, 960.0, 540.0).unwrap();
        assert_eq!((at.x, at.y), (-1280.0, 520.0));
        let corner = pixel_to_point(frame, 1920, 1080, 0.0, 0.0).unwrap();
        assert_eq!((corner.x, corner.y), (-2560.0, -200.0));
        assert!(pixel_to_point(frame, 1920, 1080, 1921.0, 5.0).is_none());
    }

    #[test]
    fn a_window_is_painted_only_where_it_shows_and_in_flat_grey() {
        let window = Rect::new(100.0, 100.0, 200.0, 100.0);
        // A window in front covers its right half.
        let parts = visible_parts(window, &[Rect::new(200.0, 0.0, 400.0, 400.0)]);
        let area: f64 = parts.iter().map(|r| r.width * r.height).sum();
        assert_eq!(area, 100.0 * 100.0);
        assert!(parts.iter().all(|r| r.x + r.width <= 200.0));
        assert!(visible_parts(window, &[Rect::new(0.0, 0.0, 1000.0, 1000.0)]).is_empty());
        // A display of 400 by 300 points shown at 800 by 600 pixels.
        let mut image = RgbaImage::from_pixel(800, 600, image::Rgba([10, 20, 30, 255]));
        fill_hidden(&mut image, Rect::new(0.0, 0.0, 400.0, 300.0), &parts);
        assert_eq!(image.get_pixel(250, 250).0, [128, 128, 128, 255], "inside the window's visible half");
        assert_eq!(image.get_pixel(450, 250).0, [10, 20, 30, 255], "under the window in front");
        assert_eq!(image.get_pixel(100, 100).0, [10, 20, 30, 255], "outside it");
    }

    #[test]
    fn a_hover_goes_back_to_where_the_pointer_was_unless_the_user_moved_it() {
        let mut memory = PointerMemory::default();
        memory.moved(Point { x: 10.0, y: 20.0 }, Point { x: 300.0, y: 400.0 });
        // A second hover keeps the first place.
        memory.moved(Point { x: 300.0, y: 400.0 }, Point { x: 350.0, y: 420.0 });
        assert!(memory.holds());
        assert_eq!(memory.restore(Point { x: 351.0, y: 419.0 }), Some(Point { x: 10.0, y: 20.0 }));
        assert!(!memory.holds());
        assert_eq!(memory.restore(Point { x: 10.0, y: 20.0 }), None, "nothing to put back twice");
        memory.moved(Point { x: 10.0, y: 20.0 }, Point { x: 300.0, y: 400.0 });
        assert_eq!(memory.restore(Point { x: 700.0, y: 400.0 }), None, "the user took the mouse");
        assert!(!memory.holds());
    }

    #[test]
    fn the_grey_print_is_a_32_by_32_grid_that_changes_when_the_picture_does() {
        let mut image = RgbaImage::from_pixel(640, 480, image::Rgba([200, 200, 200, 255]));
        let first = grey_print(&image);
        assert_eq!(first.len(), 1024);
        assert_eq!(first, grey_print(&image));
        for x in 0..160 {
            for y in 0..120 {
                image.put_pixel(x, y, image::Rgba([0, 0, 0, 255]));
            }
        }
        let second = grey_print(&image);
        assert_ne!(first, second);
        assert_eq!(second[0], 0, "the top left cell is black");
        assert_eq!(second[1023], 200);
    }
}
