//! The background work of a chat: the agents, shells, monitors, workflows and ironpet jobs the host reports in `background` of
//! `GET /v1/chat/current`. It holds the list and what the capsule above the message field says. It follows
//! `Sources/IronPetCore/Chat/BackgroundWork.swift` and `Sources/IronPetKit/BackgroundWorkModels.swift` on the Mac. No GUI code.

use std::collections::HashSet;

use serde::{Deserialize, Deserializer};

use crate::inbox::epoch;

/// How many lines of an item the open row shows.
pub const DETAIL_LINES: usize = 8;

/// One entry of `background`, with the defaults the phone applies to a missing field.
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct BackgroundItem {
    /// The tool-use id of an agent, the task id of a shell, monitor or workflow, `job:<id>` for a job.
    pub id: String,
    /// `agent`, `shell`, `monitor`, `workflow` or `job`.
    #[serde(default = "default_kind")]
    pub kind: String,
    #[serde(default = "default_title")]
    pub title: String,
    /// `running`, `waiting`, `done`, `failed`, `stopped` or `ended`.
    #[serde(default = "default_state")]
    pub state: String,
    /// What it does right now: an agent's current tool, a shell's last output line.
    #[serde(default)]
    pub now: Option<String>,
    #[serde(default)]
    pub steps: i64,
    #[serde(default)]
    pub started_at: Option<String>,
    #[serde(default)]
    pub ended_at: Option<String>,
    #[serde(default)]
    pub waiting_for: Option<String>,
    #[serde(default)]
    pub result: Option<String>,
    #[serde(default)]
    pub output_file: Option<String>,
    /// The host already sends false for a finished item.
    #[serde(default)]
    pub can_stop: bool,
    #[serde(default)]
    pub stop_hint: Option<String>,
    #[serde(default)]
    pub lines: Vec<String>,
}

fn default_kind() -> String {
    "shell".into()
}

fn default_title() -> String {
    "Background work".into()
}

fn default_state() -> String {
    "running".into()
}

impl BackgroundItem {
    pub fn is_finished(&self) -> bool {
        is_finished(&self.state)
    }

    /// True for an item that can be stopped now.
    pub fn stoppable(&self) -> bool {
        self.can_stop && !self.is_finished()
    }

    /// Seconds since 1970 when it started, or none when the host sent no time or one that does not parse.
    pub fn started_epoch(&self) -> Option<i64> {
        self.started_at.as_deref().and_then(epoch)
    }

    pub fn ended_epoch(&self) -> Option<i64> {
        self.ended_at.as_deref().and_then(epoch)
    }

    /// How long it ran, or has run at `now` (seconds since 1970). A finished item with an end time stops at it.
    pub fn elapsed_seconds(&self, now: i64) -> Option<i64> {
        let start = self.started_epoch()?;
        Some((self.ended_epoch().unwrap_or(now) - start).max(0))
    }

    /// The clock of the row, `6:12` or `1:02:03`, or none when the start is unknown.
    pub fn clock(&self, now: i64) -> Option<String> {
        self.elapsed_seconds(now).map(elapsed)
    }

    /// The second line of a closed row.
    pub fn subtitle(&self) -> Option<String> {
        subtitle(self)
    }

    /// The last lines of the open row.
    pub fn detail_lines(&self) -> &[String] {
        detail_lines(&self.lines)
    }
}

pub fn is_finished(state: &str) -> bool {
    matches!(state, "done" | "failed" | "stopped" | "ended")
}

/// `background` of a chat read. An entry that does not decode (no `id`, a wrong type) is dropped, and a field that is missing or is
/// not a list is an empty list, so the chat read never fails because of it.
pub fn lossy<'de, D>(deserializer: D) -> Result<Vec<BackgroundItem>, D::Error>
where
    D: Deserializer<'de>,
{
    let value = Option::<serde_json::Value>::deserialize(deserializer)?;
    let Some(serde_json::Value::Array(entries)) = value else {
        return Ok(Vec::new());
    };
    Ok(entries.into_iter().filter_map(|entry| serde_json::from_value(entry).ok()).collect())
}

