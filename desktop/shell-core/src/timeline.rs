//! The Timeline: the Mac's journal of one entry per day. The host lists the days without text (`GET /v1/journal/days`) and sends
//! one entry with its Markdown body (`GET /v1/journal/:day`). This module turns them into cards, the open day and the chat message
//! of "Summarise". No GUI code, so a test can drive it.

use serde::Deserialize;

use crate::client::{host_message, Client};
use crate::transcript::{self, Block, Span, Style};

#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct App {
    #[serde(default)]
    pub bundle_id: String,
    #[serde(default)]
    pub name: String,
}

/// Time spent on one project or app. `label` is the host's text, such as "3 h 10 m".
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct Time {
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub minutes: i64,
    #[serde(default)]
    pub label: String,
}

/// One day's entry. The list leaves `body` empty, and the day route fills it.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct Day {
    pub day: String,
    #[serde(default)]
    pub finalized: bool,
    /// ISO time of the last write.
    #[serde(default)]
    pub updated: String,
    #[serde(default)]
    pub screen_recorded: bool,
    #[serde(default)]
    pub top_apps: Vec<App>,
    #[serde(default)]
    pub times: Vec<Time>,
    #[serde(default)]
    pub body: String,
    /// The first bullets of the entry, as Markdown, which the list sends in place of the body.
    #[serde(default)]
    pub preview: Vec<String>,
    /// How many bullets come after the preview.
    #[serde(default)]
    pub more: usize,
}

#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
pub struct DayList {
    /// The journal setting. A host that never opened a journal answers false with no days.
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub days: Vec<Day>,
}

// Calendar arithmetic on `yyyy-MM-dd` keys, with no time zone: the host names days in its own local calendar.

/// Days since 1970-01-01 for a civil date.
fn days_from_civil(y: i64, m: i64, d: i64) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

fn civil_from_days(days: i64) -> (i64, i64, i64) {
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    (yoe + era * 400 + i64::from(m <= 2), m, d)
}

/// The day number of a `yyyy-MM-dd` key. None for text that is not a real date.
fn day_number(key: &str) -> Option<i64> {
    let parts: Vec<&str> = key.split('-').collect();
    if key.len() != 10 || parts.len() != 3 {
        return None;
    }
    let (y, m, d): (i64, i64, i64) = (parts[0].parse().ok()?, parts[1].parse().ok()?, parts[2].parse().ok()?);
    let n = days_from_civil(y, m, d);
    (civil_from_days(n) == (y, m, d)).then_some(n)
}

/// The key `delta` days after `key`, or None when `key` is not a date.
pub fn shift_day(key: &str, delta: i64) -> Option<String> {
    day_number(key).map(|n| key_of(n + delta))
}

fn key_of(days: i64) -> String {
    let (y, m, d) = civil_from_days(days);
    format!("{y:04}-{m:02}-{d:02}")
}

/// The key of the local day `epoch_secs` falls on, in the zone `offset_secs` east of UTC.
pub fn day_key(epoch_secs: i64, offset_secs: i32) -> String {
    key_of((epoch_secs + i64::from(offset_secs)).div_euclid(86_400))
}

const WEEKDAYS: [&str; 7] = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
const MONTHS: [&str; 12] = [
    "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December",
];

/// "Thursday" for `2026-12-03`. The key itself when it is not a date.
pub fn weekday(key: &str) -> String {
    match day_number(key) {
        Some(n) => WEEKDAYS[(n + 4).rem_euclid(7) as usize].to_string(),
        None => key.to_string(),
    }
}

/// "December 3" for `2026-12-03`.
pub fn month_day(key: &str) -> String {
    match day_number(key) {
        Some(n) => {
            let (_, m, d) = civil_from_days(n);
            format!("{} {d}", MONTHS[(m - 1) as usize])
        }
        None => key.to_string(),
    }
}

