//! Reads the Google Meet call page in a Chromium browser into a `CallRoster`. Ported from the Mac's `MeetRosterParser.swift`.
//!
//! What Meet exposes: the page is a web area titled `Meet - <code>`. Each remote person, and the user in the grid layout, is a group
//! whose class list has `classes::TILE`. In the one-remote layout the user is a small floating tile (`classes::FLOATING`) with no tile
//! group. The tile of the current or last speaker has `classes::SPEAKING` on its outer group and on some groups inside it. The name is a
//! static text at the bottom of the tile. The tile's buttons carry the name in their titles when the pointer is over it.
//!
//! The marker stays on a tile while nobody speaks, so the sampler must use it only at the times of a voice's segments.
//!
//! The parser fails closed. A tile it cannot read makes the whole read None, because a skipped tile could be the one that is speaking.
//! Names come only from inside a tile, never from the People panel. When Meet renames a class, no tile is marked, or the user's own tile
//! is not found, and nobody gets a name. The button titles are Meet's English ones.

use std::collections::BTreeSet;

use crate::call_roster::{CallFrame, CallNode, CallRoster, CallTile};

/// The Meet call page's web area, and its browser window, start with this.
pub const PAGE_TITLE_PREFIX: &str = "Meet - ";

/// Every generated class name this parser depends on. A Meet release that renames one needs an edit here and a new fixture.
pub mod classes {
    /// The outer group of a participant tile in the grid.
    pub const TILE: &str = "dkjMxf";
    /// On the outer group of the tile of the current or last speaker, and on some groups inside it.
    pub const SPEAKING: &str = "kssMZb";
    /// Inside the user's own tile when it shows the camera picture. The user's tile in the grid has it.
    pub const SELF_VIEW: &str = "Gv1mTb-PVLJEc";
    /// The container of the user's small floating tile. It is empty in the grid layout.
    pub const FLOATING: &str = "aGWPv";
}

const MORE_OPTIONS: &str = "More options for ";
const PIN: &str = "Pin ";
const PIN_SUFFIX: &str = " to your main screen";

/// Whether a group starts a tile, so a reader knows where names are read.
pub fn starts_tile(classes_of_node: &[String]) -> bool {
    classes_of_node.iter().any(|c| c == classes::TILE || c == classes::FLOATING)
}

/// Whether a browser window shows the Meet call page, from the window's own title (the title of its active tab).
pub fn is_call_window_title(title: &str) -> bool {
    title.starts_with(PAGE_TITLE_PREFIX)
}

/// The name in a tile button's title ("More options for <name>", "Pin <name> to your main screen"), or None for any other title. The
/// "Mute <name>'s microphone" button is not used, because a name that ends in an s has no clear end there.
pub fn name_from_title(title: &str) -> Option<String> {
    let name = if let Some(rest) = title.strip_prefix(MORE_OPTIONS) {
        rest
    } else if title.starts_with(PIN) && title.ends_with(PIN_SUFFIX) && title.chars().count() > PIN.len() + PIN_SUFFIX.len() {
        &title[PIN.len()..title.len() - PIN_SUFFIX.len()]
    } else {
        return None;
    };
    (!name.is_empty()).then(|| name.to_string())
}

struct Tile {
    name: String,
    frame: CallFrame,
    marked: bool,
    local: bool,
    in_grid: bool,
}

/// `windows` are the web areas of the browser windows whose title shows the Meet call page.
pub fn parse(windows: &[CallNode]) -> Option<CallRoster> {
    let pages: Vec<&CallNode> = windows
        .iter()
        .filter(|w| w.role == "WebArea" && w.title.as_deref().is_some_and(|t| t.starts_with(PAGE_TITLE_PREFIX)) && w.contains(&|n| starts_tile(&n.dom_classes)))
        .collect();
    // A second Meet page with tiles would be a page this parser does not know.
    let [page] = pages.as_slice() else { return None };
    let mut tiles: Vec<Tile> = Vec::new();
    let mut unreadable = false;
    collect(page, &mut tiles, &mut unreadable);
    let locals: BTreeSet<&String> = tiles.iter().filter(|t| t.local).map(|t| &t.name).collect();
    // Without exactly one tile known to be the user's, a marked tile could be the user's own.
    if unreadable || locals.len() != 1 {
        return None;
    }
    let local = locals.into_iter().next().cloned();
    Some(CallRoster {
        tiles: tiles.iter().filter(|t| t.in_grid).map(|t| CallTile { name: t.name.clone(), mic_on: true, frame: t.frame }).collect(),
        local_name: local,
        window_frame: (page.width > 0.0 && page.height > 0.0).then(|| page.frame()),
        marked_speakers: Some(tiles.iter().filter(|t| t.marked).map(|t| t.name.clone()).collect()),
    })
}

fn collect(node: &CallNode, tiles: &mut Vec<Tile>, unreadable: &mut bool) {
    if node.has_class(classes::TILE) {
        match read(node, true) {
            Some(tile) => tiles.push(tile),
            None => *unreadable = true,
        }
    } else if node.has_class(classes::FLOATING) {
        // The floating container is empty in the grid layout.
        if !node.contains(&|n| n.role == "StaticText" || n.title.is_some()) {
            return;
        }
        match read(node, false) {
            Some(tile) => tiles.push(tile),
            None => *unreadable = true,
        }
    } else {
        for child in &node.children {
            collect(child, tiles, unreadable);
        }
    }
}

fn read(node: &CallNode, in_grid: bool) -> Option<Tile> {
    let mut titled: BTreeSet<String> = BTreeSet::new();
    let mut labels: BTreeSet<String> = BTreeSet::new();
    let mut marked = false;
    let mut self_view = !in_grid;
    node.visit(&mut |n| {
        if let Some(named) = n.title.as_deref().and_then(name_from_title) {
            titled.insert(named);
        }
        if n.role == "StaticText" {
            if let Some(value) = &n.value {
                labels.insert(value.clone());
            }
        }
        marked |= n.has_class(classes::SPEAKING);
        self_view |= n.has_class(classes::SELF_VIEW);
    });
    // A title that carries the name wins. Without one, the tile must show exactly one text.
    let name = if titled.len() == 1 {
        titled.into_iter().next()?
    } else if titled.is_empty() && labels.len() == 1 {
        labels.into_iter().next().filter(|l| !l.is_empty())?
    } else {
        return None;
    };
    Some(Tile { name, frame: node.frame(), marked, local: self_view, in_grid })
}
