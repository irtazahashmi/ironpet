//! What the Inbox screen shows of the host's items: the groups, the filters, the search and the relative times. The Mac Inbox is the
//! reference. No GUI code, so a test can drive it.

use crate::models::Task;

/// How the list is grouped, as the Mac's "Group by" menu offers.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum GroupBy {
    Source,
    /// The default until the person picks another grouping.
    #[default]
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

    /// The word kept in the desktop's own settings file.
    pub fn key(self) -> &'static str {
        match self {
            Self::Source => "source",
            Self::Date => "date",
            Self::None => "none",
        }
    }

    /// The grouping a saved word names. Nothing saved, or a word this version does not know, is By date.
    pub fn from_saved(saved: Option<&str>) -> Self {
        Self::ALL.into_iter().find(|g| Some(g.key()) == saved).unwrap_or_default()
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
const SOURCE_ORDER: [&str; 7] = ["You", "Watcher", "Chat", "Email", "Pull request", "Meeting", "Screen capture"];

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

/// The most labels one item has, as on the Mac (`InboxLabels.maxLabels`).
pub const MAX_LABELS: usize = 10;
/// The longest label, in characters, as on the Mac (`InboxLabels.maxLength`).
pub const MAX_LABEL_LEN: usize = 40;

/// A typed label on one line, trimmed and cut to `MAX_LABEL_LEN` characters.
pub fn clean_label(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ").chars().take(MAX_LABEL_LEN).collect::<String>().trim().to_string()
}

/// `labels` with `label` removed when it has it (in any case) and added when it has not. A full item (`MAX_LABELS`) does not take
/// another label.
pub fn toggle_label(labels: &[String], label: &str) -> Vec<String> {
    let label = clean_label(label);
    if labels.iter().any(|l| l.eq_ignore_ascii_case(&label)) {
        return labels.iter().filter(|l| !l.eq_ignore_ascii_case(&label)).cloned().collect();
    }
    let mut next = labels.to_vec();
    if !label.is_empty() && next.len() < MAX_LABELS {
        next.push(label);
    }
    next
}

/// The labels of `all` that contain what was typed, in any case. With nothing typed, every label.
pub fn label_choices(all: &[String], typed: &str) -> Vec<String> {
    let typed = clean_label(typed).to_lowercase();
    all.iter().filter(|l| typed.is_empty() || l.to_lowercase().contains(&typed)).cloned().collect()
}

/// The label "Create" makes for what was typed: `None` when nothing is typed or a label of that name exists already.
pub fn label_to_create(all: &[String], typed: &str) -> Option<String> {
    let label = clean_label(typed);
    (!label.is_empty() && !all.iter().any(|l| l.eq_ignore_ascii_case(&label))).then_some(label)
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

/// The due-date headings in the order the Mac shows them.
pub const DATE_ORDER: [&str; 6] = ["Overdue", "Today", "Tomorrow", "This week", "Later", "No due date"];

/// The visible items in groups. `now` is seconds since 1970 and `offset_secs` is the local zone east of UTC. Empty groups are left out.
pub fn groups(tasks: &[Task], filter: &InboxFilter, now: i64, offset_secs: i32) -> Vec<Group> {
    let items = visible(tasks, filter);
    let titled: Vec<(String, Task)> = match filter.group_by {
        GroupBy::None => return vec![Group { title: String::new(), tasks: items }].into_iter().filter(|g| !g.tasks.is_empty()).collect(),
        GroupBy::Source => items.into_iter().map(|t| (source_title(&t).to_string(), t)).collect(),
        GroupBy::Date => return date_groups(items, now, offset_secs),
    };
    let mut groups: Vec<Group> = Vec::new();
    for (title, task) in titled {
        match groups.iter_mut().find(|g| g.title == title) {
            Some(group) => group.tasks.push(task),
            None => groups.push(Group { title, tasks: vec![task] }),
        }
    }
    groups.sort_by_key(|g| SOURCE_ORDER.iter().position(|t| *t == g.title).unwrap_or(SOURCE_ORDER.len()));
    groups
}

/// The Mac's due-date buckets. The day an item is due decides: before today is Overdue, then Today, Tomorrow, This week up to the end
/// of the calendar week (weeks start on Monday), and Later. Inside a bucket the earliest due day comes first, then the newest added.
/// An item with no due date, or a due text that is not a `yyyy-MM-dd` date, is under No due date, newest first.
fn date_groups(items: Vec<Task>, now: i64, offset_secs: i32) -> Vec<Group> {
    let today = crate::timeline::day_key(now, offset_secs);
    let tomorrow = crate::timeline::shift_day(&today, 1).unwrap_or_else(|| today.clone());
    let into_week = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
        .iter()
        .position(|d| *d == crate::timeline::weekday(&today))
        .unwrap_or(0) as i64;
    let week_end = crate::timeline::shift_day(&today, 7 - into_week).unwrap_or_else(|| tomorrow.clone());
    let mut buckets: [Vec<(String, Task)>; 6] = Default::default();
    for task in items {
        let due = task.due.as_deref().map(str::trim).filter(|d| crate::timeline::shift_day(d, 0).as_deref() == Some(d));
        let (index, day) = match due {
            None => (5, String::new()),
            Some(d) if d < today.as_str() => (0, d.to_string()),
            Some(d) if d == today => (1, d.to_string()),
            Some(d) if d == tomorrow => (2, d.to_string()),
            Some(d) if d < week_end.as_str() => (3, d.to_string()),
            Some(d) => (4, d.to_string()),
        };
        buckets[index].push((day, task));
    }
    buckets
        .into_iter()
        .enumerate()
        .filter(|(_, b)| !b.is_empty())
        .map(|(i, mut b)| {
            // The items arrive newest first, and a stable sort by due day keeps that order inside a day.
            b.sort_by(|x, y| x.0.cmp(&y.0));
            Group { title: DATE_ORDER[i].to_string(), tasks: b.into_iter().map(|(_, t)| t).collect() }
        })
        .collect()
}

/// What a row of the list offers. The view makes each one a control that the keyboard reaches.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RowAction {
    /// The checkbox on an open item.
    Tick,
    /// The checkbox on an item ticked in this visit.
    Reopen,
    /// Opens the details panel beside the list.
    Details,
    /// The date button, which changes the due day without opening the details.
    ChangeDue,
    Remove,
    /// The Open button of an item that has a web address.
    Open,
}

/// The actions of a row, in the order the Tab key visits them. An item ticked in this visit can only be reopened or opened.
pub fn row_actions(task: &Task, ticked: bool) -> Vec<RowAction> {
    let mut actions = vec![if ticked { RowAction::Reopen } else { RowAction::Tick }, RowAction::Details];
    if open_url(task).is_some() {
        actions.push(RowAction::Open);
    }
    if !ticked {
        actions.extend([RowAction::ChangeDue, RowAction::Remove]);
    }
    actions
}

impl RowAction {
    /// The name a screen reader says for the control, and the hint under a pointer.
    pub fn name(self, title: &str) -> String {
        match self {
            Self::Tick => format!("Mark \"{title}\" done"),
            Self::Reopen => format!("Reopen \"{title}\""),
            Self::Details => format!("Details of \"{title}\""),
            Self::ChangeDue => format!("Change the due date of \"{title}\""),
            Self::Remove => format!("Remove \"{title}\" from the Inbox"),
            Self::Open => format!("Open the source of \"{title}\""),
        }
    }
}

/// The due text of a row and whether it shows in red. The same cases as the Swift `InboxDue` tests.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DueText {
    pub text: String,
    pub overdue: bool,
}

