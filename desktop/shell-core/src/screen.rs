//! The Screen page: what screen capture stored on the host. The host answers `GET /v1/screen/status`, `/changes`, `/search`,
//! `/captures/:id`, `POST /v1/screen/pause` and `POST /v1/screen/resume`. A host with no capture adapter (the Windows and Linux host) answers 503, and a device
//! without the `screen` scope gets 403. Both come with the host's own words, which the page shows in place of the list. This
//! module reads those shapes and words the status line. No GUI code, so a test can drive it.

use serde::Deserialize;
use serde_json::{json, Value};

use crate::client::{host_message, Client, ClientError};
use crate::inbox::{ago, epoch};
use crate::timeline;
use crate::transcript::clock;

/// What capture is doing now.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct Status {
    pub running: bool,
    pub accessibility: bool,
    pub screen_recording: bool,
    pub paused: bool,
    /// ISO time capture starts again.
    pub paused_until: Option<String>,
    pub capture_count: i64,
    pub last_capture: Option<String>,
}

/// One desktop action an agent took in another app, as the Recent actions list under Desktop control shows it.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct DesktopAction {
    /// "press button \"Save\" in Notes".
    pub title: String,
    /// ISO time.
    pub at: String,
    /// "done, window: Todo".
    pub line: String,
}

impl DesktopAction {
    /// "Dec 14, 2026 at 7:43 AM", the Mac's abbreviated date and shortened time, in the zone `offset_secs` east of UTC names.
    pub fn when(&self, offset_secs: i32) -> String {
        const MONTHS: [&str; 12] = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
        let Some(at) = epoch(&self.at) else { return self.at.clone() };
        let key = timeline::day_key(at, offset_secs);
        let mut parts = key.split('-');
        let (Some(year), Some(month), Some(day)) = (parts.next(), parts.next(), parts.next()) else { return self.at.clone() };
        let month = month.parse::<usize>().ok().and_then(|m| MONTHS.get(m.wrapping_sub(1))).copied().unwrap_or("");
        let minutes = (at + i64::from(offset_secs)).rem_euclid(86_400) / 60;
        let (hour, minute) = (minutes / 60, minutes % 60);
        let (twelve, suffix) = match hour {
            0 => (12, "AM"),
            1..=11 => (hour, "AM"),
            12 => (12, "PM"),
            _ => (hour - 12, "PM"),
        };
        format!("{month} {} {year} at {twelve}:{minute:02} {suffix}", day.trim_start_matches('0'))
    }
}

/// What Settings, Screen shows beyond the status: why the last capture was skipped and the latest desktop actions
/// (`GET /v1/settings/screen`).
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct Extras {
    pub last_skip: Option<String>,
    pub actions: Vec<DesktopAction>,
}

/// An app screen capture has stored text of, for the Add app menu of Never capture.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct SeenApp {
    pub id: String,
    pub name: String,
    pub captures: i64,
}

/// How the status line reads, as a state the screen colours.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum State {
    Capturing,
    Paused,
    Off,
}

impl Status {
    pub fn state(&self) -> State {
        if self.paused {
            State::Paused
        } else if self.running {
            State::Capturing
        } else {
            State::Off
        }
    }

    /// "Capturing", "Paused until 14:30" or "Capture is off". The time is in the zone `offset_secs` east of UTC names.
    pub fn headline(&self, offset_secs: i32) -> String {
        match self.state() {
            State::Capturing => "Capturing".into(),
            State::Paused => match self.paused_until.as_deref().and_then(|t| clock(t, offset_secs)) {
                Some(time) => format!("Paused until {time}"),
                None => "Paused".into(),
            },
            State::Off => "Capture is off".into(),
        }
    }

    /// The Mac's summary: "Nothing captured yet." or "12 captures stored, the last one 5 min. ago".
    pub fn summary(&self, now: i64) -> String {
        if self.capture_count <= 0 {
            return "Nothing captured yet.".into();
        }
        let count = format!("{} {} stored", self.capture_count, if self.capture_count == 1 { "capture" } else { "captures" });
        match self.last_capture.as_deref().and_then(|t| ago(t, now)) {
            Some(when) => format!("{count}, the last one {when}"),
            None => count,
        }
    }

    /// The pause buttons show while capture runs and is not paused.
    pub fn can_pause(&self) -> bool {
        self.running && !self.paused
    }

