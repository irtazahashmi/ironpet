//! The tray icon as data and pixels: what the Mac's `MenuBarState` and `MenuBarIcon.render` do, without a window system.
//!
//! `MenuBarState` decides the activity, the badge text and the tooltip. `template_icon` draws the pet as the Mac does: idle frame 0,
//! cropped to its opaque bounds, fitted into 36 px with a 3 px inset, filled solid black, with a 4.5 px dot inside a 6.5 px cut-out
//! while the pet is busy. `colour_icon` is the same image in the pet's own colours, with the badge painted in, for systems that have
//! no template image and no tray title.

/// What the pet is doing, as the icon shows it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Activity {
    #[default]
    Idle,
    Listening,
    Working,
    Recording,
    NeedsAttention,
}

impl Activity {
    pub fn label(self) -> &'static str {
        match self {
            Activity::Idle => "Idle",
            Activity::Listening => "Listening",
            Activity::Working => "Working",
            Activity::Recording => "Recording meeting",
            Activity::NeedsAttention => "Needs attention",
        }
    }

    /// Whether the icon draws the small dot in its corner.
    pub fn shows_indicator(self) -> bool {
        self != Activity::Idle
    }

    /// The dot's colour where the icon has colours (Windows, Linux).
    fn colour(self) -> [u8; 3] {
        match self {
            Activity::Idle => [0x7a, 0xa2, 0xf7],
            Activity::Listening => [0x30, 0xA4, 0x6C],
            Activity::Working => [0x7a, 0xa2, 0xf7],
            Activity::Recording | Activity::NeedsAttention => [0xE5, 0x48, 0x4D],
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct MenuBarState {
    pub pet_name: String,
    pub activity: Activity,
    pub attention_count: usize,
}

impl MenuBarState {
    /// The state from the pet's mood (the host's mood word), its badge, the inbox, the desktop helper and a meeting recording.
    pub fn make(
        pet_name: &str,
        mood: &str,
        badge: i64,
        inbox_count: i64,
        desktop_active: bool,
        meeting_recording: bool,
    ) -> Self {
        let needs_input = matches!(mood, "needsInput" | "waiting" | "attention");
        let failed = matches!(mood, "failed" | "error");
        let done = mood == "done";
        let mood_attention = if needs_input || failed || done { badge.max(0) } else { 0 };
        let total = mood_attention + inbox_count.max(0);
        let activity = if meeting_recording {
            Activity::Recording
        } else if needs_input || failed {
            Activity::NeedsAttention
        } else if matches!(mood, "listening" | "attentive") {
            Activity::Listening
        } else if desktop_active || matches!(mood, "working" | "running" | "busy") {
            Activity::Working
        } else if total > 0 {
            Activity::NeedsAttention
        } else {
            Activity::Idle
        };
        Self { pet_name: pet_name.to_string(), activity, attention_count: total as usize }
    }

    /// The count beside the icon, empty when nothing needs attention.
    pub fn badge_text(&self) -> String {
        match self.attention_count {
            0 => String::new(),
            n if n > 99 => "99+".to_string(),
            n => n.to_string(),
        }
    }

    /// The tooltip and the screen reader label.
    pub fn accessibility_label(&self) -> String {
        let name = if self.pet_name.is_empty() { "IronPet" } else { &self.pet_name };
        if self.attention_count > 0 {
            let word = if self.attention_count == 1 { "item needs attention" } else { "items need attention" };
            if self.activity == Activity::NeedsAttention {
                return format!("{name} \u{2014} {} {word}", self.attention_count);
            }
            return format!("{name} \u{2014} {}, {} {word}", self.activity.label(), self.attention_count);
        }
        format!("{name} \u{2014} {}", self.activity.label())
    }
}

/// The pixels of the sprite's idle frame 0, straight (not premultiplied) RGBA.
#[derive(Debug, Clone, Copy)]
pub struct Frame<'a> {
    pub rgba: &'a [u8],
    pub width: u32,
    pub height: u32,
}

/// The tray image: `SIZE` by `SIZE` straight RGBA.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TrayImage {
    pub size: u32,
    pub rgba: Vec<u8>,
}

impl TrayImage {
    /// The pixels as the ARGB32 bytes (network byte order) that StatusNotifierItem expects.
    pub fn argb(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(self.rgba.len());
        for p in self.rgba.chunks_exact(4) {
            out.extend([p[3], p[0], p[1], p[2]]);
        }
        out
    }
}