/// What the capsule above the message field shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Capsule {
    #[default]
    Idle,
    Running(usize),
    Waiting(usize),
    Failed(usize),
}

impl Capsule {
    /// A failure the person has not seen beats a waiting item, which beats a running one. `seen` holds the ids of failed items the
    /// person has looked at.
    pub fn make(items: &[BackgroundItem], seen: &HashSet<String>) -> Self {
        let failed = items.iter().filter(|i| i.state == "failed" && !seen.contains(&i.id)).count();
        if failed > 0 {
            return Self::Failed(failed);
        }
        let waiting = items.iter().filter(|i| i.state == "waiting").count();
        if waiting > 0 {
            return Self::Waiting(waiting);
        }
        let running = items.iter().filter(|i| i.state == "running").count();
        if running > 0 {
            Self::Running(running)
        } else {
            Self::Idle
        }
    }

    /// The capsule shows only while something runs, waits or has failed.
    pub fn is_visible(&self) -> bool {
        *self != Self::Idle
    }

    pub fn count(&self) -> usize {
        match *self {
            Self::Idle => 0,
            Self::Running(n) | Self::Waiting(n) | Self::Failed(n) => n,
        }
    }

    pub fn label(&self) -> String {
        match *self {
            Self::Idle => "Nothing running".into(),
            Self::Running(n) => format!("{n} running"),
            Self::Waiting(n) => format!("{n} waiting for approval"),
            Self::Failed(n) => format!("{n} failed"),
        }
    }

    /// The icon file in `app/assets/icons`.
    pub fn icon(&self) -> &'static str {
        match self {
            Self::Idle => "icons/stack.svg",
            Self::Running(_) => "icons/refresh.svg",
            Self::Waiting(_) => "icons/agent-hand.svg",
            Self::Failed(_) => "icons/exclamation-circle.svg",
        }
    }
}

/// The background work of one chat and the failures the person has looked at. The host sends the whole list on every read.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct BackgroundWork {
    items: Vec<BackgroundItem>,
    seen_failures: HashSet<String>,
}

impl BackgroundWork {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn items(&self) -> &[BackgroundItem] {
        &self.items
    }

    /// Replaces the list. The host leaves `background` out when nothing is there, so an empty read empties it. A seen failure whose item
    /// is gone, or is no longer failed, is forgotten: a later failure of the same id is new.
    pub fn apply(&mut self, items: Vec<BackgroundItem>) {
        self.items = items;
        let items = &self.items;
        self.seen_failures.retain(|id| items.iter().any(|i| i.id == *id && i.state == "failed"));
    }

    /// The list opened: the failures in it count as seen.
    pub fn mark_seen(&mut self) {
        self.seen_failures.extend(self.items.iter().filter(|i| i.state == "failed").map(|i| i.id.clone()));
    }

    pub fn seen_failures(&self) -> &HashSet<String> {
        &self.seen_failures
    }

    pub fn capsule(&self) -> Capsule {
        Capsule::make(&self.items, &self.seen_failures)
    }

    /// Newest first among the active ones, then the finished ones, newest first.
    pub fn ordered(&self) -> Vec<&BackgroundItem> {
        let mut active: Vec<&BackgroundItem> = self.items.iter().filter(|i| !i.is_finished()).rev().collect();
        let mut finished: Vec<&BackgroundItem> = self.items.iter().filter(|i| i.is_finished()).collect();
        let when = |i: &BackgroundItem| i.ended_epoch().or(i.started_epoch()).unwrap_or(i64::MIN);
        finished.sort_by_key(|i| std::cmp::Reverse(when(i)));
        active.append(&mut finished);
        active
    }

    pub fn header_summary(&self) -> String {
        header_summary(&self.items)
    }

    pub fn has_finished(&self) -> bool {
        has_finished(&self.items)
    }

    /// True while a clock of the list counts: an item that has not finished and has a start time.
    pub fn has_live_clock(&self) -> bool {
        self.items.iter().any(|i| !i.is_finished() && i.started_epoch().is_some())
    }
}

/// The text of an empty list.
pub const NOTHING_RAN: &str = "Nothing ran in the background.";