    /// Resume is enabled only while capture is paused, as the Mac's Screen settings do.
    pub fn can_resume(&self) -> bool {
        self.paused
    }

    /// The Resume button sits beside the pause buttons, so it shows whenever those show or a pause is on.
    pub fn shows_resume(&self) -> bool {
        self.can_pause() || self.paused
    }
}

/// One window of the change list: its newest changes as the host prints them, one string each.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct Window {
    pub app: String,
    pub window: String,
    /// The list that holds all of the changes, said once (`in` on the wire).
    #[serde(rename = "in")]
    pub container: Option<String>,
    pub changes: Vec<String>,
    pub url: Option<String>,
    /// How many older changes the host's cap left out.
    pub more: Option<i64>,
    /// The computer that read the window, when it is not the server's own.
    pub device: Option<String>,
}

/// One row of the Mac's Screen list: a capture with the first line of its text.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct RecentCapture {
    pub id: i64,
    pub time: String,
    pub app: String,
    pub window: String,
    pub url: Option<String>,
    pub text: String,
    /// The computer that read the window, when it is not the server's own.
    pub device: Option<String>,
}

/// `GET /v1/screen/recent`: the newest captures and what the summary line and footer of the Mac's Screen section say.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct Recent {
    pub captures: Vec<RecentCapture>,
    pub count: i64,
    pub last_capture: Option<String>,
    /// Whether screen capture is turned on in the settings.
    pub enabled: bool,
    pub retention_days: i64,
}

impl Recent {
    /// "Nothing captured yet." or "3 captures stored", as the Mac's Screen list says it.
    pub fn summary(&self, _now: i64) -> String {
        Status { capture_count: self.count, ..Status::default() }.summary(0)
    }

    /// The footer: "Text is stored on this PC with secrets redacted, and is deleted after 30 days."
    pub fn footer(&self) -> String {
        self.footer_on(None)
    }

    /// The footer for a server on another computer: "Text is stored on Studio with secrets redacted, and is deleted after 30 days."
    /// `None` is the server on this computer.
    pub fn footer_on(&self, other_server: Option<&str>) -> String {
        let place = other_server.map(str::trim).filter(|n| !n.is_empty()).unwrap_or("this PC");
        format!("Text is stored on {place} with secrets redacted, and is deleted after {} days.", if self.retention_days > 0 { self.retention_days } else { 30 })
    }
}

#[derive(Debug, Deserialize)]
struct Changes {
    #[serde(default)]
    changes: Vec<Window>,
}

/// One search hit: a capture and a short snippet around the match.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct Hit {
    pub id: i64,
    pub time: String,
    pub app: String,
    pub bundle_id: String,
    pub window: String,
    pub snippet: String,
    pub url: Option<String>,
    /// The computer that read the window, when it is not the server's own.
    pub device: Option<String>,
}

#[derive(Debug, Deserialize)]
struct Search {
    #[serde(default)]
    hits: Vec<Hit>,
}

/// One capture in full.
#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(default)]
pub struct Capture {
    pub id: i64,
    pub time: String,
    pub app: String,
    pub bundle_id: String,
    pub window: String,
    pub trigger: String,
    pub url: Option<String>,
    /// Only for a capture read from pixels.
    pub text: Option<String>,
    /// The outline of the window tree, for a capture that has one.
    pub outline: Option<String>,
    pub elements: Option<String>,
    /// The public `screen_<hex>` id.
    #[serde(rename = "ref")]
    pub reference: Option<String>,
    /// The computer that read the window, when it is not the server's own.
    pub device: Option<String>,
}

#[derive(Debug, Deserialize)]
struct CaptureAnswer {
    capture: Capture,
}

/// One line of a window's change list. The host writes `time kind | label | date | c12 #ref`, and the capture id is in the last field.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChangeLine {
    /// The capture to open, when the line names one.
    pub id: Option<i64>,
    /// The first field, such as "14:02 changed".
    pub when: String,
    /// The fields between, joined as the phone does.
    pub text: String,
}

fn capture_id(field: &str) -> Option<i64> {
    field
        .split(' ')
        .filter_map(|w| w.strip_prefix('c'))
        .find_map(|n| n.parse().ok())
}

