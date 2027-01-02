//! The sidebar icons, compiled into the binary. GPUI draws an SVG as a mask in the text colour.

use std::borrow::Cow;

use gpui::{AssetSource, Result, SharedString};

pub struct Assets;

const ICONS: [(&str, &str); 157] = [
    ("icons/audio-lines.svg", include_str!("../assets/icons/audio-lines.svg")),
    ("icons/download.svg", include_str!("../assets/icons/download.svg")),
    ("icons/square.svg", include_str!("../assets/icons/square.svg")),
    ("icons/sym-trophy.svg", include_str!("../assets/icons/sym-trophy.svg")),
    ("icons/sym-letter-book.svg", include_str!("../assets/icons/sym-letter-book.svg")),
    ("icons/sym-lock-shield.svg", include_str!("../assets/icons/sym-lock-shield.svg")),
    ("icons/sym-person-alert.svg", include_str!("../assets/icons/sym-person-alert.svg")),
    ("icons/sym-paperplane.svg", include_str!("../assets/icons/sym-paperplane.svg")),
    ("icons/sym-eye-slash.svg", include_str!("../assets/icons/sym-eye-slash.svg")),
    ("icons/sym-lock-open.svg", include_str!("../assets/icons/sym-lock-open.svg")),
    ("icons/sym-compass.svg", include_str!("../assets/icons/sym-compass.svg")),
    ("icons/sym-dot-circle.svg", include_str!("../assets/icons/sym-dot-circle.svg")),
    ("icons/agent-claude.svg", include_str!("../assets/icons/agent-claude.svg")),
    ("icons/agent-cursor.svg", include_str!("../assets/icons/agent-cursor.svg")),
    ("icons/agent-gemini.svg", include_str!("../assets/icons/agent-gemini.svg")),
    ("icons/agent-codex.svg", include_str!("../assets/icons/agent-codex.svg")),
    ("icons/minus-circle.svg", include_str!("../assets/icons/minus-circle.svg")),
    ("icons/image-plus.svg", include_str!("../assets/icons/image-plus.svg")),
    ("icons/chevron-up.svg", include_str!("../assets/icons/chevron-up.svg")),
    ("icons/chevron-updown.svg", include_str!("../assets/icons/chevron-updown.svg")),
    ("icons/puzzle.svg", include_str!("../assets/icons/puzzle.svg")),
    ("icons/keyboard.svg", include_str!("../assets/icons/keyboard.svg")),
    ("icons/agent-hand.svg", include_str!("../assets/icons/agent-hand.svg")),
    ("icons/agent-spinner.svg", include_str!("../assets/icons/agent-spinner.svg")),
    ("icons/agent-check.svg", include_str!("../assets/icons/agent-check.svg")),
    ("icons/pencil.svg", include_str!("../assets/icons/pencil.svg")),
    ("icons/calendar.svg", include_str!("../assets/icons/calendar.svg")),
    ("icons/summarise.svg", include_str!("../assets/icons/summarise.svg")),
    ("icons/refresh.svg", include_str!("../assets/icons/refresh.svg")),
    ("icons/dash-board.svg", include_str!("../assets/icons/dash-board.svg")),
    ("icons/dash-grid.svg", include_str!("../assets/icons/dash-grid.svg")),
    ("icons/dash-chart-bar.svg", include_str!("../assets/icons/dash-chart-bar.svg")),
    ("icons/dash-chart-line.svg", include_str!("../assets/icons/dash-chart-line.svg")),
    ("icons/dash-chart-pie.svg", include_str!("../assets/icons/dash-chart-pie.svg")),
    ("icons/dash-list.svg", include_str!("../assets/icons/dash-list.svg")),
    ("icons/dash-table.svg", include_str!("../assets/icons/dash-table.svg")),
    ("icons/dash-gauge.svg", include_str!("../assets/icons/dash-gauge.svg")),
    ("icons/dash-briefcase.svg", include_str!("../assets/icons/dash-briefcase.svg")),
    ("icons/dash-hammer.svg", include_str!("../assets/icons/dash-hammer.svg")),
    ("icons/dash-terminal.svg", include_str!("../assets/icons/dash-terminal.svg")),
    ("icons/dash-server.svg", include_str!("../assets/icons/dash-server.svg")),
    ("icons/dash-cloud.svg", include_str!("../assets/icons/dash-cloud.svg")),
    ("icons/dash-branch.svg", include_str!("../assets/icons/dash-branch.svg")),
    ("icons/dash-pull.svg", include_str!("../assets/icons/dash-pull.svg")),
    ("icons/dash-bolt.svg", include_str!("../assets/icons/dash-bolt.svg")),
    ("icons/dash-box.svg", include_str!("../assets/icons/dash-box.svg")),
    ("icons/dash-tag.svg", include_str!("../assets/icons/dash-tag.svg")),
    ("icons/dash-flag.svg", include_str!("../assets/icons/dash-flag.svg")),
    ("icons/dash-star.svg", include_str!("../assets/icons/dash-star.svg")),
    ("icons/dash-flame.svg", include_str!("../assets/icons/dash-flame.svg")),
    ("icons/dash-leaf.svg", include_str!("../assets/icons/dash-leaf.svg")),
    ("icons/dash-globe.svg", include_str!("../assets/icons/dash-globe.svg")),
    ("icons/dash-calendar.svg", include_str!("../assets/icons/dash-calendar.svg")),
    ("icons/dash-cart.svg", include_str!("../assets/icons/dash-cart.svg")),
    ("icons/dash-card.svg", include_str!("../assets/icons/dash-card.svg")),
    ("icons/dash-house.svg", include_str!("../assets/icons/dash-house.svg")),
    ("icons/dash-heart.svg", include_str!("../assets/icons/dash-heart.svg")),
    ("icons/dash-doc.svg", include_str!("../assets/icons/dash-doc.svg")),
    ("icons/dash-book.svg", include_str!("../assets/icons/dash-book.svg")),
    ("icons/dash-cup.svg", include_str!("../assets/icons/dash-cup.svg")),
    ("icons/dash-tray.svg", include_str!("../assets/icons/dash-tray.svg")),
    ("icons/dash-bell-sym.svg", include_str!("../assets/icons/dash-bell-sym.svg")),
    ("icons/dash-people.svg", include_str!("../assets/icons/dash-people.svg")),
    ("icons/dash-clock.svg", include_str!("../assets/icons/dash-clock.svg")),
    ("icons/dash-checklist.svg", include_str!("../assets/icons/dash-checklist.svg")),
    ("icons/dash-search-sym.svg", include_str!("../assets/icons/dash-search-sym.svg")),
    ("icons/dash-lock.svg", include_str!("../assets/icons/dash-lock.svg")),
    ("icons/dash-bug.svg", include_str!("../assets/icons/dash-bug.svg")),
    ("icons/dash-tools.svg", include_str!("../assets/icons/dash-tools.svg")),
    ("icons/dash-map.svg", include_str!("../assets/icons/dash-map.svg")),
    ("icons/dash-plane.svg", include_str!("../assets/icons/dash-plane.svg")),
    ("icons/ellipsis.svg", include_str!("../assets/icons/ellipsis.svg")),
    ("icons/shield-check.svg", include_str!("../assets/icons/shield-check.svg")),
    ("icons/tray.svg", include_str!("../assets/icons/tray.svg")),
    ("icons/link.svg", include_str!("../assets/icons/link.svg")),
    ("icons/key.svg", include_str!("../assets/icons/key.svg")),
    ("icons/envelope-open.svg", include_str!("../assets/icons/envelope-open.svg")),
    ("icons/filter.svg", include_str!("../assets/icons/filter.svg")),
    ("icons/window.svg", include_str!("../assets/icons/window.svg")),
    ("icons/folder.svg", include_str!("../assets/icons/folder.svg")),
    ("icons/person-circle.svg", include_str!("../assets/icons/person-circle.svg")),
    ("icons/pin.svg", include_str!("../assets/icons/pin.svg")),
    ("icons/pin-fill.svg", include_str!("../assets/icons/pin-fill.svg")),
    ("icons/trash.svg", include_str!("../assets/icons/trash.svg")),
    ("icons/wand.svg", include_str!("../assets/icons/wand.svg")),
    ("icons/x.svg", include_str!("../assets/icons/x.svg")),
    ("icons/merge.svg", include_str!("../assets/icons/merge.svg")),
    ("icons/share.svg", include_str!("../assets/icons/share.svg")),
    ("icons/circle.svg", include_str!("../assets/icons/circle.svg")),
    ("icons/circle-help.svg", include_str!("../assets/icons/circle-help.svg")),
    ("icons/square-check.svg", include_str!("../assets/icons/square-check.svg")),
    ("icons/check-circle.svg", include_str!("../assets/icons/check-circle.svg")),
    ("icons/phone.svg", include_str!("../assets/icons/phone.svg")),
    ("icons/desktop.svg", include_str!("../assets/icons/desktop.svg")),
    ("icons/pause.svg", include_str!("../assets/icons/pause.svg")),
    ("icons/import.svg", include_str!("../assets/icons/import.svg")),
    ("icons/chat.svg", include_str!("../assets/icons/chat.svg")),
    ("icons/alert-x.svg", include_str!("../assets/icons/alert-x.svg")),
    ("icons/alert-eye.svg", include_str!("../assets/icons/alert-eye.svg")),
    ("icons/alert-thumb.svg", include_str!("../assets/icons/alert-thumb.svg")),
    ("icons/sparkle.svg", include_str!("../assets/icons/sparkle.svg")),
    ("icons/tasks.svg", include_str!("../assets/icons/tasks.svg")),
    (
        "icons/automations.svg",
        include_str!("../assets/icons/automations.svg"),
    ),
    (
        "icons/settings.svg",
        include_str!("../assets/icons/settings.svg"),
    ),
    (
        "icons/sidebar.svg",
        include_str!("../assets/icons/sidebar.svg"),
    ),
    ("icons/check.svg", include_str!("../assets/icons/check.svg")),
    ("icons/agents.svg", include_str!("../assets/icons/agents.svg")),
    ("icons/alerts.svg", include_str!("../assets/icons/alerts.svg")),
    (
        "icons/transcripts.svg",
        include_str!("../assets/icons/transcripts.svg"),
    ),
    ("icons/today.svg", include_str!("../assets/icons/today.svg")),
    ("icons/memory.svg", include_str!("../assets/icons/memory.svg")),
    (
        "icons/timeline.svg",
        include_str!("../assets/icons/timeline.svg"),
    ),
    (
        "icons/dashboards.svg",
        include_str!("../assets/icons/dashboards.svg"),
    ),
    ("icons/screen.svg", include_str!("../assets/icons/screen.svg")),
    (
        "icons/paperclip.svg",
        include_str!("../assets/icons/paperclip.svg"),
    ),
    (
        "icons/microphone.svg",
        include_str!("../assets/icons/microphone.svg"),
    ),
    ("icons/sliders.svg", include_str!("../assets/icons/sliders.svg")),
    ("icons/search.svg", include_str!("../assets/icons/search.svg")),
    ("icons/chevron-down.svg", include_str!("../assets/icons/chevron-down.svg")),
    ("icons/actions.svg", include_str!("../assets/icons/actions.svg")),
    ("icons/person.svg", include_str!("../assets/icons/person.svg")),
    ("icons/eye.svg", include_str!("../assets/icons/eye.svg")),
    ("icons/bubble.svg", include_str!("../assets/icons/bubble.svg")),
    ("icons/tag.svg", include_str!("../assets/icons/tag.svg")),
    ("icons/plus.svg", include_str!("../assets/icons/plus.svg")),
    ("icons/stack.svg", include_str!("../assets/icons/stack.svg")),
    ("icons/arrow-up-right.svg", include_str!("../assets/icons/arrow-up-right.svg")),
    ("icons/arrow-up.svg", include_str!("../assets/icons/arrow-up.svg")),
    ("icons/arrow-down.svg", include_str!("../assets/icons/arrow-down.svg")),
    ("icons/ellipsis-circle.svg", include_str!("../assets/icons/ellipsis-circle.svg")),
    ("icons/laptop.svg", include_str!("../assets/icons/laptop.svg")),
    ("icons/chevron-right.svg", include_str!("../assets/icons/chevron-right.svg")),
    ("icons/chevron-left.svg", include_str!("../assets/icons/chevron-left.svg")),
    ("icons/copy.svg", include_str!("../assets/icons/copy.svg")),
    ("icons/reply.svg", include_str!("../assets/icons/reply.svg")),
    ("icons/speaker.svg", include_str!("../assets/icons/speaker.svg")),
    ("icons/power.svg", include_str!("../assets/icons/power.svg")),
    ("icons/clock.svg", include_str!("../assets/icons/clock.svg")),
    ("icons/play.svg", include_str!("../assets/icons/play.svg")),
    ("icons/paw.svg", include_str!("../assets/icons/paw.svg")),
    ("icons/trick-wave.svg", include_str!("../assets/icons/trick-wave.svg")),
    ("icons/trick-jump.svg", include_str!("../assets/icons/trick-jump.svg")),
    ("icons/trick-dance.svg", include_str!("../assets/icons/trick-dance.svg")),
    ("icons/trick-zoomies.svg", include_str!("../assets/icons/trick-zoomies.svg")),
    ("icons/trick-stretch.svg", include_str!("../assets/icons/trick-stretch.svg")),
    ("icons/trick-drink.svg", include_str!("../assets/icons/trick-drink.svg")),
    ("icons/trick-code.svg", include_str!("../assets/icons/trick-code.svg")),
    ("icons/trick-curious.svg", include_str!("../assets/icons/trick-curious.svg")),
    ("icons/trick-sulk.svg", include_str!("../assets/icons/trick-sulk.svg")),
    ("icons/trick-nap.svg", include_str!("../assets/icons/trick-nap.svg")),
    ("icons/trick-speak.svg", include_str!("../assets/icons/trick-speak.svg")),
    ("icons/exclamation-circle.svg", include_str!("../assets/icons/exclamation-circle.svg")),
    ("icons/exclamation-triangle.svg", include_str!("../assets/icons/exclamation-triangle.svg")),
    ("icons/x-circle.svg", include_str!("../assets/icons/x-circle.svg")),
    ("icons/stop-circle.svg", include_str!("../assets/icons/stop-circle.svg")),
    ("icons/stop-fill.svg", include_str!("../assets/icons/stop-fill.svg")),
    ("icons/workflow.svg", include_str!("../assets/icons/workflow.svg")),
];

