//! The sidebar icons, compiled into the binary. GPUI draws an SVG as a mask in the text colour.

use std::borrow::Cow;

use gpui::{AssetSource, Result, SharedString};

pub struct Assets;

const ICONS: [(&str, &str); 74] = [
    ("icons/agent-hand.svg", include_str!("../assets/icons/agent-hand.svg")),
    ("icons/agent-spinner.svg", include_str!("../assets/icons/agent-spinner.svg")),
    ("icons/agent-check.svg", include_str!("../assets/icons/agent-check.svg")),
    ("icons/pencil.svg", include_str!("../assets/icons/pencil.svg")),
    ("icons/calendar.svg", include_str!("../assets/icons/calendar.svg")),
    ("icons/summarise.svg", include_str!("../assets/icons/summarise.svg")),
    ("icons/refresh.svg", include_str!("../assets/icons/refresh.svg")),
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
    ("icons/ellipsis-circle.svg", include_str!("../assets/icons/ellipsis-circle.svg")),
    ("icons/laptop.svg", include_str!("../assets/icons/laptop.svg")),
    ("icons/chevron-right.svg", include_str!("../assets/icons/chevron-right.svg")),
    ("icons/chevron-left.svg", include_str!("../assets/icons/chevron-left.svg")),
    ("icons/copy.svg", include_str!("../assets/icons/copy.svg")),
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
];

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

/// The icon file of a sidebar item.
pub fn icon_path(item: ironpet_shell_core::nav::NavItem) -> &'static str {
    use ironpet_shell_core::nav::NavItem;
    match item {
        NavItem::Chat => "icons/chat.svg",
        NavItem::Agents => "icons/agents.svg",
        NavItem::Alerts => "icons/alerts.svg",
        NavItem::Transcripts => "icons/transcripts.svg",
        NavItem::Today => "icons/today.svg",
        NavItem::Memory => "icons/memory.svg",
        NavItem::Screen => "icons/screen.svg",
        NavItem::Actions => "icons/actions.svg",
        NavItem::Timeline => "icons/timeline.svg",
        NavItem::Dashboards => "icons/dashboards.svg",
        NavItem::Tasks => "icons/tasks.svg",
        NavItem::Automations => "icons/automations.svg",
        NavItem::Settings => "icons/settings.svg",
    }
}