pub fn parse_change(line: &str) -> ChangeLine {
    let mut fields: Vec<&str> = line.split(" | ").collect();
    let id = fields.iter().rev().find_map(|f| capture_id(f));
    // The last field holds the id the row's link already carries.
    if fields.len() > 1 && fields.last().is_some_and(|f| capture_id(f).is_some()) {
        fields.pop();
    }
    let when = fields.first().map(|f| f.to_string()).unwrap_or_default();
    let text = fields.iter().skip(1).copied().collect::<Vec<_>>().join(" \u{b7} ");
    ChangeLine { id, when, text }
}

/// "App \u{b7} window".
pub fn window_title(window: &Window) -> String {
    let name = if window.window.is_empty() { window.url.clone().unwrap_or_else(|| "Untitled window".into()) } else { window.window.clone() };
    with_device(format!("{} \u{b7} {name}", window.app), window.device.as_deref())
}

/// How far back the change list reaches. `param` is what the host's `since` takes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Range {
    Hour,
    Today,
    ThreeDays,
}

impl Range {
    pub const ALL: [Range; 3] = [Range::Hour, Range::Today, Range::ThreeDays];

    pub fn param(self) -> &'static str {
        match self {
            Range::Hour => "1h",
            Range::Today => "today",
            Range::ThreeDays => "3d",
        }
    }

    pub fn title(self) -> &'static str {
        match self {
            Range::Hour => "Last hour",
            Range::Today => "Today",
            Range::ThreeDays => "3 days",
        }
    }
}

/// How long to pause. The host takes 1 to 1440 minutes, or "tomorrow".
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Pause {
    Minutes(u32),
    UntilTomorrow,
}

impl Pause {
    /// The buttons of the status line.
    pub const ALL: [Pause; 3] = [Pause::Minutes(15), Pause::Minutes(60), Pause::UntilTomorrow];

    pub fn label(self) -> &'static str {
        match self {
            Pause::Minutes(15) => "Pause 15 min",
            Pause::Minutes(60) => "Pause 1 hour",
            Pause::Minutes(_) => "Pause",
            Pause::UntilTomorrow => "Pause until tomorrow",
        }
    }

    pub fn body(self) -> Value {
        match self {
            Pause::Minutes(m) => json!({ "minutes": m }),
            Pause::UntilTomorrow => json!({ "until": "tomorrow" }),
        }
    }
}

impl Client {
    /// `GET /v1/screen/status`.
    pub fn screen_status(&self) -> Result<Status, ClientError> {
        self.get("/v1/screen/status")
    }

    /// `GET /v1/screen/changes?since=...`: the windows that changed, with their newest changes.
    pub fn screen_changes(&self, range: Range) -> Result<Vec<Window>, ClientError> {
        Ok(self.get::<Changes>(&format!("/v1/screen/changes?since={}", range.param()))?.changes)
    }

    /// `GET /v1/screen/recent`: the Mac's Screen list (desktop only).
    pub fn screen_recent(&self) -> Result<Recent, ClientError> {
        self.get("/v1/screen/recent?limit=50")
    }

    /// `GET /v1/screen/search?q=...`: up to 50 hits.
    pub fn screen_search(&self, query: &str) -> Result<Vec<Hit>, ClientError> {
        Ok(self.get::<Search>(&format!("/v1/screen/search?q={}&limit=50", encode_query(query)))?.hits)
    }

    /// `GET /v1/screen/captures/:id`.
    pub fn screen_capture(&self, id: i64) -> Result<Capture, ClientError> {
        Ok(self.get::<CaptureAnswer>(&format!("/v1/screen/captures/{id}"))?.capture)
    }

    /// `POST /v1/screen/pause`. Answers the new status.
    pub fn screen_pause(&self, pause: Pause) -> Result<Status, ClientError> {
        self.post("/v1/screen/pause", pause.body())
    }

    /// `POST /v1/screen/resume` (desktop only). The host answers `{resumed: true}`, so the status is read again.
    pub fn screen_resume(&self) -> Result<Status, ClientError> {
        let _: Resumed = self.post("/v1/screen/resume", json!({}))?;
        self.screen_status()
    }
}

/// The answer of `POST /v1/screen/resume`.
#[derive(Deserialize)]
struct Resumed {
    #[allow(dead_code)]
    resumed: bool,
}

/// A query value with every byte outside the unreserved set escaped.
fn encode_query(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for byte in text.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => out.push(byte as char),
            _ => out.push_str(&format!("%{byte:02X}")),
        }
    }
    out
}

/// Why a read failed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Failure {
    /// The host has no capture (503), or this device may not read it (403). Carries the host's message.
    Unavailable(String),
    Other(String),
}