/// "Thursday, December 3", the Mac's `JournalDay.title`.
pub fn day_title(key: &str) -> String {
    if day_number(key).is_none() {
        return key.to_string();
    }
    format!("{}, {}", weekday(key), month_day(key))
}

/// One card of the list.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Card {
    pub day: String,
    /// "Thursday".
    pub weekday: String,
    /// "December 3".
    pub date: String,
    /// Today's entry, which the next hour may change.
    pub live: bool,
    pub finalized: bool,
    pub apps: Vec<String>,
    /// The bundle ids of `apps`, in the same order.
    pub app_ids: Vec<String>,
    /// "ironpet 2 h 10 m · Mail 40 m", the three longest.
    pub time_spent: String,
    /// The preview bullets, each as pieces of text, where a piece is a link when the flag is set.
    pub bullets: Vec<Vec<(String, bool)>>,
    pub more: usize,
}

/// A Markdown line as pieces: the text, and the label of each `[label](url)` flagged as a link.
pub fn link_pieces(line: &str) -> Vec<(String, bool)> {
    let mut out = Vec::new();
    let mut rest = line;
    while let Some(open) = rest.find('[') {
        let after = &rest[open + 1..];
        let found = after.find("](").and_then(|close| {
            let tail = &after[close + 2..];
            let end = tail.find(')')?;
            (!after[..close].contains(['\n', '[', ']'])).then_some((close, close + 2 + end + 1))
        });
        match found {
            Some((close, used)) => {
                if open > 0 {
                    out.push((rest[..open].to_string(), false));
                }
                out.push((after[..close].to_string(), true));
                rest = &after[used..];
            }
            None => {
                out.push((rest[..=open].to_string(), false));
                rest = after;
            }
        }
    }
    if !rest.is_empty() {
        out.push((rest.to_string(), false));
    }
    out
}

/// The apps a card names, as the Mac's `JournalBuilder.maxTopApps` limits its icons.
const MAX_APPS: usize = 5;

pub fn card(day: &Day, today: &str) -> Card {
    let mut times: Vec<&Time> = day.times.iter().collect();
    times.sort_by_key(|t| std::cmp::Reverse(t.minutes));
    Card {
        day: day.day.clone(),
        weekday: weekday(&day.day),
        date: month_day(&day.day),
        live: day.day == today && !day.finalized,
        finalized: day.finalized,
        apps: day.top_apps.iter().take(MAX_APPS).map(|a| a.name.clone()).collect(),
        app_ids: day.top_apps.iter().take(MAX_APPS).map(|a| a.bundle_id.clone()).collect(),
        time_spent: times.iter().take(3).map(|t| time_text(t)).collect::<Vec<_>>().join(" \u{b7} "),
        bullets: day.preview.iter().map(|l| link_pieces(l)).collect(),
        more: day.more,
    }
}

fn time_text(t: &Time) -> String {
    let label = if t.label.is_empty() { format_minutes(t.minutes) } else { t.label.clone() };
    format!("{} {label}", t.name)
}

/// "3 h 10 m", "45 m", as the Mac words a duration.
pub fn format_minutes(minutes: i64) -> String {
    if minutes >= 60 {
        if minutes % 60 == 0 {
            format!("{} h", minutes / 60)
        } else {
            format!("{} h {} m", minutes / 60, minutes % 60)
        }
    } else {
        format!("{minutes} m")
    }
}

/// A link of an entry.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Link {
    pub title: String,
    pub url: String,
    pub host: String,
}

