//! What the Inbox screen shows of the host's items: the groups, the filters, the search and the relative times. The Mac Inbox is the
//! reference. No GUI code, so a test can drive it.

use crate::models::Task;

/// How the list is grouped, as the Mac's "Group by" menu offers.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum GroupBy {
    #[default]
    Source,
    Date,
    None,
}

impl GroupBy {
    pub const ALL: [GroupBy; 3] = [Self::Source, Self::Date, Self::None];

    pub fn label(self) -> &'static str {
        match self {
            Self::Source => "By source",
            Self::Date => "By date",
            Self::None => "No grouping",
        }
    }
}

/// The choices in the Inbox header: grouping, a label to filter by, and the search text.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct InboxFilter {
    pub group_by: GroupBy,
    pub label: Option<String>,
    pub search: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Group {
    pub title: String,
    pub tasks: Vec<Task>,
}

/// The group an item sits under when grouping by source. The first source is the one that created the item.
pub fn source_title(task: &Task) -> &'static str {
    match task.sources.first().map(|s| s.kind.as_str()) {
        Some("automation") => "Watcher",
        Some("chat" | "telegram" | "cli" | "agent") => "Chat",
        Some("capture") => "Screen capture",
        Some("meeting") => "Meeting",
        Some("email") => "Email",
        Some("pr") => "Pull request",
        _ => "You",
    }
}

/// Source groups in the Mac's order. A title that is not listed sorts after them.
const SOURCE_ORDER: [&str; 5] = ["You", "Watcher", "Chat", "Screen capture", "Meeting"];

/// The page an Open button goes to: the item's own address, else the first source that has one. Only web addresses open.
pub fn open_url(task: &Task) -> Option<&str> {
    task.url
        .as_deref()
        .or_else(|| task.sources.iter().find_map(|s| s.url.as_deref()))
        .filter(|u| u.starts_with("https://") || u.starts_with("http://"))
}

/// Every label on any item, sorted, for the Labels menu.
pub fn all_labels(tasks: &[Task]) -> Vec<String> {
    let mut labels: Vec<String> = tasks.iter().flat_map(|t| t.labels.iter().cloned()).collect();
    labels.sort_by_key(|l| l.to_lowercase());
    labels.dedup_by(|a, b| a.eq_ignore_ascii_case(b));
    labels
}

fn matches(task: &Task, filter: &InboxFilter) -> bool {
    if let Some(label) = &filter.label {
        if !task.labels.iter().any(|l| l.eq_ignore_ascii_case(label)) {
            return false;
        }
    }
    let query = filter.search.trim().to_lowercase();
    query.is_empty()
        || task.title.to_lowercase().contains(&query)
        || task.notes.to_lowercase().contains(&query)
        || task.labels.iter().any(|l| l.to_lowercase().contains(&query))
}

/// The items that pass the label filter and the search, newest first when the host sent a time, otherwise in the host's order.
pub fn visible(tasks: &[Task], filter: &InboxFilter) -> Vec<Task> {
    let mut found: Vec<Task> = tasks.iter().filter(|t| matches(t, filter)).cloned().collect();
    found.sort_by_key(|t| std::cmp::Reverse(t.created.as_deref().and_then(epoch)));
    found
}

/// The visible items in groups. `now` is seconds since 1970. Empty groups are left out.
pub fn groups(tasks: &[Task], filter: &InboxFilter, now: i64) -> Vec<Group> {
    let items = visible(tasks, filter);
    let titled: Vec<(String, Task)> = match filter.group_by {
        GroupBy::None => return vec![Group { title: String::new(), tasks: items }].into_iter().filter(|g| !g.tasks.is_empty()).collect(),
        GroupBy::Source => items.into_iter().map(|t| (source_title(&t).to_string(), t)).collect(),
        GroupBy::Date => items
            .into_iter()
            .map(|t| (date_title(t.created.as_deref().and_then(epoch), now).to_string(), t))
            .collect(),
    };
    let order: &[&str] = match filter.group_by {
        GroupBy::Source => &SOURCE_ORDER,
        _ => &["Today", "Yesterday", "This week", "Earlier"],
    };
    let mut groups: Vec<Group> = Vec::new();
    for (title, task) in titled {
        match groups.iter_mut().find(|g| g.title == title) {
            Some(group) => group.tasks.push(task),
            None => groups.push(Group { title, tasks: vec![task] }),
        }
    }
    groups.sort_by_key(|g| order.iter().position(|t| *t == g.title).unwrap_or(order.len()));
    groups
}

