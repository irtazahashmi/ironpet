//! Screen history of this computer on a server on another computer. With the switch on in Settings, Screen, the app reads the text
//! of the window in front through Accessibility, keeps what is new, and sends it to the server (`POST /v1/screen/captures`), which
//! stores it in its screen history under this computer's name.
//!
//! - `Decision` says whether the app reads at all. The switch is off by default and after pairing with another server. A server on this
//!   Mac captures for itself, so the app reads nothing then. A server on this Windows or Linux computer cannot, so the app reads and
//!   sends when that server's own Screen capture setting is on.
//! - `scheduler` has the server's timings. `text` and `privacy` are the server's text walk and deny lists. `outbox` is the bounded wait.
//!   `active` is the active clock, whose spans go with the captures.
//! - `Runner` is one pass of the loop over a `ScreenSource` and a `Host`, with no clock and no thread, so a test drives it.
//!
//! No GUI code. The system sources (macOS, Windows, Linux) are in the app crate.

pub mod active;
pub mod atspi;
pub mod outbox;
pub mod privacy;
pub mod scheduler;
pub mod server;
pub mod service;
pub mod text;

use std::collections::HashMap;

use sha2::{Digest, Sha256};

use crate::device_tools::switch::{pairing_key, SwitchStore};
use crate::pairing::Pairing;
pub use active::{ActiveClock, ActiveSpan, ActiveWindow};
pub use outbox::{Capture, Outbox, SpanOutbox};
pub use privacy::{Privacy, Skip};
pub use scheduler::{Scheduler, Signal, Trigger};
pub use text::ScreenNode;

/// The file in the app's config folder that holds the switch.
pub const SWITCH_FILE: &str = "device-screen-history.json";

pub fn switch_store(config_dir: &std::path::Path) -> SwitchStore {
    SwitchStore::new(config_dir.join(SWITCH_FILE))
}

/// Whether the switch is on for this pairing. Off without a file, for another pairing, and for a pairing with no key.
pub fn switch_is_on(store: &SwitchStore, pairing: &Pairing) -> bool {
    pairing_key(pairing).is_some_and(|key| store.is_on(&key))
}

/// What the app does about screen history.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Decision {
    /// Reads and sends nothing. The switch is off, or this system cannot read windows, or the server did not allow it.
    Off,
    /// The server is on this Mac and captures for itself. The app reads nothing, so nothing is stored twice.
    ServerCaptures,
    /// The app reads this computer's windows and sends them to the server.
    Capture,
}

/// Whether a server on this same computer captures its own screen. Only the Mac server does. A Windows or Linux server has no way to
/// read windows, so the desktop app reads for it.
pub const SAME_COMPUTER_SERVER_CAPTURES: bool = cfg!(target_os = "macos");

/// The decision from what the app knows. `same_computer` is the server's `same_computer` (or `same_machine`), `switch_on` the stored
/// switch for this pairing, `supported` whether this system can read windows, `server_allows` whether the server's own Screen capture
/// setting is on and, for another computer, this device may send (the server allows a paired desktop app).
pub fn decide(same_computer: bool, switch_on: bool, supported: bool, server_allows: bool) -> Decision {
    decide_on(SAME_COMPUTER_SERVER_CAPTURES, same_computer, switch_on, supported, server_allows)
}

/// `decide` with the platform rule given, so a test covers both. A same-computer server that cannot capture for itself is read for
/// when its Screen capture setting is on. That setting is the switch, so the per-pairing switch is not asked.
pub fn decide_on(server_captures_itself: bool, same_computer: bool, switch_on: bool, supported: bool, server_allows: bool) -> Decision {
    if same_computer {
        return if server_captures_itself {
            Decision::ServerCaptures
        } else if supported && server_allows {
            Decision::Capture
        } else {
            Decision::Off
        };
    }
    if switch_on && supported && server_allows {
        Decision::Capture
    } else {
        Decision::Off
    }
}

/// What a source reads of the app in front.
#[derive(Debug, Clone, PartialEq)]
pub struct FrontApp {
    pub bundle_id: String,
    pub name: String,
}

