//! Captures that wait to be sent. The outbox is bounded: past the bound the oldest entry is dropped and counted, and the Screen page
//! says how many. Nothing here is written to disk, so a capture that never reached the server is gone when the app quits.

use std::collections::VecDeque;

use super::active::{ActiveSpan, SpanEvent};

/// One capture as the server's `POST /v1/screen/captures` takes it.
#[derive(Debug, Clone, PartialEq)]
pub struct Capture {
    /// ISO 8601 time the window was read.
    pub at: String,
    pub app_id: String,
    pub app_name: String,
    pub title: String,
    pub url: Option<String>,
    pub trigger: String,
    pub lines: Vec<String>,
    pub input_lines: Vec<String>,
}

impl Capture {
    pub fn to_json(&self) -> serde_json::Value {
        let mut value = serde_json::json!({
            "at": self.at, "app_id": self.app_id, "app_name": self.app_name, "title": self.title,
            "trigger": self.trigger, "lines": self.lines, "input_lines": self.input_lines,
        });
        if let Some(url) = &self.url {
            value["url"] = serde_json::Value::String(url.clone());
        }
        value
    }
}

/// How many captures wait at most.
pub const OUTBOX_BOUND: usize = 200;
/// The most one request carries. The server takes 50.
pub const BATCH: usize = 50;

#[derive(Debug)]
pub struct Outbox {
    entries: VecDeque<Capture>,
    bound: usize,
    dropped: u64,
}

impl Default for Outbox {
    fn default() -> Self {
        Self::with_bound(OUTBOX_BOUND)
    }
}

impl Outbox {
    pub fn with_bound(bound: usize) -> Self {
        Self { entries: VecDeque::new(), bound: bound.max(1), dropped: 0 }
    }

    /// Adds a capture. Past the bound the oldest is dropped.
    pub fn push(&mut self, capture: Capture) {
        self.entries.push_back(capture);
        while self.entries.len() > self.bound {
            self.entries.pop_front();
            self.dropped += 1;
        }
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// How many were dropped because the server was out of reach for too long.
    pub fn dropped(&self) -> u64 {
        self.dropped
    }

    /// The next batch, oldest first. It stays in the outbox until `sent` says the server took it.
    pub fn batch(&self) -> Vec<Capture> {
        self.entries.iter().take(BATCH).cloned().collect()
    }

    /// Removes the first `count` entries after the server took them.
    pub fn sent(&mut self, count: usize) {
        for _ in 0..count.min(self.entries.len()) {
            self.entries.pop_front();
        }
    }

    /// Every entry, for a test.
    pub fn entries(&self) -> impl Iterator<Item = &Capture> {
        self.entries.iter()
    }

    pub fn clear(&mut self) {
        self.entries.clear();
    }
}

/// Active spans that wait to be sent, bounded like the captures. A span is kept once under its id: an open span that grows is
/// rewritten in place, and the server rewrites its row by the same id. A closed span leaves after the server took it, so it is sent once.
#[derive(Debug)]
pub struct SpanOutbox {
    entries: VecDeque<SpanEntry>,
    bound: usize,
    dropped: u64,
}

#[derive(Debug, Clone)]
struct SpanEntry {
    span: ActiveSpan,
    closed: bool,
    /// Not yet sent in this form.
    dirty: bool,
}

impl Default for SpanOutbox {
    fn default() -> Self {
        Self::with_bound(OUTBOX_BOUND)
    }
}

impl SpanOutbox {
    pub fn with_bound(bound: usize) -> Self {
        Self { entries: VecDeque::new(), bound: bound.max(1), dropped: 0 }
    }

    pub fn record(&mut self, event: SpanEvent) {
        if let Some(entry) = self.entries.iter_mut().find(|e| e.span.id == event.span.id) {
            entry.span = event.span;
            entry.closed |= event.closed;
            entry.dirty = true;
            return;
        }
        self.entries.push_back(SpanEntry { span: event.span, closed: event.closed, dirty: true });
        while self.entries.len() > self.bound {
            // The oldest entry that is closed goes first. An open one is the span being lived right now.
            let at = self.entries.iter().position(|e| e.closed).unwrap_or(0);
            self.entries.remove(at);
            self.dropped += 1;
        }
    }

    /// Entries that wait to be sent, including an open span that grew.
    pub fn len(&self) -> usize {
        self.entries.iter().filter(|e| e.dirty && e.span.seconds() >= 1.0).count()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    pub fn dropped(&self) -> u64 {
        self.dropped
    }

    /// Whether a closed span waits (it goes at once, an open one can wait).
    pub fn has_closed_waiting(&self) -> bool {
        self.entries.iter().any(|e| e.closed && e.dirty && e.span.seconds() >= 1.0)
    }

    /// The next batch, oldest first. A span under a second that is still open is not worth a row yet.
    pub fn batch(&self) -> Vec<ActiveSpan> {
        self.entries.iter().filter(|e| e.dirty && e.span.seconds() >= 1.0).take(BATCH).map(|e| e.span.clone()).collect()
    }

    /// After the server took `sent`: closed spans leave, open ones wait for their next growth.
    pub fn sent(&mut self, sent: &[ActiveSpan]) {
        for span in sent {
            let Some(at) = self.entries.iter().position(|e| e.span.id == span.id) else { continue };
            if self.entries[at].closed && self.entries[at].span == *span {
                self.entries.remove(at);
            } else if self.entries[at].span == *span {
                self.entries[at].dirty = false;
            }
        }
        // A closed span under a second never reaches the server and is not kept.
        self.entries.retain(|e| !(e.closed && e.span.seconds() < 1.0));
    }
}
