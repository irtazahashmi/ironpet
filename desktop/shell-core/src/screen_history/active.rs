//! Active time: the port of `ActiveClock` in `TimeLedger.swift`. It turns the signals the runner already has (the window in front, key,
//! scroll and click) into spans of active time, which go to the server with the captures (`spans` of `POST /v1/screen/captures`).
//! Nothing here reads a clock or the screen: the caller passes the time in seconds since 1970, and takes the spans from `drain`.
//!
//! Time counts while a countable window is in front and the person touched the keyboard or the pointer within `IDLE_LIMIT`. When they
//! go quiet for longer, the span ends at the last input, so the quiet stretch is not counted. A gap shorter than the limit stays in
//! the span. An excluded app, a private window, a denied host, a locked screen and a pause never open a span.

use std::collections::VecDeque;

/// Seconds without input after which the person counts as away.
pub const IDLE_LIMIT: f64 = 300.0;

/// A stretch of active time in one window. Times are seconds since 1970.
#[derive(Debug, Clone, PartialEq)]
pub struct ActiveSpan {
    /// Names the span across its updates. The server keeps one row for it, so a span that is still open is rewritten, not repeated.
    pub id: String,
    pub start: f64,
    pub end: f64,
    pub app_id: String,
    pub app_name: String,
    pub title: String,
    pub url: Option<String>,
}

impl ActiveSpan {
    pub fn seconds(&self) -> f64 {
        (self.end - self.start).max(0.0)
    }

    /// The span as `spans` of the ingest route takes it: ISO 8601 times, and no url key when there is none.
    pub fn to_json(&self) -> serde_json::Value {
        let iso = |seconds: f64| super::service::iso(seconds.max(0.0) as u64);
        let mut value = serde_json::json!({
            "id": self.id, "start": iso(self.start), "end": iso(self.end), "app_id": self.app_id, "app_name": self.app_name, "title": self.title,
        });
        if let Some(url) = &self.url {
            value["url"] = serde_json::Value::String(url.clone());
        }
        value
    }
}

/// The window the person is in, once the privacy checks let it through.
#[derive(Debug, Clone, PartialEq)]
pub struct ActiveWindow {
    pub app_id: String,
    pub app_name: String,
    pub title: String,
    pub url: Option<String>,
}

/// A span opened, grew or closed. The same `id` comes back until `closed`.
#[derive(Debug, Clone, PartialEq)]
pub struct SpanEvent {
    pub span: ActiveSpan,
    pub closed: bool,
}

pub struct ActiveClock {
    window: Option<ActiveWindow>,
    blocked: bool,
    last_input: Option<f64>,
    open: Option<ActiveSpan>,
    events: VecDeque<SpanEvent>,
    make_id: Box<dyn FnMut() -> String + Send>,
}

impl ActiveClock {
    pub fn new(make_id: Box<dyn FnMut() -> String + Send>) -> Self {
        Self { window: None, blocked: false, last_input: None, open: None, events: VecDeque::new(), make_id }
    }

    /// The span events since the last call, oldest first.
    pub fn drain(&mut self) -> Vec<SpanEvent> {
        self.events.drain(..).collect()
    }

    /// A key, a scroll or a click.
    pub fn input(&mut self, now: f64) {
        self.settle(now);
        self.last_input = Some(now);
        self.start_if_active(now);
        self.extend(now);
    }

    /// The window in front changed or was read again. `None` when it may not be counted. The same app and title with a page address
    /// that came later (the first look has none yet) keeps the span and adds the address.
    pub fn focus(&mut self, new: Option<ActiveWindow>, now: f64) {
        self.settle(now);
        let same = matches!((&self.window, &new), (Some(old), Some(new)) if old.app_id == new.app_id && old.title == new.title);
        if same {
            if let (Some(open), Some(new)) = (self.open.as_mut(), new.as_ref()) {
                if open.url != new.url {
                    open.url = new.url.clone();
                    let span = open.clone();
                    self.events.push_back(SpanEvent { span, closed: false });
                }
            }
        } else {
            self.close(now);
        }
        self.window = new;
        self.start_if_active(now);
        self.extend(now);
    }

