//! Reply drafts in the desktop app. The shortcut asks the Mac server to read the focused field of the app in front, draft a reply with the
//! agent and write it into the field (`POST /v1/reply-draft/press`). The server does all of that, under the privacy rules of screen capture.
//! The app only draws what the server reports: a border on the field while the agent works, and a short line when nothing was written.
//! The rules of the overlay are the Mac's `ReplyDraftOverlay`: the border sits 3 points outside the field, a small mark by the pointer
//! stands in when the field's frame is unknown, and the line goes just below the field, or above it when there is no room.

use serde::Deserialize;

/// How far the border sits outside the field's frame.
pub const OUTSET: f32 = 3.0;
/// The side of the mark that stands in for a field whose frame is unknown.
pub const MARK: f32 = 36.0;
/// The gap between the field and the line.
pub const GAP: f32 = 6.0;
/// The space kept to the edges of the screen.
pub const MARGIN: f32 = 8.0;

/// A rectangle with the origin at the top left of the primary screen, in points.
#[derive(Debug, Clone, Copy, PartialEq, Deserialize)]
pub struct Rect {
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
}

impl Rect {
    pub fn bottom(&self) -> f32 {
        self.y + self.height
    }
}

/// The answer of `GET /v1/reply-draft`.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct Status {
    pub state: String,
    #[serde(default)]
    pub message: Option<String>,
    #[serde(default)]
    pub anchor: Option<Rect>,
    #[serde(default)]
    pub seq: i64,
}

impl Status {
    pub fn idle() -> Self {
        Self { state: "idle".into(), message: None, anchor: None, seq: 0 }
    }
}

/// What the overlay window shows.
#[derive(Debug, Clone, PartialEq, Default)]
pub enum Overlay {
    #[default]
    Hidden,
    /// The agent works. `anchor` is the field, or `None` for the mark by the pointer.
    Working { anchor: Option<Rect> },
    /// Why nothing was written, or what went wrong.
    Message { text: String, anchor: Option<Rect> },
}

pub fn overlay(status: &Status) -> Overlay {
    match status.state.as_str() {
        "working" => Overlay::Working { anchor: status.anchor },
        "message" => match status.message.as_deref().map(str::trim).filter(|m| !m.is_empty()) {
            Some(text) => Overlay::Message { text: text.to_string(), anchor: status.anchor },
            None => Overlay::Hidden,
        },
        _ => Overlay::Hidden,
    }
}

/// The frame of the border or mark. `pointer` is where the mouse is.
pub fn progress_frame(anchor: Option<Rect>, pointer: (f32, f32)) -> Rect {
    match anchor {
        Some(a) => Rect { x: a.x - OUTSET, y: a.y - OUTSET, width: a.width + 2.0 * OUTSET, height: a.height + 2.0 * OUTSET },
        None => Rect { x: pointer.0 + 12.0, y: pointer.1 + 12.0, width: MARK, height: MARK },
    }
}

/// The top left of a line of `size` (width, height): below the field, above it when there is no room below, by the pointer when the
/// field's frame is unknown, and always inside `screen`.
pub fn message_origin(size: (f32, f32), anchor: Option<Rect>, pointer: (f32, f32), screen: Rect) -> (f32, f32) {
    let reference = anchor.unwrap_or(Rect { x: pointer.0, y: pointer.1, width: 0.0, height: 0.0 });
    let mut y = reference.bottom() + GAP;
    if y + size.1 > screen.bottom() - MARGIN {
        y = reference.y - size.1 - GAP;
    }
    let x = reference.x.min(screen.x + screen.width - size.0 - MARGIN).max(screen.x + MARGIN);
    let y = y.min(screen.bottom() - size.1 - MARGIN).max(screen.y + MARGIN);
    (x, y)
}

/// Decides how long the app keeps asking after the shortcut. It asks while the draft is made, and a moment longer in case the server
/// has not yet moved from `idle` to `working`.
#[derive(Debug, Default)]
pub struct Watch {
    seen_active: bool,
    idle_reads: u32,
}

impl Watch {
    /// How many idle answers in a row, before the server was seen busy, end the watch. At 250 ms apart this is a second.
    const PATIENCE: u32 = 4;

    pub fn new() -> Self {
        Self::default()
    }

