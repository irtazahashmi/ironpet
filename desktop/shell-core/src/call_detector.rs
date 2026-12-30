//! Reports when a call app has held the microphone for the debounce time, and when it has let go for as long. Ported from the Mac's
//! `CallDetector`. The list of apps that hold the microphone comes from the caller: the Windows registry's `ConsentStore` on Windows,
//! `pw-dump` every 3 seconds on Linux. The clock is a parameter, so tests need no audio and no waiting.

use std::collections::{BTreeMap, BTreeSet};

/// How long an app must hold the microphone before it counts as a call, and let go before the call counts as over. A short use of the
/// microphone (a notification sound check, a dictation) is no call.
pub const DEBOUNCE_SECS: f64 = 10.0;

/// Seconds between two reads of `pw-dump` on Linux.
pub const LINUX_POLL_SECS: u64 = 3;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CallEvent {
    Started(String),
    Ended(String),
}

#[derive(Debug, Default)]
pub struct CallDetector {
    /// When each app was first seen holding the microphone in the current run.
    since: BTreeMap<String, f64>,
    last_held: BTreeMap<String, f64>,
    active: BTreeSet<String>,
}

impl CallDetector {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn active(&self) -> &BTreeSet<String> {
        &self.active
    }

    /// Forgets every app without reporting an end, for when detection stops.
    pub fn reset(&mut self) {
        *self = Self::default();
    }

    /// One read. `holding` are the ids of the apps that hold the microphone now.
    pub fn tick(&mut self, now: f64, holding: &[&str]) -> Vec<CallEvent> {
        let mut events = Vec::new();
        for id in holding {
            self.last_held.insert(id.to_string(), now);
            let since = *self.since.entry(id.to_string()).or_insert(now);
            if !self.active.contains(*id) && now - since >= DEBOUNCE_SECS {
                self.active.insert(id.to_string());
                events.push(CallEvent::Started(id.to_string()));
            }
        }
        let gone: Vec<String> = self.since.keys().filter(|id| !holding.contains(&id.as_str())).cloned().collect();
        for id in gone {
            if self.active.contains(&id) {
                let held = self.last_held.get(&id).copied().unwrap_or(now);
                if now - held < DEBOUNCE_SECS {
                    continue;
                }
                self.active.remove(&id);
                events.push(CallEvent::Ended(id.clone()));
            }
            self.since.remove(&id);
            self.last_held.remove(&id);
        }
        events
    }
}

/// Windows: whether a `ConsentStore` entry says the microphone is in use. The entry has `LastUsedTimeStart` and `LastUsedTimeStop` as
/// FILETIME numbers. A program that has started and not stopped has a stop time of 0.
pub fn consent_in_use(last_used_start: u64, last_used_stop: u64) -> bool {
    last_used_start != 0 && last_used_stop == 0
}