fn date_title(created: Option<i64>, now: i64) -> &'static str {
    let Some(at) = created else { return "Earlier" };
    let age_days = (now - at).max(0) / 86_400;
    match age_days {
        0 => "Today",
        1 => "Yesterday",
        2..=6 => "This week",
        _ => "Earlier",
    }
}

/// "2 min. ago", "1 hr. ago", "1 day ago", "1 wk. ago", as the Mac writes them. Under a minute is "just now".
pub fn ago(created: &str, now: i64) -> Option<String> {
    let seconds = (now - epoch(created)?).max(0);
    let (n, unit) = match seconds {
        0..=59 => return Some("just now".into()),
        60..=3599 => (seconds / 60, "min."),
        3600..=86_399 => (seconds / 3600, "hr."),
        86_400..=604_799 => (seconds / 86_400, "day"),
        604_800..=4_838_399 => (seconds / 604_800, "wk."),
        _ => (seconds / 2_592_000, "mo."),
    };
    let unit = if unit == "day" && n != 1 { "days" } else { unit };
    Some(format!("{n} {unit} ago"))
}

/// "in 44 min.", "in 2 hr.", "in 3 days", as the Mac words a next run. A time that has come is "in 0 sec.".
pub fn until(time: &str, now: i64) -> Option<String> {
    let seconds = (epoch(time)? - now).max(0);
    let (n, unit) = match seconds {
        0..=59 => (seconds, "sec."),
        60..=3599 => (seconds / 60, "min."),
        3600..=86_399 => (seconds / 3600, "hr."),
        _ => (seconds / 86_400, if seconds / 86_400 == 1 { "day" } else { "days" }),
    };
    Some(format!("in {n} {unit}"))
}

/// "14. Dec 2026 at 9:39:44" for an ISO time, as the Mac writes a log entry's time, in the zone `offset_secs` east of UTC names.
/// The seconds are left out when `seconds` is false.
pub fn long_time(iso: &str, offset_secs: i32, seconds: bool) -> String {
    const MONTHS: [&str; 12] = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
    let Some(at) = epoch(iso) else { return iso.to_string() };
    let key = crate::timeline::day_key(at, offset_secs);
    let mut parts = key.split('-');
    let (Some(y), Some(m), Some(d)) = (parts.next(), parts.next(), parts.next()) else { return iso.to_string() };
    let month = m.parse::<usize>().ok().and_then(|m| MONTHS.get(m.wrapping_sub(1))).copied().unwrap_or("");
    let secs = (at + i64::from(offset_secs)).rem_euclid(86_400);
    let (h, min, sec) = (secs / 3600, secs % 3600 / 60, secs % 60);
    let clock = if seconds { format!("{h}:{min:02}:{sec:02}") } else { format!("{h}:{min:02}") };
    format!("{}. {month} {y} at {clock}", d.trim_start_matches('0'))
}

/// "14. Dec at 09:39:44": the time of a log list line, without the year.
pub fn list_time(iso: &str, offset_secs: i32) -> String {
    let long = long_time(iso, offset_secs, true);
    let Some((date, clock)) = long.split_once(" at ") else { return long };
    let date = date.rsplit_once(' ').map_or(date, |(day_month, _year)| day_month);
    let (h, rest) = clock.split_once(':').unwrap_or((clock, ""));
    format!("{date} at {:0>2}:{rest}", h)
}

