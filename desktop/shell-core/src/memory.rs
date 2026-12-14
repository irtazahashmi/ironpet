//! A memory page opened from the Memory list: its facts, its links and its header line, as the Mac's page shows them. The list is in
//! `browse`. The routes are `GET /v1/memory/pages/:ref`, the pin and forget routes of `/v1/memory/facts`, and the desktop's add-fact
//! and cleanup routes.

use serde::Deserialize;

use crate::inbox::{epoch, long_time};

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct Fact {
    pub id: String,
    #[serde(default)]
    pub text: String,
    /// `yyyy-MM-dd`, empty for a note written by hand.
    #[serde(default)]
    pub date: String,
    #[serde(default)]
    pub pinned: bool,
    /// `chat:<id>`, `meeting:<folder>`, `screen` and so on.
    #[serde(default)]
    pub sources: Vec<String>,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct Link {
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default, rename = "type")]
    pub kind: String,
    /// The relation ("Person") the link has to this page.
    #[serde(default)]
    pub type_label: String,
    #[serde(default)]
    pub mentions: i64,
    #[serde(default)]
    pub last_seen: String,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct LinkGroup {
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub links: Vec<Link>,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct Page {
    pub id: String,
    #[serde(default, rename = "type")]
    pub kind: String,
    #[serde(default)]
    pub type_label: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub aliases: Vec<String>,
    #[serde(default)]
    pub identifiers: Vec<String>,
    /// Pinned first, then newest first.
    #[serde(default)]
    pub facts: Vec<Fact>,
    #[serde(default)]
    pub earlier: Vec<Fact>,
    #[serde(default)]
    pub link_groups: Vec<LinkGroup>,
    pub updated: Option<String>,
    pub first_seen: Option<String>,
    /// The open Inbox items that name this page.
    #[serde(default)]
    pub inbox: Vec<InboxRef>,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct InboxRef {
    pub id: String,
    #[serde(default)]
    pub title: String,
}

/// What the page shows beyond `Page`, from `GET /v1/memory/pages/:ref/details`.
#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct Details {
    #[serde(default)]
    pub name: String,
    /// What Export page saves.
    #[serde(default)]
    pub markdown: String,
    /// "Your mother" and the like.
    pub relation: Option<String>,
    /// The name on the About me page.
    pub user_name: Option<String>,
    /// Pages that may be the same one.
    #[serde(default)]
    pub duplicates: Vec<Duplicate>,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct Duplicate {
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub facts: i64,
}

/// How many facts show before "Show N more facts".
pub const COLLAPSED_FACTS: usize = 5;

/// "Another page may be this person: Maya Cheng (1 fact) and Maya C (2 facts)." as the Mac's banner says it.
pub fn duplicates_text(kind: &str, dupes: &[Duplicate]) -> String {
    let mut out = duplicates_lead(kind, dupes.len());
    for (i, d) in dupes.iter().enumerate() {
        out.push_str(&format!("{} ({})", d.name, facts_text(d.facts.max(0) as usize)));
        out.push_str(duplicates_gap(i, dupes.len()));
    }
    out.push('.');
    out
}

/// The words before the first name: "Another page may be this person: ".
pub fn duplicates_lead(kind: &str, count: usize) -> String {
    let what = if kind == "person" { "person" } else { "page" };
    match count {
        1 => format!("Another page may be this {what}: "),
        2 => format!("Two other pages may be this {what}: "),
        n => format!("{n} other pages may be this {what}: "),
    }
}

/// What follows the name at `index` of `count`: ", ", " and " or nothing.
pub fn duplicates_gap(index: usize, count: usize) -> &'static str {
    if index + 2 < count {
        ", "
    } else if index + 2 == count {
        " and "
    } else {
        ""
    }
}

/// "Show 3 more facts" or "Show fewer facts".
pub fn more_facts_text(total: usize, all: bool) -> String {
    if all { "Show fewer facts".into() } else { format!("Show {} more facts", total.saturating_sub(COLLAPSED_FACTS)) }
}

/// The file name Export page proposes.
pub fn export_name(title: &str) -> String {
    format!("{}.md", title.replace('/', "-"))
}

/// Pages a merge may take: the same kind, not this page, by name.
pub fn merge_candidates<'a>(rows: &'a [crate::browse::Row], kind: &str, page: &str) -> Vec<&'a crate::browse::Row> {
    let mut out: Vec<&crate::browse::Row> = rows.iter().filter(|r| r.symbol.as_deref() == Some(kind) && r.id != page).collect();
    out.sort_by_key(|r| r.title.to_lowercase());
    out
}