#[derive(Debug, Clone, PartialEq)]
pub struct WindowRead {
    pub app: FrontApp,
    pub title: Option<String>,
    pub url: Option<String>,
    pub root: ScreenNode,
}

/// How long ago the last key, scroll and click happened, in seconds. `None` when the system does not say.
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct InputAges {
    pub key: Option<f64>,
    pub scroll: Option<f64>,
    pub click: Option<f64>,
}

/// The system side of the loop: Accessibility on a Mac, UI Automation on Windows, AT-SPI on Linux, a made-up screen in a test.
pub trait ScreenSource {
    /// Whether the system lets the app read windows.
    fn trusted(&self) -> bool;
    /// Why `trusted` is false, in words for the Settings page (for example that this session has no accessibility bus). `None` says
    /// nothing more than that the system does not allow it.
    fn unavailable_reason(&self) -> Option<String> {
        None
    }
    /// The server's Screen capture options: `ocr` lets a source read a picture of a window when the window gives no text.
    fn set_options(&self, _ocr: bool) {}
    /// Whether the screen is locked.
    fn locked(&self) -> bool;
    fn frontmost(&self) -> Option<FrontApp>;
    /// The title of the front window. Cheap: it is read on every pass to see a window change.
    fn front_title(&self) -> Option<String>;
    fn input_ages(&self) -> InputAges;
    /// Reads the focused window of `app`. `None` when there is none or the app does not answer.
    fn read_focused_window(&self, app: &FrontApp) -> Option<WindowRead>;
}

/// Why a send failed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SendError {
    /// The server did not answer. The batch waits.
    Unreachable(String),
    /// The server answered no and will again (the server refuses this device, a 4xx). The batch is dropped.
    Refused(String),
}

/// The server side of the loop.
pub trait Host {
    /// Sends captures and active spans in one request. Either may be empty, not both.
    fn send(&self, batch: &[Capture], spans: &[ActiveSpan]) -> Result<(), SendError>;
}

/// A window that gave no text, by the app it belongs to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Unreadable {
    pub app_id: String,
    pub name: String,
    /// Seconds since 1970.
    pub at: u64,
}

/// The most unreadable windows the stats keep (the last hour of them, newest last).
const UNREADABLE_BOUND: usize = 200;

/// What the Screen page shows about this computer's history.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Stats {
    pub running: bool,
    pub waiting: usize,
    pub dropped: u64,
    pub sent: u64,
    /// Active spans that wait to be sent, and how many were dropped because the server stayed away.
    pub spans_waiting: usize,
    pub spans_dropped: u64,
    /// Windows the system gave no text for, with the app and the time each was skipped, newest last.
    pub unreadable: Vec<Unreadable>,
    /// Why this computer cannot read windows at all (no accessibility bus), when the source says.
    pub unavailable: Option<String>,
    pub last_error: Option<String>,
}

impl Stats {
    /// How many windows were skipped because they had no readable text in the hour before `now`.
    pub fn unreadable_last_hour(&self, now: u64) -> usize {
        self.unreadable.iter().filter(|u| now.saturating_sub(u.at) < 3600).count()
    }

    /// The apps that could not be read in the hour before `now`, newest first, each once.
    pub fn unreadable_apps(&self, now: u64) -> Vec<String> {
        let mut seen = std::collections::HashSet::new();
        let mut names = Vec::new();
        for u in self.unreadable.iter().rev().filter(|u| now.saturating_sub(u.at) < 3600) {
            if seen.insert(u.app_id.to_lowercase()) {
                names.push(if u.name.trim().is_empty() { u.app_id.clone() } else { u.name.clone() });
            }
        }
        names
    }

    /// The line under the switch that names the apps this computer could not read. `None` when there are none.
    pub fn unreadable_text(&self, now: u64) -> Option<String> {
        let apps = self.unreadable_apps(now);
        if apps.is_empty() {
            return None;
        }
        Some(format!("No text could be read from {} in the last hour.", join_names(&apps)))
    }