impl Failure {
    pub fn message(&self) -> &str {
        match self {
            Failure::Unavailable(m) | Failure::Other(m) => m,
        }
    }
}

pub fn failure(error: &ClientError) -> Failure {
    match error {
        ClientError::Api { status: 403 | 503, message, .. } if !message.is_empty() => Failure::Unavailable(message.clone()),
        other => Failure::Other(host_message(other)),
    }
}

/// What the page reads when it opens: the status and the newest captures.
#[derive(Debug, Clone)]
pub struct Loaded {
    pub status: Result<Status, Failure>,
    pub recent: Result<Recent, Failure>,
}

pub fn load(client: &Client) -> Loaded {
    let status = client.screen_status().map_err(|e| failure(&e));
    // A host that has no capture says so on the first call. The second would say it again.
    let recent = match &status {
        Err(Failure::Unavailable(m)) => Err(Failure::Unavailable(m.clone())),
        _ => client.screen_recent().map_err(|e| failure(&e)),
    };
    Loaded { status, recent }
}

/// The page state.
#[derive(Debug, Clone, Default)]
pub struct ScreenModel {
    status: Option<Status>,
    recent: Option<Recent>,
    /// The host's words when it has no capture or this device may not read it.
    unavailable: Option<String>,
    error: Option<String>,
    pub range: Option<Range>,
    /// What was searched and what it found.
    search: Option<(String, Vec<Hit>)>,
    /// The capture that is open, and its text once read.
    open: Option<(i64, Option<Result<Capture, String>>)>,
    pub notice: Option<String>,
}

impl ScreenModel {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn range(&self) -> Range {
        self.range.unwrap_or(Range::Today)
    }

    pub fn apply_load(&mut self, loaded: Loaded) {
        self.unavailable = None;
        self.error = None;
        let take = |failure: &Failure, this: &mut Self| match failure {
            Failure::Unavailable(m) => this.unavailable = Some(m.clone()),
            Failure::Other(m) => this.error = Some(m.clone()),
        };
        match loaded.status {
            Ok(status) => self.status = Some(status),
            Err(f) => {
                self.status = None;
                take(&f, self);
            }
        }
        match loaded.recent {
            Ok(recent) => self.recent = Some(recent),
            Err(f) => {
                self.recent = None;
                if self.unavailable.is_none() && self.error.is_none() {
                    take(&f, self);
                }
            }
        }
    }

    /// The new status a pause answered.
    pub fn apply_pause(&mut self, result: Result<Status, Failure>) {
        match result {
            Ok(status) => {
                self.status = Some(status);
                self.notice = Some("Capture is paused. It starts again when the time ends.".into());
            }
            Err(f) => self.notice = Some(f.message().to_string()),
        }
    }

    /// The status read again after a resume.
    pub fn apply_resume(&mut self, result: Result<Status, Failure>) {
        match result {
            Ok(status) => {
                self.status = Some(status);
                self.notice = Some("Capture is running again.".into());
            }
            Err(f) => self.notice = Some(f.message().to_string()),
        }
    }

    pub fn status(&self) -> Option<&Status> {
        self.status.as_ref()
    }

    pub fn recent(&self) -> Option<&Recent> {
        self.recent.as_ref()
    }

    pub fn loaded(&self) -> bool {
        self.recent.is_some() || self.unavailable.is_some() || self.error.is_some()
    }

    pub fn unavailable(&self) -> Option<&str> {
        self.unavailable.as_deref()
    }

    pub fn error(&self) -> Option<&str> {
        self.error.as_deref()
    }