/// The side of the icon in pixels, two per point of the Mac's 18 pt template image.
pub const SIZE: u32 = 36;
const INSET: f32 = 3.0;
const DOT_RADIUS: f32 = 4.5;
const CUTOUT_RADIUS: f32 = 6.5;

/// The inclusive pixel bounds `(x0, y0, x1, y1)` of what is not fully transparent, as `DockIcon.opaqueBounds`.
pub fn opaque_bounds(frame: Frame) -> Option<(u32, u32, u32, u32)> {
    let (mut x0, mut y0, mut x1, mut y1) = (u32::MAX, u32::MAX, 0, 0);
    let mut found = false;
    for y in 0..frame.height {
        for x in 0..frame.width {
            if frame.rgba[((y * frame.width + x) * 4 + 3) as usize] != 0 {
                found = true;
                x0 = x0.min(x);
                y0 = y0.min(y);
                x1 = x1.max(x);
                y1 = y1.max(y);
            }
        }
    }
    found.then_some((x0, y0, x1, y1))
}

/// Premultiplied float RGBA of the frame's opaque part, centred in the icon and fitted inside `SIZE - 2 * INSET`.
fn fitted(frame: Frame) -> Option<Vec<[f32; 4]>> {
    let (x0, y0, x1, y1) = opaque_bounds(frame)?;
    let (vw, vh) = ((x1 - x0 + 1) as f32, (y1 - y0 + 1) as f32);
    let target = SIZE as f32 - INSET * 2.0;
    let scale = (target / vw).min(target / vh);
    let (cx, cy) = ((x0 + x1 + 1) as f32 / 2.0, (y0 + y1 + 1) as f32 / 2.0);
    let centre = SIZE as f32 / 2.0;
    let footprint = 1.0 / scale;
    let mut out = vec![[0.0f32; 4]; (SIZE * SIZE) as usize];
    for dy in 0..SIZE {
        for dx in 0..SIZE {
            // The source area this pixel covers. A box filter over it averages the premultiplied colour.
            let sx0 = (dx as f32 - centre) / scale + cx;
            let sy0 = (dy as f32 - centre) / scale + cy;
            let (sx1, sy1) = (sx0 + footprint, sy0 + footprint);
            let mut sum = [0.0f32; 4];
            let mut weight = 0.0f32;
            let (ix0, ix1) = (sx0.floor().max(0.0) as i64, (sx1.ceil() as i64).min(frame.width as i64));
            let (iy0, iy1) = (sy0.floor().max(0.0) as i64, (sy1.ceil() as i64).min(frame.height as i64));
            for sy in iy0..iy1 {
                let wy = (sy1.min(sy as f32 + 1.0) - sy0.max(sy as f32)).max(0.0);
                for sx in ix0..ix1 {
                    let wx = (sx1.min(sx as f32 + 1.0) - sx0.max(sx as f32)).max(0.0);
                    let w = wx * wy;
                    let i = ((sy as u32 * frame.width + sx as u32) * 4) as usize;
                    let a = frame.rgba[i + 3] as f32 / 255.0;
                    sum[0] += frame.rgba[i] as f32 / 255.0 * a * w;
                    sum[1] += frame.rgba[i + 1] as f32 / 255.0 * a * w;
                    sum[2] += frame.rgba[i + 2] as f32 / 255.0 * a * w;
                    sum[3] += a * w;
                    weight += w;
                }
            }
            // Area outside the frame counts as transparent, so the weight is the whole footprint.
            let total = (footprint * footprint).max(weight);
            if total > 0.0 {
                out[(dy * SIZE + dx) as usize] = sum.map(|v| v / total);
            }
        }
    }
    Some(out)
}

/// How much of the pixel `(x, y)` a circle covers, from 4 by 4 samples.
fn circle_cover(x: u32, y: u32, cx: f32, cy: f32, r: f32) -> f32 {
    let mut hit = 0;
    for sy in 0..4 {
        for sx in 0..4 {
            let (px, py) = (x as f32 + (sx as f32 + 0.5) / 4.0, y as f32 + (sy as f32 + 0.5) / 4.0);
            if (px - cx).hypot(py - cy) <= r {
                hit += 1;
            }
        }
    }
    hit as f32 / 16.0
}