const SHORT_MONTHS: [&str; 12] = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

/// "12 Dec", with the year when `day` is in another year than `today`.
fn day_and_month(day: &str, today: &str) -> String {
    let mut parts = day.split('-');
    let (Some(y), Some(m), Some(d)) = (parts.next(), parts.next(), parts.next()) else { return day.to_string() };
    let month = m.parse::<usize>().ok().and_then(|m| SHORT_MONTHS.get(m.wrapping_sub(1))).copied().unwrap_or("");
    let date = format!("{} {month}", d.trim_start_matches('0'));
    if today.split('-').next() == Some(y) { date } else { format!("{date} {y}") }
}

/// What a row says about its due date. No due date, or a blank one, says nothing. Text that is not `yyyy-MM-dd` ("Friday") shows as
/// written and not in red. Before today is "Yesterday" for one day, otherwise day and month, in red. Then Today, Tomorrow, the short
/// weekday up to the end of the calendar week (weeks start on Monday), and later day and month.
pub fn due_text(due: Option<&str>, now: i64, offset_secs: i32) -> Option<DueText> {
    let due = due.map(str::trim).filter(|d| !d.is_empty())?;
    if !crate::tasks::is_day(due) {
        return Some(DueText { text: due.to_string(), overdue: false });
    }
    let today = crate::timeline::day_key(now, offset_secs);
    let tomorrow = crate::timeline::shift_day(&today, 1).unwrap_or_else(|| today.clone());
    let yesterday = crate::timeline::shift_day(&today, -1).unwrap_or_else(|| today.clone());
    let into_week = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
        .iter()
        .position(|d| *d == crate::timeline::weekday(&today))
        .unwrap_or(0) as i64;
    let week_end = crate::timeline::shift_day(&today, 7 - into_week).unwrap_or_else(|| tomorrow.clone());
    let (text, overdue) = if due < today.as_str() {
        (if due == yesterday { "Yesterday".to_string() } else { day_and_month(due, &today) }, true)
    } else if due == today {
        ("Today".to_string(), false)
    } else if due == tomorrow {
        ("Tomorrow".to_string(), false)
    } else if due < week_end.as_str() {
        (crate::timeline::weekday(due).chars().take(3).collect(), false)
    } else {
        (day_and_month(due, &today), false)
    };
    Some(DueText { text, overdue })
}