    /// The text of an empty list, or None when it has windows or a search is shown.
    pub fn empty_text(&self) -> Option<&'static str> {
        if self.search.is_some() || self.recent.as_ref().is_some_and(|r| !r.captures.is_empty()) || !self.loaded() || self.unavailable.is_some() || self.error.is_some() {
            return None;
        }
        Some("Captures appear here once screen capture has read a window.")
    }

    pub fn apply_search(&mut self, query: &str, result: Result<Vec<Hit>, Failure>) {
        match result {
            Ok(hits) => {
                self.search = Some((query.to_string(), hits));
                self.error = None;
            }
            Err(Failure::Unavailable(m)) => self.unavailable = Some(m),
            Err(Failure::Other(m)) => self.error = Some(m),
        }
    }

    pub fn clear_search(&mut self) {
        self.search = None;
    }

    pub fn search(&self) -> Option<(&str, &[Hit])> {
        self.search.as_ref().map(|(q, hits)| (q.as_str(), hits.as_slice()))
    }

    pub fn open(&mut self, id: i64) {
        self.open = Some((id, None));
    }

    pub fn close(&mut self) {
        self.open = None;
    }

    pub fn open_id(&self) -> Option<i64> {
        self.open.as_ref().map(|(id, _)| *id)
    }

    /// The text of the capture that is open. An answer for another capture is dropped.
    pub fn apply_capture(&mut self, id: i64, result: Result<Capture, Failure>) {
        if let Some((open, slot)) = &mut self.open {
            if *open == id {
                *slot = Some(result.map_err(|f| f.message().to_string()));
            }
        }
    }

    pub fn capture(&self) -> Option<&Result<Capture, String>> {
        self.open.as_ref().and_then(|(_, slot)| slot.as_ref())
    }
}

/// "Dec 13, 14:02" for an ISO time, in the zone `offset_secs` east of UTC names.
pub fn short_time(iso: &str, offset_secs: i32) -> String {
    let Some(at) = epoch(iso) else { return iso.to_string() };
    let key = timeline::day_key(at, offset_secs);
    let date = timeline::month_day(&key);
    let date = match date.split_once(' ') {
        Some((month, day)) => format!("{} {day}", month.chars().take(3).collect::<String>()),
        None => date,
    };
    match clock(iso, offset_secs) {
        Some(time) => format!("{date}, {time}"),
        None => date,
    }
}

/// The first line of a capture's text, with " \u{2026}" when there are more, as the Mac's list shows it.
pub fn preview_line(text: &str) -> String {
    let mut lines = text.lines().filter(|l| !l.trim().is_empty());
    let head = lines.next().unwrap_or("").trim().to_string();
    if lines.next().is_some() { format!("{head} \u{2026}") } else { head }
}

/// The title of a capture: "App: window", or the address when the window has no title.
pub fn capture_title(app: &str, window: &str, url: Option<&str>) -> String {
    let name = if window.is_empty() { url.unwrap_or("Untitled window") } else { window };
    format!("{app}: {name}")
}

/// The title with the computer that read the window: "Notes: Budget, on Studio". A capture the server took itself has no device.
pub fn with_device(title: String, device: Option<&str>) -> String {
    match device.map(str::trim).filter(|d| !d.is_empty()) {
        Some(device) => format!("{title}, on {device}"),
        None => title,
    }
}

/// The stored text of a capture, one entry per line, with the blank ends trimmed. The outline wins over the text, as on the phone.
pub fn text_lines(capture: &Capture) -> Vec<String> {
    let text = capture.outline.as_deref().or(capture.text.as_deref()).unwrap_or("");
    text.trim_matches('\n').lines().map(|l| l.trim_end().to_string()).collect()
}

#[cfg(test)]
mod device_tests {
    use super::*;