    /// Capture is paused or the screen is locked. Nothing counts until it is false again, and the quiet time before it does not
    /// carry over: the person has to touch an input device first.
    pub fn set_blocked(&mut self, value: bool, now: f64) {
        self.settle(now);
        if value == self.blocked {
            return;
        }
        self.blocked = value;
        if value {
            self.close(now);
            self.last_input = None;
        }
    }

    /// Moves time forward with no event: closes the span when the person went quiet and saves the growth of one that is still open.
    pub fn tick(&mut self, now: f64) {
        self.settle(now);
        self.extend(now);
    }

    /// Closes the open span, as when screen history is turned off.
    pub fn stop(&mut self, now: f64) {
        self.settle(now);
        self.close(now);
        self.window = None;
        self.last_input = None;
    }

    fn is_active(&self) -> bool {
        self.window.is_some() && !self.blocked
    }

    fn start_if_active(&mut self, now: f64) {
        if self.open.is_some() || !self.is_active() {
            return;
        }
        let Some(window) = self.window.clone() else { return };
        if !self.last_input.is_some_and(|last| now - last <= IDLE_LIMIT) {
            return;
        }
        let span = ActiveSpan { id: (self.make_id)(), start: now, end: now, app_id: window.app_id, app_name: window.app_name, title: window.title, url: window.url };
        self.open = Some(span.clone());
        self.events.push_back(SpanEvent { span, closed: false });
    }

    fn extend(&mut self, now: f64) {
        let Some(span) = self.open.as_mut() else { return };
        if now <= span.end {
            return;
        }
        span.end = now;
        let span = span.clone();
        self.events.push_back(SpanEvent { span, closed: false });
    }

    fn close(&mut self, now: f64) {
        let Some(mut span) = self.open.take() else { return };
        span.end = now.max(span.start);
        self.events.push_back(SpanEvent { span, closed: true });
    }

    /// Ends the open span at the last input when the person has been quiet for longer than the limit.
    fn settle(&mut self, now: f64) {
        let Some(span) = self.open.as_ref() else { return };
        let Some(last) = self.last_input.filter(|last| now - last > IDLE_LIMIT) else { return };
        let mut ended = span.clone();
        ended.end = span.start.max(span.end.min(last));
        self.open = None;
        self.events.push_back(SpanEvent { span: ended, closed: true });
    }
}

