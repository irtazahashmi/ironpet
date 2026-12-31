//! The sprite atlas layout of `Sources/IronPetKit/Atlas.swift`: 1536 px wide, cells of 192x208, rows 0-8 are
//! animations, rows 9-10 are look directions, and ironpet's own art adds rows 11-12 (2704 px tall).

pub const CELL_WIDTH: u32 = 192;
pub const CELL_HEIGHT: u32 = 208;
pub const SHEET_WIDTH: u32 = 1536;
pub const SHEET_HEIGHTS: [u32; 2] = [2288, 2704];

#[derive(Debug, Clone, PartialEq)]
pub struct AtlasRow {
    pub index: u32,
    /// Seconds each frame stays. The length is the frame count.
    pub durations: Vec<f64>,
    pub loops: bool,
}

impl AtlasRow {
    fn uniform(index: u32, frames: usize, each: f64, last: f64, loops: bool) -> Self {
        let mut durations = vec![each; frames - 1];
        durations.push(last);
        Self {
            index,
            durations,
            loops,
        }
    }

    pub fn idle() -> Self {
        Self {
            index: 0,
            durations: vec![0.28, 0.11, 0.11, 0.14, 0.14, 0.32],
            loops: true,
        }
    }
    pub fn run_right() -> Self {
        Self::uniform(1, 8, 0.12, 0.22, true)
    }
    pub fn run_left() -> Self {
        Self::uniform(2, 8, 0.12, 0.22, true)
    }
    pub fn waving() -> Self {
        Self::uniform(3, 4, 0.14, 0.28, false)
    }
    pub fn jumping() -> Self {
        Self::uniform(4, 5, 0.14, 0.28, false)
    }
    pub fn failed() -> Self {
        Self::uniform(5, 8, 0.14, 0.24, true)
    }
    pub fn waiting() -> Self {
        Self::uniform(6, 6, 0.15, 0.26, true)
    }
    pub fn running() -> Self {
        Self::uniform(7, 6, 0.12, 0.22, true)
    }
    pub fn review() -> Self {
        Self::uniform(8, 6, 0.15, 0.28, true)
    }
    /// The Mac's extra rows of ironpet's own sheets (the 2704 px layout). A sheet without them plays waving instead.
    pub fn drinking() -> Self {
        Self { index: 11, durations: vec![0.3, 0.3, 0.55, 0.55, 0.35, 0.9], loops: false }
    }
    pub fn stretching() -> Self {
        Self { index: 12, durations: vec![0.25, 0.25, 0.45, 0.45, 0.5, 0.5, 0.3, 0.6], loops: false }
    }

    pub fn frame_count(&self) -> usize {
        self.durations.len()
    }

    /// The frame to show `elapsed` seconds into the animation. A looping row wraps and a one-shot row holds its last frame.
    pub fn frame_at(&self, elapsed: f64) -> usize {
        let total: f64 = self.durations.iter().sum();
        if total <= 0.0 || self.durations.is_empty() {
            return 0;
        }
        let mut t = if self.loops {
            elapsed.rem_euclid(total)
        } else {
            elapsed.max(0.0)
        };
        for (i, d) in self.durations.iter().enumerate() {
            if t < *d {
                return i;
            }
            t -= d;
        }
        self.durations.len() - 1
    }

    /// Seconds from `elapsed` until the shown frame changes, or `None` when it never does (a one-shot row on its last frame, or a row
    /// with one frame). A window needs a redraw only then.
    pub fn seconds_until_next_frame(&self, elapsed: f64) -> Option<f64> {
        let total: f64 = self.durations.iter().sum();
        if total <= 0.0 || self.durations.len() < 2 {
            return None;
        }
        if !self.loops && elapsed >= total - self.durations[self.durations.len() - 1] {
            return None;
        }
        let mut t = if self.loops { elapsed.rem_euclid(total) } else { elapsed.max(0.0) };
        for d in &self.durations {
            if t < *d {
                return Some((*d - t).max(0.001));
            }
            t -= d;
        }
        None
    }
}

/// A pixel rectangle of the sheet.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Cell {
    pub x: u32,
    pub y: u32,
    pub width: u32,
    pub height: u32,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AtlasError {
    /// The bytes are not a PNG or WebP image.
    NotAnImage,
    /// The image is not 1536 px wide and 2288 or 2704 px tall.
    WrongSize { width: u32, height: u32 },
}

impl std::fmt::Display for AtlasError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::NotAnImage => write!(f, "the sprite sheet is not a PNG or WebP image"),
            Self::WrongSize { width, height } => {
                write!(f, "the sprite sheet is {width}x{height}, not the 1536x2288 or 1536x2704 atlas layout")
            }
        }
    }
}

impl std::error::Error for AtlasError {}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Atlas {
    pub width: u32,
    pub height: u32,
}