/// The dot's centre: the bottom right corner, as the Mac (`pixels - 4.5 - 1` from the left and `4.5 + 1` from the bottom).
fn dot_centre() -> (f32, f32) {
    (SIZE as f32 - DOT_RADIUS - 1.0, SIZE as f32 - DOT_RADIUS - 1.0)
}

/// An ellipse's coverage of a pixel, from 4 by 4 samples.
fn ellipse_cover(x: u32, y: u32, cx: f32, cy: f32, rx: f32, ry: f32) -> f32 {
    let mut hit = 0;
    for sy in 0..4 {
        for sx in 0..4 {
            let (px, py) = (x as f32 + (sx as f32 + 0.5) / 4.0, y as f32 + (sy as f32 + 0.5) / 4.0);
            if ((px - cx) / rx).powi(2) + ((py - cy) / ry).powi(2) <= 1.0 {
                hit += 1;
            }
        }
    }
    hit as f32 / 16.0
}

/// The neutral pet outline shown until the pet loads: the paw of `assets/icons/paw.svg` (a pad and four toes on a 24 unit grid).
fn paw() -> Vec<f32> {
    let unit = (SIZE as f32 - INSET * 2.0) / 24.0 * 1.0;
    let shapes = [(12.0, 16.0, 4.6, 3.6), (5.8, 11.0, 1.8, 2.4), (9.6, 6.6, 1.8, 2.4), (14.4, 6.6, 1.8, 2.4), (18.2, 11.0, 1.8, 2.4)];
    let mut alpha = vec![0.0f32; (SIZE * SIZE) as usize];
    for y in 0..SIZE {
        for x in 0..SIZE {
            let mut a = 0.0f32;
            for (cx, cy, rx, ry) in shapes {
                // The svg's 0.8 stroke widens each ellipse by 0.4 on every side.
                let c = ellipse_cover(
                    x,
                    y,
                    INSET + cx * unit,
                    INSET + cy * unit,
                    (rx + 0.4) * unit,
                    (ry + 0.4) * unit,
                );
                a = a.max(c);
            }
            alpha[(y * SIZE + x) as usize] = a;
        }
    }
    alpha
}

fn black(alpha: &[f32]) -> Vec<[f32; 4]> {
    alpha.iter().map(|&a| [0.0, 0.0, 0.0, a]).collect()
}

/// Cuts the dot's hole and fills the dot, as the Mac does for a busy pet. `colour` is the dot's colour, `None` is black.
fn add_dot(pixels: &mut [[f32; 4]], colour: Option<[u8; 3]>) {
    let (cx, cy) = dot_centre();
    let rgb = colour.map_or([0.0; 3], |c| c.map(|v| v as f32 / 255.0));
    for y in 0..SIZE {
        for x in 0..SIZE {
            let p = &mut pixels[(y * SIZE + x) as usize];
            let cut = circle_cover(x, y, cx, cy, CUTOUT_RADIUS);
            *p = p.map(|v| v * (1.0 - cut));
            let dot = circle_cover(x, y, cx, cy, DOT_RADIUS);
            let keep = 1.0 - dot;
            // Premultiplied "source over": dot colour at `dot` coverage over what is left.
            *p = [p[0] * keep + rgb[0] * dot, p[1] * keep + rgb[1] * dot, p[2] * keep + rgb[2] * dot, p[3] * keep + dot];
        }
    }
}

fn to_straight(pixels: &[[f32; 4]]) -> TrayImage {
    let mut rgba = Vec::with_capacity(pixels.len() * 4);
    for p in pixels {
        let a = p[3].clamp(0.0, 1.0);
        if a <= 0.0 {
            rgba.extend([0, 0, 0, 0]);
        } else {
            let c = |v: f32| ((v / a).clamp(0.0, 1.0) * 255.0).round() as u8;
            rgba.extend([c(p[0]), c(p[1]), c(p[2]), (a * 255.0).round() as u8]);
        }
    }
    TrayImage { size: SIZE, rgba }
}