/// The http(s) links of a body, once each, in order of first appearance.
pub fn links(body: &str) -> Vec<Link> {
    let mut found: Vec<Link> = Vec::new();
    let mut rest = body;
    while let Some(open) = rest.find('[') {
        let after = &rest[open + 1..];
        let Some(close) = after.find("](") else { break };
        let label = &after[..close];
        let tail = &after[close + 2..];
        let Some(end) = tail.find(')') else { break };
        let url = &tail[..end];
        let valid = !label.is_empty() && !label.contains(['\n', '[', ']']) && !url.contains(char::is_whitespace);
        let host = url
            .strip_prefix("https://")
            .or_else(|| url.strip_prefix("http://"))
            .map(|r| r.split(['/', '?', '#']).next().unwrap_or(""))
            .filter(|h| !h.is_empty());
        if let (true, Some(host)) = (valid, host) {
            if !found.iter().any(|l| l.url == url) {
                found.push(Link { title: label.to_string(), url: url.to_string(), host: host.to_string() });
            }
            rest = &tail[end + 1..];
        } else {
            rest = &rest[open + 1..];
        }
    }
    found
}

const LINK_OPEN: char = '\u{E000}';
const LINK_CLOSE: char = '\u{E001}';

/// `[label](url)` replaced by its label between two private markers, so Markdown parsing leaves it whole.
fn mark_links(body: &str) -> String {
    let mut out = String::with_capacity(body.len());
    let mut rest = body;
    while let Some(open) = rest.find('[') {
        let after = &rest[open + 1..];
        let link = after.find("](").and_then(|close| {
            let label = &after[..close];
            let tail = &after[close + 2..];
            let end = tail.find(')')?;
            (!label.contains(['\n', '[', ']']) && !tail[..end].contains(char::is_whitespace)).then_some((label, close + 2 + end + 1))
        });
        match link {
            Some((label, used)) => {
                out.push_str(&rest[..open]);
                out.push(LINK_OPEN);
                out.push_str(label);
                out.push(LINK_CLOSE);
                rest = &after[used..];
            }
            None => {
                out.push_str(&rest[..=open]);
                rest = after;
            }
        }
    }
    out.push_str(rest);
    out
}

/// Cuts each span at the link markers and gives what lies between them the link look.
fn split_links(spans: Vec<Span>) -> Vec<Span> {
    let mut out = Vec::new();
    for span in spans {
        let mut inside = false;
        let mut current = String::new();
        for c in span.text.chars() {
            if c == LINK_OPEN || c == LINK_CLOSE {
                if !current.is_empty() {
                    out.push(Span { text: std::mem::take(&mut current), style: if inside { Style::Link } else { span.style } });
                }
                inside = c == LINK_OPEN;
            } else {
                current.push(c);
            }
        }
        if !current.is_empty() {
            out.push(Span { text: current, style: if inside { Style::Link } else { span.style } });
        }
    }
    out
}

/// The body as the day view draws it. A line that is all bold is a section name, as on the Mac. Bullets and `#` headings are the
/// chat's Markdown. A link shows as its label with the link look.
pub fn entry_blocks(body: &str) -> Vec<Block> {
    transcript::markdown(&mark_links(body))
        .into_iter()
        .map(|block| match block {
            Block::Paragraph(spans) if spans.len() == 1 && spans[0].style == Style::Bold => Block::Heading(spans),
            Block::Paragraph(spans) => Block::Paragraph(split_links(spans)),
            Block::Bullet(spans) => Block::Bullet(split_links(spans)),
            other => other,
        })
        .collect()
}

/// The open day, ready to draw.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Detail {
    pub day: String,
    /// "Thursday, December 3".
    pub title: String,
    pub blocks: Vec<Block>,
    /// "ironpet 2 h 10 m" for each project, in the host's order.
    pub times: Vec<String>,
    pub links: Vec<Link>,
    pub apps: Vec<String>,
    /// "Finished", or when the entry was last written and that today's is rewritten every hour.
    pub footer: String,
}

pub fn detail(day: &Day, offset_secs: i32) -> Detail {
    let footer = if day.finalized {
        "Finished".to_string()
    } else {
        match transcript::clock(&day.updated, offset_secs) {
            Some(clock) => format!("Updated {clock}, and rewritten every hour today"),
            None => "Rewritten every hour today".to_string(),
        }
    };
    Detail {
        day: day.day.clone(),
        title: day_title(&day.day),
        blocks: entry_blocks(&day.body),
        times: day.times.iter().map(time_text).collect(),
        links: links(&day.body),
        apps: day.top_apps.iter().map(|a| a.name.clone()).collect(),
        footer,
    }
}