/// Seconds since 1970 for an ISO 8601 time such as `2026-12-13T09:00:00Z` or `2026-12-13T09:00:00.5+01:00`.
pub fn epoch(iso: &str) -> Option<i64> {
    let (date, time) = iso.split_once('T')?;
    let mut d = date.split('-');
    let (y, m, day): (i64, i64, i64) = (d.next()?.parse().ok()?, d.next()?.parse().ok()?, d.next()?.parse().ok()?);
    let split = time.find(['Z', '+', '-']).unwrap_or(time.len());
    let (clock, zone) = time.split_at(split);
    let mut c = clock.split(':');
    let h: i64 = c.next()?.parse().ok()?;
    let min: i64 = c.next()?.parse().ok()?;
    let s: i64 = c.next().map(|s| s.split('.').next().unwrap_or("0")).unwrap_or("0").parse().ok()?;
    let offset = match zone {
        "" | "Z" => 0,
        z => {
            let sign = if z.starts_with('-') { -1 } else { 1 };
            let mut p = z[1..].split(':');
            let oh: i64 = p.next()?.parse().ok()?;
            let om: i64 = p.next().unwrap_or("0").parse().ok()?;
            sign * (oh * 3600 + om * 60)
        }
    };
    // Days from civil, the standard proleptic Gregorian count.
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    Some(days * 86_400 + h * 3600 + min * 60 + s - offset)
}