/// The Mac's template icon: the silhouette solid black, so macOS tints it for a light or dark menu bar. `frame` is None until the pet
/// loads, and the paw shows instead.
pub fn template_icon(frame: Option<Frame>, shows_indicator: bool) -> TrayImage {
    let mut pixels = match frame.and_then(fitted) {
        Some(p) => p.into_iter().map(|p| [0.0, 0.0, 0.0, p[3]]).collect(),
        None => black(&paw()),
    };
    if shows_indicator {
        add_dot(&mut pixels, None);
    }
    to_straight(&pixels)
}

/// A 3 by 5 pixel font for the badge: digits and "+".
fn glyph(c: char) -> Option<[u8; 5]> {
    Some(match c {
        '0' => [0b111, 0b101, 0b101, 0b101, 0b111],
        '1' => [0b010, 0b110, 0b010, 0b010, 0b111],
        '2' => [0b111, 0b001, 0b111, 0b100, 0b111],
        '3' => [0b111, 0b001, 0b111, 0b001, 0b111],
        '4' => [0b101, 0b101, 0b111, 0b001, 0b001],
        '5' => [0b111, 0b100, 0b111, 0b001, 0b111],
        '6' => [0b111, 0b100, 0b111, 0b101, 0b111],
        '7' => [0b111, 0b001, 0b010, 0b010, 0b010],
        '8' => [0b111, 0b101, 0b111, 0b101, 0b111],
        '9' => [0b111, 0b101, 0b111, 0b001, 0b111],
        '+' => [0b000, 0b010, 0b111, 0b010, 0b000],
        _ => return None,
    })
}

