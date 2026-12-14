//! The read-only views the Mac has besides chat, inbox and automations: Alerts, Agents, Today, Memory and Transcripts. Each one is a
//! list the host serves over a GET route. This module reads the lists and turns each into rows of text, so one screen can draw all
//! of them. No GUI code, so a test can drive it.

use serde::Deserialize;

use crate::client::{Client, ClientError};
use crate::inbox::ago;

/// Which list a screen shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Kind {
    Alerts,
    Agents,
    Today,
    Memory,
    Transcripts,
}

impl Kind {
    pub fn title(self) -> &'static str {
        match self {
            Self::Alerts => "Alerts",
            Self::Agents => "Agents",
            Self::Today => "Today",
            Self::Memory => "Memory",
            Self::Transcripts => "Transcripts",
        }
    }

    /// What the list says when it has no rows.
    pub fn empty_text(self) -> &'static str {
        match self {
            Self::Alerts => "No alerts",
            Self::Agents => "No agents are running",
            Self::Today => "Nothing for today yet",
            Self::Memory => "Nothing in memory yet",
            Self::Transcripts => "No meetings recorded yet",
        }
    }

    /// Alerts, memory and transcripts have a search field. Today and Agents are short.
    pub fn searchable(self) -> bool {
        matches!(self, Self::Memory | Self::Transcripts | Self::Alerts | Self::Agents | Self::Today)
    }
}

/// The colour of a row's badge.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Tone {
    Neutral,
    Good,
    Warn,
    Bad,
}

/// One line of a list, or a heading when `heading` is set.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Row {
    pub id: String,
    pub title: String,
    pub subtitle: String,
    pub badge: Option<(String, Tone)>,
    /// "5 min. ago" and the like.
    pub when: Option<String>,
    pub heading: bool,
    /// The row can be dismissed (an alert) or opened for its text (a meeting).
    pub action: Option<RowAction>,
    /// An alert's own parts, which its card draws instead of the plain row.
    pub alert: Option<AlertCard>,
    /// An agent session's own parts, which its card draws.
    pub agent: Option<AgentCard>,
    /// The host's SF Symbol name, drawn as the row's icon.
    pub symbol: Option<String>,
    /// A memory page's "3 facts".
    pub count_label: Option<String>,
}

/// The group a session belongs to, as the Mac lists them.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AgentGroup {
    NeedsYou,
    Working,
    Failed,
    Done,
}