/// One proposal of the cleanup.
#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct Proposal {
    pub id: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub detail: String,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct CleanupRun {
    #[serde(default)]
    pub proposals: Vec<Proposal>,
    #[serde(default)]
    pub model_failed: bool,
}

const MONTHS: [&str; 12] = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

/// "13. Dec 2026" for `2026-12-13`, and an empty text for a note with no date.
pub fn fact_date(day: &str) -> String {
    let mut parts = day.split('-');
    let (Some(y), Some(m), Some(d)) = (parts.next(), parts.next(), parts.next()) else { return String::new() };
    let Some(month) = m.parse::<usize>().ok().and_then(|m| MONTHS.get(m.wrapping_sub(1))) else { return String::new() };
    format!("{}. {month} {y}", d.trim_start_matches('0'))
}

/// "1 fact", "3 facts".
pub fn facts_text(n: usize) -> String {
    if n == 1 { "1 fact".into() } else { format!("{n} facts") }
}

/// The line under the name: "3 facts, 1 pinned, updated 12. dec, first seen 10. Dec 2026, " and the page ref is drawn after it.
pub fn meta_line(page: &Page, offset_secs: i32) -> String {
    let pinned = page.facts.iter().filter(|f| f.pinned).count();
    let mut parts = vec![facts_text(page.facts.len())];
    if pinned > 0 {
        parts.push(format!("{pinned} pinned"));
    }
    if let Some(updated) = page.updated.as_deref().filter(|u| epoch(u).is_some()) {
        // The Mac writes the month of "updated" in lower case.
        let long = long_time(updated, offset_secs, false);
        if let Some((date, _)) = long.split_once(" at ") {
            if let Some((day_month, _)) = date.rsplit_once(' ') {
                parts.push(format!("updated {}", day_month.to_lowercase()));
            }
        }
    }
    if let Some(first) = page.first_seen.as_deref().filter(|u| epoch(u).is_some()) {
        let long = long_time(first, offset_secs, false);
        if let Some((date, _)) = long.split_once(" at ") {
            parts.push(format!("first seen {date}"));
        }
    }
    parts.join(" \u{b7} ")
}

/// What a source chip says: "Chat", "Meeting", "Task", "Screen review", "Automation", "You" or "Agent".
pub fn source_label(source: &str) -> &'static str {
    if source.starts_with("chat:") {
        "Chat"
    } else if source.starts_with("meeting:") {
        "Meeting"
    } else if source == "tasks" || source.starts_with("task:") {
        "Task"
    } else if source == "screen" {
        "Screen review"
    } else if source.starts_with("automation:") {
        "Automation"
    } else if source == "user" {
        "You"
    } else {
        "Agent"
    }
}

/// The section a source chip opens, as the Mac does: a chat, a meeting's transcript, the tasks, the screen review or the automations.
/// The user's own notes and the agent's have nowhere to go.
pub fn source_nav(label: &str) -> Option<crate::nav::NavItem> {
    use crate::nav::NavItem;
    match label {
        "Chat" => Some(NavItem::Chat),
        "Meeting" => Some(NavItem::Transcripts),
        "Task" => Some(NavItem::Tasks),
        "Screen review" => Some(NavItem::Screen),
        "Automation" => Some(NavItem::Automations),
        _ => None,
    }
}

/// The chips under a fact: one for each kind of source, in the order the sources were said.
pub fn source_chips(sources: &[String]) -> Vec<&'static str> {
    let mut out: Vec<&'static str> = Vec::new();
    for s in sources {
        let label = source_label(s);
        if !out.contains(&label) {
            out.push(label);
        }
    }
    out
}

/// "1 mention", "3 mentions".
pub fn mentions_text(n: i64) -> String {
    if n == 1 { "1 mention".into() } else { format!("{n} mentions") }
}

