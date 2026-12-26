//! The Notifications section: everything the pet showed in a bubble, newest first, with the Type and Source filters, the unread dot and
//! one notification in full. The host answers `GET /v1/notifications`, `GET /v1/notifications/:id`, `POST /v1/notifications/:id/read`
//! and `POST /v1/notifications/read-all`, all for the local desktop only. No GUI code, so a test can drive it.

use serde::Deserialize;
use serde_json::json;

use crate::client::{path_segment, Client, ClientError};
use crate::inbox::ago;
use crate::nav::NavItem;

/// One row of the list.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct Item {
    pub id: String,
    pub created: String,
    pub source: String,
    #[serde(rename = "type")]
    pub kind: String,
    pub title: String,
    pub summary: String,
    pub read: bool,
    pub link_count: usize,
}

/// One entry of the Type menu.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct TypeInfo {
    pub id: String,
    pub title: String,
}

/// What the list read answers.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct List {
    pub notifications: Vec<Item>,
    pub unread: usize,
    /// The automation ids that have notifications, and `system`.
    pub sources: Vec<String>,
    pub types: Vec<TypeInfo>,
}

/// A link of a notification: where it goes and what the row says.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct Link {
    /// `url`, `file`, `thread`, `session`, `task` or `alert`.
    pub kind: String,
    #[serde(rename = "ref")]
    pub reference: String,
    pub label: Option<String>,
}

impl Link {
    /// The label, else the reference.
    pub fn title(&self) -> &str {
        self.label.as_deref().unwrap_or(&self.reference)
    }

    /// The icon of the row.
    pub fn icon(&self) -> &'static str {
        match self.kind.as_str() {
            "url" => "icons/link.svg",
            "file" => "icons/folder.svg",
            "thread" => "icons/bubble.svg",
            "session" => "icons/agents.svg",
            "task" => "icons/tasks.svg",
            _ => "icons/alerts.svg",
        }
    }

    /// The section a thread, session, task or alert link opens. A url or a file opens outside the app.
    pub fn section(&self) -> Option<NavItem> {
        match self.kind.as_str() {
            "thread" => Some(NavItem::Chat),
            "session" => Some(NavItem::Agents),
            "task" => Some(NavItem::Tasks),
            "alert" => Some(NavItem::Alerts),
            _ => None,
        }
    }
}

/// A notification in full.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct Full {
    pub id: String,
    pub created: String,
    pub source: String,
    #[serde(rename = "type")]
    pub kind: String,
    pub title: String,
    pub summary: String,
    pub description: String,
    pub read: bool,
    pub links: Vec<Link>,
}

/// The answer of `GET /v1/notifications/:id`.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct Detail {
    pub notification: Full,
    /// The public `notif_` id.
    #[serde(rename = "ref")]
    pub reference: Option<String>,
}

impl Full {
    /// The cards below the header, in order. A part that is empty, or that only repeats the title or the summary, gets none.
    pub fn sections(&self) -> Vec<&'static str> {
        let mut shown = Vec::new();
        if !self.summary.is_empty() && self.summary != self.title {
            shown.push("Summary");
        }
        if !self.description.is_empty() && self.description != self.summary {
            shown.push("Details");
        }
        if !self.links.is_empty() {
            shown.push("Links");
        }
        shown
    }
}

/// The text of the Source menu and the row: `System` for the pet's own, else the automation id.
pub fn source_title(source: &str) -> String {
    if source == "system" {
        "System".into()
    } else {
        source.into()
    }
}

/// The icon of a notification type, as the Mac draws it.
pub fn type_icon(kind: &str) -> &'static str {
    match kind {
        "reminder" => "icons/alerts.svg",
        "background_result" => "icons/sparkle.svg",
        "digest" => "icons/today.svg",
        "alert_announcement" => "icons/alerts.svg",
        "approval" => "icons/agent-hand.svg",
        "script_bubble" => "icons/dash-terminal.svg",
        _ => "icons/bubble.svg",
    }
}

/// The small grey line of a row: "water \u{b7} Reminder".
pub fn row_note(item: &Item, types: &[TypeInfo]) -> String {
    format!("{} \u{b7} {}", source_title(&item.source), type_title(&item.kind, types))
}

/// The title of a type id, from the host's list.
pub fn type_title(kind: &str, types: &[TypeInfo]) -> String {
    types.iter().find(|t| t.id == kind).map_or_else(|| kind.to_string(), |t| t.title.clone())
}

/// "5 min. ago", as the row's time reads.
pub fn when(created: &str, now: i64) -> String {
    ago(created, now).unwrap_or_default()
}

/// The notifications whose title or summary contains every word of the query, on top of the Type and Source filters.
pub fn filter<'a>(items: &'a [Item], query: &str) -> Vec<&'a Item> {
    let words: Vec<String> = query.to_lowercase().split_whitespace().map(String::from).collect();
    items
        .iter()
        .filter(|i| {
            let text = format!("{} {}", i.title, i.summary).to_lowercase();
            words.iter().all(|w| text.contains(w))
        })
        .collect()
}