/// What "Summarise" covers. The week starts on Monday.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Range {
    Day(String),
    ThisWeek,
    LastWeek,
    ThisMonth,
    LastMonth,
}

impl Range {
    /// The menu of the list, and the menu of an open day with "This day" first.
    pub const LIST: [Range; 4] = [Range::ThisWeek, Range::LastWeek, Range::ThisMonth, Range::LastMonth];

    /// The menu item.
    pub fn menu_label(&self) -> &'static str {
        match self {
            Range::Day(_) => "This day",
            Range::ThisWeek => "This week",
            Range::LastWeek => "Last week",
            Range::ThisMonth => "This month",
            Range::LastMonth => "Last month",
        }
    }

    /// The words inside the chat message.
    pub fn label(&self) -> String {
        match self {
            Range::Day(key) => day_title(key),
            Range::ThisWeek => "this week".into(),
            Range::LastWeek => "last week".into(),
            Range::ThisMonth => "this month".into(),
            Range::LastMonth => "last month".into(),
        }
    }

    /// The first and last day key, both included.
    pub fn keys(&self, today: &str) -> Option<(String, String)> {
        if let Range::Day(key) = self {
            return Some((key.clone(), key.clone()));
        }
        let now = day_number(today)?;
        let monday = now - (now + 3).rem_euclid(7);
        let (y, m, _) = civil_from_days(now);
        let first_of_month = days_from_civil(y, m, 1);
        Some(match self {
            Range::Day(_) => unreachable!("returned above"),
            Range::ThisWeek => (key_of(monday), today.to_string()),
            Range::LastWeek => (key_of(monday - 7), key_of(monday - 1)),
            Range::ThisMonth => (key_of(first_of_month), today.to_string()),
            Range::LastMonth => {
                let (py, pm) = if m == 1 { (y - 1, 12) } else { (y, m - 1) };
                (key_of(days_from_civil(py, pm, 1)), key_of(first_of_month - 1))
            }
        })
    }
}

/// The most days one "Summarise" reads, so a month is a few requests.
pub const MAX_SUMMARY_DAYS: usize = 31;

/// The listed days that fall in the range, oldest first.
pub fn days_in_range(days: &[Day], range: &Range, today: &str) -> Vec<String> {
    let Some((first, last)) = range.keys(today) else { return vec![] };
    let mut keys: Vec<String> = days
        .iter()
        .map(|d| d.day.clone())
        .filter(|d| *d >= first && *d <= last)
        .collect();
    keys.sort();
    keys.truncate(MAX_SUMMARY_DAYS);
    keys
}

/// The chat message for "Summarise": the Mac's request text and each day's entry, oldest first.
pub fn summary_request(range: &Range, entries: &[Day]) -> String {
    let mut parts = vec![
        format!(
            "Summarise {} for me in five lines or fewer: what I worked on, what got done and what is still open. \
             Use only the journal entries below and say so when they leave something out.",
            range.label()
        ),
        String::new(),
    ];
    for entry in entries {
        parts.push(format!("## {}", day_title(&entry.day)));
        parts.push(entry.body.clone());
        parts.push(String::new());
    }
    parts.join("\n")
}

/// Reads the entries of the days a range covers. A day that cannot be read ends the call with the host's reason.
pub fn read_range(client: &Client, days: &[Day], range: &Range, today: &str) -> Result<Option<String>, String> {
    let keys = days_in_range(days, range, today);
    if keys.is_empty() {
        return Ok(None);
    }
    let entries: Result<Vec<Day>, String> = keys
        .iter()
        .map(|key| client.journal_day(key).map_err(|e| host_message(&e)))
        .collect();
    Ok(Some(summary_request(range, &entries?)))
}

/// What the page says in place of the list.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Empty {
    pub title: &'static str,
    pub detail: String,
}

