//! Screen history of this computer on a server on another computer. With the switch on in Settings, Screen, the app reads the text
//! of the window in front through Accessibility, keeps what is new, and sends it to the server (`POST /v1/screen/captures`), which
//! stores it in its screen history under this computer's name.
//!
//! - `Decision` says whether the app reads at all. The switch is off by default and after pairing with another server, and a server on
//!   this computer captures for itself, so the app reads nothing then.
//! - `scheduler` has the server's timings. `text` and `privacy` are the server's text walk and deny lists. `outbox` is the bounded wait.
//! - `Runner` is one pass of the loop over a `ScreenSource` and a `Host`, with no clock and no thread, so a test drives it.
//!
//! No GUI code. The macOS source is in the app crate.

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
pub use outbox::{Capture, Outbox};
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
    /// The server is on this computer and captures for itself. The app reads nothing, so nothing is stored twice.
    ServerCaptures,
    /// The app reads this computer's windows and sends them to the server.
    Capture,
}

/// The decision from what the app knows. `same_computer` is the server's `same_computer` (or `same_machine`), `switch_on` the stored
/// switch for this pairing, `supported` whether this system can read windows (macOS), `server_allows` whether the server's own Screen
/// capture setting is on and this device may send (Full control).
pub fn decide(same_computer: bool, switch_on: bool, supported: bool, server_allows: bool) -> Decision {
    if same_computer {
        return Decision::ServerCaptures;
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

/// The system side of the loop: Accessibility on a Mac, a made-up screen in a test.
pub trait ScreenSource {
    /// Whether the system lets the app read windows.
    fn trusted(&self) -> bool;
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
    /// The server answered no and will again (no Full control, a 4xx). The batch is dropped.
    Refused(String),
}

/// The server side of the loop.
pub trait Host {
    fn send(&self, batch: &[Capture]) -> Result<(), SendError>;
}

/// What the Screen page shows about this computer's history.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Stats {
    pub running: bool,
    pub waiting: usize,
    pub dropped: u64,
    pub sent: u64,
    /// Windows Accessibility could not read, with the time (seconds) each was skipped, newest last.
    pub unreadable_at: Vec<u64>,
    pub last_error: Option<String>,
}

impl Stats {
    /// How many windows were skipped because they had no readable text in the hour before `now`.
    pub fn unreadable_last_hour(&self, now: u64) -> usize {
        self.unreadable_at.iter().filter(|at| now.saturating_sub(**at) < 3600).count()
    }

    /// The words under the switch on the Screen page.
    pub fn summary(&self, now: u64) -> String {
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

/// How long to wait between sends, and the longest wait while the server is away.
const SEND_EVERY: f64 = 5.0;
const MAX_BACKOFF: f64 = 120.0;

/// One run of the loop. `tick` is called about once a second, and by a test with its own clock.
pub struct Runner<S: ScreenSource, H: Host> {
    source: S,
    host: H,
    pub privacy: Privacy,
    scheduler: Scheduler,
    outbox: Outbox,
    last_hash: HashMap<String, [u8; 32]>,
    last_app: Option<FrontApp>,
    last_title: Option<String>,
    ages: InputAges,
    stats: Stats,
    next_send: f64,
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
            last_hash: HashMap::new(),
            last_app: None,
            last_title: None,
            ages: InputAges::default(),
            stats: Stats { running: true, ..Stats::default() },
            next_send: 0.0,
            backoff: SEND_EVERY,
        }
    }

    pub fn with_outbox(mut self, outbox: Outbox) -> Self {
        self.outbox = outbox;
        self
    }

    pub fn set_power(&mut self, on_battery: bool, low_power_mode: bool) {
        self.scheduler.multiplier = scheduler::power_multiplier(on_battery, low_power_mode);
    }

    pub fn stats(&self) -> Stats {
        let mut stats = self.stats.clone();
        stats.waiting = self.outbox.len();
        stats.dropped = self.outbox.dropped();
        stats
    }

    pub fn outbox(&self) -> &Outbox {
        &self.outbox
    }

    pub fn scheduler(&self) -> &Scheduler {
        &self.scheduler
    }

    /// One pass. `now` is seconds on a clock that only goes forward, `wall` the seconds since 1970 and `iso` that time as ISO 8601.
    pub fn tick(&mut self, now: f64, wall: u64, iso: &str) {
        if !self.source.trusted() || self.source.locked() {
            self.scheduler.reset();
            self.flush(now);
            return;
        }
        self.watch_signals(now);
        if let Some(trigger) = self.scheduler.poll(now) {
            let changed = self.capture(trigger, wall, iso);
            self.scheduler.captured(changed);
        }
        self.flush(now);
    }

    fn watch_signals(&mut self, now: f64) {
        let app = self.source.frontmost();
        if app != self.last_app {
            if self.last_app.is_some() || app.is_some() {
                self.scheduler.signal(Signal::AppSwitch, now);
            }
            self.last_app = app;
            self.last_title = self.source.front_title();
        } else {
            let title = self.source.front_title();
            if title != self.last_title {
                self.scheduler.signal(Signal::WindowFocus, now);
                self.last_title = title;
            }
        }
        let ages = self.source.input_ages();
        // An age that fell since the last pass is a new event.
        let fresh = |old: Option<f64>, new: Option<f64>| matches!((old, new), (Some(o), Some(n)) if n < o) || matches!((old, new), (None, Some(n)) if n < 1.0);
        if fresh(self.ages.key, ages.key) {
            self.scheduler.signal(Signal::Key, now);
        }
        if fresh(self.ages.scroll, ages.scroll) {
            self.scheduler.signal(Signal::Scroll, now);
        }
        if fresh(self.ages.click, ages.click) {
            self.scheduler.signal(Signal::Click, now);
        }
        self.ages = ages;
    }

    /// Reads the window in front and queues what is new. True when something was queued.
    fn capture(&mut self, trigger: Trigger, wall: u64, iso: &str) -> bool {
        let Some(app) = self.source.frontmost() else { return false };
        if self.privacy.check_app(&app.bundle_id, &app.name).is_some() {
            return false;
        }
        let Some(read) = self.source.read_focused_window(&app) else { return false };
        let url = read.url.clone().or_else(|| text::page_url(&read.root));
        if self.privacy.check_window(&read.app.bundle_id, &read.app.name, read.title.as_deref(), url.as_deref()).is_some() {
            return false;
        }
        let words = text::read(&read.root);
        if words.lines.is_empty() {
            self.stats.unreadable_at.push(wall);
            self.stats.unreadable_at.retain(|at| wall.saturating_sub(*at) < 3600);
            return false;
        }
        let title = read.title.clone().unwrap_or_default();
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

    /// Sends the next batch when it is time. A failure keeps the batch and waits longer, up to two minutes.
    fn flush(&mut self, now: f64) {
        if self.outbox.is_empty() || now < self.next_send {
            return;
        }
        let batch = self.outbox.batch();
        match self.host.send(&batch) {
            Ok(()) => {
                self.outbox.sent(batch.len());
                self.stats.sent += batch.len() as u64;
                self.stats.last_error = None;
                self.backoff = SEND_EVERY;
                self.next_send = now + if self.outbox.is_empty() { SEND_EVERY } else { 0.0 };
            }
            Err(SendError::Unreachable(message)) => {
                self.stats.last_error = Some(message);
                self.next_send = now + self.backoff;
                self.backoff = (self.backoff * 2.0).min(MAX_BACKOFF);
            }
            Err(SendError::Refused(message)) => {
                // The server will not take these. Keeping them would repeat the refusal for ever.
                self.outbox.sent(batch.len());
                self.stats.last_error = Some(message);
                self.next_send = now + self.backoff;
            }
        }
    }
}

#[cfg(test)]
mod tests;