    /// The words under the switch on the Screen page.
    pub fn summary(&self, now: u64) -> String {
        if let Some(reason) = &self.unavailable {
            return reason.clone();
        }
        let mut parts = Vec::new();
        if self.waiting > 0 {
            parts.push(format!("{} waiting to be sent", self.waiting));
        }
        if self.dropped > 0 {
            parts.push(format!("{} dropped because the server could not be reached", self.dropped));
        }
        let skipped = self.unreadable_last_hour(now);
        if skipped > 0 {
            parts.push(format!("{skipped} {} skipped in the last hour because no text could be read", if skipped == 1 { "window" } else { "windows" }));
        }
        if parts.is_empty() {
            "Nothing is waiting.".to_string()
        } else {
            format!("{}.", parts.join(", "))
        }
    }
}

/// "A", "A and B", "A, B and C".
fn join_names(names: &[String]) -> String {
    match names {
        [] => String::new(),
        [one] => one.clone(),
        [rest @ .., last] => format!("{} and {last}", rest.join(", ")),
    }
}

/// How long to wait between sends, and the longest wait while the server is away.
const SEND_EVERY: f64 = 5.0;
const MAX_BACKOFF: f64 = 120.0;

/// A span-only request waits at most this long (seconds) while an open span grows. Closed spans and captures go at once.
const SPAN_EVERY: f64 = 60.0;

/// One run of the loop. `tick` is called about once a second, and by a test with its own clock.
pub struct Runner<S: ScreenSource, H: Host> {
    source: S,
    host: H,
    pub privacy: Privacy,
    scheduler: Scheduler,
    outbox: Outbox,
    spans: SpanOutbox,
    clock: ActiveClock,
    last_hash: HashMap<String, [u8; 32]>,
    last_app: Option<FrontApp>,
    last_title: Option<String>,
    /// The address of the window the last read saw, for the app and title it belongs to.
    last_url: Option<(String, String, String)>,
    ages: InputAges,
    /// Whether the system ever said how long ago the last input was. Without it a changed screen counts as activity.
    knows_input: bool,
    paused: bool,
    stats: Stats,
    next_send: f64,
    next_span_send: f64,
    backoff: f64,
}

impl<S: ScreenSource, H: Host> Runner<S, H> {
    pub fn new(source: S, host: H, privacy: Privacy) -> Self {
        Self {
            source,
            host,
            privacy,
            scheduler: Scheduler::new(scheduler::Timing::default()),
            outbox: Outbox::default(),
            spans: SpanOutbox::default(),
            clock: ActiveClock::new(active::id_maker()),
            last_hash: HashMap::new(),
            last_app: None,
            last_title: None,
            last_url: None,
            ages: InputAges::default(),
            knows_input: false,
            paused: false,
            stats: Stats { running: true, ..Stats::default() },
            next_send: 0.0,
            next_span_send: 0.0,
            backoff: SEND_EVERY,
        }
    }

    pub fn with_outbox(mut self, outbox: Outbox) -> Self {
        self.outbox = outbox;
        self
    }

    pub fn with_span_outbox(mut self, spans: SpanOutbox) -> Self {
        self.spans = spans;
        self
    }

    /// Names the spans, for a test that wants known ids.
    pub fn with_span_ids(mut self, make_id: Box<dyn FnMut() -> String + Send>) -> Self {
        self.clock = ActiveClock::new(make_id);
        self
    }

    pub fn set_power(&mut self, on_battery: bool, low_power_mode: bool) {
        self.scheduler.multiplier = scheduler::power_multiplier(on_battery, low_power_mode);
    }

    /// The server paused capture. Nothing is read and no time counts until it is false again.
    pub fn set_paused(&mut self, paused: bool) {
        self.paused = paused;
    }

    pub fn stats(&self) -> Stats {
        let mut stats = self.stats.clone();
        stats.waiting = self.outbox.len();
        stats.dropped = self.outbox.dropped();
        stats.spans_waiting = self.spans.len();
        stats.spans_dropped = self.spans.dropped();
        stats
    }

    pub fn outbox(&self) -> &Outbox {
        &self.outbox
    }

    pub fn spans(&self) -> &SpanOutbox {
        &self.spans
    }

    pub fn scheduler(&self) -> &Scheduler {
        &self.scheduler
    }