impl AgentGroup {
    /// Failed and done sessions are both listed under Finished.
    pub fn finished(self) -> bool {
        matches!(self, Self::Failed | Self::Done)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AgentCard {
    pub group: AgentGroup,
    pub source: String,
    /// "3m 52s", and "11m 52s ago" once the session is finished.
    pub duration: String,
    /// The step the agent is on, or the question it asks.
    pub detail: Option<String>,
}

/// What an alert card shows beyond the title and subtitle.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AlertCard {
    /// The host's SF Symbol name, such as `xmark.circle.fill`.
    pub symbol: String,
    pub tone: Tone,
    /// "3 min, 7 sec".
    pub elapsed: String,
    pub url: Option<String>,
    pub can_ask: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RowAction {
    Dismiss,
    OpenText,
}

impl Row {
    fn new(id: &str, title: &str) -> Self {
        Self {
            id: id.into(),
            title: title.into(),
            subtitle: String::new(),
            badge: None,
            when: None,
            heading: false,
            action: None,
            alert: None,
            agent: None,
            symbol: None,
            count_label: None,
        }
    }
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct Alert {
    pub id: String,
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub subtitle: String,
    #[serde(default)]
    pub label: String,
    #[serde(default)]
    pub symbol: String,
    #[serde(default)]
    pub mood: String,
    #[serde(default)]
    pub date: String,
    #[serde(default)]
    pub can_ask: bool,
    pub url: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct AgentSession {
    pub id: String,
    #[serde(default)]
    pub source_name: String,
    /// `running`, `waiting`, `done`, `failed` and so on.
    #[serde(default)]
    pub status: String,
    #[serde(default)]
    pub status_label: String,
    #[serde(default)]
    pub workspace: String,
    pub prompt: Option<String>,
    pub summary: Option<String>,
    pub detail: Option<String>,
    #[serde(default)]
    pub updated: String,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct TodayItem {
    pub id: String,
    #[serde(default)]
    pub title: String,
    pub subtitle: Option<String>,
    /// The host's SF Symbol name for the item's icon.
    pub symbol: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct TodaySection {
    #[serde(default)]
    pub title: String,
    #[serde(default)]
    pub items: Vec<TodayItem>,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct Today {
    #[serde(default)]
    pub lines: Vec<String>,
    #[serde(default)]
    pub sections: Vec<TodaySection>,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct MemoryPage {
    pub id: String,
    /// `me`, `person`, `project`, `org`, `tool` or `topic`.
    #[serde(default, rename = "type")]
    pub kind: String,
    #[serde(default)]
    pub type_label: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub summary: String,
    #[serde(default)]
    pub fact_count: usize,
    pub updated: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq)]
pub struct Meeting {
    pub id: String,
    #[serde(default)]
    pub date: String,
    #[serde(default)]
    pub preview: String,
    pub title: Option<String>,
    #[serde(default)]
    pub has_transcript: bool,
    #[serde(default)]
    pub active: bool,
}

#[derive(Debug, Deserialize)]
pub(crate) struct AlertList {
    pub alerts: Vec<Alert>,
}
#[derive(Debug, Deserialize)]
pub(crate) struct AgentList {
    pub agents: Vec<AgentSession>,
}
#[derive(Debug, Deserialize)]
pub(crate) struct MemoryList {
    pub pages: Vec<MemoryPage>,
}
#[derive(Debug, Deserialize)]
pub(crate) struct MeetingList {
    pub meetings: Vec<Meeting>,
}
#[derive(Debug, Deserialize)]
pub(crate) struct MeetingText {
    pub text: String,
}

/// What the screens read and change. `Client` implements it, and a test implements it with a fake.
pub trait BrowseApi {
    fn alerts(&self) -> Result<Vec<Alert>, ClientError>;
    fn agents(&self) -> Result<Vec<AgentSession>, ClientError>;
    fn today(&self) -> Result<Today, ClientError>;
    fn memory(&self) -> Result<Vec<MemoryPage>, ClientError>;
    fn meetings(&self) -> Result<Vec<Meeting>, ClientError>;
    fn dismiss_alert(&self, id: &str) -> Result<(), ClientError>;
    fn meeting_transcript(&self, id: &str) -> Result<String, ClientError>;
}

impl BrowseApi for Client {
    fn alerts(&self) -> Result<Vec<Alert>, ClientError> {
        Client::alerts(self)
    }
    fn agents(&self) -> Result<Vec<AgentSession>, ClientError> {
        Client::agent_sessions(self)
    }
    fn today(&self) -> Result<Today, ClientError> {
        Client::today(self)
    }
    fn memory(&self) -> Result<Vec<MemoryPage>, ClientError> {
        Client::memory(self)
    }
    fn meetings(&self) -> Result<Vec<Meeting>, ClientError> {
        Client::meetings(self)
    }
    fn dismiss_alert(&self, id: &str) -> Result<(), ClientError> {
        Client::dismiss_alert(self, id)
    }
    fn meeting_transcript(&self, id: &str) -> Result<String, ClientError> {
        Client::meeting_transcript(self, id)
    }
}

fn mood_tone(mood: &str) -> Tone {
    match mood {
        "failed" | "error" => Tone::Bad,
        "needsInput" | "waiting" | "attention" => Tone::Warn,
        "done" | "success" => Tone::Good,
        _ => Tone::Neutral,
    }
}

/// "7 sec", "3 min, 7 sec" or "2 hr, 5 min": how long ago an alert was raised, as the Mac writes it.
pub fn elapsed(iso: &str, now: i64) -> String {
    let Some(then) = crate::inbox::epoch(iso) else { return String::new() };
    let seconds = (now - then).max(0);
    match seconds {
        0..=59 => format!("{seconds} sec"),
        60..=3599 => format!("{} min, {} sec", seconds / 60, seconds % 60),
        _ => format!("{} hr, {} min", seconds / 3600, seconds % 3600 / 60),
    }
}

pub fn alert_rows(alerts: &[Alert], now: i64) -> Vec<Row> {
    alerts
        .iter()
        .map(|a| Row {
            subtitle: a.subtitle.clone(),
            badge: (!a.label.is_empty()).then(|| (a.label.clone(), mood_tone(&a.mood))),
            when: ago(&a.date, now),
            action: Some(RowAction::Dismiss),
            alert: Some(AlertCard {
                symbol: a.symbol.clone(),
                tone: mood_tone(&a.mood),
                elapsed: elapsed(&a.date, now),
                url: a.url.clone().filter(|u| u.starts_with("https://") || u.starts_with("http://")),
                can_ask: a.can_ask,
            }),
            ..Row::new(&a.id, &a.title)
        })
        .collect()
}

/// The folder name of a workspace path, for the title of a session. Both slash kinds count.
fn folder_name(path: &str) -> &str {
    path.trim_end_matches(['/', '\\'])
        .rsplit(['/', '\\'])
        .next()
        .filter(|n| !n.is_empty())
        .unwrap_or(path)
}

/// "3m 52s", "52s" or "1h 5m": a session's running time.
pub fn duration(iso: &str, now: i64) -> String {
    let Some(then) = crate::inbox::epoch(iso) else { return String::new() };
    let seconds = (now - then).max(0);
    match seconds {
        0..=59 => format!("{seconds}s"),
        60..=3599 => format!("{}m {}s", seconds / 60, seconds % 60),
        _ => format!("{}h {}m", seconds / 3600, seconds % 3600 / 60),
    }
}

fn agent_group(status: &str) -> AgentGroup {
    match status {
        "waiting" | "needsInput" | "attention" => AgentGroup::NeedsYou,
        "running" => AgentGroup::Working,
        "failed" | "error" => AgentGroup::Failed,
        _ => AgentGroup::Done,
    }
}

/// Needs you, Working, then Finished, each under a heading and in the host's order. A group with no sessions has no heading.
pub fn agent_rows(agents: &[AgentSession], now: i64) -> Vec<Row> {
    let groups = [("Needs you", "needs"), ("Working", "working"), ("Finished", "finished")];
    let mut rows = Vec::new();
    for (title, key) in groups {
        let members: Vec<&AgentSession> = agents
            .iter()
            .filter(|a| match key {
                "needs" => agent_group(&a.status) == AgentGroup::NeedsYou,
                "working" => agent_group(&a.status) == AgentGroup::Working,
                _ => agent_group(&a.status).finished(),
            })
            .collect();
        if members.is_empty() {
            continue;
        }
        rows.push(Row { heading: true, ..Row::new(&format!("group-{key}"), title) });
        for a in members {
            let group = agent_group(&a.status);
            let subtitle = a.prompt.as_deref().or(a.summary.as_deref()).unwrap_or_default().to_string();
            let time = duration(&a.updated, now);
            rows.push(Row {
                subtitle,
                agent: Some(AgentCard {
                    group,
                    source: a.source_name.clone(),
                    duration: if group.finished() && !time.is_empty() { format!("{time} ago") } else { time },
                    detail: a.detail.clone().filter(|d| !d.is_empty()),
                }),
                ..Row::new(&a.id, folder_name(&a.workspace))
            });
        }
    }
    rows
}

/// The brief's lines first, then each section as a heading followed by its items. A section with no items is left out.
pub fn today_rows(brief: &Today) -> Vec<Row> {
    let mut rows: Vec<Row> = brief
        .lines
        .iter()
        .enumerate()
        .map(|(i, l)| Row::new(&format!("line-{i}"), l))
        .collect();
    for section in brief.sections.iter().filter(|s| !s.items.is_empty()) {
        rows.push(Row { heading: true, ..Row::new(&format!("section-{}", section.title), &section.title) });
        rows.extend(section.items.iter().map(|i| Row {
            subtitle: i.subtitle.clone().unwrap_or_default(),
            symbol: i.symbol.clone(),
            ..Row::new(&i.id, &i.title)
        }));
    }
    rows
}

/// The chips above the Memory list. A page belongs to one, and All holds every page.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MemoryFilter {
    All,
    People,
    Projects,
    Organizations,
    Topics,
    Tools,
}

impl MemoryFilter {
    pub const ALL: [MemoryFilter; 6] = [Self::All, Self::People, Self::Projects, Self::Organizations, Self::Topics, Self::Tools];

    pub fn title(self) -> &'static str {
        match self {
            Self::All => "All",
            Self::People => "People",
            Self::Projects => "Projects",
            Self::Organizations => "Organizations",
            Self::Topics => "Topics",
            Self::Tools => "Tools",
        }
    }

    /// Whether a page of this type (`person`, `me` and so on) is in the chip. The user's own page is under People, as on the Mac.
    pub fn holds(self, kind: &str) -> bool {
        match self {
            Self::All => true,
            Self::People => matches!(kind, "person" | "me"),
            Self::Projects => kind == "project",
            Self::Organizations => kind == "org",
            Self::Topics => kind == "topic",
            Self::Tools => kind == "tool",
        }
    }
}

/// The rows of one chip.
pub fn memory_filter(rows: &[Row], filter: MemoryFilter) -> Vec<Row> {
    rows.iter().filter(|r| filter.holds(r.symbol.as_deref().unwrap_or_default())).cloned().collect()
}

/// "Today", "Yesterday" or "10. Dec": when a page was last written, as the Mac words it.
pub fn memory_date(iso: &str, now: i64, offset_secs: i32) -> Option<String> {
    let at = crate::inbox::epoch(iso)?;
    let (day, today) = (crate::timeline::day_key(at, offset_secs), crate::timeline::day_key(now, offset_secs));
    if day == today {
        return Some("Today".into());
    }
    if crate::timeline::shift_day(&today, -1).as_deref() == Some(day.as_str()) {
        return Some("Yesterday".into());
    }
    let long = crate::inbox::long_time(iso, offset_secs, false);
    let (date, _) = long.split_once(" at ")?;
    let (day_month, _year) = date.rsplit_once(' ')?;
    Some(day_month.to_string())
}

pub fn memory_rows(pages: &[MemoryPage], now: i64) -> Vec<Row> {
    pages
        .iter()
        .map(|p| Row {
            subtitle: p.summary.clone(),
            badge: Some((p.type_label.clone(), Tone::Neutral)),
            count_label: Some(if p.fact_count == 1 { "1 fact".to_string() } else { format!("{} facts", p.fact_count) }),
            when: p.updated.as_deref().and_then(|u| memory_date(u, now, 0)),
            symbol: Some(p.kind.clone()),
            ..Row::new(&p.id, &p.name)
        })
        .collect()
}

pub fn meeting_rows(meetings: &[Meeting], now: i64) -> Vec<Row> {
    meetings
        .iter()
        .map(|m| {
            let title = m.title.clone().filter(|t| !t.is_empty()).unwrap_or_else(|| {
                if m.preview.is_empty() { "Meeting".into() } else { m.preview.clone() }
            });
            Row {
                subtitle: if m.title.is_some() { m.preview.clone() } else { String::new() },
                badge: m.active.then(|| ("Recording".to_string(), Tone::Bad)),
                when: ago(&m.date, now),
                action: m.has_transcript.then_some(RowAction::OpenText),
                ..Row::new(&m.id, &title)
            }
        })
        .collect()
}

/// Reads one list and turns it into rows.
pub fn load(api: &dyn BrowseApi, kind: Kind, now: i64) -> Result<Vec<Row>, String> {
    let rows = match kind {
        Kind::Alerts => api.alerts().map(|a| alert_rows(&a, now)),
        Kind::Agents => api.agents().map(|a| agent_rows(&a, now)),
        Kind::Today => api.today().map(|t| today_rows(&t)),
        Kind::Memory => api.memory().map(|m| memory_rows(&m, now)),
        Kind::Transcripts => api.meetings().map(|m| meeting_rows(&m, now)),
    };
    rows.map_err(|e| e.to_string())
}

/// The rows whose title or subtitle contains the search text, without regard to case. A heading stays only when a row under it does.
pub fn search(rows: &[Row], query: &str) -> Vec<Row> {
    let query = query.trim().to_lowercase();
    if query.is_empty() {
        return rows.to_vec();
    }
    let mut out: Vec<Row> = Vec::new();
    let mut heading: Option<&Row> = None;
    for row in rows {
        if row.heading {
            heading = Some(row);
        } else if row.title.to_lowercase().contains(&query) || row.subtitle.to_lowercase().contains(&query) {
            if let Some(h) = heading.take() {
                out.push(h.clone());
            }
            out.push(row.clone());
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::inbox::epoch;

    fn now() -> i64 {
        epoch("2026-12-13T12:00:00Z").unwrap()
    }

    #[test]
    fn an_alert_row_has_its_label_age_and_a_dismiss_action() {
        let alerts = vec![Alert {
            id: "a1".into(),
            title: "CI failed on main".into(),
            subtitle: "ironpet".into(),
            label: "Failed".into(),
            mood: "failed".into(),
            date: "2026-12-13T11:55:00Z".into(),
            ..Default::default()
        }];
        let rows = alert_rows(&alerts, now());
        assert_eq!(rows[0].badge, Some(("Failed".into(), Tone::Bad)));
        assert_eq!(rows[0].when.as_deref(), Some("5 min. ago"));
        assert_eq!(rows[0].action, Some(RowAction::Dismiss));
        assert_eq!(rows[0].alert.as_ref().unwrap().elapsed, "5 min, 0 sec");
    }

    #[test]
    fn elapsed_time_reads_seconds_then_minutes_then_hours() {
        let at = |iso: &str| elapsed(iso, now());
        assert_eq!(at("2026-12-13T11:59:53Z"), "7 sec");
        assert_eq!(at("2026-12-13T11:56:53Z"), "3 min, 7 sec");
        assert_eq!(at("2026-12-13T09:55:00Z"), "2 hr, 5 min");
        assert_eq!(at("2026-12-13T12:00:09Z"), "0 sec");
        assert_eq!(at("nonsense"), "");
    }

    #[test]
    fn agent_rows_group_by_need_and_name_the_workspace_folder() {
        let session = |id: &str, status: &str, workspace: &str| AgentSession {
            id: id.into(),
            source_name: "Claude Code".into(),
            status: status.into(),
            workspace: workspace.into(),
            prompt: Some("fix the test".into()),
            detail: Some("Editing a.rs".into()),
            updated: "2026-12-13T11:56:53Z".into(),
            ..Default::default()
        };
        let rows = agent_rows(
            &[session("1", "done", "/Users/me/ironpet"), session("2", "running", "C:\\work\\api\\"), session("3", "waiting", "/x/web"), session("4", "failed", "/x/old")],
            now(),
        );
        let titles: Vec<_> = rows.iter().map(|r| (r.heading, r.title.as_str())).collect();
        assert_eq!(
            titles,
            [(true, "Needs you"), (false, "web"), (true, "Working"), (false, "api"), (true, "Finished"), (false, "ironpet"), (false, "old")]
        );
        let card = rows[1].agent.as_ref().unwrap();
        assert_eq!(card.duration, "3m 7s");
        assert_eq!(rows[6].agent.as_ref().unwrap().group, AgentGroup::Failed);
        assert_eq!(rows[5].agent.as_ref().unwrap().duration, "3m 7s ago");
        assert_eq!(rows[3].subtitle, "fix the test");
    }

    #[test]
    fn today_lists_lines_then_sections_and_drops_empty_ones() {
        let brief = Today {
            lines: vec!["Good morning".into()],
            sections: vec![
                TodaySection { title: "Needs you".into(), items: vec![TodayItem { id: "i1".into(), title: "Review PR".into(), subtitle: Some("ironpet".into()), symbol: None }] },
                TodaySection { title: "Done".into(), items: vec![] },
            ],
        };
        let rows = today_rows(&brief);
        let shape: Vec<_> = rows.iter().map(|r| (r.title.as_str(), r.heading)).collect();
        assert_eq!(shape, [("Good morning", false), ("Needs you", true), ("Review PR", false)]);
    }

    #[test]
    fn memory_rows_count_facts_with_the_right_plural() {
        let page = |facts| MemoryPage { id: "p".into(), type_label: "Person".into(), name: "Sam".into(), fact_count: facts, ..Default::default() };
        let rows = memory_rows(&[page(1), page(3)], now());
        assert_eq!(rows[0].count_label.as_deref(), Some("1 fact"));
        assert_eq!(rows[1].count_label.as_deref(), Some("3 facts"));
        assert_eq!(rows[1].badge.as_ref().unwrap().0, "Person");
    }

    #[test]
    fn chips_split_pages_by_type_and_dates_read_today_yesterday_or_day_and_month() {
        let page = |id: &str, kind: &str| MemoryPage { id: id.into(), kind: kind.into(), name: id.into(), ..Default::default() };
        let rows = memory_rows(&[page("me", "me"), page("sam", "person"), page("lh", "project"), page("acme", "org")], now());
        let ids = |f| memory_filter(&rows, f).into_iter().map(|r| r.id).collect::<Vec<_>>();
        assert_eq!(ids(MemoryFilter::All).len(), 4);
        assert_eq!(ids(MemoryFilter::People), ["me", "sam"]);
        assert_eq!(ids(MemoryFilter::Projects), ["lh"]);
        assert_eq!(ids(MemoryFilter::Organizations), ["acme"]);
        assert!(ids(MemoryFilter::Tools).is_empty());
        let at = |iso: &str| memory_date(iso, now(), 0).unwrap();
        assert_eq!(at("2026-12-13T01:00:00Z"), "Today");
        assert_eq!(at("2026-12-12T23:00:00Z"), "Yesterday");
        assert_eq!(at("2026-12-10T09:00:00Z"), "10. Dec");
    }

    #[test]
    fn a_meeting_opens_only_when_it_has_a_transcript_and_shows_when_it_records() {
        let meetings = vec![
            Meeting { id: "m1".into(), date: "2026-12-13T11:00:00Z".into(), preview: "Planning".into(), has_transcript: true, ..Default::default() },
            Meeting { id: "m2".into(), preview: "".into(), active: true, ..Default::default() },
        ];
        let rows = meeting_rows(&meetings, now());
        assert_eq!(rows[0].title, "Planning");
        assert_eq!(rows[0].action, Some(RowAction::OpenText));
        assert_eq!(rows[0].when.as_deref(), Some("1 hr. ago"));
        assert_eq!(rows[1].title, "Meeting");
        assert_eq!(rows[1].action, None);
        assert_eq!(rows[1].badge, Some(("Recording".into(), Tone::Bad)));
    }

    #[test]
    fn search_keeps_a_heading_only_with_a_matching_row_under_it() {
        let brief = Today {
            lines: vec![],
            sections: vec![
                TodaySection { title: "Needs you".into(), items: vec![TodayItem { id: "1".into(), title: "Review PR".into(), subtitle: None, symbol: None }] },
                TodaySection { title: "Later".into(), items: vec![TodayItem { id: "2".into(), title: "Plan Q1".into(), subtitle: None, symbol: None }] },
            ],
        };
        let rows = search(&today_rows(&brief), "plan");
        let titles: Vec<_> = rows.iter().map(|r| r.title.as_str()).collect();
        assert_eq!(titles, ["Later", "Plan Q1"]);
        assert_eq!(search(&today_rows(&brief), "  ").len(), 4);
    }

    struct Down;
    impl BrowseApi for Down {
        fn alerts(&self) -> Result<Vec<Alert>, ClientError> { Err(ClientError::Transport("down".into())) }
        fn agents(&self) -> Result<Vec<AgentSession>, ClientError> { Ok(vec![]) }
        fn today(&self) -> Result<Today, ClientError> { Ok(Today::default()) }
        fn memory(&self) -> Result<Vec<MemoryPage>, ClientError> { Ok(vec![]) }
        fn meetings(&self) -> Result<Vec<Meeting>, ClientError> { Ok(vec![]) }
        fn dismiss_alert(&self, _: &str) -> Result<(), ClientError> { Ok(()) }
        fn meeting_transcript(&self, _: &str) -> Result<String, ClientError> { Ok(String::new()) }
    }

    #[test]
    fn a_failed_read_becomes_the_error_text_and_an_empty_list_is_not_an_error() {
        assert!(load(&Down, Kind::Alerts, 0).unwrap_err().contains("down"));
        assert_eq!(load(&Down, Kind::Agents, 0), Ok(vec![]));
    }

    #[test]
    fn the_wire_bodies_parse_with_missing_optional_fields() {
        let alerts: AlertList = serde_json::from_str(r#"{"alerts":[{"id":"a","title":"t","date":"2026-12-13T11:00:00Z","can_ask":true}]}"#).unwrap();
        assert_eq!(alerts.alerts[0].subtitle, "");
        let agents: AgentList = serde_json::from_str(r#"{"agents":[{"id":"s","status":"running","workspace":"/a/b","updated":"2026-12-13T11:00:00Z","edited_files":[]}]}"#).unwrap();
        assert_eq!(agents.agents[0].workspace, "/a/b");
        let memory: MemoryList = serde_json::from_str(r#"{"pages":[{"id":"p","type":"person","type_label":"Person","name":"Sam","summary":"","fact_count":2}],"total":1}"#).unwrap();
        assert_eq!(memory.pages[0].fact_count, 2);
    }
}