    /// One answer. True while the app should ask again.
    pub fn answer(&mut self, status: &Status) -> bool {
        if status.state == "idle" {
            self.idle_reads += 1;
            return !self.seen_active && self.idle_reads < Self::PATIENCE;
        }
        self.seen_active = true;
        self.idle_reads = 0;
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn status(json: &str) -> Status {
        serde_json::from_str(json).unwrap()
    }

    const SCREEN: Rect = Rect { x: 0.0, y: 0.0, width: 1440.0, height: 900.0 };

    #[test]
    fn the_answer_decodes_into_what_the_overlay_shows() {
        let working = status(r#"{"seq":2,"state":"working","anchor":{"x":100,"y":200,"width":300,"height":40}}"#);
        assert_eq!(overlay(&working), Overlay::Working { anchor: Some(Rect { x: 100.0, y: 200.0, width: 300.0, height: 40.0 }) });
        let unknown = status(r#"{"seq":2,"state":"working","anchor":null}"#);
        assert_eq!(overlay(&unknown), Overlay::Working { anchor: None });
        let message = status(r#"{"seq":3,"state":"message","message":" No text field has focus. ","anchor":null}"#);
        assert_eq!(overlay(&message), Overlay::Message { text: "No text field has focus.".into(), anchor: None });
        assert_eq!(overlay(&status(r#"{"seq":4,"state":"idle","anchor":null}"#)), Overlay::Hidden);
        assert_eq!(overlay(&status(r#"{"seq":5,"state":"message","message":"  "}"#)), Overlay::Hidden);
    }

    #[test]
    fn the_overlay_shows_the_servers_line_unchanged_even_with_screen_capture_off() {
        // The Mac's own lines for what it did not read, as `ReplyDraftSkip.message` words them. The server decides, the overlay never rewords.
        for line in [
            "com.1password.1password is on the deny list, so ironpet did not read it.",
            "A password field has focus, so ironpet did not read this window.",
            "Screen capture is paused, so ironpet did not read this window.",
            "The screen is locked, so ironpet did not read this window.",
        ] {
            let status = Status { seq: 1, state: "message".into(), message: Some(line.into()), anchor: None };
            assert_eq!(overlay(&status), Overlay::Message { text: line.into(), anchor: None });
        }
    }

    #[test]
    fn the_border_sits_three_points_outside_the_field_and_the_mark_by_the_pointer() {
        let frame = progress_frame(Some(Rect { x: 100.0, y: 200.0, width: 300.0, height: 40.0 }), (0.0, 0.0));
        assert_eq!(frame, Rect { x: 97.0, y: 197.0, width: 306.0, height: 46.0 });
        let mark = progress_frame(None, (500.0, 400.0));
        assert_eq!((mark.x, mark.y, mark.width, mark.height), (512.0, 412.0, MARK, MARK));
    }

    #[test]
    fn the_line_goes_below_the_field_above_it_without_room_and_stays_on_screen() {
        let field = Rect { x: 100.0, y: 200.0, width: 300.0, height: 40.0 };
        assert_eq!(message_origin((200.0, 30.0), Some(field), (0.0, 0.0), SCREEN), (100.0, 246.0));
        let low = Rect { x: 100.0, y: 860.0, width: 300.0, height: 30.0 };
        assert_eq!(message_origin((200.0, 30.0), Some(low), (0.0, 0.0), SCREEN), (100.0, 824.0));
        let far_right = Rect { x: 1400.0, y: 200.0, width: 100.0, height: 40.0 };
        assert_eq!(message_origin((200.0, 30.0), Some(far_right), (0.0, 0.0), SCREEN).0, 1440.0 - 200.0 - MARGIN);
        assert_eq!(message_origin((200.0, 30.0), None, (50.0, 60.0), SCREEN), (50.0, 66.0));
    }

    #[test]
    fn the_watch_waits_a_second_for_the_server_to_start_and_ends_when_it_is_done() {
        let idle = Status::idle();
        let working = status(r#"{"state":"working"}"#);
        let mut watch = Watch::new();
        assert!(watch.answer(&idle));
        assert!(watch.answer(&working));
        assert!(watch.answer(&working));
        assert!(!watch.answer(&idle), "the draft finished");

        let mut never = Watch::new();
        let asked: Vec<bool> = (0..5).map(|_| never.answer(&idle)).collect();
        assert_eq!(asked, [true, true, true, false, false], "a press the server ignored stops the asking");
    }
}