/// `2 running, 1 waiting`, or nothing when neither.
pub fn header_summary(items: &[BackgroundItem]) -> String {
    let running = items.iter().filter(|i| i.state == "running").count();
    let waiting = items.iter().filter(|i| i.state == "waiting").count();
    let mut parts = Vec::new();
    if running > 0 {
        parts.push(format!("{running} running"));
    }
    if waiting > 0 {
        parts.push(format!("{waiting} waiting"));
    }
    parts.join(", ")
}

pub fn has_finished(items: &[BackgroundItem]) -> bool {
    items.iter().any(BackgroundItem::is_finished)
}

pub fn kind_label(kind: &str) -> &'static str {
    match kind {
        "agent" => "Agent",
        "monitor" => "Monitor",
        "workflow" => "Workflow",
        "job" => "IronPet job",
        _ => "Shell",
    }
}

/// The icon file of a kind, in `app/assets/icons`.
pub fn kind_icon(kind: &str) -> &'static str {
    match kind {
        "agent" => "icons/agents.svg",
        "monitor" => "icons/eye.svg",
        "workflow" => "icons/workflow.svg",
        "job" => "icons/dash-bolt.svg",
        _ => "icons/dash-terminal.svg",
    }
}

/// The icon file at the end of a row.
pub fn state_icon(state: &str) -> &'static str {
    match state {
        "waiting" => "icons/agent-hand.svg",
        "done" => "icons/check-circle.svg",
        "failed" => "icons/x-circle.svg",
        "stopped" | "ended" => "icons/stop-circle.svg",
        _ => "icons/agent-spinner.svg",
    }
}

/// Every icon file this module names, so a test can see that the app compiled each of them in.
pub fn icon_paths() -> Vec<&'static str> {
    let mut paths = vec![
        Capsule::Idle.icon(),
        Capsule::Running(1).icon(),
        Capsule::Waiting(1).icon(),
        Capsule::Failed(1).icon(),
        "icons/chevron-up.svg",
        "icons/chevron-down.svg",
        "icons/chevron-right.svg",
        "icons/stop-fill.svg",
    ];
    for kind in ["agent", "shell", "monitor", "workflow", "job"] {
        paths.push(kind_icon(kind));
    }
    for state in ["running", "waiting", "done", "failed", "stopped", "ended"] {
        paths.push(state_icon(state));
    }
    paths
}

/// `6:12` for a run under an hour, `1:02:03` above.
pub fn elapsed(seconds: i64) -> String {
    let total = seconds.max(0);
    let (hours, minutes, secs) = (total / 3600, total % 3600 / 60, total % 60);
    if hours > 0 {
        format!("{hours}:{minutes:02}:{secs:02}")
    } else {
        format!("{minutes}:{secs:02}")
    }
}

/// The second line of a closed row: what a running item does now, or the outcome of a finished one.
pub fn subtitle(item: &BackgroundItem) -> Option<String> {
    let first_line = |text: &Option<String>| text.as_deref().and_then(|t| t.lines().find(|l| !l.is_empty())).map(str::to_string);
    let with = |head: &str, tail: Option<String>| match tail {
        Some(tail) => format!("{head} \u{b7} {tail}"),
        None => head.to_string(),
    };
    match item.state.as_str() {
        "waiting" => Some(with("Needs approval", item.waiting_for.clone())),
        "done" => Some(with("Done", first_line(&item.result))),
        "failed" => Some(with("Failed", first_line(&item.result))),
        "stopped" => Some("Stopped".into()),
        "ended" => Some("Ended".into()),
        _ => {
            let mut parts = Vec::new();
            if let Some(now) = item.now.as_ref().filter(|n| !n.is_empty()) {
                parts.push(now.clone());
            }
            if item.steps > 0 {
                parts.push(if item.kind == "agent" { format!("{} steps", item.steps) } else { format!("{} tool calls", item.steps) });
            }
            (!parts.is_empty()).then(|| parts.join(" \u{b7} "))
        }
    }
}

/// The last `DETAIL_LINES` lines, oldest first.
pub fn detail_lines(lines: &[String]) -> &[String] {
    &lines[lines.len().saturating_sub(DETAIL_LINES)..]
}