/// The icon where there is no template image and no tray title (Windows, Linux): the pet in its own colours, the activity dot, and
/// the count painted in a red disc at the top right. A count above nine shows as "9+", which is all that fits.
pub fn colour_icon(frame: Option<Frame>, state: &MenuBarState) -> TrayImage {
    let mut pixels = match frame.and_then(fitted) {
        Some(p) => p,
        // The paw in a neutral grey.
        None => paw().into_iter().map(|a| [0.55 * a, 0.55 * a, 0.58 * a, a]).collect(),
    };
    if state.activity.shows_indicator() {
        add_dot(&mut pixels, Some(state.activity.colour()));
    }
    let text = match state.attention_count {
        0 => String::new(),
        n if n > 9 => "9+".to_string(),
        n => n.to_string(),
    };
    if !text.is_empty() {
        let (cx, cy, r) = (SIZE as f32 - 10.0, 10.0, 10.0);
        let red = [0xE5 as f32 / 255.0, 0x48 as f32 / 255.0, 0x4D as f32 / 255.0];
        for y in 0..SIZE {
            for x in 0..SIZE {
                let cover = circle_cover(x, y, cx, cy, r);
                let p = &mut pixels[(y * SIZE + x) as usize];
                let keep = 1.0 - cover;
                *p = [p[0] * keep + red[0] * cover, p[1] * keep + red[1] * cover, p[2] * keep + red[2] * cover, p[3] * keep + cover];
            }
        }
        // Glyphs at 3 pixels per font pixel (9 wide, 15 tall for one digit) would not fit a 20 px disc with "9+", so use 2.
        let scale = 2u32;
        let glyphs: Vec<[u8; 5]> = text.chars().filter_map(glyph).collect();
        let width = glyphs.len() as u32 * 3 * scale + (glyphs.len() as u32 - 1) * scale;
        let left = (cx - width as f32 / 2.0).round() as u32;
        let top = (cy - 5.0 * scale as f32 / 2.0).round() as u32;
        for (g, rows) in glyphs.iter().enumerate() {
            for (row, bits) in rows.iter().enumerate() {
                for col in 0..3u32 {
                    if bits >> (2 - col) & 1 == 1 {
                        for dy in 0..scale {
                            for dx in 0..scale {
                                let x = left + g as u32 * 4 * scale + col * scale + dx;
                                let y = top + row as u32 * scale + dy;
                                if x < SIZE && y < SIZE {
                                    pixels[(y * SIZE + x) as usize] = [1.0, 1.0, 1.0, 1.0];
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    to_straight(&pixels)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn make(mood: &str, badge: i64, inbox: i64, desktop: bool, recording: bool) -> MenuBarState {
        MenuBarState::make("Ghost", mood, badge, inbox, desktop, recording)
    }

    // The next five tests are `Tests/IronPetCoreTests/MenuBarStateTests.swift`, case for case.
    #[test]
    fn idle_state_has_no_badge_and_idle_label() {
        let state = make("idle", 0, 0, false, false);
        assert_eq!(state.activity, Activity::Idle);
        assert_eq!(state.attention_count, 0);
        assert_eq!(state.badge_text(), "");
        assert!(!state.activity.shows_indicator());
        assert_eq!(state.accessibility_label(), "Ghost \u{2014} Idle");
    }

    #[test]
    fn recording_wins_over_mood_and_desktop_helper() {
        let state = make("needsInput", 2, 1, true, true);
        assert_eq!(state.activity, Activity::Recording);
        assert_eq!(state.attention_count, 3);
        assert_eq!(state.badge_text(), "3");
        assert!(state.activity.shows_indicator());
        assert_eq!(state.accessibility_label(), "Ghost \u{2014} Recording meeting, 3 items need attention");
    }

    #[test]
    fn needs_input_and_failed_map_to_needs_attention() {
        let waiting = make("needsInput", 1, 0, false, false);
        assert_eq!(waiting.activity, Activity::NeedsAttention);
        assert_eq!(waiting.accessibility_label(), "Ghost \u{2014} 1 item needs attention");
        let failed = make("failed", 0, 0, false, false);
        assert_eq!(failed.activity, Activity::NeedsAttention);
        assert_eq!(failed.accessibility_label(), "Ghost \u{2014} Needs attention");
    }

    #[test]
    fn listening_attentive_and_desktop_working_states() {
        for mood in ["listening", "attentive"] {
            let state = make(mood, 0, 0, false, false);
            assert_eq!(state.activity, Activity::Listening);
            assert_eq!(state.accessibility_label(), "Ghost \u{2014} Listening");
        }
        let desktop = make("idle", 0, 0, true, false);
        assert_eq!(desktop.activity, Activity::Working);
        assert_eq!(desktop.accessibility_label(), "Ghost \u{2014} Working");
        let sessions = make("working", 2, 0, false, false);
        assert_eq!(sessions.activity, Activity::Working);
        assert_eq!(sessions.attention_count, 0);
        assert_eq!(sessions.badge_text(), "");
        assert_eq!(sessions.accessibility_label(), "Ghost \u{2014} Working");
    }

    #[test]
    fn inbox_count_promotes_idle_to_needs_attention_and_caps_at_99_plus() {
        let inbox = make("idle", 0, 4, false, false);
        assert_eq!(inbox.activity, Activity::NeedsAttention);
        assert_eq!(inbox.badge_text(), "4");
        let huge = MenuBarState::make("", "needsInput", 60, 55, false, false);
        assert_eq!(huge.badge_text(), "99+");
        assert_eq!(huge.accessibility_label(), "IronPet \u{2014} 115 items need attention");
    }

    #[test]
    fn the_hosts_other_mood_words_map_as_the_pet_view_maps_them() {
        assert_eq!(make("waiting", 1, 0, false, false).activity, Activity::NeedsAttention);
        assert_eq!(make("error", 0, 0, false, false).activity, Activity::NeedsAttention);
        assert_eq!(make("busy", 0, 0, false, false).activity, Activity::Working);
    }

    /// A 192 by 208 cell with an opaque blue block at x 40..152, y 40..168, as `MenuBarIconTests.makeAtlas` draws it.
    fn sprite() -> Vec<u8> {
        let (w, h) = (192usize, 208usize);
        let mut rgba = vec![0u8; w * h * 4];
        for y in 40..168 {
            for x in 40..152 {
                rgba[(y * w + x) * 4..][..4].copy_from_slice(&[51, 153, 230, 255]);
            }
        }
        rgba
    }

    fn frame(rgba: &[u8]) -> Frame<'_> {
        Frame { rgba, width: 192, height: 208 }
    }

    fn alpha(image: &TrayImage, x: u32, y: u32) -> u8 {
        image.rgba[((y * image.size + x) * 4 + 3) as usize]
    }

    #[test]
    fn the_opaque_bounds_are_the_block_and_an_empty_frame_has_none() {
        let rgba = sprite();
        assert_eq!(opaque_bounds(frame(&rgba)), Some((40, 40, 151, 167)));
        assert_eq!(opaque_bounds(frame(&vec![0u8; 192 * 208 * 4])), None);
    }

    #[test]
    fn the_template_fits_the_block_into_36_px_with_a_3_px_inset_and_is_solid_black() {
        let rgba = sprite();
        let image = template_icon(Some(frame(&rgba)), false);
        assert_eq!((image.size, image.rgba.len()), (36, 36 * 36 * 4));
        // The 112 by 128 block fits the 30 px box by its height: 128 * 30/128 = 30 tall, 26.25 wide, centred.
        let rows: Vec<u32> = (0..36).filter(|&y| (0..36).any(|x| alpha(&image, x, y) > 0)).collect();
        assert_eq!((rows[0], *rows.last().unwrap()), (3, 32), "3 px of space above and below");
        let cols: Vec<u32> = (0..36).filter(|&x| (0..36).any(|y| alpha(&image, x, y) > 0)).collect();
        assert!(cols[0] >= 4 && cols[0] <= 5 && *cols.last().unwrap() >= 30 && *cols.last().unwrap() <= 31, "{cols:?}");
        assert_eq!(alpha(&image, 18, 18), 255);
        for p in image.rgba.chunks_exact(4).filter(|p| p[3] > 0) {
            assert_eq!(&p[..3], &[0, 0, 0], "every visible pixel is black");
        }
    }

    #[test]
    fn a_busy_pet_gets_a_dot_inside_a_cut_out_in_the_bottom_right_corner() {
        let rgba = sprite();
        let idle = template_icon(Some(frame(&rgba)), false);
        let busy = template_icon(Some(frame(&rgba)), true);
        assert_ne!(idle, busy);
        // The dot's centre is solid, the ring between 4.5 and 6.5 px is cut out, and far from it nothing changed.
        assert_eq!(alpha(&busy, 30, 30), 255);
        assert_eq!(alpha(&idle, 30, 30), 255);
        // 6 px from the centre on the left: inside the cut-out but outside the dot.
        assert_eq!(alpha(&busy, 24, 30), 0, "the cut-out clears the silhouette");
        assert_eq!(alpha(&idle, 24, 30), 255);
        assert_eq!(alpha(&busy, 5, 18), alpha(&idle, 5, 18));
        assert_eq!(alpha(&busy, 18, 5), alpha(&idle, 18, 5));
    }

    #[test]
    fn before_the_pet_loads_a_paw_shows_and_a_blank_frame_gives_the_paw_too() {
        let paw = template_icon(None, false);
        assert!(paw.rgba.chunks_exact(4).any(|p| p[3] == 255), "the pad is solid");
        assert_eq!(alpha(&paw, 0, 0), 0);
        assert_eq!(alpha(&paw, 18, 22), 255, "the pad is below the middle");
        let blank = vec![0u8; 192 * 208 * 4];
        assert_eq!(template_icon(Some(frame(&blank)), false), paw);
    }

    #[test]
    fn the_colour_icon_keeps_the_sprite_colours_and_paints_the_badge() {
        let rgba = sprite();
        let calm = make("idle", 0, 0, false, false);
        let plain = colour_icon(Some(frame(&rgba)), &calm);
        let at = (18 * 36 + 18) * 4;
        assert_eq!(&plain.rgba[at..at + 4], &[51, 153, 230, 255]);

        let three = colour_icon(Some(frame(&rgba)), &make("needsInput", 3, 0, false, false));
        // The red disc at the top right replaces the sprite there, and its middle holds white digit pixels.
        let disc = ((10 * 36 + 28) * 4) as usize;
        assert_ne!(&three.rgba[disc..disc + 4], &plain.rgba[disc..disc + 4]);
        let white = three.rgba.chunks_exact(4).filter(|p| p == &[255, 255, 255, 255]).count();
        assert!(white > 8, "the digit is painted in white: {white}");
        let red = &three.rgba[((3 * 36 + 28) * 4) as usize..][..4];
        assert_eq!(&red[..3], &[0xE5, 0x48, 0x4D]);

        let many = colour_icon(Some(frame(&rgba)), &make("needsInput", 12, 0, false, false));
        assert_ne!(many, three, "the count changes the picture");
    }

    #[test]
    fn argb_puts_the_alpha_first() {
        let image = TrayImage { size: 1, rgba: vec![1, 2, 3, 4] };
        assert_eq!(image.argb(), vec![4, 1, 2, 3]);
    }
}