/// The empty state: its title depends on whether a filter is on, and its detail is the Mac's.
pub fn empty_state(type_filter: bool, source_filter: bool, pet: &str) -> (&'static str, String) {
    (
        if type_filter || source_filter { "Nothing matches" } else { "No notifications" },
        format!("Every bubble {pet} shows is kept here with its full text and links."),
    )
}

impl Client {
    /// `GET /v1/notifications`, filtered by type id and source.
    pub fn notifications(&self, kind: Option<&str>, source: Option<&str>) -> Result<List, ClientError> {
        let mut path = String::from("/v1/notifications");
        let mut sep = '?';
        for (key, value) in [("type", kind), ("source", source)] {
            if let Some(value) = value {
                path.push(sep);
                path.push_str(&format!("{key}={}", path_segment(value)));
                sep = '&';
            }
        }
        self.get(&path)
    }

    /// `GET /v1/notifications/:id`.
    pub fn notification(&self, id: &str) -> Result<Detail, ClientError> {
        self.get(&format!("/v1/notifications/{}", path_segment(id)))
    }

    /// `POST /v1/notifications/:id/read`.
    pub fn mark_notification_read(&self, id: &str) -> Result<(), ClientError> {
        self.post::<serde_json::Value>(&format!("/v1/notifications/{}/read", path_segment(id)), json!({})).map(|_| ())
    }

    /// `POST /v1/notifications/read-all`.
    pub fn mark_all_notifications_read(&self) -> Result<(), ClientError> {
        self.post::<serde_json::Value>("/v1/notifications/read-all", json!({})).map(|_| ())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::fake::serve;

    fn item(title: &str, summary: &str) -> Item {
        Item { id: "n1".into(), source: "water".into(), kind: "reminder".into(), title: title.into(), summary: summary.into(), ..Item::default() }
    }

    #[test]
    fn rows_read_as_on_the_mac_and_the_search_needs_every_word() {
        let types = vec![TypeInfo { id: "reminder".into(), title: "Reminder".into() }];
        assert_eq!(row_note(&item("Time for water", ""), &types), "water \u{b7} Reminder");
        let system = Item { source: "system".into(), kind: "approval".into(), ..item("x", "") };
        assert_eq!(row_note(&system, &types), "System \u{b7} approval", "a type the host did not list shows its id");
        let items = vec![item("Time for water", "Drink a glass"), item("Build failed", "ironpet main")];
        assert_eq!(filter(&items, "glass water").len(), 1);
        assert_eq!(filter(&items, "").len(), 2);
        assert_eq!(filter(&items, "nothing").len(), 0);
        assert_eq!(empty_state(false, false, "Mochi").0, "No notifications");
        assert_eq!(empty_state(true, false, "Mochi").0, "Nothing matches");
        assert_eq!(empty_state(false, false, "Mochi").1, "Every bubble Mochi shows is kept here with its full text and links.");
    }

    #[test]
    fn the_cards_skip_what_only_repeats_the_title_or_the_summary() {
        let mut full = Full { title: "T".into(), summary: "T".into(), description: "T".into(), ..Full::default() };
        assert_eq!(full.sections(), Vec::<&str>::new());
        full.summary = "S".into();
        full.description = "S".into();
        assert_eq!(full.sections(), ["Summary"]);
        full.description = "D".into();
        full.links = vec![Link { kind: "task".into(), reference: "t1".into(), label: None }];
        assert_eq!(full.sections(), ["Summary", "Details", "Links"]);
        assert_eq!(full.links[0].title(), "t1");
        assert_eq!(full.links[0].section(), Some(NavItem::Tasks));
    }

    #[test]
    fn the_client_filters_reads_one_and_marks_read() {
        let fake = serve(vec![
            (200, r#"{"notifications":[{"id":"n1","created":"2026-12-14T09:00:00Z","source":"water","type":"reminder","title":"Time","summary":"s","read":false,"link_count":0}],"unread":1,"sources":["water"],"types":[{"id":"reminder","title":"Reminder"}]}"#),
            (200, r#"{"notification":{"id":"n1","title":"Time","description":"d","links":[{"kind":"url","ref":"https://example.com","label":"Docs"}]},"ref":"notif_1"}"#),
            (200, r#"{"read":true}"#),
            (200, r#"{"unread":0}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let list = client.notifications(Some("reminder"), Some("water")).unwrap();
        assert_eq!((list.unread, list.notifications.len(), list.types[0].title.as_str()), (1, 1, "Reminder"));
        let detail = client.notification("n1").unwrap();
        assert_eq!(detail.reference.as_deref(), Some("notif_1"));
        assert_eq!(detail.notification.links[0].title(), "Docs");
        client.mark_notification_read("n1").unwrap();
        client.mark_all_notifications_read().unwrap();
        let seen = fake.seen.lock().unwrap();
        let lines: Vec<&str> = seen.iter().map(|s| s.line.as_str()).collect();
        assert_eq!(
            lines,
            [
                "GET /v1/notifications?type=reminder&source=water HTTP/1.1",
                "GET /v1/notifications/n1 HTTP/1.1",
                "POST /v1/notifications/n1/read HTTP/1.1",
                "POST /v1/notifications/read-all HTTP/1.1",
            ]
        );
    }
}