    /// Closes the open span and sends what waits, as when screen history is turned off or the app quits.
    pub fn finish(&mut self, now: f64, wall: u64) {
        self.clock.stop(wall as f64);
        self.collect_spans();
        self.next_send = 0.0;
        self.next_span_send = 0.0;
        self.flush(now);
    }

    /// One pass. `now` is seconds on a clock that only goes forward, `wall` the seconds since 1970 and `iso` that time as ISO 8601.
    pub fn tick(&mut self, now: f64, wall: u64, iso: &str) {
        let trusted = self.source.trusted();
        self.stats.unavailable = if trusted { None } else { self.source.unavailable_reason() };
        let at = wall as f64;
        if !trusted || self.paused || self.source.locked() {
            self.scheduler.reset();
            self.clock.set_blocked(true, at);
            self.collect_spans();
            self.flush(now);
            return;
        }
        self.clock.set_blocked(false, at);
        self.watch_signals(now, at);
        self.clock.tick(at);
        if let Some(trigger) = self.scheduler.poll(now) {
            let changed = self.capture(trigger, wall, iso);
            self.scheduler.captured(changed);
        }
        self.collect_spans();
        self.flush(now);
    }

    fn collect_spans(&mut self) {
        for event in self.clock.drain() {
            self.spans.record(event);
        }
    }

    /// Opens or closes active time for the window in front from what a pass knows without reading it: an excluded app or a private
    /// window never counts, and a browser counts once a read has given its address.
    fn count_front(&mut self, app: Option<&FrontApp>, title: Option<&str>, at: f64) {
        let Some(app) = app else { return self.clock.focus(None, at) };
        if self.privacy.check_app(&app.bundle_id, &app.name).is_some() || Privacy::is_private_window(&app.bundle_id, title) {
            return self.clock.focus(None, at);
        }
        let title_text = title.unwrap_or("").to_string();
        let url = self.last_url.as_ref().filter(|(id, t, _)| *id == app.bundle_id && *t == title_text).map(|(_, _, url)| url.clone());
        if self.privacy.check_window(&app.bundle_id, &app.name, title, url.as_deref()).is_some() {
            return self.clock.focus(None, at);
        }
        self.clock.focus(Some(ActiveWindow { app_id: app.bundle_id.clone(), app_name: app.name.clone(), title: title_text, url }), at);
    }

    fn watch_signals(&mut self, now: f64, at: f64) {
        let app = self.source.frontmost();
        let title = self.source.front_title();
        if app != self.last_app {
            if self.last_app.is_some() || app.is_some() {
                self.scheduler.signal(Signal::AppSwitch, now);
                if !self.knows_input {
                    self.clock.input(at);
                }
            }
            self.count_front(app.as_ref(), title.as_deref(), at);
            self.last_app = app;
            self.last_title = title;
        } else if title != self.last_title {
            self.scheduler.signal(Signal::WindowFocus, now);
            self.count_front(app.as_ref(), title.as_deref(), at);
            self.last_title = title;
        }
        let ages = self.source.input_ages();
        if ages.key.is_some() || ages.scroll.is_some() || ages.click.is_some() {
            self.knows_input = true;
        }
        // An age that fell since the last pass is a new event.
        let fresh = |old: Option<f64>, new: Option<f64>| matches!((old, new), (Some(o), Some(n)) if n < o) || matches!((old, new), (None, Some(n)) if n < 1.0);
        let (key, scroll, click) = (fresh(self.ages.key, ages.key), fresh(self.ages.scroll, ages.scroll), fresh(self.ages.click, ages.click));
        if key {
            self.scheduler.signal(Signal::Key, now);
        }
        if scroll {
            self.scheduler.signal(Signal::Scroll, now);
        }
        if click {
            self.scheduler.signal(Signal::Click, now);
        }
        if key || scroll || click {
            self.clock.input(at);
        }
        self.ages = ages;
    }

