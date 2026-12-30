//! What the window readers keep from a call window, and which parser reads which app. The readers (UI Automation on Windows, AT-SPI on
//! Linux) walk a window's accessibility tree and call `keep_*` for every element, so a `CallNode` tree holds the names of the people in
//! the call and nothing else: no chat text, no document title, no other window. The sampler turns one read a second into the speaker
//! timeline that goes to the server with `complete`.

use crate::call_apps::CallApp;
use crate::call_roster::{CallNode, CallRoster, SpeakerTimeline};
use crate::{meet_roster, teams_roster};

/// How long one read of a window may take, and how many elements it may visit. A tree that is larger or slower is not read: the call
/// is then named by voice only.
pub const READ_BUDGET_MS: u64 = 800;
pub const MAX_ELEMENTS: usize = 6000;
/// Seconds between two reads while a recording runs.
pub const READ_EVERY_SECS: u64 = 1;

/// Whether an element's name is kept: a Teams tile title, a Meet button title that carries a name, or the title of the Meet page.
pub fn keep_title(title: &str) -> bool {
    teams_roster::is_tile_title(title) || meet_roster::name_from_title(title).is_some() || meet_roster::is_call_window_title(title)
}

/// The classes the parsers look for, from an element's class attribute (space separated). All others are dropped.
pub fn keep_classes(raw: &str) -> Vec<String> {
    const KEPT: [&str; 5] = [meet_roster::classes::TILE, meet_roster::classes::SPEAKING, meet_roster::classes::SELF_VIEW, meet_roster::classes::FLOATING, "vdi-frame-occlusion"];
    raw.split_whitespace().filter(|c| KEPT.contains(c)).map(str::to_string).collect()
}

/// Whether an element opens a participant tile: a Teams tile (by its title) or a Meet tile (by its class). The readers keep the text of a
/// label only below one, so a chat line or a document's text next to the tiles is never read.
pub fn opens_tile(title: Option<&str>, classes: &[String]) -> bool {
    title.is_some_and(crate::teams_roster::is_tile_title) || meet_roster::starts_tile(classes)
}

/// The text of a name label, kept only for a static text and only when short enough to be a name.
pub fn keep_value(role: &str, text: &str) -> Option<String> {
    (role == "StaticText" && !text.is_empty() && text.chars().count() <= 120).then(|| text.to_string())
}

/// Whether an app can be read at all: Teams, and Meet in a browser. Zoom and the others show who speaks only by a coloured frame, which
/// needs a picture of the screen, so those calls are named by voice only.
pub fn readable(app: &CallApp) -> bool {
    matches!(app.id, "teams" | "chrome" | "edge" | "chromium" | "brave")
}

/// Reads the windows of `app` into a roster, or None when the app is not readable or the windows are not understood.
pub fn roster(app: &CallApp, windows: &[CallNode]) -> Option<CallRoster> {
    match app.id {
        "teams" => teams_roster::parse(windows),
        "chrome" | "edge" | "chromium" | "brave" => {
            let pages: Vec<CallNode> = windows.iter().flat_map(web_areas).cloned().collect();
            meet_roster::parse(&pages)
        }
        _ => None,
    }
}

/// The web areas of a browser window's tree whose title is the Meet call page. The reader keeps that title, so it finds them.
fn web_areas(node: &CallNode) -> Vec<&CallNode> {
    if node.role == "WebArea" && node.title.as_deref().is_some_and(meet_roster::is_call_window_title) {
        return vec![node];
    }
    node.children.iter().flat_map(web_areas).collect()
}

/// Turns one read a second into a timeline.
#[derive(Debug, Default)]
pub struct Sampler {
    pub timeline: SpeakerTimeline,
}

impl Sampler {
    pub fn new() -> Self {
        Self::default()
    }

    /// `seconds` since the recording began. `read` is None when the window could not be read, which is recorded as nobody speaking.
    pub fn sample(&mut self, seconds: f64, read: Option<&CallRoster>) {
        self.timeline.record(seconds, read.and_then(|r| r.active_speaker()).as_deref());
    }
}