/// The empty state for a list, or None when it has days.
pub fn empty_state(list: &DayList, pet: &str) -> Option<Empty> {
    if !list.days.is_empty() {
        return None;
    }
    Some(if list.enabled {
        Empty { title: "No days yet", detail: format!("{} writes today's entry after your first hour of activity.", crate::background::sentence_name(pet)) }
    } else {
        Empty { title: "The journal is off", detail: "Turn it on in Settings, under Screen.".into() }
    })
}

/// The Timeline page's state: the list, and the entry that is open.
#[derive(Debug, Clone, Default)]
pub struct TimelineModel {
    /// None until the first read ends.
    list: Option<Result<DayList, String>>,
    /// The day that is open and its entry, once read.
    open: Option<(String, Option<Result<Day, String>>)>,
    /// Said above the list: a summary that found no entries, or that failed.
    pub notice: Option<String>,
    /// A summary is being read.
    pub summarising: bool,
}

impl TimelineModel {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn with_list(list: DayList) -> Self {
        Self { list: Some(Ok(list)), ..Self::default() }
    }

    pub fn apply_list(&mut self, list: Result<DayList, String>) {
        self.list = Some(list);
    }

    pub fn loaded(&self) -> bool {
        self.list.is_some()
    }

    pub fn error(&self) -> Option<&str> {
        match &self.list {
            Some(Err(e)) => Some(e),
            _ => None,
        }
    }

    pub fn days(&self) -> &[Day] {
        match &self.list {
            Some(Ok(list)) => &list.days,
            _ => &[],
        }
    }

    pub fn cards(&self, today: &str) -> Vec<Card> {
        self.days().iter().map(|d| card(d, today)).collect()
    }

    pub fn empty(&self, pet: &str) -> Option<Empty> {
        match &self.list {
            Some(Ok(list)) => empty_state(list, pet),
            _ => None,
        }
    }

    pub fn open(&mut self, day: &str) {
        self.notice = None;
        self.open = Some((day.to_string(), None));
    }

    pub fn open_day(&self) -> Option<&str> {
        self.open.as_ref().map(|(day, _)| day.as_str())
    }

    /// The entry of the day that is open. An answer for a day that was closed or replaced meanwhile is dropped.
    pub fn apply_entry(&mut self, day: &str, entry: Result<Day, String>) {
        if let Some((open, slot)) = &mut self.open {
            if open == day {
                *slot = Some(entry);
            }
        }
    }

    pub fn close(&mut self) {
        self.open = None;
        self.notice = None;
    }

    /// The open day: its title with the entry, the reason it could not be read, or None while it loads.
    pub fn detail(&self, offset_secs: i32) -> Option<(String, Result<Detail, String>)> {
        let (day, slot) = self.open.as_ref()?;
        let entry = match slot {
            Some(Ok(entry)) => Ok(detail(entry, offset_secs)),
            Some(Err(e)) => Err(e.clone()),
            None => Err("Loading".to_string()),
        };
        Some((day_title(day), entry))
    }