    /// Reads the window in front and queues what is new. True when something was queued.
    fn capture(&mut self, trigger: Trigger, wall: u64, iso: &str) -> bool {
        let at = wall as f64;
        let Some(app) = self.source.frontmost() else {
            self.clock.focus(None, at);
            return false;
        };
        if self.privacy.check_app(&app.bundle_id, &app.name).is_some() {
            self.clock.focus(None, at);
            return false;
        }
        let Some(read) = self.source.read_focused_window(&app) else {
            let title = self.source.front_title();
            self.count_front(Some(&app), title.as_deref(), at);
            return false;
        };
        let url = read.url.clone().or_else(|| text::page_url(&read.root));
        let title = read.title.clone().unwrap_or_default();
        if self.privacy.check_window(&read.app.bundle_id, &read.app.name, read.title.as_deref(), url.as_deref()).is_some() {
            self.clock.focus(None, at);
            return false;
        }
        self.last_url = url.clone().map(|u| (read.app.bundle_id.clone(), title.clone(), u));
        self.clock.focus(
            Some(ActiveWindow { app_id: read.app.bundle_id.clone(), app_name: read.app.name.clone(), title: title.clone(), url: url.clone() }),
            at,
        );
        let words = text::read(&read.root);
        if words.lines.is_empty() {
            self.stats.unreadable.push(Unreadable { app_id: read.app.bundle_id.clone(), name: read.app.name.clone(), at: wall });
            self.stats.unreadable.retain(|u| wall.saturating_sub(u.at) < 3600);
            if self.stats.unreadable.len() > UNREADABLE_BOUND {
                let extra = self.stats.unreadable.len() - UNREADABLE_BOUND;
                self.stats.unreadable.drain(..extra);
            }
            return false;
        }
        let key = format!("{}\u{1f}{}\u{1f}{}", read.app.bundle_id, title, url.as_deref().unwrap_or(""));
        let mut hasher = Sha256::new();
        for line in words.lines.iter().chain(words.inputs.iter()) {
            hasher.update(line.as_bytes());
            hasher.update([0]);
        }
        let hash: [u8; 32] = hasher.finalize().into();
        if self.last_hash.get(&key) == Some(&hash) {
            return false;
        }
        // The map holds one hash per window the person visits. A long day has many, so it keeps the recent ones only.
        if self.last_hash.len() > 500 {
            self.last_hash.clear();
        }
        self.last_hash.insert(key, hash);
        if !self.knows_input {
            // A system that does not say when the last key was pressed: text that changed is the sign that someone is there.
            self.clock.input(at);
        }
        self.outbox.push(Capture {
            at: iso.to_string(),
            app_id: read.app.bundle_id,
            app_name: read.app.name,
            title,
            url,
            trigger: trigger.name().to_string(),
            lines: words.lines,
            input_lines: words.inputs,
        });
        true
    }

    /// Sends the next batch when it is time. A failure keeps the batch and waits longer, up to two minutes. Captures and spans go in
    /// one request. A span alone goes when one closed, or after a minute while an open one grows.
    fn flush(&mut self, now: f64) {
        if now < self.next_send {
            return;
        }
        let batch = self.outbox.batch();
        let spans = self.spans.batch();
        let span_due = self.spans.has_closed_waiting() || now >= self.next_span_send;
        if batch.is_empty() && (spans.is_empty() || !span_due) {
            return;
        }
        match self.host.send(&batch, &spans) {
            Ok(()) => {
                self.outbox.sent(batch.len());
                self.spans.sent(&spans);
                self.stats.sent += batch.len() as u64;
                self.stats.last_error = None;
                self.backoff = SEND_EVERY;
                self.next_span_send = now + SPAN_EVERY;
                self.next_send = now + if self.outbox.is_empty() && self.spans.is_empty() { SEND_EVERY } else { 0.0 };
            }
            Err(SendError::Unreachable(message)) => {
                self.stats.last_error = Some(message);
                self.next_send = now + self.backoff;
                self.backoff = (self.backoff * 2.0).min(MAX_BACKOFF);
            }
            Err(SendError::Refused(message)) => {
                // The server will not take these. Keeping them would repeat the refusal for ever.
                self.outbox.sent(batch.len());
                self.spans.sent(&spans);
                self.stats.last_error = Some(message);
                self.next_send = now + self.backoff;
            }
        }
    }
}

#[cfg(test)]
mod tests;