/// The page as text for the clipboard: the title, then each fact as a bullet.
pub fn page_text(page: &Page) -> String {
    let mut out = format!("# {}\n", page.title);
    for fact in &page.facts {
        out.push_str(&format!("- {}\n", fact.text));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn page() -> Page {
        Page {
            id: "page_1".into(),
            title: "Lighthouse".into(),
            facts: vec![
                Fact { id: "c1".into(), text: "One-way migrations".into(), pinned: true, ..Default::default() },
                Fact { id: "c2".into(), text: "LH-283".into(), ..Default::default() },
                Fact { id: "c3".into(), text: "64 MB".into(), ..Default::default() },
            ],
            updated: Some("2026-12-12T09:00:00Z".into()),
            first_seen: Some("2026-12-10T09:00:00Z".into()),
            ..Default::default()
        }
    }

    #[test]
    fn the_line_under_the_name_counts_facts_and_pins_and_dates_as_the_mac_does() {
        assert_eq!(meta_line(&page(), 0), "3 facts \u{b7} 1 pinned \u{b7} updated 12. dec \u{b7} first seen 10. Dec 2026");
        let mut one = page();
        one.facts.truncate(1);
        one.facts[0].pinned = false;
        assert_eq!(meta_line(&one, 0), "1 fact \u{b7} updated 12. dec \u{b7} first seen 10. Dec 2026");
    }

    #[test]
    fn a_fact_date_and_its_source_chips_read_like_the_macs() {
        assert_eq!(fact_date("2026-12-13"), "13. Dec 2026");
        assert_eq!(fact_date(""), "");
        let sources: Vec<String> = ["chat:a", "chat:b", "screen", "tasks", "meeting:x"].iter().map(|s| s.to_string()).collect();
        assert_eq!(source_chips(&sources), ["Chat", "Screen review", "Task", "Meeting"]);
        assert_eq!(source_label("something"), "Agent");
    }

    #[test]
    fn a_source_chip_opens_the_section_it_names() {
        use crate::nav::NavItem;
        assert_eq!(source_nav("Meeting"), Some(NavItem::Transcripts));
        assert_eq!(source_nav("Screen review"), Some(NavItem::Screen));
        assert_eq!(source_nav("You"), None);
        assert_eq!(source_nav("Agent"), None);
    }

    #[test]
    fn the_banner_export_name_and_fact_toggle_read_like_the_macs() {
        let d = |n: &str, f| Duplicate { id: n.into(), name: n.into(), facts: f };
        assert_eq!(duplicates_text("person", &[d("Maya Cheng", 1)]), "Another page may be this person: Maya Cheng (1 fact).");
        assert_eq!(duplicates_text("project", &[d("A", 2), d("B", 1)]), "Two other pages may be this page: A (2 facts) and B (1 fact).");
        assert_eq!(duplicates_text("person", &[d("A", 2), d("B", 1), d("C", 0)]), "3 other pages may be this person: A (2 facts), B (1 fact) and C (0 facts).");
        assert_eq!(export_name("A/B"), "A-B.md");
        assert_eq!(more_facts_text(8, false), "Show 3 more facts");
        assert_eq!(more_facts_text(8, true), "Show fewer facts");
    }

    #[test]
    fn the_wire_page_reads_into_facts_links_and_the_cleanup_run() {
        let page: Page = serde_json::from_str(
            r#"{"id":"page_1","type":"person","type_label":"Person","title":"Maya Chen","aliases":[],"identifiers":["a@b.c"],
                "facts":[{"id":"claim_1","text":"Owns it","date":"2026-12-13","pinned":false,"sources":["chat:1"]}],"earlier":[],
                "link_groups":[{"title":"Works on","links":[{"id":"page_2","name":"Lighthouse","type":"project","type_label":"Project","mentions":1,"last_seen":"2026-12-14T08:00:00Z"}]}],
                "updated":"2026-12-13T09:00:00Z","first_seen":"2026-12-12T09:00:00Z"}"#,
        )
        .unwrap();
        assert_eq!(page.kind, "person");
        assert_eq!(page.link_groups[0].links[0].kind, "project");
        assert_eq!(mentions_text(1), "1 mention");
        let run: CleanupRun = serde_json::from_str(r#"{"proposals":[{"id":"p","title":"Merge","detail":"two pages"}],"model_failed":true}"#).unwrap();
        assert!(run.model_failed && run.proposals.len() == 1);
        assert!(page_text(&page).starts_with("# Maya Chen\n- Owns it"));
    }
}
