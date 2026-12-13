//! The sidebar icons, compiled into the binary. GPUI draws an SVG as a mask in the text colour.

use std::borrow::Cow;

use gpui::{AssetSource, Result, SharedString};

pub struct Assets;

const ICONS: [(&str, &str); 16] = [
    ("icons/chat.svg", include_str!("../assets/icons/chat.svg")),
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
        NavItem::Timeline => "icons/timeline.svg",
        NavItem::Dashboards => "icons/dashboards.svg",
        NavItem::Tasks => "icons/tasks.svg",
        NavItem::Automations => "icons/automations.svg",
        NavItem::Settings => "icons/settings.svg",
    }
}