/// The name of where an item came from, as the row's second text says it. The person's own items are "Added by you". Another source
/// of a merged item follows: "Email and Chat".
pub fn source_text(task: &Task) -> String {
    let mut names: Vec<&str> = Vec::new();
    for source in &task.sources {
        let name = if source.kind == "user" || source.kind.is_empty() { "You" } else { source_name(&source.kind) };
        if !names.contains(&name) {
            names.push(name);
        }
    }
    if names.is_empty() {
        names.push("You");
    }
    let names: Vec<&str> = names.into_iter().map(|n| if n == "You" { "Added by you" } else { n }).collect();
    match names.split_last() {
        Some((last, rest)) if !rest.is_empty() => format!("{} and {last}", rest.join(", ")),
        _ => names.join(""),
    }
}

fn source_name(kind: &str) -> &'static str {
    match kind {
        "automation" => "Watcher",
        "chat" => "Chat",
        "telegram" => "Telegram",
        "cli" => "CLI",
        "agent" => "Agent",
        "capture" => "Screen capture",
        "meeting" => "Meeting",
        "email" => "Email",
        "pr" => "Pull request",
        _ => "You",
    }
}

/// The text after a row's title. By date and No grouping it names the source. By source it says when the item arrived: "3 min ago",
/// "Yesterday", "Last week". The due text stands apart at the right.
pub fn second_text(task: &Task, group_by: GroupBy, now: i64) -> String {
    match group_by {
        GroupBy::Source => task.created.as_deref().and_then(|c| arrived(c, now)).unwrap_or_default(),
        GroupBy::Date | GroupBy::None => source_text(task),
    }
}

/// When an item arrived, for By source: "just now", "3 min ago", "2 hr. ago", "Yesterday", "3 days ago", "Last week", then the
/// existing "N wk. ago" and "N mo. ago".
pub fn arrived(created: &str, now: i64) -> Option<String> {
    let seconds = (now - epoch(created)?).max(0);
    Some(match seconds {
        86_400..=172_799 => "Yesterday".to_string(),
        604_800..=1_209_599 => "Last week".to_string(),
        _ => ago(created, now)?.replace("min.", "min").replace("hr.", "hr"),
    })
}

/// "14:38": the time of day of an ISO time in the zone `offset_secs` east of UTC, as Resolved today lists it.
pub fn clock(iso: &str, offset_secs: i32) -> Option<String> {
    let secs = (epoch(iso)? + i64::from(offset_secs)).rem_euclid(86_400);
    Some(format!("{:02}:{:02}", secs / 3600, secs % 3600 / 60))
}