/// `text` cut to `max` characters with the middle left out: `npm run bu\u{2026}ld --watch`. The Mac does this with `truncationMode(.middle)`.
pub fn cut_middle(text: &str, max: usize) -> String {
    let chars: Vec<char> = text.chars().collect();
    if chars.len() <= max || max < 3 {
        return text.to_string();
    }
    let keep = max - 1;
    let head = keep.div_ceil(2);
    let tail = keep - head;
    format!("{}\u{2026}{}", chars[..head].iter().collect::<String>(), chars[chars.len() - tail..].iter().collect::<String>())
}

/// Shell and monitor output is set in a monospaced font.
pub fn monospaced(kind: &str) -> bool {
    matches!(kind, "shell" | "monitor")
}

/// "Open output file" shows when the host names a file, the host is on this computer and this computer has the file. A host on another
/// computer sends a path that is not a path here, so `exists` is never called for it.
pub fn shows_output_file(path: Option<&str>, same_computer: bool, exists: impl FnOnce() -> bool) -> bool {
    path.is_some_and(|p| !p.is_empty()) && same_computer && exists()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::ChatSnapshot;

    fn item(id: &str, state: &str) -> BackgroundItem {
        serde_json::from_value(serde_json::json!({ "id": id, "state": state })).unwrap()
    }

    fn started(id: &str, state: &str, start: &str, end: Option<&str>) -> BackgroundItem {
        let mut i = item(id, state);
        i.started_at = Some(start.into());
        i.ended_at = end.map(str::to_string);
        i
    }

    #[test]
    fn an_item_with_only_an_id_gets_the_phones_defaults() {
        let i = item("sh-1", "running");
        let bare: BackgroundItem = serde_json::from_str(r#"{"id":"sh-1"}"#).unwrap();
        assert_eq!(bare, BackgroundItem { state: "running".into(), ..i });
        assert_eq!((bare.kind.as_str(), bare.title.as_str(), bare.steps, bare.can_stop), ("shell", "Background work", 0, false));
        assert!(bare.lines.is_empty());
    }

    #[test]
    fn two_running_items_make_a_running_capsule() {
        let items = [item("a", "running"), item("b", "running")];
        let capsule = Capsule::make(&items, &HashSet::new());
        assert_eq!(capsule, Capsule::Running(2));
        assert_eq!(capsule.label(), "2 running");
        assert_eq!(capsule.icon(), "icons/refresh.svg");
        assert!(capsule.is_visible());
    }

    #[test]
    fn the_labels_of_the_capsule() {
        assert_eq!(Capsule::Waiting(3).label(), "3 waiting for approval");
        assert_eq!(Capsule::Failed(1).label(), "1 failed");
        assert_eq!(Capsule::Idle.label(), "Nothing running");
        assert!(!Capsule::Idle.is_visible());
    }

    #[test]
    fn failed_beats_waiting_beats_running() {
        let items = [item("r", "running"), item("w", "waiting"), item("f", "failed")];
        assert_eq!(Capsule::make(&items, &HashSet::new()), Capsule::Failed(1));
        let seen = HashSet::from(["f".to_string()]);
        assert_eq!(Capsule::make(&items, &seen), Capsule::Waiting(1));
        assert_eq!(Capsule::make(&[item("r", "running"), item("d", "done")], &seen), Capsule::Running(1));
        assert_eq!(Capsule::make(&[item("d", "done"), item("s", "stopped")], &seen), Capsule::Idle);
    }

    #[test]
    fn opening_the_list_marks_failures_seen_and_a_later_failure_is_new() {
        let mut work = BackgroundWork::new();
        work.apply(vec![item("r", "running"), item("f", "failed")]);
        assert_eq!(work.capsule(), Capsule::Failed(1));
        work.mark_seen();
        assert_eq!(work.capsule(), Capsule::Running(1));
        work.apply(vec![item("r", "failed"), item("f", "failed")]);
        assert_eq!(work.capsule(), Capsule::Failed(1), "the item that failed after the open is unseen");
        work.mark_seen();
        assert_eq!(work.capsule(), Capsule::Idle);
    }

    #[test]
    fn seen_ids_of_items_that_left_the_list_are_dropped() {
        let mut work = BackgroundWork::new();
        work.apply(vec![item("f", "failed")]);
        work.mark_seen();
        assert_eq!(work.seen_failures().len(), 1);
        work.apply(vec![item("r", "running")]);
        assert!(work.seen_failures().is_empty());
        work.apply(vec![item("f", "failed")]);
        assert_eq!(work.capsule(), Capsule::Failed(1), "an id that comes back failed is a new failure");
    }

    #[test]
    fn a_stopped_item_lowers_the_running_count() {
        let mut work = BackgroundWork::new();
        work.apply(vec![item("a", "running"), item("b", "running")]);
        assert_eq!(work.capsule(), Capsule::Running(2));
        work.apply(vec![item("a", "running"), item("b", "stopped")]);
        assert_eq!(work.capsule(), Capsule::Running(1));
    }

    #[test]
    fn a_list_without_items_is_idle() {
        let mut work = BackgroundWork::new();
        work.apply(vec![item("a", "running")]);
        work.apply(Vec::new());
        assert!(work.items().is_empty());
        assert_eq!(work.capsule(), Capsule::Idle);
    }

    #[test]
    fn the_clock_counts_from_the_start_and_stops_at_the_end() {
        let start = "2026-12-26T10:00:00Z";
        let t0 = epoch(start).unwrap();
        let running = started("a", "running", start, None);
        assert_eq!(running.clock(t0 + 372).as_deref(), Some("6:12"));
        assert_eq!(running.clock(t0 + 3723).as_deref(), Some("1:02:03"));
        assert_eq!(running.clock(t0 - 5).as_deref(), Some("0:00"));
        let done = started("b", "done", start, Some("2026-12-26T10:01:05Z"));
        assert_eq!(done.clock(t0 + 99999).as_deref(), Some("1:05"));
        assert_eq!(item("c", "running").clock(t0), None);
        assert_eq!(started("d", "running", "yesterday", None).clock(t0), None);
        assert_eq!(elapsed(0), "0:00");
        assert_eq!(elapsed(3600), "1:00:00");
    }

    #[test]
    fn the_subtitle_follows_the_state() {
        let mut i = item("a", "running");
        assert_eq!(i.subtitle(), None);
        i.now = Some("Reading main.rs".into());
        i.steps = 3;
        i.kind = "agent".into();
        assert_eq!(i.subtitle().as_deref(), Some("Reading main.rs \u{b7} 3 steps"));
        i.kind = "workflow".into();
        assert_eq!(i.subtitle().as_deref(), Some("Reading main.rs \u{b7} 3 tool calls"));
        i.state = "waiting".into();
        i.waiting_for = Some("Run rm".into());
        assert_eq!(i.subtitle().as_deref(), Some("Needs approval \u{b7} Run rm"));
        i.state = "done".into();
        i.result = Some("All green\nsecond line".into());
        assert_eq!(i.subtitle().as_deref(), Some("Done \u{b7} All green"));
        i.state = "failed".into();
        i.result = None;
        assert_eq!(i.subtitle().as_deref(), Some("Failed"));
        i.state = "stopped".into();
        assert_eq!(i.subtitle().as_deref(), Some("Stopped"));
        i.state = "ended".into();
        assert_eq!(i.subtitle().as_deref(), Some("Ended"));
    }

    #[test]
    fn the_header_counts_running_and_waiting_and_clear_finished_needs_a_finished_item() {
        let items = [item("a", "running"), item("b", "running"), item("c", "waiting")];
        assert_eq!(header_summary(&items), "2 running, 1 waiting");
        assert_eq!(header_summary(&[item("c", "waiting")]), "1 waiting");
        assert_eq!(header_summary(&[item("d", "done")]), "");
        assert!(!has_finished(&items));
        for state in ["done", "failed", "stopped", "ended"] {
            assert!(has_finished(&[item("x", state)]), "{state}");
        }
    }

    #[test]
    fn an_open_row_shows_the_last_eight_lines() {
        let lines: Vec<String> = (1..=12).map(|n| format!("line {n}")).collect();
        let shown = detail_lines(&lines);
        assert_eq!((shown.len(), shown[0].as_str(), shown[7].as_str()), (8, "line 5", "line 12"));
        assert_eq!(detail_lines(&lines[..3]).len(), 3);
        assert!(detail_lines(&[]).is_empty());
    }

    #[test]
    fn a_long_line_loses_its_middle() {
        assert_eq!(cut_middle("short", 10), "short");
        let cut = cut_middle("abcdefghijklmnopqrstuvwxyz", 11);
        assert_eq!(cut.chars().count(), 11);
        assert_eq!(cut, "abcde\u{2026}vwxyz");
        assert_eq!(cut_middle("\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}", 4).chars().count(), 4);
    }

    #[test]
    fn shell_and_monitor_output_is_monospaced() {
        assert!(monospaced("shell") && monospaced("monitor"));
        assert!(!monospaced("agent") && !monospaced("workflow") && !monospaced("job"));
    }

    #[test]
    fn the_output_file_shows_only_when_it_is_named_and_on_this_computer() {
        assert!(shows_output_file(Some("/tmp/out"), true, || true));
        assert!(!shows_output_file(Some("/tmp/out"), true, || false));
        assert!(!shows_output_file(None, true, || true));
        assert!(!shows_output_file(Some(""), true, || true));
        assert!(!shows_output_file(Some("/tmp/out"), false, || panic!("a path from a server elsewhere is not probed")));
    }

    #[test]
    fn only_an_unfinished_item_with_a_start_keeps_the_clock_going() {
        let mut work = BackgroundWork::new();
        work.apply(vec![started("a", "done", "2026-12-26T10:00:00Z", None), item("b", "running")]);
        assert!(!work.has_live_clock());
        work.apply(vec![started("a", "running", "2026-12-26T10:00:00Z", None)]);
        assert!(work.has_live_clock());
    }

    #[test]
    fn active_items_come_first_newest_first_then_the_finished_ones() {
        let mut work = BackgroundWork::new();
        work.apply(vec![
            started("old-done", "done", "2026-12-26T09:00:00Z", Some("2026-12-26T09:10:00Z")),
            item("first", "running"),
            started("new-done", "failed", "2026-12-26T09:00:00Z", Some("2026-12-26T09:50:00Z")),
            item("second", "waiting"),
        ]);
        let ids: Vec<&str> = work.ordered().iter().map(|i| i.id.as_str()).collect();
        assert_eq!(ids, ["second", "first", "new-done", "old-done"]);
    }

    #[test]
    fn every_icon_the_list_names_is_a_real_file_name() {
        for path in icon_paths() {
            assert!(path.starts_with("icons/") && path.ends_with(".svg"), "{path}");
        }
        assert_eq!(kind_label("job"), "IronPet job");
        assert_eq!(kind_label("anything"), "Shell");
    }

    #[test]
    fn a_snapshot_keeps_the_good_entries_and_the_messages_when_one_is_bad() {
        let snapshot: ChatSnapshot = serde_json::from_str(
            r#"{"items":[{"id":"m1","kind":"user","text":"hi"}],
                "background":[{"id":"a","state":"running"},{"title":"no id"},{"id":"b","steps":"many"},{"id":"c","lines":[1,2]},
                              7,{"id":"d","kind":"agent","state":"done","can_stop":false}]}"#,
        )
        .unwrap();
        let ids: Vec<&str> = snapshot.background.iter().map(|i| i.id.as_str()).collect();
        assert_eq!(ids, ["a", "d"]);
        assert_eq!(snapshot.items.len(), 1);
    }

    #[test]
    fn a_background_that_is_not_a_list_is_an_empty_list() {
        for body in [r#"{}"#, r#"{"background":null}"#, r#"{"background":"x"}"#, r#"{"background":{"id":"a"}}"#] {
            let snapshot: ChatSnapshot = serde_json::from_str(body).unwrap();
            assert!(snapshot.background.is_empty(), "{body}");
        }
    }
}
