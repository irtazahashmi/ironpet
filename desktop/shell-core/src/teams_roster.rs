//! Reads a Microsoft Teams meeting window into a `CallRoster`. Ported from the Mac's `TeamsRosterParser.swift`.
//!
//! What Teams exposes: the window is a web page. Each participant is a menu item. A remote tile's title is
//! `<name>[ (Guest)][, muted][, video is on], Context menu is available`. The local tile's title is
//! `Myself video, <name>, Unmuted|Muted, Has context menu`. The tile of the person speaking holds an empty group whose class list has
//! `vdi-frame-occlusion`, the element that draws the purple frame, in gallery and speaker view.
//!
//! The parser fails closed. A tile it cannot read makes the whole read None, because a skipped tile could be the one that is
//! speaking. When Teams renames the class, no tile is marked and nobody gets a name. The strings are Teams' English ones.

use crate::call_roster::{CallNode, CallRoster, CallTile};

const SPEAKING_CLASS: &str = "vdi-frame-occlusion";
const LOCAL_PREFIX: &str = "Myself video, ";
const LOCAL_SUFFIX: &str = ", Has context menu";
const REMOTE_SUFFIX: &str = ", Context menu is available";
const GUEST_SUFFIX: &str = " (Guest)";
const REMOTE_STATES: [&str; 2] = [", video is on", ", muted"];

/// The executable names of the Teams client on Windows and Linux, and of the browsers that show it.
pub const TEAMS_APPS: [&str; 2] = ["ms-teams.exe", "teams-for-linux"];

pub fn parse(windows: &[CallNode]) -> Option<CallRoster> {
    // The call window is the one with the local tile. A second window with one would be a window this parser does not know.
    let calls: Vec<&CallNode> = windows.iter().filter(|w| w.contains(&|n| is_local_tile(n))).collect();
    let [window] = calls.as_slice() else { return None };
    let mut tiles: Vec<CallTile> = Vec::new();
    let mut marked: Vec<String> = Vec::new();
    let mut locals: Vec<String> = Vec::new();
    let mut unreadable = false;
    window.visit(&mut |node| {
        let Some(title) = &node.title else { return };
        if is_local_tile(node) {
            // The user's own tile is a menu item in a gallery and a floating image in a two-person call.
            let Some(name) = local_name(title) else {
                unreadable = true;
                return;
            };
            if !locals.contains(&name) {
                locals.push(name.clone());
            }
            if node.role == "MenuItem" {
                tiles.push(CallTile { name, mic_on: title.contains(", Unmuted"), frame: node.frame() });
            }
        } else if node.role == "MenuItem" && title.ends_with(REMOTE_SUFFIX) {
            let Some(name) = name_from_title(title).or_else(|| label_name(node)) else {
                unreadable = true;
                return;
            };
            tiles.push(CallTile { name: name.clone(), mic_on: !title.contains(", muted"), frame: node.frame() });
            if node.contains(&|n| n.has_class(SPEAKING_CLASS)) {
                marked.push(name);
            }
        }
    });
    if unreadable || locals.len() != 1 {
        return None;
    }
    Some(CallRoster {
        tiles,
        local_name: locals.pop(),
        window_frame: (window.width > 0.0 && window.height > 0.0).then(|| window.frame()),
        marked_speakers: Some(marked),
    })
}

/// Whether a title belongs to a participant tile, so a reader keeps no other title (menu entries, image descriptions).
pub fn is_tile_title(title: &str) -> bool {
    title.ends_with(REMOTE_SUFFIX) || title.starts_with(LOCAL_PREFIX)
}

fn is_local_tile(node: &CallNode) -> bool {
    node.title.as_deref().is_some_and(|t| t.starts_with(LOCAL_PREFIX))
}

/// The name in a remote tile's title, or None when the title does not give one. Teams puts the guest label on the name and the states
/// after it, so a name with a comma is read whole.
pub fn name_from_title(title: &str) -> Option<String> {
    let mut rest = title.strip_suffix(REMOTE_SUFFIX)?;
    loop {
        let before = rest;
        for state in REMOTE_STATES {
            if let Some(shorter) = rest.strip_suffix(state) {
                rest = shorter;
            }
        }
        if rest == before {
            break;
        }
    }
    clean(rest)
}

fn local_name(title: &str) -> Option<String> {
    let rest = title.strip_prefix(LOCAL_PREFIX)?.strip_suffix(LOCAL_SUFFIX)?;
    let rest = [", Unmuted", ", Muted"].iter().find_map(|state| rest.strip_suffix(state))?;
    clean(rest)
}

/// The name label inside a tile, used only when the title gives no name.
fn label_name(tile: &CallNode) -> Option<String> {
    let mut found: Vec<String> = Vec::new();
    tile.visit(&mut |n| {
        if n.role == "StaticText" {
            if let Some(name) = n.value.as_deref().and_then(clean) {
                found.push(name);
            }
        }
    });
    found.dedup();
    let unique: std::collections::BTreeSet<&String> = found.iter().collect();
    (unique.len() == 1).then(|| found.swap_remove(0))
}

fn clean(text: &str) -> Option<String> {
    let name = text.strip_suffix(GUEST_SUFFIX).unwrap_or(text);
    // A label that is only the guest tag has no name in it.
    (!name.is_empty() && name != "(Guest)").then(|| name.to_string())
}