impl Atlas {
    pub fn new(width: u32, height: u32) -> Result<Self, AtlasError> {
        if width == SHEET_WIDTH && SHEET_HEIGHTS.contains(&height) {
            Ok(Self { width, height })
        } else {
            Err(AtlasError::WrongSize { width, height })
        }
    }

    /// Reads the size from the image header and checks the layout. It does not decode the pixels.
    pub fn parse(bytes: &[u8]) -> Result<Self, AtlasError> {
        let size = imagesize::blob_size(bytes).map_err(|_| AtlasError::NotAnImage)?;
        match imagesize::image_type(bytes) {
            Ok(imagesize::ImageType::Png) | Ok(imagesize::ImageType::Webp) => {}
            _ => return Err(AtlasError::NotAnImage),
        }
        Self::new(size.width as u32, size.height as u32)
    }

    pub fn row_count(&self) -> u32 {
        self.height / CELL_HEIGHT
    }

    /// Whether the sheet has an animation row. Rows 9 and 10 hold look directions and have no animation.
    pub fn has(&self, row: &AtlasRow) -> bool {
        row.index < self.row_count() && !(9..11).contains(&row.index)
    }

    /// Where a frame sits in the sheet, or `None` for a row the sheet lacks.
    pub fn cell(&self, row: &AtlasRow, frame: usize) -> Option<Cell> {
        if !self.has(row) || row.durations.is_empty() {
            return None;
        }
        let col = frame.min(row.frame_count() - 1) as u32;
        Some(Cell {
            x: col * CELL_WIDTH,
            y: row.index * CELL_HEIGHT,
            width: CELL_WIDTH,
            height: CELL_HEIGHT,
        })
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn the_next_frame_comes_when_the_shown_one_ends() {
        let row = AtlasRow::uniform(0, 3, 0.1, 0.1, true);
        assert!((row.seconds_until_next_frame(0.04).unwrap() - 0.06).abs() < 1e-9);
        assert!((row.seconds_until_next_frame(0.31).unwrap() - 0.09).abs() < 1e-9, "a looping row wraps");
        let once = AtlasRow::uniform(0, 3, 0.1, 0.1, false);
        assert!(once.seconds_until_next_frame(0.15).is_some());
        assert_eq!(once.seconds_until_next_frame(0.25), None, "a one-shot row holds its last frame");
    }

    use super::*;

    /// A PNG header with the given size. The header is all `parse` reads.
    fn png_header(width: u32, height: u32) -> Vec<u8> {
        let mut b = vec![
            0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, b'I', b'H', b'D', b'R',
        ];
        b.extend(width.to_be_bytes());
        b.extend(height.to_be_bytes());
        b.extend([8, 6, 0, 0, 0]);
        b
    }

    #[test]
    fn accepts_both_atlas_heights() {
        assert_eq!(
            Atlas::parse(&png_header(1536, 2288)).unwrap().row_count(),
            11
        );
        assert_eq!(
            Atlas::parse(&png_header(1536, 2704)).unwrap().row_count(),
            13
        );
    }

    #[test]
    fn rejects_other_sizes_and_other_data() {
        assert_eq!(
            Atlas::parse(&png_header(1536, 1000)),
            Err(AtlasError::WrongSize {
                width: 1536,
                height: 1000
            })
        );
        assert_eq!(Atlas::parse(b"not an image"), Err(AtlasError::NotAnImage));
    }

    #[test]
    fn idle_frame_is_cut_from_the_first_row() {
        let atlas = Atlas::new(1536, 2288).unwrap();
        let idle = AtlasRow::idle();
        assert_eq!(idle.frame_count(), 6);
        assert_eq!(
            atlas.cell(&idle, 0),
            Some(Cell {
                x: 0,
                y: 0,
                width: 192,
                height: 208
            })
        );
        assert_eq!(
            atlas.cell(&idle, 5),
            Some(Cell {
                x: 960,
                y: 0,
                width: 192,
                height: 208
            })
        );
        assert_eq!(atlas.cell(&idle, 99).unwrap().x, 960);
    }

    #[test]
    fn rows_beyond_the_sheet_and_look_rows_have_no_animation() {
        let short = Atlas::new(1536, 2288).unwrap();
        let drinking = AtlasRow {
            index: 11,
            durations: vec![0.3; 6],
            loops: false,
        };
        assert!(!short.has(&drinking));
        assert!(Atlas::new(1536, 2704).unwrap().has(&drinking));
        assert!(!short.has(&AtlasRow {
            index: 9,
            durations: vec![1.0],
            loops: true
        }));
    }

    #[test]
    fn looping_row_wraps_and_one_shot_row_holds() {
        let idle = AtlasRow::idle();
        assert_eq!(idle.frame_at(0.0), 0);
        assert_eq!(idle.frame_at(0.29), 1);
        assert_eq!(idle.frame_at(1.10 + 0.01), 0); // total is 1.10 s
        let wave = AtlasRow::waving();
        assert_eq!(wave.frame_at(100.0), 3);
    }
}