/// Seconds since 1970 now.
pub fn now() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    #[test]
    fn a_list_time_has_no_year_and_a_two_digit_hour() {
        assert_eq!(super::list_time("2026-12-14T09:39:44Z", 0), "14. Dec at 09:39:44");
        assert_eq!(super::list_time("2026-12-14T19:39:44Z", 0), "14. Dec at 19:39:44");
    }

    #[test]
    fn a_long_time_reads_as_the_mac_writes_it() {
        assert_eq!(super::long_time("2026-12-14T09:39:44Z", 0, true), "14. Dec 2026 at 9:39:44");
        assert_eq!(super::long_time("2026-12-14T09:38:05Z", 3600, false), "14. Dec 2026 at 10:38");
        assert_eq!(super::long_time("2026-11-02T23:30:00Z", 3600, false), "3. Nov 2026 at 0:30");
    }

    use super::*;
    use crate::models::TaskSourceRef;

    const NOW: &str = "2026-12-13T12:00:00Z";

    fn item(id: &str, title: &str, kind: &str, created: &str, labels: &[&str]) -> Task {
        Task {
            id: id.into(),
            title: title.into(),
            created: Some(created.into()),
            labels: labels.iter().map(|l| l.to_string()).collect(),
            sources: vec![TaskSourceRef { kind: kind.into(), ref_: String::new(), url: None, label: None }],
            ..Default::default()
        }
    }

    fn sample() -> Vec<Task> {
        vec![
            item("a", "Register the car", "user", "2026-12-13T11:58:00Z", &["car", "errands"]),
            item("b", "Reply to Sam", "automation", "2026-12-13T11:55:00Z", &[]),
            item("c", "Decide on the build", "chat", "2026-12-13T11:54:00Z", &[]),
            item("d", "Share the load test results", "meeting", "2026-12-13T11:45:00Z", &["work"]),
            item("e", "Ask Priya", "chat", "2026-12-12T11:00:00Z", &[]),
        ]
    }

    #[test]
    fn epoch_reads_utc_and_offsets() {
        assert_eq!(epoch("1970-01-01T00:00:00Z"), Some(0));
        assert_eq!(epoch("2026-12-13T12:00:00Z"), Some(1_797_163_200));
        assert_eq!(epoch("2026-12-13T13:00:00+01:00"), epoch(NOW));
        assert_eq!(epoch("2026-12-13T12:00:00.250Z"), epoch(NOW));
        assert_eq!(epoch("not a time"), None);
    }

    #[test]
    fn ago_uses_the_macs_words() {
        let now = epoch(NOW).unwrap();
        assert_eq!(ago("2026-12-13T11:59:30Z", now).as_deref(), Some("just now"));
        assert_eq!(ago("2026-12-13T11:58:00Z", now).as_deref(), Some("2 min. ago"));
        assert_eq!(ago("2026-12-13T11:00:00Z", now).as_deref(), Some("1 hr. ago"));
        assert_eq!(ago("2026-12-12T12:00:00Z", now).as_deref(), Some("1 day ago"));
        assert_eq!(ago("2026-12-10T12:00:00Z", now).as_deref(), Some("3 days ago"));
        assert_eq!(ago("2026-12-06T12:00:00Z", now).as_deref(), Some("1 wk. ago"));
        assert_eq!(ago("garbage", now), None);
    }

    #[test]
    fn until_counts_forward_and_stops_at_zero() {
        let now = epoch(NOW).unwrap();
        assert_eq!(until("2026-12-13T12:44:00Z", now).as_deref(), Some("in 44 min."));
        assert_eq!(until("2026-12-13T12:00:00Z", now).as_deref(), Some("in 0 sec."));
        assert_eq!(until("2026-12-13T11:00:00Z", now).as_deref(), Some("in 0 sec."));
        assert_eq!(until("2026-12-13T15:00:00Z", now).as_deref(), Some("in 3 hr."));
        assert_eq!(until("2026-12-15T12:00:00Z", now).as_deref(), Some("in 2 days"));
        assert_eq!(until("x", now), None);
    }

    #[test]
    fn source_groups_follow_the_macs_order_and_names() {
        let now = epoch(NOW).unwrap();
        let groups = groups(&sample(), &InboxFilter::default(), now);
        let titles: Vec<_> = groups.iter().map(|g| (g.title.as_str(), g.tasks.len())).collect();
        assert_eq!(titles, [("You", 1), ("Watcher", 1), ("Chat", 2), ("Meeting", 1)]);
    }

    #[test]
    fn date_groups_split_today_from_yesterday() {
        let now = epoch(NOW).unwrap();
        let filter = InboxFilter { group_by: GroupBy::Date, ..Default::default() };
        let titles: Vec<_> = groups(&sample(), &filter, now).iter().map(|g| (g.title.clone(), g.tasks.len())).collect();
        assert_eq!(titles, [("Today".to_string(), 4), ("Yesterday".to_string(), 1)]);
    }

    #[test]
    fn no_grouping_gives_one_untitled_group_and_none_when_empty() {
        let now = epoch(NOW).unwrap();
        let filter = InboxFilter { group_by: GroupBy::None, ..Default::default() };
        let all = groups(&sample(), &filter, now);
        assert_eq!(all.len(), 1);
        assert_eq!(all[0].title, "");
        assert_eq!(all[0].tasks.len(), 5);
        assert!(groups(&[], &filter, now).is_empty());
    }

    #[test]
    fn the_label_filter_and_the_search_narrow_the_list() {
        let tasks = sample();
        let by_label = InboxFilter { label: Some("CAR".into()), ..Default::default() };
        assert_eq!(visible(&tasks, &by_label).len(), 1);
        let by_text = InboxFilter { search: " sam ".into(), ..Default::default() };
        assert_eq!(visible(&tasks, &by_text)[0].id, "b");
        let by_label_text = InboxFilter { search: "work".into(), ..Default::default() };
        assert_eq!(visible(&tasks, &by_label_text)[0].id, "d");
        let both = InboxFilter { label: Some("car".into()), search: "sam".into(), ..Default::default() };
        assert!(visible(&tasks, &both).is_empty());
    }

    #[test]
    fn the_labels_menu_lists_each_label_once_in_order() {
        let mut tasks = sample();
        tasks.push(item("f", "x", "user", "2026-12-13T10:00:00Z", &["Work", "alpha"]));
        assert_eq!(all_labels(&tasks), ["alpha", "car", "errands", "work"]);
    }

    #[test]
    fn open_needs_a_web_address() {
        let mut t = sample().remove(0);
        assert_eq!(open_url(&t), None);
        t.sources[0].url = Some("file:///etc/passwd".into());
        assert_eq!(open_url(&t), None);
        t.sources[0].url = Some("https://example.com/pr/1".into());
        assert_eq!(open_url(&t), Some("https://example.com/pr/1"));
        t.url = Some("https://example.com/own".into());
        assert_eq!(open_url(&t), Some("https://example.com/own"));
    }
}