/// An id that is unique for this run of the app and, with the server's device prefix, across runs: the start time in milliseconds
/// and a counter.
pub fn id_maker() -> Box<dyn FnMut() -> String + Send> {
    let started = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis());
    let mut n = 0u64;
    Box::new(move || {
        n += 1;
        format!("{started:x}-{n}")
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn clock() -> ActiveClock {
        let mut n = 0;
        ActiveClock::new(Box::new(move || {
            n += 1;
            format!("s{n}")
        }))
    }

    fn window(title: &str) -> ActiveWindow {
        ActiveWindow { app_id: "msedge.exe".into(), app_name: "Edge".into(), title: title.into(), url: None }
    }

    fn last(events: &[SpanEvent]) -> &SpanEvent {
        events.last().expect("an event")
    }

    #[test]
    fn a_span_opens_on_input_in_a_countable_window_and_grows_with_time() {
        let mut c = clock();
        c.focus(Some(window("Trip")), 100.0);
        assert!(c.drain().is_empty(), "no input yet, so nothing counts");
        c.input(110.0);
        c.tick(150.0);
        let events = c.drain();
        assert_eq!(events[0].span.start, 110.0);
        assert_eq!(last(&events).span.end, 150.0);
        assert!(!last(&events).closed);
        assert_eq!(last(&events).span.id, "s1");
    }

    #[test]
    fn going_quiet_for_over_the_limit_ends_the_span_at_the_last_input() {
        let mut c = clock();
        c.focus(Some(window("Trip")), 0.0);
        c.input(10.0);
        c.input(100.0);
        c.drain();
        c.tick(100.0 + IDLE_LIMIT + 1.0);
        let events = c.drain();
        let end = last(&events);
        assert!(end.closed);
        assert_eq!(end.span.end, 100.0, "the quiet stretch is not counted");
        assert_eq!(end.span.seconds(), 90.0);
    }

    #[test]
    fn a_gap_shorter_than_the_limit_stays_in_the_span() {
        let mut c = clock();
        c.focus(Some(window("Trip")), 0.0);
        c.input(10.0);
        c.input(10.0 + IDLE_LIMIT - 1.0);
        let events = c.drain();
        assert!(events.iter().all(|e| !e.closed));
        assert_eq!(events.iter().map(|e| e.span.id.as_str()).collect::<std::collections::HashSet<_>>().len(), 1);
    }

    #[test]
    fn another_window_closes_the_span_and_the_next_input_opens_a_new_one() {
        let mut c = clock();
        c.focus(Some(window("One")), 0.0);
        c.input(5.0);
        c.focus(Some(window("Two")), 20.0);
        c.input(21.0);
        let events = c.drain();
        let closed: Vec<_> = events.iter().filter(|e| e.closed).collect();
        assert_eq!(closed.len(), 1);
        assert_eq!((closed[0].span.title.as_str(), closed[0].span.end), ("One", 20.0));
        assert_eq!(last(&events).span.title, "Two");
        assert_eq!(last(&events).span.id, "s2");
    }

    #[test]
    fn a_window_that_may_not_be_counted_never_opens_a_span() {
        let mut c = clock();
        c.focus(None, 0.0);
        c.input(5.0);
        c.tick(60.0);
        assert!(c.drain().is_empty());
        c.focus(Some(window("Trip")), 61.0);
        c.input(62.0);
        c.focus(None, 70.0);
        let events = c.drain();
        assert!(last(&events).closed, "moving into an excluded or private window closes the open span");
        c.input(80.0);
        c.tick(90.0);
        assert!(c.drain().is_empty(), "and the excluded window opens none");
    }

    #[test]
    fn a_lock_or_a_pause_closes_the_span_and_the_quiet_time_does_not_carry_over() {
        let mut c = clock();
        c.focus(Some(window("Trip")), 0.0);
        c.input(10.0);
        c.set_blocked(true, 30.0);
        assert!(last(&c.drain()).closed);
        c.set_blocked(false, 40.0);
        c.tick(50.0);
        assert!(c.drain().is_empty(), "a touch of the keyboard is needed first");
        c.input(60.0);
        let events = c.drain();
        assert_eq!(events[0].span.start, 60.0);
        assert_eq!(events[0].span.id, "s2");
    }

    #[test]
    fn a_page_address_that_arrives_late_joins_the_open_span_and_does_not_split_it() {
        let mut c = clock();
        c.focus(Some(window("Trip")), 0.0);
        c.input(1.0);
        let mut with_url = window("Trip");
        with_url.url = Some("https://example.com/hotel".into());
        c.focus(Some(with_url), 2.0);
        let events = c.drain();
        assert!(events.iter().all(|e| !e.closed));
        assert_eq!(last(&events).span.url.as_deref(), Some("https://example.com/hotel"));
        assert_eq!(last(&events).span.id, "s1");
    }

    #[test]
    fn stop_closes_the_open_span() {
        let mut c = clock();
        c.focus(Some(window("Trip")), 0.0);
        c.input(1.0);
        c.stop(9.0);
        let events = c.drain();
        assert!(last(&events).closed);
        assert_eq!(last(&events).span.end, 9.0);
    }

    #[test]
    fn a_span_goes_out_in_the_wire_format() {
        let span = ActiveSpan {
            id: "s1".into(),
            start: 1_800_000_000.0,
            end: 1_800_000_090.0,
            app_id: "msedge.exe".into(),
            app_name: "Edge".into(),
            title: "Trip".into(),
            url: Some("https://example.com/hotel".into()),
        };
        assert_eq!(
            span.to_json(),
            serde_json::json!({"id": "s1", "start": "2027-01-15T08:00:00Z", "end": "2027-01-15T08:01:30Z", "app_id": "msedge.exe", "app_name": "Edge", "title": "Trip", "url": "https://example.com/hotel"})
        );
        let bare = ActiveSpan { url: None, ..span };
        assert!(bare.to_json().get("url").is_none());
    }
}