/// The second text of a Resolved today row: why it is done, otherwise who ticked it.
pub fn resolved_text(item: &crate::models::ResolvedItem) -> String {
    let reason = item.reason.trim();
    if !reason.is_empty() {
        reason.to_string()
    } else if item.resolved_by == "user" || item.resolved_by.is_empty() {
        "Marked done by you".to_string()
    } else {
        format!("Done by {}", item.resolved_by)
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
            let digits = &z[1..];
            // `+01:00`, `+0100` and `+01` are all ISO 8601 offsets.
            let (hours, minutes) = match digits.split_once(':') {
                Some((h, m)) => (h, m),
                None if digits.len() == 4 && digits.is_ascii() => digits.split_at(2),
                None => (digits, "0"),
            };
            let oh: i64 = hours.parse().ok()?;
            let om: i64 = minutes.parse().ok()?;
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
    fn toggling_a_label_adds_or_removes_it_in_any_case_and_stops_at_ten() {
        let l = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(super::toggle_label(&l(&["work"]), "finance"), l(&["work", "finance"]));
        assert_eq!(super::toggle_label(&l(&["work", "finance"]), "WORK"), l(&["finance"]));
        let full: Vec<String> = (0..10).map(|i| format!("l{i}")).collect();
        assert_eq!(super::toggle_label(&full, "more"), full, "a full item takes no more");
        assert_eq!(super::toggle_label(&l(&[]), &"x".repeat(60))[0].chars().count(), 40);
    }

    #[test]
    fn the_picker_filters_by_what_is_typed_and_offers_create_only_for_a_new_name() {
        let all: Vec<String> = ["Finance", "work", "home"].iter().map(|s| s.to_string()).collect();
        assert_eq!(super::label_choices(&all, ""), all);
        assert_eq!(super::label_choices(&all, " FIN "), vec!["Finance".to_string()]);
        assert!(super::label_choices(&all, "zzz").is_empty());
        assert_eq!(super::label_to_create(&all, "zzz  q"), Some("zzz q".to_string()));
        assert_eq!(super::label_to_create(&all, "FINANCE"), None, "it exists in another case");
        assert_eq!(super::label_to_create(&all, "  "), None);
    }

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
        let filter = InboxFilter { group_by: GroupBy::Source, ..Default::default() };
        let groups = groups(&sample(), &filter, now, 0);
        let titles: Vec<_> = groups.iter().map(|g| (g.title.as_str(), g.tasks.len())).collect();
        assert_eq!(titles, [("You", 1), ("Watcher", 1), ("Chat", 2), ("Meeting", 1)]);
    }

    #[test]
    fn date_groups_follow_the_due_day_and_leave_the_rest_under_no_due_date() {
        // 2026-12-13 is a Sunday, so the calendar week ends today: Monday is Tomorrow and Tuesday is Later.
        let now = epoch(NOW).unwrap();
        let filter = InboxFilter { group_by: GroupBy::Date, ..Default::default() };
        let mut tasks = sample();
        tasks[0].due = Some("2026-12-12".into());
        tasks[1].due = Some("2026-12-13".into());
        tasks[2].due = Some("2026-12-15".into());
        tasks[3].due = Some("Friday".into());
        let titles: Vec<_> = groups(&tasks, &filter, now, 0).iter().map(|g| (g.title.clone(), g.tasks.len())).collect();
        assert_eq!(
            titles,
            [("Overdue".to_string(), 1), ("Today".to_string(), 1), ("Later".to_string(), 1), ("No due date".to_string(), 2)]
        );
    }

    #[test]
    fn this_week_runs_to_the_end_of_the_calendar_week_and_tomorrow_has_its_own_group() {
        // Wednesday 2026-12-09: Thursday is Tomorrow, Sunday the 13th is This week, Monday the 14th is Later.
        let now = epoch("2026-12-09T12:00:00Z").unwrap();
        let filter = InboxFilter { group_by: GroupBy::Date, ..Default::default() };
        let mut tasks = sample();
        tasks[0].due = Some("2026-12-10".into());
        tasks[1].due = Some("2026-12-13".into());
        tasks[2].due = Some("2026-12-14".into());
        let titles: Vec<_> = groups(&tasks, &filter, now, 0).iter().map(|g| g.title.clone()).collect();
        assert_eq!(titles, ["Tomorrow", "This week", "Later", "No due date"]);
    }

    #[test]
    fn the_local_zone_decides_which_day_is_today() {
        // 23:30 UTC on the 12th is already the 13th at +02:00.
        let now = epoch("2026-12-12T23:30:00Z").unwrap();
        let filter = InboxFilter { group_by: GroupBy::Date, ..Default::default() };
        let mut tasks = vec![sample().remove(0)];
        tasks[0].due = Some("2026-12-13".into());
        assert_eq!(groups(&tasks, &filter, now, 0)[0].title, "Tomorrow");
        assert_eq!(groups(&tasks, &filter, now, 7200)[0].title, "Today");
    }

    #[test]
    fn epoch_reads_offsets_without_a_colon() {
        assert_eq!(epoch("2026-12-13T13:00:00+0100"), epoch(NOW));
        assert_eq!(epoch("2026-12-13T13:00:00+01"), epoch(NOW));
        assert_eq!(epoch("2026-12-13T07:00:00-0500"), epoch(NOW));
    }

    #[test]
    fn no_grouping_gives_one_untitled_group_and_none_when_empty() {
        let now = epoch(NOW).unwrap();
        let filter = InboxFilter { group_by: GroupBy::None, ..Default::default() };
        let all = groups(&sample(), &filter, now, 0);
        assert_eq!(all.len(), 1);
        assert_eq!(all[0].title, "");
        assert_eq!(all[0].tasks.len(), 5);
        assert!(groups(&[], &filter, now, 0).is_empty());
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

    fn due(day: Option<&str>, now: &str) -> Option<(String, bool)> {
        due_text(day, epoch(now).unwrap(), 0).map(|d| (d.text, d.overdue))
    }

    #[test]
    fn a_missing_or_blank_due_says_nothing_and_other_text_shows_as_written() {
        assert_eq!(due(None, NOW), None);
        assert_eq!(due(Some("  "), NOW), None);
        assert_eq!(due(Some("Friday"), NOW), Some(("Friday".into(), false)));
    }

    #[test]
    fn due_text_before_today_is_red_and_yesterday_has_its_own_word() {
        // Sunday 2026-12-13.
        assert_eq!(due(Some("2026-12-12"), NOW), Some(("Yesterday".into(), true)));
        assert_eq!(due(Some("2026-12-02"), NOW), Some(("2 Dec".into(), true)));
        assert_eq!(due(Some("2025-12-30"), NOW), Some(("30 Dec 2025".into(), true)));
    }

    #[test]
    fn due_text_names_today_tomorrow_the_weekday_and_then_the_date() {
        // Wednesday 2026-12-09: the week ends on Sunday the 13th.
        let wed = "2026-12-09T12:00:00Z";
        assert_eq!(due(Some("2026-12-09"), wed), Some(("Today".into(), false)));
        assert_eq!(due(Some("2026-12-10"), wed), Some(("Tomorrow".into(), false)));
        assert_eq!(due(Some("2026-12-11"), wed), Some(("Fri".into(), false)));
        assert_eq!(due(Some("2026-12-13"), wed), Some(("Sun".into(), false)));
        assert_eq!(due(Some("2026-12-14"), wed), Some(("14 Dec".into(), false)));
        assert_eq!(due(Some("2027-01-05"), wed), Some(("5 Jan 2027".into(), false)));
    }

    #[test]
    fn due_text_follows_the_local_zone() {
        let now = epoch("2026-12-12T23:30:00Z").unwrap();
        assert_eq!(due_text(Some("2026-12-13"), now, 0).unwrap().text, "Tomorrow");
        assert_eq!(due_text(Some("2026-12-13"), now, 7200).unwrap().text, "Today");
    }

    #[test]
    fn the_second_text_names_the_source_by_date_and_the_arrival_by_source() {
        let now = epoch(NOW).unwrap();
        let mut t = item("a", "x", "user", "2026-12-13T11:57:00Z", &[]);
        assert_eq!(second_text(&t, GroupBy::Date, now), "Added by you");
        assert_eq!(second_text(&t, GroupBy::None, now), "Added by you");
        assert_eq!(second_text(&t, GroupBy::Source, now), "3 min ago");
        t.sources[0].kind = "email".into();
        assert_eq!(second_text(&t, GroupBy::Date, now), "Email");
        t.sources.push(TaskSourceRef { kind: "chat".into(), ref_: String::new(), url: None, label: None });
        assert_eq!(second_text(&t, GroupBy::Date, now), "Email and Chat");
        t.sources.push(TaskSourceRef { kind: "meeting".into(), ref_: String::new(), url: None, label: None });
        assert_eq!(second_text(&t, GroupBy::Date, now), "Email, Chat and Meeting");
        t.sources.clear();
        assert_eq!(second_text(&t, GroupBy::Date, now), "Added by you");
    }

    #[test]
    fn arrival_words_match_the_mac() {
        let now = epoch(NOW).unwrap();
        assert_eq!(arrived("2026-12-13T11:59:30Z", now).as_deref(), Some("just now"));
        assert_eq!(arrived("2026-12-13T11:44:00Z", now).as_deref(), Some("16 min ago"));
        assert_eq!(arrived("2026-12-13T09:00:00Z", now).as_deref(), Some("3 hr ago"));
        assert_eq!(arrived("2026-12-12T11:00:00Z", now).as_deref(), Some("Yesterday"));
        assert_eq!(arrived("2026-12-10T12:00:00Z", now).as_deref(), Some("3 days ago"));
        assert_eq!(arrived("2026-12-04T12:00:00Z", now).as_deref(), Some("Last week"));
        assert_eq!(arrived("garbage", now), None);
    }

    #[test]
    fn a_resolved_row_has_a_clock_time_and_says_why_it_is_done() {
        assert_eq!(clock("2026-12-14T14:38:00Z", 0).as_deref(), Some("14:38"));
        assert_eq!(clock("2026-12-14T08:12:00Z", 3600).as_deref(), Some("09:12"));
        let mut item = crate::models::ResolvedItem { id: "r".into(), title: "x".into(), ..Default::default() };
        assert_eq!(resolved_text(&item), "Marked done by you");
        item.resolved_by = "review".into();
        assert_eq!(resolved_text(&item), "Done by review");
        item.reason = "PR #40 was merged, found by Inbox review".into();
        assert_eq!(resolved_text(&item), "PR #40 was merged, found by Inbox review");
    }

    #[test]
    fn no_saved_grouping_is_by_date_and_a_saved_one_is_read_back() {
        assert_eq!(InboxFilter::default().group_by, GroupBy::Date);
        assert_eq!(GroupBy::from_saved(None), GroupBy::Date);
        assert_eq!(GroupBy::from_saved(Some("unknown")), GroupBy::Date);
        for g in GroupBy::ALL {
            assert_eq!(GroupBy::from_saved(Some(g.key())), g);
        }
    }

    #[test]
    fn a_row_offers_every_action_to_the_keyboard_and_a_ticked_row_only_reopen_and_open() {
        let mut t = item("a", "Reply to Sam", "email", "2026-12-13T11:00:00Z", &[]);
        assert_eq!(
            row_actions(&t, false),
            [RowAction::Tick, RowAction::Details, RowAction::ChangeDue, RowAction::Remove]
        );
        t.url = Some("https://example.com/m/1".into());
        assert_eq!(
            row_actions(&t, false),
            [RowAction::Tick, RowAction::Details, RowAction::Open, RowAction::ChangeDue, RowAction::Remove]
        );
        assert_eq!(row_actions(&t, true), [RowAction::Reopen, RowAction::Details, RowAction::Open]);
        assert_eq!(RowAction::Tick.name("Reply to Sam"), "Mark \"Reply to Sam\" done");
        assert_eq!(RowAction::ChangeDue.name("x"), "Change the due date of \"x\"");
    }
}
