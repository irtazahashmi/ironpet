//! The app icons of Connect apps, compiled into the binary from `Resources/app-icons`, the folder the Mac app bundles too. A request for
//! an icon at run time would tell Composio which apps were shown, so none is made: an app with no icon here draws a placeholder letter.

use std::collections::HashMap;
use std::sync::{Arc, OnceLock};

use gpui::{App, RenderImage};

const ICONS: [(&str, bool, &[u8]); 41] = [
    ("airtable", true, include_bytes!("../../../Resources/app-icons/airtable.svg")),
    ("asana", true, include_bytes!("../../../Resources/app-icons/asana.svg")),
    ("box", true, include_bytes!("../../../Resources/app-icons/box.svg")),
    ("calendly", true, include_bytes!("../../../Resources/app-icons/calendly.svg")),
    ("canva", true, include_bytes!("../../../Resources/app-icons/canva.svg")),
    ("clickup", true, include_bytes!("../../../Resources/app-icons/clickup.svg")),
    ("confluence", true, include_bytes!("../../../Resources/app-icons/confluence.svg")),
    ("discord", true, include_bytes!("../../../Resources/app-icons/discord.svg")),
    ("dropbox", true, include_bytes!("../../../Resources/app-icons/dropbox.svg")),
    ("figma", true, include_bytes!("../../../Resources/app-icons/figma.svg")),
    ("github", true, include_bytes!("../../../Resources/app-icons/github.svg")),
    ("gitlab", true, include_bytes!("../../../Resources/app-icons/gitlab.svg")),
    ("gmail", true, include_bytes!("../../../Resources/app-icons/gmail.svg")),
    ("googlecalendar", true, include_bytes!("../../../Resources/app-icons/googlecalendar.svg")),
    ("googledocs", true, include_bytes!("../../../Resources/app-icons/googledocs.svg")),
    ("googledrive", true, include_bytes!("../../../Resources/app-icons/googledrive.svg")),
    ("googlemeet", true, include_bytes!("../../../Resources/app-icons/googlemeet.svg")),
    ("googlesheets", true, include_bytes!("../../../Resources/app-icons/googlesheets.svg")),
    ("googleslides", true, include_bytes!("../../../Resources/app-icons/googleslides.svg")),
    ("googletasks", true, include_bytes!("../../../Resources/app-icons/googletasks.svg")),
    ("hubspot", true, include_bytes!("../../../Resources/app-icons/hubspot.svg")),
    ("intercom", true, include_bytes!("../../../Resources/app-icons/intercom.svg")),
    ("jira", true, include_bytes!("../../../Resources/app-icons/jira.svg")),
    ("linear", true, include_bytes!("../../../Resources/app-icons/linear.svg")),
    ("linkedin", true, include_bytes!("../../../Resources/app-icons/linkedin.svg")),
    ("microsoft_teams", true, include_bytes!("../../../Resources/app-icons/microsoft_teams.svg")),
    ("miro", true, include_bytes!("../../../Resources/app-icons/miro.svg")),
    ("monday", true, include_bytes!("../../../Resources/app-icons/monday.svg")),
    ("notion", true, include_bytes!("../../../Resources/app-icons/notion.svg")),
    ("one_drive", true, include_bytes!("../../../Resources/app-icons/one_drive.svg")),
    ("outlook", false, include_bytes!("../../../Resources/app-icons/outlook.png")),
    ("salesforce", true, include_bytes!("../../../Resources/app-icons/salesforce.svg")),
    ("sentry", true, include_bytes!("../../../Resources/app-icons/sentry.svg")),
    ("slack", false, include_bytes!("../../../Resources/app-icons/slack.png")),
    ("stripe", true, include_bytes!("../../../Resources/app-icons/stripe.svg")),
    ("supabase", true, include_bytes!("../../../Resources/app-icons/supabase.svg")),
    ("todoist", true, include_bytes!("../../../Resources/app-icons/todoist.svg")),
    ("trello", true, include_bytes!("../../../Resources/app-icons/trello.svg")),
    ("youtube", true, include_bytes!("../../../Resources/app-icons/youtube.svg")),
    ("zendesk", true, include_bytes!("../../../Resources/app-icons/zendesk.svg")),
    ("zoom", true, include_bytes!("../../../Resources/app-icons/zoom.svg")),
];

/// A vector icon is drawn at four times its size, so it stays sharp on a high-density display.
const SVG_SCALE: f32 = 4.0;

fn table(cx: &App) -> &'static HashMap<&'static str, (Arc<RenderImage>, bool)> {
    static TABLE: OnceLock<HashMap<&'static str, (Arc<RenderImage>, bool)>> = OnceLock::new();
    TABLE.get_or_init(|| {
        let renderer = cx.svg_renderer();
        ICONS
            .iter()
            .filter_map(|(slug, svg, bytes)| {
                let white = is_white_glyph(*svg, bytes);
                // Every icon is decoded here in one step, so the first frame already shows it. A background load would leave a tile
                // empty until the next frame.
                let image = if *svg {
                    // The fill sits on the root `<svg>`, which the renderer does not pass to a path, so a glyph would draw black.
                    let text = String::from_utf8_lossy(bytes);
                    let text = if white { text.replace("<path ", "<path fill=\"#ffffff\" ") } else { text.into_owned() };
                    renderer.render_single_frame(text.as_bytes(), SVG_SCALE).ok()?
                } else {
                    crate::dashboards_view::decode_picture(bytes)?
                };
                Some((*slug, (image, white)))
            })
            .collect()
    })
}

/// Some icons are a white glyph with no background. They need a dark square behind them to show on a light window.
fn is_white_glyph(svg: bool, bytes: &[u8]) -> bool {
    svg && String::from_utf8_lossy(&bytes[..bytes.len().min(60)]).contains("fill=\"#ffffff\"")
}

/// The bundled icon of an app, and whether it is a white glyph. None for an app with no bundled icon.
pub fn icon(slug: &str, cx: &App) -> Option<(Arc<RenderImage>, bool)> {
    table(cx).get(slug).cloned()
}

/// Whether an app has a bundled icon.
#[cfg(any(test, feature = "previews"))]
pub fn has_icon(slug: &str) -> bool {
    ICONS.iter().any(|(s, _, _)| *s == slug)
}

/// The letter the placeholder shows: the first letter or digit of the name.
pub fn initial(name: &str) -> String {
    name.chars().find(|c| c.is_alphanumeric()).map(|c| c.to_uppercase().to_string()).unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_picked_app_has_an_icon_and_an_unknown_one_gets_the_placeholder() {
        let picked: Vec<serde_json::Value> =
            serde_json::from_str(include_str!("../../../Resources/composio/picked.json")).unwrap();
        assert_eq!(picked.len(), 41);
        for app in &picked {
            let slug = app["slug"].as_str().unwrap();
            assert!(has_icon(slug), "no icon for {slug}");
        }
        assert!(!has_icon("basecamp"));
        assert!(!has_icon("no-such-app"));
        assert_eq!(initial("Basecamp"), "B");
        assert_eq!(initial("_1password"), "1");
        assert_eq!(initial(""), "");
    }

    #[test]
    fn a_white_glyph_is_found_by_its_fill() {
        let white = |slug: &str| ICONS.iter().find(|(s, _, _)| *s == slug).map(|(_, svg, bytes)| is_white_glyph(*svg, bytes)).unwrap();
        assert!(white("gmail"));
        assert!(!white("slack"));
    }
}