    pub fn loading_detail(&self) -> bool {
        matches!(&self.open, Some((_, None)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::fake::serve;

    fn day(key: &str, finalized: bool) -> Day {
        Day { day: key.into(), finalized, updated: "2026-12-03T17:30:00Z".into(), ..Day::default() }
    }

    #[test]
    fn a_body_link_becomes_a_link_span() {
        let blocks = entry_blocks("- Filed [#628](https://x/628) today");
        assert_eq!(
            blocks,
            vec![Block::Bullet(vec![
                Span { text: "Filed ".into(), style: Style::Plain },
                Span { text: "#628".into(), style: Style::Link },
                Span { text: " today".into(), style: Style::Plain },
            ])]
        );
    }

    #[test]
    fn a_preview_line_splits_into_text_and_links() {
        assert_eq!(
            link_pieces("Filed [#628](https://x/628) and [#629](https://x/629); done"),
            vec![
                ("Filed ".to_string(), false),
                ("#628".to_string(), true),
                (" and ".to_string(), false),
                ("#629".to_string(), true),
                ("; done".to_string(), false)
            ]
        );
        assert_eq!(link_pieces("a [b c"), vec![("a [".to_string(), false), ("b c".to_string(), false)]);
    }

    #[test]
    fn titles_name_the_weekday_and_the_month() {
        assert_eq!(day_title("2026-12-03"), "Thursday, December 3");
        assert_eq!(weekday("2026-12-13"), "Sunday");
        assert_eq!(month_day("2027-01-01"), "January 1");
        assert_eq!(weekday("2024-02-29"), "Thursday");
        assert_eq!(day_title("yesterday"), "yesterday");
        assert_eq!(day_title("2026-02-30"), "2026-02-30");
    }

    #[test]
    fn a_day_moves_across_month_and_year_ends() {
        assert_eq!(shift_day("2026-12-31", 1).as_deref(), Some("2027-01-01"));
        assert_eq!(shift_day("2024-03-01", -1).as_deref(), Some("2024-02-29"));
        assert_eq!(shift_day("soon", 1), None);
    }

    #[test]
    fn a_local_day_follows_the_zone() {
        // 23:30 UTC on 12-13 is already 12-14 in Berlin and still 12-13 in New York.
        let utc = 1_797_204_600;
        assert_eq!(day_key(utc, 0), "2026-12-13");
        assert_eq!(day_key(utc, 3600), "2026-12-14");
        assert_eq!(day_key(utc, -5 * 3600), "2026-12-13");
    }

    #[test]
    fn the_list_parses_from_the_hosts_shape() {
        let list: DayList = serde_json::from_str(
            r#"{"enabled":true,"days":[{"day":"2026-12-13","finalized":false,"updated":"2026-12-13T11:00:00Z",
            "screen_recorded":true,"top_apps":[{"bundle_id":"com.apple.mail","name":"Mail"}],
            "times":[{"name":"ironpet","minutes":130,"label":"2 h 10 m"}]}]}"#,
        )
        .unwrap();
        assert!(list.enabled);
        assert_eq!(list.days[0].top_apps[0].name, "Mail");
        assert_eq!(list.days[0].times[0].label, "2 h 10 m");
        assert!(list.days[0].body.is_empty());
        // A host that never opened a journal.
        let off: DayList = serde_json::from_str(r#"{"enabled":false,"days":[]}"#).unwrap();
        assert_eq!(empty_state(&off, "Mochi").unwrap().title, "The journal is off");
    }

    #[test]
    fn a_card_is_live_only_for_today_before_it_is_finished() {
        let mut today = day("2026-12-13", false);
        today.top_apps = (0..7).map(|i| App { bundle_id: format!("b{i}"), name: format!("App{i}") }).collect();
        today.times = vec![
            Time { name: "Mail".into(), minutes: 40, label: "40 m".into() },
            Time { name: "ironpet".into(), minutes: 130, label: "2 h 10 m".into() },
        ];
        let live = card(&today, "2026-12-13");
        assert!(live.live && !live.finalized);
        assert_eq!((live.weekday.as_str(), live.date.as_str()), ("Sunday", "December 13"));
        assert_eq!(live.apps.len(), MAX_APPS);
        assert_eq!(live.time_spent, "ironpet 2 h 10 m \u{b7} Mail 40 m");
        // The same day finished, and an older day left open, are not live.
        today.finalized = true;
        assert!(!card(&today, "2026-12-13").live);
        assert!(!card(&day("2026-12-12", false), "2026-12-13").live);
    }

    #[test]
    fn the_empty_states_use_the_macs_words() {
        let off = DayList { enabled: false, days: vec![] };
        let none = DayList { enabled: true, days: vec![] };
        let full = DayList { enabled: true, days: vec![day("2026-12-13", false)] };
        assert_eq!(empty_state(&off, "Mochi").unwrap().detail, "Turn it on in Settings, under Screen.");
        assert_eq!(empty_state(&none, "Mochi").unwrap().title, "No days yet");
        assert_eq!(empty_state(&none, "Mochi").unwrap().detail, "Mochi writes today's entry after your first hour of activity.");
        assert_eq!(empty_state(&none, "your pet").unwrap().detail, "Your pet writes today's entry after your first hour of activity.");
        assert!(empty_state(&full, "Mochi").is_none());
    }

    #[test]
    fn an_entry_reads_as_headings_bullets_and_text() {
        let body = "**Morning**\n- Fixed the [login test](https://github.com/irtazahashmi/ironpet/pull/1) and a **flaky** mock\n\n## Evening\nShort walk.";
        let blocks = entry_blocks(body);
        assert!(matches!(&blocks[0], Block::Heading(s) if s[0].text == "Morning"));
        match &blocks[1] {
            Block::Bullet(spans) => {
                let text: String = spans.iter().map(|s| s.text.as_str()).collect();
                assert_eq!(text, "Fixed the login test and a flaky mock");
            }
            other => panic!("{other:?}"),
        }
        assert!(matches!(&blocks[2], Block::Heading(s) if s[0].text == "Evening"));
        assert!(matches!(&blocks[3], Block::Paragraph(_)));
        // A bold word inside a sentence is not a heading.
        assert!(matches!(&entry_blocks("A **big** day")[0], Block::Paragraph(_)));
    }

    #[test]
    fn links_are_listed_once_with_their_host() {
        let body = "[PR](https://github.com/a/b/pull/1) and [again](https://github.com/a/b/pull/1), [docs](http://example.com/x?y=1), [local](/tmp/x), [broken](https://";
        let found = links(body);
        assert_eq!(found.len(), 2);
        assert_eq!((found[0].title.as_str(), found[0].host.as_str()), ("PR", "github.com"));
        assert_eq!(found[1].host, "example.com");
    }

    #[test]
    fn the_detail_says_whether_the_day_is_finished() {
        let mut entry = day("2026-12-03", true);
        entry.body = "- One".into();
        entry.times = vec![Time { name: "ironpet".into(), minutes: 45, label: "45 m".into() }];
        let done = detail(&entry, 0);
        assert_eq!(done.title, "Thursday, December 3");
        assert_eq!(done.footer, "Finished");
        assert_eq!(done.times, ["ironpet 45 m"]);
        entry.finalized = false;
        assert_eq!(detail(&entry, 3600).footer, "Updated 18:30, and rewritten every hour today");
    }

    #[test]
    fn ranges_cover_weeks_from_monday_and_whole_months() {
        // 2026-12-13 is a Sunday, so this week began on Monday the 7th.
        let today = "2026-12-13";
        assert_eq!(Range::ThisWeek.keys(today), Some(("2026-12-07".into(), "2026-12-13".into())));
        assert_eq!(Range::LastWeek.keys(today), Some(("2026-11-30".into(), "2026-12-06".into())));
        assert_eq!(Range::ThisMonth.keys(today), Some(("2026-12-01".into(), "2026-12-13".into())));
        assert_eq!(Range::LastMonth.keys(today), Some(("2026-11-01".into(), "2026-11-30".into())));
        // January looks back into the year before, and a leap February has its 29th.
        assert_eq!(Range::LastMonth.keys("2027-01-05"), Some(("2026-12-01".into(), "2026-12-31".into())));
        assert_eq!(Range::LastMonth.keys("2024-03-10"), Some(("2024-02-01".into(), "2024-02-29".into())));
        assert_eq!(Range::Day("2026-12-03".into()).keys(today), Some(("2026-12-03".into(), "2026-12-03".into())));
        assert_eq!(Range::ThisWeek.keys("nonsense"), None);
    }

    #[test]
    fn only_the_listed_days_in_range_are_read_oldest_first() {
        let days = vec![day("2026-12-12", true), day("2026-12-05", true), day("2026-12-09", true), day("2026-12-07", true)];
        assert_eq!(days_in_range(&days, &Range::ThisWeek, "2026-12-13"), ["2026-12-07", "2026-12-09", "2026-12-12"]);
        assert_eq!(days_in_range(&days, &Range::LastWeek, "2026-12-13"), ["2026-12-05"].map(String::from));
        assert!(days_in_range(&days, &Range::LastMonth, "2026-12-13").is_empty());
    }

    #[test]
    fn the_summary_asks_like_the_mac_and_lists_each_entry() {
        let mut a = day("2026-12-11", true);
        a.body = "- Fixed the login test".into();
        let mut b = day("2026-12-12", true);
        b.body = "- Wrote the RFC".into();
        let text = summary_request(&Range::ThisWeek, &[a, b]);
        assert!(text.starts_with("Summarise this week for me in five lines or fewer: what I worked on, what got done and what is still open. Use only the journal entries below and say so when they leave something out.\n\n## Friday, December 11\n- Fixed the login test\n\n## Saturday, December 12\n- Wrote the RFC\n"), "{text}");
        assert!(summary_request(&Range::Day("2026-12-03".into()), &[]).starts_with("Summarise Thursday, December 3 for me"));
    }

    #[test]
    fn the_model_keeps_the_list_and_drops_a_late_answer_for_a_closed_day() {
        let mut model = TimelineModel::new();
        assert!(!model.loaded() && model.cards("2026-12-13").is_empty());
        model.apply_list(Ok(DayList { enabled: true, days: vec![day("2026-12-13", false), day("2026-12-12", true)] }));
        assert_eq!(model.cards("2026-12-13").len(), 2);
        assert!(model.empty("Mochi").is_none());
        model.open("2026-12-12");
        assert!(model.loading_detail());
        model.apply_entry("2026-12-11", Ok(day("2026-12-11", true)));
        assert!(model.loading_detail());
        let mut entry = day("2026-12-12", true);
        entry.body = "- One".into();
        model.apply_entry("2026-12-12", Ok(entry));
        let (title, detail) = model.detail(0).unwrap();
        assert_eq!(title, "Saturday, December 12");
        assert_eq!(detail.unwrap().blocks.len(), 1);
        model.close();
        assert!(model.detail(0).is_none());
        model.apply_entry("2026-12-12", Err("late".into()));
        assert!(model.detail(0).is_none());
        model.apply_list(Err("Cannot reach the host".into()));
        assert_eq!(model.error(), Some("Cannot reach the host"));
    }

    #[test]
    fn the_client_reads_the_list_and_one_day() {
        let fake = serve(vec![
            (200, r#"{"enabled":true,"days":[{"day":"2026-12-03","finalized":true,"updated":"2026-12-03T18:00:00Z","screen_recorded":true,"top_apps":[],"times":[]}]}"#),
            (200, r#"{"day":"2026-12-03","finalized":true,"updated":"2026-12-03T18:00:00Z","screen_recorded":true,"top_apps":[],"times":[],"body":"- One"}"#),
            (404, r#"{"error":{"code":"not_found","message":"no journal entry for 2026-12-04"}}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        assert_eq!(client.journal_days().unwrap().days.len(), 1);
        assert_eq!(client.journal_day("2026-12-03").unwrap().body, "- One");
        let missing = client.journal_day("2026-12-04").unwrap_err();
        assert_eq!(host_message(&missing), "no journal entry for 2026-12-04");
        let seen = fake.seen.lock().unwrap();
        assert_eq!(seen[0].line, "GET /v1/journal/days HTTP/1.1");
        assert_eq!(seen[1].line, "GET /v1/journal/2026-12-03 HTTP/1.1");
    }

    #[test]
    fn a_range_with_no_entry_reads_nothing() {
        let client = Client::new("http://127.0.0.1:1", Some("t".into()));
        assert_eq!(read_range(&client, &[], &Range::ThisWeek, "2026-12-13"), Ok(None));
    }
}