/// Every icon file in the table, for the icon sheet of the previews.
#[cfg(feature = "previews")]
pub fn icon_files() -> Vec<&'static str> {
    ICONS.iter().map(|(name, _)| *name).collect()
}

impl AssetSource for Assets {
    fn load(&self, path: &str) -> Result<Option<Cow<'static, [u8]>>> {
        Ok(ICONS
            .iter()
            .find(|(name, _)| *name == path)
            .map(|(_, svg)| Cow::Borrowed(svg.as_bytes())))
    }

    fn list(&self, path: &str) -> Result<Vec<SharedString>> {
        Ok(ICONS
            .iter()
            .filter(|(name, _)| name.starts_with(path))
            .map(|(name, _)| SharedString::from(*name))
            .collect())
    }
}

/// The icon of the Settings button at the bottom of the sidebar.
pub const SETTINGS_ICON: &str = "icons/settings.svg";

/// The icon file of a sidebar item.
pub fn icon_path(item: ironpet_shell_core::nav::NavItem) -> &'static str {
    use ironpet_shell_core::nav::NavItem;
    match item {
        NavItem::Chat => "icons/chat.svg",
        NavItem::Agents => "icons/agents.svg",
        NavItem::Alerts => "icons/alerts.svg",
        NavItem::Notifications => "icons/tray.svg",
        NavItem::Transcripts => "icons/transcripts.svg",
        NavItem::Memory => "icons/memory.svg",
        NavItem::Screen => "icons/screen.svg",
        NavItem::Actions => "icons/actions.svg",
        NavItem::Timeline => "icons/timeline.svg",
        NavItem::Dashboards => "icons/dashboards.svg",
        NavItem::Tasks => "icons/tasks.svg",
        NavItem::Automations => "icons/automations.svg",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_symbol_icon_is_built_into_the_app() {
        for (name, icon) in ironpet_shell_core::dashboards::mapped_symbols() {
            assert!(Assets.load(icon).unwrap().is_some(), "{name} points at {icon}, which is not in ICONS");
        }
    }

    #[test]
    fn every_icon_of_the_background_work_list_is_built_into_the_app() {
        for icon in ironpet_shell_core::background_work::icon_paths() {
            assert!(Assets.load(icon).unwrap().is_some(), "{icon} is not in ICONS");
        }
    }

    /// The icons that are not from Lucide: the agents' logos and the pet glyph. `LICENSE-lucide.txt` covers every other file.
    const KEPT: [&str; 5] = ["agent-claude", "agent-codex", "agent-cursor", "agent-gemini", "paw"];

    /// The stroke width of every Lucide icon, on its 24 unit grid. Changing it here means changing it in every file.
    const STROKE_WIDTH: &str = "2";

    #[test]
    fn every_icon_is_an_svg_and_every_lucide_icon_has_one_stroke_width() {
        for (path, svg) in ICONS {
            let doc = roxmltree::Document::parse(svg).unwrap_or_else(|e| panic!("{path} is not an SVG: {e}"));
            let root = doc.root_element();
            assert_eq!(root.tag_name().name(), "svg", "{path} has no svg root");
            let name = path.trim_start_matches("icons/").trim_end_matches(".svg");
            if KEPT.contains(&name) {
                continue;
            }
            assert_eq!(root.attribute("stroke-width"), Some(STROKE_WIDTH), "{path} must have stroke-width {STROKE_WIDTH}");
            assert_eq!(root.attribute("viewBox"), Some("0 0 24 24"), "{path} must use Lucide's 24 unit grid");
        }
    }

    #[test]
    fn every_icon_file_is_in_the_table() {
        let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("assets/icons");
        let mut files: Vec<String> = std::fs::read_dir(dir)
            .unwrap()
            .map(|e| format!("icons/{}", e.unwrap().file_name().to_string_lossy()))
            .collect();
        files.sort();
        let mut table: Vec<String> = ICONS.iter().map(|(name, _)| name.to_string()).collect();
        table.sort();
        assert_eq!(files, table);
    }
}