    #[test]
    fn a_hit_from_another_computer_names_it_and_one_from_the_server_does_not() {
        let hit: Hit = serde_json::from_str(r#"{"id":1,"app":"Notes","window":"Budget","device":"Studio","snippet":"x"}"#).unwrap();
        assert_eq!(with_device(capture_title(&hit.app, &hit.window, None), hit.device.as_deref()), "Notes: Budget, on Studio");
        let own: Hit = serde_json::from_str(r#"{"id":2,"app":"Notes","window":"Budget","snippet":"x"}"#).unwrap();
        assert_eq!(own.device, None);
        assert_eq!(with_device(capture_title(&own.app, &own.window, None), own.device.as_deref()), "Notes: Budget");
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::client::fake::serve;

    #[test]
    fn a_desktop_action_reads_its_time_as_the_mac_does_and_the_extras_parse() {
        let action = |at: &str| DesktopAction { title: "t".into(), at: at.into(), line: "l".into() };
        assert_eq!(action("2026-12-14T07:43:00Z").when(0), "Dec 14 2026 at 7:43 AM");
        assert_eq!(action("2026-12-14T00:05:00Z").when(0), "Dec 14 2026 at 12:05 AM");
        assert_eq!(action("2026-12-14T12:00:00Z").when(0), "Dec 14 2026 at 12:00 PM");
        assert_eq!(action("2026-12-14T23:30:00Z").when(3600), "Dec 15 2026 at 12:30 AM");
        assert_eq!(action("2026-12-05T15:09:00Z").when(0), "Dec 5 2026 at 3:09 PM");
        assert_eq!(action("not a time").when(0), "not a time");
        let extras: Extras = serde_json::from_str(r#"{"last_skip":null,"actions":[{"title":"press","at":"2026-12-14T07:43:00Z","line":"done"}]}"#).unwrap();
        assert_eq!(extras.last_skip, None);
        assert_eq!(extras.actions[0].line, "done");
        assert_eq!(Extras::default().actions.len(), 0);
    }

    fn status(running: bool, paused: bool) -> Status {
        Status {
            running,
            paused,
            paused_until: paused.then(|| "2026-12-13T14:30:00Z".to_string()),
            capture_count: 12,
            last_capture: Some("2026-12-13T11:55:00Z".into()),
            ..Status::default()
        }
    }

    #[test]
    fn the_status_line_names_the_state_and_when_a_pause_ends() {
        assert_eq!(status(true, false).headline(0), "Capturing");
        assert_eq!(status(true, true).headline(0), "Paused until 14:30");
        assert_eq!(status(true, true).headline(3600), "Paused until 15:30");
        assert_eq!(status(false, false).headline(0), "Capture is off");
        assert_eq!(Status { paused: true, ..Status::default() }.headline(0), "Paused");
        assert_eq!(status(true, false).state(), State::Capturing);
    }

    #[test]
    fn the_summary_counts_the_captures_like_the_mac() {
        let now = epoch("2026-12-13T12:00:00Z").unwrap();
        assert_eq!(status(true, false).summary(now), "12 captures stored, the last one 5 min. ago");
        assert_eq!(Status::default().summary(now), "Nothing captured yet.");
        let one = Status { capture_count: 1, ..Status::default() };
        assert_eq!(one.summary(now), "1 capture stored");
    }

    #[test]
    fn pause_buttons_show_only_while_capture_runs_and_the_bodies_match_the_hosts_route() {
        assert!(status(true, false).can_pause());
        assert!(!status(true, true).can_pause());
        assert!(!status(false, false).can_pause());
        assert_eq!(Pause::ALL.map(Pause::label), ["Pause 15 min", "Pause 1 hour", "Pause until tomorrow"]);
        assert_eq!(Pause::Minutes(15).body().to_string(), r#"{"minutes":15}"#);
        assert_eq!(Pause::UntilTomorrow.body().to_string(), r#"{"until":"tomorrow"}"#);
    }

    #[test]
    fn a_change_line_gives_its_time_its_text_and_the_capture_it_opens() {
        let line = parse_change("14:02 changed | Fixing the login test | 2026-12-13 | c12 #screen_ab12");
        assert_eq!(line, ChangeLine { id: Some(12), when: "14:02 changed".into(), text: "Fixing the login test \u{b7} 2026-12-13".into() });
        let plain = parse_change("just a note");
        assert_eq!((plain.id, plain.when.as_str(), plain.text.as_str()), (None, "just a note", ""));
        // A word that only starts with c is not an id.
        assert_eq!(parse_change("09:00 opened | cargo build | c7").id, Some(7));
        assert_eq!(parse_change("09:00 opened | cargo build").id, None);
    }

    #[test]
    fn the_shapes_parse_from_the_hosts_answers() {
        let windows: Changes = serde_json::from_str(
            r#"{"changes":[{"app":"Mail","window":"Inbox","in":"message list","changes":["09:12 changed | Sam | c3"],"more":2}]}"#,
        )
        .unwrap();
        let w = &windows.changes[0];
        assert_eq!((w.container.as_deref(), w.more, w.changes.len()), (Some("message list"), Some(2), 1));
        assert_eq!(window_title(w), "Mail \u{b7} Inbox");
        assert_eq!(window_title(&Window { app: "Safari".into(), url: Some("https://example.com".into()), ..Window::default() }), "Safari \u{b7} https://example.com");
        let search: Search = serde_json::from_str(
            r#"{"count":1,"hits":[{"id":3,"time":"2026-12-13T09:12:00Z","app":"Mail","bundle_id":"com.apple.mail","window":"Inbox","snippet":"Q4 budget"}]}"#,
        )
        .unwrap();
        assert_eq!(search.hits[0].snippet, "Q4 budget");
        let capture: CaptureAnswer = serde_json::from_str(
            r#"{"capture":{"id":3,"time":"2026-12-13T09:12:00Z","app":"Mail","window":"Inbox","trigger":"app_switch","outline":"window\n  list\n","ref":"screen_ab12"}}"#,
        )
        .unwrap();
        assert_eq!(capture.capture.reference.as_deref(), Some("screen_ab12"));
        assert_eq!(text_lines(&capture.capture), ["window", "  list"]);
    }

    #[test]
    fn capture_text_prefers_the_outline_and_titles_fall_back_to_the_address() {
        let both = Capture { outline: Some("outline".into()), text: Some("pixels".into()), ..Capture::default() };
        assert_eq!(text_lines(&both), ["outline"]);
        let text = Capture { text: Some("\none\ntwo  \n\n".into()), ..Capture::default() };
        assert_eq!(text_lines(&text), ["one", "two"]);
        assert!(text_lines(&Capture::default()).is_empty());
        assert_eq!(capture_title("Mail", "Inbox", None), "Mail: Inbox");
        assert_eq!(capture_title("Safari", "", Some("https://example.com")), "Safari: https://example.com");
        assert_eq!(capture_title("Safari", "", None), "Safari: Untitled window");
    }

    #[test]
    fn times_read_as_a_short_date_and_the_clock() {
        assert_eq!(short_time("2026-12-13T09:12:00Z", 0), "Dec 13, 09:12");
        assert_eq!(short_time("2026-12-13T23:30:00Z", 3600), "Dec 14, 00:30");
        assert_eq!(short_time("later", 0), "later");
    }

    #[test]
    fn ranges_send_the_hosts_since_values() {
        assert_eq!(Range::ALL.map(Range::param), ["1h", "today", "3d"]);
        assert_eq!(Range::ThreeDays.title(), "3 days");
    }

    #[test]
    fn a_503_and_a_403_show_the_hosts_words_and_other_errors_the_usual_text() {
        let api = |status, message: &str| ClientError::Api { status, code: String::new(), message: message.into(), retry_after: None };
        assert_eq!(
            failure(&api(503, "Screen capture is not available on this host")),
            Failure::Unavailable("Screen capture is not available on this host".into())
        );
        assert!(matches!(failure(&api(403, "This device may not read the screen.")), Failure::Unavailable(_)));
        assert!(matches!(failure(&api(500, "boom")), Failure::Other(m) if m == "boom"));
        assert!(matches!(failure(&ClientError::Transport("down".into())), Failure::Other(_)));
    }

    #[test]
    fn resume_is_enabled_only_while_paused_and_shows_beside_the_pause_buttons() {
        assert!(!status(true, false).can_resume() && status(true, false).shows_resume());
        assert!(status(true, true).can_resume() && status(true, true).shows_resume());
        assert!(!status(false, false).can_resume() && !status(false, false).shows_resume());
        let mut model = ScreenModel::new();
        model.apply_resume(Ok(status(true, false)));
        assert!(!model.status().unwrap().paused);
        assert_eq!(model.notice.as_deref(), Some("Capture is running again."));
        model.apply_resume(Err(Failure::Unavailable("screen capture is not available on this host".into())));
        assert_eq!(model.notice.as_deref(), Some("screen capture is not available on this host"));
    }

    #[test]
    fn a_host_without_capture_gives_an_empty_state_with_its_message_and_no_second_request() {
        let fake = serve(vec![(503, r#"{"error":{"code":"unavailable","message":"Screen capture is not available on this host"}}"#)]);
        let client = Client::new(&fake.url, Some("t".into()));
        let mut model = ScreenModel::new();
        assert!(!model.loaded());
        model.apply_load(load(&client));
        assert_eq!(model.unavailable(), Some("Screen capture is not available on this host"));
        assert!(model.loaded() && model.recent().is_none() && model.status().is_none());
        assert_eq!(model.empty_text(), None, "the host's reason is shown, not the empty list text");
        assert_eq!(fake.seen.lock().unwrap().len(), 1);
    }

    #[test]
    fn a_host_with_capture_fills_the_status_and_the_list() {
        let fake = serve(vec![
            (200, r#"{"running":true,"accessibility":true,"screen_recording":true,"paused":false,"capture_count":12,"last_capture":"2026-12-13T11:55:00Z"}"#),
            (200, r#"{"captures":[{"id":3,"time":"2026-12-13T09:12:00Z","app":"Mail","window":"Inbox","text":"Hello"}],"count":12,"enabled":true,"retention_days":14}"#),
            (200, r#"{"count":0,"hits":[]}"#),
            (200, r#"{"capture":{"id":3,"time":"2026-12-13T09:12:00Z","app":"Mail","window":"Inbox","text":"Hello"}}"#),
            (200, r#"{"running":true,"paused":true,"paused_until":"2026-12-13T12:15:00Z","capture_count":12}"#),
            (200, r#"{"resumed":true}"#),
            (200, r#"{"running":true,"paused":false,"capture_count":12}"#),
        ]);
        let client = Client::new(&fake.url, Some("t".into()));
        let mut model = ScreenModel::new();
        model.apply_load(load(&client));
        assert_eq!(model.status().unwrap().capture_count, 12);
        assert_eq!(model.recent().unwrap().captures.len(), 1);
        assert_eq!(model.recent().unwrap().footer(), "Text is stored on this PC with secrets redacted, and is deleted after 14 days.");
        assert_eq!(model.recent().unwrap().footer_on(Some("Studio")), "Text is stored on Studio with secrets redacted, and is deleted after 14 days.");
        assert_eq!(model.empty_text(), None);
        assert_eq!(client.screen_search("q4 budget & more").unwrap().len(), 0);
        assert_eq!(client.screen_capture(3).unwrap().text.as_deref(), Some("Hello"));
        assert!(client.screen_pause(Pause::Minutes(15)).unwrap().paused);
        assert!(!client.screen_resume().unwrap().paused);
        let seen = fake.seen.lock().unwrap();
        let lines: Vec<&str> = seen.iter().map(|s| s.line.as_str()).collect();
        assert_eq!(
            lines,
            [
                "GET /v1/screen/status HTTP/1.1",
                "GET /v1/screen/recent?limit=50 HTTP/1.1",
                "GET /v1/screen/search?q=q4%20budget%20%26%20more&limit=50 HTTP/1.1",
                "GET /v1/screen/captures/3 HTTP/1.1",
                "POST /v1/screen/pause HTTP/1.1",
                "POST /v1/screen/resume HTTP/1.1",
                "GET /v1/screen/status HTTP/1.1",
            ]
        );
        assert_eq!(seen[4].body, r#"{"minutes":15}"#);
    }

    #[test]
    fn a_row_shows_the_first_line_and_an_ellipsis_when_there_is_more() {
        assert_eq!(preview_line("Can you review PR 4649?\nThe deploy waits."), "Can you review PR 4649? \u{2026}");
        assert_eq!(preview_line("Add screen capture"), "Add screen capture");
        assert_eq!(preview_line(""), "");
    }

    #[test]
    fn an_empty_list_says_what_the_mac_says_and_a_search_replaces_the_list() {
        let mut model = ScreenModel::new();
        model.apply_load(Loaded { status: Ok(Status::default()), recent: Ok(Recent::default()) });
        assert_eq!(model.empty_text(), Some("Captures appear here once screen capture has read a window."));
        model.apply_search("budget", Ok(vec![Hit { id: 3, snippet: "Q4 budget".into(), ..Hit::default() }]));
        assert_eq!(model.search().unwrap().1.len(), 1);
        assert_eq!(model.empty_text(), None);
        model.clear_search();
        assert!(model.search().is_none());
        model.apply_search("budget", Err(Failure::Other("Too many requests".into())));
        assert_eq!(model.error(), Some("Too many requests"));
    }

    #[test]
    fn an_answer_for_a_capture_that_was_closed_is_dropped_and_a_pause_notice_is_set() {
        let mut model = ScreenModel::new();
        model.open(3);
        model.apply_capture(4, Ok(Capture { id: 4, ..Capture::default() }));
        assert!(model.capture().is_none());
        model.apply_capture(3, Err(Failure::Other("no capture 3".into())));
        assert_eq!(model.capture().unwrap().as_ref().unwrap_err(), "no capture 3");
        model.close();
        assert!(model.capture().is_none());
        model.apply_pause(Ok(status(true, true)));
        assert!(model.status().unwrap().paused);
        assert!(model.notice.as_deref().unwrap().starts_with("Capture is paused"));
        model.apply_pause(Err(Failure::Other("minutes must be a number from 1 to 1440".into())));
        assert_eq!(model.notice.as_deref(), Some("minutes must be a number from 1 to 1440"));
    }
}
